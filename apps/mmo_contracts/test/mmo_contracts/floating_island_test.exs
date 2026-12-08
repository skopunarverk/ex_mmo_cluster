defmodule MmoContracts.FloatingIslandTest do
  @moduledoc """
  算法契约测试（Testing.md §2.1）：`MmoContracts.FloatingIsland` 路径点对齐、世界钟步进、
  双域坐标互换、断桥保留与航道障碍拆除判定。纯函数单测，不启动 DB、World 或网络。
  """
  use ExUnit.Case, async: true

  alias MmoContracts.FloatingIsland

  # 复用固定时钟参数做独立手算验证（epoch 处 game_us = 6h = 第 0 日 06:00，现实 70 分钟 = 1 游戏日）。
  @clock %{epoch_us: 1_792_972_800_000_000, game0: 6 * 60 * 60_000_000, day_duration_s: 4_200}
  @day_real_us 4_200 * 1_000_000

  describe "信任边界校验与默认 Galaxia 尺度" do
    test "galaxia_default 符合 5 km 群岛跨度、3008 m (~3 km) 离地、16 m 对齐口径" do
      assert {:ok, island} = FloatingIsland.galaxia_default()
      assert island.id == "galaxia"
      assert island.alignment_m == 16
      assert island.envelope.shape == :cylinder
      assert island.envelope.radius_m == 2_500
      assert island.envelope.min_y == -640
      assert [{0, 3_008, 0}] = island.waypoints
      assert FloatingIsland.aligned?(hd(island.waypoints), 16)
    end

    test "拒绝非 16 m 对齐路径点、空路径点、非法调度与非法包络" do
      base = %{
        id: "galaxia",
        waypoints: [{0, 1008, 0}, {64, 1008, 0}],
        envelope: %{shape: :cylinder, radius_m: 2500, min_y: -256, max_y: 384}
      }

      assert {:ok, _} = FloatingIsland.new(base)

      assert {:error, :unaligned_waypoint} =
               FloatingIsland.new(%{base | waypoints: [{10, 1008, 0}]})

      assert {:error, :unaligned_waypoint} =
               FloatingIsland.new(%{base | waypoints: [{0, 1000, 0}]})

      assert {:error, :empty_waypoints} = FloatingIsland.new(%{base | waypoints: []})
      assert {:error, :invalid_id} = FloatingIsland.new(%{base | id: ""})
      assert {:error, :invalid_mode} = FloatingIsland.new(Map.put(base, :mode, :random))
      assert {:error, :invalid_schedule} = FloatingIsland.new(Map.put(base, :interval_days, 0))

      assert {:error, :invalid_schedule} =
               FloatingIsland.new(Map.put(base, :move_minute_of_day, 1440))

      assert {:error, :invalid_envelope} =
               FloatingIsland.new(%{
                 base
                 | envelope: %{shape: :cylinder, radius_m: 0, min_y: -10, max_y: 10}
               })

      assert {:error, :invalid_envelope} =
               FloatingIsland.new(%{
                 base
                 | envelope: %{shape: :cylinder, radius_m: 100, min_y: 10, max_y: 10}
               })
    end

    test "expand_linear_waypoints 按对齐步长展开每步移位路径" do
      assert {:ok, points} =
               FloatingIsland.expand_linear_waypoints({0, 1008, 0}, {64, 1008, -32},
                 alignment_m: 16,
                 step_m: 32
               )

      assert points == [{0, 1008, 0}, {32, 1008, -16}, {64, 1008, -32}]
      assert Enum.all?(points, &FloatingIsland.aligned?(&1, 16))

      assert {:error, :invalid_step_m} =
               FloatingIsland.expand_linear_waypoints({0, 1008, 0}, {64, 1008, 0},
                 alignment_m: 16,
                 step_m: 10
               )
    end
  end

  describe "复用 WorldTime 的确定性定时步进" do
    test "loop 与 ping_pong 模式按昼夜日和日内换泊分钟精确推进" do
      {:ok, loop_island} =
        FloatingIsland.new(%{
          id: "galaxia",
          waypoints: [{0, 1008, 0}, {64, 1008, 0}, {128, 1008, 64}],
          mode: :loop,
          start_day: 1,
          move_minute_of_day: 360,
          interval_days: 1,
          envelope: %{shape: :cylinder, radius_m: 2500, min_y: -256, max_y: 384}
        })

      # 手算基准：epoch_us 本身就是第 0 日 06:00 (minute 360)。
      # 因此第 1 日 06:00 恰好在 epoch_us + 1 个现实昼夜日（4200s）处。
      t_day0_0600 = @clock.epoch_us
      t_day1_0600 = @clock.epoch_us + @day_real_us
      t_day2_0600 = @clock.epoch_us + 2 * @day_real_us
      t_day3_0600 = @clock.epoch_us + 3 * @day_real_us

      assert FloatingIsland.step_at(loop_island, t_day0_0600, @clock) == 0
      assert FloatingIsland.step_at(loop_island, t_day1_0600 - 1, @clock) == 0
      assert FloatingIsland.step_at(loop_island, t_day1_0600, @clock) == 1
      assert FloatingIsland.step_at(loop_island, t_day2_0600, @clock) == 2
      assert FloatingIsland.step_at(loop_island, t_day3_0600, @clock) == 3

      assert FloatingIsland.state_at(loop_island, t_day1_0600 - 1, @clock) == %{
               step: 0,
               waypoint_index: 0,
               anchor: {0, 1008, 0},
               next_step: 1,
               next_move_at_us: t_day1_0600
             }

      # loop 绕回 0 号点
      assert FloatingIsland.anchor_at_step(loop_island, 3) == {0, 1008, 0}

      # ping_pong 折返：0 -> 1 -> 2 -> 1 -> 0
      {:ok, pp_island} = FloatingIsland.new(Map.from_struct(%{loop_island | mode: :ping_pong}))
      assert Enum.map(0..5, &FloatingIsland.waypoint_index(pp_island, &1)) == [0, 1, 2, 1, 0, 1]
    end

    test "move_at_us 在任意非整除倍率与纪元前时刻仍逐微秒自洽" do
      # day_duration_s = 4200 时 86400/4200 = 144/7（非整数倍率），刻意测非整除边界和纪元前负时刻。
      {:ok, island} =
        FloatingIsland.new(%{
          id: "galaxia",
          waypoints: [{0, 1008, 0}, {16, 1008, 0}],
          start_day: -2,
          move_minute_of_day: 737,
          interval_days: 3,
          envelope: %{shape: :cylinder, radius_m: 128, min_y: -32, max_y: 64}
        })

      for step <- 1..6 do
        t_move = FloatingIsland.move_at_us(island, step, @clock)
        assert FloatingIsland.step_at(island, t_move - 1, @clock) == step - 1
        assert FloatingIsland.step_at(island, t_move, @clock) == step
        assert FloatingIsland.state_at(island, t_move - 1, @clock).next_move_at_us == t_move
      end
    end
  end

  describe "双域坐标互换、断桥保留与航道障碍拆除" do
    test "宏格、浮点位置与 16 m 对齐 chunk 往返恒等（含负坐标）" do
      anchor = {-160, 1008, 320}

      for cell <- [{0, 0, 0}, {-2500, -256, 2499}, {123, -17, -456}] do
        main = FloatingIsland.local_to_main(cell, anchor)
        assert FloatingIsland.main_to_local(main, anchor) == cell
      end

      pos = {-12.25, 3.5, 99.75}

      assert FloatingIsland.main_to_local(FloatingIsland.local_to_main(pos, anchor), anchor) ==
               pos

      chunk = {-3, 2, 7}
      assert {:ok, main_chunk} = FloatingIsland.local_chunk_to_main(chunk, anchor)
      assert main_chunk == {-13, 65, 27}
      assert {:ok, ^chunk} = FloatingIsland.main_chunk_to_local(main_chunk, anchor)

      assert {:error, :unaligned_chunk_anchor} =
               FloatingIsland.local_chunk_to_main(chunk, {8, 1008, 0})
    end

    test "岛移走后原直达大桥不被纳入新清障包络（断桥保留），新航道内障碍命中拆除" do
      # 直径 200 m（半径 100 m）测试岛，便于手算边界；从 X=0 移到 X=512。
      {:ok, island} =
        FloatingIsland.new(%{
          id: "galaxia-mini",
          waypoints: [{0, 1008, 0}, {512, 1008, 0}],
          envelope: %{shape: :cylinder, radius_m: 100, min_y: -64, max_y: 64}
        })

      # 场景 1：玩家在第 0 步时在大陆修了一座从 X = -120 接到岛边 X = -100 的高空大桥（高度 Y = 1008）。
      old_bridge_tip = {-101, 1008, 0}
      old_bridge_inner = {-95, 1008, 0}
      assert not FloatingIsland.obstructs_at?(island, old_bridge_tip, 0)
      assert FloatingIsland.obstructs_at?(island, old_bridge_inner, 0)

      # 场景 2：有人在未来航道（X = 512 上空）提前造了一座高塔（Y = 0..1020），以及地面建筑（Y = 10）。
      obstacle_in_airway = {512, 1000, 0}
      building_on_ground = {512, 10, 0}

      plan = FloatingIsland.transition_plan(island, 0, 1)
      assert plan.moved?
      assert plan.from_anchor == {0, 1008, 0}
      assert plan.to_anchor == {512, 1008, 0}
      assert plan.clearance_bounds == {{412, 944, -100}, {612, 1072, 100}}

      # 移到第 1 步后：
      # 1. 原 X = -95 处的桥头彻底离开新包络 -> 保留为断桥；
      refute FloatingIsland.obstructs_at?(island, old_bridge_tip, 1)
      refute FloatingIsland.obstructs_at?(island, old_bridge_inner, 1)
      # 2. 新位置航道内 Y = 1000 的高塔顶部命中障碍拆除；
      assert FloatingIsland.obstructs_at?(island, obstacle_in_airway, 1)
      # 3. 航道正下方地面建筑（Y = 10）安全不受波及！
      refute FloatingIsland.obstructs_at?(island, building_on_ground, 1)
    end

    test "圆柱包络角点落在外接盒内但不误拆圆外建筑（避免方形清障多拆）" do
      {:ok, island} =
        FloatingIsland.new(%{
          id: "galaxia-round",
          waypoints: [{0, 1008, 0}],
          envelope: %{shape: :cylinder, radius_m: 100, min_y: -32, max_y: 32}
        })

      # 局部 (90, 0, 90)：在 [-100, 100) 盒内，但距圆心约 127.98 m > 100 m，不算障碍。
      refute FloatingIsland.obstructs_at?(island, {90, 1008, 90}, 0)

      # 局部 (70, 0, 70)：中心 (70.5, 70.5) 距圆心 sqrt(9940.5) ≈ 99.70 m <= 100 m，算障碍。
      assert FloatingIsland.obstructs_at?(island, {70, 1008, 70}, 0)

      # 局部 (-71, 0, -71)：中心 (-70.5, -70.5) 与 (70, 0, 70) 严格对称，同样算障碍。
      assert FloatingIsland.obstructs_at?(island, {-71, 1008, -71}, 0)
    end
  end
end
