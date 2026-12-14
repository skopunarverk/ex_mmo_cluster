#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
export PATH="/home/dyz/toolchains/elixir-1.20.5/bin:/home/dyz/toolchains/otp-29/bin:/home/dyz/.cargo/bin:/usr/bin:/bin"
cd "$REPO_ROOT"
export MIX_ENV="${MIX_ENV:-test}"
export MIX_BUILD_ROOT="${MIX_BUILD_ROOT:-/home/dyz/.cache/airship_build}"
export MIX_DEPS_PATH="${MIX_DEPS_PATH:-/mnt/d/hemifuture/ex_mmo_cluster/deps}"
exec mix run --no-start scripts/run_airship_demo.exs
