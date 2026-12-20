#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT_DIR"
source utils.sh

# Challenge detection must reject real interstitials without treating generic
# captcha/challenge script references on ordinary pages as a Cloudflare block.
if ! _apkmirror_is_challenge_html '<title>Just a moment...</title><div id="cf-chl-widget">'; then
  echo "Cloudflare challenge page was not detected" >&2
  exit 1
fi
if _apkmirror_is_challenge_html '<html><script src="/recaptcha/api.js"></script><script>window.challengePlatformTelemetry()</script><body>APKMirror app page</body></html>'; then
  echo "A normal APKMirror page was incorrectly classified as a challenge" >&2
  exit 1
fi
if ! _apkmirror_is_usable_html '<html><title>APKMirror</title><body>This is a sufficiently complete APKMirror page used by the local validation test.</body></html>'; then
  echo "A valid APKMirror HTML page was rejected" >&2
  exit 1
fi
canonical_body='This canonical APKMirror page has enough content to pass the substantive HTML length check.'
if ! _apkmirror_is_usable_html "<html><head><link href=\"https://www.apkmirror.com/apk/test/\" rel=\"canonical\"></head><body>$canonical_body</body></html>"; then
  echo "A valid APKMirror canonical link with reversed attributes was rejected" >&2
  exit 1
fi
if _apkmirror_is_usable_html "<html><head><link rel=\"canonical\" href=\"https://attacker-apkmirror.com/\"></head><body>$canonical_body</body></html>"; then
  echo "An unrelated canonical host was accepted as APKMirror" >&2
  exit 1
fi
canonical_body='This canonical APKMirror page has enough content to pass the substantive HTML length check.'
canonical_valid='<html><head><link href="https://www.apkmirror.com/apk/test/" rel="canonical"></head><body>This canonical APKMirror page has enough content to pass the substantive HTML length check.</body></html>'
canonical_invalid='<html><head><link rel="canonical" href="https://attacker-apkmirror.com/"></head><body>This canonical APKMirror page has enough content to pass the substantive HTML length check.</body></html>'
if ! _apkmirror_is_usable_html "$canonical_valid"; then
  echo "A valid APKMirror canonical link with reversed attributes was rejected" >&2
  exit 1
fi
if _apkmirror_is_usable_html "$canonical_invalid"; then
  echo "An unrelated canonical host was accepted as APKMirror" >&2
  exit 1
fi

if _apkmirror_is_usable_html '<html><title>Other site</title><body>This is a sufficiently long unrelated HTML page.</body></html>'; then
  echo "An unrelated HTML page was accepted as an APKMirror page" >&2
  exit 1
fi
if [[ "${DL_SRCS[*]}" != "direct apkmirror archive" ]]; then
  echo "APKMirror must be attempted before Archive.org" >&2
  exit 1
fi

WORK=$(mktemp -d)
TEMP_DIR="$WORK/cache"
mkdir -p "$TEMP_DIR"
trap 'rm -rf "$WORK"' EXIT

# apksigner must emit a real SHA-256 signer certificate, not merely exit zero.
legacy_apksigner_output='Verifies
Signer #1 certificate SHA-256 digest: 3d7a1223019aa39d9ea0e3436ab7c0896bfb4fb679f4de5fe7c23f326c8f994e'
modern_apksigner_output='Verifies
Signer (minSdkVersion=33, maxSdkVersion=2147483647) certificate DN: CN=Android, O=Google Inc.
Signer (minSdkVersion=33, maxSdkVersion=2147483647) certificate SHA-256 digest: 5aad2bee6db95d17e05a08d7d1e64c10a1511879154483916b6ae6c7fd9cb0c6
Source Stamp Signer certificate DN: CN=Android, O=Google Inc.
Source Stamp Signer certificate SHA-256 digest: 3257d599a49d2c961a471ca9843f59d341a405884583fc087df4237b733bbd6d'
if ! _apksigner_output_has_certificate "$legacy_apksigner_output" ||
   ! _apksigner_output_has_certificate "$modern_apksigner_output"; then
  echo "Legacy or modern apksigner certificate output was not recognized" >&2
  exit 1
fi
[ "$(_apksigner_output_certificate_sha256 "$legacy_apksigner_output")" = "3d7a1223019aa39d9ea0e3436ab7c0896bfb4fb679f4de5fe7c23f326c8f994e" ] || {
  echo "Legacy apksigner certificate digest was parsed incorrectly" >&2; exit 1;
}
[ "$(_apksigner_output_certificate_sha256 "$modern_apksigner_output")" = "5aad2bee6db95d17e05a08d7d1e64c10a1511879154483916b6ae6c7fd9cb0c6" ] || {
  echo "Modern apksigner certificate digest was parsed incorrectly" >&2; exit 1;
}
if _apksigner_output_has_certificate 'Verifies'; then
  echo "apksigner output without a certificate was accepted" >&2
  exit 1
fi

