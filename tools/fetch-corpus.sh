#!/bin/bash
#
# Downloads the public-domain / open-access PDF test corpus listed in
# tools/corpus.tsv into TestCorpus/ (gitignored).
#
# Idempotent: a file that already exists and is a plausible PDF is left alone.
# Pass --force to re-download everything, --verify to only re-check what is
# already on disk.
#
#   tools/fetch-corpus.sh
#   HEARSAY_CORPUS_DIR=/tmp/corpus tools/fetch-corpus.sh
#
# HearsayTests/CorpusTests.swift skips itself when the directory is absent, so
# CI never needs to run this.

set -u -o pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
manifest="$script_dir/corpus.tsv"
corpus_dir="${HEARSAY_CORPUS_DIR:-$repo_root/TestCorpus}"

force=0
verify_only=0
for arg in "$@"; do
  case "$arg" in
    --force) force=1 ;;
    --verify) verify_only=1 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

if [ ! -f "$manifest" ]; then
  echo "missing manifest: $manifest" >&2
  exit 1
fi

mkdir -p "$corpus_dir"

# A file counts as present when it exists, is non-trivial, and starts with the
# PDF magic — a truncated or HTML-error download is re-fetched.
is_pdf() {
  local path="$1"
  [ -f "$path" ] || return 1
  local size
  size=$(wc -c < "$path" | tr -d ' ')
  [ "$size" -ge 20000 ] || return 1
  [ "$(head -c 5 "$path")" = "%PDF-" ] || return 1
  return 0
}

total=0
fetched=0
skipped=0
failed=0

while IFS=$'\t' read -r url filename notes; do
  case "${url-}" in ''|'#'*) continue ;; esac
  [ -n "${filename-}" ] || continue
  total=$((total + 1))
  dest="$corpus_dir/$filename"

  if [ "$force" -eq 0 ] && is_pdf "$dest"; then
    skipped=$((skipped + 1))
    printf '  ok   %s (%s bytes)\n' "$filename" "$(wc -c < "$dest" | tr -d ' ')"
    continue
  fi

  if [ "$verify_only" -eq 1 ]; then
    failed=$((failed + 1))
    printf '  MISSING %s\n' "$filename"
    continue
  fi

  printf '  get  %s\n' "$filename"
  tmp="$dest.partial"
  # The Internet Archive throttles hard at times, so the limit is a stall
  # detector (under 1 KB/s for a minute) rather than a flat deadline.
  if curl --fail --location --silent --show-error \
          --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 1800 \
          --speed-limit 1024 --speed-time 60 \
          --user-agent 'hearsay-test-corpus/1.0' \
          --output "$tmp" "$url"; then
    if is_pdf "$tmp"; then
      mv "$tmp" "$dest"
      fetched=$((fetched + 1))
      printf '       -> %s bytes\n' "$(wc -c < "$dest" | tr -d ' ')"
    else
      rm -f "$tmp"
      failed=$((failed + 1))
      printf '  FAIL %s (not a PDF: %s)\n' "$filename" "$url" >&2
    fi
  else
    rm -f "$tmp"
    failed=$((failed + 1))
    printf '  FAIL %s (%s)\n' "$filename" "$url" >&2
  fi
done < "$manifest"

echo
printf 'corpus: %s  (%d listed, %d downloaded, %d already present, %d failed)\n' \
  "$corpus_dir" "$total" "$fetched" "$skipped" "$failed"
if command -v du >/dev/null 2>&1; then
  printf 'total size: %s\n' "$(du -sh "$corpus_dir" | cut -f1)"
fi

[ "$failed" -eq 0 ]
