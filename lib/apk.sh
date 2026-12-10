#!/usr/bin/env bash
# Shared APK post-processing for ReVanced/Morphe and Reseam.

_apk_get_build_tools() {
	local sdk_root="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
	local version root tool
	if [ -z "$sdk_root" ] || [ ! -d "$sdk_root/build-tools" ]; then
		epr "Android SDK build-tools not found. Set ANDROID_HOME or ANDROID_SDK_ROOT."
		return 1
	fi
	version=$(find "$sdk_root/build-tools" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | LC_ALL=C sort -V | tail -n 1)
	if [ -z "$version" ]; then
		epr "No Android SDK build-tools installation was found."
		return 1
	fi
	root="$sdk_root/build-tools/$version"
	for tool in aapt2 zipalign apksigner; do
		if [ ! -x "$root/$tool" ]; then
			epr "Required Android build tool is missing or not executable: $root/$tool"
			return 1
		fi
	done
	APK_BUILD_TOOLS=$root
}

_apk_list_abis() {
	local apk=$1 entries
	entries=$(unzip -Z1 "$apk") || return 1
	awk -F/ '$1 == "lib" && NF >= 3 && $2 != "" && $NF ~ /\.so$/ { print $2 }' <<<"$entries" | LC_ALL=C sort -u
}

_apk_remove_other_abis() {
	local apk=$1 keep_abi=$2 entries remove_list
	entries=$(unzip -Z1 "$apk") || return 1
	remove_list=$(mktemp "${TEMP_DIR:-/tmp}/apk-remove-abis.XXXXXX") || return 1
	awk -F/ -v keep="$keep_abi" '$1 == "lib" && NF >= 3 && $2 != "" && $NF ~ /\.so$/ && $2 != keep { print }' <<<"$entries" >"$remove_list"
	if [ -s "$remove_list" ]; then
		zip -q -d "$apk" -@ <"$remove_list" >/dev/null || {
			rm -f "$remove_list"
			return 1
		}
	fi
	rm -f "$remove_list"
}

_apk_package_name() {
	local aapt2=$1 apk=$2
	"$aapt2" dump badging "$apk" 2>/dev/null | sed -n "s/^package: name='\([^']*\)'.*/\1/p" | head -n 1
}

_apk_expected_package() {
	local brand=$1 stock_package=$2
	case "$brand" in
		rvx-anddea|rvx-a6-7) printf '%s\n' app.rvx.android.youtube ;;
		rv) printf '%s\n' app.revanced.android.youtube ;;
		morphe) printf '%s\n' app.morphe.android.youtube ;;
		*) printf '%s\n' "$stock_package" ;;
	esac
}

