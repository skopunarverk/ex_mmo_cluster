defmodule SceneServer.Mob.SpeciesCatalogTest do
  use ExUnit.Case, async: false
  alias SceneServer.Mob.{Runtime, Species}
  @moduletag :t0

  @bite %{
    "windup_ms" => 120,
    "recovery_ms" => 200,
    "cooldown_ms" => 700,
    "energy_j" => 280,
    "impulse_ns" => 0,
    "contact_kind" => "sharp",
    "range_m" => 1.7,
    "aim_max_deg" => 60
  }
  @spider %{
    "extends" => "wolf",
    "name" => "洞穴毒蛛",
    "radius_m" => 0.32,
    "height_m" => 0.70,
    "move_speed_mps" => 4,
    "attacks" => %{"melee_attack" => @bite}
  }

  @tag :taxonomy
  test "原型继承分类，词条先于显式字段" do
    assert {:ok, catalog} =
             Species.parse_catalog(%{
               "ice_wolf" => %{
                 "extends" => "wolf",
                 "traits" => ~w(frost_pelt mana_core),
                 "metabolic_w" => 99
               }
             })

    s = catalog["ice_wolf"]
    assert s.taxonomy == catalog.wolf.taxonomy
    assert s.insulation_m2_k_per_w == 0.24 * 1.4 * 1.25
    assert s.metabolic_w == 99.0
    assert s.heat_fear_k == 420.0
  end

  @tag :review
  test "半高不能小于半径，原型覆盖后同样生效" do
    assert {:ok, _} = Species.parse_catalog(%{"wolf" => %{"radius_m" => 0.5}})
    assert {:error, {"wolf", _}} = Species.parse_catalog(%{"wolf" => %{"radius_m" => 0.51}})

    assert {:error, {"flat", _}} =
             Species.parse_catalog(%{"flat" => %{"extends" => "wolf", "height_m" => 0.8}})
  end

  @tag :review
  test "名称按 UTF-8 字节数限制，拒绝无效编码" do
    limit = String.duplicate("蛛", 85)
    assert {:ok, _} = Species.parse_catalog(%{"wolf" => %{"name" => limit}})

    for bad <- [limit <> "a", <<255>>, "  "] do
      assert {:error, {"wolf", _}} = Species.parse_catalog(%{"wolf" => %{"name" => bad}})
    end
  end

  @tag :review
  test "内置字符串在两种查询入口一致" do
    assert Species.fetch("wolf") == Species.fetch(Species.all(), :wolf)
    assert Species.fetch!("wolf") == Species.fetch!(Species.all(), "wolf")
  end

  test "同包覆盖内置与继承互不干扰，完整条目不依赖原型" do
    full =
      Species.fetch!(:deer)
      |> Map.from_struct()
      |> Map.delete(:id)
      |> Jason.encode!()
      |> Jason.decode!()

    assert {:ok, catalog} =
             Species.parse_catalog(%{
               "wolf" => %{"mass_kg" => 88},
               "cave_spider" => @spider,
               "fawn" => full
             })

    assert Species.fetch!(catalog, "fawn") == %{Species.fetch!(:deer) | id: "fawn"}
    assert {:ok, %{id: :wolf, mass_kg: 88.0}} = Species.fetch(catalog, "wolf")
    assert Species.fetch!(catalog, :wolf).mass_kg == 88

    assert %{
             id: "cave_spider",
             name: "洞穴毒蛛",
             mass_kg: 45.0,
             radius_m: 0.32,
             height_m: 0.70,
             move_speed_mps: 4.0,
             attacks: attacks
           } = Species.fetch!(catalog, "cave_spider")

    assert [:melee_attack] == Map.keys(attacks)
    assert %{contact_kind: :sharp, energy_j: 280.0} = attacks.melee_attack
    assert Species.fetch!(:wolf).mass_kg == 45

    assert {:error, {"fawn", _}} =
             Species.parse_catalog(%{"fawn" => Map.drop(full, ["heat_fear_k", "taxonomy"])})
  end

  test "非法字段、未知原型及动作逐项拒收整包" do
    for key <- ["Upper", "two words", "wolf\n", String.duplicate("a", 33)] do
      assert {:error, {^key, _}} = Species.parse_catalog(%{key => @spider})
    end

    for {key, value} <- [
          {"extends", "missing"},
          {"typo", 1},
          {"name", " "},
          {"radius_m", -1},
          {"height_m", Integer.pow(10, 400)},
          {"toughness_j", 0},
          {"hit_zones", "bad"},
          {"intelligence", "bad"},
          {"temperament", "bad"},
          {"vision_half_angle_deg", 181},
          {"cowardice", 2},
          {"heat_fear_k", 0},
          {"unreachable_timeout_ms", 0},
          {"flee_life_threshold", 101},
          {"attacks", %{"bite" => @bite}},
          {"attacks", %{"charge" => Map.delete(@bite, "range_m")}},
          {"attacks", %{"charge" => %{@bite | "windup_ms" => -1}}},
          {"attacks", %{"charge" => %{@bite | "contact_kind" => "bad"}}}
        ] do
      assert {:error, {"bad", _}} =
               Species.parse_catalog(%{"wolf" => %{}, "bad" => Map.put(@spider, key, value)})
    end
  end

  test "批量字符串 ID 不增加原子数" do
    raw = Map.new(1..500, &{"spider_#{&1}", @spider})
    assert {:ok, _} = Species.parse_catalog(%{"warm" => @spider})
    count = :erlang.system_info(:atom_count)
    {:ok, catalog} = Species.parse_catalog(raw)
    assert :erlang.system_info(:atom_count) == count
    assert map_size(catalog) == 504
  end

  @tag :review
  test "巨熊脚点跨格仍能检索，更新生效且不能删除活体物种" do
    {:ok, catalog} = Species.parse_catalog(%{"bear" => %{"extends" => "boar", "height_m" => 4}})
    assert Species.max_half_height(catalog) == 2

    {:ok, runtime} =
      Runtime.start(%{
        scene_id: 2,
        scene_epoch: 1,
        combat_scope: nil,
        world_api: __MODULE__,
        world_ref: self(),
        mob_env: %{},
        sovereignty_enabled: false
      })

    assert {:error, :invalid_species_catalog} = Runtime.put_species(runtime, %{"bear" => @spider})
    assert :ok = Runtime.put_species(runtime, catalog)

    territory = %{
      id: :cave,
      species_id: "bear",
      anchor: {1, 31, 1},
      radius_m: 0,
      max_alive: 1,
      respawn_delay_ms: 1000,
      pack_id: nil
    }

    assert :ok = Runtime.put_territory(runtime, territory)
    assert {:error, {:species_in_use, "bear"}} = Runtime.put_species(runtime, Species.all())
    assert :ok = Runtime.remove_territory(runtime, :cave)
    assert {:ok, 1} = Runtime.spawn(runtime, "bear", {1.0, 31.5, 1.0}, [])
    assert {:error, _} = Runtime.put_species(runtime, Species.all())

    assert {:ok, [%{profile: %{half_height: 2.0}}]} =
             Runtime.hit_contexts_in_range(runtime, {1, 33.5, 1}, 0.1)

    # 脚点低于 32 m 分界，顶部与小球相切。侧面同样靠近中心但不相交。
    assert {:ok, [%{player: {:mob, ^runtime, 1}}]} =
             Runtime.hit_contexts_in_range(runtime, {1, 35.625, 1}, 0.125)

    assert {:ok, []} = Runtime.hit_contexts_in_range(runtime, {2.5, 33.5, 1}, 0.125)

    {:ok, taller} = Species.parse_catalog(%{"bear" => %{"extends" => "boar", "height_m" => 6}})
    assert :ok = Runtime.put_species(runtime, taller)

    assert {:ok, [%{profile: %{half_height: 3.0}}]} =
             Runtime.hit_contexts_in_range(runtime, {1, 34.5, 1}, 0.1)

    GenServer.stop(runtime)
  end

  def protection_holder(_, _), do: {:ok, nil}
  @tag :skill
  test "自定义招式整表替换，内置键保留默认原型" do
    parse = fn attacks -> Species.parse_catalog(%{"wolf" => %{"attacks" => attacks}}) end

    for n <- [0, 2, 3, 4] do
      keys = Enum.take(~w(tail_sweep claw_swipe wing_pounce fire_breath), n)
      assert {:ok, cat} = parse.(Map.new(keys, &{&1, Map.put(@bite, "pattern", "melee")}))
      assert map_size(cat.wolf.attacks) == n

      for k <- keys,
          do: assert(%{anim_key: ^k, heat_j: +0.0, pattern: :melee} = cat.wolf.attacks[k])
    end

    for {key, pattern} <- [
          melee_attack: :melee,
          charge: :gap_closer,
          pounce: :gap_closer,
          ranged_cast: :ranged,
          interrupt_cast: :interrupt
        ] do
      name = Atom.to_string(key)
      assert {:ok, cat} = parse.(%{name => @bite})
      assert %{anim_key: ^name, pattern: ^pattern} = cat.wolf.attacks[key]
    end

    spec = Map.merge(@bite, %{"pattern" => "ranged", "anim_key" => "龙息", "heat_j" => 45000})
    assert {:ok, cat} = parse.(%{"fire_breath" => spec})
    assert %{pattern: :ranged, anim_key: "龙息", heat_j: 45000.0} = cat.wolf.attacks["fire_breath"]

    for name <- ["X", "1a", "a-b", "a\n", String.duplicate("a", 33)],
        do: assert({:error, _} = parse.(%{name => spec}))

    for {key, bad} <- [
          {"pattern", "unknown"},
          {"anim_key", ""},
          {"anim_key", 7},
          {"anim_key", <<255>>},
          {"anim_key", String.duplicate("火", 22)},
          {"heat_j", -1},
          {"heat_j", Integer.pow(10, 400)},
          {"windup_ms", 60001},
          {"recovery_ms", 60001}
        ] do
      assert {:error, _} = parse.(%{"fire_breath" => Map.put(spec, key, bad)})
    end

    many = Map.new(1..500, &{"custom_skill_#{&1}", spec})
    count = :erlang.system_info(:atom_count)
    assert {:ok, _} = parse.(many)
    assert :erlang.system_info(:atom_count) == count
  end

  @tag :skill_review
  test "技能数值上限可用，越界及内嵌 NUL 拒收" do
    limits = %{
      "energy_j" => 1.0e7,
      "impulse_ns" => 1.0e6,
      "heat_j" => 1.0e8,
      "range_m" => 200.0,
      "windup_ms" => 60_000,
      "recovery_ms" => 60_000,
      "cooldown_ms" => 60_000
    }

    parse = fn spec -> Species.parse_catalog(%{"wolf" => %{"attacks" => %{"pounce" => spec}}}) end
    assert {:ok, _} = parse.(Map.merge(@bite, limits))

    invalid = [
      {"anim_key", <<"cast", 0, "x">>},
      {"impulse_ns", 1.0e155},
      {"heat_j", 1.0e308} | Enum.map(limits, fn {k, v} -> {k, v + 1} end)
    ]

    assert [] ==
             Enum.filter(invalid, fn {key, v} ->
               match?({:ok, _}, parse.(Map.put(@bite, key, v)))
             end)
  end
end
