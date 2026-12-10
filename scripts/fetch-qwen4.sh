#!/usr/bin/env bash
set -euo pipefail

# Qwen4-35B-A3B IQ4R-V4 for the Radiance engine (see pkgs/radiance.nix and
# plans/radiance-qwen4.md). One self-contained .rad container: weights,
# tokenizer, chat template, MTP drafter and the 19 GiB PLE n-gram table.
# Revision and sha256 are pinned; the file is checked before it is moved into
# place. 39.27 GiB, so refuse to start without room for the download plus one
# copy in flight.
rev="f661a889666224e7e02f352e8ccfa09fbb337a5a"
base="https://huggingface.co/davetha/Qwen4-35B-A3B-Radiance-IQ4R-V4/resolve/$rev"

name="qwen4-35b-a3b-iq4r-v4.rad"
sha="3e76979973a51a92bbe39a61369cee6d894073d73636d90eeea693e4591f70f5"
bytes=42733756416

dir="${1:-$HOME/models/qwen4-35b-a3b}"
mkdir -p "$dir"

if [[ -f $dir/$name ]] && echo "$sha  $dir/$name" | sha256sum -c --status; then
  echo "ok: $name"
  exit 0
fi

need=45
avail=$(df -BG --output=avail "$dir" | tail -1 | tr -dc 0-9)
if (( avail < need )); then
  echo "fetch-qwen4: need ~$need GiB free in $dir, have ${avail} GiB" >&2
  exit 1
fi

echo "fetching: $name (39.8 GiB)"
curl -fL --retry 5 --retry-delay 2 -C - -o "$dir/$name.part" "$base/$name"
echo "$sha  $dir/$name.part" | sha256sum -c -
mv "$dir/$name.part" "$dir/$name"
echo "ok: $dir/$name"
