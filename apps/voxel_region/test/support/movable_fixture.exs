defmodule VoxelRegion.TestSupport.Movable do
  @moduledoc "只测试：共享实际发布、放置的负 Y 轴平开门。"
  alias VoxelRegion.{World, Prefab, TestSupport}
  @doc "建造唯一临时文件世界，时钟由用例推进，地板经作者入口铺设。"
  def door(ctx) do
    clock = ExUnit.Callbacks.start_supervised!({TestSupport.WorldClock, 0})

    c =
      TestSupport.Blueprint.setup_world(
        Map.put(ctx, :world_opts, clock: {TestSupport.WorldClock, clock})
      )

    actor =
      TestSupport.Blueprint.actor(1002, self(), %{
        identity: %MmoContracts.Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1},
        position: {8.0, 1.91, 8.75},
        eye: {8.0, 2.5, 8.75}
      })

    {:ok, _} = World.apply_edits(c.w, for(x <- 4..12, z <- 6..13, do: {{x, 0, z}, 11}))
    cells = for x <- 0..19, y <- 0..18, z <- 0..1, do: {{x, y, z}, 11}

    {:ok, leaf} =
      World.publish_prefab(c.w, actor, Prefab.encode(%{cells: cells, children: []}), "panel")

    j = %{
      kind: :revolute,
      axis_step: 3,
      pivot_micro: {0, 0, 0},
      child_slot: 1,
      trigger_mode: :manual,
      label: "",
      group_id: 0,
      duration_ms: 250
    }

    bytes =
      Prefab.encode(%{
        cells: [{{-1, 0, -1}, 11}],
        children: [%{definition_id: leaf, slot: 1, anchor: {0, 0, 0}, orientation: 0}],
        movable_joints: [j]
      })

    {:ok, id} = World.publish_prefab(c.w, actor, bytes, "door")
    {:ok, b} = World.place_prefab(c.w, id, {48, 8, 64}, 0)
    %{w: c.w, actor: actor, b: b, clock: clock}
  end
end
