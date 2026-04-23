#!/usr/bin/env python3
import csv
import re
import sys
import urllib.parse
import urllib.request


def parse_rank(value: str):
    v = (value or "").strip()
    if not v:
        return None
    m = re.search(r"(\d+)\s*(st|nd|rd|th|位)?\s*$", v, re.IGNORECASE)
    if not m:
        return None
    n = int(m.group(1))
    suffix = (m.group(2) or "").lower()
    if suffix or "位" in v:
        return n
    if v.isdigit() and 1 <= n <= 20:
        return n
    return None


def fetch_text(url: str, timeout=20) -> str:
    req = urllib.request.Request(
        url,
        headers={
            "User-Agent": "Mozilla/5.0",
        },
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode("utf-8", errors="ignore")


def make_query(card_name: str) -> str:
    q = card_name.split(" / ")[0].strip()
    q = re.sub(r"^\[Condition[^\]]*\]\s*", "", q, flags=re.IGNORECASE)
    q = re.sub(r"^〔状態[^〕]*〕\s*", "", q)
    q = re.sub(r"[【】\[\]\{\}\(\)]", " ", q)
    q = re.sub(r"\s+", " ", q).strip()
    return q


def extract_targets(rows, min_rank=4):
    header_row = 0
    card_name_idx = None
    for i, row in enumerate(rows):
        for j, c in enumerate(row):
            if (c or "").strip().lower() == "card name":
                header_row = i
                card_name_idx = j
                break
        if card_name_idx is not None:
            break

    current_rank = None
    out = []
    seen = set()
    for row in rows[header_row + 1 :]:
        rank_candidate = None
        for idx in range(min(2, len(row))):
            r = parse_rank(row[idx])
            if r is not None:
                rank_candidate = r
                break
        if rank_candidate is not None:
            current_rank = rank_candidate
        if current_rank != min_rank:
            continue

        card_name = ""
        if card_name_idx is not None and card_name_idx < len(row):
            card_name = (row[card_name_idx] or "").strip()
        if not card_name:
            continue
        if re.search(r"\bpack\b", card_name, re.IGNORECASE):
            continue

        urls = []
        for cell in row:
            urls.extend(re.findall(r'https?://[^\s,"]+', cell or ""))
        cardrush = next((u for u in urls if "cardrush-pokemon.jp/product/" in u), "")
        if not cardrush:
            continue

        key = (card_name, cardrush)
        if key in seen:
            continue
        seen.add(key)
        out.append((card_name, cardrush))
    return out


def main():
    if len(sys.argv) != 3:
        print("Usage: generate_snkrdunk_candidates.py <sheet_csv_url_or_path> <output_tsv>", file=sys.stderr)
        sys.exit(1)

    src = sys.argv[1]
    out_tsv = sys.argv[2]

    if src.startswith("http://") or src.startswith("https://") or src.startswith("file://"):
        csv_text = fetch_text(src)
        rows = list(csv.reader(csv_text.splitlines()))
    else:
        with open(src, "r", encoding="utf-8-sig", newline="") as f:
            rows = list(csv.reader(f))

    targets = extract_targets(rows, min_rank=4)
    with open(out_tsv, "w", encoding="utf-8", newline="") as f:
        w = csv.writer(f, delimiter="\t")
        w.writerow(["card_name", "cardrush_url", "query", "candidate1", "candidate2", "candidate3"])
        for card_name, cardrush in targets:
            q = make_query(card_name)
            q_url = "https://snkrdunk.com/search?keyword=" + urllib.parse.quote(q)
            cand = []
            try:
                html = fetch_text(q_url)
                for u in re.findall(r"https://snkrdunk.com/apparels/[0-9]+", html):
                    if u not in cand:
                        cand.append(u)
                    if len(cand) >= 3:
                        break
            except Exception:
                pass
            while len(cand) < 3:
                cand.append("")
            w.writerow([card_name, cardrush, q, cand[0], cand[1], cand[2]])

    print(out_tsv)


if __name__ == "__main__":
    main()

