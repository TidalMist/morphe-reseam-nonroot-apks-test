#!/usr/bin/env python3
"""Additional APKMirror HTTP transports and Google Translate CDN relay.

This helper is deliberately limited to APKMirror page retrieval and resolving
APKMirror's signed download redirect. It does not select or download from any
other APK source.
"""
from __future__ import annotations

import html
import pickle
import re
import sys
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
    host = parts.hostname or ""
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
        if not prefix or not re.fullmatch(r"[a-f0-9]+", prefix):
            return None
        host = prefix + ".r2.cloudflarestorage.com"
    else:
        return None
    query = [(key, value) for key, value in parse_qsl(parts.query, keep_blank_values=True)
             if not key.startswith("_x_tr_")]
    return urlunsplit((parts.scheme or "https", host, parts.path, urlencode(query), ""))


def rewrite_translated_links(source: str) -> str:
    pattern = re.compile(r"https?://[^\"'<>\s]+\.translate\.goog[^\"'<>\s]*")

    def replace(match: re.Match[str]) -> str:
        original = untranslate_url(match.group(0).rstrip("),;"))
        return original or match.group(0)

    return pattern.sub(replace, html.unescape(source))


def is_usable_html(source: str) -> bool:
    lowered = source.lower()
    return (
        len(source.strip()) >= 80
        and "apkmirror" in lowered
        and not any(marker in lowered for marker in CHALLENGE_MARKERS + BLOCK_MARKERS)
    )


def fetch_with_curl_cffi(url: str):
    from curl_cffi import requests as curl_requests

    last_error = None
    for fingerprint in ("chrome", "chrome136", "chrome131"):
        session = None
        try:
            session = curl_requests.Session(impersonate=fingerprint)
            response = session.get(url, headers={"User-Agent": USER_AGENT}, timeout=90)
            if response.status_code == 200 and is_usable_html(response.text):
                log(f"APKMirror HTTP fallback: curl_cffi ({fingerprint})")
                return response.text, session.cookies, USER_AGENT
            last_error = RuntimeError(f"HTTP {response.status_code} or challenge page")
        except Exception as error:  # transport/fingerprint failures are fallback conditions
            last_error = error
        if session is not None:
            session.close()
    raise RuntimeError(f"curl_cffi failed: {last_error}")


def fetch_with_cloudscraper(url: str):
    import cloudscraper

    try:
        session = cloudscraper.create_scraper(enable_stealth=True)
    except TypeError:
        session = cloudscraper.create_scraper()
    session.headers.update({"User-Agent": USER_AGENT})
    response = session.get(url, timeout=90)
    if response.status_code != 200 or not is_usable_html(response.text):
        raise RuntimeError(f"cloudscraper returned HTTP {response.status_code} or a challenge page")
    log("APKMirror HTTP fallback: cloudscraper")
    return response.text, session.cookies, session.headers.get("User-Agent", USER_AGENT)



def fetch_cloudscraper_html(url: str, output: str, session_path: str) -> None:
    """Fetch an APKMirror page and persist its cookies for the matching binary request."""
    import cloudscraper

    try:
        session = cloudscraper.create_scraper(enable_stealth=True)
    except TypeError:
        session = cloudscraper.create_scraper()
    session.headers.update({"User-Agent": USER_AGENT})
    try:
        response = session.get(url, timeout=90)
        if response.status_code != 200 or not is_usable_html(response.text):
            raise RuntimeError(
                f"cloudscraper HTML returned HTTP {response.status_code} or a challenge page"
            )
        Path(output).parent.mkdir(parents=True, exist_ok=True)
        Path(output).write_text(response.text, encoding="utf-8")
        Path(session_path).parent.mkdir(parents=True, exist_ok=True)
        with Path(session_path).open("wb") as stream:
            pickle.dump(
                {"cookies": session.cookies, "headers": dict(session.headers)},
                stream,
                protocol=pickle.HIGHEST_PROTOCOL,
            )
        log(f"APKMirror HTML retrieval: cloudscraper; saved session cookies ({len(session.cookies)} cookies)")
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
    if cookie_path:
        Path(cookie_path).parent.mkdir(parents=True, exist_ok=True)
        Path(cookie_path).write_text("; ".join(pairs), encoding="utf-8")
    if agent_path:
        Path(agent_path).parent.mkdir(parents=True, exist_ok=True)
        Path(agent_path).write_text(user_agent or USER_AGENT, encoding="utf-8")


