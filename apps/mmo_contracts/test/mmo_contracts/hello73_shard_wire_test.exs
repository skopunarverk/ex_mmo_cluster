defmodule MmoContracts.Hello73ShardWireTest do
  @moduledoc """
  权威层单测（水平扩展 D4 / Slice 4 — Hello 73）：
  1. `Session.Codec.protocol_version() == 74`，显式拒绝 Hello 72；
  2. M1 Session（`SessionStart`、`Ready`、`InputStart`、`Transfer`）与 M1 Voxel
     （`CanonicalBootstrap`、`CollisionWindow`、`CollisionApplied`、`TimelineFence`、`PropertyBatch`
     含 kind 5 明文与 kind 7 zlib 压缩）尾部携带 `shard_id :: u32 BE`，精确往返且显式拒绝旧 Hello 72 缺省长度；
  3. `0x79 VoxelLogTransaction` 可选小端元数据 tag `4`（`<<4, shard_id::little-32>>`）仅在 `shard_id > 0`
     时写入，`shard_id == 0` 零字节开销以 100% 保持 G0 31 份冻结样本逐字节不变；非法 tag `4`（零值或重复）显式拒绝。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.{Session, Voxel}

  @id %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}
  @next_id %Session.Identity{session_epoch: 2, scene_id: 4, scene_epoch: 5}
  @state %Session.State{
    position: {1.5, 500.0, -2.5},
    velocity: {0.0, 0.0, 0.0},
    grounded: 1,
    yaw: 0
  }
  @profile Session.Profile.default()
  @hash :binary.copy(<<0x2A>>, 32)
  @shard 0x0A0B_0C0D

  test "Hello 73 分片在现行门禁接受 74 并显式拒绝 73" do
    assert Session.Codec.protocol_version() == 74
    hello = %Session.Hello{protocol_version: 74, kernel_id: @hash, profile_id: @hash}
    assert {:ok, bytes} = Session.Codec.encode(hello)
    assert {:ok, ^hello} = Session.Codec.decode(bytes)

    <<prefix::binary-size(9), 74::16, rest::binary>> = bytes

    assert {:error, :invalid_m1_message} =
             Session.Codec.decode(<<prefix::binary, 73::16, rest::binary>>)
  end

  test "M1 Session 四条边界帧尾部携带 shard_id:u32 BE，精确往返且拒绝 Hello 72 截断帧" do
    cases = [
      {324,
       %Session.SessionStart{
         identity: @id,
         entity_id: 41,
         entity_epoch: 5,
         server_tick: 200,
         server_time_us: 9_876_543_210,
         content_version: 123,
         collision_revision: 7,
         baseline_transaction_seq: 99,
         state: @state,
         profile: @profile,
         timeline_origin_us: 1_000,
         shard_id: @shard
       }},
      {44,
       %Session.Ready{
         identity: @id,
         baseline_transaction_seq: 99,
         collision_revision: 7,
         shard_id: @shard
       }},
      {144,
       %Session.InputStart{
         identity: @id,
         anchor_tick: 210,
         transaction_seq: 101,
         collision_revision: 9,
         state: @state,
         origin_tick: 240,
         first_input_seq: 1,
         prediction_lead_ticks: 8,
         shard_id: @shard
       }},
      {166,
       %Session.Transfer{
         identity: @id,
         next_identity: @next_id,
         cut_tick: 250,
         processed_input_seq: 12,
         transaction_seq: 12,
         collision_revision: 9,
         state: @state,
         timeline_origin_us: 2_000,
         shard_id: @shard
       }}
    ]

    for {expected_body_bytes, msg} <- cases do
      assert {:ok, bytes} = Session.Codec.encode(msg)
      assert byte_size(bytes) == 9 + expected_body_bytes
      assert binary_part(bytes, byte_size(bytes) - 4, 4) == <<@shard::unsigned-big-32>>
      assert {:ok, ^msg} = Session.Codec.decode(bytes)

      # 构造缺少末尾 4 B shard_id 的旧 Hello 72 帧，必须显式拒收。
      <<head::binary-size(5), size::32, body::binary>> = bytes
      old_size = size - 4
      old_body = binary_part(body, 0, old_size)

      assert {:error, :invalid_m1_message} =
               Session.Codec.decode(<<head::binary, old_size::32, old_body::binary>>)
    end
  end

  test "M1 Voxel 五类帧（含 kind 5 明文与 kind 7 zlib PropertyBatch）携带 shard_id:u32 BE 并拒绝旧长度" do
    raw_region =
      Voxel.Payload.encode(
        %Voxel.Payload{level: 0, region: {0, 0, 0}, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)},
        %{},
        55,
        123
      )

    bootstrap = %Voxel.CanonicalBootstrap{
      identity: @id,
      content_version: 123,
      collision_revision: 3,
      transaction_seq: 55,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      travel_min_m: {0.0, 0.0, 0.0},
      travel_max_exclusive_m: {64.0, 64.0, 64.0},
      regions: [{{0, 0, 0}, raw_region}],
      solids: [],
      shard_id: @shard
    }

    window = %Voxel.CollisionWindow{
      identity: @id,
      apply_tick: 300,
      content_version: 123,
      collision_revision: 4,
      transaction_seq: 55,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      travel_min_m: {0.0, 0.0, 0.0},
      travel_max_exclusive_m: {64.0, 64.0, 64.0},
      regions: [{{0, 0, 0}, raw_region}],
      solids: [],
      shard_id: @shard
    }

    applied = %Voxel.CollisionApplied{
      identity: @id,
      collision_revision: 5,
      transaction_seq: 56,
      apply_tick: 305,
      changed_chunks: [{0, 0, 0}],
      solid_ops: [],
      shard_id: @shard
    }

    fence = %Voxel.TimelineFence{
      identity: @id,
      server_tick: 305,
      transaction_seq: 56,
      collision_revision: 5,
      shard_id: @shard
    }

    small_batch = %Voxel.PropertyBatch{
      identity: @id,
      transaction_seq: 56,
      l0_min: {0, 0, 0},
      l0_max_exclusive: {1, 1, 1},
      complete: 1,
      hp_enabled: 0,
      digest: @hash,
      thermal_enabled: 0,
      ambient_kelvin: 293.15,
      epochs: <<>>,
      states: [],
      shard_id: @shard
    }

    for msg <- [bootstrap, window, applied, fence, small_batch] do
      assert {:ok, bytes} = Voxel.Codec.encode_m1(msg)
      assert binary_part(bytes, byte_size(bytes) - 4, 4) == <<@shard::unsigned-big-32>>
      assert {:ok, ^msg} = Voxel.Codec.decode_m1(bytes)

      <<head::binary-size(5), size::32, body::binary>> = bytes
      old_size = size - 4
      old_body = binary_part(body, 0, old_size)

      assert {:error, :invalid_m1_message} =
               Voxel.Codec.decode_m1(<<head::binary, old_size::32, old_body::binary>>)
    end

    # 大窗口 PropertyBatch（kind 7 zlib 压缩尾段）同样保留并还原 shard_id。
    big_epochs =
      for x <- 0..300, into: <<>>, do: <<x::signed-32, 0::signed-32, 0::signed-32, x::64>>

    big_batch = %{small_batch | epochs: big_epochs}

    assert {:ok, <<255, 1::16, 3, 7, _::binary>> = compressed_bytes} =
             Voxel.Codec.encode_m1(big_batch)

    assert {:ok, ^big_batch} = Voxel.Codec.decode_m1(compressed_bytes)
  end

  test "0x79 VoxelLogTransaction 可选 tag 4 承载非零 shard_id，零分片保持零字节兼容 G0" do
    base_txn = %{seq: 42, entries: [], coarse: []}
    zero_bytes = IO.iodata_to_binary(Voxel.Codec.encode_transaction(base_txn))

    zero_explicit =
      IO.iodata_to_binary(Voxel.Codec.encode_transaction(Map.put(base_txn, :shard_id, 0)))

    assert zero_bytes == zero_explicit
    assert {:ok, ^base_txn} = Voxel.Codec.decode_transaction(zero_bytes)

    sharded_txn = Map.put(base_txn, :shard_id, 2)
    sharded_bytes = IO.iodata_to_binary(Voxel.Codec.encode_transaction(sharded_txn))
    assert sharded_bytes == zero_bytes <> <<4, 2::little-32>>
    assert {:ok, ^sharded_txn} = Voxel.Codec.decode_transaction(sharded_bytes)

    # 非法 tag 4（零值或重复）必须显式拒绝。
    assert {:error, :invalid_transaction} =
             Voxel.Codec.decode_transaction(zero_bytes <> <<4, 0::little-32>>)

    assert {:error, :invalid_transaction} =
             Voxel.Codec.decode_transaction(sharded_bytes <> <<4, 2::little-32>>)
  end
end
