defmodule GateServer.Session.QuicDatagramPackingTest do
  @moduledoc """
  权威层单测（水平扩展 D5 / Slice 5）：
  1. `MmoContracts.Movement.Codec` 快照固定线长 SSOT（`snapshot_header_bytes/0` + `snapshot_record_bytes/0`）
     与真实二进制编码严格逐字节一致；
  2. `GateServer.Session.QuicConnection` 线性合包在相邻队列条目 `server_tick` 交错时仍可跨位合并同 tick
     记录至 MTU 上限（1200 B 最多 9 条 = 1114 B），不丢记录、保持包内 `entity_id` 严格升序，且 `OwnerAck`
     优先于快照出队。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias GateServer.Session.QuicConnection
  alias MmoContracts.{Movement, Session}

  defp id, do: %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

  defp record(entity_id) do
    %Movement.SnapshotRecord{
      entity_id: entity_id,
      entity_epoch: 1,
      interest_generation: 1,
      collision_revision: 1,
      state: %Session.State{
        position: {entity_id * 1.0, 500.0, 0.0},
        velocity: {1.0, 0.0, 0.0},
        grounded: 1,
        yaw: 0
      },
      life_generation: 1,
      body_status: 0
    }
  end

  test "Movement.Codec 快照固定线长常量与真实编码字节数逐条精确匹配" do
    header = Movement.Codec.snapshot_header_bytes()
    rec_size = Movement.Codec.snapshot_record_bytes()

    for k <- 1..12 do
      snap = %Movement.Snapshot{
        identity: id(),
        server_tick: 100,
        records: for(i <- 1..k, do: record(i))
      }

      {:ok, bytes} = Movement.Codec.encode(snap)
      assert IO.iodata_length(bytes) == header + rec_size * k
    end
  end

  test "交错 tick 快照按 MTU 线性合包为紧凑满载 DATAGRAM，不丢记录且 OwnerAck 优先" do
    me = self()

    send_dgram = fn _conn, bytes ->
      send(me, {:dgram, IO.iodata_to_binary(bytes)})
      {:ok, IO.iodata_length(bytes)}
    end

    {:ok, state} =
      QuicConnection.init(
        conn: :test_conn,
        listener: self(),
        hello: :unused,
        quicer_send_dgram: send_dgram
      )

    state = %{state | identity: id(), max_datagram: 1200, datagram_busy: true}

    # 刻意将 tick 100（10 条）与 tick 99（5 条）交错入队：旧实现遇不同 tick 即截断，会拆成 10+ 个小包；
    # 线性跨位同 tick 合包应合并为 3 个紧凑包（tick 100: 9条 + tick 99: 5条 + tick 100: 1条）。
    interleaved = [
      {100, 10},
      {99, 2},
      {100, 3},
      {99, 4},
      {100, 5},
      {99, 6},
      {100, 7},
      {99, 8},
      {100, 9},
      {99, 1},
      {100, 11},
      {100, 12},
      {100, 13},
      {100, 14},
      {100, 15}
    ]

    state =
      Enum.reduce(interleaved, state, fn {tick, eid}, acc ->
        snap = %Movement.Snapshot{identity: id(), server_tick: tick, records: [record(eid)]}
        {:noreply, next} = QuicConnection.handle_info({:mmo_datagram, id(), snap}, acc)
        next
      end)

    # 追加一条 OwnerAck，验证其优先于全部积压快照出队。
    ack = %Movement.OwnerAck{
      identity: id(),
      server_tick: 100,
      processed_input_seq: 42,
      collision_revision: 1,
      state: record(1).state,
      substituted_through_seq: 0,
      simulation_tick: 100
    }

    {:noreply, state} = QuicConnection.handle_info({:mmo_datagram, id(), ack}, state)

    # 模拟 QUIC dgram 发送槽逐个释放，收集全部发出的 DATAGRAM。
    sent = drain_dgrams(%{state | datagram_busy: false}, [])

    assert [%Movement.OwnerAck{processed_input_seq: 42} | snap_msgs] =
             Enum.map(sent, fn bytes ->
               assert byte_size(bytes) <= 1200
               {:ok, decoded} = Movement.Codec.decode(bytes)
               decoded
             end)

    # 15 条交错记录必须压成 3 个紧凑包（而非交错拆成的 10+ 包），且 15 个 entity_id 全量无遗漏、包内升序。
    assert length(snap_msgs) == 3

    for snap <- snap_msgs do
      ids = Enum.map(snap.records, & &1.entity_id)
      assert ids == Enum.sort(ids)
    end

    all_pairs =
      for snap <- snap_msgs, rec <- snap.records, do: {snap.server_tick, rec.entity_id}

    assert MapSet.new(all_pairs) == MapSet.new(interleaved)
    assert length(all_pairs) == 15
  end

  defp drain_dgrams(state, acc) do
    {:noreply, next} = QuicConnection.handle_info(:flush_datagrams, state)

    receive do
      {:dgram, bytes} ->
        drain_dgrams(%{next | datagram_busy: false}, [bytes | acc])
    after
      0 ->
        Enum.reverse(acc)
    end
  end
end
