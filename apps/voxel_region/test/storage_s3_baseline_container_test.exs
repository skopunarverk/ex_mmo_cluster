defmodule VoxelRegion.StorageS3BaselineContainerTest do
  @moduledoc """
  切片 S3 契约与反例测试（Docs/Testing.md §2.1 & §2.2）：
  1. `ColumnBoundsIndex`（`col_bounds.vxb`）：正负坐标、大 `u16` 省区无溢出往返、损坏显式拒绝、
     与旧 `index.etf` 前向兼容读取、与 `Native.column_bounds` 抽样全等、off-heap 二进制零拷贝 `project_view`。
  2. `BaselineShard`（`8×8` XZ 线性分片容器）：负坐标分片归属、增量合并发布无 `.tmp` 残留、
     损坏分片显式返回 `:invalid_cache`（绝不静默伪装空气）、兼容读取历史散落 `.vxr`。
  3. `L1/L2` 退出强制预烘 + `BaselineCacheLru` 有界磁盘 LRU：
     无 `L1/L2` 预烘文件即可通过就绪门；按需读取 `L0/L1/L2` 超出预算时按 LRU 淘汰最冷文件
     （保护近期 `touch` 的热块），淘汰后重读确定性重算且载荷字节与 hash 严格不变；
     跨重启 ETS 重置后仍能从磁盘回填并严守预算。
  """
  use ExUnit.Case, async: false

  alias MmoContracts.Voxel.Codec
  alias MmoContracts.VoxelMaterialCatalog

  alias VoxelRegion.{
    Bake,
    BaselineCacheLru,
    BaselineShard,
    ColumnBoundsIndex,
    GeneratedStore,
    Native
  }

  @manifest %{
    "schema" => "voxim-worldgen-v1",
    "kernel" => "worldgen_density_v3@1",
    "materials" => VoxelMaterialCatalog.table(),
    "world_half_extent_m" => 64,
    "seed" => 1337,
    "min_height" => -200,
    "sea_level" => 326,
    "max_height" => 586,
    "soil_depth" => 4,
    "lowland_amplitude" => 381.77066,
    "mountain_amplitude" => 1223.743774,
    "cave_max_depth" => 96
  }

  setup_all do
    template =
      Path.join(
        System.tmp_dir!(),
        "voxel_storage_s3_baked_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(template)
    manifest_path = Path.join(template, "worldgen.json")
    File.write!(manifest_path, Jason.encode!(@manifest))
    {:ok, store} = GeneratedStore.open(root: template, manifest_path: manifest_path)
    {:ok, baked, stats} = Bake.run(store)

    on_exit(fn -> File.rm_rf!(template) end)

    %{
      template: template,
      baked_cv_hex: GeneratedStore.hex(baked.content_version),
      bake_stats: stats
    }
  end

  setup %{template: template, baked_cv_hex: cv_hex} do
    root =
      Path.join(
        System.tmp_dir!(),
        "voxel_storage_s3_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    manifest_path = Path.join(root, "worldgen.json")
    File.write!(manifest_path, Jason.encode!(@manifest))

    baked_root = Path.join(root, "baked")
    File.mkdir_p!(baked_root)
    baked_manifest = Path.join(baked_root, "worldgen.json")
    File.write!(baked_manifest, Jason.encode!(@manifest))
    File.cp_r!(Path.join(template, cv_hex), Path.join(baked_root, cv_hex))

    on_exit(fn -> File.rm_rf!(root) end)

    %{
      root: root,
      manifest_path: manifest_path,
      baked_root: baked_root,
      baked_manifest: baked_manifest
    }
  end

  describe "ColumnBoundsIndex (col_bounds.vxb)" do
    test "round-trips negative coords, negative heights, and full u16 province range losslessly" do
      bounds = %{
        {1, -2, -2} => {-450, 912, 0, 65_535},
        {1, -2, -1} => {-120, 340, 12_345, 54_321},
        {1, -1, -2} => {0, 0, 32_768, 65_535},
        {1, -1, -1} => {-100_000, 100_000, 1, 2},
        {3, 0, 0} => {-200, 586, 100, 40_000}
      }

      idx = ColumnBoundsIndex.from_bounds_map(128, bounds)
      bin = ColumnBoundsIndex.encode(idx)
      assert {:ok, decoded} = ColumnBoundsIndex.decode(bin)
      assert decoded == idx
      assert ColumnBoundsIndex.count(decoded) == 5
      assert ColumnBoundsIndex.levels(decoded) == [1, 3]

      for {{level, rx, rz}, expected} <- bounds do
        assert ColumnBoundsIndex.fetch(decoded, level, rx, rz) == {:ok, expected}
      end

      assert ColumnBoundsIndex.fetch(decoded, 1, 0, 0) == :error
      assert ColumnBoundsIndex.fetch(decoded, 2, 0, 0) == :error
    end

    test "rejects bad magic, unsupported version, truncated directory, and data size mismatch" do
      idx = ColumnBoundsIndex.from_bounds_map(64, %{{3, 0, 0} => {-10, 20, 0, 1}})
      bin = ColumnBoundsIndex.encode(idx)

      assert {:error, :invalid_col_bounds_index} =
               ColumnBoundsIndex.decode("NOPE" <> binary_part(bin, 4, byte_size(bin) - 4))

      assert {:error, {:unsupported_version, 2}} = ColumnBoundsIndex.decode(<<"VXCB", 2, 0::64>>)

      assert {:error, :truncated_directory} =
               ColumnBoundsIndex.decode(<<"VXCB", 1, 64::32-little, 2, 0::32>>)

      assert {:error, :truncated_data} =
               ColumnBoundsIndex.decode(binary_part(bin, 0, byte_size(bin) - 1))

      assert {:error, :data_size_mismatch} = ColumnBoundsIndex.decode(bin <> <<0>>)
    end

    test "GeneratedStore loads legacy index.etf transparently and converts on write_index", %{
      root: root,
      manifest_path: manifest_path
    } do
      {:ok, store} = GeneratedStore.open(root: root, manifest_path: manifest_path)
      assert store.index == nil

      # 手工写旧格式 baseline/index.etf，验证前向兼容打开
      legacy_bounds =
        for level <- 1..5, {rx, rz} <- GeneratedStore.columns(store, level), into: %{} do
          {{level, rx, rz}, Native.column_bounds(level, {rx, rz}, store.config)}
        end

      File.mkdir_p!(Path.dirname(store.legacy_index_path))

      File.write!(
        store.legacy_index_path,
        :erlang.term_to_binary(%{extent: store.extent, bounds: legacy_bounds})
      )

      {:ok, reopened} = GeneratedStore.open(root: root, manifest_path: manifest_path)
      assert %ColumnBoundsIndex{} = reopened.index
      assert GeneratedStore.index_count(reopened) == map_size(legacy_bounds)

      # 与 Native.column_bounds 逐列核对一致
      for {{level, rx, rz}, expected} <- legacy_bounds do
        assert GeneratedStore.bounds(reopened, level, {rx, rz}) == expected
      end

      # ColumnBoundsIndex 本身是单一 off-heap refc binary，project_view 零拷贝直返
      assert GeneratedStore.project_view(reopened, [{3, {0, 0, 0}}]).index == reopened.index

      # write_index 落盘为 col_bounds.vxb 且尺寸小于旧 index.etf
      written = GeneratedStore.write_index(reopened)
      assert File.exists?(written.index_path)
      assert File.stat!(written.index_path).size < File.stat!(store.legacy_index_path).size
    end
  end

  describe "BaselineShard (8x8 XZ shard pack)" do
    test "maps negative and positive coords into deterministic 8x8 shards and merges upserts atomically",
         %{
           root: root
         } do
      assert BaselineShard.shard_coord({0, 5, 0}) == {0, 0}
      assert BaselineShard.shard_coord({7, -2, 7}) == {0, 0}
      assert BaselineShard.shard_coord({8, 0, 0}) == {1, 0}
      assert BaselineShard.shard_coord({-1, 0, -1}) == {-1, -1}
      assert BaselineShard.shard_coord({-8, 0, -9}) == {-1, -2}

      path = BaselineShard.shard_path(root, 3, {-1, 2, -1})

      assert :ok =
               BaselineShard.upsert_shard(path, [
                 {{-1, 2, -1}, "payload_a"},
                 {{-2, 0, -1}, "payload_b"}
               ])

      assert {:ok, "payload_a"} = BaselineShard.read_region(root, 3, {-1, 2, -1})
      assert {:ok, "payload_b"} = BaselineShard.read_region(root, 3, {-2, 0, -1})
      assert {:error, :not_found} = BaselineShard.read_region(root, 3, {-1, 9, -1})

      # 增量合并新条目并覆盖旧条目，不丢原有兄弟条目，不留 .tmp 文件
      assert :ok =
               BaselineShard.upsert_shard(path, [
                 {{-1, 2, -1}, "payload_a2"},
                 {{-3, 1, -4}, "payload_c"}
               ])

      assert {:ok, "payload_a2"} = BaselineShard.read_region(root, 3, {-1, 2, -1})
      assert {:ok, "payload_b"} = BaselineShard.read_region(root, 3, {-2, 0, -1})
      assert {:ok, "payload_c"} = BaselineShard.read_region(root, 3, {-3, 1, -4})

      assert path |> Path.dirname() |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".tmp")) ==
               []
    end

    test "corrupt L3+ shard is explicitly rejected as :invalid_cache rather than returning air or regenerating",
         %{
           baked_root: baked_root,
           baked_manifest: baked_manifest
         } do
      {:ok, baked} = GeneratedStore.open(root: baked_root, manifest_path: baked_manifest)

      [ry | _] = Native.mixed_rows(3, GeneratedStore.bounds(baked, 3, {0, 0}), baked.config)
      coord = {0, ry, 0}
      assert {:ok, valid_bytes, _} = GeneratedStore.read(baked, 3, coord)

      shard = BaselineShard.shard_path(baked.world_dir, 3, coord)
      File.write!(shard, "CORRUPTED_SHARD_BYTES")

      assert {:error, :invalid_cache} = GeneratedStore.read(baked, 3, coord)
      assert {:error, :invalid_cache} = GeneratedStore.ensure(baked, 3, coord)

      # 删掉坏分片后可兼容读取历史散落 .vxr（前向兼容验证）
      File.rm!(shard)
      loose = GeneratedStore.path(baked, 3, coord)
      File.mkdir_p!(Path.dirname(loose))
      File.write!(loose, valid_bytes)
      assert {:ok, ^valid_bytes, _} = GeneratedStore.read(baked, 3, coord)
    end
  end

  describe "L0-L2 on-demand synthesis + BaselineCacheLru bounded disk cache" do
    test "readiness gate succeeds without L1/L2 files; LRU evicts coldest region and deterministic re-read preserves exact bytes & hash",
         %{
           root: root,
           manifest_path: manifest_path,
           baked_root: baked_root,
           baked_manifest: baked_manifest,
           bake_stats: stats
         } do
      {:ok, baked} = GeneratedStore.open(root: baked_root, manifest_path: baked_manifest)

      # 1. 无任何 L1/L2 文件即过就绪门
      assert stats.bake_min_level == 3
      assert MapSet.size(GeneratedStore.present(baked, 1)) == 0
      assert MapSet.size(GeneratedStore.present(baked, 2)) == 0

      # 2. L1 与 L2 mixed 区域无需预烘即可按需读取，且与 Native.generate_region 逐字节一致
      [l1_ry | _] = Native.mixed_rows(1, GeneratedStore.bounds(baked, 1, {0, 0}), baked.config)
      [l2_ry | _] = Native.mixed_rows(2, GeneratedStore.bounds(baked, 2, {0, 0}), baked.config)
      assert {:ok, l1_bytes, _} = GeneratedStore.read(baked, 1, {0, l1_ry, 0})
      {:ok, _, l1_raw} = Codec.decode_payload_body(l1_bytes)
      assert l1_raw == Native.generate_region(1, {0, l1_ry, 0}, baked.config)

      assert {:ok, l2_bytes, _} = GeneratedStore.read(baked, 2, {0, l2_ry, 0})
      {:ok, _, l2_raw} = Codec.decode_payload_body(l2_bytes)
      assert l2_raw == Native.generate_region(2, {0, l2_ry, 0}, baked.config)

      # 3. 带极小磁盘 LRU 预算重新打开独立世界，验证按访问顺序淘汰最冷块 + 重读 hash 不变
      lru_root = Path.join(root, "lru_world")
      File.mkdir_p!(lru_root)
      {:ok, probe_store} = GeneratedStore.open(root: lru_root, manifest_path: manifest_path)

      # 先测 4 个 L0 mixed 区域的实际体积，把预算设在刚好容纳 2.5 个文件，确保必然触发淘汰
      coords =
        for rx <- 0..3 do
          [ry | _] =
            Native.mixed_rows(
              0,
              GeneratedStore.bounds(probe_store, 0, {rx, 0}),
              probe_store.config
            )

          {rx, ry, 0}
        end

      [c0, c1, c2, c3] = coords
      {:ok, b0, h0} = GeneratedStore.read(probe_store, 0, c0)
      {:ok, b1, h1} = GeneratedStore.read(probe_store, 0, c1)
      # 清理探针并带精确预算开启有界 LRU
      for c <- [c0, c1], do: File.rm(GeneratedStore.path(probe_store, 0, c))
      BaselineCacheLru.reset(probe_store.world_dir)

      budget = byte_size(b0) + byte_size(b1) + 1_024

      {:ok, lru_store} =
        GeneratedStore.open(root: lru_root, manifest_path: manifest_path, cache_max_bytes: budget)

      # 写入 c0, c1 -> 都在预算内
      assert {:ok, ^b0, ^h0} = GeneratedStore.read(lru_store, 0, c0)
      assert {:ok, ^b1, ^h1} = GeneratedStore.read(lru_store, 0, c1)
      assert File.exists?(GeneratedStore.path(lru_store, 0, c0))
      assert File.exists?(GeneratedStore.path(lru_store, 0, c1))

      # 再次读取 c0（touch，令 c0 比 c1 更热），然后读取 c2 触发超预算淘汰 -> c1 应最先被淘汰，c0 保留！
      assert {:ok, ^b0, ^h0} = GeneratedStore.read(lru_store, 0, c0)
      assert {:ok, b2, _h2} = GeneratedStore.read(lru_store, 0, c2)
      assert File.exists?(GeneratedStore.path(lru_store, 0, c2))
      refute File.exists?(GeneratedStore.path(lru_store, 0, c1))
      assert BaselineCacheLru.stats(lru_store.world_dir).bytes <= budget

      # 4. 重读被淘汰的 c1：必须确定性重算并返回逐字节相同载荷与相同 hash
      gens_before = GeneratedStore.generated(lru_store)
      assert {:ok, b1_again, h1_again} = GeneratedStore.read(lru_store, 0, c1)
      assert GeneratedStore.generated(lru_store) == gens_before + 1
      assert b1_again == b1
      assert h1_again.hash == h1.hash

      # 5. 模拟冷重启（清空 ETS 元数据）：再写 c3 会先回填磁盘文件并继续遵守预算
      BaselineCacheLru.reset(lru_store.world_dir)
      assert {:ok, _b3, _h3} = GeneratedStore.read(lru_store, 0, c3)
      assert BaselineCacheLru.stats(lru_store.world_dir).bytes <= max(budget, byte_size(b2))
      assert File.exists?(GeneratedStore.path(lru_store, 0, c3))
    end
  end
end
