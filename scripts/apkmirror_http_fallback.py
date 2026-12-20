#!/usr/bin/env python3
"""Additional APKMirror HTTP transports and Google Translate CDN relay.

This helper is deliberately limited to APKMirror page retrieval and resolving
APKMirror's signed download redirect. It does not select or download from any
other APK source.
"""
from __future__ import annotations

import html
import re
import sys
import tempfile
import time
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qsl, urlencode, urljoin, urlsplit, urlunsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener, urlopen

USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
CHALLENGE_MARKERS = (
    "attention required", "cf-chl-", "cf-turnstile",
    "checking if the site connection is secure", "checking your browser",
    "just a moment", "enable javascript and cookies to continue",
)
BLOCK_MARKERS = (
    "you are unable to access", "sorry, you have been blocked",
    "website owner to let them know",
)


def log(message: str) -> None:
    """Write diagnostics to stderr; stdout is reserved for resolved CDN URLs."""
    print(message, file=sys.stderr, flush=True)


def translate_url(url: str) -> str:
    parts = urlsplit(url)
    try:
        port = parts.port
    except ValueError as error:
        raise ValueError("Invalid APKMirror URL port") from error
    host = (parts.hostname or "").lower()
    if (
        parts.scheme != "https"
        or parts.username is not None
        or parts.password is not None
        or port not in (None, 443)
    ):
        raise ValueError("Translate relay accepts HTTPS APKMirror URLs without credentials or custom ports")
    if host == "www.apkmirror.com":
        host = "www-apkmirror-com"
    elif host == "apkmirror.com":
        host = "apkmirror-com"
    else:
        raise ValueError("Translate relay accepts APKMirror URLs only")
    query = [(key, value) for key, value in parse_qsl(parts.query, keep_blank_values=True)
             if not key.startswith("_x_tr_")]
    query.extend((("_x_tr_sl", "auto"), ("_x_tr_tl", "en"), ("_x_tr_hl", "en")))
    return urlunsplit(("https", host + ".translate.goog", parts.path, urlencode(query), ""))


def untranslate_url(url: str) -> str | None:
    parts = urlsplit(html.unescape(url))
    try:
        port = parts.port
    except ValueError:
        return None
    if parts.scheme != "https" or parts.username is not None or parts.password is not None or port not in (None, 443):
        return None
    host = (parts.hostname or "").lower()
    if not host.endswith(".translate.goog"):
        return None
    translated_host = host[:-len(".translate.goog")]
    if translated_host == "www-apkmirror-com":
        host = "www.apkmirror.com"
    elif translated_host == "apkmirror-com":
        host = "apkmirror.com"
    elif translated_host.endswith("-r2-cloudflarestorage-com"):
        prefix = translated_host[:-len("-r2-cloudflarestorage-com")]
        if not re.fullmatch(r"[a-f0-9]{32}", prefix):
            return None
        host = prefix + ".r2.cloudflarestorage.com"
    else:
        return None
    query = [(key, value) for key, value in parse_qsl(parts.query, keep_blank_values=True)
             if not key.startswith("_x_tr_")]
    return urlunsplit((parts.scheme or "https", host, parts.path, urlencode(query), ""))


def is_signed_r2_url(url: str) -> bool:
    try:
        parts = urlsplit(url)
        port = parts.port
    except ValueError:
        return False
    return (
        parts.scheme == "https"
        and parts.username is None
        and parts.password is None
        and port in (None, 443)
        and bool(re.fullmatch(r"[a-f0-9]{32}\.r2\.cloudflarestorage\.com", (parts.hostname or "").lower()))
        and bool(parts.path)
    )


def rewrite_translated_links(source: str) -> str:
    pattern = re.compile(r"https?://[^\"'<>\s]+\.translate\.goog[^\"'<>\s]*")

    def replace(match: re.Match[str]) -> str:
        original = untranslate_url(match.group(0).rstrip("),;"))
        return original or match.group(0)

    return pattern.sub(replace, html.unescape(source))


def is_usable_html(source: str) -> bool:
    lowered = source.lower()
    has_html_document = "<html" in lowered or "<!doctype html" in lowered
    identifies_apkmirror = (
        bool(re.search(r"<title[^>]*>[^<]*apkmirror", lowered))
        or bool(re.search(
            r"<meta\b(?=[^>]*\b(?:property|name)\s*=\s*['\"](?:og:site_name|application-name)['\"])(?=[^>]*\bcontent\s*=\s*['\"][^'\"]*apkmirror)",
            lowered,
        ))
        or bool(re.search(
            r"<link\b(?=[^>]*\brel\s*=\s*['\"]canonical['\"])(?=[^>]*\bhref\s*=\s*['\"]https?://(?:www\.)?apkmirror\.com/)",
            lowered,
        ))
    )
    return (
        len(source.strip()) >= 80
        and has_html_document
        and identifies_apkmirror
        and not any(marker in lowered for marker in CHALLENGE_MARKERS + BLOCK_MARKERS)
    )

