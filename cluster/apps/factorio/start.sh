#!/bin/bash
set -euo pipefail
umask 077

# Keep the token and password out of command arguments and save backups.
jq -e --rawfile username /run/credentials/username \
      --rawfile token /run/credentials/token \
      --rawfile game_password /run/credentials/game_password '
  if all($username, $token, $game_password; test("\\S") and (test("[\\r\\n]") | not))
  then . + { $username, $token, $game_password }
  else error("Factorio credentials must be nonempty single lines")
  end
' /etc/factorio/server-settings.json > /run/factorio/server-settings.json

# Launch the binary directly to keep RCON disabled.
cd /factorio
mkdir -p mods
sed 's|^write-data=.*|write-data=/factorio|' /opt/factorio/config/config.ini > config.ini
/docker-dlc.sh

factorio=(/opt/factorio/bin/x64/factorio --config /factorio/config.ini --mod-directory /factorio/mods)
if ! compgen -G 'saves/*.zip' >/dev/null; then
  # Only publish a complete world to the save directory.
  mkdir -p saves/.creating
  "${factorio[@]}" --create /factorio/saves/.creating/penguin.zip
  mv saves/.creating/penguin.zip saves/penguin.zip
fi

exec "${factorio[@]}" --start-server-load-latest \
  --server-settings /run/factorio/server-settings.json \
  --bind 0.0.0.0:34197
