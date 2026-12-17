#!/usr/bin/env python3
"""Additional APKMirror HTTP transports and Google Translate CDN relay.

This helper is deliberately limited to APKMirror page retrieval and resolving
APKMirror's signed download redirect. It does not select or download from any
other APK source.
"""
from __future__ import annotations

import html
import json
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


def _safe_url_label(url: str) -> str:
    """Return a URL label without query strings, fragments, or credentials."""
    parts = urlsplit(url)
    host = parts.hostname or "<unknown-host>"
    path = parts.path or "/"
    return f"{parts.scheme}://{host}{path}"


def _logged_get(session, url: str, *, stage: str, timeout, **kwargs):
    """Log the boundaries and duration of a blocking HTTP request."""
    started = time.monotonic()
    log(
        f"APKMirror {stage}: request started "
        f"({_safe_url_label(url)}; timeout={timeout})"
    )
    try:
        response = session.get(url, timeout=timeout, **kwargs)
    except Exception as error:
        elapsed = time.monotonic() - started
        log(
            f"APKMirror {stage}: request failed after {elapsed:.1f}s "
            f"({type(error).__name__}: {error})"
        )
        raise
    elapsed = time.monotonic() - started
    log(
        f"APKMirror {stage}: response received "
        f"(HTTP {response.status_code}; {elapsed:.1f}s; "
        f"{len(response.content) if not kwargs.get('stream') else 'streamed'} bytes)"
    )
    if response.status_code == 403:
        log(
            f"::warning::APKMirror {stage}: HTTP 403 received; "
            "CloudScraper's configured session recovery has returned control"
        )
    return response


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


def _cloudscraper_options(state: dict | None = None) -> dict:
    """Return stable CloudScraper 3.x settings for one APKMirror session."""
    options = {
        "enable_stealth": True,
        "browser": {"browser": "chrome", "platform": "windows", "mobile": False},
        "stealth_options": {
            "min_delay": 0.3,
            "max_delay": 0.8,
            "human_like_delays": True,
            "randomize_headers": False,
            "browser_quirks": True,
        },
        "auto_refresh_on_403": True,
        "max_403_retries": 2,
        "session_refresh_interval": 1800,
        "min_request_interval": 0.5,
        "rotate_tls_ciphers": False,
    }
    if state:
        if state.get("cipher_suite"):
            options["cipherSuite"] = state["cipher_suite"]
        if state.get("ecdh_curve"):
            options["ecdhCurve"] = state["ecdh_curve"]
    return options


