#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
export CHIBURU_SOURCE="${CHIBURU_SOURCE:-$PWD/compiler/ruby}"
export APP_ENV=production RACK_ENV=production
root="${BUILD_DIR:-$PWD/build/growing-vm}"
mkdir -p "$root"
root=$(cd "$root" && pwd)
out="$root/demo"
mkdir -p "$out"
cargo build --locked --bin chiburu-analysis
export CHIBURU_ANALYSIS="${CHIBURU_ANALYSIS:-$PWD/target/debug/chiburu-analysis}"
unset PREPARED
APP="$here/rack.rb" BUILD_DIR="$root/rack" ruby -rrake -e 'Rake.application.run' -- static:release
APP="$here/array.rb" BUILD_DIR="$root/array" ruby -rrake -e 'Rake.application.run' -- prepare
ruby "$here/alias_image.rb" "$root/array/prepared.json" "$root/array/core.json" "$out" 'AliasProbe#exercise'
for name in array-aot array-vm; do
  "${WAT2WASM:-wat2wasm}" "$out/$name.wat" -o "$out/$name.wasm"
done
mkdir -p "$out/release"
cp -r "$root/rack/static/release/." "$out/release/"
cp "$here"/{check.mjs,node.mjs,worker.mjs} "$out/"
cp "$CHIBURU_SOURCE/host/generated/application.json" "$out/"
ruby "$here/oracle.rb" > "$out/cases.json"
node --experimental-wasm-jspi "$out/node.mjs"
