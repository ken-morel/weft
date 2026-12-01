#!/bin/bash

set -euo pipefail

cp -r "$IN/-weft/." ./

export PATH="$HOME/.zvm/bin:$PATH"
zvm use master

if [ "${WEFT_MODE:-default}" = "release" ]; then
    for arch in x86_64 aarch64; do
        zig build -Doptimize=ReleaseSafe -Dtarget="${arch}-linux" -p "zig-out-${arch}"
        tar -czf "$OUT/build/weft-linux-${arch}.tar.gz" -C "zig-out-${arch}/bin" weft
    done
    (cd "$OUT/build" && sha256sum weft-linux-x86_64.tar.gz weft-linux-aarch64.tar.gz > checksums.txt)
else
    zig build -Doptimize=ReleaseSafe
    cp zig-out/bin/weft "$OUT/build/"
fi
