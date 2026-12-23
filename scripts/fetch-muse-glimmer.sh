#!/usr/bin/env bash
set -euo pipefail

# Muse-Glimmer-1.5-30B (uncensored) — IQ3_S_RCO, the most accurate of the
# sub-11 GB quants (~90% top-1 agreement with BF16). Text-only for now: the
# repo's F16 mmproj declares projector type "muse-glimmer-1.5", which needs
# llama.cpp >= b4db4ebf88 (Glimmer 1.5 vision, 2026-12-18) — no release
# carries it yet — so it is not fetched. See plans/muse-glimmer.md
# (docs/muse-glimmer.md once landed).

dir="${1:-$HOME/models/muse-glimmer-1.5-30b}"
base="https://huggingface.co/AtomicChat/Muse-Glimmer-1.5-30B-Uncensored-GGUF/resolve/e7a89419e5ef0e888720dd2eca9c7e76fdbfb9a2"

mkdir -p "$dir"

fetch() {
  local name="$1" sha="$2"
  if [[ -f "$dir/$name" ]] && echo "$sha  $dir/$name" | sha256sum -c --status; then
    echo "ok: $name"
    return
  fi
  echo "fetching: $name"
  curl -fL --retry 5 --retry-delay 2 -o "$dir/$name.part" "$base/$name"
  echo "$sha  $dir/$name.part" | sha256sum -c -
  mv "$dir/$name.part" "$dir/$name"
}

fetch Muse-Glimmer-1.5-30B-Uncensored-RCO-10650M-IQ3_S_RCO.gguf \
  4f6695bf45e374ca2115ba8c8c2989314474f6d72f16bd2af273a53f2ddf69f8