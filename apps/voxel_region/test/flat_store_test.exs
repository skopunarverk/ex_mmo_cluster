# 契约：VoxelRegion.FlatStore 有界欧式广场模板 L0–L5 精确归约与边界外空气返回（S2）。
# 层次：权威层单测（纯区域生成与磁盘缓存校验，零外部依赖）。
defmodule VoxelRegion.FlatStoreTest do
  use ExUnit.Case, async: true

  import Bitwise
  alias MmoContracts.Voxel.{Payload, Skins}
  alias VoxelRegion.{FlatStore, Reducer}

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "voxim_flat_store_test_#{System.unique_integer([:positive, :monotonic])}"
      )

    on_exit(fn -> File.rm_rf(root) end)
    {:ok, root: root}
  end

  test "有界 256×256 m 欧式石板广场：材质分布、Y=0 表面、缓存落盘在 baseline/ 且边界外全空气", %{root: root} do
    {:ok, store} = FlatStore.open(root: root, size_m: 256)

    assert FlatStore.world_dir(store) == root
    assert is_integer(FlatStore.content_version(store))

    # L0 覆盖 [-128, 128) × [-16, 0) × [-128, 128) => rx ∈ -2..1, ry = -1, rz ∈ -2..1（16 个区域）
    l0_regions = FlatStore.list_regions(store, 0)
    assert length(l0_regions) == 16
    assert {0, -1, 0} in l0_regions
    assert {-2, -1, -2} in l0_regions
    assert {1, -1, 1} in l0_regions

    # 读取中央区域 {0, -1, 0} 并解码校验关键格材质
    assert {:ok, bytes, header} = FlatStore.read(store, 0, {0, -1, 0})
    assert header.level == 0 and header.region == {0, -1, 0}
    assert FlatStore.cached?(store, 0, {0, -1, 0})
    assert File.regular?(Path.join([root, "baseline", "L0", "0_-1_0.vxr4"]))

    {:ok, payload} = Payload.decode(bytes)
    assert payload.level == 0
    assert payload.region == {0, -1, 0}

    # 世界坐标 (wx, wy, wz) 在区域 {0, -1, 0} 内的局部坐标：(wx + 1, wy + 65, wz + 1)
    assert Payload.material(payload, {1, 64, 1}) == 14
    assert Payload.material(payload, {1, 65, 1}) == 0
    assert Payload.material(payload, {1, 63, 1}) == 11
    assert Payload.material(payload, {16, 64, 16}) == 23
    assert Payload.material(payload, {17, 64, 21}) == 11
    assert Payload.material(payload, {21, 64, 21}) == 10

    # 外缘 8 m 草地边框：在区域 {1, -1, 1} 内检查 wx=125, wy=-1, wz=125
    assert {:ok, edge_bytes, _} = FlatStore.read(store, 0, {1, -1, 1})
    {:ok, edge_payload} = Payload.decode(edge_bytes)
    assert Payload.material(edge_payload, {125 - 64 + 1, 64, 125 - 64 + 1}) == 1

    # 仅 halo ring 贴边区域：{0, 0, 0}（ly=0 对应 wy=-1，其余全空气）与 {2, -1, 0}（lx=0 对应 wx=127）
    assert {:ok, above_bytes, _} = FlatStore.read(store, 0, {0, 0, 0})
    {:ok, above_payload} = Payload.decode(above_bytes)
    assert Payload.material(above_payload, {1, 0, 1}) == 14
    assert Payload.material(above_payload, {1, 1, 1}) == 0

    assert {:ok, east_ring_bytes, _} = FlatStore.read(store, 0, {2, -1, 0})
    {:ok, east_ring_payload} = Payload.decode(east_ring_bytes)
    assert Payload.material(east_ring_payload, {0, 64, 1}) == 1
    assert Payload.material(east_ring_payload, {1, 64, 1}) == 0

    # 边界外高空区域：O(1) 返回均匀空气且不写盘
    assert FlatStore.cached?(store, 0, {10, 5, 10})
    assert {:ok, air_bytes, _} = FlatStore.read(store, 0, {10, 5, 10})
    refute File.regular?(Path.join([root, "baseline", "L0", "10_5_10.vxr4"]))
    {:ok, air_payload} = Payload.decode(air_bytes)
    assert Payload.material(air_payload, {32, 32, 32}) == 0
  end

  test "L1–L5 粗层（含材质与表皮）与 Reducer.reduce_cell/2 逐格严格一致", %{root: root} do
    # 用 64×64 m（floor_depth=16）广场：L0 为 {-1..0, -1, -1..0}，L1..L5 覆盖整个广场与边界，
    # 且 L5 step=32 时 cy=-1 恰好触发 ReduceCellV2 的 dry-sheet 保留规则。
    {:ok, store} = FlatStore.open(root: root, size_m: 64, floor_depth_m: 16)

    # 先校验代表性临界格（曾暴露的 P0 #3 回归用例）
    # 1. L1 {0, -1, 0}：下 4 格 stone(11) + 上 4 格 marble(14) -> 4-4 平局取最小 ID 11，+Y 面表皮为 marble(14)
    {l1_mat, l1_skins} = FlatStore.reduced_cell(1, 0, -1, 0, 32, 16)
    assert l1_mat == 11
    assert Reducer.texel(l1_skins, 3, 0, 0) == 14
    assert Reducer.texel(l1_skins, 2, 0, 0) == 11

    # 2. L5 {0, -1, 0}（step=32, wy∈[-32, -1]）：上 4 个 L4 子格为干实体、下 4 个为空 -> dry-sheet 保留为非空！
    {l5_mat, _l5_skins} = FlatStore.reduced_cell(5, 0, -1, 0, 32, 16)
    assert l5_mat != 0

    # 3. 逐层金标准比对：对 L1..L5 抽检所有与广场相交及邻接的局部格，直接对 level-1 的 8 个子格调用 Reducer.reduce_cell/2
    for level <- 1..5 do
      assert {:ok, bytes, _header} = FlatStore.read(store, level, {0, -1, 0})
      {:ok, payload} = Payload.decode(bytes)
      step = 1 <<< level
      half = 32
      depth = 16

      # 覆盖该区域内所有与广场相交的 (cx, cy, cz) 及前后各 1 格边界
      cx_min = max(-1, Integer.floor_div(-half, step) - 1)
      cx_max = min(64, Integer.floor_div(half - 1, step) + 1)
      cy_min = max(-65, Integer.floor_div(-depth, step) - 1)
      cy_max = min(0, Integer.floor_div(-1, step) + 1)

      for cz <- cx_min..cx_max,
          cy <- cy_min..cy_max,
          cx <- cx_min..cx_max do
        local = {cx + 1, cy + 65, cz + 1}
        actual = Payload.value(payload, local)

        children =
          for oct <- 0..7 do
            ox = oct &&& 1
            oy = (oct >>> 1) &&& 1
            oz = (oct >>> 2) &&& 1
            FlatStore.reduced_cell(level - 1, cx * 2 + ox, cy * 2 + oy, cz * 2 + oz, half, depth)
          end

        expected = Reducer.reduce_cell(children, level)
        {exp_mat, exp_skins} = expected
        {act_mat, act_skins} = actual

        assert act_mat == exp_mat,
               "L#{level} cell #{inspect({cx, cy, cz})} material mismatch: got #{act_mat}, expected #{exp_mat}"

        assert Skins.canonical(act_skins) == Skins.canonical(exp_skins),
               "L#{level} cell #{inspect({cx, cy, cz})} skins mismatch: got #{inspect(act_skins)}, expected #{inspect(exp_skins)}"
      end
    end
  end

  test "非法参数显式拒绝", %{root: root} do
    assert {:error, :no_world} = FlatStore.open([])
    assert {:error, :invalid_flat_template} = FlatStore.open(root: root, size_m: 15)
    assert {:error, :invalid_flat_template} = FlatStore.open(root: root, size_m: 8)
    assert {:error, :invalid_flat_template} = FlatStore.open(root: root, size_m: 2048)
    assert {:error, :invalid_flat_template} = FlatStore.open(root: root, size_m: 0)
    assert {:error, :invalid_flat_template} = FlatStore.open(root: root, size_m: 64, floor_depth_m: 0)
    assert {:error, :invalid_flat_template} = FlatStore.open(root: root, size_m: 64, floor_depth_m: 65)
  end
end
