#!/usr/bin/env python3
"""APKMirror browser fallback using CloakBrowser and Playwright.

CloakBrowser handles HTML retrieval and final browser downloads. HTTP transport,
APK structure validation, SHA-256 recording, package checks and signature
verification remain in utils.sh.
"""
from __future__ import annotations

import re
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

from cloakbrowser import launch
from playwright.sync_api import TimeoutError as PlaywrightTimeoutError

BROWSER_ARGS = ["--no-sandbox", "--disable-dev-shm-usage"]
NAVIGATION_TIMEOUT_MS = 90_000
NETWORK_IDLE_TIMEOUT_MS = 15_000
CHALLENGE_WAIT_TIMEOUT_MS = 60_000
CHALLENGE_POLL_INTERVAL_MS = 5_000
CHALLENGE_MARKERS = (
    "attention required",
    "cf-chl",
    "cf-turnstile",
    "checking if the site connection is secure",
    "checking your browser",
    "just a moment",
    "turnstile",
)
BLOCK_MARKERS = (
    "you are unable to access",
    "sorry, you have been blocked",
    "website owner to let them know",
)


def wait_after_navigation(page) -> None:
    try:
        page.wait_for_load_state("networkidle", timeout=NETWORK_IDLE_TIMEOUT_MS)
    except PlaywrightTimeoutError:
        print(
            "CloakBrowser: network-idle wait timed out; inspecting loaded page.",
            file=sys.stderr,
        )


def challenge_state(page) -> tuple[str, list[str]]:
    title = page.title()
    body = page.locator("body").inner_text(timeout=5_000)
    visible = f"{title} {body}".lower()
    matched = [marker for marker in CHALLENGE_MARKERS if marker in visible]
    return title, matched


def wait_for_challenge_clear(page) -> None:
    deadline_ms = CHALLENGE_WAIT_TIMEOUT_MS
    elapsed_ms = 0
    while elapsed_ms < deadline_ms:
        title, matched = challenge_state(page)
        if not matched:
            return
        print(
            f"CloakBrowser: Cloudflare challenge still active "
            f"({elapsed_ms // 1000}s elapsed, title={title!r}); waiting."
        )
        page.wait_for_timeout(CHALLENGE_POLL_INTERVAL_MS)
        elapsed_ms += CHALLENGE_POLL_INTERVAL_MS
    title, matched = challenge_state(page)
    raise RuntimeError(
        f"Cloudflare challenge did not clear within "
        f"{CHALLENGE_WAIT_TIMEOUT_MS // 1000}s; "
        f"title={title!r}, matched_markers={matched}"
    )


def _safe_https_authority(url: str):
    try:
        parsed = urlsplit(url)
        port = parsed.port
    except ValueError:
        return None
    if (
        parsed.scheme != "https"
        or parsed.username is not None
        or parsed.password is not None
        or port not in (None, 443)
    ):
        return None
    return parsed


def _is_apkmirror_url(url: str) -> bool:
    parsed = _safe_https_authority(url)
    host = (parsed.hostname or "").lower() if parsed is not None else ""
    return parsed is not None and (host == "apkmirror.com" or host.endswith(".apkmirror.com"))


def _is_allowed_download_url(url: str) -> bool:
    parsed = _safe_https_authority(url)
    if parsed is None:
        return False
    host = (parsed.hostname or "").lower()
    return (host == "apkmirror.com" or host.endswith(".apkmirror.com")) or bool(
        re.fullmatch(r"[a-f0-9]{32}\.r2\.cloudflarestorage\.com", host)
    )


def validate_page(source: str, page) -> None:
    if not _is_apkmirror_url(page.url):
        raise RuntimeError(f"CloakBrowser navigated away from APKMirror: {page.url!r}")
    title = page.title()
    body = page.locator("body").inner_text(timeout=5_000)
    combined = f"{source} {title} {body}".lower()
    if "apkmirror" not in combined:
        raise RuntimeError(f"CloakBrowser page does not identify APKMirror; title={title!r}")
    if any(marker in combined for marker in BLOCK_MARKERS):
        raise RuntimeError(
            f"APKMirror explicitly blocked this CloakBrowser session; "
            f"title={title!r}, body={body[:500]!r}"
        )
    matched = [marker for marker in CHALLENGE_MARKERS if marker in combined]
    if matched:
        raise RuntimeError(
            f"CloakBrowser still received a Cloudflare challenge; "
            f"title={title!r}, matched_markers={matched}, html_size={len(source)}"
        )


