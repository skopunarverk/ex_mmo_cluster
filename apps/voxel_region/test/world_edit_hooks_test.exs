defmodule VoxelRegion.WorldEditHooksTest do
  @moduledoc "真实文件日志、空地形，验证整批拒绝、实际变化和观察者异常隔离。"
  use ExUnit.Case, async: true
  alias VoxelRegion.World

  @tag :tmp_dir
  test "范围清空和冻结地块回收走同一护盾与提交序号", %{tmp_dir: root} do
    owner = self()
    a = {2, 2, 2}
    b = {3, 2, 2}

    w =
      start_supervised!(
        {World,
         name: nil,
         gm_tools: true,
         root: root,
         observer: owner,
         source: VoxelRegion.TestSupport.Source,
         log: VoxelRegion.OverlayLog.File,
         voxel_edit_guard_fn: fn _, edits, _ ->
           if {a, 0} in edits, do: {:error, :hub_invulnerable}, else: :ok
         end,
         on_voxels_committed_fn: fn _, edits, _, seq ->
           send(owner, {:changes, seq, edits})
           :ok
         end}
      )

    {:ok, _} = World.apply_edits(w, [{a, 11}, {b, 11}])
    {:ok, _} = World.author_regions(w, [%{holder: {:character, 9}, min: {2, 2}, max: {3, 2}}])

    {:ok, %{seq: seq, frozen_regions: [%{region_id: id}]}} =
      World.freeze_protection_regions(w, [{{2, 2}, {3, 2}}],
        grace_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      )

    assert {:error, :hub_invulnerable} = World.gm(w, "blocked", :clear, %{box: {a, b}})
    assert {:error, :hub_invulnerable} = World.release_frozen_region(w, id, {a, {4, 3, 3}})
    assert World.seq(w) == seq
    assert {:ok, %{seq: next}} = World.gm(w, "accepted", :clear, %{box: {b, b}})
    assert next == seq + 1
    assert_receive {:changes, ^next, [{^b, 0}]}
  end

  @tag :tmp_dir
  test "拒绝不写日志，空写不通知，观察者故障不能撤销已提交事务", %{tmp_dir: root} do
    owner = self()
    a = {1, 1, 1}
    b = {2, 2, 2}

    guard = fn "test", edits, _ ->
      if {a, 0} in edits, do: {:error, :locked}, else: :ok
    end

    observer = fn "test", edits, principal ->
      send(owner, {:committed, edits, principal})
      raise "测试观察者故障"
    end

    w =
      start_supervised!(
        {World,
         name: nil,
         world_id: "test",
         source: VoxelRegion.TestSupport.Source,
         log: VoxelRegion.OverlayLog.File,
         observer: owner,
         root: root,
         voxel_edit_guard_fn: guard,
         on_voxels_committed_fn: observer}
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, 1} = World.apply_edits(w, [{a, 11}, {b, 0}])
        assert_receive {:committed, [{^a, 11}], :operator}
        assert {:error, :locked} = World.apply_edits(w, [{a, 0}, {b, 11}])
        assert {:ok, 1} = World.apply_edit(w, a, 11)
        assert World.seq(w) == 1
        refute_received {:committed, _, _}
      end)

    assert log =~ "voxel_observer_failed"
  end
end
