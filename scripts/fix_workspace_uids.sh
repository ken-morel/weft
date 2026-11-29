#!/usr/bin/env bash
set -euo pipefail

shopt -s nullglob

WEFT_WORKSPACES="${1:-/var/lib/weft/workspace}"

for ws in "$WEFT_WORKSPACES"/*/; do
    uid_file="${ws}uid"
    if [[ ! -f "$uid_file" ]]; then
        echo "skip: $ws (no uid file)"
        continue
    fi

    uid="$(tr -d '[:space:]' < "$uid_file")"
    if [[ ! "$uid" =~ ^[0-9]+$ ]]; then
        echo "skip: $ws (invalid uid: '$uid')" >&2
        continue
    fi

    echo "workspace $(basename "$ws") -> uid $uid"

    if [[ -d "${ws}home" ]]; then
        chown -Rh "$uid:$uid" "${ws}home"
    fi

    if [[ -d "${ws}keep" ]]; then
        for keep_dir in "${ws}keep"/*/; do
            chown -Rh "$uid:$uid" "$keep_dir"
        done
    fi
done
