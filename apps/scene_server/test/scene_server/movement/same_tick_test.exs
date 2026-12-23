Code.require_file("body_case.exs", __DIR__)

defmodule SceneServer.Movement.SameTickTest do
  @moduledoc "只测试：Player 时间线回调与真实 NIF。窗口未就绪时保留队尾，版本按共同基线恢复。"
  use SceneServer.Movement.BodyCase, async: true
  alias MmoContracts.Voxel
  alias SceneServer.Movement.CollisionUpdates
  alias SceneServer.Native.VoximMovement, as: Native

  @tag :slice4
  test "私有 FIFO 同拍交付两笔，原生句柄及交接历史逐版本隔离", %{body_store: store} do
    s = healthy_player(store)
    base = s.updates

    deltas =
      for n <- 1..2 do
        cells =
          for _z <- 0..15,
              y <- 0..15,
              _x <- 0..15,
              into: <<>>,
              do: <<if(y == 0, do: 1, else: 0)>>

        c = %Voxel.ChunkOccupancy{
          coord: {n, 0, 0},
          origin_m: {16.0 * n, 0.0, 0.0},
          cells: cells,
          n: 16,
          scale_m: 1.0
        }

        %Voxel.CanonicalDelta{
          transaction_seq: n,
          chunks: [c],
          transaction: %{seq: n, entries: [], coarse: []}
        }
      end

    marker = {:marker, :stream_window, :pending}
    queued = Enum.reduce(deltas ++ [marker], base, &CollisionUpdates.enqueue(&2, &1, 0))
    s = %{s | private_timeline: true, updates: queued}
    assert {:noreply, next} = Player.handle_info({:timeline, 11, 2, 3, [], []}, s)
    assert :queue.to_list(next.updates.queue) == [{marker, 0}]

    for {n, r} <- [{1, 2}, {2, 3}] do
      assert_receive {:reliable, _, :voxel, %Voxel.CollisionApplied{} = applied}

      assert {applied.transaction_seq, applied.collision_revision, applied.apply_tick} ==
               {n, r, 11}
    end

    cp = CollisionUpdates.export_checkpoint(next.updates, 11)
    assert {:ok, restored} = CollisionUpdates.import_checkpoint(base, cp)
    events = for d <- deltas, do: {nil, d.transaction_seq, d.transaction_seq + 1, d.chunks, d}

    published =
      CollisionUpdates.ingest_publication(
        base,
        11,
        2,
        3,
        Enum.take(next.updates.revisions, 2),
        events
      )

    for u <- [next.updates, published, restored] do
      assert [{11, 3, both}, {11, 2, first} | _] =
               CollisionUpdates.retire_before(u, 11).revisions

      assert {^both, 3} = CollisionUpdates.at_tick(u, 11)

      spawn_at = fn world, x ->
        Native.find_spawn(world, s.config.profile_tuple, {x, 5.0, 3.0}, -1.0)
      end

      assert {:ok, _} = spawn_at.(first, 19.0)
      assert :not_found = spawn_at.(first, 35.0)
      assert {:ok, _} = spawn_at.(both, 19.0)
      assert {:ok, _} = spawn_at.(both, 35.0)
    end
  end

  @tag :fix4
  test "刚上船时轨迹起于步前甲板座位", %{body_store: store} do
    s = healthy_player(store)
    s = %{s | simulation_tick: 10, slots: %{s.slots | processed_input_seq: 10}}
    seat = {14.4, 2.9, 3.5}
    stop = {14.5, 2.9, 3.5}
    {:noreply, s} = Player.handle_info({:vehicle_pose, 11, seat, stop, {6.0, 0.0, 0.0}, 1}, s)
    {:noreply, n} = Player.handle_info({:timeline, 11, 0, 1, [], []}, s)
    assert [{a, _, ^seat, ^stop}] = n.trajectory
    assert n.valid_from_us == a
  end
end
