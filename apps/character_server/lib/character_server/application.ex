defmodule CharacterServer.Application do
  @moduledoc """
  场景无关角色与经济权威域 OTP 应用。

  强一致读写（背包、装备、施法账、货币、市集、合约、蓝图授权）由 PostgreSQL 行锁 + 单库 ACID 直接承接，
  不设无状态单点 GenServer 瓶颈；本监督树仅运行确需活性维护的守护进程：
  - `CharacterServer.EquipmentNotifier`：跨 Zone 在线装备失效通知订阅表；
  - `CharacterServer.Market.Maintainer`：周期性清扫到期挂单/合约并幂等补充枢纽种子流动性。
  """
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {CharacterServer.EquipmentNotifier, name: CharacterServer.EquipmentNotifier},
      {CharacterServer.Market.Maintainer, name: CharacterServer.Market.Maintainer}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: CharacterServer.Supervisor)
  end
end
