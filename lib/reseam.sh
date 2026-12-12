#!/usr/bin/env bash
# Reseam release, bundle-catalog and selection helpers.

reseam_release_json() {
	patch_release_json "$1" "$2"
}

get_reseam_prebuilts() {
	local cli_src=$1 cli_ver=$2 bundle_sources_json=$3 patches_ver=$4 configured_index_url="${5-}"
	local cli_release cli_tag cli_asset cli_url cli_digest cli_dir cli_file meta_dir meta_file
	local source release tag assets index_asset index_digest index_url index_file trust_key
	local bundle_name bundle_url bundle_digest bundle_file slug changelog marker key
	if [ "$OS" != "GNU/Linux" ] || [ "$(uname -m)" != "x86_64" ]; then
		epr "Reseam requires the Linux x86_64 CLI. Use GitHub Actions on ubuntu-latest for this patcher."
		return 1
	fi
	if ! jq -e 'type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))' <<<"$bundle_sources_json" >/dev/null; then
		epr "reseam-bundles must be a non-empty array of owner/repository strings."
		return 1
	fi
	if [ -n "$configured_index_url" ] && [[ "$configured_index_url" != https://* ]]; then
		epr "reseam-index-url must use HTTPS."
		return 1
	fi
	cli_release=$(reseam_release_json "$cli_src" "$cli_ver") || return 1
	cli_tag=$(jq -er '.tag_name | strings' <<<"$cli_release") || return 1
	cli_asset=$(jq -ce '[.assets[]? | select(.name == "reseam-linux-x64")] | if length == 1 then .[0] else error("Expected one reseam-linux-x64 asset") end' <<<"$cli_release") || return 1
	cli_url=$(jq -er '.browser_download_url' <<<"$cli_asset") || return 1
	cli_digest=$(jq -r '.digest // empty' <<<"$cli_asset")
	cli_dir="$TEMP_DIR/reseam-cli-${cli_src//\//-}"
	mkdir -p "$cli_dir" || return 1
	cli_file="$cli_dir/reseam-${cli_tag#v}-linux-x64"
	gh_dl "$cli_file" "$cli_url" "$cli_digest" >&2 || return 1
	chmod +x "$cli_file" || return 1

	meta_dir="$TEMP_DIR/reseam-bundles"
	mkdir -p "$meta_dir" || return 1
	key=$(printf '%s\n%s\n%s\n' "$bundle_sources_json" "$patches_ver" "$configured_index_url" | sha256sum | cut -d' ' -f1) || return 1
	meta_file="$meta_dir/$key.json"
	local meta_tmp="$meta_file.tmp.$$"
	printf '{"bundles":[]}\n' >"$meta_tmp" || return 1
	while IFS= read -r source; do
		[ -n "$source" ] || continue
		release=$(reseam_release_json "$source" "$patches_ver") || { rm -f "$meta_tmp"; return 1; }
		tag=$(jq -er '.tag_name | strings' <<<"$release") || { rm -f "$meta_tmp"; return 1; }
		assets=$(jq -c '[.assets[]? | select(.name | endswith(".reseam"))]' <<<"$release") || { rm -f "$meta_tmp"; return 1; }
		if [ "$(jq 'length' <<<"$assets")" -lt 1 ]; then
			epr "Release $source@$tag has no .reseam bundle assets."
			rm -f "$meta_tmp"
			return 1
		fi
		index_url=$configured_index_url
		index_digest=""
		if [ -z "$index_url" ]; then
			index_asset=$(jq -ce '[.assets[]? | select(.name == "patches.json")] | if length == 1 then .[0] else empty end' <<<"$release") || index_asset=""
			if [ -n "$index_asset" ]; then
				index_url=$(jq -er '.browser_download_url' <<<"$index_asset") || { rm -f "$meta_tmp"; return 1; }
				index_digest=$(jq -r '.digest // empty' <<<"$index_asset")
			elif [ "$source" = "Reseam/patches" ]; then
				index_url="https://api.reseam.app/patches.json"
			else
				epr "Release $source@$tag has no unique patches.json; configure reseam-index-url."
				rm -f "$meta_tmp"
				return 1
			fi
		fi
		if [[ "$index_url" != https://* ]]; then
			epr "The Reseam index URL for '$source' must use HTTPS."
			rm -f "$meta_tmp"
			return 1
		fi
		slug="${source//\//-}"
		local version_slug="${tag//[^A-Za-z0-9._-]/_}"
		local source_dir="$meta_dir/$slug/$version_slug"
		mkdir -p "$source_dir" || { rm -f "$meta_tmp"; return 1; }
		index_file="$source_dir/patches.json"
		gh_dl "$index_file" "$index_url" "$index_digest" >&2 || { rm -f "$meta_tmp"; return 1; }
		if ! trust_key=$(jq -er '.bundle.public_key | strings | select(test("^[[:xdigit:]]{64}$"))' "$index_file"); then
			wpr "Cached Reseam index failed schema validation; downloading it again: $index_file"
			rm -f "$index_file"
			if ! gh_dl "$index_file" "$index_url" "$index_digest" >&2 ||
				! trust_key=$(jq -er '.bundle.public_key | strings | select(test("^[[:xdigit:]]{64}$"))' "$index_file"); then
				epr "Downloaded Reseam index does not contain a valid bundle public key."
				rm -f "$index_file" "$meta_tmp"
				return 1
			fi
		fi
		while IFS=
			[[ "$bundle_name" =~ ^[A-Za-z0-9._-]+\.reseam$ ]] || {
				epr "Unsafe Reseam bundle asset name '$bundle_name'."
				rm -f "$meta_tmp"
				return 1
			}
			bundle_file="$source_dir/$bundle_name"
			if ! gh_dl "$bundle_file" "$bundle_url" "$bundle_digest" >&2; then
				rm -f "$meta_tmp"
				return 1
			fi
			# The Reseam CLI verifies the bundle signature and its contents against
			# the public key from patches.json. A ZIP/header check is not sufficient.
			if ! "$cli_file" bundle list "$bundle_file" --trust "$trust_key" --json >"$bundle_file.validation.json" 2>/dev/null ||
				! jq -e '.patches | type == "array"' "$bundle_file.validation.json" >/dev/null 2>&1; then
				wpr "Cached Reseam bundle failed signature/content validation; downloading it again: $bundle_name"
				rm -f "$bundle_file" "$bundle_file.validation.json"
				if ! gh_dl "$bundle_file" "$bundle_url" "$bundle_digest" >&2 ||
					! "$cli_file" bundle list "$bundle_file" --trust "$trust_key" --json >"$bundle_file.validation.json" 2>/dev/null ||
					! jq -e '.patches | type == "array"' "$bundle_file.validation.json" >/dev/null 2>&1; then
					rm -f "$bundle_file" "$bundle_file.validation.json" "$meta_tmp"
					epr "Downloaded Reseam bundle failed cryptographic or structural validation: $bundle_name"
					return 1
				fi
			fi
			rm -f "$bundle_file.validation.json"
			jq --arg source "$source" --arg tag "$tag" --arg path "$bundle_file" --arg index "$index_file" --arg trust "$trust_key" --arg url "$index_url" --arg asset "$bundle_name" \
				'.bundles += [{source:$source,tag:$tag,asset:$asset,path:$path,index_file:$index,index_url:$url,trust_key:$trust}]' \
				"$meta_tmp" >"$meta_tmp.next" || { rm -f "$meta_tmp" "$meta_tmp.next"; return 1; }
			mv -f "$meta_tmp.next" "$meta_tmp" || { rm -f "$meta_tmp"; return 1; }
		done < <(jq -r '.[] | [.name,.browser_download_url,(.digest // "")] | @tsv' <<<"$assets")
		changelog="$meta_dir/changelog.md"
		marker="Reseam patches: $source@$tag"
		if ! grep -Fqx "$marker" "$changelog" 2>/dev/null; then
			{
				printf '%s\n' "$marker"
				printf '[Changelog](https://github.com/%s/releases/tag/%s)\n' "$source" "$tag"
			} >>"$changelog"
		fi
	done < <(jq -r '.[]' <<<"$bundle_sources_json")
	mv -f "$meta_tmp" "$meta_file" || return 1
	local cli_marker="CLI: Reseam ${cli_tag#v}"
	local cli_changelog="$meta_dir/changelog.md"
	if ! grep -Fqx "$cli_marker" "$cli_changelog" 2>/dev/null; then
		printf '%s\n' "$cli_marker" >>"$cli_changelog"
	fi
	printf '%s %s %s\n' "$cli_file" "$cli_tag" "$meta_file"
}

reseam_catalog() {
	local cli=$1 metadata_file=$2 work_dir catalog_file bundle trust_file current index=0
	local -a catalog_files=()
	work_dir=$(mktemp -d -p "$TEMP_DIR" "reseam-catalog.tmp.XXXXXX") || return 1
	catalog_file="$work_dir/catalog.json"
	while IFS=$'\t' read -r bundle trust_file; do
		[ -n "$bundle" ] || continue
		current="$work_dir/$index.json"
		if ! "$cli" bundle list "$bundle" --trust "$trust_file" --json >"$current"; then
			epr "Could not inspect Reseam bundle '$bundle'."
			rm -rf "$work_dir"
			return 1
		fi
		if ! jq -e '.patches | type == "array"' "$current" >/dev/null; then
			epr "Reseam returned an invalid patch catalog for '$bundle'."
			rm -rf "$work_dir"
			return 1
		fi
		catalog_files+=("$current")
		index=$((index + 1))
	done < <(jq -r '.bundles[] | [.path,.trust_key] | @tsv' "$metadata_file")
	if [ "${#catalog_files[@]}" -eq 0 ]; then
		epr "No Reseam bundles were loaded."
		rm -rf "$work_dir"
		return 1
	fi
	if ! jq -s '
		def same_patch($left; $right):
			($left.id != null and $right.id != null and $left.id == $right.id)
			or (($left.id == null or $right.id == null)
				and $left.name != null and $right.name != null and $left.name == $right.name);
		reduce (.[].patches[]) as $patch
			({patches: []};
				if any(.patches[]; same_patch(.; $patch)) then
					if any(.patches[]; same_patch(.; $patch) and . != $patch) then
						error("conflicting definitions for Reseam patch: " + ($patch.name // $patch.id // "unknown"))
					else . end
				else .patches += [$patch] end)
	' "${catalog_files[@]}" >"$catalog_file"; then
		epr "Could not merge Reseam patch catalogs without conflicts."
		rm -rf "$work_dir"
		return 1
	fi
	printf '%s\n' "$catalog_file"
}

reseam_known_patch() {
	jq -e --arg name "$2" 'any(.patches[]; .name == $name or .id == $name)' "$1" >/dev/null 2>&1
}

reseam_known_option() {
	jq -e --arg name "$2" --arg key "$3" \
		'any(.patches[]; (.name == $name or .id == $name) and any(.options[]?; .key == $key))' \
		"$1" >/dev/null 2>&1
}

# reseam_selection_args <catalog.json> <included> <excluded> <exclusive> <options-file> <array-name>
reseam_selection_args() {
	local catalog=$1 included=$2 excluded=$3 exclusive=$4 options_file=$5 output_name=$6
	local -n output_args=$output_name
	local patch_name patch_flag kind patch key value source
	[ "$exclusive" != true ] || output_args+=(--preset none)
	for kind in included excluded; do
		source=$included
		patch_flag=--enable
		[ "$kind" = excluded ] && { source=$excluded; patch_flag=--disable; }
		while IFS= read -r patch_name; do
			single_quote="'"
			double_quote='"'
			patch_name=${patch_name#"$single_quote"}
			patch_name=${patch_name%"$single_quote"}
			patch_name=${patch_name#"$double_quote"}
			patch_name=${patch_name%"$double_quote"}
			[ -n "$patch_name" ] || continue
			if ! reseam_known_patch "$catalog" "$patch_name"; then
				epr "Reseam bundle does not contain configured patch '$patch_name'."
				return 1
			fi
			output_args+=("$patch_flag" "$patch_name")
		done < <(list_args "$source")
	done
	if [ -n "$options_file" ]; then
		[ -f "$options_file" ] || { epr "Reseam options file not found: '$options_file'."; return 1; }
		jq -e 'type == "object" and (.patches | type == "object")' "$options_file" >/dev/null || {
			epr "Reseam options file must contain an object named 'patches'."
			return 1
		}
		while IFS=$'\t' read -r kind patch key value; do
			[ -n "$kind" ] || continue
			if ! reseam_known_patch "$catalog" "$patch"; then
				epr "Reseam options file selects unknown patch '$patch'."
				return 1
			fi
			case "$kind" in
				enable|disable)
					if [ "$kind" = enable ]; then output_args+=(--enable "$patch"); else output_args+=(--disable "$patch"); fi
					;;
				option)
					if ! reseam_known_option "$catalog" "$patch" "$key"; then
						epr "Reseam patch '$patch' does not expose option '$key'."
						return 1
					fi
					output_args+=(--option "$patch.$key=$value")
					;;
			esac
		done < <(jq -r '
			.patches | to_entries[] | .key as $patch | .value as $value
			| (if $value.enabled == true then "enable\t\($patch)\t\t" elif $value.enabled == false then "disable\t\($patch)\t\t" else empty end),
			  (($value.options // {}) | to_entries[] | "option\t\($patch)\t\(.key)\t\(.value | tostring)")
		' "$options_file")
	fi
}


reseam_supported_version() {
	local metadata_file=$1 pkg_name=$2 index_file tag version
	local versions=()
	while IFS=$'\t' read -r index_file tag; do
		[ -f "$index_file" ] || continue
		while IFS= read -r version; do
			[ -n "$version" ] && versions+=("$version")
		done < <(jq -r --arg pkg "$pkg_name" --arg tag "$tag" '
			.releases[]?
			| select((.version | tostring | ltrimstr("v")) == ($tag | ltrimstr("v")))
			| .patches[]?
			| .compatibility.packages[]?
			| select(.package == $pkg)
			| .versions[]?
			| select(test("^[0-9]+(\\.[0-9]+){2,3}$"))
		' "$index_file")
	done < <(jq -r '.bundles[] | [.index_file,.tag] | @tsv' "$metadata_file" | awk -F'\t' '!seen[$1 FS $2]++')
	if [ "${#versions[@]}" -eq 0 ]; then
		return 0
	fi
	printf '%s\n' "${versions[@]}" | sort -V | tail -n 1
}


reseam_validate_cli_args() {
	local catalog=$1
	shift
	local -a custom_args=("$@")
	local i flag value left patch key
	for ((i=0; i<${#custom_args[@]}; i++)); do
		flag=${custom_args[$i]}
		case "$flag" in
			--enable|--disable)
				((i + 1 < ${#custom_args[@]})) || { epr "Missing patch name after '$flag' in reseam-args."; return 1; }
				value=${custom_args[$((i + 1))]}
				reseam_known_patch "$catalog" "$value" || { epr "reseam-args references unknown patch '$value'."; return 1; }
				;;
			--option)
				((i + 1 < ${#custom_args[@]})) || { epr "Missing patch option after --option in reseam-args."; return 1; }
				value=${custom_args[$((i + 1))]}
				left=${value%%=*}
				[[ "$left" == *.* && "$value" == *=* ]] || { epr "Invalid Reseam option assignment '$value'; expected Patch.option=value."; return 1; }
				patch=${left%.*}
				key=${left##*.}
				if ! reseam_known_option "$catalog" "$patch" "$key"; then
					epr "reseam-args references unknown option '$key' for patch '$patch'."
					return 1
				fi
				;;
		esac
	done
}
\t' read -r bundle_name bundle_url bundle_digest; do
			[[ "$bundle_name" =~ ^[A-Za-z0-9._-]+\.reseam$ ]] || {
				epr "Unsafe Reseam bundle asset name '$bundle_name'."
				rm -f "$meta_tmp"
				return 1
			}
			bundle_file="$source_dir/$bundle_name"
			if ! gh_dl "$bundle_file" "$bundle_url" "$bundle_digest" >&2; then
				rm -f "$meta_tmp"
				return 1
			fi
			# The Reseam CLI verifies the bundle signature and its contents against
			# the public key from patches.json. A ZIP/header check is not sufficient.
			if ! "$cli_file" bundle list "$bundle_file" --trust "$trust_key" --json >"$bundle_file.validation.json" 2>/dev/null ||
				! jq -e '.patches | type == "array"' "$bundle_file.validation.json" >/dev/null 2>&1; then
				wpr "Cached Reseam bundle failed signature/content validation; downloading it again: $bundle_name"
				rm -f "$bundle_file" "$bundle_file.validation.json"
				if ! gh_dl "$bundle_file" "$bundle_url" "$bundle_digest" >&2 ||
					! "$cli_file" bundle list "$bundle_file" --trust "$trust_key" --json >"$bundle_file.validation.json" 2>/dev/null ||
					! jq -e '.patches | type == "array"' "$bundle_file.validation.json" >/dev/null 2>&1; then
					rm -f "$bundle_file" "$bundle_file.validation.json" "$meta_tmp"
					epr "Downloaded Reseam bundle failed cryptographic or structural validation: $bundle_name"
					return 1
				fi
			fi
			rm -f "$bundle_file.validation.json"
			jq --arg source "$source" --arg tag "$tag" --arg path "$bundle_file" --arg index "$index_file" --arg trust "$trust_key" --arg url "$index_url" --arg asset "$bundle_name" \
				'.bundles += [{source:$source,tag:$tag,asset:$asset,path:$path,index_file:$index,index_url:$url,trust_key:$trust}]' \
				"$meta_tmp" >"$meta_tmp.next" || { rm -f "$meta_tmp" "$meta_tmp.next"; return 1; }
			mv -f "$meta_tmp.next" "$meta_tmp" || { rm -f "$meta_tmp"; return 1; }
		done < <(jq -r '.[] | [.name,.browser_download_url,(.digest // "")] | @tsv' <<<"$assets")
		changelog="$meta_dir/changelog.md"
		marker="Reseam patches: $source@$tag"
		if ! grep -Fqx "$marker" "$changelog" 2>/dev/null; then
			{
				printf '%s\n' "$marker"
				printf '[Changelog](https://github.com/%s/releases/tag/%s)\n' "$source" "$tag"
			} >>"$changelog"
		fi
	done < <(jq -r '.[]' <<<"$bundle_sources_json")
	mv -f "$meta_tmp" "$meta_file" || return 1
	local cli_marker="CLI: Reseam ${cli_tag#v}"
	local cli_changelog="$meta_dir/changelog.md"
	if ! grep -Fqx "$cli_marker" "$cli_changelog" 2>/dev/null; then
		printf '%s\n' "$cli_marker" >>"$cli_changelog"
	fi
	printf '%s %s %s\n' "$cli_file" "$cli_tag" "$meta_file"
}

reseam_catalog() {
	local cli=$1 metadata_file=$2 work_dir catalog_file bundle trust_file current index=0
	local -a catalog_files=()
	work_dir=$(mktemp -d -p "$TEMP_DIR" "reseam-catalog.tmp.XXXXXX") || return 1
	catalog_file="$work_dir/catalog.json"
	while IFS=$'\t' read -r bundle trust_file; do
		[ -n "$bundle" ] || continue
		current="$work_dir/$index.json"
		if ! "$cli" bundle list "$bundle" --trust "$trust_file" --json >"$current"; then
			epr "Could not inspect Reseam bundle '$bundle'."
			rm -rf "$work_dir"
			return 1
		fi
		if ! jq -e '.patches | type == "array"' "$current" >/dev/null; then
			epr "Reseam returned an invalid patch catalog for '$bundle'."
			rm -rf "$work_dir"
			return 1
		fi
		catalog_files+=("$current")
		index=$((index + 1))
	done < <(jq -r '.bundles[] | [.path,.trust_key] | @tsv' "$metadata_file")
	if [ "${#catalog_files[@]}" -eq 0 ]; then
		epr "No Reseam bundles were loaded."
		rm -rf "$work_dir"
		return 1
	fi
	if ! jq -s '
		def same_patch($left; $right):
			($left.id != null and $right.id != null and $left.id == $right.id)
			or (($left.id == null or $right.id == null)
				and $left.name != null and $right.name != null and $left.name == $right.name);
		reduce (.[].patches[]) as $patch
			({patches: []};
				if any(.patches[]; same_patch(.; $patch)) then
					if any(.patches[]; same_patch(.; $patch) and . != $patch) then
						error("conflicting definitions for Reseam patch: " + ($patch.name // $patch.id // "unknown"))
					else . end
				else .patches += [$patch] end)
	' "${catalog_files[@]}" >"$catalog_file"; then
		epr "Could not merge Reseam patch catalogs without conflicts."
		rm -rf "$work_dir"
		return 1
	fi
	printf '%s\n' "$catalog_file"
}

reseam_known_patch() {
	jq -e --arg name "$2" 'any(.patches[]; .name == $name or .id == $name)' "$1" >/dev/null 2>&1
}

reseam_known_option() {
	jq -e --arg name "$2" --arg key "$3" \
		'any(.patches[]; (.name == $name or .id == $name) and any(.options[]?; .key == $key))' \
		"$1" >/dev/null 2>&1
}

# reseam_selection_args <catalog.json> <included> <excluded> <exclusive> <options-file> <array-name>
reseam_selection_args() {
	local catalog=$1 included=$2 excluded=$3 exclusive=$4 options_file=$5 output_name=$6
	local -n output_args=$output_name
	local patch_name patch_flag kind patch key value source
	[ "$exclusive" != true ] || output_args+=(--preset none)
	for kind in included excluded; do
		source=$included
		patch_flag=--enable
		[ "$kind" = excluded ] && { source=$excluded; patch_flag=--disable; }
		while IFS= read -r patch_name; do
			single_quote="'"
			double_quote='"'
			patch_name=${patch_name#"$single_quote"}
			patch_name=${patch_name%"$single_quote"}
			patch_name=${patch_name#"$double_quote"}
			patch_name=${patch_name%"$double_quote"}
			[ -n "$patch_name" ] || continue
			if ! reseam_known_patch "$catalog" "$patch_name"; then
				epr "Reseam bundle does not contain configured patch '$patch_name'."
				return 1
			fi
			output_args+=("$patch_flag" "$patch_name")
		done < <(list_args "$source")
	done
	if [ -n "$options_file" ]; then
		[ -f "$options_file" ] || { epr "Reseam options file not found: '$options_file'."; return 1; }
		jq -e 'type == "object" and (.patches | type == "object")' "$options_file" >/dev/null || {
			epr "Reseam options file must contain an object named 'patches'."
			return 1
		}
		while IFS=$'\t' read -r kind patch key value; do
			[ -n "$kind" ] || continue
			if ! reseam_known_patch "$catalog" "$patch"; then
				epr "Reseam options file selects unknown patch '$patch'."
				return 1
			fi
			case "$kind" in
				enable|disable)
					if [ "$kind" = enable ]; then output_args+=(--enable "$patch"); else output_args+=(--disable "$patch"); fi
					;;
				option)
					if ! reseam_known_option "$catalog" "$patch" "$key"; then
						epr "Reseam patch '$patch' does not expose option '$key'."
						return 1
					fi
					output_args+=(--option "$patch.$key=$value")
					;;
			esac
		done < <(jq -r '
			.patches | to_entries[] | .key as $patch | .value as $value
			| (if $value.enabled == true then "enable\t\($patch)\t\t" elif $value.enabled == false then "disable\t\($patch)\t\t" else empty end),
			  (($value.options // {}) | to_entries[] | "option\t\($patch)\t\(.key)\t\(.value | tostring)")
		' "$options_file")
	fi
}


reseam_supported_version() {
	local metadata_file=$1 pkg_name=$2 index_file tag version
	local versions=()
	while IFS=$'\t' read -r index_file tag; do
		[ -f "$index_file" ] || continue
		while IFS= read -r version; do
			[ -n "$version" ] && versions+=("$version")
		done < <(jq -r --arg pkg "$pkg_name" --arg tag "$tag" '
			.releases[]?
			| select((.version | tostring | ltrimstr("v")) == ($tag | ltrimstr("v")))
			| .patches[]?
			| .compatibility.packages[]?
			| select(.package == $pkg)
			| .versions[]?
			| select(test("^[0-9]+(\\.[0-9]+){2,3}$"))
		' "$index_file")
	done < <(jq -r '.bundles[] | [.index_file,.tag] | @tsv' "$metadata_file" | awk -F'\t' '!seen[$1 FS $2]++')
	if [ "${#versions[@]}" -eq 0 ]; then
		return 0
	fi
	printf '%s\n' "${versions[@]}" | sort -V | tail -n 1
}


reseam_validate_cli_args() {
	local catalog=$1
	shift
	local -a custom_args=("$@")
	local i flag value left patch key
	for ((i=0; i<${#custom_args[@]}; i++)); do
		flag=${custom_args[$i]}
		case "$flag" in
			--enable|--disable)
				((i + 1 < ${#custom_args[@]})) || { epr "Missing patch name after '$flag' in reseam-args."; return 1; }
				value=${custom_args[$((i + 1))]}
				reseam_known_patch "$catalog" "$value" || { epr "reseam-args references unknown patch '$value'."; return 1; }
				;;
			--option)
				((i + 1 < ${#custom_args[@]})) || { epr "Missing patch option after --option in reseam-args."; return 1; }
				value=${custom_args[$((i + 1))]}
				left=${value%%=*}
				[[ "$left" == *.* && "$value" == *=* ]] || { epr "Invalid Reseam option assignment '$value'; expected Patch.option=value."; return 1; }
				patch=${left%.*}
				key=${left##*.}
				if ! reseam_known_option "$catalog" "$patch" "$key"; then
					epr "reseam-args references unknown option '$key' for patch '$patch'."
					return 1
				fi
				;;
		esac
	done
}
