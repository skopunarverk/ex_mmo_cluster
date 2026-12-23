defmodule MmoContracts.FineWireTest do
  use ExUnit.Case, async: true
  alias MmoContracts.{Session, Voxel.Codec, Voxel.Fine, Voxel.Payload}
  @moduletag :t0
  @id Base.decode16!("CA1023213AED734D808997A12EFA4775123FEDE1B30E017AB9685BC17F29A36F")
  @mask <<1, 0::504>>
  @definition <<@id::binary, 1, @mask::binary, 1::16-little>>
  @row <<1::64-little, 0::32, 0::16, 0::192, 0, 0>>
  @segment <<2, 1::16-little, @definition::binary, 1::16-little, @row::binary>>

  test "Hello 72 保留多格探矿且拒绝同号旧布局与旧 Hello" do
    version = Session.Codec.protocol_version()

    for v <- [70, 71, 72, 73, 74, 75, version + 1] do
      assert {:error, :invalid_m1_message} =
               Session.Codec.decode(<<255, 1::16, 1, 1, 66::32, v::16, 0::512>>)
    end
  end

  defp base, do: %Payload{cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)}

  defp bytes(segment) do
    Codec.encode_payload(
      0,
      {0, 0, 0},
      1,
      2,
      [Payload.encode_terrain_body(base()), <<4::32-little, 0::32>>, segment],
      15
    )
  end

  test "手算单砖 VXRF/15 后像保留零槽根（完好 40 B），末件移除恢复原编码" do
    inst = %{
      definition_id: @id,
      anchor: {0, 0, 0},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      fine: %{flags: 1, mask: @mask, representatives: [1]}
    }

    payload = %{base() | instances: %{{1, 0} => inst}}
    encoded = Payload.encode(payload, %{}, 1, 2)
    assert <<"VXRF", 15::32-little, _::binary>> = encoded
    assert encoded == bytes(@segment)
    assert {:ok, decoded} = Payload.decode(encoded)
    assert decoded.instances == payload.instances

    assert Payload.encode(%{decoded | instances: %{}}, %{}, 2, 2) ==
             Payload.encode(base(), %{}, 2, 2)
  end

  test "拒绝缺项、重复、坏引用、非法位置、非规范尾段与旧 VXRE/14" do
    old_v14 =
      Codec.encode_payload(0, {0, 0, 0}, 1, 2, [Payload.encode_terrain_body(base())], 4)
      |> then(fn <<"VXR4", 4::32-little, rest::binary>> ->
        <<"VXRE", 14::32-little, rest::binary>>
      end)

    assert {:error, :invalid_payload} = Payload.decode(old_v14)

    for bad <- [
          binary_part(@segment, 0, byte_size(@segment) - 1),
          @segment <> <<0>>,
          <<2, 2::16-little, @definition::binary, @definition::binary, 1::16-little,
            @row::binary>>,
          <<2, 1::16-little, @definition::binary, 2::16-little, @row::binary, @row::binary>>,
          # D=0, I=0 但无任何 local_damage 位图置位必须拒收
          <<2, 0::16-little, 0::16-little>>
        ] do
      assert {:error, :invalid_payload} = Payload.decode(bytes(bad))
    end

    for {at, value} <- [
          {35, 2},
          {36, 0},
          {100, 0},
          {104, 2},
          {116, 1},
          {125, 255},
          {119, 2},
          {142, 24},
          {143, 1},
          {143, 2}
        ] do
      <<head::binary-size(^at), _, tail::binary>> = @segment

      assert {:error, :invalid_payload} =
               Payload.decode(bytes(<<head::binary, value, tail::binary>>))
    end
  end

  test "C6: 受损 Fine64 Solid 携 64 B live_mask 并严格按 def_mask 秩还原材质，拒绝畸形掩码" do
    # 三砖定义：bit0=(0,0,0) mat 11, bit1=(1,0,0) mat 12, bit2=(2,0,0) mat 19
    def_mask = <<0b111, 0::504>>

    # 打掉 bit0 与 bit1，仅剩 bit2=(2,0,0)，按 def_mask 秩其代表材质必须为 19（若错 zip live_mask 会误取 11！）
    damaged_mask = <<0b011, 0::504>>

    solid = %{
      definition_id: @id,
      anchor: {0, 0, 0},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      fine: %{flags: 0, mask: def_mask, representatives: [11, 12, 19]},
      fine_damaged_mask: damaged_mask
    }

    encoded = Payload.encode(%{base() | instances: %{{1, 0} => solid}}, %{}, 1, 2)
    assert <<"VXRF", 15::32-little, _::binary>> = encoded
    assert {:ok, decoded} = Payload.decode(encoded)
    assert decoded.instances == %{{1, 0} => solid}
    assert Fine.live_mask(decoded.instances[{1, 0}]) == <<0b100, 0::504>>
    assert Fine.cells(decoded.instances[{1, 0}]) == [{{2, 0, 0}, 19}]

    # 畸形 live_mask：全零 / 等于 def_mask / 超出 def_mask / Decor 置 bit0=1 全部拒收
    solid_def = <<@id::binary, 0, def_mask::binary, 11::16-little, 12::16-little, 19::16-little>>
    base_row = <<1::64-little, 0::32, 0::16, 0::192, 0, 1>>

    for bad_lm <- [
          <<0::512>>,
          def_mask,
          <<0b1100, 0::504>>
        ] do
      seg = <<2, 1::16-little, solid_def::binary, 1::16-little, base_row::binary, bad_lm::binary>>
      assert {:error, :invalid_payload} = Payload.decode(bytes(seg))
    end

    # 仅剩砖落到 core 外时拒收（anchor = {-1, 0, 0} 使 bit0=(-1,0,0) 在 {-1,0,0} 区，bit1=(0,0,0) 在 {0,0,0} 区；打掉 bit1 后 {0,0,0} 区无 core 交集）
    cross_solid = %{
      solid
      | anchor: {-1, 0, 0},
        fine: %{flags: 0, mask: <<0b11, 0::504>>, representatives: [11, 12]},
        fine_damaged_mask: <<0b10, 0::504>>
    }

    assert {:ok, _} =
             Payload.decode(
               Payload.encode(
                 %{base() | region: {-1, 0, 0}, instances: %{{1, 0} => cross_solid}},
                 %{},
                 1,
                 2
               )
             )

    assert {:error, :invalid_payload} =
             Payload.decode(
               Payload.encode(
                 %{base() | region: {0, 0, 0}, instances: %{{1, 0} => cross_solid}},
                 %{},
                 1,
                 2
               )
             )
  end

  test "C6: 无 Fine64 但含 local_damage 普通微格且带 VXR13 Canopy 发出 D=0,I=0 的 VXRF/15 并排除 Canopy" do
    # 2 件 base_refined_instances（{1,0} local_damage=true，{2,0} local_damage=false）+ 1 件独立 canopy_instance（{3,0}）
    base_insts = %{
      {1, 0} => %{
        definition_id: <<1::256>>,
        anchor: {0, 0, 0},
        orientation: 0,
        parent_id: {0, 0},
        component_slot: 0,
        local_damage: true
      },
      {2, 0} => %{
        definition_id: <<2::256>>,
        anchor: {8, 0, 0},
        orientation: 0,
        parent_id: {0, 0},
        component_slot: 0
      }
    }

    canopy_insts = %{
      {3, 0} => %{
        definition_id: <<3::256>>,
        anchor: {16, 0, 0},
        orientation: 0,
        parent_id: {0, 0},
        component_slot: 0
      }
    }

    cell_idx = Payload.cell_index({1, 1, 1})
    canopy_idx = Payload.cell_index({3, 1, 1})

    cells =
      :binary.copy(<<0, 0>>, 66 * 66 * 66)
      |> then(fn bin ->
        off = canopy_idx * 2
        <<pre::binary-size(^off), _::16, post::binary>> = bin
        <<pre::binary, 6::16-little, post::binary>>
      end)

    payload = %Payload{
      cells: cells,
      refined: %{cell_idx => %{0 => {11, {1, 0}}, 1 => {11, {2, 0}}}},
      instances: Map.merge(base_insts, canopy_insts),
      base_instances: base_insts,
      canopy_instances: canopy_insts,
      canopy: %{{2, 0, 0} => {6, {3, 0}, 1}},
      canopy_residual: %{canopy_idx => {0, MmoContracts.Voxel.Skins.uniform(0)}}
    }

    encoded = Payload.encode(payload, %{}, 5, 2)
    assert <<"VXRF", 15::32-little, _::binary>> = encoded
    assert {:ok, decoded} = Payload.decode(encoded)
    assert decoded.instances[{1, 0}][:local_damage] == true
    assert Map.get(decoded.instances[{2, 0}], :local_damage, false) == false
    assert Map.get(decoded.instances[{3, 0}], :local_damage, false) == false

    # 末字节 padding bit 非零必须拒收（2 件 base 实例仅用 bit0..1，置 bit2=1 为非法 padding）
    {:ok, _hdr, raw} = Codec.decode_payload_body(encoded)
    # 末尾 6 字节为 <<bitmask::8, 2::8, 0::16, 0::16>>
    prefix = binary_part(raw, 0, byte_size(raw) - 6)
    bad_raw = <<prefix::binary, 0b0000_0101, 2, 0::16-little, 0::16-little>>
    bad_bytes = Codec.encode_payload(0, {0, 0, 0}, 5, 2, bad_raw, 15)
    assert {:error, :invalid_payload} = Payload.decode(bad_bytes)

    # P1-4 对称校验：透明材质（44=Glass）必须被 Fine.decode 拒收
    trans_def = <<@id::binary, 1, @mask::binary, 44::16-little>>
    trans_row = <<1::64-little, 0::32, 0::16, 0::192, 0, 0>>
    trans_seg = <<2, 1::16-little, trans_def::binary, 1::16-little, trans_row::binary>>
    assert {:error, :invalid_payload} = Payload.decode(bytes(trans_seg))

    # P1-4 对称校验：单 chunk 超过 256 件 Fine 实例必须被 Fine.valid?/2 拒收
    over_chunk =
      for i <- 1..257, into: %{} do
        {{i, 0},
         %{
           definition_id: @id,
           anchor: {rem(i, 16), div(i, 16), 0},
           orientation: 0,
           parent_id: {0, 0},
           component_slot: 0,
           fine: %{flags: 1, mask: @mask, representatives: [11]}
         }}
      end

    refute Fine.valid?(over_chunk, %{level: 0, region: {0, 0, 0}, seq: 300})
  end

  test "Phase 2 Solid 标志位、跨区覆盖与同类冲突校验" do
    two_mask = <<3, 0::504>>

    solid = %{
      definition_id: @id,
      anchor: {-1, 0, 0},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0,
      fine: %{flags: 0, mask: two_mask, representatives: [11, 11]}
    }

    for region <- [{0, 0, 0}, {-1, 0, 0}] do
      p = %{base() | region: region, instances: %{{1, 0} => solid}}
      enc = Payload.encode(p, %{}, 1, 2)
      assert {:ok, dec} = Payload.decode(enc)
      assert dec.instances == p.instances
    end

    bad_region = %{base() | region: {1, 0, 0}, instances: %{{1, 0} => solid}}
    assert {:error, :invalid_payload} = Payload.decode(Payload.encode(bad_region, %{}, 1, 2))

    # 同 1 m 宏格内不重叠 1/8 m 活砖合法共处；1/8 m 活砖重叠（如 {0, 0, 0}）显式拒收
    solid_disjoint = %{solid | anchor: {2, 0, 0}}

    assert {:ok, dec_coexist} =
             Payload.decode(
               Payload.encode(
                 %{base() | instances: %{{1, 0} => solid, {2, 0} => solid_disjoint}},
                 %{},
                 2,
                 2
               )
             )

    assert map_size(dec_coexist.instances) == 2

    solid_overlap = %{solid | anchor: {0, 0, 0}}

    assert {:error, :invalid_payload} =
             Payload.decode(
               Payload.encode(
                 %{base() | instances: %{{1, 0} => solid, {2, 0} => solid_overlap}},
                 %{},
                 2,
                 2
               )
             )

    # 复合树父祖先关联（inst_flags bit 1）往返一致
    parent_row = %{
      definition_id: :crypto.hash(:sha256, "composite-parent"),
      anchor: {0, 0, 0},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0
    }

    child_fine = %{solid_disjoint | parent_id: {1, 0}, component_slot: 3}

    assert {:ok, dec_tree} =
             Payload.decode(
               Payload.encode(
                 %{base() | instances: %{{1, 0} => parent_row, {1, 1} => child_fine}},
                 %{},
                 2,
                 2
               )
             )

    assert dec_tree.instances[{1, 1}].parent_id == {1, 0}
    assert dec_tree.instances[{1, 1}].component_slot == 3

    # VXR13 canopy_instances 不得冒充 Fine 子叶的 VXR7 父节点
    canopy_parent = %{
      definition_id: :crypto.hash(:sha256, "canopy-parent"),
      anchor: {0, 0, 0},
      orientation: 0,
      parent_id: {0, 0},
      component_slot: 0
    }

    bad_canopy_bytes =
      MmoContracts.Voxel.Fine.encode(%{{1, 1} => child_fine}, %{})
      |> IO.iodata_to_binary()

    assert :error =
             MmoContracts.Voxel.Fine.decode(
               bad_canopy_bytes,
               %{},
               %{{1, 0} => canopy_parent}
             )

    decor_id = :crypto.hash(:sha256, "decor-coexist-same-macro")

    decor_same_macro = %{
      solid
      | definition_id: decor_id,
        anchor: {0, 0, 0},
        fine: %{flags: 1, mask: @mask, representatives: [11]}
    }

    assert {:ok, dec} =
             Payload.decode(
               Payload.encode(
                 %{base() | instances: %{{1, 0} => solid, {2, 0} => decor_same_macro}},
                 %{},
                 2,
                 2
               )
             )

    assert map_size(dec.instances) == 2
  end
end
