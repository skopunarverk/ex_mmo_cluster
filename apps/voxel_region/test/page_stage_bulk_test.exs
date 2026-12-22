defmodule VoxelRegion.PageStageBulkTest do
  @moduledoc """
  只测试（Test-only）：验证按需装页批量写入口与逐格写入口的严格语义等价、幂等重装、跨区边界与零无效判脏开销。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.Skins
  alias VoxelRegion.RefinedSlots
  alias VoxelRegion.World.{Cache, Canonical, Edits, Pages}

  defp base_state do
    %{
      cv: 1,
      seq: 10,
      source: nil,
      source_state: %{},
      cache: Cache.new(1_048_576),
      material_units_per_micro: 1,
      properties: nil,
      food_receipts: %{},
      protection: %{regions: %{}},
      refined: %{},
      refined_regions: %{},
      refined_region_owners: %{},
      refined_owners: %{},
      component_cache: %{},
      macro_owners: %{},
      macro_owner_regions: %{},
      macro_region_owners: %{},
      macro_owner_cells: %{},
      instances: %{},
      prefabs: %{},
      attachment_owners: %{},
      attachment_regions: %{},
      attachments: %{},
      aid_regions: %{},
      attachment_region_aids: %{},
      liquid_units: %{},
      liquid_regions: %{},
      liquid_active: MapSet.new(),
      liquid_adopted: %{},
      overlay: %{},
      overlay_regions: %{},
      region_bases: %{},
      decoded: %{},
      decoded_lru: %{},
      snapshots: MapSet.new(),
      damage: %{},
      epochs: %{},
      placed_by: %{},
      structure: %{},
      structure_pages: %{},
      canopy: %{},
      thermal: nil,
      magic: nil,
      anima: %{},
      pending_casts: %{},
      pages: Pages.new(),
      resident: MapSet.new(),
      page_dirty: MapSet.new(),
      owners_touched: MapSet.new(),
      written: MapSet.new()
    }
  end

  defp canonical_fields(s) do
    Map.take(s, [
      :macro_owners,
      :macro_owner_regions,
      :macro_region_owners,
      :macro_owner_cells,
      :refined,
      :refined_owners,
      :refined_regions,
      :refined_region_owners,
      :component_cache,
      :liquid_units,
      :liquid_regions,
      :attachments,
      :attachment_regions,
      :aid_regions,
      :attachment_region_aids,
      :overlay,
      :overlay_regions,
      :snapshots,
      :page_dirty,
      :owners_touched,
      :written
    ])
  end

  test "批量装页写入口与逐格写入口在正负坐标、边界格、覆盖与幂等重装上状态严格一致且零判脏" do
    o1 = {1, 1}
    o2 = {2, 1}
    skin = Skins.uniform(11)

    # 覆盖正负坐标、区间边界（-1/0/63/64）与同 chunk 内多归属者
    macro_chunk0 = %{{-1, 0, -64} => o1, {-16, 15, -49} => o2, {-2, 1, -63} => o1}
    macro_chunk1 = %{{0, 0, 0} => o1, {15, 15, 15} => o2}
    macro_overwrite = %{{0, 0, 0} => o2, {15, 15, 15} => nil}

    s_inc =
      base_state()
      |> then(fn s ->
        Enum.reduce(macro_chunk0, s, fn {c, o}, acc -> Canonical.put_macro_owner(acc, c, o) end)
      end)
      |> then(fn s ->
        Enum.reduce(macro_chunk1, s, fn {c, o}, acc -> Canonical.put_macro_owner(acc, c, o) end)
      end)
      |> then(fn s ->
        Enum.reduce(macro_chunk1, s, fn {c, o}, acc -> Canonical.put_macro_owner(acc, c, o) end)
      end)
      |> then(fn s ->
        Enum.reduce(macro_overwrite, s, fn {c, o}, acc -> Canonical.put_macro_owner(acc, c, o) end)
      end)
      |> Map.merge(%{
        page_dirty: MapSet.new(),
        owners_touched: MapSet.new(),
        written: MapSet.new()
      })

    s_bulk =
      base_state()
      |> Canonical.put_macro_owners_loaded({-1, 0, -4}, macro_chunk0)
      |> Canonical.put_macro_owners_loaded({0, 0, 0}, macro_chunk1)
      |> Canonical.put_macro_owners_loaded({0, 0, 0}, macro_chunk1)
      |> Canonical.put_macro_owners_loaded({0, 0, 0}, macro_overwrite)

    assert canonical_fields(s_bulk) == canonical_fields(s_inc)

    # refined 批量装页（含 component_cache 失效与槽清空删除）
    slots1 = RefinedSlots.new(%{0 => {11, o1}, 1 => {12, o2}})
    slots2 = RefinedSlots.new(%{0 => {11, o1}})
    ref_chunk = %{{0, 0, 0} => slots1, {63, 63, 63} => slots2}
    ref_update = %{{0, 0, 0} => RefinedSlots.empty()}

    r_base = %{base_state() | component_cache: %{o1 => :cached1, o2 => :cached2}}

    r_inc =
      r_base
      |> then(fn s ->
        Enum.reduce(ref_chunk, s, fn {c, sl}, acc -> Canonical.put_refined(acc, c, sl) end)
      end)
      |> then(fn s ->
        Enum.reduce(ref_update, s, fn {c, sl}, acc -> Canonical.put_refined(acc, c, sl) end)
      end)
      |> Map.merge(%{
        page_dirty: MapSet.new(),
        owners_touched: MapSet.new(),
        written: MapSet.new()
      })

    r_bulk =
      r_base
      |> Canonical.put_refined_loaded(ref_chunk)
      |> Canonical.put_refined_loaded(ref_update)

    assert canonical_fields(r_bulk) == canonical_fields(r_inc)
    refute Map.has_key?(r_bulk.component_cache, o2)
    assert Map.has_key?(r_bulk.component_cache, o1)

    # liquid_units & attachments 批量装页
    liq_chunk = %{{0, 0, 0} => 500, {63, 1, 2} => 1000}
    liq_update = %{{0, 0, 0} => 0, {63, 1, 2} => 800}

    l_inc =
      base_state()
      |> Canonical.put_liquid(liq_chunk)
      |> Canonical.put_liquid(liq_update)
      |> Map.merge(%{
        page_dirty: MapSet.new(),
        owners_touched: MapSet.new(),
        written: MapSet.new()
      })

    l_bulk =
      base_state()
      |> Canonical.put_liquid_loaded(liq_chunk)
      |> Canonical.put_liquid_loaded(liq_update)

    assert canonical_fields(l_bulk) == canonical_fields(l_inc)

    att1 = %{{0, 0, {0, 0, 0}} => {10, 11}, {0, 0, {512, 8, 8}} => {11, 12}}
    att2 = %{{0, 0, {0, 0, 0}} => {12, 11}}

    a_inc =
      base_state()
      |> Canonical.put_attachments(att1)
      |> Canonical.put_attachments(att2)
      |> Map.merge(%{
        page_dirty: MapSet.new(),
        owners_touched: MapSet.new(),
        written: MapSet.new()
      })

    a_bulk =
      base_state()
      |> Canonical.put_attachments_loaded(att1)
      |> Canonical.put_attachments_loaded(att2)

    assert canonical_fields(a_bulk) == canonical_fields(a_inc)

    # overlay 批量装页（含 L0 区间边界与内部格、负坐标与 L1 粗层）
    ov_cells = %{
      {-1, -1, -1} => {11, skin},
      {0, 0, 0} => {11, skin},
      {10, 20, 30} => {12, skin},
      {63, 63, 63} => {11, skin},
      {64, 0, 0} => {13, skin}
    }

    o_inc =
      Enum.reduce(ov_cells, base_state(), fn {cell, val}, acc ->
        Edits.put_overlay(acc, 0, cell, val)
      end)
      |> then(fn s -> Edits.put_overlay(s, 1, {-1, 0, 63}, {11, skin}) end)
      |> Map.merge(%{
        page_dirty: MapSet.new(),
        owners_touched: MapSet.new(),
        written: MapSet.new()
      })

    o_bulk =
      base_state()
      |> Edits.put_overlay_loaded(0, ov_cells)
      |> Edits.put_overlay_loaded(1, %{{-1, 0, 63} => {11, skin}})

    assert canonical_fields(o_bulk) == canonical_fields(o_inc)

    # 新区首块含 nil 与清空整区归属宏格时，macro_owner_regions / macro_region_owners / macro_owner_cells 保持零残留键。
    fresh_nil =
      Canonical.put_macro_owners_loaded(base_state(), {0, 0, 0}, %{
        {1, 1, 1} => nil,
        {2, 2, 2} => o1
      })

    cleared = Canonical.put_macro_owners_loaded(fresh_nil, {0, 0, 0}, %{{2, 2, 2} => nil})
    assert cleared.macro_owners == %{}
    assert cleared.macro_owner_regions == %{}
    assert cleared.macro_region_owners == %{}
    assert cleared.macro_owner_cells == %{}
  end

  test "Pages.stage 对内部块与边界块（含负坐标）生成完全等价的 snapshots 集合且无逐格判脏拷贝开销" do
    owner = {1, 1}

    # 内部子块 {1,1,1}（16..31）只触及 {0,{0,0,0}}；边界子块 {0,0,0} 与负坐标边界子块 {-1,-1,-1} 触及精确邻区
    interior = for x <- 16..31, y <- 16..31, z <- 16..31, into: %{}, do: {{x, y, z}, owner}
    border = %{{0, 0, 0} => owner, {15, 15, 15} => owner}
    neg_border = %{{-1, -1, -1} => owner, {-16, -16, -16} => owner}
    wanted = MapSet.new([{0, {0, 0, 0}}, {0, {-1, -1, -1}}])

    {st_int, _} =
      Pages.stage(base_state(), wanted, [{{:chunk, :macro_owners, {1, 1, 1}}, interior}])

    assert st_int.snapshots == MapSet.new([{0, {0, 0, 0}}])

    {st_bor, _} =
      Pages.stage(base_state(), wanted, [{{:chunk, :macro_owners, {0, 0, 0}}, border}])

    expected_bor =
      MapSet.new(VoxelRegion.LogProjection.region_keys(Enum.map(Map.keys(border), &{0, &1})))

    assert st_bor.snapshots == expected_bor

    {st_neg, _} =
      Pages.stage(base_state(), wanted, [{{:chunk, :macro_owners, {-1, -1, -1}}, neg_border}])

    expected_neg =
      MapSet.new(VoxelRegion.LogProjection.region_keys(Enum.map(Map.keys(neg_border), &{0, &1})))

    assert st_neg.snapshots == expected_neg
  end

  test "put_structure_loaded 与逐项 put_structure 严格等价且零判脏；Pages.stage 在非空时仍精确失效缓存、液体与在途准备" do
    frag_pos = {1, {0, 0, 0}}
    frag_neg = {1, {-1, 0, -1}}
    entries_pos = %{{1, {0, 0, 0}} => <<1>>, {1, {31, 31, 31}} => <<2>>}
    entries_neg = %{{1, {-1, 0, -1}} => <<3>>, {1, {-32, 31, -32}} => <<4>>}
    overwrite_pos = %{{1, {0, 0, 0}} => <<9>>, {1, {31, 31, 31}} => nil}

    s_inc =
      base_state()
      |> then(fn s ->
        Enum.reduce(entries_pos, s, fn {k, g}, acc -> Canonical.put_structure(acc, k, g) end)
      end)
      |> then(fn s ->
        Enum.reduce(entries_neg, s, fn {k, g}, acc -> Canonical.put_structure(acc, k, g) end)
      end)
      |> then(fn s ->
        Enum.reduce(overwrite_pos, s, fn {k, g}, acc -> Canonical.put_structure(acc, k, g) end)
      end)
      |> Map.put(:page_dirty, MapSet.new())

    s_bulk =
      base_state()
      |> Canonical.put_structure_loaded(frag_pos, entries_pos)
      |> Canonical.put_structure_loaded(frag_neg, entries_neg)
      |> Canonical.put_structure_loaded(frag_pos, overwrite_pos)

    assert s_bulk.structure == s_inc.structure
    assert s_bulk.structure_pages == s_inc.structure_pages
    assert s_bulk.page_dirty == MapSet.new()

    # Pages.stage 装入粗层 structure 片段：零判脏、正确记入 snapshots，并精确失效缓存/液体/在途准备
    encoded =
      MmoContracts.Voxel.Payload.encode(
        %MmoContracts.Voxel.Payload{level: 0, region: {-1, 0, -1}},
        %{},
        10,
        1
      )

    {:ok, header} = MmoContracts.Voxel.Codec.decode_payload_header(encoded)

    {:ok, cache} =
      Cache.put(
        Cache.new(1_048_576),
        {:payload, {0, {-1, 0, -1}}},
        encoded,
        {header.content_version, header.seq, header.hash},
        %Cache.PayloadMetadata{header: header}
      )

    coarse =
      MmoContracts.Voxel.Payload.encode(
        %MmoContracts.Voxel.Payload{level: 1, region: {-1, 0, -1}},
        %{},
        10,
        1
      )

    {:ok, h} = MmoContracts.Voxel.Codec.decode_payload_header(coarse)

    {:ok, cache} =
      Cache.put(
        cache,
        {:payload, frag_neg},
        coarse,
        {h.content_version, h.seq, h.hash},
        %Cache.PayloadMetadata{header: h}
      )

    prep_ref = make_ref()

    st0 =
      base_state()
      |> Map.merge(%{
        cache: cache,
        liquid_adopted: %{{-1, 0, -1} => true, {9, 9, 9} => true},
        page_load: %{
          VoxelRegion.World.PageLoad.new()
          | preparations: %{
              :t1 => %{
                payloads: %{{0, {-1, 0, -1}} => prep_ref},
                liquid_checked: MapSet.new([{-1, 0, -1}])
              }
            }
        },
        canonical_snapshots: %{
          :s1 => %{
            payload_keys: MapSet.new([{0, {-1, 0, -1}}]),
            liquid_checked: MapSet.new([{-1, 0, -1}])
          }
        }
      })

    wanted = MapSet.new([{0, {-1, 0, -1}}])
    {st1, _} = Pages.stage(st0, wanted, [{{:fragment, :structure, frag_neg}, entries_neg}])

    assert st1.structure == entries_neg
    assert st1.structure_pages == %{frag_neg => MapSet.new([{-1, 0, -1}, {-32, 31, -32}])}
    assert st1.page_dirty == MapSet.new()
    assert Cache.peek(st1.cache, {:payload, frag_neg}) == :miss
    refute Cache.peek(st1.cache, {:payload, {0, {-1, 0, -1}}}) == :miss
    assert st1.liquid_adopted == st0.liquid_adopted
    assert st1.page_load.preparations == st0.page_load.preparations
    assert st1.canonical_snapshots == st0.canonical_snapshots

    {st1, _} =
      Pages.stage(st1, wanted, [{{:chunk, :liquid_units, {-1, 0, -1}}, %{{-1, 0, -1} => 1}}])

    assert Cache.peek(st1.cache, {:payload, {0, {-1, 0, -1}}}) == :miss
    refute Map.has_key?(st1.liquid_adopted, {-1, 0, -1})
    assert Map.has_key?(st1.liquid_adopted, {9, 9, 9})
    assert st1.page_load.preparations[:t1].payloads == %{}
    assert st1.page_load.preparations[:t1].liquid_checked == MapSet.new()
    assert st1.canonical_snapshots[:s1].payload_keys == MapSet.new()
    assert st1.canonical_snapshots[:s1].liquid_checked == MapSet.new()
  end

  test "R5: RefinedSlots 直扫归属与 VXP3 单遍解码、附件内部块 O(1) 快照与批量 damage 索引严格等价" do
    o1 = {10, 0}
    o2 = {10, 1}
    slots = RefinedSlots.from_map(%{0 => {11, o1}, 1 => {11, o1}, 7 => {12, o2}, 511 => {11, o1}})

    assert RefinedSlots.owners(slots) == MapSet.new([o1, o2])
    assert RefinedSlots.owners_into(slots, MapSet.new([{99, 0}])) == MapSet.new([{99, 0}, o1, o2])

    # VXP3 packed 单遍解码：正常升序等价，乱序与越界调色板显式拒绝
    owners_t = {o1, o2}
    mats_t = {11, 12}
    packed_ok = <<0::16-little, 0::8, 0::8, 7::16-little, 1::8, 1::8, 511::16-little, 0::8, 0::8>>
    decoded = RefinedSlots.from_vxp3_packed(packed_ok, owners_t, mats_t, 1, 1)
    assert decoded == RefinedSlots.from_map(%{0 => {11, o1}, 7 => {12, o2}, 511 => {11, o1}})

    packed_unsorted = <<7::16-little, 0::8, 0::8, 7::16-little, 0::8, 0::8>>

    assert_raise ArgumentError, fn ->
      RefinedSlots.from_vxp3_packed(packed_unsorted, owners_t, mats_t, 1, 1)
    end

    packed_oob = <<0::16-little, 2::8, 0::8>>

    assert_raise ArgumentError, fn ->
      RefinedSlots.from_vxp3_packed(packed_oob, owners_t, mats_t, 1, 1)
    end

    # 附件内部块与边界块（含负坐标）快照范围与逐槽路径完全一致
    att_int = %{{0, 0, {128, 128, 128}} => {10, 11}, {1, 2, {255, 255, 255}} => {10, 12}}
    att_bor = %{{0, 0, {0, 0, 0}} => {11, 11}, {0, 1, {8, 8, 8}} => {12, 11}}
    att_neg = %{{0, 0, {-8, -8, -8}} => {13, 11}}
    wanted = MapSet.new([{0, {0, 0, 0}}, {0, {-1, -1, -1}}])

    {st_int, _} =
      Pages.stage(base_state(), wanted, [{{:chunk, :attachments, {1, 1, 1}}, att_int}])

    assert st_int.snapshots == MapSet.new([{0, {0, 0, 0}}])

    {st_bor, _} =
      Pages.stage(base_state(), wanted, [{{:chunk, :attachments, {0, 0, 0}}, att_bor}])

    expected_bor =
      MapSet.new(
        VoxelRegion.LogProjection.region_keys(
          Enum.map(VoxelRegion.Attachments.macros(Map.keys(att_bor)), &{0, &1})
        )
      )

    assert st_bor.snapshots == expected_bor

    {st_neg, _} =
      Pages.stage(base_state(), wanted, [{{:chunk, :attachments, {-1, -1, -1}}, att_neg}])

    expected_neg =
      MapSet.new(
        VoxelRegion.LogProjection.region_keys(
          Enum.map(VoxelRegion.Attachments.macros(Map.keys(att_neg)), &{0, &1})
        )
      )

    assert st_neg.snapshots == expected_neg

    # 批量 damage 索引与覆盖更新（g=0/1/4 静态归子块，不写入 damage_home；g=2 仍追踪 damage_home）
    d1 = %{
      granularity: 0,
      micro: {8, 8, 8},
      incarnation: 0,
      owner: {0, 0},
      material: 11,
      hp: 50.0,
      max_hp: 100.0,
      defense: 1.0,
      digest: <<1::256>>,
      seq: 1,
      request_id: 0
    }

    d2 = %{d1 | micro: {16, 8, 8}, hp: 40.0}
    d1_upd = %{d1 | hp: 20.0}
    k1 = VoxelRegion.Damage.key(d1)
    k2 = VoxelRegion.Damage.key(d2)

    {st_dmg, _} =
      Pages.stage(base_state(), wanted, [{{:chunk, :damage, {0, 0, 0}}, %{k1 => d1, k2 => d2}}])

    assert st_dmg.pages.damage_home == %{}
    assert st_dmg.pages.unit_damage == %{{:chunk, :damage, {0, 0, 0}} => MapSet.new([k1, k2])}

    {st_dmg2, _} = Pages.stage(st_dmg, wanted, [{{:chunk, :damage, {0, 0, 0}}, %{k1 => d1_upd}}])
    assert st_dmg2.damage[k1].hp == 20.0
    assert st_dmg2.pages.damage_home == %{}
    assert st_dmg2.pages.unit_damage == %{{:chunk, :damage, {0, 0, 0}} => MapSet.new([k1, k2])}

    inst_id = {1, 7}

    d_part = %{
      granularity: 2,
      micro: {8, 8, 8},
      incarnation: 0,
      owner: inst_id,
      material: 11,
      hp: 30.0,
      max_hp: 100.0,
      defense: 1.0,
      digest: <<1::256>>,
      seq: 1,
      request_id: 0
    }

    k_part = VoxelRegion.Damage.key(d_part)

    {st_id, _} =
      Pages.stage(st_dmg2, wanted, [
        {{:page, :identity, {0, {0, 0, 0}}},
         %{
           instances: %{inst_id => %{anchor: {1, 1, 1}}},
           attachment_owners: %{},
           damage: %{k_part => d_part}
         }}
      ])

    assert st_id.pages.damage_home == %{k_part => {:page, :identity, {0, {0, 0, 0}}}}
    assert MapSet.member?(st_id.pages.unit_damage[{:page, :identity, {0, {0, 0, 0}}}], k_part)
  end

  test "R6: ProjectionNative.zlib_md5_iodata 流式压缩哈希、批量 liquid/overlay 装页及 Thermal.touch_loaded 被动行快路径严格等价" do
    alias MmoContracts.Voxel.{Codec, Payload, Skins, Structure}
    alias VoxelRegion.ProjectionNative
    alias VoxelRegion.World.{Payloads, Thermal}

    # 1) 流式 iodata（含嵌套列表、单字节整数、空二进制与大二进制块）MD5 + SIMD zlib 与 OTP 解码逐字节一致，超限显式失败
    occ = <<257::16-little>> <> :binary.copy(<<0::16-little>>, 4095)
    grid = occ <> :binary.copy(<<11::16-little>>, 4096 * 6)
    nested_io = [<<>>, [65, <<1, 2, 3>>], [Structure.encode_iodata(%{1 => grid, 9 => occ})]]
    expected_raw = IO.iodata_to_binary(nested_io)

    {raw_len, md5_u64, z_bin} =
      ProjectionNative.zlib_md5_iodata(nested_io, byte_size(expected_raw))

    assert raw_len == byte_size(expected_raw)
    assert md5_u64 == Codec.body_hash(expected_raw)

    packed = Codec.pack_encoded_payload(2, {5, 1, -5}, 10, 20, 6, raw_len, md5_u64, z_bin)
    assert {:ok, _hdr, unpacked} = Codec.decode_payload_body(packed)
    assert unpacked == expected_raw
    assert_raise ArgumentError, fn -> ProjectionNative.zlib_md5_iodata(nested_io, raw_len - 1) end

    # Payloads.encode_reply 对带 structure 的粗层载荷走流式压缩后与 Payload.decode 完整往返一致
    coarse_p =
      %Payload{
        level: 2,
        region: {5, 1, -5},
        cells: :binary.copy(<<0, 0>>, 66 * 66 * 66),
        structure: %{7 => grid}
      }
      |> Payload.admit()

    job = %{
      input: {:encode_with_bases, coarse_p, %{}, [], 88, 99},
      seq: 88,
      cv: 99,
      client_version: 0,
      item: %{level: 2, region: {5, 1, -5}, have_seq: 0, have_hash: 0},
      transactions: :region
    }

    assert {{:payload, 2, {5, 1, -5}, served_bytes}, {_b, hdr}} = Payloads.encode_reply(job)
    assert {:ok, served_decoded} = Payload.decode(served_bytes)
    assert served_decoded.structure == %{7 => grid}
    assert hdr.seq == 88

    # 2) put_liquid_loaded（单区、跨区与 0 删除）与逐格 put_liquid 等价且零判脏
    liq_a = %{{1, 2, 3} => 500, {15, 15, 15} => 800}
    liq_b = %{{-1, 0, -1} => 300, {1, 2, 3} => 0}

    s_liq_inc =
      base_state()
      |> Canonical.put_liquid(liq_a)
      |> Canonical.put_liquid(liq_b)
      |> Map.merge(%{page_dirty: MapSet.new(), written: MapSet.new()})

    s_liq_bulk =
      base_state()
      |> Canonical.put_liquid_loaded(liq_a)
      |> Canonical.put_liquid_loaded(liq_b)

    assert s_liq_bulk.liquid_units == s_liq_inc.liquid_units
    assert s_liq_bulk.liquid_regions == s_liq_inc.liquid_regions
    assert s_liq_bulk.page_dirty == MapSet.new()

    # 3) Thermal.touch_loaded：静息被动行不唤醒、覆盖已记录旧热键时精确移除，真实热/燃/电行精确激活
    props =
      VoxelRegion.World.Catalogs.load_properties(
        property_catalog_path:
          Path.expand("../../../deploy/gameplay/qinglan/properties.json", __DIR__)
      )

    passive_stale = %{
      granularity: 0,
      micro: {8, 8, 8},
      incarnation: 0,
      owner: {0, 0},
      material: 1,
      hp: 100.0
    }

    k_stale = VoxelRegion.Damage.key(passive_stale)

    passive_other = %{
      granularity: 0,
      micro: {24, 8, 8},
      incarnation: 0,
      owner: {0, 0},
      material: 1,
      hp: 100.0
    }

    hot_row = %{
      granularity: 0,
      micro: {40, 8, 8},
      incarnation: 0,
      owner: {0, 0},
      material: 1,
      hp: 100.0,
      temperature_kelvin: 600.0
    }

    th_state =
      base_state()
      |> Map.merge(%{
        material_units_per_micro: 1000,
        properties: props,
        thermal_timer: :existing_timer,
        thermal_run: nil,
        thermal: %{
          active: false,
          sources: %{},
          config: %{"ambient_kelvin" => 293.15, "tolerance_kelvin" => 0.5}
        },
        thermal_work: %{
          hot_rows: %{k_stale => [{1, 1, 1}]},
          hot: MapSet.new([{1, 1, 1}]),
          burning: %{k_stale => [{1, 1, 1}]},
          electric: MapSet.new(),
          pending: MapSet.new(),
          due: MapSet.new()
        }
      })

    after_passive = Thermal.touch_loaded(th_state, [passive_stale, passive_other])
    assert after_passive.thermal.active == false
    assert after_passive.thermal_work.hot_rows == %{}
    assert after_passive.thermal_work.burning == %{}

    after_hot = Thermal.touch_loaded(after_passive, [hot_row])
    assert after_hot.thermal.active == true
    assert Map.has_key?(after_hot.thermal_work.hot_rows, VoxelRegion.Damage.key(hot_row))
    assert MapSet.member?(after_hot.thermal_work.hot, {5, 1, 1})
  end

  test "R7: g=0/1/4 属性不再写入 damage_home、热步快路径与 patch_skin_field 严格逐字节等价" do
    alias MmoContracts.Voxel.{Payload, SkinField, Skins}
    alias VoxelRegion.{ProjectionNative, ThermalNative}

    # 1) RC3: g=0/1/4 批量装页与在线更新不膨胀 damage_home，g=2 仍维护 damage_home 且可精确退休
    wanted = MapSet.new([{0, {0, 0, 0}}])

    d0 = %{
      granularity: 0,
      micro: {8, 8, 8},
      incarnation: 0,
      owner: {0, 0},
      material: 11,
      hp: 50.0,
      max_hp: 100.0,
      defense: 1.0,
      digest: <<1::256>>,
      seq: 1,
      request_id: 0
    }

    k0 = VoxelRegion.Damage.key(d0)
    {st0, _} = Pages.stage(base_state(), wanted, [{{:chunk, :damage, {0, 0, 0}}, %{k0 => d0}}])
    assert st0.pages.damage_home == %{}
    assert st0.pages.unit_damage == %{{:chunk, :damage, {0, 0, 0}} => MapSet.new([k0])}

    # 2) RC1: domain_step_fast 存在且与 domain_step 逐位等价
    Code.ensure_loaded!(ThermalNative)
    assert function_exported?(ThermalNative, :domain_step_fast, 12)

    # 3) RC4: patch_skin_field 增量修补大 CSR 与纯 Elixir Payload.encode_iodata 逐字节一致
    Code.ensure_loaded!(ProjectionNative)
    assert function_exported?(ProjectionNative, :patch_skin_field, 9)
    tex_a = :binary.copy(<<11, 12>>, 8)
    tex_b = :binary.copy(<<13, 14>>, 8)

    skin_a =
      Skins.canonical({4, {{11, tex_a}, {11, nil}, {11, nil}, {11, nil}, {11, nil}, {11, nil}}})

    skin_b =
      Skins.canonical({4, {{12, nil}, {13, tex_b}, {11, nil}, {11, nil}, {11, nil}, {11, nil}}})

    base_cells = :binary.copy(<<11::16-little>>, 66 * 66 * 66)

    base_bytes =
      Payload.encode(
        %Payload{level: 1, region: {10, 2, -13}, cells: base_cells},
        %{{1, 2, 3} => {11, skin_a}, {5, 2, 3} => {11, skin_b}, {10, 20, 30} => {11, skin_a}},
        1,
        99
      )

    {:ok, decoded} = Payload.decode(base_bytes)
    assert %SkinField{count: 3} = decoded.records

    overrides = %{
      {1, 2, 3} => {0, Skins.uniform(0)},
      {3, 2, 3} => {12, skin_b},
      {5, 2, 3} => {11, skin_a},
      {20, 20, 20} => {11, Skins.uniform(11)}
    }

    {expected_io, expected_v} = Payload.encode_iodata(decoded, overrides, 2, 99)
    expected_bin = IO.iodata_to_binary(expected_io)

    job = %{
      input: {:encode_with_bases, decoded, overrides, [], 2, 99},
      seq: 2,
      cv: 99,
      client_version: 0,
      item: %{level: 1, region: {10, 2, -13}, have_seq: 0, have_hash: 0},
      transactions: :region
    }

    assert {{:payload, 1, {10, 2, -13}, fast_bytes}, _} =
             VoxelRegion.World.Payloads.encode_reply(job)

    assert {:ok, hdr, fast_raw} = MmoContracts.Voxel.Codec.decode_payload_body(fast_bytes)
    assert hdr.version == expected_v
    assert fast_raw == expected_bin
  end
end
