defmodule MmoContracts.GameplayLoopWireTest do
  @moduledoc """
  只测试（Hello 71 线契约单测）：
  验证控制流新增 8 帧（kind 43..50：物品查询/库存/制作/回执、探矿/回执、蓝图授权与法术抄本交易/回执）
  的逐字节往返、截断拒绝、非法枚举/长度拒绝，以及旧版 Hello 69 在解码边界显式拒绝。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.{Items, Session}
  alias MmoContracts.Session.Codec

  @id %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

  @prefix "000000000000000100000000000000020000000000000003000000000000002A"

  test "拒绝 Hello 67 的单槽装备动作和状态金样" do
    for hex <- [
          "FF0001013D0000002D" <> @prefix <> "0100040008626C6164653D3234",
          "FF0001013E0000004E" <>
            @prefix <>
            "0100026F6B00040008626C6164653D3234000CE9939CE58883E995BFE58991000573776F72644046800000000000"
        ] do
      assert {:error, _} = Codec.decode(Base.decode16!(hex))
    end
  end

  test "成品和材料混合交易手算大端字节、顺序与非法域" do
    item = %Session.TradeAsset{kind: 2, id: 4, amount: 2, slots_text: "blade=24"}
    bytes = trade_packet(Base.decode16!("020000000400000000000000020008626C6164653D3234"))
    assert {:ok, %Session.TradeAction{assets: [^item]} = action} = Codec.decode(bytes)
    assert {:ok, ^bytes} = Codec.encode(action)
    assert {:ok, repeated} = Codec.encode(%{action | assets: [item, item]})
    assert {:error, _} = Codec.decode(repeated)

    material = %Session.TradeAsset{kind: 1, id: 16, amount: 4096, slots_text: nil}
    assert {:ok, mixed} = Codec.encode(%{action | assets: [material, item]})
    assert {:ok, %{assets: [%{slots_text: ""}, ^item]}} = Codec.decode(mixed)

    assert Base.encode16(mixed) ==
             "FF0001011400000067" <>
               @prefix <>
               "0000000000000063030000000000000007000000000000000500000000000005DC0002" <>
               "01000000100000000000001000020000000400000000000000020008626C6164653D3234"

    other = %{item | slots_text: "blade=11"}
    assert {:ok, ordered} = Codec.encode(%{action | assets: [other, item]})
    assert {:ok, %{assets: [^other, ^item]}} = Codec.decode(ordered)
    assert {:ok, reversed} = Codec.encode(%{action | assets: [item, other]})
    assert {:error, _} = Codec.decode(reversed)

    for asset <- [
          %{item | id: 0},
          %{item | id: 65536},
          %{item | amount: 0},
          %{item | amount: 4_294_967_296},
          %{item | kind: 3},
          %{item | kind: 1},
          %{item | slots_text: <<255>>},
          %{item | slots_text: String.duplicate("x", 129)}
        ] do
      assert {:error, _} = Codec.encode(%{action | assets: [asset]})
    end

    for raw <- [
          <<2, 0::32, 1::64, 0::16>>,
          <<2, 65536::32, 1::64, 0::16>>,
          <<2, 1::32, 0::64, 0::16>>,
          <<2, 1::32, 4_294_967_296::64, 0::16>>,
          <<2, 1::32, 1::64, 1::16, 255>>,
          <<2, 1::32, 1::64, 129::16, 0::1032>>,
          <<3, 1::32, 1::64>>
        ] do
      assert {:error, _} = Codec.decode(trade_packet(raw))
    end
  end

  defp trade_packet(asset) do
    <<255, 1::16, 1, 20, 67 + byte_size(asset)::32, 1::64, 2::64, 3::64, 42::64, 99::64, 3, 7::64,
      5::64, 1500::64, 1::16, asset::binary>>
  end

  @item_query %Session.ItemQuery{identity: @id, request_id: 11}
  @item_entry %Session.ItemStackEntry{
    item_id: 4,
    slots_text: "blade=24",
    count: 2,
    name: "铜刃长剑",
    power: 45.0
  }
  @item_inventory %Session.ItemInventoryState{
    identity: @id,
    request_id: 11,
    items: [@item_entry]
  }
  @item_craft %Session.ItemCraftAction{
    identity: @id,
    request_id: 12,
    item_id: 4,
    slots_text: "blade=24",
    has_station: 1,
    station_x: 4,
    station_y: 2,
    station_z: -3
  }
  @item_result %Session.ItemActionResult{
    identity: @id,
    request_id: 12,
    ok: 1,
    reason: "ok",
    item_id: 4,
    name: "铜刃长剑",
    count: 1,
    world_seq: 99
  }
  @prospect_action %Session.ProspectAction{
    identity: @id,
    request_id: 13,
    origin_x: 2,
    origin_y: 5,
    origin_z: -7
  }
  @prospect_result %Session.ProspectResult{
    identity: @id,
    request_id: 13,
    ok: 1,
    reason: "ok",
    world_seq: 42,
    duration_ms: 10_000,
    radius_m: 14,
    cells: [
      %Session.ProspectCell{x: 8, y: 5, z: -7, material_id: 15},
      %Session.ProspectCell{x: 10, y: 4, z: -6, material_id: 16}
    ]
  }

  test "地脉透视 48 双端手算金样" do
    bytes =
      Base.decode16!(
        "ff0001013000000051000000000000000100000000000000020000000000000003000000000000000d" <>
          "0100026f6b000000000000002a00002710000e00020000000800000005fffffff9000f0000000a00000004fffffffa0010",
        case: :lower
      )

    assert {:ok, @prospect_result} = Codec.decode(bytes)
    assert {:ok, ^bytes} = Codec.encode(@prospect_result)
  end

  test "地脉透视编码拒绝位宽溢出，极值可往返" do
    [cell, _] = @prospect_result.cells
    edge = %{cell | x: -2_147_483_648, y: 2_147_483_647, material_id: 65_535}
    max = 0xFFFF_FFFF_FFFF_FFFF
    valid = %{@prospect_result | cells: [edge], request_id: max, world_seq: max}
    {:ok, bytes} = Codec.encode(valid)
    assert {:ok, ^valid} = Codec.decode(bytes)

    for invalid <- [
          %{valid | identity: %{@id | scene_epoch: -1}},
          %{valid | request_id: max + 1},
          %{valid | world_seq: -1},
          %{valid | world_seq: max + 1},
          %{valid | duration_ms: 0x1_0000_0001},
          %{valid | radius_m: 65_537},
          %{valid | cells: [%{edge | material_id: 65_537}]},
          %{valid | cells: [%{edge | x: -2_147_483_649}]},
          %{valid | cells: [%{edge | y: 2_147_483_648}]},
          %{valid | cells: [%{edge | z: 2_147_483_648}]}
        ] do
      assert {:error, :invalid_m1_message} = Codec.encode(invalid)
    end
  end

  test "地脉透视双向拒绝非法文本、超量、重复坐标和不自洽回执" do
    hit = @prospect_result
    [cell, other] = hit.cells
    empty = %{hit | duration_ms: 0, radius_m: 0, cells: []}
    failure = %{empty | ok: 0, reason: "no", world_seq: 0}

    full = %{
      hit
      | duration_ms: 60_000,
        radius_m: 64,
        cells: for(x <- 1..128, do: %{cell | x: x})
    }

    for valid <- [%{hit | world_seq: 0}, empty, failure, full] do
      {:ok, bytes} = Codec.encode(valid)
      assert {:ok, ^valid} = Codec.decode(bytes)
    end

    # 两字节原因时，序号、时长、半径、计数、首格从整帧偏移 46、54、58、60、62 开始。
    extra = %{cell | x: 129}
    xyz = <<8::32, 5::32, -7::signed-32>>
    entry = <<129::32, 5::32, -7::signed-32, 15::16>>

    for {valid, invalid, offset, size, replacement} <- [
          {hit, %{hit | ok: 2}, 41, 1, <<2>>},
          {hit, %{hit | reason: "no"}, 44, 2, "no"},
          {failure, %{failure | reason: "ok"}, 44, 2, "ok"},
          {failure, %{failure | world_seq: 1}, 46, 8, <<1::64>>},
          {failure, %{failure | duration_ms: 1}, 54, 4, <<1::32>>},
          {failure, %{failure | radius_m: 1}, 58, 2, <<1::16>>},
          {failure, %{failure | cells: [extra]}, 60, 2, <<1::16, entry::binary>>},
          {empty, %{empty | duration_ms: 1}, 54, 4, <<1::32>>},
          {empty, %{empty | radius_m: 1}, 58, 2, <<1::16>>},
          {hit, %{hit | duration_ms: 0}, 54, 4, <<0::32>>},
          {hit, %{hit | duration_ms: 60_001}, 54, 4, <<60_001::32>>},
          {hit, %{hit | radius_m: 0}, 58, 2, <<0::16>>},
          {hit, %{hit | radius_m: 65}, 58, 2, <<65::16>>},
          {hit, %{hit | cells: [%{cell | material_id: 0}, other]}, 74, 2, <<0::16>>},
          {hit, %{hit | cells: [cell, %{cell | material_id: 16}]}, 76, 12, xyz},
          {full, %{full | cells: [extra | full.cells]}, 60, 2, <<129::16, entry::binary>>}
        ] do
      assert_rejected(valid, invalid, offset, size, replacement)
    end

    for text <- ["", String.duplicate("a", 129), <<255>>, "\uFFFE", "\uFFFF"] do
      assert_rejected(
        failure,
        %{failure | reason: text},
        42,
        4,
        <<byte_size(text)::16, text::binary>>
      )
    end
  end

  # 按手算偏移篡改合法帧，同步信封长度，确保反例确实到达字段校验。
  defp assert_rejected(valid, invalid, offset, size, replacement) do
    assert {:error, :invalid_m1_message} = Codec.encode(invalid)
    {:ok, bytes} = Codec.encode(valid)

    <<header::binary-size(5), _::32, head::binary-size(^offset - 9), _::binary-size(^size),
      tail::binary>> = bytes

    body = head <> replacement <> tail

    assert {:error, :invalid_m1_message} =
             Codec.decode(<<header::binary, byte_size(body)::32, body::binary>>)
  end

  @license_action %Session.CreativeLicenseAction{
    identity: @id,
    request_id: 14,
    action: 1,
    target_id: String.duplicate("ab", 32),
    target_cid: 1002,
    mode: 1,
    price: 500,
    spell_name: "火矢"
  }
  @license_result %Session.CreativeLicenseResult{
    identity: @id,
    request_id: 14,
    action: 1,
    ok: 1,
    reason: "ok",
    target_id: String.duplicate("ab", 32),
    mode: 1,
    price: 500,
    licensed: 1,
    new_spell_id: 0
  }

  test "抄本手算金样，法术 17、卖方 99、成交 500、副本 88" do
    sell = %{
      @license_action
      | request_id: 42,
        action: 5,
        target_id: "17",
        target_cid: 0,
        spell_name: ""
    }

    quote = %{sell | action: 6, target_cid: 99, mode: 0, price: 0}
    paid = %{@license_result | request_id: 42, action: 4, target_id: "17", new_spell_id: 88}

    for {msg, hex} <- [
          {sell,
           "FF0001013100000038" <> @prefix <> "050002313700000000000000000100000000000001F40000"},
          {quote,
           "FF0001013100000038" <> @prefix <> "060002313700000000000000630000000000000000000000"},
          {paid,
           "FF000101320000003C" <>
             @prefix <> "040100026F6B000231370100000000000001F4010000000000000058"}
        ] do
      bytes = Base.decode16!(hex)
      assert {:ok, ^bytes} = Codec.encode(msg)
      assert {:ok, ^msg} = Codec.decode(bytes)
    end

    for invalid <- [%{sell | mode: 0}, %{paid | action: 6}] do
      {:ok, bytes} = Codec.encode(invalid)
      assert {:error, :invalid_m1_message} = Codec.decode(bytes)
    end
  end

  test "Hello 71 协商通过并拒绝旧版 Hello 69" do
    version = Codec.protocol_version()

    hello = %Session.Hello{
      protocol_version: version,
      kernel_id: <<1::256>>,
      profile_id: <<2::256>>
    }

    assert {:ok, packet} = Codec.encode(hello)
    bytes = IO.iodata_to_binary(packet)
    <<prefix::binary-size(9), ^version::16, tail::binary>> = bytes
    assert {:ok, ^hello} = Codec.decode(bytes)
    assert {:error, :invalid_m1_message} = Codec.decode(prefix <> <<69::16>> <> tail)
  end

  test "Hello 67 新增 8 帧（kind 43..50）往返、大端信封与截断拒绝" do
    samples = [
      {43, @item_query},
      {44, @item_inventory},
      {45, @item_craft},
      {46, @item_result},
      {47, @prospect_action},
      {48, @prospect_result},
      {49, @license_action},
      {50, @license_result}
    ]

    for {expected_kind, value} <- samples do
      assert {:ok, packet} = Codec.encode(value)
      bytes = IO.iodata_to_binary(packet)
      <<255, 1::16, 1, kind, body_len::32, body::binary>> = bytes
      assert kind == expected_kind
      assert byte_size(body) == body_len
      assert {:ok, ^value} = Codec.decode(bytes)

      assert {:error, :invalid_m1_message} =
               Codec.decode(binary_part(bytes, 0, byte_size(bytes) - 1))
    end
  end

  test "与客户端 VoximGameplayLoopP1Tests 共用报价购买金样" do
    value = %{
      @license_action
      | action: 2,
        target_id: String.duplicate("0123456789abcdef", 4),
        target_cid: 0,
        mode: 1,
        spell_name: ""
    }

    golden =
      "FF0001013100000076000000000000000100000000000000020000000000000003000000000000000E020040" <>
        "3031323334353637383961626364656630313233343536373839616263646566" <>
        "3031323334353637383961626364656630313233343536373839616263646566" <>
        "00000000000000000100000000000001F40000"

    assert {:ok, packet} = Codec.encode(value)
    assert Base.encode16(IO.iodata_to_binary(packet)) == golden
    assert {:ok, ^value} = Codec.decode(Base.decode16!(golden))
  end

  test "49 和 50 共用跨端手算字节，摘要在线上占 64 个 ASCII 字节" do
    id = "000000000000000100000000000000020000000000000003000000000000000e"
    target = "0040" <> String.duplicate("6162", 32)

    for {value, hex} <- [
          {@license_action,
           "ff000101310000007c" <>
             id <> "01" <> target <> "00000000000003ea0100000000000001f40006e781abe79fa2"},
          {@license_result,
           "ff000101320000007a" <>
             id <> "010100026f6b" <> target <> "0100000000000001f4010000000000000000"}
        ] do
      bytes = Base.decode16!(hex, case: :lower)
      assert {:ok, ^value} = Codec.decode(bytes)
      assert {:ok, packet} = Codec.encode(value)
      assert IO.iodata_to_binary(packet) == bytes
    end
  end

  test "非法枚举、越界长度与不自洽回执在解码边界拒绝" do
    bad_messages = [
      %{@item_inventory | items: [%{@item_entry | item_id: 0}]},
      %{@item_inventory | items: [%{@item_entry | count: 0}]},
      %{@item_inventory | items: [%{@item_entry | name: ""}]},
      %{@item_inventory | items: [%{@item_entry | power: -1.0}]},
      %{@item_craft | item_id: 0},
      %{@item_craft | has_station: 2},
      %{@item_result | count: 0},
      %{@item_result | ok: 0, reason: "bad", count: 0},
      %{@item_result | ok: 0, reason: "bad", world_seq: 0},
      %{@license_result | new_spell_id: 77},
      %{@license_result | ok: 0, reason: "bad"},
      %{@license_result | action: 4, ok: 0, reason: "bad", licensed: 0, new_spell_id: 1},
      %{@item_result | ok: 2},
      %{@item_result | ok: 1, reason: "bad"},
      %{@item_result | ok: 0, reason: "ok"},
      %{@license_action | action: 0},
      %{@license_action | action: 7},
      %{@license_action | target_id: ""},
      %{@license_result | action: 7},
      %{@license_result | licensed: 2},
      %{@license_result | ok: 1, reason: "err"}
    ]

    for msg <- bad_messages do
      {:ok, bytes} = Codec.encode(msg)
      assert {:error, :invalid_m1_message} = Codec.decode(bytes)
    end
  end

  test "协商槽材料只接纳正 u16" do
    assert {:ok, [{"blade", 65535}]} = Items.decode_slots("blade=65535")

    for text <- ["blade=65536", "blade=" <> String.duplicate("9", 100)] do
      assert {:error, :invalid_item_slots} = Items.decode_slots(text)
    end
  end

  test "物品槽位线字符串编解码往返与非法输入拒收" do
    assert "" == Items.encode_slots([])
    assert {:ok, []} == Items.decode_slots("")
    assert "blade=24" == Items.encode_slots([{"blade", 24}])
    assert {:ok, [{"blade", 24}]} == Items.decode_slots("blade=24")
    assert {:error, :invalid_item_slots} = Items.decode_slots("blade=abc")
    assert {:error, :invalid_item_slots} = Items.decode_slots("=24")
    assert {:error, :invalid_item_slots} = Items.decode_slots("blade=0")
  end
end