def _new_cloudscraper_session(state: dict | None = None):
    import cloudscraper

    session = cloudscraper.create_scraper(**_cloudscraper_options(state))
    headers = (state or {}).get("headers", {})
    session.headers.update({
        "User-Agent": headers.get("User-Agent") or session.headers.get("User-Agent") or USER_AGENT,
        "Accept-Language": headers.get("Accept-Language") or "en-US,en;q=0.9",
        "Accept": headers.get("Accept")
        or "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    })
    return session


def _save_cloudscraper_session(session, session_path: str) -> None:
    """Persist only APKMirror-scoped cookies and stable request/TLS identity as JSON."""
    cookies = []
    for cookie in session.cookies:
        domain = (cookie.domain or "").lstrip(".").lower()
        if domain != "apkmirror.com" and not domain.endswith(".apkmirror.com"):
            continue
        rest = {
            str(key): value if value is None or isinstance(value, (str, int, float, bool)) else str(value)
            for key, value in (cookie._rest or {}).items()
        }
        cookies.append({
            "name": cookie.name,
            "value": cookie.value,
            "domain": cookie.domain,
            "path": cookie.path,
            "secure": cookie.secure,
            "expires": cookie.expires,
            "discard": cookie.discard,
            "rest": rest,
            "version": cookie.version,
            "port": cookie.port,
            "port_specified": cookie.port_specified,
            "domain_specified": cookie.domain_specified,
            "domain_initial_dot": cookie.domain_initial_dot,
            "path_specified": cookie.path_specified,
        })

    state = {
        "format_version": 1,
        "saved_at": int(time.time()),
        "headers": {
            key: session.headers.get(key, "")
            for key in ("User-Agent", "Accept-Language", "Accept")
        },
        "cipher_suite": session.cipherSuite,
        "ecdh_curve": session.ecdhCurve,
        "cookies": cookies,
    }
    destination = Path(session_path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=destination.parent,
            prefix=destination.name + ".", suffix=".tmp", delete=False
        ) as stream:
            temporary_path = Path(stream.name)
            json.dump(state, stream, ensure_ascii=False, separators=(",", ":"))
        temporary_path.replace(destination)
    finally:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)


def _restore_cloudscraper_session(session, session_path: str) -> int:
    """Restore a validated JSON session snapshot without unsafe pickle deserialization."""
    from http.cookiejar import Cookie

    source = Path(session_path)
    try:
        state = json.loads(source.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise RuntimeError(f"could not read cloudscraper session state: {error}") from error
    if not isinstance(state, dict) or state.get("format_version") != 1 or not isinstance(state.get("cookies"), list):
        raise RuntimeError("unsupported or malformed cloudscraper session state")

    saved_at = state.get("saved_at")
    if not isinstance(saved_at, int) or time.time() - saved_at > 6 * 60 * 60:
        raise RuntimeError("cloudscraper session state is older than six hours")

    for item in state["cookies"]:
        if not isinstance(item, dict) or not item.get("name"):
            continue
        domain = str(item.get("domain") or "").lstrip(".").lower()
        if domain != "apkmirror.com" and not domain.endswith(".apkmirror.com"):
            continue
        cookie = Cookie(
            version=int(item.get("version") or 0),
            name=item["name"],
            value=str(item.get("value", "")),
            port=item.get("port"),
            port_specified=bool(item.get("port_specified", False)),
            domain=item.get("domain") or "www.apkmirror.com",
            domain_specified=bool(item.get("domain_specified", True)),
            domain_initial_dot=bool(item.get("domain_initial_dot", False)),
            path=item.get("path") or "/",
            path_specified=bool(item.get("path_specified", True)),
            secure=bool(item.get("secure", False)),
            expires=item.get("expires"),
            discard=bool(item.get("discard", False)),
            comment=None,
            comment_url=None,
            rest=item.get("rest") or {},
            rfc2109=False,
        )
        session.cookies.set_cookie(cookie)

    headers = state.get("headers") or {}
    for key in ("User-Agent", "Accept-Language", "Accept"):
        if headers.get(key):
            session.headers[key] = headers[key]
    return len(session.cookies)


def fetch_with_curl_cffi(url: str):
    from curl_cffi import requests as curl_requests

    last_error = None
    for fingerprint in ("chrome", "chrome136", "chrome131"):
        session = None
        response = None
        try:
            session = curl_requests.Session(impersonate=fingerprint)
            response = session.get(url, headers={"User-Agent": USER_AGENT}, timeout=90)
            if response.status_code == 200 and is_usable_html(response.text):
                source = response.text
                cookies = session.cookies.copy()
                log(f"APKMirror HTTP fallback: curl_cffi ({fingerprint})")
                return source, cookies, USER_AGENT
            last_error = RuntimeError(f"HTTP {response.status_code} or challenge page")
        except Exception as error:  # transport/fingerprint failures are fallback conditions
            last_error = error
        finally:
            if response is not None:
                response.close()
            if session is not None:
                session.close()
    raise RuntimeError(f"curl_cffi failed: {last_error}")


def fetch_with_cloudscraper(url: str, session_path: str = ""):
    session = _new_cloudscraper_session()
    response = None
    try:
        response = session.get(url, timeout=(15, 90))
        if response.status_code != 200 or not is_usable_html(response.text):
            raise RuntimeError(f"cloudscraper returned HTTP {response.status_code} or a challenge page")
        source = response.text
        cookies = session.cookies.copy()
        user_agent = session.headers.get("User-Agent", USER_AGENT)
        if session_path:
            _save_cloudscraper_session(session, session_path)
        log("APKMirror HTTP fallback: cloudscraper")
        return source, cookies, user_agent
    finally:
        if response is not None:
            response.close()
        session.close()


def fetch_cloudscraper_html(url: str, output: str, session_path: str) -> None:
    """Fetch HTML and persist matching APKMirror cookies and request fingerprint."""
    session = _new_cloudscraper_session()
    response = None
    try:
        response = _logged_get(
            session, url, stage="CloudScraper HTML", timeout=(15, 90)
        )
        if response.status_code != 200 or not is_usable_html(response.text):
            raise RuntimeError(
                f"cloudscraper HTML returned HTTP {response.status_code} or a challenge page"
            )
        Path(output).parent.mkdir(parents=True, exist_ok=True)
        Path(output).write_text(response.text, encoding="utf-8")
        _save_cloudscraper_session(session, session_path)
        log(
            "APKMirror HTML retrieval: cloudscraper 3.0.0; "
            f"saved {len(session.cookies)} cookies and stable request fingerprint"
        )
    finally:
        if response is not None:
            response.close()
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


def fetch_html(
    url: str,
    output: str,
    cookie_path: str = "",
    agent_path: str = "",
    session_path: str = "",
) -> None:
    failures = []
    if session_path:
        Path(session_path).unlink(missing_ok=True)
    fetchers = (
        fetch_with_curl_cffi,
        lambda target_url: fetch_with_cloudscraper(target_url, session_path),
    )
    for fetcher in fetchers:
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



def _validate_apkmirror_request_url(url: str, label: str) -> None:
    parsed = urlsplit(url)
    host = (parsed.hostname or "").lower()
    if parsed.scheme != "https" or (host != "apkmirror.com" and not host.endswith(".apkmirror.com")):
        raise ValueError(f"{label} must be an HTTPS APKMirror URL")


def download_with_cloudscraper(url: str, referer: str, output: str, session_path: str = "") -> None:
    """Stream an APKMirror binary using saved HTML session state when available."""
    _validate_apkmirror_request_url(url, "download URL")
    _validate_apkmirror_request_url(referer, "referer URL")

    state = None
    if session_path and Path(session_path).is_file():
        try:
            state = json.loads(Path(session_path).read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as error:
            raise RuntimeError(f"could not read cloudscraper session state: {error}") from error
        if not isinstance(state, dict) or state.get("format_version") != 1:
            raise RuntimeError("unsupported cloudscraper session state")

    session = _new_cloudscraper_session(state)
    target = Path(output)
    target.parent.mkdir(parents=True, exist_ok=True)
    response = None
    try:
        if state is not None:
            cookie_count = _restore_cloudscraper_session(session, session_path)
            log(
                "APKMirror binary download: restored cloudscraper session state "
                f"({cookie_count} cookies; matching User-Agent/TLS profile)"
            )
        else:
            page = _logged_get(
                session, referer, stage="CloudScraper referer", timeout=(15, 90)
            )
            try:
                if page.status_code != 200 or not is_usable_html(page.text):
                    raise RuntimeError(
                        f"cloudscraper referer returned HTTP {page.status_code} or a challenge page"
                    )
            finally:
                page.close()

        response = _logged_get(
            session,
            url,
            stage="CloudScraper binary",
            headers={"Accept": "*/*", "Referer": referer},
            stream=True,
            timeout=(30, 180),
        )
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

        total_bytes = 0
        next_progress_bytes = 10 * 1024 * 1024
        with target.open("wb") as stream:
            stream.write(first)
            total_bytes += len(first)
            for chunk in iterator:
                if chunk:
                    stream.write(chunk)
                    total_bytes += len(chunk)
                    if total_bytes >= next_progress_bytes:
                        log(
                            "APKMirror CloudScraper binary: "
                            f"{total_bytes / (1024 * 1024):.1f} MiB received"
                        )
                        next_progress_bytes = (
                            total_bytes // (10 * 1024 * 1024) + 1
                        ) * (10 * 1024 * 1024)
        if total_bytes == 0:
            raise RuntimeError("cloudscraper returned an empty download")
        log(f"APKMirror binary download: cloudscraper ({total_bytes} bytes)")
    except Exception:
        target.unlink(missing_ok=True)
        raise
    finally:
        if response is not None:
            response.close()
        session.close()


def main() -> int:
    try:
        args = sys.argv[1:]
        if len(args) in (3, 5, 6) and args[0] == "html":
            extra = args[3:] if len(args) in (5, 6) else ("", "")
            fetch_html(args[1], args[2], *extra)
        elif len(args) == 4 and args[0] == "cloudscraper-html":
            fetch_cloudscraper_html(args[1], args[2], args[3])
        elif len(args) in (4, 5) and args[0] == "download":
            download_with_cloudscraper(args[1], args[2], args[3], args[4] if len(args) == 5 else "")
        elif len(args) == 2 and args[0] == "resolve":
            resolve_download(args[1])
        else:
            print(
                "usage: apkmirror_http_fallback.py html URL OUTPUT [COOKIE_FILE USER_AGENT_FILE]\n"
                "   or: apkmirror_http_fallback.py cloudscraper-html URL OUTPUT SESSION_JSON\n"
                "   or: apkmirror_http_fallback.py download URL REFERER OUTPUT [SESSION_JSON]\n"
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
