#!/usr/bin/env bash

MODULE_TEMPLATE_DIR="module"
CWD=$(pwd)
TEMP_DIR="temp"
BIN_DIR="bin"
BUILD_DIR="build"
DL_SRCS=("direct" "archive" "apkmirror")

if [ "${GH_TOKEN-}" ]; then
	GH_HEADER="Authorization: token ${GH_TOKEN}"
elif [ "${GITHUB_TOKEN-}" ]; then
	GH_HEADER="Authorization: token ${GITHUB_TOKEN}"
else
	GH_HEADER=
fi
if [ "${GH_REPO-}" ]; then GITHUB_REPOSITORY="${GH_REPO}"; fi
NEXT_VER_CODE=${NEXT_VER_CODE:-$(date +'%Y%m%d')}
OS=$(uname -o)

toml_prep() {
	if [ ! -f "$1" ]; then return 1; fi
	__TOML_SOURCE__=$1
	__TOML_FORMAT__=${1##*.}
	if [ "$__TOML_FORMAT__" == toml ]; then
		__TOML__=$($TOML --output json --file "$1" .)
	elif [ "$__TOML_FORMAT__" == json ]; then
		__TOML__=$(cat "$1")
	else abort "config extension not supported"; fi
}
toml_get_table_names() {
	python3 - "$__TOML_SOURCE__" "$__TOML_FORMAT__" <<'PY'
import json
import sys
from pathlib import Path

source, source_format = sys.argv[1:3]
if source_format == "toml":
    import tomllib
    with Path(source).open("rb") as config_file:
        document = tomllib.load(config_file)
elif source_format == "json":
    with Path(source).open("r", encoding="utf-8") as config_file:
        document = json.load(config_file)
else:
    raise SystemExit(f"Unsupported config format: {source_format}")

for name, value in document.items():
    if isinstance(value, dict):
        print(name)
PY
}

toml_filter_profiles() {
	python3 - "$__TOML_SOURCE__" "$__TOML_FORMAT__" "$@" <<'PY'
import json
import sys
from pathlib import Path

source, source_format = sys.argv[1:3]
if source_format == "toml":
    import tomllib
    with Path(source).open("rb") as config_file:
        document = tomllib.load(config_file)
elif source_format == "json":
    with Path(source).open("r", encoding="utf-8") as config_file:
        document = json.load(config_file)
else:
    raise SystemExit(f"Unsupported config format: {source_format}")

selected_profiles = set(sys.argv[3:])
filtered = {
    name: value
    for name, value in document.items()
    if not isinstance(value, dict) or name in selected_profiles
}
json.dump(filtered, sys.stdout, ensure_ascii=False, separators=(",", ":"))
print()
PY
}
toml_get_table_main() { jq -r -e 'to_entries | map(select(.value | type != "object")) | from_entries' <<<"$__TOML__"; }
toml_get_table() { jq -r -e ".\"${1}\"" <<<"$__TOML__"; }
toml_get() {
	local op quote_placeholder=$'\001'
	op=$(jq -r ".\"${2}\" | values" <<<"$1")
	if [ "$op" ]; then
		op="${op#"${op%%[![:space:]]*}"}"
		op="${op%"${op##*[![:space:]]}"}"
		op=${op//\\\'/$quote_placeholder}
		op=${op//"''"/$quote_placeholder}
		op=${op//"'"/'"'}
		op=${op//$quote_placeholder/$'\''}
		echo "$op"
	else return 1; fi
}

pr() { echo -e "\033[0;32m[+] ${1}\033[0m"; }
epr() {
	echo >&2 -e "\033[0;31m[-] ${1}\033[0m"
	if [ "${GITHUB_REPOSITORY-}" ]; then echo >&2 -e "::error::utils.sh [-] ${1}\n"; fi
}
wpr() {
	echo >&2 -e "\033[0;33m[!] ${1}\033[0m"
	if [ "${GITHUB_REPOSITORY-}" ]; then echo >&2 -e "::warning::utils.sh [!] ${1}\n"; fi
}

_clean_tmp() {
	rm -rf ./${TEMP_DIR}/*tmp.* ./${TEMP_DIR}/*tmp_* ./${TEMP_DIR}/*/*tmp.* ./${TEMP_DIR}/*-temporary-files ./*-temporary-files
}

abort() {
	epr "ABORT: ${1-}"
	_clean_tmp
	trap - SIGTERM SIGINT EXIT
	kill -9 -- -$$ 2>/dev/null
	exit 1
}
java() {
	if [ "${JAVA_HOME_21_X64-}" ]; then
		env -i JAVA_HOME="$JAVA_HOME_21_X64" "$JAVA_HOME_21_X64"/bin/java --enable-native-access=ALL-UNNAMED "$@"
	else
		env -i java --enable-native-access=ALL-UNNAMED "$@"
	fi
}

get_prebuilts() {
	local cli_src=$1 cli_ver=$2 patches_src=$3 patches_ver=$4 patches_ext=${5:?patch bundle extension is required}
	pr "Getting prebuilts (${patches_src%/*})" >&2
	local cl_dir=${patches_src%/*}
	cl_dir=${TEMP_DIR}/${cl_dir,,}-rv
	mkdir -p "$cl_dir"

	for src_ver in "Patches $patches_src $patches_ver" "CLI $cli_src $cli_ver"; do
		set -- $src_ver
		local kind=$1 src=$2 ver=${3-}
		local dir=${src%/*}
		dir=${TEMP_DIR}/${dir,,}-rv
		mkdir -p "$dir"

		local release_url="https://api.github.com/repos/${src}/releases"
		local response release_tag asset_matches asset name url file staged_file marker digest
		if [ "$ver" = "dev" ]; then
			response=$(gh_req "$release_url" -) || return 1
			ver=$(jq -er '[.[].tag_name | strings] | join("\n")' <<<"$response" | get_highest_ver) || return 1
			response=$(gh_req "$release_url/tags/${ver#v}" -) || return 1
		elif [ "$ver" = "latest" ]; then
			response=$(gh_req "$release_url/latest" -) || return 1
		else
			response=$(gh_req "$release_url/tags/${ver#v}" -) || return 1
		fi
		release_tag=$(jq -er '.tag_name | strings' <<<"$response") || return 1

		if [ "$kind" = "Patches" ]; then
			asset_matches=$(jq -ce --arg ext ".${patches_ext}" '[.assets[]? | select(.name | endswith($ext))]' <<<"$response") || return 1
			if [ "$(jq 'length' <<<"$asset_matches")" -ne 1 ]; then
				epr "The selected release for '$src@$release_tag' must contain exactly one .${patches_ext} patch bundle."
				return 1
			fi
		elif [ "$kind" = "CLI" ]; then
			asset_matches=$(jq -ce '[.assets[]? | select(.name | endswith(".jar"))]' <<<"$response") || return 1
			if [ "$(jq 'length' <<<"$asset_matches")" -gt 1 ]; then
				local all_jars
				all_jars=$(jq -c '[.[] | select(.name | endswith("-all.jar"))]' <<<"$asset_matches") || return 1
				if [ "$(jq 'length' <<<"$all_jars")" -eq 1 ]; then
					asset_matches=$all_jars
				else
					epr "The selected CLI release for '$src@$release_tag' has multiple JAR assets and no unique -all.jar; refusing to choose arbitrarily."
					return 1
				fi
			fi
			if [ "$(jq 'length' <<<"$asset_matches")" -eq 0 ]; then
				epr "No CLI JAR asset was found in the selected release for '$src@$release_tag'."
				return 1
			fi
		else
			abort unreachable
		fi

		asset=$(jq -c '.[0]' <<<"$asset_matches") || return 1
		name=$(jq -er '.name | strings' <<<"$asset") || return 1
		url=$(jq -er '.browser_download_url // .url | strings' <<<"$asset") || return 1
		digest=$(jq -r '.digest // empty' <<<"$asset")
		# The integrations-checks patch rewrites the downloaded patch bundle in-place,
		# so its upstream digest is only applicable when that transformation is disabled.
		if [ "$kind" = "Patches" ] && [ "$REMOVE_RV_INTEGRATIONS_CHECKS" = "true" ]; then digest=""; fi
		file="${dir}/${name}"
		gh_dl "$file" "$url" "$digest" >&2 || return 1

		if [ "$kind" = "Patches" ]; then
			marker="Patches: ${src}/${name}  "
			if ! grep -Fqx "$marker" "${cl_dir}/changelog.md" 2>/dev/null; then
				printf '%s\n' "$marker" >>"${cl_dir}/changelog.md"
			fi
			marker="[Changelog](https://github.com/${src}/releases/tag/${release_tag})"
			if ! grep -Fqx "$marker" "${cl_dir}/changelog.md" 2>/dev/null; then
				printf '%s\n\n' "$marker" >>"${cl_dir}/changelog.md"
			fi
			if [ "$REMOVE_RV_INTEGRATIONS_CHECKS" = "true" ]; then
				local extensions_ext
				extensions_ext=$(unzip -l "${file}" "extensions/shared.*" | grep -o "shared\..*") || return 1
				extensions_ext="${extensions_ext#*.}"
				staged_file="${file}.tmp.$$"
				rm -f "$staged_file"
				(
					mkdir -p "${file}-zip" || return 1
					unzip -qo "${file}" -d "${file}-zip" || return 1
					java -cp "${BIN_DIR}/paccer.jar:${BIN_DIR}/dexlib2.jar" com.jhc.Main "${file}-zip/extensions/shared.${extensions_ext}" "${file}-zip/extensions/shared-patched.${extensions_ext}" || return 1
					mv -f "${file}-zip/extensions/shared-patched.${extensions_ext}" "${file}-zip/extensions/shared.${extensions_ext}" || return 1
					cd "${file}-zip" || abort
					zip -0rq "${CWD}/${staged_file}" . || return 1
				) >&2 || {
					rm -rf "${file}-zip"
					rm -f "$staged_file"
					return 1
				}
				mv -f "$staged_file" "$file" || {
					rm -rf "${file}-zip"
					rm -f "$staged_file"
					return 1
				}
				_write_download_digest "$file" || return 1
				rm -rf "${file}-zip"
			fi
		else
			marker="CLI: ${src}/${name}  "
			if ! grep -Fqx "$marker" "${cl_dir}/changelog.md" 2>/dev/null; then
				printf '%s\n' "$marker" >>"${cl_dir}/changelog.md"
			fi
		fi
		echo -n "$file "
	done
	echo
}



set_prebuilts() {
	APKSIGNER="${BIN_DIR}/apksigner.jar"
	local arch
	arch=$(uname -m)
	if [ "$arch" = aarch64 ]; then arch=arm64; elif [ "${arch:0:5}" = "armv7" ]; then arch=arm; fi
	HTMLQ="${BIN_DIR}/htmlq/htmlq-${arch}"
	AAPT2="${BIN_DIR}/aapt2/aapt2-${arch}"
	TOML="${BIN_DIR}/toml/tq-${arch}"
}

config_update() {
	if [ ! -f build.md ]; then abort "build.md not available"; fi
	declare -A sources
	: >"$TEMP_DIR"/skipped
	local upped=()
	local prcfg=false
	local table_names
	table_names=$(toml_get_table_names) || abort "config_update: could not read profile order from config"
	local -a config_tables=()
	mapfile -t config_tables <<< "$table_names"
	for table_name in "${config_tables[@]}"; do
		if [ -z "$table_name" ]; then continue; fi
		t=$(toml_get_table "$table_name")
		enabled=$(toml_get "$t" enabled) || enabled=true
		if [ "$enabled" = "false" ]; then continue; fi
		PATCHER=$(toml_get "$t" patcher) || PATCHER=""
		PATCHES_SRC=$(toml_get "$t" patches-source) || PATCHES_SRC=$DEF_PATCHES_SRC
		PATCHES_VER=$(toml_get "$t" patches-version) || PATCHES_VER=$DEF_PATCHES_VER
		RESEAM_SOURCES_JSON=$(jq -c --arg fallback "$PATCHES_SRC" 'if has("reseam-bundles") then .["reseam-bundles"] else [$fallback] end' <<<"$t") ||
			abort "config_update error: invalid reseam-bundles"
		PATCH_FORMAT=$(detect_patch_format "$RESEAM_SOURCES_JSON" "$PATCHES_VER") ||
			abort "config_update error: could not detect patch format for '$table_name'"
		case "$PATCH_FORMAT" in
			reseam) DETECTED_PATCHER=reseam ;;
			rvp|mpp) DETECTED_PATCHER=revanced-morphe ;;
			*) abort "config_update error: unsupported patch format '$PATCH_FORMAT'" ;;
		esac
		if [ -n "$PATCHER" ] && [ "$PATCHER" != "$DETECTED_PATCHER" ]; then
			abort "config_update error: patcher='$PATCHER' conflicts with detected .$PATCH_FORMAT assets in '$table_name'"
		fi
		PATCHER=$DETECTED_PATCHER
		local source_key="$PATCHES_SRC/$PATCHES_VER/$PATCH_FORMAT"
		if [ "$PATCHER" = reseam ]; then
			local cli_src cli_ver cli_rel cli_release cli_tag cli_marker reseam_key
			local reseam_sources_json reseam_source source_release source_tag source_url source_marker update_needed
			cli_src=$(toml_get "$t" reseam-cli-source) || cli_src=$DEF_RESEAM_CLI_SRC
			cli_ver=$(toml_get "$t" reseam-cli-version) || cli_ver=$DEF_RESEAM_CLI_VER
			reseam_sources_json=$RESEAM_SOURCES_JSON
			jq -e 'type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))' <<<"$reseam_sources_json" >/dev/null ||
				abort "config_update error: reseam-bundles must be a non-empty array of owner/repository strings"
			local index_override
			index_override=$(toml_get "$t" reseam-index-url) || index_override=$(toml_get "$main_config_t" reseam-index-url) || index_override=""
			if [ -n "$index_override" ] && [[ "$index_override" != https://* ]]; then
				abort "config_update error: reseam-index-url must use HTTPS"
			fi
			reseam_key="$reseam_sources_json|$PATCHES_VER|$cli_src/$cli_ver"
			if [[ -v sources["$reseam_key"] ]]; then
				if [ "${sources["$reseam_key"]}" = 1 ]; then upped+=("$table_name"); fi
			else
				sources["$reseam_key"]=0
				update_needed=false
				while IFS= read -r reseam_source; do
					[ -n "$reseam_source" ] || continue
					source_url="https://api.github.com/repos/$reseam_source/releases"
					if [ "$PATCHES_VER" = "dev" ]; then
						source_release=$(gh_req "$source_url" - | jq -e -r '.[0]') || abort "config_update error: could not read releases for $reseam_source"
					elif [ "$PATCHES_VER" = "latest" ]; then
						source_release=$(gh_req "$source_url/latest" -) || abort "config_update error: could not read latest release for $reseam_source"
					else
						source_release=$(gh_req "$source_url/tags/${PATCHES_VER#v}" -) || abort "config_update error: could not read $reseam_source tag $PATCHES_VER"
					fi
					source_tag=$(jq -e -r '.tag_name | strings' <<<"$source_release") || abort "config_update error: no Reseam release tag for $reseam_source"
					jq -e '[.assets[]? | select(.name | endswith(".reseam"))] | length > 0' <<<"$source_release" >/dev/null ||
						abort "config_update error: expected at least one .reseam asset in $reseam_source@$source_tag"
					if [ -z "$index_override" ]; then
						local index_asset_count
						index_asset_count=$(jq '[.assets[]? | select(.name == "patches.json")] | length' <<<"$source_release")
						if [ "$index_asset_count" -ne 1 ] && [ "$reseam_source" != "Reseam/patches" ]; then
							abort "config_update error: $reseam_source@$source_tag must provide one patches.json asset or configure reseam-index-url"
						fi
					fi
					source_marker="Reseam patches: ${reseam_source}@${source_tag}"
					if ! grep -Fqx "$source_marker" build.md; then update_needed=true; fi
				done < <(jq -r '.[]' <<<"$reseam_sources_json")

				cli_rel="https://api.github.com/repos/${cli_src}/releases"
				if [ "$cli_ver" = "dev" ]; then
					cli_release=$(gh_req "$cli_rel" - | jq -e -r '.[0]') || continue
				elif [ "$cli_ver" = "latest" ]; then
					cli_release=$(gh_req "$cli_rel/latest" -) || continue
				else
					cli_release=$(gh_req "$cli_rel/tags/${cli_ver#v}" -) || continue
				fi
				cli_tag=$(jq -e -r '.tag_name | strings' <<<"$cli_release") || abort "config_update error: No Reseam CLI release tag"
				jq -e '[.assets[]? | select(.name == "reseam-linux-x64")] | length == 1' <<<"$cli_release" >/dev/null ||
					abort "config_update error: Reseam CLI release has no unique Linux x64 binary"
				cli_marker="CLI: Reseam ${cli_tag#v}"
				if ! grep -Fqx "$cli_marker" build.md; then update_needed=true; fi
				if [ "$update_needed" = true ]; then
					sources["$reseam_key"]=1
					prcfg=true
					upped+=("$table_name")
				else
					echo "$reseam_sources_json / $cli_marker" >>"$TEMP_DIR/skipped"
				fi
			fi
			continue
		fi
		if [[ -v sources["$source_key"] ]]; then
			if [ "${sources["$source_key"]}" = 1 ]; then upped+=("$table_name"); fi
		else
			sources["$source_key"]=0
			local rv_rel="https://api.github.com/repos/${PATCHES_SRC}/releases"
			if [ "$PATCHES_VER" = "dev" ]; then
				last_patches=$(gh_req "$rv_rel" - | jq -e -r '.[0]') || continue
			elif [ "$PATCHES_VER" = "latest" ]; then
				last_patches=$(gh_req "$rv_rel/latest" -) || continue
			else
				last_patches=$(gh_req "$rv_rel/tags/${PATCHES_VER}" -) || continue
			fi
			tag_name=$(jq -e -r '.tag_name' <<<"$last_patches") || abort "config_update error: No tag name"
			if ! last_patches=$(jq -e -r --arg ext ".$PATCH_FORMAT" '[.assets[]? | select(.name | endswith($ext))] | if length == 1 then .[0].name else error("Expected exactly one .$PATCH_FORMAT patch bundle") end' <<<"$last_patches"); then
				abort "config_update error: selected release for '$PATCHES_SRC' does not contain exactly one .$PATCH_FORMAT asset"
			fi
			if [ "$last_patches" ]; then
				local name_ext="${last_patches##*.}"
				last_patches="patches-${tag_name#v}.${name_ext}"
				if ! OP=$(grep -m1 "^Patches: ${PATCHES_SRC}/${last_patches}" build.md); then
					sources["$source_key"]=1
					prcfg=true
					upped+=("$table_name")
				else
					echo "$OP" >>"$TEMP_DIR"/skipped
				fi
			fi
		fi
	done
	if [ "$prcfg" = true ]; then
		toml_filter_profiles "${upped[@]}"
	fi
}
# Validate a downloaded or cached artifact before it is reused.
# The expected path (not the temporary filename) determines the artifact type.
_validate_download_file() {
	local file=$1 expected_path=${2:-$1} ext magic
	[ -s "$file" ] || return 1
	ext=${expected_path##*.}
	ext=${ext,,}
	case "$ext" in
		apk|zip|rvp|mpp)
			unzip -tqq "$file" >/dev/null 2>&1 || return 1
			;;
		apkm)
			_validate_apkm_bundle "$file" || return 1
			;;
		jar)
			unzip -tqq "$file" >/dev/null 2>&1 || return 1
			unzip -Z1 "$file" 2>/dev/null | grep -Eq 'META-INF/MANIFEST.MF|[.]class' || return 1
			;;
		json)
			jq -e 'type == "object" or type == "array"' "$file" >/dev/null 2>&1 || return 1
			;;
		cmpr|aapt2-*|htmlq-*|tq-*|reseam-*linux-x64)
			magic=$(head -c 4 "$file" 2>/dev/null | od -An -tx1 | tr -d ' \n')
			[ "$magic" = "7f454c46" ] || return 1
			;;
		*)
			if head -c 512 "$file" 2>/dev/null | LC_ALL=C grep -Eiq '^[[:space:]]*<(html|!doctype html)|cloudflare ray id'; then return 1; fi
			;;
	esac
	if [ "$file" = "$expected_path" ] && [ -s "${expected_path}.sha256" ]; then
		local expected_sha actual_sha
		expected_sha=$(awk 'NR == 1 {print $1}' "${expected_path}.sha256")
		actual_sha=$(sha256sum "$file" | awk '{print $1}') || return 1
		[ "${expected_sha,,}" = "${actual_sha,,}" ] || return 1
	fi
}

_write_download_digest() {
	local file=$1 sidecar="${1}.sha256" temp
	temp=$(mktemp "${sidecar}.tmp.XXXXXX") || return 1
	if ! sha256sum "$file" | awk '{print $1}' >"$temp" || ! mv -f "$temp" "$sidecar"; then
		rm -f "$temp"
		return 1
	fi
}

_req() (
	local ip="$1" op="$2"
	shift 2
	local dlp lock_fd attempt
	if [ "$op" = "-" ]; then
		curl -L -c "$TEMP_DIR/cookie.txt" -b "$TEMP_DIR/cookie.txt" --connect-timeout 10 --retry 1 --fail -s -S "$@" "$ip" -o - || {
			epr "Request failed: $ip"
			return 1
		}
		return 0
	fi
	mkdir -p "$(dirname "$op")" || return 1
	exec {lock_fd}>"$op.lock" || return 1
	flock "$lock_fd" || return 1
	if _validate_download_file "$op" "$op"; then
		_write_download_digest "$op" || return 1
		return 0
	fi
	if [ -e "$op" ]; then
		wpr "Cached file failed validation; removing and downloading again: $op"
		rm -f "$op"
	fi
	for attempt in 1 2; do
		dlp=$(mktemp "$(dirname "$op")/.$(basename "$op").part.XXXXXX") || return 1
		if ! curl -L -c "$TEMP_DIR/cookie.txt" -b "$TEMP_DIR/cookie.txt" --connect-timeout 10 --retry 1 --fail -s -S "$@" "$ip" -o "$dlp"; then
			epr "Request failed: $ip"
			rm -f "$dlp"
			[ "$attempt" -eq 1 ] && continue
			return 1
		fi
		if ! _validate_download_file "$dlp" "$op"; then
			epr "Downloaded file failed validation; retrying once: $ip"
			rm -f "$dlp"
			[ "$attempt" -eq 1 ] && continue
			return 1
		fi
		mv -f "$dlp" "$op" || { rm -f "$dlp"; return 1; }
		_write_download_digest "$op" || return 1
		return 0
	done
	return 1
)
req() {
	_req "$1" "$2" \
		-H "User-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" \
		-H "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,*/*;q=0.8" \
		-H "Accept-Language: en-US,en;q=0.9"
}

# APKMirror may challenge GitHub-hosted runners. Use FlareSolverr only after a
# normal request fails; keep the rest of the download pipeline unchanged.

_apkmirror_flaresolverr_get() {
	local url=$1 endpoint response status html cookies user_agent
	endpoint=${APKMIRROR_FLARESOLVERR_URL:-http://127.0.0.1:8191/v1}
	command -v jq >/dev/null 2>&1 || {
		wpr "jq is required for the APKMirror Cloudflare fallback."
		return 1
	}
	response=$(curl --connect-timeout 5 --max-time 90 -fsS -X POST "$endpoint" \
		-H "Content-Type: application/json" \
		--data "$(jq -nc --arg url "$url" '{cmd:"request.get",url:$url,maxTimeout:60000}')" 2>/dev/null) || {
		wpr "FlareSolverr request failed for: $url"
		return 1
	}
	status=$(jq -r '.status // empty' <<<"$response")
	if [ "$status" != "ok" ]; then
		wpr "FlareSolverr could not solve APKMirror request (status: ${status:-unknown})."
		return 1
	fi
	html=$(jq -r '.solution.response // empty' <<<"$response")
	if [ -z "$html" ]; then
		wpr "FlareSolverr returned an empty response for: $url"
		return 1
	fi
	local session_dir=${TEMP_DIR:-/tmp}
	mkdir -p "$session_dir"
	jq -r '[.solution.cookies[]? | select((.domain // "") as $d | ($d == "apkmirror.com" or $d == ".apkmirror.com" or ($d | endswith(".apkmirror.com")))) | "\(.name)=\(.value)"] | join("; ")' <<<"$response" > "$session_dir/apkmirror-cookies.txt"
	jq -r '.solution.userAgent // empty' <<<"$response" > "$session_dir/apkmirror-user-agent.txt"
	APKMIRROR_RESPONSE=$html
}

# CloudflareBypassForScraping is the second browser-based fallback.
# Its current /html response exposes only a cookie count in headers, so obtain
# the actual cookie values and matching user-agent from its /cookies endpoint.
_apkmirror_cloudflarebypass_get() {
	local url=$1 endpoint cookies_endpoint html cookie_response cookies user_agent
	local session_dir=${TEMP_DIR:-/tmp}
	endpoint=${APKMIRROR_CFB_URL:-http://127.0.0.1:8000/html}
	cookies_endpoint=${APKMIRROR_CFB_COOKIES_URL:-"${endpoint%/html}/cookies"}
	command -v jq >/dev/null 2>&1 || {
		wpr "jq is required for the APKMirror CloudflareBypass fallback."
		return 1
	}
	html=$(curl --connect-timeout 5 --max-time 180 -fsSG \
		--data-urlencode "url=$url" "$endpoint" 2>/dev/null) || {
		wpr "CloudflareBypassForScraping could not fetch: $url"
		return 1
	}
	[ -n "$html" ] || return 1
	cookie_response=$(curl --connect-timeout 5 --max-time 180 -fsSG \
		--data-urlencode "url=$url" "$cookies_endpoint" 2>/dev/null) || cookie_response=""
	cookies=$(jq -r '(.cookies // {}) | to_entries | map("\(.key)=\(.value)") | join("; ")' <<<"$cookie_response" 2>/dev/null)
	user_agent=$(jq -r '.user_agent // empty' <<<"$cookie_response" 2>/dev/null)
	mkdir -p "$session_dir"
	printf '%s' "$cookies" > "$session_dir/apkmirror-cookies.txt"
	printf '%s' "$user_agent" > "$session_dir/apkmirror-user-agent.txt"
	APKMIRROR_RESPONSE=$html
}

apkmirror_req() {
	local url=$1 output=$2 response tmp cookie_header="" user_agent=""
	local session_dir=${TEMP_DIR:-/tmp}
	[ -f "$session_dir/apkmirror-cookies.txt" ] && cookie_header=$(cat "$session_dir/apkmirror-cookies.txt")
	[ -f "$session_dir/apkmirror-user-agent.txt" ] && user_agent=$(cat "$session_dir/apkmirror-user-agent.txt")
	if [ -n "$cookie_header" ]; then
		response=$(_req "$url" - \
			-H "User-Agent: ${user_agent:-Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36}" \
			-H "Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8" \
			-H "Accept-Language: en-US,en;q=0.9" \
			-H "Cookie: $cookie_header" 2>/dev/null) || response=""
	else
		response=$(req "$url" - 2>/dev/null) || response=""
	fi
	if [ -z "$response" ]; then
		wpr "Direct APKMirror request failed; trying FlareSolverr: $url"
		if _apkmirror_flaresolverr_get "$url"; then
			response=$APKMIRROR_RESPONSE
		else
			wpr "FlareSolverr failed; trying CloudflareBypassForScraping: $url"
			if ! _apkmirror_cloudflarebypass_get "$url"; then
				epr "All APKMirror request methods failed for: $url"
				return 1
			fi
			response=$APKMIRROR_RESPONSE
		fi
	fi
	if [ "$output" = "-" ]; then
		printf '%s\n' "$response"
		return 0
	fi
	tmp="$(dirname "$output")/tmp.$(basename "$output").$$"
	if ! printf '%s' "$response" > "$tmp"; then
		rm -f "$tmp"
		return 1
	fi
	mv -f "$tmp" "$output"
}

apkmirror_download() {
	local url=$1 output=$2 referer=${3:-https://www.apkmirror.com/}
	local session_dir=${TEMP_DIR:-/tmp} attempt cookie_header user_agent request_ok
	(
		flock 9 || exit 1
		if [ -s "$output" ] && _validate_download_file "$output" "$output"; then _write_download_digest "$output"; exit 0; fi
		for attempt in 1 2; do
			cookie_header=""
			user_agent=""
			[ -f "$session_dir/apkmirror-cookies.txt" ] && cookie_header=$(cat "$session_dir/apkmirror-cookies.txt")
			[ -f "$session_dir/apkmirror-user-agent.txt" ] && user_agent=$(cat "$session_dir/apkmirror-user-agent.txt")
			case "$url" in
				https://apkmirror.com/*|https://*.apkmirror.com/*) ;;
				*) cookie_header="" ;;
			esac
			rm -f "$output"
			if [ -n "$cookie_header" ]; then
				_req "$url" "$output" \
					-H "User-Agent: ${user_agent:-Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36}" \
					-H "Accept: */*" -H "Referer: $referer" -H "Cookie: $cookie_header" 2>/dev/null && [ -s "$output" ] && exit 0
			else
				req "$url" "$output" 2>/dev/null && [ -s "$output" ] && exit 0
			fi
			rm -f "$output"
			if [ "$attempt" -eq 1 ]; then
				wpr "APKMirror download rejected; refreshing browser session from: $referer"
				apkmirror_req "$referer" - >/dev/null || break
			fi
		done
		epr "APKMirror binary download failed after refreshing the session: $url"
		exit 1
	) 9>"$session_dir/apkmirror-download.lock"
}
_is_zip_archive() { _validate_download_file "$1" archive.zip; }

_validate_apkm_bundle() {
	local bundle=$1 listing entry temp_dir apk_count=0
	_validate_download_file "$bundle" archive.zip || return 1
	listing=$(unzip -Z1 "$bundle") || return 1
	grep -Fxq "base.apk" <<<"$listing" || return 1
	temp_dir=$(mktemp -d "${TEMP_DIR:-/tmp}/validate-apkm.XXXXXX") || return 1
	if ! unzip -qq "$bundle" '*.apk' -d "$temp_dir"; then
		rm -rf "$temp_dir"
		return 1
	fi
	while IFS= read -r -d '' entry; do
		apk_count=$((apk_count + 1))
		if ! _validate_download_file "$entry" "nested.apk"; then
			rm -rf "$temp_dir"
			return 1
		fi
	done < <(find "$temp_dir" -type f -name '*.apk' -print0)
	rm -rf "$temp_dir"
	[ "$apk_count" -gt 0 ]
}
gh_req() { _req "$1" "$2" -H "$GH_HEADER"; }
gh_dl() {
	local file=$1 url=$2 expected_digest=${3-} digest actual attempt
	if [ -n "$expected_digest" ]; then
		digest=${expected_digest#sha256:}
		if [[ ! "$digest" =~ ^[[:xdigit:]]{64}$ ]]; then
			epr "Invalid GitHub asset SHA-256 digest for '$file'."
			return 1
		fi
		if _validate_download_file "$file" "$file"; then
			actual=$(sha256sum "$file" | awk '{print $1}')
			if [ "${actual,,}" = "${digest,,}" ]; then return 0; fi
			wpr "Cached GitHub asset checksum mismatch; downloading again: $file"
		fi
		rm -f "$file"
		for attempt in 1 2; do
			pr "Getting '$file' from '$url'"
			_req "$url" "$file" -H "$GH_HEADER" -H "Accept: application/octet-stream" || return 1
			actual=$(sha256sum "$file" | awk '{print $1}')
			if [ "${actual,,}" = "${digest,,}" ]; then return 0; fi
			epr "Downloaded GitHub asset SHA-256 mismatch: $file"
			rm -f "$file"
		done
		return 1
	fi
	if ! _validate_download_file "$file" "$file"; then
		[ ! -e "$file" ] || wpr "Cached GitHub asset failed validation; downloading again: $file"
		pr "Getting '$file' from '$url'"
		rm -f "$file"
	fi
	_req "$url" "$file" -H "$GH_HEADER" -H "Accept: application/octet-stream"
}

log() { echo -e "$1  " >>"build.md"; }
get_highest_ver() {
	local vers m
	vers=$(tee)
	m=$(head -1 <<<"$vers")
	if ! semver_validate "$m"; then echo "$m"; else sort -s -t- -k1,1Vr <<<"$vers" | head -1; fi
}
semver_validate() {
	local a="${1%-*}"
	local a="${a#v}"
	local ac="${a//[.0-9]/}"
	[ ${#ac} = 0 ]
}
get_patch_last_supported_ver() {
	local list_patches=$1 pkg_name=$2 inc_sel=$3 is_experimental=$4
	# _exc_sel=$4 _exclusive=$5
	local op
	if [ "$inc_sel" ]; then
		if ! op=$(awk '{$1=$1}1' <<<"$list_patches"); then
			epr "list-patches: '$op'"
			return 1
		fi
		local ver vers="" NL=$'\n'
		while IFS= read -r line; do
			line="${line:1:${#line}-2}"
			ver=$(sed -n "/^Name: $line\$/,/^\$/p" <<<"$op" | sed -n "/^Compatible versions:\$/,/^\$/p" | tail -n +2)
			vers=${ver}${NL}
		done <<<"$(list_args "$inc_sel")"
		vers=$(awk '{$1=$1}1' <<<"$vers")
		if [ "$vers" ]; then
			get_highest_ver <<<"$vers"
			return
		fi
	fi
	op=$(patches_list_versions "$cli_jar" "$patches_jar" "$pkg_name" "$is_experimental") || return 1
	op=$(sed -n '/Most common compatible versions:/,$p' <<<"$op" | awk 'NR > 1 {print $1}')
	if [ -z "$op" ]; then
		abort "No patches found for '$pkg_name' in patches '$patches_jar'"
	elif [ "$op" = "Any" ]; then
		return
	fi
	get_highest_ver <<<"$op" || return 1
}

patches_list_versions() {
	local cli_jar=$1 patches_jar=$2 pkg_name=$3 is_experimental=$4
	local cmd_base="java -jar '$cli_jar' list-versions"

	# TODO: remove this later
	local cli_name
	cli_name=$(basename "$cli_jar")
	if [ "${cli_name::8}" = "revanced" ]; then
		cmd_base+=" -b"
	elif [ "$is_experimental" = "true" ]; then
		cmd_base+=" -x"
	fi

	local cmd="${cmd_base} --patches='$patches_jar' -f '$pkg_name'"
	if op=$(eval "$cmd" 2>&1); then
		echo "$op"
		return
	fi

	cmd="${cmd_base} '$patches_jar' -f '$pkg_name'"
	if op=$(eval "$cmd" 2>&1); then
		echo "$op"
		return
	fi

	epr "Could not list versions ($pkg_name) $cli_jar: '$op'"
	return 1
}
patches_list() {
	local cli_jar=$1 patches_jar=$2 pkg_name=$3 is_experimental=$4
	local op
	if ! op=$(java -jar "$cli_jar" list-patches -p "$patches_jar" --filter-package-name "$pkg_name" --versions --packages -b 2>&1); then
		local cmd="java -jar '$cli_jar' list-patches --patches '$patches_jar' -f '$pkg_name' --with-versions --with-packages"
		if [ "$is_experimental" = "true" ]; then cmd+=" -x"; fi
		if ! op=$(eval "$cmd" 2>&1); then
			epr "Could not get patches list ($pkg_name) $cli_jar: '$op'"
			return 1
		fi

	fi
	echo "$op"
}

isoneof() {
	local i=$1 v
	shift
	for v; do [ "$v" = "$i" ] && return 0; done
	return 1
}

merge_splits() {
	local bundle=$1 output=$2
	pr "Merging splits"
	if ! _validate_apkm_bundle "$bundle"; then
		epr "Split APK bundle is incomplete or contains a damaged APK: $bundle"
		return 1
	fi
	if ! _validate_download_file "$TEMP_DIR/apkeditor.jar" "$TEMP_DIR/apkeditor.jar"; then
		rm -f "$TEMP_DIR/apkeditor.jar"
		local resp asset dlurl digest
		resp=$(gh_req "https://api.github.com/repos/REAndroid/APKEditor/releases/latest" -) || return 1
		asset=$(jq -ce '[.assets[]? | select(.name | endswith(".jar"))] | if length == 1 then .[0] else error("Expected one APKEditor JAR asset") end' <<<"$resp") || return 1
		dlurl=$(jq -er '.browser_download_url' <<<"$asset") || return 1
		digest=$(jq -r '.digest // empty' <<<"$asset")
		gh_dl "$TEMP_DIR/apkeditor.jar" "$dlurl" "$digest" >/dev/null || return 1
	else
		_write_download_digest "$TEMP_DIR/apkeditor.jar" || return 1
	fi
	if ! OP=$(java -jar "$TEMP_DIR/apkeditor.jar" merge -i "$bundle" -o "${output}-unsigned" -clean-meta -f 2>&1); then
		epr "APKEditor error: $OP"
		rm -f "${output}-unsigned"
		return 1
	fi
	if ! _validate_download_file "${output}-unsigned" "${output}"; then
		epr "APKEditor produced an invalid merged APK."
		rm -f "${output}-unsigned"
		return 1
	fi
	# sign the merged stock apk
	if ! OP=$(java -jar "$APKSIGNER" sign --ks ks-p12.keystore --ks-pass pass:123456789 --key-pass pass:123456789 --ks-key-alias jhc \
		--out "${output}" "${output}-unsigned"); then
		epr "apksigner error: $OP"
		return 1
	fi
	rm "${output}.idsig" "${output}-unsigned" 2>/dev/null || :
	_write_download_digest "$output" || return 1
	if ! _validate_download_file "$output" "$output" ||
		! java -jar "$APKSIGNER" verify "$output" >/dev/null 2>&1; then
		epr "Merged stock APK failed ZIP or signature verification: $output"
		rm -f "$output"
		return 1
	fi
	return 0
}

# -------------------- apkmirror --------------------
apkmirror_search() {
	local resp="$1" dpi="$2" arch="$3" apk_bundle="$4"
	python3 "${CWD}/scripts/apkmirror_variants.py" "$dpi" "$arch" "$apk_bundle" <<<"$resp"
}
# Match J-HC's signer-line filter while accepting legacy and modern apksigner formats.
# Do not treat "Source Stamp Signer" as the APK signing certificate.
_apksigner_output_certificate_sha256() {
	awk '$1 == "Signer" && /certificate SHA-256 digest:/ {
		if (length($NF) == 64 && $NF ~ /^[[:xdigit:]]+$/) value = tolower($NF)
	} END { if (value != "") print value }' <<<"$1"
}
_apksigner_output_has_certificate() {
	[ -n "$(_apksigner_output_certificate_sha256 "$1")" ]
}

# Select the correct APKMirror download page for the requested artifact.
# APK uses forcebaseapk; APKM uses the normal split-bundle button.
# APKMirror may list an APK variant while explicitly disabling direct downloads.
# Detect that page-level restriction before attempting the APK download so the
# caller can move on to the available signed APKM bundle.
apkmirror_apk_download_blocked() {
	grep -Eiq 'cannot offer a direct APK download|direct APK download[^[:alnum:]]*(is )?not available|direct download[^[:alnum:]]*(is )?not available' <<<"$1"
}

apkmirror_download_button() {
	local page_html=$1 artifact_type=$2 href
	while IFS= read -r href; do
		[ -n "$href" ] || continue
		case "$artifact_type:$href" in
			APK:*forcebaseapk*) printf '%s\n' "$href"; return 0 ;;
			BUNDLE:*) [[ "$href" == *forcebaseapk* ]] || { printf '%s\n' "$href"; return 0; } ;;
			DIRECT:*) printf '%s\n' "$href"; return 0 ;;
		esac
	done < <(printf '%s' "$page_html" | $HTMLQ --base https://www.apkmirror.com --attribute href "a.downloadButton")
	# Older APKMirror variant pages use a.btn as an intermediate page.
	# This fallback applies to both APK and BUNDLE; final bytes are validated later.
	if [ "$artifact_type" != "DIRECT" ]; then
		href=$(printf '%s' "$page_html" | $HTMLQ --base https://www.apkmirror.com --attribute href "a.btn" | head -1)
		if [ -n "$href" ]; then printf '%s\n' "$href"; return 0; fi
	fi
	if [ "$artifact_type" = "DIRECT" ]; then
		href=$(printf '%s' "$page_html" | $HTMLQ --base https://www.apkmirror.com --attribute href "a.btn" | head -1)
		[ -n "$href" ] || return 1
		printf '%s\n' "$href"
		return 0
	fi
	return 1
}

apkmirror_final_download_url() {
	local page_html=$1 href
	href=$(printf '%s' "$page_html" | $HTMLQ --base https://www.apkmirror.com --attribute href "a#download-link" | head -1)
	if [ -z "$href" ]; then
		href=$(grep -oP 'id="download-link"[^>]*href="\K[^"]+' <<<"$page_html" | head -1)
	fi
	# Retain the old working APKMirror two-step download URL selector.
	if [ -z "$href" ]; then
		href=$(printf '%s' "$page_html" | $HTMLQ --base https://www.apkmirror.com --attribute href "span > a[rel = nofollow]" | head -1)
	fi
	if [ -z "$href" ]; then
		href=$(grep -oP '<a\b(?=[^>]*\brel=["\x27]nofollow["\x27])[^>]*\bhref=["\x27]\K[^"\x27]+' <<<"$page_html" | head -1)
	fi
	[ -n "$href" ] || return 1
	printf '%s\n' "${href//&amp;/&}"
}

dl_apkmirror() {
	local url=$1 version=${2// /-} output=$3 arch=$4 dpi=$5 is_bundle=false

	if [ -s "$output" ] && _validate_download_file "$output" "$output"; then _write_download_digest "$output"; return 0; fi
	if [ -s "${output}.apkm" ] && _validate_download_file "${output}.apkm" "${output}.apkm"; then
		merge_splits "${output}.apkm" "$output"
		return $?
	fi
	rm -f "$output" "${output}.apkm"
	if [ "$arch" = "arm-v7a" ]; then arch="armeabi-v7a"; fi
	local resp apkmname dlurl=""
	apkmname=$($HTMLQ "h1.marginZero" --text <<<"$__APKMIRROR_RESP__")
	apkmname="${apkmname,,}" apkmname="${apkmname// /-}" apkmname="${apkmname//[^a-z0-9-]/}"
	url="${url}/${apkmname}-${version//./-}-release/"
	resp=$(apkmirror_req "$url" -) || return 1
	# Always attempt explicit variant rows first; never infer a direct APK
	# merely because an outdated table selector failed to recognize the page.
	if grep -qi 'variants-table' <<<"$resp"; then
		# Prefer a standalone APK. If it is not a verifiable signed APK, try the
		# original split bundle before giving up; the caller still enforces sig.txt.
		local type candidate_url download_referer candidate_resp candidate_page candidate_download
		for type in APK BUNDLE; do
			candidate_url=$(apkmirror_search "$resp" "$dpi" "$arch" "$type") || {
				wpr "APKMirror has no matching $type variant for arch='$arch' dpi='$dpi'; checking next format."
				continue
			}
			pr "APKMirror selected $type variant: $candidate_url"
			candidate_resp=$(apkmirror_req "$candidate_url" -) || continue
			if [ "$type" = "APK" ] && apkmirror_apk_download_blocked "$candidate_resp"; then
				# The notice is not proof that every APK download route is unavailable.
				# Still try the variant's downloadButton/a.btn and final download-link
				# chain; only fall back to BUNDLE after the APK attempt actually fails.
				wpr "APKMirror reports direct APK download unavailable; trying all supported APK link paths before BUNDLE fallback."
			fi
			# Do not confuse the generic page button with the base-APK/APKM choice.
			download_referer=$(apkmirror_download_button "$candidate_resp" "$type") || continue
			candidate_page=$(apkmirror_req "$download_referer" -) || continue
			candidate_download=$(apkmirror_final_download_url "$candidate_page") || continue
			if [ "$type" = "APK" ]; then
				rm -f "$output" "${output}.apkm"
				if apkmirror_download "$candidate_download" "$output" "$download_referer" &&
					_is_zip_archive "$output"; then
					local verify_output
				verify_output=$(java -jar "$APKSIGNER" verify --verbose --print-certs "$output" 2>&1) || :
				if _apksigner_output_has_certificate "$verify_output"; then
					_write_download_digest "$output" || return 1
					local source_signer source_size
					source_signer=$(_apksigner_output_certificate_sha256 "$verify_output")
					source_size=$(stat -c '%s' "$output" 2>/dev/null || echo unknown)
					pr "APKMirror source format: standalone APK; size=${source_size} bytes; signer_sha256=${source_signer:-unknown}"
					return 0
				fi
				epr "APKMirror APK has no extractable signer certificate; trying BUNDLE. File: $(file -b "$output" 2>/dev/null || echo unknown); ZIP entries: $(unzip -Z1 "$output" 2>/dev/null | head -5 | tr '\n' ' ')"
				epr "apksigner: $(tr '\n' ' ' <<<"$verify_output" | cut -c1-700)"
				else
					epr "APKMirror standalone download is not a valid ZIP/APK; trying BUNDLE."
				fi
				rm -f "$output" "${output}.sha256"
			else
				rm -f "$output" "${output}.apkm"
				if apkmirror_download "$candidate_download" "${output}.apkm" "$download_referer" &&
					_validate_apkm_bundle "${output}.apkm"; then
					local bundle_size bundle_parts
					bundle_size=$(stat -c '%s' "${output}.apkm" 2>/dev/null || echo unknown)
					bundle_parts=$(unzip -Z1 "${output}.apkm" 2>/dev/null | grep -Ec '\.apk$' || true)
					pr "APKMirror source format: APKM split bundle; size=${bundle_size} bytes; APK components=${bundle_parts}"
					merge_splits "${output}.apkm" "$output" || continue
					pr "APKMirror APKM bundle merged and validated; output is a merged APK."
					return 0
				fi
				epr "APKMirror split bundle is invalid; trying another available format if present."
				rm -f "$output" "${output}.apkm" "${output}.sha256"
			fi
		done
		return 1
	fi
	# A direct download page is accepted only when it explicitly exposes
	# the base-APK button; a generic a.btn is not enough to identify an APK.
	local download_referer candidate_page direct_button
	direct_button=$(printf '%s' "$resp" | $HTMLQ --base https://www.apkmirror.com --attribute href "a.downloadButton" | grep 'forcebaseapk' | head -1)
	[ -n "$direct_button" ] || return 1
	download_referer=$direct_button
	candidate_page=$(apkmirror_req "$download_referer" -) || return 1
	url=$(apkmirror_final_download_url "$candidate_page") || return 1
	apkmirror_download "$url" "$output" "$download_referer" || return 1
	local verify_output
	verify_output=$(java -jar "$APKSIGNER" verify --print-certs "$output" 2>&1) || verify_output=""
	if ! _is_zip_archive "$output" || ! _apksigner_output_has_certificate "$verify_output"; then
		epr "APKMirror direct download is not a valid signed APK with an extractable certificate."
		rm -f "$output" "${output}.sha256"
		return 1
	fi
	_write_download_digest "$output"
}
get_apkmirror_vers() {
	local vers apkm_resp
	apkm_resp=$(apkmirror_req "https://www.apkmirror.com/uploads/?appcategory=${__APKMIRROR_CAT__}" -)
	vers=$(sed -n 's;.*Version:</span><span class="infoSlide-value">\(.*\) </span>.*;\1;p' <<<"$apkm_resp" | awk '{$1=$1}1')

	vers=$(grep -iv "\(beta\|alpha\)" <<<"$vers")
	local v r_vers=()
	local IFS=$'\n'
	for v in $vers; do
		grep -iq "${v} \(beta\|alpha\)" <<<"$apkm_resp" || r_vers+=("$v")
	done
	echo "${r_vers[*]}"
}
get_apkmirror_pkg_name() { sed -n 's;.*id=\(.*\)" class="accent_color.*;\1;p' <<<"$__APKMIRROR_RESP__"; }
get_apkmirror_resp() {
	__APKMIRROR_RESP__=$(apkmirror_req "${1}" -) || return 1
	__APKMIRROR_CAT__="${1##*/}"
}

# -------------------- uptodown --------------------
get_uptodown_resp() {
	__UPTODOWN_RESP__=$(req "${1}/versions" -) || return 1
	__UPTODOWN_RESP_PKG__=$(req "${1}/download" -) || return 1
}
get_uptodown_vers() { $HTMLQ --text ".version" <<<"$__UPTODOWN_RESP__"; }
dl_uptodown() {
	local uptodown_dlurl=$1 version=$2 output=$3 arch=$4 _dpi=$5
	if [ "$arch" = "arm-v7a" ]; then arch="armeabi-v7a"; fi

	local apparch=('arm64-v8a, armeabi-v7a, x86_64' 'arm64-v8a, armeabi-v7a, x86, x86_64' 'arm64-v8a, armeabi-v7a')
	if [ "$arch" != "all" ]; then
		apparch+=("$arch")
	fi

	local op resp data_code
	data_code=$($HTMLQ "#detail-app-name" --attribute data-code <<<"$__UPTODOWN_RESP__")
	local versionURL=""
	local is_bundle=false
	for i in {1..20}; do
		resp=$(req "${uptodown_dlurl}/apps/${data_code}/versions/${i}" -)
		if ! op=$(jq -e -r ".data | map(select(.version == \"${version}\")) | .[0]" <<<"$resp"); then
			continue
		fi
		if [ "$(jq -e -r ".kindFile" <<<"$op")" = "xapk" ]; then is_bundle=true; fi
		if versionURL=$(jq -e -r '.versionURL' <<<"$op"); then break; else return 1; fi
	done
	if [ -z "$versionURL" ]; then return 1; fi
	versionURL=$(jq -e -r '.url + "/" + .extraURL + "/" + (.versionID | tostring)' <<<"$versionURL")
	resp=$(req "$versionURL" -) || return 1

	local data_version files node_arch="" data_file_id node_class
	data_version=$($HTMLQ '.button.variants' --attribute data-version <<<"$resp") || return 1
	if [ "$data_version" ]; then
		files=$(req "${uptodown_dlurl%/*}/app/${data_code}/version/${data_version}/files" - | jq -e -r .content) || return 1
		for ((n = 1; n < 12; n += 1)); do
			node_class=$($HTMLQ -w -t ".content > :nth-child($n)" --attribute class <<<"$files") || return 1
			if [ "$node_class" != "variant" ]; then
				node_arch=$($HTMLQ -w -t ".content > :nth-child($n)" <<<"$files" | xargs) || return 1
				continue
			fi
			if [ -z "$node_arch" ]; then return 1; fi
			if ! isoneof "$node_arch" "${apparch[@]}"; then continue; fi

			file_type=$($HTMLQ -w -t ".content > :nth-child($n) > .v-file > span" <<<"$files") || return 1
			if [ "$file_type" = "xapk" ]; then is_bundle=true; else is_bundle=false; fi
			data_file_id=$($HTMLQ ".content > :nth-child($n) > .v-report" --attribute data-file-id <<<"$files") || return 1
			resp=$(req "${uptodown_dlurl}/download/${data_file_id}-x" -)
			break
		done
		if [ $n -eq 12 ]; then return 1; fi
	fi
	local data_url
	data_url=$($HTMLQ "#detail-download-button" --attribute data-url <<<"$resp") || return 1
	if [ $is_bundle = true ]; then
		req "https://dw.uptodown.com/dwn/${data_url}" "$output.apkm" || return 1
		merge_splits "${output}.apkm" "${output}"
	else
		req "https://dw.uptodown.com/dwn/${data_url}" "$output"
	fi
}
get_uptodown_pkg_name() { $HTMLQ --text "tr.full:nth-child(1) > td:nth-child(3)" <<<"$__UPTODOWN_RESP_PKG__"; }

# -------------------- archive --------------------
_archive_listing_paths() {
	sed -n 's;^<a href="\(.*\)"[^"]*;\1;p' <<<"$1"
}
dl_archive() {
	local urls=$1 version=$2 output=$3 arch=$4
	local url response paths path version=${version// /}
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		[ -n "$response" ] || continue
		paths=$(_archive_listing_paths "$response")
		if ! path=$(grep -m1 "${version_f#v}-${arch// /}" <<<"$paths"); then
			path=$(grep -m1 "${version_f#v}-all" <<<"$paths") || continue
		fi
		rm -f "$output" "${output}.apkm"
		if [ "${path##*.}" = apkm ]; then
			if req "${url}/${path}" "${output}.apkm" && merge_splits "${output}.apkm" "$output"; then
				return 0
			fi
		else
			if req "${url}/${path}" "$output"; then return 0; fi
		fi
		rm -f "$output" "${output}.apkm"
		wpr "Archive URL did not provide a usable APK: $url"
	done <<<"$urls"
	return 1
}
get_archive_resp() {
	__ARCHIVE_URLS__=$1
	local url response
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		if [ -n "$response" ]; then
			__ARCHIVE_RESP__=$(_archive_listing_paths "$response")
			__ARCHIVE_PKG_NAME__=$(awk -F/ '{print $NF}' <<<"$url")
			return 0
		fi
	done <<<"$__ARCHIVE_URLS__"
	return 1
}
get_archive_vers() {
	local url response
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		_archive_listing_paths "$response"
	done <<<"$__ARCHIVE_URLS__" | sed 's/^[^-]*-//;s/-\(all\|arm64-v8a\|arm-v7a\)\.\(apk\|apkm\)//g' | sort -u
}
get_archive_pkg_name() { echo "$__ARCHIVE_PKG_NAME__"; }

# -------------------- direct --------------------
dl_direct() {
	local url=$1 version=${2// /-} output=$3 arch=$4 _dpi=$5
	if ! grep -q "${version_f#v}-${arch// /}" <<<"$url"; then
		epr "Given direct-dlurl for $output is not compatible. Set proper 'arch' and 'version' options."
		return 1
	fi
	if [ "${url##*.}" = "apkm" ]; then
		req "$url" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "$output"
	else
		req "$url" "${output}" || return 1
	fi
}
get_direct_vers() { cut -d- -f2 <<<"$__DIRECT_APKNAME__"; }
get_direct_pkg_name() { cut -d- -f1 <<<"$__DIRECT_APKNAME__"; }
get_direct_resp() { __DIRECT_APKNAME__=$(awk -F/ '{print $NF}' <<<"$1"); }
# --------------------------------------------------

_reseam_create_temporary_signing_identity() {
	local identity_dir="${TEMP_DIR}/reseam-signing"
	local key_pem="$identity_dir/temporary-ecdsa.pem"
	RESEAM_SIGNING_KEY="$identity_dir/temporary-ecdsa.pk8"
	local cert_pem="$identity_dir/temporary-ecdsa.x509.pem"
	RESEAM_SIGNING_CERT="$identity_dir/temporary-ecdsa.x509.der"

	if [ -s "$RESEAM_SIGNING_KEY" ] && [ -s "$RESEAM_SIGNING_CERT" ]; then
		local cached_key_pub="$identity_dir/cached-key.pub" cached_cert_pub="$identity_dir/cached-cert.pub"
		if openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -pubout -out "$cached_key_pub" >/dev/null 2>&1 &&
			openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -checkend 3600 -noout >/dev/null 2>&1 &&
			openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -pubkey -noout -out "$cached_cert_pub" >/dev/null 2>&1 &&
			cmp -s "$cached_key_pub" "$cached_cert_pub"; then
			rm -f "$cached_key_pub" "$cached_cert_pub"
			return 0
		fi
		wpr "Cached Reseam signing identity is damaged or mismatched; regenerating it."
		rm -f "$RESEAM_SIGNING_KEY" "$RESEAM_SIGNING_CERT" "$cached_key_pub" "$cached_cert_pub"
	fi
	command -v openssl >/dev/null 2>&1 || {
		epr "OpenSSL is required to create Reseam's temporary ECDSA P-256 signing identity."
		return 1
	}
	mkdir -p "$identity_dir" || return 1
	rm -f "$key_pem" "$RESEAM_SIGNING_KEY" "$cert_pem" "$RESEAM_SIGNING_CERT"
	if ! openssl ecparam -name prime256v1 -genkey -noout -out "$key_pem" ||
		! openssl pkcs8 -topk8 -nocrypt -in "$key_pem" -outform DER -out "$RESEAM_SIGNING_KEY" ||
		! openssl req -new -x509 -key "$key_pem" -out "$cert_pem" -days 2 -subj "/CN=Reseam temporary build key" ||
		! openssl x509 -in "$cert_pem" -outform DER -out "$RESEAM_SIGNING_CERT"; then
		rm -f "$key_pem" "$RESEAM_SIGNING_KEY" "$cert_pem" "$RESEAM_SIGNING_CERT"
		epr "Could not generate Reseam's temporary ECDSA P-256 signing identity."
		return 1
	fi
	chmod 600 "$key_pem" "$RESEAM_SIGNING_KEY" || return 1
	openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -noout >/dev/null || {
		epr "Generated Reseam private key is invalid."
		return 1
	}
}

patch_apk() {
	local stock_input=$1 patched_apk=$2 patcher_args=$3 cli_jar=$4 patches_jar=$5
	# Reseam requires ECDSA P-256; final published APKs are re-signed with the
	# unchanged JHC identity by publish_patched_apk after ABI splitting/alignment.
	if [ "${6-}" = reseam ]; then
		local metadata_file=${7-}
		shift 7
		if [ -z "$metadata_file" ] || [ ! -s "$metadata_file" ] || [ ! -f "${CWD}/ks.jhc.pk8" ] || [ ! -f "${CWD}/ks.jhc.x509.pem" ]; then
			epr "Reseam metadata or the existing final JHC signing identity is missing."
			return 1
		fi
		_reseam_create_temporary_signing_identity || return 1
		local -a cmd=( "$cli_jar" patch "$stock_input" )
		local bundle_path trust_key bundle_count
		bundle_count=$(jq -er '.bundles | if type == "array" then length else error("invalid bundles") end' "$metadata_file") || {
			epr "Could not read Reseam bundle metadata."
			return 1
		}
		if [ "$bundle_count" -eq 0 ]; then
			epr "No Reseam bundles were found in metadata: $metadata_file"
			return 1
		fi
		while IFS=$'\t' read -r bundle_path trust_key; do
			[ -n "$bundle_path" ] || continue
			if [ ! -s "$bundle_path" ] || [ -z "$trust_key" ]; then
				epr "Reseam bundle metadata contains a missing bundle or trust key."
				return 1
			fi
			cmd+=(--bundle "$bundle_path" --trust "$trust_key")
		done < <(jq -r '.bundles[] | [.path,.trust_key] | @tsv' "$metadata_file")
		cmd+=(--output "$patched_apk" --key "$RESEAM_SIGNING_KEY" --cert "$RESEAM_SIGNING_CERT" "$@")
		pr "Patching with Reseam CLI"
		if RUST_LOG=info "${cmd[@]}"; then
			[ -s "$patched_apk" ] || {
				epr "Reseam CLI did not create the expected APK."
				return 1
			}
			return 0
		fi
		rm -f "$patched_apk"
		return 1
	fi

	local cli_name
	local rv_cli_v6=""
	cli_name=$(basename "$cli_jar")
	if [ "${cli_name::8}" = revanced ]; then
		rv_cli_v6="-b"
	fi
	local rvx_anddea=""
	if [ "${rv_brand_f-}" = rvx-anddea ]; then
		rvx_anddea="-OpackageNameYouTube=app.rvx.android.youtube"
	fi
	local tmp_files
	tmp_files="$(mktemp -d -p "$TEMP_DIR")" || return 1
	local cmd="java -jar '$cli_jar' patch '$stock_input' -o '$patched_apk' -p '$patches_jar' -t '$tmp_files' $patcher_args $rvx_anddea $rv_cli_v6"
	pr "Patching with $(basename "$cli_jar")"
	if eval "$cmd"; then
		[ -s "$patched_apk" ] || {
			epr "ReVanced/Morphe CLI did not create the expected APK."
			return 1
		}
		return 0
	fi
	rm -f "$patched_apk"
	return 1
}
check_sig() {
	local file=$1 pkg_name=$2 sig cert_output
	if ! _validate_download_file "$file" "$file"; then
		epr "APK is not a complete, readable ZIP archive: $file"
		return 1
	fi
	cert_output=$(java -jar "$APKSIGNER" verify --verbose --print-certs "$file" 2>&1) || {
		epr "APK signature verification failed: $file; apksigner output: $(tr '\n' ' ' <<<"$cert_output" | cut -c1-1200)"
		return 1
	}
	sig=$(_apksigner_output_certificate_sha256 "$cert_output")
	if [ -z "$sig" ]; then
		local apk_type apk_entries
		apk_type=$(file -b "$file" 2>/dev/null || echo unknown)
		apk_entries=$(unzip -Z1 "$file" 2>/dev/null | grep -E '(^META-INF/|APK Sig Block|^AndroidManifest.xml$)' | head -12 | tr '\n' ' ')
		epr "APK has no extractable signing certificate: $file; file=$apk_type; signature-related entries=$apk_entries; apksigner output: $(tr '\n' ' ' <<<"$cert_output" | cut -c1-1200)"
		return 1
	fi
	if grep -qF "$pkg_name" sig.txt; then
		echo "$pkg_name signature: $sig"
		grep -qFx "$sig $pkg_name" sig.txt || {
			epr "APK signer does not match the pinned certificate for '$pkg_name'."
			return 1
		}
	fi
}

_check_stock_source_signature() {
	local stock_apk=$1 pkg_name=$2 temp_dir apk base_sig current_sig sig_error
	if [ -s "${stock_apk}.apkm" ]; then
		_validate_apkm_bundle "${stock_apk}.apkm" || {
			epr "Downloaded APKM bundle is structurally invalid: ${stock_apk}.apkm"
			return 1
		}
		temp_dir=$(mktemp -d "${TEMP_DIR}/stock-signature.XXXXXX") || return 1
		if ! unzip -qq "${stock_apk}.apkm" '*.apk' -d "$temp_dir" || [ ! -s "$temp_dir/base.apk" ]; then
			rm -rf "$temp_dir"
			epr "Could not extract base.apk from stock APKM bundle."
			return 1
		fi
		if ! sig_error=$(check_sig "$temp_dir/base.apk" "$pkg_name" 2>&1); then
			rm -rf "$temp_dir"
			epr "Stock APKM base.apk signature check failed: $sig_error"
			return 1
		fi
		base_sig=$(_apksigner_output_certificate_sha256 "$(java -jar "$APKSIGNER" verify --print-certs "$temp_dir/base.apk" 2>/dev/null)")
		[ -n "$base_sig" ] || { rm -rf "$temp_dir"; epr "Stock APKM base.apk has no signer certificate."; return 1; }
		while IFS= read -r -d '' apk; do
			if ! sig_error=$(check_sig "$apk" "$pkg_name" 2>&1); then
				rm -rf "$temp_dir"
				epr "Stock APKM split signature check failed (${apk##*/}): $sig_error"
				return 1
			fi
			current_sig=$(_apksigner_output_certificate_sha256 "$(java -jar "$APKSIGNER" verify --print-certs "$apk" 2>/dev/null)")
			if [ -z "$current_sig" ] || [ "$current_sig" != "$base_sig" ]; then
				rm -rf "$temp_dir"
				epr "Stock APKM split signer differs from base.apk (${apk##*/})."
				return 1
			fi
		done < <(find "$temp_dir" -type f -name '*.apk' -print0)
		rm -rf "$temp_dir"
		_write_download_digest "${stock_apk}.apkm" || return 1
		return 0
	fi
	if ! sig_error=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
		epr "Stock APK signature check failed: $sig_error"
		return 1
	fi
	_write_download_digest "$stock_apk"
}

build_reseam() {
	eval "declare -A args=${1#*=}"
	local version="" pkg_name=""
	local version_mode=${args[version]} app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]} arch=${args[arch]} arch_f=${args[arch]// /}
	local arch_group=${args[arch_group]-${args[arch]}}
	local rv_brand_f=${args[rv_brand],,}
	rv_brand_f=${rv_brand_f// /-}
	local dl_from=${args[dl_from]-}
	local tried_dl=()

	if [ "${args[build_mode]}" != apk ]; then
		epr "Reseam profiles currently support build-mode = \"apk\" only."
		return 1
	fi

	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi
	if [ -z "$pkg_name" ]; then
		epr "empty package name, not building ${table}."
		return 1
	fi
	pr "Package name of '${table}' is '$pkg_name'"

	local get_latest_ver=false
	case "$version_mode" in
		auto)
			version=$(reseam_supported_version "${args[reseam_meta_file]}" "$pkg_name")
			if [ -z "$version" ]; then
				epr "No supported version for '$pkg_name' was found in the Reseam release index."
				return 1
			fi
			;;
		latest)
			get_latest_ver=true
			;;
		experimental)
			epr "Reseam does not support version='experimental'. Use version='auto' or specify a version."
			return 1
			;;
		*)
			version=$version_mode
			;;
	esac
	if [ "$get_latest_ver" = true ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		local pkgvers
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		return 1
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ -e "$stock_apk" ] && ! _validate_download_file "$stock_apk" "$stock_apk"; then
		wpr "Cached stock APK is damaged; removing it: $stock_apk"
		rm -f "$stock_apk"
	fi
	if [ -e "${stock_apk}.apkm" ] && ! _validate_apkm_bundle "${stock_apk}.apkm"; then
		wpr "Cached stock APKM is damaged; removing it: ${stock_apk}.apkm"
		rm -f "${stock_apk}.apkm"
	fi
	if [ ! -f "$stock_apk" ] && [ -s "${stock_apk}.apkm" ]; then
		merge_splits "${stock_apk}.apkm" "$stock_apk" || return 1
	fi
	if [ -f "$stock_apk" ] || [ -f "${stock_apk}.apkm" ]; then
		if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
			wpr "Cached stock package failed signature validation; downloading it again: $stock_apk"
			rm -f "$stock_apk" "${stock_apk}.apkm"
		fi
	fi
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
				wpr "Downloaded stock package failed signature validation from '${dl_p}'; retrying this source once."
				rm -f "$stock_apk" "${stock_apk}.apkm"
				if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver" ||
					! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
					epr "Stock package from '${dl_p}' failed validation after retry."
					rm -f "$stock_apk" "${stock_apk}.apkm"
					continue
				fi
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock APK not found ($stock_apk)"
			return 1
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null || return 1
		if ! sig_op=$(check_sig "${stock_apk}-zip/base.apk" "$pkg_name" 2>&1); then
			epr "Not building ${table}, stock APK signature mismatch: $sig_op"
			rm -rf "${stock_apk}-zip"
			return 1
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building ${table}, stock APK signature mismatch: $sig_op"
			return 1
		fi
	fi

	log "${table}: ${version}"
	local patcher_args=() catalog_file
	catalog_file=$(reseam_catalog "${args[cli]}" "${args[reseam_meta_file]}") || return 1
	reseam_selection_args "$catalog_file" "${args[included_patches]}" "${args[excluded_patches]}" "${args[exclusive_patches]}" "${args[reseam_options_file]-}" patcher_args || return 1

	case "$arch" in
		arm64-v8a) patcher_args+=(--abi arm64-v8a) ;;
		arm-v7a) patcher_args+=(--abi armeabi-v7a) ;;
		x86_64) patcher_args+=(--abi x86_64) ;;
		x86) patcher_args+=(--abi x86) ;;
	esac

	while IFS= read -r custom_arg; do
		[ -n "$custom_arg" ] && patcher_args+=("$custom_arg")
	done < <(jq -r '.[]' <<<"${args[reseam_args]}")
	reseam_validate_cli_args "$catalog_file" "${patcher_args[@]}" || return 1

	local patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}.apk"
	local apk_output="${BUILD_DIR}/${app_name_l}-${arch_f}-${rv_brand_f}.apk"
	if ! patch_apk "$stock_apk" "$patched_apk" "" "${args[cli]}" "" reseam "${args[reseam_meta_file]}" "${patcher_args[@]}"; then
		epr "Building '${table}' failed."
		return 1
	fi
	if ! publish_patched_apk "$patched_apk" "$app_name_l" "$rv_brand_f" "$arch_group" "$arch" "$pkg_name" true "${args[output_package_name]-}"; then
		epr "APK post-processing failed for '${table}'."
		return 1
	fi
	pr "Built ${table} (non-root) with Reseam."
}

build_rv() {
	eval "declare -A args=${1#*=}"
	if [ "${args[patcher]-revanced-morphe}" = reseam ]; then
		build_reseam "$1"
		return $?
	fi
	local version="" pkg_name=""
	local mode_arg=${args[build_mode]} version_mode=${args[version]}
	local app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]}
	local dl_from=${args[dl_from]}
	local arch=${args[arch]}
	local arch_group=${args[arch_group]-${args[arch]}}
	local arch_f="${arch// /}"

	local p_patcher_args=()
	if [ "${args[excluded_patches]}" ]; then p_patcher_args+=("$(join_args "${args[excluded_patches]}" -d)"); fi
	if [ "${args[included_patches]}" ]; then p_patcher_args+=("$(join_args "${args[included_patches]}" -e)"); fi
	[ "${args[exclusive_patches]}" = true ] && p_patcher_args+=("--exclusive")

	local tried_dl=()
	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi

	if [ -z "$pkg_name" ]; then
		epr "empty pkg name, not building ${table}."
		return 1
	fi
	pr "Package name of '${table}' is '$pkg_name'"
	local list_patches

	local is_experimental="false"
	if [ "$version_mode" = "experimental" ]; then is_experimental="true"; fi
	list_patches=$(patches_list "$cli_jar" "$patches_jar" "$pkg_name" "$is_experimental") || return 1
	local get_latest_ver=false
	if isoneof "$version_mode" "auto" "experimental"; then
		if ! version=$(get_patch_last_supported_ver "$list_patches" "$pkg_name" "${args[included_patches]}" "$is_experimental"); then
			epr "get_patch_last_supported_ver failed '$list_patches'"
			return 1
		elif [ -z "$version" ]; then get_latest_ver="true"; fi
	elif [ "$version_mode" = "latest" ]; then
		get_latest_ver="true"
		p_patcher_args+=("-f")
	else
		version=$version_mode
		p_patcher_args+=("-f")
	fi
	if [ $get_latest_ver = "true" ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		return 1
	fi

	if [ "$mode_arg" = module ]; then
		build_mode_arr=(module)
	elif [ "$mode_arg" = apk ]; then
		build_mode_arr=(apk)
	elif [ "$mode_arg" = both ]; then
		build_mode_arr=(apk module)
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ -e "$stock_apk" ] && ! _validate_download_file "$stock_apk" "$stock_apk"; then
		wpr "Cached stock APK is damaged; removing it: $stock_apk"
		rm -f "$stock_apk"
	fi
	if [ -e "${stock_apk}.apkm" ] && ! _validate_apkm_bundle "${stock_apk}.apkm"; then
		wpr "Cached stock APKM is damaged; removing it: ${stock_apk}.apkm"
		rm -f "${stock_apk}.apkm"
	fi
	if [ ! -f "$stock_apk" ] && [ -s "${stock_apk}.apkm" ]; then
		merge_splits "${stock_apk}.apkm" "$stock_apk" || return 1
	fi
	if [ -f "$stock_apk" ] || [ -f "${stock_apk}.apkm" ]; then
		if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
			wpr "Cached stock package failed signature validation; downloading it again: $stock_apk"
			rm -f "$stock_apk" "${stock_apk}.apkm"
		fi
	fi
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
				wpr "Downloaded stock package failed signature validation from '${dl_p}'; retrying this source once."
				rm -f "$stock_apk" "${stock_apk}.apkm"
				if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver" ||
					! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
					epr "Stock package from '${dl_p}' failed validation after retry."
					rm -f "$stock_apk" "${stock_apk}.apkm"
					continue
				fi
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock apk not found ($stock_apk)"
			return 1
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null || return 1
		local a="${stock_apk}-zip/base.apk"
		if ! sig_op=$(check_sig "$a" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$a': $sig_op"
			return 1
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$stock_apk': $sig_op"
			return 1
		fi
	fi
	log "${table}: ${version}"
	if [ "${args[patcher_args]}" ]; then p_patcher_args+=("${args[patcher_args]}"); fi

	local branding_patch
	branding_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "custom branding" || :) branding_patch=${branding_patch#*: }
	if [[ ${p_patcher_args[*]} =~ $branding_patch ]]; then
		branding_patch=""
	fi

	local microg_patch
	microg_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "gmscore\|microg" || :) microg_patch=${microg_patch#*: }
	if [ -n "$microg_patch" ] && [[ ${p_patcher_args[*]} =~ $microg_patch ]]; then
		wpr "Cannot include/exclude microg patch as that's done by rvmm builder automatically."
		p_patcher_args=("${p_patcher_args[@]//-[ei] ${microg_patch}/}")
	fi

	local patcher_args patched_apk build_mode
	local rv_brand_f=${args[rv_brand],,}
	rv_brand_f=${rv_brand_f// /-}
	for build_mode in "${build_mode_arr[@]}"; do
		patcher_args=("${p_patcher_args[@]}")
		pr "Building '${table}' in '$build_mode' mode"
		if [ -n "$microg_patch" ]; then
			patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}-${build_mode}.apk"
		else
			patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}.apk"
		fi

		if [ "$build_mode" = "apk" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-e \"${microg_patch}\"")
			fi
		elif [ "$build_mode" = "module" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-d \"${microg_patch}\"")
			fi
			if [ -n "$branding_patch" ]; then
				patcher_args+=("-d \"${branding_patch}\"")
			fi
		else
			abort unreachable
		fi

		if [ "${args[enable_update_checks]}" = "true" ] && [ "$build_mode" = "apk" ] &&
			[ -n "${GITHUB_REPOSITORY-}" ] && [ -n "${NEXT_VER_CODE-}" ]; then
			local p="$TEMP_DIR/jhc-update-check.mpp"
			if [ ! -f $p ]; then
				local resp dlurl
				resp=$(gh_req "https://api.github.com/repos/j-hc/morphe-jhc-update-check-patch/releases/latest" -) || return 1
				dlurl=$(jq -e -r '.assets[0] | .browser_download_url' <<<"$resp") || return 1
				gh_dl $p "$dlurl" >/dev/null || return 1
			fi
			patcher_args+=("-p '$p'")
			patcher_args+=("-e 'j-hc Update Check'")
			patcher_args+=("-e 'j-hc Update Check Res' -OcurrentTag='\"${NEXT_VER_CODE}\"' -OupdateRepo='\"${GITHUB_REPOSITORY}\"'")
		fi

		if grep -Fq -- '--striplibs' <<<"$(java 2>&1 -jar "$cli_jar" patch)"; then
			# bug in --striplibs ?
			if [ "$build_mode" = "module" ]; then
				patcher_args+=("--striplibs mips")
			else
				if [ "$arch" = "arm64-v8a" ]; then
					patcher_args+=("--striplibs arm64-v8a")
				elif [ "$arch" = "arm-v7a" ]; then
					patcher_args+=("--striplibs armeabi-v7a")
				elif [ "$arch" = "x86" ]; then
					patcher_args+=("--striplibs x86")
				elif [ "$arch" = "x86_64" ]; then
					patcher_args+=("--striplibs x86_64")
				#else
					#patcher_args+=("--striplibs arm64-v8a,armeabi-v7a")
				fi
			fi
		fi

		local apk_output="${BUILD_DIR}/${app_name_l}-${rv_brand_f}-v${version_f}-${arch_f}.apk"
		if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
			if ! patch_apk "$stock_apk" "$patched_apk" "${patcher_args[*]}" "${args[cli]}" "${args[ptjar]}"; then
				epr "Building '${table}' failed!"
				return 1
			fi
		fi
		if [ "$build_mode" = apk ]; then
			#if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
				#mv -f "$patched_apk" "$apk_output"
			#else
				#cp -f "$patched_apk" "$apk_output"
			#fi
			if ! publish_patched_apk "$patched_apk" "$app_name_l" "$rv_brand_f" "$arch_group" "$arch" "$pkg_name" true "${args[output_package_name]-}"; then
				epr "APK post-processing failed for '${table}'."
				return 1
			fi
			pr "Built ${table} (non-root)."
			continue
		fi
		local base_template
		base_template=$(mktemp -d -p "$TEMP_DIR")
		cp -a $MODULE_TEMPLATE_DIR/. "$base_template"
		local upj="${table,,}-update.json"

		module_config "$base_template" "$pkg_name" "$version" "$arch"

		local patches_ver="${patches_jar##*-}"
		module_prop \
			"${args[module_prop_name]}" \
			"${app_name} ${args[rv_brand]}" \
			"${version} (patches ${patches_ver})" \
			"${app_name} ${args[rv_brand]} module" \
			"https://raw.githubusercontent.com/${GITHUB_REPOSITORY-}/update/${upj}" \
			"$base_template"

		local module_output="${app_name_l}-${rv_brand_f}-module-v${version_f}-${arch_f}.zip"
		pr "Packing module ${table}"
		cp -f "$patched_apk" "${base_template}/base.apk"

		if [ "${args[include_stock]}" != "disable" ]; then
			mkdir -p "${base_template}/stock/"
			if [ "${args[include_stock]}" = "merged" ]; then
				cp -f "$stock_apk" "${base_template}/stock/base.apk"
			elif [ "${args[include_stock]}" = "split" ]; then
				if [ ! -f "${stock_apk}.apkm" ]; then
					epr "Cannot include as 'split' because stock apk of $table_name is not a bundle"
					return 1
				fi
				if [ "$arch" = "arm64-v8a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "arm-v7a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86_64" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				else
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				fi
			fi
		fi

		pushd >/dev/null "$base_template" || abort "Module template dir not found"
		zip -"$COMPRESSION_LEVEL" -FSqr "${CWD}/${BUILD_DIR}/${module_output}" .
		popd >/dev/null || :
		pr "Built ${table} (root): '${BUILD_DIR}/${module_output}'"
	done
}

list_args() { tr -d '\t\r' <<<"$1" | tr -s ' ' | sed 's/" "/"\n"/g' | sed 's/\([^"]\)"\([^"]\)/\1'\''\2/g' | grep -v '^$' || :; }
join_args() { list_args "$1" | sed "s/^/${2} /" | paste -sd " " - || :; }

module_config() {
	local ma=""
	if [ "$4" = "arm64-v8a" ]; then
		ma="arm64"
	elif [ "$4" = "arm-v7a" ]; then
		ma="arm"
	fi
	echo "PKG_NAME=$2
PKG_VER=$3
MODULE_ARCH=$ma" >"$1/config"
}
module_prop() {
	echo "id=${1}
name=${2}
version=v${3}
versionCode=${NEXT_VER_CODE}
author=j-hc
description=${4}" >"${6}/module.prop"

	if [ "$ENABLE_MODULE_UPDATE" = true ]; then echo "updateJson=${5}" >>"${6}/module.prop"; fi
}


# Shared Reseam and APK publishing helpers.
source "${CWD}/lib/patch-format.sh"
source "${CWD}/lib/reseam.sh"
source "${CWD}/lib/apk.sh"
	local download_referer candidate_page direct_button
	direct_button=$(printf '%s' "$resp" | $HTMLQ --base https://www.apkmirror.com --attribute href "a.downloadButton" | grep 'forcebaseapk' | head -1)
	[ -n "$direct_button" ] || return 1
	download_referer=$direct_button
	candidate_page=$(apkmirror_req "$download_referer" -) || return 1
	url=$(apkmirror_final_download_url "$candidate_page") || return 1
	apkmirror_download "$url" "$output" "$download_referer" || return 1
	local verify_output
	verify_output=$(java -jar "$APKSIGNER" verify --print-certs "$output" 2>&1) || verify_output=""
	if ! _is_zip_archive "$output" || ! _apksigner_output_has_certificate "$verify_output"; then
		epr "APKMirror direct download is not a valid signed APK with an extractable certificate."
		rm -f "$output" "${output}.sha256"
		return 1
	fi
	_write_download_digest "$output"
}
get_apkmirror_vers() {
	local vers apkm_resp
	apkm_resp=$(apkmirror_req "https://www.apkmirror.com/uploads/?appcategory=${__APKMIRROR_CAT__}" -)
	vers=$(sed -n 's;.*Version:</span><span class="infoSlide-value">\(.*\) </span>.*;\1;p' <<<"$apkm_resp" | awk '{$1=$1}1')

	vers=$(grep -iv "\(beta\|alpha\)" <<<"$vers")
	local v r_vers=()
	local IFS=$'\n'
	for v in $vers; do
		grep -iq "${v} \(beta\|alpha\)" <<<"$apkm_resp" || r_vers+=("$v")
	done
	echo "${r_vers[*]}"
}
get_apkmirror_pkg_name() { sed -n 's;.*id=\(.*\)" class="accent_color.*;\1;p' <<<"$__APKMIRROR_RESP__"; }
get_apkmirror_resp() {
	__APKMIRROR_RESP__=$(apkmirror_req "${1}" -) || return 1
	__APKMIRROR_CAT__="${1##*/}"
}

# -------------------- uptodown --------------------
get_uptodown_resp() {
	__UPTODOWN_RESP__=$(req "${1}/versions" -) || return 1
	__UPTODOWN_RESP_PKG__=$(req "${1}/download" -) || return 1
}
get_uptodown_vers() { $HTMLQ --text ".version" <<<"$__UPTODOWN_RESP__"; }
dl_uptodown() {
	local uptodown_dlurl=$1 version=$2 output=$3 arch=$4 _dpi=$5
	if [ "$arch" = "arm-v7a" ]; then arch="armeabi-v7a"; fi

	local apparch=('arm64-v8a, armeabi-v7a, x86_64' 'arm64-v8a, armeabi-v7a, x86, x86_64' 'arm64-v8a, armeabi-v7a')
	if [ "$arch" != "all" ]; then
		apparch+=("$arch")
	fi

	local op resp data_code
	data_code=$($HTMLQ "#detail-app-name" --attribute data-code <<<"$__UPTODOWN_RESP__")
	local versionURL=""
	local is_bundle=false
	for i in {1..20}; do
		resp=$(req "${uptodown_dlurl}/apps/${data_code}/versions/${i}" -)
		if ! op=$(jq -e -r ".data | map(select(.version == \"${version}\")) | .[0]" <<<"$resp"); then
			continue
		fi
		if [ "$(jq -e -r ".kindFile" <<<"$op")" = "xapk" ]; then is_bundle=true; fi
		if versionURL=$(jq -e -r '.versionURL' <<<"$op"); then break; else return 1; fi
	done
	if [ -z "$versionURL" ]; then return 1; fi
	versionURL=$(jq -e -r '.url + "/" + .extraURL + "/" + (.versionID | tostring)' <<<"$versionURL")
	resp=$(req "$versionURL" -) || return 1

	local data_version files node_arch="" data_file_id node_class
	data_version=$($HTMLQ '.button.variants' --attribute data-version <<<"$resp") || return 1
	if [ "$data_version" ]; then
		files=$(req "${uptodown_dlurl%/*}/app/${data_code}/version/${data_version}/files" - | jq -e -r .content) || return 1
		for ((n = 1; n < 12; n += 1)); do
			node_class=$($HTMLQ -w -t ".content > :nth-child($n)" --attribute class <<<"$files") || return 1
			if [ "$node_class" != "variant" ]; then
				node_arch=$($HTMLQ -w -t ".content > :nth-child($n)" <<<"$files" | xargs) || return 1
				continue
			fi
			if [ -z "$node_arch" ]; then return 1; fi
			if ! isoneof "$node_arch" "${apparch[@]}"; then continue; fi

			file_type=$($HTMLQ -w -t ".content > :nth-child($n) > .v-file > span" <<<"$files") || return 1
			if [ "$file_type" = "xapk" ]; then is_bundle=true; else is_bundle=false; fi
			data_file_id=$($HTMLQ ".content > :nth-child($n) > .v-report" --attribute data-file-id <<<"$files") || return 1
			resp=$(req "${uptodown_dlurl}/download/${data_file_id}-x" -)
			break
		done
		if [ $n -eq 12 ]; then return 1; fi
	fi
	local data_url
	data_url=$($HTMLQ "#detail-download-button" --attribute data-url <<<"$resp") || return 1
	if [ $is_bundle = true ]; then
		req "https://dw.uptodown.com/dwn/${data_url}" "$output.apkm" || return 1
		merge_splits "${output}.apkm" "${output}"
	else
		req "https://dw.uptodown.com/dwn/${data_url}" "$output"
	fi
}
get_uptodown_pkg_name() { $HTMLQ --text "tr.full:nth-child(1) > td:nth-child(3)" <<<"$__UPTODOWN_RESP_PKG__"; }

# -------------------- archive --------------------
_archive_listing_paths() {
	sed -n 's;^<a href="\(.*\)"[^"]*;\1;p' <<<"$1"
}
dl_archive() {
	local urls=$1 version=$2 output=$3 arch=$4
	local url response paths path version=${version// /}
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		[ -n "$response" ] || continue
		paths=$(_archive_listing_paths "$response")
		if ! path=$(grep -m1 "${version_f#v}-${arch// /}" <<<"$paths"); then
			path=$(grep -m1 "${version_f#v}-all" <<<"$paths") || continue
		fi
		rm -f "$output" "${output}.apkm"
		if [ "${path##*.}" = apkm ]; then
			if req "${url}/${path}" "${output}.apkm" && merge_splits "${output}.apkm" "$output"; then
				return 0
			fi
		else
			if req "${url}/${path}" "$output"; then return 0; fi
		fi
		rm -f "$output" "${output}.apkm"
		wpr "Archive URL did not provide a usable APK: $url"
	done <<<"$urls"
	return 1
}
get_archive_resp() {
	__ARCHIVE_URLS__=$1
	local url response
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		if [ -n "$response" ]; then
			__ARCHIVE_RESP__=$(_archive_listing_paths "$response")
			__ARCHIVE_PKG_NAME__=$(awk -F/ '{print $NF}' <<<"$url")
			return 0
		fi
	done <<<"$__ARCHIVE_URLS__"
	return 1
}
get_archive_vers() {
	local url response
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		_archive_listing_paths "$response"
	done <<<"$__ARCHIVE_URLS__" | sed 's/^[^-]*-//;s/-\(all\|arm64-v8a\|arm-v7a\)\.\(apk\|apkm\)//g' | sort -u
}
get_archive_pkg_name() { echo "$__ARCHIVE_PKG_NAME__"; }

# -------------------- direct --------------------
dl_direct() {
	local url=$1 version=${2// /-} output=$3 arch=$4 _dpi=$5
	if ! grep -q "${version_f#v}-${arch// /}" <<<"$url"; then
		epr "Given direct-dlurl for $output is not compatible. Set proper 'arch' and 'version' options."
		return 1
	fi
	if [ "${url##*.}" = "apkm" ]; then
		req "$url" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "$output"
	else
		req "$url" "${output}" || return 1
	fi
}
get_direct_vers() { cut -d- -f2 <<<"$__DIRECT_APKNAME__"; }
get_direct_pkg_name() { cut -d- -f1 <<<"$__DIRECT_APKNAME__"; }
get_direct_resp() { __DIRECT_APKNAME__=$(awk -F/ '{print $NF}' <<<"$1"); }
# --------------------------------------------------

_reseam_create_temporary_signing_identity() {
	local identity_dir="${TEMP_DIR}/reseam-signing"
	local key_pem="$identity_dir/temporary-ecdsa.pem"
	RESEAM_SIGNING_KEY="$identity_dir/temporary-ecdsa.pk8"
	local cert_pem="$identity_dir/temporary-ecdsa.x509.pem"
	RESEAM_SIGNING_CERT="$identity_dir/temporary-ecdsa.x509.der"

	if [ -s "$RESEAM_SIGNING_KEY" ] && [ -s "$RESEAM_SIGNING_CERT" ]; then
		local cached_key_pub="$identity_dir/cached-key.pub" cached_cert_pub="$identity_dir/cached-cert.pub"
		if openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -pubout -out "$cached_key_pub" >/dev/null 2>&1 &&
			openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -checkend 3600 -noout >/dev/null 2>&1 &&
			openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -pubkey -noout -out "$cached_cert_pub" >/dev/null 2>&1 &&
			cmp -s "$cached_key_pub" "$cached_cert_pub"; then
			rm -f "$cached_key_pub" "$cached_cert_pub"
			return 0
		fi
		wpr "Cached Reseam signing identity is damaged or mismatched; regenerating it."
		rm -f "$RESEAM_SIGNING_KEY" "$RESEAM_SIGNING_CERT" "$cached_key_pub" "$cached_cert_pub"
	fi
	command -v openssl >/dev/null 2>&1 || {
		epr "OpenSSL is required to create Reseam's temporary ECDSA P-256 signing identity."
		return 1
	}
	mkdir -p "$identity_dir" || return 1
	rm -f "$key_pem" "$RESEAM_SIGNING_KEY" "$cert_pem" "$RESEAM_SIGNING_CERT"
	if ! openssl ecparam -name prime256v1 -genkey -noout -out "$key_pem" ||
		! openssl pkcs8 -topk8 -nocrypt -in "$key_pem" -outform DER -out "$RESEAM_SIGNING_KEY" ||
		! openssl req -new -x509 -key "$key_pem" -out "$cert_pem" -days 2 -subj "/CN=Reseam temporary build key" ||
		! openssl x509 -in "$cert_pem" -outform DER -out "$RESEAM_SIGNING_CERT"; then
		rm -f "$key_pem" "$RESEAM_SIGNING_KEY" "$cert_pem" "$RESEAM_SIGNING_CERT"
		epr "Could not generate Reseam's temporary ECDSA P-256 signing identity."
		return 1
	fi
	chmod 600 "$key_pem" "$RESEAM_SIGNING_KEY" || return 1
	openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -noout >/dev/null || {
		epr "Generated Reseam private key is invalid."
		return 1
	}
}

patch_apk() {
	local stock_input=$1 patched_apk=$2 patcher_args=$3 cli_jar=$4 patches_jar=$5
	# Reseam requires ECDSA P-256; final published APKs are re-signed with the
	# unchanged JHC identity by publish_patched_apk after ABI splitting/alignment.
	if [ "${6-}" = reseam ]; then
		local metadata_file=${7-}
		shift 7
		if [ -z "$metadata_file" ] || [ ! -s "$metadata_file" ] || [ ! -f "${CWD}/ks.jhc.pk8" ] || [ ! -f "${CWD}/ks.jhc.x509.pem" ]; then
			epr "Reseam metadata or the existing final JHC signing identity is missing."
			return 1
		fi
		_reseam_create_temporary_signing_identity || return 1
		local -a cmd=( "$cli_jar" patch "$stock_input" )
		local bundle_path trust_key bundle_count
		bundle_count=$(jq -er '.bundles | if type == "array" then length else error("invalid bundles") end' "$metadata_file") || {
			epr "Could not read Reseam bundle metadata."
			return 1
		}
		if [ "$bundle_count" -eq 0 ]; then
			epr "No Reseam bundles were found in metadata: $metadata_file"
			return 1
		fi
		while IFS=$'\t' read -r bundle_path trust_key; do
			[ -n "$bundle_path" ] || continue
			if [ ! -s "$bundle_path" ] || [ -z "$trust_key" ]; then
				epr "Reseam bundle metadata contains a missing bundle or trust key."
				return 1
			fi
			cmd+=(--bundle "$bundle_path" --trust "$trust_key")
		done < <(jq -r '.bundles[] | [.path,.trust_key] | @tsv' "$metadata_file")
		cmd+=(--output "$patched_apk" --key "$RESEAM_SIGNING_KEY" --cert "$RESEAM_SIGNING_CERT" "$@")
		pr "Patching with Reseam CLI"
		if RUST_LOG=info "${cmd[@]}"; then
			[ -s "$patched_apk" ] || {
				epr "Reseam CLI did not create the expected APK."
				return 1
			}
			return 0
		fi
		rm -f "$patched_apk"
		return 1
	fi

	local cli_name
	local rv_cli_v6=""
	cli_name=$(basename "$cli_jar")
	if [ "${cli_name::8}" = revanced ]; then
		rv_cli_v6="-b"
	fi
	local rvx_anddea=""
	if [ "${rv_brand_f-}" = rvx-anddea ]; then
		rvx_anddea="-OpackageNameYouTube=app.rvx.android.youtube"
	fi
	local tmp_files
	tmp_files="$(mktemp -d -p "$TEMP_DIR")" || return 1
	local cmd="java -jar '$cli_jar' patch '$stock_input' -o '$patched_apk' -p '$patches_jar' -t '$tmp_files' $patcher_args $rvx_anddea $rv_cli_v6"
	pr "Patching with $(basename "$cli_jar")"
	if eval "$cmd"; then
		[ -s "$patched_apk" ] || {
			epr "ReVanced/Morphe CLI did not create the expected APK."
			return 1
		}
		return 0
	fi
	rm -f "$patched_apk"
	return 1
}
check_sig() {
	local file=$1 pkg_name=$2 sig cert_output
	if ! _validate_download_file "$file" "$file"; then
		epr "APK is not a complete, readable ZIP archive: $file"
		return 1
	fi
	cert_output=$(java -jar "$APKSIGNER" verify --verbose --print-certs "$file" 2>&1) || {
		epr "APK signature verification failed: $file; apksigner output: $(tr '\n' ' ' <<<"$cert_output" | cut -c1-1200)"
		return 1
	}
	sig=$(_apksigner_output_certificate_sha256 "$cert_output")
	if [ -z "$sig" ]; then
		local apk_type apk_entries
		apk_type=$(file -b "$file" 2>/dev/null || echo unknown)
		apk_entries=$(unzip -Z1 "$file" 2>/dev/null | grep -E '(^META-INF/|APK Sig Block|^AndroidManifest.xml$)' | head -12 | tr '\n' ' ')
		epr "APK has no extractable signing certificate: $file; file=$apk_type; signature-related entries=$apk_entries; apksigner output: $(tr '\n' ' ' <<<"$cert_output" | cut -c1-1200)"
		return 1
	fi
	if grep -qF "$pkg_name" sig.txt; then
		echo "$pkg_name signature: $sig"
		grep -qFx "$sig $pkg_name" sig.txt || {
			epr "APK signer does not match the pinned certificate for '$pkg_name'."
			return 1
		}
	fi
}

_check_stock_source_signature() {
	local stock_apk=$1 pkg_name=$2 temp_dir apk base_sig current_sig sig_error
	if [ -s "${stock_apk}.apkm" ]; then
		_validate_apkm_bundle "${stock_apk}.apkm" || {
			epr "Downloaded APKM bundle is structurally invalid: ${stock_apk}.apkm"
			return 1
		}
		temp_dir=$(mktemp -d "${TEMP_DIR}/stock-signature.XXXXXX") || return 1
		if ! unzip -qq "${stock_apk}.apkm" '*.apk' -d "$temp_dir" || [ ! -s "$temp_dir/base.apk" ]; then
			rm -rf "$temp_dir"
			epr "Could not extract base.apk from stock APKM bundle."
			return 1
		fi
		if ! sig_error=$(check_sig "$temp_dir/base.apk" "$pkg_name" 2>&1); then
			rm -rf "$temp_dir"
			epr "Stock APKM base.apk signature check failed: $sig_error"
			return 1
		fi
		base_sig=$(_apksigner_output_certificate_sha256 "$(java -jar "$APKSIGNER" verify --print-certs "$temp_dir/base.apk" 2>/dev/null)")
		[ -n "$base_sig" ] || { rm -rf "$temp_dir"; epr "Stock APKM base.apk has no signer certificate."; return 1; }
		while IFS= read -r -d '' apk; do
			if ! sig_error=$(check_sig "$apk" "$pkg_name" 2>&1); then
				rm -rf "$temp_dir"
				epr "Stock APKM split signature check failed (${apk##*/}): $sig_error"
				return 1
			fi
			current_sig=$(_apksigner_output_certificate_sha256 "$(java -jar "$APKSIGNER" verify --print-certs "$apk" 2>/dev/null)")
			if [ -z "$current_sig" ] || [ "$current_sig" != "$base_sig" ]; then
				rm -rf "$temp_dir"
				epr "Stock APKM split signer differs from base.apk (${apk##*/})."
				return 1
			fi
		done < <(find "$temp_dir" -type f -name '*.apk' -print0)
		rm -rf "$temp_dir"
		_write_download_digest "${stock_apk}.apkm" || return 1
		return 0
	fi
	if ! sig_error=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
		epr "Stock APK signature check failed: $sig_error"
		return 1
	fi
	_write_download_digest "$stock_apk"
}

build_reseam() {
	eval "declare -A args=${1#*=}"
	local version="" pkg_name=""
	local version_mode=${args[version]} app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]} arch=${args[arch]} arch_f=${args[arch]// /}
	local arch_group=${args[arch_group]-${args[arch]}}
	local rv_brand_f=${args[rv_brand],,}
	rv_brand_f=${rv_brand_f// /-}
	local dl_from=${args[dl_from]-}
	local tried_dl=()

	if [ "${args[build_mode]}" != apk ]; then
		epr "Reseam profiles currently support build-mode = \"apk\" only."
		return 1
	fi

	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi
	if [ -z "$pkg_name" ]; then
		epr "empty package name, not building ${table}."
		return 1
	fi
	pr "Package name of '${table}' is '$pkg_name'"

	local get_latest_ver=false
	case "$version_mode" in
		auto)
			version=$(reseam_supported_version "${args[reseam_meta_file]}" "$pkg_name")
			if [ -z "$version" ]; then
				epr "No supported version for '$pkg_name' was found in the Reseam release index."
				return 1
			fi
			;;
		latest)
			get_latest_ver=true
			;;
		experimental)
			epr "Reseam does not support version='experimental'. Use version='auto' or specify a version."
			return 1
			;;
		*)
			version=$version_mode
			;;
	esac
	if [ "$get_latest_ver" = true ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		local pkgvers
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		return 1
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ -e "$stock_apk" ] && ! _validate_download_file "$stock_apk" "$stock_apk"; then
		wpr "Cached stock APK is damaged; removing it: $stock_apk"
		rm -f "$stock_apk"
	fi
	if [ -e "${stock_apk}.apkm" ] && ! _validate_apkm_bundle "${stock_apk}.apkm"; then
		wpr "Cached stock APKM is damaged; removing it: ${stock_apk}.apkm"
		rm -f "${stock_apk}.apkm"
	fi
	if [ ! -f "$stock_apk" ] && [ -s "${stock_apk}.apkm" ]; then
		merge_splits "${stock_apk}.apkm" "$stock_apk" || return 1
	fi
	if [ -f "$stock_apk" ] || [ -f "${stock_apk}.apkm" ]; then
		if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
			wpr "Cached stock package failed signature validation; downloading it again: $stock_apk"
			rm -f "$stock_apk" "${stock_apk}.apkm"
		fi
	fi
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
				wpr "Downloaded stock package failed signature validation from '${dl_p}'; retrying this source once."
				rm -f "$stock_apk" "${stock_apk}.apkm"
				if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver" ||
					! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
					epr "Stock package from '${dl_p}' failed validation after retry."
					rm -f "$stock_apk" "${stock_apk}.apkm"
					continue
				fi
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock APK not found ($stock_apk)"
			return 1
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null || return 1
		if ! sig_op=$(check_sig "${stock_apk}-zip/base.apk" "$pkg_name" 2>&1); then
			epr "Not building ${table}, stock APK signature mismatch: $sig_op"
			rm -rf "${stock_apk}-zip"
			return 1
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building ${table}, stock APK signature mismatch: $sig_op"
			return 1
		fi
	fi

	log "${table}: ${version}"
	local patcher_args=() catalog_file
	catalog_file=$(reseam_catalog "${args[cli]}" "${args[reseam_meta_file]}") || return 1
	reseam_selection_args "$catalog_file" "${args[included_patches]}" "${args[excluded_patches]}" "${args[exclusive_patches]}" "${args[reseam_options_file]-}" patcher_args || return 1

	case "$arch" in
		arm64-v8a) patcher_args+=(--abi arm64-v8a) ;;
		arm-v7a) patcher_args+=(--abi armeabi-v7a) ;;
		x86_64) patcher_args+=(--abi x86_64) ;;
		x86) patcher_args+=(--abi x86) ;;
	esac

	while IFS= read -r custom_arg; do
		[ -n "$custom_arg" ] && patcher_args+=("$custom_arg")
	done < <(jq -r '.[]' <<<"${args[reseam_args]}")
	reseam_validate_cli_args "$catalog_file" "${patcher_args[@]}" || return 1

	local patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}.apk"
	local apk_output="${BUILD_DIR}/${app_name_l}-${arch_f}-${rv_brand_f}.apk"
	if ! patch_apk "$stock_apk" "$patched_apk" "" "${args[cli]}" "" reseam "${args[reseam_meta_file]}" "${patcher_args[@]}"; then
		epr "Building '${table}' failed."
		return 1
	fi
	if ! publish_patched_apk "$patched_apk" "$app_name_l" "$rv_brand_f" "$arch_group" "$arch" "$pkg_name" true "${args[output_package_name]-}"; then
		epr "APK post-processing failed for '${table}'."
		return 1
	fi
	pr "Built ${table} (non-root) with Reseam."
}

