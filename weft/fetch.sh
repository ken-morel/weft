#!/bin/bash

set -euo pipefail

zvm install master --http.timeout "$TIMEOUT"
