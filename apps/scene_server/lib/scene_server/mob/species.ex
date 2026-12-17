defmodule SceneServer.Mob.Species do
  @moduledoc """
  野怪物种配置目录（SSOT）。

  只定义物种的只读物理、生理、感官、智商与战术基线，不持有任何运行时实例状态。
  radius_m、height_m、step_height_m 为静态几何参数，用于工具胶囊与宏格寻路。
  客户端依据 `species_id` 查本地骨骼网格与动画蓝图（D1=1b），服务端只按本目录推进权威规则。
  """

  alias SceneServer.Mob.Taxonomy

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
  @attack_fields ~w(pattern anim_key heat_j windup_ms recovery_ms cooldown_ms energy_j impulse_ns contact_kind range_m aim_max_deg)a
  @actions Map.new(Taxonomy.patterns(), fn {key, pattern} ->
             {Atom.to_string(key), {key, %{pattern: pattern}}}
           end)
  @identifier ~r/\A[a-z][a-z0-9_]{0,31}\z/
  defstruct @enforce_keys ++ [taxonomy: %{}, traits: []]

  @type t :: %__MODULE__{
          id: species_id(),
          taxonomy: %{optional(atom()) => String.t()},
          traits: [String.t()],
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
          attacks: %{(atom() | String.t()) => map()},
          stagger_trauma_delta: float() | nil
        }

  # 编译时展开内置物种，只保留相对于分类词典的种级差异。
  @definitions [
    {~w(animalia chordata_quadruped mammalia herbivora cervidae cervus),
     %{
       id: :deer,
       name: "荒原鹿",
       heat_fear_k: 350.0,
       stagger_trauma_delta: nil,
       flee_life_threshold: 100,
       cowardice: 0.95
     }},
    {~w(animalia chordata_quadruped mammalia omnivora suidae sus),
     %{
       id: :boar,
       name: "荆棘野猪",
       step_height_m: 0.8,
       heat_fear_k: 430.0,
       stagger_trauma_delta: 0.30,
       cowardice: 0.15,
       target_core_k: 311.8,
       skin_heat_cap_j_k: 18_000.0,
       core_heat_cap_j_k: 310_000.0,
       core_skin_conductance_w_k: 28.0,
       insulation_m2_k_per_w: 0.20,
       surface_area_m2: 1.8,
       metabolic_w: 150.0
     }},
    {~w(animalia chordata_quadruped mammalia carnivora canidae canis),
     %{
       id: :wolf,
       name: "荒野灰狼",
       step_height_m: 1.2,
       flee_life_threshold: 28,
       cowardice: 0.55,
       skin_heat_cap_j_k: 10_000.0,
       core_heat_cap_j_k: 135_000.0,
       core_skin_conductance_w_k: 24.0,
       insulation_m2_k_per_w: 0.24,
       surface_area_m2: 1.25,
       metabolic_w: 95.0
     }},
    {~w(animalia chordata_biped arcane_mortal arcanist_order ruin_coven gideon_mage),
     %{id: :arcanist, name: "遗迹秘术师", heat_fear_k: 410.0, stagger_trauma_delta: 0.15}}
  ]

  @builtins Map.new(@definitions, fn {names, overrides} ->
              taxonomy = Map.new(Enum.zip(Taxonomy.ranks(), names))
              {:ok, attrs} = Taxonomy.compose(taxonomy, [])
              values = Map.merge(attrs, overrides)
              [] = @enforce_keys -- Map.keys(values)
              {values.id, Map.put(values, :__struct__, __MODULE__)}
            end)

  @doc "返回内置物种 ID 列表。"
  @spec ids() :: [species_id()]
  def ids, do: Map.keys(all())

  @doc "返回内置物种定义（BEAM 常量字面量，零运行时构造开销）。"
  @spec all() :: %{species_id() => t()}
  def all, do: @builtins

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
      not is_binary(key) or not Regex.match?(@identifier, key) ->
        {:error, :invalid_species_id}

      not is_map(attrs) ->
        {:error, :invalid_species}

      true ->
        id = normalize(key)

        {source, overrides} = Map.split(attrs, ~w(extends taxonomy traits))

        with {:ok, initial} <- baseline(source, id, base),
             {:ok, values} <- fields(overrides, @fields, initial) do
          if values.height_m / 2 >= values.radius_m do
            # 遮挡查询必须覆盖已锁定目标的最远技能，原型的查询范围只能作为下限。
            reach =
              Enum.reduce(values.attacks, values.max_attack_range_m, fn {_, spec}, r ->
                max(r, spec.range_m)
              end)

            {:ok, struct!(__MODULE__, Map.merge(values, %{id: id, max_attack_range_m: reach}))}
          else
            {:error, :invalid_capsule}
          end
        end
    end
  end

  defp baseline(%{"extends" => _, "taxonomy" => _}, _, _),
    do: {:error, :conflicting_species_sources}

  defp baseline(%{"taxonomy" => ranks} = source, _, _),
    do: Taxonomy.compose(ranks, Map.get(source, "traits", []))

  defp baseline(source, id, base) do
    with {:ok, attrs} <- prototype(Map.fetch(source, "extends"), id, base) do
      Taxonomy.apply_traits(attrs, Map.get(source, "traits", []))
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

  defp value(:attacks, raw) when is_map(raw) do
    Enum.reduce_while(raw, {:ok, %{}}, fn {name, attrs}, {:ok, acc} ->
      if is_binary(name) and Regex.match?(@identifier, name) do
        {id, defaults} = Map.get(@actions, name, {name, %{}})
        initial = Map.merge(defaults, %{anim_key: name, heat_j: 0.0})

        case fields(attrs, @attack_fields, initial) do
          {:ok, spec} -> {:cont, {:ok, Map.put(acc, id, spec)}}
          {:error, reason} -> {:halt, {:error, {name, reason}}}
        end
      else
        {:halt, {:error, {:invalid_skill_id, name}}}
      end
    end)
  end

  defp value(:pattern, v), do: choice(v, [:melee, :gap_closer, :ranged, :interrupt])

  defp value(:anim_key, v) do
    if is_binary(v) and MmoContracts.Movement.ActionCue.valid_key_bytes?(v) and String.valid?(v),
      do: {:ok, v},
      else: {:error, :invalid_anim_key}
  end

  defp value(key, v) when key in [:windup_ms, :recovery_ms, :cooldown_ms] and v > 60_000,
    do: {:error, :out_of_range}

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

        :range_m ->
          v > 0 and v <= 200

        :energy_j ->
          v <= 1.0e7

        :impulse_ns ->
          v <= 1.0e6

        :heat_j ->
          v <= 1.0e8

        :cowardice ->
          v <= 1

        k
        when k in [
               :step_height_m,
               :vision_range_m,
               :hearing_range_m,
               :preferred_range_m,
               :max_attack_range_m,
               :assist_radius_m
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