build_rv() {
	eval "declare -A args=${1#*=}"
	if [ "${args[patcher]-revanced-morphe}" = reseam ]; then
		build_reseam "$1"
		return $?
	fi
	local version="" pkg_name=""
	local mode_arg=${args[build_mode]} version_mode=${args[version]}
	local app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]}
	local dl_from=${args[dl_from]}
	local arch=${args[arch]}
	local arch_group=${args[arch_group]-${args[arch]}}
	local arch_f="${arch// /}"

	local p_patcher_args=()
	if [ "${args[excluded_patches]}" ]; then p_patcher_args+=("$(join_args "${args[excluded_patches]}" -d)"); fi
	if [ "${args[included_patches]}" ]; then p_patcher_args+=("$(join_args "${args[included_patches]}" -e)"); fi
	[ "${args[exclusive_patches]}" = true ] && p_patcher_args+=("--exclusive")

	local tried_dl=()
	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi

	if [ -z "$pkg_name" ]; then
		epr "empty pkg name, not building ${table}."
		return 1
	fi
	pr "Package name of '${table}' is '$pkg_name'"
	local list_patches

	local is_experimental="false"
	if [ "$version_mode" = "experimental" ]; then is_experimental="true"; fi
	list_patches=$(patches_list "$cli_jar" "$patches_jar" "$pkg_name" "$is_experimental") || return 1
	local get_latest_ver=false
	if isoneof "$version_mode" "auto" "experimental"; then
		if ! version=$(get_patch_last_supported_ver "$list_patches" "$pkg_name" "${args[included_patches]}" "$is_experimental"); then
			epr "get_patch_last_supported_ver failed '$list_patches'"
			return 1
		elif [ -z "$version" ]; then get_latest_ver="true"; fi
	elif [ "$version_mode" = "latest" ]; then
		get_latest_ver="true"
		p_patcher_args+=("-f")
	else
		version=$version_mode
		p_patcher_args+=("-f")
	fi
	if [ $get_latest_ver = "true" ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		return 1
	fi

	if [ "$mode_arg" = module ]; then
		build_mode_arr=(module)
	elif [ "$mode_arg" = apk ]; then
		build_mode_arr=(apk)
	elif [ "$mode_arg" = both ]; then
		build_mode_arr=(apk module)
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ -e "$stock_apk" ] && ! _validate_download_file "$stock_apk" "$stock_apk"; then
		wpr "Cached stock APK is damaged; removing it: $stock_apk"
		rm -f "$stock_apk"
	fi
	if [ -e "${stock_apk}.apkm" ] && ! _validate_apkm_bundle "${stock_apk}.apkm"; then
		wpr "Cached stock APKM is damaged; removing it: ${stock_apk}.apkm"
		rm -f "${stock_apk}.apkm"
	fi
	if [ ! -f "$stock_apk" ] && [ -s "${stock_apk}.apkm" ]; then
		merge_splits "${stock_apk}.apkm" "$stock_apk" || return 1
	fi
	if [ -f "$stock_apk" ] || [ -f "${stock_apk}.apkm" ]; then
		if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
			wpr "Cached stock package failed signature validation; downloading it again: $stock_apk"
			rm -f "$stock_apk" "${stock_apk}.apkm"
		fi
	fi
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
				wpr "Downloaded stock package failed signature validation from '${dl_p}'; retrying this source once."
				rm -f "$stock_apk" "${stock_apk}.apkm"
				if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver" ||
					! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
					epr "Stock package from '${dl_p}' failed validation after retry."
					rm -f "$stock_apk" "${stock_apk}.apkm"
					continue
				fi
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock apk not found ($stock_apk)"
			return 1
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null || return 1
		local a="${stock_apk}-zip/base.apk"
		if ! sig_op=$(check_sig "$a" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$a': $sig_op"
			return 1
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$stock_apk': $sig_op"
			return 1
		fi
	fi
	log "${table}: ${version}"
	if [ "${args[patcher_args]}" ]; then p_patcher_args+=("${args[patcher_args]}"); fi

	local branding_patch
	branding_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "custom branding" || :) branding_patch=${branding_patch#*: }
	if [[ ${p_patcher_args[*]} =~ $branding_patch ]]; then
		branding_patch=""
	fi

	local microg_patch
	microg_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "gmscore\|microg" || :) microg_patch=${microg_patch#*: }
	if [ -n "$microg_patch" ] && [[ ${p_patcher_args[*]} =~ $microg_patch ]]; then
		wpr "Cannot include/exclude microg patch as that's done by rvmm builder automatically."
		p_patcher_args=("${p_patcher_args[@]//-[ei] ${microg_patch}/}")
	fi

	local patcher_args patched_apk build_mode
	local rv_brand_f=${args[rv_brand],,}
	rv_brand_f=${rv_brand_f// /-}
	for build_mode in "${build_mode_arr[@]}"; do
		patcher_args=("${p_patcher_args[@]}")
		pr "Building '${table}' in '$build_mode' mode"
		if [ -n "$microg_patch" ]; then
			patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}-${build_mode}.apk"
		else
			patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}.apk"
		fi

		if [ "$build_mode" = "apk" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-e \"${microg_patch}\"")
			fi
		elif [ "$build_mode" = "module" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-d \"${microg_patch}\"")
			fi
			if [ -n "$branding_patch" ]; then
				patcher_args+=("-d \"${branding_patch}\"")
			fi
		else
			abort unreachable
		fi

		if [ "${args[enable_update_checks]}" = "true" ] && [ "$build_mode" = "apk" ] &&
			[ -n "${GITHUB_REPOSITORY-}" ] && [ -n "${NEXT_VER_CODE-}" ]; then
			local p="$TEMP_DIR/jhc-update-check.mpp"
			if [ ! -f $p ]; then
				local resp dlurl
				resp=$(gh_req "https://api.github.com/repos/j-hc/morphe-jhc-update-check-patch/releases/latest" -) || return 1
				dlurl=$(jq -e -r '.assets[0] | .browser_download_url' <<<"$resp") || return 1
				gh_dl $p "$dlurl" >/dev/null || return 1
			fi
			patcher_args+=("-p '$p'")
			patcher_args+=("-e 'j-hc Update Check'")
			patcher_args+=("-e 'j-hc Update Check Res' -OcurrentTag='\"${NEXT_VER_CODE}\"' -OupdateRepo='\"${GITHUB_REPOSITORY}\"'")
		fi

		if grep -Fq -- '--striplibs' <<<"$(java 2>&1 -jar "$cli_jar" patch)"; then
			# bug in --striplibs ?
			if [ "$build_mode" = "module" ]; then
				patcher_args+=("--striplibs mips")
			else
				if [ "$arch" = "arm64-v8a" ]; then
					patcher_args+=("--striplibs arm64-v8a")
				elif [ "$arch" = "arm-v7a" ]; then
					patcher_args+=("--striplibs armeabi-v7a")
				elif [ "$arch" = "x86" ]; then
					patcher_args+=("--striplibs x86")
				elif [ "$arch" = "x86_64" ]; then
					patcher_args+=("--striplibs x86_64")
				#else
					#patcher_args+=("--striplibs arm64-v8a,armeabi-v7a")
				fi
			fi
		fi

		local apk_output="${BUILD_DIR}/${app_name_l}-${rv_brand_f}-v${version_f}-${arch_f}.apk"
		if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
			if ! patch_apk "$stock_apk" "$patched_apk" "${patcher_args[*]}" "${args[cli]}" "${args[ptjar]}"; then
				epr "Building '${table}' failed!"
				return 1
			fi
		fi
		if [ "$build_mode" = apk ]; then
			#if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
				#mv -f "$patched_apk" "$apk_output"
			#else
				#cp -f "$patched_apk" "$apk_output"
			#fi
			if ! publish_patched_apk "$patched_apk" "$app_name_l" "$rv_brand_f" "$arch_group" "$arch" "$pkg_name" true "${args[output_package_name]-}"; then
				epr "APK post-processing failed for '${table}'."
				return 1
			fi
			pr "Built ${table} (non-root)."
			continue
		fi
		local base_template
		base_template=$(mktemp -d -p "$TEMP_DIR")
		cp -a $MODULE_TEMPLATE_DIR/. "$base_template"
		local upj="${table,,}-update.json"

		module_config "$base_template" "$pkg_name" "$version" "$arch"

		local patches_ver="${patches_jar##*-}"
		module_prop \
			"${args[module_prop_name]}" \
			"${app_name} ${args[rv_brand]}" \
			"${version} (patches ${patches_ver})" \
			"${app_name} ${args[rv_brand]} module" \
			"https://raw.githubusercontent.com/${GITHUB_REPOSITORY-}/update/${upj}" \
			"$base_template"

		local module_output="${app_name_l}-${rv_brand_f}-module-v${version_f}-${arch_f}.zip"
		pr "Packing module ${table}"
		cp -f "$patched_apk" "${base_template}/base.apk"

		if [ "${args[include_stock]}" != "disable" ]; then
			mkdir -p "${base_template}/stock/"
			if [ "${args[include_stock]}" = "merged" ]; then
				cp -f "$stock_apk" "${base_template}/stock/base.apk"
			elif [ "${args[include_stock]}" = "split" ]; then
				if [ ! -f "${stock_apk}.apkm" ]; then
					epr "Cannot include as 'split' because stock apk of $table_name is not a bundle"
					return 1
				fi
				if [ "$arch" = "arm64-v8a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "arm-v7a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86_64" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				else
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				fi
			fi
		fi

		pushd >/dev/null "$base_template" || abort "Module template dir not found"
		zip -"$COMPRESSION_LEVEL" -FSqr "${CWD}/${BUILD_DIR}/${module_output}" .
		popd >/dev/null || :
		pr "Built ${table} (root): '${BUILD_DIR}/${module_output}'"
	done
}

