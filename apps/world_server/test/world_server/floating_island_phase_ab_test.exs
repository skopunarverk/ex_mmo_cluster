defmodule WorldServer.FloatingIslandPhaseABTest do
  @moduledoc """
  Phase A & B 端到端服务端闭环集成测试：
  1. 双域碰撞快照合并（`FloatingIslandSeam.merge_with_island_snapshot/3`）：16 m chunk 偏移并集 + 64 m L0 region 无损重标；
  2. 跨世界传送信标 `0x87` 线目录合并与前缀解析（`"galaxia:<id>"` 与实时 `world_core_m`）；
  3. Phase B 定时/强制换泊闭环：`force_step/2` 清障新航道高塔、完整保留旧锚点直达大桥为“历史断桥”、
     广播 `{:floating_island_anchor, snap}`、岛上玩家随岛平移（`FloatingIslandBridge.on_anchor_update`）、
     且跨世界信标按新锚点自动重算三维距离与读条秒数。
  """
  use ExUnit.Case, async: false

  alias MmoContracts.FloatingIsland
  alias MmoContracts.Voxel.{CanonicalSnapshot, ChunkOccupancy, Codec, Payload}
  alias SceneServer.Movement.FloatingIslandBridge
  alias VoxelRegion.{FloatingIslandSeam, World}

  defmodule InlineAirSource do
    def open(opts), do: {:ok, %{cv: Keyword.fetch!(opts, :cv), dir: Keyword.fetch!(opts, :root)}}
    def content_version(s), do: s.cv
    def world_dir(s), do: s.dir
    def ensure(_s, _l, _r), do: :ok
    def generated(_s), do: 0

    def read(s, level, region) do
      p = %Payload{level: level, region: region, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)}
      bytes = Payload.encode(p, %{}, 0, s.cv)
      {:ok, header} = Codec.decode_payload_header(bytes)
      {:ok, bytes, header}
    end
  end

  defp tmp_dir(tag) do
    dir = Path.join(System.tmp_dir!(), "fi_phase_ab_#{tag}_#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp start_test_world(root, cv, tag, opts \\ []) do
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
    File.mkdir_p!(prefabs_dir)

    start_supervised!(
      {World,
       name: :"fi_ab_w_#{tag}_#{System.unique_integer([:positive])}",
       source: InlineAirSource,
       cv: cv,
       root: root,
       property_catalog_path: catalog_path,
       thermal_environment_path: env_path,
       prefab_catalog_path: prefabs_dir,
       beacons_all_attuned: Keyword.get(opts, :beacons_all_attuned, true)},
      id: {tag, System.unique_integer([:positive])}
    )
  end

  defp material_at(world, cell) do
    world
    |> World.material_snapshot([], [cell])
    |> Map.fetch!(:probe_occupancy)
    |> hd()
    |> Map.fetch!(:material)
  end

  test "Phase A: merge_with_island_snapshot 合并 16m chunk 并无损重标 64m region 载荷头" do
    empty_cells = :binary.copy(<<0>>, 4096)
    solid_cells = :binary.copy(<<1>>, 4096)
    anchor = {0, 3008, 0}
    main_r = {0, 47, 0}
    local_r = {0, 0, 0}

    main_p = %Payload{
      level: 0,
      region: main_r,
      cells: :binary.copy(<<0::16-little>>, 66 * 66 * 66)
    }

    island_p = %Payload{
      level: 0,
      region: local_r,
      cells: :binary.copy(<<10::16-little>>, 66 * 66 * 66)
    }

    main_snap = %CanonicalSnapshot{
      content_version: 9001,
      transaction_seq: 42,
      l0_min: {0, 47, 0},
      l0_max_exclusive: {1, 48, 1},
      regions: [{main_r, Payload.encode(main_p, %{}, 42, 9001)}],
      chunks: [
        %ChunkOccupancy{
          coord: {0, 188, 0},
          n: 16,
          scale_m: 1,
          origin_m: {0, 3008, 0},
          cells: empty_cells
        }
      ]
    }

    island_snap = %CanonicalSnapshot{
      content_version: 7777,
      transaction_seq: 1043,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      regions: [{local_r, Payload.encode(island_p, %{}, 1043, 7777)}],
      chunks: [
        %ChunkOccupancy{
          coord: {0, 0, 0},
          n: 16,
          scale_m: 1,
          origin_m: {0, 0, 0},
          cells: solid_cells
        }
      ]
    }

    merged = FloatingIslandSeam.merge_with_island_snapshot(main_snap, island_snap, anchor)

    assert [%ChunkOccupancy{coord: {0, 188, 0}, origin_m: {0, 3008, 0}, cells: ^solid_cells}] =
             merged.chunks

    assert [{^main_r, restamped_bytes}] = merged.regions
    assert {:ok, hdr} = Codec.decode_payload_header(restamped_bytes)
    assert hdr.region == main_r
    assert hdr.seq == 42
    assert hdr.content_version == 9001
    assert {:ok, %Payload{cells: cells}} = Payload.decode(restamped_bytes)
    assert :binary.decode_unsigned(binary_part(cells, 0, 2), :little) == 10
  end

  test "Phase B: 换泊清障拆除新航道高塔、保留旧锚点历史断桥、广播新锚点并随岛平移与重算信标读条" do
    main_w = start_test_world(tmp_dir("main"), 101, :main)
    island_w = start_test_world(tmp_dir("island"), 202, :island)

    {:ok, island} =
      FloatingIsland.new(%{
        id: "galaxia",
        waypoints: [{0, 3008, 0}, {1600, 3008, 0}],
        start_day: 1,
        move_minute_of_day: 360,
        interval_days: 7,
        envelope: %{shape: :cylinder, radius_m: 128, min_y: -64, max_y: 128}
      })

    # 1. 旧锚点（step 0）旁大陆直达桥（位于 step 1 包络外，换泊后须保留为“历史断桥”）
    bridge_cells = for y <- 2940..2945, do: {{0, y, -140}, 10}

    # 2. 新锚点（step 1 = {1600, 3008, 0}）航道内阻碍高塔（换泊前须被 AirwayClearance 拆除）
    tower_cells = for y <- 2990..2998, do: {{1600, y, 0}, 11}
    assert {:ok, _} = World.apply_edits(main_w, :operator, bridge_cells ++ tower_cells)

    # 3. 安装主世界信标与浮空岛帕尔明信标（anchor_mat = 88）
    assert {:ok, _} = World.apply_edits(main_w, [{{0, 65, 0}, 88}])
    assert {:ok, _} = World.apply_edits(island_w, [{{0, 31, -66}, 88}])

    assert {:ok, _} =
             World.beacon_install(main_w, "install_main_sq", %{
               id: "qinglan_square",
               name: "青岚广场",
               core: {0, 65 * 8, 0},
               landing: {0.5, 66.0, 2.5}
             })

    assert {:ok, _} =
             World.beacon_install(island_w, "install_palmin_cat", %{
               id: "palmin_cathedral",
               name: "帕尔明星环大教堂",
               core: {0, 31 * 8, -66 * 8},
               landing: {0.5, 32.0, -64.5}
             })

    clock = %{epoch_us: 1_792_972_800_000_000, game0: 6 * 60 * 60_000_000, day_duration_s: 4_200}

    coord =
      start_supervised!(
        {WorldServer.FloatingIsland,
         island: island,
         main_world: main_w,
         island_world: island_w,
         clock_fn: fn -> clock.epoch_us end,
         clock_params: clock,
         auto_schedule: false},
        id: :coord_phase_ab
      )

    bridge = FloatingIslandBridge.attach(floating_island: coord)
    assert bridge.snap.active_anchor == {0, 3008, 0}

    dir0 = WorldServer.FloatingIsland.merged_wire_beacon_directory(coord, 1)

    assert Enum.any?(dir0, fn e ->
             e.id == "qinglan_square" and abs(elem(e.core, 1) - 65.0625) < 0.01
           end)

    assert Enum.any?(dir0, fn e ->
             e.id == "galaxia:palmin_cathedral" and abs(elem(e.core, 1) - 3039.0625) < 0.01
           end)

    {:ok, prep0} =
      WorldServer.FloatingIsland.prepare_cross_world_beacon(
        coord,
        %{cid: 1, position: {0.5, 65.5, 0.5}},
        %{from_world: "main", from: "qinglan_square", to_world: "galaxia", to: "palmin_cathedral"}
      )

    # 4. 触发 Phase B 真实换泊（step 0 -> step 1 @ {1600, 3008, 0}）
    assert {:ok, snap1} = WorldServer.FloatingIsland.force_step(coord, 1)
    assert snap1.active_step == 1
    assert snap1.active_anchor == {1600, 3008, 0}
    assert snap1.last_clearance.cleared_cells == length(tower_cells)

    # 5. 新航道高塔已清为空气，旧锚点直达大桥完整保留为“历史断桥”！
    for {{x, y, z}, _} <- tower_cells do
      assert material_at(main_w, {x, y, z}) == 0
    end

    for {{x, y, z}, mat} <- bridge_cells do
      assert material_at(main_w, {x, y, z}) == mat
    end

    # 6. 订阅收到实时锚点推送；岛上玩家随岛平移，主世界玩家原地不动
    assert_receive {:floating_island_anchor, ^snap1}, 1_000

    {_b_island, {:ride, {1600.5, 3039.0, -64.5}}} =
      FloatingIslandBridge.on_anchor_update(bridge, snap1, {0.5, 3039.0, -64.5})

    {_b_main, :stay} =
      FloatingIslandBridge.on_anchor_update(bridge, snap1, {0.5, 65.5, 0.5})

    # 7. 换泊后信标目录坐标与读条秒数随实时距离动态增长
    dir1 = WorldServer.FloatingIsland.merged_wire_beacon_directory(coord, 1)

    assert Enum.any?(dir1, fn e ->
             e.id == "galaxia:palmin_cathedral" and abs(elem(e.core, 0) - 1600.0625) < 0.01 and
               abs(elem(e.core, 1) - 3039.0625) < 0.01
           end)

    {:ok, prep1} =
      WorldServer.FloatingIsland.prepare_cross_world_beacon(
        coord,
        %{cid: 1, position: {0.5, 65.5, 0.5}},
        %{from_world: "main", from: "qinglan_square", to_world: "galaxia", to: "palmin_cathedral"}
      )

    assert prep1.distance_m > prep0.distance_m + 350.0
    assert prep1.windup_s > prep0.windup_s
  end

  test "Phase A 回归：FloatingIslandSeam 跨分辨率合并宏格空域 (n=16) 与预制体微格 (n=128) chunk" do
    alias MmoContracts.Voxel.ChunkOccupancy

    main_air = %ChunkOccupancy{
      coord: {0, 188, -11},
      n: 16,
      scale_m: 1.0,
      origin_m: {0.0, 3008.0, -176.0},
      cells: :binary.copy(<<0>>, 16 * 16 * 16)
    }

    island_micro = %ChunkOccupancy{
      coord: {0, 0, -11},
      n: 128,
      scale_m: 0.125,
      origin_m: {0.0, 0.0, -176.0},
      cells: :binary.copy(<<1>>, 128 * 128 * 128)
    }

    [merged] = FloatingIslandSeam.merge_seam_chunks([main_air], [island_micro], {0, 188, 0})
    assert merged.coord == {0, 188, -11}
    assert merged.n == 128
    assert merged.scale_m == 0.125
    assert merged.origin_m == {0.0, 3008.0, -176.0}
    assert byte_size(merged.cells) == 128 * 128 * 128
  end

  test "青岚上线收口：:global 跨节点发现协调器且 public_beacons (skybridge_gate) 免调谐登岛，其余岛信标仍需到场调谐" do
    main_w = start_test_world(tmp_dir("ql_main"), 7_701, :ql_main, beacons_all_attuned: false)

    island_w =
      start_test_world(tmp_dir("ql_island"), 7_702, :ql_island, beacons_all_attuned: false)

    {:ok, island} =
      FloatingIsland.galaxia_default(%{
        waypoints: [{0, 3008, 0}, {1600, 3008, 0}],
        interval_days: 7
      })

    assert {:ok, _} = World.apply_edits(main_w, [{{0, 65, 0}, 88}])
    assert {:ok, _} = World.apply_edits(island_w, [{{0, 31, -66}, 88}, {{74, -36, -1860}, 88}])

    assert {:ok, _} =
             World.beacon_install(main_w, "install_ql_sq", %{
               id: "qinglan_square",
               name: "青岚广场",
               core: {0, 65 * 8, 0},
               landing: {0.5, 66.0, 2.5}
             })

    assert {:ok, _} =
             World.beacon_install(island_w, "install_ql_cat", %{
               id: "palmin_cathedral",
               name: "帕尔明星环大教堂",
               core: {0, 31 * 8, -66 * 8},
               landing: {0.5, 32.0, -64.5}
             })

    assert {:ok, _} =
             World.beacon_install(island_w, "install_ql_sky", %{
               id: "skybridge_gate",
               name: "云海天桥门港",
               core: {74 * 8, -36 * 8, -1860 * 8},
               landing: {74.5, -35.0, -1858.5}
             })

    # 仅注册 :global（不注册本节点名），模拟青岚 scene-2 peer 节点跨节点寻址场景
    coord =
      start_supervised!(
        {WorldServer.FloatingIsland,
         register_global: WorldServer.FloatingIsland.default_name(),
         island: island,
         main_world: main_w,
         island_world: island_w,
         public_beacons: ["skybridge_gate"],
         auto_schedule: false},
        id: :coord_qinglan_global
      )

    on_exit(fn -> :global.unregister_name(WorldServer.FloatingIsland.default_name()) end)

    assert Process.whereis(WorldServer.FloatingIsland.default_name()) == nil
    assert WorldServer.FloatingIsland.active() == coord

    # peer Scene 无参 attach() 走 :global 发现，且路由句柄均为集群可直达的 PID
    bridge = FloatingIslandBridge.attach()
    assert bridge != nil
    assert bridge.coordinator == coord
    assert is_pid(bridge.routing.main_world)
    assert is_pid(bridge.routing.island_world)
    assert MapSet.member?(bridge.routing.public_beacons, "skybridge_gate")

    # 未调谐的新角色（cid = 777）：skybridge_gate 自动 attuned: true，palmin_cathedral 仍为 false
    dir = WorldServer.FloatingIsland.merged_wire_beacon_directory(coord, 777)
    sky_entry = Enum.find(dir, &(&1.id == "galaxia:skybridge_gate"))
    cat_entry = Enum.find(dir, &(&1.id == "galaxia:palmin_cathedral"))
    assert sky_entry.attuned == true
    assert cat_entry.attuned == false

    actor = %{cid: 777, position: {0.5, 65.5, 0.5}}

    # 1. 公共登岛入口：未调谐也可通过协调器与 FloatingIslandBridge 异步出发校验
    assert {:ok, %{windup_s: w}} =
             WorldServer.FloatingIsland.prepare_cross_world_beacon(
               coord,
               actor,
               %{
                 from_world: "main",
                 from: "qinglan_square",
                 to_world: "galaxia",
                 to: "skybridge_gate"
               }
             )

    assert w > 3.0

    key_ok = make_ref()

    FloatingIslandBridge.prepare_beacon_async(
      bridge,
      key_ok,
      actor,
      %{from: "qinglan_square", to: "galaxia:skybridge_gate"}
    )

    assert_receive {:beacon_prepared, ^key_ok, {:ok, windup_bridge}}, 2_000
    assert abs(windup_bridge - w) < 0.01

    # 2. 非公共岛信标：未调谐被显式拒绝（:not_attuned）
    assert {:error, :not_attuned} =
             WorldServer.FloatingIsland.prepare_cross_world_beacon(
               coord,
               actor,
               %{
                 from_world: "main",
                 from: "qinglan_square",
                 to_world: "galaxia",
                 to: "palmin_cathedral"
               }
             )

    key_deny = make_ref()

    FloatingIslandBridge.prepare_beacon_async(
      bridge,
      key_deny,
      actor,
      %{from: "qinglan_square", to: "galaxia:palmin_cathedral"}
    )

    assert_receive {:beacon_prepared, ^key_deny, {:error, :not_attuned}}, 2_000

    # 3. Hello 63 大地图无源信标远程出发（from: ""）：玩家远离任意信标，仍可经公共信标登岛并按玩家主世界位置计距
    far_actor = %{cid: 777, position: {1000.0, 65.5, 0.0}}

    assert FloatingIslandBridge.cross_world_beacon?(bridge, %{
             from: "",
             to: "galaxia:skybridge_gate"
           })

    key_map_ok = make_ref()

    FloatingIslandBridge.prepare_beacon_async(
      bridge,
      key_map_ok,
      far_actor,
      %{from: "", to: "galaxia:skybridge_gate"}
    )

    assert_receive {:beacon_prepared, ^key_map_ok, {:ok, windup_map}}, 2_000

    # 手算：按协调器当前实时锚点 {ax, ay, az}，skybridge_gate 局部核心 = (74.0625, -35.9375, -1859.9375)
    # 主世界核心 = (ax + 74.0625, ay - 35.9375, az - 1859.9375)，到 far_actor (1000.0, 65.5, 0.0) 的欧氏距离：
    {ax, ay, az} = bridge.snap.active_anchor
    dx = 1000.0 - (ax + 74.0625)
    dy = 65.5 - (ay - 35.9375)
    dz = 0.0 - (az - 1859.9375)
    expected_windup = 3.0 + 1.0 * (:math.sqrt(dx * dx + dy * dy + dz * dz) / 1000.0)
    assert_in_delta windup_map, expected_windup, 1.0e-6

    key_map_commit = make_ref()

    FloatingIslandBridge.commit_beacon_async(
      bridge,
      key_map_commit,
      far_actor,
      %{from: "", to: "galaxia:skybridge_gate"}
    )

    expected_landing = {ax + 74.5, ay - 35.0, az - 1858.5}
    assert_receive {:beacon_committed, ^key_map_commit, {:ok, ^expected_landing}}, 2_000

    # 非公共岛信标走无源信标出发同样须已调谐，未调谐显式拒绝 :not_attuned
    key_map_deny = make_ref()

    FloatingIslandBridge.prepare_beacon_async(
      bridge,
      key_map_deny,
      far_actor,
      %{from: "", to: "galaxia:palmin_cathedral"}
    )

    assert_receive {:beacon_prepared, ^key_map_deny, {:error, :not_attuned}}, 2_000
  end
end
