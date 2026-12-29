defmodule VoxelRegion.MagicHomingWorldTest do
  @moduledoc """
  只测试：`move.track` 物理跟踪弹道在真实 `VoxelRegion.World` 中的端到端闭环。

  - 契约：
    1. 报价（action 0）允许无人物目标；施放（action 1）缺少 `g=5` 存活非自身目标时以 `:no_target` 拒绝且 0 扣费；
    2. 50 ms 投射物拍在 `turn_deg_per_s` 转向速率内跟踪侧移目标并命中交付；
    3. 目标被石墙遮挡（`Tools.body_occluded?`）时不穿墙转向、撞墙终止；近距急闪超出转向速率时物理打偏；
    4. 转向扣能（`e_op_mj -> anima_radiated_mj`）、重力做功与命中释放全程严格 0 mJ 整数闭合，冷重启恢复合法。
  """
  use ExUnit.Case, async: false
  alias MmoContracts.Voxel.Codec
  alias VoxelRegion.Magic.{Catalog, Semblance}
  alias VoxelRegion.OverlayLog
  alias VoxelRegion.TestSupport.{Actor, Log, Source}
  alias VoxelRegion.World

  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @fixtures Path.expand("fixtures", __DIR__)
  @catalog Catalog.published_path()
  @stone 11
  @battery 42
  @cid 1001
  @target_id 2002
  @target_life 3
  @box {{-2, -2, -2}, {2, 2, 2}}
  @simulation_box {{-4, 0, -4}, {20, 6, 10}}
  @stone_micro {20, 12, 4}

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

  defmodule HomingBackend do
    @moduledoc """
    只测试：按真实 `Semblance.flight_segments/2` 与 `Semblance.segment_capsule/5` 扫掠目标并随 `eligible`
    返回当前存活且在 `Harm` 范围内的候选列表，与 `WorldServer.Movement.Projectile.sample/2` 同口径。
    """
    def track_target(_world, _actor, id, life, :static) do
      targets = Agent.get(:persistent_term.get(__MODULE__).targets_agent, & &1)

      case Enum.find(targets, &(&1.id == id)) do
        nil -> {:error, :no_target}
        %{life_generation: ^life} -> :ok
        _ -> {:error, :stale_life}
      end
    end

    def poll(shots, clock, :static) do
      %{test: test, targets_agent: agent} = :persistent_term.get(__MODULE__)
      now = MmoContracts.ServerTime.server_us(clock)
      targets = Agent.get(agent, & &1)

      for {id, shot} <- shots do
        case shot do
          %{impact_delivery: hit} ->
            send(test, {:backend_delivered, id, hit})
            {id, shot.age_s, {:delivered, {:ok, Map.take(hit, [:key, :q_j])}}}

          _ ->
            age = max(shot.age_s, (now - shot.t0_us) / 1.0e6)
            segments = Semblance.flight_segments(shot, age)

            hits =
              for {t0, t1, a, b} <- segments,
                  target <- targets,
                  {:ok, frac} <- [
                    Semblance.segment_capsule(
                      a,
                      b,
                      shot.radius_m,
                      target.position,
                      target.profile
                    )
                  ],
                  age > shot.age_s,
                  do:
                    {(t0 + (t1 - t0) * frac - shot.age_s) / (age - shot.age_s),
                     Map.merge(target, %{
                       impact_time_us: shot.t0_us + round((t0 + (t1 - t0) * frac) * 1.0e6),
                       impact_point: Semblance.interpolate(a, b, frac)
                     })}

            hit = Enum.min_by(hits, fn {t, target} -> {t, target.id} end, fn -> nil end)
            {id, shot.age_s, {:sample, age, shot.projectile_source, hit, now, targets}}
        end
      end
    end

    def notify(hit, seq) do
      send(:persistent_term.get(__MODULE__).test, {:backend_notified, hit, seq})
      :ok
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "homing_world_#{System.unique_integer([:positive])}")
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
    clock = start_supervised!({Agent, fn -> 1_000_000_000 end}, id: :homing_clock)
    targets_agent = start_supervised!({Agent, fn -> [] end}, id: :homing_targets)

    :persistent_term.put(HomingBackend, %{test: self(), targets_agent: targets_agent})
    on_exit(fn -> :persistent_term.erase(HomingBackend) end)

    w = start_world(root, clock)
    ground = for x <- -2..20, z <- -4..10, do: {{x, 0, z}, @stone}
    {:ok, _} = World.apply_edits(w, ground ++ [{{2, 1, 0}, @battery}])
    a = make_actor(%{combat_scope: :sovereignty})

    {:ok, row} = World.tool_intent(w, a, query(a, @stone_micro))
    seq = World.seq(w)
    :ok = stop_supervised(:world)

    OverlayLog.File.append(Path.join(root, "overlay.log"), %{
      seq: seq + 1,
      entries: [],
      coarse: [],
      property_states: [Map.merge(row, %{stored_j: 1.0e7, seq: seq + 1, request_id: 0})]
    })

    w = start_world(root, clock)
    :ok = VoxelRegion.TestSupport.activate_simulation(w, @simulation_box)

    catalog = Catalog.load(@catalog)
    homing = Enum.find(catalog.presets, &(&1.id == "homing_bolt")).program
    draw_1mj = Enum.find(catalog.presets, &(&1.id == "draw_1mj")).program

    c = %{
      w: w,
      root: root,
      a: a,
      clock: clock,
      targets_agent: targets_agent,
      digest: catalog.digest,
      homing: homing,
      draw_1mj: draw_1mj
    }

    fund(c, 1_000_000)
    c
  end

  defp start_world(root, clock) do
    start_supervised!(
      {World,
       [
         source: Source,
         world_profile: VoxelRegion.TestSupport.isolated_profile(),
         log: Log,
         root: root,
         observer: self(),
         name: nil,
         clock: {ManualClock, nil},
         server_clock: {FlightClock, clock},
         projectile_backend: HomingBackend,
         property_catalog_path: Path.join(root, "properties.json"),
         thermal_environment_path: Path.join(root, "environment.json"),
         magic_catalog_path: Path.join(root, "magic.json")
       ]},
      id: :world
    )
  end

  defp make_actor(extra) do
    a =
      %{
        cid: @cid,
        gate: self(),
        identity: make_ref(),
        refresh: &Actor.tool_context/2,
        eye: {0.5, 2.5, 0.5},
        feet: {0.5, 1.0, 0.5},
        position: {0.5, 1.9, 0.5},
        life_generation: 1,
        tick_us: 16_667,
        controller: :player
      }
      |> Map.merge(extra)

    Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))
  end

  defp next, do: System.unique_integer([:positive, :monotonic])
  defp observe(w), do: VoxelRegion.TestSupport.observe(w, [@cid], @box)
  defp energy(c), do: elem(World.caster_state(c.w, @cid), 1).energy_j

  defp aim(a, {x, y, z}) do
    {ex, ey, ez} = a.eye
    {dx, dy, dz} = {(x + 0.5) / 8 - ex, (y + 0.5) / 8 - ey, (z + 0.5) / 8 - ez}
    len = :math.sqrt(dx * dx + dy * dy + dz * dz)
    {dx / len, dy / len, dz / len}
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

  defp fund(c, at) do
    {:ok, target} = World.tool_intent(c.w, c.a, query(c.a, @stone_micro))
    seq = next()

    req =
      %{
        request_id: seq,
        client_intent_seq: seq,
        logical_scene_id: 1,
        action: 1,
        catalog_digest: c.digest,
        direction: aim(c.a, @stone_micro),
        program: c.draw_1mj
      }
      |> Map.merge(Map.take(target, [:micro, :granularity, :incarnation, :owner, :material]))

    assert {:ok, %{outcome: nil}} =
             VoxelRegion.TestSupport.spell(
               c.w,
               Map.merge(c.a, %{received_us: at, clock_node: node()}),
               req
             )
  end

  defp homing_req(c, overrides) do
    seq = next()

    Map.merge(
      %{
        request_id: seq,
        client_intent_seq: seq,
        logical_scene_id: 1,
        action: 1,
        catalog_digest: c.digest,
        direction: {1.0, 0.0, 0.0},
        program: c.homing,
        micro: {0, 0, 0},
        granularity: 5,
        incarnation: @target_life,
        owner: {@target_id, 0},
        material: 0
      },
      Map.new(overrides)
    )
  end

  defp subscribe(c) do
    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, @box, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, snapshot}, 5_000
    snapshot
  end

  defp drain_structures do
    Stream.repeatedly(fn ->
      receive do
        {:canonical_delta, %{transaction: txn}} -> txn
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> Enum.flat_map(fn txn ->
      for {id, r} <- Map.get(txn, :structures, %{}), do: {txn.seq, id, r}
    end)
  end

  defp fly(c, seconds) do
    Agent.update(c.clock, &(&1 + round(seconds * 1_000_000)))
    send(c.w, :projectile_tick)

    Enum.reduce_while(1..500, nil, fn _, _ ->
      if VoxelRegion.TestSupport.projectiles_settled?(c.w) do
        {:halt, :ok}
      else
        Process.sleep(5)
        {:cont, nil}
      end
    end)
    |> then(&assert(&1 == :ok, "投射物拍未在超时内完成"))
  end

  defp make_target(pos, vel \\ {0.0, 0.0, 0.0}, id \\ @target_id, life \\ @target_life) do
    %{
      id: id,
      identity: make_ref(),
      life_generation: life,
      position: pos,
      velocity: vel,
      profile: %{radius: 0.35, half_height: 0.9, mass_kg: 74.4},
      tissue_k: 307.15,
      tissue_c_j_per_k: 209.4
    }
  end

  defp assert_accounts_closed(thermal) do
    get = &Map.get(thermal, &1, 0)

    keys = [
      :structure_created_mj,
      :structure_heat_in_mj,
      :structure_gravity_work_mj,
      :structure_light_mj,
      :anima_radiated_mj,
      :structure_leak_heat_mj,
      :structure_released_mj,
      :structure_body_mj,
      :structure_mech_work_mj,
      :structure_stored_mj
    ]

    assert Enum.all?(keys, &is_integer(get.(&1))), inspect(Map.take(thermal, keys))

    assert get.(:structure_created_mj) + get.(:structure_heat_in_mj) +
             get.(:structure_gravity_work_mj) ==
             get.(:structure_light_mj) + get.(:anima_radiated_mj) +
               get.(:structure_leak_heat_mj) + get.(:structure_released_mj) +
               get.(:structure_body_mj) + get.(:structure_mech_work_mj) +
               get.(:structure_stored_mj),
           inspect(Map.take(thermal, keys))
  end

  test "move.track 报价允许无人物目标；施放缺目标或自瞄以 :no_target 拒绝且 0 扣费", c do
    before_j = energy(c)

    # 工坊报价（action 0，granularity 0，无目标）成功且无数值拒绝、0 扣费。
    quote_req = homing_req(c, action: 0, granularity: 0, owner: {0, 0}, incarnation: 0)
    assert {:ok, %{outcome: nil, caster: caster}} = World.spell_intent(c.w, c.a, quote_req)
    assert caster.rejects == []
    assert caster.quote_j > 0.0
    assert energy(c) == before_j

    # action 1 施放：非 g=5、target_id=0、incarnation=0 或自瞄（target_id == actor.cid）一律 :no_target，0 扣费。
    for {bad_overrides, idx} <-
          Enum.with_index([
            [granularity: 0, owner: {0, 0}, incarnation: 0],
            [granularity: 5, owner: {0, 0}, incarnation: @target_life],
            [granularity: 5, owner: {@target_id, 0}, incarnation: 0],
            [granularity: 5, owner: {@cid, 0}, incarnation: 1]
          ]) do
      req = homing_req(c, bad_overrides)

      assert {:error, :no_target} =
               World.spell_intent(
                 c.w,
                 Map.merge(c.a, %{received_us: 2_000_000 + idx * 1_000_000, clock_node: node()}),
                 req
               )

      assert energy(c) == before_j
    end
  end

  test "侧移目标在转向速率内被物理跟踪命中；每拍发出 live=1 转向更新且总能量账 0 mJ 精确闭合", c do
    subscribe(c)

    # 目标在前方 12 m、侧偏 +Z 2.5 m，并以 2.0 m/s 沿 +Z 侧移（120 deg/s 转向足够追上）。
    Agent.update(c.targets_agent, fn _ -> [make_target({12.0, 2.5, 2.5}, {0.0, 0.0, 2.0})] end)

    req = homing_req(c, direction: {1.0, 0.0, 0.0})

    assert {:ok, %{outcome: nil, seq: seq}} =
             VoxelRegion.TestSupport.spell(
               c.w,
               Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()}),
               req
             )

    id = {seq, 0}
    drain_structures()

    # 逐 50 ms 拍推进：目标沿 +Z 持续移动，追踪光弹转向并最终命中并交付。
    steered_updates =
      Enum.reduce_while(1..40, [], fn _step, acc ->
        fly(c, 0.05)

        Agent.update(c.targets_agent, fn [t] ->
          {tx, ty, tz} = t.position
          [%{t | position: {tx, ty, tz + 2.0 * 0.05}}]
        end)

        assert_accounts_closed(observe(c.w).thermal)
        recs = for {_, ^id, r} <- drain_structures(), do: r
        next_acc = acc ++ recs

        if not Map.has_key?(observe(c.w).structures, id) do
          {:halt, next_acc}
        else
          {:cont, next_acc}
        end
      end)

    # 命中目标并完成冻结交付。
    assert_received {:backend_delivered, ^id, %{target: %{id: @target_id}}}
    assert_received {:backend_notified, %{target: %{id: @target_id}}, _}

    # 飞行中发出了多条 live=1 转向重锚记录，速度明显向 +Z 弯曲。
    live_steers =
      Enum.filter(steered_updates, fn r -> r.live == 1 and elem(r.velocity, 2) > 0.5 end)

    assert live_steers != []

    # 最终以接触（live 2）终止，灵炁辐射账记录了转向耗散，且全程 0 mJ 闭合。
    assert Enum.any?(steered_updates, &(&1.live == Codec.structure_end_live(:contact)))
    final_thermal = observe(c.w).thermal
    assert final_thermal.anima_radiated_mj > 0
    assert_accounts_closed(final_thermal)
  end

  for {change, removed} <- [{"新增", false}, {"挖除", true}] do
    test "跨 256 米追踪：文件页持久#{change}石墙，冷启动首拍与热页次拍转向一致", c do
      wall = for x <- 49..56, do: {{x, 2, 260}, @stone}
      assert {:ok, _} = World.apply_edits(c.w, wall)

      if unquote(removed) do
        assert {:ok, _} = World.apply_edits(c.w, for({cell, _} <- wall, do: {cell, 0}))
      end

      assert :ok = World.compact(c.w)
      stop_supervised!(:world)
      c = %{c | w: start_world(c.root, c.clock)}
      :ok = VoxelRegion.TestSupport.activate_simulation(c.w, @simulation_box)
      subscribe(c)
      Agent.update(c.targets_agent, fn _ -> [make_target({60.0, 2.5, 300.0})] end)
      actor = Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()})

      assert {:ok, %{seq: seq, outcome: nil}} =
               VoxelRegion.TestSupport.spell(c.w, actor, homing_req(c, []))

      id = {seq, 0}
      drain_structures()

      for hot <- [false, true] do
        assert World.Pages.resident?(:sys.get_state(c.w), {0, {0, 0, 4}}) == hot
        fly(c, 0.05)
        assert Map.has_key?(observe(c.w).structures, id)

        steered =
          Enum.any?(drain_structures(), fn {_, sid, r} ->
            sid == id and r.live == 1 and elem(r.velocity, 2) > 0.5
          end)

        assert steered == unquote(removed)
      end
    end
  end

  test "目标在石墙后被遮挡（body_occluded?）：不穿墙转向，弹体直飞撞墙并保持 0 mJ 账目闭合", c do
    subscribe(c)

    # 在 x = 4 处筑一面横跨 z = -1..3、y = 1..3 的石墙；目标躲在墙后 (7.0, 2.5, 2.5)。
    wall = for y <- 1..3, z <- -1..3, do: {{4, y, z}, @stone}
    {:ok, _} = World.apply_edits(c.w, wall)
    Agent.update(c.targets_agent, fn _ -> [make_target({7.0, 2.5, 2.5})] end)

    req = homing_req(c, direction: {1.0, 0.0, 0.0})

    assert {:ok, %{outcome: nil, seq: seq}} =
             VoxelRegion.TestSupport.spell(
               c.w,
               Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()}),
               req
             )

    id = {seq, 0}
    drain_structures()

    updates =
      Enum.reduce_while(1..20, [], fn _, acc ->
        fly(c, 0.05)
        assert_accounts_closed(observe(c.w).thermal)
        recs = for {_, ^id, r} <- drain_structures(), do: r
        next_acc = acc ++ recs

        if not Map.has_key?(observe(c.w).structures, id) do
          {:halt, next_acc}
        else
          {:cont, next_acc}
        end
      end)

    # 墙后遮挡：没有任何向 +Z 转向的 live=1 记录；最终撞上石墙（live 2），未命中目标 2002。
    refute Enum.any?(updates, fn r -> r.live == 1 and abs(elem(r.velocity, 2)) > 1.0e-3 end)
    assert Enum.any?(updates, &(&1.live == Codec.structure_end_live(:contact)))
    refute_received {:backend_delivered, ^id, _}
    assert_accounts_closed(observe(c.w).thermal)
  end

  test "近距急闪超出 turn_deg_per_s：转向受角速度上限约束而物理打偏，账目 0 mJ 闭合", c do
    subscribe(c)

    # 发射手边 (1.0, 2.5, 0.5) 沿 +X 18 m/s；目标紧贴前方 2.2 m 处立即向 +Z 急闪至 (3.2, 2.5, 2.8)（夹角 ~46°，
    # 飞越时间仅 ~0.12 s，120 deg/s 至多转 ~14.4°），必无法急转命中。
    Agent.update(c.targets_agent, fn _ -> [make_target({3.2, 2.5, 2.8})] end)

    req = homing_req(c, direction: {1.0, 0.0, 0.0})

    assert {:ok, %{outcome: nil, seq: seq}} =
             VoxelRegion.TestSupport.spell(
               c.w,
               Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()}),
               req
             )

    id = {seq, 0}
    drain_structures()

    # 推进 6 拍（0.30 s，弹体已沿 +X 飞越 x=3.2 到达 x > 6.0），同时目标停在 (3.2, 2.5, 2.8)。
    steers =
      Enum.flat_map(1..6, fn _ ->
        fly(c, 0.05)
        assert_accounts_closed(observe(c.w).thermal)
        for {_, ^id, r} <- drain_structures(), r.live == 1, do: r
      end)

    # 确实触发了受限物理转向（vz > 0），但因近距急闪超出角速度上限，未命中目标 2002。
    assert Enum.any?(steers, &(elem(&1.velocity, 2) > 0.1))
    refute_received {:backend_delivered, ^id, _}
    assert Map.has_key?(observe(c.w).structures, id)
    assert_accounts_closed(observe(c.w).thermal)
  end

  test "带 track_target 的飞行结构在转向落盘后冷重启可合法恢复并散解闭账", c do
    Agent.update(c.targets_agent, fn _ -> [make_target({12.0, 2.5, 3.0})] end)
    req = homing_req(c, direction: {1.0, 0.0, 0.0})

    assert {:ok, %{outcome: nil, seq: seq}} =
             VoxelRegion.TestSupport.spell(
               c.w,
               Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()}),
               req
             )

    id = {seq, 0}

    # 推进 1 拍触发转向并写入日志（thermal.structures 中带 flight.track_target）。
    fly(c, 0.05)
    assert Map.has_key?(observe(c.w).structures, id)
    assert_accounts_closed(observe(c.w).thermal)

    # 冷重启 World：Structures.restore 校验 track_target 通过，settle_restored 散解在飞结构，账目 0 mJ 闭合。
    :ok = stop_supervised(:world)
    w2 = start_world(c.root, c.clock)
    assert observe(w2).structures == %{}
    assert_accounts_closed(observe(w2).thermal)
  end

  test "追踪起手拒绝已消失和旧生命目标且不扣费", c do
    before_j = energy(c)

    for {targets, reason} <- [
          {[], :no_target},
          {[make_target({7.0, 2.5, 2.5}, {0, 0, 0}, @target_id, 4)], :stale_life}
        ] do
      Agent.update(c.targets_agent, fn _ -> targets end)

      assert {:error, ^reason} =
               VoxelRegion.TestSupport.spell(
                 c.w,
                 Map.merge(c.a, %{received_us: 2_000_000, clock_node: node()}),
                 homing_req(c, [])
               )

      assert energy(c) == before_j
    end
  end
end
