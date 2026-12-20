#!/usr/bin/env python3
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from apkmirror_variants import MINAPI_UNRANKED, arch_score, is_stock_variant, min_api_rank, resolve_apkmirror_url  # noqa: E402


class APKMirrorVariantRankingTests(unittest.TestCase):
    def test_minimum_android_version_is_ranked_numerically(self) -> None:
        self.assertLess(min_api_rank("Android 8.0+"), min_api_rank("Android 12.0+"))
        self.assertEqual(min_api_rank("Android 4.0.3+"), 400)
        self.assertEqual(min_api_rank("unknown"), MINAPI_UNRANKED)

    def test_all_arch_build_requires_universal_or_multi_abi_variant(self) -> None:
        self.assertEqual(arch_score("universal", "all"), 3)
        self.assertEqual(arch_score("arm64-v8a + armeabi-v7a", "all"), 2)
        self.assertEqual(arch_score("arm64-v8a", "all"), -1)

    def test_specific_arch_prefers_exact_over_multi_abi_and_universal(self) -> None:
        self.assertGreater(arch_score("arm64-v8a", "arm64-v8a"), arch_score("arm64-v8a + armeabi-v7a", "arm64-v8a"))
        self.assertGreater(arch_score("arm64-v8a + armeabi-v7a", "arm64-v8a"), arch_score("universal", "arm64-v8a"))

    def test_variant_links_must_resolve_to_https_apkmirror_hosts(self) -> None:
        self.assertEqual(
            resolve_apkmirror_url("/apk/google-inc/youtube/"),
            "https://www.apkmirror.com/apk/google-inc/youtube/",
        )
        self.assertEqual(
            resolve_apkmirror_url("https://apkmirror.com/apk/google-inc/youtube/"),
            "https://apkmirror.com/apk/google-inc/youtube/",
        )
        for href in (
            "http://www.apkmirror.com/apk/test/",
            "//attacker.invalid/file",
            "https://www.apkmirror.com.attacker.invalid/file",
            "https://user@www.apkmirror.com/file",
            "https://www.apkmirror.com:8443/file",
            "https://www.apkmirror.com/",
        ):
            with self.subTest(href=href):
                self.assertIsNone(resolve_apkmirror_url(href))

    def test_non_stock_variants_are_excluded(self) -> None:
        for marker in ("extended", "secondary", "beta", "alpha", "lite"):
            with self.subTest(marker=marker):
                self.assertFalse(
                    is_stock_variant("YouTube 21.45.90", f"/apk/youtube-{marker}-21-45-90-release/")
                )
        self.assertTrue(is_stock_variant("YouTube 21.45.90", "/apk/youtube-21-45-90-release/"))
        self.assertTrue(is_stock_variant("Satellite view", "/apk/youtube-21-45-90-release/"))


if __name__ == "__main__":
    unittest.main()
