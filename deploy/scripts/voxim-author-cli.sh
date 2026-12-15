#!/usr/bin/env bash
# 从 umbrella 根执行。独立结果文件隔离 Mix、编译器和依赖的任意标准输出。
set -eu
fail() {
  printf '{"status":"error","reason":"%s"}\n' "$1"
  exit 1
}

cd "$(dirname "${BASH_SOURCE[0]}")/../.." || fail missing_repository
tools="${VOXIM_TOOLCHAINS:-$HOME/voxim-toolchains}"
export PATH="${VOXIM_ELIXIR_BIN:-$tools/elixir-1.20.5/bin}:${VOXIM_OTP_BIN:-$tools/otp-29.1.2/bin}:$HOME/.cargo/bin:$PATH"
export MIX_ENV="${MIX_ENV:-test}"

result=$(mktemp) || fail output_unavailable
trap 'rm -f -- "$result"' EXIT
flags=(--no-start)
if [[ ${VOXIM_AUTHOR_NO_COMPILE:-0} == 1 ]]; then flags+=(--no-compile); fi
rc=0
mix run "${flags[@]}" -e '
  [output | args] = System.argv()
  VoxelRegion.AuthorCli.main(args, output: output, preflight: &WorldGenesis.preflight/1)
' -- "$result" "$@" >&2 || rc=$?
[[ -s "$result" ]] || fail mix_run_failed
cat "$result"
exit "$rc"
