#!/usr/bin/env python3
"""Resolve an Uptodown file ID through the official Android client's public API."""
from __future__ import annotations

import hashlib
import hmac
import json
import os
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API_HOST = os.environ.get("UPTODOWN_API_HOST", "https://www.uptodown.app").rstrip("/")
HMAC_KEY = os.environ.get("UPTODOWN_API_HMAC_KEY", "MDGMXUMdvHJBG/vjdFgmqX6LUdy7ecfwvYNd0gyfOCs=")
CLIENT_VERSION = os.environ.get("UPTODOWN_API_CLIENT_VERSION", "739")
USER_AGENT = os.environ.get(
    "UPTODOWN_API_USER_AGENT",
    "Dalvik/2.1.0 (Linux; U; Android 16; Pixel 8 Pro Build/BP4A.260205.001)",
)
TIMEOUT = 30


def request(url: str, *, data: bytes | None = None, headers: dict[str, str] | None = None):
    req = urllib.request.Request(url, data=data, headers=headers or {}, method="POST" if data is not None else "GET")
    for attempt in range(2):
        try:
            with urllib.request.urlopen(req, timeout=TIMEOUT) as response:
                return json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            if attempt == 0 and exc.code in (429, 500, 502, 503, 504):
                time.sleep(1.5)
                continue
            raise
        except urllib.error.URLError:
            if attempt == 0:
                time.sleep(1.5)
                continue
            raise
    raise RuntimeError("Uptodown API request failed after retry")


def get_token() -> str:
    identifier = secrets.token_hex(8)
    timestamp = str(int(time.time()))
    signature = hmac.new(HMAC_KEY.encode(), timestamp.encode(), hashlib.sha256).hexdigest()
    form = urllib.parse.urlencode({
        "identifier": identifier,
        "id_plataforma": "13",
        "lang": "en",
        "unixtime": timestamp,
        "hmac": signature,
    }).encode()
    headers = {
        "User-Agent": USER_AGENT,
        "Identificador": "Uptodown_Android",
        "Identificador-Version": CLIENT_VERSION,
        "Content-Type": "application/x-www-form-urlencoded",
    }
    body = request(f"{API_HOST}/eapi/auth/token?identifier={identifier}", data=form, headers=headers)
    token = body.get("token") if isinstance(body, dict) else None
    if not isinstance(token, str) or token.count(".") != 2:
        raise RuntimeError("Uptodown auth response did not contain a JWT token")
    return token


def resolve(app_code: str, file_id: str) -> str:
    if not app_code.isdigit() or not file_id.isdigit():
        raise ValueError("app_code and file_id must be numeric")
    token = get_token()
    headers = {
        "User-Agent": USER_AGENT,
        "Identificador": "Uptodown_Android",
        "Identificador-Version": CLIENT_VERSION,
        "Authorization": f"Bearer {token}",
    }
    body = request(f"{API_HOST}/eapi/apps/{app_code}/file/{file_id}/downloadUrl", headers=headers)
    if not isinstance(body, dict) or body.get("success") != 1:
        raise RuntimeError("Uptodown API did not resolve the requested file ID")
    data = body.get("data") or {}
    url = data.get("downloadURL") if isinstance(data, dict) else None
    if not isinstance(url, str) or not url.startswith("https://dw.uptodown.com/"):
        raise RuntimeError("Uptodown API returned an unexpected download host")
    return url


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("usage: uptodown_api.py APP_CODE FILE_ID")
    try:
        print(resolve(sys.argv[1], sys.argv[2]))
    except (OSError, ValueError, RuntimeError, urllib.error.URLError, json.JSONDecodeError) as exc:
        print(f"Uptodown mobile API resolution failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
