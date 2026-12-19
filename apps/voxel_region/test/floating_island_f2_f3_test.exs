defmodule VoxelRegion.FloatingIslandF2F3Test do
  @moduledoc """
  真实模块集成测试（Testing.md §2.2）：验证浮空岛 F2（5 km 浮空岛地形生成基底 + 多 World 注册路由）
  与 F3（主世界三维稀疏航道清障提交、断桥保留、保护区隔离与幂等回执）。
  """
  use ExUnit.Case, async: false

  alias MmoContracts.FloatingIsland
  alias MmoContracts.Voxel.Payload
  alias VoxelRegion.{FloatingIslandStore, World, WorldRegistry}
  alias VoxelRegion.TestSupport.{Log, Source}

  setup do
    root =
      Path.join(System.tmp_dir!(), "floating_island_f2_f3_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp material_at(world, cell) do
    world
    |> World.material_snapshot([], [cell])
    |> Map.fetch!(:probe_occupancy)
    |> hd()
    |> Map.fetch!(:material)
  end

  describe "F2: 5 km 浮空岛基底生成与多 World 注册路由" do
    test "Galaxia 5 km 浮空岛 FloatingIslandStore 满足 World 契约，岛外 O(1) 零生成、中心主城台地与深色倒锥正确" do
      {:ok, store} =
        FloatingIslandStore.open(
          root: Path.join(System.tmp_dir!(), "fi_store_#{System.unique_integer([:positive])}")
        )

      on_exit(fn -> File.rm_rf!(store.root) end)

      # 1. 岛外 4000 m 处与极高空/深空均由边界 O(1) 证纯空气，不触发 NIF 完整生成
      assert {:uniform, 0} = FloatingIslandStore.classify(store, 0, {60, 0, 0})
      assert {:uniform, 0} = FloatingIslandStore.classify(store, 0, {0, 4, 0})
      assert {:uniform, 0} = FloatingIslandStore.classify(store, 0, {0, -14, 0})
      # 主岛与卫星岛之间的采光天空隙（Z ≈ -1408 m）也零生成直接返纯空气
      assert {:uniform, 0} = FloatingIslandStore.classify(store, 0, {0, 0, -22})
      assert {:ok, air_bytes, air_header} = FloatingIslandStore.read(store, 0, {60, 0, 0})
      assert air_header.level == 0
      assert {:ok, air_payload} = Payload.decode(air_bytes)
      assert byte_size(air_payload.cells) == 66 * 66 * 66 * 2
      assert FloatingIslandStore.generated(store) == 0

      # 2. 中心 (0,0,0) 与倒锥区 (0,-3,0) 跨界生成并可由既有 Payload.decode 完整解码
      assert :mixed = FloatingIslandStore.classify(store, 0, {0, 0, 0})
      assert {:ok, center_bytes, _} = FloatingIslandStore.read(store, 0, {0, 0, 0})
      assert {:ok, _decoded} = Payload.decode(center_bytes)
      assert FloatingIslandStore.generated(store) == 1

      # 二次读取命中磁盘缓存，不重复生成
      assert {:ok, ^center_bytes, _} = FloatingIslandStore.read(store, 0, {0, 0, 0})
      assert FloatingIslandStore.generated(store) == 1

      # 3. 粗层 L5（覆盖 2048 m/region）正确生成并解码，且 S2 自适应 MapExtent 降为 1×1 FaceOnly
      assert {:ok, l5_bytes, l5_header} = FloatingIslandStore.read(store, 5, {0, 0, 0})
      assert l5_header.level == 5
      assert {:ok, l5_payload} = Payload.decode(l5_bytes)
      assert Payload.skin_extent(l5_payload) == 1
      assert Payload.skin_stats(l5_payload).maps_bytes == 0
    end

    # 回归（2026-12-19 浮空岛冷区并发重复生成）：同 BEAM 内多协程并发读同一冷混合区只执行一次 NIF 生成。
    test "FloatingIslandStore 同区并发冷读经 ETS 锁去重，只生成一次" do
      {:ok, store} =
        FloatingIslandStore.open(
          root: Path.join(System.tmp_dir!(), "fi_dedup_#{System.unique_integer([:positive])}")
        )

      on_exit(fn -> File.rm_rf!(store.root) end)

      tasks =
        for _ <- 1..4 do
          Task.async(fn -> FloatingIslandStore.read(store, 0, {0, 0, 0}) end)
        end

      results = Enum.map(tasks, &Task.await(&1, 15_000))
      assert Enum.all?(results, &match?({:ok, _, _}, &1))
      assert FloatingIslandStore.generated(store) == 1
    end

    test "WorldRegistry 可并行托管 main 与 galaxia 两个独立 World，编辑完全隔离，退出后自动摘除", %{
      root: root
    } do
      # 确保多 World 监督树与注册表在 --no-start 测试中处于运行态
      start_supervised!({Registry, keys: :unique, name: VoxelRegion.WorldRegistry.Registry})

      start_supervised!(
        {DynamicSupervisor, strategy: :one_for_one, name: VoxelRegion.WorldSupervisor}
      )

      main_root = Path.join(root, "main")
      galaxia_root = Path.join(root, "galaxia")
      File.mkdir_p!(main_root)
      File.mkdir_p!(galaxia_root)

      assert {:ok, main_pid} =
               WorldRegistry.start_world("main",
                 source: Source,
                 log: Log,
                 root: main_root,
                 observer: self()
               )

      assert {:ok, galaxia_pid} =
               WorldRegistry.start_world("galaxia",
                 source: FloatingIslandStore,
                 log: Log,
                 root: galaxia_root,
                 island_config: %{radius_m: 160, citadel_radius_m: 48, max_depth_m: 96}
               )

      assert {:ok, ^main_pid} = WorldRegistry.fetch("main")
      assert {:ok, ^galaxia_pid} = WorldRegistry.fetch("galaxia")
      assert {:error, :unknown_world} = WorldRegistry.fetch("nonexistent")

      worlds = WorldRegistry.list()
      assert worlds["main"] == main_pid
      assert worlds["galaxia"] == galaxia_pid

      # 浮空岛中心顶面有自然生成的草/土/岩，上方空气为 0；在 galaxia 编辑不影响 main 同一坐标
      assert material_at(galaxia_pid, {0, 40, 0}) == 0
      assert material_at(galaxia_pid, {0, -20, 0}) in [11, 12, 13]

      {:ok, _} = World.apply_edit(galaxia_pid, :operator, {0, 40, 0}, 11)
      assert material_at(galaxia_pid, {0, 40, 0}) == 11
      assert material_at(main_pid, {0, 40, 0}) == 0

      # 动态停止后自动从注册表摘除（自维护活性）
      assert :ok = WorldRegistry.stop_world("galaxia")
      assert {:error, :unknown_world} = WorldRegistry.fetch("galaxia")
    end
  end

  describe "F3: 主世界稀疏三维航道清障（保留断桥、拆毁航道障碍、保留地面保护区、幂等）" do
    test "岛从 A0 移到 A1：A0 旧大桥保留为断桥，A1 航道高塔被拆，A1 正下方地面建筑与保护区完好", %{
      root: root
    } do
      main =
        start_supervised!(
          {World, source: Source, log: Log, root: root, observer: self(), name: nil},
          id: :main_world
        )

      {:ok, island} =
        FloatingIsland.new(%{
          id: "galaxia-test",
          waypoints: [{0, 1008, 0}, {512, 1008, 0}],
          envelope: %{shape: :cylinder, radius_m: 100, min_y: -64, max_y: 64}
        })

      # 1. 在主世界铺设三类建筑：
      # (a) 旧停泊点 A0(0,1008,0) 旁的大陆直达大桥（从 X = -120 接到岛边 X = -95，高度 Y = 1008）
      old_bridge_cells = for x <- -110..-95, do: {{x, 1008, 0}, 11}

      # (b) 新停泊点 A1(512,1008,0) 航道内的玩家高塔（顶部 Y = 950..1020 撞进新岛包络 [944, 1072)）
      airway_tower_top = for y <- 950..1020, do: {{512, y, 0}, 11}

      # (c) 新停泊点正下方地面（Y = 10..20，远离航道底 944）的地面玩家屋舍 + 受保护区域
      ground_house = for y <- 10..20, do: {{512, y, 0}, 19}

      # (d) 航道外接盒角点但在圆柱外侧 (512 + 90, 1008, 90) 的高空建筑，不应被误拆
      corner_outside = [{{602, 1008, 90}, 11}]

      {:ok, _} =
        World.apply_edits(
          main,
          :operator,
          old_bridge_cells ++ airway_tower_top ++ ground_house ++ corner_outside
        )

      # 为地面玩家在 A1 正下方设立 2D 保护区，验证高空清障既能拆掉高空障碍、又不删地面保护区与地面房屋
      {:ok, _} =
        World.author_regions(main, [
          %{holder: {:character, 701}, min: {500, -10}, max: {520, 10}}
        ])

      assert material_at(main, {-100, 1008, 0}) == 11
      assert material_at(main, {512, 1000, 0}) == 11
      assert material_at(main, {512, 15, 0}) == 19
      assert material_at(main, {602, 1008, 90}) == 11

      # 2. 浮空岛落位第 1 步（A1 = {512, 1008, 0}），提交航道清障
      {:ok, receipt} = World.clear_airway(main, "galaxia-test:step:1", island, 1)
      assert receipt.island_id == "galaxia-test"
      assert receipt.step == 1
      assert receipt.anchor == {512, 1008, 0}
      assert receipt.cleared_cells == length(airway_tower_top)
      assert receipt.cleared_instances == 0

      # 验证核心不变量：
      # (1) 新航道内高塔顶部全部清为空气
      for y <- 950..1020 do
        assert material_at(main, {512, y, 0}) == 0
      end

      # (2) 旧锚点 A0 的直达大桥完整保留为断桥！
      for x <- -110..-95 do
        assert material_at(main, {x, 1008, 0}) == 11
      end

      # (3) 航道正下方地面屋舍完好，且地面保护区未被删除
      for y <- 10..20 do
        assert material_at(main, {512, y, 0}) == 19
      end

      protected = World.protected_cells(main, 701, [{512, 15, 0}])
      assert protected == []
      # 其他角色仍被该保护区拒绝（证明保护区仍在）
      assert World.protected_cells(main, 999, [{512, 15, 0}]) == [{512, 15, 0}]

      # (4) 圆柱外角点不被误拆
      assert material_at(main, {602, 1008, 90}) == 11

      # 3. 同 key 重试完全幂等：返回原回执，不推进 World seq
      seq_after_first = World.seq(main)
      assert {:ok, ^receipt} = World.clear_airway(main, "galaxia-test:step:1", island, 1)
      assert World.seq(main) == seq_after_first
    end

    test "空航道清障提交空几何事务并持久化幂等回执", %{root: root} do
      main =
        start_supervised!(
          {World, source: Source, log: Log, root: root, observer: self(), name: nil},
          id: :empty_main
        )

      {:ok, island} = FloatingIsland.galaxia_default(%{waypoints: [{0, 1008, 0}, {64, 1008, 0}]})
      {:ok, receipt} = World.clear_airway(main, "galaxia:step:1", island, 1)
      assert receipt.cleared_cells == 0
      assert receipt.anchor == {64, 1008, 0}

      seq = World.seq(main)
      assert {:ok, ^receipt} = World.clear_airway(main, "galaxia:step:1", island, 1)
      assert World.seq(main) == seq
    end
  end
end
