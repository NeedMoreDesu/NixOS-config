#!/usr/bin/env bash
set -euo pipefail

# Muse-Glimmer-1.5-30B (uncensored) — IQ3_S_RCO, the most accurate of the
# sub-11 GB quants (~90% top-1 agreement with BF16). The 3.85 GB F16 mmproj
# is fetched too but kept in RAM (--no-mmproj-offload): it does not fit in
# VRAM alongside the 9.92 GiB of weights. See plans/muse-glimmer.md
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
fetch mmproj-Muse-Glimmer-1.5-30B-Uncensored-F16.gguf \
  c59b3318db3e93dda9c60a651b4fcbff81451540946b5ee46ea1dfe1a8d146c7