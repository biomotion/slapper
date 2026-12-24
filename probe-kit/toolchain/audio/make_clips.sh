#!/bin/bash
# Generates placeholder clips SILENTLY (say -o writes a file, nothing is played) and converts them
# with afconvert into every container/codec we want AVAudioFile to be tested against.
# Usage: ./make_clips.sh [outdir]   (default: ./clips next to this script)
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-$HERE/clips}"
mkdir -p "$OUT"
cd "$OUT" || exit 1

run() {  # run + print the command and its exit code, never abort the whole script
  echo "\$ $*"
  "$@"; rc=$?
  echo "  -> rc=$rc"
  return $rc
}

run say -o ouch.aiff "ouch"
run say -o ow.aiff "ow, that hurts"
run afinfo ouch.aiff | sed -n '1,12p'

# Linear PCM containers
run afconvert -f WAVE -d LEI16          ouch.aiff ouch.wav
run afconvert -f caff -d LEI16          ouch.aiff ouch.caf          # CAF, 16-bit PCM (bundle default)
run afconvert -f caff -d LEF32@48000 -c 2 ouch.aiff ouch_48k_stereo_f32.caf   # canonical format, no runtime conversion
# Compressed
run afconvert -f m4af -d aac            ouch.aiff ouch.m4a
run afconvert -f m4af -d alac           ouch.aiff ouch_alac.m4a
run afconvert -f flac -d flac           ouch.aiff ouch.flac
# Opus needs 48 kHz (or 8/12/16/24k); try CAF, MP4, M4A and Ogg containers
run afconvert -f caff -d opus@48000     ouch.aiff ouch_opus.caf     # works
run afconvert -f mp4f -d opus@48000     ouch.aiff ouch_opus.mp4     # works
run afconvert -f m4af -d opus@48000     ouch.aiff ouch_opus.m4a     # expected 'fmt?' (m4af does not take opus)
run afconvert -f Oggf -d opus@48000     ouch.aiff ouch_afconvert.opus  # expected 'fmt?' (no Ogg writer)
rm -f ouch_afconvert.opus ouch_opus.m4a
# Ogg can be READ by CoreAudio, so re-mux the CAF Opus packets into Ogg ourselves to test reading
run python3 "$HERE/caf_opus_to_ogg.py"  ouch_opus.caf ouch.opus
# MP3: CoreAudio can decode but has no encoder — expected to fail
run afconvert -f MPG3 -d '.mp3'         ouch.aiff ouch.mp3
# Mono 44.1 kHz source for the converter test
run afconvert -f WAVE -d LEI16@44100 -c 1 ow.aiff ow_mono_44k.wav

echo
ls -la "$OUT"
for f in "$OUT"/*; do
  printf '%-28s ' "$(basename "$f")"
  afinfo "$f" 2>&1 | grep -E 'File type ID|Data format|estimated duration' | tr -s ' ' | tr '\n' ' '
  echo
done
