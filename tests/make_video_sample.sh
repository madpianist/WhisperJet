#!/usr/bin/env bash
# Turn a synthetic sample from tests/make_sample.sh into a video, for testing video input
# and the app's review window.
#
#   tests/make_video_sample.sh [name] [ext]
#
# Defaults: test_audio/conversacion.mp3 -> test_audio/conversacion.mp4. Other containers
# work too (ext mkv or webm, which the app's player cannot open directly).
# The picture shows a seconds counter and, from test_audio/<name>.truth.tsv, who really
# speaks when, so the subtitles under the video can be checked against the truth by eye.
set -euo pipefail
cd "$(dirname "$0")/.."

NAME=${1:-conversacion}
EXT=${2:-mp4}
SRC=test_audio/$NAME.mp3
TRUTH=test_audio/$NAME.truth.tsv
[[ -f "$SRC" && -f "$TRUTH" ]] || { echo "run tests/make_sample.sh first ($SRC, $TRUTH)"; exit 1; }
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Picture: the waveform (so speech is visible), ffmpeg's test pattern with its seconds
# counter in the corner, and one box per speaker that lights up while the truth file
# says that speaker talks (left to right in order of first appearance). Only built-in
# filters, since Homebrew's ffmpeg has no drawtext.
colors=(0x4f8ef7 0xf7a44f 0x5fd38a 0xb07cf2 0xf26fa8 0x45c7c7)
speakers=()
filters="[1:a]showwaves=s=960x220:mode=cline:colors=0xc8d6e5[w];[0:v][w]overlay=0:300[bg];"
filters+="testsrc=size=240x180:rate=25[clock];[bg][clock]overlay=W-w-20:20"
while IFS=$'\t' read -r start end spk _; do
  [[ "$start" == start ]] && continue
  slot=-1
  for i in "${!speakers[@]}"; do [[ "${speakers[$i]}" == "$spk" ]] && slot=$i; done
  if ((slot < 0)); then speakers+=("$spk"); slot=$((${#speakers[@]} - 1)); fi
  filters+=",drawbox=x=$((20 + slot * 110)):y=40:w=90:h=140:color=${colors[$((slot % 6))]}:t=fill"
  filters+=":enable='between(t,$start,$end)'"
done < "$TRUTH"
for i in "${!speakers[@]}"; do  # an outline per speaker slot, so an unlit box still shows
  filters+=",drawbox=x=$((20 + i * 110)):y=40:w=90:h=140:color=${colors[$((i % 6))]}:t=3"
done
printf '%s' "$filters" > "$WORK/filters.txt"

case "$EXT" in
  webm) codecs=(-c:v libvpx-vp9 -b:v 300k -c:a libopus) ;;
  *) codecs=(-c:v libx264 -preset veryfast -crf 28 -pix_fmt yuv420p -c:a aac -b:a 128k) ;;
esac
ffmpeg -loglevel error -y -f lavfi -i "color=c=0x1d2733:size=960x540:rate=25" -i "$SRC" \
  -/filter_complex "$WORK/filters.txt" -map 1:a -shortest "${codecs[@]}" "test_audio/$NAME.$EXT"
echo "wrote test_audio/$NAME.$EXT"
