#!/bin/sh
set -eu
mkdir -p Frameworks
archive=$(mktemp)
trap 'rm -f "$archive"' EXIT
curl --proto '=https' --proto-redir '=https' -fLsS --retry 2 --max-time 180 https://github.com/ggml-org/llama.cpp/releases/download/b12774/llama-b12774-xcframework.zip -o "$archive"
echo "034672ad21972aa0408930fe1d5ec5f78b7e2497a35d1df18f01aa987c54a07e  $archive" | shasum -a 256 -c -
stage=$(mktemp -d)
trap 'rm -f "$archive"; rm -rf "$stage"' EXIT
ditto -x -k "$archive" "$stage"
path=$(find "$stage" -type d -name llama.xcframework -print)
test -d "$path"
test ! -e Frameworks/llama.xcframework
mv "$path" Frameworks/llama.xcframework
curl --proto '=https' --proto-redir '=https' -fLsS --max-time 30 https://raw.githubusercontent.com/ggml-org/llama.cpp/b12774/LICENSE -o Frameworks/llama-LICENSE.txt
test -s Frameworks/llama-LICENSE.txt
