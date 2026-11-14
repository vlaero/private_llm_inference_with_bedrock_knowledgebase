!/usr/bin/env bash

#

# Renders every D2 source in this directory.

#

# These diagrams are companions to the Mermaid sources in README.d/, which

# stay authoritative for README.md: D2 has no native rendering in GitHub,

# GitLab or most Markdown viewers. Use this when you want higher-quality

# output for a docs site, a PDF or a slide deck, or when you want to embed a

# rendered SVG in the README via an image link instead of a code fence.

#

#   ./render.sh          # SVG, the default

#   ./render.sh png      # PNG instead

#

# Requires the d2 CLI: https://d2lang.com/tour/install



set -euo pipefail

cd "$(dirname "$0")"



format="${1:-svg}"



if ! command -v d2 >/dev/null 2>&1; then

  echo "d2 not found on PATH. Install it from https://d2lang.com/tour/install" >&2

  exit 1

fi



shopt -s nullglob



found=0

for src in *.d2; do

  found=1

  out="${src%.d2}.${format}"

  d2 --layout=elk "$src" "$out"

  echo "rendered $out"

done



if [ "$found" -eq 0 ]; then

  echo "no .d2 files found in $(pwd)" >&2

  exit 1

fi
