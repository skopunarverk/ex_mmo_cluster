defmodule VoxelRegion.CollisionSourceTest do
  use ExUnit.Case, async: false

  alias MmoContracts.Voxel.{CanonicalDelta, CanonicalSnapshot, Codec, Payload}
  alias MmoContracts.VoxelMaterialCatalog, as: Catalog
  alias VoxelRegion.{Bake, CollisionSource, GeneratedStore, World}

  @box {{-1, 7, -1}, {1, 9, 1}}

  # 只测试：只在来源预备／读取处加闸，字节和分类仍来自真实 GeneratedStore。
  defmodule PreparingStore do
    defdelegate open(opts), to: GeneratedStore
    defdelegate content_version(store), to: GeneratedStore
    defdelegate world_dir(store), to: GeneratedStore
    defdelegate generated(store), to: GeneratedStore

    def read(store, level, region) do
      if Application.get_env(:voxel_region, :w1_read_barrier) == {level, region} do
        send(Application.fetch_env!(:voxel_region, :w1_prepare_observer), {:reading, self()})
        receive do: (:continue_read -> :ok)
      end

      GeneratedStore.read(store, level, region)
    end

    def ensure(store, level, region) do
      if Application.get_env(:voxel_region, :w1_prepare_barrier) == {level, region} do
        pid = Application.fetch_env!(:voxel_region, :w1_prepare_observer)
        send(pid, {:preparing, self()})

        receive do
          :continue -> :ok
        end
      end

      GeneratedStore.ensure(store, level, region)
    end
  end

  setup_all do
    template =
      Path.join(
        System.tmp_dir!(),
        "voxim_w1_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(template)
    manifest = Path.expand("../../../../Voxim/Docs/R6/runtime/s4_worldgen_manifest.json", __DIR__)
    manifest_path = Path.join(template, "manifest.json")

    data =
      manifest
      |> File.read!()
      |> Jason.decode!()
      |> Map.put("world_half_extent_m", 64)
      |> Map.delete("content_version")

    File.write!(manifest_path, Jason.encode!(data))
    {:ok, store} = GeneratedStore.open(root: template, manifest_path: manifest_path)
    {:ok, _, _} = Bake.run(store)
    on_exit(fn -> File.rm_rf!(template) end)
    {:ok, template: template, cv: store.content_version}
  end

  setup %{template: template} do
    root = template <> "_#{System.pid()}_#{System.unique_integer([:positive])}"
    File.cp_r!(template, root)

    world =
      start_supervised!(
        {World,
         source: PreparingStore,
         root: root,
         manifest_path: Path.join(root, "manifest.json"),
         name: :w1_canonical_world}
      )

    on_exit(fn ->
      Application.delete_env(:voxel_region, :w1_prepare_barrier)
      Application.delete_env(:voxel_region, :w1_prepare_observer)
      Application.delete_env(:voxel_region, :w1_read_barrier)
      File.rm_rf!(root)
    end)

    {:ok, world: world, root: root}
  end

  @tag :window_assembly
  test "普通换窗先交付碰撞，再交付同切点完整属性，后续增量保持 FIFO", %{root: root} do
    subscriber = self()
    {world, base_seq} = start_deferred_property_world(root)

    # 只测试：通过既有 PreparingStore 读源闸暂停属性工作进程对冷源区域的读取；碰撞已命中缓存先行交付，World 继续处理真实编辑。
    Application.put_env(:voxel_region, :w1_prepare_observer, self())
    Application.put_env(:voxel_region, :w1_read_barrier, {0, {0, 8, 0}})

    join =
      Task.async(fn ->
        World.canonical_snapshot_and_subscribe(world, @box, subscriber, :split_window, true,
          defer_properties: true,
          compact_property_batch: true
        )
      end)

    assert_receive {:reading, prop_worker}, 10_000

    # prop_worker 已停在 receive :continue_read，立即撤销读源闸避免后续 World.apply_edits 的 prepare 也被拦截。
    Application.delete_env(:voxel_region, :w1_read_barrier)

    try do
      assert_receive event
                     when elem(event, 0) in [
                            :canonical_snapshot,
                            :canonical_window_properties,
                            :canonical_delta
                          ],
                     10_000

      assert {:canonical_snapshot, :split_window, snapshot} = event
      refute Map.has_key?(snapshot, :property_context)
      assert snapshot.transaction_seq == base_seq
      assert length(snapshot.chunks) == 512
      assert {:ok, next_seq} = World.apply_edits(world, [{{40, 558, 40}, 11}])
      assert next_seq == base_seq + 1
      assert Task.yield(join, 0) == nil
    after
      Application.delete_env(:voxel_region, :w1_read_barrier)
      send(prop_worker, :continue_read)
    end

    assert :ok = Task.await(join, 300_000)

    assert_receive event
                   when elem(event, 0) in [
                          :canonical_snapshot,
                          :canonical_window_properties,
                          :canonical_delta
                        ],
                   10_000

    assert {:canonical_window_properties, :split_window, properties, @box} = event
    assert properties.transaction_seq == base_seq
    assert Map.has_key?(properties, :property_context)

    assert_receive event
                   when elem(event, 0) in [
                          :canonical_snapshot,
                          :canonical_window_properties,
                          :canonical_delta
                        ],
                   10_000

    assert {:canonical_delta, %CanonicalDelta{transaction_seq: seq}} = event
    assert seq == base_seq + 1
  end

  @tag :window_assembly
  test "属性延后构建阻塞时，新窗口快照立即抢占旧属性构建且保持增量严格先后序", %{root: root} do
    subscriber = self()
    box2 = {{0, 7, -1}, {2, 9, 1}}
    {world, base_seq} = start_deferred_property_world(root)

    # 只测试：通过既有 PreparingStore 读源闸阻塞第一窗属性工作进程且不放行，验证第二窗快照到来时立刻抢占旧属性工作进程、
    # 先按序补发两窗之间的增量，再交付第二窗快照与第二窗属性，且第一窗调用正常收口、无残留快照作业与 ETS 视图。
    Application.put_env(:voxel_region, :w1_prepare_observer, self())
    Application.put_env(:voxel_region, :w1_read_barrier, {0, {0, 8, 0}})

    join1 =
      Task.async(fn ->
        World.canonical_snapshot_and_subscribe(world, @box, subscriber, :window_1, true,
          defer_properties: true,
          compact_property_batch: true
        )
      end)

    assert_receive {:reading, prop_worker}, 10_000

    # prop_worker 已停在 receive :continue_read，立即撤销读源闸避免后续 World.apply_edits 的 prepare 也被拦截。
    Application.delete_env(:voxel_region, :w1_read_barrier)

    try do
      assert_receive {:canonical_snapshot, :window_1, snap1}, 10_000
      assert snap1.transaction_seq == base_seq
      assert {:ok, seq1} = World.apply_edits(world, [{{40, 558, 40}, 11}])
      assert seq1 == base_seq + 1

      join2 =
        Task.async(fn ->
          World.canonical_snapshot_and_subscribe(world, box2, subscriber, :window_2, true,
            defer_properties: true,
            compact_property_batch: true
          )
        end)

      # 不放行 prop_worker：第二窗必须立即抢占旧属性构建，严禁死等旧窗口属性完成。
      assert_receive event
                     when elem(event, 0) in [
                            :canonical_snapshot,
                            :canonical_window_properties,
                            :canonical_delta
                          ],
                     3_000

      assert {:canonical_delta, %CanonicalDelta{transaction_seq: ^seq1}} = event

      assert_receive event
                     when elem(event, 0) in [
                            :canonical_snapshot,
                            :canonical_window_properties,
                            :canonical_delta
                          ],
                     3_000

      assert {:canonical_snapshot, :window_2, snap2} = event
      assert snap2.transaction_seq == seq1

      assert_receive event
                     when elem(event, 0) in [
                            :canonical_snapshot,
                            :canonical_window_properties,
                            :canonical_delta
                          ],
                     5_000

      assert {:canonical_window_properties, :window_2, props2, ^box2} = event
      assert props2.transaction_seq == seq1

      assert :ok = Task.await(join1, 5_000)
      assert :ok = Task.await(join2, 5_000)
      st = :sys.get_state(world)
      assert st.canonical_snapshots == %{}
      assert :ets.tab2list(st.snapshot_ets) == [combat_protection: st.protection]

      # 即使已抢占的旧属性工作进程在 kill 竞态后迟到发出 {:property_worker, stale_tag, ...}，
      # CanonicalFeed 也必须立即丢弃，不得滞留在信箱里拖住大内存。
      feed = Map.fetch!(st.canonical_feeds, subscriber)
      send(feed, {:property_worker, make_ref(), {:ok, %{stale: true}, %{}}})
      assert {:ok, seq2} = World.apply_edits(world, [{{40, 558, 41}, 11}])
      assert seq2 == seq1 + 1
      assert_receive {:canonical_delta, %CanonicalDelta{transaction_seq: ^seq2}}, 5_000
      assert {:message_queue_len, 0} = Process.info(feed, :message_queue_len)
    after
      Application.delete_env(:voxel_region, :w1_read_barrier)
      if Process.alive?(prop_worker), do: send(prop_worker, :continue_read)
    end
  end

  defp start_deferred_property_world(root) do
    stop_supervised!(World)
    fixtures = Path.expand("fixtures", __DIR__)

    magic_path =
      Path.join([
        fixtures,
        "magic",
        "1338b18efa9c1499667f84a648c4758eabb3df2fdf1f74d89317336330fa2dd5.json"
      ])

    prop_path = Path.join(root, "w1_deferred_props.json")
    File.cp!(VoxelRegion.TestSupport.catalog(), prop_path)
    env_path = Path.join([fixtures, "combustion", "environment-radiation.json"])

    clock = start_supervised!({VoxelRegion.TestSupport.WorldClock, 0})

    opts = [
      clock: {VoxelRegion.TestSupport.WorldClock, clock},
      world_profile: VoxelRegion.TestSupport.isolated_profile(),
      source: PreparingStore,
      log: VoxelRegion.OverlayLog.File,
      root: root,
      manifest_path: Path.join(root, "manifest.json"),
      property_catalog_path: prop_path,
      thermal_environment_path: env_path,
      magic_catalog_path: magic_path,
      name: nil
    ]

    w1 = start_supervised!({World, opts}, id: :deferred_prop_world)

    # 在相邻区 {-1,8,0} 放一块垫脚石，施法者站在其上做〈聚〉，使 4 m 球跨入未改写区域 {0,8,0} 写入灵炁偏离记录而不改 {0,8,0} 地形。
    assert {:ok, _} = World.apply_edits(w1, [{{-1, 557, 40}, 11}])

    actor_cfg = %{
      cid: 1001,
      gate: self(),
      identity: make_ref(),
      refresh: &VoxelRegion.TestSupport.Actor.tool_context/2,
      eye: {-0.5, 559.5, 40.5},
      feet: {-0.5, 558.0, 40.5},
      tick_us: 16_667,
      controller: :player
    }

    actor =
      Map.put(
        actor_cfg,
        :player,
        start_supervised!({VoxelRegion.TestSupport.Actor, actor_cfg}, id: make_ref())
      )

    req = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 1,
      catalog_digest: :crypto.hash(:sha256, File.read!(magic_path)),
      direction: {1.0, 0.0, 0.0},
      program: Base.decode16!("020001003d21f4", case: :lower),
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }

    assert {:ok, _} =
             VoxelRegion.TestSupport.spell(
               w1,
               Map.merge(actor, %{received_us: 1_000_000, clock_node: node()}),
               req
             )

    assert :ok = World.compact(w1)
    :ok = stop_supervised!(:deferred_prop_world)

    w2 = start_supervised!({World, opts}, id: :deferred_prop_world)
    # 预先通过公开 serve 预热 {0,{0,8,0}} 载荷缓存（不写 decoded）：
    # 碰撞路径命中缓存零读源；属性工作进程扫灵炁偏离格时经 PreparingStore.read 冷读 {0,{0,8,0}}。
    _ = serve(w2, {0, 8, 0})
    {w2, World.seq(w2)}
  end

  @tag :window_assembly
  test "窗口编码期间的无关远处提交不废弃本窗口载荷缓存", %{world: world} do
    subscriber = self()
    Application.put_env(:voxel_region, :w1_prepare_observer, self())
    Application.put_env(:voxel_region, :w1_read_barrier, {0, {-1, 7, -1}})

    join =
      Task.async(fn ->
        World.canonical_snapshot_and_subscribe(world, @box, subscriber, :cache_window)
      end)

    assert_receive {:reading, reader}, 10_000
    Application.delete_env(:voxel_region, :w1_read_barrier)
    assert {:ok, 1} = World.apply_edits(world, [{{400, 558, 40}, 11}])
    send(reader, :continue_read)
    assert :ok = Task.await(join, 300_000)
    assert_receive {:canonical_snapshot, :cache_window, %{transaction_seq: 0}}, 10_000
    assert VoxelRegion.World.Payloads.cached?(:sys.get_state(world), {0, {-1, 7, -1}})
  end

  @tag :window_assembly
  test "窗口组装被来源读取阻塞时 World 仍服务，快照与后续编辑保持切点", %{world: world} do
    subscriber = self()
    request = make_ref()
    Application.put_env(:voxel_region, :w1_prepare_observer, self())
    Application.put_env(:voxel_region, :w1_read_barrier, {0, {-1, 7, -1}})

    join =
      Task.async(fn ->
        World.canonical_snapshot_and_subscribe(world, @box, subscriber, request)
      end)

    assert_receive {:reading, reader}, 10_000
    Application.delete_env(:voxel_region, :w1_read_barrier)
    probe = Task.async(fn -> World.seq(world) end)
    progress = Task.yield(probe, 1_000)

    # 改前 World 卡在读源；先释放闸，确保失败本身不遗留阻塞进程。
    if progress == nil, do: send(reader, :continue_read)
    assert progress == {:ok, 0}
    assert {:ok, 1} = World.apply_edits(world, [{{40, 558, 40}, 11}])
    refute_receive {:canonical_snapshot, ^request, _}
    send(reader, :continue_read)
    assert :ok = Task.await(join, 300_000)

    assert_receive {:canonical_snapshot, ^request,
                    %CanonicalSnapshot{transaction_seq: 0} = baseline},
                   10_000

    assert occupancy_at(baseline.chunks, {40, 558, 40}) == 0
    assert_receive {:canonical_delta, %CanonicalDelta{transaction_seq: 1, chunks: chunks}}, 10_000
    assert occupancy_at(chunks, {40, 558, 40}) == 1
    # 晚到的旧快照缓存不得覆盖 seq=1 的真实编辑。
    assert Payload.material(serve(world, {0, 8, 0}), {41, 47, 41}) == 11
  end

  test "eight complete canonical regions and 512 chunks match actual serve cell by cell", %{
    world: world,
    cv: cv
  } do
    assert {:ok, 1} = World.apply_edits(world, [{{40, 558, 40}, 11}, {{-1, 559, -1}, 12}])
    {elapsed, snapshot} = :timer.tc(fn -> snapshot(world) end)

    assert %CanonicalSnapshot{
             transaction_seq: 1,
             content_version: ^cv,
             l0_min: {-1, 7, -1},
             l0_max_exclusive: {1, 9, 1}
           } = snapshot

    assert length(snapshot.regions) == 8
    assert length(snapshot.chunks) == 512
    assert snapshot.chunks == Enum.sort_by(snapshot.chunks, & &1.coord)
    assert Enum.sum(Enum.map(snapshot.chunks, &byte_size(&1.cells))) == 2_097_152

    for {coord, bytes} <- snapshot.regions do
      {:ok, payload} = Payload.decode(bytes)
      assert payload.seq == 1
      served = serve(world, coord)
      assert payload.cells == served.cells
      assert payload.records == served.records
      assert Payload.persisted(payload).maps == Payload.persisted(served).maps

      for chunk <- snapshot.chunks, region_of(chunk.origin_m) == coord do
        assert chunk.n == 16 and chunk.scale_m == 1.0
        {ox, oy, oz} = chunk.origin_m

        expected =
          for z <- 0..15, y <- 0..15, x <- 0..15, into: <<>> do
            material =
              Payload.material(
                served,
                Payload.local(coord, {trunc(ox) + x, trunc(oy) + y, trunc(oz) + z})
              )

            <<Catalog.cell_code(material)>>
          end

        assert chunk.cells == expected
      end
    end

    IO.puts(
      "W1_BASELINE " <>
        Jason.encode!(%{
          elapsed_us: elapsed,
          chunks: length(snapshot.chunks),
          occupancy_bytes: 2_097_152,
          payload_bytes: Enum.sum(Enum.map(snapshot.regions, &byte_size(elem(&1, 1)))),
          immutable_term_bytes: :erlang.external_size(snapshot),
          content_version: cv
        })
    )
  end

  for cause <- [:subscriber, :feed], deferred <- [false, true] do
    @tag :window_assembly
    test "窗口组装途中 #{cause} 退出释放输入（属性延后=#{deferred}）", %{world: world} do
      subscriber = spawn(fn -> receive do: (:stop -> :ok) end)
      Application.put_env(:voxel_region, :w1_prepare_observer, self())
      Application.put_env(:voxel_region, :w1_read_barrier, {0, {-1, 7, -1}})

      join =
        Task.async(fn ->
          World.canonical_snapshot_and_subscribe(world, @box, subscriber, make_ref(), true,
            defer_properties: unquote(deferred)
          )
        end)

      assert_receive {:reading, reader}, 10_000
      Application.delete_env(:voxel_region, :w1_read_barrier)
      monitor = Process.monitor(reader)
      Process.exit(if(unquote(cause) == :subscriber, do: subscriber, else: reader), :kill)
      assert {:error, :canonical_feed_down} = Task.await(join, 10_000)
      assert_receive {:DOWN, ^monitor, :process, ^reader, _}, 10_000
      assert World.seq(world) == 0

      # 只测试资源生命周期，不回填任何权威状态；禁止在真实基准节点这样取 state。
      assert :sys.get_state(world).canonical_snapshots == %{}
      send(subscriber, :stop)
    end
  end

  @tag :window_assembly
  test "World 退出会中断尚未返回的组装读取，不向存活订阅者发布旧快照", %{world: world} do
    subscriber = self()
    request = make_ref()
    Application.put_env(:voxel_region, :w1_prepare_observer, self())
    Application.put_env(:voxel_region, :w1_read_barrier, {0, {-1, 7, -1}})

    join =
      Task.async(fn ->
        try do
          World.canonical_snapshot_and_subscribe(world, @box, subscriber, request)
        catch
          :exit, _ -> :authority_down
        end
      end)

    assert_receive {:reading, reader}, 10_000
    Application.delete_env(:voxel_region, :w1_read_barrier)
    monitor = Process.monitor(reader)
    on_exit(fn -> if Process.alive?(reader), do: Process.exit(reader, :kill) end)
    stop_supervised!(World)
    assert :authority_down = Task.await(join, 10_000)
    assert_receive {:DOWN, ^monitor, :process, ^reader, _}, 1_000
    send(reader, :continue_read)
    refute_receive {:canonical_snapshot, ^request, _}
  end

  test "preparation precedes one World barrier and repeated join preserves ordered subscription",
       %{world: world} do
    unrelated = {:w1_unrelated, make_ref()}
    send(self(), unrelated)
    assert {:ok, 1} = World.apply_edits(world, [{{40, 558, 40}, 11}])
    snapshot(world)
    Application.put_env(:voxel_region, :w1_prepare_barrier, {0, {-1, 7, -1}})
    # 只测试：制造真正的载荷 miss，才需要经过来源预备屏障。
    :sys.replace_state(world, fn state ->
      VoxelRegion.World.Payloads.cache_delete(state, {0, {-1, 7, -1}})
    end)

    Application.put_env(:voxel_region, :w1_prepare_observer, self())
    subscriber = self()
    request = make_ref()

    task =
      Task.async(fn ->
        World.canonical_snapshot_and_subscribe(world, @box, subscriber, request)
      end)

    assert_receive {:preparing, preparing}, 10_000
    assert {:ok, 2} = World.apply_edits(world, [{{40, 558, 40}, 0}])
    send(preparing, :continue)
    assert :ok = Task.await(task, 300_000)
    assert {:ok, 3} = World.apply_edits(world, [{{40, 558, 40}, 11}])

    assert_receive message when elem(message, 0) in [:canonical_delta, :canonical_snapshot],
                   10_000

    assert {:canonical_delta, %CanonicalDelta{transaction_seq: 2}} = message

    assert_receive message when elem(message, 0) in [:canonical_delta, :canonical_snapshot]

    assert {:canonical_snapshot, ^request, %CanonicalSnapshot{transaction_seq: 2} = baseline} =
             message

    assert occupancy_at(baseline.chunks, {40, 558, 40}) == 0
    assert_receive message when elem(message, 0) in [:canonical_delta, :canonical_snapshot]
    assert {:canonical_delta, %CanonicalDelta{transaction_seq: 3}} = message
    refute_receive {:canonical_delta, _}
    assert_received ^unrelated
  end

  # 碰撞投影在订阅者的发送进程里做、不占 World：World 暂停时先排入重新加入窗口、再排入一笔编辑，恢复后 World 先交出快照
  # 再提交编辑，而发送进程此时仍在投影 8 个区域——编辑的增量必须排在快照之后，快照不含该编辑。
  test "join projection runs off World; an edit queued right behind the join arrives after the snapshot",
       %{world: world} do
    snapshot(world)
    assert {:ok, 1} = World.apply_edits(world, [{{40, 558, 40}, 11}])
    assert_receive {:canonical_delta, %CanonicalDelta{transaction_seq: 1}}, 10_000
    subscriber = self()
    request = make_ref()
    :sys.suspend(world)

    join =
      Task.async(fn ->
        GenServer.call(world, {:canonical_snapshot, @box, subscriber, request, true, []}, 300_000)
      end)

    queued(world, 1)

    edit =
      Task.async(fn ->
        GenServer.call(world, {:apply_edits, :operator, [{{40, 558, 40}, 0}]}, 300_000)
      end)

    queued(world, 2)
    :sys.resume(world)
    assert {:ok, 2} = Task.await(edit, 300_000)
    assert :ok = Task.await(join, 300_000)

    assert_receive message when elem(message, 0) in [:canonical_delta, :canonical_snapshot],
                   10_000

    assert {:canonical_snapshot, ^request, %CanonicalSnapshot{transaction_seq: 1} = baseline} =
             message

    assert occupancy_at(baseline.chunks, {40, 558, 40}) == 1
    assert_receive message when elem(message, 0) in [:canonical_delta, :canonical_snapshot]
    assert {:canonical_delta, %CanonicalDelta{transaction_seq: 2, chunks: [chunk]}} = message
    assert occupancy_at([chunk], {40, 558, 40}) == 0
  end

  test "same-chunk N+1/N+2 and cross-chunk transactions keep full immutable intermediate cores",
       %{world: world} do
    unrelated = {:w1_unrelated, make_ref()}
    send(self(), unrelated)
    initial = snapshot(world)
    assert {:ok, 1} = World.apply_edits(world, [{{40, 558, 40}, 11}])
    assert {:ok, 2} = World.apply_edits(world, [{{40, 558, 40}, 0}])
    assert {:ok, 3} = World.apply_edits(world, [{{40, 558, 40}, 12}, {{-1, 558, -1}, 11}])
    assert_receive message when elem(message, 0) in [:canonical_delta, :canonical_snapshot]
    assert {:canonical_delta, %CanonicalDelta{transaction_seq: 1, chunks: [first]} = d1} = message
    assert_receive message when elem(message, 0) in [:canonical_delta, :canonical_snapshot]

    assert {:canonical_delta, %CanonicalDelta{transaction_seq: 2, chunks: [second]} = d2} =
             message

    assert_receive message when elem(message, 0) in [:canonical_delta, :canonical_snapshot]
    assert {:canonical_delta, %CanonicalDelta{transaction_seq: 3, chunks: third} = d3} = message
    assert first.coord == second.coord
    assert byte_size(first.cells) == 4096 and byte_size(second.cells) == 4096
    assert occupancy_at([first], {40, 558, 40}) == 1
    assert occupancy_at([second], {40, 558, 40}) == 0
    assert occupancy_at(initial.chunks, {40, 558, 40}) == 0
    assert Enum.map(third, & &1.coord) == [{-1, 34, -1}, {2, 34, 2}]
    assert occupancy_at(third, {-1, 558, -1}) == 1
    # canonical 附带窗口属性上下文；几何事务仍与持久日志逐字节相同。
    assert Enum.map([d1, d2, d3], &Codec.encode_transaction(&1.transaction)) ==
             Enum.map(World.entries_after(world, 0), &Codec.encode_transaction/1)

    assert_received ^unrelated
  end

  test "no-op and raw liquid edits do not commit; solid material swaps have no collision update",
       %{
         world: world
       } do
    snapshot(world)
    assert {:ok, 0} = World.apply_edits(world, [{{40, 558, 40}, 0}])
    refute_receive {:canonical_delta, _}
    water = Catalog.table() |> Enum.find(&(&1["name"] == "water")) |> Map.fetch!("id")
    assert {:error, :use_liquid_tool} = World.apply_edits(world, [{{40, 558, 40}, water}])
    assert World.seq(world) == 0
    refute_receive {:canonical_delta, _}
    assert {:ok, 1} = World.apply_edit(world, {40, 558, 40}, 11)

    assert_receive {:canonical_delta,
                    %CanonicalDelta{transaction_seq: 1, chunks: [_], transaction: txn}}

    assert {:ok, %{seq: 1, entries: [%{coord: {40, 558, 40}, material: 11}]}} =
             txn
             |> Codec.encode_transaction()
             |> IO.iodata_to_binary()
             |> Codec.decode_transaction()

    assert {:ok, 2} = World.apply_edit(world, {40, 558, 40}, 12)
    assert_receive {:canonical_delta, %CanonicalDelta{transaction_seq: 2, chunks: []}}
  end

  test "a dense region replacement captures complete cores and survives compact/reload", %{
    world: world,
    root: root
  } do
    baseline = snapshot(world)
    edits = for x <- 32..47, y <- 544..559, z <- 32..47, do: {{x, y, z}, 11}
    {elapsed, {:ok, 1}} = :timer.tc(fn -> World.apply_edits(world, edits) end)

    assert_receive {:canonical_delta,
                    %CanonicalDelta{transaction_seq: 1, chunks: [chunk], transaction: txn}},
                   10_000

    assert Enum.any?(txn.entries, &Map.has_key?(&1, :payload))
    assert chunk.coord == {2, 34, 2}
    assert chunk.cells == :binary.copy(<<1>>, 4096)
    refute Enum.find(baseline.chunks, &(&1.coord == chunk.coord)).cells == chunk.cells
    assert :ok = World.compact(world)
    :ok = stop_supervised(World)

    restored =
      start_supervised!(
        {World,
         source: GeneratedStore,
         root: root,
         manifest_path: Path.join(root, "manifest.json"),
         name: :w1_canonical_world}
      )

    after_reload = snapshot(restored)
    assert after_reload.transaction_seq == 1
    assert Enum.find(after_reload.chunks, &(&1.coord == chunk.coord)) == chunk
    payload = serve(restored, {0, 8, 0})
    assert CollisionSource.capture(payload, chunk.coord) == chunk

    IO.puts(
      "W1_DENSE " <>
        Jason.encode!(%{
          elapsed_us: elapsed,
          edits: length(edits),
          changed_chunks: 1,
          occupancy_bytes: byte_size(chunk.cells),
          transaction_bytes: IO.iodata_length(Codec.encode_transaction(txn))
        })
    )
  end

  test "out-of-box real commits retain the global transaction with no physical chunks", %{
    world: world
  } do
    snapshot(world)
    assert {:ok, 1} = World.apply_edits(world, [{{64, 10_000, 0}, 11}])

    assert_receive {:canonical_delta,
                    %CanonicalDelta{transaction_seq: 1, chunks: [], transaction: txn}}

    assert [Codec.encode_transaction(txn)] ==
             Enum.map(World.entries_after(world, 0), &Codec.encode_transaction/1)
  end

  test "skin-only payload differences do not change projected occupancy", %{world: world} do
    payload = serve(world, {0, 8, 0})
    material = Payload.material(payload, {41, 47, 41})
    skins = MmoContracts.Voxel.Skins.uniform(11)

    bytes =
      Payload.encode(payload, %{{41, 47, 41} => {material, skins}}, 1, payload.content_version)

    assert {:ok, skin_changed} = Payload.decode(bytes)
    assert payload.cells == skin_changed.cells
    refute payload.records == skin_changed.records

    assert CollisionSource.capture(payload, {2, 34, 2}) ==
             CollisionSource.capture(skin_changed, {2, 34, 2})
  end

  test "corrupt GeneratedStore source cannot produce a successful partial baseline", %{
    world: world,
    root: root
  } do
    {:ok, store} =
      GeneratedStore.open(root: root, manifest_path: Path.join(root, "manifest.json"))

    coord =
      CollisionSource.regions(@box)
      |> Enum.find(&(GeneratedStore.classify(store, 0, &1) == :mixed))

    assert :ok = GeneratedStore.ensure(store, 0, coord)
    File.write!(GeneratedStore.path(store, 0, coord), "corrupt")
    request = make_ref()

    assert {:error, :canonical_incomplete} =
             World.canonical_snapshot_and_subscribe(world, @box, self(), request)

    refute_receive {:canonical_snapshot, ^request, _}
    assert World.seq(world) == 0
  end

  @tag :window_assembly
  test "canonical_snapshot_and_subscribe 经 ETS 直传冻结视图（零 window_input 同步调用），完成与订阅者退出后零残留",
       %{world: world} do
    parent = self()

    :ok =
      :sys.install(
        world,
        {fn
           acc, {:in, {:"$gen_call", _, msg}}, _
           when is_tuple(msg) and elem(msg, 0) == :window_input ->
             send(parent, {:unexpected_window_input, msg})
             acc

           acc, _, _ ->
             acc
         end, :ok}
      )

    # 1. 订阅者异常退出时（冷读闸命中），在途 ETS 视图条目也必须立即清理，不得残留内存。
    sub = spawn(fn -> receive do: (:stop -> :ok) end)
    Application.put_env(:voxel_region, :w1_prepare_observer, self())
    Application.put_env(:voxel_region, :w1_read_barrier, {0, {0, 8, 0}})

    join =
      Task.async(fn ->
        World.canonical_snapshot_and_subscribe(world, @box, sub, :ets_down, false)
      end)

    assert_receive {:reading, _feed}, 10_000
    Process.exit(sub, :kill)
    assert {:error, :canonical_feed_down} = Task.await(join, 10_000)
    Application.delete_env(:voxel_region, :w1_read_barrier)

    st_after = :sys.get_state(world)
    assert st_after.canonical_snapshots == %{}
    assert :ets.tab2list(st_after.snapshot_ets) == [combat_protection: st_after.protection]

    # 2. 正常与延迟属性路径均零 window_input 同步调用，完成后只保留常驻战斗保护索引。
    assert :ok =
             World.canonical_snapshot_and_subscribe(world, @box, self(), :ets_normal, true,
               defer_properties: true,
               compact_property_batch: true
             )

    assert_receive {:canonical_snapshot, :ets_normal, snap}, 10_000
    assert length(snap.chunks) == 512
    assert_receive {:canonical_window_properties, :ets_normal, _props, @box}, 10_000
    refute_received {:unexpected_window_input, _}

    st = :sys.get_state(world)
    assert st.canonical_snapshots == %{}
    assert :ets.tab2list(st.snapshot_ets) == [combat_protection: st.protection]
  end

  defp queued(world, n),
    do:
      true =
        Enum.find_value(1..1000, fn _ ->
          elem(Process.info(world, :message_queue_len), 1) >= n ||
            (
              Process.sleep(1)
              nil
            )
        end)

  defp snapshot(world) do
    request = make_ref()
    assert :ok = World.canonical_snapshot_and_subscribe(world, @box, self(), request)
    assert_receive {:canonical_snapshot, ^request, snapshot}, 300_000
    snapshot
  end

  defp serve(world, coord) do
    request =
      Codec.encode_request(0, [%{level: 0, region: coord, have_seq: 0, have_hash: 0}])
      |> IO.iodata_to_binary()

    {:ok, reply} = World.serve(world, request)
    {:ok, _, [{:payload, 0, ^coord, bytes}]} = Codec.decode_reply(IO.iodata_to_binary(reply))
    {:ok, payload} = Payload.decode(bytes)
    payload
  end

  defp region_of({x, y, z}),
    do:
      {Integer.floor_div(trunc(x), 64), Integer.floor_div(trunc(y), 64),
       Integer.floor_div(trunc(z), 64)}

  defp occupancy_at(chunks, {x, y, z}) do
    coord = {Integer.floor_div(x, 16), Integer.floor_div(y, 16), Integer.floor_div(z, 16)}
    chunk = Enum.find(chunks, &(&1.coord == coord))

    :binary.at(
      chunk.cells,
      Integer.mod(x, 16) + 16 * (Integer.mod(y, 16) + 16 * Integer.mod(z, 16))
    )
  end
end
