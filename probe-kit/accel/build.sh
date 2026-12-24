#!/bin/sh
# build.sh — build every tool of the accel probe kit with the Command Line Tools (no Xcode needed).
set -e
cd "$(dirname "$0")"
F="-O -swift-version 5"
swiftc $F SPUKit.swift spuprobe/main.swift      -o spuprobe/spuprobe
swiftc $F SPUKit.swift slap-recorder/main.swift -o slap-recorder/slap-recorder
swiftc $F corehid_probe.swift                   -o corehid_probe
./build_app.sh >/dev/null
echo "built: spuprobe/spuprobe slap-recorder/slap-recorder corehid_probe build/SlapProbe.app"
