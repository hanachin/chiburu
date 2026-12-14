#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
export CHIBURU_SOURCE="${CHIBURU_SOURCE:-$PWD/compiler/ruby}"
export BUILD_DIR="${BUILD_DIR:-$PWD/build/captured-locals}"
export APP="$here/app.rb" APP_ENV=production RACK_ENV=production
unset PREPARED
ruby -rrake -e 'Rake.application.run' -- prepare
out="$BUILD_DIR/trial"
cargo build --locked --example captured_locals
compiler="${CARGO_TARGET_DIR:-target}/debug/examples/captured_locals"
"$compiler" "$BUILD_DIR/prepared.json" "$out" 'CaptureProbe#once' 'CaptureProbe#advance' 'CaptureProbe#exchange' 'CaptureProbe#local'
ruby "$here/provider.rb" "$BUILD_DIR/prepared.json" "$BUILD_DIR/core.json" "$out"
"${WAT2WASM:-wat2wasm}" "$out/full.wat" -o "$out/full.wasm"
ruby "$here/provider.rb" "$BUILD_DIR/prepared.json" "$BUILD_DIR/core.json" "$out" shared
ruby "$here/oracle.rb" > "$out/cases.json"
node "$here/stage.mjs" "$CHIBURU_SOURCE" "$out"
"${NODE:-node}" "$here/shared_layout.mjs" "$out"
node --experimental-wasm-jspi "$out/shared-node.mjs"
node --experimental-wasm-jspi "$out/node.mjs"
"${NODE:-node}" "$here/mutations.mjs" "$compiler" "$BUILD_DIR/prepared.json"
