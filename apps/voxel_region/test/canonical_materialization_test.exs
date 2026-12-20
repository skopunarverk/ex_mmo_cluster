defmodule VoxelRegion.CanonicalMaterializationTest do
  @moduledoc """
  只测试：Payloads 纯物化边界与真实有界 Task。构造合法区域输入和不相关远处大表，Source 仅在读取前设闸，
  用 worker 的真实堆内存证明完整 World 未被复制；不启动 World、数据库或网络，不取运行中 authority 私有状态。
  单区与多区共用相同路径；输出次序、快照 N 和缓存接纳一起核对。此测量不代替城市启动 RSS 验收。
  """
  use ExUnit.Case, async: true
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.World.{Cache, Payloads}
  @moduletag :t0

  defmodule HeldSource do
    def read(%{observer: observer}, level, region) do
      send(observer, {:reading, self(), region})
      receive do: (:continue_read -> :ok)

      payload = %Payload{
        level: level,
        region: region,
        cells: :binary.copy(<<0, 0>>, Payload.extent() ** 3)
      }

      bytes = Payload.encode(payload, %{}, 7, 123)
      {:ok, header} = Codec.decode_payload_header(bytes)
      {:ok, bytes, header}
    end
  end

  for coords <- [[{0, 0, 0}], [{1, 0, 0}, {0, 0, 0}]] do
    test "#{length(coords)} 个冷区域的 worker 不复制远处大表，输出保持同 N 与输入次序" do
      coords = unquote(Macro.escape(coords))

      # 远处已确认数据与本次区域无关；纯函数输入允许直接构造，并不注入在线 World。
      far_damage =
        Map.new(1..80_000, fn n ->
          {{0, {n + 10_000, 500, 0}}, %{hp: 100.0, temperature_k: 293.15, owner: {n, 0}}}
        end)

      state = %{
        seq: 9,
        cv: 123,
        source: HeldSource,
        source_state: %{observer: self()},
        cache: Cache.new(1_048_576),
        overlay_regions: %{},
        region_bases: %{},
        snapshots: MapSet.new(),
        damage: far_damage
      }

      assert :erts_debug.flat_size(far_damage) * :erlang.system_info(:wordsize) > 8_000_000
      owner = Task.async(fn -> Payloads.canonical_regions(state, coords) end)

      readers =
        for _ <- coords do
          assert_receive {:reading, worker, coord}, 5_000
          {worker, coord}
        end

      try do
        for {worker, coord} <- readers do
          assert worker != owner.pid, "单区读取仍发生在持有完整 World 的调用 owner"
          {:memory, bytes} = Process.info(worker, :memory)

          IO.puts(
            "CANONICAL_WORKER_MEMORY region=#{inspect(coord)} bytes=#{bytes} regions=#{length(coords)}"
          )

          assert bytes < 1_048_576, "局部区域 worker 携带了 #{bytes} B 大堆"
        end
      after
        for {worker, _} <- readers, do: send(worker, :continue_read)
      end

      assert {:ok, regions, next} = Task.await(owner, 5_000)
      assert Enum.map(regions, &elem(&1, 0)) == coords

      for {coord, bytes} <- regions do
        assert {:ok, %{seq: 9, content_version: 123, region: ^coord}} =
                 Codec.decode_payload_header(bytes)

        assert Payloads.cached?(next, {0, coord})
      end
    end
  end
end
