defmodule MmoContracts.EquipmentWireTest do
  use ExUnit.Case, async: true
  alias MmoContracts.Session
  alias Session.Codec
  @id %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  test "Hello 71 装备请求与回执" do
    assert Codec.protocol_version() == 75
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

    for {packet, k} <- [{q, 51}, {a, 52}, {s, 53}, {%{s | slots: [%{e | category: 7}]}, 53}] do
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
          %{s | slots: [%{e | category: 8}]}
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

  test "54/55 手写字节、往返和拒绝域" do
    a = %Session.ItemUseAction{identity: @id, request_id: 9, item_id: 14, slots_text: ""}

    assert {:ok, <<255, 1::16, 1, 54, 36::32, 1::64, 2::64, 3::64, 9::64, 14::16, 0::16>> = bytes} =
             Codec.encode(a)

    assert {:ok, ^a} = Codec.decode(bytes)
    assert {:error, _} = Codec.encode(%{a | item_id: 0})
    assert {:error, _} = Codec.encode(%{a | slots_text: String.duplicate("a", 129)})

    entry = %Session.ActiveEffectEntry{
      effect_id: "herbal_heal",
      effect_name: "草药促愈膏",
      remaining_s: 179.0,
      duration_s: 180.0,
      heal_rate_mult: 2.0,
      warmth_clo_bonus: 0.0,
      heat_resist_bonus_pct: 0.0,
      armor_bonus: 0.0,
      coherence_bonus: 0.0
    }

    state = %Session.ActiveEffectsState{
      identity: @id,
      request_id: 9,
      ok: 1,
      reason: "ok",
      effects: [entry],
      total_heal_rate_mult: 2.0,
      total_warmth_clo_bonus: 0.0,
      total_heat_resist_bonus_pct: 0.0,
      total_armor_bonus: 0.0,
      total_coherence_bonus: 0.0
    }

    assert {:ok, b} = Codec.encode(state)

    assert b ==
             <<255, 1::16, 1, 55, 165::32, 1::64, 2::64, 3::64, 9::64, 1, 2::16, "ok", 1::16,
               11::16, "herbal_heal", 15::16, "草药促愈膏", 179.0::float, 180.0::float, 2.0::float,
               0::256, 2.0::float, 0::256>>

    assert {:ok, ^state} = Codec.decode(b)
    assert {:error, _} = Codec.encode(%{a | slots_text: "\uFFFE"})
    assert {:error, _} = Codec.encode(%{state | ok: 0, reason: "\uFFFF"})
    assert {:error, _} = Codec.decode(:binary.replace(b, "草", "\uFFFE"))
    assert {:error, _} = Codec.encode(%{state | request_id: -1})
    full = for n <- 10..25, do: %{entry | effect_id: "e#{n}"}
    assert {:ok, max_packet} = Codec.encode(%{state | effects: full})
    assert {:ok, %{effects: ^full}} = Codec.decode(max_packet)
    assert {:error, _} = Codec.encode(%{state | effects: full ++ [entry]})
    <<list_prefix::binary-size(46), 1::16, row::binary-size(86), summary::binary>> = b
    <<_::binary-size(9), fields::binary>> = list_prefix

    assert {:error, _} =
             Codec.decode(
               <<255, 1::16, 1, 55, 251::32, fields::binary, 2::16, row::binary, row::binary,
                 summary::binary>>
             )

    for bad <- [
          %{state | ok: 0},
          %{state | effects: [entry, entry]},
          %{state | effects: [entry, %{entry | effect_id: "a"}]},
          %{state | effects: [%{entry | remaining_s: 181.0}]},
          %{state | total_heat_resist_bonus_pct: 86.0},
          %{state | total_heal_rate_mult: 0.0}
        ] do
      assert {:error, _} = Codec.encode(bad)
    end

    <<head::binary-size(41), 1, rest::binary>> = b
    assert {:error, _} = Codec.decode(head <> <<0>> <> rest)
    <<prefix::binary-size(78), _::64, tail::binary>> = b
    assert {:error, _} = Codec.decode(prefix <> <<0x7FF0000000000000::64>> <> tail)
  end
end
