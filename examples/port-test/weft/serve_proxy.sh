#!/bin/sh
set -eu
echo "starting static-web-server (proxied via 127.0.0.1:8088) on backend 127.0.0.1:${PORT}"
exec static-web-server --host 127.0.0.1 --port "${PORT}" --root $IN/@public