list_args() { tr -d '\t\r' <<<"$1" | tr -s ' ' | sed 's/" "/"\n"/g' | sed 's/\([^"]\)"\([^"]\)/\1'\''\2/g' | grep -v '^$' || :; }
join_args() { list_args "$1" | sed "s/^/${2} /" | paste -sd " " - || :; }

module_config() {
	local ma=""
	if [ "$4" = "arm64-v8a" ]; then
		ma="arm64"
	elif [ "$4" = "arm-v7a" ]; then
		ma="arm"
	fi
	echo "PKG_NAME=$2
PKG_VER=$3
MODULE_ARCH=$ma" >"$1/config"
}
module_prop() {
	echo "id=${1}
name=${2}
version=v${3}
versionCode=${NEXT_VER_CODE}
author=j-hc
description=${4}" >"${6}/module.prop"

	if [ "$ENABLE_MODULE_UPDATE" = true ]; then echo "updateJson=${5}" >>"${6}/module.prop"; fi
}


# Shared Reseam and APK publishing helpers.
source "${CWD}/lib/patch-format.sh"
source "${CWD}/lib/reseam.sh"
source "${CWD}/lib/apk.sh"
 || true)
					pr "APKMirror source format: APKM split bundle; size=${bundle_size} bytes; APK components=${bundle_parts}"
					merge_splits "${output}.apkm" "$output" || continue
					pr "APKMirror APKM bundle merged and validated; output is a merged APK."
					return 0
				fi
				epr "APKMirror split bundle is invalid; trying another available format if present."
				rm -f "$output" "${output}.apkm" "${output}.sha256"
			fi
		done
		return 1
	fi
	# A direct download page is accepted only when it explicitly exposes
	# the base-APK button; a generic a.btn is not enough to identify an APK.
	local download_referer candidate_page direct_button
	direct_button=$(printf '%s' "$resp" | $HTMLQ --base https://www.apkmirror.com --attribute href "a.downloadButton" | grep 'forcebaseapk' | head -1)
	[ -n "$direct_button" ] || return 1
	download_referer=$direct_button
	candidate_page=$(apkmirror_req "$download_referer" -) || return 1
	url=$(apkmirror_final_download_url "$candidate_page") || return 1
	apkmirror_download "$url" "$output" "$download_referer" || return 1
	local verify_output
	verify_output=$(java -jar "$APKSIGNER" verify --print-certs "$output" 2>&1) || verify_output=""
	if ! _is_zip_archive "$output" || ! _apksigner_output_has_certificate "$verify_output"; then
		epr "APKMirror direct download is not a valid signed APK with an extractable certificate."
		rm -f "$output" "${output}.sha256"
		return 1
	fi
	_write_download_digest "$output"
}
get_apkmirror_vers() {
	local vers apkm_resp
	apkm_resp=$(apkmirror_req "https://www.apkmirror.com/uploads/?appcategory=${__APKMIRROR_CAT__}" -)
	vers=$(sed -n 's;.*Version:</span><span class="infoSlide-value">\(.*\) </span>.*;\1;p' <<<"$apkm_resp" | awk '{$1=$1}1')

	vers=$(grep -iv "\(beta\|alpha\)" <<<"$vers")
	local v r_vers=()
	local IFS=$'\n'
	for v in $vers; do
		grep -iq "${v} \(beta\|alpha\)" <<<"$apkm_resp" || r_vers+=("$v")
	done
	echo "${r_vers[*]}"
}
get_apkmirror_pkg_name() { sed -n 's;.*id=\(.*\)" class="accent_color.*;\1;p' <<<"$__APKMIRROR_RESP__"; }
get_apkmirror_resp() {
	__APKMIRROR_RESP__=$(apkmirror_req "${1}" -) || return 1
	__APKMIRROR_CAT__="${1##*/}"
}

