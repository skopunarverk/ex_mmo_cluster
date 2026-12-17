defmodule MmoContracts.ActionCueWireTest do
  use ExUnit.Case, async: true
  alias MmoContracts.Movement.Codec
  @moduletag :t0

  # 大端固定帧，含 9 字节信封，供 UE 逐字节核对。
  # FF0001020600000052000000000000000100000000000000020000000000000003000000000000002A0000000000000063000000000000000700000000000000010000000000000001000D61747461636B5F627265617468010384
  @sample Base.decode16!(
            "FF0001020600000052000000000000000100000000000000020000000000000003000000000000002A0000000000000063000000000000000700000000000000010000000000000001000D61747461636B5F627265617468010384"
          )

  test "动作阶段、身份及字节序冻结" do
    assert {:ok,
            %MmoContracts.Movement.ActionCue{
              identity: %{session_epoch: 1, scene_id: 2, scene_epoch: 3},
              server_tick: 42,
              entity_id: 99,
              entity_epoch: 7,
              life_generation: 1,
              cue_seq: 1,
              action_id: "attack_breath",
              phase: 1,
              duration_ms: 900
            } = cue} = Codec.decode(@sample)

    assert {:ok, @sample} = Codec.encode(cue)

    for phase <- 1..3 do
      limit = %{
        cue
        | action_id: String.duplicate("龙", 21) <> "x",
          phase: phase,
          duration_ms: 60_000
      }

      assert {:ok, bytes} = Codec.encode(limit)
      assert {:ok, ^limit} = Codec.decode(bytes)
    end
  end

  test "非法代次、序号、动作键、阶段和时长拒收" do
    assert {:ok, cue} = Codec.decode(@sample)

    for {field, value} <- [
          phase: 0,
          phase: 4,
          cue_seq: 0,
          life_generation: 0,
          action_id: "",
          action_id: <<255>>,
          action_id: <<"cast", 0, "x">>,
          action_id: String.duplicate("a", 65),
          duration_ms: 60_001
        ] do
      assert {:ok, bytes} = Codec.encode(Map.put(cue, field, value))
      assert {:error, :invalid_m1_message} = Codec.decode(bytes)
    end
  end
end
