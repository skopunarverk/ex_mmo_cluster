#!/usr/bin/env bash
# 在仓库根用隔离客户端作者工具构建。只读资产和地标，不向外部 Python 目录写缓存。
set -euo pipefail
cd "$(dirname "$(realpath "$0")")/../.."
export PATH="$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$PATH"
client="$(realpath "${VOXIM_CLIENT_ROOT:-../../Voxim/voxel-fullmap-fine32}")"
export VOXIM_M1_CONFIG="${VOXIM_M1_CONFIG:-$client/Docs/M1/fixtures/demo-config.json}"
export MIX_ENV=test OPENBLAS_NUM_THREADS=1 PYTHONDONTWRITEBYTECODE=1
export PYTHONPATH="$PWD/.demo/observe/ortutol-fine32/python:$client/Docs/Prefab/tools/ortutol_city"
python3 tools/ortutol_world/test_roofs.py
python3 -u tools/ortutol_world/build_ortutol_world.py "$@"
python3 tools/ortutol_world/verify_fine32.py