# -------------------- uptodown --------------------
get_uptodown_resp() {
	__UPTODOWN_RESP__=$(req "${1}/versions" -) || return 1
	__UPTODOWN_RESP_PKG__=$(req "${1}/download" -) || return 1
}
get_uptodown_vers() { $HTMLQ --text ".version" <<<"$__UPTODOWN_RESP__"; }
dl_uptodown() {
	local uptodown_dlurl=$1 version=$2 output=$3 arch=$4 _dpi=$5
	if [ "$arch" = "arm-v7a" ]; then arch="armeabi-v7a"; fi

	local apparch=('arm64-v8a, armeabi-v7a, x86_64' 'arm64-v8a, armeabi-v7a, x86, x86_64' 'arm64-v8a, armeabi-v7a')
	if [ "$arch" != "all" ]; then
		apparch+=("$arch")
	fi

	local op resp data_code
	data_code=$($HTMLQ "#detail-app-name" --attribute data-code <<<"$__UPTODOWN_RESP__")
	local versionURL=""
	local is_bundle=false
	for i in {1..20}; do
		resp=$(req "${uptodown_dlurl}/apps/${data_code}/versions/${i}" -)
		if ! op=$(jq -e -r ".data | map(select(.version == \"${version}\")) | .[0]" <<<"$resp"); then
			continue
		fi
		if [ "$(jq -e -r ".kindFile" <<<"$op")" = "xapk" ]; then is_bundle=true; fi
		if versionURL=$(jq -e -r '.versionURL' <<<"$op"); then break; else return 1; fi
	done
	if [ -z "$versionURL" ]; then return 1; fi
	versionURL=$(jq -e -r '.url + "/" + .extraURL + "/" + (.versionID | tostring)' <<<"$versionURL")
	resp=$(req "$versionURL" -) || return 1

	local data_version files node_arch="" data_file_id node_class
	data_version=$($HTMLQ '.button.variants' --attribute data-version <<<"$resp") || return 1
	if [ "$data_version" ]; then
		files=$(req "${uptodown_dlurl%/*}/app/${data_code}/version/${data_version}/files" - | jq -e -r .content) || return 1
		for ((n = 1; n < 12; n += 1)); do
			node_class=$($HTMLQ -w -t ".content > :nth-child($n)" --attribute class <<<"$files") || return 1
			if [ "$node_class" != "variant" ]; then
				node_arch=$($HTMLQ -w -t ".content > :nth-child($n)" <<<"$files" | xargs) || return 1
				continue
			fi
			if [ -z "$node_arch" ]; then return 1; fi
			if ! isoneof "$node_arch" "${apparch[@]}"; then continue; fi

			file_type=$($HTMLQ -w -t ".content > :nth-child($n) > .v-file > span" <<<"$files") || return 1
			if [ "$file_type" = "xapk" ]; then is_bundle=true; else is_bundle=false; fi
			data_file_id=$($HTMLQ ".content > :nth-child($n) > .v-report" --attribute data-file-id <<<"$files") || return 1
			resp=$(req "${uptodown_dlurl}/download/${data_file_id}-x" -)
			break
		done
		if [ $n -eq 12 ]; then return 1; fi
	fi
	local data_url
	data_url=$($HTMLQ "#detail-download-button" --attribute data-url <<<"$resp") || return 1
	if [ $is_bundle = true ]; then
		req "https://dw.uptodown.com/dwn/${data_url}" "$output.apkm" || return 1
		merge_splits "${output}.apkm" "${output}"
	else
		req "https://dw.uptodown.com/dwn/${data_url}" "$output"
	fi
}
get_uptodown_pkg_name() { $HTMLQ --text "tr.full:nth-child(1) > td:nth-child(3)" <<<"$__UPTODOWN_RESP_PKG__"; }

