defmodule VoxelRegion.World.HeatCommit do
  alias VoxelRegion.RefinedSlots
  @moduledoc """
  全局系统功能：热提交的世界后果：写属性事务、液相提交、受热材料转化与部件损伤迁移。

  由 `VoxelRegion.World` 拆出的状态函数：输入与返回都是 World 状态，真值归属与调用时机仍由 World 决定。
  """
  require Logger
  alias VoxelRegion.Damage
  alias VoxelRegion.Prefab
  alias VoxelRegion.{ThermalWork, Transform}
  import VoxelRegion.World.Canonical
  alias VoxelRegion.World.{Observation, Log, Edits, Prefabs, Liquids, ReactionSupply, Structures}

  # 一次热提交的记录写成一笔事务，再处理其几何后果（材料转化）。
  # `commit.extra` 携带本次结构增量和供能者余额。后者与目标实收写进同一笔日志。
  def commit_thermal(
        state,
        %{rows: rows, dead: dead, phase_changes: phase_changes, extra: extra} = commit
      ) do
    committing = System.monotonic_time(:microsecond)
    removed_micros = Map.get(commit, :removed_micros, [])

    # 对 HP 下降的宏格与局部微格（granularity 0/1）检查损伤权限。温度变化不等于破坏，受盾格保留原 HP。
    {rows, state} = protect_damage(state, rows, commit.prior_damage)
    dead =
      Enum.filter(dead, fn row ->
        row.granularity not in [0, 1] or match?(%{hp: hp} when hp == 0, Map.get(state.damage, Damage.key(row)))
      end)

    dead_g1_fine =
      for t <- dead, t.granularity == 1, Map.has_key?(t, :fine_brick),
          do: %{micro: t.micro, owner: t.owner, material: t.material, fine_brick: t.fine_brick}

    dead_g1_micros =
      for t <- dead, t.granularity == 1, not Map.has_key?(t, :fine_brick), do: t.micro

    removed_micros = Enum.uniq(removed_micros ++ dead_g1_micros)
    fine_removed_bricks = Map.get(commit, :fine_removed_bricks, []) ++ dead_g1_fine

    {pruned_micros, pruned_fine} =
      VoxelRegion.World.DebrisPruner.prune_after_removals(state, :system, removed_micros, fine_removed_bricks)

    removed_micros = Enum.uniq(removed_micros ++ Enum.map(pruned_micros, & &1.micro))
    fine_removed_bricks = fine_removed_bricks ++ pruned_fine

    result =
      cond do
        dead == [] and removed_micros == [] and fine_removed_bricks == [] and map_size(phase_changes) > 0 ->
          Liquids.commit_liquid(state, :system, phase_changes, Map.merge(%{property_states: rows}, extra))

        dead == [] and removed_micros == [] and fine_removed_bricks == [] ->
          append_thermal(state, rows, extra)

        true ->
          # 归零与占用删除（含工坊轨道炮出膛电枢微格、燃烧烧空的结构微格与 Fine64 Solid 砖）在同笔事务持久化。
          # 同一步其他节点的温度、热源余量也属于这笔事务；热损伤不发放采掘奖励。
          rows = Enum.map(rows, fn t -> if t.hp == 0.0, do: %{t | flags: 1}, else: t end)
          state = %{state | damage: Enum.reduce(rows, state.damage, fn t, all -> Map.put(all, Damage.key(t), t) end)}
          macros = for t <- dead, t.granularity == 0, do: {Damage.macro(t), 0}
          owners = MapSet.new(for t <- dead, t.granularity == 2, do: t.owner)
          attachments = MapSet.new(for t <- dead, t.granularity == 3, do: t.incarnation)

          settlement =
            %{property_states: rows}
            |> Map.merge(extra)
            |> then(&if(removed_micros != [], do: Map.put(&1, :removed_micros, removed_micros), else: &1))
            |> then(&if(fine_removed_bricks != [], do: Map.put(&1, :fine_removed_bricks, fine_removed_bricks), else: &1))

          Liquids.commit_liquid(state, :system, phase_changes, settlement, macros, owners, attachments)
      end

    case result do
      {:ok, next} -> after_thermal(next, commit, extra, committing)
      {:error, reason} ->
        Logger.error("voxel_thermal_rejected seq=#{state.seq} reason=#{inspect(reason)}")
        # 仅恢复本拍触及的属性，丢弃已消费的原生热域并按原值重建。
        keys = Enum.map(rows, &Damage.key/1)
        damage = Map.merge(Map.drop(state.damage, keys), Map.take(commit.prior_damage, keys))
        %{state | damage: damage, thermal: commit.prior_thermal}
        |> VoxelRegion.World.Pages.index_live_damage(keys)
        |> VoxelRegion.World.Thermal.rebuild_work()
    end
    |> VoxelRegion.World.CasterAccount.clear()
  end

  defp protect_damage(%{voxel_edit_guard_fn: nil} = state, rows, _), do: {rows, state}
  defp protect_damage(state, rows, prior) do
    Enum.map_reduce(rows, state, fn row, s ->
      key = Damage.key(row)
      hp =
        case Map.fetch(prior, key) do
          {:ok, old} -> old.hp
          :error -> row.max_hp
        end

      if row.granularity in [0, 1] and row.hp < hp and
           Edits.guard_damage(s, Damage.macro(row), :system) != :ok do
        restored = %{row | hp: hp}
        {restored, put_in(s.damage[key], restored)}
      else
        {row, s}
      end
    end)
  end

  defp after_thermal(state, commit, extra, committing) do

    # 仅在热事务已提交后推送供能者实付余额。
    for {cid, _} <- Map.get(extra, :caster_energy, %{}),
        recipient = Map.get(state.caster_recipients, cid) do
      VoxelRegion.World.Casting.publish_caster_state(
        recipient,
        0,
        VoxelRegion.World.Casting.caster_status(state, cid)
      )
    end

    # 零功率电路记到本事务为止；此后任何事务（含下面的转化）都使下一拍重新求解（`Thermal.begin/1`）。
    state = if commit.quiet, do: %{state | thermal_quiet_seq: state.seq}, else: state
    transformed = System.monotonic_time(:microsecond)
    state = transform_heated_materials(state, commit.settled)
    now = System.monotonic_time(:microsecond)

    if state.thermal.active,
      do:
        Logger.info(
          "voxel_thermal_callback elapsed_us=#{commit.busy_us + now - committing} wall_us=#{now - commit.started} kernel_steps=#{commit.steps} transform_us=#{now - transformed} sim_s=#{state.thermal.elapsed_s} seq=#{state.seq}"
        )

    state
    |> VoxelRegion.World.Forge.committed(commit.forges, VoxelRegion.Magic.Structure.tick_ms())
    |> Structures.publish_body_repair()
    |> VoxelRegion.World.Projectiles.wake()
  end

  def thermal_commit(state, rows, extra \\ %{}) do
    {:ok, next} = append_thermal(state, rows, extra)
    next
  end

  defp append_thermal(state, rows, extra) do
    before = state
    state = %{
      state
      | seq: state.seq + 1,
        damage: Map.merge(state.damage, Map.new(rows, &{Damage.key(&1), &1}))
    }

    txn = %{
      seq: state.seq,
      entries: [],
      coarse: [],
      property_states: rows,
      thermal: state.thermal
    } |> Map.merge(extra)

    start = System.monotonic_time(:microsecond)
    with :ok <- Log.append_log(before, state, txn, :system) do
      {:ok, publish_thermal(state, txn, rows, start)}
    end
  end

  defp publish_thermal(state, txn, rows, start) do
    persisted = System.monotonic_time(:microsecond)
    state = Log.remember_entry(state, txn)
    remembered = System.monotonic_time(:microsecond)
    Observation.fanout(state, txn)
    fanned = System.monotonic_time(:microsecond)
    state = Observation.fanout_canonical(state, txn, [], [], state)
    broadcast = System.monotonic_time(:microsecond)

    Logger.info(
      "voxel_thermal_commit seq=#{state.seq} sim_s=#{state.thermal.elapsed_s} states=#{length(rows)} persist_us=#{persisted - start} broadcast_us=#{broadcast - persisted} remember_us=#{remembered - persisted} fanout_us=#{fanned - remembered} canonical_us=#{broadcast - fanned} active=#{state.thermal.active} supplied_j=#{state.thermal.supplied_j} environment_j=#{state.thermal.environment_j}" <>
        structure_accounts(state.thermal)
    )

    state
  end

  # 结构账（魔法 v2 切片 4c，决策稿 §4.2）：有过结构的世界才追加，键名即科目名（整数 mJ）。
  defp structure_accounts(thermal) do
    for key <- VoxelRegion.World.Structures.accounts() ++ [:commit_tick, :structure_rounding_mj],
        Map.has_key?(thermal, key),
        into: "",
        do: " #{key}=#{Map.fetch!(thermal, key)}"
  end

  # R8 单向转化：先按同一份几何给达温节点分配反应物，再在一笔几何事务内扣量并换成产物。
  # 占用、归属与完整度比例保留；相对环境的显热减去反应热后按产物热容折算；还原剂按化学燃料比例扣减。
  # 只重判热结算交来的改写行键、此后事务改写的行与上次达阈值而未转化的行（R8-05，`ThermalWork.transform_keys/4`）。
  def transform_heated_materials(state, settled) do
    materials = state.properties.materials
    work = state.thermal_work
    keys = ThermalWork.transform_keys(settled, work.pending, work.due, state.damage)

    due = Enum.sort(for key <- keys, {:ok, t} <- [Map.fetch(state.damage, key)], Transform.due?(t, materials[t.material]),
      do: {key, t})
    state = put_in(state.thermal_work.due, MapSet.new(due, &elem(&1, 0)))

    {ready, carried, next} = ReactionSupply.plan(state, due)
    {products, next} =
      Enum.reduce(ready, {%{}, next}, fn %{row: row, volume: volume, initialized: initialized, paid: used}, {products, s} ->
        material = materials[row.material]
        thermal =
          s.thermal
          |> Map.update(:fuel_initialized_j, initialized, &(&1 + initialized))
          |> Map.update(:transform_reductant_fuel_j, used, &(&1 + used))
          |> Map.update(:transform_j, volume * material["transform_heat_per_macro_j"],
            &(&1 + volume * material["transform_heat_per_macro_j"]))
          |> Map.update(:transform_units, round(volume * liquid_capacity(s)),
            &(&1 + round(volume * liquid_capacity(s))))

        product_id = material["transform_material_id"]
        {cell, slot} = Prefab.macro_slot(row.micro)

        s =
          if row.granularity == 0,
            do: Edits.put_overlay(s, 0, cell, {product_id, MmoContracts.Voxel.Skins.uniform(product_id)}),
            else: put_refined(s, cell,
              Map.update!(RefinedSlots.to_map(Map.fetch!(s.refined, cell)), slot, fn {_, owner} -> {product_id, owner} end))

        temperature = Transform.product_temperature(row.temperature_kelvin, material, materials[product_id],
          ambient_at(s, cell))
        product = %{temperature_kelvin: temperature, integrity: row.hp / row.max_hp}
        {Map.put(products, row.micro, product), %{s | thermal: thermal}}
      end)

    if map_size(products) == 0 do
      next
    else
      cells = products |> Map.keys() |> Enum.map(&elem(Prefab.macro_slot(&1), 0)) |> Enum.uniq()
      preserved = MapSet.new(ready, &Damage.key(&1.row))
      payments = for {_, row} <- Enum.sort(carried), do: %{row | seq: state.seq + 1, request_id: 0}
      settlement = %{transform_products: products, property_states: payments,
        prefab_phase_preserved: preserved}

      case Prefabs.prefab_reply(state, next, :system, cells, settlement) do
        {:reply, {:ok, _}, committed} ->
          Logger.info("voxel_transform seq=#{committed.seq} nodes=#{map_size(products)} transform_j=#{committed.thermal.transform_j}" <>
            " paid_j=#{Enum.sum_by(ready, & &1.paid)} passage_loss_j=#{Enum.sum_by(ready, & &1.loss)}")
          committed

        {:reply, {:error, reason}, _} ->
          Logger.error("voxel_transform failed=#{inspect(reason)}")
          state
      end
    end
  end

  # 产物行在几何事务的新身份（宏格新纪元、微格原出生与归属）下建立；宏格按源完整度比例折算 HP。
  def put_transform_products(state, products) do
    Enum.reduce(products, {state, []}, fn {micro, product}, {s, rows} ->
      {target, s} = target_at(micro, s)
      target = if target.granularity == 2, do: %{target | granularity: 1}, else: target
      row = property_state(s, target) |> Map.put(:temperature_kelvin, product.temperature_kelvin)
      row = if row.granularity == 0, do: %{row | hp: row.max_hp * product.integrity}, else: row
      s = %{s | damage: Map.put(s.damage, Damage.key(row), row)}
      {s, [row | rows]}
    end)
  end

  # Saved micro damage becomes one leaf pool without restoring missing geometry or HP.
  def migrate_component_damage(state) do
    legacy =
      state.damage
      |> Map.values()
      |> Enum.filter(fn row ->
        row.granularity == 1 and not Map.has_key?(row, :temperature_kelvin) and
          not local_damage_owner?(state, row.owner)
      end)
      # 代表行（hd）、损失浮点和与事务行序按行键序定义（叶子无加入次序），不取整表 map 遍历次序。
      |> Enum.sort_by(&Damage.key/1)
      |> Enum.group_by(& &1.owner)

    if legacy == %{} do
      state
    else
      # 规范化是一笔真实的维护事务（新 seq、写日志、经 remember 标脏）：可重放，随切点进页表（m2a §4.3，评审 R3）。
      before = state
      seq = state.seq + 1

      {state, rows} =
        Enum.reduce(Enum.sort_by(legacy, &elem(&1, 0)), {state, []}, fn {owner, rows}, {s, acc} ->
          hp = component_max_hp(s, owner)
          lost = Enum.reduce(rows, 0.0, fn t, sum -> sum + t.max_hp - t.hp end)
          target = %{hd(rows) | granularity: 2, max_hp: hp, hp: hp - lost, seq: seq, request_id: 0}
          removed = for t <- rows, do: %{t | hp: 0.0, flags: 1, seq: seq, request_id: 0}

          damage =
            Map.drop(s.damage, Enum.map(rows, &Damage.key/1)) |> Map.put(Damage.key(target), target)

          {%{s | damage: damage}, acc ++ removed ++ [target]}
        end)

      state = %{state | seq: seq}
      txn = %{seq: seq, entries: [], coarse: [], property_states: rows}
      :ok = Log.append_log(before, state, txn, :system)
      Log.remember_entry(state, txn)
    end
  end
end
