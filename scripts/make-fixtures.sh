#!/usr/bin/env bash
# Synthetic audio for local codec tests. Keep existing local speech fixtures intact.
set -euo pipefail
cd "$(dirname "$0")/.."
dest=server/tests/fixtures
mkdir -p "$dest" ios/Limitlesser/Resources ios/LimitlesserTests/Fixtures

tone() {
  if [[ ! -e "$dest/$3" ]]; then
    ffmpeg -nostdin -loglevel error -n -f lavfi -i "sine=frequency=$1:duration=$2" \
      -ar 16000 -ac 1 "$dest/$3"
  fi
}
for seconds in 10 60; do
  tone 440 "$seconds" "de-${seconds}s.mp3"
  tone 660 "$seconds" "en-${seconds}s.mp3"
done
tone 550 120 mixed-120s.mp3
for seconds in 10 120; do
  file="de-${seconds}s.m4a"
  tone 440 "$seconds" "$file"
  cp -n "$dest/$file" ios/Limitlesser/Resources/
done
cp -n "$dest/de-10s.m4a" ios/LimitlesserTests/Fixtures/