CURL_CFFI_FINGERPRINTS = (
    ("chrome152", USER_AGENT.replace("Chrome/131.0.0.0", "Chrome/152.0.0.0")),
    ("chrome151", USER_AGENT.replace("Chrome/131.0.0.0", "Chrome/151.0.0.0")),
    ("chrome136", USER_AGENT.replace("Chrome/131.0.0.0", "Chrome/136.0.0.0")),
    ("chrome131", USER_AGENT),
)


def fetch_with_curl_cffi(url: str):
    from curl_cffi import requests as curl_requests

    last_error = None
    for fingerprint, user_agent in CURL_CFFI_FINGERPRINTS:
        session = None
        try:
            session = curl_requests.Session(impersonate=fingerprint)
            response = session.get(url, headers={"User-Agent": user_agent}, timeout=90)
            if response.status_code == 200 and is_usable_html(response.text):
                source = response.text
                cookies = session.cookies
                log(f"APKMirror HTTP fallback: curl_cffi ({fingerprint}, matching User-Agent)")
                session.close()
                session = None
                return source, cookies, user_agent
            last_error = RuntimeError(f"HTTP {response.status_code} or challenge page")
        except Exception as error:
            last_error = error
        finally:
            if session is not None:
                session.close()
    raise RuntimeError(f"curl_cffi failed: {last_error}")


def fetch_with_cloudscraper(url: str):
    import cloudscraper

    try:
        session = cloudscraper.create_scraper(enable_stealth=True)
    except TypeError:
        session = cloudscraper.create_scraper()
    try:
        session.headers.update({"User-Agent": USER_AGENT})
        response = session.get(url, timeout=90)
        if response.status_code != 200 or not is_usable_html(response.text):
            raise RuntimeError(f"cloudscraper returned HTTP {response.status_code} or a challenge page")
        source = response.text
        cookies = session.cookies
        user_agent = session.headers.get("User-Agent", USER_AGENT)
        log("APKMirror HTTP fallback: cloudscraper")
        return source, cookies, user_agent
    finally:
        session.close()


def fetch_with_translate(url: str) -> str:
    relay = translate_url(url)
    last_error = None
    for attempt in range(1, 4):
        try:
            request = Request(relay, headers={"User-Agent": USER_AGENT})
            with urlopen(request, timeout=90) as response:
                source = response.read().decode(
                    response.headers.get_content_charset() or "utf-8", errors="replace"
                )
            source = rewrite_translated_links(source)
            if is_usable_html(source):
                log("APKMirror HTTP fallback: Google Translate relay")
                return source
            last_error = RuntimeError("Translate relay returned an empty, blocked, or non-APKMirror page")
        except (HTTPError, URLError, TimeoutError, OSError, ValueError) as error:
            last_error = error
        if attempt < 3:
            time.sleep(2 * attempt)
    raise RuntimeError(f"Google Translate relay failed: {last_error}")


def write_session(cookies, user_agent: str, cookie_path: str, agent_path: str) -> None:
    pairs = []
    try:
        for cookie in cookies:
            domain = (getattr(cookie, "domain", "") or "").lstrip(".").lower()
            if domain == "apkmirror.com" or domain.endswith(".apkmirror.com"):
                pairs.append(f"{cookie.name}={cookie.value}")
    except TypeError:
        pass
    staged = []
    try:
        for path, content in (
            (cookie_path, "; ".join(pairs)),
            (agent_path, user_agent or USER_AGENT),
        ):
            if not path:
                continue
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


def _write_html(source: str, output: str) -> None:
    Path(output).parent.mkdir(parents=True, exist_ok=True)
    Path(output).write_text(source, encoding="utf-8")


def _fetch_html_with_transport(fetcher, url: str, output: str, cookie_path: str, agent_path: str) -> None:
    source, cookies, user_agent = fetcher(url)
    if not is_usable_html(source):
        raise RuntimeError("The selected HTTP transport did not return a usable APKMirror page")
    write_session(cookies, user_agent, cookie_path, agent_path)
    _write_html(source, output)


def fetch_html_curl_cffi(url: str, output: str, cookie_path: str = "", agent_path: str = "") -> None:
    _fetch_html_with_transport(fetch_with_curl_cffi, url, output, cookie_path, agent_path)


def fetch_html_cloudscraper(url: str, output: str, cookie_path: str = "", agent_path: str = "") -> None:
    _fetch_html_with_transport(fetch_with_cloudscraper, url, output, cookie_path, agent_path)


