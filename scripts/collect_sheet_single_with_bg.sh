#!/bin/bash
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  echo "Usage: $0 <google_sheet_url_or_csv_export_url> <output_root_dir> [min_rank(default:4)]" >&2
  exit 1
fi

sheet_input="$1"
output_root="$2"
min_rank="${3:-4}"

if ! printf "%s" "$min_rank" | rg -q '^[0-9]+$'; then
  echo "min_rank must be an integer (got: $min_rank)" >&2
  exit 1
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
helper_tcgstore="$script_dir/fetch_tcgstore_bg_variants.sh"
bg_asset="$script_dir/../assets/tcgstore_bg_card.png"
if [ ! -f "$bg_asset" ]; then
  bg_asset="$script_dir/../assets/with_bg_base.png"
fi

if [ ! -x "$helper_tcgstore" ]; then
  echo "Missing executable helper: $helper_tcgstore" >&2
  exit 1
fi

resolve_export_url() {
  python3 - "$1" <<'PY'
import re
import sys
from urllib.parse import parse_qs, urlparse

raw = sys.argv[1].strip()

if '/export?format=csv' in raw:
    print(raw)
    raise SystemExit(0)

if re.fullmatch(r'[A-Za-z0-9_-]{20,}', raw):
    print(f'https://docs.google.com/spreadsheets/d/{raw}/export?format=csv')
    raise SystemExit(0)

u = urlparse(raw)
if 'docs.google.com' not in u.netloc or '/spreadsheets/d/' not in u.path:
    print(raw)
    raise SystemExit(0)

m = re.search(r'/spreadsheets/d/([A-Za-z0-9_-]+)', u.path)
if not m:
    print(raw)
    raise SystemExit(0)

sheet_id = m.group(1)
q = parse_qs(u.query)
gid = None
if 'gid' in q and q['gid']:
    gid = q['gid'][0]
if not gid and u.fragment:
    fm = re.search(r'gid=([0-9]+)', u.fragment)
    if fm:
        gid = fm.group(1)

if gid:
    print(f'https://docs.google.com/spreadsheets/d/{sheet_id}/export?format=csv&gid={gid}')
else:
    print(f'https://docs.google.com/spreadsheets/d/{sheet_id}/export?format=csv')
PY
}

is_excluded_url() {
  local u="$1"
  printf "%s" "$u" | rg -qi 'bulbapedia_wordmark|tcg_card_back|rarity_|-attack\.png|project_tcg_logo|/logo|/icon|energy|wordmark|opengraph-image|sprite|loading\.png|placeholder|spacer'
}

is_reasonable_image_size() {
  local img="$1"
  local dims
  dims=$(sips -g pixelWidth -g pixelHeight "$img" 2>/dev/null | awk '/pixelWidth:/{w=$2} /pixelHeight:/{h=$2} END{print w" "h}')
  local w h
  w=$(printf "%s" "$dims" | awk '{print $1}')
  h=$(printf "%s" "$dims" | awk '{print $2}')

  if [ -z "${w:-}" ] || [ -z "${h:-}" ]; then
    return 1
  fi

  if [ "$w" -lt 250 ] || [ "$h" -lt 250 ]; then
    return 1
  fi

  return 0
}