# publish_patched_apk <patched.apk> <app-name> <brand> <arch-group> <arch> <stock-package> <optimize> [expected-package]
publish_patched_apk() {
	local patched_apk=$1 app_name=$2 brand=$3 arch_group=$4 arch=$5 stock_package=$6 optimize=$7 expected_package="${8-}"
	local aapt2 zipalign apksigner expected actual abi_list abi output_name split_apk aligned_apk split_abis
	local work_dir optimized_apk manifest_dir manifest manifest_tmp backup_dir old_abi
	local -a abis=() output_names=() publish_files=() old_abis=()
	local i
	if [ ! -s "$patched_apk" ]; then
		epr "The patcher did not create a non-empty APK: $patched_apk"
		return 1
	fi
	if ! unzip -tqq "$patched_apk"; then
		epr "The patcher output is not a valid APK/ZIP: $patched_apk"
		return 1
	fi
	_apk_get_build_tools || return 1
	aapt2="$APK_BUILD_TOOLS/aapt2"
	zipalign="$APK_BUILD_TOOLS/zipalign"
	apksigner="$APK_BUILD_TOOLS/apksigner"
	expected=$expected_package
	[ -n "$expected" ] || expected=$(_apk_expected_package "$brand" "$stock_package")
	if [ -z "$expected" ]; then
		epr "Cannot determine expected package name for '$app_name'; set output-package-name in the profile."
		return 1
	fi
	work_dir=$(mktemp -d -p "$TEMP_DIR" "apk-publish.XXXXXX") || return 1
	optimized_apk="$work_dir/universal.apk"
	if [ "$optimize" = true ]; then
		if ! "$aapt2" optimize --target-densities xxhdpi "$patched_apk" -o "$optimized_apk"; then
			epr "AAPT2 optimization failed for '$patched_apk'."
			rm -rf "$work_dir"
			return 1
		fi
	else
		cp -f "$patched_apk" "$optimized_apk" || {
			rm -rf "$work_dir"
			return 1
		}
	fi
	if ! unzip -tqq "$optimized_apk"; then
		epr "The staged APK failed ZIP integrity validation."
		rm -rf "$work_dir"
		return 1
	fi
	actual=$(_apk_package_name "$aapt2" "$optimized_apk")
	if [ -z "$actual" ] || [ "$actual" != "$expected" ]; then
		epr "Package identity mismatch for '$app_name': expected '$expected', found '${actual:-unknown}'."
		rm -rf "$work_dir"
		return 1
	fi
	abi_list=$(_apk_list_abis "$optimized_apk") || {
		epr "Could not inspect native libraries in '$optimized_apk'."
		rm -rf "$work_dir"
		return 1
	}
	case "$arch" in
		all)
			[ -n "$abi_list" ] || {
				epr "No native .so libraries were found in '$app_name'; refusing to publish an empty ABI set."
				rm -rf "$work_dir"
				return 1
			}
			while IFS= read -r abi; do [ -n "$abi" ] && abis+=("$abi"); done <<<"$abi_list"
			;;
		arm64-v8a|arm-v7a|x86_64|x86)
			case "$arch" in arm-v7a) abi=armeabi-v7a ;; *) abi=$arch ;; esac
			if ! grep -Fxq "$abi" <<<"$abi_list"; then
				epr "Requested ABI '$abi' is not present in the patched APK for '$app_name'."
				rm -rf "$work_dir"
				return 1
			fi
			abis+=("$abi")
			;;
		*)
			epr "Unsupported architecture '$arch' passed to APK publisher."
			rm -rf "$work_dir"
			return 1
			;;
	esac

	for abi in "${abis[@]}"; do
		if [[ ! "$abi" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
			epr "Invalid ABI directory name '$abi'."
			rm -rf "$work_dir"
			return 1
		fi
		output_name="${app_name}-${abi}-${brand}.apk"
		split_apk="$work_dir/$output_name"
		aligned_apk="$work_dir/aligned-$output_name"
		cp -f "$optimized_apk" "$split_apk" || {
			rm -rf "$work_dir"
			return 1
		}
		if ! _apk_remove_other_abis "$split_apk" "$abi"; then
			epr "Could not remove non-'$abi' libraries from '$output_name'."
			rm -rf "$work_dir"
			return 1
		fi
		if ! unzip -tqq "$split_apk"; then
			epr "ZIP integrity check failed for '$output_name'."
			rm -rf "$work_dir"
			return 1
		fi
		split_abis=$(_apk_list_abis "$split_apk") || {
			rm -rf "$work_dir"
			return 1
		}
		if [ "$split_abis" != "$abi" ]; then
			epr "ABI split mismatch in '$output_name': expected '$abi', found '${split_abis:-none}'."
			rm -rf "$work_dir"
			return 1
		fi
		if [ "$(_apk_package_name "$aapt2" "$split_apk")" != "$expected" ]; then
			epr "Package identity changed while splitting '$output_name'."
			rm -rf "$work_dir"
			return 1
		fi
		if ! "$zipalign" -P 16 -f 4 "$split_apk" "$aligned_apk"; then
			epr "zipalign -P 16 failed for '$output_name'."
			rm -rf "$work_dir"
			return 1
		fi
		if ! "$zipalign" -c -P 16 4 "$aligned_apk"; then
			epr "16 KiB alignment verification failed for '$output_name'."
			rm -rf "$work_dir"
			return 1
		fi
		if ! "$apksigner" sign --cert "$CWD/ks.jhc.x509.pem" --key "$CWD/ks.jhc.pk8" "$aligned_apk"; then
			epr "Signing failed for '$output_name'."
			rm -rf "$work_dir"
			return 1
		fi
		if ! "$apksigner" verify "$aligned_apk" >/dev/null; then
			epr "Signature verification failed for '$output_name'."
			rm -rf "$work_dir"
			return 1
		fi
		if ! unzip -tqq "$aligned_apk" || ! "$zipalign" -c -P 16 4 "$aligned_apk"; then
			epr "Final APK validation failed for '$output_name'."
			rm -rf "$work_dir"
			return 1
		fi
		output_names+=("$output_name")
		publish_files+=("$aligned_apk")
	done

	# Only universal builds use an ABI manifest; arch=both remains two independent builds.
	if [ "$arch_group" = all ]; then
		manifest_dir="$CWD/.build-abi-manifests"
		manifest="$manifest_dir/$app_name-$brand-all.abis"
		mkdir -p "$manifest_dir" "$BUILD_DIR" || {
			rm -rf "$work_dir"
			return 1
		}
		if [ -f "$manifest" ]; then
			while IFS= read -r old_abi; do
				[[ "$old_abi" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && old_abis+=("$old_abi")
			done <"$manifest"
		fi
	else
		mkdir -p "$BUILD_DIR" || {
			rm -rf "$work_dir"
			return 1
		}
	fi
	backup_dir="$work_dir/backup"
	mkdir -p "$backup_dir"
	for output_name in "${output_names[@]}"; do
		if [ -f "$BUILD_DIR/$output_name" ]; then
			cp -p "$BUILD_DIR/$output_name" "$backup_dir/$output_name" || {
				epr "Could not back up existing output '$output_name'."
				rm -rf "$work_dir"
				return 1
			}
		fi
	done

	for i in "${!output_names[@]}"; do
		output_name="${output_names[$i]}"
		if ! mv -f -- "${publish_files[$i]}" "$BUILD_DIR/$output_name"; then
			epr "Could not publish '$output_name'; restoring previous APK files."
			for old_abi in "${output_names[@]}"; do
				if [ -f "$backup_dir/$old_abi" ]; then cp -p "$backup_dir/$old_abi" "$BUILD_DIR/$old_abi"; else rm -f "$BUILD_DIR/$old_abi"; fi
			done
			rm -rf "$work_dir"
			return 1
		fi
	done

	if [ "$arch_group" = all ]; then
		manifest_tmp="$work_dir/manifest.abis"
		printf '%s\n' "${abis[@]}" >"$manifest_tmp" || {
			epr "Could not write ABI manifest for '$app_name'."
			for old_abi in "${output_names[@]}"; do
				if [ -f "$backup_dir/$old_abi" ]; then cp -p "$backup_dir/$old_abi" "$BUILD_DIR/$old_abi"; else rm -f "$BUILD_DIR/$old_abi"; fi
			done
			rm -rf "$work_dir"
			return 1
		}
		if ! mv -f "$manifest_tmp" "$manifest"; then
			epr "Could not publish ABI manifest for '$app_name'."
			for old_abi in "${output_names[@]}"; do
				if [ -f "$backup_dir/$old_abi" ]; then cp -p "$backup_dir/$old_abi" "$BUILD_DIR/$old_abi"; else rm -f "$BUILD_DIR/$old_abi"; fi
			done
			rm -rf "$work_dir"
			return 1
		fi
		for old_abi in "${old_abis[@]}"; do
			if ! printf '%s\n' "${abis[@]}" | grep -Fxq "$old_abi"; then
				rm -f -- "$BUILD_DIR/$app_name-$old_abi-$brand.apk"
			fi
		done
	fi
	rm -rf "$work_dir"
	pr "Published $(printf '%s ' "${output_names[@]}")"
}
