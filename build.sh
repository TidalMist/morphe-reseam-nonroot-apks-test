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
python3 -c 'import tomllib' >/dev/null 2>&1 || abort "Python 3.11 or newer is required (the standard-library tomllib module is missing)."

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
DEF_PATCHES_SRC=$(toml_get "$main_config_t" patches-source) || DEF_PATCHES_SRC="ReVanced/revanced-patches"
DEF_CLI_SRC=$(toml_get "$main_config_t" cli-source) || DEF_CLI_SRC="ReVanced/revanced-cli"
DEF_RESEAM_CLI_SRC=$(toml_get "$main_config_t" reseam-cli-source) || DEF_RESEAM_CLI_SRC="Reseam/reseam"
DEF_RESEAM_CLI_VER=$(toml_get "$main_config_t" reseam-cli-version) || DEF_RESEAM_CLI_VER="latest"
DEF_RV_BRAND=$(toml_get "$main_config_t" rv-brand) || DEF_RV_BRAND="ReVanced"
mkdir -p "$TEMP_DIR" "$BUILD_DIR"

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

mkdir -p "${MODULE_TEMPLATE_DIR}/bin/arm64" "${MODULE_TEMPLATE_DIR}/bin/arm" "${MODULE_TEMPLATE_DIR}/bin/x86" "${MODULE_TEMPLATE_DIR}/bin/x64"
cmpr_release=$(gh_req "https://api.github.com/repos/j-hc/cmpr/releases/latest" -) || abort "Could not retrieve cmpr release metadata."
for cmpr_target in "arm64 cmpr-arm64-v8a" "arm cmpr-armeabi-v7a" "x86 cmpr-x86" "x64 cmpr-x86_64"; do
	read -r cmpr_arch cmpr_asset_name <<<"$cmpr_target"
	cmpr_asset=$(jq -ce --arg name "$cmpr_asset_name" '[.assets[]? | select(.name == $name)] | if length == 1 then .[0] else error("Expected one cmpr asset") end' <<<"$cmpr_release") ||
		abort "Could not find unique cmpr asset '$cmpr_asset_name'."
	cmpr_url=$(jq -er '.browser_download_url' <<<"$cmpr_asset") || abort "cmpr asset '$cmpr_asset_name' has no download URL."
	cmpr_digest=$(jq -r '.digest // empty' <<<"$cmpr_asset")
	gh_dl "${MODULE_TEMPLATE_DIR}/bin/${cmpr_arch}/cmpr" "$cmpr_url" "$cmpr_digest" ||
		abort "Could not download or validate cmpr asset '$cmpr_asset_name'."
done

