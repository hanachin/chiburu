#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
export CHIBURU_SOURCE="${CHIBURU_SOURCE:-$PWD/compiler/ruby}" APP_ENV=production RACK_ENV=production
export CHIBURU_RETURNING_STRING=1 CHIBURU_VM_EXPERIMENTS=1
root="${BUILD_DIR:-$PWD/build/returning-operations}"
mkdir -p "$root"
root=$(cd "$root" && pwd)
cargo build --locked --bin chiburu-analysis
export CHIBURU_ANALYSIS="${CHIBURU_ANALYSIS:-$PWD/target/debug/chiburu-analysis}"
unset PREPARED
APP="$here/app.rb" BUILD_DIR="$root/normal" ruby -rrake -e 'Rake.application.run' -- static:release
ruby "$here/oracle.rb" > "$root/cases.json"
"${NODE:-node}" --experimental-wasm-jspi "$here/node.mjs" "$root/normal/static/release" "$root/cases.json"
APP="$here/override.rb" BUILD_DIR="$root/override" ruby -rrake -e 'Rake.application.run' -- static:release
"${NODE:-node}" "$here/override.mjs" "$root/override/static/release"
