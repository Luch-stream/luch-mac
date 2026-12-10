#!/bin/sh
# Builds the FFmpeg that converts a file a TV cannot play (Sources/CLuchConv, luch-android PROTOCOL.md 4b) into .ffmpeg/:
# static, LGPL, with nothing outside macOS (zlib its own, for Matroska's compressed subtitle tracks; the encoders are VideoToolbox's, AAC and AC-3 FFmpeg's own), cut down to
# what conv.c reads and writes, as luch-linux's CI builds it for luchd. Package.swift links it when it is there; without
# it, Luch.app plays what the TV takes and converts nothing.
#   ./Tools/build-ffmpeg.sh
# SPDX-License-Identifier: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/.."
FFMPEG=7.1.2
out="$PWD/.ffmpeg"
[ -f "$out/lib/libavformat.a" ] && [ "$(cat "$out/VERSION" 2>/dev/null)" = "$FFMPEG-4" ] && exit 0
work="$PWD/.tmp/ffmpeg"
rm -rf "$work" "$out"
mkdir -p "$work"
curl -fsSL "https://ffmpeg.org/releases/ffmpeg-$FFMPEG.tar.xz" | tar xJ -C "$work"
cd "$work/ffmpeg-$FFMPEG"
# As far back as the app runs (Package.swift's platforms).
./configure --prefix="$out" --enable-static --disable-shared --enable-pic \
    --extra-cflags=-mmacosx-version-min=14.0 --extra-ldflags=-mmacosx-version-min=14.0 \
    --disable-doc --disable-programs --disable-network --disable-everything --disable-autodetect \
    --enable-videotoolbox --enable-audiotoolbox --enable-zlib \
    --enable-encoder=h264_videotoolbox,hevc_videotoolbox,aac,ac3 \
    --enable-protocol=file --enable-demuxer=matroska,mov,mpegts,avi,flv,mpegps,asf,ogg,mp3,flac,wav,aac \
    --enable-muxer=mp4,matroska --enable-swscale --enable-swresample \
    --enable-decoder=h264,hevc,vp8,vp9,mpeg1video,mpeg2video,mpeg4,msmpeg4v3,vc1,wmv3,theora,mjpeg,aac,aac_latm,ac3,eac3,dca,truehd,mlp,mp3,mp2,opus,vorbis,flac,alac,wmav2,wmapro,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_s16be,pcm_bluray,pcm_dvd,pgssub,dvdsub,dvbsub \
    --enable-parser=h264,hevc,vp8,vp9,av1,mpegvideo,mpeg4video,vc1,aac,ac3,dca,mlp,mpegaudio,opus,vorbis,flac,dvdsub,dvbsub
make -j"$(sysctl -n hw.ncpu)" install
echo "$FFMPEG-4" > "$out/VERSION"
rm -rf "$work"
# SwiftPM keeps what the manifest said, with or without .ffmpeg, in its manifest caches (the shared one and
# make-app.sh's): drop them, or a package built before keeps its stub.
rm -rf "$HOME/Library/Caches/org.swift.swiftpm/manifests" "$out/../.spm-cache/manifests"
