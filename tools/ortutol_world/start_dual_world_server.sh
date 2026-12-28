#!/usr/bin/env bash
# WSL 本地联调，独立数据库与进程。默认前台，--verify 在完成验证后退出。
set -euo pipefail
cd "$(dirname "$(realpath "$0")")/../.."
export PATH="$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$PATH"
export MIX_ENV=dev ERL_FLAGS="+S 8:8" EX_MMO_DEV_RELOAD=0 PHX_SERVER=true DEV_AUTO_LOGIN=true
export MMO_DB_NAME=ortutol_demo MMO_DB_PORT=25481 AUTH_PORT=20080 VOXIM_QUIC_PORT=20083
export VOXIM_ORTUTOL_ROOT="$PWD/.demo/observe/ortutol-fine32/world_data"
export VOXIM_ORTUTOL_SCENE_ID=100
export VOXIM_ORTUTOL_FINE32_PATH="$VOXIM_ORTUTOL_ROOT/fine32.vxf32"
client="$(realpath "${VOXIM_CLIENT_ROOT:-../../Voxim/voxel-fullmap-fine32}")"
export VOXIM_PROPERTY_CATALOG_PATH="$PWD/deploy/gameplay/qinglan/properties.json"
export VOXIM_PRODUCTION_MATERIALS="$(sed -n 's/^VOXIM_PRODUCTION_MATERIALS=//p' deploy/.env.example)"
export VOXIM_THERMAL_ENVIRONMENT_PATH="$client/Content/Voxel/Properties/thermal-environment.json"
export VOXIM_MAGIC_CATALOG_PATH="$PWD/apps/voxel_region/priv/magic/f4f248beebf05f0d13f2cfa5557ac4b20a4c85c4445c437313a74360c60a4aa1.json"
export VOXIM_M1_CONFIG="$client/Docs/M1/fixtures/demo-config.json"
export VOXIM_KERNEL_MANIFEST="${VOXIM_KERNEL_MANIFEST:-$client/Docs/M1/runtime/P1/kernel-manifest.bin}"
unset VOXIM_TOPOLOGY VOXIM_PLAYTEST_ACCESS_FILE VOXIM_SEKAI_ATLAS_DIR VOXIM_GENESIS_PATH VOXIM_PROFILE_ID VOXIM_KERNEL_ID
test -s "$VOXIM_ORTUTOL_ROOT/bundle.json" && test -s "$VOXIM_ORTUTOL_FINE32_PATH" || { echo "需要先构建城市世界"; exit 1; }
export ORTUTOL_RUN=$(mktemp -d "$PWD/.demo/observe/ortutol-fine32/run-XXXXXXXX")
echo "运行目录 $ORTUTOL_RUN"
export VOXEL_REGION_MANIFEST="$ORTUTOL_RUN/main.json" VOXEL_REGION_ROOT="$ORTUTOL_RUN/main"
if [[ -d "$VOXIM_ORTUTOL_ROOT/../main-baseline" ]]; then cp -r "$VOXIM_ORTUTOL_ROOT/../main-baseline" "$VOXEL_REGION_ROOT"; fi
export VOXIM_WORLD_INSTANCES_DIR="$ORTUTOL_RUN/instances"
export VOXIM_QUIC_CERT="$ORTUTOL_RUN/localhost.pem" VOXIM_QUIC_KEY="$ORTUTOL_RUN/localhost.key"
trap 'rm -f -- "$VOXIM_QUIC_KEY"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=localhost' -addext 'subjectAltName=DNS:localhost' -keyout "$VOXIM_QUIC_KEY" -out "$VOXIM_QUIC_CERT" 2>"$ORTUTOL_RUN/cert.log"
python3 - "$client" <<'PY'
import os,sys,json
from pathlib import Path
m=json.loads((Path(sys.argv[1])/'Docs/R6/runtime/s4_worldgen_manifest.json').read_text())
m.pop('content_version',None)
m['world_half_extent_m']=64
Path(os.environ['VOXEL_REGION_MANIFEST']).write_text(json.dumps(m))
PY
export ORTUTOL_MODE="${1:-serve}"
bash tools/ortutol_world/with_pg.sh bash -ec '
  export PGPASSWORD="$MMO_DB_PASSWORD"
  createdb -h 127.0.0.1 -p "$MMO_DB_PORT" -U postgres "$MMO_DB_NAME"
  mix compile
  mix ecto.migrate --no-compile -r DataService.Repo > "$ORTUTOL_RUN/migrations.log"
  exec mix run --no-compile tools/ortutol_world/dual.exs
'
