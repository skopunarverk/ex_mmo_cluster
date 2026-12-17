defmodule VoxelRegion.StorageS5SekaiAtlasSynthTest do
  @moduledoc """
  切片 S5 契约与回归验证：
  - `.vxat` v1 压缩瓦片编解码、损坏校验拒绝、`8×8` `.vxatlas` 分片随机读；
  - `SekaiAtlas` ETS 有界内存 LRU（超限淘汰最冷瓦片，命中保活，重载逐字节一致）；
  - `SekaiNative` / `SekaiStore` 跨负坐标瓦片零接缝、城路 `FLAG_FLATTEN` 零微起伏/零树木、
    水面/结冰合成、沙漠/雪原/林地群落映射；
  - `L0..L5` 保守边界分类与 S3 `col_bounds.vxb` + `L3..L5` `.vxshard` + `L0..L2` 有界磁盘 LRU 全链路；
  - `VoxelRegion.World` 真实进程接入 `SekaiStore` 读区闭环，且 `voxim_worldgen` 身份零改动。
  """
  use ExUnit.Case, async: false

  alias MmoContracts.Voxel.Payload
  alias VoxelRegion.TestSupport.Log

  alias VoxelRegion.{
    BaselineShard,
    ColumnBoundsIndex,
    Native,
    SekaiAtlas,
    SekaiNative,
    SekaiStore,
    World
  }

  @flag_lake 2
  @flag_flatten 16

  defp tmp_dir(tag) do
    dir = Path.join(System.tmp_dir!(), "voxim_s5_#{tag}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp sample_world(wx, wz) do
    cond do
      # 原点附近城路压平区：精确 72m、禁微起伏、禁树。
      wx in -16..16 and wz in -16..16 ->
        {72.0, nil, 2, 10, 230, 128, 15, @flag_flatten}

      # 寒带冰湖区（x in [40, 96], z in [40, 96]）：湖底 56m、水面 64m、-5°C -> 冰面 + 水。
      wx in 40..96 and wz in 40..96 ->
        {56.0, 64.0, 5, 11, 0, 220, -5, @flag_lake}

      # 沙漠区（wx < -48）：高程 68m、沙覆盖 + 砂岩。
      wx < -48 ->
        {68.0, nil, 6, 9, 0, 20, 32, 0}

      # 其余区域：平滑连续缓坡温带林地。
      true ->
        h = 68.0 + :math.sin(wx / 40.0) * 6.0 + :math.cos(wz / 40.0) * 4.0
        {h, nil, 7, 10, 200, 160, 14, 0}
    end
  end

  defp build_small_atlas(dir, opts \\ []) do
    SekaiAtlas.write_from_sampler(
      dir,
      Keyword.merge(
        [
          atlas_id: "s5-test-world",
          tile_size_m: 128,
          grid_step_m: 8,
          sea_level_m: 64,
          tile_grid: {-1, -1, 0, 0}
        ],
        opts
      ),
      &sample_world/2
    )
  end

  test "vxat tile round-trip, zstd compression, and corruption rejection" do
    side = 17
    n = side * side

    h_bin = for i <- 0..(n - 1), into: <<>>, do: <<1024 + rem(i, 32)::16-little-signed>>
    w_bin = for _ <- 1..n, into: <<>>, do: <<SekaiAtlas.no_water_q4()::16-little-signed>>
    b_bin = :binary.copy(<<2>>, n)
    r_bin = :binary.copy(<<10>>, n)
    f_bin = :binary.copy(<<120>>, n)
    m_bin = :binary.copy(<<140>>, n)
    t_bin = :binary.copy(<<14>>, n)
    fl_bin = :binary.copy(<<0>>, n)

    raw =
      <<h_bin::binary, w_bin::binary, b_bin::binary, r_bin::binary, f_bin::binary, m_bin::binary,
        t_bin::binary, fl_bin::binary>>

    encoded = SekaiAtlas.encode_tile({-2, 3}, 8, side, raw)
    assert byte_size(encoded) < div(byte_size(raw), 4)

    assert {:ok, decoded} = SekaiAtlas.decode_tile(encoded)
    assert decoded.tx == -2
    assert decoded.tz == 3
    assert decoded.grid_step_m == 8
    assert decoded.samples_per_side == side
    assert decoded.raw == raw

    # 翻动最后一个载荷字节必须显式拒绝（zstd 失败或校验失配）。
    prefix_len = byte_size(encoded) - 1
    <<prefix::binary-size(^prefix_len), last::8>> = encoded
    corrupted = <<prefix::binary, Bitwise.bxor(last, 1)::8>>
    assert {:error, _} = SekaiAtlas.decode_tile(corrupted)
    assert {:error, :truncated_tile} = SekaiAtlas.decode_tile("VXAT")
  end

  test "SekaiAtlas enforces bounded ETS RAM LRU and reloads evicted tiles byte-identically" do
    atlas_dir = tmp_dir("ram_lru")
    tile_bytes = 17 * 17 * 10
    # 预算最多容纳 2 块瓦片，容不下 3 块。
    ram_limit = tile_bytes * 2 + 16
    {:ok, atlas} = build_small_atlas(atlas_dir, ram_limit_bytes: ram_limit)
    on_exit(fn -> SekaiAtlas.reset_ram_cache(atlas) end)

    assert {:ok, raw_a} = SekaiAtlas.fetch_tile(atlas, {-1, -1})
    assert {:ok, raw_b} = SekaiAtlas.fetch_tile(atlas, {0, -1})
    stats = SekaiAtlas.ram_stats(atlas)
    assert stats.tiles == 2
    assert stats.bytes == tile_bytes * 2
    assert stats.evictions == 0

    # 再次命中 {-1, -1}，使其成为较热项，{0, -1} 成为最冷项。
    assert {:ok, ^raw_a} = SekaiAtlas.fetch_tile(atlas, {-1, -1})
    assert SekaiAtlas.ram_stats(atlas).hits == 1

    # 载入第三块 {0, 0}：触发内存 LRU 淘汰最冷块，内存占用严格 <= ram_limit。
    assert {:ok, _raw_c} = SekaiAtlas.fetch_tile(atlas, {0, 0})
    stats_after = SekaiAtlas.ram_stats(atlas)
    assert stats_after.bytes <= ram_limit
    assert stats_after.evictions >= 1

    # 重读被淘汰的 {0, -1}：从 .vxatlas 分片重载且逐字节相等。
    assert {:ok, raw_b_again} = SekaiAtlas.fetch_tile(atlas, {0, -1})
    assert raw_b_again == raw_b
    assert SekaiAtlas.ram_stats(atlas).bytes <= ram_limit
  end

  test "SekaiStore synthesizes faithful Sekai terrain, water/ice, flatten mask, and integrates with S3 bake/LRU and World" do
    atlas_dir = tmp_dir("sekai_world_atlas")
    store_root = tmp_dir("sekai_world_store")
    {:ok, atlas} = build_small_atlas(atlas_dir)
    on_exit(fn -> SekaiAtlas.reset_ram_cache(atlas) end)

    {:ok, store} =
      SekaiStore.open(
        root: store_root,
        atlas_dir: atlas_dir,
        extent: 128,
        bake_min_level: 3,
        cache_max_bytes: 200_000
      )

    # 1. 验证原主世界 voxim_worldgen 内核身份未受影响，且与 SekaiNative 正交。
    assert String.starts_with?(Native.kernel_identity(), "worldgen_density_v3@1+sha256:")
    assert String.starts_with?(SekaiNative.kernel_identity(), "sekai_synth_v1@1+sha256:")
    assert Native.kernel_identity() != SekaiNative.kernel_identity()

    # 2. 预烘 L3–L5 .vxshard 与 col_bounds.vxb（不预烘 L0–L2）。
    {:ok, store, bake_stats} = SekaiStore.bake(store)
    assert bake_stats.index_built
    assert bake_stats.generated > 0
    assert File.exists?(store.index_path)
    assert {:ok, %ColumnBoundsIndex{}} = ColumnBoundsIndex.read_file(store.index_path)
    assert {:ok, present_l3} = BaselineShard.present_coords(store.world_dir, 3)
    assert MapSet.size(present_l3) > 0
    refute File.exists?(Path.join([store.world_dir, "baseline", "L0"]))
    refute File.exists?(Path.join([store.world_dir, "baseline", "L1"]))

    # 3. 读 L0 跨越原点的 region (0, 1, 0) 与 (-1, 1, -1) 验证：
    #    - 压平区 (4, y, 4) 地表精确停在 y=72（y=71 实心，y=72..80 全空气无树）；
    #    - 冰湖区 (48, 63, 48) 表面结冰(20)，水下 (48, 60, 48) 为水(21)；
    #    - 沙漠区 (-60, 67, -10) 为沙(5)。
    {:ok, bytes_pos, header_pos} = SekaiStore.read(store, 0, {0, 1, 0})
    {:ok, %{cells: cells_pos}} = Payload.decode(bytes_pos)

    cell_at = fn cells, {rx, ry, rz}, {wx, wy, wz} ->
      lx = wx - (rx * 64 - 1)
      ly = wy - (ry * 64 - 1)
      lz = wz - (rz * 64 - 1)
      idx = lx + 66 * (ly + 66 * lz)
      :binary.at(cells, idx * 2) + Bitwise.bsl(:binary.at(cells, idx * 2 + 1), 8)
    end

    # 压平区精确高程 72，无树无花草
    assert cell_at.(cells_pos, {0, 1, 0}, {4, 71, 4}) != 0

    for y <- 72..80 do
      assert cell_at.(cells_pos, {0, 1, 0}, {4, y, 4}) == 0
    end

    # 冰湖区（注意 ry=0 覆盖 y in [-1, 64]）
    {:ok, bytes_lake, _header_lake} = SekaiStore.read(store, 0, {0, 0, 0})
    {:ok, %{cells: cells_lake}} = Payload.decode(bytes_lake)
    assert cell_at.(cells_lake, {0, 0, 0}, {48, 63, 48}) == 20
    assert cell_at.(cells_lake, {0, 0, 0}, {48, 60, 48}) == 21
    assert cell_at.(cells_lake, {0, 0, 0}, {48, 64, 48}) == 0

    # 沙漠区（rx=-1 覆盖 x in [-65, 0]，ry=1 覆盖 y in [63, 128]）
    {:ok, bytes_desert, _header_desert} = SekaiStore.read(store, 0, {-1, 1, -1})
    {:ok, %{cells: cells_desert}} = Payload.decode(bytes_desert)
    # 沙漠地表约 68 ± 2m，检查该列最顶非空气格必为沙(5)
    top_desert_mat =
      Enum.find_value(75..64//-1, fn y ->
        m = cell_at.(cells_desert, {-1, 1, -1}, {-60, y, -10})
        if m != 0, do: m
      end)

    assert top_desert_mat == 5

    # 4. 远景 L3 从 .vxshard 读出成功，高空均匀块零磁盘返回全空气。
    {:ok, l3_bytes, _l3_header} = SekaiStore.read(store, 3, {0, 0, 0})
    assert {:ok, _} = Payload.decode(l3_bytes)
    {:ok, air_bytes, _air_header} = SekaiStore.read(store, 0, {0, 5, 0})
    {:ok, %{cells: air_cells}} = Payload.decode(air_bytes)
    assert air_cells == :binary.copy(<<0::16-little>>, 66 * 66 * 66)

    # 5. 确定性重算：删除 L0 缓存文件后重读，字节与 hash 完全一致。
    l0_path = Path.join([store.world_dir, "baseline", "L0", "r_0_1_0.vxr"])
    assert File.exists?(l0_path)
    File.rm!(l0_path)
    {:ok, bytes_pos_again, header_pos_again} = SekaiStore.read(store, 0, {0, 1, 0})
    assert bytes_pos_again == bytes_pos
    assert header_pos_again.hash == header_pos.hash

    # 6. 真实 VoxelRegion.World 进程以 SekaiStore 作为权威基底启动并响应材质查询。
    {:ok, world} =
      World.start_link(
        source: SekaiStore,
        log: Log,
        root: store_root,
        atlas_dir: atlas_dir,
        extent: 128,
        bake_min_level: 3
      )

    on_exit(fn -> if Process.alive?(world), do: GenServer.stop(world) end)

    probes =
      world
      |> World.material_snapshot([], [{4, 71, 4}, {4, 72, 4}, {48, 63, 48}, {48, 60, 48}])
      |> Map.fetch!(:probe_occupancy)
      |> Enum.map(& &1.material)

    assert [ground_m, 0, 20, 21] = probes
    assert ground_m != 0
  end

  test "SekaiAtlas.pack_raw_export/3 打包 export_vxatlas 原始目录并校验往返无损" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "sekai_pack_raw_test_#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(dir) end)
    raw_dir = Path.join(dir, "raw_export")
    tiles_dir = Path.join(raw_dir, "tiles")
    out_dir = Path.join(dir, "packed_atlas")
    File.mkdir_p!(tiles_dir)

    side = 17
    n = side * side
    tile_size_m = 128
    grid_step_m = 8

    # 构造 1 块 17x17 原始平面瓦片（精确 10 B/采样点）
    h_bin = for i <- 0..(n - 1), into: <<>>, do: <<1024 + rem(i, 16)::16-little-signed>>
    w_bin = :binary.copy(<<SekaiAtlas.no_water_q4()::16-little-signed>>, n)
    b_bin = :binary.copy(<<7>>, n)
    r_bin = :binary.copy(<<11>>, n)
    f_bin = :binary.copy(<<180>>, n)
    m_bin = :binary.copy(<<160>>, n)
    t_bin = :binary.copy(<<14::8-signed>>, n)
    fl_bin = :binary.copy(<<0>>, n)

    raw =
      <<h_bin::binary, w_bin::binary, b_bin::binary, r_bin::binary, f_bin::binary, m_bin::binary,
        t_bin::binary, fl_bin::binary>>

    File.write!(Path.join(tiles_dir, "t_0_0.vxatraw"), raw)

    meta = %{
      "schema" => "voxim-sekai-raw-export-v1",
      "atlas_id" => "sekai-raw-test",
      "tile_size_m" => tile_size_m,
      "grid_step_m" => grid_step_m,
      "samples_per_side" => side,
      "sea_level_m" => 64,
      "tile_grid" => [0, 0, 0, 0]
    }

    File.write!(Path.join(raw_dir, "export_meta.json"), Jason.encode!(meta))

    {:ok, atlas} = SekaiAtlas.pack_raw_export(raw_dir, out_dir, compression_level: 3)
    assert atlas.atlas_id == "sekai-raw-test"
    assert atlas.tile_version == 1
    assert {:ok, loaded_raw} = SekaiAtlas.fetch_tile(atlas, {0, 0})
    assert loaded_raw == raw
  end

  test "SekaiAtlas v2（12 B/点）+ 矢量/放置分桶打包、损坏拒绝与 SekaiStore 全要素合成" do
    dir = tmp_dir("sekai_v2_full")
    raw_dir = Path.join(dir, "raw_v2")
    tiles_dir = Path.join(raw_dir, "tiles")
    vectors_dir = Path.join(raw_dir, "vectors")
    placements_dir = Path.join(raw_dir, "placements")
    atlas_dir = Path.join(dir, "atlas_v2")
    store_root = Path.join(dir, "store_v2")
    Enum.each([tiles_dir, vectors_dir, placements_dir], &File.mkdir_p!/1)

    side = 17
    n = side * side
    tile_size_m = 128
    grid_step_m = 8
    flag_road_flatten = Bitwise.bor(16, 64)

    # 构造 1 块 v2 17x17 瓦片（12 B/点）：
    # - gx <= 4：官道铺装(79)，高度 76m，富铜矿带(class=2, richness=14)
    # - gx > 4：冰川带(biome=10)，表雪(4)下冰(20)，高度 96m，灵炁矿脉(class=6, richness=14)
    {h_b, w_b, b_b, r_b, f_b, m_b, t_b, fl_b, min_b, sub_b} =
      Enum.reduce(0..(side - 1), {[], [], [], [], [], [], [], [], [], []}, fn _gz, acc ->
        Enum.reduce(0..(side - 1), acc, fn gx, {ha, wa, ba, ra, fa, ma, ta, fla, mina, suba} ->
          if gx <= 4 do
            {
              [<<76 * 16::16-little-signed>> | ha],
              [<<SekaiAtlas.no_water_q4()::16-little-signed>> | wa],
              [<<7>> | ba],
              [<<10>> | ra],
              [<<0>> | fa],
              [<<140>> | ma],
              [<<14::8-signed>> | ta],
              [<<flag_road_flatten>> | fla],
              [<<Bitwise.bor(Bitwise.bsl(14, 4), 2)>> | mina],
              [<<0x0A>> | suba]
            }
          else
            {
              [<<96 * 16::16-little-signed>> | ha],
              [<<SekaiAtlas.no_water_q4()::16-little-signed>> | wa],
              [<<10>> | ba],
              [<<14>> | ra],
              [<<0>> | fa],
              [<<110>> | ma],
              [<<-10::8-signed>> | ta],
              [<<0>> | fla],
              [<<Bitwise.bor(Bitwise.bsl(14, 4), 6)>> | mina],
              [<<0x24>> | suba]
            }
          end
        end)
      end)

    raw =
      [h_b, w_b, b_b, r_b, f_b, m_b, t_b, fl_b, min_b, sub_b]
      |> Enum.map(&(&1 |> Enum.reverse() |> IO.iodata_to_binary()))
      |> IO.iodata_to_binary()

    assert byte_size(raw) == n * 12
    File.write!(Path.join(tiles_dir, "t_0_0.vxatraw"), raw)

    File.write!(
      Path.join(vectors_dir, "v_0_0.json"),
      Jason.encode!(%{
        "bucket" => [0, 0],
        "bucket_size_m" => 4096,
        "rivers" => [
          %{"from_cell" => 1, "to_cell" => 2, "points" => [[0.0, 72.0, 0.0], [64.0, 70.0, 64.0]]}
        ],
        "roads" => [
          %{"id" => 1, "tier" => "trunk", "width_m" => 9.0, "points" => [[8.0, 8.0], [8.0, 96.0]]}
        ],
        "creeks" => [],
        "lakes" => []
      })
    )

    File.write!(
      Path.join(placements_dir, "p_0_0.json"),
      Jason.encode!(%{
        "bucket" => [0, 0],
        "bucket_size_m" => 4096,
        "settlements" => [
          %{"id" => 0, "tier" => "town", "name_zh" => "青岚", "x" => 16.0, "z" => 16.0}
        ],
        "passes" => [],
        "mineral_deposits" => [
          %{"species_id" => "copper", "grade" => "rich", "x" => 16.0, "z" => 32.0}
        ]
      })
    )

    meta = %{
      "schema" => "voxim-sekai-raw-export-v2",
      "tile_version" => 2,
      "bytes_per_sample" => 12,
      "coordinate_frame" => "+x_east_+z_south",
      "atlas_id" => "sekai-v2-test",
      "source_fingerprint_hex" => String.duplicate("ab", 32),
      "anchor_lat_deg" => 35.5,
      "anchor_lon_deg" => 120.25,
      "heading_deg" => 15.0,
      "horizontal_scale" => 4.0,
      "vertical_scale" => 0.5,
      "tile_size_m" => tile_size_m,
      "grid_step_m" => grid_step_m,
      "samples_per_side" => side,
      "sea_level_m" => 64,
      "tile_grid" => [0, 0, 0, 0],
      "vector_bucket_m" => 4096,
      "micro_detail_enabled" => true,
      "hydro_refinement_enabled" => true,
      "human_enabled" => true,
      "minerals_enabled" => true
    }

    File.write!(Path.join(raw_dir, "export_meta.json"), Jason.encode!(meta))

    {:ok, atlas} = SekaiAtlas.pack_raw_export(raw_dir, atlas_dir, compression_level: 3)
    on_exit(fn -> SekaiAtlas.reset_ram_cache(atlas) end)

    assert atlas.tile_version == 2
    assert atlas.bytes_per_sample == 12
    assert atlas.coordinate_frame == "+x_east_+z_south"
    assert atlas.heading_deg == 15.0
    assert {:ok, ^raw} = SekaiAtlas.fetch_tile(atlas, {0, 0})

    # 矢量与放置桶查询
    assert {:ok, [vec_bucket]} = SekaiAtlas.fetch_vectors_for_box(atlas, {0, 128}, {0, 128})
    assert length(vec_bucket["roads"]) == 1
    assert {:ok, [place_bucket]} = SekaiAtlas.fetch_placements_for_box(atlas, {0, 128}, {0, 128})
    assert hd(place_bucket["settlements"])["name_zh"] == "青岚"

    # 损坏矢量桶必须显式拒绝（不静默返回 nil）
    vxv_path = Path.join([atlas_dir, "vectors", "v_0_0.vxv"])
    orig_vxv = File.read!(vxv_path)
    prefix_len = byte_size(orig_vxv) - 1
    <<prefix::binary-size(^prefix_len), last::8>> = orig_vxv
    File.write!(vxv_path, <<prefix::binary, Bitwise.bxor(last, 1)::8>>)
    assert {:error, _} = SekaiAtlas.fetch_vector_bucket(atlas, {0, 0})
    File.write!(vxv_path, orig_vxv)

    # 通过 SekaiStore 合成 v2 L0，验证官道鹅卵石(79)与冰川表雪(4)/下冰(20)
    {:ok, store} =
      SekaiStore.open(
        root: store_root,
        atlas_dir: atlas_dir,
        extent: 128,
        bake_min_level: 3
      )

    {:ok, bytes, _header} = SekaiStore.read(store, 0, {0, 1, 0})
    {:ok, %{cells: cells}} = Payload.decode(bytes)

    cell_at = fn {wx, wy, wz} ->
      lx = wx - (0 * 64 - 1)
      ly = wy - (1 * 64 - 1)
      lz = wz - (0 * 64 - 1)
      idx = lx + 66 * (ly + 66 * lz)
      :binary.at(cells, idx * 2) + Bitwise.bsl(:binary.at(cells, idx * 2 + 1), 8)
    end

    # 官道区 (12, 75, 12)：精确表面 y=75 为鹅卵石(79)，y=74 为砂砾(6)，上方空气无树
    assert cell_at.({12, 75, 12}) == 79
    assert cell_at.({12, 74, 12}) == 6
    assert cell_at.({12, 76, 12}) == 0

    # 冰川区 (52, y, 52)：表层雪(4)、下层冰(20)
    top_y = Enum.find(105..88//-1, fn y -> cell_at.({52, y, 52}) != 0 end)
    assert cell_at.({52, top_y, 52}) == 4
    assert cell_at.({52, top_y - 1, 52}) == 20

    # 回归断言：ensure_tables/0 必须同时初始化磁盘 LRU 表，避免短命 bake Task 退出后销毁该表
    assert :ok == SekaiStore.ensure_tables()
    assert :ets.whereis(:voxel_region_disk_lru) != :undefined
  end
end
