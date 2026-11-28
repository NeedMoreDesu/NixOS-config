#!/usr/bin/env bash
set -euo pipefail

# Uncensored Inkling 2 Mini "Unbound" v3 GGUFs (nokeepai). Same inkling2_loop
# layout as the original model, so it runs on the pinned Unsloth build.
# Revision is pinned; every file is sha256-checked before it is moved into
# place. Text-only by default; --vision adds the projector.
rev="accd51aadc5aaef0d16f9a3e5d71f0b5dab02e9d"
base="https://huggingface.co/nokeepai/Inkling-2-Mini-Unbound-GGUF/resolve/$rev"

vision=false
while (($#)); do
  case "$1" in
    --vision) vision=true ;;
    -h | --help)
      echo "usage: fetch-inkling-unbound [--vision] [DIR]"
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "fetch-inkling-unbound: unknown option: $1" >&2
      exit 2
      ;;
    *) break ;;
  esac
  shift
done

dir="${1:-$HOME/models/inkling-2-mini-unbound}"
mkdir -p "$dir"

fetch() {
  local name="$1" sha="$2"
  if [[ -f "$dir/$name" ]] && echo "$sha  $dir/$name" | sha256sum -c --status; then
    echo "ok: $name"
    return
  fi
  echo "fetching: $name"
  curl -fL --retry 5 --retry-delay 2 -C - -o "$dir/$name.part" "$base/$name"
  echo "$sha  $dir/$name.part" | sha256sum -c -
  mv "$dir/$name.part" "$dir/$name"
}

fetch Inkling-2-Mini-Unbound-v3-Q4_K_M.gguf \
  62a9b083b6a2ed71576b8d3c7969e7fe980900a3d1cf12058adba69fbb878977

if $vision; then
  fetch mmproj-Inkling-2-Mini-BF16.gguf \
    e914997fe07fb2066bfdce855ec7275c15bc2b624e5423149f1027839593d9cb
fi
