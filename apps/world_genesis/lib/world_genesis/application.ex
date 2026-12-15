defmodule WorldGenesis.Application do
  @moduledoc """
  独立创世引导应用（`world_genesis`）的 OTP 入口。

  在唯一发布 `voxim_server` 中位于 `world_server` / `auth_server` 之后、`gate_server` 与 `npc_server` 之前启动：
  - 配了 `VOXIM_GENESIS_PATH`（`:world_genesis, :genesis_path`）时，同步执行 `WorldGenesis.Boot` 门禁收敛；
  - 校验失败立即中止发布启动（fail-fast），绝不向玩家开放残缺世界；
  - 收敛完成后 `gate_server` 开放 QUIC 流量，`npc_server` 自动拉起已落库的创世居民。
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = WorldGenesis.Boot.child_specs()
    Supervisor.start_link(children, strategy: :one_for_one, name: WorldGenesis.Supervisor)
  end
end
