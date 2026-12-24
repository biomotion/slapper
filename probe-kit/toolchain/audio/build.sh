#!/bin/bash
# Builds the silent audio probes (Command Line Tools only). Then:
#   ./make_clips.sh                       # placeholder clips via `say -o` + afconvert (no sound is played)
#   ./audio_probe clips [--offline-only] [--io-buffer 128] [--autoshutdown]
#   ./engine_idle_cpu
set -e
cd "$(dirname "$0")"
swiftc -O -swift-version 5 -target arm64-apple-macos14.6 audio_probe.swift -o audio_probe
swiftc -O -swift-version 5 -target arm64-apple-macos14.6 engine_idle_cpu.swift -o engine_idle_cpu
echo "built: $(pwd)/audio_probe $(pwd)/engine_idle_cpu"
