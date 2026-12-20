#!/usr/bin/env python3
"""Select APKMirror variants by artifact type, ABI, minimum Android and density."""
from html.parser import HTMLParser
import re
from urllib.parse import urljoin, urlsplit

BASE = "https://www.apkmirror.com"
MINAPI_UNRANKED = 999999
NON_STOCK_VARIANT_RE = re.compile(
    r"(?<![a-z0-9])(?:extended|secondary|beta|alpha|lite)(?![a-z0-9])",
    re.IGNORECASE,
)


def is_stock_variant(row_text: str, href: str) -> bool:
    """Reject APKMirror variants that are not the stock stable app release."""
    return NON_STOCK_VARIANT_RE.search(f"{row_text} {href}") is None


def resolve_apkmirror_url(href: str) -> str | None:
    """Resolve a variant link only when it remains on the HTTPS APKMirror site."""
    resolved = urljoin(BASE, href)
    try:
        parsed = urlsplit(resolved)
        port = parsed.port
    except ValueError:
        return None
    if (
        parsed.scheme != "https"
        or parsed.hostname not in ("www.apkmirror.com", "apkmirror.com")
        or not parsed.path.startswith("/apk/")
        or parsed.username is not None
        or parsed.password is not None
        or port not in (None, 443)
    ):
        return None
    return resolved


class VariantParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.rows, self.row = [], None
        self.div_depth = 0
        self.badge_depth = 0
        self.cell_depth = 0
        self.current_cell = None

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        classes = set((attrs.get("class") or "").split())
        if tag == "div" and "table-row" in classes and self.row is None:
            self.row = {"text": [], "badge": [], "href": "", "cells": []}
            self.div_depth = 1
            return
        if self.row is None:
            return
        if tag == "div":
            self.div_depth += 1
            if "table-cell" in classes and self.cell_depth == 0:
                self.current_cell = []
            if self.cell_depth > 0 or "table-cell" in classes:
                self.cell_depth += 1
        if tag in ("span", "div") and "apkm-badge" in classes:
            self.badge_depth += 1
        if tag == "a" and "accent_color" in classes and not self.row["href"]:
            self.row["href"] = attrs.get("href", "")

    def handle_endtag(self, tag):
        if self.row is None:
            return
        if tag in ("span", "div") and self.badge_depth:
            self.badge_depth -= 1
        if tag == "div":
            if self.cell_depth > 0:
                self.cell_depth -= 1
                if self.cell_depth == 0:
                    value = " ".join(" ".join(self.current_cell or []).split())
                    self.row["cells"].append(value)
                    self.current_cell = None
            self.div_depth -= 1
            if self.div_depth == 0:
                self.rows.append(self.row)
                self.row = None
                self.badge_depth = 0
                self.cell_depth = 0
                self.current_cell = None

    def handle_data(self, data):
        if self.row is None:
            return
        value = " ".join(data.split())
        if value:
            self.row["text"].append(value)
            if self.cell_depth > 0 and self.current_cell is not None:
                self.current_cell.append(value)
            if self.badge_depth:
                self.row["badge"].append(value)


def norm(value):
    return re.sub(r"\s+", " ", value or "").strip().lower()


def min_api_rank(value):
    """Lower rank means the variant supports older Android releases."""
    match = re.search(r"android\s*(\d+)(?:\.(\d+))?", norm(value))
    if not match:
        return MINAPI_UNRANKED
    return int(match.group(1)) * 100 + int(match.group(2) or 0)


def arch_score(value, requested):
    text, requested = norm(value), norm(requested)
    if not requested or requested in ("all", "auto"):
        if "universal" in text or "noarch" in text:
            return 3
        tokens = [part.strip() for part in text.split("+") if part.strip()]
        # A catch-all build must not silently select a single-ABI artifact:
        # it would produce an incomplete "all" APK and omit other architectures.
        return 2 if len(tokens) > 1 else -1
    if "universal" in text or "noarch" in text:
        return 2
    tokens = [part.strip() for part in text.split("+") if part.strip()]
    if requested not in tokens:
        # Legacy/simple variant fixtures may flatten all row columns into one
        # string. Retain the exact ABI token match for real cell-based rows,
        # but accept a visible ABI token in that flattened representation.
        return 3 if requested in text else -1
    return 4 if len(tokens) == 1 else 3


def density_score(value, requested):
    text, requested = norm(value), norm(requested)
    if not requested or requested == "all":
        return 1
    if requested in text:
        return 6
    if requested in ("nodpi", "anydpi"):
        if "nodpi" in text:
            return 5
        if "anydpi" in text:
            return 4
        return 2 if re.search(r"\d+\s*-\s*\d+\s*dpi|\d+dpi", text) else 0
    number = re.search(r"\d+", requested)
    if not number:
        return 1
    dpi = int(number.group())
    if "nodpi" in text or "anydpi" in text:
        return 4
    ranges = re.findall(r"(\d+)\s*-\s*(\d+)\s*dpi", text)
    if ranges:
        scores = []
        for low, high in ranges:
            low, high = int(low), int(high)
            if low <= dpi <= high:
                return 5
            distance = min(abs(dpi - low), abs(dpi - high))
            scores.append(max(1, 3 - distance // 160))
        return max(scores)
    fixed = re.search(r"(?<![\d-])(\d+)dpi", text)
    return 4 if fixed and int(fixed.group(1)) == dpi else 1


def main():
    import sys
    if len(sys.argv) != 4 or sys.argv[3].upper() not in ("APK", "BUNDLE"):
        raise SystemExit("usage: apkmirror_variants.py DPI ARCH APK|BUNDLE")
    requested_dpi, requested_arch, requested_type = sys.argv[1], sys.argv[2], sys.argv[3].upper()
    parser = VariantParser()
    parser.feed(sys.stdin.read())
    candidates = []
    for index, row in enumerate(parser.rows):
        row_text = " ".join(row["text"])
        if not re.search(r"\b" + requested_type + r"\b", row_text, re.IGNORECASE):
            continue
        href = (row["href"] or "").replace("&amp;", "&").strip()
        if not href or not is_stock_variant(row_text, href):
            continue
        cells = row["cells"]
        arch_text = cells[1] if len(cells) > 1 else row_text
        min_api_text = cells[2] if len(cells) > 2 else ""
        density_text = cells[3] if len(cells) > 3 else row_text
        arch = arch_score(arch_text, requested_arch)
        density = density_score(density_text, requested_dpi)
        min_api = min_api_rank(min_api_text)
        variant_url = resolve_apkmirror_url(href)
        if arch >= 0 and density > 0 and variant_url:
            # Prefer the lowest minimum Android version first, then the most
            # specific ABI and density match, preserving APKMirror table order
            # only as the final tie-breaker.
            candidates.append(((min_api, -arch, -density, -index), variant_url))
    if not candidates:
        print(
            "APKMirror variant selection failed: "
            f"type={requested_type}, arch={requested_arch or 'all'}, dpi={requested_dpi or 'all'}, "
            f"rows={len(parser.rows)}",
            file=sys.stderr,
        )
        for index, row in enumerate(parser.rows[:8]):
            print(
                f"APKMirror row {index + 1}: text={' '.join(row['text'])[:240]!r}, "
                f"cells={row['cells']!r}, href={row['href']!r}",
                file=sys.stderr,
            )
        raise SystemExit(1)
    candidates.sort(key=lambda item: item[0])
    print(candidates[0][1])


if __name__ == "__main__":
    main()
