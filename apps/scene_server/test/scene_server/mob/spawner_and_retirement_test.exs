defmodule SceneServer.Mob.SpawnerAndRetirementTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.{Field, Spawner}
  @moduletag :t0
  @specimen %{
    id: :hill,
    species_id: :wolf,
    anchor: {5, 1, 2},
    radius_m: 4,
    max_alive: 2,
    respawn_delay_ms: 500,
    pack_id: :grey
  }
  @dawn MmoContracts.WorldTime.params().epoch_us
  @kill %{
    effect_id: :fatal,
    life_generation: 1,
    kind: :impact,
    impact_j: 10_000,
    contact_kind: :blunt,
    part: :torso
  }

  defp finish_kill(f, id, now) do
    {:ok, f, _} = Field.apply_effect(f, id, @kill, now)
    {:ok, f, _} = Field.apply_effect(f, id, %{@kill | effect_id: :fatal_2}, now)
    f
  end

  defp fill(f, now, us \\ @dawn, check \\ fn _ -> false end),
    do: Spawner.step(f, now, us, check, 1)

  defp tick(f, now) do
    env = %{
      air_k: 293.15,
      wind_mps: 0,
      visibility: 1,
      heat_sources: [],
      occluded_fn: fn _, _ -> false end,
      grid_fn: fn _ -> :open end,
      max_nodes: 1,
      revision: 1
    }

    Field.step(f, [], env, now, 0.1)
  end

  test "跨午夜时段、保护查询有界、配额和死亡冷却各自生效" do
    {:ok, f} = Spawner.put(Field.new(), Map.put(@specimen, :active_hours, {18, 6}))
    assert {^f, []} = fill(f, 0)
    night = @dawn + 2_100_000_000

    {f, [{:mob_spawn_skipped, :hill, :protected_area}]} =
      fill(f, 0, night, fn _ ->
        send(self(), :checked)
        true
      end)

    assert map_size(f.mobs) == 0
    for _ <- 1..4, do: assert_received(:checked)
    refute_received :checked
    assert {^f, []} = fill(f, 499, night)
    {f, [{:mob_spawn, 1}]} = fill(f, 500, night)
    {f, [{:mob_spawn, 2}]} = fill(f, 1000, night)
    assert {^f, []} = fill(f, 1600, night)
    f = finish_kill(f, 1, 1700)
    assert {^f, []} = fill(f, 2199, night)
    {f, [{:mob_spawn, 3}]} = fill(f, 2200, night)
    assert f.packs.grey == {2, 1}
    assert {:ok, _} = Spawner.remove(f, :hill)
  end

  test "200 轮到期清空群落和回执，旧编号不能命中新生命" do
    {:ok, f} =
      Spawner.put(Field.new(scene_id: 2, corpse_retain_ms: 200), %{@specimen | max_alive: 1})

    Enum.reduce(1..200, f, fn id, f ->
      now = id * 500
      {f, [{:mob_spawn, ^id}]} = fill(f, now)
      f = finish_kill(f, id, now)
      assert {:duplicate, ^f, _} = Field.apply_effect(f, id, @kill, now)
      {f, []} = tick(f, now + 199)
      assert f.mobs[id].died_at_ms == now
      {f, [{:mob_retired, ^id, eid}]} = tick(f, now + 200)
      assert eid == 0x8000000200000000 + id
      assert f.mobs == %{} and f.packs == %{} and f.grid == %{}
      assert f.next_id == id + 1
      assert {:error, :not_found} = Field.apply_effect(f, id, @kill, now + 201)
      f
    end)
  end
end
