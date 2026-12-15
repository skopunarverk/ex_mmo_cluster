defmodule SceneServer.Mob.TacticsTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.Field

  defp scene(kind, positions) do
    Enum.reduce(positions, Field.new(), fn pos, f ->
      {:ok, next, _} =
        Field.spawn(f, kind, pos,
          yaw: 0.0,
          now_ms: 0,
          protected_fn: fn _ -> false end,
          pack_id: :group
        )

      next
    end)
  end

  defp strike(f, id, j) do
    {:ok, next, _} =
      Field.apply_effect(
        f,
        id,
        %{
          life_generation: 1,
          effect_id: id,
          source_pos: {0, 0, 0},
          source_key: {1, 1, 1},
          kind: :impact,
          part: :torso,
          contact_kind: :blunt,
          impact_j: j
        },
        0
      )

    next
  end

  defp advance(f, pos, casting, reachable, now) do
    env = %{
      air_k: 293.15,
      wind_mps: 1,
      visibility: 1,
      heat_sources: [],
      occluded_fn: fn _, _ -> false end,
      grid_fn: fn {_, y, _} -> if reachable, do: if(y < 0, do: :solid, else: :open) end,
      max_nodes: 512,
      revision: 1
    }

    p = %{key: {1, 1, 1}, pos: pos, noise_level: 0, hostile?: true, casting?: casting}
    {next, _} = Field.step(f, [p], env, now, 0.1)
    next
  end

  defp view(f, id) do
    {:ok, m} = Field.observe_mob(f, id)
    m
  end

  test "远程可视时压制高台不移动，施法前摇优先打断，贴近可达时拉开" do
    f = scene(:arcanist, [{8, 0, 0}]) |> strike(1, 30)
    high = advance(f, {0, 6, 0}, false, false, 100)

    assert %{action: :ranged_cast, pos: pos, unreachable_ms: 0, last_combat_contact_ms: 0} =
             view(high, 1)

    assert pos == {8, 0, 0}
    assert view(advance(high, {0, 6, 0}, true, false, 200), 1).action == :ranged_cast
    cast = advance(f, {0, 6, 0}, true, false, 200)
    assert view(cast, 1).action == :interrupt_cast
    distant = advance(f, {-12, 6, 0}, false, false, 100)
    pending = advance(distant, {6, 0, 0}, false, true, 300)

    assert %{
             action: :hold_position,
             nav_status: {:unavailable, :throttled},
             unreachable_ms: 100.0
           } =
             view(pending, 1)

    near = advance(pending, {6, 0, 0}, false, true, 600)
    assert view(near, 1).action == :kite_back
    assert elem(view(near, 1).pos, 0) > 8
  end

  test "同群损失一半时已负伤的狼溃逃，同群未损失时同等伤势仍作战" do
    f = scene(:wolf, [{2, 0, 0}, {0, 0, 2}]) |> strike(1, 270)
    assert view(advance(f, {0, 0, 0}, false, true, 100), 1).state == :combat
    loss = f |> strike(2, 900) |> advance({0, 0, 0}, false, true, 100)
    assert view(loss, 1).action == :flee_threat
  end

  test "七只近战同帧只有六个互斥槽位，未获槽者无证，射程内停留不刷新接触" do
    f = scene(:wolf, for(i <- 1..7, do: {i / 4, 0, 0}))
    f = Enum.reduce(1..7, f, fn id, acc -> strike(acc, id, 10) end)
    next = advance(f, {0, 0, 0}, false, true, 100)
    views = Enum.map(1..7, &view(next, &1))
    assert Enum.sort(Enum.map(views, & &1.slot_index)) == [0, 1, 2, 3, 4, 5, nil]
    refute Enum.find(views, &is_nil(&1.slot_index)).has_attack_token?
    assert Enum.all?(views, &(&1.last_combat_contact_ms == 0))
  end
end