compose_with_bg_from_nobg() {
  local src_img="$1"
  local out_file="$2"
  local tmp_dir="$3"

  local w h
  w=$(sips -g pixelWidth "$src_img" 2>/dev/null | awk '/pixelWidth/{print $2}' || true)
  h=$(sips -g pixelHeight "$src_img" 2>/dev/null | awk '/pixelHeight/{print $2}' || true)
  [ -z "${w:-}" ] && w=0
  [ -z "${h:-}" ] && h=0
  if [ "$w" -le 0 ] || [ "$h" -le 0 ]; then
    return 1
  fi

  # 1000x1000 canvas. Use exact mask size (no oversize):
  # mask=591x823, card=591x823, centered, radius=30.
  if python3 - "$src_img" "$out_file" "$bg_asset" <<'PY'
import sys
from PIL import Image
from PIL import ImageDraw
from PIL import ImageChops

src = sys.argv[1]
out = sys.argv[2]
bg_path = sys.argv[3]
canvas = 1000
mask_w, mask_h = 591, 823
draw_w, draw_h = 591, 823
radius = 30

fg = Image.open(src).convert("RGBA")
# Trim transparent margins around card body.
alpha = fg.split()[-1]
bbox = alpha.getbbox()
if bbox:
    fg = fg.crop(bbox)

if bg_path:
    try:
        bg = Image.open(bg_path).convert("RGB").resize((canvas, canvas), Image.LANCZOS)
    except Exception:
        bg = Image.new("RGB", (canvas, canvas), (255, 255, 255))
else:
    bg = Image.new("RGB", (canvas, canvas), (255, 255, 255))

# Fit card to draw box without oversizing/cropping.
ratio = min(draw_w / fg.width, draw_h / fg.height)
nw = max(1, int(fg.width * ratio))
nh = max(1, int(fg.height * ratio))
fg = fg.resize((nw, nh), Image.LANCZOS)

mask_x = (canvas - mask_w) // 2
mask_y = (canvas - mask_h) // 2

# Center card in mask bounds.
x = mask_x + (mask_w - nw) // 2
y = mask_y + (mask_h - nh) // 2

# Rounded rectangle clip mask (only mask area is visible).
clip = Image.new("L", (canvas, canvas), 0)
draw = ImageDraw.Draw(clip)
draw.rounded_rectangle(
    [mask_x, mask_y, mask_x + mask_w, mask_y + mask_h],
    radius=radius,
    fill=255,
)

bg_rgba = bg.convert("RGBA")
layer = Image.new("RGBA", (canvas, canvas), (0, 0, 0, 0))
layer.alpha_composite(fg, (x, y))
layer_alpha = layer.split()[-1]
layer.putalpha(ImageChops.multiply(layer_alpha, clip))
bg_rgba.alpha_composite(layer)
bg_rgba.convert("RGB").save(out, "JPEG", quality=95)
PY
  then
    return 0
  fi

  return 1
}

pick_generic_with_bg() {
  local page_url="$1"
  local out_file="$2"
  local tmp_dir="$3"

  local html
  html=$(curl -fsSL --connect-timeout 8 --max-time 15 "$page_url" 2>/dev/null || true)
  if [ -z "$html" ]; then
    return 1
  fi

  local candidates
  candidates=$(
    {
      printf "%s" "$html" | rg -o 'property="og:image" content="[^"]+"' | sed -E 's/^property="og:image" content="//; s/"$//' || true
      printf "%s" "$html" | rg -o 'name="twitter:image" content="[^"]+"' | sed -E 's/^name="twitter:image" content="//; s/"$//' || true
      printf "%s" "$html" | rg -o 'https://[^" ]+\.(jpg|jpeg|png|webp)(\?[^" ]+)?' || true
    } | sort -u
  )

  if [ -z "${candidates:-}" ]; then
    return 1
  fi

  local best_tmp=""
  local best_url=""
  local best_score=-999999

  local idx=0
  while IFS= read -r img; do
    [ -z "${img:-}" ] && continue
    if is_excluded_url "$img"; then
      continue
    fi

    idx=$((idx + 1))
    local tmp="$tmp_dir/.generic_${idx}"
    if ! curl -fsSL --connect-timeout 8 --max-time 15 "$img" -o "$tmp" 2>/dev/null; then
      rm -f "$tmp"
      continue
    fi

    if ! is_reasonable_image_size "$tmp"; then
      rm -f "$tmp"
      continue
    fi

    local w h
    w=$(sips -g pixelWidth "$tmp" 2>/dev/null | awk '/pixelWidth/{print $2}' || true)
    h=$(sips -g pixelHeight "$tmp" 2>/dev/null | awk '/pixelHeight/{print $2}' || true)
    [ -z "${w:-}" ] && w=0
    [ -z "${h:-}" ] && h=0

    local score
    score=$(awk -v w="$w" -v h="$h" -v u="$img" 'BEGIN{
      if (w <= 0 || h <= 0) { print -999999; exit }
      s = 0
      r = h / w
      sq = (w > h ? w - h : h - w)
      area = w * h

      if (h >= w) s += 20000; else s += 5000
      if (r >= 1.20 && r <= 1.75) s += 18000
      if (r >= 0.95 && r <= 1.05) s += 12000
      s += (20000 - sq)
      s += int(area / 5000)

      if (u ~ /(pokemon|card|psa|grading|slab)/) s += 6000
      if (u ~ /upload_bg_removed/) s -= 12000
      if (u ~ /(logo|icon|wordmark|sprite)/) s -= 25000
      print s
    }')

    if awk -v s="$score" -v best="$best_score" 'BEGIN{exit !(s>best)}'; then
      [ -n "$best_tmp" ] && rm -f "$best_tmp"
      best_score="$score"
      best_tmp="$tmp"
      best_url="$img"
    else
      rm -f "$tmp"
    fi
  done <<< "$candidates"

  if [ -z "$best_tmp" ] || [ ! -f "$best_tmp" ]; then
    return 1
  fi

  # Always standardize to the same with_bg style.
  if ! compose_with_bg_from_nobg "$best_tmp" "$out_file" "$tmp_dir"; then
    if ! sips -s format jpeg "$best_tmp" --out "$out_file" >/dev/null 2>&1; then
      mv "$best_tmp" "$out_file"
    fi
  fi
  rm -f "$best_tmp" 2>/dev/null || true

  echo "$best_url"
  return 0
}

