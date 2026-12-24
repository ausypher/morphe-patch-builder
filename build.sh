#!/usr/bin/env bash

set -euo pipefail
shopt -s nullglob

source utils.sh

trap "abort" INT

if [ "${1-}" = "clean" ]; then
	rm -r "$TEMP_DIR" "$BUILD_DIR" build.md
	exit 0
fi

jq --version >/dev/null || abort "\`jq\` is not installed. install it with 'apt install jq' or equivalent"
java --version >/dev/null || abort "\`java\` is not installed. install it with 'apt install openjdk-21-jre' or equivalent"
zip --version >/dev/null || abort "\`zip\` is not installed. install it with 'apt install zip' or equivalent"

set_prebuilts

vtf() { if ! isoneof "${1}" "true" "false"; then abort "ERROR: '${1}' is not a valid option for '${2}': only true or false is allowed"; fi; }

# -- Main config --
toml_prep "${1:-config.toml}" || abort "could not find config file '${1:-config.toml}'\n\tUsage: $0 <config.toml>"
main_config_t=$(toml_get_table_main)
COMPRESSION_LEVEL=$(toml_get "$main_config_t" compression-level) || COMPRESSION_LEVEL="9"
if ! PARALLEL_JOBS=$(toml_get "$main_config_t" parallel-jobs); then
	if [ "$OS" = Android ]; then PARALLEL_JOBS=1; else PARALLEL_JOBS=$(nproc); fi
fi
PARALLEL_JOBS=1 # TODO: multiple jobs were broken by recent cli versions. and i cant bother to fix it so instead, i disable it.
REMOVE_RV_INTEGRATIONS_CHECKS=$(toml_get "$main_config_t" remove-rv-integrations-checks) || REMOVE_RV_INTEGRATIONS_CHECKS="true"
DEF_PATCHES_VER=$(toml_get "$main_config_t" patches-version) || DEF_PATCHES_VER="latest"
DEF_CLI_VER=$(toml_get "$main_config_t" cli-version) || DEF_CLI_VER="latest"
DEF_PATCHES_SRC=$(toml_get "$main_config_t" patches-source) || DEF_PATCHES_SRC="MorpheApp/morphe-patches"
DEF_CLI_SRC=$(toml_get "$main_config_t" cli-source) || DEF_CLI_SRC="MorpheApp/morphe-cli"
DEF_RV_BRAND=$(toml_get "$main_config_t" rv-brand) || DEF_RV_BRAND="Morphe"
mkdir -p "$TEMP_DIR" "$BUILD_DIR"
# Prepared markers belong to one invocation only; cached stock APK files remain reusable.
find "$TEMP_DIR" -maxdepth 1 -type f -name '*.apk.prepared' -delete

if [ "${2-}" = "--config-update" ]; then
	config_update
	exit 0
fi

: >build.md
ENABLE_MODULE_UPDATE=$(toml_get "$main_config_t" enable-module-update) || ENABLE_MODULE_UPDATE=true
if [ "$ENABLE_MODULE_UPDATE" = true ] && [ -z "${GITHUB_REPOSITORY-}" ]; then
	pr "You are building locally. Module updates will not be enabled."
	ENABLE_MODULE_UPDATE=false
fi
if ((COMPRESSION_LEVEL > 9)) || ((COMPRESSION_LEVEL < 0)); then abort "compression-level must be within 0-9"; fi

rm -rf module/bin/*/tmp.*
for file in "$TEMP_DIR"/*/changelog.md; do
	[ -f "$file" ] && : >"$file"
done

mkdir -p ${MODULE_TEMPLATE_DIR}/bin/arm64 ${MODULE_TEMPLATE_DIR}/bin/arm ${MODULE_TEMPLATE_DIR}/bin/x86 ${MODULE_TEMPLATE_DIR}/bin/x64
gh_dl "${MODULE_TEMPLATE_DIR}/bin/arm64/cmpr" "https://github.com/elohim-etz/cmpr/releases/latest/download/cmpr-arm64-v8a"
gh_dl "${MODULE_TEMPLATE_DIR}/bin/arm/cmpr" "https://github.com/elohim-etz/cmpr/releases/latest/download/cmpr-armeabi-v7a"
gh_dl "${MODULE_TEMPLATE_DIR}/bin/x86/cmpr" "https://github.com/elohim-etz/cmpr/releases/latest/download/cmpr-x86"
gh_dl "${MODULE_TEMPLATE_DIR}/bin/x64/cmpr" "https://github.com/elohim-etz/cmpr/releases/latest/download/cmpr-x86_64"