# APKMirror can list a standalone APK while explicitly disabling its download.
# In that case the downloader must skip APK and continue to the available BUNDLE.
if ! apkmirror_apk_download_blocked '<p>cannot offer a direct APK download for this app right now</p>'; then
  echo "APKMirror direct-download restriction was not detected" >&2
  exit 1
fi
if apkmirror_apk_download_blocked '<a class="downloadButton" href="/download/">Download APK</a>'; then
  echo "APKMirror incorrectly marked a normal download page as blocked" >&2
  exit 1
fi

# Exercise APKMirror variant selection without network access.
HTMLQ="$WORK/htmlq"
cat >"$HTMLQ" <<'HTMLQ_STUB'
#!/usr/bin/env bash
if [ "${1-}" = "div.variants-table" ]; then
  cat
else
  exit 1
fi
HTMLQ_STUB
chmod +x "$HTMLQ"
variant_fixture="$WORK/apkmirror-variants.html"
cat >"$variant_fixture" <<'HTML'
<div class="variants-table">
  <div class="table-row"><span class="apkm-badge">BUNDLE</span><span>arm64-v8a</span><span>nodpi</span><a href="/bundle-arm64/" class="accent_color">bundle</a></div>
  <div class="table-row"><span class="apkm-badge">APK</span><span>arm64-v8a</span><span>nodpi</span><a class="accent_color" href="/apk-arm64/">apk</a></div>
  <div class="table-row"><span class="apkm-badge">APK</span><span>armeabi-v7a</span><span>nodpi</span><a href="/apk-arm/" class="accent_color">apk</a></div>
</div>
HTML
variant_html=$(cat "$variant_fixture")
selected_apk=$(apkmirror_search "$variant_html" nodpi arm64-v8a APK) || { echo "APK variant selection failed" >&2; exit 1; }
selected_bundle=$(apkmirror_search "$variant_html" nodpi arm64-v8a BUNDLE) || { echo "APKM variant selection failed" >&2; exit 1; }
selected_arm=$(apkmirror_search "$variant_html" nodpi armeabi-v7a APK) || { echo "ARM variant selection failed" >&2; exit 1; }
[ "$selected_apk" = "https://www.apkmirror.com/apk-arm64/" ] || { echo "Unexpected APK URL: $selected_apk" >&2; exit 1; }
[ "$selected_bundle" = "https://www.apkmirror.com/bundle-arm64/" ] || { echo "Unexpected APKM URL: $selected_bundle" >&2; exit 1; }
[ "$selected_arm" = "https://www.apkmirror.com/apk-arm/" ] || { echo "Unexpected ARM URL: $selected_arm" >&2; exit 1; }
if apkmirror_search "$variant_html" nodpi x86 APK; then
  echo "APKMirror returned a variant for an unavailable ABI" >&2
  exit 1
fi


# APKMirror bundle selection must not fail just because the requested density
# is nodpi while the available split bundles use density ranges.
range_fixture="$WORK/apkmirror-bundle-ranges.html"
cat >"$range_fixture" <<'HTML'
<div class="variants-table">
  <div class="table-row"><span class="apkm-badge">BUNDLE</span><span>arm64-v8a</span><span>120-480dpi</span><a class="accent_color" href="/bundle-120-480/">bundle</a></div>
  <div class="table-row"><span class="apkm-badge">BUNDLE</span><span>arm64-v8a</span><span>480-640dpi</span><a href="/bundle-480-640/" class="accent_color">bundle</a></div>
  <div class="table-row"><span class="apkm-badge">APK</span><span>universal</span><span>nodpi</span><a href="/universal.apk/" class="accent_color">apk</a></div>
</div>
HTML
range_html=$(cat "$range_fixture")
selected_bundle_range=$(apkmirror_search "$range_html" 420dpi arm64-v8a BUNDLE) || { echo "APKMirror range bundle selection failed" >&2; exit 1; }
[ "$selected_bundle_range" = "https://www.apkmirror.com/bundle-120-480/" ] || { echo "Unexpected density-range bundle URL: $selected_bundle_range" >&2; exit 1; }

# When variants differ by minimum Android version, prefer the row compatible
# with the oldest Android release after ABI and density eligibility are met.
min_api_fixture="$WORK/apkmirror-min-api.html"
cat >"$min_api_fixture" <<'HTML'
<div class="variants-table">
  <div class="table-row">
    <div class="table-cell">Version 1.0</div>
    <div class="table-cell">arm64-v8a</div>
    <div class="table-cell">Android 12.0+</div>
    <div class="table-cell">nodpi</div>
    <span class="apkm-badge">APK</span>
    <a class="accent_color" href="/apk-android-12/">download</a>
  </div>
  <div class="table-row">
    <div class="table-cell">Version 1.0</div>
    <div class="table-cell">arm64-v8a</div>
    <div class="table-cell">Android 8.0+</div>
    <div class="table-cell">nodpi</div>
    <span class="apkm-badge">APK</span>
    <a class="accent_color" href="/apk-android-8/">download</a>
  </div>
