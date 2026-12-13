#!/usr/bin/env bash
set -euo pipefail
export PATH="/home/dyz/toolchains/elixir-1.20.5/bin:/home/dyz/toolchains/otp-29/bin:/home/dyz/.cargo/bin:/usr/bin:/bin"
cd /mnt/d/hemifuture/ex_mmo_cluster-airship
export MIX_ENV=test
export MIX_BUILD_ROOT=/home/dyz/.cache/airship_build
export MIX_DEPS_PATH=/mnt/d/hemifuture/ex_mmo_cluster/deps
exec mix run --no-start scripts/run_airship_demo.exs