idx=0
table_names=$(toml_get_table_names) || abort "could not read profile order from config"
mapfile -t config_tables <<< "$table_names"
for table_name in "${config_tables[@]}"; do
	if [ -z "$table_name" ]; then continue; fi
	t=$(toml_get_table "$table_name")
	enabled=$(toml_get "$t" enabled) || enabled=true
	vtf "$enabled" "enabled"
	if [ "$enabled" = false ]; then continue; fi
	if ((idx >= PARALLEL_JOBS)); then
		wait -n || abort "One or more build workers failed."
		idx=$((idx - 1))
	fi

	declare -A app_args=()
	patcher=$(toml_get "$t" patcher) || patcher=""
	patches_src=$(toml_get "$t" patches-source) || patches_src=$DEF_PATCHES_SRC
	patches_ver=$(toml_get "$t" patches-version) || patches_ver=$DEF_PATCHES_VER
	reseam_bundles_json=$(jq -c --arg fallback "$patches_src" 'if has("reseam-bundles") then .["reseam-bundles"] else [$fallback] end' <<<"$t")
	patch_format=$(detect_patch_format "$reseam_bundles_json" "$patches_ver") ||
		abort "could not detect patch format for '$table_name'"
	case "$patch_format" in
		reseam) detected_patcher=reseam ;;
		rvp|mpp) detected_patcher=revanced-morphe ;;
		*) abort "unsupported patch format '$patch_format' for '$table_name'" ;;
	esac
	if [ -n "$patcher" ] && [ "$patcher" != "$detected_patcher" ]; then
		abort "patcher='$patcher' conflicts with detected .$patch_format assets for '$table_name'"
	fi
	patcher=$detected_patcher
	if [ "$patcher" = reseam ]; then
		cli_src=$(toml_get "$t" reseam-cli-source) || cli_src=$DEF_RESEAM_CLI_SRC
		cli_ver=$(toml_get "$t" reseam-cli-version) || cli_ver=$DEF_RESEAM_CLI_VER
		jq -e 'type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))' <<<"$reseam_bundles_json" >/dev/null ||
			abort "reseam-bundles must be a non-empty array of owner/repository strings for '$table_name'"
		reseam_index_url=$(toml_get "$t" reseam-index-url) || reseam_index_url=$(toml_get "$main_config_t" reseam-index-url) || reseam_index_url=""
		if ! PREBUILTS="$(get_reseam_prebuilts "$cli_src" "$cli_ver" "$reseam_bundles_json" "$patches_ver" "$reseam_index_url")"; then
			abort "Could not get Reseam CLI and bundle assets for '$table_name'; refusing to publish an incomplete build."
		fi
		read -r cli_jar cli_tag reseam_meta_file <<<"$PREBUILTS"
		patches_jar=$(jq -r '.bundles[0].path' "$reseam_meta_file")
		app_args[patches_src]=$patches_src
		app_args[patches_tag]=$patches_ver
		app_args[reseam_meta_file]=$reseam_meta_file
		app_args[reseam_args]=$(jq -c '.["reseam-args"] // []' <<<"$t")
		app_args[reseam_options_file]=$(toml_get "$t" reseam-options-file) || app_args[reseam_options_file]=""
		jq -e '(.["reseam-args"] // []) | (type == "array" and all(.[]; type == "string"))' <<<"$t" >/dev/null ||
			abort "reseam-args must be an array of strings for '$table_name'"
		jq -e 'all(.[]; (split("=")[0]) as $flag | [ "--bundle", "--trust", "--output", "--output-dir", "--key", "--cert", "--keystore", "--keystore-password", "--split", "--abi" ] | index($flag) == null)' <<<"${app_args[reseam_args]}" >/dev/null ||
			abort "reseam-args for '$table_name' must not override builder-managed bundle, trust, output, signing or ABI flags"
		if [ -n "${app_args[reseam_options_file]}" ] && [ ! -f "${app_args[reseam_options_file]}" ]; then
			abort "Reseam options file not found for '$table_name': ${app_args[reseam_options_file]}"
		fi
	else
		if [ "$patch_format" = mpp ]; then
			cli_src=$(toml_get "$t" cli-source) || cli_src="MorpheApp/morphe-cli"
		else
			cli_src=$(toml_get "$t" cli-source) || cli_src=$DEF_CLI_SRC
		fi
		cli_ver=$(toml_get "$t" cli-version) || cli_ver=$DEF_CLI_VER
		profile_remove_rv_integrations_checks=$(toml_get "$t" remove-rv-integrations-checks) || profile_remove_rv_integrations_checks=$REMOVE_RV_INTEGRATIONS_CHECKS
		vtf "$profile_remove_rv_integrations_checks" "remove-rv-integrations-checks"
		if ! PREBUILTS="$(REMOVE_RV_INTEGRATIONS_CHECKS="$profile_remove_rv_integrations_checks" get_prebuilts "$cli_src" "$cli_ver" "$patches_src" "$patches_ver" "$patch_format")"; then
			abort "Could not get prebuilts for '$table_name'; refusing to publish an incomplete build."
		fi
		read -r patches_jar cli_jar <<<"$PREBUILTS"
	fi
	app_args[patcher]=$patcher
	app_args[cli]=$cli_jar
	app_args[ptjar]=$patches_jar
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
	app_args[output_package_name]=$(toml_get "$t" output-package-name) || app_args[output_package_name]=""
	app_args[table]=$table_name
	app_args[build_mode]=$(toml_get "$t" build-mode) && {
		if ! isoneof "${app_args[build_mode]}" both apk module; then
			abort "ERROR: build-mode '${app_args[build_mode]}' is not a valid option for '${table_name}': only 'both', 'apk' or 'module' is allowed"
		fi
	} || app_args[build_mode]=apk
	app_args[include_stock]=$(toml_get "$t" include-stock) && {
		if ! isoneof "${app_args[include_stock]}" disable merged split; then
			abort "ERROR: include-stock '${app_args[include_stock]}' is not a valid option for '${table_name}': only 'disable', 'merged' or 'split' is allowed"
		fi
	} || app_args[include_stock]=merged

	for dl_from in "${DL_SRCS[@]}"; do
		if [ "$dl_from" = archive ] && jq -e 'has("archive-dlurl")' <<<"$t" >/dev/null; then
			jq -e '.["archive-dlurl"] | (type == "string" or (type == "array" and length > 0 and all(.[]; type == "string" and length > 0)))' <<<"$t" >/dev/null ||
				abort "archive-dlurl must be a URL string or a non-empty array of URL strings for '$table_name'"
			mapfile -t archive_urls < <(jq -r '.["archive-dlurl"] | if type == "array" then .[] else . end' <<<"$t")
			for i in "${!archive_urls[@]}"; do
				archive_urls[i]=${archive_urls[i]%/}
				archive_urls[i]=${archive_urls[i]%download}
				archive_urls[i]=${archive_urls[i]%/}
			done
			app_args[archive_dlurl]=$(printf '%s\n' "${archive_urls[@]}")
			app_args[dl_from]=archive
		elif app_args[${dl_from}_dlurl]=$(toml_get "$t" "${dl_from}-dlurl"); then
			app_args[${dl_from}_dlurl]=${app_args[${dl_from}_dlurl]%/}
			app_args[${dl_from}_dlurl]=${app_args[${dl_from}_dlurl]%download}
			app_args[${dl_from}_dlurl]=${app_args[${dl_from}_dlurl]%/}
			app_args[dl_from]=${dl_from}
		else
			app_args[${dl_from}_dlurl]=""
		fi
	done
	if [ -z "${app_args[dl_from]-}" ]; then abort "ERROR: no 'dlurl' option was set for '$table_name'. (${DL_SRCS[*]})"; fi
	app_args[arch]=$(toml_get "$t" arch) || app_args[arch]="all"
	app_args[arch_group]=${app_args[arch]}
	if ! isoneof "${app_args[arch]}" "both" "all" "arm64-v8a" "arm-v7a" "x86_64" "x86"; then
		abort "wrong arch '${app_args[arch]}' for '$table_name'"
	fi

	app_args[pkg_name]=$(toml_get "$t" pkg-name) || app_args[pkg_name]=""
	app_args[dpi]=$(toml_get "$t" dpi) || app_args[dpi]=""
	table_name_f=${table_name,,}
	table_name_f=${table_name_f// /-}
	app_args[module_prop_name]=$(toml_get "$t" module-prop-name) || app_args[module_prop_name]="${table_name_f}-jhc"

	if [ "${app_args[arch]}" = both ]; then
		app_args[table]="$table_name (arm64-v8a)"
		app_args[arch]="arm64-v8a"
		module_prop_name_b=${app_args[module_prop_name]}
		app_args[module_prop_name]="${module_prop_name_b}-arm64"
		idx=$((idx + 1))
		build_rv "$(declare -p app_args)" &
		last_build_pid=$!
		app_args[table]="$table_name (arm-v7a)"
		app_args[arch]="arm-v7a"
		app_args[module_prop_name]="${module_prop_name_b}-arm"
		if ((idx >= PARALLEL_JOBS)); then
			wait -n
			idx=$((idx - 1))
		fi
		idx=$((idx + 1))
		build_rv "$(declare -p app_args)" &
		last_build_pid=$!
	else
		if [ "${app_args[arch]}" = "arm64-v8a" ]; then
			app_args[module_prop_name]="${app_args[module_prop_name]}-arm64"
		elif [ "${app_args[arch]}" = "arm-v7a" ]; then
			app_args[module_prop_name]="${app_args[module_prop_name]}-arm"
		fi
		idx=$((idx + 1))
		build_rv "$(declare -p app_args)" &
		last_build_pid=$!
	fi
done
if [ -n "${last_build_pid-}" ]; then
	wait "$last_build_pid" || abort "One or more build workers failed."
fi
_clean_tmp
if [ -z "$(ls -A1 "${BUILD_DIR}")" ]; then abort "All builds failed."; fi

log "\nInstall [Microg](https://github.com/MorpheApp/MicroG-RE/) for non-root YouTube and YT Music APKs"
log "Use [zygisk-detach](https://github.com/j-hc/zygisk-detach) to detach YouTube and YT Music modules from Play Store"
log "\n[revanced-magisk-module](https://github.com/j-hc/revanced-magisk-module)\n"
log "$(cat "$TEMP_DIR"/*/changelog.md)"

SKIPPED=$(cat "$TEMP_DIR"/skipped 2>/dev/null || :)
if [ -n "$SKIPPED" ]; then
	log "\nSkipped:"
	log "$SKIPPED"
fi

pr "Done"
