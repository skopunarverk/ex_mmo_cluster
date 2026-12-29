defmodule VoxelRegion.World.MovableSync do
  @moduledoc "按会话 L0 窗口投影门禁提示和过渡；静态公开且无管理权时省略默认行。"
  alias VoxelRegion.Access
  alias VoxelRegion.World.{MovableParts, Prefabs}
  alias MmoContracts.Voxel.MovablePartSync
  alias MmoContracts.Session.Outbound
  @doc "仅用于只读观察探针。正式会话由 canonical 窗口自动订阅，不另行读取 World。"
  def window(s, gate, identity, box, actor) do
    unless Map.has_key?(s.movable_subs, gate), do: Process.monitor(gate)

    sub = %{
      identity: identity,
      box: box,
      actor: Map.take(actor, [:cid, :guild_id, :guild_permissions])
    }

    observe(put_in(s.movable_subs[gate], sub), gate, sub, nil, freeze(s, box))
  end

  defp observe(s, gate, sub, before, current) do
    case message(before, current, sub.actor, sub.identity, s.movable_frame + 1, s.seq) do
      nil ->
        s

      msg ->
        Outbound.reliable(gate, sub.identity, :voxel, msg)
        %{s | movable_frame: msg.frame}
    end
  end

  @doc "在碰撞切点冻结与会话无关的最小提示输入，锁策略只在服务端求值。"
  def freeze(s, box) do
    for {{parent, _} = key, p} <- Map.get(s, :movable_parts, %{}),
        is_map_key(s.instances, parent),
        is_map_key(s.instances, p.leaf_id),
        visible?(s, p, box),
        into: %{} do
      meta = MovableParts.meta(s, parent)
      holder = if meta.fixed_cells != [], do: Access.movable_holder(s.protection, meta)
      {key, {holder, p.lock_policy, p.state, p.leaf_id, if(p.transit, do: start(key, p))}}
    end
  end

  defp visible?(_s, %{transit: %{solid: solid}}, box),
    do: VoxelRegion.PropertyObservation.solid_in_window?(solid, box)

  defp visible?(s, p, box),
    do:
      Enum.any?(
        Prefabs.subtree_cells(s, [p.leaf_id]),
        &VoxelRegion.PropertyObservation.contains?(&1, box)
      )

  @doc "按相同 L0 窗口只携带变更行，保留删除墓碑。"
  def publish(before, s) do
    if (map_size(before.movable_parts) == 0 and map_size(s.movable_parts) == 0) or
         (before.movable_parts == s.movable_parts and before.protection == s.protection and
            before.refined_owners == s.refined_owners and
            before.macro_owner_cells == s.macro_owner_cells and before.instances == s.instances) do
      {s, %{}}
    else
      s =
        Enum.reduce(s.movable_subs, s, fn {gate, sub}, s ->
          observe(s, gate, sub, freeze(before, sub.box), freeze(s, sub.box))
        end)

      changes =
        for box <- Enum.uniq(Map.values(s.canonical_subs)),
            prev = freeze(before, box),
            curr = freeze(s, box),
            prev != curr,
            into: %{} do
          rows =
            for k <- Map.keys(Map.merge(prev, curr)),
                prev[k] != curr[k],
                into: %{},
                do: {k, curr[k]}

          {box, rows}
        end

      {s, changes}
    end
  end

  defp project(nil, _), do: %{}

  defp project(view, principal) do
    for {key, {holder, policy, state, id, transit}} <- view, into: %{} do
      flag = fn action, n ->
        if holder && Access.movable_access(principal, holder, policy, action) == :ok,
          do: n,
          else: 0
      end

      flags = flag.(:operate, 1) + flag.(:manage, 2) + if(state == :open, do: 4, else: 0)

      lock = %{
        key: key,
        present: 1,
        lock_mode: MmoContracts.MovableParts.index(policy.mode),
        flags: flags
      }

      {key, {lock, transit, id}}
    end
  end

  @doc "按角色此时的组织权限投影已冻结的窗口值。"
  def message(before, current, actor, identity, frame, seq) do
    principal = Access.character_principal(actor)
    prev = project(before, principal)
    curr = project(current, principal)
    keys = Map.keys(Map.merge(prev, curr)) |> Enum.sort()

    {locks, rows} =
      Enum.reduce(keys, {[], []}, fn k, {locks, rows} ->
        {old, t, id} = Map.get(prev, k, {nil, nil, nil})
        {lock, next, _} = Map.get(curr, k, {nil, nil, nil})

        locks =
          cond do
            old == lock -> locks
            lock == nil -> [%{old | present: 0} | locks]
            old == nil and lock.lock_mode == 0 and lock.flags == 1 -> locks
            true -> [lock | locks]
          end

        rows =
          cond do
            next == t ->
              rows

            next == nil ->
              [%{key: k, phase: 2, leaf_id: id, end_seq: if(lock, do: seq, else: 0)} | rows]

            true ->
              [next | rows]
          end

        {locks, rows}
      end)

    if before == nil or locks != [] or rows != [] do
      %MovablePartSync{
        identity: identity,
        frame: frame,
        full_replace: if(before, do: 0, else: 1),
        locks: Enum.reverse(locks),
        transitions: Enum.reverse(rows)
      }
    end
  end

  defp start(key, %{leaf_id: id, transit: t}) do
    solid = t.solid

    {kind, motion} =
      case solid.motion_kind do
        :linear ->
          {1, Tuple.to_list(solid.vel_mps)}

        :revolute ->
          {2, Tuple.to_list(solid.center_m) ++ Tuple.to_list(solid.axis) ++ [solid.omega_rad_s]}
      end

    %{
      phase: 1,
      key: key,
      leaf_id: id,
      definition_id: t.snapshot.row.definition_id,
      start_seq: solid.seq,
      anchor: t.from.anchor,
      orientation: t.from.orientation,
      motion_kind: kind,
      motion: motion,
      t0_us: solid.t0_us,
      t1_us: solid.t1_us,
      mask: t.snapshot.mask
    }
  end
end
