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

  alias VoxelRegion.Magic.{CouplingProgram, Structure, Semblance}
  alias VoxelRegion.World.{BodyAdmission, Canonical, Casting, Clock, Prefabs, Structures, Tools}
  alias MmoContracts.WorldProfile
  alias MmoContracts.Voxel.MechanismSnapshot
  import VoxelRegion.MechanismVector
  alias VoxelRegion.World.{MechanismEnergy, Log, Observation, PageLoad}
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
  def stage(%{world_profile: %WorldProfile{} = profile}, %{definition: %{mechanism: _}}, _, _, _, _)
      when profile.modules.mechanisms == false,
      do: {:error, :module_disabled}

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
         {:ok, sim} <- CoupledMechanism.start(rotated, mounts, [], catalog, :quoted),
         {:ok, state} <- MechanismEnergy.charge(state, actor, sim.power.construction_mj),
         {:ok, state} <- clearance(state, sim, anchor, actor),
         {:ok, state, boxes, keys} <- floor_boxes(state, sim, anchor, id) do
      {live, dynamic} =
        materialize(state, node, specs, parts, rotated, sim, anchor, o, boxes, keys)

      live = %{live | owner_cid: actor && actor.cid}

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

      {:ok, put_in(state.mechanisms[id], live), %{geometry | nodes: [static]}, settlement}
    else
      false -> {:error, :missing_fixed_owner}
      error -> error
    end
  end

  def stage(state, g, _, _, _, settlement), do: {:ok, state, g, settlement}

  defp gather_cells(%{magic: %{anima: params}}, anchor) when params != nil,
    do: VoxelRegion.AnimaField.sphere(scale(anchor, 1 / @micro), params.gather_radius_m)

  defp gather_cells(_, _), do: []

  defp materialize(state, node, specs, parts, rotated, sim, anchor, o, boxes, keys) do
    dynamic =
      for name <- sim.dynamic,
          c <- parts[name].body.cells,
          into: %{},
          do: {c.key, c.material_id}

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

    gather = gather_cells(state, anchor)
    pages = Enum.uniq(keys ++ Enum.map(gather, &{0, Canonical.region_of(&1)}))

    live = %{
      gather: gather,
      supply_links: %{},
      owner_cid: nil,
      definition_id: node.definition_id,
      anchor: anchor,
      orientation: o,
      order: order,
      descriptors: descriptors,
      valid_from_us: MmoContracts.ServerTime.server_us(state.server_clock),
      motion_frames: [],
      extents: Map.new(descriptors,fn d ->
        size = Enum.reduce(d.cells,0.0,fn c,b -> max(b,norm(sub(c.position_m,d.center_m))+c.size_m/2) end)
        {Enum.at(order,d.part_index),{size,size,size}}
      end),
      bill: bill,
      static: sim.fixed,
      revision: state.seq + 1,
      sim: %{sim | floor: nil, fixed: sim.fixed ++ boxes},
      pages: pages,
      mode: :restore,
      restart: false,
      age: 0,
      error: nil
    }

    {live, dynamic}
  end

  @fields [
    :definition_id,
    :anchor,
    :orientation,
    :owner_cid,
    :revision,
    :age,
    :mode,
    :restart,
    :error,
    :supply_links
  ]

  @doc "冻结纯值记录，目录、刚体几何与订阅身份不落盘。"
  def to_record(m) do
    s = m.sim

    mounts =
      Enum.map(s.mounts, fn mount ->
        Map.take(mount, [:id, :reserve_j, :rounding_j, :field_j, :light_w])
        |> Map.put(:drive, mount.drive && Structure.to_record(mount.drive))
      end)

    Map.merge(Map.take(m, @fields), %{
      v: 1,
      motions: Map.new(s.motions, fn {id, motion} -> {id, Map.from_struct(motion)} end),
      seats: Map.reject(s.seats, fn {_, seat} -> is_nil(seat) end),
      extra_loads: s.extra_loads,
      mounts: mounts,
      power: s.power,
      audit: Map.take(s, [:baseline_j, :heat_j, :impact_j, :impulse_work_j])
    })
  end

  @doc "按实例冻结检查点。离线重建可能已经持有日志记录。"
  def persisted(live),
    do:
      Map.new(live, fn
        {id, %{sim: _} = m} -> {id, to_record(m)}
        {id, %{v: 1} = r} -> {id, r}
      end)

  @doc "回放完成后装载定义与完整支撑页，逐条校验，再启动唯一时钟。"
  def restore(state) do
    state =
      Enum.reduce(state.mechanisms, state, fn {id, r}, world ->
        try do
          from_record(world, id, r)
        rescue
          e ->
            reason = "mechanism_restore_failed id=#{inspect(id)} reason=#{Exception.message(e)}"
            Logger.error(reason)
            raise ArgumentError, reason
        end
      end)

    if MechanismEnergy.accounting(state).gap_mj != 0 do
      Logger.error("mechanism_restore_failed reason=energy_gap")
      raise ArgumentError, "mechanism_restore_failed reason=energy_gap"
    end

    wake(state)
  end

  defp from_record(state, id, r) do
    if r.v !== 1, do: raise(ArgumentError, "unsupported_version=#{inspect(r.v)}")
    %{definition_id: <<_::256>> = digest, anchor: {x, y, z} = anchor, orientation: o} = r

    unless Enum.all?([x, y, z], &is_integer/1) and o in 0..23 and
             r.mode in [:restore, :isolate, :cut],
           do: raise(ArgumentError, "invalid_anchor_orientation_or_mode")

    true = is_boolean(r.restart) and is_atom(r.error)

    unless is_nil(r.owner_cid) or (is_integer(r.owner_cid) and r.owner_cid > 0),
      do: raise(ArgumentError, "invalid_owner")

    true =
      is_integer(r.age) and r.age >= 0 and rem(r.age, @ms) == 0 and is_integer(r.revision) and
        r.revision >= elem(id, 0) and r.revision <= state.seq

    true = is_map(r.seats) and is_map(r.extra_loads)

    unless is_map(r.supply_links) and
             Enum.all?(r.supply_links, fn
               {cid, %{power_w: w} = link} ->
                 is_integer(cid) and cid > 0 and is_integer(w) and w > 0 and map_size(link) == 1

               _ ->
                 false
             end),
           do: raise(ArgumentError, "invalid_supply")

    descriptor =
      state.prefabs[digest] || raise(ArgumentError, "missing_definition=#{Base.encode16(digest)}")

    {:ok, bytes} = Prefab.Catalog.read(descriptor)
    {:ok, definition} = Prefab.decode(bytes)
    {:ok, geometry} = Prefab.compile_id(%{digest => definition}, digest)
    [node] = geometry.nodes
    %{parts: specs, mounts: mounts} = definition.mechanism
    {:ok, mounts} = MechanismPower.bind_sources(mounts, state.magic)
    {:ok, parts} = PrefabMechanism.build(geometry, state.properties, specs)
    rotated = rotate(parts, o)
    sim = CoupledMechanism.restore(rotated, mounts, [], CouplingProgram.catalog(), r)
    {:ok, _, cells} = Prefabs.definition_cells(geometry, anchor, o)

    keys =
      Enum.map(
        preparation(geometry, cells) ++ gather_cells(state, anchor),
        &{0, Canonical.region_of(&1)}
      )

    state = if state.resident == :all, do: state, else: PageLoad.load_sync(state, [], keys, [id])

    %{definition_id: ^digest, anchor: ^anchor, orientation: ^o} =
      instance = Map.fetch!(state.instances, id)

    if Map.get(instance, :placed_by, r.owner_cid) != r.owner_cid,
      do: raise(ArgumentError, "owner_mismatch")

    {:ok, state, boxes, keys} = floor_boxes(state, sim, anchor, id)
    {live, _} = materialize(state, node, specs, parts, rotated, sim, anchor, o, boxes, keys)

    seats =
      Map.filter(r.seats, fn
        {part, %{id: seat, normal: {nx, ny, nz} = n} = record} ->
          valid_id =
            case seat do
              {kind, {i, j, k}} when kind in [:macro, :micro] ->
                is_integer(i) and is_integer(j) and is_integer(k)

              part_id ->
                Map.has_key?(sim.parts, part_id) and sim.parts[part_id].role == :fixed
            end

          present = List.keymember?(live.sim.fixed, seat, 0)

          unless map_size(record) == 2 and part in sim.dynamic and valid_id and
                   Enum.all?([nx, ny, nz], &is_number/1) and abs(norm(n) - 1) < 1.0e-6 and
                   (present or state.seq != r.revision),
                 do: raise(ArgumentError, "invalid_seat part=#{inspect(part)}")

          present

        _ ->
          raise ArgumentError, "invalid_seat"
      end)

    live = Map.merge(live, Map.take(r, @fields)) |> put_in([:sim, :seats], seats)
    put_in(state.mechanisms[id], live)
  end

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

    # 承座被挖掉时下一帧还会继续向下查，提前保活完整深度。
    bottom = Enum.map(columns, fn {x, y, z} -> {0, Canonical.region_of({x, y - @depth, z})} end)
    {:ok, state, Enum.sort(boxes), Enum.uniq(keys ++ bottom)}
  catch
    {:floor, r} -> {:error, r}
  end

  defp box(p, size, origin),
    do: %{size_m: size, position_m: sub(scale(add(p, {0.5, 0.5, 0.5}), size), origin)}

  @doc "地块覆盖锚点、活动质心或切入任意活动实体格时禁止分割，固定格另由实例树检查。"
  def intersects?(state, {lo, hi}) do
    inside = point_test(lo, hi)

    Enum.any?(state.mechanisms, fn {_, m} ->
      anchor = scale(m.anchor, 1 / @micro)
      local_box = {sub(lo, anchor), sub(hi, anchor)}

      inside.(anchor) or
        Enum.any?(m.sim.dynamic, fn id ->
          motion = m.sim.motions[id]

          inside.(add(anchor, motion.position_m)) or
            MechanismContact.overlaps_box?(m.sim.parts[id].body, motion, local_box)
        end)
    end)
  end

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
        Logger.info(
          "mechanism_removed id=#{inspect(id)} energy=#{inspect(MechanismPower.summary(live.sim))}"
        )
      end

      state |> broadcast() |> wake()
    end
  end

  @doc "启动、写回或模拟装页恢复后重排唯一机构时钟。"
  def wake(%{mechanism_due: nil, mechanisms: live} = state) when map_size(live) > 0 do
    now = Clock.monotonic(state)
    # 无调度期间机构明确冻结。重启时即发布静止段，旧弹无需等待下一次积分。
    start_us = state.mechanism_epoch_us + now * 1000
    live = Map.new(live, fn {id, m} -> {id, still_until(m, start_us)} end)
    due = now + @ms
    Clock.send_after(state, self(), {:mechanism_tick, due}, @ms)
    %{state | mechanisms: live, mechanism_due: due}
  end

  def wake(state), do: state

  @doc "同一时间最多一条定时消息，每十帧结算一次驱动。"
  def tick(%{mechanism_due: due} = state, due) do
    payers = for {_, %{mode: :restore} = m} <- state.mechanisms,
                 payment_due?(m), cid <- Map.keys(m.supply_links), do: cid
    VoxelRegion.World.CasterAccount.run(state, payers, &advance_all(&1, due))
  end

  def tick(state, _), do: state

  defp payment_due?(m), do: m.error == nil and rem(m.age + @ms, Structure.tick_ms()) == 0

  defp advance_all(state, due) do
    through = state.mechanism_epoch_us + due * 1000
    state =
      case Enum.reduce_while(
             Enum.sort(state.mechanisms),
             {state, %{caster_energy: %{}}, false},
             &advance(&1,&2,through)
           ) do
        {:error, id, reason} ->
          Logger.error("mechanism_supply_failed id=#{inspect(id)} reason=#{inspect(reason)}")
          state

        {next, txn, true} ->
          case commit(state, next, txn, :system) do
            {:ok, committed} -> committed
            {:error, _} -> state
          end

        {next, _, false} ->
          next
      end

    live = state.mechanisms
    state = broadcast(%{state | mechanism_due: nil})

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

  defp advance({id, m}, {world, txn, dirty}, through) do
    {m, world} = refresh(world, id, m)

    if payment_due?(m) do
      case MechanismEnergy.supply(world, m, txn) do
        {:error, reason} -> {:halt, {:error, id, reason}}
        {world, m, txn} -> {:cont, {put_in(world.mechanisms[id], step(id, power(m),through)), txn, true}}
      end
    else
      {:cont, {put_in(world.mechanisms[id], step(id, m,through)), txn, dirty}}
    end
  end

  # 真实地板被编辑时重查支撑并退掉已不存在的承座。固定件损坏后停止原刚体，等待拆除。
  defp refresh(%{seq: seq} = state, _, %{revision: seq} = m), do: {m, state}

  defp refresh(state, id, m) do
    if Enum.all?(m.static, fn {_, c} -> owned?(state, id, c, m.anchor) end) do
      case floor_boxes(state, m.sim, m.anchor, id) do
        {:ok, state, boxes, _keys} ->
          fixed = m.static ++ boxes

          seats =
            Map.filter(m.sim.seats, fn {_, seat} ->
              seat != nil and List.keymember?(fixed, seat.id, 0)
            end)

          {%{m | revision: state.seq, sim: %{m.sim | fixed: fixed, seats: seats}}, state}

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

  # 保留一个驱动结算周期的积分步及其前一段，让恢复后的旧弹能消费冻结区间。
  defp history_size, do: div(Structure.tick_ms(), @ms) * @steps + 1

  # 锚定后尚未到首步或停机冻结时，机构只在明确的静止区间内保持原位。
  defp still_until(m, stop) do
    start =
      case m.motion_frames do
        [] -> m.valid_from_us
        [{_, last, _, _} | _] -> last
      end

    if start < stop do
      %{
        m
        | motion_frames: [
            {start, stop, m.sim.motions, m.sim.motions}
            | Enum.take(m.motion_frames, history_size() - 1)
          ]
      }
    else
      m
    end
  end

  defp step(_, %{error: error} = m, through) when error != nil, do: still_until(m, through)

  defp step(id, m, through) do
    dt = div(@ms * 1000, @steps)
    m = if m.motion_frames == [], do: still_until(m, through - @ms * 1000), else: m

    {sim, frames} =
      Enum.reduce(1..@steps, {m.sim, Enum.take(m.motion_frames, history_size() - @steps)}, fn i, {s, frames} ->
        next = CoupledMechanism.advance(s, @ms / 1000 / @steps, 0.8)
        stop = through - (@steps - i) * dt
        {next, [{stop - dt, stop, s.motions, next.motions} | frames]}
      end)

    %{m | sim: sim, age: m.age + @ms, motion_frames: frames}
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
          bank = m.sim.power.bank_mj

          [
            feed_w:
              min(
                trunc(m.sim.catalog.caster.max_power_w),
                Integer.ceil_div(bank, Structure.tick_ms())
              ),
            restart: if(bank >= MechanismEnergy.rebuild(m.sim), do: ids, else: [])
          ]

        :isolate ->
          [isolate: ids]
      end

    case CoupledMechanism.tick(m.sim, opts) do
      {:ok, s} ->
        waiting = m.mode == :restore and Enum.any?(s.mounts, &is_nil(&1.drive))

        if waiting and not m.restart do
          Logger.warning(
            "mechanism_waiting reason=insufficient_energy anchor=#{inspect(m.anchor)} bank_mj=#{s.power.bank_mj} rebuild_mj=#{MechanismEnergy.rebuild(s)}"
          )
        end

        %{m | sim: s, restart: waiting}

      {:error, r} ->
        Logger.warning("mechanism_restart_failed reason=#{inspect(r)}")
        {:ok, s} = CoupledMechanism.tick(m.sim)
        %{m | sim: s, restart: true}
    end
  end

  @doc "同序号切点已经冻结时，先把热拍间的实时姿态提交为新序号。"
  def freeze(state) do
    store = state.page_store

    if state.seq == store.published or (store.cut != nil and state.seq == store.cut.seq) do
      changed =
        Map.filter(state.mechanisms, fn {_, m} -> rem(m.age, Structure.tick_ms()) != 0 end)

      if map_size(changed) > 0,
        do: commit(state, state, %{mechanisms_delta: persisted(changed)}, :system),
        else: {:ok, state}
    else
      {:ok, state}
    end
  end

  defp commit(before, state, extra, principal) do
    next = %{state | seq: before.seq + 1}
    txn = Map.merge(%{seq: next.seq, entries: [], coarse: []}, extra)

    case Log.append_log(before, next, txn, principal) do
      :ok ->
        txn = Map.delete(txn, :mechanisms_delta)
        next = Log.remember_entry(next, txn)
        Observation.fanout(next, txn)
        next = Observation.fanout_canonical(next, txn, [], [], before)

        for {cid, _} <- Map.get(txn, :caster_energy, %{}),
            next.magic != nil,
            recipient = next.caster_recipients[cid],
            recipient != nil do
          Casting.publish_caster_state(recipient, 0, Casting.caster_status(next, cid))
        end

        {:ok, next}

      {:error, r} = error ->
        Logger.error("mechanism_commit_failed seq=#{next.seq} reason=#{inspect(r)}")
        error
    end
  end

  @doc "供能绑定只落角色编号与瓦数，提交失败不改变绑定。"
  def supply(state, actor, id, op) do
    with {:ok, cid, principal} <- payer(actor),
         {:ok, m} <- Map.fetch(state.mechanisms, id),
         :ok <-
           Access.authorize_cells(
             principal,
             state.protection,
             Prefabs.owner_cells(state, id),
             :character_intent
           ),
         {:ok, links} <- links(m.supply_links, cid, op),
         {:ok, next} <-
           commit(state, put_in(state.mechanisms[id].supply_links, links), %{}, principal) do
      {:reply, :ok, next}
    else
      :error -> {:reply, {:error, :instance_not_found}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp payer(cid) when is_integer(cid) and cid > 0, do: {:ok, cid, {:character, cid}}

  defp payer(%{player: player, identity: identity, refresh: refresh} = actor)
       when is_pid(player) and not is_nil(identity) and is_function(refresh, 2) do
    case Tools.current_actor(actor) do
      {:ok, %{cid: cid} = current} when is_integer(cid) and cid > 0 ->
        {:ok, cid, Access.character_principal(current)}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_actor}
    end
  rescue
    e ->
      Logger.warning(
        "mechanism_supply_rejected reason=invalid_actor error=#{inspect(e.__struct__)}"
      )

      {:error, :invalid_actor}
  catch
    :throw, _ -> {:error, :invalid_actor}
  end

  defp payer(actor) when is_map(actor), do: {:error, :invalid_actor}
  defp payer(_), do: {:error, :invalid_payer}

  defp links(links, cid, {:link, w}) when is_integer(w) and w > 0,
    do: {:ok, Map.put(links, cid, %{power_w: w})}

  defp links(links, cid, :unlink), do: {:ok, Map.delete(links, cid)}
  defp links(_, _, _), do: {:error, :invalid_power}

  @doc "从角色当前会话接纳订阅与幂等操作。"
  def intent(state, actor, r) do
    with {:ok, a} <- Tools.current_actor(actor) do
      session = state.mechanism_sessions[a.gate]
      prev = if session && session.identity == a.identity, do: session

      cond do
        prev != nil and r.action != :subscribe and prev.request == r ->
          {:reply, prev.reply, state}

        prev != nil and
            (prev.request.client_intent_seq > r.client_intent_seq or
               (prev.request.client_intent_seq == r.client_intent_seq and r.action != :subscribe)) ->
          {:reply, {:error, :replayed_build}, state}

        true ->
          unless session, do: Process.monitor(a.gate)

          state =
            if prev,
              do: state,
              else: %{state | mechanism_subs: Map.delete(state.mechanism_subs, a.gate)}

          {result, next} =
            case apply_action(state, a, r) do
              {:ok, next} -> {{:ok, next.mechanism_frame}, next}
              {:error, reason} -> {{:error, reason}, state}
            end

          {:reply, result,
           put_in(next.mechanism_sessions[a.gate], %{
             request: r,
             reply: result,
             identity: a.identity
           })}
      end
    else
      error -> {:reply, error, state}
    end
  end

  defp apply_action(state, a, %{action: :subscribe}) do
    box = Map.get_lazy(a, :window_box, fn -> eye_box(a[:eye]) end)

    if valid_box?(box) do
      {rows, ids} = visible(snapshot(state), box)
      next = %{state | mechanism_frame: state.mechanism_frame + 1}
      send_snapshot(next, a.gate, a.identity, rows)

      {:ok,
       put_in(next.mechanism_subs[a.gate], %{identity: a.identity, box: box, visible_ids: ids})}
    else
      {:error, :invalid_window}
    end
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
      commit(state, put_in(state.mechanisms[id], updated), %{}, Access.character_principal(a))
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

  @region VoxelRegion.Spatial.region_size()

  defp eye_box({x, y, z}) when is_number(x) and is_number(y) and is_number(z) do
    {i, j, k} = {floor(x / @region), floor(y / @region), floor(z / @region)}
    {{i - 1, j - 1, k - 1}, {i + 2, j + 2, k + 2}}
  end

  defp eye_box(_), do: nil

  defp valid_box?({{x, y, z}, {i, j, k}}),
    do: Enum.all?([x, y, z, i, j, k], &is_integer/1) and x < i and y < j and z < k

  defp valid_box?(_), do: false

  defp point_test({a, b, c}, {d, e, f}),
    do: fn {x, y, z} -> x >= a and x < d and y >= b and y < e and z >= c and z < f end

  defp visible(rows, {lo, hi}) do
    inside = point_test(scale(lo, @region), scale(hi, @region))

    rows =
      Enum.filter(rows, fn row ->
        inside.(scale(row.anchor_micro, 1 / @micro)) or
          Enum.any?(row.parts, fn %{pose: [x, y, z | _]} -> inside.({x, y, z}) end)
      end)

    {rows, MapSet.new(rows, & &1.instance_id)}
  end

  @doc "只接纳当前会话的窗口，跨界立即替换可见集。"
  def update_window(state, gate, identity, box) do
    case state.mechanism_subs[gate] do
      %{identity: ^identity} = sub when sub.box != box ->
        if valid_box?(box) do
          {rows, ids} = visible(snapshot(state), box)
          next = put_in(state.mechanism_subs[gate], %{sub | box: box, visible_ids: ids})

          if ids == sub.visible_ids do
            next
          else
            next = %{next | mechanism_frame: next.mechanism_frame + 1}
            send_snapshot(next, gate, identity, rows)
            next
          end
        else
          Logger.warning("mechanism_window_rejected reason=invalid_window gate=#{inspect(gate)}")
          state
        end

      _ ->
        state
    end
  end

  defp broadcast(state) do
    next = %{state | mechanism_frame: state.mechanism_frame + 1}

    if map_size(next.mechanism_subs) == 0 do
      next
    else
      all = snapshot(next)

      subs =
        Map.new(next.mechanism_subs, fn {gate, sub} ->
          {rows, ids} = visible(all, sub.box)

          if rows != [] or MapSet.size(sub.visible_ids) > 0,
            do: send_snapshot(next, gate, sub.identity, rows)

          {gate, %{sub | visible_ids: ids}}
        end)

      %{next | mechanism_subs: subs}
    end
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

  @doc "机构实步的共同截止点，出生前没有实体，过期历史显式停裁。"
  def projectile_limit(state, from, stop) do
    Enum.reduce(state.mechanisms, stop, fn {id, m}, limit ->
      case Semblance.coverage(m.motion_frames, m.valid_from_us, from, limit) do
        {:ok, t} ->
          t

        {:gap, t, next} ->
          Logger.warning(
            "projectile_history_gap mechanism=#{inspect(id)} from_us=#{t} next_us=#{next}"
          )

          t
      end
    end)
  end

  @doc "沿弹弦在活动件的局部系扫过实体格。固定格仍走 canonical。"
  def projectile_contact(state, {t0, t1, a, b}, shape, origin_us) do
    alias VoxelRegion.RigidMotion

    hits =
      for {_, m} <- state.mechanisms,
          anchor = scale(m.anchor, 1 / @micro),
          {start_us, stop_us, prev, next} <- m.motion_frames,
          u0 = (start_us - origin_us) / 1.0e6,
          u1 = (stop_us - origin_us) / 1.0e6,
          lo = max(max(t0, u0), (m.valid_from_us - origin_us) / 1.0e6),
          hi = min(t1, u1),
          lo < hi,
          id <- m.sim.dynamic,
          body = m.sim.parts[id].body,
          # 在每个 2.5 ms 刚体步内以相对弦近似旋转。先变换弹心，再裁到共同时间窗。
          p =
            RigidMotion.local_point(
              prev[id],
              sub(Semblance.interpolate(a, b, (u0 - t0) / (t1 - t0)), anchor)
            ),
          q =
            RigidMotion.local_point(
              next[id],
              sub(Semblance.interpolate(a, b, (u1 - t0) / (t1 - t0)), anchor)
            ),
          start = Semblance.interpolate(p, q, (lo - u0) / (u1 - u0)),
          stop = Semblance.interpolate(p, q, (hi - u0) / (u1 - u0)),
          extent = m.extents[id],
          Semblance.intersects?(
            {start, stop},
            {scale(extent, -1), extent},
            if(is_number(shape), do: shape, else: norm(shape))
          ),
          cell <- body.cells,
          cell.size_m > 0,
          f = cell_contact(start, stop, shape, sub(cell.position_m, body.center_m), cell.size_m) do
        t = lo + (hi - lo) * f
        {:terrain, t, Semblance.interpolate(a, b, (t - t0) / (t1 - t0)), :mechanism}
      end

    Enum.min_by(hits, &elem(&1, 1), fn -> nil end)
  end

  defp cell_contact(a, b, r, center, w) when is_number(r),
    do: Semblance.sphere_cell(a, b, r, center, w)

  defp cell_contact(a, b, half, center, w) do
    h = w / 2

    case Semblance.segment_aabb(a, b, half, center, {h, h, h}) do
      {f, _, _} -> f
      nil -> nil
    end
  end

end
