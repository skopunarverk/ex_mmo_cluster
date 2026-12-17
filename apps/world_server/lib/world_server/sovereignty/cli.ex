defmodule WorldServer.Sovereignty.CLI do
  @moduledoc """
  全局系统功能（Sov-Ops / 设计稿 §7）：国家主权、公会 RBAC、主权核心、心血保护与正式宣战的统一只读 CLI / RPC 诊断入口。

  所有函数均为无副作用只读查询，直接聚合各权威 owner 的当前真值，供 `release rpc`、运维排障与自动化验收直接调用。
  """

  alias DataService.{GuildWars, Orgs, PlotVaults}
  alias MmoContracts.CombatLegality
  alias WorldServer.{Sovereignty, SovereigntyHub}

  @doc """
  联合查询指定世界宏格 `{x, z}` 的行政分区属性与绑定的零安主权核心实时状态。
  """
  @spec inspect_zone(String.t(), {integer(), integer()}, keyword()) :: map()
  def inspect_zone(world_id, {x, z}, opts \\ [])
      when is_binary(world_id) and is_integer(x) and is_integer(z) do
    sov_server = Keyword.get(opts, :sovereignty_server, Sovereignty)
    hub_server = Keyword.get(opts, :hub_server, SovereigntyHub)

    zone = Sovereignty.inspect_zone(sov_server, world_id, {x, z})

    hub =
      if zone.zone_id do
        hub_server
        |> SovereigntyHub.list_hubs(world_id)
        |> Enum.find(&(&1.zone_id == zone.zone_id))
      else
        nil
      end

    count = Sovereignty.zone_unit_count(sov_server, world_id, zone.zone_id)

    Map.merge(zone, %{
      hub: hub,
      unit_count: count,
      scale_tier: MmoContracts.SovereigntyHub.territory_scale_tier(count)
    })
  end

  @doc "列出指定世界全部未失效的零安主权核心（含燃料余量、易伤窗口与下次跃迁时间）。"
  @spec list_hubs(String.t(), keyword()) :: [map()]
  def list_hubs(world_id, opts \\ []) when is_binary(world_id) do
    hub_server = Keyword.get(opts, :hub_server, SovereigntyHub)
    SovereigntyHub.list_hubs(hub_server, world_id)
  end

  @doc "输出角色完整政治主链、公会职位原子权限以及全部已注册行业行会（含冒险者公会职阶与声望）。"
  @spec inspect_member(pos_integer()) :: map() | nil
  def inspect_member(cid) when is_integer(cid) and cid > 0 do
    Orgs.inspect_member(cid)
  end

  @doc "列出指定世界当前仍处于 `:frozen_grace` 冻结宽限期的保护区记录。"
  @spec list_frozen_plots(String.t()) :: [map()]
  def list_frozen_plots(world_id) when is_binary(world_id) do
    PlotVaults.list_frozen_records(world_id)
  end

  @doc "列出指定持有者（`{:character, cid}` 或 `{:guild, gid}`）安全寄存库中的 `VXPL` 地块包摘要。"
  @spec list_vaults({:character, pos_integer()} | {:guild, pos_integer()}) :: [map()]
  def list_vaults(holder) do
    holder
    |> PlotVaults.list_vaults()
    |> Enum.map(&Map.drop(&1, [:vxpl_bytes]))
  end

  @doc "列出全服当前处于预告期或交战期的正式公会/联盟战争。"
  @spec list_wars() :: [map()]
  def list_wars do
    GuildWars.list_open_wars()
  end

  @doc "只读推演并解释一次战斗/破坏性作用的合法性十关判定结果。"
  @spec explain_combat_legality(map()) :: CombatLegality.verdict()
  def explain_combat_legality(ctx) when is_map(ctx) do
    CombatLegality.evaluate(ctx)
  end
end
