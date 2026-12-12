#!/usr/bin/env python3
"""Select APKMirror variants from their semantic labels, ABI and density."""
from html.parser import HTMLParser
import re
from urllib.parse import urljoin

BASE = "https://www.apkmirror.com"


class VariantParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.rows, self.row = [], None
        self.div_depth = 0
        self.badge_depth = 0

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        classes = set((attrs.get("class") or "").split())
        if tag == "div" and "table-row" in classes and self.row is None:
            self.row = {"text": [], "badge": [], "href": ""}
            self.div_depth = 1
            return
        if self.row is None:
            return
        if tag == "div":
            self.div_depth += 1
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
            self.div_depth -= 1
            if self.div_depth == 0:
                self.rows.append(self.row)
                self.row = None
                self.badge_depth = 0

    def handle_data(self, data):
        if self.row is None:
            return
        value = " ".join(data.split())
        if value:
            self.row["text"].append(value)
            if self.badge_depth:
                self.row["badge"].append(value)


def norm(value):
    return re.sub(r"\s+", " ", value or "").strip().lower()


def arch_score(text, requested):
    text, requested = norm(text), norm(requested)
    if not requested or requested == "all":
        return 2 if "universal" in text or "noarch" in text else 1
    if requested in text:
        return 4
    if requested == "arm64-v8a" and "arm64-v8a + armeabi-v7a" in text:
        return 3
    if "universal" in text or "noarch" in text:
        return 2
    return -1


def density_score(text, requested):
    text, requested = norm(text), norm(requested)
    if not requested or requested == "all":
        return 1
    if requested in text:
        return 6
    if requested in ("nodpi", "anydpi"):
        if "nodpi" in text:
            return 5
        if "anydpi" in text:
            return 4
        # A split bundle can be the only available option even without a nodpi row.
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
        # Some APKMirror responses move the badge class or wrap its label in
        # extra spans. The variant row's visible text is the stable signal.
        if not re.search(r"\\b" + requested_type + r"\\b", row_text, re.IGNORECASE):
            continue
        href = (row["href"] or "").replace("&amp;", "&").strip()
        if not href:
            continue
        text = row_text
        a, d = arch_score(text, requested_arch), density_score(text, requested_dpi)
        if a >= 0 and d > 0:
            candidates.append(((a, d, -index), urljoin(BASE, href)))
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
                f"href={row['href']!r}",
                file=sys.stderr,
            )
        raise SystemExit(1)
    candidates.sort(key=lambda item: item[0], reverse=True)
    print(candidates[0][1])


if __name__ == "__main__":
    main()
