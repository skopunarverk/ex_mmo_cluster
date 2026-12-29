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

  defmodule E3ProbeBackend do
    @moduledoc "只测试：记录每次 E3 冲击波候选请求的调用，核对未落账前绝不派发、提交成功后恰好派发一次。"

    @doc "登记本例独占的文件日志与观察进程，表随测试进程退出而释放。"
    def watch(world) do
      {Log, path} = :sys.get_state(world).log
      :ets.new(__MODULE__, [:named_table])
      :ets.insert(__MODULE__, {:probe, self(), path})
    end

    @doc "在候选调用处记录已落账的结构终止事务，返回空候选。"
    def burst_candidates(:static) do
      [{:probe, pid, path}] = :ets.lookup(__MODULE__, :probe)

      # 在候选调用处取证，不能等 World 回应后才检查落账。
      committed =
        for %{seq: seq, thermal: %{structures_delta: delta, structure_mech_work_mj: work}} <-
              Log.replay(path),
            work > 0,
            {id, nil} <- delta,
            do: {id, seq}

      send(pid, {:e3_candidates_called, committed})
      []
    end
  end

  defmodule RejectLog do
    @moduledoc "只测试：拒绝追加日志，模拟 World 提交失败。"
    def append(_handle, _record), do: {:error, :injected_io_error}
    def append(_handle, _record, _op), do: {:error, :injected_io_error}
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

    catalog = Path.join(root, "magic.json")

    if context[:low_capacity] do
      data = Jason.decode!(File.read!(@catalog))
      File.write!(catalog, Jason.encode!(put_in(data, ["caster", "capacity_j"], 50_000)))
    else
      File.cp!(@catalog, catalog)
    end

    clock = start_supervised!({Agent, fn -> 1_000_000_000 end}, id: :infowave_clock)

    w =
      start_world(
        root,
        clock,
        context[:backend],
        context[:bounds],
        context[:world_profile],
        context[:liquid_bounds]
      )

    a = make_actor(@cid, Map.get(context, :x, 43.5))

    {:ok, _} =
      World.apply_edits(
        w,
        [{{43, 0, 0}, 11}, {@target, 11}] ++ Map.get(context, :extra_cells, [])
      )

    :ok = TestSupport.activate_simulation(w, {{40, 0, -1}, {70, 5, 2}})
    {:ok, _} = World.send_caster_state(w, @cid, 0, {self(), a.identity})
    %{w: w, a: a, root: root, clock: clock, catalog: Catalog.load(catalog)}
  end

  defp start_world(
         root,
         clock,
         backend \\ nil,
         bounds \\ nil,
         profile \\ nil,
         liquid_bounds \\ nil,
         read_gate \\ nil
       ) do
    start_supervised!(
      {World,
       [
         source: Source,
         read_gate: read_gate,
         shard_bounds: bounds,
         liquid_bounds: liquid_bounds,
         projectile_backend: backend,
         world_profile: profile || VoxelRegion.TestSupport.isolated_profile(),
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

  defp make_actor(cid, x \\ 43.5, scope \\ nil) do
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

  defp transmit(c, program, x \\ 66) do
    seq = next()

    req = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 1,
      catalog_digest: c.catalog.digest,
      direction: {1.0, 0.0, 0.0},
      program: program,
      micro: {8 * x, 16, 0},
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
                       ~w(anima_radiated_mj structure_light_mj structure_released_mj structure_leak_heat_mj structure_mech_work_mj)a,
                     do: Map.get(t, k, 0)
               )

    t
  end

  defp aimed(c, id, direction, hit) do
    program = Enum.find(c.catalog.presets, &(&1.id == id)).program
    seq = next()
    {dx, dy, dz} = direction
    {x, y, z} = hit.micro
    {birth, occ} = hit.owner

    bytes =
      <<0x82, seq::64, seq::32, 1::64, 1, c.catalog.digest::binary, dx::float-64, dy::float-64,
        dz::float-64, x::signed-64, y::signed-64, z::signed-64, hit.incarnation::64, birth::64,
        occ::32, hit.material::16, hit.granularity, byte_size(program)::16, program::binary>>

    {:ok, {:voxel_spell_intent, req}} = MmoContracts.Voxel.Codec.decode(bytes)
    req
  end

  @tag x: 100.0,
       extra_cells: [{{100, 0, 0}, 11}, {{180, 0, 0}, 11}, {{260, 0, 0}, 11}, {{400, 2, 0}, 11}]
  test "冷页首面直连 0x82，300 米手边快传并慢展开，查询限频独立于施放", c do
    :ok = World.compact(c.w)
    stop_supervised!(:world)
    c = %{c | w: start_world(c.root, c.clock)}
    {:ok, _} = World.send_caster_state(c.w, @cid, 0, {self(), c.a.identity})
    q = %{purpose: 1, direction: {1.0, 0.0, 0.0}}
    state = :sys.get_state(c.w)
    assert {[], keys, []} = World.Closure.needs(state, {:remote_surface_query, c.a, q})
    assert keys == for(x <- 1..9, do: {0, {x, 0, 0}})
    for x <- [2, 4, 6], do: refute(World.Pages.resident?(state, {0, {x, 0, 0}}))

    assert {:error, :unsupported_purpose} =
             World.remote_surface_query(c.w, c.a, %{q | purpose: 2})

    assert {:ok, hit} = World.remote_surface_query(c.w, c.a, q)

    assert %{
             micro: {3200, 16, 0},
             granularity: 0,
             material: 11,
             owner: {0, 0},
             incarnation: 1,
             hit_point: {400.0, 2.5, 0.5},
             hit_normal: {-1.0, +0.0, +0.0},
             distance_m: 300.0
           } = hit

    assert hit.world_seq == state.seq

    for _ <- 2..c.catalog.quotas.quotes_per_caster_per_s,
        do: assert({:ok, ^hit} = World.remote_surface_query(c.w, c.a, q))

    assert {:error, :rate_limited} = World.remote_surface_query(c.w, c.a, q)
    assert :sys.get_state(c.w).spell_sessions == state.spell_sessions
    actor = Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()})

    for {id, i} <- Enum.with_index(["scorch", "draw_1mj"]) do
      req = aimed(c, id, q.direction, hit)
      assert {[], near, []} = World.Closure.needs(state, {:spell_intent, c.a, req})
      refute {0, {6, 0, 0}} in near

      assert {:error, :no_target} =
               TestSupport.spell(c.w, %{actor | received_us: i * 1_000_000}, req)
    end

    req = aimed(c, "remote_lamp", q.direction, hit)
    assert {[], far, []} = World.Closure.needs(state, {:spell_intent, c.a, req})
    assert {0, {6, 0, 0}} in far

    assert {[], stale, []} =
             World.Closure.needs(state, {:spell_intent, c.a, %{req | catalog_digest: <<0::256>>}})

    refute {0, {6, 0, 0}} in stale
    assert {:ok, %{seq: born, outcome: nil}} = TestSupport.spell(c.w, actor, req)
    id = {born, 0}
    body = World.Structures.all(:sys.get_state(c.w))[id].body
    assert_in_delta body.flight_s, 0.5, 0.002
    for _ <- 1..10, do: fly(c, 0.05)
    wave = World.Structures.all(:sys.get_state(c.w))[id].body.infowave
    assert wave.speed == 600
    duration = wave.decode_end_us - wave.decode_start_us
    assert_in_delta duration, 718_000, 10_000
    remaining = wave.decode_end_us - body.t0_us - 500_001
    for _ <- 1..div(remaining, 50_000), do: fly(c, 0.05)
    fly(c, rem(remaining, 50_000) / 1.0e6)
    assert :decoding in TestSupport.observe(c.w, [], {{6, 0, 0}, {7, 1, 1}}).structures[id].status
    fly(c, 0.000001)
    lamp = World.Structures.all(:sys.get_state(c.w))[id].structure
    assert lamp.status == :running
    assert TestSupport.observe(c.w, [], {{6, 0, 0}, {7, 1, 1}}).structures[id].glow_w == 100
    closed(c.w)
    assert lamp.e_op_mj > 25_000_000
  end

  @tag x: 100.0, extra_cells: [{{480, 2, 0}, 11}]
  test "380 m 远距天火柱与远距炎阳新星在冷页直连 0x82 后完整快传、慢展开、显现与闭账", c do
    :ok = World.compact(c.w)
    stop_supervised!(:world)
    c = %{c | w: start_world(c.root, c.clock)}
    {:ok, _} = World.send_caster_state(c.w, @cid, 0, {self(), c.a.identity})
    q = %{purpose: 1, direction: {1.0, 0.0, 0.0}}
    assert {:ok, %{distance_m: 380.0} = hit} = World.remote_surface_query(c.w, c.a, q)
    actor = Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()})

    # 1) 远距天火柱：600 m/s 飞行 ~0.63 s，标准展开 ~0.95 s，显现后以 180 kW 亮柱稳定运行
    {:ok, %{seq: born_p, outcome: nil}} =
      TestSupport.spell(c.w, actor, aimed(c, "remote_sky_pillar", q.direction, hit))

    id_p = {born_p, 0}
    for _ <- 1..14, do: fly(c, 0.05)

    assert :decoding in TestSupport.observe(c.w, [], {{7, 0, 0}, {8, 1, 1}}).structures[id_p].status

    for _ <- 1..24, do: fly(c, 0.05)
    pillar = World.Structures.all(:sys.get_state(c.w))[id_p].structure
    assert pillar.status == :running
    assert pillar.glow_w == 180_000
    assert pillar.e_op_mj > 400_000_000
    closed(c.w)

    # 2) 远距炎阳新星：待天火柱自然燃尽或移至无干扰独立点后施放，经 compact 慢展开显现并在计时触发时爆发
    # （两座 5 MJ 战略结构同点叠加会触发真实邻域互扰；这里先验证独立无干扰目标下的完整 380 m 爆发链）
    {:ok, _} = World.apply_edits(c.w, [{{480, 2, 20}, 11}])
    b = make_actor(2002, 100.0)
    :ok = GenServer.call(b.player, {:pose, {100.0, 2.5, 20.5}, {100.0, 1.0, 20.5}})
    b = %{b | eye: {100.0, 2.5, 20.5}, feet: {100.0, 1.0, 20.5}, position: {100.0, 1.9, 20.5}}
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    assert {:ok, %{distance_m: 380.0} = hit_n} = World.remote_surface_query(c.w, b, q)
    subscribe(c.w, {{7, 0, 0}, {8, 1, 1}})

    {:ok, %{seq: born_n, outcome: nil}} =
      TestSupport.spell(
        c.w,
        Map.merge(b, %{received_us: 10_000_000, clock_node: node()}),
        aimed(c, "remote_nova", q.direction, hit_n)
      )

    id_n = {born_n, 0}
    for _ <- 1..14, do: fly(c, 0.05)
    wave_n = World.Structures.all(:sys.get_state(c.w))[id_n].body.infowave
    assert wave_n.decode_end_us - wave_n.decode_start_us > 1_800_000
    for _ <- 1..50, do: fly(c, 0.05)
    nova = World.Structures.all(:sys.get_state(c.w))[id_n].structure
    assert nova.status == :running and nova.e_th_mj > 400_000_000 and nova.e_op_mj > 400_000_000
    commit(c)
    commit(c)

    assert_receive {:canonical_delta,
                    %{transaction: %{structures: %{^id_n => %{live: 6}}, bursts: bursts}}},
                   1000

    assert map_size(bursts) == 1
    assert hd(Map.values(bursts)).energy_mj > 750_000_000
    closed(c.w)
  end

  @tag x: 100.0, extra_cells: [{{601, 2, 0}, 11}, {{400, 2, 400}, 11}]
  test "容差内的方向不能让首面与直发 0x82 越过 500 m，斜向闭端仍命中", c do
    d = {1.004, 0.0, 0.0}
    target = %{micro: {4808, 16, 0}, incarnation: 1, owner: {0, 0}, material: 11, granularity: 0}
    actor = Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()})
    shot = TestSupport.spell(c.w, actor, aimed(c, "remote_lamp", d, target))

    assert {{:error, :no_target}, {:error, :no_target}} =
             {shot, World.remote_surface_query(c.w, c.a, %{purpose: 1, direction: d})}

    assert {:ok, hit} =
             World.remote_surface_query(c.w, c.a, %{purpose: 1, direction: {0.6, 0.0, 0.8}})

    assert_in_delta hit.distance_m, 500, 1.0e-9
  end

  @tag x: 35.9
  test "方向容差不能让普通表面报价命中 30.1 m", c do
    d = {1.004, 0.0, 0.0}
    {:ok, hit} = World.remote_surface_query(c.w, c.a, %{purpose: 1, direction: d})
    req = %{aimed(c, "scorch", d, hit) | action: 0}

    assert {:error, :no_target} =
             TestSupport.spell(
               c.w,
               Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()}),
               req
             )
  end

  defp place_boundary_target(c, micro) do
    bytes = VoxelRegion.Prefab.encode(%{cells: [{{0, 0, 0}, 11}], children: []})
    dir = Path.join(c.root, "target")
    File.mkdir!(dir)
    File.write!(Path.join(dir, "target.vxpd"), bytes)
    :ok = World.publish_prefabs(c.w, dir)
    {:ok, _} = World.place_prefab(c.w, :crypto.hash(:sha256, bytes), micro, 0)
  end

  defp boundary_target(c, x, micro, direction) do
    a = %{c.a | eye: {x, 10.5625, 8.5625}, feet: {x, 9.0, 8.5625}}
    :ok = GenServer.call(a.player, {:pose, a.eye, a.feet})

    assert {:ok, %{micro: ^micro, granularity: 2} = hit} =
             World.remote_surface_query(c.w, a, %{purpose: 1, direction: direction})

    {a, hit}
  end

  for x <- [0.49, 0.51], outcome <- [:interrupted_cancelled, :interrupted_energy] do
    @tag bounds: %{rx_min: 0},
         interrupt_boundary: true,
         low_capacity: outcome == :interrupted_energy
    test "远传前摇中断不读片外手点 #{outcome} x=#{x}", c do
      direction = {-1.0, 0.0, 0.0}
      place_boundary_target(c, {0, 84, 68})

      # 布置构件会读邻页。落盘重启后再用 Source 的读通知观察冷页，避免命中旧缓存。
      :ok = World.compact(c.w)
      stop_supervised!(:world)
      w = start_world(c.root, c.clock, nil, c.bounds, nil, nil, :atomics.new(1, []))
      c = %{c | w: w}
      {a, hit} = boundary_target(c, unquote(x), {0, 84, 68}, direction)
      request = aimed(c, "remote_lamp", direction, hit)
      {:ok, current} = a.refresh.(a.player, a.identity)
      actor = Map.merge(current, %{received_us: 2_000_000, clock_node: node(), player: self()})
      key = {actor.identity, request.client_intent_seq}
      ref = make_ref()
      before = TestSupport.MagicWorld.balance(c, a)
      send(c.w, {:prepare_cast, key, actor, request, {self(), ref}})
      assert_receive {:cast_prepared, ^key, plan}, 5000
      prepared = :sys.get_state(w)
      refute Map.has_key?(prepared.region_bases, {0, {-1, 0, 0}})
      refute Map.has_key?(prepared.decoded, {0, {-1, 0, 0}})
      refute_received {:source_read, _, {-1, 0, 0}}

      if c.low_capacity do
        assert is_number(plan.checkpoint_s) and plan.checkpoint_s > 0
        send(c.w, {:check_cast, key, actor, request})
        assert_receive {:cast_checked, ^key, :ended}, 5000
      else
        assert is_nil(plan.checkpoint_s)
        send(c.w, {:cancel_cast, key, :interrupted_cancelled, length(plan.steps)})
      end

      assert_receive {^ref, {:ok, %{outcome: unquote(outcome), fail_step: k, caster: caster}}},
                     5000

      refute_received {:source_read, _, {-1, 0, 0}}
      assert k in 1..length(plan.steps)
      unless c.low_capacity, do: assert(k == length(plan.steps))
      spent = round(caster.spent_j * 1000)

      # 原发布目录的 remote_lamp 末步累计支出，低容量样本只扣到余额为零。
      assert spent == if(c.low_capacity, do: before, else: 108_126_731)
      assert TestSupport.MagicWorld.balance(c, a) == before - spent
      state = :sys.get_state(c.w)
      assert World.Structures.all(state) == %{}
      # 片内对照也是细分构件，不能作为整格热沉。
      t = observe(c.w).thermal
      assert t.sources == %{}
      assert Map.get(t, :cast_interrupt_heat_j, 0) == 0
      assert round(t.cast_interrupt_radiation_j * 1000) == spent
    end
  end

  for {preset, x, micro, origin_x} <- [
        {"hot_throw", 0.37, {3, 84, 100}, -0.025},
        {"hot_throw", 0.495, {4, 84, 100}, 0.1},
        {"remote_lamp", 0.49, {0, 84, 68}, -0.01},
        {"remote_lamp", 0.51, {0, 84, 68}, 0.01}
      ] do
    @tag bounds: %{rx_min: 0}, formation: true
    test "片界形成按实际中心判定 #{preset} x=#{x}", c do
      {preset, x, micro, origin_x} = unquote(Macro.escape({preset, x, micro, origin_x}))
      norm = :math.sqrt(4 * 4 + 0.005 * 0.005)

      direction =
        if preset == "hot_throw", do: {0.005 / norm, 0.0, 4 / norm}, else: {-1.0, 0.0, 0.0}

      place_boundary_target(c, micro)
      {a, hit} = boundary_target(c, x, micro, direction)
      :ok = GenServer.call(a.player, :watch_cast)
      request = aimed(c, preset, direction, hit)

      request =
        if preset == "hot_throw" do
          assert hit.hit_normal == {-1.0, 0.0, 0.0}
          <<2, 1, 1, 7::16, rest::binary>> = request.program
          %{request | program: <<2, 1, 1, 8::16, 255, rest::binary>>}
        else
          request
        end

      before = TestSupport.MagicWorld.balance(c, a)
      actor = Map.merge(a, %{received_us: 2_000_000, clock_node: node()})
      task = Task.async(fn -> World.spell_intent(c.w, actor, request) end)
      assert_receive {:cast_ready, key}, 3000
      assert {:ok, _} = World.Casting.residency_dependencies(:sys.get_state(c.w))
      {:ok, current} = a.refresh.(a.player, a.identity)
      send(c.w, {:authorize_cast, key, current, request})
      result = Task.await(task)
      state = :sys.get_state(c.w)
      assert {:ok, {shots, waves, []}} = World.Projectiles.residency_dependencies(state)

      if origin_x < 0 do
        assert result == {:error, :cast_obstructed}
        assert World.Structures.all(state) == %{}
        assert TestSupport.MagicWorld.balance(c, a) == before
        assert {shots, waves} == {[], []}
      else
        assert {:ok, %{outcome: nil, seq: seq}} = result
        body = World.Structures.all(state)[{seq, 0}].body
        assert_in_delta elem(body.origin, 0), origin_x, 1.0e-9
        assert TestSupport.MagicWorld.balance(c, a) < before

        if preset == "remote_lamp" do
          assert {0, {0, 0, 0}} in waves
          assert Enum.all?(waves, fn {0, {rx, _, _}} -> rx >= 0 end)
        end
      end
    end
  end

  @tag x: 167.0, bounds: %{rx_min: 0, rz_min: 0}
  test "片内首墙优先，跨片空射线在边界终止", c do
    q = %{purpose: 1, direction: {-1.0, 0.0, 0.0}}
    assert {:ok, %{distance_m: 100.0} = hit} = World.remote_surface_query(c.w, c.a, q)

    assert {:error, :no_target} =
             World.remote_surface_query(c.w, c.a, %{q | direction: {0.0, 1.0, 0.0}})

    miss = %{q | direction: {0.0, 0.0, -1.0}}
    req = aimed(c, "remote_lamp", miss.direction, hit)

    for msg <- [{:remote_surface_query, c.a, miss}, {:spell_intent, c.a, req}] do
      assert {[], keys, []} = World.Closure.needs(:sys.get_state(c.w), msg)
      assert Enum.all?(keys, fn {0, {_, _, z}} -> z >= 0 end)
    end

    assert {:error, :outside_shard} = World.remote_surface_query(c.w, c.a, miss)

    assert {:error, :outside_shard} =
             TestSupport.spell(
               c.w,
               Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()}),
               req
             )
  end

  for cause <- [:wall, :shard] do
    @tag x: 300.0, bounds: %{rz_min: 0}
    test "前摇期间冻结面视线失效，出手拒绝 #{cause}", c do
      direction = {-1.0, 0.0, 0.0}
      {:ok, hit} = World.remote_surface_query(c.w, c.a, %{purpose: 1, direction: direction})
      request = aimed(c, "remote_lamp", direction, hit)
      {:ok, current} = Actor.tool_context(c.a.player, c.a.identity)
      actor = Map.merge(current, %{player: self(), received_us: 2_000_000, clock_node: node()})
      key = {actor.identity, request.client_intent_seq}
      ref = make_ref()
      send(c.w, {:prepare_cast, key, actor, request, {self(), ref}})
      assert_receive {:cast_prepared, ^key, %{windup_s: windup}}, 5_000
      assert windup > 0

      current =
        if unquote(cause) == :wall do
          {:ok, _} = World.apply_edits(c.w, [{{200, 2, 0}, 11}])
          actor
        else
          %{actor | eye: {300.0, 2.5, -0.1}}
        end

      release = {:authorize_cast, key, current, request}
      assert {[], keys, []} = World.Closure.needs(:sys.get_state(c.w), release)
      assert Enum.all?(keys, fn {0, {_, _, z}} -> z >= 0 end)
      send(c.w, release)
      assert_receive {^ref, {:error, :cast_obstructed}}, 5_000
    end
  end

  test "抵达后首个 50 ms 已付构型费", c do
    id = launch(c)
    fly(c, World.Structures.all(:sys.get_state(c.w))[id].body.flight_s + 0.000001)
    fly(c, 0.05)
    closed(c.w)
    assert Map.get(:sys.get_state(c.w).thermal, :infowave_decode_heat_mj, 0) > 0
  end

  test "跨页手边出生、前兆与点亮继承同一结构，热拍不重复扣费", c do
    id = launch(c)
    assert :transmitting in observe(c.w).structures[id].status
    assert World.stats(c.w).magic_admission.flights == 1
    fly(c, 0.01)
    t = closed(c.w)
    assert t.infowave_prop_radiation_j > 0
    commit(c)
    assert closed(c.w).structure_stored_mj == t.structure_stored_mj
    box = {{1, 0, 0}, {2, 1, 1}}
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, box, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5_000
    fly(c, 0.04)
    flash = TestSupport.observe(c.w, [], box).structures[id]
    assert_receive {:canonical_delta, %{transaction: %{structures: %{^id => ^flash}}}}, 5_000
    assert World.stats(c.w).magic_admission.flights == 0
    assert :decoding in flash.status and flash.glow_w > 100
    refute :flying in flash.status
    commit(c)
    %{infowave: wave, t0_us: t0} = World.Structures.all(:sys.get_state(c.w))[id].body
    assert wave.launch_load_mj == 100_000_000
    assert wave.decode_cost_mj == 2_736_995
    assert wave.decode_start_us == t0 + 36_417

    assert [%{phase: :decoding, remaining_us: remaining}] =
             World.Projectiles.progress(:sys.get_state(c.w)).flights

    assert remaining == wave.decode_end_us - t0 - 50_000
    assert_in_delta remaining, 258_000, 2_000
    fly(c, 0.05)
    first = closed(c.w)
    assert first.infowave_decode_heat_mj > 0
    fly(c, 0.05)
    second = closed(c.w)

    assert second.infowave_decode_heat_mj + second.infowave_decode_radiation_mj >
             first.infowave_decode_heat_mj + first.infowave_decode_radiation_mj

    fly(c, (remaining - 100_001) / 1.0e6)
    assert :decoding in observe(c.w).structures[id].status
    fly(c, 0.000001)
    lamp = TestSupport.observe(c.w, [], box).structures[id]
    assert_receive {:canonical_delta, %{transaction: %{structures: %{^id => ^lamp}}}}, 5_000
    refute :decoding in lamp.status
    assert lamp.glow_w == 100
    assert lamp.rest == flash.rest
    t = closed(c.w)
    assert t.infowave_decode_heat_mj + t.infowave_decode_radiation_mj == wave.decode_cost_mj
    assert t.infowave_decode_heat_j > 0 and t.infowave_decode_radiation_j > 0
    commit(c)
    assert closed(c.w).structure_light_mj == 50_000
  end

  test "传输中增厚实心墙，穿入后持续损耗直至耗尽", c do
    id = launch(c)
    {:ok, _} = World.apply_edits(c.w, for(x <- 48..52, do: {{x, 2, 0}, 11}))
    fly(c, 0.01)
    assert :transmitting in observe(c.w).structures[id].status
    assert closed(c.w).infowave_prop_radiation_j > 90_000
    fly(c, 0.1)
    assert observe(c.w).structures == %{}
    assert closed(c.w).structure_stored_mj == 0
  end

  test "失锚跨过原落点继续衰减", c do
    id = launch(c)
    {:ok, _} = World.apply_edits(c.w, [{@target, 0}])
    fly(c, 0.05)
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
    fly(c, 0.05)
    assert observe(c.w).structures == %{}
    t = closed(c.w)
    assert t.anima_radiated_mj == t.structure_created_mj
  end

  test "显式低装载失锚后在空气中途中耗尽", c do
    :ok = GenServer.call(c.a.player, {:pose, {36.0, 2.5, 0.5}, {36.0, 1.0, 0.5}})
    launch(c, 1360)
    {:ok, _} = World.apply_edits(c.w, [{@target, 0}])
    fly(c, 0.25)
    assert observe(c.w).structures == %{}
    assert closed(c.w).structure_stored_mj == 0
  end

  test "到达后解码余量不足，释放且不点亮", c do
    id = launch(c, 1360)
    fly(c, 0.05)
    assert :decoding in observe(c.w).structures[id].status
    wave = World.Structures.all(:sys.get_state(c.w))[id].body.infowave
    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)
    log = ExUnit.CaptureLog.capture_log([level: :info], fn -> fly(c, 0.05) end)

    assert MmoContracts.ServerTime.server_us(:sys.get_state(c.w).server_clock) <
             wave.decode_end_us

    assert observe(c.w).structures == %{}
    t = closed(c.w)
    assert t.structure_stored_mj == 0 and t.infowave_decode_heat_j > 0
    paid = t.infowave_decode_heat_mj + t.infowave_decode_radiation_mj
    assert paid < wave.decode_cost_mj
    assert log =~ "voxel_infowave_end sid=#{inspect(id)}"
    assert log =~ "decode_cost_mj=#{wave.decode_cost_mj}"
    assert log =~ " paid_mj=#{paid} medium=air field_windows_us=[]"
  end

  for {phase, time} <- [transmitting: 0.01, decoding: 0.05] do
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

  for phase <- [:transmitting, :decoding] do
    test "旧目录 #{phase} 临时记录冷启仅散解", c do
      id = launch(c)
      if unquote(phase) == :decoding, do: fly(c, 0.05)
      st = :sys.get_state(c.w)
      t = World.Structures.persisted_thermal(st.thermal)
      # 只在脱机副本还原旧版字段，不写入运行中的 World。
      legacy =
        update_in(
          t.structures[id].body.infowave,
          &(&1 |> Map.delete(:launch_load_mj) |> Map.put(:speed, 40.0))
        )

      restored = World.Structures.restore(%{st | thermal: legacy})
      entry = World.Structures.all(restored)[id]
      refute Map.has_key?(entry.body.infowave, :launch_load_mj)
      {next, tx} = World.Structures.advance_infowave(restored, entry, :restored)
      assert World.Structures.all(next) == %{}
      assert Map.get(tx, :bursts, %{}) == %{}

      assert next.thermal.anima_radiated_mj ==
               Map.get(t, :anima_radiated_mj, 0) + entry.structure.e_op_mj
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
      fly(c, 0.05)

      if unquote(cause) in [:lost, :ownership] do
        assert :decoding in observe(c.w).structures[id].status
        fly(c, 0.05)
        before = closed(c.w)
        assert before.infowave_decode_heat_mj > 0

        if unquote(cause) == :lost,
          do: World.apply_edits(c.w, [{@target, 0}]),
          else: protect(c.w, 66)

        fly(c, 0.05)
        assert closed(c.w).infowave_decode_heat_mj == before.infowave_decode_heat_mj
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
        fly(c, 0.05)
        fly(c, 0.1)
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
    fly(c, 0.05)
    assert :decoding in observe(c.w).structures[id].status
    fly(c, 0.35)
    commit(c)
    assert observe(c.w).structures[id]
    commit(c)

    assert_receive {:canonical_delta,
                    %{transaction: %{structures: %{^id => %{live: 6}}, bursts: bursts}}},
                   1000

    assert map_size(bursts) == 1
    assert closed(c.w).structure_stored_mj == 0
  end

  test "墙内穿行按比例衰减至耗尽并保持真实端口温度与闭账，途中被截断热爆发保留传输位", c do
    subscribe(c.w, @box)

    # 1) 穿入厚石墙后 e_op 与 e_th 同步衰减，终止端口温度真实回落、账目闭合。
    id = launch(c, nil, "remote_explosion")
    World.apply_edits(c.w, for(x <- 48..52, do: {{x, 2, 0}, 11}))
    fly(c, 0.25)

    assert_receive {:canonical_delta,
                    %{
                      transaction: %{
                        structures:
                          %{^id => %{live: live, status: flags, temperature_k: temp}} = records
                      }
                    }}
                   when live > 1,
                   1000

    assert :transmitting in flags
    assert temp > 293.0 and temp < 400.0
    assert byte_size(MmoContracts.Voxel.Codec.encode_structures(records)) == 163
    assert closed(c.w).structure_stored_mj == 0

    # 2) 途中尚保留高热焓时遭敌方吸收盾抽空 e_op，在传输阶段原地热爆发且保留传输位与高温端口。
    {:ok, _} = World.apply_edits(c.w, for(x <- 48..52, do: {{x, 2, 0}, 0}))
    c2 = make_actor(3003, 43.5, {{0, 0, -5}, {80, 10, 5}})
    {:ok, _} = World.send_caster_state(c.w, c2.cid, 0, {self(), c2.identity})
    b = make_actor(2002, 50.5, {{0, 0, -5}, {80, 10, 5}})
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    TestSupport.MagicWorld.build(c, b, "anima_absorb_shield", {-1.0, 0.0, 0.0})

    # remote_scorch 无发光负担，10 kJ（规范十进制 exp=1, mant=1000 → 0x13E8）操作能可过报价，穿过吸收盾时 e_op 被抽空而 735 kJ 热焓当场爆发。
    low_op =
      Enum.find(c.catalog.presets, &(&1.id == "remote_scorch")).program
      |> :binary.replace(<<27::16, 0x27D0::16>>, <<27::16, 0x13E8::16>>)

    id2 = transmit(%{c | a: c2}, low_op)
    fly(c, 0.05)

    assert_receive {:canonical_delta,
                    %{
                      transaction: %{
                        structures: %{^id2 => %{live: live2, status: flags2}} = records2,
                        bursts: bursts
                      }
                    }}
                   when live2 > 1,
                   1000

    assert :transmitting in flags2
    assert byte_size(MmoContracts.Voxel.Codec.encode_structures(records2)) == 163
    assert hd(Map.values(bursts)).temperature_k > 300
    assert closed(c.w).structure_stored_mj >= 0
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
    fly(c, 0.05)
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

  test "高速穿越两端邻域外的灯，双向互扰仅在首个热拍入账", c do
    id = launch(c)
    st = :sys.get_state(c.w)

    baseline =
      World.Projectiles.accept(st, [
        {id, 0.0, {:sample, 0.05, nil, nil, st.thermal.structures[id].body.t0_us + 50_000}}
      ])

    lamp = fn cid, x ->
      b = make_actor(cid, x)
      {:ok, _} = World.send_caster_state(c.w, cid, 0, {self(), b.identity})
      TestSupport.MagicWorld.build(c, b, "lamp", {1.0, 0.0, 0.0})
    end

    near = lamp.(2002, 54.0)
    far = lamp.(3003, 31.0)
    fly(c, 0.05)
    assert energy(c.w)[id] < baseline.thermal.structures[id].structure.e_op_mj
    commit(c)
    closed(c.w)
    first = energy(c.w)
    assert first[near] < first[far]

    for key <- [id, near],
        do: assert(World.Structures.all(:sys.get_state(c.w))[key].structure.debt_int_micro == 0)

    commit(c)
    second = energy(c.w)
    assert_in_delta first[near] - second[near], first[far] - second[far], 1
  end

  test "过境后在邻域内解码，同一波包只占一个邻居名额", c do
    b = make_actor(2002, 64.0)
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    sid = TestSupport.MagicWorld.build(c, b, "lamp", {1.0, 0.0, 0.0})
    commit(c)
    Agent.update(c.clock, &(&1 + 450_000))
    launch(c)
    fly(c, 0.05)
    st = :sys.get_state(c.w)
    entries = World.Structures.all(st)

    index =
      World.Structures.neighbor_index(entries, c.catalog) |> Map.put(:passages, st.wave_passages)

    [neighbor] = World.Structures.neighbors_of(index, sid, entries[sid].body.rest, c.catalog)
    # 过境与抵达后 13.583 ms 解码合并为同一邻居。
    assert_in_delta neighbor.leak_w, 14.337089, 0.001
  end

  test "墙内死亡后不再干扰晚出生的同批波包，交换提交顺序仍成立", c do
    first = launch(c)
    {:ok, _} = World.apply_edits(c.w, for(x <- 48..52, do: {{x, 2, 0}, 11}))
    Agent.update(c.clock, &(&1 + 20_000))
    b = make_actor(2002, 55.5)
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    second = launch(%{c | a: b})
    st = :sys.get_state(c.w)
    now = st.thermal.structures[first].body.t0_us + 50_000

    batch = [
      {first, 0.0, {:sample, 0.05, nil, nil, now}},
      {second, 0.0, {:sample, 0.03, nil, nil, now}}
    ]

    for order <- [batch, Enum.reverse(batch)] do
      next = World.Projectiles.accept(st, order)
      refute next.thermal.structures[first]
      assert next.thermal.structures[second].structure.e_op_mj == 96_604_869
    end
  end

  @tag extra_cells: [{{94, 2, 0}, 11}]
  test "失锚续飞段也会干扰同向晚发波包", c do
    first = launch(c)
    {:ok, _} = World.apply_edits(c.w, [{@target, 0}])
    Agent.update(c.clock, &(&1 + 47_500))
    b = make_actor(2002, 72.0)
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})

    second =
      transmit(%{c | a: b}, Enum.find(c.catalog.presets, &(&1.id == "remote_lamp")).program, 94)

    st = :sys.get_state(c.w)
    now = st.thermal.structures[first].body.t0_us + 80_000
    late = {second, 0.0, {:sample, 0.0325, nil, nil, now}}
    alone = World.Projectiles.accept(st, [late])
    both = World.Projectiles.accept(st, [late, {first, 0.0, {:sample, 0.08, nil, nil, now}}])
    assert both.thermal.structures[first].body.infowave.anchor_lost

    assert both.thermal.structures[second].structure.e_op_mj <
             alone.thermal.structures[second].structure.e_op_mj
  end

  test "同批先落地的爆裂以解码功率干扰晚发灯，逆序与分拍一致", c do
    first = launch(c, nil, "remote_explosion")
    Agent.update(c.clock, &(&1 + 40_000))
    b = make_actor(2002, 62.0)
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    second = launch(%{c | a: b})
    st = :sys.get_state(c.w)
    now = st.thermal.structures[first].body.t0_us + 50_000
    a = {first, 0.0, {:sample, 0.05, nil, nil, now}}
    lamp = {second, 0.0, {:sample, 0.01, nil, nil, now}}

    project = fn state, results ->
      next = World.Projectiles.accept(state, results)
      w = next.thermal.structures[second].body.infowave
      {w.maint_mj, w.decode_end_us - w.decode_start_us, w.decode_cost_mj}
    end

    prepared =
      World.Projectiles.accept(st, [{first, 0.0, {:sample, 0.04, nil, nil, now - 10_000}}])

    alone = project.(st, [lamp])
    split = project.(prepared, [{first, :decoding, {:decode, now}}, lamp])
    assert elem(split, 0) > elem(alone, 0)
    assert elem(split, 1) > elem(alone, 1)
    assert elem(split, 2) > elem(alone, 2)
    assert project.(st, [a, lamp]) == split
    assert project.(st, [lamp, a]) == split
  end

  test "解码成功至批末的运行功率干扰晚发灯，同批正逆序与显现处分拍一致", c do
    first = launch(c, nil, "remote_explosion")
    for _ <- 1..6, do: fly(c, 0.05)
    Agent.update(c.clock, &(&1 + 40_000))
    b = make_actor(2002, 62.0)
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    second = launch(%{c | a: b})
    st = :sys.get_state(c.w)
    body = st.thermal.structures[first].body
    finish = body.infowave.decode_end_us
    now = body.t0_us + 350_000
    assert finish > body.t0_us + 300_000 and finish < now
    assert st.thermal.structures[second].body.t0_us == body.t0_us + 340_000
    decode = {first, :decoding, {:decode, now}}
    lamp = {second, 0.0, {:sample, 0.01, nil, nil, now}}

    project = fn state, results ->
      next = World.Projectiles.accept(state, results)
      assert next.thermal.structures[first].body.t0_us == finish
      w = next.thermal.structures[second].body.infowave
      {w.maint_mj, w.decode_end_us - w.decode_start_us, w.decode_cost_mj}
    end

    active = World.Projectiles.accept(st, [{first, :decoding, {:decode, finish}}])
    split = project.(active, [lamp])
    assert elem(split, 1) > 400_000
    assert project.(st, [decode, lamp]) == split
    assert project.(st, [lamp, decode]) == split
  end

  test "解码包在场边界耗尽，后发灯不再受到该包干扰", c do
    first = launch(c, 1360)
    fly(c, 0.05)
    Agent.update(c.clock, &(&1 + 50_000))
    disrupt(c, 65.35)
    Agent.update(c.clock, &(&1 + 5_000))
    b = make_actor(3003, 62.0)
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    second = launch(%{c | a: b})
    st = :sys.get_state(c.w)
    now = st.thermal.structures[first].body.t0_us + 115_000
    lamp = {second, 0.0, {:sample, 0.01, nil, nil, now}}
    expired = World.Projectiles.accept(st, [{first, :decoding, {:decode, now - 15_000}}])
    refute expired.thermal.structures[first]
    split = World.Projectiles.accept(expired, [lamp])
    together = World.Projectiles.accept(st, [lamp, {first, :decoding, {:decode, now}}])
    refute together.thermal.structures[first]

    assert together.thermal.structures[second].body.infowave ==
             split.thermal.structures[second].body.infowave
  end

  test "同批同位波包共享步进前邻域", c do
    id = launch(c)
    st = :sys.get_state(c.w)
    now = st.thermal.structures[id].body.t0_us + 50_000
    alone = World.Projectiles.accept(st, [{id, 0.0, {:sample, 0.05, nil, nil, now}}])
    b = make_actor(2002)
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    other = launch(%{c | a: b})
    fly(c, 0.05)
    values = energy(c.w)
    assert values[id] == values[other]
    assert values[id] < alone.thermal.structures[id].structure.e_op_mj
  end

  @tag backend: Wild
  test "主权野外抵达后出发地变为飞地，停火阻止显现", c do
    id = launch(%{c | a: make_actor(@cid, 43.5, :sovereignty)})
    fly(c, 0.05)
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
    fly(c, 0.05)
    sid = disrupt(c, 65.35)
    all = World.Structures.all(:sys.get_state(c.w))
    s = all[id].structure
    e = all[sid].structure
    assert all[sid].body.rest == all[id].body.rest
    field = Structure.disruption_field(e, 0, 1, c.catalog)

    inputs = %{
      medium: :air,
      temperature_k: 293.15,
      fields: [%{env: field.env, seconds: 0.05, start_s: 0.013583, end_s: 0.063583}],
      neighbors: [
        %{
          distance_m: 0.0,
          leak_w: Structure.running_loss_w(e, e.e_op_mj, c.catalog) * 50_000 / 63_583
        }
      ]
    }

    {expected, _} =
      Structure.step_decode_interval(
        s,
        inputs,
        all[id].body.infowave,
        all[id].body.t0_us + 100_000,
        c.catalog
      )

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
      |> :binary.replace(<<1, 31::16, 1>>, <<0>>)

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
      fly(c, 0.05)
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
    assert next.thermal.structures[id].body.infowave.decode_start_us < now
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
        <<27::16, 0x23E8::16, 1, 31::16, 1>>
      )

    sid = transmit(%{c | a: b}, shield)
    fly(c, 0.15)
    assert :decoding in observe(c.w).structures[sid].status
    sid
  end

  test "同批解码盾与炽热投掷互换顺序均不截流", c do
    sid = decoding_shield(c)
    Agent.update(c.clock, &(&1 + 250_000))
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
      fly(c, 0.01)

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

  @tag backend: E3ProbeBackend
  test "远传热结构在解码期自然耗尽时与常态热拍共用 reserve_burst_mech 机械功预留且零账差", c do
    E3ProbeBackend.watch(c.w)
    subscribe(c.w, @box)

    # 远程热爆结构携带较高正热焓与较小操作能（10 kJ），在紧凑解码耗尽触发 end_wave 热爆。
    bytes = Enum.find(c.catalog.presets, &(&1.id == "remote_scorch")).program
    {:ok, op_10kj} = VoxelRegion.Magic.Program.encode_dec(10_000)

    low_op_compact =
      bytes
      |> :binary.replace(<<27::16, 0x27D0::16>>, <<27::16, op_10kj::binary>>)
      |> :binary.replace(<<31::16, 1>>, <<31::16, 2>>)

    id = transmit(c, low_op_compact)
    Enum.each(1..2, fn _ -> fly(c, 0.05) end)
    st = :sys.get_state(c.w)
    wave = World.Structures.all(st)[id]
    finish_us = wave.body.infowave.decode_end_us + 50_000
    batch = [{id, :decoding, {:decode, finish_us}}]
    ctx = World.Structures.wave_context(st, finish_us, [])

    # 离线状态先核对机械功预留数额与延迟任务，不受异步空目标退款 seq 竞态影响。
    {next_st, extra} = World.Structures.advance_waves(st, batch, ctx)
    assert Map.get(next_st.thermal, :structure_mech_work_mj, 0) > 0
    assert length(Map.get(extra, :_e3_jobs, [])) == 1
    refute_receive {:e3_candidates_called, _}, 50

    # 正式推进至落账成功：核对 E3 查询时的落账记录、爆发广播和账本闭合（空目标回流亦零账差）。
    Enum.each(1..18, fn _ -> fly(c, 0.05) end)
    assert_committed_burst(id)
    refute Map.has_key?(observe(c.w).structures, id)
    closed(c.w)
  end

  @tag backend: E3ProbeBackend
  test "远传热结构终止的 E3 冲击波任务在日志落账前绝不派发，失败丢弃、成功恰好一次", c do
    E3ProbeBackend.watch(c.w)

    bytes = Enum.find(c.catalog.presets, &(&1.id == "remote_scorch")).program
    {:ok, op_10kj} = VoxelRegion.Magic.Program.encode_dec(10_000)

    low_op_compact =
      bytes
      |> :binary.replace(<<27::16, 0x27D0::16>>, <<27::16, op_10kj::binary>>)
      |> :binary.replace(<<31::16, 1>>, <<31::16, 2>>)

    id = transmit(c, low_op_compact)
    # 先飞抵进入解码，但停在耗尽前一拍之前。
    Enum.each(1..2, fn _ -> fly(c, 0.05) end)
    st = :sys.get_state(c.w)
    wave = World.Structures.all(st)[id]
    assert wave != nil and wave.body.flight == nil
    # 取足以让紧凑解码直接耗尽的采样时刻。
    finish_us = wave.body.infowave.decode_end_us + 50_000
    batch = [{id, :decoding, {:decode, finish_us}}]
    ctx = World.Structures.wave_context(st, finish_us, [])

    # 1) 仅执行 advance_waves（未落账）：绝不调用 burst_candidates，延迟任务留在 extra._e3_jobs。
    {_next, extra} = World.Structures.advance_waves(st, batch, ctx)
    assert length(Map.get(extra, :_e3_jobs, [])) == 1
    refute_receive {:e3_candidates_called, _}, 50

    # 2) 日志拒写时 Projectiles.accept 提交失败：绝不调用 burst_candidates。
    assert_raise MatchError, fn ->
      World.Projectiles.accept(%{st | log: {RejectLog, nil}}, batch)
    end

    refute_receive {:e3_candidates_called, _}, 50

    # 3) 正式 World 提交成功：按事务号核对 E3 查询时的落账记录与爆发广播，且总账闭合。
    subscribe(c.w, @box)
    Enum.each(1..18, fn _ -> fly(c, 0.05) end)
    assert_committed_burst(id)
    refute Map.has_key?(observe(c.w).structures, id)
    closed(c.w)
  end

  # CanonicalFeed 和候选 Task 各自发送消息，只按同一结构的落账序号配对。
  defp assert_committed_burst(id) do
    assert_receive {:e3_candidates_called, committed}, 1000
    assert [{^id, seq}] = committed

    assert_receive {:canonical_delta,
                    %{transaction: %{seq: ^seq, bursts: %{{:structure, ^id} => _}}}},
                   1000

    refute_receive {:e3_candidates_called, _}, 50
  end

  @tag backend: E3ProbeBackend
  test "吸收盾截断高温远传波包时同样预留机械功并在落账后派发 E3 且零账差", c do
    E3ProbeBackend.watch(c.w)
    subscribe(c.w, @box)
    b = make_actor(2002, 50.5, {{0, 0, -5}, {80, 10, 5}})
    :ok = GenServer.call(b.player, {:eye, {50.5, 2.25, 0.5}})
    {:ok, _} = World.send_caster_state(c.w, b.cid, 0, {self(), b.identity})
    _sid = TestSupport.MagicWorld.build(c, b, "anima_absorb_shield", {-1.0, 0.0, 0.0})

    bytes = Enum.find(c.catalog.presets, &(&1.id == "remote_scorch")).program
    {:ok, op_10kj} = VoxelRegion.Magic.Program.encode_dec(10_000)

    low_op =
      bytes
      |> :binary.replace(<<27::16, 0x27D0::16>>, <<27::16, op_10kj::binary>>)

    id = transmit(c, low_op)
    st = :sys.get_state(c.w)
    wave = World.Structures.all(st)[id]
    now = wave.body.t0_us + 50_000
    batch = [{id, 0.0, {:sample, 0.05, nil, nil, now}}]
    absorbers = World.Supply.absorbers(World.Structures.all(st), now)
    ctx = World.Structures.wave_context(st, now, absorbers)

    # 离线状态先核对 :absorbed 分支预留了正机械功并延迟了 E3 任务。
    {next_st, extra} = World.Structures.advance_waves(st, batch, ctx)
    assert Map.get(next_st.thermal, :structure_mech_work_mj, 0) > 0
    assert length(Map.get(extra, :_e3_jobs, [])) == 1
    refute_receive {:e3_candidates_called, _}, 50

    # 正式推进提交后，核对 E3 查询与爆发增量，且最终吸收账与能量守恒闭合。
    fly(c, 0.05)
    refute Map.has_key?(observe(c.w).structures, id)
    assert_committed_burst(id)
    thermal = closed(c.w)
    assert Map.get(thermal, :projectile_absorbed_mj, 0) > 0
  end

  @tag x: 100.0, extra_cells: [{{480, 4, 0}, 11}]
  test "远距斜射完整竖墙格、两格竖墙接缝与真实顶棱按外露面裁定法线，细分格沿用微格盒", c do
    unit = fn {x, y, z} ->
      n = VoxelRegion.MechanismVector.norm({x, y, z})
      {x / n, y / n, z / n}
    end

    # 1) 单个完整宏格 (480,4,0) 在 (380,2,0) 方向落到 x=480, y=4.5 微格边界：不得把内部微格底面当 -Y。
    dir = unit.({380.0, 2.0, 0.0})
    assert {:ok, hit} = World.remote_surface_query(c.w, c.a, %{purpose: 1, direction: dir})
    assert hit.hit_normal == {-1.0, 0.0, 0.0}
    assert_in_delta elem(hit.hit_point, 0), 480.0, 1.0e-6
    assert_in_delta elem(hit.hit_point, 1), 4.5, 1.0e-5

    actor = Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()})

    {:ok, %{seq: born, outcome: nil}} =
      TestSupport.spell(c.w, actor, aimed(c, "remote_sky_pillar", dir, hit))

    entry = World.Structures.all(:sys.get_state(c.w))[{born, 0}]
    {rx, ry, _rz} = entry.body.rest
    assert_in_delta rx, 479.7, 1.0e-4
    assert_in_delta ry, 4.5, 1.0e-4

    # 2) 独立完整格真实外露顶棱 45° 平票：两面皆外露，沿用 Y 优先取 +Y。
    edge_actor = make_actor(2003, 479.0)
    :ok = GenServer.call(edge_actor.player, {:pose, {479.0, 6.0, 0.5}, {479.0, 4.5, 0.5}})
    edge_actor = %{edge_actor | eye: {479.0, 6.0, 0.5}}
    {:ok, _} = World.send_caster_state(c.w, edge_actor.cid, 0, {self(), edge_actor.identity})
    diag = unit.({1.0, -1.0, 0.0})

    assert {:ok, top_hit} =
             World.remote_surface_query(c.w, edge_actor, %{purpose: 1, direction: diag})

    assert top_hit.hit_normal == {0.0, 1.0, 0.0}

    # 3) 上方再垒一格 (480,5,0) 成两格竖墙后，同一 45° 接缝 (480,5,0.5) 的 Y 面被遮蔽，必选外露 -X。
    {:ok, _} = World.apply_edits(c.w, [{{480, 5, 0}, 11}])

    assert {:ok, seam_hit} =
             World.remote_surface_query(c.w, edge_actor, %{purpose: 1, direction: diag})

    assert seam_hit.hit_normal == {-1.0, 0.0, 0.0}

    # 4) 细分格（granularity=1）仍按 0.125 m 微格包围盒求交。
    {:ok, {pt_micro, n_micro}} =
      VoxelRegion.Magic.Semblance.face_hit({100.0, 2.5, 0.5}, dir, {3840, 36, 4}, 1)

    assert_in_delta elem(pt_micro, 1), 4.5, 1.0e-6
    assert n_micro == {0.0, -1.0, 0.0}
  end

  @tag x: 100.0, extra_cells: [{{320, 63, 0}, 11}, {{320, 64, 0}, 11}]
  test "R3 P1-1：跨 64 m 页角两格竖墙接缝在冷启动与预热邻页后返回完全一致的 -X 且施法成功", c do
    unit = fn {x, y, z} ->
      n = VoxelRegion.MechanismVector.norm({x, y, z})
      {x / n, y / n, z / n}
    end

    :ok = World.compact(c.w)
    stop_supervised!(:world)
    c = %{c | w: start_world(c.root, c.clock)}
    actor = make_actor(2010, 100.0)
    :ok = GenServer.call(actor.player, {:pose, {100.0, 284.0, 0.5}, {100.0, 282.5, 0.5}})

    actor = %{
      actor
      | eye: {100.0, 284.0, 0.5},
        feet: {100.0, 282.5, 0.5},
        position: {100.0, 283.4, 0.5}
    }

    {:ok, _} = World.send_caster_state(c.w, actor.cid, 0, {self(), actor.identity})

    seam_dir = unit.({1.0, -1.0, 0.0})

    # 冷启动直查：上邻页 (5,1,0) 未预热也由 Closure 确定性纳入，必报 -X 而非 +Y。
    assert {:ok, cold_hit} =
             World.remote_surface_query(c.w, actor, %{purpose: 1, direction: seam_dir})

    assert cold_hit.hit_normal == {-1.0, 0.0, 0.0}
    assert_in_delta elem(cold_hit.hit_point, 0), 320.0, 1.0e-5
    assert_in_delta elem(cold_hit.hit_point, 1), 64.0, 1.0e-5

    # 冷态直接施放天光柱成功，中心在 (319.7, 64.0, 0.5) 而非被上格挡住。
    {:ok, %{seq: born, outcome: nil}} =
      TestSupport.spell(
        c.w,
        Map.merge(actor, %{received_us: 2_000_000, clock_node: node()}),
        aimed(c, "remote_sky_pillar", seam_dir, cold_hit)
      )

    {rx, ry, _} = World.Structures.all(:sys.get_state(c.w))[{born, 0}].body.rest
    assert_in_delta rx, 319.7, 1.0e-4
    assert_in_delta ry, 64.0, 1.0e-4

    # 显式预热邻页 (5,1,0) 后再次查询，法线与命中点完全一致。
    warm_dir = unit.({220.0, -219.5, 0.0})
    assert {:ok, _} = World.remote_surface_query(c.w, actor, %{purpose: 1, direction: warm_dir})

    assert {:ok, hot_hit} =
             World.remote_surface_query(c.w, actor, %{purpose: 1, direction: seam_dir})

    assert hot_hit.hit_normal == cold_hit.hit_normal
    assert hot_hit.hit_point == cold_hit.hit_point
  end

  @tag x: 100.0, extra_cells: [{{104, 1, 0}, 11}, {{103, 1, 0}, 11}, {{104, 2, 0}, 11}]
  test "R3 P2-1：双候选面全被实心遮蔽时显式拒绝，真实水与熔岩邻格按首面射线语义视为外露", c do
    unit = fn {x, y, z} ->
      n = VoxelRegion.MechanismVector.norm({x, y, z})
      {x / n, y / n, z / n}
    end

    # (100,2.5,0.5) 射向 (104,2,0.5) 命中 (104,1,0) 顶棱；(103,1,0) 与 (104,2,0) 皆实心，两个候选面全被遮蔽。
    dir = unit.({4.0, -0.5, 0.0})

    assert {:error, :cast_obstructed} =
             World.remote_surface_query(c.w, c.a, %{purpose: 1, direction: dir})

    # 1) 独立空格填入水(21)并回读确认实际材质确为 21：+Y 仍视为外露且 Y 优先选中 +Y。
    {:ok, _} = World.apply_edits(c.w, [{{103, 1, 0}, 0}, {{104, 2, 0}, 0}])
    :ok = World.compact(c.w)
    stop_supervised!(:world)

    {:ok, liq_profile} =
      MmoContracts.WorldProfile.sandbox_default("infowave_liquid", %{modules: %{liquid: true}})

    w = start_world(c.root, c.clock, nil, nil, liq_profile, {{90, -2, -2}, {120, 10, 4}})
    {:ok, _} = World.send_caster_state(w, @cid, 0, {self(), c.a.identity})

    {:ok, _} = World.apply_liquid_cells(w, [{{104, 2, 0}, :fill}], 21)

    assert {:ok, %{material: 21}, _} =
             VoxelRegion.World.Canonical.fetch_target_at({104 * 8, 2 * 8, 0}, :sys.get_state(w))

    assert {:ok, hit_water} = World.remote_surface_query(w, c.a, %{purpose: 1, direction: dir})
    assert hit_water.hit_normal == {0.0, 1.0, 0.0}

    # 2) 清空后用官方 liquid_experiment 安装真实带潜热的液态熔岩(22)并回读确认实际材质确为 22：同样外露且选 +Y。
    {:ok, _} = World.apply_liquid_cells(w, [{{104, 2, 0}, :drain}], 21)

    assert {:ok, nil, _} =
             VoxelRegion.World.Canonical.fetch_target_at({104 * 8, 2 * 8, 0}, :sys.get_state(w))

    lava_supply = Path.join(c.root, "lava_neighbor.json")

    File.write!(
      lava_supply,
      Jason.encode!(%{
        classification: "Test-only",
        deposits: [%{macro: [104, 2, 0], material: 22}]
      })
    )

    {:ok, _} = World.liquid_experiment(w, lava_supply)

    assert {:ok, %{material: 22}, _} =
             VoxelRegion.World.Canonical.fetch_target_at({104 * 8, 2 * 8, 0}, :sys.get_state(w))

    assert {:ok, hit_lava} = World.remote_surface_query(w, c.a, %{purpose: 1, direction: dir})
    assert hit_lava.hit_normal == {0.0, 1.0, 0.0}
  end

  @tag x: 100.0, extra_cells: [{{300, 64, 0}, 11}, {{300, 63, 0}, 11}]
  test "R4 P1-1：起点紧贴单个 64 m 页界且朝向页内时，冷启动与预热下方页返回完全一致的 -X", c do
    unit = fn {x, y, z} ->
      n = VoxelRegion.MechanismVector.norm({x, y, z})
      {x / n, y / n, z / n}
    end

    :ok = World.compact(c.w)
    stop_supervised!(:world)
    c = %{c | w: start_world(c.root, c.clock)}
    actor = make_actor(2011, 299.9999999)
    eye = {299.9999999, 64.0, 0.5}
    :ok = GenServer.call(actor.player, {:pose, eye, {299.9999999, 62.5, 0.5}})

    actor = %{
      actor
      | eye: eye,
        feet: {299.9999999, 62.5, 0.5},
        position: {299.9999999, 63.4, 0.5}
    }

    {:ok, _} = World.send_caster_state(c.w, actor.cid, 0, {self(), actor.identity})

    dir = unit.({1.0, 1.0, 0.0})
    assert {:ok, cold_hit} = World.remote_surface_query(c.w, actor, %{purpose: 1, direction: dir})
    assert cold_hit.hit_normal == {-1.0, 0.0, 0.0}

    warm_dir = unit.({1.0, -1.0, 0.0})
    assert {:ok, _} = World.remote_surface_query(c.w, actor, %{purpose: 1, direction: warm_dir})
    assert {:ok, hot_hit} = World.remote_surface_query(c.w, actor, %{purpose: 1, direction: dir})
    assert hot_hit == cold_hit
  end

  @tag x: 100.0,
       extra_cells: [
         {{300, 64, 0}, 11},
         {{300, 63, 0}, 11},
         {{12, 512, 22}, 11},
         {{12, 511, 22}, 11}
       ]
  test "R5 P1-1：实心格内部起射冷热均拒绝为 :cast_obstructed，合法 t=0 边界保持正向命中", c do
    unit = fn {x, y, z} ->
      n = VoxelRegion.MechanismVector.norm({x, y, z})
      {x / n, y / n, z / n}
    end

    :ok = World.compact(c.w)
    stop_supervised!(:world)
    c = %{c | w: start_world(c.root, c.clock)}

    # 1) 两格石墙内部 (300.5,64.5,0.5)：冷态与预热下方页后必须一致拒绝为 :cast_obstructed，不得返回眼点后方命中。
    actor1 = make_actor(2012, 300.5)
    eye1 = {300.5, 64.5, 0.5}
    :ok = GenServer.call(actor1.player, {:pose, eye1, {300.5, 63.0, 0.5}})
    actor1 = %{actor1 | eye: eye1, feet: {300.5, 63.0, 0.5}, position: {300.5, 63.9, 0.5}}
    {:ok, _} = World.send_caster_state(c.w, actor1.cid, 0, {self(), actor1.identity})

    dir1 = unit.({1.0, 1.0, 0.0})

    assert {:error, :cast_obstructed} =
             World.remote_surface_query(c.w, actor1, %{purpose: 1, direction: dir1})

    _ = World.remote_surface_query(c.w, actor1, %{purpose: 1, direction: unit.({1.0, -1.0, 0.0})})

    assert {:error, :cast_obstructed} =
             World.remote_surface_query(c.w, actor1, %{purpose: 1, direction: dir1})

    # 2) embedded 形态 (12.5,512.5101,22.5) 沿 normalize(0.5,0.5101,0)：冷热一致拒绝为 :cast_obstructed。
    actor2 = make_actor(2013, 12.5)
    eye2 = {12.5, 512.5101, 22.5}
    :ok = GenServer.call(actor2.player, {:pose, eye2, {12.5, 511.9101, 22.5}})
    actor2 = %{actor2 | eye: eye2, feet: {12.5, 511.9101, 22.5}, position: {12.5, 512.2, 22.5}}
    {:ok, _} = World.send_caster_state(c.w, actor2.cid, 0, {self(), actor2.identity})

    dir2 = unit.({0.5, 0.5101, 0.0})

    assert {:error, :cast_obstructed} =
             World.remote_surface_query(c.w, actor2, %{purpose: 1, direction: dir2})

    _ = World.remote_surface_query(c.w, actor2, %{purpose: 1, direction: unit.({0.0, -1.0, 0.0})})

    assert {:error, :cast_obstructed} =
             World.remote_surface_query(c.w, actor2, %{purpose: 1, direction: dir2})

    # 3) 细分微格 (g=1/2) 内部起射在暴露性回调前即拒绝；合法 t=0 边界与负向平票过滤保证命中始终在正向射线上。
    for g <- [0, 1, 2] do
      assert {:error, :cast_obstructed} =
               VoxelRegion.Magic.Semblance.face_hit(
                 {300.0625, 64.0625, 0.0625},
                 dir1,
                 {2400, 512, 0},
                 g,
                 fn _, _ ->
                   flunk("strictly interior ray must reject before reading neighbor pages")
                 end
               )
    end

    # 恰在 -X 外表面朝格内射：保留合法 t=0 命中。
    assert {:ok, {pt_face, n_face}} =
             VoxelRegion.Magic.Semblance.face_hit(
               {300.0, 64.5, 0.5},
               {1.0, 0.0, 0.0},
               {2400, 516, 4},
               0
             )

    assert pt_face == {300.0, 64.5, 0.5}
    assert n_face == {-1.0, 0.0, 0.0}

    # 恰在 -X 外表面且已越过 y=64 仅 1e-7 m：排除负入口 s_y，不得回退到 y=64 背后。
    assert {:ok, {pt_edge, n_edge}} =
             VoxelRegion.Magic.Semblance.face_hit(
               {300.0, 64.0000001, 0.5},
               dir1,
               {2400, 512, 4},
               0
             )

    assert pt_edge == {300.0, 64.0000001, 0.5}
    assert n_edge == {-1.0, 0.0, 0.0}

    # 恰在 -X 外表面但背向格内：无正向入口，拒绝为 :cast_obstructed。
    assert {:error, :cast_obstructed} =
             VoxelRegion.Magic.Semblance.face_hit(
               {300.0, 64.5, 0.5},
               {-1.0, 0.0, 0.0},
               {2400, 516, 4},
               0
             )

    # 恰在页界角点 (300.0,64.0,0.5) 朝格内射：冷热一致返回 -X 且点积 >= 0。
    actor3 = make_actor(2014, 300.0)
    eye3 = {300.0, 64.0, 0.5}
    :ok = GenServer.call(actor3.player, {:pose, eye3, {300.0, 62.5, 0.5}})
    actor3 = %{actor3 | eye: eye3, feet: {300.0, 62.5, 0.5}, position: {300.0, 63.4, 0.5}}
    {:ok, _} = World.send_caster_state(c.w, actor3.cid, 0, {self(), actor3.identity})

    assert {:ok, corner_hit} =
             World.remote_surface_query(c.w, actor3, %{purpose: 1, direction: dir1})

    assert corner_hit.hit_normal == {-1.0, 0.0, 0.0}
    assert corner_hit.hit_point == {300.0, 64.0, 0.5}

    assert VoxelRegion.MechanismVector.dot(
             VoxelRegion.MechanismVector.sub(corner_hit.hit_point, eye3),
             dir1
           ) >= 0.0
  end

  @tag x: 100.0,
       extra_cells: [
         {{300, 64, 0}, 11},
         {{299, 64, 0}, 11},
         {{300, 63, 0}, 11},
         {{299, 63, 0}, 11},
         {{320, 64, 0}, 11},
         {{319, 64, 0}, 11}
       ]
  test "R6 P1-1：零距离唯一候选仍须校验外露性，实心公共面拒绝而空邻格接受且冷热一致", c do
    unit = fn {x, y, z} ->
      n = VoxelRegion.MechanismVector.norm({x, y, z})
      {x / n, y / n, z / n}
    end

    :ok = World.compact(c.w)
    stop_supervised!(:world)
    c = %{c | w: start_world(c.root, c.clock)}
    dir = unit.({1.0, 1.0, 0.0})

    # 1) 全石公共面 Y 微偏 1e-7 m（s_x=0、s_y<0 被过滤后只剩唯一零距离候选 -X）：必须拒绝，不得视作外表面。
    actor_edge = make_actor(2015, 300.0)
    eye_edge = {300.0, 64.0000001, 0.5}
    :ok = GenServer.call(actor_edge.player, {:pose, eye_edge, {300.0, 62.5, 0.5}})

    actor_edge = %{
      actor_edge
      | eye: eye_edge,
        feet: {300.0, 62.5, 0.5},
        position: {300.0, 63.4, 0.5}
    }

    {:ok, _} = World.send_caster_state(c.w, actor_edge.cid, 0, {self(), actor_edge.identity})

    assert {:error, :cast_obstructed} =
             World.remote_surface_query(c.w, actor_edge, %{purpose: 1, direction: dir})

    # 2) 全石公共面中部 Y=64.5（含 64 m 页界 x=320 冷态）：单零距离候选同样拒绝且冷热一致。
    actor_mid = make_actor(2016, 320.0)
    eye_mid = {320.0, 64.5, 0.5}
    :ok = GenServer.call(actor_mid.player, {:pose, eye_mid, {320.0, 63.0, 0.5}})

    actor_mid = %{
      actor_mid
      | eye: eye_mid,
        feet: {320.0, 63.0, 0.5},
        position: {320.0, 63.9, 0.5}
    }

    {:ok, _} = World.send_caster_state(c.w, actor_mid.cid, 0, {self(), actor_mid.identity})

    assert {:error, :cast_obstructed} =
             World.remote_surface_query(c.w, actor_mid, %{purpose: 1, direction: {1.0, 0.0, 0.0}})

    _ = World.remote_surface_query(c.w, actor_mid, %{purpose: 1, direction: {-1.0, 0.0, 0.0}})

    assert {:error, :cast_obstructed} =
             World.remote_surface_query(c.w, actor_mid, %{purpose: 1, direction: {1.0, 0.0, 0.0}})

    # 3) 仅清空已越过的 -Y 邻格而 -X 仍为实心：仍必须拒绝。
    {:ok, _} = World.apply_edits(c.w, [{{300, 63, 0}, 0}])

    assert {:error, :cast_obstructed} =
             World.remote_surface_query(c.w, actor_edge, %{purpose: 1, direction: dir})

    # 4) 清空 -X 邻格 (299,64,0)：零距离唯一候选外露，立即接受并返回 -X 且命中点等于眼点。
    {:ok, _} = World.apply_edits(c.w, [{{299, 64, 0}, 0}])

    assert {:ok, hit_open} =
             World.remote_surface_query(c.w, actor_edge, %{purpose: 1, direction: dir})

    assert hit_open.hit_normal == {-1.0, 0.0, 0.0}
    assert hit_open.hit_point == eye_edge
    assert hit_open.distance_m == 0.0
  end
end
