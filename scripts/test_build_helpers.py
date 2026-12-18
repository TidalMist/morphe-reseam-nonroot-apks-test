#!/usr/bin/env python3
from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
import tempfile
import tomllib
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash")


class BuildHelperTests(unittest.TestCase):
    def setUp(self) -> None:
        for tool in ("bash", "zip", "unzip", "awk", "sed"):
            if not shutil.which(tool):
                self.skipTest(f"missing tool: {tool}")
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.sdk = self.root / "sdk" / "build-tools" / "35.0.0"
        self.sdk.mkdir(parents=True)
        self.build = self.root / "build"
        self.build.mkdir()
        self.temp_dir = self.root / "temp"
        self.temp_dir.mkdir()
        (self.root / "ks.jhc.pk8").write_text("test-key", encoding="utf-8")
        (self.root / "ks.jhc.x509.pem").write_text("test-cert", encoding="utf-8")
        self.universal = self.root / "universal.apk"
        with zipfile.ZipFile(self.universal, "w") as apk:
            apk.writestr("AndroidManifest.xml", b"manifest")
            for abi in ("arm64-v8a", "armeabi-v7a", "x86_64"):
                apk.writestr(f"lib/{abi}/libfixture.so", b"native")
        self._tool(
            "aapt2",
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == optimize ]]; then cp \"$4\" \"$6\"; exit 0; fi\n"
            "if [[ \"$1\" == dump && \"$2\" == badging ]]; then echo \"package: name='app.rvx.android.youtube' versionCode='1'\"; exit 0; fi\n"
            "exit 1\n",
        )
        self._tool(
            "zipalign",
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == -c ]]; then [[ -f \"${@: -1}\" ]]; exit; fi\n"
            "cp \"$5\" \"$6\"\n",
        )
        self._tool(
            "apksigner",
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == sign || \"$1\" == verify ]]; then exit 0; fi\nexit 1\n",
        )
        self.env = os.environ.copy()
        self.env.update({
            "ANDROID_HOME": str(self.root / "sdk"),
            "CWD": str(self.root),
            "TEMP_DIR": str(self.temp_dir),
            "BUILD_DIR": str(self.build),
        })

    def tearDown(self) -> None:
        self.temp.cleanup()

    def _tool(self, name: str, source: str) -> None:
        path = self.sdk / name
        path.write_text(source, encoding="utf-8")
        path.chmod(0o755)

    def _bash(self, body: str) -> subprocess.CompletedProcess[str]:
        command = f'''
source "{ROOT / "lib/apk.sh"}"
source "{ROOT / "lib/patch-format.sh"}"
source "{ROOT / "lib/reseam.sh"}"
CWD="{self.root}"
TEMP_DIR="{self.temp_dir}"
BUILD_DIR="{self.build}"
epr() {{ echo "$*" >&2; }}
pr() {{ :; }}
list_args() {{ tr -d '\\t\\r' <<<"$1" | tr -s ' ' | sed 's/" "/"\\n"/g' | sed 's/\\([^\"]\\)"\\([^\"]\\)/\\1'\\''\\2/g' | grep -v '^$' || :; }}
{body}
'''
        return subprocess.run([BASH, "-lc", command], env=self.env, text=True, capture_output=True)

    def _utils_bash(self, body: str) -> subprocess.CompletedProcess[str]:
        command = f'''
source "{ROOT / "utils.sh"}"
CWD="{self.root}"
TEMP_DIR="{self.temp_dir}"
BIN_DIR="{ROOT / "bin"}"
REMOVE_RV_INTEGRATIONS_CHECKS=false
{body}
'''
        return subprocess.run([BASH, "-lc", command], env=self.env, text=True, capture_output=True)

    def test_stock_package_logging_covers_downloaded_apk_and_cached_apkm(self) -> None:
        standalone = self.temp_dir / "standalone.apk"
        with zipfile.ZipFile(standalone, "w") as apk:
            apk.writestr("AndroidManifest.xml", b"manifest")
        bundle = self.temp_dir / "cached.apk.apkm"
        with zipfile.ZipFile(bundle, "w") as apkm:
            for name in ("base.apk", "split_config.en.apk"):
                component = self.root / name
                with zipfile.ZipFile(component, "w") as apk:
                    apk.writestr("AndroidManifest.xml", b"manifest")
                apkm.write(component, name)

        result = self._utils_bash(
            f"""APKSIGNER=fake-apksigner
            java() {{ printf '%s\\n' 'Signer #1 certificate SHA-256 digest: {'a' * 64}'; }}
            _log_stock_package "{standalone}" downloaded apkmirror
            _log_stock_package "{self.temp_dir / 'cached.apk'}" cached unknown
            """
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Stock package verified: standalone APK (downloaded from apkmirror)", result.stdout)
        self.assertIn("Stock package verified: APKM split bundle (cached; original download source unknown)", result.stdout)
        self.assertIn("APK components=2", result.stdout)
        self.assertIn("signature=verified", result.stdout)

        utils = (ROOT / "utils.sh").read_text(encoding="utf-8")
        reseam = utils.split("build_reseam() {", 1)[1].split("build_rv() {", 1)[0]
        legacy = utils.split("build_rv() {", 1)[1]
        self.assertIn('_log_stock_package "$stock_apk" "$stock_source_origin" "$stock_source_name"', reseam)
        self.assertIn('_log_stock_package "$stock_apk" "$stock_source_origin" "$stock_source_name"', legacy)

    def test_prebuilts_resolve_current_release_instead_of_stale_cache(self) -> None:
        result = self._utils_bash(
            """mkdir -p "$TEMP_DIR/morpheapp-rv"
            printf stale > "$TEMP_DIR/morpheapp-rv/patches-1.0.0.mpp"
            printf stale > "$TEMP_DIR/morpheapp-rv/morphe-desktop-1.0.0-all.jar"
            gh_req() {
                case "$1" in
                    */MorpheApp/morphe-patches/releases/latest)
                        echo '{"tag_name":"v2.5.0","assets":[{"name":"patches-2.5.0.mpp","browser_download_url":"https://download/patches"}]}';;
                    */MorpheApp/morphe-cli/releases/latest)
                        echo '{"tag_name":"v2.6.3","assets":[{"name":"morphe-desktop-2.6.3-all.jar","browser_download_url":"https://download/cli"}]}';;
                    *) return 1;;
                esac
            }
            gh_dl() { printf downloaded > "$1"; }
            output=$(get_prebuilts MorpheApp/morphe-cli latest MorpheApp/morphe-patches latest mpp 2>/dev/null)
            [[ "$output" == *"patches-2.5.0.mpp"* && "$output" == *"morphe-desktop-2.6.3-all.jar"* ]]
            [[ -s "$TEMP_DIR/morpheapp-rv/patches-2.5.0.mpp" ]]
            [[ -s "$TEMP_DIR/morpheapp-rv/morphe-desktop-2.6.3-all.jar" ]]
            get_prebuilts MorpheApp/morphe-cli latest MorpheApp/morphe-patches latest mpp >/dev/null 2>/dev/null
            [[ "$(grep -c '^Patches:' "$TEMP_DIR/morpheapp-rv/changelog.md")" -eq 1 ]]
            [[ "$(grep -c '^CLI:' "$TEMP_DIR/morpheapp-rv/changelog.md")" -eq 1 ]]
            [[ -f "$TEMP_DIR/morpheapp-rv/patches-1.0.0.mpp" ]]
            [[ -f "$TEMP_DIR/morpheapp-rv/morphe-desktop-1.0.0-all.jar" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_prebuilts_reject_ambiguous_cli_jars(self) -> None:
        result = self._utils_bash(
            """gh_req() {
                case "$1" in
                    */MorpheApp/morphe-patches/releases/latest)
                        echo '{"tag_name":"v2.5.0","assets":[{"name":"patches-2.5.0.mpp","browser_download_url":"https://download/patches"}]}';;
                    */MorpheApp/morphe-cli/releases/latest)
                        echo '{"tag_name":"v2.6.3","assets":[{"name":"morphe-cli.jar","browser_download_url":"https://download/one"},{"name":"morphe-desktop.jar","browser_download_url":"https://download/two"}]}';;
                    *) return 1;;
                esac
            }
            gh_dl() { printf downloaded > "$1"; }
            get_prebuilts MorpheApp/morphe-cli latest MorpheApp/morphe-patches latest mpp"""
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no unique -all.jar", result.stderr)

    def test_archive_sources_fall_through_when_version_is_missing(self) -> None:
        result = self._utils_bash(
            """req() {
                case "$1" in
                    https://archive-one/*)
                        if [ "$2" = - ]; then
                            printf '%s\n' '<a href="com.google.android.youtube-21.13.164-all.apk">old</a>'
                        else
                            return 1
                        fi;;
                    https://archive-two/*)
                        if [ "$2" = - ]; then
                            printf '%s\n' '<a href="com.google.android.youtube-21.39.525-arm64-v8a.apk">target</a>'
                        else
                            printf downloaded > "$2"
                        fi;;
                    *) return 1;;
                esac
            }
            merge_splits() { return 1; }
            urls=$(printf '%s\n' 'https://archive-one/apks/com.google.android.youtube' 'https://archive-two/apks/com.google.android.youtube')
            get_archive_resp "$urls"
            [[ "$(get_archive_pkg_name)" == com.google.android.youtube ]]
            versions=$(get_archive_vers)
            grep -q '^21.13.164$' <<<"$versions"
            grep -q '^21.39.525$' <<<"$versions"
            version_f=21.39.525
            dl_archive "$urls" 21.39.525 "$TEMP_DIR/stock.apk" arm64-v8a
            [[ "$(cat "$TEMP_DIR/stock.apk")" == downloaded ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_request_uses_flaresolverr_after_direct_403(self) -> None:
        result = self._utils_bash(
            """req() { return 22; }
            curl() {
                cat <<'JSON'
{"status":"ok","solution":{"response":"<html><title>APKMirror</title><body>Cloudflare solver returned a complete APKMirror application page for this regression test.</body></html>","cookies":[{"domain":".apkmirror.com","name":"cf_clearance","value":"token"}],"userAgent":"Mozilla/5.0 test"}}
JSON
            }
            html=$(apkmirror_req "https://www.apkmirror.com/apk/google-inc/youtube" -) || exit 1
            [[ "$html" == '<html><title>APKMirror</title><body>Cloudflare solver returned a complete APKMirror application page for this regression test.</body></html>' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == 'cf_clearance=token' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-user-agent.txt")" == 'Mozilla/5.0 test' ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_recovered_apkmirror_fallback_does_not_emit_error_annotation(self) -> None:
        result = self._utils_bash(
            """GITHUB_REPOSITORY=test/repo
            req() { return 22; }
            _apkmirror_flaresolverr_get() {
                APKMIRROR_RESPONSE='<html><title>APKMirror</title><body>Cloudflare solver returned a complete APKMirror application page for this regression test.</body></html>'
                return 0
            }
            html=$(apkmirror_req "https://www.apkmirror.com/apk/google-inc/youtube" -) || exit 1
            [[ "$html" == '<html><title>APKMirror</title><body>Cloudflare solver returned a complete APKMirror application page for this regression test.</body></html>' ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::warning::", result.stderr)
        self.assertNotIn("::error::", result.stderr)

    def test_apkmirror_uses_cloudflarebypass_after_flaresolverr_fails(self) -> None:
        result = self._utils_bash(
            """req() { return 22; }
            curl() {
                case "$*" in
                    *127.0.0.1:8191*) return 22;;
                    *127.0.0.1:8000/html*)
                        local headers_file="" html_file=""
                        while [ "$#" -gt 0 ]; do
                            case "$1" in
                                -D) headers_file=$2; shift 2;;
                                -o) html_file=$2; shift 2;;
                                *) shift;;
                            esac
                        done
                        printf 'HTTP/1.1 200 OK\\r\\nx-cf-bypasser-user-agent: Mozilla/5.0 CFB\\r\\n\\r\\n' > "$headers_file"
                        printf '%s' '<html><title>APKMirror</title><body>CFB returned a complete APKMirror application page for this regression test.</body></html>' > "$html_file"
                        ;;
                    *127.0.0.1:8000/cookies*) printf '{"cookies":{"cf_clearance":"cfb-token"},"user_agent":"Mozilla/5.0 CFB"}';;
                    *) return 1;;
                esac
            }
            html=$(apkmirror_req "https://www.apkmirror.com/apk/google-inc/youtube" -) || exit 1
            [[ "$html" == '<html><title>APKMirror</title><body>CFB returned a complete APKMirror application page for this regression test.</body></html>' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == 'cf_clearance=cfb-token' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-user-agent.txt")" == 'Mozilla/5.0 CFB' ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_cloakbrowser_html_exports_its_session(self) -> None:
        result = self._utils_bash(
            """python3() {
                [[ "$1" == scripts/apkmirror_cloak_download.py && "$2" == html ]] || return 2
                printf '%s' '<html><title>APKMirror</title><body>CloakBrowser returned a complete APKMirror application page for this regression test.</body></html>' > "$4"
                printf 'cloak-cookie=ok' > "$5"
                printf 'Mozilla/5.0 cloak' > "$6"
            }
            APKMIRROR_TEST_HTML_METHOD=cloakbrowser
            html=$(apkmirror_req "https://www.apkmirror.com/apk/google-inc/youtube" -) || exit 1
            [[ "$html" == '<html><title>APKMirror</title><body>CloakBrowser returned a complete APKMirror application page for this regression test.</body></html>' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == 'cloak-cookie=ok' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-user-agent.txt")" == 'Mozilla/5.0 cloak' ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_forced_curl_cffi_and_cloudscraper_are_individual(self) -> None:
        result = self._utils_bash(
            """python3() {
                [[ "$1" == scripts/apkmirror_http_fallback.py ]] || return 2
                case "$2" in
                    curl_cffi)
                        printf '%s' '<html><title>APKMirror</title><body>curl_cffi returned a complete APKMirror application page for this regression test.</body></html>' > "$4"
                        printf 'curl-cookie=ok' > "$5"
                        printf 'Mozilla/5.0 curl' > "$6"
                        ;;
                    cloudscraper)
                        printf '%s' '<html><title>APKMirror</title><body>CloudScraper returned a complete APKMirror application page for this regression test.</body></html>' > "$4"
                        printf 'scraper-cookie=ok' > "$5"
                        printf 'Mozilla/5.0 scraper' > "$6"
                        ;;
                    *) return 2;;
                esac
            }
            APKMIRROR_TEST_HTML_METHOD=curl_cffi
            html=$(apkmirror_req "https://www.apkmirror.com/apk/google-inc/youtube" -) || exit 1
            [[ "$html" == '<html><title>APKMirror</title><body>curl_cffi returned a complete APKMirror application page for this regression test.</body></html>' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == 'curl-cookie=ok' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-user-agent.txt")" == 'Mozilla/5.0 curl' ]]
            APKMIRROR_TEST_HTML_METHOD=cloudscraper
            html=$(apkmirror_req "https://www.apkmirror.com/apk/google-inc/youtube" -) || exit 1
            [[ "$html" == '<html><title>APKMirror</title><body>CloudScraper returned a complete APKMirror application page for this regression test.</body></html>' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == 'scraper-cookie=ok' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-user-agent.txt")" == 'Mozilla/5.0 scraper' ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_forced_apkmirror_binary_method_ignores_valid_cached_output(self) -> None:
        source_apk = str(self.universal)
        result = self._utils_bash(
            f"""cp "{source_apk}" "$TEMP_DIR/cached.apk"
            _req() {{ printf attempted > "$TEMP_DIR/direct-attempted"; return 1; }}
            req() {{ printf attempted > "$TEMP_DIR/direct-attempted"; return 1; }}
            apkmirror_req() {{ return 1; }}
            APKMIRROR_TEST_BINARY_METHOD=direct
            if apkmirror_download "https://www.apkmirror.com/download.php?id=123" "$TEMP_DIR/cached.apk"; then
                echo "Forced direct mode reused a cached APK instead of testing Direct HTTP" >&2
                exit 1
            fi
            [[ -f "$TEMP_DIR/direct-attempted" ]]
            [[ ! -e "$TEMP_DIR/cached.apk" ]]
            [[ ! -e "$TEMP_DIR/cached.apk.sha256" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_forced_apkmirror_direct_binary_mode_does_not_use_other_fallbacks(self) -> None:
        result = self._utils_bash(
            """_req() { return 1; }
            req() { return 1; }
            apkmirror_req() { return 0; }
            python3() { printf called > "$TEMP_DIR/translate-called"; return 1; }
            APKMIRROR_TEST_BINARY_METHOD=direct
            if apkmirror_download "https://www.apkmirror.com/download.php?id=123" "$TEMP_DIR/direct.apk"; then
                echo "Forced direct mode unexpectedly succeeded" >&2
                exit 1
            fi
            [[ ! -e "$TEMP_DIR/translate-called" ]]
            [[ ! -e "$TEMP_DIR/direct.apk" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_forced_apkmirror_translate_binary_mode_skips_direct_http(self) -> None:
        source_apk = str(self.universal)
        result = self._utils_bash(
            f"""_req() {{
                if [[ "$1" == https://cdn123.r2.cloudflarestorage.com/* ]]; then
                    cp "{source_apk}" "$2"
                    return 0
                fi
                printf direct > "$TEMP_DIR/direct-called"
                return 1
            }}
            req() {{ printf direct > "$TEMP_DIR/direct-called"; return 1; }}
            apkmirror_req() {{ printf refresh > "$TEMP_DIR/session-refresh-called"; return 1; }}
            python3() {{
                [[ "$1" == scripts/apkmirror_http_fallback.py && "$2" == resolve ]] || return 2
                printf '%s\\n' 'https://cdn123.r2.cloudflarestorage.com/file.apk?X-Amz-Signature=test'
            }}
            APKMIRROR_TEST_BINARY_METHOD=translate
            apkmirror_download "https://www.apkmirror.com/download.php?id=123" "$TEMP_DIR/translate.apk"
            cmp -s "{source_apk}" "$TEMP_DIR/translate.apk"
            [[ ! -e "$TEMP_DIR/direct-called" ]]
            [[ ! -e "$TEMP_DIR/session-refresh-called" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_forced_relay_uses_helper_and_saves_session(self) -> None:
        result = self._utils_bash(
            """python3() {
                [[ "$1" == scripts/apkmirror_http_fallback.py && "$2" == html ]] || return 2
                printf '<html><title>APKMirror</title><body>Relay returned a complete APKMirror application page for this regression test.</body></html>' > "$4"
                printf 'relay-cookie=ok' > "$5"
                printf 'Mozilla/5.0 relay' > "$6"
            }
            APKMIRROR_TEST_HTML_METHOD=relay
            html=$(apkmirror_req "https://www.apkmirror.com/apk/google-inc/youtube" -) || exit 1
            [[ "$html" == '<html><title>APKMirror</title><body>Relay returned a complete APKMirror application page for this regression test.</body></html>' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == 'relay-cookie=ok' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-user-agent.txt")" == 'Mozilla/5.0 relay' ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_download_refreshes_solver_session_once(self) -> None:
        result = self._utils_bash(
            """printf 'old-cookie' > "$TEMP_DIR/apkmirror-cookies.txt"
            printf 'Mozilla/5.0 old' > "$TEMP_DIR/apkmirror-user-agent.txt"
            apkmirror_req() {
                printf 'fresh session'
                printf 'fresh-cookie' > "$TEMP_DIR/apkmirror-cookies.txt"
                return 0
            }
            _req() {
                local count=0
                [[ -f "$TEMP_DIR/download-attempts" ]] && count=$(cat "$TEMP_DIR/download-attempts")
                count=$((count + 1))
                printf '%s' "$count" > "$TEMP_DIR/download-attempts"
                [[ "$count" -eq 1 ]] && return 22
                printf 'valid-apk-archive' > "$2"
            }
            apkmirror_download "https://www.apkmirror.com/download/test.apk" "$TEMP_DIR/test.apk" "https://www.apkmirror.com/apk/test/" || exit 1
            [[ "$(cat "$TEMP_DIR/test.apk")" == valid-apk-archive ]]
            [[ "$(cat "$TEMP_DIR/download-attempts")" -eq 2 ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == fresh-cookie ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_auto_fallback_uses_translate_after_http_solvers(self) -> None:
        result = self._utils_bash(
            """req() { return 22; }
            _apkmirror_flaresolverr_get() {
                printf 'flaresolverr\\n' >> "$TEMP_DIR/order"
                return 1
            }
            _apkmirror_cloudflarebypass_get() {
                printf 'cfb\\n' >> "$TEMP_DIR/order"
                return 1
            }
            python3() {
                case "$2" in
                    http)
                        printf 'http\\n' >> "$TEMP_DIR/order"
                        return 1
                        ;;
                    translate)
                        printf 'translate\\n' >> "$TEMP_DIR/order"
                        printf '%s' '<html><title>APKMirror</title><body>Google Translate returned a complete APKMirror application page for this regression test.</body></html>' > "$4"
                        printf 'fresh-cookie' > "$5"
                        printf 'Mozilla/5.0 translate' > "$6"
                        return 0
                        ;;
                    *) return 2;;
                esac
            }
            html=$(apkmirror_req "https://www.apkmirror.com/apk/google-inc/youtube" -) || exit 1
            [[ "$html" == *'Google Translate returned a complete APKMirror application page'* ]]
            [[ "$(cat "$TEMP_DIR/order")" ==         result = self._utils_bash(
            """! _apkmirror_is_usable_html '<html><head><title>Proxy error</title></head><body>This proxy could not reach APKMirror and returned an error page.</body></html>'"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_solver_session_files_are_staged_and_replaced(self) -> None:
        result = self._utils_bash(
            """printf 'old-cookie' > "$TEMP_DIR/apkmirror-cookies.txt"
            printf 'old-agent' > "$TEMP_DIR/apkmirror-user-agent.txt"
            _apkmirror_write_session 'fresh-cookie=ok' 'Mozilla/5.0 fresh' || exit 1
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == 'fresh-cookie=ok' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-user-agent.txt")" == 'Mozilla/5.0 fresh' ]]
            [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name '.apkmirror-*' -print -quit)" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_precedes_archive_in_source_order(self) -> None:
        utils = (ROOT / "utils.sh").read_text(encoding="utf-8")
        match = re.search(r"(?m)^DL_SRCS=\(([^)]*)\)", utils)
        self.assertIsNotNone(match, "utils.sh must declare the source priority")
        source_order = shlex.split(match.group(1))
        self.assertIn("apkmirror", source_order)
        self.assertIn("archive", source_order)
        self.assertLess(source_order.index("apkmirror"), source_order.index("archive"))

        content = (ROOT / "config.toml").read_text(encoding="utf-8")
        profiles = re.split(r"(?m)(?=^\[[^\]]+\]\s*$)", content)
        for profile in profiles:
            if "archive-dlurl" not in profile or "apkmirror-dlurl" not in profile:
                continue
            self.assertLess(profile.index("apkmirror-dlurl"), profile.index("archive-dlurl"))

    def test_profile_names_preserve_config_declaration_order(self) -> None:
        toml_config = self.root / "ordered.toml"
        toml_config.write_text(
            'setting = true\n[Zulu]\nenabled = true\n[Alpha]\nenabled = true\n["With Space"]\nenabled = true\n',
            encoding="utf-8",
        )
        toml_result = self._utils_bash(
            f'__TOML_SOURCE__="{toml_config}"; __TOML_FORMAT__=toml; '
            'names=$(toml_get_table_names) && printf "%s\\n" "$names"'
        )
        self.assertEqual(toml_result.returncode, 0, toml_result.stderr)
        self.assertEqual(toml_result.stdout.splitlines(), ["Zulu", "Alpha", "With Space"])

        json_config = self.root / "ordered.json"
        json_config.write_text(
            '{"setting":true,"Zulu":{"enabled":true},"Alpha":{"enabled":true},"With Space":{"enabled":true}}',
            encoding="utf-8",
        )
        json_result = self._utils_bash(
            f'__TOML_SOURCE__="{json_config}"; __TOML_FORMAT__=json; '
            'names=$(toml_get_table_names) && printf "%s\\n" "$names"'
        )
        self.assertEqual(json_result.returncode, 0, json_result.stderr)
        self.assertEqual(json_result.stdout.splitlines(), ["Zulu", "Alpha", "With Space"])

        filtered_result = self._utils_bash(
            f'__TOML_SOURCE__="{toml_config}"; __TOML_FORMAT__=toml; '
            'toml_filter_profiles "Alpha"'
        )
        self.assertEqual(filtered_result.returncode, 0, filtered_result.stderr)
        filtered = json.loads(filtered_result.stdout)
        self.assertEqual(list(filtered), ["setting", "Alpha"])

    def test_config_profiles_have_valid_flags_and_consistent_engines(self) -> None:
        config = tomllib.loads((ROOT / "config.toml").read_text(encoding="utf-8"))
        profiles = {
            name: value
            for name, value in config.items()
            if isinstance(value, dict)
        }
        self.assertTrue(profiles, "config.toml must define at least one build profile")

        expected_patch_sources = {
            "rvx-anddea": "anddea/revanced-patches",
            "morphe": "MorpheApp/morphe-patches",
            "rvx-a6-7": "kitadai31/revanced-patches-android6-7",
        }

        for name, profile in profiles.items():
            with self.subTest(profile=name):
                # Profiles are enabled by default when the key is omitted.
                if "enabled" in profile:
                    self.assertIsInstance(profile["enabled"], bool)

                self.assertIsInstance(profile.get("app-name"), str)
                self.assertTrue(profile["app-name"].strip())
                self.assertIsInstance(profile.get("rv-brand"), str)
                self.assertTrue(profile["rv-brand"].strip())

                if "build-mode" in profile:
                    self.assertIn(profile["build-mode"], {"apk", "module", "both"})

                if "remove-rv-integrations-checks" in profile:
                    self.assertIsInstance(profile["remove-rv-integrations-checks"], bool)

                if "reseam-args" in profile:
                    self.assertIsInstance(profile["reseam-args"], list)
                    self.assertTrue(all(isinstance(arg, str) for arg in profile["reseam-args"]))

                brand = profile["rv-brand"]
                expected_source = expected_patch_sources.get(brand)
                if expected_source is not None:
                    self.assertEqual(profile.get("patches-source"), expected_source)

    def test_reseam_uses_temporary_ecdsa_key_and_preserves_jhc_keypair(self) -> None:
        result = self._utils_bash(
            """openssl ecparam -name prime256v1 -genkey -noout -out original.pem
            openssl pkcs8 -topk8 -nocrypt -in original.pem -outform DER -out "$CWD/ks.jhc.pk8"
            openssl req -new -x509 -key original.pem -out "$CWD/ks.jhc.x509.pem" -days 30 -subj /CN=JHC
            cp "$CWD/ks.jhc.pk8" "$TEMP_DIR/original.pk8"
            cp "$CWD/ks.jhc.x509.pem" "$TEMP_DIR/original.pem"
            _reseam_create_temporary_signing_identity
            openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -text -noout | grep -q 'prime256v1'
            openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -noout >/dev/null
            cmp "$CWD/ks.jhc.pk8" "$TEMP_DIR/original.pk8"
            cmp "$CWD/ks.jhc.x509.pem" "$TEMP_DIR/original.pem"
            [[ "$RESEAM_SIGNING_KEY" != "$CWD/ks.jhc.pk8" ]]
            [[ "$RESEAM_SIGNING_CERT" != "$CWD/ks.jhc.x509.pem" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_patch_release_json_resolves_both_tag_prefix_forms_and_dev(self) -> None:
        result = self._bash(
            """get_highest_ver() { sort -s -t- -k1,1Vr | head -1; }
            gh_req() {
                case "$1" in
                    */tags/v1.2.3) echo '{"tag_name":"v1.2.3","assets":[]}';;
                    */tags/1.2.3) echo '{"tag_name":"1.2.3","assets":[]}';;
                    */tags/v2.0.0) echo '{"tag_name":"v2.0.0","assets":[]}';;
                    */releases) echo '[{"tag_name":"v2.0.0"},{"tag_name":"v1.9.9"},{"tag_name":"v1.10.0"}]';;
                    *) return 1;;
                esac
            }
            for configured in 1.2.3 v1.2.3; do
                release=$(patch_release_json owner/repo "$configured") || exit 1
                [[ "$(jq -r '.tag_name' <<<"$release")" == v1.2.3 ]] || exit 2
            done
            release=$(patch_release_json owner/repo 2.0.0) || exit 3
            [[ "$(jq -r '.tag_name' <<<"$release")" == v2.0.0 ]] || exit 4
            release=$(patch_release_json owner/repo v2.0.0) || exit 5
            [[ "$(jq -r '.tag_name' <<<"$release")" == v2.0.0 ]] || exit 6
            release=$(patch_release_json owner/repo dev) || exit 7
            [[ "$(jq -r '.tag_name' <<<"$release")" == v2.0.0 ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_prebuilts_use_shared_resolver_for_cli_and_patch_versions(self) -> None:
        result = self._utils_bash(
            """gh_req() {
                case "$1" in
                    */MorpheApp/morphe-patches/releases/tags/v1.2.3)
                        echo '{"tag_name":"v1.2.3","assets":[{"name":"patches-1.2.3.mpp","browser_download_url":"https://download/patches"}]}';;
                    */MorpheApp/morphe-cli/releases/tags/v2.3.4)
                        echo '{"tag_name":"v2.3.4","assets":[{"name":"morphe-desktop-2.3.4-all.jar","browser_download_url":"https://download/cli"}]}';;
                    *) return 1;;
                esac
            }
            gh_dl() { printf downloaded > "$1"; }
            output=$(get_prebuilts MorpheApp/morphe-cli v2.3.4 MorpheApp/morphe-patches 1.2.3 mpp 2>/dev/null)
            [[ "$output" == *"patches-1.2.3.mpp"* && "$output" == *"morphe-desktop-2.3.4-all.jar"* ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_config_update_uses_shared_release_resolver(self) -> None:
        utils = (ROOT / "utils.sh").read_text(encoding="utf-8")
        config_update = utils.split("config_update() {", 1)[1].split("# Validate a downloaded", 1)[0]
        self.assertIn('patch_release_json "$reseam_source" "$PATCHES_VER"', config_update)
        self.assertIn('patch_release_json "$cli_src" "$cli_ver"', config_update)
        self.assertIn('patch_release_json "$PATCHES_SRC" "$PATCHES_VER"', config_update)
        self.assertNotIn("${PATCHES_VER#v}", config_update)
        self.assertNotIn("${cli_ver#v}", config_update)

    def test_patch_format_detects_reseam_assets(self) -> None:
        result = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches-1.reseam"},{"name":"patches-2.reseam"},{"name":"patches.json"}]}'; }
            detect_patch_format '["owner/reseam"]' latest"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "reseam")

    def test_patch_format_detects_revanced_and_morphe_formats(self) -> None:
        rvp = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches.rvp"}]}'; }
            detect_patch_format '["owner/revanced"]' latest"""
        )
        mpp = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches.mpp"}]}'; }
            detect_patch_format '["owner/morphe"]' latest"""
        )
        self.assertEqual(rvp.returncode, 0, rvp.stderr)
        self.assertEqual(rvp.stdout.strip(), "rvp")
        self.assertEqual(mpp.returncode, 0, mpp.stderr)
        self.assertEqual(mpp.stdout.strip(), "mpp")

    def test_patch_format_rejects_mixed_and_unknown_assets(self) -> None:
        mixed = self._bash(
            """gh_req() { case "$1" in *first*) echo '{"assets":[{"name":"patches.rvp"}]}';;
            *) echo '{"assets":[{"name":"patches.reseam"}]}';; esac; }
            detect_patch_format '["owner/first","owner/second"]' latest"""
        )
        unknown = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches.jar"}]}'; }
            detect_patch_format '["owner/unknown"]' latest"""
        )
        self.assertNotEqual(mixed.returncode, 0)
        self.assertNotEqual(unknown.returncode, 0)

    def test_patch_format_rejects_ambiguous_morphe_assets(self) -> None:
        result = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches-a.mpp"},{"name":"patches-b.mpp"}]}'; }
            detect_patch_format '["owner/morphe"]' latest"""
        )
        self.assertNotEqual(result.returncode, 0)

    def test_reseam_engine_line_matches_official_compatibility_rules(self) -> None:
        result = self._bash(
            """[[ "$(reseam_engine_line 1.4.1)" == 1 ]]
            [[ "$(reseam_engine_line v1.6.0)" == 1 ]]
            [[ "$(reseam_engine_line 1.7.0)" == 1 ]]
            [[ "$(reseam_engine_line 2.0.0)" == 2 ]]
            [[ "$(reseam_engine_line 0.4.1)" == 0.4 ]]
            [[ "$(reseam_engine_line 0.4.9)" == 0.4 ]]
            [[ "$(reseam_engine_line 0.5.0)" == 0.5 ]]
            ! reseam_engine_line 1.6
            ! reseam_engine_line invalid"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_reseam_latest_cli_is_matched_to_bundle_engine(self) -> None:
        bundle = self.root / "engine-matched.reseam"
        with zipfile.ZipFile(bundle, "w") as archive:
            archive.writestr(
                "manifest.toml",
                'version = "5.0.0-dev.2"\nengine = "1.4.1"\n',
            )
        public_key = "a" * 64
        result = self._bash(
            f"""OS=GNU/Linux
            gh_req() {{
                case "$1" in
                    */Reseam/reseam/releases/latest)
                        echo '{{"tag_name":"v1.5.0","assets":[{{"name":"reseam-linux-x64","browser_download_url":"https://download/cli-latest"}}]}}';;
                    */Reseam/reseam/releases/tags/v1.4.1)
                        echo '{{"tag_name":"v1.4.1","assets":[{{"name":"reseam-linux-x64","browser_download_url":"https://download/cli-engine"}}]}}';;
                    */anddea/revanced-patches/releases/latest)
                        echo '{{"tag_name":"v5.0.0-dev.2","assets":[{{"name":"rvx-patches.reseam","browser_download_url":"https://download/bundle"}},{{"name":"patches.json","browser_download_url":"https://download/index"}}]}}';;
                    *) return 1;;
                esac
            }}
            gh_dl() {{
                case "$2" in
                    *cli-*)
                        cat > "$1" <<'CLI'
#!/usr/bin/env bash
if [[ "$1" == bundle && "$2" == list ]]; then
  printf '%s\\n' '{{"patches":[]}}'
else
  exit 2
fi
CLI
                        chmod +x "$1";;
                    *bundle*) cp "{bundle}" "$1";;
                    *index*) printf '%s\\n' '{{"bundle":{{"public_key":"{public_key}"}},"releases":[{{"version":"5.0.0-dev.2","patches":[]}}]}}' > "$1";;
                    *) return 1;;
                esac
            }}
            result=$(get_reseam_prebuilts "Reseam/reseam" latest '["anddea/revanced-patches"]' latest "")
            read -r cli_file cli_tag metadata_file <<< "$result"
            [[ "$cli_tag" == v1.4.1 ]]
            [[ "$cli_file" == *reseam-1.4.1-linux-x64 ]]
            [[ -s "$metadata_file" ]]
            """
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_multiple_bundle_catalog_is_combined_and_deduplicated(self) -> None:
        cli = self.root / "fake-reseam"
        cli.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == bundle && \"$2\" == list ]]; then\n"
            "  case \"$3\" in first.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"darkColor\"}]}]}';;\n"
            "    second.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"darkColor\"}]},{\"id\":\"gms\",\"name\":\"GmsCore support\",\"options\":[{\"key\":\"packageNameYouTube\"}]},{\"id\":\"other.hideAds\",\"name\":\"Hide ads\"}]}';;\n"
            "  esac\nelse exit 2; fi\n",
            encoding="utf-8",
        )
        cli.chmod(0o755)
        metadata = self.root / "meta.json"
        metadata.write_text(json.dumps({"bundles": [
            {"path": "first.reseam", "trust_key": "aa"},
            {"path": "second.reseam", "trust_key": "bb"},
        ]}), encoding="utf-8")
        result = self._bash(f'catalog=$(reseam_catalog "{cli}" "{metadata}") && cat "$catalog"')
        self.assertEqual(result.returncode, 0, result.stderr)
        catalog = json.loads(result.stdout)
        self.assertEqual({p["name"] for p in catalog["patches"]}, {"Theme", "GmsCore support", "Hide ads"})
        self.assertEqual({p["id"] for p in catalog["patches"]}, {"theme", "gms", "other.hideAds"})
        self.assertEqual(len(catalog["patches"]), 3)

    def test_multiple_bundle_catalog_rejects_conflicting_duplicate(self) -> None:
        cli = self.root / "fake-reseam"
        cli.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == bundle && \"$2\" == list ]]; then\n"
            "  case \"$3\" in first.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"darkColor\"}]}]}';;\n"
            "    second.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"lightColor\"}]}]}';;\n"
            "  esac\nelse exit 2; fi\n",
            encoding="utf-8",
        )
        cli.chmod(0o755)
        metadata = self.root / "meta.json"
        metadata.write_text(json.dumps({"bundles": [
            {"path": "first.reseam", "trust_key": "aa"},
            {"path": "second.reseam", "trust_key": "bb"},
        ]}), encoding="utf-8")
        result = self._bash(f'catalog=$(reseam_catalog "{cli}" "{metadata}")')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("conflicting definitions", result.stderr)

    def test_selection_rejects_unknown_patch_or_option(self) -> None:
        catalog = self.root / "catalog.json"
        catalog.write_text(json.dumps({"patches": [
            {"name": "Theme", "id": "theme", "options": [{"key": "darkColor"}]}
        ]}), encoding="utf-8")
        bad_patch = self._bash(f'args=(); reseam_selection_args "{catalog}" "\'Unknown\'" "" false "" args')
        self.assertNotEqual(bad_patch.returncode, 0)
        options = self.root / "options.json"
        options.write_text(json.dumps({"patches": {
            "Theme": {"options": {"unknownOption": "x"}}
        }}), encoding="utf-8")
        bad_option = self._bash(f'args=(); reseam_selection_args "{catalog}" "" "" false "{options}" args')
        self.assertNotEqual(bad_option.returncode, 0)

    def test_universal_apk_is_split_using_actual_abis(self) -> None:
        result = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea all all app.youtube false'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        names = sorted(p.name for p in self.build.glob("*.apk"))
        self.assertEqual(names, [
            "fixture-arm64-v8a-rvx-anddea.apk",
            "fixture-armeabi-v7a-rvx-anddea.apk",
            "fixture-x86_64-rvx-anddea.apk",
        ])
        for name in names:
            abi = name.replace("fixture-", "").replace("-rvx-anddea.apk", "")
            with zipfile.ZipFile(self.build / name) as apk:
                native = [n for n in apk.namelist() if n.startswith("lib/") and n.endswith(".so")]
                self.assertEqual({n.split("/")[1] for n in native}, {abi})
        manifest = self.root / ".build-abi-manifests" / "fixture-rvx-anddea-all.abis"
        self.assertTrue(manifest.is_file())

    def test_explicit_armv7_maps_to_armeabi_v7a(self) -> None:
        result = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea arm-v7a arm-v7a app.youtube false'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.build / "fixture-armeabi-v7a-rvx-anddea.apk").is_file())
        self.assertEqual(len(list(self.build.glob("*.apk"))), 1)


    def test_both_builds_keep_both_requested_architectures(self) -> None:
        arm64 = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea both arm64-v8a app.youtube false'
        )
        self.assertEqual(arm64.returncode, 0, arm64.stderr)
        armv7 = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea both arm-v7a app.youtube false'
        )
        self.assertEqual(armv7.returncode, 0, armv7.stderr)
        self.assertEqual(
            sorted(p.name for p in self.build.glob("*.apk")),
            ["fixture-arm64-v8a-rvx-anddea.apk", "fixture-armeabi-v7a-rvx-anddea.apk"],
        )

    def test_failed_split_does_not_publish_partial_apks(self) -> None:
        self._tool(
            "zipalign",
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == -c ]]; then [[ -f \"${@: -1}\" ]]; exit; fi\n"
            "if [[ \"$5\" == *x86_64* ]]; then exit 9; fi\n"
            "cp \"$5\" \"$6\"\n",
        )
        result = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea all all app.youtube false'
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(self.build.glob("*.apk")), [])
if __name__ == "__main__":
    unittest.main()
http\\nflaresolverr\\ncfb\\ntranslate' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == fresh-cookie ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_auto_fallback_uses_cloakbrowser_after_translate_fails(self) -> None:
        result = self._utils_bash(
            """req() { return 22; }
            _apkmirror_flaresolverr_get() { printf 'flaresolverr\\n' >> "$TEMP_DIR/order"; return 1; }
            _apkmirror_cloudflarebypass_get() { printf 'cfb\\n' >> "$TEMP_DIR/order"; return 1; }
            python3() {
                case "$2" in
                    http|translate)
                        printf '%s\\n' "$2" >> "$TEMP_DIR/order"
                        return 1
                        ;;
                    html)
                        printf 'cloakbrowser\\n' >> "$TEMP_DIR/order"
                        printf '%s' '<html><title>APKMirror</title><body>CloakBrowser returned a complete APKMirror application page for this regression test.</body></html>' > "$4"
                        printf 'cloak-cookie' > "$5"
                        printf 'Mozilla/5.0 cloak' > "$6"
                        return 0
                        ;;
                    *) return 2;;
                esac
            }
            html=$(apkmirror_req "https://www.apkmirror.com/apk/google-inc/youtube" -) || exit 1
            [[ "$html" == *'CloakBrowser returned a complete APKMirror application page'* ]]
            [[ "$(cat "$TEMP_DIR/order")" ==         result = self._utils_bash(
            """! _apkmirror_is_usable_html '<html><head><title>Proxy error</title></head><body>This proxy could not reach APKMirror and returned an error page.</body></html>'"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_solver_session_files_are_staged_and_replaced(self) -> None:
        result = self._utils_bash(
            """printf 'old-cookie' > "$TEMP_DIR/apkmirror-cookies.txt"
            printf 'old-agent' > "$TEMP_DIR/apkmirror-user-agent.txt"
            _apkmirror_write_session 'fresh-cookie=ok' 'Mozilla/5.0 fresh' || exit 1
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == 'fresh-cookie=ok' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-user-agent.txt")" == 'Mozilla/5.0 fresh' ]]
            [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name '.apkmirror-*' -print -quit)" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_precedes_archive_in_source_order(self) -> None:
        utils = (ROOT / "utils.sh").read_text(encoding="utf-8")
        match = re.search(r"(?m)^DL_SRCS=\(([^)]*)\)", utils)
        self.assertIsNotNone(match, "utils.sh must declare the source priority")
        source_order = shlex.split(match.group(1))
        self.assertIn("apkmirror", source_order)
        self.assertIn("archive", source_order)
        self.assertLess(source_order.index("apkmirror"), source_order.index("archive"))

        content = (ROOT / "config.toml").read_text(encoding="utf-8")
        profiles = re.split(r"(?m)(?=^\[[^\]]+\]\s*$)", content)
        for profile in profiles:
            if "archive-dlurl" not in profile or "apkmirror-dlurl" not in profile:
                continue
            self.assertLess(profile.index("apkmirror-dlurl"), profile.index("archive-dlurl"))

    def test_profile_names_preserve_config_declaration_order(self) -> None:
        toml_config = self.root / "ordered.toml"
        toml_config.write_text(
            'setting = true\n[Zulu]\nenabled = true\n[Alpha]\nenabled = true\n["With Space"]\nenabled = true\n',
            encoding="utf-8",
        )
        toml_result = self._utils_bash(
            f'__TOML_SOURCE__="{toml_config}"; __TOML_FORMAT__=toml; '
            'names=$(toml_get_table_names) && printf "%s\\n" "$names"'
        )
        self.assertEqual(toml_result.returncode, 0, toml_result.stderr)
        self.assertEqual(toml_result.stdout.splitlines(), ["Zulu", "Alpha", "With Space"])

        json_config = self.root / "ordered.json"
        json_config.write_text(
            '{"setting":true,"Zulu":{"enabled":true},"Alpha":{"enabled":true},"With Space":{"enabled":true}}',
            encoding="utf-8",
        )
        json_result = self._utils_bash(
            f'__TOML_SOURCE__="{json_config}"; __TOML_FORMAT__=json; '
            'names=$(toml_get_table_names) && printf "%s\\n" "$names"'
        )
        self.assertEqual(json_result.returncode, 0, json_result.stderr)
        self.assertEqual(json_result.stdout.splitlines(), ["Zulu", "Alpha", "With Space"])

        filtered_result = self._utils_bash(
            f'__TOML_SOURCE__="{toml_config}"; __TOML_FORMAT__=toml; '
            'toml_filter_profiles "Alpha"'
        )
        self.assertEqual(filtered_result.returncode, 0, filtered_result.stderr)
        filtered = json.loads(filtered_result.stdout)
        self.assertEqual(list(filtered), ["setting", "Alpha"])

    def test_config_profiles_have_valid_flags_and_consistent_engines(self) -> None:
        config = tomllib.loads((ROOT / "config.toml").read_text(encoding="utf-8"))
        profiles = {
            name: value
            for name, value in config.items()
            if isinstance(value, dict)
        }
        self.assertTrue(profiles, "config.toml must define at least one build profile")

        expected_patch_sources = {
            "rvx-anddea": "anddea/revanced-patches",
            "morphe": "MorpheApp/morphe-patches",
            "rvx-a6-7": "kitadai31/revanced-patches-android6-7",
        }

        for name, profile in profiles.items():
            with self.subTest(profile=name):
                # Profiles are enabled by default when the key is omitted.
                if "enabled" in profile:
                    self.assertIsInstance(profile["enabled"], bool)

                self.assertIsInstance(profile.get("app-name"), str)
                self.assertTrue(profile["app-name"].strip())
                self.assertIsInstance(profile.get("rv-brand"), str)
                self.assertTrue(profile["rv-brand"].strip())

                if "build-mode" in profile:
                    self.assertIn(profile["build-mode"], {"apk", "module", "both"})

                if "remove-rv-integrations-checks" in profile:
                    self.assertIsInstance(profile["remove-rv-integrations-checks"], bool)

                if "reseam-args" in profile:
                    self.assertIsInstance(profile["reseam-args"], list)
                    self.assertTrue(all(isinstance(arg, str) for arg in profile["reseam-args"]))

                brand = profile["rv-brand"]
                expected_source = expected_patch_sources.get(brand)
                if expected_source is not None:
                    self.assertEqual(profile.get("patches-source"), expected_source)

    def test_reseam_uses_temporary_ecdsa_key_and_preserves_jhc_keypair(self) -> None:
        result = self._utils_bash(
            """openssl ecparam -name prime256v1 -genkey -noout -out original.pem
            openssl pkcs8 -topk8 -nocrypt -in original.pem -outform DER -out "$CWD/ks.jhc.pk8"
            openssl req -new -x509 -key original.pem -out "$CWD/ks.jhc.x509.pem" -days 30 -subj /CN=JHC
            cp "$CWD/ks.jhc.pk8" "$TEMP_DIR/original.pk8"
            cp "$CWD/ks.jhc.x509.pem" "$TEMP_DIR/original.pem"
            _reseam_create_temporary_signing_identity
            openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -text -noout | grep -q 'prime256v1'
            openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -noout >/dev/null
            cmp "$CWD/ks.jhc.pk8" "$TEMP_DIR/original.pk8"
            cmp "$CWD/ks.jhc.x509.pem" "$TEMP_DIR/original.pem"
            [[ "$RESEAM_SIGNING_KEY" != "$CWD/ks.jhc.pk8" ]]
            [[ "$RESEAM_SIGNING_CERT" != "$CWD/ks.jhc.x509.pem" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_patch_release_json_resolves_both_tag_prefix_forms_and_dev(self) -> None:
        result = self._bash(
            """get_highest_ver() { sort -s -t- -k1,1Vr | head -1; }
            gh_req() {
                case "$1" in
                    */tags/v1.2.3) echo '{"tag_name":"v1.2.3","assets":[]}';;
                    */tags/1.2.3) echo '{"tag_name":"1.2.3","assets":[]}';;
                    */tags/v2.0.0) echo '{"tag_name":"v2.0.0","assets":[]}';;
                    */releases) echo '[{"tag_name":"v2.0.0"},{"tag_name":"v1.9.9"},{"tag_name":"v1.10.0"}]';;
                    *) return 1;;
                esac
            }
            for configured in 1.2.3 v1.2.3; do
                release=$(patch_release_json owner/repo "$configured") || exit 1
                [[ "$(jq -r '.tag_name' <<<"$release")" == v1.2.3 ]] || exit 2
            done
            release=$(patch_release_json owner/repo 2.0.0) || exit 3
            [[ "$(jq -r '.tag_name' <<<"$release")" == v2.0.0 ]] || exit 4
            release=$(patch_release_json owner/repo v2.0.0) || exit 5
            [[ "$(jq -r '.tag_name' <<<"$release")" == v2.0.0 ]] || exit 6
            release=$(patch_release_json owner/repo dev) || exit 7
            [[ "$(jq -r '.tag_name' <<<"$release")" == v2.0.0 ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_prebuilts_use_shared_resolver_for_cli_and_patch_versions(self) -> None:
        result = self._utils_bash(
            """gh_req() {
                case "$1" in
                    */MorpheApp/morphe-patches/releases/tags/v1.2.3)
                        echo '{"tag_name":"v1.2.3","assets":[{"name":"patches-1.2.3.mpp","browser_download_url":"https://download/patches"}]}';;
                    */MorpheApp/morphe-cli/releases/tags/v2.3.4)
                        echo '{"tag_name":"v2.3.4","assets":[{"name":"morphe-desktop-2.3.4-all.jar","browser_download_url":"https://download/cli"}]}';;
                    *) return 1;;
                esac
            }
            gh_dl() { printf downloaded > "$1"; }
            output=$(get_prebuilts MorpheApp/morphe-cli v2.3.4 MorpheApp/morphe-patches 1.2.3 mpp 2>/dev/null)
            [[ "$output" == *"patches-1.2.3.mpp"* && "$output" == *"morphe-desktop-2.3.4-all.jar"* ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_config_update_uses_shared_release_resolver(self) -> None:
        utils = (ROOT / "utils.sh").read_text(encoding="utf-8")
        config_update = utils.split("config_update() {", 1)[1].split("# Validate a downloaded", 1)[0]
        self.assertIn('patch_release_json "$reseam_source" "$PATCHES_VER"', config_update)
        self.assertIn('patch_release_json "$cli_src" "$cli_ver"', config_update)
        self.assertIn('patch_release_json "$PATCHES_SRC" "$PATCHES_VER"', config_update)
        self.assertNotIn("${PATCHES_VER#v}", config_update)
        self.assertNotIn("${cli_ver#v}", config_update)

    def test_patch_format_detects_reseam_assets(self) -> None:
        result = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches-1.reseam"},{"name":"patches-2.reseam"},{"name":"patches.json"}]}'; }
            detect_patch_format '["owner/reseam"]' latest"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "reseam")

    def test_patch_format_detects_revanced_and_morphe_formats(self) -> None:
        rvp = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches.rvp"}]}'; }
            detect_patch_format '["owner/revanced"]' latest"""
        )
        mpp = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches.mpp"}]}'; }
            detect_patch_format '["owner/morphe"]' latest"""
        )
        self.assertEqual(rvp.returncode, 0, rvp.stderr)
        self.assertEqual(rvp.stdout.strip(), "rvp")
        self.assertEqual(mpp.returncode, 0, mpp.stderr)
        self.assertEqual(mpp.stdout.strip(), "mpp")

    def test_patch_format_rejects_mixed_and_unknown_assets(self) -> None:
        mixed = self._bash(
            """gh_req() { case "$1" in *first*) echo '{"assets":[{"name":"patches.rvp"}]}';;
            *) echo '{"assets":[{"name":"patches.reseam"}]}';; esac; }
            detect_patch_format '["owner/first","owner/second"]' latest"""
        )
        unknown = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches.jar"}]}'; }
            detect_patch_format '["owner/unknown"]' latest"""
        )
        self.assertNotEqual(mixed.returncode, 0)
        self.assertNotEqual(unknown.returncode, 0)

    def test_patch_format_rejects_ambiguous_morphe_assets(self) -> None:
        result = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches-a.mpp"},{"name":"patches-b.mpp"}]}'; }
            detect_patch_format '["owner/morphe"]' latest"""
        )
        self.assertNotEqual(result.returncode, 0)

    def test_reseam_engine_line_matches_official_compatibility_rules(self) -> None:
        result = self._bash(
            """[[ "$(reseam_engine_line 1.4.1)" == 1 ]]
            [[ "$(reseam_engine_line v1.6.0)" == 1 ]]
            [[ "$(reseam_engine_line 1.7.0)" == 1 ]]
            [[ "$(reseam_engine_line 2.0.0)" == 2 ]]
            [[ "$(reseam_engine_line 0.4.1)" == 0.4 ]]
            [[ "$(reseam_engine_line 0.4.9)" == 0.4 ]]
            [[ "$(reseam_engine_line 0.5.0)" == 0.5 ]]
            ! reseam_engine_line 1.6
            ! reseam_engine_line invalid"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_reseam_latest_cli_is_matched_to_bundle_engine(self) -> None:
        bundle = self.root / "engine-matched.reseam"
        with zipfile.ZipFile(bundle, "w") as archive:
            archive.writestr(
                "manifest.toml",
                'version = "5.0.0-dev.2"\nengine = "1.4.1"\n',
            )
        public_key = "a" * 64
        result = self._bash(
            f"""OS=GNU/Linux
            gh_req() {{
                case "$1" in
                    */Reseam/reseam/releases/latest)
                        echo '{{"tag_name":"v1.5.0","assets":[{{"name":"reseam-linux-x64","browser_download_url":"https://download/cli-latest"}}]}}';;
                    */Reseam/reseam/releases/tags/v1.4.1)
                        echo '{{"tag_name":"v1.4.1","assets":[{{"name":"reseam-linux-x64","browser_download_url":"https://download/cli-engine"}}]}}';;
                    */anddea/revanced-patches/releases/latest)
                        echo '{{"tag_name":"v5.0.0-dev.2","assets":[{{"name":"rvx-patches.reseam","browser_download_url":"https://download/bundle"}},{{"name":"patches.json","browser_download_url":"https://download/index"}}]}}';;
                    *) return 1;;
                esac
            }}
            gh_dl() {{
                case "$2" in
                    *cli-*)
                        cat > "$1" <<'CLI'
#!/usr/bin/env bash
if [[ "$1" == bundle && "$2" == list ]]; then
  printf '%s\\n' '{{"patches":[]}}'
else
  exit 2
fi
CLI
                        chmod +x "$1";;
                    *bundle*) cp "{bundle}" "$1";;
                    *index*) printf '%s\\n' '{{"bundle":{{"public_key":"{public_key}"}},"releases":[{{"version":"5.0.0-dev.2","patches":[]}}]}}' > "$1";;
                    *) return 1;;
                esac
            }}
            result=$(get_reseam_prebuilts "Reseam/reseam" latest '["anddea/revanced-patches"]' latest "")
            read -r cli_file cli_tag metadata_file <<< "$result"
            [[ "$cli_tag" == v1.4.1 ]]
            [[ "$cli_file" == *reseam-1.4.1-linux-x64 ]]
            [[ -s "$metadata_file" ]]
            """
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_multiple_bundle_catalog_is_combined_and_deduplicated(self) -> None:
        cli = self.root / "fake-reseam"
        cli.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == bundle && \"$2\" == list ]]; then\n"
            "  case \"$3\" in first.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"darkColor\"}]}]}';;\n"
            "    second.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"darkColor\"}]},{\"id\":\"gms\",\"name\":\"GmsCore support\",\"options\":[{\"key\":\"packageNameYouTube\"}]},{\"id\":\"other.hideAds\",\"name\":\"Hide ads\"}]}';;\n"
            "  esac\nelse exit 2; fi\n",
            encoding="utf-8",
        )
        cli.chmod(0o755)
        metadata = self.root / "meta.json"
        metadata.write_text(json.dumps({"bundles": [
            {"path": "first.reseam", "trust_key": "aa"},
            {"path": "second.reseam", "trust_key": "bb"},
        ]}), encoding="utf-8")
        result = self._bash(f'catalog=$(reseam_catalog "{cli}" "{metadata}") && cat "$catalog"')
        self.assertEqual(result.returncode, 0, result.stderr)
        catalog = json.loads(result.stdout)
        self.assertEqual({p["name"] for p in catalog["patches"]}, {"Theme", "GmsCore support", "Hide ads"})
        self.assertEqual({p["id"] for p in catalog["patches"]}, {"theme", "gms", "other.hideAds"})
        self.assertEqual(len(catalog["patches"]), 3)

    def test_multiple_bundle_catalog_rejects_conflicting_duplicate(self) -> None:
        cli = self.root / "fake-reseam"
        cli.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == bundle && \"$2\" == list ]]; then\n"
            "  case \"$3\" in first.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"darkColor\"}]}]}';;\n"
            "    second.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"lightColor\"}]}]}';;\n"
            "  esac\nelse exit 2; fi\n",
            encoding="utf-8",
        )
        cli.chmod(0o755)
        metadata = self.root / "meta.json"
        metadata.write_text(json.dumps({"bundles": [
            {"path": "first.reseam", "trust_key": "aa"},
            {"path": "second.reseam", "trust_key": "bb"},
        ]}), encoding="utf-8")
        result = self._bash(f'catalog=$(reseam_catalog "{cli}" "{metadata}")')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("conflicting definitions", result.stderr)

    def test_selection_rejects_unknown_patch_or_option(self) -> None:
        catalog = self.root / "catalog.json"
        catalog.write_text(json.dumps({"patches": [
            {"name": "Theme", "id": "theme", "options": [{"key": "darkColor"}]}
        ]}), encoding="utf-8")
        bad_patch = self._bash(f'args=(); reseam_selection_args "{catalog}" "\'Unknown\'" "" false "" args')
        self.assertNotEqual(bad_patch.returncode, 0)
        options = self.root / "options.json"
        options.write_text(json.dumps({"patches": {
            "Theme": {"options": {"unknownOption": "x"}}
        }}), encoding="utf-8")
        bad_option = self._bash(f'args=(); reseam_selection_args "{catalog}" "" "" false "{options}" args')
        self.assertNotEqual(bad_option.returncode, 0)

    def test_universal_apk_is_split_using_actual_abis(self) -> None:
        result = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea all all app.youtube false'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        names = sorted(p.name for p in self.build.glob("*.apk"))
        self.assertEqual(names, [
            "fixture-arm64-v8a-rvx-anddea.apk",
            "fixture-armeabi-v7a-rvx-anddea.apk",
            "fixture-x86_64-rvx-anddea.apk",
        ])
        for name in names:
            abi = name.replace("fixture-", "").replace("-rvx-anddea.apk", "")
            with zipfile.ZipFile(self.build / name) as apk:
                native = [n for n in apk.namelist() if n.startswith("lib/") and n.endswith(".so")]
                self.assertEqual({n.split("/")[1] for n in native}, {abi})
        manifest = self.root / ".build-abi-manifests" / "fixture-rvx-anddea-all.abis"
        self.assertTrue(manifest.is_file())

    def test_explicit_armv7_maps_to_armeabi_v7a(self) -> None:
        result = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea arm-v7a arm-v7a app.youtube false'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.build / "fixture-armeabi-v7a-rvx-anddea.apk").is_file())
        self.assertEqual(len(list(self.build.glob("*.apk"))), 1)


    def test_both_builds_keep_both_requested_architectures(self) -> None:
        arm64 = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea both arm64-v8a app.youtube false'
        )
        self.assertEqual(arm64.returncode, 0, arm64.stderr)
        armv7 = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea both arm-v7a app.youtube false'
        )
        self.assertEqual(armv7.returncode, 0, armv7.stderr)
        self.assertEqual(
            sorted(p.name for p in self.build.glob("*.apk")),
            ["fixture-arm64-v8a-rvx-anddea.apk", "fixture-armeabi-v7a-rvx-anddea.apk"],
        )

    def test_failed_split_does_not_publish_partial_apks(self) -> None:
        self._tool(
            "zipalign",
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == -c ]]; then [[ -f \"${@: -1}\" ]]; exit; fi\n"
            "if [[ \"$5\" == *x86_64* ]]; then exit 9; fi\n"
            "cp \"$5\" \"$6\"\n",
        )
        result = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea all all app.youtube false'
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(self.build.glob("*.apk")), [])
if __name__ == "__main__":
    unittest.main()
http\\nflaresolverr\\ncfb\\ntranslate\\ncloakbrowser' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == cloak-cookie ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_html_validator_rejects_unrelated_page_mentions(self) -> None:
        result = self._utils_bash(
            """! _apkmirror_is_usable_html '<html><head><title>Proxy error</title></head><body>This proxy could not reach APKMirror and returned an error page.</body></html>'"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_solver_session_files_are_staged_and_replaced(self) -> None:
        result = self._utils_bash(
            """printf 'old-cookie' > "$TEMP_DIR/apkmirror-cookies.txt"
            printf 'old-agent' > "$TEMP_DIR/apkmirror-user-agent.txt"
            _apkmirror_write_session 'fresh-cookie=ok' 'Mozilla/5.0 fresh' || exit 1
            [[ "$(cat "$TEMP_DIR/apkmirror-cookies.txt")" == 'fresh-cookie=ok' ]]
            [[ "$(cat "$TEMP_DIR/apkmirror-user-agent.txt")" == 'Mozilla/5.0 fresh' ]]
            [[ -z "$(find "$TEMP_DIR" -maxdepth 1 -name '.apkmirror-*' -print -quit)" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_apkmirror_precedes_archive_in_source_order(self) -> None:
        utils = (ROOT / "utils.sh").read_text(encoding="utf-8")
        match = re.search(r"(?m)^DL_SRCS=\(([^)]*)\)", utils)
        self.assertIsNotNone(match, "utils.sh must declare the source priority")
        source_order = shlex.split(match.group(1))
        self.assertIn("apkmirror", source_order)
        self.assertIn("archive", source_order)
        self.assertLess(source_order.index("apkmirror"), source_order.index("archive"))

        content = (ROOT / "config.toml").read_text(encoding="utf-8")
        profiles = re.split(r"(?m)(?=^\[[^\]]+\]\s*$)", content)
        for profile in profiles:
            if "archive-dlurl" not in profile or "apkmirror-dlurl" not in profile:
                continue
            self.assertLess(profile.index("apkmirror-dlurl"), profile.index("archive-dlurl"))

    def test_profile_names_preserve_config_declaration_order(self) -> None:
        toml_config = self.root / "ordered.toml"
        toml_config.write_text(
            'setting = true\n[Zulu]\nenabled = true\n[Alpha]\nenabled = true\n["With Space"]\nenabled = true\n',
            encoding="utf-8",
        )
        toml_result = self._utils_bash(
            f'__TOML_SOURCE__="{toml_config}"; __TOML_FORMAT__=toml; '
            'names=$(toml_get_table_names) && printf "%s\\n" "$names"'
        )
        self.assertEqual(toml_result.returncode, 0, toml_result.stderr)
        self.assertEqual(toml_result.stdout.splitlines(), ["Zulu", "Alpha", "With Space"])

        json_config = self.root / "ordered.json"
        json_config.write_text(
            '{"setting":true,"Zulu":{"enabled":true},"Alpha":{"enabled":true},"With Space":{"enabled":true}}',
            encoding="utf-8",
        )
        json_result = self._utils_bash(
            f'__TOML_SOURCE__="{json_config}"; __TOML_FORMAT__=json; '
            'names=$(toml_get_table_names) && printf "%s\\n" "$names"'
        )
        self.assertEqual(json_result.returncode, 0, json_result.stderr)
        self.assertEqual(json_result.stdout.splitlines(), ["Zulu", "Alpha", "With Space"])

        filtered_result = self._utils_bash(
            f'__TOML_SOURCE__="{toml_config}"; __TOML_FORMAT__=toml; '
            'toml_filter_profiles "Alpha"'
        )
        self.assertEqual(filtered_result.returncode, 0, filtered_result.stderr)
        filtered = json.loads(filtered_result.stdout)
        self.assertEqual(list(filtered), ["setting", "Alpha"])

    def test_config_profiles_have_valid_flags_and_consistent_engines(self) -> None:
        config = tomllib.loads((ROOT / "config.toml").read_text(encoding="utf-8"))
        profiles = {
            name: value
            for name, value in config.items()
            if isinstance(value, dict)
        }
        self.assertTrue(profiles, "config.toml must define at least one build profile")

        expected_patch_sources = {
            "rvx-anddea": "anddea/revanced-patches",
            "morphe": "MorpheApp/morphe-patches",
            "rvx-a6-7": "kitadai31/revanced-patches-android6-7",
        }

        for name, profile in profiles.items():
            with self.subTest(profile=name):
                # Profiles are enabled by default when the key is omitted.
                if "enabled" in profile:
                    self.assertIsInstance(profile["enabled"], bool)

                self.assertIsInstance(profile.get("app-name"), str)
                self.assertTrue(profile["app-name"].strip())
                self.assertIsInstance(profile.get("rv-brand"), str)
                self.assertTrue(profile["rv-brand"].strip())

                if "build-mode" in profile:
                    self.assertIn(profile["build-mode"], {"apk", "module", "both"})

                if "remove-rv-integrations-checks" in profile:
                    self.assertIsInstance(profile["remove-rv-integrations-checks"], bool)

                if "reseam-args" in profile:
                    self.assertIsInstance(profile["reseam-args"], list)
                    self.assertTrue(all(isinstance(arg, str) for arg in profile["reseam-args"]))

                brand = profile["rv-brand"]
                expected_source = expected_patch_sources.get(brand)
                if expected_source is not None:
                    self.assertEqual(profile.get("patches-source"), expected_source)

    def test_reseam_uses_temporary_ecdsa_key_and_preserves_jhc_keypair(self) -> None:
        result = self._utils_bash(
            """openssl ecparam -name prime256v1 -genkey -noout -out original.pem
            openssl pkcs8 -topk8 -nocrypt -in original.pem -outform DER -out "$CWD/ks.jhc.pk8"
            openssl req -new -x509 -key original.pem -out "$CWD/ks.jhc.x509.pem" -days 30 -subj /CN=JHC
            cp "$CWD/ks.jhc.pk8" "$TEMP_DIR/original.pk8"
            cp "$CWD/ks.jhc.x509.pem" "$TEMP_DIR/original.pem"
            _reseam_create_temporary_signing_identity
            openssl pkey -inform DER -in "$RESEAM_SIGNING_KEY" -text -noout | grep -q 'prime256v1'
            openssl x509 -inform DER -in "$RESEAM_SIGNING_CERT" -noout >/dev/null
            cmp "$CWD/ks.jhc.pk8" "$TEMP_DIR/original.pk8"
            cmp "$CWD/ks.jhc.x509.pem" "$TEMP_DIR/original.pem"
            [[ "$RESEAM_SIGNING_KEY" != "$CWD/ks.jhc.pk8" ]]
            [[ "$RESEAM_SIGNING_CERT" != "$CWD/ks.jhc.x509.pem" ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_patch_release_json_resolves_both_tag_prefix_forms_and_dev(self) -> None:
        result = self._bash(
            """get_highest_ver() { sort -s -t- -k1,1Vr | head -1; }
            gh_req() {
                case "$1" in
                    */tags/v1.2.3) echo '{"tag_name":"v1.2.3","assets":[]}';;
                    */tags/1.2.3) echo '{"tag_name":"1.2.3","assets":[]}';;
                    */tags/v2.0.0) echo '{"tag_name":"v2.0.0","assets":[]}';;
                    */releases) echo '[{"tag_name":"v2.0.0"},{"tag_name":"v1.9.9"},{"tag_name":"v1.10.0"}]';;
                    *) return 1;;
                esac
            }
            for configured in 1.2.3 v1.2.3; do
                release=$(patch_release_json owner/repo "$configured") || exit 1
                [[ "$(jq -r '.tag_name' <<<"$release")" == v1.2.3 ]] || exit 2
            done
            release=$(patch_release_json owner/repo 2.0.0) || exit 3
            [[ "$(jq -r '.tag_name' <<<"$release")" == v2.0.0 ]] || exit 4
            release=$(patch_release_json owner/repo v2.0.0) || exit 5
            [[ "$(jq -r '.tag_name' <<<"$release")" == v2.0.0 ]] || exit 6
            release=$(patch_release_json owner/repo dev) || exit 7
            [[ "$(jq -r '.tag_name' <<<"$release")" == v2.0.0 ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_prebuilts_use_shared_resolver_for_cli_and_patch_versions(self) -> None:
        result = self._utils_bash(
            """gh_req() {
                case "$1" in
                    */MorpheApp/morphe-patches/releases/tags/v1.2.3)
                        echo '{"tag_name":"v1.2.3","assets":[{"name":"patches-1.2.3.mpp","browser_download_url":"https://download/patches"}]}';;
                    */MorpheApp/morphe-cli/releases/tags/v2.3.4)
                        echo '{"tag_name":"v2.3.4","assets":[{"name":"morphe-desktop-2.3.4-all.jar","browser_download_url":"https://download/cli"}]}';;
                    *) return 1;;
                esac
            }
            gh_dl() { printf downloaded > "$1"; }
            output=$(get_prebuilts MorpheApp/morphe-cli v2.3.4 MorpheApp/morphe-patches 1.2.3 mpp 2>/dev/null)
            [[ "$output" == *"patches-1.2.3.mpp"* && "$output" == *"morphe-desktop-2.3.4-all.jar"* ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_config_update_uses_shared_release_resolver(self) -> None:
        utils = (ROOT / "utils.sh").read_text(encoding="utf-8")
        config_update = utils.split("config_update() {", 1)[1].split("# Validate a downloaded", 1)[0]
        self.assertIn('patch_release_json "$reseam_source" "$PATCHES_VER"', config_update)
        self.assertIn('patch_release_json "$cli_src" "$cli_ver"', config_update)
        self.assertIn('patch_release_json "$PATCHES_SRC" "$PATCHES_VER"', config_update)
        self.assertNotIn("${PATCHES_VER#v}", config_update)
        self.assertNotIn("${cli_ver#v}", config_update)

    def test_patch_format_detects_reseam_assets(self) -> None:
        result = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches-1.reseam"},{"name":"patches-2.reseam"},{"name":"patches.json"}]}'; }
            detect_patch_format '["owner/reseam"]' latest"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "reseam")

    def test_patch_format_detects_revanced_and_morphe_formats(self) -> None:
        rvp = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches.rvp"}]}'; }
            detect_patch_format '["owner/revanced"]' latest"""
        )
        mpp = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches.mpp"}]}'; }
            detect_patch_format '["owner/morphe"]' latest"""
        )
        self.assertEqual(rvp.returncode, 0, rvp.stderr)
        self.assertEqual(rvp.stdout.strip(), "rvp")
        self.assertEqual(mpp.returncode, 0, mpp.stderr)
        self.assertEqual(mpp.stdout.strip(), "mpp")

    def test_patch_format_rejects_mixed_and_unknown_assets(self) -> None:
        mixed = self._bash(
            """gh_req() { case "$1" in *first*) echo '{"assets":[{"name":"patches.rvp"}]}';;
            *) echo '{"assets":[{"name":"patches.reseam"}]}';; esac; }
            detect_patch_format '["owner/first","owner/second"]' latest"""
        )
        unknown = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches.jar"}]}'; }
            detect_patch_format '["owner/unknown"]' latest"""
        )
        self.assertNotEqual(mixed.returncode, 0)
        self.assertNotEqual(unknown.returncode, 0)

    def test_patch_format_rejects_ambiguous_morphe_assets(self) -> None:
        result = self._bash(
            """gh_req() { echo '{"assets":[{"name":"patches-a.mpp"},{"name":"patches-b.mpp"}]}'; }
            detect_patch_format '["owner/morphe"]' latest"""
        )
        self.assertNotEqual(result.returncode, 0)

    def test_reseam_engine_line_matches_official_compatibility_rules(self) -> None:
        result = self._bash(
            """[[ "$(reseam_engine_line 1.4.1)" == 1 ]]
            [[ "$(reseam_engine_line v1.6.0)" == 1 ]]
            [[ "$(reseam_engine_line 1.7.0)" == 1 ]]
            [[ "$(reseam_engine_line 2.0.0)" == 2 ]]
            [[ "$(reseam_engine_line 0.4.1)" == 0.4 ]]
            [[ "$(reseam_engine_line 0.4.9)" == 0.4 ]]
            [[ "$(reseam_engine_line 0.5.0)" == 0.5 ]]
            ! reseam_engine_line 1.6
            ! reseam_engine_line invalid"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_reseam_latest_cli_is_matched_to_bundle_engine(self) -> None:
        bundle = self.root / "engine-matched.reseam"
        with zipfile.ZipFile(bundle, "w") as archive:
            archive.writestr(
                "manifest.toml",
                'version = "5.0.0-dev.2"\nengine = "1.4.1"\n',
            )
        public_key = "a" * 64
        result = self._bash(
            f"""OS=GNU/Linux
            gh_req() {{
                case "$1" in
                    */Reseam/reseam/releases/latest)
                        echo '{{"tag_name":"v1.5.0","assets":[{{"name":"reseam-linux-x64","browser_download_url":"https://download/cli-latest"}}]}}';;
                    */Reseam/reseam/releases/tags/v1.4.1)
                        echo '{{"tag_name":"v1.4.1","assets":[{{"name":"reseam-linux-x64","browser_download_url":"https://download/cli-engine"}}]}}';;
                    */anddea/revanced-patches/releases/latest)
                        echo '{{"tag_name":"v5.0.0-dev.2","assets":[{{"name":"rvx-patches.reseam","browser_download_url":"https://download/bundle"}},{{"name":"patches.json","browser_download_url":"https://download/index"}}]}}';;
                    *) return 1;;
                esac
            }}
            gh_dl() {{
                case "$2" in
                    *cli-*)
                        cat > "$1" <<'CLI'
#!/usr/bin/env bash
if [[ "$1" == bundle && "$2" == list ]]; then
  printf '%s\\n' '{{"patches":[]}}'
else
  exit 2
fi
CLI
                        chmod +x "$1";;
                    *bundle*) cp "{bundle}" "$1";;
                    *index*) printf '%s\\n' '{{"bundle":{{"public_key":"{public_key}"}},"releases":[{{"version":"5.0.0-dev.2","patches":[]}}]}}' > "$1";;
                    *) return 1;;
                esac
            }}
            result=$(get_reseam_prebuilts "Reseam/reseam" latest '["anddea/revanced-patches"]' latest "")
            read -r cli_file cli_tag metadata_file <<< "$result"
            [[ "$cli_tag" == v1.4.1 ]]
            [[ "$cli_file" == *reseam-1.4.1-linux-x64 ]]
            [[ -s "$metadata_file" ]]
            """
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_multiple_bundle_catalog_is_combined_and_deduplicated(self) -> None:
        cli = self.root / "fake-reseam"
        cli.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == bundle && \"$2\" == list ]]; then\n"
            "  case \"$3\" in first.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"darkColor\"}]}]}';;\n"
            "    second.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"darkColor\"}]},{\"id\":\"gms\",\"name\":\"GmsCore support\",\"options\":[{\"key\":\"packageNameYouTube\"}]},{\"id\":\"other.hideAds\",\"name\":\"Hide ads\"}]}';;\n"
            "  esac\nelse exit 2; fi\n",
            encoding="utf-8",
        )
        cli.chmod(0o755)
        metadata = self.root / "meta.json"
        metadata.write_text(json.dumps({"bundles": [
            {"path": "first.reseam", "trust_key": "aa"},
            {"path": "second.reseam", "trust_key": "bb"},
        ]}), encoding="utf-8")
        result = self._bash(f'catalog=$(reseam_catalog "{cli}" "{metadata}") && cat "$catalog"')
        self.assertEqual(result.returncode, 0, result.stderr)
        catalog = json.loads(result.stdout)
        self.assertEqual({p["name"] for p in catalog["patches"]}, {"Theme", "GmsCore support", "Hide ads"})
        self.assertEqual({p["id"] for p in catalog["patches"]}, {"theme", "gms", "other.hideAds"})
        self.assertEqual(len(catalog["patches"]), 3)

    def test_multiple_bundle_catalog_rejects_conflicting_duplicate(self) -> None:
        cli = self.root / "fake-reseam"
        cli.write_text(
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == bundle && \"$2\" == list ]]; then\n"
            "  case \"$3\" in first.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"darkColor\"}]}]}';;\n"
            "    second.reseam) echo '{\"patches\":[{\"id\":\"theme\",\"name\":\"Theme\",\"options\":[{\"key\":\"lightColor\"}]}]}';;\n"
            "  esac\nelse exit 2; fi\n",
            encoding="utf-8",
        )
        cli.chmod(0o755)
        metadata = self.root / "meta.json"
        metadata.write_text(json.dumps({"bundles": [
            {"path": "first.reseam", "trust_key": "aa"},
            {"path": "second.reseam", "trust_key": "bb"},
        ]}), encoding="utf-8")
        result = self._bash(f'catalog=$(reseam_catalog "{cli}" "{metadata}")')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("conflicting definitions", result.stderr)

    def test_selection_rejects_unknown_patch_or_option(self) -> None:
        catalog = self.root / "catalog.json"
        catalog.write_text(json.dumps({"patches": [
            {"name": "Theme", "id": "theme", "options": [{"key": "darkColor"}]}
        ]}), encoding="utf-8")
        bad_patch = self._bash(f'args=(); reseam_selection_args "{catalog}" "\'Unknown\'" "" false "" args')
        self.assertNotEqual(bad_patch.returncode, 0)
        options = self.root / "options.json"
        options.write_text(json.dumps({"patches": {
            "Theme": {"options": {"unknownOption": "x"}}
        }}), encoding="utf-8")
        bad_option = self._bash(f'args=(); reseam_selection_args "{catalog}" "" "" false "{options}" args')
        self.assertNotEqual(bad_option.returncode, 0)

    def test_universal_apk_is_split_using_actual_abis(self) -> None:
        result = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea all all app.youtube false'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        names = sorted(p.name for p in self.build.glob("*.apk"))
        self.assertEqual(names, [
            "fixture-arm64-v8a-rvx-anddea.apk",
            "fixture-armeabi-v7a-rvx-anddea.apk",
            "fixture-x86_64-rvx-anddea.apk",
        ])
        for name in names:
            abi = name.replace("fixture-", "").replace("-rvx-anddea.apk", "")
            with zipfile.ZipFile(self.build / name) as apk:
                native = [n for n in apk.namelist() if n.startswith("lib/") and n.endswith(".so")]
                self.assertEqual({n.split("/")[1] for n in native}, {abi})
        manifest = self.root / ".build-abi-manifests" / "fixture-rvx-anddea-all.abis"
        self.assertTrue(manifest.is_file())

    def test_explicit_armv7_maps_to_armeabi_v7a(self) -> None:
        result = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea arm-v7a arm-v7a app.youtube false'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.build / "fixture-armeabi-v7a-rvx-anddea.apk").is_file())
        self.assertEqual(len(list(self.build.glob("*.apk"))), 1)


    def test_both_builds_keep_both_requested_architectures(self) -> None:
        arm64 = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea both arm64-v8a app.youtube false'
        )
        self.assertEqual(arm64.returncode, 0, arm64.stderr)
        armv7 = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea both arm-v7a app.youtube false'
        )
        self.assertEqual(armv7.returncode, 0, armv7.stderr)
        self.assertEqual(
            sorted(p.name for p in self.build.glob("*.apk")),
            ["fixture-arm64-v8a-rvx-anddea.apk", "fixture-armeabi-v7a-rvx-anddea.apk"],
        )

    def test_failed_split_does_not_publish_partial_apks(self) -> None:
        self._tool(
            "zipalign",
            "#!/usr/bin/env bash\nset -euo pipefail\n"
            "if [[ \"$1\" == -c ]]; then [[ -f \"${@: -1}\" ]]; exit; fi\n"
            "if [[ \"$5\" == *x86_64* ]]; then exit 9; fi\n"
            "cp \"$5\" \"$6\"\n",
        )
        result = self._bash(
            f'publish_patched_apk "{self.universal}" fixture rvx-anddea all all app.youtube false'
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(self.build.glob("*.apk")), [])
if __name__ == "__main__":
    unittest.main()
