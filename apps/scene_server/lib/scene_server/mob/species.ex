defmodule SceneServer.Mob.Species do
  @moduledoc """
  野怪物种配置目录（SSOT）。

  只定义物种的只读物理、生理、感官、智商与战术基线，不持有任何运行时实例状态。
  radius_m、height_m、step_height_m 为静态几何参数，用于工具胶囊与宏格寻路。
  客户端依据 `species_id` 查本地骨骼网格与动画蓝图（D1=1b），服务端只按本目录推进权威规则。
  """

  @type species_id :: :deer | :boar | :wolf | :arcanist | String.t()
  @type intelligence :: :low | :medium | :high
  @type temperament :: :timid | :territorial | :aggressive

  @enforce_keys [
    :id,
    :name,
    :hit_zones,
    :intelligence,
    :temperament,
    :radius_m,
    :height_m,
    :step_height_m,
    :mass_kg,
    :move_speed_mps,
    :target_core_k,
    :skin_heat_cap_j_k,
    :core_heat_cap_j_k,
    :core_skin_conductance_w_k,
    :insulation_m2_k_per_w,
    :surface_area_m2,
    :metabolic_w,
    :toughness_j,
    :vision_range_m,
    :vision_half_angle_deg,
    :hearing_range_m,
    :melee_range_m,
    :preferred_range_m,
    :max_attack_range_m,
    :leash_radius_m,
    :leash_grace_ms,
    :unreachable_timeout_ms,
    :assist_radius_m,
    :heat_fear_k,
    :flee_life_threshold,
    :cowardice,
    :attacks,
    :stagger_trauma_delta
  ]

  @fields @enforce_keys -- [:id]
  @attack_fields ~w(windup_ms recovery_ms cooldown_ms energy_j impulse_ns contact_kind range_m aim_max_deg)a
  @actions ~w(melee_attack charge pounce ranged_cast interrupt_cast)a
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          id: species_id(),
          name: String.t(),
          hit_zones: :whole | :humanoid,
          intelligence: intelligence(),
          temperament: temperament(),
          radius_m: float(),
          height_m: float(),
          step_height_m: float(),
          mass_kg: float(),
          move_speed_mps: float(),
          target_core_k: float(),
          skin_heat_cap_j_k: float(),
          core_heat_cap_j_k: float(),
          core_skin_conductance_w_k: float(),
          insulation_m2_k_per_w: float(),
          surface_area_m2: float(),
          metabolic_w: float(),
          toughness_j: float(),
          vision_range_m: float(),
          vision_half_angle_deg: float(),
          hearing_range_m: float(),
          melee_range_m: float(),
          preferred_range_m: float(),
          max_attack_range_m: float(),
          leash_radius_m: float(),
          leash_grace_ms: non_neg_integer(),
          unreachable_timeout_ms: non_neg_integer(),
          assist_radius_m: float(),
          heat_fear_k: float() | nil,
          flee_life_threshold: non_neg_integer(),
          cowardice: float(),
          attacks: %{atom() => map()},
          stagger_trauma_delta: float() | nil
        }

  @wolf_reach 2.3
  @boar_reach 2.2
  @caster_reach 2.0
  @rush 10.5
  @cast 18.0

  @doc "返回内置物种 ID 列表。"
  @spec ids() :: [species_id()]
  def ids, do: Map.keys(all())

  @doc "返回内置物种定义（BEAM 常量字面量，零运行时构造开销）。"
  @spec all() :: %{species_id() => t()}
  def all do
    %{
      deer: %__MODULE__{
        id: :deer,
        hit_zones: :whole,
        name: "荒原鹿",
        intelligence: :low,
        temperament: :timid,
        radius_m: 0.45,
        height_m: 1.5,
        step_height_m: 1.0,
        mass_kg: 65.0,
        move_speed_mps: 6.5,
        target_core_k: 311.5,
        skin_heat_cap_j_k: 12_000.0,
        core_heat_cap_j_k: 180_000.0,
        core_skin_conductance_w_k: 26.0,
        insulation_m2_k_per_w: 0.18,
        surface_area_m2: 1.6,
        metabolic_w: 115.0,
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
        assist_radius_m: 0.0,
        heat_fear_k: 350.0,
        flee_life_threshold: 100,
        cowardice: 0.95,
        stagger_trauma_delta: nil,
        attacks: %{}
      },
      boar: %__MODULE__{
        id: :boar,
        hit_zones: :whole,
        name: "荆棘野猪",
        intelligence: :low,
        temperament: :territorial,
        radius_m: 0.55,
        height_m: 1.1,
        step_height_m: 0.8,
        mass_kg: 110.0,
        move_speed_mps: 5.4,
        target_core_k: 311.8,
        skin_heat_cap_j_k: 18_000.0,
        core_heat_cap_j_k: 310_000.0,
        core_skin_conductance_w_k: 28.0,
        insulation_m2_k_per_w: 0.20,
        surface_area_m2: 1.8,
        metabolic_w: 150.0,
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
        assist_radius_m: 8.0,
        heat_fear_k: 430.0,
        flee_life_threshold: 15,
        cowardice: 0.15,
        stagger_trauma_delta: 0.30,
        attacks: %{
          charge: %{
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
      wolf: %__MODULE__{
        id: :wolf,
        hit_zones: :whole,
        name: "荒野灰狼",
        intelligence: :medium,
        temperament: :aggressive,
        radius_m: 0.42,
        height_m: 1.0,
        step_height_m: 1.2,
        mass_kg: 45.0,
        move_speed_mps: 6.2,
        target_core_k: 311.5,
        skin_heat_cap_j_k: 10_000.0,
        core_heat_cap_j_k: 135_000.0,
        core_skin_conductance_w_k: 24.0,
        insulation_m2_k_per_w: 0.24,
        surface_area_m2: 1.25,
        metabolic_w: 95.0,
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
        assist_radius_m: 16.0,
        heat_fear_k: 380.0,
        flee_life_threshold: 28,
        cowardice: 0.55,
        stagger_trauma_delta: 0.20,
        attacks: %{
          melee_attack: %{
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
      arcanist: %__MODULE__{
        id: :arcanist,
        hit_zones: :humanoid,
        name: "遗迹秘术师",
        intelligence: :high,
        temperament: :aggressive,
        radius_m: 0.4,
        height_m: 1.8,
        step_height_m: 1.0,
        mass_kg: 72.0,
        move_speed_mps: 4.8,
        target_core_k: 310.0,
        skin_heat_cap_j_k: 14_000.0,
        core_heat_cap_j_k: 210_000.0,
        core_skin_conductance_w_k: 30.0,
        insulation_m2_k_per_w: 0.155,
        surface_area_m2: 1.85,
        metabolic_w: 110.0,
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
        assist_radius_m: 18.0,
        heat_fear_k: 410.0,
        flee_life_threshold: 20,
        cowardice: 0.35,
        stagger_trauma_delta: 0.15,
        attacks: %{
          interrupt_cast: %{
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
      }
    }
  end

  @doc "按物种 ID 获取权威配置。"
  @spec fetch(species_id()) :: {:ok, t()} | {:error, :unknown_species}
  def fetch(species_id), do: fetch(all(), species_id)

  @doc "在场内目录查询物种，内置名统一为原子。"
  def fetch(catalog, id) do
    case Map.fetch(catalog, normalize(id)) do
      {:ok, spec} -> {:ok, spec}
      :error -> {:error, :unknown_species}
    end
  end

  @doc "按物种 ID 获取权威配置，不存在时抛出异常（仅用于已校验的内部链路）。"
  @spec fetch!(species_id()) :: t()
  def fetch!(species_id), do: fetch!(all(), species_id)

  @doc "从场内目录读取已接纳的物种。"
  def fetch!(catalog, id) do
    case catalog do
      %{^id => spec} -> spec
      _ -> Map.fetch!(catalog, normalize(id))
    end
  end

  defp normalize(name) when is_binary(name),
    do: Enum.find(ids(), name, &(Atom.to_string(&1) == name))

  defp normalize(id), do: id

  @doc "按当前目录计算网格脚点召回所需的最大半高。"
  def max_half_height(catalog) do
    Enum.reduce(catalog, 0.0, fn {_, spec}, h -> max(h, spec.height_m / 2) end)
  end

  @doc "接纳 JSON 物种定义。原型只读输入基线，招式整表替换。"
  def parse_catalog(raw, base \\ all())

  def parse_catalog(raw, base) when is_map(raw) do
    Enum.reduce_while(raw, {:ok, base}, fn {key, attrs}, {:ok, catalog} ->
      case parse_species(key, attrs, base) do
        {:ok, spec} -> {:cont, {:ok, Map.put(catalog, spec.id, spec)}}
        {:error, reason} -> {:halt, {:error, {key, reason}}}
      end
    end)
  end

  def parse_catalog(_, _), do: {:error, :invalid_species_catalog}

  defp parse_species(key, attrs, base) do
    cond do
      not is_binary(key) or not Regex.match?(~r/\A[a-z][a-z0-9_]{0,31}\z/, key) ->
        {:error, :invalid_species_id}

      not is_map(attrs) ->
        {:error, :invalid_species}

      true ->
        id = normalize(key)

        with {:ok, initial} <- prototype(Map.fetch(attrs, "extends"), id, base),
             {:ok, values} <- fields(Map.delete(attrs, "extends"), @fields, initial) do
          if values.height_m / 2 >= values.radius_m,
            do: {:ok, struct!(__MODULE__, Map.put(values, :id, id))},
            else: {:error, :invalid_capsule}
        end
    end
  end

  defp prototype(:error, id, base) do
    case Map.fetch(base, id) do
      {:ok, spec} -> {:ok, Map.from_struct(spec)}
      :error -> {:ok, %{}}
    end
  end

  defp prototype({:ok, name}, _, base) do
    with true <- is_binary(name),
         id when is_atom(id) <- normalize(name),
         {:ok, spec} <- Map.fetch(base, id) do
      {:ok, Map.from_struct(spec)}
    else
      _ -> {:error, {:invalid_prototype, name}}
    end
  end

  defp fields(raw, keys, initial) when is_map(raw) do
    with {:ok, values} <- parse_map(raw, keys, initial, &value/2) do
      case keys -- Map.keys(values) do
        [] -> {:ok, values}
        missing -> {:error, {:missing_fields, missing}}
      end
    end
  end

  defp fields(_, _, _), do: {:error, :expected_object}

  defp parse_map(raw, keys, initial, parse) do
    Enum.reduce_while(raw, {:ok, initial}, fn {name, v}, {:ok, acc} ->
      case Enum.find(keys, &(Atom.to_string(&1) == name)) do
        nil ->
          {:halt, {:error, {:unknown_key, name}}}

        key ->
          case parse.(key, v) do
            {:ok, result} -> {:cont, {:ok, Map.put(acc, key, result)}}
            {:error, reason} -> {:halt, {:error, {key, reason}}}
          end
      end
    end)
  end

  defp value(:attacks, raw) when is_map(raw),
    do: parse_map(raw, @actions, %{}, fn _, attrs -> fields(attrs, @attack_fields, %{}) end)

  defp value(:name, v) when is_binary(v) do
    cond do
      byte_size(v) > 255 -> {:error, :name_too_long}
      not String.valid?(v) -> {:error, :invalid_utf8}
      String.trim(v) == "" -> {:error, :empty_name}
      true -> {:ok, v}
    end
  end

  defp value(:hit_zones, v), do: choice(v, [:whole, :humanoid])
  defp value(:intelligence, v), do: choice(v, [:low, :medium, :high])
  defp value(:temperament, v), do: choice(v, [:timid, :territorial, :aggressive])
  defp value(:contact_kind, v), do: choice(v, [:blunt, :sharp])
  defp value(key, nil) when key in [:heat_fear_k, :stagger_trauma_delta], do: {:ok, nil}

  defp value(key, v) when key in [:leash_grace_ms, :windup_ms, :recovery_ms, :cooldown_ms],
    do: integer(v, 0)

  defp value(:unreachable_timeout_ms, v), do: integer(v, 1)
  defp value(:flee_life_threshold, v) when v in 0..100, do: {:ok, v}

  defp value(key, _) when key in [:name, :attacks, :flee_life_threshold],
    do: {:error, :invalid_value}

  defp value(key, v) when is_number(v) and v >= 0 and v <= 1.7976931348623157e308 do
    valid =
      case key do
        k when k in [:vision_half_angle_deg, :aim_max_deg] ->
          v > 0 and v <= 180

        :cowardice ->
          v <= 1

        k
        when k in [
               :step_height_m,
               :vision_range_m,
               :hearing_range_m,
               :preferred_range_m,
               :max_attack_range_m,
               :assist_radius_m,
               :energy_j,
               :impulse_ns
             ] ->
          true

        _ ->
          v > 0
      end

    if valid, do: {:ok, v * 1.0}, else: {:error, :out_of_range}
  end

  defp value(_, _), do: {:error, :invalid_value}

  defp integer(v, min) when is_integer(v) and v >= min, do: {:ok, v}
  defp integer(_, _), do: {:error, :invalid_integer}

  defp choice(v, allowed) do
    case Enum.find(allowed, &(Atom.to_string(&1) == v)) do
      nil -> {:error, :invalid_choice}
      atom -> {:ok, atom}
    end
  end
end
