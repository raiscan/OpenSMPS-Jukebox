#!/bin/sh
# SPDX-License-Identifier: MIT
# Assembles the OpenSMPS Z80 player into an 8192-byte Z80 RAM image.
# Usage: ./build.sh [output-dir]   (default: ./build)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${1:-"$here/build"}
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) plat=Linux-x86_64 ;;
  Linux-aarch64) plat=Linux-aarch64 ;;
  Darwin-arm64) plat=Mac-arm ;;
  Darwin-x86_64) plat=Mac-x86_64 ;;
  *) echo "unsupported host" >&2; exit 1 ;;
esac
tools="$here/../../build_tools/$plat"
mkdir -p "$out"
out=$(cd "$out" && pwd)
cd "$here"
"$tools/asl" -cpu z80 -q -U -gnuerrors -L -olist "$out/opensmps.lst" \
  -o "$out/opensmps.p" opensmps.asm
"$tools/p2bin" -p=0 "$out/opensmps.p" "$out/opensmps.bin"
rm -f "$out/opensmps.p"
size=$(wc -c < "$out/opensmps.bin")
[ "$size" -eq 8192 ] || { echo "image is $size bytes, expected 8192" >&2; exit 1; }
echo "built $out/opensmps.bin"
