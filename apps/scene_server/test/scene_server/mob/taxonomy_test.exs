defmodule SceneServer.Mob.TaxonomyTest do
  use ExUnit.Case, async: false
  alias SceneServer.Mob.{Body, Field, Taxonomy, Species, Territories}
  @moduletag :t0
  @moduletag :taxonomy
  @file_path Path.expand("../../../../../deploy/mobs/qinglan/territories.json", __DIR__)

  defp resting_catalog do
    pack = Territories.load_file!(@file_path) |> Territories.species_catalog()

    samples =
      Map.new(Taxonomy.catalog().class, fn {name, _} ->
        {name, %{"name" => name, "taxonomy" => %{pack.deer.taxonomy | class: name}}}
      end)

    {:ok, catalog} = Species.parse_catalog(samples, pack)
    catalog
  end

  @tag :thermal_review
  test "六纲与青岚六种在常温无火空场 200 步后均能休眠" do
    env = %{
      air_k: 293.15,
      wind_mps: 0.0,
      heat_sources: [],
      visibility: 1.0,
      occluded_fn: fn _, _ -> false end,
      grid_fn: fn {_, y, _} -> if y < 0, do: :solid, else: :open end,
      max_nodes: 512,
      revision: 1
    }

    # 新生个体默认休眠，先由视野背后的静默观察者唤醒一拍。
    observer = %{
      key: {1, 1, 1},
      pos: {-10, 0, 0},
      hostile?: false,
      casting?: false,
      noise_level: 0
    }

    catalog = resting_catalog()

    for {id, s} <- catalog do
      {:ok, f, 1} =
        Field.spawn(Field.new(species_catalog: catalog), id, {0, 0, 0},
          protected_fn: fn _ -> false end,
          yaw: 0,
          now_ms: 0
        )

      {awake, _} = Field.step(f, [observer], env, 100, 0.1)
      assert {:ok, %{lod: :active}} = Field.observe_mob(awake, 1)

      f =
        Enum.reduce(2..201, awake, fn step, f ->
          elem(Field.step(f, [], env, step * 100, 0.1), 0)
        end)

      assert {:ok,
              %{
                species_id: ^id,
                state: :dormant,
                lod: :dormant,
                life: 100,
                burn_dose: +0.0,
                frost_dose: +0.0
              }} = Field.observe_mob(f, 1)

      refute Body.exposed?(f.mobs[1].body, s)
    end
  end

  @tag :thermal_review
  test "持续换热 48 小时仍满血，无烧冻伤或暴露" do
    # 绕开休眠停算和自然修复，避免短窗口或剂量恢复掩盖缓慢失温。
    env = %{air_k: 293.15, wind_mps: 0.0, external_heat_w: 0.0, natural_heal?: false}

    for {id, s} <- resting_catalog() do
      b =
        Enum.reduce(1..17_280, Body.new(s), fn _, b ->
          next = Body.step_thermo(b, s, 10.0, env)
          assert Body.lethal_level(next, s) == 1.0, to_string(id)
          next
        end)

      assert b.burn_dose == 0.0 and b.frost_dose == 0.0
      refute Body.exposed?(b, s)
    end
  end

  test "内置四种新增六级元数据，旧字段的确定性二进制摘要不变" do
    legacy =
      Map.new(Species.all(), fn {id, s} ->
        assert map_size(s.taxonomy) == 6
        assert s.traits == []

        # 只剥离 §19/§20 新增技能键与扩展字段，旧键及全部旧数值仍由原摘要校验。
        attacks =
          s.attacks
          |> Map.delete("thorn_stomp")
          |> Map.new(fn {name, spec} ->
            {name, Map.drop(spec, [:anim_key, :pattern, :heat_j])}
          end)

        {id, Map.drop(%{s | attacks: attacks}, [:taxonomy, :traits])}
      end)

    # §17.3 改动前 Species.all() 的 OTP 29 确定性外部项。
    bytes = :erlang.term_to_binary(legacy, [:deterministic])

    assert Base.encode16(:crypto.hash(:sha256, bytes)) ==
             "36628F95A356D1F6E9C68B2DADFFB5FED83ED635A556CCB9F1750A803D1B4796"
  end

  test "青岚按分类和词条展开两种生物，捕食只看目" do
    catalog = Territories.load_file!(@file_path) |> Territories.species_catalog()
    s = Species.fetch!(catalog, "azure_slime")
    d = Species.fetch!(catalog, "ember_drake")

    assert %Species{
             name: "苍蓝史莱姆",
             radius_m: 0.42,
             height_m: 0.84,
             step_height_m: 0.6,
             intelligence: :low,
             temperament: :territorial,
             heat_fear_k: 420.0,
             stagger_trauma_delta: 0.45,
             target_core_k: 295.0,
             skin_heat_cap_j_k: 9000.0,
             core_heat_cap_j_k: 90000.0,
             insulation_m2_k_per_w: 0.325,
             metabolic_w: 45.0
           } = s

    assert %{
             "gel_bump" => %{
               pattern: :melee,
               anim_key: "gel_bump",
               energy_j: 260.0,
               contact_kind: :blunt
             },
             "spring_pounce" => %{
               pattern: :gap_closer,
               anim_key: "spring_pounce",
               energy_j: 420.0,
               impulse_ns: 30.0
             },
             "aqua_spit" => %{
               pattern: :ranged,
               anim_key: "aqua_spit",
               energy_j: 320.0,
               range_m: 8.5
             }
           } = s.attacks

    assert %{
             "thorn_stomp" => %{
               pattern: :melee,
               anim_key: "thorn_stomp",
               energy_j: 780.0,
               impulse_ns: 95.0,
               aim_max_deg: 180
             },
             charge: %{pattern: :gap_closer, anim_key: "charge"},
             melee_attack: %{pattern: :melee, anim_key: "attack"}
           } = catalog.boar.attacks

    assert %Species{
             name: "绯翼幼龙",
             radius_m: 0.72,
             height_m: 1.85,
             step_height_m: 1.8,
             intelligence: :high,
             heat_fear_k: nil,
             toughness_j: 2312.5,
             target_core_k: 315.0,
             skin_heat_cap_j_k: 43200.0,
             core_heat_cap_j_k: 520_000.0,
             metabolic_w: 260.0
           } = d

    assert %{
             "claw_swipe" => %{
               pattern: :melee,
               anim_key: "claw_swipe",
               energy_j: 620.0,
               contact_kind: :sharp
             },
             "wing_pounce" => %{
               pattern: :gap_closer,
               anim_key: "wing_pounce",
               energy_j: 850.0,
               impulse_ns: 120.0
             },
             "fire_breath" => %{
               pattern: :ranged,
               anim_key: "attack_breath",
               heat_j: 45000.0,
               energy_j: 720.0,
               range_m: 18.0
             }
           } = d.attacks

    assert Taxonomy.ecologically_predatory?(catalog.wolf, catalog.deer)
    assert Taxonomy.ecologically_predatory?(d, catalog.deer)
    refute Taxonomy.ecologically_predatory?(catalog.deer, catalog.wolf)
    refute Taxonomy.ecologically_predatory?(s, catalog.deer)
    refute Taxonomy.ecologically_predatory?(%{catalog.wolf | taxonomy: %{}}, catalog.deer)
  end

  test "部分层级按固定顺序合成，词条保留声明顺序" do
    assert Taxonomy.ranks() == [:kingdom, :phylum, :class, :order, :family, :genus]
    assert map_size(Taxonomy.catalog().traits) == 8
    traits = ~w(frost_pelt thorny_crest nocturnal_stalker timid_spirit)

    assert {:ok, v} =
             Taxonomy.compose(
               %{"genus" => "aran", "class" => "arachnida", "order" => "carnivora"},
               traits
             )

    assert {:ok, %{heat_fear_k: nil, stagger_trauma_delta: nil}} =
             Taxonomy.compose(%{kingdom: "elementalia"}, ["mana_core"])

    assert v.traits == traits
    assert v.taxonomy.genus == "aran"
    assert v.toughness_j == 380.0 * 1.15
    assert v.vision_range_m == Taxonomy.catalog().genus["aran"].vision_range_m * 1.2
    assert v.metabolic_w == Taxonomy.catalog().class["arachnida"].metabolic_w * 0.9
    assert v.temperament == :timid and v.cowardice == 0.85
  end

  test "非法层级、词条、冲突原型和扁胶囊拒收，动态输入不建原子" do
    reject = fn name ->
      assert {:error, {:unknown_rank, ^name}} = Taxonomy.compose(%{name => "ooze"}, [])
      assert {:error, {:unknown_taxon, :class, ^name}} = Taxonomy.compose(%{"class" => name}, [])
      assert {:error, {:unknown_trait, ^name}} = Taxonomy.compose(%{}, [name])
    end

    for {attrs, reason} <- [
          {%{"taxonomy" => nil}, :invalid_taxonomy},
          {%{"traits" => "mana_core"}, :invalid_traits},
          {%{"traits" => ~w(mana_core mana_core)}, {:duplicate_trait, "mana_core"}},
          {%{"extends" => "wolf", "taxonomy" => %{"class" => "mammalia"}},
           :conflicting_species_sources}
        ] do
      assert {:error, {"wolf", ^reason}} = Species.parse_catalog(%{"wolf" => attrs})
    end

    reject.("warm")
    count = :erlang.system_info(:atom_count)
    for i <- 1..300, do: reject.("alien_#{i}")
    assert :erlang.system_info(:atom_count) == count

    assert {:error, {"wolf", :invalid_capsule}} =
             Species.parse_catalog(%{"wolf" => %{"traits" => ["fire_born"], "radius_m" => 0.51}})
  end
end
