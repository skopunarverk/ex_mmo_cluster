defmodule VoxelRegion.ProjectionNativeTest do
  use ExUnit.Case, async: true

  @moduletag :t0

  alias MmoContracts.Voxel.Payload
  alias VoxelRegion.{CollisionSource, EpochChunk}

  test "VXRE 快慢投影均不把装饰根精化成碰撞" do
    plain=%Payload{cells: :binary.copy(<<0,0>>,66*66*66)}
    row=%{definition_id: <<1::256>>,anchor: {0,0,0},orientation: 0,fine: %{mask: <<1,0::504>>, representatives: [11]}}
    bytes=Payload.encode(%{plain|instances: %{{1,0}=>row}},%{},1,1)
    assert {:ok,decoded}=Payload.decode(bytes)
    expected=CollisionSource.capture_region_chunks(plain,4096)
    assert expected==CollisionSource.capture_region_chunks(decoded,4096)
    assert expected==CollisionSource.project_region_bytes({0,0,0},bytes,4096)
  end

  defp elixir_encode_epochs(chunks, box) do
    for {{x, y, z}, epoch} <- Enum.sort(EpochChunk.flat(chunks, box)),
        into: <<>>,
        do: <<x::signed-32, y::signed-32, z::signed-32, epoch::64>>
  end

  test "EpochChunk.encode_wire（Rust DirtyCpu NIF）与纯 Elixir 排序编码逐字节全等（含负坐标、边界值与盒过滤）" do
    entries = %{
      {-65, -1, -17} => 1,
      {-64, 0, 0} => 0,
      {-1, -1, -1} => 0xFFFF_FFFF_FFFF_FFFF,
      {0, 0, 0} => 42,
      {15, 15, 15} => 999_999_999,
      {16, 0, 0} => 7,
      {63, 63, 63} => 123_456,
      {64, 0, 0} => 888,
      {128, 64, -64} => 55
    }

    chunks = EpochChunk.merge(%{}, entries)

    for box <- [nil, {{-1, -1, -1}, {1, 1, 1}}, {{0, 0, 0}, {2, 2, 1}}, {{5, 5, 5}, {6, 6, 6}}] do
      expected = elixir_encode_epochs(chunks, box)
      {count, actual} = EpochChunk.encode_wire(chunks, box)
      assert actual == expected
      assert count == div(byte_size(expected), 20)
    end
  end

  test "CollisionSource.project_region_bytes（Rust DirtyCpu NIF）与纯 Elixir 解码投影逐字节全等且复用缓存" do
    extent = Payload.extent()
    capacity = 1000
    region_coord = {0, 0, 0}

    # 构造同时含实心宏格、非满水宏格、满水宏格、微格细化（128³，宏格材质按契约为空气 0）的完整 L0 region payload
    cells_bin =
      for lz <- 0..(extent - 1), ly <- 0..(extent - 1), lx <- 0..(extent - 1), into: <<>> do
        mat =
          cond do
            ly == 1 -> 1
            lx == 5 and ly == 3 and lz == 5 -> 21
            lx == 6 and ly == 3 and lz == 5 -> 21
            lx == 7 and ly == 3 and lz == 5 -> 4
            true -> 0
          end

        <<mat::16-little>>
      end

    micro_index = Payload.cell_index({20, 4, 20})
    water_partial_index = Payload.cell_index({5, 3, 5})
    water_full_index = Payload.cell_index({6, 3, 5})
    snow_partial_index = Payload.cell_index({7, 3, 5})

    refined = %{
      micro_index => %{
        0 => {1, {10, 0}},
        63 => {21, {11, 0}},
        511 => {2, {10, 0}}
      }
    }

    instances = %{
      {10, 0} => %{definition_id: :binary.copy(<<1>>, 32), anchor: {19, 3, 19}, orientation: 0, parent_id: {0, 0}, component_slot: 0},
      {11, 0} => %{definition_id: :binary.copy(<<2>>, 32), anchor: {19, 3, 19}, orientation: 0, parent_id: {0, 0}, component_slot: 0}
    }

    liquid_units = %{
      water_partial_index => 250,
      water_full_index => capacity,
      snow_partial_index => 500
    }

    payload = %Payload{
      level: 0,
      region: region_coord,
      seq: 7,
      content_version: 1,
      cells: cells_bin,
      refined: refined,
      instances: instances,
      liquid_units: liquid_units
    }

    payload_bytes = Payload.encode(payload, %{}, 7, 1)

    # 与纯 Elixir 参考路径逐 chunk、逐字节对拍
    {:ok, decoded} = Payload.decode(payload_bytes)
    expected = CollisionSource.capture_region_chunks(decoded, capacity)
    actual = CollisionSource.project_region_bytes(region_coord, payload_bytes, capacity)

    assert actual == expected
    refined_chunks = Enum.filter(actual, &(&1.n == 128))
    assert refined_chunks != []
    assert Enum.any?(actual, &(&1.n == 16))

    # 回归（2026-12-09 奥尔图托尔海埠码头 128³ 碰撞窗 314 MiB×5 OOM）：
    # 128³ 细化块采用 VXSC 两级稀疏表示，单块体积从 2,097,152 B 降至数 KiB，且展开与逐格采样完全等价。
    for chunk <- refined_chunks do
      assert MmoContracts.Voxel.ChunkOccupancy.compact_128?(chunk.cells)
      assert byte_size(chunk.cells) < 20_000
      dense = MmoContracts.Voxel.ChunkOccupancy.unpack_dense(chunk.cells)
      assert byte_size(dense) == 128 * 128 * 128

      for pt <- [{0, 0, 0}, {1, 0, 0}, {8, 0, 0}, {24, 24, 24}, {127, 127, 127}] do
        {lx, ly, lz} = pt
        assert MmoContracts.Voxel.ChunkOccupancy.cell_at(chunk, pt) ==
                 :binary.at(dense, lx + 128 * (ly + 128 * lz))
      end
    end

    # 缓存命中复用：同字节直接复用，离窗区域被裁剪
    {chunks1, cache1} =
      CollisionSource.snapshot_chunks_with_cache([{region_coord, payload_bytes}], capacity, %{})

    assert chunks1 == expected
    assert Map.has_key?(cache1, region_coord)

    sentinel_chunks = [%{coord: {0, 0, 0}, sentinel: true}]
    fake_cache = %{region_coord => {payload_bytes, sentinel_chunks}, {9, 9, 9} => {<<>>, []}}

    {chunks2, cache2} =
      CollisionSource.snapshot_chunks_with_cache([{region_coord, payload_bytes}], capacity, fake_cache)

    assert chunks2 == sentinel_chunks
    assert Map.keys(cache2) == [region_coord]
  end
end
