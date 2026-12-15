#!/usr/bin/env bash
# 公测前「空库冷启动创世演练」（Clean-Room Launch Drill）
# 用法（Linux / WSL）：
#   ./deploy/scripts/genesis-drill.sh
# 可选环境变量：
#   MMO_DB_PORT   若已启动外部 Postgres 测试端口则复用，否则自动拉起临时 postgres:16-alpine 容器并在退出时清理。
#   MMO_DB_HOST   默认 127.0.0.1

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PG_CONTAINER=""
DB_PORT="${MMO_DB_PORT:-}"
DOCKER_CMD="docker"

if ! docker info >/dev/null 2>&1 && command -v docker.exe >/dev/null 2>&1; then
  DOCKER_CMD="docker.exe"
fi

cleanup() {
  if [[ -n "${PG_CONTAINER}" ]]; then
    "${DOCKER_CMD}" rm -f "${PG_CONTAINER}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if [[ -z "${DB_PORT}" ]]; then
  DB_PORT="$((55700 + (RANDOM % 200)))"
  PG_CONTAINER="voxim-genesis-drill-$$"
  echo "[genesis-drill] 启动隔离 PostgreSQL 16 容器 (${PG_CONTAINER}, 127.0.0.1:${DB_PORT})..."
  "${DOCKER_CMD}" run -d --name "${PG_CONTAINER}" \
    -e POSTGRES_USER=postgres \
    -e POSTGRES_PASSWORD=postgres \
    -p "127.0.0.1:${DB_PORT}:5432" \
    postgres:16-alpine >/dev/null

  for _ in $(seq 1 30); do
    if "${DOCKER_CMD}" exec "${PG_CONTAINER}" pg_isready -U postgres >/dev/null 2>&1; then
      break
    fi
    sleep 0.5
  done
fi

export MMO_DB_HOST="${MMO_DB_HOST:-127.0.0.1}"
export MMO_DB_PORT="${DB_PORT}"

echo "[genesis-drill] 在空库执行 WorldGenesis 预检 + 公测冷启动全链路 + Release CLI 演练..."
(
  cd "${ROOT_DIR}/apps/world_genesis"
  mix test --no-start
)

echo "[genesis-drill] 验证城建项目 PG 持久化回归..."
(
  cd "${ROOT_DIR}/apps/world_server"
  mix test --no-start \
    test/world_server/city_project_persistence_test.exs
)

echo "[genesis-drill] OK — 空库创世、全链路交易/合约/主权/保护区/居民、重启幂等与零和守恒全部通过。"
