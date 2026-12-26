#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
export CHIBURU_SOURCE="${CHIBURU_SOURCE:-$PWD/compiler/ruby}" APP_ENV=production RACK_ENV=production
root="${BUILD_DIR:-$PWD/build/returning-arrays}"
mkdir -p "$root"
root=$(cd "$root" && pwd)
cargo build --locked --bin chiburu-analysis
export CHIBURU_ANALYSIS="${CHIBURU_ANALYSIS:-$PWD/target/debug/chiburu-analysis}"
unset PREPARED
APP="$here/app.rb" BUILD_DIR="$root/rack" ruby -rrake -e 'Rake.application.run' -- static:release
# These two array-only programs can finish static analysis. Exercise
# the automatic VM boundary after a deterministic budget refusal.
CHIBURU_NATIVE_ANALYSIS_TOTAL_BUDGET=1 CHIBURU_VM_EXPERIMENTS=1 APP="$here/saved.rb" BUILD_DIR="$root/saved" ruby -rrake -e 'Rake.application.run' -- static:release
APP="$here/class_entry.rb" BUILD_DIR="$root/class_entry" ruby -rrake -e 'Rake.application.run' -- static:release
APP="$here/method_entries.rb" BUILD_DIR="$root/method_entries" ruby -rrake -e 'Rake.application.run' -- static:release
CHIBURU_NATIVE_ANALYSIS_TOTAL_BUDGET=1 CHIBURU_VM_EXPERIMENTS=1 APP="$here/core_scope.rb" BUILD_DIR="$root/core_scope" ruby -rrake -e 'Rake.application.run' -- static:release
"${NODE:-node}" "$here/core_scope.mjs" "$root/core_scope/prepared.json" "$root/rack/prepared.json"
APP="$here/entry_fallback.rb" BUILD_DIR="$root/entry_fallback" ruby -rrake -e 'Rake.application.run' -- static:release
"${NODE:-node}" "$here/entry_fallback.mjs" "$root/entry_fallback/static/release"
ruby "$here/oracle.rb" > "$root/cases.json"
"${NODE:-node}" --experimental-wasm-jspi "$here/node.mjs" "$root"
APP="$here/read_only.rb" BUILD_DIR="$root/read_only" ruby -rrake -e 'Rake.application.run' -- static:release
"${NODE:-node}" --experimental-wasm-jspi "$here/lazy.mjs" "$root"