pick_snkrdunk_product_image() {
  local page_url="$1"
  local out_file="$2"
  local tmp_dir="$3"

  local apparel_id
  apparel_id="$(printf "%s" "$page_url" | sed -nE 's#^https?://snkrdunk\.com/apparels/([0-9]+).*$#\1#p')"
  if [ -z "${apparel_id:-}" ]; then
    return 1
  fi

  local detail_json
  detail_json="$(curl -fsSL --connect-timeout 8 --max-time 15 "https://snkrdunk.com/v1/apparels/${apparel_id}" 2>/dev/null || true)"
  if [ -z "${detail_json:-}" ]; then
    return 1
  fi

  local best_img
  best_img="$(printf "%s" "$detail_json" | jq -r '.primaryMedia.imageUrl // .primaryDistributionMedia.imageUrl // .medias[0].imageUrl // empty' 2>/dev/null || true)"
  if [ -z "${best_img:-}" ]; then
    return 1
  fi
  # Never use user-posted listing images.
  if printf "%s" "$best_img" | rg -q 'apparel_used_listings'; then
    return 1
  fi

  local tmp="$tmp_dir/.snkr_ranking_${apparel_id}"
  if ! curl -fsSL --connect-timeout 8 --max-time 15 "$best_img" -o "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi

  # Always standardize to the same with_bg style.
  if ! compose_with_bg_from_nobg "$tmp" "$out_file" "$tmp_dir"; then
    if ! sips -s format jpeg "$tmp" --out "$out_file" >/dev/null 2>&1; then
      mv "$tmp" "$out_file"
    fi
  fi
  rm -f "$tmp" 2>/dev/null || true

  printf "%s\n" "$best_img"
  return 0
}

