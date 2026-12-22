defmodule SceneServer.Movement.AoiLodAndBudgetTest do
  @moduledoc """
  权威层单测（水平扩展 D5 / Slice 5）：百人同屏 AOI 距离/密度分级降频（Interest LOD）、
  静止抑制与状态突变穿透、带饥饿累加器的单观察者每帧实体预算调度。

  直接验证 `SceneServer.Movement.AOI` 在 100 人同屏 60 Hz 连续移动场景下：
  - 单观察者每 publish 拍（20 Hz）记录数严格封顶；
  - 近距维持高刷新率、中/远距分级降频且远端实体永不饿死；
  - 100 人同屏聚合 UDP 出站带宽压低至目标区间（≤ 45 Mbps，远低于原 260.3 Mbps）。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.{Movement, Session}
  alias SceneServer.Movement.AOI

  defp make_entity(id, {x, y, z}, vx, tick, opts \\ []) do
    %{
      identity: %Session.Identity{session_epoch: id, scene_id: 1, scene_epoch: 7},
      entity_id: id,
      entity_epoch: 1,
      kind: 0,
      life_generation: Keyword.get(opts, :life_generation, 1),
      body_status: Keyword.get(opts, :body_status, 0),
      simulation_tick: tick,
      collision_revision: Keyword.get(opts, :collision_revision, 1),
      state: %Session.State{
        position: {x, y, z},
        velocity: {vx, 0.0, 0.0},
        grounded: 1,
        yaw: 0
      }
    }
  end

  # 在出生广场（半径 ≤ 26 m）构造 100 名玩家：近距(≤8m) 10 人、中距(8..16m) 35 人、远距(16..26m) 55 人。
  defp square_entities(tick) do
    t = tick / 60.0

    for id <- 1..100 do
      {r, angle} =
        cond do
          id == 1 -> {0.0, 0.0}
          id <= 10 -> {2.0 + rem(id, 5) * 1.1, id * 0.7}
          id <= 45 -> {9.5 + rem(id, 6) * 1.0, id * 0.5}
          true -> {18.0 + rem(id, 7) * 1.1, id * 0.4}
        end

      # 每名玩家沿切向持续 5 m/s 小幅摆动，保持在对应距离环内但每帧都在真实移动。
      wobble = :math.sin(t * 3.0 + id) * 0.35
      x = r * :math.cos(angle) + wobble
      z = r * :math.sin(angle) + wobble
      make_entity(id, {x, 500.0, z}, 5.0 * :math.cos(t * 3.0 + id), tick)
    end
  end

  test "100 人同屏持续移动：每帧实体预算封顶、距离分级降频、远端零饿死且聚合带宽 ≤ 45 Mbps" do
    # 初始入场拍（tick 0）建立全部可见关系。
    {aoi, _enters, _init_snaps} = AOI.update(AOI.new(), square_entities(0), 0)

    # 连续跑 40 个 20 Hz 发布拍（模拟 2.0 秒 60 Hz 持续移动）。
    obs1 = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 7}

    {_aoi, max_records_per_obs_tick, obs1_counts, total_wire_bytes, total_dgrams} =
      Enum.reduce(1..40, {aoi, 0, %{}, 0, 0}, fn step,
                                                 {acc_aoi, max_rec, counts, bytes, dgrams} ->
        tick = step * 3
        {next_aoi, _life, snaps} = AOI.update(acc_aoi, square_entities(tick), tick)

        per_obs =
          Enum.reduce(snaps, %{}, fn s, m ->
            Map.update(m, s.identity, length(s.records), &(&1 + length(s.records)))
          end)

        step_max = per_obs |> Map.values() |> Enum.max(fn -> 0 end)

        obs1_records =
          snaps
          |> Enum.filter(&(&1.identity == obs1))
          |> Enum.flat_map(& &1.records)

        next_counts =
          Enum.reduce(obs1_records, counts, fn r, c ->
            Map.update(c, r.entity_id, 1, &(&1 + 1))
          end)

        # 按 MTU 1200 B 真实分包（每包最多 9 条 119 B 记录 = 1,114 B + 48 B QUIC/UDP/IP 开销）核算带宽。
        {step_bytes, step_dgrams} =
          Enum.reduce(snaps, {0, 0}, fn snap, {b_acc, d_acc} ->
            chunks = Enum.chunk_every(snap.records, 9)

            Enum.reduce(chunks, {b_acc, d_acc}, fn recs, {ba, da} ->
              {:ok, encoded} = Movement.Codec.encode(%{snap | records: recs})
              {ba + IO.iodata_length(encoded) + 48, da + 1}
            end)
          end)

        {next_aoi, max(max_rec, step_max), next_counts, bytes + step_bytes, dgrams + step_dgrams}
      end)

    # 1. 每名观察者单 publish 拍记录数严格封顶（默认预算 ≤ 18）。
    assert max_records_per_obs_tick <= 18

    # 2. 观察者 1 视角：近距(2..10) 刷新率 > 中距(11..45) > 远距(46..100)，且全部 99 名目标零饿死。
    near_avg = Enum.sum(for id <- 2..10, do: Map.get(obs1_counts, id, 0)) / 9
    mid_avg = Enum.sum(for id <- 11..45, do: Map.get(obs1_counts, id, 0)) / 35
    far_avg = Enum.sum(for id <- 46..100, do: Map.get(obs1_counts, id, 0)) / 55
    min_far = Enum.min(for id <- 46..100, do: Map.get(obs1_counts, id, 0))

    assert near_avg >= 30.0, "近距目标应保持接近 20 Hz，实际 2s 均值=#{near_avg}"

    assert near_avg > mid_avg and mid_avg > far_avg,
           "距离降频应严格单调: near=#{near_avg}, mid=#{mid_avg}, far=#{far_avg}"

    assert min_far >= 2, "远端实体 2 秒内不得饿死，实际最小下发次数=#{min_far}"

    # 3. 100 人聚合总 UDP TX（AOI 快照 + 100 人 60 Hz OwnerAck ~9.6 Mbps）必须 ≤ 45 Mbps。
    aoi_mbps = total_wire_bytes * 8.0 / 2.0 / 1_000_000.0
    owner_ack_mbps = 100 * 60 * 200 * 8.0 / 1_000_000.0
    total_mbps = aoi_mbps + owner_ack_mbps
    dgrams_per_obs_sec = total_dgrams / 100.0 / 2.0

    assert total_mbps <= 45.0,
           "100p 总 UDP TX 应 ≤ 45 Mbps，实际 total=#{Float.round(total_mbps, 2)} Mbps (aoi=#{Float.round(aoi_mbps, 2)}, dgrams/obs/s=#{Float.round(dgrams_per_obs_sec, 1)})"
  end

  test "最坏极端叠罗汉（100 人全员距离 < 2m 移动）：单拍封顶且饥饿累加器保证全员公平轮询零饿死" do
    stacked = fn tick ->
      t = tick / 60.0

      for id <- 1..100 do
        make_entity(id, {:math.sin(t + id) * 0.8, 500.0, :math.cos(t + id) * 0.8}, 4.0, tick)
      end
    end

    {aoi, _, _} = AOI.update(AOI.new(), stacked.(0), 0)
    obs1 = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 7}

    {_aoi, max_rec, counts} =
      Enum.reduce(1..40, {aoi, 0, %{}}, fn step, {acc_aoi, m, c} ->
        tick = step * 3
        {next_aoi, _, snaps} = AOI.update(acc_aoi, stacked.(tick), tick)
        recs = snaps |> Enum.filter(&(&1.identity == obs1)) |> Enum.flat_map(& &1.records)
        next_c = Enum.reduce(recs, c, fn r, acc -> Map.update(acc, r.entity_id, 1, &(&1 + 1)) end)
        {next_aoi, max(m, length(recs)), next_c}
      end)

    assert max_rec <= 18
    min_seen = Enum.min(for id <- 2..100, do: Map.get(counts, id, 0))
    assert min_seen >= 4, "100 人叠点 40 拍内每人至少应轮到 4 次更新，实际最小=#{min_seen}"
  end

  test "高密度静止实体按保活降频，移动启动或碰撞/生命态突变立即穿透下发" do
    # 30 人位于 20 m 内（高于 crowd 阈值），全员静止。
    base_entities = fn tick, overrides ->
      for id <- 1..30 do
        pos = if id == 1, do: {0.0, 500.0, 0.0}, else: {5.0 + rem(id, 15) * 1.0, 500.0, 0.0}
        override = Map.get(overrides, id, %{})

        make_entity(
          id,
          Map.get(override, :position, pos),
          Map.get(override, :vx, 0.0),
          tick,
          collision_revision: Map.get(override, :collision_revision, 1),
          body_status: Map.get(override, :body_status, 0)
        )
      end
    end

    {aoi, _, _} = AOI.update(AOI.new(), base_entities.(0, %{}), 0)
    obs1 = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 7}

    # 静止运行 20 拍（1.0 秒）：每名静止目标仅保活（≤ 3 次，远低于全频 20 次）。
    {aoi, counts} =
      Enum.reduce(1..20, {aoi, %{}}, fn step, {acc_aoi, c} ->
        tick = step * 3
        {next_aoi, _, snaps} = AOI.update(acc_aoi, base_entities.(tick, %{}), tick)
        recs = snaps |> Enum.filter(&(&1.identity == obs1)) |> Enum.flat_map(& &1.records)
        next_c = Enum.reduce(recs, c, fn r, acc -> Map.update(acc, r.entity_id, 1, &(&1 + 1)) end)
        {next_aoi, next_c}
      end)

    assert Map.get(counts, 25, 0) <= 3, "静止目标 1s 内应仅保活发送，实际=#{Map.get(counts, 25, 0)}"

    # 第 21 拍：25 开始移动、26 碰撞版号变化、27 倒地（body_status=1）→ 三者必须在当拍立即穿透下发！
    mutated =
      base_entities.(63, %{
        25 => %{position: {16.0, 500.0, 1.5}, vx: 6.0},
        26 => %{collision_revision: 2},
        27 => %{body_status: 1}
      })

    {_aoi, _, snaps} = AOI.update(aoi, mutated, 63)

    emitted_ids =
      snaps
      |> Enum.filter(&(&1.identity == obs1))
      |> Enum.flat_map(& &1.records)
      |> MapSet.new(& &1.entity_id)

    assert MapSet.member?(emitted_ids, 25)
    assert MapSet.member?(emitted_ids, 26)
    assert MapSet.member?(emitted_ids, 27)
  end
end
