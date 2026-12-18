#!/usr/bin/env python3
from __future__ import annotations

import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from apkmirror_http_fallback import (  # noqa: E402
    CURL_CFFI_FINGERPRINTS,
    is_usable_html,
    log,
    rewrite_translated_links,
    translate_url,
    untranslate_url,
)


class APKMirrorTranslateRelayTests(unittest.TestCase):
    def test_curl_cffi_user_agents_match_tls_fingerprints(self) -> None:
        agents = dict(CURL_CFFI_FINGERPRINTS)
        self.assertEqual(list(agents), ["chrome152", "chrome151", "chrome136", "chrome131"])
        self.assertIn("Chrome/152.", agents["chrome152"])
        self.assertIn("Chrome/151.", agents["chrome151"])
        self.assertIn("Chrome/136.", agents["chrome136"])
        self.assertIn("Chrome/131.", agents["chrome131"])
        self.assertNotEqual(agents["chrome152"], agents["chrome151"])

    def test_apkmirror_url_is_translated_without_losing_existing_query(self) -> None:
        result = translate_url("https://www.apkmirror.com/download.php?id=123&key=abc")
        self.assertTrue(result.startswith("https://www-apkmirror-com.translate.goog/download.php?"))
        self.assertIn("id=123", result)
        self.assertIn("key=abc", result)
        self.assertIn("_x_tr_tl=en", result)

    def test_non_apkmirror_hosts_are_rejected(self) -> None:
        with self.assertRaises(ValueError):
            translate_url("https://example.com/file")

    def test_translated_apkmirror_url_is_restored_and_translate_parameters_removed(self) -> None:
        result = untranslate_url(
            "https://www-apkmirror-com.translate.goog/download.php?id=123&_x_tr_sl=auto"
        )
        self.assertEqual(result, "https://www.apkmirror.com/download.php?id=123")

    def test_signed_r2_cdn_host_is_restored(self) -> None:
        result = untranslate_url(
            "https://eb5e7388c3df147b74dd2379b7cf8323-r2-cloudflarestorage-com.translate.goog/file.apk?X-Amz-Signature=abc&_x_tr_hl=en"
        )
        self.assertEqual(
            result,
            "https://eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com/file.apk?X-Amz-Signature=abc",
        )

    def test_unknown_translated_hosts_are_not_rewritten(self) -> None:
        self.assertIsNone(untranslate_url("https://unknown-host.translate.goog/file"))

    def test_html_links_are_rewritten_back_to_original_hosts(self) -> None:
        source = (
            '<a href="https://www-apkmirror-com.translate.goog/apk/test?_x_tr_sl=auto">APKMirror</a>'
            '<a href="https://eb5e7388c3df147b74dd2379b7cf8323-r2-cloudflarestorage-com.translate.goog/file.apk?X-Amz-Signature=abc">file</a>'
        )
        result = rewrite_translated_links(source)
        self.assertIn("https://www.apkmirror.com/apk/test", result)
        self.assertIn("https://eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com/file.apk", result)
        self.assertNotIn("_x_tr_sl", result)

    def test_challenge_page_is_not_accepted_as_usable_html(self) -> None:
        self.assertFalse(is_usable_html("<html><title>Just a moment</title>APKMirror</html>"))
        self.assertFalse(is_usable_html("<html>Sorry, you have been blocked by APKMirror</html>"))

    def test_normal_apkmirror_html_is_accepted(self) -> None:
        self.assertTrue(
            is_usable_html("<html><title>APKMirror application download page</title><body>Download APK for Android. This is a sufficiently complete normal page.</body></html>")
        )

    def test_diagnostics_do_not_pollute_captured_html_stdout(self) -> None:
        stdout = StringIO()
        stderr = StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            log("APKMirror HTTP fallback: curl_cffi")
        self.assertEqual(stdout.getvalue(), "")
        self.assertIn("APKMirror HTTP fallback: curl_cffi", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
