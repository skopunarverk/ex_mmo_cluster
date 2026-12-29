#!/usr/bin/env bash
# 仅本地联调。PG 在 Linux 临时目录内运行，退出时只回收本次实例。
set -euo pipefail
export PATH="${PG_BIN:-$HOME/.cache/ayane/pglib/usr/lib/postgresql/14/bin}:$PATH" MMO_DB_HOST=127.0.0.1 MMO_DB_USER=postgres MMO_DB_PORT="${MMO_DB_PORT:-25480}"
tmp=$(mktemp -d /tmp/ortutol.XXXXXXXX)
cleanup() {
  if [[ -f "$tmp/db/postmaster.pid" ]]; then
    pg_ctl -D "$tmp/db" -m fast -w stop || return 1
  fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT
export MMO_DB_PASSWORD="$(openssl rand -hex 16)"
initdb -U postgres --auth-host=scram-sha-256 --auth-local=trust --pwfile=<(echo "$MMO_DB_PASSWORD") -D "$tmp/db" >/dev/null
pg_ctl -D "$tmp/db" -o "-h 127.0.0.1 -p $MMO_DB_PORT -k $tmp" -l "$tmp/postgres.log" -w start
"$@"
