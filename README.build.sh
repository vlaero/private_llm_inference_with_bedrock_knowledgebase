#!/usr/bin/env bash
#
# Assembles README.md from the parts in README.d/.
#
# Why parts at all: the Mermaid diagrams need triple-backtick fences to be
# recognised by every renderer, and backtick fences embedded in a generated
# file are exactly what kept corrupting earlier single-file attempts. Storing
# the Mermaid source as .mmd files (bare, no fences) and emitting the fences
# here removes the ambiguity instead of escaping around it.
#
# Ordering is lexicographic, hence the numeric filename prefixes.

set -euo pipefail
cd "$(dirname "$0")"

out=README.md
: > "$out"

shopt -s nullglob

for part in README.d/*; do
  case "$part" in
    *.mmd)
      printf '\n```mermaid\n' >> "$out"
      cat "$part" >> "$out"
      printf '```\n\n' >> "$out"
      ;;
    *.md)
      cat "$part" >> "$out"
      printf '\n' >> "$out"
      ;;
    *)
      echo "skipping unrecognised part: $part" >&2
      ;;
  esac
done

echo "wrote $out from $(ls README.d | wc -l) parts"
