Code.require_file("support/blueprint_fixture.exs", __DIR__)

defmodule VoxelRegion.WorldBlueprintActionsTest do
  @moduledoc "只测试：真实 World + 文件日志，按回执、余额、落格与持久化验证作业。"
  use ExUnit.Case, async: false
  import VoxelRegion.TestSupport.Blueprint
  alias VoxelRegion.World
  @full 2_097_152
  @top {0, 1, 0}
  @cell {1, 2, 1}
  setup ctx do
    clock = start_supervised!({VoxelRegion.TestSupport.WorldClock, 0})
    opts = [clock: {VoxelRegion.TestSupport.WorldClock, clock}, residency_idle_s: 0]
    setup_world(Map.put(ctx, :world_opts, Keyword.merge(opts, Map.get(ctx, :opts, []))))
  end

  defp run(c, seq, idx, mat, off \\ false) do
    actor = Map.merge(c.actor, %{received_us: seq * 1_000_000, clock_node: node()})

    World.blueprint_action_intent(c.w, actor, %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      instance_id: c.id,
      action_index: idx,
      material: mat,
      extinguish: off
    })
  end

  defp material(w, cell), do: hd(World.material_snapshot(w, [], [cell]).probe_occupancy).material

  test "远空近满不越距写入，非法方向与索引显式拒绝", c do
    c = install(c, [{:fill, 19, [{4, 1, 0}, @top]}], %{19 => @full})
    {:ok, _} = World.apply_edit(c.w, @cell, 11)
    assert {:error, :occupied} = run(c, 2, 0, 19)
    assert material(c.w, {5, 2, 1}) == 0
    assert {:error, :invalid_blueprint_action} = run(c, 3, 1, 19)
    assert {:error, :invalid_blueprint_action} = run(c, 4, 0, 0, true)
    assert {:error, :invalid_blueprint_action} = run(c, 5, -1, 19)
    c = refresh(c, {10.5, 1.9, 1.5})
    assert {:error, :out_of_reach} = run(c, 6, 0, 19)
  end

  defp move(c, {x, y, z} = position) do
    eye = {x, y + 0.6, z}
    :ok = GenServer.call(c.actor.player, {:position, position, eye})
    %{c | actor: %{c.actor | position: position, eye: eye}}
  end

  # 入口仍持旧快照，仅 Player 刷新结果发生移动。
  defp refresh(c, position) do
    move(c, position)
    c
  end

  for {y, result} <- [{13, :out_of_reach}, {7, :ok}] do
    test "中心高 10 m、眼高 10.6 m，垂直目标 y=#{y} 按中心裁决", c do
      c = move(c, {1.5, 10.0, 1.5})
      c = install(c, [{:fill, 19, [{0, unquote(y) - 9, 0}]}], %{19 => @full}, {8, 72, 8})

      if unquote(result) == :ok do
        assert {:ok, _} = run(c, 2, 0, 19)
        assert material(c.w, {1, 7, 1}) == 19
      else
        assert {:error, :out_of_reach} = run(c, 2, 0, 19)
        assert balance(c, 19) == @full
      end
    end
  end

  defp balance(c, m),
    do: Enum.find(World.material_balances(c.w, c.actor.cid), &(&1.material == m)).balance

  defp snapshot(w), do: VoxelRegion.TestSupport.observe(w, [1001, 1002], {{0, 0, 0}, {1, 1, 1}})
  defp row(w, cell), do: hd(World.material_snapshot(w, [], [cell]).probe_occupancy)

  defp tick(w, msg) do
    send(w, msg)

    assert Enum.any?(1..500, fn _ ->
             VoxelRegion.TestSupport.simulation_settled?(w) or
               (
                 Process.sleep(10)
                 false
               )
           end)
  end

  @tag bounds: {{1, 2, 1}, {2, 4, 2}}
  test "域内煤和精矿一次装满，沉降后一次取空；静置同材满格无数量也不可续填", c do
    c =
      install(c, for(m <- [15, 16], kind <- [:fill, :take], do: {kind, m, [{0, 2, 0}, @top]}), %{
        15 => 2 * @full,
        16 => @full
      })

    for {m, i} <- [{15, 0}, {16, 2}] do
      assert {:ok, _} = run(c, 2 + i, i, m)
      assert snapshot(c.w).liquid_units[{1, 3, 1}] == @full
      for _ <- 1..4, do: tick(c.w, :liquid_commit)
      assert snapshot(c.w).liquid_units[@cell] == @full
      assert {:ok, _} = run(c, 3 + i, i + 1, 0)
      assert material(c.w, @cell) == 0
      assert balance(c, m) == if(m == 15, do: 2 * @full, else: @full)
    end

    {:ok, _} = World.apply_edit(c.w, {1, 3, 1}, 15)
    assert {:ok, _} = run(c, 6, 0, 15)
    assert snapshot(c.w).liquid_units == %{@cell => @full}
  end

  for {label, bounds} <- [{"禁用", nil}, {"域外", {{3, 0, 0}, {4, 4, 4}}}] do
    @tag bounds: bounds
    test "真液体#{label}不回退为实心，静态煤走整格放置", c do
      c = install(c, [{:fill, 21, [@top]}, {:fill, 15, [@top]}], %{21 => @full, 15 => @full})
      assert {:error, :invalid_liquid_operation} = run(c, 2, 0, 21)
      assert {:ok, _} = run(c, 3, 1, 15)
      assert %{material: 15, placed_by: 1001} = row(c.w, @cell)
      refute Map.has_key?(snapshot(c.w).liquid_units, @cell)
    end
  end

  @tag bounds: {{1, 2, 1}, {2, 3, 2}}
  test "带量冰按固相写入和回收，焓与完整度守恒", c do
    c = install(c, [{:fill, 20, [@top]}, {:take, 20, [@top]}], %{20 => @full, 15 => 262_144})
    assert {:ok, _} = run(c, 2, 0, 20)
    assert row(c.w, @cell).placed_by == 1001
    c = move(c, {1.5, 1.9, 3.5})

    query = %{
      request_id: 3,
      client_intent_seq: 3,
      logical_scene_id: 1,
      action: 0,
      tool_id: 14,
      direction: {0.0, 0.0, -1.0},
      granularity: 0,
      micro: {0, 0, 0},
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }

    assert {:ok, %{material: 20} = hit} = World.tool_intent(c.w, c.actor, query)

    request =
      Map.merge(
        %{query | action: 1},
        Map.take(hit, [:micro, :granularity, :incarnation, :owner, :material])
      )

    assert {:ok, _} =
             World.tool_intent(
               c.w,
               Map.merge(c.actor, %{received_us: 3_000_000, clock_node: node()}),
               request
             )

    before = snapshot(c.w)
    ice = Enum.find(Map.values(before.damage), &(&1.material == 20))
    assert ice.phase_energy_j > 0
    assert before.liquid_units[@cell] == @full
    assert {:ok, _} = run(c, 4, 1, 20)
    saved = snapshot(c.w)
    assert balance(c, 20) == @full
    {energy, integrity} = saved.phase_inventory[{1001, 20}]
    assert_in_delta energy, ice.phase_energy_j, 0.001
    assert_in_delta integrity, @full * ice.hp / ice.max_hp, 1.0e-6
    assert saved.thermal.removed_j == before.thermal.removed_j
    assert saved.liquid_units == %{}
  end

  test "实心原木、必掉落材料与草花分别只退一次放置成本，回执可重放", c do
    c =
      install(c, for(m <- [19, 46, 32], kind <- [:fill, :take], do: {kind, m, [{1, 1, 0}]}), %{
        19 => @full,
        46 => @full,
        32 => 262_144
      })

    {:ok, _} = World.apply_edit(c.w, {2, 1, 1}, 1)

    for {m, i} <- [{19, 0}, {46, 2}, {32, 4}] do
      assert {:ok, _} = run(c, 2 + i, i, m)
      assert balance(c, m) == 0
      assert row(c.w, {2, 2, 1}).placed_by == 1001
      assert {:ok, seq} = run(c, 3 + i, i + 1, m)
      assert {:ok, ^seq} = run(c, 3 + i, i + 1, m)
      assert {:error, :replayed_build} = run(c, 2 + i, i, m)
      assert balance(c, m) == if(m == 32, do: 262_144, else: @full)
    end
  end

  @tag bounds: {{1, 2, 1}, {2, 3, 2}}
  test "公会授权贯穿流动与整格提交，身体阻挡不扣料", c do
    c =
      install(c, [{:fill, 15, [@top]}, {:take, 15, [@top]}, {:fill, 19, [@top]}], %{
        15 => @full,
        19 => @full
      })

    {:ok, _} = World.author_regions(c.w, [%{holder: {:guild, 77}, min: {1, 1}, max: {1, 1}}])
    denied = actor(1001, self(), %{guild_id: 77, guild_permissions: []})
    assert {:error, :protected_region} = run(%{c | actor: denied}, 2, 0, 15)

    c = %{
      c
      | actor: actor(1001, self(), %{guild_id: 77, guild_permissions: [:build_on_guild_plot]})
    }

    assert {:ok, _} = run(c, 3, 0, 15)
    assert {:ok, _} = run(c, 4, 1, 0)
    body = %{cid: 1002, position: {1.5, 2.5, 1.5}, profile: %{radius: 0.35, half_height: 0.9}}

    assert {:error, :occupied_by_body} =
             run(%{c | actor: Map.put(c.actor, :body_capsules, [body])}, 5, 2, 19)

    assert {:ok, _} = run(c, 6, 2, 19)
  end

  test "预制铜核心不可抠，替换和拆除都使旧身份失效", c do
    c = install(c, [{:take, 24, [{0, 0, 0}]}], %{})
    assert {:error, :no_liquid_transfer} = run(c, 2, 0, 24)
    assert material(c.w, {1, 1, 1}) == 24

    assert {:ok, seq} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_replace_v1, %{
               instance_id: c.id,
               definition_id: c.definition,
               client_intent_seq: 3
             })

    assert {:error, :instance_not_found} = run(c, 4, 0, 0)

    assert {:ok, _} =
             World.prefab_intent(c.w, c.actor, :voxel_prefab_remove_v1, %{
               instance_id: {seq, 0},
               client_intent_seq: 5
             })

    assert {:error, :instance_not_found} = run(%{c | id: {seq, 0}}, 6, 0, 0)
  end

  test "正式青岚目录的冷煤单次仅供热，未燃时不能熄灭", c do
    c = install(c, [{:fill, 15, [@top]}, {:ignite, 15, [@top]}], %{15 => 2 * @full, 8 => @full})
    assert {:ok, _} = run(c, 2, 0, 15)
    assert {:ok, _} = run(c, 3, 1, 0)
    assert balance(c, 15) == @full - 8192
    assert {:error, :not_burning} = run(c, 4, 1, 0, true)
    assert balance(c, 8) == @full
  end

  @tag opts: [production_materials: [8, 15, 24]]
  test "点火跳过未准入的原木，给第二格煤供热", c do
    c = install(c, [{:ignite, :fuel, [@top, {1, 1, 0}]}], %{15 => @full})
    {:ok, _} = World.apply_edits(c.w, [{@cell, 19}, {{2, 2, 1}, 15}])
    assert {:ok, _} = run(c, 2, 0, 0)

    hot =
      for {_, t} <- snapshot(c.w).damage,
          t.temperature_kelvin > 293.15,
          do: {VoxelRegion.Damage.macro(t), t.material}

    assert hot == [{{2, 2, 1}, 15}]
    assert balance(c, 15) == @full - 8192
  end

  test "正式青岚煤预热后两人竞争最后一次点火，显式灭火后按余燃料向下折算", c do
    c =
      install(c, [{:fill, 15, [@top]}, {:ignite, 15, [@top]}, {:take, 15, [@top]}], %{
        15 => 2 * @full,
        8 => @full
      })

    b = %{c | actor: actor(1002, c.actor.player)}
    {:ok, _} = World.material_supply(c.w, 1002, "more", %{15 => @full})
    assert {:ok, _} = run(c, 2, 0, 15)

    assert {:ok, _} = run(c, 3, 1, 0)
    assert balance(c, 15) == @full - 8192

    results =
      Enum.map([c, b], fn x -> Task.async(fn -> run(x, 6, 1, 0) end) end) |> Task.await_many()

    assert [{:error, :already_burning}, {:ok, _}] = Enum.sort(results)

    for {{x, previous}, result} <- Enum.zip([{c, @full - 8192}, {b, @full}], results) do
      assert balance(x, 15) == previous - if(match?({:ok, _}, result), do: 8192, else: 0)
    end

    assert balance(c, 8) == @full
    tick(c.w, :thermal_commit)
    assert {:ok, _} = run(c, 7, 1, 0, true)
    assert balance(c, 8) == @full - 8192
    assert {:error, :not_burning} = run(c, 8, 1, 0, true)
    coal = Enum.find(Map.values(snapshot(c.w).damage), &(&1.material == 15))
    before = balance(c, 15)
    assert {:ok, _} = run(c, 9, 2, 0)
    assert balance(c, 15) - before == floor(@full * coal.remaining_fuel_j / 800_000_000)
    assert balance(c, 15) - before < @full
  end

  defmodule Terrain do
    @moduledoc "只测试：原点页提供天然水、铜与矿，远页只有天然水。"
    alias VoxelRegion.TestSupport.Source
    alias MmoContracts.Voxel.{Codec, Payload, Skins}
    defdelegate open(opts), to: Source
    defdelegate content_version(s), to: Source
    defdelegate world_dir(s), to: Source
    defdelegate generated(s), to: Source
    defdelegate ensure(s, l, r), to: Source

    def read(s, 0, {rx, 0, 0} = region) when rx in [0, 2, 4] do
      {:ok, bytes, _} = Source.read(s, 0, region)
      {:ok, p} = Payload.decode(bytes)

      cells = if rx == 0, do: [{1, 21}, {2, 24}, {3, 16}], else: [{rx * 64 + 1, 21}]

      overrides =
        for {x, m} <- cells,
            into: %{},
            do: {Payload.local(region, {x, 2, 1}), {m, Skins.uniform(m)}}

      bytes = Payload.encode(p, overrides, 0, 123)
      {:ok, h} = Codec.decode_payload_header(bytes)
      {:ok, bytes, h}
    end

    defdelegate read(s, l, r), to: Source
  end

  @tag opts: [source: Terrain]
  test "无数量天然水、无来源天然铜与矿不可取", c do
    c = install(c, for({m, i} <- Enum.with_index([21, 24, 16]), do: {:take, m, [{i, 1, 0}]}), %{})

    for {m, i} <- Enum.with_index([21, 24, 16]) do
      assert %{material: ^m, placed_by: nil} = row(c.w, {1 + i, 2, 1})
      assert {:error, :no_liquid_transfer} = run(c, 2 + i, i, 0)
      assert balance(c, m) == 0
    end

    assert snapshot(c.w).liquid_units == %{}
  end

  @water {128, 1, 0}
  # 落在相邻页内侧（世界 x=126、254），不触碰页 2 / 页 4 的 1 格边界环，确保放置时不提前装页或接纳天然水。
  @water_trigger {125, 1, 0}
  @far_water_trigger {253, 1, 0}
  @water_bounds {{129, 2, 1}, {258, 3, 2}}

  test "核心退休后在未编辑的页 2 外部准备来源时仍持有实例", c do
    c =
      install(
        c,
        [{:fill, 19, [@water_trigger], [@water]}],
        %{19 => @full},
        {8, 8, 8},
        [{@water_trigger, 24}]
      )

    refute_received {:prepared, 0, {2, 0, 0}}
    retire(c)
    c = move(c, {128.5, 1.9, 1.5})
    assert {:ok, _} = run(c, 2, 0, 19)
    assert_received {:prepared, 0, {2, 0, 0}}
    assert material(c.w, {129, 2, 1}) == 19
    assert balance(c, 19) == 0
  end

  defp retire(c) do
    :ok = World.compact(c.w)
    res = World.maintain_residency(c.w)
    assert res.status == :ready
    refute Map.has_key?(:sys.get_state(c.w).instances, c.id), inspect(res)
  end

  @tag opts: [source: Terrain], bounds: @water_bounds
  test "入口距 3.1 m、刷新距 2.9 m，首帧即接纳新页天然水并取空", c do
    c =
      install(
        c,
        [{:take, 21, [@water_trigger], [@water]}],
        %{},
        {8, 8, 8},
        [{@water_trigger, 24}]
      )

    refute_received {:prepared, 0, {2, 0, 0}}
    c = c |> move({126.4, 2.5, 1.5}) |> refresh({126.6, 2.5, 1.5})
    assert {:ok, _} = run(c, 2, 0, 0)
    assert_received {:prepared, 0, {2, 0, 0}}
    assert balance(c, 21) == @full
    assert material(c.w, {129, 2, 1}) == 0
  end

  @tag opts: [source: Terrain, log: VoxelRegion.TestSupport.SimulationIoLog],
       bounds: @water_bounds
  test "取水后压实退页，同帧不受冷读故障影响，同帧与旧序均不接纳另一页水", c do
    alias VoxelRegion.TestSupport.SimulationIoLog

    c =
      install(
        c,
        [{:take, 21, [@water_trigger, @far_water_trigger], [@water, {256, 1, 0}]}],
        %{},
        {8, 8, 8},
        [{@water_trigger, 24}, {@far_water_trigger, 24}]
      )
      |> move({128.5, 1.9, 1.5})

    refute_received {:prepared, 0, {2, 0, 0}}
    refute_received {:prepared, 0, {4, 0, 0}}
    assert {:ok, seq} = run(c, 2, 0, 0)
    tick(c.w, :liquid_commit)
    tick(c.w, :thermal_commit)
    retire(c)
    settled_seq = World.seq(c.w)
    c = move(c, {256.5, 1.9, 1.5})
    SimulationIoLog.mode(:fail, self(), {0, {0, 0, 0}})

    cold =
      try do
        run(c, 2, 0, 0)
      after
        SimulationIoLog.clear()
      end

    assert {:ok, ^seq} = run(c, 2, 0, 0)
    assert {:error, :replayed_build} = run(c, 1, 0, 0)
    assert {cold, World.seq(c.w)} == {{:ok, seq}, settled_seq}
    refute_received {:simulation_io_read, _, _}
    assert balance(c, 21) == @full
  end

  @tag opts: [source: Terrain, log: VoxelRegion.TestSupport.Log], bounds: @water_bounds
  test "天然水接纳拒写透传日志原错，解除后同序可取", c do
    c =
      install(
        c,
        [{:take, 21, [@water_trigger], [@water]}],
        %{},
        {8, 8, 8},
        [{@water_trigger, 24}]
      )
      |> move({128.5, 1.9, 1.5})

    refute_received {:prepared, 0, {2, 0, 0}}
    seq = World.seq(c.w)

    path =
      VoxelRegion.TestSupport.Log.open(c.opts[:root], World.content_version(c.w)) <> ".reject"

    File.write!(path, "")
    assert {:error, :test_disk_failure} = run(c, 2, 0, 0)
    assert World.seq(c.w) == seq
    File.rm!(path)
    assert {:ok, _} = run(c, 2, 0, 0)
    assert balance(c, 21) == @full
  end

  @tag opts: [source: Terrain, log: VoxelRegion.TestSupport.Log], bounds: @water_bounds
  test "独立来源准备遇到天然水接纳失败，读取入口同样返回原错", c do
    path = VoxelRegion.TestSupport.Log.open(c.opts[:root], World.content_version(c.w))
    File.write!(path <> ".reject", "")
    assert {:error, :test_disk_failure} = World.material_snapshot(c.w, [], [{129, 2, 1}])
    assert World.seq(c.w) == 0
  end

  test "用原目录重启后，热发布实例缺定义返回 unknown_prefab", c do
    dir = Path.join(c.opts[:root], "published")
    File.mkdir_p!(dir)

    installed =
      install(
        %{c | opts: Keyword.put(c.opts, :prefab_catalog_path, dir)},
        [{:fill, 19, [@top]}],
        %{19 => @full}
      )

    :ok = World.compact(c.w)
    stop_supervised!(World)
    c = %{installed | w: start_supervised!({World, c.opts})}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :unknown_prefab} = run(c, 2, 0, 19)
      end)

    assert log =~
             "instance=#{inspect(c.id)} definition_id=#{Base.encode16(c.definition, case: :lower)}"

    assert balance(c, 19) == @full
  end

  for mat <- [20, 15] do
    @tag bounds: {{2, 2, 1}, {3, 3, 2}}
    test "材料 #{mat} 覆盖受热短草，只记一次旧草显热移除", c do
      mat = unquote(mat)
      c = install(c, [{:fill, mat, [{1, 1, 0}]}], %{mat => @full})
      {:ok, _} = World.apply_edits(c.w, [{{2, 1, 1}, 1}, {{2, 2, 1}, 32}])
      heat(c, [2, 2, 1], 1_000_000.0)
      before = snapshot(c.w)
      grass = Enum.find(Map.values(before.damage), &(&1.material == 32))
      assert grass.temperature_kelvin > 293.15
      assert {:ok, _} = run(c, 2, 0, mat)
      assert material(c.w, {2, 2, 1}) == mat

      assert_in_delta snapshot(c.w).thermal.removed_j - before.thermal.removed_j,
                      24_852 * (grass.temperature_kelvin - 293.15),
                      0.001
    end
  end

  test "真实矿石接触煤热变铜，压实冷启动仍认放置来源", c do
    c = install(c, [{:fill, 16, [@top]}, {:take, 24, [@top]}], %{16 => @full})
    assert {:ok, _} = run(c, 2, 0, 16)
    {:ok, _} = World.apply_edit(c.w, {2, 2, 1}, 15)
    heat(c, [1, 2, 1], 25_000_000.0)
    assert %{material: 24, placed_by: 1001} = row(c.w, @cell)
    :ok = World.compact(c.w)
    stop_supervised!(World)
    c = %{c | w: start_supervised!({World, c.opts})}
    assert {:ok, _} = run(c, 3, 1, 24)
    assert balance(c, 24) == @full
    assert material(c.w, @cell) == 0
  end

  defp heat(c, cell, energy) do
    path = Path.join(c.opts[:root], "pulse.json")

    File.write!(
      path,
      Jason.encode!(%{
        classification: "Test-only",
        source_macro: cell,
        ambient_kelvin: 293.15,
        environment_w_per_m2_k: 10.0,
        tolerance_kelvin: 0.01,
        emissivity: 0.0,
        view_range_cells: 8,
        power_w: energy * 2,
        energy_j: energy
      })
    )

    :ok = World.thermal_experiment(c.w, path)
    tick(c.w, :thermal_commit)
  end

  test "退休实例由定位表恢复，远页空腔接入跨冷页电路，动态缺页只结一笔", c do
    c =
      install(
        c,
        [{:fill, 24, [{128, 0, 0}], [{128, 1, 0}, {128, 2, 0}]}],
        %{24 => 2 * @full},
        {8, 8, 8},
        [{{128, 0, 0}, 11}]
      )
    {:ok, _} = World.apply_edits(c.w, for(x <- 130..259, do: {{x, 2, 1}, 24}))
    :ok = World.compact(c.w)
    assert World.maintain_residency(c.w).status == :ready
    state = :sys.get_state(c.w)
    refute Map.has_key?(state.instances, c.id)
    for x <- [2, 4], do: refute(VoxelRegion.World.Pages.resident?(state, {0, {x, 0, 0}}))
    c = move(c, {129.5, 1.9, 1.5})
    seq = World.seq(c.w) + 1
    old = Logger.level()
    Logger.configure(level: :info)

    try do
      log = ExUnit.CaptureLog.capture_log(fn -> assert {:ok, ^seq} = run(c, 2, 0, 24) end)
      assert log =~ "voxel_circuit_admission status=page_io"
    after
      Logger.configure(level: old)
    end

    assert {:ok, ^seq} = run(c, 2, 0, 24)
    assert World.seq(c.w) == seq
    assert balance(c, 24) == @full
    assert material(c.w, {129, 2, 1}) == 24
    assert material(c.w, {129, 3, 1}) == 0
  end

  test "放置阶段拒绝平移后越界的作业空腔", c do
    bytes =
      VoxelRegion.Prefab.encode(%{
        cells: [],
        children: [],
        macro_cells: [{{0, 0, 0}, 24}],
        action_bindings: [
          %{
            action: :fill,
            filter: :fuel,
            label: "",
            triggers: [{0, 0, 0}],
            cells: [{2_147_483_647, 0, 0}]
          }
        ]
      })

    dir = c.opts[:prefab_catalog_path]
    File.write!(Path.join(dir, "edge.vxpd"), bytes)
    :ok = World.publish_prefabs(c.w, dir)

    assert {:error, :invalid_coordinate} =
             World.place_prefab(c.w, :crypto.hash(:sha256, bytes), {8, 8, 8}, 0)
  end

  @tag bounds: {{1, 2, 1}, {3, 3, 2}}
  test "装填和手动倾倒共用目录工具冷却，小额余额部分转移", c do
    c = install(c, [{:fill, 15, [@top, {1, 1, 0}]}], %{15 => @full + 4096})
    assert {:ok, _} = run(c, 2, 0, 15)
    c = move(c, {2.5, 1.9, 1.5})
    actor = Map.merge(c.actor, %{received_us: 2_010_000, clock_node: node()})

    assert {:error, :tool_cooldown} =
             World.production_intent(c.w, actor, %{
               request_id: 3,
               client_intent_seq: 3,
               action: 3,
               tool_id: 12,
               coord: {2, 2, 1},
               material: 15
             })

    assert {:ok, _} = run(c, 4, 0, 15)
    assert snapshot(c.w).liquid_units[{2, 2, 1}] == 4096
    assert balance(c, 15) == 0
  end

  test "挂载炉体方块被毁显式拒单 trigger_missing，仅挂载块越距亦拒绝 out_of_reach", c do
    # 后核 {0,0,0} 维持实例存活，前门挂载块 {0,0,-1} 与作用格 {0,1,0} 分离。
    c =
      install(
        c,
        [{:fill, 19, [{0, 0, -1}], [@top]}],
        %{19 => 2 * @full},
        {8, 8, 8},
        [{{0, 0, -1}, 11}]
      )

    # 玩家绕到背侧：离作用格 {1,2,1} 2.6 m（<=3m），但离前门挂载块 {1,1,0} 3.6 m（>3m）→ 拒绝
    c = move(c, {1.5, 1.9, 4.1})
    assert {:error, :out_of_reach} = run(c, 2, 0, 19)

    # 回到前门侧正常触及并装填成功
    c = move(c, {1.5, 1.9, 1.5})
    assert {:ok, _} = run(c, 3, 0, 19)
    assert material(c.w, @cell) == 19
    {:ok, _} = World.apply_edit(c.w, @cell, 0)

    # 敲毁前门挂载块 {1,1,0}（后核 {1,1,1} 仍在，实例存活）→ 必须返回 :trigger_missing
    {:ok, _} = World.apply_edit(c.w, {1, 1, 0}, 0)
    assert {:error, :trigger_missing} = run(c, 4, 0, 19)
    assert material(c.w, @cell) == 0
  end
end
