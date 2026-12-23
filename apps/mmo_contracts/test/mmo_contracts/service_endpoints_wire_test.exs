defmodule MmoContracts.ServiceEndpointsWireTest do
  @moduledoc "Hello 69 统一服务入口目录（56..57）与冒险者公会委托板（58..61）手写黄金字节与反例契约测试。"
  use ExUnit.Case, async: true

  alias MmoContracts.{Services, Session}
  alias MmoContracts.Session.Codec

  @id %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  @id_bytes <<1::64, 2::64, 3::64>>

  test "Hello 71 协商并拒绝旧版 Hello 68" do
    version = Codec.protocol_version()

    {:ok, packet} =
      Codec.encode(%Session.Hello{
        protocol_version: version,
        kernel_id: <<1::256>>,
        profile_id: <<2::256>>
      })

    <<prefix::binary-size(9), ^version::16, tail::binary>> = IO.iodata_to_binary(packet)

    assert {:ok, %Session.Hello{protocol_version: ^version}} =
             Codec.decode(prefix <> <<version::16>> <> tail)

    assert {:error, :invalid_m1_message} = Codec.decode(prefix <> <<68::16>> <> tail)
  end

  test "56/57 ServiceDirectoryQuery 与 ServiceDirectory（物理锚点 + NPC 双载体）手写黄金字节" do
    query = %Session.ServiceDirectoryQuery{identity: @id, request_id: 99}
    expected_q_body = <<@id_bytes::binary, 99::64>>
    expected_q = <<255, 1::16, 1, 56, byte_size(expected_q_body)::32, expected_q_body::binary>>
    assert {:ok, ^expected_q} = Codec.encode(query)
    assert {:ok, ^query} = Codec.decode(expected_q)

    physical = %Session.ServiceEndpointEntry{
      endpoint_id: "anchor:qinglan_counter",
      carrier_kind: Services.carrier_kind_code(:physical_anchor),
      service_kind: Services.service_kind_code(:market),
      target_id: "qinglan_market",
      label: "青岚行情台",
      reach_m: 6.0,
      carrier_entity_id: 0,
      core_x: 128,
      core_y: 4136,
      core_z: 256
    }

    npc = %Session.ServiceEndpointEntry{
      endpoint_id: "npc:42:adventurer_guild",
      carrier_kind: Services.carrier_kind_code(:npc_entity),
      service_kind: Services.service_kind_code(:adventurer_guild),
      target_id: "冒险者公会",
      label: "林疏 · 委托板",
      reach_m: 5.5,
      carrier_entity_id: 42,
      core_x: 0,
      core_y: 0,
      core_z: 0
    }

    dir = %Session.ServiceDirectory{identity: @id, request_id: 99, endpoints: [physical, npc]}

    body =
      <<@id_bytes::binary, 99::64, 2::16, 22::16, "anchor:qinglan_counter", 1, 1, 14::16,
        "qinglan_market", 15::16, "青岚行情台", 6.0::float-64, 0::64, 128::64, 4136::64, 256::64,
        23::16, "npc:42:adventurer_guild", 2, 2, 15::16, "冒险者公会", 19::16, "林疏 · 委托板",
        5.5::float-64, 42::64, 0::64, 0::64, 0::64>>

    encoded = <<255, 1::16, 1, 57, byte_size(body)::32, body::binary>>
    assert {:ok, ^encoded} = Codec.encode(dir)
    assert {:ok, ^dir} = Codec.decode(encoded)

    # 非法反例：NPC 载体 carrier_entity_id=0、物理锚点 carrier_entity_id!=0、非法 service_kind 必须拒绝
    bad_npc = %{npc | carrier_entity_id: 0}
    {:ok, bad_npc_bin} = Codec.encode(%{dir | endpoints: [bad_npc]})
    assert {:error, :invalid_m1_message} = Codec.decode(bad_npc_bin)

    bad_phys = %{physical | carrier_entity_id: 7}
    {:ok, bad_phys_bin} = Codec.encode(%{dir | endpoints: [bad_phys]})
    assert {:error, :invalid_m1_message} = Codec.decode(bad_phys_bin)

    bad_kind = %{physical | service_kind: 9}
    {:ok, bad_kind_bin} = Codec.encode(%{dir | endpoints: [bad_kind]})
    assert {:error, :invalid_m1_message} = Codec.decode(bad_kind_bin)
  end

  test "58..61 OrderBoardQuery / View / Action / Result 往返与反例拦截" do
    q = %Session.OrderBoardQuery{identity: @id, request_id: 101, target_id: "冒险者公会"}
    body = <<@id_bytes::binary, 101::64, 15::16, "冒险者公会">>
    q_bin = <<255, 1::16, 1, 58, byte_size(body)::32, body::binary>>
    assert {:ok, ^q_bin} = Codec.encode(q)
    assert {:ok, ^q} = Codec.decode(q_bin)

    c = %Session.OrderCommissionEntry{
      commission_key: "adv_copper_01",
      title: "铜矿补给委托",
      region_name: "青岚主城",
      issuer_name: "冒险者委托官·林疏",
      description: "向分会交付铜精矿",
      min_rank: 1,
      gross_bounty: 300,
      service_fee_bps: 500,
      reputation_reward: 120,
      party_shared_rep: 1,
      accepted: 1,
      ready_to_turn_in: 1,
      objectives_text: "铜精矿 × 10\n返回分会交付"
    }

    view = %Session.OrderBoardView{
      identity: @id,
      request_id: 101,
      order_id: 5,
      order_name: "冒险者公会",
      character_name: "旅人甲",
      political_chain: "青岚国 · 青岚商会",
      registered: 1,
      rank: 2,
      reputation: 240,
      suspended: 0,
      in_enclave: 1,
      enclave_name: "青岚主城 · 冒险者公会分会",
      commissions: [c]
    }

    body =
      <<@id_bytes::binary, 101::64, 5::64, 15::16, "冒险者公会", 9::16, "旅人甲", 25::16, "青岚国 · 青岚商会", 1,
        2, 240::32, 0, 1, 37::16, "青岚主城 · 冒险者公会分会", 1::16, 13::16, "adv_copper_01", 18::16,
        "铜矿补给委托", 12::16, "青岚主城", 26::16, "冒险者委托官·林疏", 24::16, "向分会交付铜精矿", 1, 300::64, 500::16,
        120::32, 1, 1, 1, 34::16, "铜精矿 × 10\n返回分会交付">>

    v_bin = <<255, 1::16, 1, 59, byte_size(body)::32, body::binary>>
    assert {:ok, ^v_bin} = Codec.encode(view)
    assert {:ok, ^view} = Codec.decode(v_bin)

    act = %Session.OrderBoardAction{
      identity: @id,
      request_id: 102,
      target_id: "冒险者公会",
      action: Services.order_action_code(:turn_in_commission),
      commission_key: "adv_copper_01"
    }

    body = <<@id_bytes::binary, 102::64, 15::16, "冒险者公会", 4, 13::16, "adv_copper_01">>
    a_bin = <<255, 1::16, 1, 60, byte_size(body)::32, body::binary>>
    assert {:ok, ^a_bin} = Codec.encode(act)
    assert {:ok, ^act} = Codec.decode(a_bin)

    # 接取/交付委托缺少 commission_key 必须拒绝
    {:ok, bad_act_bin} = Codec.encode(%{act | commission_key: ""})
    assert {:error, :invalid_m1_message} = Codec.decode(bad_act_bin)

    res = %Session.OrderBoardResult{
      identity: @id,
      request_id: 102,
      ok: 1,
      reason: "ok",
      rank: 2,
      reputation: 360,
      payout: 285,
      balance: 1285
    }

    body = <<@id_bytes::binary, 102::64, 1, 2::16, "ok", 2, 360::32, 285::64, 1285::64>>
    r_bin = <<255, 1::16, 1, 61, byte_size(body)::32, body::binary>>
    assert {:ok, ^r_bin} = Codec.encode(res)
    assert {:ok, ^res} = Codec.decode(r_bin)

    # ok=0 但 reason="ok" 必须拒绝
    {:ok, bad_res_bin} = Codec.encode(%{res | ok: 0, reason: "ok"})
    assert {:error, :invalid_m1_message} = Codec.decode(bad_res_bin)
  end
end