# -------------------- archive --------------------
_archive_listing_paths() {
	sed -n 's;^<a href="\(.*\)"[^"]*;\1;p' <<<"$1"
}
dl_archive() {
	local urls=$1 version=$2 output=$3 arch=$4
	local url response paths path version=${version// /}
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		[ -n "$response" ] || continue
		paths=$(_archive_listing_paths "$response")
		if ! path=$(grep -m1 "${version_f#v}-${arch// /}" <<<"$paths"); then
			path=$(grep -m1 "${version_f#v}-all" <<<"$paths") || continue
		fi
		rm -f "$output" "${output}.apkm"
		if [ "${path##*.}" = apkm ]; then
			if req "${url}/${path}" "${output}.apkm" && merge_splits "${output}.apkm" "$output"; then
				return 0
			fi
		else
			if req "${url}/${path}" "$output"; then return 0; fi
		fi
		rm -f "$output" "${output}.apkm"
		wpr "Archive URL did not provide a usable APK: $url"
	done <<<"$urls"
	return 1
}
get_archive_resp() {
	__ARCHIVE_URLS__=$1
	local url response
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		if [ -n "$response" ]; then
			__ARCHIVE_RESP__=$(_archive_listing_paths "$response")
			__ARCHIVE_PKG_NAME__=$(awk -F/ '{print $NF}' <<<"$url")
			return 0
		fi
	done <<<"$__ARCHIVE_URLS__"
	return 1
}
get_archive_vers() {
	local url response
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		_archive_listing_paths "$response"
	done <<<"$__ARCHIVE_URLS__" | sed 's/^[^-]*-//;s/-\(all\|arm64-v8a\|arm-v7a\)\.\(apk\|apkm\)//g' | sort -u
}
get_archive_pkg_name() { echo "$__ARCHIVE_PKG_NAME__"; }

# -------------------- direct --------------------
dl_direct() {
	local url=$1 version=${2// /-} output=$3 arch=$4 _dpi=$5
	if ! grep -q "${version_f#v}-${arch// /}" <<<"$url"; then
		epr "Given direct-dlurl for $output is not compatible. Set proper 'arch' and 'version' options."
		return 1
	fi
	if [ "${url##*.}" = "apkm" ]; then
		req "$url" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "$output"
	else
		req "$url" "${output}" || return 1
	fi
}
get_direct_vers() { cut -d- -f2 <<<"$__DIRECT_APKNAME__"; }
get_direct_pkg_name() { cut -d- -f1 <<<"$__DIRECT_APKNAME__"; }
get_direct_resp() { __DIRECT_APKNAME__=$(awk -F/ '{print $NF}' <<<"$1"); }
# --------------------------------------------------

_reseam_create_temporary_signing_identity() {
	local identity_dir="${TEMP_DIR}/reseam-signing"
	local key_pem="$identity_dir/temporary-ecdsa.pem"
	RESEAM_SIGNING_KEY="$identity_dir/temporary-ecdsa.pk8"
	local cert_pem="$identity_dir/temporary-ecdsa.x509.pem"
	RESEAM_SIGNING_CERT="$identity_dir/temporary-ecdsa.x509.der"

	if [ -s "$RESEAM_SIGNING_KEY" ] && [ -s "$RESEAM_SIGNING_CERT" ]; then
		local cached_key_pub="$identity_dir/cached-key.pub" cached_cert_pub="$identity_dir/cached-cert.pub"
		if openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -pubout -out "$cached_key_pub" >/dev/null 2>&1 &&
			openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -checkend 3600 -noout >/dev/null 2>&1 &&
			openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -pubkey -noout -out "$cached_cert_pub" >/dev/null 2>&1 &&
			cmp -s "$cached_key_pub" "$cached_cert_pub"; then
			rm -f "$cached_key_pub" "$cached_cert_pub"
			return 0
		fi
		wpr "Cached Reseam signing identity is damaged or mismatched; regenerating it."
		rm -f "$RESEAM_SIGNING_KEY" "$RESEAM_SIGNING_CERT" "$cached_key_pub" "$cached_cert_pub"
	fi
	command -v openssl >/dev/null 2>&1 || {
		epr "OpenSSL is required to create Reseam's temporary ECDSA P-256 signing identity."
		return 1
	}
	mkdir -p "$identity_dir" || return 1
	rm -f "$key_pem" "$RESEAM_SIGNING_KEY" "$cert_pem" "$RESEAM_SIGNING_CERT"
	if ! openssl ecparam -name prime256v1 -genkey -noout -out "$key_pem" ||
		! openssl pkcs8 -topk8 -nocrypt -in "$key_pem" -outform DER -out "$RESEAM_SIGNING_KEY" ||
		! openssl req -new -x509 -key "$key_pem" -out "$cert_pem" -days 2 -subj "/CN=Reseam temporary build key" ||
		! openssl x509 -in "$cert_pem" -outform DER -out "$RESEAM_SIGNING_CERT"; then
		rm -f "$key_pem" "$RESEAM_SIGNING_KEY" "$cert_pem" "$RESEAM_SIGNING_CERT"
		epr "Could not generate Reseam's temporary ECDSA P-256 signing identity."
		return 1
	fi
	chmod 600 "$key_pem" "$RESEAM_SIGNING_KEY" || return 1
	openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -noout >/dev/null || {
		epr "Generated Reseam private key is invalid."
		return 1
	}
}

patch_apk() {
	local stock_input=$1 patched_apk=$2 patcher_args=$3 cli_jar=$4 patches_jar=$5
	# Reseam requires ECDSA P-256; final published APKs are re-signed with the
	# unchanged JHC identity by publish_patched_apk after ABI splitting/alignment.
	if [ "${6-}" = reseam ]; then
		local metadata_file=${7-}
		shift 7
		if [ -z "$metadata_file" ] || [ ! -s "$metadata_file" ] || [ ! -f "${CWD}/ks.jhc.pk8" ] || [ ! -f "${CWD}/ks.jhc.x509.pem" ]; then
			epr "Reseam metadata or the existing final JHC signing identity is missing."
			return 1
		fi
		_reseam_create_temporary_signing_identity || return 1
		local -a cmd=( "$cli_jar" patch "$stock_input" )
		local bundle_path trust_key bundle_count
		bundle_count=$(jq -er '.bundles | if type == "array" then length else error("invalid bundles") end' "$metadata_file") || {
			epr "Could not read Reseam bundle metadata."
			return 1
		}
		if [ "$bundle_count" -eq 0 ]; then
			epr "No Reseam bundles were found in metadata: $metadata_file"
			return 1
		fi
		while IFS=$'\t' read -r bundle_path trust_key; do
			[ -n "$bundle_path" ] || continue
			if [ ! -s "$bundle_path" ] || [ -z "$trust_key" ]; then
				epr "Reseam bundle metadata contains a missing bundle or trust key."
				return 1
			fi
			cmd+=(--bundle "$bundle_path" --trust "$trust_key")
		done < <(jq -r '.bundles[] | [.path,.trust_key] | @tsv' "$metadata_file")
		cmd+=(--output "$patched_apk" --key "$RESEAM_SIGNING_KEY" --cert "$RESEAM_SIGNING_CERT" "$@")
		pr "Patching with Reseam CLI"
		if RUST_LOG=info "${cmd[@]}"; then
			[ -s "$patched_apk" ] || {
				epr "Reseam CLI did not create the expected APK."
				return 1
			}
			return 0
		fi
		rm -f "$patched_apk"
		return 1
	fi

	local cli_name
	local rv_cli_v6=""
	cli_name=$(basename "$cli_jar")
	if [ "${cli_name::8}" = revanced ]; then
		rv_cli_v6="-b"
	fi
	local rvx_anddea=""
	if [ "${rv_brand_f-}" = rvx-anddea ]; then
		rvx_anddea="-OpackageNameYouTube=app.rvx.android.youtube"
	fi
	local tmp_files
	tmp_files="$(mktemp -d -p "$TEMP_DIR")" || return 1
	local cmd="java -jar '$cli_jar' patch '$stock_input' -o '$patched_apk' -p '$patches_jar' -t '$tmp_files' $patcher_args $rvx_anddea $rv_cli_v6"
	pr "Patching with $(basename "$cli_jar")"
	if eval "$cmd"; then
		[ -s "$patched_apk" ] || {
			epr "ReVanced/Morphe CLI did not create the expected APK."
			return 1
		}
		return 0
	fi
	rm -f "$patched_apk"
	return 1
}
check_sig() {
	local file=$1 pkg_name=$2 sig cert_output
	if ! _validate_download_file "$file" "$file"; then
		epr "APK is not a complete, readable ZIP archive: $file"
		return 1
	fi
	cert_output=$(java -jar "$APKSIGNER" verify --verbose --print-certs "$file" 2>&1) || {
		epr "APK signature verification failed: $file; apksigner output: $(tr '\n' ' ' <<<"$cert_output" | cut -c1-1200)"
		return 1
	}
	sig=$(_apksigner_output_certificate_sha256 "$cert_output")
	if [ -z "$sig" ]; then
		local apk_type apk_entries
		apk_type=$(file -b "$file" 2>/dev/null || echo unknown)
		apk_entries=$(unzip -Z1 "$file" 2>/dev/null | grep -E '(^META-INF/|APK Sig Block|^AndroidManifest.xml$)' | head -12 | tr '\n' ' ')
		epr "APK has no extractable signing certificate: $file; file=$apk_type; signature-related entries=$apk_entries; apksigner output: $(tr '\n' ' ' <<<"$cert_output" | cut -c1-1200)"
		return 1
	fi
	if grep -qF "$pkg_name" sig.txt; then
		echo "$pkg_name signature: $sig"
		grep -qFx "$sig $pkg_name" sig.txt || {
			epr "APK signer does not match the pinned certificate for '$pkg_name'."
			return 1
		}
	fi
}

_check_stock_source_signature() {
	local stock_apk=$1 pkg_name=$2 temp_dir apk base_sig current_sig sig_error
	if [ -s "${stock_apk}.apkm" ]; then
		_validate_apkm_bundle "${stock_apk}.apkm" || {
			epr "Downloaded APKM bundle is structurally invalid: ${stock_apk}.apkm"
			return 1
		}
		temp_dir=$(mktemp -d "${TEMP_DIR}/stock-signature.XXXXXX") || return 1
		if ! unzip -qq "${stock_apk}.apkm" '*.apk' -d "$temp_dir" || [ ! -s "$temp_dir/base.apk" ]; then
			rm -rf "$temp_dir"
			epr "Could not extract base.apk from stock APKM bundle."
			return 1
		fi
		if ! sig_error=$(check_sig "$temp_dir/base.apk" "$pkg_name" 2>&1); then
			rm -rf "$temp_dir"
			epr "Stock APKM base.apk signature check failed: $sig_error"
			return 1
		fi
		base_sig=$(_apksigner_output_certificate_sha256 "$(java -jar "$APKSIGNER" verify --print-certs "$temp_dir/base.apk" 2>/dev/null)")
		[ -n "$base_sig" ] || { rm -rf "$temp_dir"; epr "Stock APKM base.apk has no signer certificate."; return 1; }
		while IFS= read -r -d '' apk; do
			if ! sig_error=$(check_sig "$apk" "$pkg_name" 2>&1); then
				rm -rf "$temp_dir"
				epr "Stock APKM split signature check failed (${apk##*/}): $sig_error"
				return 1
			fi
			current_sig=$(_apksigner_output_certificate_sha256 "$(java -jar "$APKSIGNER" verify --print-certs "$apk" 2>/dev/null)")
			if [ -z "$current_sig" ] || [ "$current_sig" != "$base_sig" ]; then
				rm -rf "$temp_dir"
				epr "Stock APKM split signer differs from base.apk (${apk##*/})."
				return 1
			fi
		done < <(find "$temp_dir" -type f -name '*.apk' -print0)
		rm -rf "$temp_dir"
		_write_download_digest "${stock_apk}.apkm" || return 1
		return 0
	fi
	if ! sig_error=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
		epr "Stock APK signature check failed: $sig_error"
		return 1
	fi
	_write_download_digest "$stock_apk"
}

build_reseam() {
	eval "declare -A args=${1#*=}"
	local version="" pkg_name=""
	local version_mode=${args[version]} app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]} arch=${args[arch]} arch_f=${args[arch]// /}
	local arch_group=${args[arch_group]-${args[arch]}}
	local rv_brand_f=${args[rv_brand],,}
	rv_brand_f=${rv_brand_f// /-}
	local dl_from=${args[dl_from]-}
	local tried_dl=()

	if [ "${args[build_mode]}" != apk ]; then
		epr "Reseam profiles currently support build-mode = \"apk\" only."
		return 1
	fi

	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi
	if [ -z "$pkg_name" ]; then
		epr "empty package name, not building ${table}."
		return 1
	fi
	pr "Package name of '${table}' is '$pkg_name'"

	local get_latest_ver=false
	case "$version_mode" in
		auto)
			version=$(reseam_supported_version "${args[reseam_meta_file]}" "$pkg_name")
			if [ -z "$version" ]; then
				epr "No supported version for '$pkg_name' was found in the Reseam release index."
				return 1
			fi
			;;
		latest)
			get_latest_ver=true
			;;
		experimental)
			epr "Reseam does not support version='experimental'. Use version='auto' or specify a version."
			return 1
			;;
		*)
			version=$version_mode
			;;
	esac
	if [ "$get_latest_ver" = true ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		local pkgvers
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		return 1
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ -e "$stock_apk" ] && ! _validate_download_file "$stock_apk" "$stock_apk"; then
		wpr "Cached stock APK is damaged; removing it: $stock_apk"
		rm -f "$stock_apk"
	fi
	if [ -e "${stock_apk}.apkm" ] && ! _validate_apkm_bundle "${stock_apk}.apkm"; then
		wpr "Cached stock APKM is damaged; removing it: ${stock_apk}.apkm"
		rm -f "${stock_apk}.apkm"
	fi
	if [ ! -f "$stock_apk" ] && [ -s "${stock_apk}.apkm" ]; then
		merge_splits "${stock_apk}.apkm" "$stock_apk" || return 1
	fi
	if [ -f "$stock_apk" ] || [ -f "${stock_apk}.apkm" ]; then
		if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
			wpr "Cached stock package failed signature validation; downloading it again: $stock_apk"
			rm -f "$stock_apk" "${stock_apk}.apkm"
		fi
	fi
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
				wpr "Downloaded stock package failed signature validation from '${dl_p}'; retrying this source once."
				rm -f "$stock_apk" "${stock_apk}.apkm"
				if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver" ||
					! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
					epr "Stock package from '${dl_p}' failed validation after retry."
					rm -f "$stock_apk" "${stock_apk}.apkm"
					continue
				fi
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock APK not found ($stock_apk)"
			return 1
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null || return 1
		if ! sig_op=$(check_sig "${stock_apk}-zip/base.apk" "$pkg_name" 2>&1); then
			epr "Not building ${table}, stock APK signature mismatch: $sig_op"
			rm -rf "${stock_apk}-zip"
			return 1
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building ${table}, stock APK signature mismatch: $sig_op"
			return 1
		fi
	fi

	log "${table}: ${version}"
	local patcher_args=() catalog_file
	catalog_file=$(reseam_catalog "${args[cli]}" "${args[reseam_meta_file]}") || return 1
	reseam_selection_args "$catalog_file" "${args[included_patches]}" "${args[excluded_patches]}" "${args[exclusive_patches]}" "${args[reseam_options_file]-}" patcher_args || return 1

	case "$arch" in
		arm64-v8a) patcher_args+=(--abi arm64-v8a) ;;
		arm-v7a) patcher_args+=(--abi armeabi-v7a) ;;
		x86_64) patcher_args+=(--abi x86_64) ;;
		x86) patcher_args+=(--abi x86) ;;
	esac

	while IFS= read -r custom_arg; do
		[ -n "$custom_arg" ] && patcher_args+=("$custom_arg")
	done < <(jq -r '.[]' <<<"${args[reseam_args]}")
	reseam_validate_cli_args "$catalog_file" "${patcher_args[@]}" || return 1

	local patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}.apk"
	local apk_output="${BUILD_DIR}/${app_name_l}-${arch_f}-${rv_brand_f}.apk"
	if ! patch_apk "$stock_apk" "$patched_apk" "" "${args[cli]}" "" reseam "${args[reseam_meta_file]}" "${patcher_args[@]}"; then
		epr "Building '${table}' failed."
		return 1
	fi
	if ! publish_patched_apk "$patched_apk" "$app_name_l" "$rv_brand_f" "$arch_group" "$arch" "$pkg_name" true "${args[output_package_name]-}"; then
		epr "APK post-processing failed for '${table}'."
		return 1
	fi
	pr "Built ${table} (non-root) with Reseam."
}

