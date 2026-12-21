#!/bin/sh
set -eu
echo "starting static-web-server (bound 'web') on 127.0.0.1:${PORT}"
exec static-web-server --host 127.0.0.1 --port "${PORT}" --root $IN/@public
