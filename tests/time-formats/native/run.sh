#!/bin/sh
# Native tests for the format-aware bridge (bridge/Main.hs).
#
# bridge/Main.hs is compiled UNCHANGED into a native module (module header renamed, the
# `foreign export javascript` lines removed, GHC.Wasm.Prim replaced by shim/) and exercised through
# its own hs_* entry points, against the real hledger-lib sources. No WASM toolchain is needed.
#
#   HLEDGER_LIB       path to hledger-lib (default: vendor/hledger/hledger-lib)
#   USE_COMPAT_STUBS  1 = also put compat/ on the include path. Only for a GHC whose package set lacks
#                     `encoding` or has safe < 0.3.20 (a distro GHC); with the packages hledger-lib
#                     asks for, leave it unset.
#   WORK_DIR          build directory (default: a fresh temporary one)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
hledger_lib=${HLEDGER_LIB:-$root/vendor/hledger/hledger-lib}
work=${WORK_DIR:-$(mktemp -d)}
mkdir -p "$work/gen" "$work/out"

sed -e 's/^module Main where/module Bridge where/' -e '/^foreign export javascript/d' \
  "$root/bridge/Main.hs" > "$work/gen/Bridge.hs"

extra=""
if [ "${USE_COMPAT_STUBS:-0}" = 1 ]; then extra="-i$here/compat"; fi

# If running under `cabal exec --project-file=cabal.project.native`, hledger-lib is
# already built as a package in GHC_ENVIRONMENT; otherwise compile from source.
if [ "${USE_CABAL_HLEDGER_LIB:-0}" = 1 ]; then
  hledger_flags="-package hledger-lib"
else
  hledger_flags="-i$hledger_lib"
fi

# shellcheck disable=SC2086
"${GHC:-ghc}" --make -O0 -XGHC2021 -DVERSION='"2.0"' $extra \
  -i"$work/gen" -i"$root/bridge" -i"$here/shim" $hledger_flags -i"$here" \
  -outputdir "$work/out" -Wno-missing-signatures \
  "$here/BridgeTests.hs" -o "$work/bridge-tests"
"$work/bridge-tests"
