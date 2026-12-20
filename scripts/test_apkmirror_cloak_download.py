#!/usr/bin/env python3
from __future__ import annotations

import importlib.util
import sys
import types
import unittest
from pathlib import Path
from unittest.mock import patch


def load_cloak_module():
    fake_cloakbrowser = types.ModuleType("cloakbrowser")
    fake_cloakbrowser.launch = lambda **kwargs: None

    fake_playwright = types.ModuleType("playwright")
    fake_sync_api = types.ModuleType("playwright.sync_api")

    class FakePlaywrightTimeoutError(Exception):
        pass

    fake_sync_api.TimeoutError = FakePlaywrightTimeoutError
    fake_playwright.sync_api = fake_sync_api

    module_path = Path(__file__).with_name("apkmirror_cloak_download.py")
    spec = importlib.util.spec_from_file_location("apkmirror_cloak_download_under_test", module_path)
    module = importlib.util.module_from_spec(spec)
    with patch.dict(sys.modules, {
        "cloakbrowser": fake_cloakbrowser,
        "playwright": fake_playwright,
        "playwright.sync_api": fake_sync_api,
    }):
        spec.loader.exec_module(module)
    return module


cloak = load_cloak_module()


class APKMirrorCloakDownloadTests(unittest.TestCase):
    def test_html_url_requires_https_apkmirror_host(self):
        self.assertTrue(cloak._is_apkmirror_url("https://www.apkmirror.com/apk/example"))
        self.assertTrue(cloak._is_apkmirror_url("https://apkmirror.com/apk/example"))
        self.assertFalse(cloak._is_apkmirror_url("http://www.apkmirror.com/apk/example"))
        self.assertFalse(cloak._is_apkmirror_url("https://apkmirror.com.attacker.invalid/file"))
        self.assertFalse(cloak._is_apkmirror_url("https://example.com/apk/example"))
        self.assertFalse(cloak._is_apkmirror_url("https://user@www.apkmirror.com/apk/example"))
        self.assertFalse(cloak._is_apkmirror_url("https://www.apkmirror.com:8443/apk/example"))
        self.assertTrue(cloak._is_apkmirror_url("https://download.apkmirror.com/apk/example"))

    def test_download_url_allows_apkmirror_and_signed_r2_hosts_only(self):
        self.assertTrue(cloak._is_allowed_download_url("https://www.apkmirror.com/download.php?id=123"))
        self.assertTrue(cloak._is_allowed_download_url(
            "https://eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com/file.apk?sig=abc"
        ))
        self.assertFalse(cloak._is_allowed_download_url("http://www.apkmirror.com/file.apk"))
        self.assertFalse(cloak._is_allowed_download_url("https://r2.cloudflarestorage.com/file.apk"))
        self.assertFalse(cloak._is_allowed_download_url("https://attacker.invalid/file.apk"))
        self.assertFalse(cloak._is_allowed_download_url("https://evil.r2.cloudflarestorage.com/file.apk"))
        self.assertFalse(cloak._is_allowed_download_url("https://user@eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com/file.apk"))
        self.assertFalse(cloak._is_allowed_download_url("https://eb5e7388c3df147b74dd2379b7cf8323.r2.cloudflarestorage.com:8443/file.apk"))
        self.assertTrue(cloak._is_allowed_download_url("https://download.apkmirror.com/file.apk"))

    def test_page_validation_rejects_navigation_off_apkmirror(self):
        class FakeLocator:
            def inner_text(self, timeout):
                return "APKMirror application page"
        class FakePage:
            url = "https://attacker.invalid/fake"
            def title(self):
                return "APKMirror"
            def locator(self, selector):
                return FakeLocator()
        with self.assertRaisesRegex(RuntimeError, "navigated away from APKMirror"):
            cloak.validate_page("<html>APKMirror</html>", FakePage())

    def test_page_validation_accepts_apkmirror_page_without_challenge(self):
        class FakeLocator:
            def inner_text(self, timeout):
                return "APKMirror application download page"
        class FakePage:
            url = "https://www.apkmirror.com/apk/example"
            def title(self):
                return "APKMirror"
            def locator(self, selector):
                return FakeLocator()
        cloak.validate_page("<html><title>APKMirror</title></html>", FakePage())


if __name__ == "__main__":
    unittest.main()
