#!/usr/bin/env python3
"""Offline regression tests for the APKMirror CloudScraper session handoff."""
from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from requests.cookies import RequestsCookieJar, create_cookie

import apkmirror_http_fallback as helper


class FakeSession:
    def __init__(self):
        self.cookies = RequestsCookieJar()
        self.headers = {
            "User-Agent": "Mozilla/5.0 test Chrome/131",
            "Accept-Language": "en-US,en;q=0.9",
            "Accept": "text/html",
        }
        self.cipherSuite = "ECDHE-RSA-AES128-GCM-SHA256"
        self.ecdhCurve = "prime256v1"


class CloudScraperSessionTests(unittest.TestCase):
    def test_safe_url_label_does_not_expose_query_tokens(self):
        label = helper._safe_url_label(
            "https://www.apkmirror.com/apk/example/?token=secret#fragment"
        )
        self.assertEqual(label, "https://www.apkmirror.com/apk/example/")
        self.assertNotIn("secret", label)

    def test_logged_get_reports_http_status_and_elapsed_time(self):
        class FakeResponse:
            status_code = 403
            content = b"blocked"

        class FakeRequestSession:
            def get(self, url, timeout, **kwargs):
                self.assertEqual(timeout, (15, 90))
                return FakeResponse()

        messages = []
        original_log = helper.log
        try:
            helper.log = messages.append
            response = helper._logged_get(
                FakeRequestSession(),
                "https://www.apkmirror.com/download/?token=secret",
                stage="CloudScraper HTML",
                timeout=(15, 90),
            )
        finally:
            helper.log = original_log

        self.assertEqual(response.status_code, 403)
        self.assertTrue(any("request started" in item for item in messages))
        self.assertTrue(any("HTTP 403" in item for item in messages))
        self.assertTrue(any("HTTP 403 received" in item for item in messages))
        self.assertTrue(all("secret" not in item for item in messages))

    def test_json_session_round_trip_preserves_scoped_cookies_and_fingerprint(self):
        source = FakeSession()
        source.cookies.set_cookie(create_cookie(
            name="cf_clearance",
            value="clearance-token",
            domain=".apkmirror.com",
            path="/",
            secure=True,
            expires=2_000_000_000,
            rest={"HttpOnly": None, "SameSite": "Lax"},
        ))
        source.cookies.set_cookie(create_cookie(
            name="unrelated",
            value="must-not-leak",
            domain=".example.com",
            path="/",
        ))

        with tempfile.TemporaryDirectory() as directory:
            session_path = Path(directory) / "session.json"
            helper._save_cloudscraper_session(source, str(session_path))
            state = json.loads(session_path.read_text(encoding="utf-8"))

            self.assertEqual(state["format_version"], 1)
            self.assertEqual(len(state["cookies"]), 1)
            self.assertEqual(state["cipher_suite"], source.cipherSuite)
            self.assertEqual(state["ecdh_curve"], source.ecdhCurve)

            restored = FakeSession()
            count = helper._restore_cloudscraper_session(restored, str(session_path))

        self.assertEqual(count, 1)
        self.assertEqual(restored.cookies.get("cf_clearance"), "clearance-token")
        self.assertIsNone(restored.cookies.get("unrelated"))
        self.assertEqual(restored.headers["User-Agent"], source.headers["User-Agent"])
        self.assertEqual(restored.headers["Accept-Language"], source.headers["Accept-Language"])
        self.assertEqual(restored.headers["Accept"], source.headers["Accept"])

    def test_restore_rejects_unsupported_session_format(self):
        with tempfile.TemporaryDirectory() as directory:
            session_path = Path(directory) / "session.json"
            session_path.write_text('{"format_version":99,"cookies":[]}', encoding="utf-8")
            with self.assertRaisesRegex(RuntimeError, "unsupported or malformed"):
                helper._restore_cloudscraper_session(FakeSession(), str(session_path))


if __name__ == "__main__":
    unittest.main()
