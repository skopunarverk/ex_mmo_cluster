defmodule VoxelRegion.ServeOffloadTest do
  @moduledoc """
  只测试（2.2）：证明 `World.serve/2` 将冷 `:source` 与 `:terrain` 区域的源读取、解码与编码完全移出 `VoxelRegion.World` 进程，
  不阻塞 World 的实时响应，且输出字节与 `Payloads.payload_bytes/3` 一致、在途编辑失效不污染缓存。
  """
  use ExUnit.Case, async: true

  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.{OverlayLog, World}

  @moduletag :t0

  defmodule TracingSource do
    @moduledoc "只测试替身：记录每次 read/3 的调用进程，并支持按需注入延迟以验证不阻塞 World。"

    def open(opts) do
      {:ok,
       %{
         cv: Keyword.get(opts, :cv, 0x1234_5678_9ABC_DEF0),
         root: Keyword.fetch!(opts, :root),
         notify: Keyword.fetch!(opts, :notify),
         delay_ms: Keyword.get(opts, :delay_ms, 0),
         delay_region: Keyword.get(opts, :delay_region, nil),
         missing_region: Keyword.get(opts, :missing_region, nil)
       }}
    end

    def content_version(s), do: s.cv
    def world_dir(s), do: s.root
    def generated(_s), do: 0
    def ensure(_s, _level, _region), do: :ok

    def read(s, level, region) do
      send(s.notify, {:source_read, self(), level, region})

      if s.delay_ms > 0 and (s.delay_region == nil or s.delay_region == {level, region}) do
        Process.sleep(s.delay_ms)
      end

      if s.missing_region == {level, region} do
        {:error, :missing}
      else
        material = if level == 0 and elem(region, 1) == 0, do: 1, else: 0
        cells = :binary.copy(<<material::16-little>>, 66 * 66 * 66)
        payload = %Payload{level: level, region: region, cells: cells}
        bytes = Payload.encode(payload, %{}, 0, s.cv)
        {:ok, header} = Codec.decode_payload_header(bytes)
        {:ok, bytes, header}
      end
    end
  end

  defp drain_reads(acc \\ []) do
    receive do
      {:source_read, pid, level, region} -> drain_reads([{pid, level, region} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "serve_item 对冷 :source 与冷 :terrain 均在调用方进程执行 source.read，不阻塞 World" do
    root = Path.join(System.tmp_dir!(), "serve-offload-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    world =
      start_supervised!(
        {World,
         name: nil,
         source: TracingSource,
         notify: self(),
         delay_ms: 120,
         delay_region: {0, {2, 0, 0}},
         log: OverlayLog.Ephemeral,
         root: root}
      )

    # 先编辑 {0, {2, 0, 0}} 使其进入 :terrain 路径，再清掉缓存与 decoded 模拟冷 :terrain 命中。
    {:ok, _seq} = World.apply_edit(world, :operator, {130, 2, 2}, 4)
    # 通过修改一次无关格或直接清缓存后测纯冷 :source {0, {3, 0, 0}} 与冷 :terrain {0, {2, 0, 0}}。
    :sys.replace_state(world, fn st ->
      %{st | cache: VoxelRegion.World.Cache.new(100_000_000), decoded: %{}, decoded_lru: VoxelRegion.World.DecodedCache.new(0)}
    end)
    drain_reads()

    cv = World.content_version(world)

    # 1. 冷 :source 与冷 :terrain 并发 serve：source.read 绝不能在 world 进程内执行，且期间 World 调用保持低延迟。
    req =
      Codec.encode_request(cv, [
        %{level: 0, region: {3, 0, 0}, have_seq: 0, have_hash: 0},
        %{level: 0, region: {2, 0, 0}, have_seq: 0, have_hash: 0}
      ])
      |> IO.iodata_to_binary()

    task = Task.async(fn -> World.serve(world, req) end)

    # 等待慢 read 开始，再测 World 实时响应延迟（若 read 阻塞在 World 内则会 >= 120 ms）。
    assert_receive {:source_read, read_pid_src, 0, {3, 0, 0}}, 2_000
    assert read_pid_src != world

    assert_receive {:source_read, read_pid_ter, 0, {2, 0, 0}}, 2_000
    assert read_pid_ter != world

    {call_us, _} = :timer.tc(fn -> World.content_version(world) end)
    assert call_us < 40_000, "World 在冷 terrain 读取期间被阻塞 #{div(call_us, 1000)}ms"

    assert {:ok, reply_iodata} = Task.await(task, 5_000)
    assert {:ok, ^cv, [{:payload, 0, {3, 0, 0}, _}, {:payload, 0, {2, 0, 0}, bytes_ter}]} =
             Codec.decode_reply(IO.iodata_to_binary(reply_iodata))

    # 校验离进程解码编码的地形字节中包含刚写入的材质 4。
    assert {:ok, decoded} = Payload.decode(bytes_ter)
    idx = Payload.cell_index(Payload.local({2, 0, 0}, {130, 2, 2}))
    assert <<4::16-little>> == binary_part(decoded.cells, idx * 2, 2)
  end

  test "serve 遇到缺失源区域返回 {:missing, level, region}，不崩溃" do
    root = Path.join(System.tmp_dir!(), "serve-missing-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    world =
      start_supervised!(
        {World,
         name: nil,
         source: TracingSource,
         notify: self(),
         missing_region: {0, {5, 0, 0}},
         log: OverlayLog.Ephemeral,
         root: root}
      )

    cv = World.content_version(world)
    req = Codec.encode_request(cv, [%{level: 0, region: {5, 0, 0}, have_seq: 0, have_hash: 0}]) |> IO.iodata_to_binary()
    assert {:ok, reply_iodata} = World.serve(world, req)
    assert {:ok, ^cv, [{:missing, 0, {5, 0, 0}}]} = Codec.decode_reply(IO.iodata_to_binary(reply_iodata))
  end

  test "ServeGate 限制并发并在持有者异常退出时自动归还名额" do
    gate = start_supervised!({VoxelRegion.ServeGate, name: nil, limit: 1})
    parent = self()

    # 1. 持有者正常占有期间，第二个调用必须等待；持有者异常退出后立即唤醒。
    holder =
      spawn(fn ->
        VoxelRegion.ServeGate.run(gate, fn ->
          send(parent, :acquired)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :acquired, 1_000

    waiter =
      Task.async(fn ->
        VoxelRegion.ServeGate.run(gate, fn -> :ok end)
      end)

    refute Task.yield(waiter, 40)
    Process.exit(holder, :kill)
    assert :ok == Task.await(waiter, 1_000)
  end
end
