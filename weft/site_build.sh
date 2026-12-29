#!/bin/bash

set -euo pipefail

cp -pr "$IN/@site/." ./

if [[ "$WEFT_PIPELINE" == *"fetch"* ]]; then
    bun install
else
    bun run --bun build
    cp -pr build/. "$OUT/site_build/"
fi