# Resolve every enabled app/architecture before starting any patch operation.
declare -a BUILD_ARGS=()
for table_name in $(toml_get_table_names); do
	[ -n "$table_name" ] || continue
	t=$(toml_get_table "$table_name")
	enabled=$(toml_get "$t" enabled) || enabled=true
	vtf "$enabled" "enabled"
	[ "$enabled" = false ] && continue
	declare -A app_args=()
	patches_src=$(toml_get "$t" patches-source) || patches_src=$DEF_PATCHES_SRC
	patches_ver=$(toml_get "$t" patches-version) || patches_ver=$DEF_PATCHES_VER
	cli_src=$(toml_get "$t" cli-source) || cli_src=$DEF_CLI_SRC
	cli_ver=$(toml_get "$t" cli-version) || cli_ver=$DEF_CLI_VER
	if ! PREBUILTS="$(get_prebuilts "$cli_src" "$cli_ver" "$patches_src" "$patches_ver")"; then abort "Could not get prebuilts for $table_name"; fi
	read -r patches_jar cli_jar <<<"$PREBUILTS"
	app_args[cli]=$cli_jar; app_args[ptjar]=$patches_jar
	app_args[rv_brand]=$(toml_get "$t" rv-brand) || app_args[rv_brand]=$DEF_RV_BRAND
	app_args[enable_update_checks]=$(toml_get "$t" enable-update-checks) && vtf "${app_args[enable_update_checks]}" "enable-update-checks" || app_args[enable_update_checks]="false"
	app_args[excluded_patches]=$(toml_get "$t" excluded-patches) || app_args[excluded_patches]=""
	if [ -n "${app_args[excluded_patches]}" ] && [[ ${app_args[excluded_patches]} != *'"'* ]]; then abort "patch names inside excluded-patches must be quoted"; fi
	app_args[included_patches]=$(toml_get "$t" included-patches) || app_args[included_patches]=""
	if [ -n "${app_args[included_patches]}" ] && [[ ${app_args[included_patches]} != *'"'* ]]; then abort "patch names inside included-patches must be quoted"; fi
	app_args[exclusive_patches]=$(toml_get "$t" exclusive-patches) && vtf "${app_args[exclusive_patches]}" "exclusive-patches" || app_args[exclusive_patches]=false
	app_args[version]=$(toml_get "$t" version) || app_args[version]="auto"
	app_args[app_name]=$(toml_get "$t" app-name) || app_args[app_name]=$table_name
	app_args[patcher_args]=$(toml_get "$t" patcher-args) || app_args[patcher_args]=""
	app_args[build_mode]=$(toml_get "$t" build-mode) && { isoneof "${app_args[build_mode]}" both apk module || abort "Invalid build-mode for $table_name"; } || app_args[build_mode]=apk
	app_args[include_stock]=$(toml_get "$t" include-stock) && { isoneof "${app_args[include_stock]}" disable merged split || abort "Invalid include-stock for $table_name"; } || app_args[include_stock]=merged
	for dl_from in "${DL_SRCS[@]}"; do
		if app_args[${dl_from}_dlurl]=$(toml_get "$t" "${dl_from}-dlurl"); then
			app_args[${dl_from}_dlurl]=${app_args[${dl_from}_dlurl]%/}; app_args[${dl_from}_dlurl]=${app_args[${dl_from}_dlurl]%download}; app_args[${dl_from}_dlurl]=${app_args[${dl_from}_dlurl]%/}; app_args[dl_from]=${dl_from}
		else app_args[${dl_from}_dlurl]=""; fi
	done
	[ -n "${app_args[dl_from]-}" ] || abort "No dlurl option was set for $table_name"
	app_args[arch]=$(toml_get "$t" arch) || app_args[arch]="all"
	if ! isoneof "${app_args[arch]}" both all arm64-v8a arm-v7a x86_64 x86; then abort "Wrong arch for $table_name"; fi
	app_args[pkg_name]=$(toml_get "$t" pkg-name) || app_args[pkg_name]=""
	app_args[dpi]=$(toml_get "$t" dpi) || app_args[dpi]=""
	table_name_f=${table_name,,}; table_name_f=${table_name_f// /-}
	app_args[module_prop_name]=$(toml_get "$t" module-prop-name) || app_args[module_prop_name]="${table_name_f}-elohim"
	if [ "${app_args[arch]}" = both ]; then
		module_prop_name_b=${app_args[module_prop_name]}
		for arch in arm64-v8a arm-v7a; do
			app_args[table]="$table_name ($arch)"; app_args[arch]=$arch
			if [ "$arch" = arm64-v8a ]; then app_args[module_prop_name]="${module_prop_name_b}-arm64"; else app_args[module_prop_name]="${module_prop_name_b}-arm"; fi
			BUILD_ARGS+=("$(declare -p app_args)")
		done
	else
		app_args[table]=$table_name
		if [ "${app_args[arch]}" = arm64-v8a ]; then app_args[module_prop_name]="${app_args[module_prop_name]}-arm64"; elif [ "${app_args[arch]}" = arm-v7a ]; then app_args[module_prop_name]="${app_args[module_prop_name]}-arm"; fi
		BUILD_ARGS+=("$(declare -p app_args)")
	fi
done

# Phase 1: resolve/cache-check every stock APK before any patcher is launched.
for build_args in "${BUILD_ARGS[@]}"; do PREPARE_ONLY=true build_rv "$build_args" || abort "Stock APK preparation failed; patching was not started."; done

# Phase 2: patch sequentially in config order. Any failure stops the remaining apps.
for build_args in "${BUILD_ARGS[@]}"; do build_rv "$build_args" || abort "Patching failed; stopping the remaining builds."; done
_clean_tmp
if [ -z "$(ls -A1 "${BUILD_DIR}")" ]; then abort "All builds failed."; fi

log "\nInstall [MicroG-RE](https://github.com/MorpheApp/MicroG-RE/releases/latest) for non-root APKs"
log "Use [zygisk-detach](https://github.com/j-hc/zygisk-detach) to detach patched apps from Play Store"
log "$(cat "$TEMP_DIR"/*/changelog.md)"

SKIPPED=$(cat "$TEMP_DIR"/skipped 2>/dev/null || :)
if [ -n "$SKIPPED" ]; then
	log "\nSkipped:"
	log "$SKIPPED"
fi

pr "Done"
