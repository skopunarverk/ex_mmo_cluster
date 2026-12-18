defmodule SceneServer.Mob.Body do
  @moduledoc "野怪的两节点热网络、外伤和单生命作用回执。表皮直接存焦耳，避免分包反复换算温度。"
  alias SceneServer.Body, as: Human
  alias SceneServer.Mob.Species

  @enforce_keys [:life_generation, :core_k, :skin_j]
  defstruct @enforce_keys ++
              [status: :alive, trauma: 0.0, burn_dose: 0.0, frost_dose: 0.0, effect_receipts: %{}]

  @type t :: %__MODULE__{
          life_generation: pos_integer(),
          core_k: float(),
          skin_j: float(),
          status: :alive | :dead,
          trauma: float(),
          burn_dose: float(),
          frost_dose: float(),
          effect_receipts: map()
        }

  @doc "按物种静息温度构造新生命。"
  def new(%Species{} = s, opts \\ []) do
    generation = Keyword.get(opts, :life_generation, 1)

    if is_integer(generation) and generation > 0 do
      %__MODULE__{
        life_generation: generation,
        core_k: s.target_core_k,
        skin_j: (s.target_core_k - 3) * s.skin_heat_cap_j_k
      }
    else
      {:error, :invalid_life_generation}
    end
  end

  @doc "由表皮热量推导绝对温度。"
  def skin_k(b, s), do: b.skin_j / s.skin_heat_cap_j_k

  @doc "表皮仍在累积烧冻伤时保持活跃。"
  def exposed?(b, s) do
    k = skin_k(b, s)
    p = Human.params()
    k >= p.burn_onset_k or k < p.frost_onset_k
  end

  @doc "先按生命代次和作用身份识别重投，仅新作用受场内接纳结果约束。"
  def apply_effect(b, s, effect, admission \\ fn -> :accept end)

  def apply_effect(b, s, %{effect_id: id, life_generation: gen, kind: kind} = effect, admission)
      when not is_nil(id) do
    cond do
      gen !== b.life_generation ->
        {:error, :stale_life_generation}

      receipt = b.effect_receipts[id] ->
        {:duplicate, b, receipt}

      b.status == :dead ->
        {:error, :dead}

      true ->
        with :accept <- admission.(), {:ok, changed, delta} <- respond(b, s, effect) do
          next = finish(changed, s)

          receipt = %{
            effect_id: id,
            life_generation: gen,
            kind: kind,
            applied_delta: delta,
            life_after: life(next, s),
            status_after: next.status
          }

          receipt = Map.merge(receipt, Map.take(effect, [:part, :source_key]))
          {:ok, put_in(next.effect_receipts[id], receipt), receipt}
        end
    end
  end

  def apply_effect(_, _, _, _), do: {:error, :invalid_effect}

  # 四足动物的胶囊顶部是背脊。只有直立人形按玩家半效能量比例折算部位。
  # 同一冻结命中可同时携带组织热和机械损失，仅写一份回执。
  defp respond(b, s, %{kind: :impact, heat_j: j} = effect) do
    with {:ok, warmed, _} <- respond(b, s, %{kind: :heat, heat_j: j}) do
      respond(warmed, s, Map.delete(effect, :heat_j))
    end
  end

  defp respond(b, s, %{kind: :impact, impact_j: j, contact_kind: kind, part: zone})
       when is_number(j) and j > 0 and kind in [:sharp, :blunt] and zone in [:head, :torso, :legs] do
    contact = if kind == :sharp, do: Human.params().mechanical_sharp_factor, else: 1.0

    part =
      if s.hit_zones == :humanoid do
        energy = Human.params().mechanical_e50_j
        energy.torso / Map.fetch!(energy, zone)
      else
        1.0
      end

    # 与玩家 Body 共用唯一 Hill 响应曲线（toughness_j 即半饱和能量 E50），并按剩余完好比例叠乘。
    case Human.mechanical_hill_depth(j * contact * part, s.toughness_j) do
      nil ->
        {:ok, b, 0.0}

      {_sat, depth} ->
        delta = (1.0 - b.trauma) * depth
        {:ok, %{b | trauma: b.trauma + delta}, delta}
    end
  end

  defp respond(b, s, %{kind: :heat, heat_j: j})
       when is_number(j) and j != 0 and b.skin_j + j >= 0 do
    {:ok, %{b | skin_j: b.skin_j + j}, j / s.skin_heat_cap_j_k}
  end

  defp respond(_, _, _), do: {:error, :invalid_effect}

  @doc "按当步秒数积分两节点能量和组织剂量。"
  def step_thermo(_, _, dt, _) when not is_number(dt) or dt <= 0, do: {:error, :invalid_dt}
  def step_thermo(%__MODULE__{status: :dead}, _, _, _), do: {:error, :dead}

  def step_thermo(b, s, dt, env) do
    p = Human.params()

    skin = skin_k(b, s)
    out = environment_loss(s, skin, env, p)
    transfer = s.core_skin_conductance_w_k * (b.core_k - skin)
    cold = max(0.0, s.target_core_k - b.core_k)
    metabolism = s.metabolic_w * min(3.0, 1 + 0.45 * cold)
    evap = min(2.5 * s.metabolic_w, 45 * max(0.0, b.core_k - s.target_core_k - 0.5))
    core = b.core_k + (metabolism - transfer - evap) * dt / s.core_heat_cap_j_k
    joules = b.skin_j + (transfer + env.external_heat_w - out) * dt
    k = joules / s.skin_heat_cap_j_k
    # 玩家 Thermo 的剂量率是私有函数，使用相同的表皮阈值与指数上限。
    burn =
      if k < p.burn_onset_k,
        do: 0.0,
        else: :math.pow(2, min((k - p.burn_reference_k) / p.burn_doubling_k, 64))

    frost = max(0.0, p.frost_onset_k - k)
    repair = if env.natural_heal?, do: dt, else: 0.0

    next = %{
      b
      | core_k: core,
        skin_j: joules,
        trauma: max(0.0, b.trauma - 0.03 * repair),
        burn_dose: max(0.0, b.burn_dose - 0.08 * repair) + burn * dt,
        # 仍处于冻伤温区时不能同时修复，否则轻度持续受冻永远不会积伤。
        frost_dose:
          if(frost > 0, do: b.frost_dose + frost * dt, else: max(0.0, b.frost_dose - 8 * repair))
    }

    finish(next, s)
  end

  # 天气缺样只停用环境换热，组织内传热与既有烧冻伤仍然积分。
  defp environment_loss(_, _, %{air_k: nil}, _), do: 0.0

  defp environment_loss(s, skin, env, p) do
    h =
      max(
        p.convective_w_per_m2_k,
        p.wind_convective_w_per_m2_k * :math.pow(env.wind_mps, p.wind_exponent)
      ) + p.radiative_w_per_m2_k

    s.surface_area_m2 * (skin - env.air_k) / (s.insulation_m2_k_per_w + 1 / h)
  end

  @doc "由核心温度、烧伤和外伤合成生命水平。"
  def lethal_level(%{status: :dead}, _), do: 0.0

  def lethal_level(b, s) do
    p = Human.params()
    offset = b.core_k - s.target_core_k
    thermal = min((offset + 9) / 7, (6 - offset) / 3) |> max(0.0) |> min(1.0)
    burn = max(0.0, 1 - b.burn_dose / 8)
    Human.combined_level([thermal, burn, 1 - b.trauma], p.lethal_norm_p)
  end

  @doc "显示用生命百分比。"
  def life(b, s), do: round(100 * lethal_level(b, s))

  @doc "按与玩家一致的冻伤分级和野怪重伤程度推导移速。"
  def movement_factor(%{status: :dead}, _), do: 0.0

  def movement_factor(b, _) do
    grade = Human.severity(%Human{frost_dose_k_s: b.frost_dose}, :frostbite)
    factor = Enum.fetch!([1.0 | Human.params().frost_movement_initial], grade)
    max(0.45, factor - max(0.0, b.trauma - 0.65) * 0.6)
  end

  defp finish(b, s) do
    if lethal_level(b, s) <= 0.02, do: %{b | status: :dead}, else: b
  end
end
