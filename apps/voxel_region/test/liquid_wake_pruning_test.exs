defmodule VoxelRegion.LiquidWakePruningTest do
  @moduledoc """
  只测试：`Liquids.wake_liquid/2` 精准剪枝与 `OverlayLog.Ephemeral` 无落盘沙盒日志。

  覆盖三条核心不变量：
  1. 纯干土方/石块/空气大批量编辑不得把无关干格塞进 `liquid_active`；
  2. 封闭齐平满水渠（底与四壁为实心石块）内部静水格不得触发多余唤醒；
  3. 一旦挖破渠壁或留出开口，边界水格立刻被唤醒并按原有限体积物理守恒泄流；
  4. `OverlayLog.Ephemeral` 临时沙盒后端不产生磁盘日志/页文件，同时 `compact/1` 与真实液体涌现照常运行。
  """
  use ExUnit.Case, async: false

  alias VoxelRegion.{OverlayLog, TestSupport, World}

  @capacity 2_097_152
  @gravity div(@capacity, 4)
  @side div(@capacity, 16)
  @bounds {{0, 0, 0}, {32, 16, 32}}

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "liquid_wake_pruning_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)

    catalog =
      Jason.decode!(File.read!(TestSupport.catalog()))
      |> Map.put("liquid", %{
        "step_seconds" => 3600,
        "gravity_units_per_step" => @gravity,
        "side_units_per_step" => @side,
        "side_threshold_units" => 0
      })

    catalog_path = Path.join(root, "catalog.json")
    File.write!(catalog_path, Jason.encode!(catalog))
    prefabs = Path.join(root, "prefabs")
    File.mkdir_p!(prefabs)

    base_opts = [
      source: TestSupport.Source,
      log: TestSupport.Log,
      root: root,
      observer: self(),
      name: nil,
      liquid_bounds: @bounds,
      property_catalog_path: catalog_path,
      prefab_catalog_path: prefabs,
      production_materials: [1, 10, 14, 19, 21],
      gm_tools: true
    ]

    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, base_opts: base_opts}
  end

  defp tick_liquid(world) do
    send(world, :liquid_commit)
    World.seq(world)
  end

  defp water_quantities(world) do
    World.simulation_snapshot(world, [], @bounds).liquid_quantities
  end

  test "大批量纯干土方与空气编辑不唤醒任何液体活跃格", %{base_opts: opts} do
    world = start_supervised!({World, opts})

    # 模拟 16×4×16 = 1024 格纯干台地填挖（无任何水体）
    dry_edits =
      for x <- 2..17, z <- 2..17, y <- 1..4 do
        {{x, y, z}, if(y <= 2, do: 10, else: 14)}
      end

    assert {:ok, _seq} = World.apply_edits(world, dry_edits)
    assert World.liquid_activity(world) == %{active_cells: 0, scheduled: false}
  end

  test "封闭齐平满水渠零多余唤醒，挖开渠壁后立即唤醒并真实泄洪守恒", %{base_opts: opts} do
    world = start_supervised!({World, opts})

    # 建造 10×4 封闭石渠（渠底 y=2，四壁 y=3..4）
    basin_stone =
      for x <- 4..13, z <- 4..8, y <- 2..4,
          y == 2 or x in [4, 13] or z in [4, 8] do
        {{x, y, z}, 10}
      end

    assert {:ok, _seq} = World.apply_edits(world, basin_stone)
    assert World.liquid_activity(world) == %{active_cells: 0, scheduled: false}

    # 用正式 GM 洪泛注水一次填满封闭渠槽（x=5..12, z=5..7, y=3..4，共 48 格齐平满水）
    assert {:ok, %{cells: 48}} =
             World.gm(world, "fill_sealed_canal", :liquid_fill, %{
               material: 21,
               seed: {5, 3, 5},
               level_y: 4
             })

    assert World.liquid_activity(world) == %{active_cells: 0, scheduled: false}

    # 在东壁 {13, 3, 6} 挖开 1 格缺口（空气），必须立刻唤醒邻接水格 {12, 3, 6} 并真实泄洪
    assert {:ok, _seq} = World.apply_edit(world, {13, 3, 6}, 0)
    activity = World.liquid_activity(world)
    assert activity.scheduled
    assert activity.active_cells >= 1
    assert activity.active_cells <= 4

    tick_liquid(world)
    q = water_quantities(world)
    assert Map.get(q, {13, 3, 6}, 0) == @side
    assert Map.get(q, {12, 3, 6}, 0) == @capacity - @side
  end

  test "OverlayLog.Ephemeral 沙盒零磁盘写盘且保留真实液体涌现", %{root: root, base_opts: opts} do
    ephemeral_root = Path.join(root, "ephemeral_world")
    File.mkdir_p!(ephemeral_root)

    world =
      start_supervised!(
        {World, Keyword.merge(opts, root: ephemeral_root, log: OverlayLog.Ephemeral)},
        id: :ephemeral_world
      )

    # 先放干石块，再经正式液体实验入口放 1 格悬空水（下方 {6, 4, 6} 为空气，必须唤醒并正常下落）
    assert {:ok, _seq} = World.apply_edits(world, [{{20, 2, 20}, 10}])
    assert World.liquid_activity(world) == %{active_cells: 0, scheduled: false}

    water_json = Path.join(root, "drop_water.json")

    File.write!(
      water_json,
      Jason.encode!(%{
        classification: "Test-only",
        deposits: [%{macro: [6, 5, 6], material: 21}]
      })
    )

    assert {:ok, _} = World.liquid_experiment(world, water_json)
    assert World.liquid_activity(world) == %{active_cells: 1, scheduled: true}

    tick_liquid(world)
    q = water_quantities(world)
    # 重力下落 @gravity，随后同拍侧向四邻各分出 @gravity/8，剩 @gravity/2 且总质量严格守恒
    assert Map.get(q, {6, 4, 6}, 0) == div(@gravity, 2)
    assert Map.get(q, {6, 5, 6}, 0) == @capacity - @gravity - 4 * @side
    assert Enum.sum(Map.values(q)) == @capacity

    # compact 立即成功且临时目录无任何 overlay.log / pages.etf 落盘文件
    assert :ok = World.compact(world)
    refute File.exists?(Path.join(ephemeral_root, "overlay.log"))
    refute File.exists?(Path.join(ephemeral_root, "pages.etf"))
    assert Path.wildcard(Path.join([ephemeral_root, "**", "*.log"])) == []
    assert Path.wildcard(Path.join([ephemeral_root, "**", "*.etf"])) == []

    # 回归：Ephemeral 无持久化页存储，显式触发 maintain_residency 不得退休内存唯一真值
    res = World.maintain_residency(world)
    assert res.status == :blocked
    assert res.reason == :ephemeral_log
    assert res.retired_pages == 0
    assert %{probe_occupancy: [%{material: 10}]} = World.material_snapshot(world, [], [{20, 2, 20}])
  end
end
