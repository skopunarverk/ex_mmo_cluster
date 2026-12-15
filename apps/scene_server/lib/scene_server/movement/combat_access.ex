defmodule SceneServer.Movement.CombatAccess do
  @moduledoc "工具候选与命中提交共用的主权只读入口。解析器只接收服务端角色快照。"
  require Logger
  alias MmoContracts.Harm
  alias WorldServer.Sovereignty

  @doc "按战斗范围和本次接纳位置裁决。已启用的主权查询失败时拒绝命中。"
  def permitted?(world, actor, target, resolver) do
    ctx =
      if resolver do
        resolver.(actor, target)
      else
        context(world, actor, target)
      end

    case Harm.evaluate_harm(target.scope, actor.position, target.position, ctx) do
      {:ok, _} ->
        true

      {:error, :outside_scope} ->
        false

      {:error, reason} ->
        Logger.info("combat_denied source=#{actor.cid} target=#{target.id} reason=#{reason}")
        false
    end
  catch
    kind, reason ->
      Logger.error(
        "combat_lookup_failed source=#{actor.cid} target=#{target.id} reason=#{inspect({kind, reason})}"
      )

      false
  end

  # Scene 可能在 peer 节点，主权及账本始终在 canonical World 节点。只跨节点传递必要字段。
  defp context(world, actor, target) do
    authority = VoxelRegion.World.authority_ref(world || VoxelRegion.World)
    host = if authority, do: node(authority), else: node()

    if host != node() or Process.whereis(Sovereignty) != nil or
         Process.whereis(WorldServer.Supervisor) != nil do
      source = Map.take(actor, [:position, :controller, :guild_id, :nation_id])
      victim = Map.take(target, [:position, :kind, :guild_id, :nation_id])
      args = [Sovereignty, authority, Map.get(actor, :world_id, "qinglan"), source, victim]
      :erpc.call(host, Sovereignty, :combat_context, args, 5_000)
    end
  end
end
