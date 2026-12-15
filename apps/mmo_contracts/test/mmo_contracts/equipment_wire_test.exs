defmodule MmoContracts.EquipmentWireTest do
  use ExUnit.Case, async: true
  alias MmoContracts.Session
  alias Session.Codec
  @id %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  test "Hello 68 装备请求与回执" do
    assert Codec.protocol_version() == 68
    q = %Session.EquipmentQuery{identity: @id, request_id: 7}

    a = %Session.EquipmentAction{
      identity: @id,
      request_id: 8,
      action: 1,
      slot: 1,
      item_id: 1,
      slots_text: "head=11"
    }

    e = %Session.EquipmentSlotEntry{
      slot: 1,
      item_id: 1,
      slots_text: "head=11",
      name: "镐",
      holdable_id: "",
      category: 1,
      mass_kg: 1.0,
      power: 36.0,
      armor: 0.0,
      insulation_clo: 0.0,
      thermal_shield: 0.0
    }

    s =
      struct!(
        Session.EquipmentState,
        Map.merge(
          MmoContracts.Equipment.empty_sheet()
          |> Map.take(Map.keys(Session.EquipmentState.__struct__())),
          %{identity: @id, request_id: 8, ok: 1, reason: "ok", slots: [e]}
        )
      )

    for {packet, k} <- [{q, 51}, {a, 52}, {s, 53}] do
      assert {:ok, raw} = Codec.encode(packet)
      bytes = IO.iodata_to_binary(raw)
      assert {:ok, ^packet} = Codec.decode(bytes)
      assert :binary.at(bytes, 4) == k
    end

    {:ok, query} = Codec.encode(q)
    assert <<255, 1::16, 1, 51, 32::32, 1::64, 2::64, 3::64, 7::64>> == query
    {:ok, action} = Codec.encode(a)

    assert <<255, 1::16, 1, 52, 45::32, 1::64, 2::64, 3::64, 8::64, 1, 1, 1::16, 7::16,
             "head=11">> == action

    {:ok, state} = Codec.encode(s)

    assert <<255, 1::16, 1, 53, 213::32, 1::64, 2::64, 3::64, 8::64, 1, 2::16, "ok", 1::16, 1,
             1::16, 7::16, "head=11", 3::16, "镐", 0::16, 1, 1.0::float, 36.0::float, 0::192,
             0::512, 0::16, 12.0::float, 0::128, 1.0::float, 0::128>> == state

    for bad <- [
          %{a | action: 4},
          %{a | slot: 0},
          %{a | action: 2},
          %{s | reason: "x"},
          %{s | ok: 0},
          %{s | attack_power: -1.0},
          %{s | mining_power: -1.0},
          %{s | total_armor: -1.0},
          %{s | total_clo: -1.0},
          %{s | coherence_bonus: -1.0},
          %{s | total_mass_kg: -1.0},
          %{s | move_speed_factor: 1.01},
          %{s | heat_resist_pct: 101.0},
          %{s | damage_reduction_pct: -1.0},
          %{s | slots: [%{e | mass_kg: -1.0}]},
          %{s | slots: [%{e | thermal_shield: 1.01}]},
          %{s | slots: [e, e]},
          %{s | slots: [%{e | slot: 2}, e]},
          %{s | slots: [%{e | category: 7}]}
        ] do
      assert {:error, _} = Codec.encode(bad)
    end

    # 手写非法头与负质量，绕过出站校验单独验证入站。
    <<head::binary-size(41), 1, tail::binary>> = state
    assert {:error, _} = Codec.decode(head <> <<0>> <> tail)
    <<prefix::binary-size(68), _::64, rest::binary>> = state
    assert {:error, _} = Codec.decode(prefix <> <<-1.0::float>> <> rest)

    {:ok, raw} = Codec.encode(s)
    b = IO.iodata_to_binary(raw)

    assert {:error, _} =
             Codec.decode(
               binary_part(b, 0, byte_size(b) - 16) <> <<0x7FF0000000000000::64, 0::64>>
             )
  end
end
