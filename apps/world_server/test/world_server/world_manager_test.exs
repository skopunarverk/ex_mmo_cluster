# 契约：WorldServer.WorldManager 动态多世界生命周期、路由隔离、快照/重置、空载回收与崩溃自愈（S2）。
# 层次：权威层集成测试（真实 VoxelRegion.World + SceneServer.Movement.Scene 对，通过公共 API 驱动）。
defmodule WorldServer.WorldManagerTest do
  use ExUnit.Case, async: false

  alias MmoContracts.Session.Identity
  alias MmoContracts.WorldProfile
  alias SceneServer.Movement.Scene
  alias VoxelRegion.{World, WorldRegistry}
  alias WorldServer.{Movement, WorldManager}

  defmodule CaptureSink do
    @moduledoc false
    def reliable(pid, identity, stream, message),
      do: send(pid, {:sink_reliable, identity, stream, message})

    def datagram(pid, identity, message),
      do: send(pid, {:sink_datagram, identity, message})

    def close(pid, identity, reason),
      do: send(pid, {:sink_close, identity, reason})
  end

  defmodule CatalogScene do
    use GenServer

    def start_link(count), do: GenServer.start_link(__MODULE__, count)
    @impl true
    def init(count), do: {:ok, count}
    @impl true
    def handle_call(:observe, _, count),
      do: {:reply, %{initialized: true, failure: nil, character_count: count}, count}
  end

  test "青岚目录汇总全部静态分片，主场景决定在线状态" do
    main = Application.fetch_env!(:auth_server, :voxel_scene_id)
    west = start_supervised!({CatalogScene, 3})
    east = start_supervised!({CatalogScene, 5}, id: :east)
    routes = %{main => %{scene_ref: west}, (main + 1) => %{scene_ref: east}}
    Application.put_env(:world_server, :movement_routes, routes)

    assert [
             %{
               world_id: "main",
               name: "青岚",
               subtitle: "星泉大陆 · 正式主世界",
               badge: "主世界",
               online_players: 8,
               status: "online"
             }
             | _
           ] = WorldManager.catalog_entries()

    Application.put_env(:world_server, :movement_routes, Map.delete(routes, main))
    assert [%{status: "offline", online_players: 5} | _] = WorldManager.catalog_entries()
  end

  setup do
    # WorldRegistry 依赖 VoxelRegion.WorldRegistry.Registry 与 VoxelRegion.WorldSupervisor
    if Process.whereis(VoxelRegion.WorldRegistry.Registry) == nil do
      start_supervised!({Registry, keys: :unique, name: VoxelRegion.WorldRegistry.Registry})
    end

    if Process.whereis(VoxelRegion.WorldSupervisor) == nil do
      start_supervised!(
        {DynamicSupervisor, strategy: :one_for_one, name: VoxelRegion.WorldSupervisor}
      )
    end

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "voxim_world_manager_test_#{System.unique_integer([:positive, :monotonic])}"
      )

    scene_sup_name = :"world_manager_scene_sup_#{System.unique_integer([:positive, :monotonic])}"
    manager_name = :"world_manager_#{System.unique_integer([:positive, :monotonic])}"

    {:ok, scene_sup} =
      start_supervised({DynamicSupervisor, strategy: :one_for_one, name: scene_sup_name})

    # 若应用尚未启动全局 route_table，则绑定默认表名验证 Movement.route/1；否则用独立表避免冲突
    use_default_table? = :ets.whereis(:world_server_dynamic_routes) == :undefined

    manager_opts =
      [
        name: manager_name,
        scene_supervisor: scene_sup_name,
        base_dir: tmp_dir,
        sweep_interval_ms: 60_000,
        first_scene_id: 20_000
      ] ++
        if(use_default_table?, do: [route_table: :world_server_dynamic_routes], else: [])

    {:ok, manager} = start_supervised({WorldManager, manager_opts})

    prev_static = Application.get_env(:world_server, :movement_routes)

    on_exit(fn ->
      if prev_static == nil do
        Application.delete_env(:world_server, :movement_routes)
      else
        Application.put_env(:world_server, :movement_routes, prev_static)
      end

      File.rm_rf(tmp_dir)
    end)

    {:ok,
     manager: manager,
     scene_sup: scene_sup,
     tmp_dir: tmp_dir,
     use_default_table?: use_default_table?}
  end

  test "完整生命周期：start -> 路由与观测 -> save_snapshot（重启后 SSOT 保留）-> reset（含在线玩家驱逐）-> stop", %{
    manager: manager,
    scene_sup: scene_sup,
    use_default_table?: use_default_table?
  } do
    world_id = "sbx_plaza_#{System.unique_integer([:positive])}"

    {:ok, profile} =
      WorldProfile.sandbox_default(world_id, %{
        template: {:flat, %{size_m: 64}},
        isolation: %{storage_mode: :snapshot_reset, account_isolation: :isolated},
        movement_profile: MmoContracts.Session.Profile.default(gravity: 1.62, jump_speed: 6.5)
      })

    # 1. 启动实例（验证最小 64m 广场 + 自定义月球重力 + :protected ETS 权限）
    assert {:ok, started} = WorldManager.start_instance(manager, profile, sink: CaptureSink)
    assert started.world_id == world_id
    assert started.scene_epoch == 1
    assert started.storage_mode == :snapshot_reset
    assert started.online_players == 0
    assert started.snapshot_saved? == false
    assert is_pid(started.world_pid) and Process.alive?(started.world_pid)
    assert is_pid(started.scene_pid) and Process.alive?(started.scene_pid)

    if use_default_table? do
      assert :ets.info(:world_server_dynamic_routes, :protection) == :protected
      assert {:ok, route} = Movement.route(started.scene_id)
      assert route.world_ref == started.world_pid
      assert route.scene_ref == started.scene_pid
      assert {:ok, {sid, _}} = Movement.route_by_world(world_id)
      assert sid == started.scene_id
      assert {:error, :scene_unavailable} = Movement.route(:not_an_integer)
    end

    # Scene 应用了自定义月球重力
    assert %{profile: scene_profile} = GenServer.call(started.scene_pid, :design_context)
    assert_in_delta scene_profile.gravity, 1.62, 1.0e-6

    # 2. 在广场表面写入一格并保存快照（通过 World.export_file_snapshot 串行导出）
    assert {:ok, _} = World.apply_edit(started.world_pid, :operator, {0, 0, 0}, 14)
    assert {:ok, snap} = WorldManager.save_snapshot(manager, world_id)
    assert snap.seq >= 1
    assert {:ok, obs} = WorldManager.observe_world(manager, world_id)
    assert obs.snapshot_saved? == true
    assert obs.resident_pages != nil

    # 3. 快照后继续修改一格（将在 reset 后回滚）
    assert {:ok, _} = World.apply_edit(started.world_pid, :operator, {1, 0, 0}, 23)
    seq_after_second_edit = World.seq(started.world_pid)
    assert seq_after_second_edit > snap.seq

    # 4. 让一个玩家加入，验证未传 force 时 reset 被显式拒绝，传 force: true 时干净驱逐并收到 sink_close
    identity = %Identity{
      session_epoch: 101,
      scene_id: started.scene_id,
      scene_epoch: started.scene_epoch
    }

    assert {:ok, _player} =
             Scene.join(
               started.scene_pid,
               identity,
               %{id: 9001, name: "sandbox_tester"},
               self()
             )

    assert {:error, :players_online} = WorldManager.reset_instance(manager, world_id)

    assert {:ok, reset_info} = WorldManager.reset_instance(manager, world_id, force: true)
    assert_receive {:sink_close, ^identity, 11}, 1_000
    assert reset_info.scene_id == started.scene_id
    assert reset_info.scene_epoch == 2
    assert reset_info.world_pid != started.world_pid
    assert reset_info.scene_pid != started.scene_pid
    refute Process.alive?(started.world_pid)
    refute Process.alive?(started.scene_pid)
    assert World.seq(reset_info.world_pid) == snap.seq

    # 5. 停机后重启同 world_id：从磁盘 .snapshot 目录推导 snapshot_saved? == true（SSOT）
    assert :ok = WorldManager.stop_instance(manager, world_id)
    assert {:ok, rebooted} = WorldManager.start_instance(manager, profile, sink: CaptureSink)
    assert rebooted.snapshot_saved? == true

    # 6. 停机并确认零残留进程
    assert :ok = WorldManager.stop_instance(manager, world_id)
    assert DynamicSupervisor.which_children(scene_sup) == []
    assert WorldRegistry.whereis(world_id) == nil
  end

  test "Scene 崩溃与 World 崩溃均不会触发自重启风暴，自动清理配对与 :ephemeral 目录", %{
    manager: manager,
    scene_sup: scene_sup,
    tmp_dir: tmp_dir
  } do
    # A. Scene 崩溃
    w1 = "sbx_scene_crash_#{System.unique_integer([:positive])}"

    {:ok, p1} =
      WorldProfile.sandbox_default(w1, %{
        template: {:flat, %{size_m: 16, floor_depth_m: 4}},
        isolation: %{storage_mode: :ephemeral, account_isolation: :isolated}
      })

    assert {:ok, s1} = WorldManager.start_instance(manager, p1)
    assert File.dir?(Path.join(tmp_dir, w1))

    Process.exit(s1.scene_pid, :kill)
    wait_until(fn -> WorldManager.observe_world(manager, w1) == {:error, :unknown_world} end)
    refute Process.alive?(s1.world_pid)
    assert DynamicSupervisor.which_children(scene_sup) == []
    assert WorldRegistry.whereis(w1) == nil
    refute File.exists?(Path.join(tmp_dir, w1))

    # B. World 崩溃
    w2 = "sbx_world_crash_#{System.unique_integer([:positive])}"

    {:ok, p2} =
      WorldProfile.sandbox_default(w2, %{
        template: {:flat, %{size_m: 16}},
        isolation: %{storage_mode: :ephemeral, account_isolation: :isolated}
      })

    assert {:ok, s2} = WorldManager.start_instance(manager, p2)
    Process.exit(s2.world_pid, :kill)
    wait_until(fn -> WorldManager.observe_world(manager, w2) == {:error, :unknown_world} end)
    refute Process.alive?(s2.scene_pid)
    assert DynamicSupervisor.which_children(scene_sup) == []
    assert WorldRegistry.whereis(w2) == nil
    refute File.exists?(Path.join(tmp_dir, w2))
  end

  test "监督关停 WorldManager 触发 terminate/2，清理子进程与 :ephemeral 目录", %{tmp_dir: tmp_dir} do
    sup_name = :"wm_shutdown_sup_#{System.unique_integer([:positive, :monotonic])}"
    scene_sup_name = :"wm_shutdown_scene_sup_#{System.unique_integer([:positive, :monotonic])}"
    wm_name = :"wm_shutdown_mgr_#{System.unique_integer([:positive, :monotonic])}"

    {:ok, sup} =
      Supervisor.start_link(
        [
          {DynamicSupervisor, strategy: :one_for_one, name: scene_sup_name},
          {WorldManager,
           name: wm_name,
           scene_supervisor: scene_sup_name,
           base_dir: tmp_dir,
           sweep_interval_ms: 60_000}
        ],
        strategy: :one_for_all,
        name: sup_name
      )

    w = "sbx_term_#{System.unique_integer([:positive])}"

    {:ok, profile} =
      WorldProfile.sandbox_default(w, %{
        template: {:flat, %{size_m: 16}},
        isolation: %{storage_mode: :ephemeral, account_isolation: :isolated}
      })

    assert {:ok, started} = WorldManager.start_instance(wm_name, profile)
    assert File.dir?(Path.join(tmp_dir, w))

    Supervisor.stop(sup, :normal)
    refute Process.alive?(started.world_pid)
    refute Process.alive?(started.scene_pid)
    assert WorldRegistry.whereis(w) == nil
    refute File.exists?(Path.join(tmp_dir, w))
  end

  test "非 :flat 模板缺少 :source/:scene_config 与 :persistent 重置均显式返回错误而不崩溃 WorldManager；自动跳过静态 scene_id 冲突",
       %{manager: manager} do
    # 模拟静态路由占用 20_000
    Application.put_env(:world_server, :movement_routes, %{
      20_000 => %{scene_ref: :static_scene, scene_epoch: 1, world_ref: :static_world}
    })

    # 缺 :source 不崩溃
    {:ok, gen_profile} =
      WorldProfile.sandbox_default("sbx_gen_#{System.unique_integer([:positive])}", %{
        template: {:generated, %{}}
      })

    assert {:error, :missing_source} = WorldManager.start_instance(manager, gen_profile)
    assert Process.alive?(manager)

    # 合法 :persistent 世界：自动跳过静态 20_000，且禁止 reset
    world_id = "sbx_persist_#{System.unique_integer([:positive])}"

    {:ok, persist_profile} =
      WorldProfile.sandbox_default(world_id, %{
        template: {:flat, %{size_m: 64}},
        isolation: %{storage_mode: :persistent, account_isolation: :isolated}
      })

    assert {:ok, info} = WorldManager.start_instance(manager, persist_profile)
    assert info.scene_id == 20_001

    assert {:error, :reset_forbidden_for_persistent_world} =
             WorldManager.reset_instance(manager, world_id)

    assert :ok = WorldManager.stop_instance(manager, world_id)
  end

  test "idle_ttl_s 空载自动回收（启动即开始计时）", %{tmp_dir: tmp_dir} do
    scene_sup_name = :"wm_idle_scene_sup_#{System.unique_integer([:positive, :monotonic])}"
    wm_name = :"wm_idle_#{System.unique_integer([:positive, :monotonic])}"

    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: scene_sup_name})

    {:ok, idle_manager} =
      start_supervised(
        Supervisor.child_spec(
          {WorldManager,
           name: wm_name,
           scene_supervisor: scene_sup_name,
           base_dir: tmp_dir,
           sweep_interval_ms: 80,
           first_scene_id: 30_000},
          id: wm_name
        )
      )

    world_id = "sbx_idle_#{System.unique_integer([:positive])}"

    {:ok, profile} =
      WorldProfile.sandbox_default(world_id, %{
        template: {:flat, %{size_m: 64}},
        isolation: %{storage_mode: :ephemeral, account_isolation: :isolated},
        quota: %{idle_ttl_s: 1}
      })

    assert {:ok, started} = WorldManager.start_instance(idle_manager, profile)
    assert Process.alive?(started.world_pid)

    wait_until(
      fn -> WorldManager.observe_world(idle_manager, world_id) == {:error, :unknown_world} end,
      3_000
    )

    refute Process.alive?(started.world_pid)
    refute Process.alive?(started.scene_pid)
  end

  test "默认命名 WorldManager 的二元重载 start_instance(profile, opts) / reset_instance(world_id, opts) / stop_instance(world_id, opts) 可直接工作",
       %{tmp_dir: tmp_dir} do
    if Process.whereis(WorldManager) == nil do
      scene_sup_name = :"wm_default_scene_sup_#{System.unique_integer([:positive, :monotonic])}"
      route_table = :"wm_default_routes_#{System.unique_integer([:positive, :monotonic])}"
      start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: scene_sup_name})

      start_supervised!(
        Supervisor.child_spec(
          {WorldManager,
           name: WorldManager,
           route_table: route_table,
           scene_supervisor: scene_sup_name,
           base_dir: tmp_dir,
           first_scene_id: 40_000},
          id: :default_named_world_manager
        )
      )
    end

    world_id = "sbx_arity2_#{System.unique_integer([:positive])}"
    root = Path.join(tmp_dir, world_id)

    {:ok, profile} =
      WorldProfile.sandbox_default(world_id, %{
        template: {:flat, %{size_m: 64}},
        isolation: %{storage_mode: :snapshot_reset, account_isolation: :isolated}
      })

    assert {:ok, started} = WorldManager.start_instance(profile, root: root)
    assert started.world_id == world_id
    assert {:ok, reset} = WorldManager.reset_instance(world_id, force: true)
    assert reset.scene_epoch == 2
    assert :ok = WorldManager.stop_instance(world_id, [])
  end

  test "idle_ttl_s: :infinity 在多次空闲巡检下绝不崩溃 WorldManager 也不误回收常驻实例", %{
    tmp_dir: tmp_dir
  } do
    scene_sup_name = :"wm_inf_scene_sup_#{System.unique_integer([:positive, :monotonic])}"
    wm_name = :"wm_inf_#{System.unique_integer([:positive, :monotonic])}"
    route_table = :"wm_inf_routes_#{System.unique_integer([:positive, :monotonic])}"

    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: scene_sup_name})

    {:ok, inf_manager} =
      start_supervised(
        Supervisor.child_spec(
          {WorldManager,
           name: wm_name,
           route_table: route_table,
           scene_supervisor: scene_sup_name,
           base_dir: tmp_dir,
           sweep_interval_ms: 40,
           first_scene_id: 35_000},
          id: wm_name
        )
      )

    world_id = "sbx_inf_#{System.unique_integer([:positive])}"

    {:ok, profile} =
      WorldProfile.sandbox_default(world_id, %{
        template: {:flat, %{size_m: 64}},
        isolation: %{storage_mode: :persistent, account_isolation: :isolated},
        quota: %{idle_ttl_s: :infinity}
      })

    assert {:ok, started} = WorldManager.start_instance(inf_manager, profile)

    # 主动触发并等待多轮 :sweep_idle，验证 :infinity 不会引发 ArithmeticError 崩溃
    send(inf_manager, :sweep_idle)
    Process.sleep(150)

    assert Process.alive?(inf_manager)
    assert Process.alive?(started.world_pid)
    assert Process.alive?(started.scene_pid)
    assert {:ok, obs} = WorldManager.observe_world(inf_manager, world_id)
    assert obs.world_id == world_id
    assert :ok = WorldManager.stop_instance(inf_manager, world_id)
  end

  test "配置的常驻城市启动后由同一个 Registry 和路由发布，重启保持微格与提交序号", c do
    MmoTest.Database.start!()
    alias VoxelRegion.{FlatStore, FileStore}
    alias MmoContracts.Voxel.Payload
    root = c.tmp_dir
    version = System.unique_integer([:positive])
    hex = FileStore.hex(version)
    for l <- 0..5, do: File.mkdir_p!(Path.join([root, hex, "L#{l}"]))
    {:ok, store} = FlatStore.open(root: root, size_m: 32, content_version: version)

    for level <- 0..5, x <- -1..0, y <- -1..0, z <- -1..0 do
      region = {x, y, z}
      {:ok, b, _} = FlatStore.read(store, level, region)
      File.write!(FileStore.path(root, version, level, region), b)
    end

    {:ok, bytes, _} = FlatStore.read(store, 0, {0, 0, 0})
    {:ok, p} = Payload.decode(bytes)
    owner = {1, 1}

    instance = %{
      anchor: {80, 0, 80},
      orientation: 0,
      definition_id: :crypto.hash(:sha256, "city")
    }

    index = Payload.cell_index({11, 1, 11})

    b =
      Payload.encode(
        %{p | refined: %{index => %{0 => {48, owner}}}, instances: %{owner => instance}},
        %{},
        1,
        version
      )

    data = <<byte_size(b)::32, b::binary>>
    File.write!(Path.join([root, hex, "initial.vxr"]), data)

    File.write!(
      Path.join(root, "bundle.json"),
      Jason.encode!(%{
        version: hex,
        initial_sha256: Base.encode16(:crypto.hash(:sha256, data), case: :lower)
      })
    )

    File.write!(
      Path.join(root, "scene-city.json"),
      Jason.encode!(WorldManager.build_flat_scene_config(32))
    )

    spec = %{
      world_id: "city",
      scene_id: 100,
      template:
        {:city_bundle,
         %{bundle_dir: root, fine32_path: nil, display_name: "城市", subtitle: "海港", badge: "港"}}
    }

    # 主世界目录可能依赖自己的运行时定义。城市只接纳独立的官方目录。
    original = Application.get_env(:voxel_region, :prefab_catalog_path)
    properties = Application.get_env(:voxel_region, :property_catalog_path)
    prior = Application.get_env(:world_server, :city_prefab_catalog_path)
    Application.put_env(:voxel_region, :prefab_catalog_path, Path.join(root, "main_only"))
    official = Path.expand("../../../../deploy/gameplay/qinglan/prefabs", __DIR__)
    catalog = Path.join(Path.dirname(official), "properties.json")
    Application.put_env(:voxel_region, :property_catalog_path, catalog)
    Application.put_env(:world_server, :city_prefab_catalog_path, official)

    on_exit(fn ->
      Application.put_env(:voxel_region, :prefab_catalog_path, original)
      Application.put_env(:voxel_region, :property_catalog_path, properties)
      Application.put_env(:world_server, :city_prefab_catalog_path, prior)
    end)

    for _ <- 1..2 do
      manager =
        start_supervised!(
          {WorldManager,
           name: nil,
           base_dir: root,
           scene_supervisor: c.scene_sup,
           parallel_worlds: [spec],
           route_table: :city_test_routes},
          id: :city_manager
        )

      assert {:ok, %{scene_id: 100, seq: 1, world_pid: world}} =
               WorldManager.observe_world(manager, "city")

      assert [%{publisher: 0} | _] = World.published_prefab_metadata(world)
      assert {:ok, ^world} = WorldRegistry.fetch("city")
      assert {:ok, %{world_ref: ^world}} = WorldManager.lookup_route(100, :city_test_routes)
      assert {:ok, _} = World.instance_cells(world, owner)
      assert :ok = stop_supervised(:city_manager)
      assert :error = WorldManager.lookup_route(100, :city_test_routes)
    end
  end

  defp wait_until(fun, timeout_ms \\ 1_500) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("timed out waiting for condition")
      else
        Process.sleep(25)
        do_wait_until(fun, deadline)
      end
    end
  end
end
