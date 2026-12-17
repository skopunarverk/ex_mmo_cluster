defmodule MmoContracts.GameplayLoopWireTest do
  @moduledoc """
  只测试（Hello 67 线契约单测）：
  验证控制流新增 8 帧（kind 43..50：物品查询/库存/制作/回执、探矿/回执、蓝图授权与法术抄本交易/回执）
  的逐字节往返、截断拒绝、非法枚举/长度拒绝，以及旧版 Hello 66 在解码边界显式拒绝。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.{Items, Session}
  alias MmoContracts.Session.Codec

  @id %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

  # 手算大端金样，身份 1/2/3、请求 42；装备正文 45 B，状态正文 78 B。
  @prefix "000000000000000100000000000000020000000000000003000000000000002A"
  @equip %Session.ItemEquipAction{
    identity: @id,
    request_id: 42,
    action: 1,
    item_id: 4,
    slots_text: "blade=24"
  }
  @equipped %Session.ItemEquipState{
    identity: @id,
    request_id: 42,
    ok: 1,
    reason: "ok",
    item_id: 4,
    slots_text: "blade=24",
    name: "铜刃长剑",
    holdable_id: "sword",
    power: 45.0
  }

  test "装备与物件交易手算字节保持一致" do
    for {message, hex} <- [
          {@equip, "FF0001013D0000002D" <> @prefix <> "0100040008626C6164653D3234"},
          {@equipped,
           "FF0001013E0000004E" <>
             @prefix <>
             "0100026F6B00040008626C6164653D3234000CE9939CE58883E995BFE58991000573776F72644046800000000000"}
        ] do
      bytes = Base.decode16!(hex)
      assert {:ok, ^bytes} = Codec.encode(message)
      assert {:ok, ^message} = Codec.decode(bytes)
    end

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
    <<255, 1::16, 1, 20, 67 + byte_size(asset)::32, 1::64, 2::64, 3::64, 42::64, 99::64, 3,
      7::64, 5::64, 1500::64, 1::16, asset::binary>>
  end

  test "装备动作、空槽、原因、字节上限与浮点域" do
    long = String.duplicate("x", 129)
    empty = %{@equipped | item_id: 0, name: "", holdable_id: "", slots_text: "", power: 0.0}
    max = String.duplicate("s", 128)
    name = String.duplicate("n", 64)

    for msg <- [
          %{@equip | item_id: 65535, slots_text: max},
          %{@equipped | ok: 0, reason: max, name: name, holdable_id: name, slots_text: max}
        ] do
      assert {:ok, bytes} = Codec.encode(msg)
      assert {:ok, ^msg} = Codec.decode(bytes)
    end

    for action <- [2, 3] do
      msg = %{@equip | action: action, item_id: 0, slots_text: ""}
      assert {:ok, bytes} = Codec.encode(msg)
      assert {:ok, ^msg} = Codec.decode(bytes)
    end

    for msg <- [
          %{@equip | action: 0},
          %{@equip | action: 4},
          %{@equip | item_id: 0},
          %{@equip | action: 2, slots_text: ""},
          %{@equip | action: 3, item_id: 0},
          %{@equip | slots_text: long},
          %{@equip | slots_text: <<255>>},
          %{@equipped | ok: 2},
          %{@equipped | ok: 0},
          %{@equipped | reason: "bad"},
          %{@equipped | ok: 0, reason: ""},
          %{@equipped | ok: 0, reason: long},
          %{@equipped | name: ""},
          %{@equipped | name: String.duplicate("x", 65)},
          %{@equipped | holdable_id: String.duplicate("x", 65)},
          %{@equipped | slots_text: long},
          %{@equipped | power: -1.0},
          %{empty | name: "x"},
          %{empty | holdable_id: "x"},
          %{empty | power: 1.0},
          %{empty | slots_text: "x"}
        ] do
      assert {:error, _} = Codec.encode(msg)
      # 绕过出站校验构造非法入站，解码方独立拒绝。
      {kind, fields} =
        case msg do
          %Session.ItemEquipAction{} ->
            {61, [action: :u8, item_id: :u16, slots_text: :utf8]}

          %Session.ItemEquipState{} ->
            {62,
             [
               ok: :u8,
               reason: :utf8,
               item_id: :u16,
               slots_text: :utf8,
               name: :utf8,
               holdable_id: :utf8,
               power: :f64
             ]}
        end

      body = Base.decode16!(@prefix) <> Session.Wire.encode_fields(fields, msg)

      assert {:error, _} =
               Codec.decode(<<255, 1::16, 1, kind, byte_size(body)::32, body::binary>>)
    end

    {:ok, packet} = Codec.encode(empty)
    assert {:ok, ^empty} = Codec.decode(packet)
    <<head::binary-size(54), _::64>> = packet

    for bits <- [0x7FF0000000000000, 0x7FF8000000000001, 0xBFF0000000000000] do
      assert {:error, _} = Codec.decode(<<head::binary, bits::64>>)
    end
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
    found: 1,
    material_id: 16,
    ore_x: 8,
    ore_y: 5,
    ore_z: -7,
    distance_m: 6.0,
    direction: "东·同层"
  }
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

  test "Hello 67 协商通过并拒绝旧版 Hello 66" do
    assert Codec.protocol_version() == 68

    hello = %Session.Hello{
      protocol_version: 68,
      kernel_id: <<1::256>>,
      profile_id: <<2::256>>
    }

    assert {:ok, packet} = Codec.encode(hello)
    bytes = IO.iodata_to_binary(packet)
    <<prefix::binary-size(9), 68::16, tail::binary>> = bytes
    assert {:ok, ^hello} = Codec.decode(bytes)
    assert {:error, :invalid_m1_message} = Codec.decode(prefix <> <<66::16>> <> tail)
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
      %{@prospect_result | material_id: 0},
      %{@prospect_result | found: 0, material_id: 0},
      %{@prospect_result | ok: 0, reason: "bad"},
      %{@license_result | new_spell_id: 77},
      %{@license_result | ok: 0, reason: "bad"},
      %{@license_result | action: 4, ok: 0, reason: "bad", licensed: 0, new_spell_id: 1},
      %{@item_result | ok: 2},
      %{@item_result | ok: 1, reason: "bad"},
      %{@item_result | ok: 0, reason: "ok"},
      %{@prospect_result | found: 2},
      %{@prospect_result | distance_m: -0.5},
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
