defmodule SceneServer.Movement.FloatingIslandBridge do
  @moduledoc """
  `SceneServer.Movement.Player` 与活跃浮空岛协调器之间的薄桥接模块（零循环依赖 `world_server`）。

  职责：
  1. 订阅活跃浮空岛锚点变更，提供 `CollisionStream` 只读碰撞叠加入参；
  2. 将权威锚点快照投影为 Hello 62 `%Session.FloatingIslandState{}`；
  3. 换泊时判定玩家是否处于旧岛包络内并计算随岛平移新落点；
  4. 支持主世界 ↔ 浮空岛跨世界传送信标出发校验与提交（按实时锚点动态计距与读条）。
  """

  require Logger
  alias MmoContracts.FloatingIsland

  @default_coordinator :"Elixir.WorldServer.FloatingIsland.Galaxia"

  @doc "发现并订阅活跃浮空岛协调器（优先显式注入，其次本节点，再次 `:global` 跨节点发现；未启用浮空岛时返回 `nil`）。"
  @spec attach(keyword()) :: map() | nil
  def attach(opts \\ []) do
    coord =
      Keyword.get(opts, :floating_island) ||
        Process.whereis(@default_coordinator) ||
        global_whereis(@default_coordinator)

    case coord do
      nil ->
        if get_in(opts, [:import, :had_floating_island]), do: unavailable(:missing_coordinator)

      pid ->
        try do
          with {:ok, %{active_anchor: _} = snap} <-
                 GenServer.call(pid, {:subscribe, self()}, 5_000),
               %{island: _, island_world: world} = routing when not is_nil(world) <-
                 GenServer.call(pid, :routing_info, 5_000) do
            %{coordinator: pid, snap: snap, routing: routing}
          else
            error -> unavailable(error)
          end
        catch
          :exit, reason -> unavailable(reason)
        end
    end
  end

  defp unavailable(reason) do
    Logger.warning("floating_island_attach_failed reason=#{inspect(reason)}")
    %{unavailable: reason}
  end

  defp global_whereis(name) do
    case :global.whereis_name(name) do
      pid when is_pid(pid) -> pid
      :undefined -> nil
    end
  end

  @doc "构建传入 `VoxelRegion.CollisionStream` 的只读浮空岛叠加参数。"
  @spec stream_spec(map() | nil) :: map() | nil
  def stream_spec(nil), do: nil

  def stream_spec(%{routing: %{island: island, island_world: iw}, snap: %{active_anchor: anchor}})
      when iw != nil do
    %{island: island, anchor: anchor, island_world: iw}
  end

  def stream_spec(_), do: nil

  @doc "将当前浮空岛快照编码为 Hello 62 `:control` 消息。"
  def wire_msg(_, %{unavailable: _}), do: nil
  def wire_msg(identity, %{snap: snap}), do: FloatingIsland.wire_state_msg(identity, snap)

  @doc "收到 `{:floating_island_anchor, new_snap}` 后更新桥接状态，并判定岛上玩家是否需随岛平移。"
  @spec on_anchor_update(map(), map(), FloatingIsland.vec3f() | nil) ::
          {map(), {:ride, FloatingIsland.vec3f()} | :stay}
  def on_anchor_update(%{unavailable: _} = bridge, _, _), do: {bridge, :stay}

  def on_anchor_update(
        %{snap: %{active_anchor: old_anchor}, routing: %{island: island} = routing} = bridge,
        %{active_anchor: new_anchor} = new_snap,
        player_pos
      ) do
    updated = %{bridge | snap: new_snap, routing: %{routing | active_anchor: new_anchor}}

    ride =
      if new_anchor != old_anchor and player_pos != nil and
           FloatingIsland.contains_main_point?(player_pos, island, old_anchor, 16) do
        {ox, oy, oz} = old_anchor
        {nx, ny, nz} = new_anchor
        {px, py, pz} = player_pos
        {:ride, {px + (nx - ox), py + (ny - oy), pz + (nz - oz)}}
      else
        :stay
      end

    {updated, ride}
  end

  @doc "按落地时同一个权威锚点判断实际位置是否跨越岛域。"
  def crossed?(%{unavailable: _}, _, _), do: false
  def crossed?(nil, _, _), do: false

  def crossed?(%{routing: %{island: island}, snap: %{active_anchor: anchor}}, from, to) do
    FloatingIsland.contains_main_point?(from, island, anchor) !=
      FloatingIsland.contains_main_point?(to, island, anchor)
  end

  @doc "判断信标传送请求是否涉及浮空岛跨世界路由。"
  @spec cross_world_beacon?(map() | nil, map()) :: boolean()
  def cross_world_beacon?(nil, _request), do: false

  def cross_world_beacon?(%{snap: %{island_id: id}}, %{from: from, to: to}) do
    prefix = id <> ":"
    String.starts_with?(from, prefix) or String.starts_with?(to, prefix)
  end

  def cross_world_beacon?(_, _), do: false

  @doc "异步执行跨世界传送信标出发校验（Hello 63 支持 `from == \"\"` 从主世界任意位置无源信标出发），结果以 `{:beacon_prepared, key, result}` 发回调用方 Player。"
  def prepare_beacon_async(
        %{
          routing: %{island: island, main_world: main_w, island_world: island_w} = routing,
          snap: %{active_anchor: anchor}
        },
        key,
        actor,
        %{from: "", to: wire_to}
      ) do
    owner = self()
    public_beacons = Map.get(routing, :public_beacons, MapSet.new())

    spawn(fn ->
      {to_w, to_id} = FloatingIsland.parse_wire_beacon_id(wire_to, island.id)
      check_attuned? = not (to_w == island.id and MapSet.member?(public_beacons, to_id))

      res =
        with {:ok, dst_pid} <- resolve_world(to_w, main_w, island.id, island_w),
             {:ok, dest} <-
               VoxelRegion.World.beacon_check_destination(dst_pid, actor.cid, to_id,
                 check_attuned: check_attuned?
               ),
             {:ok, dist_m} <-
               FloatingIsland.cross_world_distance_m(
                 "main",
                 actor.position,
                 to_w,
                 dest.core_m,
                 island.id,
                 anchor
               ) do
          {:ok, dest.windup_base_s + dest.windup_per_km_s * (dist_m / 1000.0)}
        end

      send(owner, {:beacon_prepared, key, res})
    end)
  end

  def prepare_beacon_async(
        %{
          routing: %{island: island, main_world: main_w, island_world: island_w} = routing,
          snap: %{active_anchor: anchor}
        },
        key,
        actor,
        %{from: wire_from, to: wire_to}
      ) do
    owner = self()
    public_beacons = Map.get(routing, :public_beacons, MapSet.new())

    spawn(fn ->
      {from_w, from_id} = FloatingIsland.parse_wire_beacon_id(wire_from, island.id)
      {to_w, to_id} = FloatingIsland.parse_wire_beacon_id(wire_to, island.id)
      check_attuned? = not (to_w == island.id and MapSet.member?(public_beacons, to_id))

      res =
        with :ok <- if(from_w == to_w and from_id == to_id, do: {:error, :same_beacon}, else: :ok),
             {:ok, src_pid} <- resolve_world(from_w, main_w, island.id, island_w),
             {:ok, dst_pid} <- resolve_world(to_w, main_w, island.id, island_w),
             local_actor = localize_actor(actor, from_w, island.id, anchor),
             {:ok, source} <- VoxelRegion.World.beacon_check_source(src_pid, local_actor, from_id),
             {:ok, dest} <-
               VoxelRegion.World.beacon_check_destination(dst_pid, actor.cid, to_id,
                 check_attuned: check_attuned?
               ),
             {:ok, dist_m} <-
               FloatingIsland.cross_world_distance_m(
                 from_w,
                 source.core_m,
                 to_w,
                 dest.core_m,
                 island.id,
                 anchor
               ) do
          {:ok, source.windup_base_s + source.windup_per_km_s * (dist_m / 1000.0)}
        end

      send(owner, {:beacon_prepared, key, res})
    end)
  end

  @doc "异步执行跨世界传送信标落点提交，将浮空岛局部落点换算为主世界统一坐标后以 `{:beacon_committed, key, result}` 发回。"
  def commit_beacon_async(
        %{
          routing: %{island: island, main_world: main_w, island_world: island_w},
          snap: %{active_anchor: anchor}
        },
        key,
        actor,
        %{to: wire_to}
      ) do
    owner = self()

    spawn(fn ->
      {to_w, to_id} = FloatingIsland.parse_wire_beacon_id(wire_to, island.id)

      res =
        with {:ok, dst_pid} <- resolve_world(to_w, main_w, island.id, island_w),
             {:ok, %{landing: landing}} <-
               VoxelRegion.World.beacon_check_destination(dst_pid, actor.cid, to_id,
                 check_attuned: false
               ) do
          main_landing =
            if to_w == island.id do
              FloatingIsland.local_to_main(landing, anchor)
            else
              landing
            end

          {:ok, main_landing}
        end

      send(owner, {:beacon_committed, key, res})
    end)
  end

  @doc "当角色站在浮空岛包络内且物理着地时，向岛世界只读查询脚下实体整宏格材质与岛内保护写权，供主世界施法脚下裁决。"
  @spec footing(map() | nil, map(), boolean()) :: {:ok, map() | nil} | {:error, term()}
  def footing(nil, _actor, _grounded?), do: {:ok, nil}
  def footing(_bridge, _actor, false), do: {:ok, nil}
  def footing(%{unavailable: _}, _, true), do: {:error, :island_unavailable}

  def footing(
        %{
          routing: %{island: island, island_world: island_w},
          snap: %{active_anchor: anchor}
        },
        %{feet: {fx, fy, fz} = feet} = actor,
        true
      ) do
    if FloatingIsland.contains_main_point?(feet, island, anchor, 16) do
      local_feet = FloatingIsland.main_to_local(feet, anchor)
      main_cell = {floor(fx), floor(fy + 0.5) - 1, floor(fz)}

      try do
        case VoxelRegion.World.footing_at(island_w, actor, local_feet) do
          {:ok, %{material: material, writable: writable?}} ->
            {:ok, %{material: material, main_cell: main_cell, writable: writable?}}

          {:error, :no_footing} ->
            {:ok, nil}

          {:error, _} = error ->
            error
        end
      catch
        :exit, {:timeout, _} -> {:error, :island_timeout}
        :exit, {:noproc, _} -> {:error, :island_unavailable}
        :exit, reason -> {:error, {:island_query_failed, reason}}
      end
    else
      {:ok, nil}
    end
  end

  defp resolve_world("main", main_w, _id, _iw) when main_w != nil, do: {:ok, main_w}
  defp resolve_world(id, _main_w, id, iw) when iw != nil, do: {:ok, iw}
  defp resolve_world(_, _, _, _), do: {:error, :unknown_world}

  defp localize_actor(%{position: pos} = actor, world_id, island_id, anchor)
       when world_id == island_id do
    %{actor | position: FloatingIsland.main_to_local(pos, anchor)}
  end

  defp localize_actor(actor, _world_id, _island_id, _anchor), do: actor
end
