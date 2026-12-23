defmodule VoxelRegion.MagicInfoWaveWorldTest do
  @moduledoc "只测试：独立 World，玩家开户后以首面格施放，手动推进服务器时钟。"
  use ExUnit.Case, async: false
  alias VoxelRegion.{World, TestSupport}
  alias VoxelRegion.TestSupport.{Actor, Log, Source}
  alias VoxelRegion.Magic.Catalog
  @cid 1001
  @box {{-1, -1, -1}, {2, 1, 1}}
  @target {66, 2, 0}
  @catalog Catalog.published_path()
  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @fixtures Path.expand("fixtures", __DIR__)
  defmodule FlightClock do
    @moduledoc "只测试：由测试显式推进的服务器单调时钟（µs）。"
    def now(agent), do: Agent.get(agent, & &1)
  end

  defmodule ManualClock do
    @moduledoc "只测试：手动推进热提交与投射物拍。"
    @behaviour VoxelRegion.World.Clock
    @impl true
    def now(_), do: 0
    @impl true
    def schedule(_, _, _, _), do: make_ref()
    @impl true
    def cancel(_, _), do: false
  end

  defmodule City do
    @moduledoc "只测试：主权后端将落点所在宏格划入城区。"
    def structure_permitted?(_, {x, _}), do: x != 66
  end

  defmodule Wild do
    @moduledoc "只测试：全部为野外，飞地停火仍由 World 判定。"
    def structure_permitted?(_, _), do: true
  end

  setup context do
    root = Path.join(System.tmp_dir!(), "infowave_world_#{System.unique_integer([:positive])}")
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
    clock = start_supervised!({Agent, fn -> 1_000_000_000 end}, id: :infowave_clock)

    w = start_world(root, clock, context[:backend])
    a = make_actor()
    {:ok, _} = World.apply_edits(w, [{{43, 0, 0}, 11}, {@target, 11}])
    :ok = TestSupport.activate_simulation(w, {{40, 0, -1}, {70, 5, 2}})
    {:ok, _} = World.send_caster_state(w, @cid, 0, {self(), a.identity})
    %{w: w, a: a, root: root, clock: clock, catalog: Catalog.load(@catalog)}
  end

  defp start_world(root, clock, backend \\ nil) do
    start_supervised!(
      {World,
       [
         source: Source,
         projectile_backend: backend,
         world_profile: VoxelRegion.TestSupport.isolated_profile(),
         log: Log,
         root: root,
         observer: self(),
         name: nil,
         clock: {ManualClock, nil},
         server_clock: {FlightClock, clock},
         property_catalog_path: Path.join(root, "properties.json"),
         thermal_environment_path: Path.join(root, "environment.json"),
         magic_catalog_path: Path.join(root, "magic.json")
       ]},
      id: :world
    )
  end

  defp make_actor(cid \\ @cid, x \\ 43.5, scope \\ nil) do
    a =
      %{
        cid: cid,
        combat_scope: scope,
        gate: self(),
        identity: make_ref(),
        refresh: &Actor.tool_context/2,
        eye: {x, 2.5, 0.5},
        feet: {x, 1.0, 0.5},
        position: {x, 1.9, 0.5},
        life_generation: 1,
        tick_us: 16_667,
        controller: :player
      }

    Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))
  end

  defp next, do: System.unique_integer([:positive, :monotonic])
  defp observe(w), do: VoxelRegion.TestSupport.observe(w, [@cid], @box)

  defp fly(c, seconds) do
    Agent.update(c.clock, &(&1 + round(seconds * 1_000_000)))
    send(c.w, :projectile_tick)
    await(fn -> VoxelRegion.TestSupport.projectiles_settled?(c.w) end)
  end

  defp commit(c) do
    before = Map.get(VoxelRegion.TestSupport.observe(c.w, [], @box).thermal, :commit_tick, 0)
    send(c.w, :thermal_commit)

    await(fn ->
      Map.get(VoxelRegion.TestSupport.observe(c.w, [], @box).thermal, :commit_tick, 0) > before
    end)
  end

  defp await(fun) do
    Enum.reduce_while(1..500, nil, fn _, _ ->
      if fun.(),
        do: {:halt, :ok},
        else:
          (
            Process.sleep(10)
            {:cont, nil}
          )
    end)
    |> then(&assert(&1 == :ok, "5 s 内未达成等待条件"))
  end

  defp launch(c, load \\ nil, preset \\ "remote_lamp") do
    bytes = Enum.find(c.catalog.presets, &(&1.id == preset)).program

    program =
      if load,
        do: :binary.replace(bytes, <<27::16, 0x23E8::16>>, <<27::16, load::16>>),
        else: bytes

    transmit(c, program)
  end

  defp transmit(c, program) do
    seq = next()

    req = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 1,
      catalog_digest: c.catalog.digest,
      direction: {1.0, 0.0, 0.0},
      program: program,
      micro: {528, 16, 0},
      granularity: 0,
      incarnation: 1,
      owner: {0, 0},
      material: 11
    }

    assert {:ok, %{seq: born, outcome: nil}} =
             TestSupport.spell(
               c.w,
               Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()}),
               req
             )

    {born, 0}
  end

  defp closed(w) do
    t = observe(w).thermal

    assert t.structure_created_mj + Map.get(t, :structure_heat_in_mj, 0) ==
             t.structure_stored_mj +
               Enum.sum(
                 for k <-
                       ~w(anima_radiated_mj structure_light_mj structure_released_mj structure_leak_heat_mj)a,
                     do: Map.get(t, k, 0)
               )

    t
  end

  test "跨页手边出生、前兆与点亮继承同一结构，热拍不重复扣费", c do
    id = launch(c)
    assert :transmitting in observe(c.w).structures[id].status
    assert World.stats(c.w).magic_admission.flights == 1
    fly(c, 0.1)
    t = closed(c.w)
    assert t.infowave_prop_radiation_j > 0
    commit(c)
    assert closed(c.w).structure_stored_mj == t.structure_stored_mj
    box = {{1, 0, 0}, {2, 1, 1}}
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, box, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5_000
    fly(c, 0.5)
    flash = TestSupport.observe(c.w, [], box).structures[id]
    assert_receive {:canonical_delta, %{transaction: %{structures: %{^id => ^flash}}}}, 5_000
    assert World.stats(c.w).magic_admission.flights == 0
    assert :decoding in flash.status and flash.glow_w > 100
    refute :flying in flash.status
    commit(c)
    fly(c, 0.25)
    lamp = TestSupport.observe(c.w, [], box).structures[id]
    assert_receive {:canonical_delta, %{transaction: %{structures: %{^id => ^lamp}}}}, 5_000
    refute :decoding in lamp.status
    assert lamp.glow_w == 100
    assert lamp.rest == flash.rest
    t = closed(c.w)
    assert t.infowave_decode_heat_j > 0 and t.infowave_decode_radiation_j > 0
    commit(c)
    assert closed(c.w).structure_light_mj == 50_000
  end

  test "传输中增厚实心墙，穿入后持续损耗直至耗尽", c do
    id = launch(c)
    {:ok, _} = World.apply_edits(c.w, for(x <- 48..52, do: {{x, 2, 0}, 11}))
    fly(c, 0.15)
    assert :transmitting in observe(c.w).structures[id].status
    assert closed(c.w).infowave_prop_radiation_j > 90_000
    fly(c, 0.1)
    assert observe(c.w).structures == %{}
    assert closed(c.w).structure_stored_mj == 0
  end

  test "失锚跨过原落点继续衰减", c do
    id = launch(c)
    {:ok, _} = World.apply_edits(c.w, [{@target, 0}])
    fly(c, 0.6)
    assert :transmitting in observe(c.w).structures[id].status
    assert elem(observe(c.w).structures[id].rest, 0) > 66
    before = closed(c.w)
    fly(c, 0.1)
    assert closed(c.w).structure_stored_mj < before.structure_stored_mj
  end

  test "受保护的目标允许手边成形，抵达全额辐射", c do
    {:ok, _} =
      World.author_regions(c.w, [%{holder: {:character, 2002}, min: {66, 0}, max: {66, 0}}])

    launch(c)
    fly(c, 0.6)
    assert observe(c.w).structures == %{}
    t = closed(c.w)
    assert t.anima_radiated_mj == t.structure_created_mj
  end

  test "显式低装载在空气中途中耗尽", c do
    launch(c, 1360)
    fly(c, 0.55)
    assert observe(c.w).structures == %{}
    assert closed(c.w).structure_stored_mj == 0
  end

  test "到达后解码余量不足，释放且不点亮", c do
    id = launch(c, 2500)
    fly(c, 0.6)
    assert :decoding in observe(c.w).structures[id].status
    fly(c, 0.3)
    assert observe(c.w).structures == %{}
    t = closed(c.w)
    assert t.structure_stored_mj == 0 and t.infowave_decode_heat_j > 0
  end

  for {phase, time} <- [transmitting: 0.1, decoding: 0.6] do
    test "冷启散解 #{phase}，只释放一次", c do
      id = launch(c)
      fly(c, unquote(time))
      assert unquote(phase) in observe(c.w).structures[id].status
      st = :sys.get_state(c.w)
      {_, tx} = World.Structures.advance_infowave(st, World.Structures.all(st)[id], :restored)
      assert Map.get(tx, :bursts, %{}) == %{}
      :ok = stop_supervised(:world)
      w = start_world(c.root, c.clock)
      assert observe(w).structures == %{}
      assert closed(w).structure_stored_mj == 0
    end
  end

  defp subscribe(w, box) do
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(w, box, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5000
  end

  for cause <- [:lost, :ownership, :offset, :city] do
    @tag backend: City
    test "禁止非法显现 #{cause}", c do
      c = if unquote(cause) == :city, do: %{c | a: make_actor(@cid, 43.5, :sovereignty)}, else: c
      subscribe(c.w, @box)
      id = launch(c)
      if unquote(cause) == :offset, do: protect(c.w, 65)
      fly(c, 0.6)

      if unquote(cause) in [:lost, :ownership] do
        assert :decoding in observe(c.w).structures[id].status

        if unquote(cause) == :lost,
          do: World.apply_edits(c.w, [{@target, 0}]),
          else: protect(c.w, 66)

        fly(c, 0.3)
      end

      assert_receive {:canonical_delta,
                      %{transaction: %{structures: %{^id => %{live: live, status: flags}}} = tx}}
                     when live > 1

      phase = if unquote(cause) in [:lost, :ownership], do: :decoding, else: :transmitting
      assert phase in flags
      assert Map.get(tx, :bursts, %{}) == %{}
      assert observe(c.w).structures == %{}
      assert closed(c.w).structure_stored_mj == 0
    end
  end

  defp protect(w, x),
    do:
      assert(
        {:ok, _} =
          World.author_regions(w, [%{holder: {:character, 2002}, min: {x, 0}, max: {x, 0}}])
      )

  for cause <- [:wall, :drift] do
    test "固定目标窗收到移除 #{cause}", c do
      subscribe(c.w, {{1, 0, 0}, {2, 1, 1}})
      id = launch(c)
      assert_receive {:canonical_delta, %{transaction: %{structures: %{^id => %{live: 1}}}}}

      if unquote(cause) == :wall do
        World.apply_edits(c.w, for(x <- 48..52, do: {{x, 2, 0}, 11}))
        fly(c, 0.25)
      else
        World.apply_edits(c.w, [{@target, 0}])
        fly(c, 0.6)
        fly(c, 1.53)
        assert elem(observe(c.w).structures[id].rest, 0) >= 129
      end

      assert_receive {:canonical_delta, %{transaction: %{structures: %{^id => nil} = records}}},
                     500

      assert byte_size(MmoContracts.Voxel.Codec.encode_structures(records)) == 163
    end
  end

  test "30 m 远距爆裂显现后第二热拍触发", c do
    :ok = GenServer.call(c.a.player, {:pose, {36.0, 2.5, 0.5}, {36.0, 1.0, 0.5}})
    subscribe(c.w, @box)
    id = launch(c, nil, "remote_explosion")
    fly(c, 0.75)
    assert :decoding in observe(c.w).structures[id].status
    fly(c, 0.25)
    commit(c)
    assert observe(c.w).structures[id]
    commit(c)

    assert_receive {:canonical_delta,
                    %{transaction: %{structures: %{^id => %{live: 6}}, bursts: bursts}}},
                   1000

    assert map_size(bursts) == 1
    assert closed(c.w).structure_stored_mj == 0
  end

  test "墙内热爆发保留传输位与端口温度", c do
    subscribe(c.w, @box)
    id = launch(c, nil, "remote_explosion")
    World.apply_edits(c.w, for(x <- 48..52, do: {{x, 2, 0}, 11}))
    fly(c, 0.25)

    assert_receive {:canonical_delta,
                    %{
                      transaction: %{
                        structures: %{^id => %{live: live, status: flags}} = records,
                        bursts: bursts
                      }
                    }}
                   when live > 1,
                   1000

    assert :transmitting in flags
    assert byte_size(MmoContracts.Voxel.Codec.encode_structures(records)) == 163
    assert hd(Map.values(bursts)).temperature_k > 300
  end

  test "飞过敌方吸收盾转账并闭账", c do
    b = make_actor(2002, 50.5, {{0, 0, -5}, {80, 10, 5}})
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    sid = TestSupport.MagicWorld.build(c, b, "anima_absorb_shield", {-1.0, 0.0, 0.0})
    id = launch(c)
    before = energy(c.w)
    fly(c, 0.2)
    t = closed(c.w)
    assert t.projectile_absorbed_mj > 0
    after_step = energy(c.w)
    assert after_step[sid] == before[sid] + t.projectile_absorbed_mj
    assert after_step[id] < before[id] - t.projectile_absorbed_mj
  end

  defp energy(w),
    do:
      Map.new(World.Structures.all(:sys.get_state(w)), fn {id, e} -> {id, e.structure.e_op_mj} end)

  defmodule Missing do
    @moduledoc "只测试：离线回调副本上模拟基底读取失败。"
    def read(_, _, _), do: {:error, :missing}
  end

  test "解码外侧采样缺页明确散解，不写回运行中的 World", c do
    id = launch(c)
    fly(c, 0.6)
    state = :sys.get_state(c.w)

    state = %{
      state
      | source: Missing,
        decoded: %{},
        decoded_lru: World.DecodedCache.new(),
        region_bases: %{}
    }

    assert ExUnit.CaptureLog.capture_log(fn ->
             next =
               World.Projectiles.accept(state, [
                 {id, :decoding, {:decode, state.thermal.structures[id].body.t0_us + 900_000}}
               ])

             assert World.Structures.all(next) == %{}
           end) =~ "read_error=:missing"
  end

  test "同批同位波包共享步进前邻域", c do
    id = launch(c)
    b = make_actor(2002)
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    other = launch(%{c | a: b})
    fly(c, 0.1)
    values = energy(c.w)
    assert values[id] == values[other]
  end

  @tag backend: Wild
  test "主权野外抵达后出发地变为飞地，停火阻止显现", c do
    id = launch(%{c | a: make_actor(@cid, 43.5, :sovereignty)})
    fly(c, 0.6)
    assert :decoding in observe(c.w).structures[id].status

    assert {:ok, _} =
             World.author_regions(c.w, [%{holder: {:order, 8}, min: {44, 0}, max: {44, 0}}])

    fly(c, 0.25)
    assert observe(c.w).structures == %{}
    assert closed(c.w).structure_stored_mj == 0
  end

  test "解码中途新生的干预场仅计出生后的 50 ms", c do
    alias VoxelRegion.Magic.Structure
    id = launch(c)
    fly(c, 0.6)
    sid = disrupt(c, 65.35)
    all = World.Structures.all(:sys.get_state(c.w))
    s = all[id].structure
    e = all[sid].structure
    assert all[sid].body.rest == all[id].body.rest
    field = Structure.disruption_field(e, 0, 1, c.catalog)

    inputs = %{
      medium: :air,
      temperature_k: 293.15,
      fields: [%{env: field.env, seconds: 0.05, start_s: 0.05375, end_s: 0.10375}],
      neighbors: [%{distance_m: 0.0, leak_w: Structure.running_loss_w(e, e.e_op_mj, c.catalog)}]
    }

    {expected, _} = Structure.step_decode_interval(s, inputs, 0.10375, c.catalog)
    fly(c, 0.05)
    entry = World.Structures.all(:sys.get_state(c.w))[id]
    assert expected.debt_int_micro > 0
    assert entry.structure.debt_int_micro == expected.debt_int_micro
    fly(c, 0.15)
    closed(c.w)
  end

  test "先在墙中耗尽时，墙后吸收盾不收款", c do
    b = make_actor(2002, 60.5, {{0, 0, -5}, {80, 10, 5}})
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    sid = TestSupport.MagicWorld.build(c, b, "anima_absorb_shield", {-1.0, 0.0, 0.0})
    id = launch(c)
    before = energy(c.w)
    World.apply_edits(c.w, for(x <- 48..52, do: {{x, 2, 0}, 11}))
    fly(c, 0.5)
    assert energy(c.w)[sid] == before[sid]
    refute energy(c.w)[id]
    closed(c.w)
  end

  defp disrupt(c, x, load \\ 0x24B0) do
    b = make_actor(2002, x, {{0, 0, -5}, {80, 10, 5}})
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    bytes = Enum.find(c.catalog.presets, &(&1.id == "remote_dispel")).program

    local =
      bytes
      |> :binary.replace(<<27::16, 0x24B0::16>>, <<27::16, load::16>>)
      |> :binary.replace(<<1, 11::16>>, <<0>>)
      |> :binary.replace(<<1, 31::16, 40000::16, 1>>, <<0>>)

    TestSupport.MagicWorld.build(c, b, local, {1.0, 0.0, 0.0})
  end

  test "32 个微格穿过 10 ms 短场，累计干预不超过场心全程剂量", c do
    alias VoxelRegion.Magic.Structure
    sid = disrupt(c, 43.7)
    # 拍首支付 0.5 s，波包出发时剩下 10 ms。
    Agent.update(c.clock, &(&1 + 490_000))
    id = launch(c)
    all = World.Structures.all(:sys.get_state(c.w))
    s = all[id].structure

    assert %{seconds: 0.5, env: 100.0} =
             Structure.disruption_field(all[sid].structure, 0, 1, c.catalog)

    max_dose = Structure.disruption_rate(s, Structure.load_ratio(s), 100, c.catalog) * 0.01
    fly(c, 0.1)
    debt = World.Structures.all(:sys.get_state(c.w))[id].structure.debt_int_micro
    assert debt > 0 and debt <= round(max_dose * 1.0e6) + 4
    closed(c.w)
  end

  test "吸收后低于最低储能立即散解", c do
    b = make_actor(2002, 46.5, {{0, 0, -5}, {80, 10, 5}})
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    sid = TestSupport.MagicWorld.build(c, b, "anima_absorb_shield", {-1.0, 0.0, 0.0})
    id = launch(c, 1360)
    before = energy(c.w)
    fly(c, 0.1)
    t = closed(c.w)
    refute energy(c.w)[id]
    assert energy(c.w)[sid] == before[sid] + t.projectile_absorbed_mj
  end

  for cause <- [:anchor, :protected, :truce] do
    @tag backend: Wild
    test "解码中途失权先于三重干预散解 #{cause}", c do
      c = %{c | a: make_actor(@cid, 43.5, :sovereignty)}
      subscribe(c.w, @box)
      id = launch(c, nil, "remote_explosion")
      fly(c, 0.55)
      assert :decoding in observe(c.w).structures[id].status

      case unquote(cause) do
        :anchor ->
          assert {:ok, _} = World.apply_edits(c.w, [{@target, 0}])

        :protected ->
          protect(c.w, 65)

        :truce ->
          assert {:ok, _} =
                   World.author_regions(c.w, [%{holder: {:order, 8}, min: {44, 0}, max: {44, 0}}])
      end

      Agent.update(c.clock, &(&1 + 1000))
      for _ <- 1..3, do: disrupt(c, 64.8)
      fly(c, 0.099)

      assert_receive {:canonical_delta,
                      %{transaction: %{structures: %{^id => %{live: live}}} = tx}}
                     when live > 1

      assert Map.get(tx, :bursts, %{}) == %{}
      assert Map.get(:sys.get_state(c.w).thermal, :structure_releases, []) == []
      refute observe(c.w).structures[id]
      closed(c.w)
    end
  end

  test "拍末前 10 ms 出生的场在无波时保留已付场尾，下一拍无缝续接", c do
    Agent.update(c.clock, &(&1 + 490_000))
    sid = disrupt(c, 43.7, 0x2BB8)
    t = World.Structures.all(:sys.get_state(c.w))[sid].body.t0_us
    Agent.update(c.clock, &(&1 + 10_000))
    commit(c)

    windows = fn ->
      st = :sys.get_state(c.w)

      for e <-
            World.Structures.wave_context(st, MmoContracts.ServerTime.server_us(st.server_clock)).emitters,
          e.id == sid,
          do: {e.start_us - t, e.end_us - t}
    end

    assert windows.() == [{0, 500_000}, {500_000, 1_000_000}]
    Agent.update(c.clock, &(&1 + 10_000))
    id = launch(c)
    fly(c, 0.01)
    assert World.Structures.all(:sys.get_state(c.w))[id].structure.debt_int_micro > 0
    Agent.update(c.clock, &(&1 + 480_000))
    commit(c)
    assert Enum.take(windows.(), 2) == [{0, 500_000}, {500_000, 1_000_000}]
    closed(c.w)
  end

  test "同批火球撞墙删除后，波包经过原吸收区仍能推进", c do
    b = make_actor(2002, 50.0, {{0, 0, -5}, {80, 10, 5}})
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    bytes = Enum.find(c.catalog.presets, &(&1.id == "fireball")).program
    # 增加 200 kW、半径 1 m 的吸收端口，装能 100 kJ。
    ball =
      :binary.replace(
        bytes,
        <<1, 15::16, 20000::16, 1, 1, 27::16, 0x17D0::16>>,
        <<2, 15::16, 20000::16, 1, 20::16, 0, 0x27D0::16, 1000::16, 1, 27::16, 0x23E8::16>>
      )

    sid = TestSupport.MagicWorld.build(c, b, ball, {1.0, 0.0, 0.0})
    id = launch(%{c | a: make_actor(@cid, 48.5)})
    {:ok, _} = World.apply_edits(c.w, [{{51, 2, 0}, 11}])
    st = :sys.get_state(c.w)
    now = st.thermal.structures[id].body.t0_us + 50_000
    batch = for key <- [sid, id], do: {key, 0.0, {:sample, 0.05, nil, nil, now}}
    next = World.Projectiles.accept(st, batch)
    refute next.thermal.structures[sid]
    assert next.thermal.structures[id].body.flight.age_s == 0.05
    assert Map.get(next.thermal, :projectile_absorbed_mj, 0) == 0
  end

  defp decoding_shield(c) do
    b = make_actor(2002, 43.5, {{0, 0, -5}, {80, 10, 5}})
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    bytes = Enum.find(c.catalog.presets, &(&1.id == "anima_absorb_shield")).program

    shield =
      bytes
      |> :binary.replace(<<7::16, 0>>, <<7::16, 1, 11::16>>)
      |> :binary.replace(
        <<27::16, 0x21F4::16, 0>>,
        <<27::16, 0x23E8::16, 1, 31::16, 40000::16, 1>>
      )

    sid = transmit(%{c | a: b}, shield)
    fly(c, 0.6)
    assert :decoding in observe(c.w).structures[sid].status
    sid
  end

  test "同批解码盾与炽热投掷互换顺序均不截流", c do
    sid = decoding_shield(c)
    Agent.update(c.clock, &(&1 + 150_000))
    :ok = GenServer.call(c.a.player, {:pose, {63.5, 2.5, 0.5}, {63.5, 1.0, 0.5}})
    id = TestSupport.MagicWorld.build(c, c.a, "hot_throw", {1.0, 0.0, 0.0})
    Agent.update(c.clock, &(&1 + 100_000))
    st = :sys.get_state(c.w)
    now = st.thermal.structures[id].body.t0_us + 100_000
    batch = [{sid, :decoding, {:decode, now}}, {id, 0.0, {:sample, 0.1, nil, nil, now}}]

    transfers =
      for order <- [batch, Enum.reverse(batch)] do
        next = World.Projectiles.accept(st, order)
        refute Map.has_key?(next.thermal.structures[sid].body, :infowave)
        assert next.thermal.structures[id].body.flight.age_s == 0.1
        Map.get(next.thermal, :projectile_absorbed_mj, 0)
      end

    assert transfers == [0, 0]
  end

  for order <- [:shield_first, :wave_first] do
    test "同批解码盾不截流 #{order}", c do
      sid = decoding_shield(c)
      :ok = GenServer.call(c.a.player, {:pose, {59.5, 2.5, 0.5}, {59.5, 1.0, 0.5}})
      id = launch(c)
      Agent.update(c.clock, &(&1 + 250_000))
      now = World.Structures.all(:sys.get_state(c.w))[id].body.t0_us + 250_000
      batch = [{sid, :decoding, {:decode, now}}, {id, 0.0, {:sample, 0.25, nil, nil, now}}]
      batch = if unquote(order) == :wave_first, do: Enum.reverse(batch), else: batch
      st = World.Projectiles.accept(:sys.get_state(c.w), batch)
      refute Map.has_key?(st.thermal.structures[sid].body, :infowave)
      assert st.thermal.structures[id].body.flight == nil
      assert Map.get(st.thermal, :projectile_absorbed_mj, 0) == 0
    end
  end

  for {x, low, delay} <- [{50.1, 0, 40_000}, {52.5, 51.5, 0}] do
    test "仅在球内且盾已出生并有权时截流 x=#{x}", c do
      id = launch(c)
      fly(c, 0.15)

      wave = World.Structures.all(:sys.get_state(c.w))[id]
      assert_in_delta elem(World.Structures.position(wave), 0), 50, 0.001

      Agent.update(c.clock, &(&1 + unquote(delay)))
      b = make_actor(2002, unquote(x) + 0.5, {{unquote(low), 0, -5}, {80, 10, 5}})
      :ok = GenServer.call(b.player, {:eye, put_elem(b.eye, 1, 2.25)})
      {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
      sid = TestSupport.MagicWorld.build(c, b, "anima_absorb_shield", {-1.0, 0.0, 0.0})
      assert observe(c.w).structures[sid].rest == {unquote(x), 2.25, 0.5}
      fly(c, 0.05 - unquote(delay) / 1.0e6)
      absorbed = Map.get(closed(c.w), :projectile_absorbed_mj, 0)
      if unquote(delay) == 0, do: assert(absorbed > 0), else: assert(absorbed == 0)
    end
  end

  test "反向进入半开战斗盒，截流点须已在许可一侧", c do
    scope = {{0, 0, -5}, {50.5, 10, 5}}
    b = make_actor(2002, 50.5, scope)
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    sid = TestSupport.MagicWorld.build(c, b, "anima_absorb_shield", {-1.0, 0.0, 0.0})
    id = launch(c)
    st = :sys.get_state(c.w)
    wave = World.Structures.all(st)[id]
    ctx = World.Structures.wave_context(st, wave.body.t0_us)
    path = [{0.0, 0.05, {51.0, 2.5, 0.5}, {49.0, 2.5, 0.5}}]
    assert [{{_, t}, ^sid}] = World.Supply.projectile_receivers(st, wave, path, ctx.absorbers)
    assert 51.0 - 2 * t < 50.5
    assert_in_delta t, 0.25, 1.0e-12
  end
end
