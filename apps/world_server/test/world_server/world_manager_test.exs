defmodule WorldServer.WorldManagerTest do
  @moduledoc """
  契约：验证 S2 `WorldServer.WorldManager` 动态多世界实例生命周期：
  - 按 `WorldProfile` 原子拉起 `{VoxelRegion.World, Scene}` 并经 ETS 暴露给 `WorldServer.Movement.route/1`；
  - 支持 `save_snapshot/2` 与 `reset_instance/2`（回档编辑、保持 `scene_id` 并递增 `scene_epoch`），显式拒绝 `:persistent` 重置；
  - 支持无人超时 `idle_ttl_s` 自动回收（`:ephemeral` 同时清理磁盘目录）与进程崩溃后对端/路由自维护回收；
  - 提供只读 CLI 观测接口 `observe/0,1`。
  层次：真实模块集成测试（真实 `VoxelRegion.World` + `FlatStore` + `SceneServer.Movement.Scene` + 文件日志，无数据库）。
  """

  use ExUnit.Case, async: false

  alias MmoContracts.WorldProfile
  alias VoxelRegion.{World, WorldRegistry}
  alias WorldServer.{Movement, WorldManager}

  setup do
    base_dir =
      Path.join(
        System.tmp_dir!(),
        "world_manager_test_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(base_dir)
    on_exit(fn -> File.rm_rf!(base_dir) end)

    # 确保 WorldRegistry 基础设施就绪（--no-start 模式下按需启动）
    if Process.whereis(VoxelRegion.WorldRegistry.Registry) == nil do
      start_supervised!({Registry, keys: :unique, name: VoxelRegion.WorldRegistry.Registry})
    end

    if Process.whereis(VoxelRegion.WorldSupervisor) == nil do
      start_supervised!(
        {DynamicSupervisor, strategy: :one_for_one, name: VoxelRegion.WorldSupervisor}
      )
    end

    scene_sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    clock = :atomics.new(1, signed: true)
    :atomics.put(clock, 1, 1_000)

    # 使用默认路由表名验证与 WorldServer.Movement.route/1 的真实接线
    manager =
      start_supervised!(
        {WorldManager,
         name: :"wm_test_#{System.unique_integer([:positive])}",
         scene_supervisor: scene_sup,
         base_dir: base_dir,
         sweep_interval_ms: 0,
         clock_fn: fn -> :atomics.get(clock, 1) end}
      )

    %{manager: manager, base_dir: base_dir, clock: clock}
  end

  test "启动沙盒平地实例、登记路由、保存快照并一键重置回档", %{manager: mgr} do
    {:ok, profile} =
      WorldProfile.sandbox_default("sbx_plaza", %{
        modules: %{thermal: false, liquid: false, circuit: false, magic: false},
        template: {:flat, %{size_m: 128}}
      })

    assert {:ok, info} = WorldManager.start_instance(mgr, profile)
    assert info.world_id == "sbx_plaza"
    assert info.scene_epoch == 1
    assert Process.alive?(info.world_pid)
    assert Process.alive?(info.scene_pid)

    # 拒绝重复启动与保留主世界名
    assert {:error, :already_started} = WorldManager.start_instance(mgr, profile)
    {:ok, main_p} = WorldProfile.mmo_default()
    assert {:error, :reserved_world_id} = WorldManager.start_instance(mgr, main_p)

    # WorldServer.Movement 无锁路由可见
    assert {:ok, route} = Movement.route(info.scene_id)
    assert route.scene_ref == info.scene_pid
    assert route.world_ref == info.world_pid
    assert route.scene_epoch == 1
    expected_scene_id = info.scene_id
    assert {:ok, ^expected_scene_id, ^route} = Movement.route_by_world("sbx_plaza")

    # 1. 先建一格标志块并保存快照
    assert {:ok, seq1} = World.apply_edit(info.world_pid, {0, 0, 0}, 14)
    assert {:ok, snap} = WorldManager.save_snapshot(mgr, "sbx_plaza")
    assert snap.seq == seq1

    # 2. 快照后再建另一格“待破坏/待回滚”块
    assert {:ok, _seq2} = World.apply_edit(info.world_pid, {1, 0, 0}, 19)

    assert [%{material: 19}] =
             World.material_snapshot(info.world_pid, [], [{1, 0, 0}]).probe_occupancy

    # 3. 一键重置：保留快照前 {0,0,0}=14，抹去快照后 {1,0,0}=0，scene_id 不变、scene_epoch 递增
    assert {:ok, reset_info} = WorldManager.reset_instance(mgr, "sbx_plaza")
    assert reset_info.scene_id == info.scene_id
    assert reset_info.scene_epoch == 2
    assert reset_info.snapshot_saved? == true

    assert [%{material: 14}, %{material: 0}] =
             World.material_snapshot(reset_info.world_pid, [], [{0, 0, 0}, {1, 0, 0}]).probe_occupancy

    # CLI 观测接口返回最新状态
    assert {:ok, obs} = WorldManager.observe(mgr, "sbx_plaza")
    assert obs.scene_epoch == 2
    assert [%{world_id: "sbx_plaza"}] = WorldManager.observe(mgr)

    # 停止后路由与 WorldRegistry 彻底摘除
    assert :ok = WorldManager.stop_instance(mgr, "sbx_plaza")
    assert {:error, :scene_unavailable} = Movement.route(info.scene_id)
    assert WorldRegistry.whereis("sbx_plaza") == nil
  end

  test "显式拒绝 :persistent 世界重置，并自动按 idle_ttl_s 回收空闲 :ephemeral 实例", %{
    manager: mgr,
    base_dir: base_dir,
    clock: clock
  } do
    # 1. :persistent 世界拒绝 reset_instance
    {:ok, persistent} =
      WorldProfile.sandbox_default("sbx_keep", %{
        modules: %{thermal: false, liquid: false, circuit: false, magic: false},
        isolation: %{storage_mode: :persistent, account_isolation: :isolated},
        template: {:flat, %{size_m: 128}}
      })

    assert {:ok, _} = WorldManager.start_instance(mgr, persistent)
    assert {:error, :reset_not_permitted} = WorldManager.reset_instance(mgr, "sbx_keep")
    assert :ok = WorldManager.stop_instance(mgr, "sbx_keep")

    # 2. :ephemeral 世界空闲满 idle_ttl_s 后自动回收并删除磁盘目录
    {:ok, eph} =
      WorldProfile.sandbox_default("sbx_temp", %{
        modules: %{thermal: false, liquid: false, circuit: false, magic: false},
        isolation: %{storage_mode: :ephemeral, account_isolation: :isolated},
        quota: %{idle_ttl_s: 10},
        template: {:flat, %{size_m: 128}}
      })

    assert {:ok, info} = WorldManager.start_instance(mgr, eph)
    assert {:error, :snapshot_not_supported} = WorldManager.save_snapshot(mgr, "sbx_temp")
    assert File.dir?(Path.join(base_dir, "sbx_temp"))

    # 首次扫描记下空闲起点（t = 1_000 ms）
    assert :ok = WorldManager.sweep_idle_now(mgr)
    assert {:ok, %{idle_remaining_s: 10}} = WorldManager.observe(mgr, "sbx_temp")

    # 推进虚拟时钟 10 秒，再次扫描自动摘除并清理目录
    :atomics.put(clock, 1, 11_000)
    assert :ok = WorldManager.sweep_idle_now(mgr)
    assert {:error, :unknown_world} = WorldManager.observe(mgr, "sbx_temp")
    assert {:error, :scene_unavailable} = Movement.route(info.scene_id)
    refute File.exists?(Path.join(base_dir, "sbx_temp"))
  end

  test "单侧进程崩溃自动清理对端与路由（自维护活性）", %{manager: mgr} do
    {:ok, profile} =
      WorldProfile.sandbox_default("sbx_crash", %{
        modules: %{thermal: false, liquid: false, circuit: false, magic: false},
        isolation: %{storage_mode: :ephemeral, account_isolation: :isolated},
        template: {:flat, %{size_m: 128}}
      })

    assert {:ok, info} = WorldManager.start_instance(mgr, profile)
    world_ref = Process.monitor(info.world_pid)
    Process.exit(info.scene_pid, :kill)

    assert_receive {:DOWN, ^world_ref, :process, _, _}, 2_000
    assert {:error, :unknown_world} = WorldManager.observe(mgr, "sbx_crash")
    assert {:error, :scene_unavailable} = Movement.route(info.scene_id)
  end
end
