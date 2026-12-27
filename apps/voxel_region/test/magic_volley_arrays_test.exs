defmodule VoxelRegion.MagicVolleyArraysTest do
  @moduledoc """
  只测试：发射阵列三元正交（`anchor.volley` 天顶面 / `anchor.halo` 背后竖直束 / `anchor.sphere` 目标球壳点）。
  复用 `VoxelRegion.TestSupport.MagicWorld` 与真实 World 公共施法入口。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.{TestSupport, World}
  alias VoxelRegion.Magic.{Catalog, Program, Signature}
  alias VoxelRegion.World.Volley
  alias VoxelRegion.TestSupport.MagicWorld

  defmodule CaptureClock do
    @moduledoc "只测试：转发 `send_after` 消息给测试进程以便确定性步进连施。"
    @behaviour VoxelRegion.World.Clock
    @impl true
    def now(_), do: 0

    @impl true
    def schedule(test_pid, _dest, msg, delay_ms) do
      send(test_pid, {:scheduled, msg, delay_ms})
      make_ref()
    end

    @impl true
    def cancel(_, _), do: false
  end

  defp setup_world_with_capture(_) do
    c = MagicWorld.setup_world(%{})
    # 用带 CaptureClock 的独立 World 替换以便捕获连施定时消息
    stop_supervised!(:world)
    stop_supervised!(101)
    stop_supervised!(102)
    fixtures = Path.expand("fixtures/combustion", __DIR__)

    w =
      start_supervised!(
        {World,
         world_profile: TestSupport.isolated_profile(),
         source: VoxelRegion.TestSupport.Source,
         production_materials: [15],
         log: VoxelRegion.TestSupport.Log,
         root: c.root,
         observer: self(),
         name: nil,
         clock: {CaptureClock, self()},
         server_clock: {MagicWorld.Clock, c.clock},
         property_catalog_path:
           Path.join(
             fixtures,
             "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec.json"
           ),
         thermal_environment_path: Path.join(fixtures, "environment-radiation.json"),
         magic_catalog_path: Catalog.published_path()},
        id: :world
      )

    {:ok, _} = World.apply_edits(w, for(x <- -4..6, z <- -4..6, do: {{x, 0, z}, 11}))
    :ok = TestSupport.activate_simulation(w, {{-8, 0, -4}, {12, 6, 10}})
    a = MagicWorld.player(w, 101, 0.5, 1)
    %{c | w: w, a: a}
  end

  setup :setup_world_with_capture

  defp unit({dx, dy, dz}) do
    l = :math.sqrt(dx * dx + dy * dy + dz * dz)
    {dx / l, dy / l, dz / l}
  end

  defp do_spell(c, a, program, dir, opts \\ []) do
    seq = System.unique_integer([:positive, :monotonic])

    base = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: Keyword.get(opts, :action, 1),
      catalog_digest: c.catalog.digest,
      direction: dir,
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      program: program
    }

    request =
      if Keyword.get(opts, :resolve_voxel, false) do
        {:ok, target} = World.tool_intent(c.w, a, Map.merge(base, %{action: 0, tool_id: 1}))

        Map.merge(
          base,
          Map.take(target, [:micro, :granularity, :incarnation, :owner, :material])
        )
      else
        base
      end

    TestSupport.spell(
      c.w,
      Map.merge(a, %{received_us: seq * 1_000_000, clock_node: node()}),
      request
    )
  end

  test "目录包含 anchor.halo(69) 与 anchor.sphere(70) 及精选预设，且签名约束正交", c do
    catalog = c.catalog
    assert %{id: "anchor.halo", section: :form_anchor} = catalog.symbols[69]
    assert %{id: "anchor.sphere", section: :form_anchor} = catalog.symbols[70]

    halo = Enum.find(catalog.presets, &(&1.id == "halo_barrage"))
    sphere = Enum.find(catalog.presets, &(&1.id == "sphere_convergence"))
    assert halo != nil, "缺少预设 halo_barrage"
    assert sphere != nil, "缺少预设 sphere_convergence"

    assert {:ok, halo_prog} = Program.decode_ir(halo.program, catalog)
    assert :ok = Signature.check(halo_prog.groups, catalog)
    assert {:ok, sphere_prog} = Program.decode_ir(sphere.program, catalog)
    assert :ok = Signature.check(sphere_prog.groups, catalog)

    # anchor.sphere 显式排斥 move.track（33），而 anchor.halo 兼容 move.track
    track_glyph = %Program.Glyph{id: "move.track", index: 33, params: %{"turn_deg_per_s" => 90}}

    halo_with_track =
      Enum.map(halo_prog.groups, fn g -> %{g | motion: g.motion ++ [track_glyph]} end)

    assert :ok = Signature.check(halo_with_track, catalog)

    sphere_with_track =
      Enum.map(sphere_prog.groups, fn g -> %{g | motion: g.motion ++ [track_glyph]} end)

    assert {:error, _} = Signature.check(sphere_with_track, catalog)
  end

  test "Volley 几何分布纯值不变量：BackHalo 背后竖直共面；TargetSphere 上半球仰角 ≥ 18° 且初速直指球心" do
    eye = {0.5, 2.5, 0.5}

    # 从圆盘上方看，先越界的是 y=0.5 的目标格中心。顶面中心和整个圆盘仍在域内。
    disc =
      Volley.lock(%{micro: {16, 7, 16}}, 0.0, eye, %{
        "count" => 16,
        "interval_cs" => 50,
        "height_mm" => 4500,
        "radius_mm" => 1400
      })

    assert Volley.in_domain?(disc, {2.5, 6.5, 2.5}, 6.0)
    refute Volley.in_domain?(disc, {2.5, 6.51, 2.5}, 6.0)

    aim = {1.0, 0.0, 0.0}
    halo = Volley.lock_halo(eye, aim, %{"count" => 12, "interval_cs" => 35, "radius_mm" => 2100})
    assert halo.pattern == :halo
    assert halo.formation_distance_m <= 6.0

    {cx, cy, cz} = halo.center
    assert cx < elem(eye, 0) - 0.8

    for i <- 0..11 do
      p = Volley.at(halo, i)
      {px, py, pz} = p.target
      assert_in_delta px, cx, 1.0e-6
      dist_in_plane = :math.sqrt((py - cy) ** 2 + (pz - cz) ** 2)
      assert dist_in_plane >= 0.9
      assert py >= 0.35
    end

    sphere =
      Volley.lock_sphere(%{micro: {16, 7, 16}}, 3.0, eye, %{
        "count" => 10,
        "interval_cs" => 20,
        "height_mm" => 1200,
        "radius_mm" => 2000
      })

    assert sphere.pattern == :sphere
    {scx, scy, _scz} = sphere.center
    assert_in_delta scy, 2.2, 1.0e-6

    for i <- 0..9 do
      p = Volley.at(sphere, i)
      {px, py, pz} = p.target
      {dx, dy, dz} = p.direction
      vx = scx - px
      vy = scy - py
      vz = elem(sphere.center, 2) - pz
      len = :math.sqrt(vx * vx + vy * vy + vz * vz)
      assert_in_delta len, 2.0, 1.0e-5
      assert (py - scy) / len >= 0.30
      assert_in_delta dx, vx / len, 1.0e-6
      assert_in_delta dy, vy / len, 1.0e-6
      assert_in_delta dz, vz / len, 1.0e-6
    end
  end

  test "World 集成：halo_barrage 无需方块目标沿准星连发，逐发扣费并同步 volleys", c do
    halo = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage"))
    assert halo != nil

    assert {:ok, %{caster: quote}} = do_spell(c, c.a, halo.program, {1.0, 0.0, 0.0}, action: 0)
    assert quote.rejects == []
    assert quote.quote_j > 0

    before = MagicWorld.balance(c, c.a)
    assert {:ok, %{outcome: nil}} = do_spell(c, c.a, halo.program, {1.0, 0.0, 0.0})

    volleys = fn -> World.simulation_snapshot(c.w, [101], {{-2, -2, -2}, {2, 2, 2}}).volleys end
    assert %{live: 1, emitted: 1, count: 8, radius_m: r} = volleys.()[101]
    assert_in_delta r, 2.1, 1.0e-4
    assert before - MagicWorld.balance(c, c.a) > 0

    # 消费第二发连施消息
    assert_receive {:scheduled, {:volley_step, 101, _} = msg, 350}, 2_000
    :ok = GenServer.call(c.a.player, {:pose, {0.5, 2.5, 1.3}, {0.5, 1.0, 1.3}})
    send(c.w, msg)
    MagicWorld.await(fn -> volleys.()[101][:emitted] == 2 end)
    MagicWorld.closed(c)
  end

  test "光轮首发后在域内移到墙后，按当前眼点拒绝余发且不追扣", c do
    halo = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage"))
    assert {:ok, %{seq: seq}} = do_spell(c, c.a, halo.program, {1.0, 0.0, 0.0})
    assert_receive {:scheduled, {:volley_step, 101, _} = msg, 350}, 2_000
    before = MagicWorld.balance(c, c.a)
    {:ok, _} = World.apply_edits(c.w, for(y <- 1..4, z <- -2..3, do: {{1, y, z}, 11}))
    :ok = GenServer.call(c.a.player, {:pose, {2.2, 2.5, 0.5}, {2.2, 1.0, 0.5}})
    send(c.w, msg)
    assert MagicWorld.balance(c, c.a) == before
    assert Map.has_key?(MagicWorld.snapshot(c).structures, {seq, 0})
    assert World.simulation_snapshot(c.w, [101], {{-2, -2, -2}, {2, 2, 2}}).volleys == %{}
  end

  test "World 集成：halo_barrage 背后有石墙阻挡生成点时起手拒绝 :cast_obstructed 且不扣能", c do
    halo = Enum.find(c.catalog.presets, &(&1.id == "halo_barrage"))

    # 施法者在 (0.5, 1.0, 0.5)，面向 +X，背后 x = -1 竖起一堵完整石墙阻断眼点到背后发射点的通路
    wall = for y <- 1..4, z <- -2..3, do: {{-1, y, z}, 11}
    {:ok, _} = World.apply_edits(c.w, wall)
    before = MagicWorld.balance(c, c.a)
    assert {:error, :cast_obstructed} = do_spell(c, c.a, halo.program, {1.0, 0.0, 0.0})
    assert MagicWorld.balance(c, c.a) == before
  end

  test "World 集成：sphere_convergence 球壳内向围杀 6m 域内命中且初速指向球心；超 6m 域拒绝", c do
    sphere = Enum.find(c.catalog.presets, &(&1.id == "sphere_convergence"))
    assert sphere != nil

    # 瞄准 (2, 0, 2) 顶面（距眼点 (0.5, 2.5, 0.5) 约 2.6m，加半径 2.0m = 4.6m ≤ 6m）
    dir_near = unit({2.5 - 0.5, 1.0 - 2.5, 2.5 - 0.5})

    assert {:ok, %{caster: q}} =
             do_spell(c, c.a, sphere.program, dir_near, action: 0, resolve_voxel: true)

    assert q.rejects == []

    assert {:ok, %{outcome: nil, seq: seq}} =
             do_spell(c, c.a, sphere.program, dir_near, resolve_voxel: true)

    volleys = fn -> World.simulation_snapshot(c.w, [101], {{-2, -2, -2}, {2, 2, 2}}).volleys end

    assert %{live: 1, emitted: 1, count: 8, target: {2.5, 1.0, 2.5}, sky: {2.5, 2.2, 2.5}} =
             volleys.()[101]

    # 校验首发结构的初速严格指向球心 (2.5, 2.2, 2.5)
    snap = MagicWorld.snapshot(c)
    st = Map.fetch!(snap.structures, {seq, 0})
    {ox, oy, oz} = st.origin
    {vx, vy, vz} = st.velocity
    {tx, ty, tz} = {2.5 - ox, 2.2 - oy, 2.5 - oz}
    dot = vx * tx + vy * ty + vz * tz

    cos =
      dot / (:math.sqrt(vx * vx + vy * vy + vz * vz) * :math.sqrt(tx * tx + ty * ty + tz * tz))

    assert cos > 0.999

    # 第二发不同发射点同样指向球心
    assert_receive {:scheduled, {:volley_step, 101, _} = msg, 220}, 2_000
    :ok = GenServer.call(c.a.player, {:pose, {-0.3, 2.5, 0.5}, {-0.3, 1.0, 0.5}})
    send(c.w, msg)
    MagicWorld.await(fn -> volleys.()[101][:emitted] == 2 end)
    MagicWorld.closed(c)

    # 超 6m 域拒绝：瞄准 (5, 0, 5) 距眼点 ~6.5m，加球壳半径必拒 :domain
    dir_far = unit({5.5 - 0.5, 1.0 - 2.5, 5.5 - 0.5})

    assert {:ok, %{caster: q_far}} =
             do_spell(c, c.a, sphere.program, dir_far, action: 0, resolve_voxel: true)

    assert :domain in q_far.rejects
  end
end
