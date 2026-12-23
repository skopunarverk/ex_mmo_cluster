Code.require_file("item_case.exs", __DIR__)

defmodule VoxelRegion.WorldCopperPickForgeTest do
  @moduledoc """
  只测试（2.2）：独占文件 World、青岚目录和有限热源，角色与毫秒时钟用夹具。
  经正式制作入口核对热拍、锻台占用和资产，不覆盖 Scene 中断来源、PG 或网络。
  在 apps/voxel_region 运行 mix test --no-start test/world_copper_pick_forge_test.exs。
  """
  use VoxelRegion.ItemCase, async: false
  alias VoxelRegion.TestSupport.WorldClock

  @catalog Path.expand("../../../deploy/gameplay/qinglan/properties.json", __DIR__)
  @box {{0, 0, 0}, {8, 8, 8}}
  @core {4, 2, 2}
  @pick %{item_id: 2, slots: [{"head", 24}], station_coord: @core}
  @one %{19 => 8 * @micro, 24 => 16 * @micro}
  @two Map.new(@one, fn {m, u} -> {m, 2 * u} end)

  setup %{root: root, env: env} do
    clock = start_supervised!({WorldClock, 0})

    opts =
      Keyword.merge(world_opts(root, @catalog, env),
        world_profile: TestSupport.isolated_profile(),
        production_materials: [19, 24],
        clock: {WorldClock, clock}
      )

    w = start_supervised!({World, opts})
    :ok = TestSupport.activate_simulation(w, @box)
    a = actor(1001)
    {:ok, _} = World.material_supply(w, a.cid, "two-picks", @two)
    {:ok, _} = World.apply_edit(w, :operator, @core, 24)
    # 只在首个半秒加热铜台，此后靠台体余热传给工件。
    :ok = World.thermal_experiment(w, heat_fixture(root, @core, 68_000_000.0, 34_000_000.0))
    c = %{w: w, clock: clock, a: a}
    advance(c, 1)
    c
  end

  test "热台放冷坯，四秒未完成，达成后只结一把镐", %{w: w, a: a} = c do
    key = prepare(w, a)
    :ok = World.start_forge(w, key, a, @pick)
    assert [%{cell: @core, temperature_kelvin: 293.15, work_ms: 0}] = blanks(w)
    advance(c, 8)
    snap = World.simulation_snapshot(w, [a.cid], TestSupport.tiles(@box))
    assert [%{work_ms: work, required_ms: 4000} = reading] = snap.forge_workpieces
    [%{temperature_kelvin: station}] = snap.property_states
    seq = snap.seq
    assert_received {:forge_progress, ^key, ^reading, ^station, ^seq}
    assert work > 0 and work < 4000
    book = ledger(w)
    assert_in_delta book.elapsed_s, 4.5, 1.0e-6
    refute_received {:forge_ready, ^key, _}
    assert book.forge_exchange_j > 0
    :ok = World.commit_channel(w, :craft, key, a, @pick)
    assert_receive {:craft_committed, ^key, {:error, :forge_required}}, 1500
    assert World.item_balances(w, a.cid) == []
    assert stock(w, a) == @two

    # 余热充足的这台在随后四秒内应完成，按实际达成的那一拍提交。
    ready = wait_ready(c, key, 8)

    IO.puts(
      "forge key=#{inspect(key)} pending_s=4 absorbed_j=#{book.forge_exchange_j} ready_s=#{ready.elapsed_s - 0.5}"
    )

    assert stock(w, a) == @two
    :ok = World.commit_channel(w, :craft, key, a, @pick)
    assert_receive {:craft_committed, ^key, {:ok, %{item_id: 2, count: 1}}}, 1500
    assert blanks(w) == []
    :ok = World.commit_channel(w, :craft, key, a, @pick)
    assert_receive {:craft_committed, ^key, {:error, :forge_required}}, 1500
    assert [%{item_id: 2, count: 1}] = World.item_balances(w, a.cid)
    assert stock(w, a) == @one
  end

  test "同台两人预检通过，只容一件，取消后不再换热并让台", %{w: w, a: a} = c do
    b = actor(1002)
    {:ok, _} = World.material_supply(w, b.cid, "one-pick", @one)
    first = prepare(w, a)
    second = prepare(w, b)
    :ok = World.start_forge(w, first, a, @pick)
    :ok = World.start_forge(w, second, b, @pick)
    assert_receive {:forge_ready, ^second, {:error, :station_busy}}, 1500
    advance(c, 1)
    exchange = ledger(w).forge_exchange_j
    assert exchange > 0
    :ok = World.cancel_forge(w, first)
    advance(c, 1)
    refute_received {:forge_progress, ^second, _, _, _}
    after_cancel = World.simulation_snapshot(w, [], TestSupport.tiles(@box))
    assert after_cancel.thermal_accounting.forge_exchange_j == exchange

    # 本世界只有一格铜台。坯已离场，累计吸热仍须与台温和外界收支相符。
    [%{temperature_kelvin: kelvin}] = after_cancel.property_states

    assert_in_delta 34_500 * (kelvin - 293.15) + exchange,
                    after_cancel.thermal_accounting.supplied_j +
                      after_cancel.thermal_accounting.environment_j,
                    1.0e-5

    assert stock(w, a) == @two
    next = prepare(w, b)
    # 取消前的一拍可以已发出，此后新热拍不得再向已撤销动作发进展。
    assert_received {:forge_progress, ^first, _, _, _}
    :ok = World.start_forge(w, next, b, @pick)
    wait_ready(c, next, 16)
    refute_received {:forge_progress, ^first, _, _, _}
    refute_received {:forge_ready, ^first, :ok}
  end

  test "拆除后原位重放同材质不继承旧工件", %{w: w, a: a} = c do
    key = prepare(w, a)
    :ok = World.start_forge(w, key, a, @pick)
    advance(c, 1)
    {:ok, _} = World.apply_edit(w, :operator, @core, 0)
    {:ok, _} = World.apply_edit(w, :operator, @core, 24)
    advance(c, 1)
    assert_received {:forge_ready, ^key, {:error, :invalid_station}}
    assert stock(w, a) == @two
  end

  defp prepare(w, actor) do
    key = make_ref()
    :ok = World.prepare_channel(w, :craft, key, actor, @pick)
    assert_receive {:craft_prepared, ^key, result}, 1500
    assert result == {:ok, :forge}
    key
  end

  defp stock(w, a), do: Map.new(World.material_balances(w, a.cid), &{&1.material, &1.balance})
  defp ledger(w), do: World.simulation_snapshot(w, [], TestSupport.tiles(@box)).thermal_accounting

  defp blanks(w),
    do: World.simulation_snapshot(w, [1001], TestSupport.tiles(@box)).forge_workpieces

  defp wait_ready(c, key, steps) do
    Enum.find_value(1..steps, fn _ ->
      advance(c, 1)

      receive do
        {:forge_ready, ^key, :ok} -> ledger(c.w)
        {:forge_ready, ^key, error} -> flunk("热锻被拒 #{inspect(error)}")
      after
        0 -> nil
      end
    end) || flunk("热锻在 #{steps} 个热拍内未完成")
  end

  defp advance(%{w: w, clock: clock}, steps) do
    for _ <- 1..steps do
      WorldClock.advance(clock, 500)

      assert Enum.any?(1..1000, fn _ ->
               TestSupport.simulation_settled?(w) or
                 (
                   Process.sleep(1)
                   false
                 )
             end)
    end
  end
end
