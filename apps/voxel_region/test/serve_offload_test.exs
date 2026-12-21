defmodule VoxelRegion.ServeOffloadTest do
  @moduledoc """
  只测试（2.2）：证明 `World.serve/2` 将冷 `:source` 与 `:terrain` 区域的源读取、解码与编码完全移出 `VoxelRegion.World` 进程，
  不阻塞 World 的实时响应，且输出字节与 `Payloads.payload_bytes/3` 一致、在途编辑失效不污染缓存。
  """
  use ExUnit.Case, async: false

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

  # 回归（2026-12-19 线上 HTTP 13.3 s / thermal_sim 9.84 s 尖峰；R7 收敛到 Store 冷生成边界）：
  # 仅真正冷生成（GeneratedStore / FloatingIslandStore generate_locked）受 ServeGate 限流，避免打满低核 DirtyCpu 同时不误阻均匀区。
  test "并发 serve 的冷生成受全局 ServeGate 并发上限约束" do
    root = Path.join(System.tmp_dir!(), "serve-gate-cold-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    limit =
      case Process.whereis(VoxelRegion.ServeGate) do
        nil ->
          start_supervised!({VoxelRegion.ServeGate, name: VoxelRegion.ServeGate, limit: 1})
          1

        pid ->
          :sys.get_state(pid).limit
      end

    world =
      start_supervised!(
        {World,
         name: nil,
         source: VoxelRegion.FloatingIslandStore,
         log: OverlayLog.Ephemeral,
         root: root}
      )

    cv = World.content_version(world)
    parent = self()

    holders =
      for i <- 1..limit do
        spawn(fn ->
          VoxelRegion.ServeGate.run(fn ->
            send(parent, {:cold_gate_held, i})
            Process.sleep(:infinity)
          end)
        end)
      end

    on_exit(fn -> Enum.each(holders, &Process.exit(&1, :kill)) end)
    for i <- 1..limit, do: assert_receive({:cold_gate_held, ^i}, 1_000)

    # 主岛地表 mixed region {0, 0, 0} 未缓存：冷生成必须排队等待 ServeGate，释放后立刻完成。
    req =
      Codec.encode_request(cv, [
        %{level: 0, region: {0, 0, 0}, have_seq: 0, have_hash: 0}
      ])
      |> IO.iodata_to_binary()

    task = Task.async(fn -> World.serve(world, req) end)
    refute Task.yield(task, 80)
    Enum.each(holders, &Process.exit(&1, :kill))
    assert {:ok, reply_iodata} = Task.await(task, 15_000)
    assert {:ok, ^cv, [{:payload, 0, {0, 0, 0}, _}]} = Codec.decode_reply(IO.iodata_to_binary(reply_iodata))
  end

  # 回归（2026-12-19 线上回青岚 47 s / 78 轮 PageLoad / 894/1025 缓存命中仍触发装页）：
  # 载荷缓存命中的已退休区域必须经无页闸快路径直接回 unchanged / payload，不得重装 PG 页。
  test "serve 命中 state.cache 的已退休区域直接返回 unchanged/payload，不触发 PageLoad 重装" do
    root = Path.join(System.tmp_dir!(), "serve-cache-fast-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    world =
      start_supervised!(
        {World,
         name: nil,
         source: TracingSource,
         notify: self(),
         log: OverlayLog.File,
         residency_idle_s: 30,
         root: root}
      )

    cv = World.content_version(world)
    key = {0, {3, 0, 0}}

    req_cold =
      Codec.encode_request(cv, [%{level: 0, region: {3, 0, 0}, have_seq: 0, have_hash: 0}])
      |> IO.iodata_to_binary()

    assert {:ok, resp1} = World.serve(world, req_cold)
    assert {:ok, ^cv, [{:payload, 0, {3, 0, 0}, bytes1}]} = Codec.decode_reply(IO.iodata_to_binary(resp1))
    assert {:ok, header1} = Codec.decode_payload_header(bytes1)

    # 显式维护后该页退休（离开 state.resident），但压缩载荷仍保留在 state.cache 中。
    assert World.maintain_residency(world).status == :ready
    refute VoxelRegion.World.Pages.resident?(:sys.get_state(world), key)
    assert VoxelRegion.World.Payloads.cached?(:sys.get_state(world), key)

    # 1. 带匹配 (have_seq, have_hash) 再次请求 -> 直接回 unchanged，且不得重新装入 state.resident！
    req_unchanged =
      Codec.encode_request(cv, [
        %{level: 0, region: {3, 0, 0}, have_seq: header1.seq, have_hash: header1.hash}
      ])
      |> IO.iodata_to_binary()

    assert {:ok, resp2} = World.serve(world, req_unchanged)
    assert {:ok, ^cv, [{:unchanged, 0, {3, 0, 0}}]} = Codec.decode_reply(IO.iodata_to_binary(resp2))
    refute VoxelRegion.World.Pages.resident?(:sys.get_state(world), key)

    # 2. 不带本地基底（have_seq=0）再次请求 -> 直接从 state.cache 回 payload，同样不触发 PageLoad！
    assert {:ok, resp3} = World.serve(world, req_cold)
    assert {:ok, ^cv, [{:payload, 0, {3, 0, 0}, ^bytes1}]} = Codec.decode_reply(IO.iodata_to_binary(resp3))
    refute VoxelRegion.World.Pages.resident?(:sys.get_state(world), key)
  end

  # 回归（2026-12-19 线上 HTTP L1-L5 批次每次多装上百个无用祖页 pages=514 rows=0）：
  # Closure {:prepare, keys} 只对可能触发有限液体接纳的 L0 区域携带粗层祖页，L1-L5 及无液体 L0 不膨胀祖页。
  test "Closure {:prepare, keys} 不为 L1-L5 或未启用液体的 L0 区域膨胀粗层祖页" do
    base_state = %{liquid_bounds: nil, properties: nil, cache: nil}

    assert {[{1, {2, 0, 0}}], [], []} ==
             VoxelRegion.World.Closure.needs(base_state, {:prepare, [{1, {2, 0, 0}}]})

    assert {[{0, {2, 0, 0}}], [], []} ==
             VoxelRegion.World.Closure.needs(base_state, {:prepare, [{0, {2, 0, 0}}]})

    liquid_state = %{
      liquid_bounds: {{-64, -64, -64}, {64, 64, 64}},
      properties: %{liquid: %{step_seconds: 1}},
      cache: nil
    }

    # L1 区域永远不会触发 adopt_liquid_regions，不得带 L2-L5 祖页。
    assert {[{1, {0, 0, 0}}], [], []} ==
             VoxelRegion.World.Closure.needs(liquid_state, {:prepare, [{1, {0, 0, 0}}]})

    # 越界 L0 也不触发液体接纳，不带粗层祖页。
    assert {[{0, {10, 0, 0}}], [], []} ==
             VoxelRegion.World.Closure.needs(liquid_state, {:prepare, [{0, {10, 0, 0}}]})

    # 干区/湿区在 prepare 阶段统一只预备 L0；确有待接纳水源时由 adopt_liquid_regions 动态补齐 L1–L5（见 prepare_liquid_paging_test）。
    assert {[{0, {0, 0, 0}}], [], []} ==
             VoxelRegion.World.Closure.needs(liquid_state, {:prepare, [{0, {0, 0, 0}}]})
  end

  # R7 回归（RC4）：ServeGate 仅限流真正的重生成与重编解码；均匀空气 region 的 ensure/read 必须在闸门占满时立即返回。
  test "R7: ServeGate 占满时均匀空气 region 的 serve 立即返回不阻塞" do
    root = Path.join(System.tmp_dir!(), "serve-gate-uniform-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    limit =
      case Process.whereis(VoxelRegion.ServeGate) do
        nil ->
          start_supervised!({VoxelRegion.ServeGate, name: VoxelRegion.ServeGate, limit: 1})
          1

        pid ->
          :sys.get_state(pid).limit
      end

    world =
      start_supervised!(
        {World,
         name: nil,
         source: VoxelRegion.FloatingIslandStore,
         log: OverlayLog.Ephemeral,
         root: root}
      )

    cv = World.content_version(world)
    parent = self()

    holders =
      for i <- 1..limit do
        spawn(fn ->
          VoxelRegion.ServeGate.run(fn ->
            send(parent, {:gate_held, i})
            Process.sleep(:infinity)
          end)
        end)
      end

    on_exit(fn -> Enum.each(holders, &Process.exit(&1, :kill)) end)
    for i <- 1..limit, do: assert_receive({:gate_held, ^i}, 1_000)

    # 远超出浮空岛外接圆的高空纯空气区，绝不该排在 ServeGate 后面被饿死。
    req =
      Codec.encode_request(cv, [
        %{level: 0, region: {200, 10, 200}, have_seq: 0, have_hash: 0}
      ])
      |> IO.iodata_to_binary()

    task = Task.async(fn -> World.serve(world, req) end)
    assert {:ok, reply_iodata} = Task.await(task, 500)
    assert {:ok, ^cv, [{:payload, 0, {200, 10, 200}, _bytes}]} =
             Codec.decode_reply(IO.iodata_to_binary(reply_iodata))
  end

  test "ServeGate.coalesce 合并并发同键计算并在领跑者崩溃时向等待者接棒" do
    gate = start_supervised!({VoxelRegion.ServeGate, name: nil, limit: 1})
    runs = :atomics.new(1, signed: false)
    parent = self()

    tasks =
      for i <- 1..4 do
        Task.async(fn ->
          VoxelRegion.ServeGate.coalesce(gate, {:k, :shared}, fn ->
            :atomics.add(runs, 1, 1)
            send(parent, {:leader_started, i})
            Process.sleep(80)
            {:ok, :shared_value}
          end)
        end)
      end

    assert_receive {:leader_started, _}, 1_000
    assert Enum.all?(tasks, &(Task.await(&1, 2_000) == {:ok, :shared_value}))
    assert :atomics.get(runs, 1) == 1

    # 领跑者被强杀后，等待者立即接棒执行并返回成功，不卡死且不残留脏键。
    leader =
      spawn(fn ->
        VoxelRegion.ServeGate.coalesce(gate, {:k, :failover}, fn ->
          send(parent, {:failover_leader, self()})
          Process.sleep(:infinity)
        end)
      end)

    assert_receive {:failover_leader, ^leader}, 1_000

    follower =
      Task.async(fn ->
        VoxelRegion.ServeGate.coalesce(gate, {:k, :failover}, fn -> {:ok, :promoted} end)
      end)

    refute Task.yield(follower, 40)
    Process.exit(leader, :kill)
    assert {:ok, :promoted} == Task.await(follower, 1_000)
  end

  test "并发冷 serve 同一区域只读源一次，期间编辑递增 payload_epoch 后不复用旧在途结果" do
    root = Path.join(System.tmp_dir!(), "serve-coalesce-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    if Process.whereis(VoxelRegion.ServeGate) == nil do
      start_supervised!({VoxelRegion.ServeGate, name: VoxelRegion.ServeGate, limit: 2})
    end

    world =
      start_supervised!(
        {World,
         name: nil,
         source: TracingSource,
         notify: self(),
         delay_ms: 120,
         delay_region: {0, {3, 0, 0}},
         log: OverlayLog.Ephemeral,
         root: root}
      )

    cv = World.content_version(world)
    drain_reads()

    req =
      Codec.encode_request(cv, [%{level: 0, region: {3, 0, 0}, have_seq: 0, have_hash: 0}])
      |> IO.iodata_to_binary()

    # 3 个并发冷请求命中同一区域：TracingSource.read 只能被调用 1 次，3 份响应正文完全一致。
    tasks = for _ <- 1..3, do: Task.async(fn -> World.serve(world, req) end)
    replies = Enum.map(tasks, &Task.await(&1, 5_000))

    reads = drain_reads()
    assert Enum.count(reads, fn {_, lvl, reg} -> {lvl, reg} == {0, {3, 0, 0}} end) == 1

    payloads =
      Enum.map(replies, fn {:ok, iodata} ->
        assert {:ok, ^cv, [{:payload, 0, {3, 0, 0}, bytes}]} =
                 Codec.decode_reply(IO.iodata_to_binary(iodata))

        bytes
      end)

    assert length(Enum.uniq(payloads)) == 1

    # 清缓存后发起慢冷读，期间对该区提交编辑 -> 新请求必须走新 payload_epoch 拿到材质 4，绝不复用旧在途字节。
    :sys.replace_state(world, fn st ->
      %{st | cache: VoxelRegion.World.Cache.new(100_000_000), decoded: %{}, decoded_lru: VoxelRegion.World.DecodedCache.new(0)}
    end)

    drain_reads()
    stale_task = Task.async(fn -> World.serve(world, req) end)
    assert_receive {:source_read, _, 0, {3, 0, 0}}, 2_000

    {:ok, _seq} = World.apply_edit(world, :operator, {194, 2, 2}, 4)
    fresh_task = Task.async(fn -> World.serve(world, req) end)

    assert {:ok, _} = Task.await(stale_task, 5_000)
    assert {:ok, fresh_iodata} = Task.await(fresh_task, 5_000)

    assert {:ok, ^cv, [{:payload, 0, {3, 0, 0}, fresh_bytes}]} =
             Codec.decode_reply(IO.iodata_to_binary(fresh_iodata))

    assert {:ok, decoded} = Payload.decode(fresh_bytes)
    idx = Payload.cell_index(Payload.local({3, 0, 0}, {194, 2, 2}))
    assert <<4::16-little>> == binary_part(decoded.cells, idx * 2, 2)
  end

  test "Pages.stage 按真实层级依赖精确失效：装入 L0 页与纯属性块不误清已缓存的 L1-L5 粗层载荷" do
    root = Path.join(System.tmp_dir!(), "pages-invalidate-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    world =
      start_supervised!(
        {World,
         name: nil,
         source: TracingSource,
         notify: self(),
         log: OverlayLog.Ephemeral,
         root: root}
      )

    cv = World.content_version(world)

    # 先通过正常 serve 暖热 L0 {0,0,0}、L1 {0,0,0}、L2 {0,0,0} 三级缓存
    req =
      Codec.encode_request(cv, [
        %{level: 0, region: {0, 0, 0}, have_seq: 0, have_hash: 0},
        %{level: 1, region: {0, 0, 0}, have_seq: 0, have_hash: 0},
        %{level: 2, region: {0, 0, 0}, have_seq: 0, have_hash: 0}
      ])
      |> IO.iodata_to_binary()

    assert {:ok, _} = World.serve(world, req)
    st0 = %{:sys.get_state(world) | resident: MapSet.new()}
    assert VoxelRegion.World.Payloads.cached?(st0, {0, {0, 0, 0}})
    assert VoxelRegion.World.Payloads.cached?(st0, {1, {0, 0, 0}})
    assert VoxelRegion.World.Payloads.cached?(st0, {2, {0, 0, 0}})

    # 1. 装入 L0 纯属性块 (:epochs)：不进入任何区域载荷，L0/L1/L2 缓存全部保留
    {st1, _} =
      VoxelRegion.World.Pages.stage(
        st0,
        MapSet.new([{0, {0, 0, 0}}]),
        [{{:chunk, :epochs, {0, 0, 0}}, %VoxelRegion.EpochChunk{coord: {0, 0, 0}, count: 1, data: <<0::16-little, 1::64-little>>}}]
      )

    assert VoxelRegion.World.Payloads.cached?(st1, {0, {0, 0, 0}})
    assert VoxelRegion.World.Payloads.cached?(st1, {1, {0, 0, 0}})
    assert VoxelRegion.World.Payloads.cached?(st1, {2, {0, 0, 0}})

    # 2. 装入 L0 地形覆写块 (:overlay)：只失效 L0，不得误清 L1 与 L2 缓存
    {st2, _} =
      VoxelRegion.World.Pages.stage(
        st1,
        MapSet.new([{0, {0, 0, 0}}]),
        [{{:chunk, :overlay, {0, 0, 0}}, %{{1, 1, 1} => {4, nil}}}]
      )

    refute VoxelRegion.World.Payloads.cached?(st2, {0, {0, 0, 0}})
    assert VoxelRegion.World.Payloads.cached?(st2, {1, {0, 0, 0}})
    assert VoxelRegion.World.Payloads.cached?(st2, {2, {0, 0, 0}})

    # 3. 装入 L1 结构片段 ({:fragment, :structure, {1, {0,0,0}}})：只失效 L1，不得误清 L2
    {st3, _} =
      VoxelRegion.World.Pages.stage(
        st2,
        MapSet.new([{1, {0, 0, 0}}]),
        [{{:fragment, :structure, {1, {0, 0, 0}}}, %{{1, {0, 0, 0}} => <<1::8>>}}]
      )

    refute VoxelRegion.World.Payloads.cached?(st3, {1, {0, 0, 0}})
    assert VoxelRegion.World.Payloads.cached?(st3, {2, {0, 0, 0}})
  end
end