</div>
HTML
selected_min_api=$(apkmirror_search "$(cat "$min_api_fixture")" nodpi arm64-v8a APK) || {
  echo "APKMirror minimum-Android variant selection failed" >&2; exit 1;
}
[ "$selected_min_api" = "https://www.apkmirror.com/apk-android-8/" ] || {
  echo "APKMirror did not prefer the lowest minimum Android version: $selected_min_api" >&2; exit 1;
}

make_zip() {
  local dir=$1 name=$2 content=$3
  mkdir -p "$dir"
  printf '%s' "$content" >"$dir/payload"
  (cd "$dir" && zip -q "$WORK/$name" payload)
}

make_zip "$WORK/apk" "valid.apk" "apk payload"
_validate_download_file "$WORK/valid.apk" "sample.apk"
printf 'not an apk' >"$WORK/broken.apk"
if _validate_download_file "$WORK/broken.apk" "sample.apk"; then
  echo "Corrupt APK was accepted" >&2
  exit 1
fi

mkdir -p "$WORK/bundle/base" "$WORK/bundle/split"
make_zip "$WORK/bundle/base" "base.apk" "base payload"
make_zip "$WORK/bundle/split" "split_config.arm64_v8a.apk" "split payload"
mkdir -p "$WORK/apkm"
cp "$WORK/base.apk" "$WORK/apkm/base.apk"
cp "$WORK/split_config.arm64_v8a.apk" "$WORK/apkm/split_config.arm64_v8a.apk"
(cd "$WORK/apkm" && zip -q "$WORK/valid.apkm" base.apk split_config.arm64_v8a.apk)
_validate_apkm_bundle "$WORK/valid.apkm"
_validate_download_file "$WORK/valid.apkm" "$WORK/valid.apkm"

# A valid outer APKM ZIP must still be rejected if one embedded APK is damaged.
mkdir -p "$WORK/bad-apkm"
cp "$WORK/base.apk" "$WORK/bad-apkm/base.apk"
printf 'truncated embedded APK' >"$WORK/bad-apkm/split_config.arm64_v8a.apk"
(cd "$WORK/bad-apkm" && zip -q "$WORK/broken-inner.apkm" base.apk split_config.arm64_v8a.apk)
if _validate_apkm_bundle "$WORK/broken-inner.apkm" || _validate_download_file "$WORK/broken-inner.apkm" "$WORK/broken-inner.apkm"; then
  echo "APKM with a damaged embedded APK was accepted" >&2
  exit 1
fi

printf '{"bundle":{"public_key":"%064d"}}\n' 0 >"$WORK/valid.json"
_validate_download_file "$WORK/valid.json" "patches.json"
printf '<html>challenge</html>' >"$WORK/invalid.json"
if _validate_download_file "$WORK/invalid.json" "patches.json"; then
  echo "Invalid JSON was accepted" >&2
  exit 1
fi

mkdir -p "$WORK/jar/META-INF"
printf 'Manifest-Version: 1.0\n' >"$WORK/jar/META-INF/MANIFEST.MF"
printf 'class placeholder' >"$WORK/jar/Test.class"
(cd "$WORK/jar" && zip -qr "$WORK/valid.jar" .)
_validate_download_file "$WORK/valid.jar" "tool.jar"

printf '\177ELF\002\001\001\000' >"$WORK/valid-cmpr"
_validate_download_file "$WORK/valid-cmpr" "cmpr"

# A valid cached file is reused even when the origin is unavailable.
cp "$WORK/valid.apk" "$TEMP_DIR/cached.apk"
_req "file://$WORK/does-not-exist.apk" "$TEMP_DIR/cached.apk"

# A different but structurally valid ZIP must fail the cached SHA-256 sidecar.
make_zip "$WORK/other" "other-valid.apk" "different valid archive"
cp "$WORK/other-valid.apk" "$TEMP_DIR/cached.apk"
_req "file://$WORK/valid.apk" "$TEMP_DIR/cached.apk"
cmp -s "$WORK/valid.apk" "$TEMP_DIR/cached.apk"

# A corrupt cached file is discarded and atomically replaced by a valid download.
printf 'truncated zip' >"$TEMP_DIR/cached.apk"
_req "file://$WORK/valid.apk" "$TEMP_DIR/cached.apk"
cmp -s "$WORK/valid.apk" "$TEMP_DIR/cached.apk"
_validate_download_file "$TEMP_DIR/cached.apk" "$TEMP_DIR/cached.apk"

# GitHub release assets use the published SHA-256 digest when one is available.
make_zip "$WORK/other" "other.apk" "different valid APK"
expected_sha=$(sha256sum "$WORK/valid.apk" | awk '{print $1}')
cp "$WORK/other.apk" "$TEMP_DIR/digest.apk"
GH_HEADER="X-Test: true"
gh_dl "$TEMP_DIR/digest.apk" "file://$WORK/valid.apk" "sha256:$expected_sha"
cmp -s "$WORK/valid.apk" "$TEMP_DIR/digest.apk"

if find "$TEMP_DIR" -name '*.part.*' -print -quit | grep -q .; then
  echo "Temporary download file was left behind" >&2
  exit 1
fi

echo "Download validation tests passed."
