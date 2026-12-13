#!/bin/sh
set -eu
cd /models

cache_gguf() {
  file=$1
  url=$2
  sha=$3
  if [ -f "$file" ] && echo "$sha  $file" | sha256sum -c -; then
    return 0
  fi
  echo "Fetching $file"
  if [ ! -f "$file.partial" ] || ! echo "$sha  $file.partial" | sha256sum -c - >/dev/null 2>&1; then
    curl --fail --silent --show-error --location --proto '=https' \
      --retry 5 --retry-delay 10 --connect-timeout 30 --speed-time 120 --speed-limit 1024 \
      --continue-at - --output "$file.partial" "$url"
  fi
  echo "$sha  $file.partial" | sha256sum -c - || {
    rm -f "$file.partial"
    exit 1
  }
  mv "$file.partial" "$file"
}

cache_gguf loyal-6gb.gguf \
  https://huggingface.co/LoyalAI/loyal-6gb/resolve/0508997ee518ecf7372cddf59200c83a694ab27f/loyal-6gb.gguf \
  fd6c4ab8bad7bd626b70c14fe139818b2501c54ced96130672afc01aed8ec079
cache_gguf Qwen3.8-27B-DFlash2-Q8_0.gguf \
  https://huggingface.co/incoai/Qwen3.8-27B-DFlash2-GGUF/resolve/144eb06583b4fb0b6e54bc814b16a206a240f4d2/Qwen3.8-27B-DFlash2-Q8_0.gguf \
  651a1b2930c9825080480f79cf38057e681c9b175d580a357c14f67cf77ccf49