def write_session(page, cookie_path: str, agent_path: str) -> None:
    staged = []
    try:
        if cookie_path:
            cookies = page.context.cookies()
            pairs = []
            for cookie in cookies:
                domain = (cookie.get("domain") or "").lstrip(".").lower()
                if domain == "apkmirror.com" or domain.endswith(".apkmirror.com"):
                    pairs.append(f"{cookie['name']}={cookie['value']}")
            values = [(cookie_path, "; ".join(pairs))]
        else:
            values = []
        if agent_path:
            values.append((agent_path, page.evaluate("() => navigator.userAgent")))
        for path, content in values:
            destination = Path(path)
            destination.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(
                mode="w", encoding="utf-8", dir=destination.parent,
                prefix=f".{destination.name}.", delete=False,
            ) as stream:
                staged.append((Path(stream.name), destination))
                stream.write(content)
        for temporary, destination in staged:
            temporary.replace(destination)
    finally:
        for temporary, _ in staged:
            temporary.unlink(missing_ok=True)


def fetch_html(url: str, output: Path, cookie_path: str = "", agent_path: str = "") -> None:
    if not _is_apkmirror_url(url):
        raise ValueError("CloakBrowser HTML mode accepts HTTPS APKMirror URLs only")
    browser = launch(args=BROWSER_ARGS)
    try:
        page = browser.new_page()
        page.set_default_navigation_timeout(NAVIGATION_TIMEOUT_MS)
        print(f"CloakBrowser: opening APKMirror page: {url}")
        page.goto(url, wait_until="domcontentloaded", timeout=NAVIGATION_TIMEOUT_MS)
        wait_after_navigation(page)
        wait_for_challenge_clear(page)
        source = page.content()
        validate_page(source, page)
        if len(source.strip()) < 80:
            raise RuntimeError("CloakBrowser returned an unexpectedly short HTML page.")
        write_session(page, cookie_path, agent_path)
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(source, encoding="utf-8")
        print(f"CloakBrowser returned a non-challenge APKMirror page ({len(source)} bytes).")
    finally:
        browser.close()


def download_file(url: str, referer: str, output: Path) -> None:
    if not _is_allowed_download_url(url):
        raise ValueError("CloakBrowser download URL must use HTTPS APKMirror or R2 CDN")
    if not _is_apkmirror_url(referer):
        raise ValueError("CloakBrowser download referer must be an HTTPS APKMirror URL")
    browser = launch(args=BROWSER_ARGS)
    partial = output.with_name(f".{output.name}.cloak.part")
    try:
        page = browser.new_page()
        page.set_default_navigation_timeout(NAVIGATION_TIMEOUT_MS)
        page.set_extra_http_headers({"Referer": referer})
        print(f"CloakBrowser: opening APKMirror download referer: {referer}")
        page.goto(referer, wait_until="domcontentloaded", timeout=NAVIGATION_TIMEOUT_MS)
        wait_after_navigation(page)
        wait_for_challenge_clear(page)
        source = page.content()
        validate_page(source, page)
        with page.expect_download(timeout=NAVIGATION_TIMEOUT_MS) as download_info:
            page.evaluate(
                """url => {
                    const link = document.createElement("a");
                    link.href = url;
                    document.body.appendChild(link);
                    link.click();
                    link.remove();
                }""",
                url,
            )
        download = download_info.value
        if not _is_allowed_download_url(download.url):
            raise RuntimeError(f"Browser download redirected to a disallowed host: {download.url!r}")
        failure = download.failure()
        if failure:
            raise RuntimeError(f"Browser download failed: {failure}")
        suggested_filename = download.suggested_filename
        output.parent.mkdir(parents=True, exist_ok=True)
        download.save_as(str(partial))
        if not partial.is_file() or partial.stat().st_size == 0:
            raise RuntimeError("CloakBrowser produced an empty download.")
        size = partial.stat().st_size
        partial.replace(output)
        print(f"CloakBrowser downloaded {size} bytes ({suggested_filename}).")
    except Exception:
        partial.unlink(missing_ok=True)
        raise
    finally:
        browser.close()


def main() -> int:
    args = sys.argv[1:]
    try:
        if len(args) in (3, 5) and args[0] == "html":
            cookie_path, agent_path = args[3:] if len(args) == 5 else ("", "")
            fetch_html(args[1], Path(args[2]), cookie_path, agent_path)
        elif len(args) == 4 and args[0] == "download":
            download_file(args[1], args[2], Path(args[3]))
        else:
            print(
                "usage: apkmirror_cloak_download.py html URL OUTPUT [COOKIE_FILE USER_AGENT_FILE]\n"
                "   or: apkmirror_cloak_download.py download URL REFERER OUTPUT",
                file=sys.stderr,
            )
            return 2
    except Exception as error:
        print(f"APKMirror CloakBrowser fallback failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
