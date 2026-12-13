Code.require_file("../../../voxel_region/bench/workshop_flight.exs", __DIR__)

defmodule SceneServer.Movement.WorkshopSupportTest do
  @moduledoc """
  只测试。把工作台实际算出的平移轨迹交给共享角色运动内核，平台由固定步驱动。
  工作台的 75 kg 是固定点载荷。M1 角色独立检验接触，功回执不再扣能或回灌轨迹。
  仅覆盖整块长方体、无旋转和无操作输入，不启动在线会话。
  """
  use ExUnit.Case, async: true
  @moduletag :t0

  alias MmoContracts.Voxel.{CanonicalSnapshot, SolidCollider}
  alias SceneServer.Movement.{Clock, CollisionUpdates, Scene}
  alias SceneServer.Native.VoximMovement, as: Physics
  alias VoxelRegion.{Damage, WorkshopFlight}
  alias VoxelRegion.Magic.CouplingProgram

  @epoch 1_700_000_000_000_000
  @clock %{mono_origin: nil, time_origin: @epoch}
  @floor %SolidCollider{seq: 501, n: 0, center_m: {16.0, -0.5, 16.0}, half_m: {16.0, 0.5, 16.0}}
  @deck 502
  # 静态触地沿法向推出。见 Rapier 0.35.3 的 KinematicCharacterController::default
  # 及共享内核 movement.rs 的 normal_nudge_factor。悬停随行没有这次落地碰撞。
  @contact_nudge_m 1.0e-4
  @properties "../../../voxel_region/test/fixtures/combustion/14e17c68527c0b54ef93faaef9a74f23e334a5b6128a48dea1282238d555b937.json"

  setup_all do
    config =
      Scene.load_config!(
        Path.expand("../../../../../Voxim/Docs/M1/fixtures/demo-config.json", __DIR__)
      )

    %{
      profile: config.profile,
      native: config.profile_tuple,
      properties: Damage.load(Path.expand(@properties, __DIR__)),
      catalog: CouplingProgram.catalog()
    }
  end

  test "带载木台从起飞到撤场落地，角色获得抬升功，移除平台后落在独立地面", ctx do
    request = %{
      "revision" => 1,
      "shutdown" => true,
      "passenger" => [1, 0, 1],
      "cells" => for(x <- 0..2, z <- 0..2, do: [x, 0, z, 19]),
      "mounts" => for(x <- [0, 2], z <- [0, 2], do: [x, 0, z, 10, 8, 2])
    }

    {:ok, flight} = WorkshopFlight.run(request, ctx.properties, ctx.catalog)
    assert flight.mass_kg == 6825 and flight.status == "landed"
    assert flight.active_units == 0 and flight.released_j > 0
    {steps, state, rest} = ride(flight, {1.5, 0.5, 1.5}, ctx)
    {rising, falling} = Enum.split(steps, 300)
    assert length(rising) == 300 and length(falling) > 1
    standing = 1.0 + ctx.profile.half_height + ctx.profile.skin
    assert List.last(rising).y > standing + 0.2
    [_, _, h_at_cut | _] = Enum.find(flight.frames, fn [t | _] -> t == 5.0 end)
    assert_in_delta List.last(rising).y, standing + h_at_cut - Enum.at(flight.center_m, 1), 1.0e-5

    for s <- rising do
      assert s.grounded == 1 and s.support == {@deck, 0}
      assert_in_delta s.y, standing + s.rise, 1.0e-5
      assert_in_delta s.x, 1.5, 1.0e-6
      assert_in_delta s.z, 1.5, 1.0e-6
    end

    # 上行功按每一段正位移累计，下降不产生负回执。
    work = Enum.sum_by(rising, & &1.work)
    lift = Enum.sum_by(rising, &max(&1.dy, 0.0))
    assert work > 0.0
    assert_in_delta work, ctx.profile.mass_kg * ctx.profile.gravity * lift, 1.0e-5
    assert Enum.sum_by(rising, & &1.deck_work) == work

    # 撤场后允许离地。只核对下降、未穿透甲板和停稳后的实际接触。
    assert List.last(falling).y < List.last(rising).y - 0.2

    for s <- falling do
      assert {s.grounded, s.support} in [{1, {@deck, 0}}, {0, {0, 0}}]
      assert s.y >= standing + s.rise - ctx.profile.skin
    end

    tick = length(steps)
    {standing_state, settled} = advance(rest, state, tick, 10, ctx)
    assert settled.grounded == 1 and settled.support == {@deck, 0}
    assert_in_delta settled.y, standing + @contact_nudge_m, 1.0e-5

    removed = CollisionUpdates.replace_window(rest, snapshot([]), tick + 10)
    {air, first} = advance(removed, standing_state, tick + 10, 5, ctx)
    assert first.grounded == 0 and first.support == {0, 0}
    assert first.y < settled.y
    {_, landed} = advance(removed, air, tick + 15, 40, ctx)
    assert landed.grounded == 1 and landed.support == {@floor.seq, 0}
    assert_in_delta landed.y, standing - 1.0 + @contact_nudge_m, 1.0e-5
    assert_in_delta settled.y - landed.y, 1.0, 1.0e-5

    IO.puts(
      Jason.encode!(%{
        event: "workshop_support",
        rise_m: List.last(rising).rise,
        work_j: work,
        descent_steps: length(falling),
        descent_air_steps: Enum.count(falling, &(&1.grounded == 0)),
        deck_y_m: settled.y,
        floor_y_m: landed.y
      })
    )
  end

  test "试验场边缘的单格从偏置支点获得水平分力，接触角色随格平移", ctx do
    # 只有 (14.5,-0.8,14.5) 在半径内，挂点位于格心，故合力向右向上且无力矩。
    request = %{
      "revision" => 1,
      "cells" => [[15, 0, 14, 19]],
      "mounts" => [[15, 0, 14, 10, 1, 2]]
    }

    {:ok, flight} = WorkshopFlight.run(request, ctx.properties, ctx.catalog)
    assert flight.status == "landed"
    {steps, _, _} = ride(flight, {0.5, 0.5, 0.5}, ctx)
    [_, x, _, z | _] = List.last(flight.frames)
    assert x > 15.6
    assert Enum.all?(steps, &(&1.grounded == 1 and &1.support == {@deck, 0}))
    assert_in_delta List.last(steps).x, x, 1.0e-4
    assert_in_delta List.last(steps).z, z, 1.0e-4

    IO.puts(
      Jason.encode!(%{
        event: "workshop_translation",
        steps: length(steps),
        deck_dx_m: x - 15.5,
        actor_dx_m: List.last(steps).x - 15.5
      })
    )
  end

  defp snapshot(deck) do
    %CanonicalSnapshot{
      content_version: 1,
      transaction_seq: 0,
      l0_min: {0, -1, 0},
      l0_max_exclusive: {1, 1, 1},
      regions: [],
      chunks: [],
      solids: [@floor | deck]
    }
  end

  defp deck(center, half), do: %SolidCollider{seq: @deck, n: 0, center_m: center, half_m: half}

  defp ride(flight, half, ctx) do
    [x, cy, z] = flight.center_m

    # 帧位置是带载质心。无旋转时，几何中心相对于质心的竖向偏移固定。
    frames =
      Enum.map(flight.frames, fn [t, px, py, pz, w, a, b, c, _] ->
        assert_in_delta abs(w), 1.0, 1.0e-10
        assert abs(a) + abs(b) + abs(c) < 1.0e-10
        {round(t * 1_000_000), {px, py + (0.5 - cy), pz}}
      end)

    [{0, start} | _] = frames
    {last, _} = List.last(frames)
    board = deck(start, half)

    updates =
      CollisionUpdates.new(Physics) |> CollisionUpdates.initialize_stream(snapshot([board]))

    assert {:ok, initial} = Physics.find_spawn(updates.world, ctx.native, {x, 4.0, z}, 0.0)
    # 50 Hz 轨迹线性插值到公共 60 Hz 时钟。末段止于实际触地时刻，
    # NIF 按运动窗口夹紧，不外推触地后的下落。
    ticks = 0..(ceil(last * 60 / 1_000_000) - 1)

    {steps, {pod, updates, _, finish}} =
      Enum.map_reduce(ticks, {initial, updates, frames, start}, fn tick, {pod, u, points, from} ->
        t0 = Clock.step_time_us(@clock, tick)
        t1 = min(Clock.step_time_us(@clock, tick + 1), @epoch + last)
        {to, points} = interpolate(points, t1 - @epoch)
        speed = scale(sub(to, from), 1_000_000 / (t1 - t0))

        moving = %{
          board
          | center_m: from,
            motion_kind: :linear,
            vel_mps: speed,
            t0_us: t0,
            t1_us: t1
        }

        u =
          u
          |> CollisionUpdates.replace_window(snapshot([moving]), tick)
          |> CollisionUpdates.retire_before(tick)

        {next, s} = advance(u, pod, tick, 1, ctx)

        {Map.merge(s, %{rise: elem(to, 1) - 0.5, dy: elem(to, 1) - elem(from, 1)}),
         {next, u, points, to}}
      end)

    rest = CollisionUpdates.replace_window(updates, snapshot([deck(finish, half)]), length(steps))
    {steps, pod, rest}
  end

  defp interpolate([_, {t, _} | _] = points, us) when us > t, do: interpolate(tl(points), us)

  defp interpolate([{t0, p0}, {t1, p1} | _] = points, us) do
    {x, y, z} = p0
    {dx, dy, dz} = scale(sub(p1, p0), (us - t0) / (t1 - t0))
    {{x + dx, y + dy, z + dz}, points}
  end

  defp sub({x, y, z}, {a, b, c}), do: {x - a, y - b, z - c}
  defp scale({x, y, z}, k), do: {x * k, y * k, z * k}

  defp advance(updates, pod, tick, count, ctx) do
    Enum.reduce(tick..(tick + count - 1), {pod, nil}, fn t, {state, _} ->
      {world, _} = CollisionUpdates.at_tick(updates, t)
      character = {6001, state, {0.0, 0.0, 0}, 1.0, 1.0, [], Clock.step_time_us(@clock, t)}
      [{6001, next, _contacts, energy}] = Physics.step_characters(world, ctx.native, [character])
      {{x, y, z}, _, grounded, _, _, _, _} = next
      {_, _, _, _, _, seq, n, work, _, _, works, _, _} = energy

      deck_work =
        for {@deck, 0, j} <- works, reduce: 0.0 do
          sum -> sum + j
        end

      {next,
       %{
         x: x,
         y: y,
         z: z,
         grounded: grounded,
         support: {seq, n},
         work: work,
         deck_work: deck_work
       }}
    end)
  end
end
