#!/usr/bin/env bash
# Create a clean upload zip of this skill for the Gemini app (Customize > Skills) and
# Gemini Enterprise (Skills > Upload skill). Enforces their limits: one SKILL.md inside a
# single top-level folder named like the skill, < 100 files, < 100 MB, plain-text file
# types only, no hidden files such as .DS_Store.
# Usage: package_skill.sh [output.zip]     (default: ./gcp-nsi-atp-plus-terraform.zip)
set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME="$(basename "$SKILL_DIR")"
OUT="${1:-$PWD/$NAME.zip}"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
# Never write the zip inside the skill itself (it would be bundled into the next upload).
case "$OUT" in "$SKILL_DIR"/*) OUT="$(dirname "$SKILL_DIR")/$NAME.zip" ;; esac

command -v zip >/dev/null 2>&1 || { echo "zip not found" >&2; exit 1; }
grep -q "^name: $NAME\$" "$SKILL_DIR/SKILL.md" || { echo "SKILL.md name must equal folder name '$NAME'" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/$NAME"
# Copy only allowed, non-hidden text files.
( cd "$SKILL_DIR" && find . -type f ! -name '.*' ! -path '*/.*' ! -path '*/__pycache__/*' \
    \( -name '*.md' -o -name '*.txt' -o -name '*.sh' -o -name '*.py' -o -name '*.json' \
       -o -name '*.yaml' -o -name '*.yml' \) -print ) | while read -r f; do
  mkdir -p "$STAGE/$NAME/$(dirname "$f")"
  cp "$SKILL_DIR/$f" "$STAGE/$NAME/$f"
done

COUNT="$(find "$STAGE/$NAME" -type f | wc -l | tr -d ' ')"
SKIPPED="$(cd "$SKILL_DIR" && find . -type f ! -path '*/__pycache__/*' | wc -l | tr -d ' ')"
[ "$COUNT" -lt 100 ] || { echo "too many files ($COUNT >= 100)" >&2; exit 1; }

rm -f "$OUT"
( cd "$STAGE" && zip -qr -X "$OUT" "$NAME" )
SIZE="$(wc -c < "$OUT" | tr -d ' ')"
[ "$SIZE" -lt 104857600 ] || { echo "zip too large ($SIZE bytes)" >&2; exit 1; }
echo "Created $OUT ($COUNT files, $SIZE bytes; $((SKIPPED - COUNT)) file(s) excluded)"
