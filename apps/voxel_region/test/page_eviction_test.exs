defmodule VoxelRegion.PageEvictionTest do
  @moduledoc """
  只测试：P1 单 World 驻留生命周期。通过作者编辑、窗口、真实文件切点和正常读取建立前提；
  只读 state 核对表示退休，不向运行中的 authority 注入内容。此文件不证明天然活动初始化、PG 或客户端。
  删除退休动作会让已释放且已持久的页继续驻留；漏掉未发布切点或准备需求会让对应保留断言失败。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.{OverlayLog, World}
  alias VoxelRegion.TestSupport.{Source, WorldClock}
  alias VoxelRegion.World.Pages

  defmodule HeldEnsure do
    @moduledoc "只测试：在调用方的真实source预备边界等待，不拦World、不更换载荷值。"
    defdelegate open(opts), to: VoxelRegion.TestSupport.Source
    defdelegate content_version(state), to: VoxelRegion.TestSupport.Source
    defdelegate world_dir(state), to: VoxelRegion.TestSupport.Source
    defdelegate generated(state), to: VoxelRegion.TestSupport.Source
    defdelegate read(state, level, region), to: VoxelRegion.TestSupport.Source

    def ensure(state, level, region) do
      if owner = :persistent_term.get({__MODULE__, state.root}, nil) do
        :persistent_term.erase({__MODULE__, state.root})
        send(owner, {:ensure_held, self()})
        receive do: (:ensure_continue -> :ok)
      end

      VoxelRegion.TestSupport.Source.ensure(state, level, region)
    end
  end

  defmodule HeldFeedSource do
    @moduledoc "只测试：仅在独立发送进程的source读取边界等待，World继续接纳换窗。"
    defdelegate open(opts), to: VoxelRegion.TestSupport.Source
    defdelegate content_version(state), to: VoxelRegion.TestSupport.Source
    defdelegate world_dir(state), to: VoxelRegion.TestSupport.Source
    defdelegate generated(state), to: VoxelRegion.TestSupport.Source
    defdelegate ensure(state, level, region), to: VoxelRegion.TestSupport.Source

    def read(state, level, region) do
      case :persistent_term.get({__MODULE__, state.root}, nil) do
        {owner, world, gate} when world != self() and level == 0 and region == {4, 0, 0} ->
          if :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
            send(owner, {:feed_source_held, self()})

            receive do
              :feed_source_continue -> :ok
            after
              15_000 -> raise "旧窗口读源未释放"
            end
          end

        _ ->
          :ok
      end

      VoxelRegion.TestSupport.Source.read(state, level, region)
    end
  end

  defmodule HeldPublish do
    @moduledoc "只测试：真实文件后端仅在publish调用边界等待；不替换已写行、prefix或canonical值。"
    alias VoxelRegion.OverlayLog.File, as: Log
    defdelegate open(path, cv), to: Log
    defdelegate replay(path), to: Log
    defdelegate append(path, txn), to: Log
    defdelegate checkpoint(path, txn), to: Log
    defdelegate prefix(path), to: Log
    defdelegate clear_unpublished(path, prefix), to: Log
    defdelegate write_pages(path, cut, rows), to: Log
    defdelegate load(path), to: Log
    defdelegate load_head(path, code), to: Log
    defdelegate locate(path, ids), to: Log
    defdelegate page_keys(path), to: Log
    defdelegate collect(path, prefix, limit), to: Log

    def read_pages(path, keys, fragments) do
      case :persistent_term.get({__MODULE__, :read, path}, nil) do
        {owner, key} ->
          if key in keys do
            :persistent_term.erase({__MODULE__, :read, path})
            send(owner, {:read_held, self()})
            receive do: (:read_continue -> :ok)
          end

        nil ->
          :ok
      end

      Log.read_pages(path, keys, fragments)
    end

    def publish(path, cut, rows, globals) do
      if owner = :persistent_term.get({__MODULE__, path}, nil) do
        :persistent_term.erase({__MODULE__, path})
        send(owner, {:publish_held, self(), cut})
        receive do: (:publish_continue -> :ok)
      end

      Log.publish(path, cut, rows, globals)
    end
  end

  setup context do
    root =
      Path.join(
        System.tmp_dir!(),
        "page_eviction_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    on_exit(fn -> File.rm_rf!(root) end)

    # 本文件其余用例验证“最后需求释放 → 退休”本身：工作集窗口 τ 取 0；τ 自身的保留与到期只由带 `idle_s` 的用例验证。
    opts = [
      source: context[:source] || Source,
      root: root,
      observer: self(),
      name: nil,
      prefab_catalog_path: Path.join(root, "prefabs"),
      production_materials: [11, 19],
      log: context[:log] || OverlayLog.File,
      residency_idle_s: context[:idle_s] || 0
    ]

    opts =
      if context[:max_idle_pages],
        do: Keyword.put(opts, :residency_max_idle_pages, context[:max_idle_pages]),
        else: opts

    opts =
      if context[:pressure_bytes],
        do: Keyword.put(opts, :residency_pressure_bytes, context[:pressure_bytes]),
        else: opts

    opts =
      if context[:idle_s],
        do: Keyword.put(opts, :clock, {WorldClock, start_supervised!({WorldClock, 0})}),
        else: opts

    opts =
      if context[:properties],
        do: Keyword.put(opts, :property_catalog_path, VoxelRegion.TestSupport.catalog()),
        else: opts

    opts =
      if context[:thermal] do
        materials =
          for id <- 0..23 do
            material = %{
              material_id: id,
              max_hp_per_macro: if(id == 0, do: 0.0, else: 100.0),
              defense: 2.0,
              tags: [],
              responses: [%{action: "damage", multiplier: 1.0}]
            }

            if id == 19,
              do:
                Map.merge(material, %{
                  heat_capacity_per_macro: 1000.0,
                  thermal_conductivity: 10.0,
                  heat_resistance_kelvin: 1.0e5
                }),
              else: material
          end

        catalog = Path.join(root, "thermal-properties.json")

        File.write!(
          catalog,
          Jason.encode!(%{
            schema_version: 1,
            tags: [%{id: "damage"}],
            materials: materials,
            tools: [],
            definitions: []
          })
        )

        environment = Path.join(root, "environment.json")

        File.write!(
          environment,
          Jason.encode!(%{
            ambient_kelvin: 293.15,
            environment_w_per_m2_k: 10.0,
            tolerance_kelvin: 1.0,
            emissivity: 0.0,
            view_range_cells: 8,
            circuit_min_power_w: 1.0
          })
        )

        Keyword.merge(opts, property_catalog_path: catalog, thermal_environment_path: environment)
      else
        opts
      end

    opts =
      if context[:liquid] do
        catalog = Path.join(root, "liquid-properties.json")

        data =
          Jason.decode!(File.read!(VoxelRegion.TestSupport.catalog()))
          |> Map.put("liquid", %{
            "step_seconds" => 3600,
            "gravity_units_per_step" => 524_288,
            "side_units_per_step" => 131_072,
            "side_threshold_units" => 0
          })

        File.write!(catalog, Jason.encode!(data))

        Keyword.merge(opts,
          property_catalog_path: catalog,
          production_materials: [19, 21],
          liquid_bounds: {{1, 0, 1}, {2, 4, 2}}
        )
      else
        opts
      end

    world = start_supervised!({World, opts})
    %{world: world, root: root, opts: opts}
  end

  test "两个有限 XYZ 观察范围：已持久页在最后观察释放后退休，正常重入恢复同一材料与完整载荷", c do
    a = {2, 1, 2}
    b = {1282, 129, -127}
    a_key = {0, {0, 0, 0}}
    b_key = {0, {20, 2, -2}}
    a_box = {{0, 0, 0}, {1, 1, 1}}
    b_box = {{20, 2, -2}, {21, 3, -1}}
    assert :ok = World.set_simulation_windows(c.world, [a_box, b_box])
    assert {:ok, _} = World.apply_edits(c.world, [{a, 19}, {b, 11}])
    assert :ok = World.compact(c.world)
    before = VoxelRegion.TestSupport.payload(c.world, 0, {0, 0, 0})
    parent = self()
    collision_reader = spawn_link(fn -> relay(parent) end)
    assert :ok = World.canonical_snapshot_and_subscribe(c.world, a_box, collision_reader, :before)
    assert_receive {:canonical_snapshot, :before, collision_before}, 5000
    send(collision_reader, :stop)
    await(fn -> :sys.get_state(c.world).canonical_subs == %{} end)
    old_generation = :sys.get_state(c.world).retire_epoch
    assert Pages.resident?(:sys.get_state(c.world), a_key)
    assert Pages.resident?(:sys.get_state(c.world), b_key)

    assert :ok = World.set_simulation_windows(c.world, [b_box])
    retired = :sys.get_state(c.world)
    refute Pages.resident?(retired, a_key)
    assert Pages.resident?(retired, b_key)
    refute Map.has_key?(retired.region_bases, a_key)
    refute Map.has_key?(retired.decoded, a_key)
    refute Map.has_key?(retired.served_headers, a_key)
    refute MapSet.member?(retired.snapshots, a_key)
    refute Map.has_key?(retired.liquid_adopted, elem(a_key, 1))
    assert retired.retire_epoch > old_generation

    # 接纳信任边界反例：真实已发布行携带退休前token，不得使旧页重新驻留。
    %{rows: old_rows} =
      OverlayLog.File.read_pages(
        Path.join(c.root, "overlay.log"),
        [a_key],
        Pages.fragment_codes()
      )

    assert {_, _} =
             GenServer.call(c.world, {:page_adopt, [{a_key, old_generation}], old_rows, %{}})

    refute Pages.resident?(:sys.get_state(c.world), a_key)
    refute Map.has_key?(:sys.get_state(c.world).region_bases, a_key)

    assert :ok = World.set_simulation_windows(c.world, [a_box, b_box])

    assert [%{material: 19}, %{material: 11}] =
             World.material_snapshot(c.world, [], [a, b]).probe_occupancy

    assert VoxelRegion.TestSupport.payload(c.world, 0, {0, 0, 0}) == before
    parent = self()
    collision_reader = spawn_link(fn -> relay(parent) end)
    on_exit(fn -> Process.exit(collision_reader, :kill) end)
    assert :ok = World.canonical_snapshot_and_subscribe(c.world, a_box, collision_reader, :after)
    assert_receive {:canonical_snapshot, :after, collision_after}, 5000
    assert collision_after.chunks == collision_before.chunks
    assert OverlayLog.File.prefix(Path.join(c.root, "overlay.log")) == World.seq(c.world)
  end

  @tag log: HeldPublish
  test "dirty已清空但cut尚未published时不退休，确认真实prefix后才释放", c do
    key = {0, {0, 0, 0}}
    assert :ok = World.set_simulation_windows(c.world, [{{0, 0, 0}, {1, 1, 1}}])
    assert {:ok, _} = World.apply_edits(c.world, [{{2, 1, 2}, 19}])
    path = Path.join(c.root, "overlay.log")
    :persistent_term.put({HeldPublish, path}, self())
    on_exit(fn -> :persistent_term.erase({HeldPublish, path}) end)
    compact = Task.async(fn -> World.compact(c.world) end)
    assert_receive {:publish_held, writer, 1}, 10_000
    state = :sys.get_state(c.world)
    assert MapSet.size(state.page_dirty) == 0
    assert state.page_store.cut != nil
    assert state.page_store.published != 1
    assert :ok = World.set_simulation_windows(c.world, [])
    assert Pages.resident?(:sys.get_state(c.world), key)
    send(writer, :publish_continue)
    assert :ok = Task.await(compact, 10_000)
    refute Pages.resident?(:sys.get_state(c.world), key)
    assert OverlayLog.File.prefix(path) == 1
  end

  test "seq0只读来源页释放观察即可退休，不要求先做作者编辑", c do
    key = {0, {0, 0, 0}}
    assert :ok = World.set_simulation_windows(c.world, [{{0, 0, 0}, {1, 1, 1}}])
    assert [%{material: 0}] = World.material_snapshot(c.world, [], [{2, 1, 2}]).probe_occupancy
    assert World.seq(c.world) == 0
    assert Pages.resident?(:sys.get_state(c.world), key)
    assert :ok = World.set_simulation_windows(c.world, [{{20, 2, -2}, {21, 3, -1}}])
    refute Pages.resident?(:sys.get_state(c.world), key)
    assert World.seq(c.world) == 0
    assert World.residency_status(c.world).status == :ready
  end

  # 回归（2026-12-05 信标传送）：如园整树被 prepare_beacon 装入后，读条期间无需求即被退休，commit_beacon 与目的地窗口各自冷装重来。
  # 去掉工作集窗口（释放即退休）时第一处保留断言失败；去掉到期唤醒时最后的退休断言失败。
  @tag idle_s: 30
  test "工作集窗口：释放后τ内再次需要不退休不重装；最后一次释放满τ后无其他活动也按时退休", c do
    key = {0, {0, 0, 0}}
    box = {{0, 0, 0}, {1, 1, 1}}
    clock = elem(Keyword.fetch!(c.opts, :clock), 1)
    assert :ok = World.set_simulation_windows(c.world, [box])
    assert [%{material: 0}] = World.material_snapshot(c.world, [], [{2, 1, 2}]).probe_occupancy
    epoch = :sys.get_state(c.world).retire_epoch

    # 第一段需求释放（t = 0）：未满 τ 仍驻留。
    assert :ok = World.set_simulation_windows(c.world, [])
    assert Pages.resident?(:sys.get_state(c.world), key)
    WorldClock.advance(clock, 29_000)
    assert Pages.resident?(:sys.get_state(c.world), key)

    # 第二段需求在 τ 内到来：页仍在，读取不经退休重装；释放后从这一刻（t = 29 s）重新计时。
    assert :ok = World.set_simulation_windows(c.world, [box])
    assert [%{material: 0}] = World.material_snapshot(c.world, [], [{2, 1, 2}]).probe_occupancy
    assert :ok = World.set_simulation_windows(c.world, [])
    WorldClock.advance(clock, 29_000)
    state = :sys.get_state(c.world)
    assert Pages.resident?(state, key)
    assert state.retire_epoch == epoch
    assert World.residency_status(c.world).retired_pages == 0

    # 最后一次释放满 τ（t = 59 s）：只靠工作集定时器唤醒维护即退休，不需要别的输入。
    WorldClock.advance(clock, 1_000)
    await(fn -> not Pages.resident?(:sys.get_state(c.world), key) end)
    assert World.residency_status(c.world).retired_pages > 0
    assert World.residency_status(c.world).idle_pages == 0
  end

  # 回归（2026-12-05 信标出发后远景吞吐）：每个公共 serve 释放准备都触发一次全部 owner 的整树闭包求值
  # （如园驻留时 40–60 ms/次），World 每秒 500–850 ms 花在驻留维护上，serve 由 30–35 次/s 降到 6–17 次/s。
  # 改前：十次 serve 各求值一次（+10），且采样间隙内的短 serve 不重置空闲计时（t = 30 s 即退休）。
  @tag idle_s: 30
  test "采样工作集：Δ内的维护请求合并为一次求值；短serve按释放时刻重新计时", c do
    key = {0, {3, 0, 0}}
    clock = elem(Keyword.fetch!(c.opts, :clock), 1)

    serve = fn ->
      assert %{region: {3, 0, 0}} = VoxelRegion.TestSupport.payload(c.world, 0, {3, 0, 0})
    end

    # t = 0：冷装并完成首次采样；同一时刻再做十次 serve，释放请求在 Δ（1 s）内合并，不逐次求值。
    serve.()
    before = World.residency_status(c.world).evaluations
    for _ <- 1..10, do: serve.()
    assert World.residency_status(c.world).evaluations - before <= 1
    assert Pages.resident?(:sys.get_state(c.world), key)

    # Δ 到期由 World 时钟唤醒，补做被合并的那次求值；此后该页从最后一次释放（t = 0）起空闲计时。
    sampled = World.residency_status(c.world).evaluations
    WorldClock.advance(clock, 1_000)
    await(fn -> World.residency_status(c.world).evaluations > sampled end)
    assert World.residency_status(c.world).idle_pages > 0

    # t = 20 s：先 serve 无关区域完成一次采样，再做一次不跨采样的短 serve，该页的引用只留在引用位里。
    WorldClock.advance(clock, 19_000)
    assert %{region: {5, 0, 0}} = VoxelRegion.TestSupport.payload(c.world, 0, {5, 0, 0})
    sampled = World.residency_status(c.world).evaluations
    serve.()
    assert World.residency_status(c.world).evaluations == sampled

    # 下一次采样（t = 45 s 才送达）计入该引用：空闲计时从 20 s 重新开始，此刻仍驻留。
    WorldClock.advance(clock, 25_000)
    await(fn -> World.residency_status(c.world).evaluations > sampled end)
    assert Pages.resident?(:sys.get_state(c.world), key)
    assert World.residency_status(c.world).retired_pages == 0

    # t = 50 s：距最后一次引用满 τ，按时退休。
    WorldClock.advance(clock, 5_000)
    await(fn -> not Pages.resident?(:sys.get_state(c.world), key) end)
  end

  # 回归（2026-12-09 线上连续跨城跳点 4600m cgroup OOM）：
  # τ 窗口内若只按时间退休，短时间连跳 3 个冷城会把多城工作集同时叠在 idle 里撑爆容器内存；
  # 达到压力水线时立即提前退休全部无需求干净页，同时保持当前需求页驻留。
  @tag idle_s: 30
  test "内存压力水线：低水位保持τ窗口不抖动；超水线立即提前退休全部无需求干净页且保护当前需求页", c do
    mem = :atomics.new(1, signed: false)
    :atomics.put(mem, 1, 500_000_000)
    clock = elem(Keyword.fetch!(c.opts, :clock), 1)

    world =
      start_supervised!(
        {World,
         Keyword.merge(c.opts,
           residency_pressure_bytes: 1_000_000_000,
           residency_memory_fun: fn -> :atomics.get(mem, 1) end
         )},
        id: :pressure_world
      )

    idle_key = {0, {0, 0, 0}}
    active_key = {0, {4, 0, 0}}

    assert :ok =
             World.set_simulation_windows(world, [{{0, 0, 0}, {1, 1, 1}}, {{4, 0, 0}, {5, 1, 1}}])

    assert [%{material: 0}] = World.material_snapshot(world, [], [{2, 1, 2}]).probe_occupancy

    assert [%{material: 0}] =
             World.material_snapshot(world, [], [{4 * 64 + 2, 1, 2}]).probe_occupancy

    # 离开第一城，仅保留第二城；低水位（500 MB < 1000 MB）下第一城留在 τ 空闲窗口内。
    assert :ok = World.set_simulation_windows(world, [{{4, 0, 0}, {5, 1, 1}}])
    WorldClock.advance(clock, 2_000)
    await(fn -> World.residency_status(world).idle_pages > 0 end)
    assert Pages.resident?(:sys.get_state(world), idle_key)
    assert Pages.resident?(:sys.get_state(world), active_key)

    # 模拟进程 RSS 触达压力水线（1200 MB >= 1000 MB）并继续跳往第三城：
    # 未满 τ（仅过 4 s）即立刻退休全部空闲城页，但当前活跃城页仍驻留。
    :atomics.put(mem, 1, 1_200_000_000)
    WorldClock.advance(clock, 2_000)
    third_key = {0, {8, 0, 0}}
    assert :ok = World.set_simulation_windows(world, [{{8, 0, 0}, {9, 1, 1}}])

    assert [%{material: 0}] =
             World.material_snapshot(world, [], [{8 * 64 + 2, 1, 2}]).probe_occupancy

    await(fn -> not Pages.resident?(:sys.get_state(world), idle_key) end)
    assert not Pages.resident?(:sys.get_state(world), active_key)
    assert Pages.resident?(:sys.get_state(world), third_key)
    status = World.residency_status(world)
    assert status.pressure_evicted > 0
    assert status.idle_pages == 0
  end

  # 回归（2026-12-09 线上空闲页无界堆积）：即使未触达 RSS 水线，空闲等待页超过上限时按最久未用（at 升序）提前退休最旧页。
  # 第一城释放后整批驻留页数记为 cap（未启用液体时仅 L0 3×3×3 邻域，共 27 页）；设上限 27 页，
  # 第二城释放后总空闲页超限 → 更旧的第一城页按最久未用提前退休，较新的第二城页保留。
  @tag idle_s: 30, max_idle_pages: 27
  test "空闲页上限：超限时按最久未用提前退休最早离开的页，保留较新的空闲页", c do
    clock = elem(Keyword.fetch!(c.opts, :clock), 1)
    old_key = {0, {0, 0, 0}}
    new_key = {0, {5, 0, 0}}

    assert :ok = World.set_simulation_windows(c.world, [{{0, 0, 0}, {1, 1, 1}}])
    assert [%{material: 0}] = World.material_snapshot(c.world, [], [{2, 1, 2}]).probe_occupancy
    assert :ok = World.set_simulation_windows(c.world, [])
    WorldClock.advance(clock, 1_000)
    await(fn -> World.residency_status(c.world).idle_pages == 27 end)
    assert Pages.resident?(:sys.get_state(c.world), old_key)

    # t = 5 s：装入并释放第二城；两城均未满 τ（30 s），总空闲页超过 27 → 更旧的第一城（t=0）被提前退休，较新的第二城保留。
    WorldClock.advance(clock, 4_000)
    assert :ok = World.set_simulation_windows(c.world, [{{5, 0, 0}, {6, 1, 1}}])

    assert [%{material: 0}] =
             World.material_snapshot(c.world, [], [{5 * 64 + 2, 1, 2}]).probe_occupancy

    assert :ok = World.set_simulation_windows(c.world, [])
    WorldClock.advance(clock, 1_000)
    await(fn -> not Pages.resident?(:sys.get_state(c.world), old_key) end)
    assert Pages.resident?(:sys.get_state(c.world), new_key)
    status = World.residency_status(c.world)
    assert status.cap_evicted > 0
    assert status.idle_pages == 27
  end

  @tag source: HeldEnsure
  test "公共serve预备完成到真实使用之间有owner，外部ensure不让窗口释放退休其页", c do
    key = {0, {3, 0, 0}}
    :persistent_term.put({HeldEnsure, c.root}, self())
    on_exit(fn -> :persistent_term.erase({HeldEnsure, c.root}) end)
    read = Task.async(fn -> VoxelRegion.TestSupport.payload(c.world, 0, {3, 0, 0}) end)
    assert_receive {:ensure_held, worker}, 10_000
    assert :ok = World.set_simulation_windows(c.world, [])
    assert World.maintain_residency(c.world).preparations == 1
    assert Pages.resident?(:sys.get_state(c.world), key)
    send(worker, :ensure_continue)
    assert %{region: {3, 0, 0}} = Task.await(read, 10_000)

    # 公共作用域的释放cast在同一caller完成；显式维护也走同一required资格。
    await(fn -> World.residency_status(c.world).preparations == 0 end)
    assert World.maintain_residency(c.world).status == :ready
    refute Pages.resident?(:sys.get_state(c.world), key)
    assert World.stats(c.world).shared_cache.namespaces.payload.entries > 0
  end

  @tag properties: true
  test "观察跨页树的一端保留整树，最后需求释放后身份及几何索引一起退休", c do
    definition =
      VoxelRegion.Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}, {{560, 0, 0}, 11}],
        children: [],
        attachments: [],
        macro_cells: []
      })

    id = :crypto.hash(:sha256, definition)
    File.write!(Path.join([c.root, "prefabs", Base.encode16(id) <> ".vxpd"]), definition)
    assert :ok = World.publish_prefabs(c.world, Path.join(c.root, "prefabs"))
    assert :ok = World.set_simulation_windows(c.world, [{{2, 0, 0}, {3, 1, 1}}])
    assert {:ok, _} = World.place_prefab(c.world, id, {480, 16, 80}, 0)
    [instance] = Map.keys(:sys.get_state(c.world).instances)
    assert :ok = World.compact(c.world)
    _ = World.simulation_snapshot(c.world, [], {{2, 0, 0}, {3, 1, 1}})
    state = :sys.get_state(c.world)
    assert Pages.resident?(state, {0, {0, 0, 0}})
    assert Pages.resident?(state, {0, {2, 0, 0}})
    assert Map.has_key?(state.component_cache, instance)
    assert :ok = World.set_simulation_windows(c.world, [])
    state = :sys.get_state(c.world)
    refute Map.has_key?(state.instances, instance)
    refute Map.has_key?(state.refined_owners, instance)
    refute Map.has_key?(state.component_cache, instance)
    assert state.refined == %{}
    assert state.refined_regions == %{}
    refute Map.has_key?(state, :refined_encoded)
    assert state.pages.instance_home == %{}
    assert state.pages.home_instances == %{}
    assert state.pages.covers == %{}
    assert {:ok, [{60, 2, 10}, {130, 2, 10}]} = World.instance_cells(c.world, instance)
    assert World.seq(c.world) == 1
  end

  @tag properties: true
  @tag log: HeldPublish
  test "唯一caller取消后，未闭合树的暂存canonical及页索引一并退休", c do
    definition =
      VoxelRegion.Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}, {{560, 0, 0}, 11}],
        children: [],
        attachments: [],
        macro_cells: []
      })

    id = :crypto.hash(:sha256, definition)
    File.write!(Path.join([c.root, "prefabs", Base.encode16(id) <> ".vxpd"]), definition)
    assert :ok = World.publish_prefabs(c.world, Path.join(c.root, "prefabs"))
    assert {:ok, _} = World.place_prefab(c.world, id, {480, 16, 80}, 0)
    [instance] = Map.keys(:sys.get_state(c.world).instances)
    assert :ok = World.compact(c.world)
    stop_supervised!(World)
    world = start_supervised!({World, c.opts})
    path = Path.join(c.root, "overlay.log")
    :persistent_term.put({HeldPublish, :read, path}, {self(), {0, {2, 0, 0}}})
    on_exit(fn -> :persistent_term.erase({HeldPublish, :read, path}) end)
    read = Task.async(fn -> World.instance_cells(world, instance) end)
    assert_receive {:read_held, _worker}, 10_000
    partial = :sys.get_state(world)
    assert Map.has_key?(partial.instances, instance)
    assert map_size(partial.refined) > 0
    refute Pages.resident?(partial, {0, {0, 0, 0}})
    assert MapSet.size(partial.page_load.staged) > 0
    Task.shutdown(read, :brutal_kill)
    await(fn -> World.stats(world).page_loads == 0 end)
    retired = :sys.get_state(world)
    assert retired.instances == %{}
    assert retired.refined == %{}
    assert retired.refined_owners == %{}
    assert retired.refined_regions == %{}
    assert retired.pages.instance_home == %{}
    assert MapSet.size(retired.page_load.staged) == 0
    assert retired.retire_epoch > 0
    assert {:ok, [{60, 2, 10}, {130, 2, 10}]} = World.instance_cells(world, instance)
  end

  test "prepare初始回复超时且caller继续存活时，原request取消精确释放准备owner", c do
    parent = self()

    hook = fn debug, event, _ ->
      case event do
        {:in, {:"$gen_call", _, {:page_request, _, {:prepare, _}}}} ->
          unless Process.get(:residency_prepare_held, false) do
            Process.put(:residency_prepare_held, true)
            send(parent, :prepare_reply_held)
            receive do: (:prepare_reply_continue -> :ok)
          end

        _ ->
          :ok
      end

      debug
    end

    assert :ok = :sys.install(c.world, {hook, nil})

    caller =
      spawn(fn ->
        try do
          VoxelRegion.World.PageLoad.call(c.world, {:prepare, [{0, {3, 0, 0}}]}, 20)
        catch
          :exit, {:timeout, _} -> send(parent, {:prepare_timed_out, self()})
        end

        receive do: (:stop -> :ok)
      end)

    on_exit(fn ->
      send(c.world, :prepare_reply_continue)
      Process.exit(caller, :kill)
    end)

    assert_receive :prepare_reply_held, 1_000
    assert_receive {:prepare_timed_out, ^caller}, 1_000
    assert Process.alive?(caller)
    send(c.world, :prepare_reply_continue)
    await(fn -> World.residency_status(c.world).preparations == 0 end)
    assert World.maintain_residency(c.world).preparations == 0
    refute Pages.resident?(:sys.get_state(c.world), {0, {3, 0, 0}})
    send(caller, :stop)
  end

  @tag properties: true
  @tag source: HeldFeedSource
  test "同seq换窗退休后，冻结旧window的迟到geometry和payload不回灌当前页", c do
    definition =
      VoxelRegion.Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        children: [],
        attachments: [],
        macro_cells: []
      })

    id = :crypto.hash(:sha256, definition)
    File.write!(Path.join([c.root, "prefabs", Base.encode16(id) <> ".vxpd"]), definition)
    assert :ok = World.publish_prefabs(c.world, Path.join(c.root, "prefabs"))
    a_box = {{0, 0, 0}, {5, 1, 1}}
    b_box = {{20, 2, -2}, {21, 3, -1}}
    assert :ok = World.set_simulation_windows(c.world, [a_box])
    assert {:ok, _} = World.place_prefab(c.world, id, {16, 8, 16}, 0)
    [instance] = Map.keys(:sys.get_state(c.world).instances)
    assert :ok = World.compact(c.world)

    assert :miss =
             VoxelRegion.World.Cache.peek(
               :sys.get_state(c.world).cache,
               {:payload, {0, {0, 0, 0}}}
             )

    parent = self()
    subscriber = spawn(fn -> relay(parent) end)
    on_exit(fn -> Process.exit(subscriber, :kill) end)
    :persistent_term.put({HeldFeedSource, c.root}, {self(), c.world, :atomics.new(1, [])})
    on_exit(fn -> :persistent_term.erase({HeldFeedSource, c.root}) end)

    first =
      Task.async(fn ->
        World.canonical_snapshot_and_subscribe(c.world, a_box, subscriber, :old, false)
      end)

    assert_receive {:feed_source_held, source_reader}, 10_000
    on_exit(fn -> send(source_reader, :feed_source_continue) end)
    assert World.residency_status(c.world).preparations == 0

    second =
      Task.async(fn ->
        World.canonical_snapshot_and_subscribe(c.world, b_box, subscriber, :new, false)
      end)

    await(fn -> :sys.get_state(c.world).canonical_subs[subscriber] == b_box end)
    assert :ok = World.set_simulation_windows(c.world, [])
    retired = :sys.get_state(c.world)
    refute Pages.resident?(retired, {0, {0, 0, 0}})
    refute Map.has_key?(retired.instances, instance)
    assert map_size(retired.canonical_snapshots) == 2
    send(source_reader, :feed_source_continue)
    assert_receive {:canonical_snapshot, :old, old}, 10_000
    assert_receive {:canonical_snapshot, :new, new}, 10_000
    assert Task.await(first, 10_000) == :ok
    assert Task.await(second, 10_000) == :ok
    assert old.transaction_seq == new.transaction_seq
    state = :sys.get_state(c.world)
    refute Map.has_key?(state.component_cache, instance)
    refute Pages.resident?(state, {0, {0, 0, 0}})
    assert :miss = VoxelRegion.World.Cache.peek(state.cache, {:payload, {0, {0, 0, 0}}})
  end

  @tag :thermal
  test "无人有限热源在持久发布后仍拥有页，释放观察不抹热源或未来due", c do
    assert {:ok, _} = World.apply_edits(c.world, [{{2, 1, 2}, 19}])
    experiment = Path.join(c.root, "thermal.json")

    File.write!(
      experiment,
      Jason.encode!(%{
        classification: "Test-only",
        source_macro: [2, 1, 2],
        ambient_kelvin: 293.15,
        environment_w_per_m2_k: 10.0,
        tolerance_kelvin: 1.0,
        emissivity: 0.0,
        view_range_cells: 8,
        power_w: 20_000.0,
        energy_j: 1.0e9
      })
    )

    assert :ok = World.thermal_experiment(c.world, experiment)
    assert :ok = World.compact(c.world)
    due = :sys.get_state(c.world).thermal_due
    assert :ok = World.set_simulation_windows(c.world, [])
    assert World.maintain_residency(c.world).reasons.thermal > 0
    state = :sys.get_state(c.world)
    assert Pages.resident?(state, {0, {0, 0, 0}})
    assert Map.has_key?(state.thermal.sources, {2, 1, 2})
    assert state.thermal_due == due
  end

  @tag :liquid
  test "无人活动液体在持久发布后仍拥有下一步页，释放观察不抹活动或due", c do
    source = Path.join(c.root, "water.json")

    File.write!(
      source,
      Jason.encode!(%{classification: "Test-only", deposits: [%{macro: [1, 3, 1], material: 21}]})
    )

    assert {:ok, _} = World.liquid_experiment(c.world, source)
    assert :ok = World.set_simulation_windows(c.world, [{{0, 0, 0}, {1, 1, 1}}])

    quantities = fn ->
      World.simulation_snapshot(c.world, [], {{0, 0, 0}, {1, 1, 1}}).liquid_quantities
    end

    assert quantities.() == %{{1, 3, 1} => 2_097_152}
    send(c.world, :liquid_commit)
    moved = quantities.()
    assert moved[{1, 2, 1}] == 524_288
    assert Enum.sum(Map.values(moved)) == 2_097_152
    assert :ok = World.compact(c.world)
    before = :sys.get_state(c.world)
    assert MapSet.size(before.liquid_active) > 0
    assert :ok = World.set_simulation_windows(c.world, [])
    assert World.maintain_residency(c.world).reasons.liquid > 0
    state = :sys.get_state(c.world)
    assert Pages.resident?(state, {0, {0, 0, 0}})
    assert state.liquid_active == before.liquid_active
    assert state.liquid_due == before.liquid_due
    assert World.liquid_activity(c.world).scheduled
    send(c.world, :liquid_commit)
    next = quantities.()
    assert next != moved
    assert Enum.sum(Map.values(next)) == 2_097_152
  end

  @tag properties: true
  test "粗层fragment由L0和L1共享，最后一个驻留owner释放才删除", c do
    definition =
      VoxelRegion.Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}],
        children: [],
        attachments: [],
        macro_cells: []
      })

    id = :crypto.hash(:sha256, definition)
    File.write!(Path.join([c.root, "prefabs", Base.encode16(id) <> ".vxpd"]), definition)
    assert :ok = World.publish_prefabs(c.world, Path.join(c.root, "prefabs"))
    assert :ok = World.set_simulation_windows(c.world, [{{0, 0, 0}, {1, 1, 1}}])
    assert {:ok, _} = World.place_prefab(c.world, id, {16, 8, 16}, 0)
    assert :ok = World.compact(c.world)
    fragment = {1, {0, 0, 0}}
    assert Map.has_key?(:sys.get_state(c.world).structure_pages, fragment)

    assert {token, _, _, _} =
             VoxelRegion.World.PageLoad.call(c.world, {:prepare, [{1, {0, 0, 0}}]})

    before = VoxelRegion.TestSupport.payload(c.world, 1, {0, 0, 0})
    assert :ok = World.set_simulation_windows(c.world, [])
    state = :sys.get_state(c.world)
    refute Pages.resident?(state, {0, {0, 0, 0}})
    assert Pages.resident?(state, {1, {0, 0, 0}})
    assert Map.has_key?(state.structure_pages, fragment)
    assert VoxelRegion.TestSupport.payload(c.world, 1, {0, 0, 0}) == before
    GenServer.cast(c.world, {:release_preparation, token, self()})
    assert World.maintain_residency(c.world).preparations == 0
    state = :sys.get_state(c.world)
    refute Pages.resident?(state, {1, {0, 0, 0}})
    refute Map.has_key?(state.structure_pages, fragment)
    assert state.structure == %{}
  end

  # 回归（2026-12-19 线上 cgroup memory.current 计入 ~1.2 GiB 可回收文件缓存导致永久压力抖动）：
  # 工作集口径必须扣减 cgroup v2 inactive_file / cgroup v1 total_inactive_file。
  test "cgroup 工作集内存解析扣减可回收 inactive_file 页缓存（v2 与 v1）" do
    v2_stat =
      "anon 2315558912\nfile 1200000000\ninactive_file 1100000000\nactive_file 100000000\n"

    assert VoxelRegion.World.Residency.parse_cgroup_working_set(3_515_558_912, v2_stat) ==
             2_415_558_912

    v1_stat = "cache 1200000000\nrss 2315558912\ntotal_inactive_file 1150000000\n"

    assert VoxelRegion.World.Residency.parse_cgroup_working_set(3_515_558_912, v1_stat) ==
             2_365_558_912

    # 极端情况下 inactive_file 大于 current 不得下溢为负。
    assert VoxelRegion.World.Residency.parse_cgroup_working_set(100, "inactive_file 500\n") == 0
  end

  # 回归（2026-12-19 线上回青岚 46s 内触发 63 次 relieve_pressure 占用主进程 10.88 s）：
  # sample_ms > 0 时，同一采样周期内重复调用 relieve_pressure 必须节流，最多求值一次。
  @tag idle_s: 30
  test "relieve_pressure 在 sample_ms 冷却期内节流，不因高频 page_stage 反复全量求值", c do
    clock = elem(Keyword.fetch!(c.opts, :clock), 1)

    world =
      start_supervised!(
        {World,
         Keyword.merge(c.opts,
           residency_pressure_bytes: 1,
           residency_memory_fun: fn -> 10_000 end
         )},
        id: :pressure_cooldown_world
      )

    # 装入一批无关页并越过初始冷却，确保 st0 含有待驱逐空闲页且处于超水线状态。
    assert :ok = World.set_simulation_windows(world, [{{0, 0, 0}, {1, 1, 1}}])
    assert [%{material: 0}] = World.material_snapshot(world, [], [{2, 1, 2}]).probe_occupancy
    assert :ok = World.set_simulation_windows(world, [])
    WorldClock.advance(clock, 1_000)

    st0 = :sys.get_state(world)
    st0 = Map.put(st0, :resident, MapSet.put(st0.resident, {0, {8, 0, 0}}))
    evals0 = st0.residency.evaluations
    st1 = VoxelRegion.World.Residency.relieve_pressure(st0)
    assert st1.residency.evaluations == evals0 + 1
    refute Pages.resident?(st1, {0, {8, 0, 0}})

    # 同一时钟刻（< sample_ms）即使又有新的无关驻留页，仍必须因冷却期直接跳过，不再跑 required/1。
    st1_with_page = Map.put(st1, :resident, MapSet.put(st1.resident, {0, {9, 0, 0}}))
    st2 = VoxelRegion.World.Residency.relieve_pressure(st1_with_page)
    assert st2.residency.evaluations == st1.residency.evaluations
    assert Pages.resident?(st2, {0, {9, 0, 0}})

    # 推进满 sample_ms（1 s）后重新允许减压评估并驱逐该空闲页。
    WorldClock.advance(clock, 1_000)
    st3 = VoxelRegion.World.Residency.relieve_pressure(st2)
    assert st3.residency.evaluations == st1.residency.evaluations + 1
    refute Pages.resident?(st3, {0, {9, 0, 0}})
  end

  # 回归（2026-12-19 线上如苑冷装期间 PageCut.published 同步调用 rebase_overlay 卡死 World 18.6 s）：
  # Log.rebase_overlay/3 支持单次最大压实区数上限，且 PageCut 后台发布在有在途装页任务时跳过非必要压实。
  test "Log.rebase_overlay/3 支持 max_regions 上限，避免单次后台发布压实全部高密度区" do
    root = Path.join(System.tmp_dir!(), "rebase-cap-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    world =
      start_supervised!(
        {World,
         name: nil,
         source: VoxelRegion.TestSupport.Source,
         observer: self(),
         log: VoxelRegion.OverlayLog.Ephemeral,
         root: root},
        id: :rebase_cap_world
      )

    # 在两个不同 L0 区域各写入 1 格稀疏编辑。
    assert {:ok, _} = World.apply_edits(world, [{{1, 1, 1}, 11}, {{129, 1, 1}, 11}])
    st = :sys.get_state(world)

    l0_before =
      for {{0, r} = k, cells} <- st.overlay_regions,
          Enum.any?(cells, &(VoxelRegion.World.Canonical.region_of(&1) == r)),
          do: k

    assert length(l0_before) == 2

    # 限制 max_regions = 1：只压实 1 个区，其余留待下一周期。
    st_one = VoxelRegion.World.Log.rebase_overlay(st, 1, 1)

    rebased_count =
      Enum.count(l0_before, &Map.has_key?(st_one.region_bases, &1))

    assert rebased_count == 1

    # 默认 :infinity（compact/1 显式全量压实）：全部压实。
    st_all = VoxelRegion.World.Log.rebase_overlay(st, 1)
    assert Enum.all?(l0_before, &Map.has_key?(st_all.region_bases, &1))
  end

  defp relay(parent) do
    receive do
      :stop ->
        :ok

      message ->
        send(parent, message)
        relay(parent)
    end
  end

  defp await(condition, remaining \\ 200)

  defp await(condition, remaining) when remaining > 0 do
    if condition.(),
      do: :ok,
      else:
        (
          Process.sleep(5)
          await(condition, remaining - 1)
        )
  end

  defp await(_condition, 0), do: flunk("驻留生命周期未在限定时间内完成")
end
