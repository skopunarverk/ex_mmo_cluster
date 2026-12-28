defmodule MmoContracts.PropertyBatchZlibWireTest do
  use ExUnit.Case, async: true

  @moduletag :t0

  alias MmoContracts.{Session, Voxel}

  defp identity, do: %Session.Identity{session_epoch: 11, scene_id: 2, scene_epoch: 5}
  defp digest, do: :binary.copy(<<0x5A>>, 32)

  defp small_batch do
    %Voxel.PropertyBatch{
      identity: identity(),
      transaction_seq: 100,
      l0_min: {60, 3, 0},
      l0_max_exclusive: {63, 4, 2},
      complete: 1,
      hp_enabled: 1,
      digest: digest(),
      thermal_enabled: 1,
      ambient_kelvin: 293.15,
      epochs: <<60 * 64::signed-32, 3 * 64::signed-32, 0::signed-32, 7::64>>,
      states: []
    }
  end

  defp large_batch(count) do
    epochs =
      for i <- 0..(count - 1), into: <<>> do
        <<60 * 64 + i::signed-32, 3 * 64 + rem(i, 4)::signed-32, div(i, 64)::signed-32,
          i + 1::64>>
      end

    states =
      for i <- 0..31 do
        {:ok, bin} =
          Voxel.Codec.encode(
            {:voxel_property_state,
             %{
               request_id: 0,
               seq: 200,
               micro: {(60 * 64 + i) * 8, 3 * 64 * 8, 0},
               granularity: 0,
               incarnation: i + 1,
               owner: {100 + i, 0},
               material: 1,
               hp: 100.0,
               max_hp: 100.0,
               defense: 1.0,
               digest: digest(),
               flags: 0,
               temperature_kelvin: 293.15
             }}
          )

        IO.iodata_to_binary(bin)
      end

    %Voxel.PropertyBatch{
      identity: identity(),
      transaction_seq: 200,
      l0_min: {60, 3, 0},
      l0_max_exclusive: {63, 4, 2},
      complete: 1,
      hp_enabled: 1,
      digest: digest(),
      thermal_enabled: 1,
      ambient_kelvin: 293.15,
      epochs: epochs,
      states: states
    }
  end

  test "Hello 71 版本号生效，旧 Hello 61 / 60 被显式拒绝" do
    version = Session.Codec.protocol_version()

    hello = %Session.Hello{
      protocol_version: version,
      kernel_id: <<1::256>>,
      profile_id: <<2::256>>
    }

    assert {:ok, wire} = Session.Codec.encode(hello)
    assert {:ok, ^hello} = Session.Codec.decode(wire)

    <<prefix::binary-size(9), ^version::16, tail::binary>> = wire
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<61::16>> <> tail)
    assert {:error, :invalid_m1_message} = Session.Codec.decode(prefix <> <<60::16>> <> tail)
  end

  test "小体积 PropertyBatch 保持 kind 5 原始编码，大体积自动走 kind 7 zlib 并无损还原" do
    small = small_batch()
    assert {:ok, <<255, 1::16, 3, 5, _::binary>> = small_wire} = Voxel.Codec.encode_m1(small)
    assert {:ok, ^small} = Voxel.Codec.decode_m1(small_wire)

    large = large_batch(600)

    assert {:ok, <<255, 1::16, 3, 7, body_len::32, body::binary-size(body_len)>> = large_wire} =
             Voxel.Codec.encode_m1(large)

    raw_size = byte_size(large.epochs) + Enum.sum(Enum.map(large.states, &byte_size/1))
    assert byte_size(large_wire) < div(raw_size, 3)

    assert {:ok, decoded} = Voxel.Codec.decode_m1(large_wire)
    assert decoded == large
    assert decoded.preencoded_payload == nil
    assert body_len == byte_size(body)
  end

  test "preencoded_payload 直通与直接 encode_m1 产出逐字节全等的线帧" do
    large = large_batch(400)
    payload = Voxel.Codec.encode_property_batch_payload(large)
    assert {:zlib, raw_bytes, compressed} = payload
    assert raw_bytes > 4096
    assert byte_size(compressed) + 4 < raw_bytes

    preencoded = %{large | epochs: <<>>, states: [], preencoded_payload: payload}
    assert {:ok, direct_wire} = Voxel.Codec.encode_m1(large)
    assert {:ok, fast_wire} = Voxel.Codec.encode_m1(preencoded)
    assert fast_wire == direct_wire
    assert {:ok, ^large} = Voxel.Codec.decode_m1(fast_wire)
  end

  test "kind 7 异常头、损坏 zlib、声明长度不符与超限解压统一 fail-closed 拒绝" do
    large = large_batch(400)

    {:ok, <<255, 1::16, 3, 7, _len::32, id::binary-size(24), raw_bytes::32, compressed::binary>>} =
      Voxel.Codec.encode_m1(large)

    frame = fn body -> <<255, 1::16, 3, 7, byte_size(body)::32, body::binary>> end

    # raw_bytes == 0 与超 256 MiB 上限
    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(frame.(<<id::binary, 0::32, compressed::binary>>))

    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(frame.(<<id::binary, 268_435_457::32, compressed::binary>>))

    # raw_bytes 与实际解压长度差 1 字节
    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(frame.(<<id::binary, raw_bytes - 1::32, compressed::binary>>))

    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(frame.(<<id::binary, raw_bytes + 1::32, compressed::binary>>))

    # 截断或篡改 zlib 正文
    truncated = binary_part(compressed, 0, byte_size(compressed) - 4)

    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(frame.(<<id::binary, raw_bytes::32, truncated::binary>>))

    <<first, rest::binary>> = compressed
    corrupted = <<Bitwise.bxor(first, 0xFF), rest::binary>>

    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(frame.(<<id::binary, raw_bytes::32, corrupted::binary>>))

    # 空压缩体
    assert {:error, :invalid_m1_message} =
             Voxel.Codec.decode_m1(frame.(<<id::binary, raw_bytes::32>>))

    # 合法 zlib 内部载荷违反 accept_m1（complete=1 时不允许携带 bursts）
    bad_burst =
      Voxel.Codec.encode_bursts(%{
        {:structure, {1, 0}} => %{
          t0_us: 1_000,
          center: {1.0, 2.0, 3.0},
          radius_m: 1.5,
          energy_mj: 100,
          temperature_k: 500.0
        }
      })

    bad_batch = %{large | complete: 1, bursts: bad_burst}
    {:ok, bad_wire} = Voxel.Codec.encode_m1(bad_batch)
    assert {:error, :invalid_m1_message} = Voxel.Codec.decode_m1(bad_wire)
  end
end
