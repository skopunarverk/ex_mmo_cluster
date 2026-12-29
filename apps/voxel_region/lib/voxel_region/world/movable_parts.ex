defmodule VoxelRegion.World.MovableParts do
  @moduledoc "可动件状态机。静止时只持有身份和门禁；在途冻结活格、属性与单次运动轨迹。"
  require Logger
  alias VoxelRegion.{Access, Damage}

  alias VoxelRegion.World.{
    Clock,
    Prefabs,
    Production,
    Tools,
    Fine,
    Pages,
    Edits,
    PageLoad,
    Payloads
  }

  alias VoxelRegion.World.MovableGeometry, as: Geometry
  alias MmoContracts.MovableParts, as: Contract

  # 已通过启动检查的目标在过渡中仍可能被占用、吃满 Fine 配额或改变地权。
  # 这些业务拒绝只影响本组，不应作为底层 IO 故障暂停世界。
  @landing_blocks [
    :blocked_by_terrain,
    :density_exceeded,
    :protected_region,
    :protected_region_frozen,
    :invalid_coordinate,
    :outside_shard
  ]

  @doc "按 preorder 身份登记直接绑定的子叶，嵌套框架同理。"
  def register(s, nodes) do
    Enum.reduce(nodes, s, fn {id, row}, s ->
      parent = s.instances[row.parent_id]

      joints =
        if parent,
          do: Map.get(s.prefabs[parent.definition_id], :movable_joints, []),
          else: []

      case Enum.find(joints, &(&1.child_slot == row.component_slot)) do
        nil ->
          s

        j ->
          key = {row.parent_id, j.child_slot}
          {holder, _} = Access.movable_holder(s.protection, meta(s, row.parent_id))

          mode =
            if match?({k, _} when k in [:guild, :order], holder), do: :org_members, else: :public

          policy = %{v: 1, mode: mode, required_perm: nil, allow_rules: []}

          put_in(s.movable_parts[key], %{
            state: :closed,
            leaf_id: id,
            lock_policy: policy,
            transit: nil
          })
      end
    end)
  end

  @doc "从当前固定格和地权计算提示与操作权限。"
  def meta(s, id), do: Map.put(s.instances[id], :fixed_cells, Geometry.fixed(s, id))

  defp group(s, {parent, slot}) do
    d = s.prefabs[s.instances[parent].definition_id]
    j = Enum.find(d.movable_joints, &(&1.child_slot == slot))

    for joint <- d.movable_joints,
        joint.child_slot == slot or (j.group_id > 0 and joint.group_id == j.group_id),
        key = {parent, joint.child_slot},
        part = s.movable_parts[key] do
      ref = joint.ref
      {key, part, joint, ref}
    end
  end

  defp flip(:open), do: :closed
  defp flip(:closed), do: :open
  defp now(s), do: s.mechanism_epoch_us + Clock.monotonic(s) * 1000

  @doc "跨页前先按树定位，再加载两端及其祖页。"
  def needs(s, {id, _} = key) do
    cond do
      not Map.has_key?(s.movable_parts, key) ->
        {[], []}

      not Pages.tree_complete?(s, id) ->
        {[], [id]}

      true ->
        cells =
          for {_, part, j, ref} <- group(s, key),
              snap =
                if(part.transit, do: part.transit.snapshot, else: Geometry.shape(s, part.leaf_id)),
              phase <- [:closed, :open],
              pose = Geometry.pose(s.instances[id], ref, j, phase),
              cell <- Geometry.project(snap, pose).cells,
              do: cell

        {Edits.edit_keys(Enum.uniq(cells)), [id]}
    end
  end

  @doc "刷新角色后按连接防重，开合和改锁不借用建造权。"
  def intent(s, actor, r, definitions) do
    with {:ok, a} <- Tools.current_actor(actor) do
      Production.with_build_session(s, a, r, fn ->
        key = {r.parent_id, r.child_slot}

        with %{} = part <- s.movable_parts[key],
             parent = meta(s, r.parent_id),
             principal = Access.character_principal(a),
             true <- part.transit == nil || {:error, :busy},
             true <- parent.fixed_cells != [] || {:error, :frame_missing},
             cells = Prefabs.subtree_cells(s, [part.leaf_id]),
             true <- cells != [] || {:error, :leaf_destroyed},
             true <-
               Geometry.reachable?(s, a.position, [r.parent_id, part.leaf_id]) ||
                 {:error, :out_of_reach},
             :ok <-
               Access.authorize_movable_part(
                 principal,
                 s.protection,
                 parent,
                 part.lock_policy,
                 if(r.action == 3, do: :manage, else: :operate)
               ) do
          rows = group(s, key)

          cond do
            r.action == 3 ->
              {holder, _} = Access.movable_holder(s.protection, parent)

              if r.param in [0, 3] or match?({k, _} when k in [:guild, :order], holder) do
                next =
                  Enum.reduce(rows, s, fn {k, _, _, _}, acc ->
                    put_in(acc.movable_parts[k].lock_policy.mode, Contract.mode(r.param))
                  end)

                commit(s, next, [], [])
              else
                {:error, :invalid_lock_mode}
              end

            Enum.any?(rows, fn {_, _, j, _} -> j.trigger_mode != :manual end) ->
              {:error, :signal_only}

            {r.action, part.state} in [{1, :open}, {2, :closed}] ->
              {:ok, s}

            true ->
              ids =
                for {_, p, _, _} <- rows,
                    row = s.instances[p.leaf_id],
                    not Map.has_key?(row, :fine),
                    uniq: true,
                    do: row.definition_id

              cond do
                ids != [] and is_nil(definitions) -> {:prepare_movable, ids}
                not Enum.all?(ids, &Map.has_key?(definitions, &1)) -> {:error, :stale_target}
                true -> start(s, rows, parent, definitions)
              end
          end
        else
          nil -> {:error, :leaf_destroyed}
          error -> error
        end
      end)
    else
      error -> {:reply, error, s}
    end
  end

  defp start(s, rows, parent, definitions) do
    t0 = now(s)

    prepared =
      Enum.map(Enum.with_index(rows), fn {{key, p, j, ref}, n} ->
        id = p.leaf_id
        snap = Geometry.freeze(s, id, definitions)
        from = Map.take(s.instances[id], [:anchor, :orientation])
        to = Geometry.pose(parent, ref, j, flip(p.state))
        geo = Geometry.project(snap, from)

        bill =
          if parent[:placed_by] && not VoxelRegion.World.ProfileGate.creative_supply?(s),
            do: Geometry.refund(s, id, geo),
            else: %{}

        tr = %{
          from: from,
          to: to,
          target: flip(p.state),
          snapshot: snap,
          bill: bill,
          phase_refunds: if(map_size(bill) > 0, do: Geometry.phase_refunds(s, id, geo), else: []),
          reverse: false,
          solid: Geometry.solid(geo, parent, j, flip(p.state), s.seq + 1, n, t0)
        }

        {key, %{p | transit: tr}, geo}
      end)

    geos = for {_, p, g} <- prepared, do: {p.leaf_id, g}

    cond do
      Enum.any?(geos, fn {_, geo} -> Enum.any?(geo.cells, &Map.has_key?(s.liquid_units, &1)) end) ->
        {:error, :blocked_by_terrain}

      Enum.any?(geos, fn {_, geo} -> Geometry.attached?(s, geo) end) ->
        {:error, :blocked_by_attachment}

      true ->
        with :ok <-
               Access.authorize_movable_cells(
                 s.protection,
                 parent,
                 Enum.flat_map(geos, fn {_, geo} -> geo.cells end)
               ) do
          {moving, next} =
            Enum.map_reduce(prepared, s, fn {key, p, geo}, next ->
              next = Geometry.extract(next, p.leaf_id, geo)
              {{key, p}, put_in(next.movable_parts[key], p)}
            end)

          with {:ok, _} <- try_land(next, moving), do: commit(s, next, geos, [])
        end
    end
  end

  defp try_land(s, moving) do
    [{{parent, _}, _} | _] = moving
    frame = meta(s, parent)

    Enum.reduce_while(moving, {:ok, s}, fn {_, %{leaf_id: id, transit: t}}, {:ok, s} ->
      geo = Geometry.project(t.snapshot, t.to)

      cond do
        not Enum.all?(geo.cells, &Edits.valid_edit_coord?/1) ->
          {:halt, {:error, :invalid_coordinate}}

        s.shard_bounds != nil and
            not Enum.all?(geo.cells, &VoxelRegion.ShardBounds.owns_cell?(s.shard_bounds, &1)) ->
          {:halt, {:error, :outside_shard}}

        true ->
          case with(
                 :ok <- Access.authorize_movable_cells(s.protection, frame, geo.cells),
                 do: Geometry.insert(s, id, geo)
               ) do
            {:ok, s} -> {:cont, {:ok, s}}
            error -> {:halt, error}
          end
      end
    end)
  end

  defp commit(s, next, geos, rows, extra \\ %{}) do
    fine = for {id, %{row: %{fine: _} = r}} <- geos, do: {id, r}
    {next, keys} = Fine.view(next, fine)
    cells = Enum.flat_map(geos, fn {_, g} -> g.cells end) |> Enum.uniq()

    frozen =
      for r <- VoxelRegion.World.Canonical.damage_rows_in(s, s, MapSet.new(cells)),
          Enum.any?(geos, fn {id, _} -> id == r.owner end),
          into: MapSet.new(),
          do: Damage.key(r)

    settlement =
      Map.merge(extra, %{
        fine_keys: keys,
        fine_solid_cells: Enum.flat_map(fine, fn {_, r} -> Fine.macros(r) end),
        property_states: rows,
        prefab_phase_preserved: frozen,
        movable_commit: true
      })

    case Prefabs.prefab_reply(s, next, :system, cells, settlement) do
      {:reply, {:ok, _}, next} -> {:ok, next}
      {:reply, error, _} -> error
    end
  end

  @doc "只对当前过渡生成运动碰撞。"
  def transit_solids_map(s) do
    for key <- Map.get(s, :movable_active, []),
        solid = s.movable_parts[key].transit.solid,
        into: %{},
        do: {{solid.seq, solid.n}, solid}
  end

  defp moving(s, seq),
    do:
      for(k <- s.movable_active, p = s.movable_parts[k], p.transit.solid.seq == seq, do: {k, p})
      |> Enum.sort()

  defp active(s), do: for({key, %{transit: t}} <- s.movable_parts, t != nil, do: key)

  @doc "只有关节提交才重建派生索引。各组按最长行程收口，全世界只保留最近一次到期。"
  def committed(%{movable_parts: same}, %{movable_parts: same} = s), do: s

  def committed(_, s), do: wake(%{s | movable_active: active(s)})

  @doc "装页完成或恢复模拟后按既有时窗重排，已有同一时窗的计时器保持不变。"
  def wake(%{page_load: %{sim: sim}} = s) when sim != nil, do: s

  def wake(%{movable_active: keys} = s) do
    deadlines =
      for k <- keys, solid = s.movable_parts[k].transit.solid, reduce: %{} do
        acc ->
          deadline = if solid.seq <= s.movable_recovery_cut, do: 0, else: solid.t1_us
          Map.update(acc, solid.seq, deadline, &max(&1, deadline))
      end

    earliest = Enum.min_by(deadlines, fn {seq, due} -> {due, seq} end, fn -> nil end)

    timer =
      case {s.movable_timer, earliest} do
        {{^earliest, _} = existing, _} ->
          existing

        {previous, _} ->
          if previous, do: Clock.cancel_timer(s, elem(previous, 1))

          if earliest do
            {seq, due} = earliest

            {earliest,
             Clock.send_after(s, self(), {:movable_due, seq}, max(0, ceil((due - now(s)) / 1000)))}
          end
      end

    %{s | movable_active: keys, movable_timer: timer}
  end

  @doc "跨页、拆除授权与冷启共用在途两端的实占足迹。"
  def endpoints(%{snapshot: snap, from: from, to: to}),
    do: Enum.uniq(Geometry.project(snap, from).cells ++ Geometry.project(snap, to).cells)

  @doc "钉住两端 L0 页及身份树，不依赖空闲页保留时长。"
  def dependencies(s) do
    keys = Map.get(s, :movable_active, [])

    pages =
      for key <- keys,
          cell <- endpoints(s.movable_parts[key].transit),
          uniq: true,
          do: {0, VoxelRegion.Spatial.region_of(cell)}

    {[], pages, Enum.map(keys, &elem(&1, 0)) |> Enum.uniq()}
  end

  @doc "到期页需求包含返程与目标。"
  def due_needs(s, seq) do
    case moving(s, seq) do
      [] -> {[], []}
      [{key, _} | _] -> needs(s, key)
    end
  end

  @doc "启动期间按日志端点装页并立即收口。"
  def recover(s) do
    # 回放水位前的在途组必须立即收口；IO 失败后重试仍属于冷启，不能重播旧世界的时钟。
    s = Map.put(%{s | movable_active: active(s)}, :movable_recovery_cut, s.seq)
    seqs = for {{seq, _}, _} <- transit_solids_map(s), uniq: true, do: seq

    cells =
      for key <- s.movable_active,
          cell <- endpoints(s.movable_parts[key].transit),
          uniq: true,
          do: cell

    ids = for {parent, _} <- s.movable_active, uniq: true, do: parent
    loaded = if ids == [], do: s, else: PageLoad.load_sync(s, Edits.edit_keys(cells), [], ids)

    Enum.reduce_while(Enum.sort(seqs), loaded, fn seq, s ->
      next = settle(s, seq)
      if PageLoad.failure(next), do: {:halt, next}, else: {:cont, next}
    end)
  end

  @doc "到期复核净空；一次反向过渡后仍受阻则解体。"
  def settle(s, seq) do
    cold = seq <= s.movable_recovery_cut

    case moving(s, seq) do
      [] ->
        s

      moving ->
        result =
          case finish(s, moving, cold) do
            {:error, :stale_character_material} ->
              # PG 已回滚整笔，重取角色快照一次，沿用同一事务号。
              Logger.warning(
                "movable_refund_retry start_seq=#{seq} reason=stale_character_material"
              )

              finish(s, moving, cold)

            other ->
              other
          end

        case result do
          {:ok, next} ->
            next

          {:error, reason} ->
            Logger.error("movable_settle_failed start_seq=#{seq} reason=#{inspect(reason)}")

            PageLoad.pause_simulation(
              %{s | movable_timer: nil},
              VoxelRegion.World.Closure.needs(s, {:movable_due, seq}),
              {:movable_settle_failed, seq, reason}
            )
        end
    end
  end

  defp finish(s, [{{parent, _}, first} | _] = moving, cold) do
    case try_land(s, moving) do
      {:ok, next} ->
        {next, geos, rows} =
          Enum.reduce(moving, {next, [], []}, fn {k, p}, {s, geos, rows} ->
            t = p.transit
            {s, restored} = Geometry.restore(s, p.leaf_id, t.snapshot, t.to)
            s = put_in(s.movable_parts[k], %{p | state: t.target, transit: nil})
            {s, [{p.leaf_id, Geometry.project(t.snapshot, t.to)} | geos], restored ++ rows}
          end)

        commit(s, next, geos, rows)

      {:error, reason}
      when reason in @landing_blocks and
             first.transit.reverse ->
        Logger.warning("movable_dismantle parent=#{inspect(parent)} reason=both_ends_blocked")
        cid = s.instances[parent][:placed_by]

        if cid do
          {:reply, reply, next} =
            VoxelRegion.CharacterBridge.run(s, cid, fn state ->
              case dismantle(state, moving, cid) do
                {:ok, next} -> {:reply, :ok, next}
                error -> {:reply, error, state}
              end
            end)

          if reply == :ok, do: {:ok, next}, else: reply
        else
          dismantle(s, moving, nil)
        end

      {:error, reason}
      when reason in @landing_blocks ->
        t0 = now(s)

        reversed =
          for {key, p} <- moving do
            t = p.transit
            {_, _, j, _} = Enum.find(group(s, key), &(elem(&1, 0) == key))

            solid =
              Geometry.solid(
                Geometry.project(t.snapshot, t.to),
                s.instances[parent],
                j,
                p.state,
                s.seq + 1,
                t.solid.n,
                t0
              )

            {key,
             %{
               p
               | transit: %{
                   t
                   | from: t.to,
                     to: t.from,
                     target: p.state,
                     reverse: true,
                     solid: solid
                 }
             }}
          end

        if cold,
          do: finish(s, reversed, true),
          else:
            commit(s, %{s | movable_parts: Map.merge(s.movable_parts, Map.new(reversed))}, [], [])

      {:error, _} = error ->
        error
    end
  end

  @doc "裁掉已退出世界的叶与框架对应的关节。"
  def drop(s, []), do: s

  def drop(s, ids) when is_map_key(s, :movable_parts) and map_size(s.movable_parts) > 0 do
    dead = MapSet.new(ids)

    %{
      s
      | movable_parts:
          Map.reject(s.movable_parts, fn {{id, _}, p} ->
            MapSet.member?(dead, id) or MapSet.member?(dead, p.leaf_id)
          end)
    }
  end

  def drop(s, _), do: s

  @doc "仅返回本笔永久拆掉的在途包；正常落定和反向轨迹均不结算。"
  def retired(before, state) do
    for key <- Map.get(before, :movable_active, []),
        not Map.has_key?(state.movable_parts, key),
        do: before.movable_parts[key].transit
  end

  defp dismantle(s, moving, cid) do
    next = Payloads.drop_instances(s, Enum.map(moving, fn {_, p} -> p.leaf_id end))
    {:ok, next, phase} = Prefabs.prefab_phase_payment(s, next, [], [], [], cid)

    {next, balances} =
      Enum.reduce(moving, {next, %{}}, fn {_, p}, {s, acc} ->
        Enum.reduce(p.transit.bill, {s, acc}, fn {m, n}, {s, acc} ->
          {s, payment} = Production.settle_material(s, cid, m, n)
          {s, Map.merge(acc, payment.material_balances)}
        end)
      end)

    commit(s, next, [], [], Map.put(phase, :material_balances, balances))
  end

  @doc "地块采用宏格半开盒，拒绝全部扫掠相交的在途实体。"
  def intersects?(s, {lo, hi}) do
    Enum.any?(s.movable_active, fn key ->
      solid = s.movable_parts[key].transit.solid
      {a, b} = VoxelRegion.PropertyObservation.solid_swept_aabb(solid)
      Enum.all?(0..2, &(elem(b, &1) > elem(lo, &1) and elem(a, &1) < elem(hi, &1)))
    end)
  end

  @doc "地块入口按存活的直接子件重建预期槽集合，核对绑定、定态位姿和同组策略。"
  def parcel_parts(parcel, catalog, incoming) do
    parts = Map.get(parcel, :movable_parts, %{})

    entries =
      for {id, row} <- parcel.instances,
          parent = parcel.instances[row.parent_id],
          descriptor = incoming[parent.definition_id] || catalog[parent.definition_id],
          j <- descriptor.movable_joints,
          j.child_slot == row.component_slot do
        {{row.parent_id, j.child_slot}, id, row, parent, j}
      end

    valid =
      is_map(parts) and map_size(parts) == length(entries) and
        not Enum.any?(parcel.instances, fn {_, r} -> r[:in_transit] end) and
        Enum.all?(entries, fn {key, id, row, parent, j} ->
          case parts[key] do
            %{
              leaf_id: ^id,
              transit: nil,
              state: phase,
              lock_policy: %{v: 1, mode: mode, required_perm: nil, allow_rules: []}
            }
            when phase in [:open, :closed] and
                   mode in [:public, :org_members, :org_permission, :locked] ->
              row.definition_id == j.ref.definition_id and
                Map.take(row, [:anchor, :orientation]) == Geometry.pose(parent, j.ref, j, phase)

            _ ->
              false
          end
        end) and
        entries
        |> Enum.reject(fn {_, _, _, _, j} -> j.group_id == 0 end)
        |> Enum.group_by(fn {{parent, _}, _, _, _, j} -> {parent, j.group_id} end, fn {key, _, _,
                                                                                       _, _} ->
          Map.take(parts[key], [:state, :lock_policy])
        end)
        |> Enum.all?(fn {_, rows} -> length(Enum.uniq(rows)) == 1 end)

    if valid, do: {:ok, parts}, else: {:error, :invalid_movable_parts}
  end
end
