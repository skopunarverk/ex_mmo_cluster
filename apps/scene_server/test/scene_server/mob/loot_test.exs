defmodule SceneServer.Mob.LootTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.{Field, Loot}
  @moduletag :t0
  @coin %{"min" => 0, "max" => 2, "chance" => 0.5}
  @ore %{"material_id" => 17, "min_units" => 1, "max_units" => 3, "chance" => 1.0}

  test "拒绝未知键、非法数值、重复材料" do
    for invalid <- [
          %{"other" => 1},
          %{"materials" => [@ore, @ore]},
          %{"materials" => [%{@ore | "material_id" => 0}]},
          %{"materials" => [%{@ore | "min_units" => 0}]},
          %{"currency" => Map.put(@coin, "extra", 1)}
        ] do
      assert {:error, _} = Loot.parse_table(invalid)
    end

    for {key, value} <- [{"chance", 0}, {"chance", 1.1}, {"min", -1}, {"min", 3}, {"max", 0}] do
      assert {:error, _} = Loot.parse_table(%{"currency" => Map.put(@coin, key, value)})
    end
  end

  test "同键重放不动进程随机状态，灵石必掉" do
    key = Loot.loot_key(1, 23, 4, 5)
    assert key == "mob_loot:1:23:4:5"
    table = Loot.defaults().arcanist
    before = :rand.export_seed()
    assert %{materials: %{91 => n}} = roll = Loot.roll(table, key)
    assert n > 0
    assert Loot.roll(table, key) == roll
    assert :rand.export_seed() == before
  end

  test "稀有度只在接纳时解析，按配置顺序分层" do
    rare = fn id ->
      Map.merge(@ore, %{"material_id" => id, "rarity" => "rare", "max_units" => 1})
    end

    assert {:error, _} = Loot.parse_table(%{materials: [Map.put(@ore, "rarity", "epic")]})
    {:ok, t} = Loot.parse_table(%{materials: [rare.(91), @ore, rare.(23)]})
    assert %{17 => _} = common = Loot.roll_common_materials(t, 1)
    assert map_size(common) == 1

    assert [%{material_id: 91, units: 1, rarity: :rare}, %{material_id: 23}] =
             Loot.roll_rare_items(t, 1)

    assert Loot.roll_currency(t, 1) == 0
  end

  test "余数与输入顺序无关，总额守恒" do
    for total <- [0, 2, 10] do
      shares = Loot.split_currency(total, [3, 1, 2], :kill)
      assert shares == Loot.split_currency(total, [1, 2, 3], :kill)
      assert map_size(shares) == 3
      amounts = Map.values(shares)
      assert Enum.sum(amounts) == total
      assert Enum.max(amounts) - Enum.min(amounts) <= 1
    end
  end

  defp field(species) do
    {:ok, f, 1} =
      Field.spawn(Field.new(loot_enabled: true), species, {0, 0, 0},
        protected_fn: fn _ -> false end,
        yaw: 0,
        now_ms: 0
      )

    f
  end

  defp apply_hit(f, cid, id, effect) do
    e = Map.merge(effect, %{life_generation: 1, effect_id: id})

    e =
      if cid,
        do: Map.merge(e, %{controller: :player, source_key: {cid, 1, 1}, source_pos: {50, 0, 0}}),
        else: e

    Field.apply_effect(f, 1, e, f.tick_count * 100)
  end

  defp impact(j), do: %{kind: :impact, part: :torso, impact_j: j, contact_kind: :blunt}

  test "多击累计胜过尾刀，同伤尾刀胜，重投不再结算" do
    for {hits, expected} <- [
          {[{8, 180}, {8, 180}, {9, 300}], 8},
          {[{8, 300}, {9, 300}], 9},
          {[{9, 240}, {8, 240}, {7, 120}], 8}
        ] do
      {dead, r} =
        Enum.reduce(Enum.with_index(hits), {field(:wolf), nil}, fn {{cid, j}, id}, {f, _} ->
          {:ok, next, r} = apply_hit(f, cid, id, impact(j))
          {next, r}
        end)

      assert [
               {:mob_died, 1, 1, :impact},
               {:mob_loot_eligible, 1, :wolf, nil, 1, ^expected, {0, 0, 0}, _}
             ] =
               r.events

      {cid, j} = List.last(hits)
      assert {:duplicate, _, %{events: []}} = apply_hit(dead, cid, length(hits) - 1, impact(j))
    end
  end

  @tag :loot_review
  test "同伤分包 47 + 243 + 10 J 不抢走 300 J 尾刀" do
    {:ok, f, _} = apply_hit(field(:wolf), 8, 1, impact(47))
    {:ok, f, _} = apply_hit(f, 8, 2, impact(243))
    {:ok, f, _} = apply_hit(f, 8, 3, impact(10))
    {:ok, _, r} = apply_hit(f, 9, 4, impact(300))

    assert [{:mob_died, 1, 1, :impact}, {:mob_loot_eligible, 1, :wolf, nil, 1, 9, _, _}] =
             r.events
  end

  @tag :loot_review
  test "短追一拍后原地脱战痊愈，随后环境火烧不发奖" do
    p = %{pos: {50, 0, 0}, key: {8, 1, 1}, hostile?: true, noise_level: 0, casting?: false}
    observer = %{p | pos: {-25, 0, 0}, key: {7, 1, 1}, hostile?: false}
    {:ok, f, _} = apply_hit(field(:boar), 8, 1, impact(30))
    {away, _} = step(f, [p], 1)
    assert {:ok, %{pos: {x, _, _}}} = Field.observe_mob(away, 1)
    assert_in_delta x, 0.54, 0.00001
    healed = Enum.reduce(2..17, away, fn i, acc -> elem(step(acc, [observer], i), 0) end)
    assert {:ok, %{life: 100, state: :idle, pos: {^x, _, _}}} = Field.observe_mob(healed, 1)
    {:ok, hot, _} = apply_hit(healed, nil, 2, %{kind: :heat, heat_j: 900_000})
    assert {_, [{:mob_died, 1, 1, :thermal}]} = step(hot, [], 18)
  end

  defp step(f, players, i) do
    env = %{
      air_k: 293.15,
      wind_mps: 1.0,
      visibility: 1.0,
      heat_sources: [],
      occluded_fn: fn _, _ -> false end,
      grid_fn: fn {_, y, _} -> if y < 0, do: :solid, else: :open end,
      max_nodes: 512,
      revision: 1
    }

    Field.step(f, players, env, i * 100, 0.1)
  end

  test "热死亡只给参与过加热的角色" do
    for cid <- [nil, 8] do
      {:ok, hot, _} = apply_hit(field(:wolf), cid, 1, %{kind: :heat, heat_j: 900_000})
      {_, [{:mob_died, 1, 1, :thermal} | rest]} = step(hot, [], 1)

      assert rest ==
               if(cid,
                 do: [{:mob_loot_eligible, 1, :wolf, nil, 1, cid, {0, 0, 0}, [cid]}],
                 else: []
               )
    end
  end

  test "留在巢点脱战并自然回满后不保留旧贡献" do
    observer = %{
      pos: {-25, 0, 0},
      key: {7, 1, 1},
      hostile?: false,
      noise_level: 0,
      casting?: false
    }

    {:ok, f, %{life_after: life}} = apply_hit(field(:boar), 8, 1, impact(30))
    assert life < 100
    healed = Enum.reduce(1..16, f, fn i, acc -> elem(step(acc, [observer], i), 0) end)
    assert {:ok, %{life: 100, state: :idle, pos: {0, 0, 0}}} = Field.observe_mob(healed, 1)

    assert {:ok, _, %{events: [{:mob_died, 1, 1, :impact}]}} =
             apply_hit(healed, nil, 2, impact(1000))
  end

  test "追击脱战归巢清空贡献，随后环境击杀不发奖" do
    p = %{pos: {50, 0, 0}, key: {8, 1, 1}, hostile?: true, noise_level: 0, casting?: false}
    {:ok, f, _} = apply_hit(field(:boar), 8, 1, impact(30))
    away = Enum.reduce(1..24, f, fn i, acc -> elem(step(acc, [p], i), 0) end)
    {back, _} = step(away, [], 25)
    assert {:ok, %{state: :evade}} = Field.observe_mob(back, 1)
    home = Enum.reduce(26..50, back, fn i, acc -> elem(step(acc, [], i), 0) end)
    assert {:ok, %{state: :dormant}} = Field.observe_mob(home, 1)

    assert {:ok, _, %{events: [{:mob_died, 1, 1, :impact}]}} =
             apply_hit(home, nil, 2, impact(1000))
  end
end
