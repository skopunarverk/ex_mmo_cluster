defmodule SceneServer.Movement.CombatAccess do
  @moduledoc "工具候选与命中提交共用的主权只读入口。解析器只接收服务端角色快照，保留完整 `CombatLegality` 判词。"
  require Logger
  alias MmoContracts.Harm
  alias WorldServer.Sovereignty

  @doc "按战斗范围和本次接纳位置裁决，返回完整 `CombatLegality` 判词与后果。主权查询失败时显式拒绝。"
  @spec evaluate(term(), map(), map(), (map(), map() -> map()) | nil) ::
          {:ok, map()} | {:error, atom()}
  def evaluate(world, actor, target, resolver) do
    if Harm.in_scope?(target.scope, actor.position, target.position) and
         (actor.cid == 0 or not is_map_key(actor, :combat_scope) or
            Harm.in_scope?(actor.combat_scope, actor.position, target.position)) do
      evaluate_context(world, actor, target, resolver)
    else
      {:error, :outside_scope}
    end
  end

  defp evaluate_context(world, actor, target, resolver) do
    ctx =
      if resolver do
        resolver.(actor, target)
      else
        context(world, actor, target)
      end

    case Harm.evaluate_harm(target.scope, actor.position, target.position, ctx) do
      {:ok, verdict} ->
        {:ok, verdict}

      {:error, :outside_scope} ->
        {:error, :outside_scope}

      {:error, reason} ->
        Logger.info("combat_denied source=#{actor.cid} target=#{target.id} reason=#{reason}")
        {:error, reason}
    end
  catch
    kind, reason ->
      Logger.error(
        "combat_lookup_failed source=#{actor.cid} target=#{target.id} reason=#{inspect({kind, reason})}"
      )

      {:error, :combat_lookup_failed}
  end

  @doc "仅用于候选过滤的布尔快捷入口，复用 `evaluate/4`。"
  def permitted?(world, actor, target, resolver),
    do: match?({:ok, %{damage_allowed?: true}}, evaluate(world, actor, target, resolver))

  @doc "判断角色当前位置是否处于城区（`:city`）或中立停火飞地，供外源热/间接伤害阻断使用。"
  def city_safe?(world, target, resolver) do
    probe_actor = %{
      cid: 0,
      position: target.position,
      controller: :player,
      world_id: Map.get(target, :world_id, "qinglan")
    }

    ctx =
      if resolver do
        resolver.(probe_actor, target)
      else
        context(world, probe_actor, target)
      end

    is_map(ctx) and
      (get_in(ctx, [:zone, :security_tier]) == :city or Map.get(ctx, :in_order_enclave?, false))
  catch
    _, _ -> false
  end

  @doc "向 canonical World 节点的 `WorldServer.Enforcement` 上报犯罪判词，跨节点不阻断热路径。"
  def report_crime(world, attrs) when is_map(attrs) do
    authority = VoxelRegion.World.authority_ref(world || VoxelRegion.World)
    host = if authority, do: node(authority), else: node()

    if host != node() or Process.whereis(WorldServer.Enforcement) != nil do
      :erpc.call(host, WorldServer.Enforcement, :record_crime, [attrs], 5_000)
    else
      :ok
    end
  catch
    _, _ -> :ok
  end

  # Scene 可能在 peer 节点，主权及账本始终在 canonical World 节点。只跨节点传递必要字段。
  defp context(world, actor, target) do
    authority = VoxelRegion.World.authority_ref(world || VoxelRegion.World)
    host = if authority, do: node(authority), else: node()

    if host != node() or Process.whereis(Sovereignty) != nil or
         Process.whereis(WorldServer.Supervisor) != nil do
      source =
        Map.take(actor, [
          :cid,
          :kind,
          :position,
          :controller,
          :guild_id,
          :nation_id,
          :enforcing_target_id,
          :militia?,
          :nations_at_war?
        ])

      victim =
        Map.take(target, [
          :id,
          :position,
          :kind,
          :guild_id,
          :nation_id,
          :flags,
          :zone_reputation,
          :militia?
        ])

      args = [
        Sovereignty,
        target[:combat_view] || authority,
        Map.get(actor, :world_id, "qinglan"),
        source,
        victim
      ]

      :erpc.call(host, Sovereignty, :combat_context, args, 5_000)
    end
  end
end
