#!/usr/bin/env bash
set -euo pipefail

base="${1:?usage: smoke-test.sh https://host}"
case "$base" in https://*) ;; *) echo "base url must start with https://" >&2; exit 2 ;; esac

check() {
  local code
  for _ in $(seq 1 12); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${base}$1" || true)"
    [ "$code" = "$2" ] && { echo "ok   $1 -> $code"; return 0; }
    sleep 10
  done
  echo "FAIL $1 -> $code (wanted $2)" >&2
  return 1
}

check /orders 200
check /notify 200
check /does-not-exist 404

http_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://${base#https://}/orders" || true)"
if [ "$http_code" = "301" ]; then
  echo "ok   http redirect -> 301"
else
  echo "FAIL http redirect -> $http_code" >&2
  exit 1
fi
