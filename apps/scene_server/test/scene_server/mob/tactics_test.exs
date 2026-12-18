defmodule SceneServer.Mob.TacticsTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.{Field, Species}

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
    {next, _} = step(f, pos, casting, reachable, now)
    next
  end

  defp step(f, pos, casting, reachable, now) do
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
    Field.step(f, [p], env, now, 0.1)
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
    # 灰狼 E50=1200：1050 J 压至约 56 生命（<=60 且 >28）；对 2 号狼两击击杀使其群落损失过半。
    f = scene(:wolf, [{2, 0, 0}, {0, 0, 2}]) |> strike(1, 1050)
    assert view(advance(f, {0, 0, 0}, false, true, 100), 1).state == :combat

    {:ok, mid, _} =
      Field.apply_effect(
        f,
        2,
        %{
          life_generation: 1,
          effect_id: :kill_1,
          source_pos: {0, 0, 0},
          source_key: {1, 1, 1},
          kind: :impact,
          part: :torso,
          contact_kind: :blunt,
          impact_j: 10_000
        },
        0
      )

    {:ok, killed, _} =
      Field.apply_effect(
        mid,
        2,
        %{
          life_generation: 1,
          effect_id: :kill_2,
          source_pos: {0, 0, 0},
          source_key: {1, 1, 1},
          kind: :impact,
          part: :torso,
          contact_kind: :blunt,
          impact_j: 10_000
        },
        0
      )

    loss = advance(killed, {0, 0, 0}, false, true, 100)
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

  @tag :skill
  test "自定义招式按原型、距离与目标施法选招" do
    attacks =
      for {id, prototype, pattern} <- [
            {"tail_sweep", :melee_attack, "melee"},
            {"dash", :charge, "gap_closer"},
            {"fire_breath", :ranged_cast, "ranged"},
            {"silence", :interrupt_cast, "interrupt"}
          ],
          into: %{} do
        base = if prototype == :charge, do: :boar, else: :arcanist

        spec =
          SceneServer.Mob.Species.fetch!(base).attacks[prototype]
          |> Jason.encode!()
          |> Jason.decode!()

        {id, Map.put(spec, "pattern", pattern)}
      end

    # 继承原型不应把自定义技能的射程截到原物种视距。
    attacks = put_in(attacks, ["fire_breath", "range_m"], 25)

    assert {:ok, catalog} =
             SceneServer.Mob.Species.parse_catalog(%{"wolf" => %{"attacks" => attacks}})

    {:ok, f, _} = Field.put_species(scene(:wolf, [{0, 0, 0}]), catalog)
    f = strike(f, 1, 30)

    for {d, casting, expected} <- [
          {1, false, "tail_sweep"},
          {4, false, "dash"},
          {24, false, "fire_breath"},
          {4, true, "silence"}
        ] do
      assert view(advance(f, {d, 0, 0}, casting, true, 100), 1).action == expected
    end
  end

  defp install(f, species, skills) do
    {:ok, cat} = Species.parse_catalog(%{Atom.to_string(species) => %{"attacks" => skills}})
    {:ok, f, []} = Field.put_species(f, cat)
    f
  end

  defp skill(species, id) do
    Species.fetch!(species).attacks[id] |> Jason.encode!() |> Jason.decode!()
  end

  @tag :skill_review
  test "同名热更只影响下一次攻击，当前释放、动画和时限使用前摇时的整份规格" do
    f = scene(:wolf, [{1, 0, 0}]) |> strike(1, 30) |> advance({0, 0, 0}, false, true, 100)
    old = Species.fetch!(:wolf).attacks.melee_attack

    new =
      Map.merge(skill(:wolf, :melee_attack), %{
        "anim_key" => "new",
        "heat_j" => 5000,
        "energy_j" => 10,
        "range_m" => 0.1,
        "cooldown_ms" => 7000,
        "recovery_ms" => 5000
      })

    f = install(f, :wolf, %{"melee_attack" => new})
    {f, events} = step(f, {0, 0, 0}, false, true, 400)

    assert [{:mob_attack_release, 1, 1, spec, _, _, _}] =
             Enum.filter(events, &(elem(&1, 0) == :mob_attack_release))

    assert spec == Map.put(old, :name, :melee_attack)
    assert {:mob_action_cue, 1, 1, 2, old.anim_key, 2, old.recovery_ms} in events
    assert view(f, 1).attack.due_ms == 400 + old.recovery_ms
    assert view(f, 1).cooldowns == %{melee_attack: 400 + old.cooldown_ms}
    {_, events} = step(f, {1, 0, 0}, false, true, 1400)
    assert {:mob_action_cue, 1, 1, 3, "new", 1, old.windup_ms} in events
  end

  @tag :skill_review
  test "轮换招式只保留目录中仍存在的冷却，空表清空" do
    spec = skill(:wolf, :melee_attack)
    f = scene(:wolf, [{1, 0, 0}]) |> strike(1, 30) |> install(:wolf, %{"bite" => spec})
    f = f |> advance({0, 0, 0}, false, true, 100) |> advance({0, 0, 0}, false, true, 400)
    assert view(f, 1).cooldowns == %{"bite" => 1400}
    f = install(f, :wolf, %{"bite" => spec, "kick" => spec})
    assert view(f, 1).cooldowns == %{"bite" => 1400}
    assert view(install(f, :wolf, %{}), 1).cooldowns == %{}
  end

  for {kind, base, reach} <- [
        {:wolf, :melee_attack, 1.5},
        {:arcanist, :ranged_cast, 8.0},
        {:arcanist, :ranged_cast, 5.0},
        {:arcanist, :ranged_cast, 3.0}
      ] do
    @tag :skill_review
    test "#{kind} 仅有 #{reach} m 短射程招式能走入射程并释放" do
      spec = Map.put(skill(unquote(kind), unquote(base)), "range_m", unquote(reach))

      f =
        scene(unquote(kind), [{10, 0, 0}])
        |> strike(1, 30)
        |> install(unquote(kind), %{"short" => spec})

      result =
        Enum.reduce_while(1..100, f, fn i, field ->
          {next, events} = step(field, {0, 0, 0}, false, true, i * 100)

          case Enum.find(events, &(elem(&1, 0) == :mob_attack_release)) do
            nil ->
              {:cont, next}

            {:mob_attack_release, 1, 1, %{name: "short"}, _, pos, _} ->
              {:halt, {:released, SceneServer.Mob.Geometry.distance(pos, {0, 0, 0})}}
          end
        end)

      assert match?({:released, _}, result), "百步内未释放"
      assert elem(result, 1) <= unquote(reach)
    end
  end
end
