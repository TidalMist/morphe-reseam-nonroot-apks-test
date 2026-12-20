#!/usr/bin/env python3
from __future__ import annotations

import sys
import tempfile
from email.message import Message
from io import BytesIO
import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch
from types import SimpleNamespace
from urllib.error import HTTPError
import types

sys.path.insert(0, str(Path(__file__).resolve().parent))
from apkmirror_http_fallback import (  # noqa: E402
    CURL_CFFI_FINGERPRINTS,
    fetch_html_cloudscraper,
    fetch_html_curl_cffi,
    fetch_with_cloudscraper,
    fetch_with_curl_cffi,
    is_usable_html,
    is_signed_r2_url,
    log,
    rewrite_translated_links,
    resolve_download,
    translate_url,
    untranslate_url,
    write_session,
)


class APKMirrorTranslateRelayTests(unittest.TestCase):
    def test_forced_curl_cffi_transport_writes_its_page_and_session(self) -> None:
        source = "<html><title>APKMirror</title><body>" + ("curl_cffi page " * 8) + "</body></html>"
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "page.html"
            cookies = Path(temp) / "cookies.txt"
            agent = Path(temp) / "agent.txt"
            with patch("apkmirror_http_fallback.fetch_with_curl_cffi", return_value=(source, [], "UA curl")) as fetcher:
                fetch_html_curl_cffi("https://www.apkmirror.com/test", str(output), str(cookies), str(agent))
            fetcher.assert_called_once_with("https://www.apkmirror.com/test")
            self.assertEqual(output.read_text(encoding="utf-8"), source)
            self.assertEqual(cookies.read_text(encoding="utf-8"), "")
            self.assertEqual(agent.read_text(encoding="utf-8"), "UA curl")

    def test_forced_cloudscraper_transport_writes_its_page_and_session(self) -> None:
        source = "<html><title>APKMirror</title><body>" + ("cloudscraper page " * 8) + "</body></html>"
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "page.html"
            cookies = Path(temp) / "cookies.txt"
            agent = Path(temp) / "agent.txt"
            with patch("apkmirror_http_fallback.fetch_with_cloudscraper", return_value=(source, [], "UA scraper")) as fetcher:
                fetch_html_cloudscraper("https://www.apkmirror.com/test", str(output), str(cookies), str(agent))
            fetcher.assert_called_once_with("https://www.apkmirror.com/test")
            self.assertEqual(output.read_text(encoding="utf-8"), source)
            self.assertEqual(cookies.read_text(encoding="utf-8"), "")
            self.assertEqual(agent.read_text(encoding="utf-8"), "UA scraper")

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

    def test_resolve_download_closes_redirect_response(self) -> None:
        location = (
            "https://eb5e7388c3df147b74dd2379b7cf8323-r2-cloudflarestorage-com.translate.goog/"
            "file.apkm?X-Amz-Signature=abc"
        )

        class TrackingHTTPError(HTTPError):
            def __init__(self):
                headers = Message()
                headers["Location"] = location
                super().__init__("https://www-apkmirror-com.translate.goog/download", 302, "Found", headers, BytesIO(b""))
                self.closed = False

            def close(self):
                self.closed = True
                super().close()

        redirect = TrackingHTTPError()

        class FakeOpener:
            def open(self, request, timeout):
                raise redirect

        with patch("apkmirror_http_fallback.build_opener", return_value=FakeOpener()):
            output = StringIO()
            with redirect_stdout(output):
                resolve_download("https://www.apkmirror.com/download.php?id=123")

        self.assertTrue(redirect.closed)
        self.assertIn("https://eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com/file.apkm", output.getvalue())

    def test_signed_r2_urls_require_a_real_account_host_and_safe_authority(self) -> None:
        valid = "https://eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com/file.apk?X-Amz-Signature=abc"
        self.assertTrue(is_signed_r2_url(valid))
        for url in (
            "https://evil.r2.cloudflarestorage.com/file.apk",
            "https://attacker.invalid.r2.cloudflarestorage.com/file.apk",
            "https://user@eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com/file.apk",
            "https://eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com:8443/file.apk",
            "http://eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com/file.apk",
        ):
            with self.subTest(url=url):
                self.assertFalse(is_signed_r2_url(url))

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

    def test_canonical_apkmirror_link_is_accepted_regardless_of_attribute_order(self) -> None:
        body = "APKMirror canonical page content. " * 5
        self.assertTrue(is_usable_html(
            '<html><head><link href="https://www.apkmirror.com/apk/test/" rel="canonical"></head><body>' + body + '</body></html>'
        ))
        self.assertTrue(is_usable_html(
            '<html><head><link rel="canonical" href="https://apkmirror.com/apk/test/"></head><body>' + body + '</body></html>'
        ))
        self.assertTrue(is_usable_html(
            '<html><head><meta content="APKMirror" property="og:site_name"></head><body>' + body + '</body></html>'
        ))
        self.assertFalse(is_usable_html(
            '<html><head><link rel="canonical" href="https://attacker.invalid/"></head><body>' + body + '</body></html>'
        ))

    def test_translate_rejects_non_https_credentials_and_custom_ports(self) -> None:
        for url in (
            "http://www.apkmirror.com/apk/test/",
            "https://user@www.apkmirror.com/apk/test/",
            "https://www.apkmirror.com:8443/apk/test/",
        ):
            with self.subTest(url=url), self.assertRaises(ValueError):
                translate_url(url)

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

    def test_html_validator_rejects_unrelated_page_that_mentions_apkmirror(self) -> None:
        source = (
            "<html><head><title>Proxy error</title></head><body>"
            "This proxy could not reach APKMirror and returned an error page."
            "</body></html>"
        )
        self.assertFalse(is_usable_html(source))

    def test_session_writer_filters_cookie_domains_and_stages_both_files(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            cookie_path = Path(temp) / "nested" / "cookies.txt"
            agent_path = Path(temp) / "nested" / "agent.txt"
            cookies = [
                SimpleNamespace(domain=".apkmirror.com", name="cf_clearance", value="ok"),
                SimpleNamespace(domain="www.apkmirror.com", name="session", value="valid"),
                SimpleNamespace(domain=".attacker.invalid", name="bad", value="drop"),
            ]
            write_session(cookies, "Mozilla/5.0 test", str(cookie_path), str(agent_path))
            self.assertEqual(cookie_path.read_text(encoding="utf-8"), "cf_clearance=ok; session=valid")
            self.assertEqual(agent_path.read_text(encoding="utf-8"), "Mozilla/5.0 test")
            self.assertFalse(list(Path(temp).rglob(".cookies.txt.*")))
            self.assertFalse(list(Path(temp).rglob(".agent.txt.*")))

    def test_cloudscraper_closes_session_after_success(self) -> None:
        class FakeSession:
            def __init__(self):
                self.headers = {}
                self.cookies = []
                self.closed = False
            def get(self, url, timeout):
                return SimpleNamespace(status_code=200, text=(
                    "<html><title>APKMirror</title><body>" + ("page " * 30) + "</body></html>"
                ))
            def close(self):
                self.closed = True
        session = FakeSession()
        fake_module = SimpleNamespace(create_scraper=lambda **kwargs: session)
        with patch.dict(sys.modules, {"cloudscraper": fake_module}):
            source, cookies, user_agent = fetch_with_cloudscraper("https://www.apkmirror.com/test")
        self.assertTrue(is_usable_html(source))
        self.assertEqual(cookies, [])
        self.assertTrue(user_agent)
        self.assertTrue(session.closed)

    def test_curl_cffi_closes_session_after_success(self) -> None:
        class FakeSession:
            def __init__(self, impersonate):
                self.cookies = []
                self.closed = False
            def get(self, url, headers, timeout):
                return SimpleNamespace(status_code=200, text=(
                    "<html><title>APKMirror</title><body>" + ("page " * 30) + "</body></html>"
                ))
            def close(self):
                self.closed = True
        sessions = []
        def create_session(impersonate):
            session = FakeSession(impersonate)
            sessions.append(session)
            return session
        fake_package = types.ModuleType("curl_cffi")
        fake_package.requests = SimpleNamespace(Session=create_session)
        with patch.dict(sys.modules, {"curl_cffi": fake_package}):
            source, cookies, user_agent = fetch_with_curl_cffi("https://www.apkmirror.com/test")
        self.assertTrue(is_usable_html(source))
        self.assertEqual(cookies, [])
        self.assertIn("Chrome/", user_agent)
        self.assertTrue(sessions[0].closed)


if __name__ == "__main__":
    unittest.main()
