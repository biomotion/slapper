#!/bin/sh
# build_app.sh — package spuprobe as an ad-hoc signed, LSUIElement .app so it can be launched with
# `open` and gets its own TCC identity (com.biomotion.slapprobe) instead of inheriting Terminal's.
set -e
cd "$(dirname "$0")"
swiftc -O -swift-version 5 SPUKit.swift spuprobe/main.swift -o spuprobe/spuprobe
rm -rf build/SlapProbe.app
mkdir -p build/SlapProbe.app/Contents/MacOS
cp app/Info.plist build/SlapProbe.app/Contents/Info.plist
cp spuprobe/spuprobe build/SlapProbe.app/Contents/MacOS/spuprobe
codesign --force -s - build/SlapProbe.app
codesign -dv build/SlapProbe.app 2>&1 | grep -E 'Identifier|Signature|CodeDirectory'
echo "built $(pwd)/build/SlapProbe.app"
