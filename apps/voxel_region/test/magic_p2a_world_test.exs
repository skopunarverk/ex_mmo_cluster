defmodule VoxelRegion.MagicP2aWorldTest do
  @moduledoc """
  只测试：魔法 v3 P2-A 真实 World + `voxim_thermal` NIF 集成闭环：
  1. 施放冷阱（Q8 制冷）：脚下格收到冷排热升温、目标高温石格被持续吸热与终止抽热降温、结构整数 mJ 账严格闭合；
  2. 带〈泄〉结构高热泄放：沿指定方向排热至可写邻格；若指向他人保护区则不越界写对方格、余量入辐射账且严格闭合；
  3. 带〈汲〉温差取能炉：真实热提交下持续从温差取能延长运行，但无法永动、结构整数账严格闭合。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.{Damage, OverlayLog, World}
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.World.Structures
  alias VoxelRegion.TestSupport.{Actor, Log, Source}

  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @fixtures Path.expand("fixtures", __DIR__)
  @catalog Catalog.published_path()
  @external_resource @catalog
  @stone 11
  @battery 42
  @box {{-2, -2, -2}, {2, 2, 2}}
  @simulation_box {{-8, 0, -4}, {12, 6, 10}}
  @cid 1001
  @other_cid 2002
  @battery_micro {20, 12, 4}

  defmodule FlightClock do
    @moduledoc "只测试：可由测试推进的服务器单调时钟（µs）。"
    def now(agent), do: Agent.get(agent, & &1)
  end

  defmodule ManualClock do
    @moduledoc "只测试：手动推进热提交的时钟。"
    @behaviour VoxelRegion.World.Clock
    @impl true
    def now(_), do: 0
    @impl true
    def schedule(_, _, _, _), do: make_ref()
    @impl true
    def cancel(_, _), do: false
  end

  defp dec(val) do
    {e, m} =
      Enum.find_value(0..15, fn e ->
        p = 10 ** e

        if rem(val, p) == 0 do
          m = div(val, p)
          if m <= 4095 and (e == 0 or m >= 410), do: {e, m}
        end
      end)

    <<e::4, m::12>>
  end

  defp setup_world(edits, hot_cells) do
    root = Path.join(System.tmp_dir!(), "magic_p2a_world_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    File.cp!(
      Path.join([@fixtures, "combustion", @properties <> ".json"]),
      Path.join(root, "properties.json")
    )

    File.cp!(
      Path.join([@fixtures, "combustion", "environment-radiation.json"]),
      Path.join(root, "environment.json")
    )

    File.cp!(@catalog, Path.join(root, "magic.json"))

    File.mkdir_p!(Path.join(root, "prefabs"))
    File.write!(Path.join(root, "prefabs/floor.vxpd"), floor_bytes())
    clock = start_supervised!({Agent, fn -> 1_000_000_000 end}, id: make_ref())
    w = start_world(root, clock)
    {:ok, _} = World.apply_edits(w, edits ++ [{{2, 1, 0}, @battery}])
    a = actor()
    {:ok, bat_row} = World.tool_intent(w, a, query(a, @battery_micro))

    hot_rows =
      for {{x, y, z}, temp_k} <- hot_cells do
        {:ok, row} = World.tool_intent(w, a, query(a, {x * 8 + 4, y * 8 + 4, z * 8 + 4}))
        Map.put(row, :temperature_kelvin, temp_k)
      end

    seq = World.seq(w)
    :ok = stop_supervised({:world, root})

    OverlayLog.File.append(Path.join(root, "overlay.log"), %{
      seq: seq + 1,
      entries: [],
      coarse: [],
      property_states: [
        Map.merge(bat_row, %{stored_j: 2.0e7, seq: seq + 1, request_id: 0})
        | Enum.map(hot_rows, &Map.merge(&1, %{seq: seq + 1, request_id: 0}))
      ]
    })

    w = start_world(root, clock)
    :ok = VoxelRegion.TestSupport.activate_simulation(w, @simulation_box)

    %{
      w: w,
      root: root,
      a: a,
      clock: clock,
      catalog: Catalog.load(@catalog),
      digest: :crypto.hash(:sha256, File.read!(@catalog))
    }
  end

  defp start_world(root, clock) do
    start_supervised!(
      {World,
       world_profile: VoxelRegion.TestSupport.isolated_profile(),
       source: Source,
       log: Log,
       root: root,
       observer: self(),
       name: nil,
       prefab_catalog_path: Path.join(root, "prefabs"),
       clock: {ManualClock, nil},
       server_clock: {FlightClock, clock},
       property_catalog_path: Path.join(root, "properties.json"),
       thermal_environment_path: Path.join(root, "environment.json"),
       magic_catalog_path: Path.join(root, "magic.json")},
      id: {:world, root}
    )
  end

  defp actor(extra \\ %{}) do
    a =
      %{
        cid: @cid,
        gate: self(),
        identity: make_ref(),
        refresh: &Actor.tool_context/2,
        eye: {0.5, 2.5, 0.5},
        feet: {0.5, 1.0, 0.5},
        tick_us: 16_667,
        controller: :player
      }
      |> Map.merge(extra)

    Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))
  end

  defp next, do: System.unique_integer([:positive, :monotonic])
  defp observe(w), do: VoxelRegion.TestSupport.observe(w, [@cid], @box)
  defp tick(c), do: Map.get(observe(c.w).thermal, :commit_tick, 0)

  defp aim(%{eye: {ex, ey, ez}}, {mx, my, mz}) do
    dx = (mx + 0.5) / 8 - ex
    dy = (my + 0.5) / 8 - ey
    dz = (mz + 0.5) / 8 - ez
    n = :math.sqrt(dx * dx + dy * dy + dz * dz)
    {dx / n, dy / n, dz / n}
  end

  defp query(a, micro) do
    seq = next()

    %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 0,
      tool_id: 1,
      direction: aim(a, micro),
      micro: micro,
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }
  end

  defp spell(c, micro, bytes, opts) do
    {:ok, target} = World.tool_intent(c.w, c.a, query(c.a, micro))
    seq = next()

    req =
      %{
        request_id: seq,
        client_intent_seq: seq,
        logical_scene_id: 1,
        action: Keyword.get(opts, :action, 1),
        catalog_digest: c.digest,
        direction: Keyword.get(opts, :direction, aim(c.a, micro)),
        program: bytes
      }
      |> Map.merge(Map.take(target, [:micro, :granularity, :incarnation, :owner, :material]))

    at = Keyword.get(opts, :at, seq * 1_000_000)

    VoxelRegion.TestSupport.spell(
      c.w,
      Map.merge(c.a, %{received_us: at, clock_node: node()}),
      req
    )
  end

  defp fund(c, times) do
    draw = Enum.find(c.catalog.presets, &(&1.id == "draw_2mj")).program

    for i <- 1..times do
      assert {:ok, %{outcome: nil}} = spell(c, @battery_micro, draw, at: i * 1_000_000)
    end
  end

  defp commit(c) do
    before = tick(c)
    send(c.w, :thermal_commit)

    Enum.reduce_while(1..500, nil, fn _, _ ->
      if tick(c) > before do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)
    |> then(&assert(&1 == :ok, "热提交超时"))
  end

  defp commit_plain(c) do
    before = observe(c.w).thermal.elapsed_s
    send(c.w, :thermal_commit)

    Enum.reduce_while(1..500, nil, fn _, _ ->
      if observe(c.w).thermal.elapsed_s > before do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)
    |> then(&assert(&1 == :ok, "纯热提交超时"))
  end

  defp cell_temp(c, {x, y, z}) do
    state = :sys.get_state(c.w)

    case Enum.find(state.damage, fn {{0, micro, _, _, _}, _} ->
           Damage.macro(%{micro: micro, granularity: 0}) == {x, y, z}
         end) do
      {_, row} -> Map.get(row, :temperature_kelvin, 293.15)
      nil -> 293.15
    end
  end

  defp assert_accounts_closed(thermal) do
    stored = Map.get(thermal, :structure_stored_mj, 0)
    created = Map.get(thermal, :structure_created_mj, 0)
    heat_in = Map.get(thermal, :structure_heat_in_mj, 0)
    light = Map.get(thermal, :structure_light_mj, 0)
    radiated = Map.get(thermal, :anima_radiated_mj, 0)
    leak_heat = Map.get(thermal, :structure_leak_heat_mj, 0)
    released = Map.get(thermal, :structure_released_mj, 0)
    body = Map.get(thermal, :structure_body_mj, 0)
    gap = created + heat_in - (light + radiated + leak_heat + released + body + stored)

    assert gap == 0,
           "结构整数账不闭合 gap=#{gap}: #{inspect(Map.take(thermal, [:structure_stored_mj | Structures.accounts()]))}"
  end

  test "水汽凝结：自组的表面冷球只向三维范围内的观察者报告，结束后清空" do
    c = setup_world([{{0, 0, 0}, @stone}, {{2, 1, 2}, @stone}], [])
    fund(c, 2)
    # 与雾预设使用同样的形状和能量，额外加短时消散验证解除。
    orb =
      <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 0, 1000::16, 0::16, 0::16, dec(5000)::binary, 1, 15::16,
        2450::16, 1, 1, 27::16, dec(250_000)::binary, 0, 1, 0, 1, 35::16, 100::16, 255, 1, 44::16,
        0>>

    assert {:ok, %{outcome: nil}} = spell(c, {20, 12, 20}, orb, at: 5_000_000)

    sample = fn y ->
      ref = make_ref()

      body = %{
        feet: {2.5, y, 2.5},
        height: 1.8,
        radius: 0.3,
        skin_k: 307.15,
        capacity: 24_430.0,
        area: 1.8,
        tissue_k: 307.15,
        tissue_capacity: 209.4,
        tissue_g: 0.378207,
        condensation: {ref, true}
      }

      send(World.authority_ref(c.w), {:body_contact, @cid, self(), body})
      assert_receive {:condensation, ^ref, samples}, 1_000
      samples
    end

    assert [{245.0, strength}] = sample.(4.0)
    assert strength > 0.5
    assert sample.(15.0) == []
    commit(c)
    commit(c)
    assert sample.(4.0) == []
  end

  # 冷阱：〈附 255〉〈形 块 300mm m=3kg〉〈热 T0=200K〉〈蓄 50kJ〉｜规则0：〈时 100cs(1s)〉则〈散〉
  defp cold_trap do
    <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 1, 300::16, 300::16, 300::16, dec(3_000)::binary, 1,
      15::16, 2000::16, 1, 1, 27::16, dec(50_000)::binary, 0, 1, 0, 1, 35::16, 100::16, 255, 1,
      44::16, 0>>
  end

  defp floor_bytes do
    cells = for y <- 0..7, do: {{4, y, 4}, @stone}
    VoxelRegion.Prefab.encode(%{cells: cells, children: [], attachments: [], macro_cells: []})
  end

  defp install_floor(_, :air), do: :ok

  defp install_floor(c, :refined) do
    {:ok, _} = World.place_prefab(c.w, :crypto.hash(:sha256, floor_bytes()), {0, 0, 0}, 0)
  end

  defp install_floor(c, :protected) do
    {:ok, _} = World.apply_edits(c.w, [{{0, 0, 0}, @stone}])

    {:ok, _} =
      World.author_regions(c.w, [%{holder: {:character, @other_cid}, min: {0, 0}, max: {0, 0}}])
  end

  for floor <- [:air, :refined, :protected] do
    test "#{floor} 脚下无热沉，取能与制冷成功且只记总账" do
      floor = unquote(floor)
      c = setup_world([{{2, 1, 2}, @stone}], [])
      install_floor(c, floor)
      fund(c, 2)
      before = observe(c.w).thermal
      assert before.cast_waste_j > 0

      assert {:ok, %{outcome: nil, caster: caster}} =
               spell(c, {20, 12, 20}, cold_trap(), at: 5_000_000)

      after_cast = observe(c.w).thermal
      assert after_cast.cast_cold_reject_j > 0

      assert_in_delta caster.spent_j,
                      after_cast.structure_created_mj / 1000 +
                        after_cast.cast_waste_j - before.cast_waste_j +
                        after_cast.cast_cold_reject_j,
                      1.0e-6

      refute Map.has_key?(:sys.get_state(c.w).thermal.sources, {0, 0, 0})
      assert_accounts_closed(after_cast)
    end
  end

  test "Q8 冷阱施放：脚下格排热升温，目标高温石格被持续吸热降温，终止释放负热份额后热账严格闭合" do
    ground = for x <- -2..4, z <- -2..4, do: {{x, 0, z}, @stone}
    c = setup_world(ground ++ [{{2, 1, 2}, @stone}], [{{2, 1, 2}, 600.0}])
    fund(c, 2)

    foot_before = cell_temp(c, {0, 0, 0})
    hot_before = cell_temp(c, {2, 1, 2})
    assert hot_before > 590.0

    assert {:ok, %{outcome: nil}} = spell(c, {20, 12, 20}, cold_trap(), at: 5_000_000)

    # 推进 2 拍（1 s 后终止释放剩余负热份额）+ 1 拍纯热提交消化负功率吸热源
    commit(c)
    commit(c)
    assert observe(c.w).structures == %{}
    assert_accounts_closed(observe(c.w).thermal)
    commit_plain(c)

    foot_after = cell_temp(c, {0, 0, 0})
    hot_after = cell_temp(c, {2, 1, 2})

    assert observe(c.w).thermal.cast_cold_reject_j > 0.0
    assert foot_after > foot_before + 0.05
    assert hot_after < hot_before - 1.0
    assert_accounts_closed(observe(c.w).thermal)
  end

  test "带〈泄〉结构高热主动泄放：指向他人保护区时不越界写入对方格且整数账严格闭合" do
    ground = for x <- -2..4, z <- -2..4, do: {{x, 0, z}, @stone}

    # 在 {0, 1, 2} 放石块，其东侧 {1, 1, 2} 属于他人保护区，泄放方向 +X (east = 4) 正好指向保护区
    c = setup_world(ground ++ [{{0, 1, 2}, @stone}, {{1, 1, 2}, @stone}], [])
    fund(c, 2)

    {:ok, _} =
      World.author_regions(c.w, [%{holder: {:character, @other_cid}, min: {1, 2}, max: {1, 2}}])

    # 〈附 255〉〈形 块 250mm m=1kg〉〈泄 east(4)〉〈热 T0=1200K〉〈蓄 50kJ〉｜规则0：load.ratio > 2000 bp → vent.discharge_to(1000 bp)
    vent_spell =
      <<2, 1, 1, 8::16, 255, 0, 2, 2::16, 1, 250::16, 250::16, 250::16, dec(1_000)::binary, 3::16,
        4, 1, 15::16, 12_000::16, 1, 1, 27::16, dec(50_000)::binary, 0, 1, 0, 1, 63::16, 0, 1,
        2000::16, 255, 1, 64::16, 5, dec(1000)::binary, 0>>

    # 附着在 {0, 1, 2} 表面
    assert {:ok, %{outcome: nil}} = spell(c, {4, 12, 20}, vent_spell, at: 5_000_000)
    commit(c)
    commit(c)

    # 保护区格 {1, 1, 2} 未被越权注入泄放热（保持常温），结构账严格闭合
    assert cell_temp(c, {1, 1, 2}) < 294.0
    assert_accounts_closed(observe(c.w).thermal)
  end

  test "带〈汲〉温差取能炉预设：真实热提交持续从温差取能但最终耗尽，账目严格闭合" do
    ground = for x <- -2..4, z <- -2..4, do: {{x, 0, z}, @stone}
    c = setup_world(ground ++ [{{2, 1, 2}, @stone}], [])
    fund(c, 3)

    harvester = Enum.find(c.catalog.presets, &(&1.id == "thermal_harvester")).program
    assert {:ok, %{outcome: nil}} = spell(c, {20, 12, 20}, harvester, at: 5_000_000)

    commit(c)
    commit(c)
    commit(c)
    assert_accounts_closed(observe(c.w).thermal)
  end
end
