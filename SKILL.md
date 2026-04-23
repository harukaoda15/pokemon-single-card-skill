---
name: pokemon-card-single-with-bg-from-sheet
description: Collect background-included single-card images from a Google Sheet by selecting rows at rank 4 and below that include source URLs, then save one with-bg image per row with logs.
---

# Pokemon Single Card With-BG From Sheet

## Overview

Use this skill when you need **single-card images with background** (for example, PSA slab photos) from a Google Sheet that already has reference URLs.

This skill is intentionally separate from `pokemon-card-image-collector` so the existing no-bg workflow stays unchanged.

## Separation Policy

- Keep existing skill untouched.
- Keep outputs in a dedicated run folder for this skill.
- Session split is optional, but recommended for operational clarity.

## Input

- Google Sheet URL (edit URL or CSV export URL)
- Output root folder
- Optional minimum rank threshold (default: `4`)

## Selection Rules

- Parse the sheet CSV.
- Track current rank from labels such as `1st`, `2nd`, `3rd`, `4th`...
- Select only rows where rank is `>= min_rank`.
- Select only rows that contain at least one URL.
- Prefer `tcgstore.io/cards/<id>` URL when multiple URLs exist in the row.

## Output

Per run, create:

- `<sheet_slug>/` image files (one per selected row)
- `logs/targets.tsv` selected rows
- `logs/sources.tsv` source page and picked image URL
- `logs/download_log.tsv` status per row

## Command

```bash
bash /Users/uemuraharuka/CascadeProjects/pokemon-card-image-skill/single-card-with-bg-skill/scripts/collect_sheet_single_with_bg.sh \
  "https://docs.google.com/spreadsheets/d/<SHEET_ID>/edit?gid=<GID>#gid=<GID>" \
  "/absolute/path/output_root" \
  4
```

## Notes

- `tcgstore` rows use the dedicated helper that already picks `with_bg` and `no_bg` internally; this skill stores the `with_bg` side.
- Non-`tcgstore` rows use generic metadata image extraction fallback (og:image / twitter:image / direct image candidates).

## Render Profiles

Use one of the following profile names in operations/chat so everyone uses the same render behavior.

- `SNKDジャスト`
  - Intended for clean `snkrdunk` product images.
  - No card oversize before mask.
  - Mask: `591x823`, round `30px`, canvas `1000x1000`.

- `汎用+10`
  - Intended for non-snkrdunk sources that may include subtle outer white margins.
  - Enlarge card by `+10px` before applying the same mask.
  - Mask: `591x823`, round `30px`, canvas `1000x1000`.

- `汎用-10`
  - Optional conservative profile when card appears too large after generic processing.
  - Shrink card by `-10px` before applying the same mask.
  - Mask: `591x823`, round `30px`, canvas `1000x1000`.

## Naming Rules

- Output folder name: use sheet/tab-derived slug (`sheet_slug`).
- File name: card title as-is (do not add `rank` prefix).
- Because `/` is not allowed in file names on macOS, replace it with `／`.
