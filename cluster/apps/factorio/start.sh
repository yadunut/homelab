#!/bin/bash
set -euo pipefail

# Use the headless binary directly so the image never starts RCON.
cd /factorio
mkdir -p saves mods
sed 's|^write-data=.*|write-data=/factorio|' /opt/factorio/config/config.ini > config.ini
/docker-dlc.sh

factorio=(/opt/factorio/bin/x64/factorio --config /factorio/config.ini --mod-directory /factorio/mods)
if ! compgen -G 'saves/*.zip' >/dev/null; then
  # Only publish a complete world to the save directory.
  "${factorio[@]}" --create /factorio/new-world.zip
  mv new-world.zip saves/penguin.zip
fi

exec "${factorio[@]}" --start-server-load-latest \
  --server-settings /etc/factorio/server-settings.json \
  --bind 127.0.0.1:34197
