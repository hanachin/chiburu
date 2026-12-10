#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cd "$here/../.."
export CHIBURU_SOURCE="${CHIBURU_SOURCE:-$PWD/compiler/ruby}" APP_ENV=production RACK_ENV=production
root="${BUILD_DIR:-$PWD/build/rack-vm-parity}"
mkdir -p "$root"
root=$(cd "$root" && pwd)
unset PREPARED
APP="$here/app.rb" BUILD_DIR="$root" ruby -rrake -e 'Rake.application.run' -- static:reference
"${NODE:-node}" "$here/check.mjs" "$root"
