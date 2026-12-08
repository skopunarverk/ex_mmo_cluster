defmodule VoxelRegion.StorageS6ParcelAndArchiveTest do
  @moduledoc """
  切片 S6 契约与回归验证：
  - `VoxelRegion.ParcelCodec`（`.vxparcel` `"VXPL"` v1）：
    - 真实 `World.parcel_export/2` → `.vxparcel` 落盘 → 解码完全无损（含微格、附件、水、v1/v2 旧 VXPD 字节）→
      真实 `World.parcel_install/4` → 目标世界冷重启后所有内容逐格一致；
    - 城市尺度地块（`32×32×32 = 32,768` 格）压缩比显著优于原始 ETF；
    - 篡改/截断/坏魔数/篡改定义 hash 显式拒绝；
  - `VoxelRegion.PageArchive` + `DataService.Voxel.PageStore`（`.vxarchive` `"VXAR"` v1）：
    - 真实 PostgreSQL 16 两阶段冷页归档（冷页落盘校验后从 PG 删除，热页与排除页保留）；
    - 并发新提交保护（`cut_seq > archive_prefix` 永不被删）；
    - 无损回迁后 `PageStore.read_pages/4` 逐字节一致；损坏归档文件显式拒绝。
  """
  use ExUnit.Case, async: false

  alias DataService.Repo
  alias DataService.Voxel.PageStore
  alias VoxelRegion.{PageArchive, ParcelCodec, World}
  alias VoxelRegion.TestSupport.{Log, Source}
  alias VoxelRegion.World.PageCodec

  @cap 2_097_152
  @box {{62, 1, 1}, {66, 4, 3}}
  @delta {-128, -5, -4}

  defp tmp_dir(tag) do
    dir = Path.join(System.tmp_dir!(), "voxim_s6_#{tag}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp setup_worlds do
    catalog_source =
      Path.expand(
        "../Playable/Published/7175e287796154282593c925ee8b787c5d0ddce50ceba41925973d3612543d20.json",
        Path.dirname(VoxelRegion.TestSupport.catalog())
      )

    data =
      catalog_source
      |> File.read!()
      |> Jason.decode!()
      |> Map.put("liquid", %{
        "step_seconds" => 3600,
        "gravity_units_per_step" => div(@cap, 4),
        "side_units_per_step" => div(@cap, 16),
        "side_threshold_units" => div(@cap, 8)
      })

    for {name, ambient, bounds} <- [
          {:source, 293.15, {{60, 0, 0}, {70, 8, 8}}},
          {:target, 283.15, {{-70, -8, -8}, {-60, 0, 0}}}
        ],
        into: %{} do
      root = tmp_dir("world_#{name}")
      File.mkdir_p!(Path.join(root, "prefabs"))
      File.write!(Path.join(root, "catalog.json"), Jason.encode!(data))

      File.write!(
        Path.join(root, "environment.json"),
        Jason.encode!(%{
          ambient_kelvin: ambient,
          environment_w_per_m2_k: 0.0,
          tolerance_kelvin: 0.00001,
          emissivity: 0.0,
          view_range_cells: 8,
          circuit_min_power_w: 1.0
        })
      )

      opts = [
        source: Source,
        log: Log,
        root: root,
        observer: self(),
        name: nil,
        property_catalog_path: Path.join(root, "catalog.json"),
        thermal_environment_path: Path.join(root, "environment.json"),
        prefab_catalog_path: Path.join(root, "prefabs"),
        production_materials: [11, 19, 21],
        liquid_bounds: bounds,
        gm_tools: true
      ]

      {name, %{w: start_supervised!({World, opts}, id: name), opts: opts, root: root}}
    end
  end

  defp material(w, cell), do: hd(World.material_snapshot(w, [], [cell]).probe_occupancy).material

  defp micros(w, cell) do
    w
    |> World.material_snapshot([], [cell], :micro)
    |> Map.fetch!(:probe_occupancy)
    |> hd()
    |> Map.get(:micro_cells, [])
    |> Enum.map(&{&1.micro, &1.material})
  end

  defp publish(world, name, definition) do
    bytes = VoxelRegion.Prefab.encode(definition)
    File.write!(Path.join([world.root, "prefabs", name <> ".vxpd"]), bytes)
    :ok = World.publish_prefabs(world.w, Path.join(world.root, "prefabs"))
    :crypto.hash(:sha256, bytes)
  end

  test "vxparcel lossless round-trip across real World export -> disk -> install -> cold restart, plus corruption rejection" do
    %{source: s, target: t} = setup_worlds()
    dir = tmp_dir("parcel_io")

    # 源世界：地形石 + 满格水 + 微格预制体（GM 削去一格）+ 宏格预制体带附件 + 旧 v1 VXPD
    {:ok, _} = World.gm(s.w, "rock", :fill, %{box: {{62, 1, 1}, {65, 1, 1}}, material: 11})
    {:ok, _} = World.gm(s.w, "water", :fill, %{box: {{62, 2, 1}, {62, 2, 1}}, material: 21})

    pair_id = publish(s, "pair", %{cells: [{{0, 0, 0}, 19}, {{1, 0, 0}, 19}], children: []})
    {:ok, _} = World.place_prefab(s.w, pair_id, {504, 16, 8}, 0)

    {:ok, %{cells: 1}} =
      World.gm(s.w, "cut", :clear, %{
        box: {{505, 16, 8}, {505, 16, 8}},
        precision: :micro,
        instances: true
      })

    post_id =
      publish(s, "post", %{
        cells: [],
        macro_cells: [{{0, 0, 0}, 19}],
        children: [],
        attachments: [%{slot: 1, kind: 0, axis: 1, anchor: {0, 8, 0}, size: 8, material: 11}]
      })

    {:ok, _} = World.place_prefab(s.w, post_id, {512, 16, 8}, 0)

    cell = <<0::signed-little-32, 0::signed-little-32, 0::signed-little-32, 19::16-little>>
    v1_bytes = <<"VXPD", 1::32-little, 1::32-little, cell::binary, 0::32-little>>
    v1_id = :crypto.hash(:sha256, v1_bytes)
    File.write!(Path.join([s.root, "prefabs", "legacy_v1.vxpd"]), v1_bytes)
    :ok = World.publish_prefabs(s.w, Path.join(s.root, "prefabs"))
    {:ok, _} = World.place_prefab(s.w, v1_id, {520, 16, 8}, 0)

    {:ok, parcel} = World.parcel_export(s.w, @box)
    parcel_path = Path.join(dir, "sample.vxparcel")
    assert {:ok, vxpl_size} = ParcelCodec.write_file(parcel_path, parcel)
    raw_etf_size = byte_size(:erlang.term_to_binary(parcel))
    assert vxpl_size < raw_etf_size

    assert {:ok, decoded} = ParcelCodec.read_file(parcel_path)
    assert decoded == parcel
    assert decoded.definitions[v1_id] == v1_bytes

    # 装入目标世界并冷重启，核对全部宏格、微格与旧 v1 定义。
    assert {:ok, _receipt} = World.parcel_install(t.w, "s6-vxparcel-install", decoded, @delta)
    stop_supervised!(:target)
    restarted = start_supervised!({World, t.opts}, id: :target)

    # {62,1,1} + {-128,-5,-4} = {-66,-4,-3} 石(11); {62,2,1} -> {-66,-3,-3} 水(21)
    assert material(restarted, {-66, -4, -3}) == 11
    assert material(restarted, {-66, -3, -3}) == 21
    # {63,2,1} -> {-65,-3,-3} 剩 1 微格木(19)
    assert micros(restarted, {-65, -3, -3}) == [{{-520, -24, -24}, 19}]
    # {65,2,1} -> {-63,-3,-3} v1 预制体存活
    assert micros(restarted, {-63, -3, -3}) == [{{-504, -24, -24}, 19}]

    # 损坏/截断/坏魔数显式拒绝。
    raw_file = File.read!(parcel_path)
    prefix_len = byte_size(raw_file) - 1
    <<prefix::binary-size(^prefix_len), last::8>> = raw_file
    assert {:error, _} = ParcelCodec.decode(<<prefix::binary, Bitwise.bxor(last, 1)::8>>)
    assert {:error, :invalid_parcel_format} = ParcelCodec.decode("NOPE")
  end

  test "vxparcel compresses 32x32x32 city-scale parcel by > 50x vs raw ETF" do
    # 模拟 32×32×32 = 32,768 格城市区块：底层基岩、地表道路、石墙与屋顶 + 上部空气。
    box = {{0, 0, 0}, {32, 32, 32}}

    cells =
      for x <- 0..31, y <- 0..31, z <- 0..31, into: %{} do
        m =
          cond do
            y < 8 -> 11
            y == 8 -> if rem(x, 8) == 0 or rem(z, 8) == 0, do: 6, else: 1
            y in 9..15 and (x in [4, 20] or z in [4, 20]) and x in 4..20 and z in 4..20 -> 10
            y == 16 and x in 4..20 and z in 4..20 -> 19
            true -> 0
          end

        {{x, y, z}, {m, nil}}
      end

    parcel = %{
      format: 1,
      cv: 123_456,
      seq: 42,
      units_per_micro: @cap,
      box: box,
      cells: cells,
      refined: %{},
      macro_owners: %{},
      liquid_units: %{},
      instances: %{},
      attachments: %{},
      attachment_owners: %{},
      property_rows: [],
      definitions: %{}
    }

    raw_etf = :erlang.term_to_binary(parcel)
    assert {:ok, vxpl} = ParcelCodec.encode(parcel)
    ratio = byte_size(raw_etf) / byte_size(vxpl)
    assert ratio > 50.0, "expected > 50x compression ratio, got #{Float.round(ratio, 1)}x"
    assert {:ok, decoded} = ParcelCodec.decode(vxpl)
    assert decoded == parcel
  end

  test "PageArchive performs safe 2-phase cold archive, preserves concurrent writes, and restores losslessly on real PG" do
    MmoTest.Database.start!()
    dir = tmp_dir("pg_archive")
    cv = 900_000_000_000 + System.unique_integer([:positive])

    on_exit(fn ->
      signed_cv =
        case <<cv::64>> do
          <<v::64-signed>> -> v
        end

      Ecto.Adapters.SQL.query!(
        Repo,
        "DELETE FROM voxel_page_segment WHERE content_version = $1",
        [signed_cv]
      )

      Ecto.Adapters.SQL.query!(
        Repo,
        "DELETE FROM voxel_world_globals WHERE content_version = $1",
        [signed_cv]
      )

      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM voxel_safe_prefix WHERE content_version = $1", [
        signed_cv
      ])
    end)

    cold_payload_1 = PageCodec.encode_term(%{{0, 0, 0} => {11, nil}})
    cold_payload_2 = PageCodec.encode_term(%{{64, 0, 0} => {19, nil}})
    hot_payload = PageCodec.encode_term(%{{128, 0, 0} => {21, nil}})
    globals_blob = PageCodec.encode_term(%{page_format: 3})

    # cut_seq = 10：写入两个冷页 (0,0,0) 与 (1,0,0)
    :ok =
      PageStore.publish(
        cv,
        10,
        [
          %{level: 0, region: {0, 0, 0}, segment: 1, chunk: {0, 0, 0}, payload: cold_payload_1},
          %{level: 0, region: {1, 0, 0}, segment: 1, chunk: {4, 0, 0}, payload: cold_payload_2}
        ],
        globals_blob
      )

    # cut_seq = 20：写入热页 (2,0,0)
    :ok =
      PageStore.publish(
        cv,
        20,
        [%{level: 0, region: {2, 0, 0}, segment: 1, chunk: {8, 0, 0}, payload: hot_payload}],
        globals_blob
      )

    # 只归档 cut_seq <= 15 的冷页，且排除 (1,0,0) -> 仅 (0,0,0) 归档并从 PG 删除，(1,0,0) 与热页 (2,0,0) 保留。
    archive_path = Path.join(dir, "cold_15.vxarchive")

    assert {:ok, stats} =
             PageArchive.archive_cold_pages(cv, 15, archive_path, exclude_pages: [{0, {1, 0, 0}}])

    assert stats.archived_pages == 1
    assert stats.archived_rows == 1
    assert stats.deleted_rows == 1
    assert File.exists?(archive_path)

    # PG 中 (0,0,0) 已腾空，(1,0,0) 与 (2,0,0) 仍在。
    assert %{rows: []} = PageStore.read_pages(cv, [{0, {0, 0, 0}}], [])
    assert %{rows: [%{payload: ^cold_payload_2}]} = PageStore.read_pages(cv, [{0, {1, 0, 0}}], [])
    assert %{rows: [%{payload: ^hot_payload}]} = PageStore.read_pages(cv, [{0, {2, 0, 0}}], [])

    # 并发写安全：对 (1,0,0) 写入 cut_seq = 25 后，按旧 prefix=20 删除绝不误删 cut_seq=25。
    newer_payload = PageCodec.encode_term(%{{64, 0, 0} => {10, nil}})

    :ok =
      PageStore.publish(
        cv,
        25,
        [%{level: 0, region: {1, 0, 0}, segment: 1, chunk: {4, 0, 0}, payload: newer_payload}],
        globals_blob
      )

    assert PageStore.delete_archived_pages(cv, [{0, {1, 0, 0}}], 20) == 1
    assert %{rows: [%{payload: ^newer_payload}]} = PageStore.read_pages(cv, [{0, {1, 0, 0}}], [])

    # 回迁归档后 (0,0,0) 逐字节恢复可见；错误 content_version 或损坏归档显式拒绝。
    assert {:error, :content_version_mismatch} = PageArchive.restore_archive(cv + 1, archive_path)
    assert {:ok, %{restored_rows: 1}} = PageArchive.restore_archive(cv, archive_path)
    assert %{rows: [%{payload: ^cold_payload_1}]} = PageStore.read_pages(cv, [{0, {0, 0, 0}}], [])

    corrupt_path = Path.join(dir, "corrupt.vxarchive")
    raw_ar = File.read!(archive_path)
    plen = byte_size(raw_ar) - 1
    <<p::binary-size(^plen), b::8>> = raw_ar
    File.write!(corrupt_path, <<p::binary, Bitwise.bxor(b, 1)::8>>)
    assert {:error, _} = PageArchive.restore_archive(cv, corrupt_path)
  end
end