pick_snkrdunk_with_bg_by_name() {
  local card_name="$1"
  local out_file="$2"
  local tmp_dir="$3"

  local query
  query="$(python3 - "$card_name" <<'PY'
import re
import sys

name = (sys.argv[1] or "").strip()
name = name.split(" / ")[0].strip()
name = re.sub(r'^\[Condition[^\]]*\]\s*', '', name, flags=re.IGNORECASE)
name = re.sub(r'^〔状態[^〕]*〕\s*', '', name)
# Remove print-variant noise that hurts snkrdunk search hit rate.
name = re.sub(r'\((?:normal|rr|r|sr|ur|ar|chr|csr)\s*print\)', ' ', name, flags=re.IGNORECASE)
name = re.sub(r'\b(?:normal|rr|r|sr|ur|ar|chr|csr)\s*print\b', ' ', name, flags=re.IGNORECASE)
name = re.sub(r'[【】\[\]\{\}\(\)]', ' ', name)
name = re.sub(r'\s+', ' ', name).strip()
print(name)
PY
)"

  if [ -z "$query" ]; then
    return 1
  fi

  local encoded_query
  encoded_query="$(python3 - "$query" <<'PY'
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1]))
PY
)"

  local search_url="https://snkrdunk.com/search?keyword=${encoded_query}"
  local search_html
  search_html="$(curl -fsSL --connect-timeout 8 --max-time 15 "$search_url" 2>/dev/null || true)"
  if [ -z "$search_html" ]; then
    return 1
  fi

  local top_url
  top_url="$(printf "%s" "$search_html" | rg -o 'https://snkrdunk.com/apparels/[0-9]+' | awk '!seen[$0]++' | head -n 1)"
  if [ -z "${top_url:-}" ]; then
    return 1
  fi

  local resolved
  resolved="$(pick_snkrdunk_product_image "$top_url" "$out_file" "$tmp_dir" || true)"
  if [ -n "${resolved:-}" ] && [ -f "$out_file" ]; then
    printf "%s\n" "$top_url"
    return 0
  fi
  return 1
}

export_url="$(resolve_export_url "$sheet_input")"
tmp_csv="$(mktemp /tmp/sheet_single_with_bg.XXXXXX.csv)"
if ! curl -fsSL "$export_url" -o "$tmp_csv"; then
  echo "Failed to download sheet csv: $export_url" >&2
  rm -f "$tmp_csv" 2>/dev/null || true
  exit 1
fi

if [ ! -s "$tmp_csv" ]; then
  echo "Downloaded csv is empty: $tmp_csv" >&2
  rm -f "$tmp_csv" 2>/dev/null || true
  exit 1
fi

sheet_slug="$(python3 - "$tmp_csv" <<'PY'
import csv
import re
import sys

name = 'sheet_single_with_bg'
with open(sys.argv[1], 'r', encoding='utf-8-sig', newline='') as f:
    rows = list(csv.reader(f))

if rows:
    # Prefer explicit sheet-name row such as: Oripa_name, Pikachu_18
    for r in rows[:20]:
        first = (r[0] if len(r) > 0 else '').strip()
        second = (r[1] if len(r) > 1 else '').strip()
        if re.search(r'(?i)^oripa_?name$', first) and second:
            # User-facing folder should be the actual sheet/tab name value.
            name = second
            break
    else:
        vals = [(c or '').strip() for c in rows[0] if (c or '').strip()]
        if vals:
            if len(vals) >= 2:
                head = re.sub(r'(?i)_?name$', '', vals[0]).strip(' _-')
                tail = vals[1]
                if head:
                    name = f'{head}_{tail}'
                else:
                    name = tail
            else:
                name = vals[0]

slug = re.sub(r'[^A-Za-z0-9]+', '_', name).strip('_').lower()
print(slug or 'sheet_single_with_bg')
PY
)"

run_id="$(date +%Y%m%d_%H%M%S)"
run_dir="$output_root/${sheet_slug}_${run_id}"
input_dir="$run_dir/input"
logs_dir="$run_dir/logs"
output_images_dir="$run_dir/${sheet_slug}"
tmp_dir="$run_dir/tmp"
mkdir -p "$input_dir" "$logs_dir" "$output_images_dir" "$tmp_dir"
csv_path="$input_dir/sheet.csv"
cp -f "$tmp_csv" "$csv_path"
rm -f "$tmp_csv" 2>/dev/null || true

targets_tsv="$logs_dir/targets.tsv"
python3 - "$csv_path" "$targets_tsv" "$min_rank" <<'PY'
import csv
import re
import sys