def fetch_html(url: str, output: str, cookie_path: str = "", agent_path: str = "") -> None:
    failures = []
    for fetcher in (fetch_with_curl_cffi, fetch_with_cloudscraper):
        try:
            source, cookies, user_agent = fetcher(url)
            write_session(cookies, user_agent, cookie_path, agent_path)
            Path(output).parent.mkdir(parents=True, exist_ok=True)
            Path(output).write_text(source, encoding="utf-8")
            return
        except Exception as error:
            failures.append(str(error))
            print(f"APKMirror HTTP fallback: {error}", file=sys.stderr, flush=True)
    # Translate relay does not establish an APKMirror browser session. Clear
    # cookies from any earlier solver so a later binary request cannot reuse
    # stale Cloudflare state with a mismatched user-agent.
    write_session([], USER_AGENT, cookie_path, agent_path)
    source = fetch_with_translate(url)
    if not is_usable_html(source):
        raise RuntimeError("Translate relay did not produce a usable APKMirror page")
    Path(output).parent.mkdir(parents=True, exist_ok=True)
    Path(output).write_text(source, encoding="utf-8")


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
            if redirect.code not in (301, 302, 303, 307, 308):
                raise
            location = redirect.headers.get("Location")
            if not location:
                raise RuntimeError("Translate relay redirect did not include a Location header")
            final_url = urljoin(relay, location)
            body = redirect.read(1_000_000).decode("utf-8", errors="replace")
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
    parsed = urlsplit(original)
    if parsed.scheme != "https" or not (parsed.hostname or "").endswith(".r2.cloudflarestorage.com"):
        raise RuntimeError("Translate relay did not resolve to APKMirror's signed R2 CDN URL")
    print(original)



def download_with_cloudscraper(url: str, referer: str, output: str, session_path: str = "") -> None:
    """Download an APKMirror binary with a Cloudflare-aware HTTP session.

    Visit the force-download page first so cloudscraper can establish the
    cookies and request context required by APKMirror's download.php endpoint.
    The caller performs the repository's normal APK/APKM structural checks.
    """
    import cloudscraper

    try:
        session = cloudscraper.create_scraper(enable_stealth=True)
    except TypeError:
        session = cloudscraper.create_scraper()
    session.headers.update({
        "User-Agent": USER_AGENT,
        "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    })
    target = Path(output)
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        if session_path and Path(session_path).is_file():
            with Path(session_path).open("rb") as stream:
                saved = pickle.load(stream)
            session.cookies.update(saved.get("cookies", {}))
            saved_headers = saved.get("headers", {})
            saved_agent = saved_headers.get("User-Agent") or USER_AGENT
            session.headers.update({"User-Agent": saved_agent})
            log(f"APKMirror binary download: reusing cloudscraper HTML session ({len(session.cookies)} cookies)")
        else:
            page = session.get(referer, timeout=(30, 90))
            if page.status_code != 200:
                raise RuntimeError(f"cloudscraper referer returned HTTP {page.status_code}")
        session.headers.update({"Accept": "*/*", "Referer": referer})
        response = session.get(url, stream=True, timeout=(30, 180))
        if response.status_code != 200:
            raise RuntimeError(f"cloudscraper download returned HTTP {response.status_code}")
        content_type = (response.headers.get("Content-Type") or "").lower()
        iterator = response.iter_content(chunk_size=1024 * 1024)
        first = next(iterator, b"")
        prefix = first.lstrip().lower()
        if "text/html" in content_type or prefix.startswith((b"<!doctype html", b"<html")):
            raise RuntimeError("cloudscraper received an HTML page instead of an APK/APKM binary")
        if not first:
            raise RuntimeError("cloudscraper returned an empty download")
        with target.open("wb") as stream:
            stream.write(first)
            for chunk in iterator:
                if chunk:
                    stream.write(chunk)
        if target.stat().st_size == 0:
            raise RuntimeError("cloudscraper wrote an empty download")
        log(f"APKMirror binary download: cloudscraper ({target.stat().st_size} bytes)")
    except Exception:
        target.unlink(missing_ok=True)
        raise
    finally:
        session.close()


def main() -> int:
    try:
        args = sys.argv[1:]
        if len(args) in (3, 5) and args[0] == "html":
            fetch_html(args[1], args[2], *(args[3:] if len(args) == 5 else ("", "")))
        elif len(args) == 4 and args[0] == "cloudscraper-html":
            fetch_cloudscraper_html(args[1], args[2], args[3])
        elif len(args) in (4, 5) and args[0] == "download":
            download_with_cloudscraper(args[1], args[2], args[3], args[4] if len(args) == 5 else "")
        elif len(args) == 2 and args[0] == "resolve":
            resolve_download(args[1])
        else:
            print(
                "usage: apkmirror_http_fallback.py html URL OUTPUT [COOKIE_FILE USER_AGENT_FILE]\n"
                "   or: apkmirror_http_fallback.py cloudscraper-html URL OUTPUT SESSION_PICKLE\n"
                "   or: apkmirror_http_fallback.py download URL REFERER OUTPUT [SESSION_PICKLE]\n"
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
