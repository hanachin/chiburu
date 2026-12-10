#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
export CHIBURU_SOURCE="${CHIBURU_SOURCE:-$PWD/compiler/ruby}" APP_ENV=production RACK_ENV=production
root="${BUILD_DIR:-$PWD/build/rack-vm-comparison}"
mkdir -p "$root"
root=$(cd "$root" && pwd)
entry="$PWD/validation/returning-arrays/app.rb"
unset PREPARED
APP="$entry" BUILD_DIR="$root" ruby -rrake -e 'Rake.application.run' -- static:comparison
ruby "$here/smoke.rb" "$root/cases.json" "$root/cruby.json" "$entry"
"${NODE:-node}" --experimental-wasm-jspi "$here/compare.mjs" "$root/cases.json" "$root/cruby.json" \
  "$root/static/reference" "$root/static/release" "$root/comparison.json"
APP="$here/defined.rb" BUILD_DIR="$root/defined" ruby -rrake -e 'Rake.application.run' -- static:reference
"${NODE:-node}" "$here/defined.mjs" "$root/defined"
APP="$here/backtrace.rb" BUILD_DIR="$root/backtrace" ruby -rrake -e 'Rake.application.run' -- static:reference
"${NODE:-node}" "$here/backtrace.mjs" "$root/backtrace"