def fetch_html_http(url: str, output: str, cookie_path: str = "", agent_path: str = "") -> None:
    failures = []
    for fetcher in (fetch_with_curl_cffi, fetch_with_cloudscraper):
        try:
            _fetch_html_with_transport(fetcher, url, output, cookie_path, agent_path)
            return
        except Exception as error:
            failures.append(str(error))
            print(f"APKMirror HTTP fallback: {error}", file=sys.stderr, flush=True)
    raise RuntimeError("curl_cffi and cloudscraper failed: " + "; ".join(failures))


def fetch_html_translate(url: str, output: str, cookie_path: str = "", agent_path: str = "") -> None:
    # Translate does not establish an APKMirror browser session. Clear stale
    # cookies so a later binary request cannot pair old cookies with a new UA.
    write_session([], USER_AGENT, cookie_path, agent_path)
    source = fetch_with_translate(url)
    if not is_usable_html(source):
        raise RuntimeError("Translate relay did not produce a usable APKMirror page")
    _write_html(source, output)


def fetch_html(url: str, output: str, cookie_path: str = "", agent_path: str = "") -> None:
    try:
        fetch_html_http(url, output, cookie_path, agent_path)
    except Exception as error:
        print(f"APKMirror HTTP fallback: {error}", file=sys.stderr, flush=True)
        fetch_html_translate(url, output, cookie_path, agent_path)


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, new_url):
        return None


def resolve_download(url: str) -> str:
    if not url.startswith("https://www.apkmirror.com/") and not url.startswith("https://apkmirror.com/"):
        raise ValueError("Only APKMirror download URLs may be resolved")
    relay = translate_url(url)
    request = Request(relay, headers={"User-Agent": USER_AGENT, "Referer": "https://www.apkmirror.com/"})
    final_url = ""
    body = ""
    try:
        # Stop at the redirect instead of following it and accidentally reading
        # megabytes of the APKM before we have extracted the signed CDN URL.
        opener = build_opener(_NoRedirect())
        try:
            response = opener.open(request, timeout=90)
        except HTTPError as redirect:
            try:
                if redirect.code not in (301, 302, 303, 307, 308):
                    raise
                location = redirect.headers.get("Location")
                if not location:
                    raise RuntimeError("Translate relay redirect did not include a Location header")
                final_url = urljoin(relay, location)
                body = redirect.read(1_000_000).decode("utf-8", errors="replace")
            finally:
                redirect.close()
        else:
            with response:
                final_url = response.geturl()
                body = response.read(1_000_000).decode(
                    response.headers.get_content_charset() or "utf-8", errors="replace"
                )
    except (HTTPError, URLError, TimeoutError, OSError) as error:
        raise RuntimeError(f"Translate redirect resolution failed: {error}") from error
    original = untranslate_url(final_url) or final_url
    if ".r2.cloudflarestorage.com/" not in original:
        match = re.search(
            r"https?://[^\"'<>\s]*(?:[a-f0-9]+-r2-cloudflarestorage-com\.translate\.goog|"
            r"[a-f0-9]+\.r2\.cloudflarestorage\.com)[^\"'<>\s]*",
            html.unescape(body),
        )
        if match:
            original = untranslate_url(match.group(0)) or match.group(0)
    if not is_signed_r2_url(original):
        raise RuntimeError("Translate relay did not resolve to APKMirror's signed R2 CDN URL")
    print(original)


def main() -> int:
    try:
        args = sys.argv[1:]
        if len(args) in (3, 5) and args[0] in ("html", "http", "curl_cffi", "cloudscraper", "translate"):
            mode, url, output = args[:3]
            cookie_path, agent_path = args[3:] if len(args) == 5 else ("", "")
            if mode == "http":
                fetch_html_http(url, output, cookie_path, agent_path)
            elif mode == "curl_cffi":
                fetch_html_curl_cffi(url, output, cookie_path, agent_path)
            elif mode == "cloudscraper":
                fetch_html_cloudscraper(url, output, cookie_path, agent_path)
            elif mode == "translate":
                fetch_html_translate(url, output, cookie_path, agent_path)
            else:
                fetch_html(url, output, cookie_path, agent_path)
        elif len(args) == 2 and args[0] == "resolve":
            resolve_download(args[1])
        else:
            print(
                "usage: apkmirror_http_fallback.py {html|http|curl_cffi|cloudscraper|translate} URL OUTPUT [COOKIE_FILE USER_AGENT_FILE]\n"
                "   or: apkmirror_http_fallback.py resolve APKMIRROR_DOWNLOAD_URL",
                file=sys.stderr,
            )
            return 2
    except Exception as error:
        print(f"APKMirror HTTP fallback failed: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
