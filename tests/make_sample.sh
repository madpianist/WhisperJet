#!/usr/bin/env bash
# Build a synthetic Spanish conversation with macOS `say` + ffmpeg.
#
#   tests/make_sample.sh [truth_file] [name]
#
# Defaults: tests/sample_truth.txt -> test_audio/conversacion.mp3 (3 speakers).
# Also: tests/make_sample.sh tests/sample_truth_6.txt mesa_redonda (6 speakers).
# The truth file maps speakers to voices ("@A=Voice name") and lists "speaker|text" lines.
# Writes test_audio/<name>.mp3, test_audio/<name>_ruido.mp3 (pink noise) and the timed
# ground truth test_audio/<name>.truth.tsv.
# Score a run with: python tests/score_sample.py out/<name>/<name>.json test_audio/<name>.truth.tsv
set -euo pipefail
cd "$(dirname "$0")/.."

TRUTH=${1:-tests/sample_truth.txt}
NAME=${2:-conversacion}
OUT=test_audio
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT"

voice() {  # look up "@<speaker>=<voice>" in the truth file (macOS bash 3.2 has no associative arrays)
  grep "^@$1=" "$TRUTH" | head -1 | cut -d= -f2-
}

ffmpeg -loglevel error -f lavfi -i anullsrc=r=16000:cl=mono -t 0.6 "$WORK/gap.wav"
: > "$WORK/list.txt"
printf 'start\tend\tspeaker\ttext\n' > "$WORK/timing.tsv"
i=0
t=0
while IFS='|' read -r spk text; do
  [[ -z "$spk" || "$spk" == \#* || "$spk" == @* ]] && continue
  i=$((i + 1))
  f=$(printf '%s/line%03d.wav' "$WORK" "$i")
  say -v "$(voice "$spk")" -o "$f" --data-format=LEI16@16000 "$text"
  printf "file '%s'\nfile '%s'\n" "$f" "$WORK/gap.wav" >> "$WORK/list.txt"
  d=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$f")
  printf '%s\t%s\t%s\t%s\n' "$t" "$(echo "$t + $d" | bc)" "$spk" "$text" >> "$WORK/timing.tsv"
  t=$(echo "$t + $d + 0.6" | bc)
done < "$TRUTH"

ffmpeg -loglevel error -y -f concat -safe 0 -i "$WORK/list.txt" -ac 1 -ar 16000 "$WORK/clean.wav"
ffmpeg -loglevel error -y -i "$WORK/clean.wav" -b:a 128k "$OUT/$NAME.mp3"
ffmpeg -loglevel error -y -i "$WORK/clean.wav" -f lavfi -i "anoisesrc=color=pink:amplitude=0.05:r=16000" \
  -filter_complex "[0:a][1:a]amix=inputs=2:duration=first:normalize=0" -b:a 128k "$OUT/${NAME}_ruido.mp3"
cp "$WORK/timing.tsv" "$OUT/$NAME.truth.tsv"
echo "wrote $OUT/$NAME.mp3 and $OUT/${NAME}_ruido.mp3 ($i lines)"