csv_path = sys.argv[1]
out_tsv = sys.argv[2]
min_rank = int(sys.argv[3])

def parse_rank(value: str):
    v = (value or '').strip()
    if not v:
        return None
    m = re.search(r'(\d+)\s*(st|nd|rd|th|位)?\s*$', v, re.IGNORECASE)
    if not m:
        return None
    n = int(m.group(1))
    suffix = (m.group(2) or '').lower()
    # Treat ordinal labels as rank. Also allow small plain integers for sheets
    # that encode rank as 4, 5, 6... (but not large coin values like 279).
    if suffix or '位' in v:
        return n
    if v.isdigit() and 1 <= n <= 20:
        return n
    return None

rows = []
with open(csv_path, 'r', encoding='utf-8-sig', newline='') as f:
    rows = list(csv.reader(f))

if not rows:
    with open(out_tsv, 'w', encoding='utf-8') as wf:
        wf.write('row_no\trank\tcard_name\tpage_url\tsource_type\n')
    raise SystemExit(0)

header_row = None
card_name_idx = None
for i, row in enumerate(rows):
    for j, c in enumerate(row):
        if (c or '').strip().lower() == 'card name':
            header_row = i
            card_name_idx = j
            break
    if card_name_idx is not None:
        break

if header_row is None:
    header_row = 0

seen = set()
current_rank = None

with open(out_tsv, 'w', encoding='utf-8') as wf:
    wf.write('row_no\trank\tcard_name\tpage_url\tsource_type\n')

    for i, row in enumerate(rows[header_row + 1:], start=header_row + 2):
        rank_candidate = None
        for idx in range(min(2, len(row))):
            r = parse_rank(row[idx])
            if r is not None:
                rank_candidate = r
                break
        if rank_candidate is not None:
            current_rank = rank_candidate

        if current_rank is None or current_rank < min_rank:
            continue

        card_name = ''
        if card_name_idx is not None and card_name_idx < len(row):
            card_name = (row[card_name_idx] or '').strip()
        if not card_name:
            continue

        # Skip obvious non-single entries.
        if re.search(r'\bpack\b', card_name, re.IGNORECASE):
            continue
        # Rule: this skill is for 4th single cards only, never for PSA/graded cards.
        if re.search(r'\b(psa|bgs|cgc|sgc|ars)\b|鑑定', card_name, re.IGNORECASE):
            continue

        urls = []
        for cell in row:
            cell = cell or ''
            urls.extend(re.findall(r'https?://[^\s,\"]+', cell))

        # Column P (16th column, index 15): manual fallback URL from other platforms.
        p_url = ''
        if len(row) > 15:
            p_cell = row[15] or ''
            p_urls = re.findall(r'https?://[^\s,\"]+', p_cell)
            if p_urls:
                p_url = p_urls[0]

        # Single-card mode URL priority:
        # 1) explicit Snkrdunk URL
        # 2) explicit URL in column P (other platforms)
        # 3) explicit Cardrush URL
        snkrdunk_url = ''
        for u in urls:
            m = re.search(r'https?://snkrdunk\.com/apparels/(\d+)', u)
            if m:
                # Canonical snkrdunk URL only (no /used/... paths).
                snkrdunk_url = f'https://snkrdunk.com/apparels/{m.group(1)}'
                break

        cardrush_url = ''
        for u in urls:
            if 'cardrush-pokemon.jp/product/' in u:
                cardrush_url = u
                break

        url = snkrdunk_url or p_url or cardrush_url
        # Strict mode: only process rows that already have URL in the sheet.
        if not url:
            continue

        key = (current_rank, (url or card_name))
        if key in seen:
            continue
        seen.add(key)

        source_type = 'generic'

        wf.write(f'{i}\t{current_rank}\t{card_name}\t{url}\t{source_type}\n')
PY

sources_tsv="$logs_dir/sources.tsv"
download_log_tsv="$logs_dir/download_log.tsv"
: > "$sources_tsv"
: > "$download_log_tsv"

