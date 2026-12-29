#!/bin/bash

set -euo pipefail

cp -pr "$IN/@site/." ./

bun run --bun check
