#!/usr/bin/env bash
set -euo pipefail

# Activate the GHC WASM environment if wasm32-wasi-cabal isn't already on PATH.
if ! command -v wasm32-wasi-cabal >/dev/null 2>&1; then
  GHC_WASM_ENV="${GHC_WASM_ENV:-$HOME/.ghc-wasm/env}"
  if [ -f "$GHC_WASM_ENV" ]; then
    set +u
    # shellcheck source=/dev/null
    source "$GHC_WASM_ENV"
    set -u
  fi
fi

for tool in wasm32-wasi-cabal wasm32-wasi-ghc wasm-opt gzip; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "ERROR: required tool '$tool' not found on PATH." >&2
    exit 1
  fi
done

if [ "${CLEAN_BUILD:-0}" = "1" ]; then
  rm -rf dist-newstyle
fi
rm -rf wasm
mkdir -p wasm

echo "==> Building hledger-wasm..."
wasm32-wasi-cabal build hledger-wasm

BUILT_WASM="$(find dist-newstyle -name 'hledger-wasm.wasm' -print -quit)"
if [ -z "$BUILT_WASM" ]; then
  echo "ERROR: build succeeded but no hledger-wasm.wasm was found under dist-newstyle." >&2
  exit 1
fi

cp "$BUILT_WASM" wasm/hledger-wasm.wasm

echo "==> Optimizing with wasm-opt..."
wasm-opt -Oz --strip-debug --strip-producers -c \
  -o wasm/hledger-wasm-optimized.wasm \
  wasm/hledger-wasm.wasm

# Generate the JSFFI glue AFTER optimization, against the exact file that
# actually ships — not the raw pre-optimization build.
echo "==> Generating JSFFI glue..."
"$(wasm32-wasi-ghc --print-libdir)/post-link.mjs" \
  -i wasm/hledger-wasm-optimized.wasm \
  -o wasm/hledger-wasm-final.js

echo "==> Compressing for delivery..."
gzip -9 -k -c wasm/hledger-wasm-optimized.wasm > wasm/hledger-wasm-final.wasm.gz

if command -v brotli >/dev/null 2>&1; then
  brotli -q 11 -f -o wasm/hledger-wasm-final.wasm.br wasm/hledger-wasm-optimized.wasm
elif command -v node >/dev/null 2>&1; then
  node -e 'const fs=require("fs"),z=require("zlib");fs.writeFileSync("wasm/hledger-wasm-final.wasm.br",z.brotliCompressSync(fs.readFileSync("wasm/hledger-wasm-optimized.wasm"),{params:{[z.constants.BROTLI_PARAM_QUALITY]:11}}));'
fi

echo ""
echo "==> Build complete. Size report:"
printf "  raw:        %s\n" "$(du -h wasm/hledger-wasm.wasm | cut -f1)"
printf "  optimized:  %s\n" "$(du -h wasm/hledger-wasm-optimized.wasm | cut -f1)"
printf "  gzip:       %s\n" "$(du -h wasm/hledger-wasm-final.wasm.gz | cut -f1)"
if [ -f wasm/hledger-wasm-final.wasm.br ]; then
  printf "  brotli:     %s\n" "$(du -h wasm/hledger-wasm-final.wasm.br | cut -f1)"
fi
printf "  glue (js):  %s\n" "$(du -h wasm/hledger-wasm-final.js | cut -f1)"
