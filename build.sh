#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
mkdir -p build/cache build/tmp
export TMPDIR="$PWD/build/tmp/" CLANG_MODULE_CACHE_PATH="$PWD/build/cache"
FLAGS=(-O -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -module-cache-path build/cache)

if [[ "${1:-}" == test ]]; then
  swiftc $FLAGS Sources/Converter.swift Tests/main.swift -o build/tests
  exec build/tests "${@:2}"
fi

APP="build/HLG Convert.app"
mkdir -p "$APP/Contents/MacOS"
swiftc $FLAGS -parse-as-library Sources/*.swift -o "$APP/Contents/MacOS/HLGConvert"
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built: $PWD/$APP"