build_rv() {
	eval "declare -A args=${1#*=}"
	if [ "${args[patcher]-revanced-morphe}" = reseam ]; then
		build_reseam "$1"
		return $?
	fi
	local version="" pkg_name=""
	local mode_arg=${args[build_mode]} version_mode=${args[version]}
	local app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]}
	local dl_from=${args[dl_from]}
	local arch=${args[arch]}
	local arch_group=${args[arch_group]-${args[arch]}}
	local arch_f="${arch// /}"

	local p_patcher_args=()
	if [ "${args[excluded_patches]}" ]; then p_patcher_args+=("$(join_args "${args[excluded_patches]}" -d)"); fi
	if [ "${args[included_patches]}" ]; then p_patcher_args+=("$(join_args "${args[included_patches]}" -e)"); fi
	[ "${args[exclusive_patches]}" = true ] && p_patcher_args+=("--exclusive")

	local tried_dl=()
	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi

	if [ -z "$pkg_name" ]; then
		epr "empty pkg name, not building ${table}."
		return 1
	fi
	pr "Package name of '${table}' is '$pkg_name'"
	local list_patches

	local is_experimental="false"
	if [ "$version_mode" = "experimental" ]; then is_experimental="true"; fi
	list_patches=$(patches_list "$cli_jar" "$patches_jar" "$pkg_name" "$is_experimental") || return 1
	local get_latest_ver=false
	if isoneof "$version_mode" "auto" "experimental"; then
		if ! version=$(get_patch_last_supported_ver "$list_patches" "$pkg_name" "${args[included_patches]}" "$is_experimental"); then
			epr "get_patch_last_supported_ver failed '$list_patches'"
			return 1
		elif [ -z "$version" ]; then get_latest_ver="true"; fi
	elif [ "$version_mode" = "latest" ]; then
		get_latest_ver="true"
		p_patcher_args+=("-f")
	else
		version=$version_mode
		p_patcher_args+=("-f")
	fi
	if [ $get_latest_ver = "true" ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		return 1
	fi

	if [ "$mode_arg" = module ]; then
		build_mode_arr=(module)
	elif [ "$mode_arg" = apk ]; then
		build_mode_arr=(apk)
	elif [ "$mode_arg" = both ]; then
		build_mode_arr=(apk module)
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ -e "$stock_apk" ] && ! _validate_download_file "$stock_apk" "$stock_apk"; then
		wpr "Cached stock APK is damaged; removing it: $stock_apk"
		rm -f "$stock_apk"
	fi
	if [ -e "${stock_apk}.apkm" ] && ! _validate_apkm_bundle "${stock_apk}.apkm"; then
		wpr "Cached stock APKM is damaged; removing it: ${stock_apk}.apkm"
		rm -f "${stock_apk}.apkm"
	fi
	if [ ! -f "$stock_apk" ] && [ -s "${stock_apk}.apkm" ]; then
		merge_splits "${stock_apk}.apkm" "$stock_apk" || return 1
	fi
	if [ -f "$stock_apk" ] || [ -f "${stock_apk}.apkm" ]; then
		if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
			wpr "Cached stock package failed signature validation; downloading it again: $stock_apk"
			rm -f "$stock_apk" "${stock_apk}.apkm"
		fi
	fi
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
				wpr "Downloaded stock package failed signature validation from '${dl_p}'; retrying this source once."
				rm -f "$stock_apk" "${stock_apk}.apkm"
				if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver" ||
					! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
					epr "Stock package from '${dl_p}' failed validation after retry."
					rm -f "$stock_apk" "${stock_apk}.apkm"
					continue
				fi
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock apk not found ($stock_apk)"
			return 1
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null || return 1
		local a="${stock_apk}-zip/base.apk"
		if ! sig_op=$(check_sig "$a" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$a': $sig_op"
			return 1
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$stock_apk': $sig_op"
			return 1
		fi
	fi
	log "${table}: ${version}"
	if [ "${args[patcher_args]}" ]; then p_patcher_args+=("${args[patcher_args]}"); fi

	local branding_patch
	branding_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "custom branding" || :) branding_patch=${branding_patch#*: }
	if [[ ${p_patcher_args[*]} =~ $branding_patch ]]; then
		branding_patch=""
	fi

	local microg_patch
	microg_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "gmscore\|microg" || :) microg_patch=${microg_patch#*: }
	if [ -n "$microg_patch" ] && [[ ${p_patcher_args[*]} =~ $microg_patch ]]; then
		wpr "Cannot include/exclude microg patch as that's done by rvmm builder automatically."
		p_patcher_args=("${p_patcher_args[@]//-[ei] ${microg_patch}/}")
	fi

	local patcher_args patched_apk build_mode
	local rv_brand_f=${args[rv_brand],,}
	rv_brand_f=${rv_brand_f// /-}
	for build_mode in "${build_mode_arr[@]}"; do
		patcher_args=("${p_patcher_args[@]}")
		pr "Building '${table}' in '$build_mode' mode"
		if [ -n "$microg_patch" ]; then
			patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}-${build_mode}.apk"
		else
			patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}.apk"
		fi

		if [ "$build_mode" = "apk" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-e \"${microg_patch}\"")
			fi
		elif [ "$build_mode" = "module" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-d \"${microg_patch}\"")
			fi
			if [ -n "$branding_patch" ]; then
				patcher_args+=("-d \"${branding_patch}\"")
			fi
		else
			abort unreachable
		fi

		if [ "${args[enable_update_checks]}" = "true" ] && [ "$build_mode" = "apk" ] &&
			[ -n "${GITHUB_REPOSITORY-}" ] && [ -n "${NEXT_VER_CODE-}" ]; then
			local p="$TEMP_DIR/jhc-update-check.mpp"
			if [ ! -f $p ]; then
				local resp dlurl
				resp=$(gh_req "https://api.github.com/repos/j-hc/morphe-jhc-update-check-patch/releases/latest" -) || return 1
				dlurl=$(jq -e -r '.assets[0] | .browser_download_url' <<<"$resp") || return 1
				gh_dl $p "$dlurl" >/dev/null || return 1
			fi
			patcher_args+=("-p '$p'")
			patcher_args+=("-e 'j-hc Update Check'")
			patcher_args+=("-e 'j-hc Update Check Res' -OcurrentTag='\"${NEXT_VER_CODE}\"' -OupdateRepo='\"${GITHUB_REPOSITORY}\"'")
		fi

		if grep -Fq -- '--striplibs' <<<"$(java 2>&1 -jar "$cli_jar" patch)"; then
			# bug in --striplibs ?
			if [ "$build_mode" = "module" ]; then
				patcher_args+=("--striplibs mips")
			else
				if [ "$arch" = "arm64-v8a" ]; then
					patcher_args+=("--striplibs arm64-v8a")
				elif [ "$arch" = "arm-v7a" ]; then
					patcher_args+=("--striplibs armeabi-v7a")
				elif [ "$arch" = "x86" ]; then
					patcher_args+=("--striplibs x86")
				elif [ "$arch" = "x86_64" ]; then
					patcher_args+=("--striplibs x86_64")
				#else
					#patcher_args+=("--striplibs arm64-v8a,armeabi-v7a")
				fi
			fi
		fi

		local apk_output="${BUILD_DIR}/${app_name_l}-${rv_brand_f}-v${version_f}-${arch_f}.apk"
		if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
			if ! patch_apk "$stock_apk" "$patched_apk" "${patcher_args[*]}" "${args[cli]}" "${args[ptjar]}"; then
				epr "Building '${table}' failed!"
				return 1
			fi
		fi
		if [ "$build_mode" = apk ]; then
			#if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
				#mv -f "$patched_apk" "$apk_output"
			#else
				#cp -f "$patched_apk" "$apk_output"
			#fi
			if ! publish_patched_apk "$patched_apk" "$app_name_l" "$rv_brand_f" "$arch_group" "$arch" "$pkg_name" true "${args[output_package_name]-}"; then
				epr "APK post-processing failed for '${table}'."
				return 1
			fi
			pr "Built ${table} (non-root)."
			continue
		fi
		local base_template
		base_template=$(mktemp -d -p "$TEMP_DIR")
		cp -a $MODULE_TEMPLATE_DIR/. "$base_template"
		local upj="${table,,}-update.json"

		module_config "$base_template" "$pkg_name" "$version" "$arch"

		local patches_ver="${patches_jar##*-}"
		module_prop \
			"${args[module_prop_name]}" \
			"${app_name} ${args[rv_brand]}" \
			"${version} (patches ${patches_ver})" \
			"${app_name} ${args[rv_brand]} module" \
			"https://raw.githubusercontent.com/${GITHUB_REPOSITORY-}/update/${upj}" \
			"$base_template"

		local module_output="${app_name_l}-${rv_brand_f}-module-v${version_f}-${arch_f}.zip"
		pr "Packing module ${table}"
		cp -f "$patched_apk" "${base_template}/base.apk"

		if [ "${args[include_stock]}" != "disable" ]; then
			mkdir -p "${base_template}/stock/"
			if [ "${args[include_stock]}" = "merged" ]; then
				cp -f "$stock_apk" "${base_template}/stock/base.apk"
			elif [ "${args[include_stock]}" = "split" ]; then
				if [ ! -f "${stock_apk}.apkm" ]; then
					epr "Cannot include as 'split' because stock apk of $table_name is not a bundle"
					return 1
				fi
				if [ "$arch" = "arm64-v8a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "arm-v7a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86_64" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				else
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				fi
			fi
		fi

		pushd >/dev/null "$base_template" || abort "Module template dir not found"
		zip -"$COMPRESSION_LEVEL" -FSqr "${CWD}/${BUILD_DIR}/${module_output}" .
		popd >/dev/null || :
		pr "Built ${table} (root): '${BUILD_DIR}/${module_output}'"
	done
}

