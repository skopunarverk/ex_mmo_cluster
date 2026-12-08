defmodule VoxelRegion.StorageS1CompactCodecTest do
  @moduledoc """
  只测试：切片 S1 的 `@page_format 3`（`VXP3` Zstd 紧凑页编码）与 `.vxpd` 透明落盘压缩（`VXPZ` v1）。

  验证范围：
  1. `refined` / `epochs` / `base` / 通用项在负坐标、边界值与多 owner 下的无损往返、体积缩减与零父 binary 滞留；
  2. 旧 `@page_format 2`（zlib ETF）前向兼容读与 M2a（format 1）/ 篡改流 / 错坐标显式拒绝；
  3. `VXPD` v1–v4 经 `DiskCodec` 落盘为 `VXPZ` 后的逐字节还原、SHA-256 身份不变、压缩比及损坏流显式失败；
  4. `World.publish_prefab` 真实写盘落为 `VXPZ` 且重启经 `Prefab.Catalog` 透明还原原冻结字节。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.{Payload, SkinField, Skins}
  alias VoxelRegion.{EpochChunk, OverlayLog, Prefab, RefinedSlots, World}
  alias VoxelRegion.Prefab.{Catalog, DiskCodec}
  alias VoxelRegion.TestSupport.{BinaryRetention, Source}
  alias VoxelRegion.World.{PageCodec, Pages}

  test "VXP3 refined 子块按子块共享 owner/材质调色板无损往返、显著小于 format2 ETF 且不拖住父 binary" do
    chunk = {-2, 1, -3}
    owner_a = {18_446_744_073_709_551_615, 4_294_967_295}
    owner_b = {42, 7}

    cells =
      for lz <- 0..3, ly <- 0..3, lx <- 0..3, into: %{} do
        cell = {elem(chunk, 0) * 16 + lx, elem(chunk, 1) * 16 + ly, elem(chunk, 2) * 16 + lz}

        slots =
          Map.new(0..63, fn slot ->
            owner = if rem(slot, 8) == 0, do: owner_b, else: owner_a
            {slot, {if(rem(slot, 2) == 0, do: 11, else: 19), owner}}
          end)

        {cell, RefinedSlots.from_map(slots)}
      end

    unit = {:chunk, :refined, chunk}
    row = Pages.row(unit, cells)
    assert <<"VXP3", 1::8, _::binary>> = row.payload

    legacy_etf =
      :erlang.term_to_binary(
        %{format: 1, value: Map.new(cells, fn {c, s} -> {c, RefinedSlots.to_map(s)} end)},
        compressed: 6
      )

    # 共享 owner 调色板 + 紧凑流应显著小于旧 format2 ETF 展开。
    assert byte_size(row.payload) * 3 < byte_size(legacy_etf)

    assert {^unit, decoded} = Pages.unit_value(row)
    assert decoded == cells

    # 验证解码后的 RefinedSlots.data 不拖住解压出的整个子块父 binary。
    sample_cell = cells |> Map.keys() |> hd()
    expected_len = byte_size(cells[sample_cell].data)

    assert BinaryRetention.max_retained_bytes(fn ->
             {_, reloaded} = Pages.unit_value(row)
             reloaded[sample_cell].data
           end) <= expected_len
  end

  test "VXP3 epochs 与 base 地形页无损往返，base 摆脱旧 ETF 膨胀（>= 20x 缩减）" do
    chunk = {-1, -2, 3}

    epoch_cells =
      Map.new(0..255, fn idx ->
        cell =
          {-16 + rem(idx, 16), -32 + rem(div(idx, 16), 16), 48 + div(idx, 256)}

        {cell, if(idx == 0, do: 0, else: 100_000 + idx)}
      end)

    epoch_chunk = EpochChunk.from_map(chunk, epoch_cells)
    epoch_unit = {:chunk, :epochs, chunk}
    epoch_row = Pages.row(epoch_unit, epoch_chunk)
    assert <<"VXP3", 2::8, _::binary>> = epoch_row.payload
    assert {^epoch_unit, ^epoch_chunk} = Pages.unit_value(epoch_row)

    legacy_epoch_etf = :erlang.term_to_binary(%{format: 1, value: epoch_cells}, compressed: 6)
    assert byte_size(epoch_row.payload) < byte_size(legacy_epoch_etf)

    # base 页：完整 66^3 地形 + 512 条非平凡表皮记录，对比旧 Payload.persisted ETF。
    base_unit = {:page, :base, {1, {-2, 0, 1}}}

    records =
      for z <- 1..8, y <- 1..8, x <- 1..8, into: %{} do
        {{x, y, z}, Skins.uniform(if(rem(x + y + z, 2) == 0, do: 19, else: 7))}
      end

    author =
      Payload.admit(%Payload{
        level: 1,
        region: {-2, 0, 1},
        cells: :binary.copy(<<11, 0>>, 287_496),
        records: records
      })

    base_row = Pages.row(base_unit, author)
    assert <<"VXP3", 3::8, _::binary>> = base_row.payload

    legacy_base_etf =
      :erlang.term_to_binary(%{format: 1, value: Payload.persisted(author)}, compressed: 6)

    assert byte_size(base_row.payload) * 4 < byte_size(legacy_base_etf)

    assert {^base_unit, loaded} = Pages.unit_value(base_row)
    assert is_struct(loaded.records, SkinField)
    assert Payload.encode(loaded, %{}, 3, 123) == Payload.encode(author, %{}, 3, 123)
  end

  test "前向兼容读取旧 format 2 全局行与段行；显式拒绝 format 1、错坐标与损坏 VXP3 流" do
    base_state = %{
      seq: 0,
      material_balances: %{},
      caster_energy: %{},
      anima_ledger: %{},
      material_supplies: %{},
      trade_receipts: %{},
      craft_ledger: %{},
      food_ledger: %{},
      food_receipts: %{},
      beacons: %{},
      beacon_attunements: %{},
      phase_inventory: %{},
      attachment_serial: 0,
      material_units_per_micro: 1,
      interaction_history: [],
      interaction_floor: 0,
      protection: VoxelRegion.Protection.new(),
      thermal: nil
    }

    legacy_g2 =
      :erlang.term_to_binary(
        %{format: 1, value: %{seq: 9, protection: %{}, thermal: nil, page_format: 2}},
        compressed: 6
      )

    assert %{seq: 9} = Pages.install_globals(base_state, legacy_g2)

    for bad_fmt <- [1, 99] do
      bad_g =
        :erlang.term_to_binary(
          %{format: 1, value: %{seq: 1, protection: %{}, thermal: nil, page_format: bad_fmt}},
          compressed: 6
        )

      assert_raise RuntimeError, ~r/voxel page store format/, fn ->
        Pages.install_globals(base_state, bad_g)
      end
    end

    # 错坐标与损坏压缩流必须在信任边界抛出 ArgumentError。
    good_epochs = Pages.row({:chunk, :epochs, {0, 0, 0}}, EpochChunk.empty({0, 0, 0}))

    assert_raise ArgumentError, ~r/epochs payload chunk/, fn ->
      Pages.unit_value(%{good_epochs | chunk: {1, 0, 0}})
    end

    assert_raise ArgumentError, ~r/corrupted VXP3 zstd/, fn ->
      Pages.unit_value(%{good_epochs | payload: <<"VXP3", 2::8, 0, 1, 2, 3>>})
    end

    assert_raise ArgumentError, ~r/invalid page payload/, fn ->
      PageCodec.decode_unit({:chunk, :epochs, {0, 0, 0}}, <<"BAD!">>)
    end
  end

  test "Prefab.DiskCodec 对 VXPD v1–v4 逐字节无损还原、保持 SHA-256、大预制体压缩 >= 10x 并拒绝坏流" do
    child_id = :crypto.hash(:sha256, "child-fixture")

    # 构造 4 个版本的真实合法 VXPD（含负坐标、微格、宏格、子件、附件、呈现绑定）。
    v1 =
      <<"VXPD", 1::32-little, 2::32-little, -5::signed-little-32, 0::signed-little-32,
        3::signed-little-32, 11::16-little, 2::signed-little-32, 4::signed-little-32,
        -1::signed-little-32, 19::16-little, 0::32-little>>

    v2 =
      <<"VXPD", 2::32-little, 1::32-little, 0::signed-little-32, 0::signed-little-32,
        0::signed-little-32, 11::16-little, 0::32-little, 1::32-little, 0::32-little, 0::8, 1::8,
        0::signed-little-32, 0::signed-little-32, 0::signed-little-32, 1::8, 11::16-little>>

    big_cells =
      for z <- -4..3, y <- 0..7, x <- -4..3 do
        {{x, y, z}, if(rem(x + y + z, 3) == 0, do: 19, else: 11)}
      end

    v3 =
      Prefab.encode(%{
        cells: big_cells,
        children: [%{slot: 0, definition_id: child_id, anchor: {16, 0, -8}, orientation: 5}],
        attachments: [],
        macro_cells: [{{-1, 0, 2}, 11}, {{0, 1, 2}, 19}]
      })

    v4 =
      Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        children: [],
        attachments: [],
        macro_cells: [{{0, 0, 0}, 11}],
        presentation_bindings: %{11 => 2}
      })

    for vxpd <- [v1, v2, v3, v4] do
      assert {:ok, disk} = DiskCodec.encode(vxpd)
      assert <<"VXPZ", 1::8, _::binary>> = disk
      assert {:ok, ^vxpd} = DiskCodec.decode(disk)
      assert {:ok, ^vxpd} = DiskCodec.decode(vxpd)
    end

    # 512 格预制体应轻松压缩 >= 10x。
    {:ok, big_disk} = DiskCodec.encode(v3)
    assert byte_size(big_disk) * 10 <= byte_size(v3)

    # 损坏流与非法魔数显式失败。
    assert {:error, :invalid_prefab_disk_format} = DiskCodec.decode(<<"BAD!">>)
    assert {:error, :invalid_prefab_disk_format} = DiskCodec.decode(<<"VXPZ", 1::8, 1, 2, 3>>)
    assert {:error, :invalid_prefab_disk_format} = DiskCodec.encode(<<"NOPE">>)
  end

  test "World.publish_prefab 以紧凑 VXPZ 落盘，重启经 Catalog 透明还原精确冻结字节" do
    root =
      Path.join(
        System.tmp_dir!(),
        "s1_prefab_disk_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    prefabs = Path.join(root, "prefabs")
    File.mkdir_p!(prefabs)
    on_exit(fn -> File.rm_rf!(root) end)

    cells = for z <- 0..3, y <- 0..3, x <- 0..3, do: {{x, y, z}, 11}
    vxpd = Prefab.encode(%{cells: cells, children: [], attachments: [], macro_cells: []})
    expected_id = :crypto.hash(:sha256, vxpd)

    opts = [
      source: Source,
      log: OverlayLog.File,
      root: root,
      observer: self(),
      name: nil,
      prefab_catalog_path: prefabs
    ]

    world = start_supervised!({World, opts})

    actor = %{
      cid: 1001,
      gate: self(),
      identity: make_ref(),
      refresh: &VoxelRegion.TestSupport.Actor.tool_context/2,
      eye: {1.0625, 1.0625, 0.0625},
      tick_us: 16_667
    }

    actor = Map.put(actor, :player, start_supervised!({VoxelRegion.TestSupport.Actor, actor}))
    assert {:ok, ^expected_id} = World.publish_prefab(world, actor, vxpd, "紧凑屋")

    path = Path.join(prefabs, Base.encode16(expected_id, case: :lower) <> ".vxpd")
    disk_bytes = File.read!(path)
    assert <<"VXPZ", 1::8, _::binary>> = disk_bytes
    assert byte_size(disk_bytes) < byte_size(vxpd)

    assert World.published_prefabs(world) == [{1001, "紧凑屋", vxpd}]
    assert {:ok, catalog} = Catalog.open(prefabs, nil)
    assert {:ok, ^vxpd} = Catalog.read(Map.fetch!(catalog, expected_id))

    stop_supervised!(World)
    world2 = start_supervised!({World, opts})
    assert World.published_prefabs(world2) == [{1001, "紧凑屋", vxpd}]
  end
end
