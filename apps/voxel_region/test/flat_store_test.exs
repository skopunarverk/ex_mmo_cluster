defmodule VoxelRegion.FlatStoreTest do
  @moduledoc """
  契约：验证 S2 `VoxelRegion.FlatStore` 有限边界欧式平地广场模板：
  - 确定性 `content_version`，与不同尺寸严格区分；
  - 广场外及高空/深空 region O(1) 合成均匀空气载荷且零磁盘生成；
  - 广场内 L0 精确呈现地表材质（大理石圆台、四角萤石、16 m 石砖标尺、外圈草地）与地下 16 m 石基；
  - 粗层 L1–L4 满足 `ReduceBlockV1` 占用语义，且二次读取命中磁盘缓存不重复生成。
  层次：纯算法与文件存储测试（`@moduletag :t0`）。
  """

  use ExUnit.Case, async: true

  @moduletag :t0

  alias MmoContracts.Voxel.Payload
  alias VoxelRegion.FlatStore

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "flat_store_test_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp cell_at(payload, {wx, wy, wz}) do
    {lx, ly, lz} = Payload.local(payload.region, {wx, wy, wz})
    idx = Payload.cell_index({lx, ly, lz})
    <<mat::16-little>> = binary_part(payload.cells, idx * 2, 2)
    mat
  end

  test "非法参数显式失败，合法配置产出确定性 content_version", %{root: root} do
    assert {:error, :invalid_flat_template} = FlatStore.open(root: root, size_m: 0)
    assert {:error, :invalid_flat_template} = FlatStore.open(root: root, size_m: 15)
    assert {:error, :invalid_flat_template} = FlatStore.open(root: root, floor_depth_m: 0)

    assert {:ok, s1} = FlatStore.open(root: root, size_m: 256)
    assert {:ok, s2} = FlatStore.open(root: root, size_m: 256)
    assert {:ok, s3} = FlatStore.open(root: root, size_m: 128)
    assert FlatStore.content_version(s1) == FlatStore.content_version(s2)
    assert FlatStore.content_version(s1) != FlatStore.content_version(s3)
  end

  test "广场外 region O(1) 纯空气零生成；广场内 L0 地表与地下石基精确并命中缓存", %{root: root} do
    {:ok, store} = FlatStore.open(root: root, size_m: 256, floor_depth_m: 16)

    # 高空与远方 region 零磁盘生成
    assert {:ok, air_bytes, air_header} = FlatStore.read(store, 0, {10, 5, 10})
    assert air_header.content_version == store.content_version
    assert FlatStore.generated(store) == 0
    assert {:ok, air_payload} = Payload.decode(air_bytes)
    assert cell_at(air_payload, {640, 320, 640}) == 0

    # L0 {0, -1, 0} 覆盖 x∈[0,63], y∈[-64,-1], z∈[0,63]
    assert {:ok, bytes, header} = FlatStore.read(store, 0, {0, -1, 0})
    assert header.level == 0
    assert header.region == {0, -1, 0}
    assert FlatStore.generated(store) == 1

    # 二次读取直接命中磁盘缓存
    assert {:ok, ^bytes, _} = FlatStore.read(store, 0, {0, -1, 0})
    assert FlatStore.generated(store) == 1

    {:ok, p} = Payload.decode(bytes)
    # 中心大理石圆台与四角萤石灯
    assert cell_at(p, {0, -1, 0}) == 14
    assert cell_at(p, {4, -1, 4}) == 23
    # 16 m 标尺石砖与石灰岩主面
    assert cell_at(p, {16, -1, 5}) == 11
    assert cell_at(p, {17, -1, 5}) == 10
    # 地下 16 m 石基与底部空气
    assert cell_at(p, {0, -2, 0}) == 11
    assert cell_at(p, {0, -16, 0}) == 11
    assert cell_at(p, {0, -17, 0}) == 0
    # 地表上方空气（ring y=0 在 {0, -1, 0} 的上边界内）
    assert cell_at(p, {0, 0, 0}) == 0
  end

  test "L1–L4 粗层载荷严格对齐 16 m 厚度，边界外为空", %{root: root} do
    {:ok, store} = FlatStore.open(root: root, size_m: 256, floor_depth_m: 16)

    # L4 step=16：cy=-1 覆盖 wy∈[-16,-1] 满 16 m 实心，cy=0 覆盖 [0,15] 全空气
    assert {:ok, l4_bytes, _} = FlatStore.read(store, 4, {0, -1, 0})
    {:ok, l4} = Payload.decode(l4_bytes)
    assert cell_at(l4, {0, -1, 0}) != 0
    assert cell_at(l4, {0, -2, 0}) == 0
    assert cell_at(l4, {0, 0, 0}) == 0
    # x=8*16=128 超出 half=128，必为空气
    assert cell_at(l4, {8, -1, 0}) == 0
  end
end