list_args() { tr -d '\t\r' <<<"$1" | tr -s ' ' | sed 's/" "/"\n"/g' | sed 's/\([^"]\)"\([^"]\)/\1'\''\2/g' | grep -v '^$' || :; }
join_args() { list_args "$1" | sed "s/^/${2} /" | paste -sd " " - || :; }

module_config() {
	local ma=""
	if [ "$4" = "arm64-v8a" ]; then
		ma="arm64"
	elif [ "$4" = "arm-v7a" ]; then
		ma="arm"
	fi
	echo "PKG_NAME=$2
PKG_VER=$3
MODULE_ARCH=$ma" >"$1/config"
}
module_prop() {
	echo "id=${1}
name=${2}
version=v${3}
versionCode=${NEXT_VER_CODE}
author=j-hc
description=${4}" >"${6}/module.prop"

	if [ "$ENABLE_MODULE_UPDATE" = true ]; then echo "updateJson=${5}" >>"${6}/module.prop"; fi
}


# Shared Reseam and APK publishing helpers.
source "${CWD}/lib/patch-format.sh"
source "${CWD}/lib/reseam.sh"
source "${CWD}/lib/apk.sh"
	local download_referer candidate_page direct_button
	direct_button=$(printf '%s' "$resp" | $HTMLQ --base https://www.apkmirror.com --attribute href "a.downloadButton" | grep 'forcebaseapk' | head -1)
	[ -n "$direct_button" ] || return 1
	download_referer=$direct_button
	candidate_page=$(apkmirror_req "$download_referer" -) || return 1
	url=$(apkmirror_final_download_url "$candidate_page") || return 1
	apkmirror_download "$url" "$output" "$download_referer" || return 1
	local verify_output
	verify_output=$(java -jar "$APKSIGNER" verify --print-certs "$output" 2>&1) || verify_output=""
	if ! _is_zip_archive "$output" || ! _apksigner_output_has_certificate "$verify_output"; then
		epr "APKMirror direct download is not a valid signed APK with an extractable certificate."
		rm -f "$output" "${output}.sha256"
		return 1
	fi
	_write_download_digest "$output"
}
get_apkmirror_vers() {
	local vers apkm_resp
	apkm_resp=$(apkmirror_req "https://www.apkmirror.com/uploads/?appcategory=${__APKMIRROR_CAT__}" -)
	vers=$(sed -n 's;.*Version:</span><span class="infoSlide-value">\(.*\) </span>.*;\1;p' <<<"$apkm_resp" | awk '{$1=$1}1')

	vers=$(grep -iv "\(beta\|alpha\)" <<<"$vers")
	local v r_vers=()
	local IFS=$'\n'
	for v in $vers; do
		grep -iq "${v} \(beta\|alpha\)" <<<"$apkm_resp" || r_vers+=("$v")
	done
	echo "${r_vers[*]}"
}
get_apkmirror_pkg_name() { sed -n 's;.*id=\(.*\)" class="accent_color.*;\1;p' <<<"$__APKMIRROR_RESP__"; }
get_apkmirror_resp() {
	__APKMIRROR_RESP__=$(apkmirror_req "${1}" -) || return 1
	__APKMIRROR_CAT__="${1##*/}"
}

# -------------------- uptodown --------------------
get_uptodown_resp() {
	__UPTODOWN_RESP__=$(req "${1}/versions" -) || return 1
	__UPTODOWN_RESP_PKG__=$(req "${1}/download" -) || return 1
}
get_uptodown_vers() { $HTMLQ --text ".version" <<<"$__UPTODOWN_RESP__"; }
dl_uptodown() {
	local uptodown_dlurl=$1 version=$2 output=$3 arch=$4 _dpi=$5
	if [ "$arch" = "arm-v7a" ]; then arch="armeabi-v7a"; fi

	local apparch=('arm64-v8a, armeabi-v7a, x86_64' 'arm64-v8a, armeabi-v7a, x86, x86_64' 'arm64-v8a, armeabi-v7a')
	if [ "$arch" != "all" ]; then
		apparch+=("$arch")
	fi

	local op resp data_code
	data_code=$($HTMLQ "#detail-app-name" --attribute data-code <<<"$__UPTODOWN_RESP__")
	local versionURL=""
	local is_bundle=false
	for i in {1..20}; do
		resp=$(req "${uptodown_dlurl}/apps/${data_code}/versions/${i}" -)
		if ! op=$(jq -e -r ".data | map(select(.version == \"${version}\")) | .[0]" <<<"$resp"); then
			continue
		fi
		if [ "$(jq -e -r ".kindFile" <<<"$op")" = "xapk" ]; then is_bundle=true; fi
		if versionURL=$(jq -e -r '.versionURL' <<<"$op"); then break; else return 1; fi
	done
	if [ -z "$versionURL" ]; then return 1; fi
	versionURL=$(jq -e -r '.url + "/" + .extraURL + "/" + (.versionID | tostring)' <<<"$versionURL")
	resp=$(req "$versionURL" -) || return 1

	local data_version files node_arch="" data_file_id node_class
	data_version=$($HTMLQ '.button.variants' --attribute data-version <<<"$resp") || return 1
	if [ "$data_version" ]; then
		files=$(req "${uptodown_dlurl%/*}/app/${data_code}/version/${data_version}/files" - | jq -e -r .content) || return 1
		for ((n = 1; n < 12; n += 1)); do
			node_class=$($HTMLQ -w -t ".content > :nth-child($n)" --attribute class <<<"$files") || return 1
			if [ "$node_class" != "variant" ]; then
				node_arch=$($HTMLQ -w -t ".content > :nth-child($n)" <<<"$files" | xargs) || return 1
				continue
			fi
			if [ -z "$node_arch" ]; then return 1; fi
			if ! isoneof "$node_arch" "${apparch[@]}"; then continue; fi

			file_type=$($HTMLQ -w -t ".content > :nth-child($n) > .v-file > span" <<<"$files") || return 1
			if [ "$file_type" = "xapk" ]; then is_bundle=true; else is_bundle=false; fi
			data_file_id=$($HTMLQ ".content > :nth-child($n) > .v-report" --attribute data-file-id <<<"$files") || return 1
			resp=$(req "${uptodown_dlurl}/download/${data_file_id}-x" -)
			break
		done
		if [ $n -eq 12 ]; then return 1; fi
	fi
	local data_url
	data_url=$($HTMLQ "#detail-download-button" --attribute data-url <<<"$resp") || return 1
	if [ $is_bundle = true ]; then
		req "https://dw.uptodown.com/dwn/${data_url}" "$output.apkm" || return 1
		merge_splits "${output}.apkm" "${output}"
	else
		req "https://dw.uptodown.com/dwn/${data_url}" "$output"
	fi
}
get_uptodown_pkg_name() { $HTMLQ --text "tr.full:nth-child(1) > td:nth-child(3)" <<<"$__UPTODOWN_RESP_PKG__"; }

# -------------------- archive --------------------
_archive_listing_paths() {
	sed -n 's;^<a href="\(.*\)"[^"]*;\1;p' <<<"$1"
}
dl_archive() {
	local urls=$1 version=$2 output=$3 arch=$4
	local url response paths path version=${version// /}
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		[ -n "$response" ] || continue
		paths=$(_archive_listing_paths "$response")
		if ! path=$(grep -m1 "${version_f#v}-${arch// /}" <<<"$paths"); then
			path=$(grep -m1 "${version_f#v}-all" <<<"$paths") || continue
		fi
		rm -f "$output" "${output}.apkm"
		if [ "${path##*.}" = apkm ]; then
			if req "${url}/${path}" "${output}.apkm" && merge_splits "${output}.apkm" "$output"; then
				return 0
			fi
		else
			if req "${url}/${path}" "$output"; then return 0; fi
		fi
		rm -f "$output" "${output}.apkm"
		wpr "Archive URL did not provide a usable APK: $url"
	done <<<"$urls"
	return 1
}
get_archive_resp() {
	__ARCHIVE_URLS__=$1
	local url response
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		if [ -n "$response" ]; then
			__ARCHIVE_RESP__=$(_archive_listing_paths "$response")
			__ARCHIVE_PKG_NAME__=$(awk -F/ '{print $NF}' <<<"$url")
			return 0
		fi
	done <<<"$__ARCHIVE_URLS__"
	return 1
}
get_archive_vers() {
	local url response
	while IFS= read -r url; do
		[ -n "$url" ] || continue
		response=$(req "$url" -) || continue
		_archive_listing_paths "$response"
	done <<<"$__ARCHIVE_URLS__" | sed 's/^[^-]*-//;s/-\(all\|arm64-v8a\|arm-v7a\)\.\(apk\|apkm\)//g' | sort -u
}
get_archive_pkg_name() { echo "$__ARCHIVE_PKG_NAME__"; }

# -------------------- direct --------------------
dl_direct() {
	local url=$1 version=${2// /-} output=$3 arch=$4 _dpi=$5
	if ! grep -q "${version_f#v}-${arch// /}" <<<"$url"; then
		epr "Given direct-dlurl for $output is not compatible. Set proper 'arch' and 'version' options."
		return 1
	fi
	if [ "${url##*.}" = "apkm" ]; then
		req "$url" "${output}.apkm" || return 1
		merge_splits "${output}.apkm" "$output"
	else
		req "$url" "${output}" || return 1
	fi
}
get_direct_vers() { cut -d- -f2 <<<"$__DIRECT_APKNAME__"; }
get_direct_pkg_name() { cut -d- -f1 <<<"$__DIRECT_APKNAME__"; }
get_direct_resp() { __DIRECT_APKNAME__=$(awk -F/ '{print $NF}' <<<"$1"); }
# --------------------------------------------------

_reseam_create_temporary_signing_identity() {
	local identity_dir="${TEMP_DIR}/reseam-signing"
	local key_pem="$identity_dir/temporary-ecdsa.pem"
	RESEAM_SIGNING_KEY="$identity_dir/temporary-ecdsa.pk8"
	local cert_pem="$identity_dir/temporary-ecdsa.x509.pem"
	RESEAM_SIGNING_CERT="$identity_dir/temporary-ecdsa.x509.der"

	if [ -s "$RESEAM_SIGNING_KEY" ] && [ -s "$RESEAM_SIGNING_CERT" ]; then
		local cached_key_pub="$identity_dir/cached-key.pub" cached_cert_pub="$identity_dir/cached-cert.pub"
		if openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -pubout -out "$cached_key_pub" >/dev/null 2>&1 &&
			openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -checkend 3600 -noout >/dev/null 2>&1 &&
			openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -pubkey -noout -out "$cached_cert_pub" >/dev/null 2>&1 &&
			cmp -s "$cached_key_pub" "$cached_cert_pub"; then
			rm -f "$cached_key_pub" "$cached_cert_pub"
			return 0
		fi
		wpr "Cached Reseam signing identity is damaged or mismatched; regenerating it."
		rm -f "$RESEAM_SIGNING_KEY" "$RESEAM_SIGNING_CERT" "$cached_key_pub" "$cached_cert_pub"
	fi
	command -v openssl >/dev/null 2>&1 || {
		epr "OpenSSL is required to create Reseam's temporary ECDSA P-256 signing identity."
		return 1
	}
	mkdir -p "$identity_dir" || return 1
	rm -f "$key_pem" "$RESEAM_SIGNING_KEY" "$cert_pem" "$RESEAM_SIGNING_CERT"
	if ! openssl ecparam -name prime256v1 -genkey -noout -out "$key_pem" ||
		! openssl pkcs8 -topk8 -nocrypt -in "$key_pem" -outform DER -out "$RESEAM_SIGNING_KEY" ||
		! openssl req -new -x509 -key "$key_pem" -out "$cert_pem" -days 2 -subj "/CN=Reseam temporary build key" ||
		! openssl x509 -in "$cert_pem" -outform DER -out "$RESEAM_SIGNING_CERT"; then
		rm -f "$key_pem" "$RESEAM_SIGNING_KEY" "$cert_pem" "$RESEAM_SIGNING_CERT"
		epr "Could not generate Reseam's temporary ECDSA P-256 signing identity."
		return 1
	fi
	chmod 600 "$key_pem" "$RESEAM_SIGNING_KEY" || return 1
	openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -noout >/dev/null || {
		epr "Generated Reseam private key is invalid."
		return 1
	}
}

patch_apk() {
	local stock_input=$1 patched_apk=$2 patcher_args=$3 cli_jar=$4 patches_jar=$5
	# Reseam requires ECDSA P-256; final published APKs are re-signed with the
	# unchanged JHC identity by publish_patched_apk after ABI splitting/alignment.
	if [ "${6-}" = reseam ]; then
		local metadata_file=${7-}
		shift 7
		if [ -z "$metadata_file" ] || [ ! -s "$metadata_file" ] || [ ! -f "${CWD}/ks.jhc.pk8" ] || [ ! -f "${CWD}/ks.jhc.x509.pem" ]; then
			epr "Reseam metadata or the existing final JHC signing identity is missing."
			return 1
		fi
		_reseam_create_temporary_signing_identity || return 1
		local -a cmd=( "$cli_jar" patch "$stock_input" )
		local bundle_path trust_key bundle_count
		bundle_count=$(jq -er '.bundles | if type == "array" then length else error("invalid bundles") end' "$metadata_file") || {
			epr "Could not read Reseam bundle metadata."
			return 1
		}
		if [ "$bundle_count" -eq 0 ]; then
			epr "No Reseam bundles were found in metadata: $metadata_file"
			return 1
		fi
		while IFS=$'\t' read -r bundle_path trust_key; do
			[ -n "$bundle_path" ] || continue
			if [ ! -s "$bundle_path" ] || [ -z "$trust_key" ]; then
				epr "Reseam bundle metadata contains a missing bundle or trust key."
				return 1
			fi
			cmd+=(--bundle "$bundle_path" --trust "$trust_key")
		done < <(jq -r '.bundles[] | [.path,.trust_key] | @tsv' "$metadata_file")
		cmd+=(--output "$patched_apk" --key "$RESEAM_SIGNING_KEY" --cert "$RESEAM_SIGNING_CERT" "$@")
		pr "Patching with Reseam CLI"
		if RUST_LOG=info "${cmd[@]}"; then
			[ -s "$patched_apk" ] || {
				epr "Reseam CLI did not create the expected APK."
				return 1
			}
			return 0
		fi
		rm -f "$patched_apk"
		return 1
	fi

	local cli_name
	local rv_cli_v6=""
	cli_name=$(basename "$cli_jar")
	if [ "${cli_name::8}" = revanced ]; then
		rv_cli_v6="-b"
	fi
	local rvx_anddea=""
	if [ "${rv_brand_f-}" = rvx-anddea ]; then
		rvx_anddea="-OpackageNameYouTube=app.rvx.android.youtube"
	fi
	local tmp_files
	tmp_files="$(mktemp -d -p "$TEMP_DIR")" || return 1
	local cmd="java -jar '$cli_jar' patch '$stock_input' -o '$patched_apk' -p '$patches_jar' -t '$tmp_files' $patcher_args $rvx_anddea $rv_cli_v6"
	pr "Patching with $(basename "$cli_jar")"
	if eval "$cmd"; then
		[ -s "$patched_apk" ] || {
			epr "ReVanced/Morphe CLI did not create the expected APK."
			return 1
		}
		return 0
	fi
	rm -f "$patched_apk"
	return 1
}
check_sig() {
	local file=$1 pkg_name=$2 sig cert_output
	if ! _validate_download_file "$file" "$file"; then
		epr "APK is not a complete, readable ZIP archive: $file"
		return 1
	fi
	cert_output=$(java -jar "$APKSIGNER" verify --verbose --print-certs "$file" 2>&1) || {
		epr "APK signature verification failed: $file; apksigner output: $(tr '\n' ' ' <<<"$cert_output" | cut -c1-1200)"
		return 1
	}
	sig=$(_apksigner_output_certificate_sha256 "$cert_output")
	if [ -z "$sig" ]; then
		local apk_type apk_entries
		apk_type=$(file -b "$file" 2>/dev/null || echo unknown)
		apk_entries=$(unzip -Z1 "$file" 2>/dev/null | grep -E '(^META-INF/|APK Sig Block|^AndroidManifest.xml$)' | head -12 | tr '\n' ' ')
		epr "APK has no extractable signing certificate: $file; file=$apk_type; signature-related entries=$apk_entries; apksigner output: $(tr '\n' ' ' <<<"$cert_output" | cut -c1-1200)"
		return 1
	fi
	if grep -qF "$pkg_name" sig.txt; then
		echo "$pkg_name signature: $sig"
		grep -qFx "$sig $pkg_name" sig.txt || {
			epr "APK signer does not match the pinned certificate for '$pkg_name'."
			return 1
		}
	fi
}

_check_stock_source_signature() {
	local stock_apk=$1 pkg_name=$2 temp_dir apk base_sig current_sig sig_error
	if [ -s "${stock_apk}.apkm" ]; then
		_validate_apkm_bundle "${stock_apk}.apkm" || {
			epr "Downloaded APKM bundle is structurally invalid: ${stock_apk}.apkm"
			return 1
		}
		temp_dir=$(mktemp -d "${TEMP_DIR}/stock-signature.XXXXXX") || return 1
		if ! unzip -qq "${stock_apk}.apkm" '*.apk' -d "$temp_dir" || [ ! -s "$temp_dir/base.apk" ]; then
			rm -rf "$temp_dir"
			epr "Could not extract base.apk from stock APKM bundle."
			return 1
		fi
		if ! sig_error=$(check_sig "$temp_dir/base.apk" "$pkg_name" 2>&1); then
			rm -rf "$temp_dir"
			epr "Stock APKM base.apk signature check failed: $sig_error"
			return 1
		fi
		base_sig=$(_apksigner_output_certificate_sha256 "$(java -jar "$APKSIGNER" verify --print-certs "$temp_dir/base.apk" 2>/dev/null)")
		[ -n "$base_sig" ] || { rm -rf "$temp_dir"; epr "Stock APKM base.apk has no signer certificate."; return 1; }
		while IFS= read -r -d '' apk; do
			if ! sig_error=$(check_sig "$apk" "$pkg_name" 2>&1); then
				rm -rf "$temp_dir"
				epr "Stock APKM split signature check failed (${apk##*/}): $sig_error"
				return 1
			fi
			current_sig=$(_apksigner_output_certificate_sha256 "$(java -jar "$APKSIGNER" verify --print-certs "$apk" 2>/dev/null)")
			if [ -z "$current_sig" ] || [ "$current_sig" != "$base_sig" ]; then
				rm -rf "$temp_dir"
				epr "Stock APKM split signer differs from base.apk (${apk##*/})."
				return 1
			fi
		done < <(find "$temp_dir" -type f -name '*.apk' -print0)
		rm -rf "$temp_dir"
		_write_download_digest "${stock_apk}.apkm" || return 1
		return 0
	fi
	if ! sig_error=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
		epr "Stock APK signature check failed: $sig_error"
		return 1
	fi
	_write_download_digest "$stock_apk"
}

build_reseam() {
	eval "declare -A args=${1#*=}"
	local version="" pkg_name=""
	local version_mode=${args[version]} app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]} arch=${args[arch]} arch_f=${args[arch]// /}
	local arch_group=${args[arch_group]-${args[arch]}}
	local rv_brand_f=${args[rv_brand],,}
	rv_brand_f=${rv_brand_f// /-}
	local dl_from=${args[dl_from]-}
	local tried_dl=()

	if [ "${args[build_mode]}" != apk ]; then
		epr "Reseam profiles currently support build-mode = \"apk\" only."
		return 1
	fi

	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi
	if [ -z "$pkg_name" ]; then
		epr "empty package name, not building ${table}."
		return 1
	fi
	pr "Package name of '${table}' is '$pkg_name'"

	local get_latest_ver=false
	case "$version_mode" in
		auto)
			version=$(reseam_supported_version "${args[reseam_meta_file]}" "$pkg_name")
			if [ -z "$version" ]; then
				epr "No supported version for '$pkg_name' was found in the Reseam release index."
				return 1
			fi
			;;
		latest)
			get_latest_ver=true
			;;
		experimental)
			epr "Reseam does not support version='experimental'. Use version='auto' or specify a version."
			return 1
			;;
		*)
			version=$version_mode
			;;
	esac
	if [ "$get_latest_ver" = true ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		local pkgvers
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		return 1
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ -e "$stock_apk" ] && ! _validate_download_file "$stock_apk" "$stock_apk"; then
		wpr "Cached stock APK is damaged; removing it: $stock_apk"
		rm -f "$stock_apk"
	fi
	if [ -e "${stock_apk}.apkm" ] && ! _validate_apkm_bundle "${stock_apk}.apkm"; then
		wpr "Cached stock APKM is damaged; removing it: ${stock_apk}.apkm"
		rm -f "${stock_apk}.apkm"
	fi
	if [ ! -f "$stock_apk" ] && [ -s "${stock_apk}.apkm" ]; then
		merge_splits "${stock_apk}.apkm" "$stock_apk" || return 1
	fi
	if [ -f "$stock_apk" ] || [ -f "${stock_apk}.apkm" ]; then
		if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
			wpr "Cached stock package failed signature validation; downloading it again: $stock_apk"
			rm -f "$stock_apk" "${stock_apk}.apkm"
		fi
	fi
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
				wpr "Downloaded stock package failed signature validation from '${dl_p}'; retrying this source once."
				rm -f "$stock_apk" "${stock_apk}.apkm"
				if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver" ||
					! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
					epr "Stock package from '${dl_p}' failed validation after retry."
					rm -f "$stock_apk" "${stock_apk}.apkm"
					continue
				fi
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock APK not found ($stock_apk)"
			return 1
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null || return 1
		if ! sig_op=$(check_sig "${stock_apk}-zip/base.apk" "$pkg_name" 2>&1); then
			epr "Not building ${table}, stock APK signature mismatch: $sig_op"
			rm -rf "${stock_apk}-zip"
			return 1
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building ${table}, stock APK signature mismatch: $sig_op"
			return 1
		fi
	fi

	log "${table}: ${version}"
	local patcher_args=() catalog_file
	catalog_file=$(reseam_catalog "${args[cli]}" "${args[reseam_meta_file]}") || return 1
	reseam_selection_args "$catalog_file" "${args[included_patches]}" "${args[excluded_patches]}" "${args[exclusive_patches]}" "${args[reseam_options_file]-}" patcher_args || return 1

	case "$arch" in
		arm64-v8a) patcher_args+=(--abi arm64-v8a) ;;
		arm-v7a) patcher_args+=(--abi armeabi-v7a) ;;
		x86_64) patcher_args+=(--abi x86_64) ;;
		x86) patcher_args+=(--abi x86) ;;
	esac

	while IFS= read -r custom_arg; do
		[ -n "$custom_arg" ] && patcher_args+=("$custom_arg")
	done < <(jq -r '.[]' <<<"${args[reseam_args]}")
	reseam_validate_cli_args "$catalog_file" "${patcher_args[@]}" || return 1

	local patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}.apk"
	local apk_output="${BUILD_DIR}/${app_name_l}-${arch_f}-${rv_brand_f}.apk"
	if ! patch_apk "$stock_apk" "$patched_apk" "" "${args[cli]}" "" reseam "${args[reseam_meta_file]}" "${patcher_args[@]}"; then
		epr "Building '${table}' failed."
		return 1
	fi
	if ! publish_patched_apk "$patched_apk" "$app_name_l" "$rv_brand_f" "$arch_group" "$arch" "$pkg_name" true "${args[output_package_name]-}"; then
		epr "APK post-processing failed for '${table}'."
		return 1
	fi
	pr "Built ${table} (non-root) with Reseam."
}

