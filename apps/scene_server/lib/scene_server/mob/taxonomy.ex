defmodule SceneServer.Mob.Taxonomy do
  @moduledoc """
  物种加载期的六级分类与正交特质。第七级为 Species 的物种 ID。
  分类键规范化为固定原子，分类值、特质名和自定义物种 ID 保持字符串。
  """
  @ranks ~w(kingdom phylum class order family genus)a
  @wolf_reach 2.3
  @boar_reach 2.2
  @caster_reach 2.0
  @rush 10.5
  @cast 18.0

  @patterns %{
    melee_attack: :melee,
    charge: :gap_closer,
    pounce: :gap_closer,
    ranged_cast: :ranged,
    interrupt_cast: :interrupt
  }

  @doc "内置动作键及其省略原型时的默认值。"
  def patterns, do: @patterns

  @catalog %{
    kingdom: %{
      "animalia" => %{heat_fear_k: 380.0, stagger_trauma_delta: 0.20},
      "draconia" => %{heat_fear_k: nil, stagger_trauma_delta: 0.25, toughness_j: 1850.0},
      "ooze" => %{heat_fear_k: 350.0, stagger_trauma_delta: 0.35},
      "elementalia" => %{heat_fear_k: nil, stagger_trauma_delta: nil},
      "plantae" => %{heat_fear_k: 340.0, stagger_trauma_delta: 0.3, move_speed_mps: 1.5}
    },
    phylum: %{
      "chordata_quadruped" => %{hit_zones: :whole, step_height_m: 1.0},
      "chordata_biped" => %{hit_zones: :humanoid, step_height_m: 1.0},
      "chordata_winged" => %{hit_zones: :whole, step_height_m: 1.8},
      "gelatinosa" => %{hit_zones: :whole, step_height_m: 0.6},
      "arthropoda" => %{hit_zones: :whole, step_height_m: 1.2},
      "litho_construct" => %{hit_zones: :whole, step_height_m: 0.8}
    },
    class: %{
      "mammalia" => %{
        target_core_k: 311.5,
        skin_heat_cap_j_k: 12_000.0,
        core_heat_cap_j_k: 180_000.0,
        core_skin_conductance_w_k: 26.0,
        insulation_m2_k_per_w: 0.18,
        surface_area_m2: 1.6,
        metabolic_w: 115.0
      },
      "arcane_mortal" => %{
        target_core_k: 310.0,
        skin_heat_cap_j_k: 14_000.0,
        core_heat_cap_j_k: 210_000.0,
        core_skin_conductance_w_k: 30.0,
        insulation_m2_k_per_w: 0.155,
        surface_area_m2: 1.85,
        metabolic_w: 110.0
      },
      "draconida" => %{
        target_core_k: 315.0,
        skin_heat_cap_j_k: 32000.0,
        core_heat_cap_j_k: 520_000.0,
        core_skin_conductance_w_k: 44.0,
        insulation_m2_k_per_w: 0.32,
        surface_area_m2: 4.2,
        metabolic_w: 260.0
      },
      "myxomycetida" => %{
        target_core_k: 295.0,
        skin_heat_cap_j_k: 9000.0,
        core_heat_cap_j_k: 90000.0,
        core_skin_conductance_w_k: 16.0,
        insulation_m2_k_per_w: 0.26,
        surface_area_m2: 1.1,
        metabolic_w: 45.0
      },
      "arachnida" => %{
        target_core_k: 299.0,
        skin_heat_cap_j_k: 6000.0,
        core_heat_cap_j_k: 64000.0,
        core_skin_conductance_w_k: 14.0,
        insulation_m2_k_per_w: 0.12,
        surface_area_m2: 0.85,
        metabolic_w: 38.0
      },
      "crystal_golem" => %{
        target_core_k: 295.0,
        skin_heat_cap_j_k: 42000.0,
        core_heat_cap_j_k: 650_000.0,
        core_skin_conductance_w_k: 58.0,
        insulation_m2_k_per_w: 0.1,
        surface_area_m2: 3.0,
        metabolic_w: 12.0,
        heat_fear_k: nil
      }
    },
    order: %{
      "herbivora" => %{temperament: :timid, cowardice: 0.90, flee_life_threshold: 85},
      "carnivora" => %{temperament: :aggressive, cowardice: 0.45, flee_life_threshold: 25},
      "omnivora" => %{temperament: :territorial, cowardice: 0.20, flee_life_threshold: 15},
      "mana_feeder" => %{temperament: :territorial, cowardice: 0.30, flee_life_threshold: 20},
      "apex_drake" => %{
        temperament: :territorial,
        cowardice: 0.05,
        flee_life_threshold: 10,
        vision_range_m: 32.0,
        leash_radius_m: 46.0
      },
      "arcanist_order" => %{
        temperament: :aggressive,
        cowardice: 0.35,
        flee_life_threshold: 20,
        preferred_range_m: 12.0,
        max_attack_range_m: @cast
      }
    },
    family: %{
      "cervidae" => %{intelligence: :low, assist_radius_m: 0.0, attacks: %{}},
      "suidae" => %{intelligence: :low, assist_radius_m: 8.0},
      "canidae" => %{intelligence: :medium, assist_radius_m: 16.0},
      "slimidae" => %{intelligence: :low, assist_radius_m: 6.0},
      "draconidae" => %{intelligence: :high, assist_radius_m: 12.0},
      "ruin_coven" => %{intelligence: :high, assist_radius_m: 18.0},
      "araneidae" => %{intelligence: :medium, assist_radius_m: 10.0}
    },
    genus: %{
      "cervus" => %{
        radius_m: 0.45,
        height_m: 1.5,
        mass_kg: 65.0,
        move_speed_mps: 6.5,
        toughness_j: 420.0,
        vision_range_m: 20.0,
        vision_half_angle_deg: 75.0,
        hearing_range_m: 26.0,
        melee_range_m: 1.8,
        preferred_range_m: 18.0,
        max_attack_range_m: 1.8,
        leash_radius_m: 36.0,
        leash_grace_ms: 4_000,
        unreachable_timeout_ms: 3_000,
        attacks: %{}
      },
      "sus" => %{
        radius_m: 0.55,
        height_m: 1.1,
        mass_kg: 110.0,
        move_speed_mps: 5.4,
        toughness_j: 900.0,
        vision_range_m: 15.0,
        vision_half_angle_deg: 55.0,
        hearing_range_m: 14.0,
        melee_range_m: @boar_reach,
        preferred_range_m: 1.8,
        max_attack_range_m: @rush,
        leash_radius_m: 26.0,
        leash_grace_ms: 5_000,
        unreachable_timeout_ms: 4_500,
        attacks: %{
          "thorn_stomp" => %{
            pattern: :melee,
            anim_key: "thorn_stomp",
            heat_j: 0.0,
            windup_ms: 550,
            recovery_ms: 650,
            cooldown_ms: 3500,
            energy_j: 780.0,
            impulse_ns: 95.0,
            contact_kind: :blunt,
            range_m: 2.8,
            aim_max_deg: 180
          },
          charge: %{
            pattern: @patterns.charge,
            anim_key: "charge",
            heat_j: 0.0,
            windup_ms: 600,
            recovery_ms: 900,
            cooldown_ms: 4000,
            energy_j: 1100.0,
            impulse_ns: 160.0,
            contact_kind: :blunt,
            range_m: @rush,
            aim_max_deg: 20
          },
          melee_attack: %{
            pattern: @patterns.melee_attack,
            anim_key: "attack",
            heat_j: 0.0,
            windup_ms: 400,
            recovery_ms: 500,
            cooldown_ms: 1200,
            energy_j: 500.0,
            impulse_ns: 25.0,
            contact_kind: :blunt,
            range_m: @boar_reach,
            aim_max_deg: 60
          }
        }
      },
      "canis" => %{
        radius_m: 0.42,
        height_m: 1.0,
        mass_kg: 45.0,
        move_speed_mps: 6.2,
        toughness_j: 600.0,
        vision_range_m: 22.0,
        vision_half_angle_deg: 60.0,
        hearing_range_m: 22.0,
        melee_range_m: @wolf_reach,
        preferred_range_m: 2.0,
        max_attack_range_m: @rush,
        leash_radius_m: 34.0,
        leash_grace_ms: 6_000,
        unreachable_timeout_ms: 5_500,
        attacks: %{
          melee_attack: %{
            pattern: @patterns.melee_attack,
            anim_key: "attack",
            heat_j: 0.0,
            windup_ms: 300,
            recovery_ms: 400,
            cooldown_ms: 1000,
            energy_j: 350.0,
            impulse_ns: 0.0,
            contact_kind: :sharp,
            range_m: @wolf_reach,
            aim_max_deg: 55
          },
          pounce: %{
            pattern: @patterns.pounce,
            anim_key: "attack",
            heat_j: 0.0,
            windup_ms: 500,
            recovery_ms: 700,
            cooldown_ms: 3200,
            energy_j: 550.0,
            impulse_ns: 48.0,
            contact_kind: :sharp,
            range_m: @rush,
            aim_max_deg: 25
          }
        }
      },
      "gideon_mage" => %{
        radius_m: 0.4,
        height_m: 1.8,
        mass_kg: 72.0,
        move_speed_mps: 4.8,
        toughness_j: 680.0,
        vision_range_m: 28.0,
        vision_half_angle_deg: 65.0,
        hearing_range_m: 20.0,
        melee_range_m: @caster_reach,
        preferred_range_m: 12.0,
        max_attack_range_m: @cast,
        leash_radius_m: 40.0,
        leash_grace_ms: 8_000,
        unreachable_timeout_ms: 7_500,
        attacks: %{
          interrupt_cast: %{
            pattern: @patterns.interrupt_cast,
            anim_key: "cast",
            heat_j: 0.0,
            windup_ms: 200,
            recovery_ms: 400,
            cooldown_ms: 3000,
            energy_j: 400.0,
            impulse_ns: 20.0,
            contact_kind: :blunt,
            range_m: @cast,
            aim_max_deg: 20
          },
          ranged_cast: %{
            pattern: @patterns.ranged_cast,
            anim_key: "cast",
            heat_j: 0.0,
            windup_ms: 700,
            recovery_ms: 500,
            cooldown_ms: 2000,
            energy_j: 600.0,
            impulse_ns: 0.0,
            contact_kind: :blunt,
            range_m: @cast,
            aim_max_deg: 15
          },
          melee_attack: %{
            pattern: @patterns.melee_attack,
            anim_key: "attack",
            heat_j: 0.0,
            windup_ms: 300,
            recovery_ms: 400,
            cooldown_ms: 1000,
            energy_j: 380.0,
            impulse_ns: 0.0,
            contact_kind: :blunt,
            range_m: @caster_reach,
            aim_max_deg: 55
          }
        }
      },
      "gelas" => %{
        radius_m: 0.42,
        height_m: 0.84,
        mass_kg: 38.0,
        move_speed_mps: 3.6,
        toughness_j: 460.0,
        vision_range_m: 14.0,
        vision_half_angle_deg: 90.0,
        hearing_range_m: 12.0,
        melee_range_m: 1.8,
        preferred_range_m: 5.5,
        max_attack_range_m: 8.5,
        leash_radius_m: 24.0,
        leash_grace_ms: 4500,
        unreachable_timeout_ms: 4000,
        stagger_trauma_delta: 0.35,
        attacks: %{
          "gel_bump" => %{
            pattern: :melee,
            anim_key: "gel_bump",
            heat_j: 0.0,
            windup_ms: 450,
            recovery_ms: 600,
            cooldown_ms: 1400,
            energy_j: 260.0,
            impulse_ns: 0.0,
            contact_kind: :blunt,
            range_m: 1.8,
            aim_max_deg: 60
          },
          "spring_pounce" => %{
            pattern: :gap_closer,
            anim_key: "spring_pounce",
            heat_j: 0.0,
            windup_ms: 700,
            recovery_ms: 900,
            cooldown_ms: 4200,
            energy_j: 420.0,
            impulse_ns: 30.0,
            contact_kind: :blunt,
            range_m: 7.5,
            aim_max_deg: 25
          },
          "aqua_spit" => %{
            pattern: :ranged,
            anim_key: "aqua_spit",
            heat_j: 0.0,
            windup_ms: 550,
            recovery_ms: 500,
            cooldown_ms: 2600,
            energy_j: 320.0,
            impulse_ns: 20.0,
            contact_kind: :blunt,
            range_m: 8.5,
            aim_max_deg: 28
          }
        }
      },
      "draco" => %{
        radius_m: 0.72,
        height_m: 1.85,
        mass_kg: 260.0,
        move_speed_mps: 6.0,
        toughness_j: 1850.0,
        vision_range_m: 32.0,
        vision_half_angle_deg: 70.0,
        hearing_range_m: 26.0,
        melee_range_m: 2.8,
        preferred_range_m: 9.0,
        max_attack_range_m: @cast,
        leash_radius_m: 46.0,
        leash_grace_ms: 8000,
        unreachable_timeout_ms: 7500,
        stagger_trauma_delta: 0.25,
        attacks: %{
          "claw_swipe" => %{
            pattern: :melee,
            anim_key: "claw_swipe",
            heat_j: 0.0,
            windup_ms: 400,
            recovery_ms: 550,
            cooldown_ms: 1200,
            energy_j: 620.0,
            impulse_ns: 0.0,
            contact_kind: :sharp,
            range_m: 2.8,
            aim_max_deg: 60
          },
          "wing_pounce" => %{
            pattern: :gap_closer,
            anim_key: "wing_pounce",
            heat_j: 0.0,
            windup_ms: 650,
            recovery_ms: 900,
            cooldown_ms: 4500,
            energy_j: 850.0,
            impulse_ns: 120.0,
            contact_kind: :blunt,
            range_m: @rush,
            aim_max_deg: 25
          },
          "fire_breath" => %{
            pattern: :ranged,
            anim_key: "attack_breath",
            heat_j: 45_000.0,
            windup_ms: 900,
            recovery_ms: 650,
            cooldown_ms: 3200,
            energy_j: 720.0,
            impulse_ns: 0.0,
            contact_kind: :blunt,
            range_m: @cast,
            aim_max_deg: 18
          }
        }
      },
      "aran" => %{
        radius_m: 0.32,
        height_m: 0.70,
        mass_kg: 24.0,
        move_speed_mps: 5.2,
        toughness_j: 380.0,
        vision_range_m: 18.0,
        vision_half_angle_deg: 80.0,
        hearing_range_m: 16.0,
        melee_range_m: 1.7,
        preferred_range_m: 1.5,
        max_attack_range_m: 8.0,
        leash_radius_m: 28.0,
        leash_grace_ms: 5000,
        unreachable_timeout_ms: 4500,
        attacks: %{
          melee_attack: %{
            pattern: @patterns.melee_attack,
            anim_key: "attack",
            heat_j: 0.0,
            windup_ms: 120,
            recovery_ms: 200,
            cooldown_ms: 700,
            energy_j: 280.0,
            impulse_ns: 0.0,
            contact_kind: :sharp,
            range_m: 1.7,
            aim_max_deg: 60
          },
          pounce: %{
            pattern: @patterns.pounce,
            anim_key: "attack",
            heat_j: 0.0,
            windup_ms: 400,
            recovery_ms: 600,
            cooldown_ms: 3200,
            energy_j: 380.0,
            impulse_ns: 24.0,
            contact_kind: :sharp,
            range_m: 8.0,
            aim_max_deg: 25
          }
        }
      }
    },
    traits: %{
      "thorny_crest" => [toughness_j: {:scale, 1.15}],
      "mana_core" => [insulation_m2_k_per_w: {:scale, 1.25}, heat_fear_k: {:min, 420.0}],
      "fire_born" => [heat_fear_k: nil, skin_heat_cap_j_k: {:scale, 1.35}],
      "frost_pelt" => [insulation_m2_k_per_w: {:scale, 1.4}, metabolic_w: {:scale, 0.9}],
      "elastic_body" => [stagger_trauma_delta: 0.45],
      "dragon_scales" => [toughness_j: {:scale, 1.25}, heat_fear_k: nil],
      "nocturnal_stalker" => [vision_range_m: {:scale, 1.2}, hearing_range_m: {:scale, 1.15}],
      "timid_spirit" => [temperament: :timid, cowardice: {:min, 0.85}]
    }
  }

  @doc "返回固定合成顺序，种由目录键确定。"
  def ranks, do: @ranks

  @doc "返回各级属性和特质修饰规则。"
  def catalog, do: @catalog

  @doc "按级序展开分类并应用有序特质，返回带规范元数据的属性。"
  def compose(taxonomy, traits) when is_map(taxonomy) do
    with {:ok, ranks} <- normalize(taxonomy) do
      values =
        Enum.reduce(@ranks, %{taxonomy: ranks}, fn rank, acc ->
          case Map.fetch(ranks, rank) do
            {:ok, name} -> Map.merge(acc, @catalog[rank][name])
            :error -> acc
          end
        end)

      apply_traits(values, traits)
    end
  end

  def compose(_, _), do: {:error, :invalid_taxonomy}

  defp normalize(taxonomy) do
    Enum.reduce_while(taxonomy, {:ok, %{}}, fn {key, name}, {:ok, acc} ->
      rank = Enum.find(@ranks, &(key in [&1, Atom.to_string(&1)]))

      cond do
        is_nil(rank) -> {:halt, {:error, {:unknown_rank, key}}}
        Map.has_key?(acc, rank) -> {:halt, {:error, {:duplicate_rank, rank}}}
        not Map.has_key?(@catalog[rank], name) -> {:halt, {:error, {:unknown_taxon, rank, name}}}
        true -> {:cont, {:ok, Map.put(acc, rank, name)}}
      end
    end)
  end

  @doc "对分类或只读原型的已知属性应用特质，缺少的数值由种级字段补齐。"
  def apply_traits(values, traits) when is_list(traits) do
    Enum.reduce_while(traits, {:ok, Map.put_new(values, :traits, [])}, fn name, {:ok, acc} ->
      case Map.fetch(@catalog.traits, name) do
        :error ->
          {:halt, {:error, {:unknown_trait, name}}}

        {:ok, rules} ->
          if name in acc.traits do
            {:halt, {:error, {:duplicate_trait, name}}}
          else
            next = Enum.reduce(rules, acc, &modify/2)
            {:cont, {:ok, %{next | traits: acc.traits ++ [name]}}}
          end
      end
    end)
  end

  def apply_traits(_, _), do: {:error, :invalid_traits}

  defp modify({field, {op, n}}, values) do
    case values[field] do
      nil -> values
      v when op == :scale -> Map.put(values, field, v * n)
      v when op == :min -> Map.put(values, field, max(v, n))
    end
  end

  defp modify({field, v}, values), do: Map.put(values, field, v)

  @doc "仅按目判断捕食关系，缺少生态位时返回 false。"
  def ecologically_predatory?(%{taxonomy: %{order: predator}}, %{taxonomy: %{order: "herbivora"}}),
      do: predator in ["carnivora", "apex_drake"]

  def ecologically_predatory?(_, _), do: false
end
