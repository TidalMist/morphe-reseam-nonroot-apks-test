#!/usr/bin/env bash
# Resolve the patch format from the assets in the selected GitHub releases.
# Supported formats: .reseam (Reseam), .rvp (ReVanced), .mpp (Morphe).

patch_release_json() {
	local source=$1 version=$2 url="https://api.github.com/repos/$1/releases" releases tag
	case "$version" in
		dev)
			releases=$(gh_req "$url" -) || return 1
			tag=$(jq -er '.[].tag_name | strings' <<<"$releases" | get_highest_ver) || return 1
			gh_req "$url/tags/$tag" -
			;;
		latest) gh_req "$url/latest" - ;;
		*)
			# GitHub release tags may include or omit the leading "v".
			# Try the conventional v-prefixed tag first, then the exact configured value.
			if [[ "$version" == v* ]]; then
				gh_req "$url/tags/$version" - || gh_req "$url/tags/${version#v}" -
			else
				gh_req "$url/tags/v$version" - || gh_req "$url/tags/$version" -
			fi
			;;
	esac
}

detect_patch_format() {
	local sources_json=$1 version=$2 source release formats format count
	local detected=""
	if ! jq -e 'type == "array" and length > 0 and all(.[]; type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))' <<<"$sources_json" >/dev/null; then
		epr "Patch sources must be a non-empty array of owner/repository strings."
		return 1
	fi
	while IFS= read -r source; do
		[ -n "$source" ] || continue
		release=$(patch_release_json "$source" "$version") || {
			epr "Could not read the selected patch release: $source ($version)."
			return 1
		}
		formats=$(jq -r '[.assets[]?.name | try capture("\\.(?<ext>reseam|rvp|mpp)$").ext catch empty] | unique | .[]' <<<"$release") || return 1
		count=$(jq -r '[.assets[]?.name | select(test("\\.(reseam|rvp|mpp)$"))] | length' <<<"$release") || return 1
		if [ -z "$formats" ] || [ "$(wc -l <<<"$formats")" -ne 1 ]; then
			epr "Could not determine one patch format from $source release assets. Expected only .reseam, .rvp, or .mpp assets."
			return 1
		fi
		format=$(head -n1 <<<"$formats")
		if [ "$format" != reseam ] && [ "$count" -ne 1 ]; then
			epr "$source release contains $count .$format assets; the ReVanced/Morphe path requires exactly one patch bundle."
			return 1
		fi
		if [ -n "$detected" ] && [ "$detected" != "$format" ]; then
			epr "Mixed patch formats across configured sources ($detected and $format) are not supported in one profile."
			return 1
		fi
		detected=$format
	done < <(jq -r '.[]' <<<"$sources_json")
	[ -n "$detected" ] || {
		epr "No supported patch bundle assets were found."
		return 1
	}
	printf '%s\n' "$detected"
}
