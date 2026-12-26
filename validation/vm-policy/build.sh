#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
export CHIBURU_SOURCE="${CHIBURU_SOURCE:-$PWD/compiler/ruby}" APP_ENV=production RACK_ENV=production
export CHIBURU_VM_EXPERIMENTS=0
root="${BUILD_DIR:-$PWD/build/vm-policy}"
mkdir -p "$root"
root=$(cd "$root" && pwd)
cargo build --locked --bin chiburu-analysis
export CHIBURU_ANALYSIS="${CHIBURU_ANALYSIS:-$PWD/target/debug/chiburu-analysis}"
unset PREPARED

# Exercise both policy refusals even when static analysis can finish
# these programs before they would reach the VM boundary.
if CHIBURU_NATIVE_ANALYSIS_TOTAL_BUDGET=1 APP="$here/fixed_dispatch.rb" BUILD_DIR="$root/fixed" ruby -rrake -e 'Rake.application.run' -- static:release; then
  echo "expected the normal release to refuse the fixed selector" >&2
  exit 1
fi
rg -F "VM operations require a request-dependent method selector" "$root/fixed/static/compile.log"

if CHIBURU_NATIVE_ANALYSIS_TOTAL_BUDGET=1 APP="$here/../returning-arrays/core_scope.rb" BUILD_DIR="$root/array_only" ruby -rrake -e 'Rake.application.run' -- static:release; then
  echo "expected the normal release to refuse the array-only VM" >&2
  exit 1
fi
rg -F "VM operations require a request-dependent method selector" "$root/array_only/static/compile.log"

APP="$here/../returning-arrays/read_only.rb" BUILD_DIR="$root/read_only" ruby -rrake -e 'Rake.application.run' -- static:release
"${NODE:-node}" --experimental-wasm-jspi "$here/../returning-arrays/lazy.mjs" "$root"

APP="$here/aot_method.rb" BUILD_DIR="$root/aot-method" ruby -rrake -e 'Rake.application.run' -- static:release
"${NODE:-node}" --experimental-wasm-jspi "$here/aot_method_node.mjs" "$root/aot-method/static/release"
