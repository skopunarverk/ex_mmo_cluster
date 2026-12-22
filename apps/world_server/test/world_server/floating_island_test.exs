defmodule WorldServer.FloatingIslandTest do
  @moduledoc """
  真实模块集成测试（Testing.md §2.2）：验证 `WorldServer.FloatingIsland` 定时换泊协调器：
  - 按 `MmoContracts.WorldTime` 确定性推进与订阅广播；
  - 换泊前先向主世界执行航道障碍拆除，清障成功才切换权威锚点；
  - 清障失败时显式停留在旧锚点并报告状态，恢复后幂等完成推进；
  - 订阅者退出自动摘除（自维护活性）。
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias MmoContracts.FloatingIsland

  @clock %{epoch_us: 1_792_972_800_000_000, game0: 6 * 60 * 60_000_000, day_duration_s: 4_200}
  @day_real_us 4_200 * 1_000_000

  defp test_island do
    {:ok, island} =
      FloatingIsland.new(%{
        id: "galaxia",
        waypoints: [{0, 1008, 0}, {64, 1008, 0}, {128, 1008, 64}],
        mode: :loop,
        start_day: 1,
        move_minute_of_day: 360,
        interval_days: 1,
        envelope: %{shape: :cylinder, radius_m: 2500, min_y: -256, max_y: 384}
      })

    island
  end

  defmodule EmptySource do
    alias MmoContracts.Voxel.{Codec, Payload}

    def open(opts),
      do: {:ok, %{root: Keyword.fetch!(opts, :root), cv: Keyword.fetch!(opts, :cv)}}

    def content_version(s), do: s.cv
    def world_dir(s), do: s.root
    def ensure(_s, _l, _r), do: :ok
    def generated(_s), do: 0

    def read(s, level, region) do
      p = %Payload{level: level, region: region, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)}
      bytes = Payload.encode(p, %{}, 0, s.cv)
      {:ok, header} = Codec.decode_payload_header(bytes)
      {:ok, bytes, header}
    end
  end

  @tag :tmp_dir
  test "主域已有官方装饰根时，接缝与换泊都在清场前失败", %{tmp_dir: root} do
    pack = Path.expand("../../../../deploy/gameplay/qinglan", __DIR__)

    main =
      start_supervised!(
        {VoxelRegion.World,
         name: nil,
         source: EmptySource,
         cv: 103,
         root: root,
         prefab_catalog_path: Path.join(pack, "prefabs"),
         property_catalog_path: Path.join(pack, "properties.json")}
      )

    id = VoxelRegion.Prefab.Fine.id()
    assert {:ok, n} = VoxelRegion.World.place_prefab(main, id, {8, 8, 8}, 0)

    assert {:error, :fine_unsupported} =
             WorldServer.FloatingIsland.start_link(
               main_world: main,
               island_world: main,
               island: test_island(),
               auto_schedule: false
             )

    assert {:error, :fine_unsupported} =
             VoxelRegion.World.clear_airway(main, "step", test_island(), 1, [])

    assert VoxelRegion.World.seq(main) == n
    assert {:ok, _} = VoxelRegion.World.instance_cells(main, {n, 0})
  end

  test "按世界钟推进换泊：先清障后切锚点并广播给订阅者，订阅者退出后自动清理" do
    island = test_island()
    clock_agent = start_supervised!({Agent, fn -> @clock.epoch_us end}, id: :clock_ok)
    test_pid = self()

    clear_fn = fn :main_world_ref, key, ^island, step, opts ->
      send(test_pid, {:cleared, key, step, opts})
      {:ok, %{key: key, step: step, cleared_cells: 12}}
    end

    coord =
      start_supervised!(
        {WorldServer.FloatingIsland,
         island: island,
         main_world: :main_world_ref,
         clock_fn: fn -> Agent.get(clock_agent, & &1) end,
         clock_params: @clock,
         clear_fn: clear_fn,
         auto_schedule: false},
        id: :coord_ok
      )

    # 第 0 日 06:00：停在初始 0 号点，不触发清障
    refute_received {:cleared, _, _, _}
    assert {:ok, snap0} = WorldServer.FloatingIsland.subscribe(coord)
    assert snap0.active_step == 0
    assert snap0.active_anchor == {0, 1008, 0}
    assert snap0.next_move_at_us == @clock.epoch_us + @day_real_us

    # 额外订阅一个短命进程，验证退出后自动摘除不泄漏
    ephemeral =
      spawn(fn ->
        receive do
          _ -> :ok
        end
      end)

    assert {:ok, _} = WorldServer.FloatingIsland.subscribe(coord, ephemeral)
    ref = Process.monitor(ephemeral)
    Process.exit(ephemeral, :kill)
    assert_receive {:DOWN, ^ref, :process, ^ephemeral, :killed}

    # 拨钟到第 1 日 06:00 -> 应触发第 1 步清障并切锚点到 {64, 1008, 0}
    Agent.update(clock_agent, fn _ -> @clock.epoch_us + @day_real_us end)

    assert {:ok, snap1} = WorldServer.FloatingIsland.sync_now(coord)
    assert_receive {:cleared, "galaxia:step:1", 1, [margin_m: 0]}
    assert snap1.active_step == 1
    assert snap1.active_anchor == {64, 1008, 0}
    assert snap1.last_clearance.cleared_cells == 12
    assert_receive {:floating_island_anchor, ^snap1}

    # 确认已死订阅者已摘除
    assert map_size(:sys.get_state(coord).subscribers) == 1
  end

  test "清障失败反例：绝不静默切锚点，显式停留旧位并在恢复后成功推进" do
    island = test_island()
    clock_agent = start_supervised!({Agent, fn -> @clock.epoch_us end}, id: :clock_fail)
    fail_agent = start_supervised!({Agent, fn -> true end}, id: :fail_flag)

    clear_fn = fn _world, key, _island, step, _opts ->
      if Agent.get(fail_agent, & &1) do
        {:error, :disk_io_timeout}
      else
        {:ok, %{key: key, step: step, cleared_cells: 5}}
      end
    end

    coord =
      start_supervised!(
        {WorldServer.FloatingIsland,
         island: island,
         main_world: :main_world_ref,
         clock_fn: fn -> Agent.get(clock_agent, & &1) end,
         clock_params: @clock,
         clear_fn: clear_fn,
         auto_schedule: false},
        id: :coord_fail
      )

    {:ok, _} = WorldServer.FloatingIsland.subscribe(coord)

    # 拨钟到第 1 日 06:00，此时清障失败
    Agent.update(clock_agent, fn _ -> @clock.epoch_us + @day_real_us end)

    log =
      capture_log(fn ->
        assert {:error, :disk_io_timeout, blocked} = WorldServer.FloatingIsland.sync_now(coord)
        # 严格停留在旧锚点，不推进、不伪造广播
        assert blocked.active_step == 0
        assert blocked.active_anchor == {0, 1008, 0}
        assert blocked.status == {:clearance_failed, :disk_io_timeout}
      end)

    assert log =~ "floating_island_move_blocked"
    refute_received {:floating_island_anchor, _}

    # 故障恢复后再次对齐 -> 成功清障并切换新锚点
    Agent.update(fail_agent, fn _ -> false end)
    assert {:ok, recovered} = WorldServer.FloatingIsland.sync_now(coord)
    assert recovered.active_step == 1
    assert recovered.active_anchor == {64, 1008, 0}
    assert recovered.status == :ok
    assert_receive {:floating_island_anchor, ^recovered}
  end

  test "F4: 跨世界传送信标随浮空岛实时锚点动态计距与读条，并校验目的信标毁损反例" do
    root = Path.join(System.tmp_dir!(), "ws_fi_beacon_#{System.unique_integer([:positive])}")
    main_root = Path.join(root, "main")
    island_root = Path.join(root, "galaxia")
    File.mkdir_p!(main_root)
    File.mkdir_p!(island_root)
    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)

    # 复用 voxel_region 测试目录并附加锚心石材料 88 与信标工具 21（同 BeaconWorldTest 口径）
    vr_fixtures = Path.expand("../../../voxel_region/test/fixtures", __DIR__)

    base =
      Jason.decode!(
        File.read!(
          Path.join(
            vr_fixtures,
            "combustion/b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec.json"
          )
        )
      )

    zero =
      for a <- ~w(damage damage.impact damage.impact.pick),
          do: %{"action" => a, "multiplier" => 0}

    anchor_def = %{
      "material_id" => 88,
      "display_name" => "Anchor",
      "tags" => ["material.rock"],
      "max_hp_per_macro" => 100,
      "defense" => 8,
      "density_kg_m3" => 2700,
      "beacon_anchor" => true,
      "responses" => zero
    }

    tool_def = %{
      "tool_id" => 21,
      "id" => "beacon.use",
      "action" => "beacon.use",
      "power" => 1,
      "range_macro" => 8,
      "interval_seconds" => 0.5,
      "reach_m" => 3,
      "windup_base_s" => 3,
      "windup_per_km_s" => 1
    }

    catalog_data = %{
      base
      | "materials" => base["materials"] ++ [anchor_def],
        "tools" => base["tools"] ++ [tool_def],
        "tags" => base["tags"] ++ [%{"id" => "beacon.use", "display_name" => "beacon.use"}]
    }

    catalog_path = Path.join(root, "properties.json")
    File.write!(catalog_path, Jason.encode!(catalog_data))
    env_path = Path.join(vr_fixtures, "combustion/environment-radiation.json")
    prefabs_dir = Path.join(root, "prefabs")

    # 仅使用极简空磁盘源（无需 worldgen 烘焙），在两座真实 VoxelRegion.World 上安装锚心石信标
    main_w =
      start_supervised!(
        {VoxelRegion.World,
         name: :"ws_main_w_#{System.unique_integer([:positive])}",
         source: EmptySource,
         cv: 101,
         root: main_root,
         property_catalog_path: catalog_path,
         thermal_environment_path: env_path,
         prefab_catalog_path: prefabs_dir,
         beacons_all_attuned: true},
        id: :ws_main_w
      )

    island_w =
      start_supervised!(
        {VoxelRegion.World,
         name: :"ws_island_w_#{System.unique_integer([:positive])}",
         source: EmptySource,
         cv: 202,
         root: island_root,
         property_catalog_path: catalog_path,
         thermal_environment_path: env_path,
         prefab_catalog_path: prefabs_dir,
         beacons_all_attuned: true},
        id: :ws_island_w
      )

    anchor_mat = 88

    # 主世界原点 (0, 8, 0) 安装信标 "main_gate"；浮空岛原点 (0, 0, 0) 安装信标 "galaxia_citadel"
    assert {:ok, _} = VoxelRegion.World.apply_edits(main_w, [{{0, 8, 0}, anchor_mat}])
    assert {:ok, _} = VoxelRegion.World.apply_edits(island_w, [{{0, 0, 0}, anchor_mat}])

    assert {:ok, _} =
             VoxelRegion.World.beacon_install(main_w, "k_main", %{
               id: "main_gate",
               name: "大陆南门",
               core: {0, 8 * 8, 0},
               landing: {1.5, 9.0, 0.5}
             })

    assert {:ok, _} =
             VoxelRegion.World.beacon_install(island_w, "k_island", %{
               id: "galaxia_citadel",
               name: "星环主城",
               core: {0, 0, 0},
               landing: {2.5, 1.0, 0.5}
             })

    # 路径：步 0 停在正上方 {0, 3008, 0}（距主信标 ~3000 m）；步 1 移动到 {4000, 3008, 0}（距主信标 ~5000 m）
    {:ok, island} =
      FloatingIsland.new(%{
        id: "galaxia",
        waypoints: [{0, 3008, 0}, {4000, 3008, 0}],
        mode: :loop,
        start_day: 1,
        move_minute_of_day: 360,
        interval_days: 1,
        envelope: %{shape: :cylinder, radius_m: 2500, min_y: -640, max_y: 384}
      })

    clock_agent = start_supervised!({Agent, fn -> @clock.epoch_us end}, id: :clock_beacon)

    coord =
      start_supervised!(
        {WorldServer.FloatingIsland,
         island: island,
         main_world: main_w,
         island_world: island_w,
         clock_fn: fn -> Agent.get(clock_agent, & &1) end,
         clock_params: @clock,
         clear_fn: fn _w, k, _i, s, _o -> {:ok, %{key: k, step: s, cleared_cells: 0}} end,
         auto_schedule: false},
        id: :coord_beacon
      )

    # 1. 合并目录包含两域信标，且浮空岛信标携带按当前锚点换算的实时世界坐标
    dir = WorldServer.FloatingIsland.beacon_directory(coord, 501)
    assert length(dir) == 2
    island_entry = Enum.find(dir, &(&1.id == "galaxia_citadel"))
    assert island_entry.world_id == "galaxia"
    {_, wy, _} = island_entry.world_core_m
    assert_in_delta wy, 3008.0625, 0.01

    # 2. 步 0 出发校验：垂直 3 km 距离
    actor = %{cid: 501, position: {0.5, 8.5, 0.5}}

    assert {:ok, prep0} =
             WorldServer.FloatingIsland.prepare_cross_world_beacon(coord, actor, %{
               from_world: "main",
               from: "main_gate",
               to_world: "galaxia",
               to: "galaxia_citadel"
             })

    assert_in_delta prep0.distance_m, 3000.0, 0.5
    assert prep0.anchor == {0, 3008, 0}

    # 3. 浮空岛换泊到步 1 ({4000, 3008, 0}) 后，同一对信标实时距离自动变为 ~5000 m，读条更长
    Agent.update(clock_agent, fn _ -> @clock.epoch_us + @day_real_us end)
    assert {:ok, %{active_step: 1}} = WorldServer.FloatingIsland.sync_now(coord)

    assert {:ok, prep1} =
             WorldServer.FloatingIsland.prepare_cross_world_beacon(coord, actor, %{
               from_world: "main",
               from: "main_gate",
               to_world: "galaxia",
               to: "galaxia_citadel"
             })

    assert_in_delta prep1.distance_m, 5000.0, 0.5
    assert prep1.windup_s > prep0.windup_s
    assert prep1.anchor == {4000, 3008, 0}

    # 4. 读条结束提交返回浮空岛目标世界与落点
    assert {:ok, %{world_id: "galaxia", landing: {2.5, 1.0, 0.5}, anchor: {4000, 3008, 0}}} =
             WorldServer.FloatingIsland.commit_cross_world_beacon(coord, actor, %{
               to_world: "galaxia",
               to: "galaxia_citadel"
             })

    # 5. 目的锚心石被破坏后提交显式拒绝 :beacon_lost
    assert {:ok, _} = VoxelRegion.World.apply_edits(island_w, [{{0, 0, 0}, 0}])

    assert {:error, :beacon_lost} =
             WorldServer.FloatingIsland.commit_cross_world_beacon(coord, actor, %{
               to_world: "galaxia",
               to: "galaxia_citadel"
             })

    # 6. 岛缘坠落切域经实时锚点换算到主世界坐标 {4000 + 100, 3008 - 680, 0}
    assert {:transfer, %{to_world: "main", position: fall_pos, reason: :island_fall_off}} =
             WorldServer.FloatingIsland.evaluate_transition(
               coord,
               "galaxia",
               {100.0, -680.0, 0.0},
               {0.0, -30.0, 0.0}
             )

    assert fall_pos == {4100.0, 2328.0, 0.0}
  end
end
