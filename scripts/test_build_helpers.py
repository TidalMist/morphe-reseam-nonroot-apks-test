#!/usr/bin/env python3
from __future__ import annotations

import json
import os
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
                            printf '%s\\n' '<a href="com.google.android.youtube-21.13.164-all.apk">old</a>'
                        else
                            return 1
                        fi;;
                    https://archive-two/*)
                        if [ "$2" = - ]; then
                            printf '%s\\n' '<a href="com.google.android.youtube-21.39.525-arm64-v8a.apk">target</a>'
                        else
                            printf downloaded > "$2"
                        fi;;
                    *) return 1;;
                esac
            }
            merge_splits() { return 1; }
            urls=        config = tomllib.loads((ROOT / "config.toml").read_text(encoding="utf-8"))
        profiles = {name: value for name, value in config.items() if isinstance(value, dict)}
        expected_disabled = {
            "MaterialYou-rv",
            "Darker-MaterialYou-rv",
            "Black-rv",
            "Dark-rv",
            "Grey-rv",
            "BlackA6-7",
            "DarkA6-7",
        }
        disabled = {name for name, profile in profiles.items() if profile.get("enabled", True) is False}
        self.assertEqual(disabled, expected_disabled)
        self.assertEqual(len(profiles), 17)
        self.assertFalse(any("riplib" in profile for profile in profiles.values()))
        for name, profile in profiles.items():
            if "remove-rv-integrations-checks" in profile:
                self.assertIsInstance(profile["remove-rv-integrations-checks"], bool, name)
            if name.endswith("-rvx-anddea"):
                self.assertEqual(profile.get("patches-source"), "anddea/revanced-patches")
                self.assertEqual(profile.get("rv-brand"), "rvx-anddea")
                self.assertTrue(all(isinstance(arg, str) for arg in profile.get("reseam-args", [])))
            if name.endswith("-morphe"):
                self.assertEqual(profile.get("patches-source"), "MorpheApp/morphe-patches")
                self.assertEqual(profile.get("rv-brand"), "morphe")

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
https://archive-one/apks/com.google.android.youtube\\nhttps://archive-two/apks/com.google.android.youtube'
            get_archive_resp "$urls"
            [[ "$(get_archive_pkg_name)" == com.google.android.youtube ]]
            versions=$(get_archive_vers)
            grep -q '^21.13.164        config = tomllib.loads((ROOT / "config.toml").read_text(encoding="utf-8"))
        profiles = {name: value for name, value in config.items() if isinstance(value, dict)}
        expected_disabled = {
            "MaterialYou-rv",
            "Darker-MaterialYou-rv",
            "Black-rv",
            "Dark-rv",
            "Grey-rv",
            "BlackA6-7",
            "DarkA6-7",
        }
        disabled = {name for name, profile in profiles.items() if profile.get("enabled", True) is False}
        self.assertEqual(disabled, expected_disabled)
        self.assertEqual(len(profiles), 17)
        self.assertFalse(any("riplib" in profile for profile in profiles.values()))
        for name, profile in profiles.items():
            if "remove-rv-integrations-checks" in profile:
                self.assertIsInstance(profile["remove-rv-integrations-checks"], bool, name)
            if name.endswith("-rvx-anddea"):
                self.assertEqual(profile.get("patches-source"), "anddea/revanced-patches")
                self.assertEqual(profile.get("rv-brand"), "rvx-anddea")
                self.assertTrue(all(isinstance(arg, str) for arg in profile.get("reseam-args", [])))
            if name.endswith("-morphe"):
                self.assertEqual(profile.get("patches-source"), "MorpheApp/morphe-patches")
                self.assertEqual(profile.get("rv-brand"), "morphe")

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
 <<<"$versions"
            grep -q '^21.39.525        config = tomllib.loads((ROOT / "config.toml").read_text(encoding="utf-8"))
        profiles = {name: value for name, value in config.items() if isinstance(value, dict)}
        expected_disabled = {
            "MaterialYou-rv",
            "Darker-MaterialYou-rv",
            "Black-rv",
            "Dark-rv",
            "Grey-rv",
            "BlackA6-7",
            "DarkA6-7",
        }
        disabled = {name for name, profile in profiles.items() if profile.get("enabled", True) is False}
        self.assertEqual(disabled, expected_disabled)
        self.assertEqual(len(profiles), 17)
        self.assertFalse(any("riplib" in profile for profile in profiles.values()))
        for name, profile in profiles.items():
            if "remove-rv-integrations-checks" in profile:
                self.assertIsInstance(profile["remove-rv-integrations-checks"], bool, name)
            if name.endswith("-rvx-anddea"):
                self.assertEqual(profile.get("patches-source"), "anddea/revanced-patches")
                self.assertEqual(profile.get("rv-brand"), "rvx-anddea")
                self.assertTrue(all(isinstance(arg, str) for arg in profile.get("reseam-args", [])))
            if name.endswith("-morphe"):
                self.assertEqual(profile.get("patches-source"), "MorpheApp/morphe-patches")
                self.assertEqual(profile.get("rv-brand"), "morphe")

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
 <<<"$versions"
            version_f=21.39.525
            dl_archive "$urls" 21.39.525 "$TEMP_DIR/stock.apk" arm64-v8a
            [[ "$(cat "$TEMP_DIR/stock.apk")" == downloaded ]]"""
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_config_keeps_engines_and_disabled_profiles_consistent(self) -> None:
        config = tomllib.loads((ROOT / "config.toml").read_text(encoding="utf-8"))
        profiles = {name: value for name, value in config.items() if isinstance(value, dict)}
        expected_disabled = {
            "MaterialYou-rv",
            "Darker-MaterialYou-rv",
            "Black-rv",
            "Dark-rv",
            "Grey-rv",
            "BlackA6-7",
            "DarkA6-7",
        }
        disabled = {name for name, profile in profiles.items() if profile.get("enabled", True) is False}
        self.assertEqual(disabled, expected_disabled)
        self.assertEqual(len(profiles), 17)
        self.assertFalse(any("riplib" in profile for profile in profiles.values()))
        for name, profile in profiles.items():
            if "remove-rv-integrations-checks" in profile:
                self.assertIsInstance(profile["remove-rv-integrations-checks"], bool, name)
            if name.endswith("-rvx-anddea"):
                self.assertEqual(profile.get("patches-source"), "anddea/revanced-patches")
                self.assertEqual(profile.get("rv-brand"), "rvx-anddea")
                self.assertTrue(all(isinstance(arg, str) for arg in profile.get("reseam-args", [])))
            if name.endswith("-morphe"):
                self.assertEqual(profile.get("patches-source"), "MorpheApp/morphe-patches")
                self.assertEqual(profile.get("rv-brand"), "morphe")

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