picked=0
ok_count=0

while IFS=$'\t' read -r row_no rank card_name page_url source_type; do
  if [ "$row_no" = "row_no" ]; then
    continue
  fi

  picked=$((picked + 1))

  clean_name="$(printf "%s" "$card_name" | sed -E 's/[\\:*?"<>|]/ /g; s#/#／#g; s/[[:space:]]+/ /g; s/^ +| +$//g')"
  clean_name="$(printf "%s" "$clean_name" | sed -E 's/[[:space:]／]+$//')"
  if [ -z "$clean_name" ]; then
    clean_name="card_${row_no}"
  fi

  out_file="$output_images_dir/${clean_name}.jpg"
  if [ -e "$out_file" ]; then
    dup=2
    while [ -e "$output_images_dir/${clean_name} (${dup}).jpg" ]; do
      dup=$((dup + 1))
    done
    out_file="$output_images_dir/${clean_name} (${dup}).jpg"
  fi

  if [ "$source_type" = "tcgstore" ]; then
    helper_out="$($helper_tcgstore "$page_url" "$tmp_dir" 2>/dev/null || true)"
    picked_with_bg="$(printf "%s" "$helper_out" | sed -nE 's/^saved_with_bg=(.*)$/\1/p')"

    if [ -n "$picked_with_bg" ] && [ -f "$picked_with_bg" ]; then
      cp -f "$picked_with_bg" "$out_file"
      echo -e "$rank\t$card_name\t$page_url\t$picked_with_bg\t$out_file\ttcgstore_helper" >> "$sources_tsv"
      echo -e "$rank\t$card_name\t$page_url\tOK" >> "$download_log_tsv"
      ok_count=$((ok_count + 1))
    else
      echo -e "$rank\t$card_name\t$page_url\tNO_WITH_BG_IMAGE" >> "$download_log_tsv"
    fi
    continue
  fi

  if [ -n "${page_url:-}" ] && printf "%s" "$page_url" | rg -q 'snkrdunk\.com/apparels/[0-9]+'; then
    snkrdunk_img="$(pick_snkrdunk_product_image "$page_url" "$out_file" "$tmp_dir" || true)"
    if [ -n "${snkrdunk_img:-}" ] && [ -f "$out_file" ]; then
      echo -e "$rank\t$card_name\t$page_url\t$snkrdunk_img\t$out_file\tsnkrdunk_product" >> "$sources_tsv"
      echo -e "$rank\t$card_name\t$page_url\tOK" >> "$download_log_tsv"
      ok_count=$((ok_count + 1))
      continue
    fi
  fi

  if [ -n "${page_url:-}" ]; then
    generic_url="$(pick_generic_with_bg "$page_url" "$out_file" "$tmp_dir" || true)"
    if [ -n "$generic_url" ] && [ -f "$out_file" ]; then
      echo -e "$rank\t$card_name\t$page_url\t$generic_url\t$out_file\tgeneric_meta" >> "$sources_tsv"
      echo -e "$rank\t$card_name\t$page_url\tOK" >> "$download_log_tsv"
      ok_count=$((ok_count + 1))
      continue
    fi
  fi

  echo -e "$rank\t$card_name\t$page_url\tNO_VALID_WITH_BG_IMAGE" >> "$download_log_tsv"
  rm -f "$out_file" 2>/dev/null || true
done < "$targets_tsv"

rm -rf "$tmp_dir"

latest_link="$output_root/${sheet_slug}_latest"
ln -sfn "$run_dir" "$latest_link"

echo "run_dir=$run_dir"
echo "sheet_slug=$sheet_slug"
echo "latest_link=$latest_link"
echo "output_images_dir=$output_images_dir"
echo "targets_tsv=$targets_tsv"
echo "sources_tsv=$sources_tsv"
echo "download_log_tsv=$download_log_tsv"
echo "picked_rows=$picked"
echo "ok_count=$ok_count"
