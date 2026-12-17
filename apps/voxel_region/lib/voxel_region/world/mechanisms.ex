defmodule VoxelRegion.World.Mechanisms do
  @moduledoc """
  World 内的机构生命周期。预制件事务暂存安装与材料差额，提交成功才调度和复制。
  以锚点为米制局部原点，初始几何已转到世界轴；动力学四元数为相对该初始姿态的转动。
  """
  require Logger

  alias VoxelRegion.{
    Access,
    Assembly,
    CoupledMechanism,
    MechanismAutoTrim,
    MechanismContact,
    MechanismPower,
    Prefab,
    PrefabMechanism,
    RefinedSlots
  }

  alias VoxelRegion.Magic.{CouplingProgram, Structure}
  alias VoxelRegion.World.{BodyAdmission, Canonical, Casting, Clock, Prefabs, Structures, Tools}
  alias MmoContracts.Voxel.MechanismSnapshot
  import VoxelRegion.MechanismVector
  @ms 50
  @steps 20
  @depth 16
  @micro VoxelRegion.Spatial.micro_resolution()

  defguardp fixed_mount(program) when elem(program, 0) in [:thermal, :indicator]

  @doc "发布时按本世界物性检查分件质量、建场及自动解的稳定性。"
  def validate(state, %{definition: %{mechanism: %{mounts: [%{program: program} | _] = mounts}}})
      when fixed_mount(program) do
    with {:ok, _} <- MechanismPower.bind_sources(mounts, state.magic), do: :ok
  end

  def validate(state, %{definition: %{mechanism: %{parts: specs, mounts: mounts}}} = geometry) do
    catalog = CouplingProgram.catalog()

    with {:ok, mounts} <- MechanismPower.bind_sources(mounts, state.magic),
         {:ok, parts} <- PrefabMechanism.build(geometry, state.properties, specs),
         {:ok, _} <- check_design(parts, mounts, catalog),
         do: :ok
  end

  def validate(_, _), do: :ok

  defp check_design(parts, mounts, catalog) do
    if Enum.any?(mounts, & &1.auto_trimmed) do
      MechanismAutoTrim.analyze(parts, mounts, catalog)
    else
      start(parts, mounts, catalog)
    end
  end

  defp start(parts, mounts, catalog),
    do:
      CoupledMechanism.start(parts, mounts, [], catalog, trunc(catalog.caster.capacity_j * 1000))

  @doc "准备支撑柱涉及的完整 L0 页，不改变权限、付款和变更足迹。"
  def preparation(%{definition: %{mechanism: %{mounts: [%{program: program} | _]}}}, cells)
      when fixed_mount(program),
      do: cells

  def preparation(%{definition: %{mechanism: %{}}}, cells) do
    Enum.uniq(cells ++ Enum.map(cells, fn {x, y, z} -> {x, y - @depth, z} end))
  end

  def preparation(_, cells), do: cells

  @doc "活动格单独检查净空。全固定挂点随格提交，术式待实际宿主身份和扣料就绪后结算。"
  def stage(
        state,
        %{definition: %{mechanism: %{mounts: [%{program: program} | _] = mounts}}} = geometry,
        anchor,
        o,
        actor,
        settlement
      )
      when fixed_mount(program) do
    with {:ok, mounts} <- MechanismPower.bind_sources(mounts, state.magic),
         true <- is_map(actor) or {:error, :caster_required} do
      {:ok, state, geometry, Map.put(settlement, :fixed_mounts, {mounts, anchor, o, actor})}
    end
  end

  def stage(
        state,
        %{definition: %{mechanism: %{parts: specs, mounts: mounts}}} = geometry,
        anchor,
        o,
        actor,
        settlement
      ) do
    [node] = geometry.nodes
    id = {state.seq + 1, 0}
    catalog = CouplingProgram.catalog()

    with true <- Enum.any?(specs, &(&1.role == :fixed)),
         {:ok, mounts} <- MechanismPower.bind_sources(mounts, state.magic),
         {:ok, parts} <- PrefabMechanism.build(geometry, state.properties, specs),
         rotated = rotate(parts, o),
         {:ok, sim} <- start(rotated, mounts, catalog),
         {:ok, state} <- clearance(state, sim, anchor, actor),
         {:ok, state, boxes, keys} <- floor_boxes(state, sim, anchor, id) do
      dynamic =
        for name <- sim.dynamic,
            c <- parts[name].body.cells,
            into: %{},
            do: {c.key, c.material_id}

      trim = fn cells, kind ->
        :erlang.binary_to_term(cells)
        |> Enum.reject(fn {p, _} -> Map.has_key?(dynamic, {kind, p}) end)
        |> :erlang.term_to_binary()
      end

      static = %{
        node
        | cells: trim.(node.cells, :micro),
          macro_cells: trim.(node.macro_cells, :macro)
      }

      bill =
        Enum.reduce(dynamic, %{}, fn {{kind, _}, m}, acc ->
          n =
            if kind == :micro,
              do: state.material_units_per_micro,
              else: Canonical.liquid_capacity(state)

          Map.update(acc, m, n, &(&1 + n))
        end)

      order = Enum.map(specs, & &1.id)

      descriptors =
        for name <- sim.dynamic do
          body = rotated[name].body

          %{
            part_index: Enum.find_index(order, &(&1 == name)),
            center_m: body.center_m,
            cells: body.cells,
            glow_offsets: for(m <- sim.mounts, m.part == name, m.spell.unit == nil, do: m.offset)
          }
        end

      live = %{
        definition_id: node.definition_id,
        anchor: anchor,
        orientation: o,
        order: order,
        descriptors: descriptors,
        bill: bill,
        static: sim.fixed,
        revision: state.seq + 1,
        sim: %{sim | floor: nil, fixed: sim.fixed ++ boxes},
        pages: keys,
        mode: :restore,
        restart: false,
        age: 0,
        error: nil
      }

      {:ok, put_in(state.mechanisms[id], live), %{geometry | nodes: [static]}, settlement}
    else
      false -> {:error, :missing_fixed_owner}
      error -> error
    end
  end

  def stage(state, g, _, _, _, settlement), do: {:ok, state, g, settlement}

  @doc "按声明顺序安装固定术式，结算及出生记录并入本次预制件事务。"
  def install_mounts(state, txn, nil), do: {:ok, state, txn}

  def install_mounts(state, txn, {mounts, anchor, o, actor}) do
    mounts
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, state, txn}, fn {mount, index}, {:ok, state, txn} ->
      case install_one(state, txn, mount, anchor, o, actor, index) do
        {:ok, _, _} = next -> {:cont, next}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp install_one(state, txn, mount, anchor, o, actor, index) do
    {kind, cell} = mount.cell
    side = if kind == :micro, do: 1 / @micro, else: 1.0
    local = scale(add(cell, {0.5, 0.5, 0.5}), side)
    center = Prefab.point(local, scale(anchor, 1 / @micro), o)
    step = if rem(mount.face, 2) == 0, do: 1, else: -1
    normal = Prefab.point(put_elem({0, 0, 0}, div(mount.face - 1, 2), step), zero(), o)
    point = add(center, scale(normal, side / 2))
    micro = center |> scale(@micro) |> Tuple.to_list() |> Enum.map(&floor/1) |> List.to_tuple()
    # 预制件只有一个根实例，结构编号则按挂点次序递增。
    owner = {state.seq, 0}
    id = {state.seq, index}

    with {%{owner: ^owner} = target, state} <- Canonical.target_at(micro, state),
         true <- Canonical.heat_node?(state, target),
         launch = Structures.mounted_launch(mount, target, point, normal, side),
         {:ok, state, record} <-
           Casting.install_mounted(
             state,
             id,
             actor,
             mount.source.program,
             launch,
             elem(mount.program, 0)
           ) do
      txn =
        txn
        |> Map.put(:thermal, state.thermal)
        |> Map.put(:caster_energy, %{actor.cid => state.caster_energy[actor.cid]})
        |> Map.update(:structures, %{id => record}, &Map.put(&1, id, record))

      {:ok, state, txn}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_thermal_host}
    end
  end

  @doc "放置提交成功后才向施法者同步实扣余额。"
  def mounts_committed(_before, _state, nil), do: :ok

  def mounts_committed(before, state, {mounts, _, _, actor}) do
    cid = actor.cid
    balance = Casting.balance_mj(state, cid)
    spent = Casting.balance_mj(before, cid) - balance
    ids = Enum.with_index(mounts, fn _, i -> {state.seq, i} end)
    created = Structures.stored_mj(Map.take(Structures.all(state), ids))

    Logger.info(
      "voxel_prefab_thermal seq=#{state.seq} cid=#{cid} spent_mj=#{spent} balance_mj=#{balance} created_mj=#{created} mounts=#{length(mounts)}"
    )

    status = Casting.caster_status(state, cid)

    Casting.publish_caster_state({actor.gate, actor.identity}, 0, %{
      status
      | spent_j: spent / 1000
    })
  end

  defp rotate(parts, 0), do: parts

  defp rotate(parts, o) do
    Map.new(parts, fn {id, p} ->
      cells = for c <- p.body.cells, do: %{c | position_m: Prefab.point(c.position_m, zero(), o)}
      {:ok, body} = Assembly.from_elements(cells)
      {id, %{p | body: body}}
    end)
  end

  defp world_cells(s, anchor) do
    for id <- s.dynamic, c <- s.parts[id].body.cells, c.size_m > 0 do
      pos = add(c.position_m, scale(anchor, 1 / @micro))
      coord = pos |> Tuple.to_list() |> Enum.map(&floor(&1 / c.size_m)) |> List.to_tuple()
      {elem(c.key, 0), coord, c.material_id}
    end
  end

  defp clearance(state, s, anchor, actor) do
    cells = world_cells(s, anchor)
    macros = for {:macro, p, m} <- cells, into: %{}, do: {p, {m, nil}}
    micros = for {:micro, p, m} <- cells, do: {p, m}

    with :ok <- BodyAdmission.check_prefab(actor, macros, [{nil, nil, micros}]) do
      Enum.reduce_while(cells, {:ok, state}, fn {kind, p, _}, {:ok, state} ->
        {cell, slot} = if kind == :micro, do: Prefab.macro_slot(p), else: {p, nil}
        slots = Map.get(state.refined, cell, RefinedSlots.empty())

        case Canonical.cell_value(state, 0, cell) do
          {:ok, {0, _}, state} ->
            occupied =
              if slot == nil,
                do: Map.has_key?(state.refined, cell),
                else: RefinedSlots.fetch(slots, slot) != :error

            if occupied, do: {:halt, {:error, :occupied}}, else: {:cont, {:ok, state}}

          {:ok, _, _} ->
            {:halt, {:error, :occupied}}

          {:error, r, _} ->
            {:halt, {:error, r}}
        end
      end)
    end
  end

  # 只加入实体盒，不将世界地板当作无限质量场源。无支撑时保留自由落体。
  defp floor_boxes(state, s, anchor, id) do
    columns =
      world_cells(s, anchor)
      |> Enum.map(fn
        {:macro, p, _} -> p
        {:micro, p, _} -> elem(Prefab.macro_slot(p), 0)
      end)
      |> Enum.uniq()

    origin = scale(anchor, 1 / @micro)

    {boxes, state, keys} =
      Enum.reduce(columns, {%{}, state, []}, fn {x, y, z}, acc ->
        Enum.reduce_while(y..(y - @depth)//-1, acc, fn h, {boxes, state, keys} ->
          p = {x, h, z}
          key = {0, Canonical.region_of(p)}

          case Canonical.cell_value(state, 0, p) do
            {:ok, {m, _}, state} ->
              cond do
                MmoContracts.VoxelMaterialCatalog.blocks_movement?(m) and
                    state.macro_owners[p] != id ->
                  {:halt, {Map.put(boxes, {:macro, p}, box(p, 1.0, origin)), state, [key | keys]}}

                true ->
                  boxes =
                    for {slot, {m, owner}} <- Map.get(state.refined, p, RefinedSlots.empty()),
                        owner != id,
                        MmoContracts.VoxelMaterialCatalog.blocks_movement?(m),
                        reduce: boxes do
                      acc ->
                        micro = Prefab.micro_coord(p, slot)
                        Map.put(acc, {:micro, micro}, box(micro, 1 / @micro, origin))
                    end

                  {:cont, {boxes, state, [key | keys]}}
              end

            {:error, reason, _} ->
              throw({:floor, reason})
          end
        end)
      end)

    {:ok, state, Enum.sort(boxes), Enum.uniq(keys)}
  catch
    {:floor, r} -> {:error, r}
  end

  defp box(p, size, origin),
    do: %{size_m: size, position_m: sub(scale(add(p, {0.5, 0.5, 0.5}), size), origin)}

  @doc "固定件由常驻身份覆盖，真实支撑来自完整三维页。"
  def dependencies(state) do
    live = Map.get(state, :mechanisms, %{})
    keys = for {_, m} <- live, key <- m.pages, do: key
    {[], keys, Map.keys(live)}
  end

  @doc "按实例的实际加入与移除结算活动材料，替换时只支付净差。"
  def payment(delta, before, state) do
    Enum.reduce([{before, state, 1}, {state, before, -1}], delta, fn {a, b, sign}, acc ->
      Enum.reduce(a.mechanisms, acc, fn {id, m}, acc ->
        if Map.has_key?(b.mechanisms, id),
          do: acc,
          else:
            Enum.reduce(m.bill, acc, fn {material, n}, d ->
              Map.update(d, material, sign * n, &(&1 + sign * n))
            end)
      end)
    end)
  end

  @doc "只在成功提交后开始时钟。移除时结清剩余场和驱动，不把剩余能量退入总线。"
  def committed(before, state) do
    if before.mechanisms == state.mechanisms do
      state
    else
      for {id, live} <- before.mechanisms, not Map.has_key?(state.mechanisms, id) do
        {:ok, ended} =
          CoupledMechanism.tick(live.sim, isolate: Enum.map(live.sim.mounts, & &1.id))

        Logger.info(
          "mechanism_removed id=#{inspect(id)} energy=#{inspect(MechanismPower.summary(ended))}"
        )
      end

      state |> broadcast() |> schedule()
    end
  end

  defp schedule(%{mechanism_due: nil, mechanisms: live} = state) when map_size(live) > 0 do
    due = Clock.monotonic(state) + @ms
    Clock.send_after(state, self(), {:mechanism_tick, due}, @ms)
    %{state | mechanism_due: due}
  end

  defp schedule(state), do: state

  @doc "同一时间最多一条定时消息，每十帧结算一次驱动。"
  def tick(%{mechanism_due: due} = state, due) do
    {live, state} =
      Enum.reduce(state.mechanisms, {%{}, state}, fn {id, m}, {live, world} ->
        {m, world} = refresh(world, id, m)

        if Map.has_key?(state.instances, id),
          do: {Map.put(live, id, step(id, m)), world},
          else: {live, world}
      end)

    state = %{state | mechanisms: live, mechanism_due: nil} |> broadcast()

    if map_size(live) == 0 do
      state
    else
      next = due + @ms

      Clock.send_after(
        state,
        self(),
        {:mechanism_tick, next},
        max(0, next - Clock.monotonic(state))
      )

      %{state | mechanism_due: next}
    end
  end

  def tick(state, _), do: state

  # 真实地板被编辑时重查支撑并退掉已不存在的承座。固定件损坏后停止原刚体，等待拆除。
  defp refresh(%{seq: seq} = state, _, %{revision: seq} = m), do: {m, state}

  defp refresh(state, id, m) do
    if Enum.all?(m.static, fn {_, c} -> owned?(state, id, c, m.anchor) end) do
      case floor_boxes(state, m.sim, m.anchor, id) do
        {:ok, state, boxes, keys} ->
          fixed = m.static ++ boxes

          seats =
            Map.filter(m.sim.seats, fn {_, seat} ->
              seat != nil and List.keymember?(fixed, seat.id, 0)
            end)

          {%{m | revision: state.seq, pages: keys, sim: %{m.sim | fixed: fixed, seats: seats}},
           state}

        {:error, r} ->
          Logger.error("mechanism_floor_read_failed id=#{inspect(id)} reason=#{inspect(r)}")
          {%{m | revision: state.seq, error: :floor_unavailable}, state}
      end
    else
      {%{m | revision: state.seq, mode: :isolate, restart: false}, state}
    end
  end

  defp owned?(state, id, c, anchor) do
    {kind, _} = c.key
    origin = if kind == :macro, do: scale(anchor, 1 / @micro), else: anchor

    pos =
      add(scale(c.position_m, 1 / c.size_m), origin)
      |> Tuple.to_list()
      |> Enum.map(&floor/1)
      |> List.to_tuple()

    case kind do
      :macro ->
        state.macro_owners[pos] == id

      :micro ->
        {cell, slot} = Prefab.macro_slot(pos)

        RefinedSlots.fetch(Map.get(state.refined, cell, RefinedSlots.empty()), slot) ==
          {:ok, {c.material_id, id}}
    end
  end

  defp step(_, %{error: error} = m) when error != nil, do: m

  defp step(id, m) do
    age = m.age + @ms
    m = if rem(age, Structure.tick_ms()) == 0, do: power(m), else: m

    sim =
      Enum.reduce(1..@steps, m.sim, fn _, s ->
        CoupledMechanism.advance(s, @ms / 1000 / @steps, 0.8)
      end)

    %{m | sim: sim, age: age}
  rescue
    e in [ArithmeticError, ArgumentError] ->
      Logger.error("mechanism_fault id=#{inspect(id)} reason=#{inspect(e)}")
      %{m | error: :integration_limit}
  end

  defp power(m) do
    ids = Enum.map(m.sim.mounts, & &1.id)

    opts =
      case m.mode do
        :cut ->
          []

        :restore ->
          [
            feed_w: trunc(m.sim.catalog.caster.max_power_w),
            restart: if(m.restart, do: ids, else: [])
          ]

        :isolate ->
          [isolate: ids]
      end

    case CoupledMechanism.tick(m.sim, opts) do
      {:ok, s} ->
        %{m | sim: s, restart: false}

      {:error, r} ->
        Logger.warning("mechanism_restart_failed reason=#{inspect(r)}")
        {:ok, s} = CoupledMechanism.tick(m.sim)
        %{m | sim: s, restart: false, mode: :cut}
    end
  end

  @doc "从角色当前会话接纳订阅与幂等操作。"
  def intent(state, actor, r) do
    with {:ok, a} <- Tools.current_actor(actor) do
      prev = state.mechanism_sessions[a.gate]

      cond do
        prev != nil and prev.request == r ->
          {:reply, prev.reply, state}

        prev != nil and prev.request.client_intent_seq >= r.client_intent_seq ->
          {:reply, {:error, :replayed_build}, state}

        true ->
          unless prev, do: Process.monitor(a.gate)

          {result, next} =
            case apply_action(state, a, r) do
              {:ok, next} -> {{:ok, next.mechanism_frame}, next}
              {:error, reason} -> {{:error, reason}, state}
            end

          {:reply, result, put_in(next.mechanism_sessions[a.gate], %{request: r, reply: result})}
      end
    else
      error -> {:reply, error, state}
    end
  end

  defp apply_action(state, a, %{action: :subscribe}) do
    send_snapshot(state, a.gate, a.identity, snapshot(state))
    {:ok, put_in(state.mechanism_subs[a.gate], a.identity)}
  end

  defp apply_action(state, a, %{action: :unsubscribe}),
    do: {:ok, %{state | mechanism_subs: Map.delete(state.mechanism_subs, a.gate)}}

  defp apply_action(state, a, %{instance_id: id, part_index: index} = r) do
    with {:ok, m} <- Map.fetch(state.mechanisms, id),
         :ok <- if(m.error, do: {:error, m.error}, else: :ok),
         true <- index in 0..7,
         part = Enum.at(m.order, index),
         true <- part in m.sim.dynamic,
         cells = Prefabs.owner_cells(state, id),
         :ok <-
           Access.authorize_cells(
             Access.character_principal(a),
             state.protection,
             cells,
             :character_intent
           ),
         :ok <- Prefabs.prefab_reach(state, a, cells),
         {:ok, updated} <- control(m, part, r) do
      {:ok, put_in(state.mechanisms[id], updated)}
    else
      :error -> {:error, :instance_not_found}
      false -> {:error, :not_dynamic}
      error -> error
    end
  end

  defp control(m, id, %{action: :kick, dv: dv, dw: dw}) do
    motion = m.sim.motions[id]

    if bounded(dv, 3) and bounded(dw, 6) and norm(add(motion.velocity_m_s, dv)) <= 8 and
         norm(add(motion.omega_rad_s, dw)) <= 12 do
      with {:ok, s} <- CoupledMechanism.kick(m.sim, id, dv, dw), do: {:ok, %{m | sim: s}}
    else
      {:error, :out_of_range}
    end
  end

  defp control(m, id, %{action: :set_load, kg: kg})
       when is_number(kg) and kg >= 0 and kg <= 100_000 do
    with {:ok, s} <- CoupledMechanism.set_load(m.sim, id, kg), do: {:ok, %{m | sim: s}}
  end

  defp control(m, _, %{action: :set_power, mode: :isolate}) do
    {:ok, power(%{m | mode: :isolate, restart: false})}
  end

  defp control(m, _, %{action: :set_power, mode: mode}) when mode in [:cut, :restore],
    do: {:ok, %{m | mode: mode, restart: mode == :restore}}

  defp control(_, _, _), do: {:error, :out_of_range}

  defp bounded({x, y, z} = v, k) when abs(x) <= k and abs(y) <= k and abs(z) <= k,
    do: norm(v) <= k

  defp bounded(_, _), do: false

  defp broadcast(state) do
    next = %{state | mechanism_frame: state.mechanism_frame + 1}

    if map_size(state.mechanism_subs) > 0 do
      rows = snapshot(next)
      for {gate, identity} <- state.mechanism_subs, do: send_snapshot(next, gate, identity, rows)
    end

    next
  end

  defp send_snapshot(state, gate, identity, rows) do
    MmoContracts.Session.Outbound.reliable(gate, identity, :voxel, %MechanismSnapshot{
      identity: identity,
      frame: state.mechanism_frame,
      instances: rows
    })
  end

  @doc "有序全量快照，缺席即移除。"
  def snapshot(state) do
    for {id, m} <- Enum.sort(state.mechanisms) do
      s = m.sim

      parts =
        for d <- m.descriptors do
          part = Enum.at(m.order, d.part_index)
          motion = s.motions[part]
          mounts = Enum.filter(s.mounts, &(&1.part == part and &1.drive != nil))
          {gap, _} = MechanismContact.clearance(s.parts[part].body, motion, s.fixed, nil)
          pos = add(motion.position_m, scale(m.anchor, 1 / @micro))

          %{
            part_index: d.part_index,
            pose: Tuple.to_list(pos) ++ Tuple.to_list(motion.rotation),
            seated: s.seats[part] != nil,
            clearance_m: if(gap == :infinity, do: -1.0, else: gap),
            active_units: length(mounts),
            light_w: Enum.sum_by(mounts, & &1.light_w) * 1.0,
            energy_j: Enum.sum_by(mounts, & &1.drive.e_op_mj) / 1000,
            extra_load_kg: Map.get(s.extra_loads, part, 0.0)
          }
        end

      %{
        instance_id: id,
        definition_id: m.definition_id,
        anchor_micro: m.anchor,
        orientation: m.orientation,
        power_enabled: m.mode == :restore,
        bank_j: s.power.bank_mj / 1000,
        parts: parts
      }
    end
  end
end
