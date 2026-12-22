defmodule MmoContracts.PropertyBatchTest do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias MmoContracts.Voxel.Codec

  # 只测试：历史冻结 property-batch.bin（Hello 72 前无尾部 shard_id）显式拒收；补齐 Hello 74 尾部空 volleys 与 shard_id 后逐字节往返一致。
  test "完整批次跨语言黄金帧与截断拒绝" do
    path = Path.expand("../../../../Voxim/Docs/R7/fixtures/property-batch.bin", __DIR__)
    legacy = File.read!(path)
    assert {:error, :invalid_m1_message} = Codec.decode_m1(legacy)

    <<head::binary-size(5), size::32, body::binary-size(size)>> = legacy
    bytes = <<head::binary, size + 8::32, body::binary, 0::64>>

    assert {:ok, batch} = Codec.decode_m1(bytes)
    assert batch.transaction_seq == 10
    assert batch.shard_id == 0
    assert batch.complete == 1 and batch.hp_enabled == 1
    assert batch.epochs == <<1::32, 1::32, 1::32, 4::64>>
    assert [<<0x7E, _::binary>>] = batch.states
    assert {:ok, ^bytes} = Codec.encode_m1(batch)

    for size <- 0..(byte_size(bytes) - 1) do
      assert {:error, :invalid_m1_message} = Codec.decode_m1(binary_part(bytes, 0, size))
    end
  end
end
