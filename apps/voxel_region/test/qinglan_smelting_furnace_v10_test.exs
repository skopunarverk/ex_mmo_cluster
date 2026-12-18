Code.require_file("support/blueprint_fixture.exs", __DIR__)

defmodule VoxelRegion.QinglanSmeltingFurnaceV10Test do
  @moduledoc """
  只测试（2.2）：隔离空气地形、角色与计时器，真实青岚目录、World 与文件日志。
  炉前站位验证四操作与侧锻台，透空栅必须截住满煤。分三档投矿，逐提交核对热量、产量、
  取空拒绝、全炉宏微格血量与停火后 250 秒。客户端与网络另验。
  在 apps/voxel_region 执行 mix test --no-start test/qinglan_smelting_furnace_v10_test.exs。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.{Damage, OverlayLog, Prefab, TestSupport, World}
  alias VoxelRegion.TestSupport.{Blueprint, WorldClock}
  alias VoxelRegion.Prefab.Catalog

  @dir Path.expand("../../../deploy/gameplay/qinglan/prefabs", __DIR__)
  @old "stone_hearth_forge.vxpd"
  @new "stone_smelting_furnace.vxpd"

  test "历史定义保持原字节，系统目录无损投影四项作业" do
    assert Base.encode16(:crypto.hash(:sha256, File.read!(Path.join(@dir, @old)))) ==
             "8AFFE88A175C1B74CAF3C80FC6A725B4A5DB616D0E49A3E4511CC8573F91B0AC"

    assert {:ok, catalog} = Catalog.open(@dir, nil)
    old = descriptor(catalog, @old)

    assert Base.encode16(old.id, case: :lower) ==
             "8a85134c4d243028c26db5d7ccd4c3af7fafb2bee80ee656930193c2cf91d73c"

    assert {:ok, <<"VXPD", 3::little-32, _::binary>>} = Catalog.read(old)
    assert old.action_bindings == []
    new = descriptor(catalog, @new)
    assert <<"VXPZ", _::binary>> = File.read!(new.source)
    assert {:ok, <<"VXPD", 10::little-32, _::binary>> = bytes} = Catalog.read(new)
    assert {:ok, definition} = Prefab.decode(bytes)
    assert Prefab.encode(definition) == bytes
    assert new.action_bindings == definition.action_bindings
    assert Enum.count(definition.cells, fn {_, m} -> m == 23 end) == 8
    assert {{1, 1, 0}, 24} in definition.macro_cells

    assert new.action_bindings == [
             %{action: :fill, filter: :fuel, label: "加燃料", triggers: [{0, 1, -1}], cells: [{0, 1, 0}]},
             %{action: :fill, filter: :smeltable, label: "投矿料", triggers: [{0, 2, -2}], cells: [{0, 2, 0}]},
             %{action: :ignite, filter: :fuel, label: "炉火", triggers: [{0, 1, -1}], cells: [{0, 1, 0}]},
             %{action: :take, filter: :smelt_product, label: "取成品", triggers: [{0, 2, -2}], cells: [{0, 2, 0}]}
           ]
  end

  @env Path.expand("../../../../Voxim/Content/Voxel/Properties/thermal-environment.json", __DIR__)
  @bounds {{20, 20, 20}, {29, 30, 29}}
  @coal {24, 25, 24}
  @ore {24, 26, 24}
  @core {25, 25, 24}
  @full 2_097_152
  @moduletag timeout: 600_000
  @sword %{item_id: 4, slots: [{"blade", 24}], station_coord: @core}

  defp install(stock \\ 2 * @full) do
    clock = start_supervised!({WorldClock, 0})

    c =
      Blueprint.setup_world(%{
        bounds: @bounds,
        world_opts: [
          production_materials: [8, 11, 12, 15, 16, 19, 23, 24, 40, 46, 47, 48, 55, 81],
          clock: {WorldClock, clock},
          prefab_catalog_path: @dir,
          thermal_environment_path: @env
        ]
      })

    pos = {24.5, 24.9, 22.25}
    eye = {24.5, 25.5, 22.25}
    :ok = GenServer.call(c.actor.player, {:position, pos, eye})
    actor = %{c.actor | position: pos, eye: eye}
    {:ok, catalog, _, published} = Catalog.open_with_roots(@dir, nil)
    %{id: id, publisher: 0} = Enum.find(published, &(&1.name == "石砌熔炼锻炉（作业版）"))

    # 炉体建材、燃料和精矿一次到账，另备十次灭火和一把铜刃长剑的用料。
    {:ok, bytes} = Catalog.read(catalog[id])
    {:ok, ^id, %{material_counts: counts}} = Prefab.compile(bytes, %{})
    supply =
      Map.new(counts.macro, fn {mat, count} -> {mat, count * @full} end)
      |> Map.merge(Map.new(counts.micro, fn {mat, count} -> {mat, count * 4096} end), fn _, m, u -> m + u end)
      |> Map.update!(24, &(&1 + 49_152))
      |> Map.merge(%{8 => 10 * 8192, 15 => 2 * @full, 16 => stock, 19 => 16_384})

    assert {:ok, _} = World.material_supply(c.w, actor.cid, "furnace", supply)

    assert {:ok, seq} =
             World.prefab_intent(c.w, actor, :voxel_prefab_place_v1, %{
               definition_id: id,
               anchor: {192, 192, 192},
               orientation: 0,
               client_intent_seq: 1
             })

    c = Map.merge(c, %{counts: counts, actor: actor, clock: clock, id: {seq, 0}})
    :ok = TestSupport.activate_simulation(c.w, @bounds)
    c
  end

  test "空膛先投矿会落到煤位，确认重力域实际覆盖两腔" do
    c = install()
    assert {:ok, _} = act(c, 2, 1, 16)
    assert snapshot(c).liquid_quantities == %{@ore => @full}
    assert World.liquid_activity(c.w).active_cells > 0
    for _ <- 1..4, do: advance(c, 100)
    assert snapshot(c).liquid_quantities == %{@coal => @full}
    assert materials(c, [@coal, @ore]) == [16, 0]
  end

  test "煤和矿各备两格，一键各装满一格，燃煤炼铜锻剑，取空拒单且保留锻台" do
    smelt(2 * @full, @full)
  end

  # 少量精矿会先于锻台达温，须保证等待锻造期间成品铜仍可完整取出。
  for charge <- [div(@full, 4), div(@full, 2)] do
    test "部分装料 #{charge} 单位可锻剑并足额取铜" do
      smelt(unquote(charge), unquote(charge))
    end
  end

  defp smelt(stock, charge) do
    c = install(stock)
    assert {:error, {:station_too_cold, _, _}} = World.craft_item(c.w, c.actor, @sword)
    assert {:ok, _} = act(c, 2, 0, 15)
    settle(c, %{@coal => @full})
    assert balance(c, 15) == @full
    assert {:ok, _} = act(c, 3, 1, 16)
    settle(c, %{@coal => @full, @ore => charge})
    assert balance(c, 16) == stock - charge
    assert materials(c, [@coal, @ore]) == [15, 16]

    IO.puts("ore_stock=#{stock} filled_coal=#{@full} filled_ore=#{charge}")

    # 每隔正式工具的 0.5 秒供热一次。第二次后仍低于点火点，第三次才起燃。
    for seq <- 4..6 do
      if seq > 4, do: advance(c, 500)
      assert {:ok, _} = act(c, seq, 2, 0)
      coal = rows(snapshot(c))[@coal]
      assert Map.get(coal, :burning, false) == (seq == 6)
      assert coal.temperature_kelvin >= 673.15 == (seq == 6)
      assert balance(c, 15) == @full - (seq - 3) * 8192
      IO.puts("ignite=#{seq - 3} coal_K=#{coal.temperature_kelvin}")
    end

    start = snapshot(c).thermal_accounting
    assert start.supplied_j == 3 * 3_125_000
    {steps, hot} = burn(c, start.elapsed_s, 1)
    ledger = hot.thermal_accounting
    assert ledger.sources == %{}
    assert ledger.combustion_j == steps * 0.5 * 400_000
    assert ledger.supplied_j == start.supplied_j + ledger.combustion_j
    assert ledger.transform_units == charge
    assert ledger.transform_reductant_fuel_j == charge / @full * 200_000_000

    assert rows(hot)[@coal].remaining_fuel_j ==
             800_000_000 - ledger.combustion_j - ledger.transform_reductant_fuel_j

    assert hot.liquid_quantities == %{@coal => @full, @ore => charge}
    assert materials(c, [@ore, @core]) == [24, 24]
    assert balance(c, 19) == 16_384
    assert balance(c, 24) == 49_152

    assert {:ok, %{item_id: 4, name: "Copper刃长剑", count: 1}} =
             World.craft_item(c.w, c.actor, @sword)

    assert [%{item_id: 4, count: 1}] = World.item_balances(c.w, c.actor.cid)
    assert balance(c, 24) == 0
    assert balance(c, 19) == 0
    assert {:ok, _} = act(c, 7, 3, 0)
    assert balance(c, 24) == charge
    advance(c, 500)
    assert {:error, :no_liquid_transfer} = act(c, 8, 3, 0)
    assert balance(c, 24) == charge
    assert materials(c, [@ore, @core]) == [0, 24]
    assert rows(snapshot(c))[@coal].burning
    attempts = extinguish(c, 1)

    # 余热可在停火一分钟后才引发复燃。逐拍覆盖回热峰，并确认全炉已低于点火点。
    rebound =
      for _ <- 1..500, reduce: 0.0 do
        peak ->
          advance(c, 500)
          coal = rows(snapshot(c))[@coal]
          refute coal.burning
          max(peak, coal.temperature_kelvin)
      end

    final = snapshot(c)
    hottest =
      final.property_states
      |> Enum.filter(&Map.has_key?(&1, :temperature_kelvin))
      |> Enum.max_by(& &1.temperature_kelvin)
    assert hottest.temperature_kelvin < 673.15
    IO.puts("cooling_s=250 rebound_K=#{rebound} final_max_K=#{hottest.temperature_kelvin}")
    assert final.liquid_quantities == %{@coal => @full}
    assert balance(c, 8) == (10 - attempts) * 8192
    assert rows(final)[@coal].remaining_fuel_j > 0
    assert_intact(c, final)
    check_heat_log(c, start.elapsed_s)

    IO.puts(
      "forge_step=#{steps} core_K=#{rows(hot)[@core].temperature_kelvin} reductant_J=#{ledger.transform_reductant_fuel_j} sword=1 copper=#{charge} extinguish_count=#{attempts} stopped_coal_K=#{rows(final)[@coal].temperature_kelvin}"
    )
  end

  defp act(c, seq, index, mat, off \\ false) do
    actor =
      Map.merge(c.actor, %{
        received_us: 1_000_000 + WorldClock.now(c.clock) * 1000,
        clock_node: node()
      })

    World.blueprint_action_intent(c.w, actor, %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      instance_id: c.id,
      action_index: index,
      material: mat,
      extinguish: off
    })
  end

  defp balance(c, m),
    do: Enum.find(World.material_balances(c.w, c.actor.cid), &(&1.material == m)).balance

  defp materials(c, cells),
    do: Enum.map(World.material_snapshot(c.w, [], cells).probe_occupancy, & &1.material)

  defp settle(c, expected) do
    # 四侧封闭、下方有支承时，Liquids 可直接休眠。显式投递一步，再走完工具间隔。
    # 观察窗口覆盖完整液体域，逐步核对全部数量，任何炉外残量都会失败。
    send(c.w, :liquid_commit)

    for _ <- 1..5 do
      advance(c, 100)
      assert snapshot(c).liquid_quantities == expected
    end

    assert World.liquid_activity(c.w).active_cells == 0
  end

  defp advance(c, ms) do
    WorldClock.advance(c.clock, ms)

    assert Enum.any?(1..1000, fn _ ->
             TestSupport.simulation_settled?(c.w) or
               (
                 Process.sleep(1)
                 false
               )
           end)
  end

  defp snapshot(c), do: World.simulation_snapshot(c.w, [c.actor.cid], TestSupport.tiles(@bounds))
  defp rows(s), do: for(r <- s.property_states, r.granularity == 0, into: %{}, do: {Damage.macro(r), r})

  defp burn(c, start, n) do
    assert n <= 2400, "燃煤二十分钟内未同时达到炼铜和锻造条件"
    advance(c, 500)
    s = snapshot(c)
    assert_in_delta s.thermal_accounting.elapsed_s, start + n * 0.5, 1.0e-6
    r = rows(s)
    assert r[@coal].burning
    assert r[@coal].hp == r[@coal].max_hp

    if rem(n, 100) == 0 do
      IO.puts(
        "step=#{n} coal_K=#{r[@coal].temperature_kelvin} charge_mat=#{r[@ore].material} charge_K=#{r[@ore].temperature_kelvin} core_K=#{r[@core].temperature_kelvin}"
      )
    end

    if r[@ore].material == 24 and r[@core].temperature_kelvin >= 1000 do
      {n, s}
    else
      burn(c, start, n + 1)
    end
  end

  # 每次只在权威状态已复燃时再次灭火，按工具冷却推进，保留每次付费与热提交。
  defp extinguish(c, n) do
    assert n <= 10, "余煤连续复燃"
    assert {:ok, _} = act(c, 8 + n, 2, 0, true)
    stopped = rows(snapshot(c))[@coal]
    refute stopped.burning
    advance(c, 500)
    next = rows(snapshot(c))[@coal]
    IO.puts("extinguish=#{n} after_K=#{stopped.temperature_kelvin} reignited=#{next.burning}")

    if next.burning do
      extinguish(c, n + 1)
    else
      assert next.temperature_kelvin < 673.15
      n
    end
  end

  defp assert_intact(c, s) do
    shell = Enum.filter(s.property_states, &(&1.owner == c.id))
    IO.inspect({c.counts, Enum.frequencies_by(shell, &{&1.granularity, &1.material})})
    assert Enum.all?(shell, &(&1.hp == &1.max_hp))

    assert rows(s)[@core].owner == c.id
    assert rows(s)[@core].material == 24
  end

  # 一拍内热事务先于转化事务。用真实日志读出替换前的矿温，避免把产物温度算入矿温。
  defp check_heat_log(c, start) do
    log = OverlayLog.File.open(c.opts[:root], World.content_version(c.w))
    txns = OverlayLog.File.replay(log)

    samples =
      for txn <- txns,
          row <- Map.get(txn, :property_states, []),
          row.hp > 0,
          Map.has_key?(row, :temperature_kelvin),
          do: {txn.seq, row}

    [{seq, ore}] =
      for {seq, %{material: 16, temperature_kelvin: t} = row} <- samples,
          t >= 1373.15,
          do: {seq, row}

    assert Damage.macro(ore) == @ore

    assert Enum.any?(samples, fn {id, r} ->
             id == seq + 1 and r.material == 24 and Damage.macro(r) == @ore
           end)

    peaks =
      for {_, r} <- samples, reduce: %{} do
        acc ->
          key =
            case Damage.macro(r) do
              @core -> :core
              _ -> r.material
            end

          Map.update(acc, key, r.temperature_kelvin, &max(&1, r.temperature_kelvin))
      end

    assert (peaks[12] || 0) < 1600 and (peaks[46] || 0) < 1600 and (peaks[47] || 0) < 1600 and
             (peaks[55] || 0) < 1600 and (peaks[23] || 0) < 1600

    assert peaks[81] < 1000
    assert peaks[:core] < 1800 and (peaks[24] || 0) < 1800
    assert peaks[15] < 2273.15
    elapsed = Enum.find(txns, &(&1.seq == seq)).thermal.elapsed_s

    IO.puts(
      "ore_seq=#{seq} transform_step=#{round((elapsed - start) * 2)} peak_K=#{inspect(peaks)}"
    )
  end

  defp descriptor(catalog, file) do
    assert row = Enum.find(Map.values(catalog), &(Path.basename(&1.source) == file))
    row
  end
end