build_rv() {
	eval "declare -A args=${1#*=}"
	if [ "${args[patcher]-revanced-morphe}" = reseam ]; then
		build_reseam "$1"
		return $?
	fi
	local version="" pkg_name=""
	local mode_arg=${args[build_mode]} version_mode=${args[version]}
	local app_name=${args[app_name]}
	local app_name_l=${app_name,,}
	app_name_l=${app_name_l// /-}
	local table=${args[table]}
	local dl_from=${args[dl_from]}
	local arch=${args[arch]}
	local arch_group=${args[arch_group]-${args[arch]}}
	local arch_f="${arch// /}"

	local p_patcher_args=()
	if [ "${args[excluded_patches]}" ]; then p_patcher_args+=("$(join_args "${args[excluded_patches]}" -d)"); fi
	if [ "${args[included_patches]}" ]; then p_patcher_args+=("$(join_args "${args[included_patches]}" -e)"); fi
	[ "${args[exclusive_patches]}" = true ] && p_patcher_args+=("--exclusive")

	local tried_dl=()
	if [ "${args[pkg_name]}" ]; then
		pkg_name="${args[pkg_name]}"
	else
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}" || ! pkg_name=$(get_"${dl_p}"_pkg_name); then
				args[${dl_p}_dlurl]=""
				epr "ERROR: Could not find ${table} in ${dl_p}"
				continue
			fi
			tried_dl+=("$dl_p")
			dl_from=$dl_p
			break
		done
	fi

	if [ -z "$pkg_name" ]; then
		epr "empty pkg name, not building ${table}."
		return 1
	fi
	pr "Package name of '${table}' is '$pkg_name'"
	local list_patches

	local is_experimental="false"
	if [ "$version_mode" = "experimental" ]; then is_experimental="true"; fi
	list_patches=$(patches_list "$cli_jar" "$patches_jar" "$pkg_name" "$is_experimental") || return 1
	local get_latest_ver=false
	if isoneof "$version_mode" "auto" "experimental"; then
		if ! version=$(get_patch_last_supported_ver "$list_patches" "$pkg_name" "${args[included_patches]}" "$is_experimental"); then
			epr "get_patch_last_supported_ver failed '$list_patches'"
			return 1
		elif [ -z "$version" ]; then get_latest_ver="true"; fi
	elif [ "$version_mode" = "latest" ]; then
		get_latest_ver="true"
		p_patcher_args+=("-f")
	else
		version=$version_mode
		p_patcher_args+=("-f")
	fi
	if [ $get_latest_ver = "true" ]; then
		if ! isoneof "$dl_from" "${tried_dl[@]}"; then
			if ! get_"${dl_from}"_resp "${args[${dl_from}_dlurl]}"; then
				abort "ERROR: Could not get '${table}' from '${dl_from}'"
			fi
		fi
		pkgvers=$(get_"${dl_from}"_vers)
		version=$(get_highest_ver <<<"$pkgvers") || version=$(head -1 <<<"$pkgvers")
	fi
	if [ -z "$version" ]; then
		epr "empty version, not building ${table}."
		return 1
	fi

	if [ "$mode_arg" = module ]; then
		build_mode_arr=(module)
	elif [ "$mode_arg" = apk ]; then
		build_mode_arr=(apk)
	elif [ "$mode_arg" = both ]; then
		build_mode_arr=(apk module)
	fi

	pr "Choosing version '${version}' for ${table}"
	local version_f=${version// /}
	version_f=${version_f#v}
	local stock_apk="${TEMP_DIR}/${pkg_name}-${version_f}-${arch_f}.apk"
	if [ -e "$stock_apk" ] && ! _validate_download_file "$stock_apk" "$stock_apk"; then
		wpr "Cached stock APK is damaged; removing it: $stock_apk"
		rm -f "$stock_apk"
	fi
	if [ -e "${stock_apk}.apkm" ] && ! _validate_apkm_bundle "${stock_apk}.apkm"; then
		wpr "Cached stock APKM is damaged; removing it: ${stock_apk}.apkm"
		rm -f "${stock_apk}.apkm"
	fi
	if [ ! -f "$stock_apk" ] && [ -s "${stock_apk}.apkm" ]; then
		merge_splits "${stock_apk}.apkm" "$stock_apk" || return 1
	fi
	if [ -f "$stock_apk" ] || [ -f "${stock_apk}.apkm" ]; then
		if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
			wpr "Cached stock package failed signature validation; downloading it again: $stock_apk"
			rm -f "$stock_apk" "${stock_apk}.apkm"
		fi
	fi
	if [ ! -f "$stock_apk" ]; then
		for dl_p in "${DL_SRCS[@]}"; do
			if [ -z "${args[${dl_p}_dlurl]}" ]; then continue; fi
			pr "Downloading '${table}' from '${dl_p}'"
			if ! isoneof "$dl_p" "${tried_dl[@]}"; then
				if ! get_"${dl_p}"_resp "${args[${dl_p}_dlurl]}"; then
					epr "ERROR: Could not get '${table}' from '${dl_p}'"
					continue
				fi
			fi
			if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver"; then
				epr "ERROR: Could not download '${table}' from '${dl_p}' with version '${version}', arch '${arch}', dpi '${args[dpi]}'"
				continue
			fi
			if ! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
				wpr "Downloaded stock package failed signature validation from '${dl_p}'; retrying this source once."
				rm -f "$stock_apk" "${stock_apk}.apkm"
				if ! dl_"${dl_p}" "${args[${dl_p}_dlurl]}" "$version" "$stock_apk" "$arch" "${args[dpi]}" "$get_latest_ver" ||
					! _check_stock_source_signature "$stock_apk" "$pkg_name"; then
					epr "Stock package from '${dl_p}' failed validation after retry."
					rm -f "$stock_apk" "${stock_apk}.apkm"
					continue
				fi
			fi
			break
		done
		if [ ! -f "$stock_apk" ]; then
			epr "Stock apk not found ($stock_apk)"
			return 1
		fi
	fi

	local sig_op
	if [ -f "${stock_apk}.apkm" ]; then
		rm -rf "${stock_apk}-zip" || :
		unzip -j "${stock_apk}.apkm" -d "${stock_apk}-zip" >/dev/null || return 1
		local a="${stock_apk}-zip/base.apk"
		if ! sig_op=$(check_sig "$a" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$a': $sig_op"
			return 1
		fi
		rm -rf "${stock_apk}-zip" || :
	else
		if ! sig_op=$(check_sig "$stock_apk" "$pkg_name" 2>&1); then
			epr "Not building $table, apk signature mismatch '$stock_apk': $sig_op"
			return 1
		fi
	fi
	log "${table}: ${version}"
	if [ "${args[patcher_args]}" ]; then p_patcher_args+=("${args[patcher_args]}"); fi

	local branding_patch
	branding_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "custom branding" || :) branding_patch=${branding_patch#*: }
	if [[ ${p_patcher_args[*]} =~ $branding_patch ]]; then
		branding_patch=""
	fi

	local microg_patch
	microg_patch=$(grep "^Name: " <<<"$list_patches" | grep -i "gmscore\|microg" || :) microg_patch=${microg_patch#*: }
	if [ -n "$microg_patch" ] && [[ ${p_patcher_args[*]} =~ $microg_patch ]]; then
		wpr "Cannot include/exclude microg patch as that's done by rvmm builder automatically."
		p_patcher_args=("${p_patcher_args[@]//-[ei] ${microg_patch}/}")
	fi

	local patcher_args patched_apk build_mode
	local rv_brand_f=${args[rv_brand],,}
	rv_brand_f=${rv_brand_f// /-}
	for build_mode in "${build_mode_arr[@]}"; do
		patcher_args=("${p_patcher_args[@]}")
		pr "Building '${table}' in '$build_mode' mode"
		if [ -n "$microg_patch" ]; then
			patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}-${build_mode}.apk"
		else
			patched_apk="${TEMP_DIR}/${app_name_l}-${rv_brand_f}-${version_f}-${arch_f}.apk"
		fi

		if [ "$build_mode" = "apk" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-e \"${microg_patch}\"")
			fi
		elif [ "$build_mode" = "module" ]; then
			if [ -n "$microg_patch" ]; then
				patcher_args+=("-d \"${microg_patch}\"")
			fi
			if [ -n "$branding_patch" ]; then
				patcher_args+=("-d \"${branding_patch}\"")
			fi
		else
			abort unreachable
		fi

		if [ "${args[enable_update_checks]}" = "true" ] && [ "$build_mode" = "apk" ] &&
			[ -n "${GITHUB_REPOSITORY-}" ] && [ -n "${NEXT_VER_CODE-}" ]; then
			local p="$TEMP_DIR/jhc-update-check.mpp"
			if [ ! -f $p ]; then
				local resp dlurl
				resp=$(gh_req "https://api.github.com/repos/j-hc/morphe-jhc-update-check-patch/releases/latest" -) || return 1
				dlurl=$(jq -e -r '.assets[0] | .browser_download_url' <<<"$resp") || return 1
				gh_dl $p "$dlurl" >/dev/null || return 1
			fi
			patcher_args+=("-p '$p'")
			patcher_args+=("-e 'j-hc Update Check'")
			patcher_args+=("-e 'j-hc Update Check Res' -OcurrentTag='\"${NEXT_VER_CODE}\"' -OupdateRepo='\"${GITHUB_REPOSITORY}\"'")
		fi

		if grep -Fq -- '--striplibs' <<<"$(java 2>&1 -jar "$cli_jar" patch)"; then
			# bug in --striplibs ?
			if [ "$build_mode" = "module" ]; then
				patcher_args+=("--striplibs mips")
			else
				if [ "$arch" = "arm64-v8a" ]; then
					patcher_args+=("--striplibs arm64-v8a")
				elif [ "$arch" = "arm-v7a" ]; then
					patcher_args+=("--striplibs armeabi-v7a")
				elif [ "$arch" = "x86" ]; then
					patcher_args+=("--striplibs x86")
				elif [ "$arch" = "x86_64" ]; then
					patcher_args+=("--striplibs x86_64")
				#else
					#patcher_args+=("--striplibs arm64-v8a,armeabi-v7a")
				fi
			fi
		fi

		local apk_output="${BUILD_DIR}/${app_name_l}-${rv_brand_f}-v${version_f}-${arch_f}.apk"
		if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
			if ! patch_apk "$stock_apk" "$patched_apk" "${patcher_args[*]}" "${args[cli]}" "${args[ptjar]}"; then
				epr "Building '${table}' failed!"
				return 1
			fi
		fi
		if [ "$build_mode" = apk ]; then
			#if [ "${NORB:-}" != true ] || { [ ! -f "$patched_apk" ] && [ ! -f "$apk_output" ]; }; then
				#mv -f "$patched_apk" "$apk_output"
			#else
				#cp -f "$patched_apk" "$apk_output"
			#fi
			if ! publish_patched_apk "$patched_apk" "$app_name_l" "$rv_brand_f" "$arch_group" "$arch" "$pkg_name" true "${args[output_package_name]-}"; then
				epr "APK post-processing failed for '${table}'."
				return 1
			fi
			pr "Built ${table} (non-root)."
			continue
		fi
		local base_template
		base_template=$(mktemp -d -p "$TEMP_DIR")
		cp -a $MODULE_TEMPLATE_DIR/. "$base_template"
		local upj="${table,,}-update.json"

		module_config "$base_template" "$pkg_name" "$version" "$arch"

		local patches_ver="${patches_jar##*-}"
		module_prop \
			"${args[module_prop_name]}" \
			"${app_name} ${args[rv_brand]}" \
			"${version} (patches ${patches_ver})" \
			"${app_name} ${args[rv_brand]} module" \
			"https://raw.githubusercontent.com/${GITHUB_REPOSITORY-}/update/${upj}" \
			"$base_template"

		local module_output="${app_name_l}-${rv_brand_f}-module-v${version_f}-${arch_f}.zip"
		pr "Packing module ${table}"
		cp -f "$patched_apk" "${base_template}/base.apk"

		if [ "${args[include_stock]}" != "disable" ]; then
			mkdir -p "${base_template}/stock/"
			if [ "${args[include_stock]}" = "merged" ]; then
				cp -f "$stock_apk" "${base_template}/stock/base.apk"
			elif [ "${args[include_stock]}" = "split" ]; then
				if [ ! -f "${stock_apk}.apkm" ]; then
					epr "Cannot include as 'split' because stock apk of $table_name is not a bundle"
					return 1
				fi
				if [ "$arch" = "arm64-v8a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "arm-v7a" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				elif [ "$arch" = "x86_64" ]; then
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86.apk' -x '*arm64_v8a.apk' -x '*armeabi_v7a.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				else
					unzip -j "${stock_apk}.apkm" '*.apk' -x '*x86_64.apk' -x '*x86.apk' -d "${base_template}/stock/" >/dev/null 2>&1
				fi
			fi
		fi

		pushd >/dev/null "$base_template" || abort "Module template dir not found"
		zip -"$COMPRESSION_LEVEL" -FSqr "${CWD}/${BUILD_DIR}/${module_output}" .
		popd >/dev/null || :
		pr "Built ${table} (root): '${BUILD_DIR}/${module_output}'"
	done
}

list_args() { tr -d '\t\r' <<<"$1" | tr -s ' ' | sed 's/" "/"\n"/g' | sed 's/\([^"]\)"\([^"]\)/\1'\''\2/g' | grep -v '^$' || :; }
join_args() { list_args "$1" | sed "s/^/${2} /" | paste -sd " " - || :; }

module_config() {
	local ma=""
	if [ "$4" = "arm64-v8a" ]; then
		ma="arm64"
	elif [ "$4" = "arm-v7a" ]; then
		ma="arm"
	fi
	echo "PKG_NAME=$2
PKG_VER=$3
MODULE_ARCH=$ma" >"$1/config"
}
module_prop() {
	echo "id=${1}
name=${2}
version=v${3}
versionCode=${NEXT_VER_CODE}
author=j-hc
description=${4}" >"${6}/module.prop"

	if [ "$ENABLE_MODULE_UPDATE" = true ]; then echo "updateJson=${5}" >>"${6}/module.prop"; fi
}


# Shared Reseam and APK publishing helpers.
source "${CWD}/lib/patch-format.sh"
source "${CWD}/lib/reseam.sh"
source "${CWD}/lib/apk.sh"
