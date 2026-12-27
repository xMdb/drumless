#!/bin/bash
# Test fixtures for the FLAC decoder: synthetic music-like signals encoded with ffmpeg in several
# formats, plus files from libFLAC (the reference encoder, via Python's soundfile), and ffmpeg's own
# decode (interleaved int32 in the file's channels, left-justified) as the reference. Kept short
# (2 s) so they ship with the source; that is still 20+ frames, enough to test 8-way decoding.
set -euo pipefail
cd "$(dirname "$0")/flac"
gen() { # name rate seconds
  ffmpeg -v error -y -f lavfi -i "sine=f=220:sample_rate=$2:duration=$3" -f lavfi -i "anoisesrc=d=$3:c=pink:r=$2:a=0.05" \
    -f lavfi -i "sine=f=330:sample_rate=$2:duration=$3" -filter_complex "[0][1]amix=inputs=2:normalize=0[l];[2][1]amix=inputs=2:normalize=0[r];[l][r]join=inputs=2:channel_layout=stereo" "$1.wav"
}
mk() { # name src.wav flac-args...
  local n=$1 src=$2; shift 2
  ffmpeg -v error -y -i "$src" "$@" -c:a flac "$n.flac"
  ffmpeg -v error -y -i "$n.flac" -f s32le -c:a pcm_s32le "$n.s32"
}
gen src44 44100 2
gen src96 96000 1.5
mk s16_c5 src44.wav -sample_fmt s16 -compression_level 5
mk s16_c0 src44.wav -sample_fmt s16 -compression_level 0
mk s16_c8 src44.wav -sample_fmt s16 -compression_level 8 -lpc_type cholesky -lpc_passes 2
mk s16_c12 src44.wav -sample_fmt s16 -compression_level 12
mk s24_c8_96k src96.wav -sample_fmt s32 -bits_per_raw_sample 24 -compression_level 8
mk s16_mono src44.wav -sample_fmt s16 -ac 1
mk s16_bs1152 src44.wav -sample_fmt s16 -frame_size 1152
mk s16_48k src44.wav -sample_fmt s16 -ar 48000
mk s16_nodecorr src44.wav -sample_fmt s16 -ch_mode indep
mk s16_ms src44.wav -sample_fmt s16 -ch_mode mid_side
mk s16_ls src44.wav -sample_fmt s16 -ch_mode left_side
mk s16_rs src44.wav -sample_fmt s16 -ch_mode right_side
ffmpeg -v error -y -f lavfi -i "anullsrc=r=44100:cl=stereo" -t 1 -sample_fmt s16 silent.wav
mk s16_silent silent.wav -sample_fmt s16
# libFLAC-encoded files (what most rippers and download clients produce)
python3 -I - <<'PY'
import soundfile as sf
d, sr = sf.read("src44.wav", dtype="int32")
sf.write("libflac_sf16.flac", d, sr, subtype="PCM_16", format="FLAC")
sf.write("libflac_sf24.flac", d, sr, subtype="PCM_24", format="FLAC")
PY
for n in libflac_sf16 libflac_sf24; do ffmpeg -v error -y -i "$n.flac" -f s32le -c:a pcm_s32le "$n.s32"; done
rm -f src44.wav src96.wav silent.wav
ls -la
