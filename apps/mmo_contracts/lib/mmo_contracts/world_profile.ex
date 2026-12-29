defmodule MmoContracts.WorldProfile do
  @moduledoc """
  分类：全局系统功能（多世界模块插拔、隔离边界、玩法规则与可调物理参数的唯一事实源契约）。

  决策稿：`docs/10-active/cross-cutting/2026-12-17-modular-sandbox-world-profile-design.md`。
  纯契约与校验模块，不持有进程状态、不读取全局 `Application.get_env`、不访问数据库或网络：

  - **启动期冻结段**：`world_id`、`kind`、`template`、`modules`、`isolation`、`quota`，
    仅在构造 `WorldInstance` 时确定，运行期不允许热拔插；
  - **运行期热可调段**：`rules`、`movement_profile`、`sim_params`，经 `apply_runtime_update/2`
    在同一信任边界重验并单调递增 `profile_revision`；
  - **信任边界一次校验**：所有依赖约束（如 `magic` / `circuit` 依赖 `thermal`）与安全红线
    （禁止创意模式或临时世界绑定主世界共享账本）在 `validate/1` 一次拦截，下游消费方零重复兜底。
  """

  alias MmoContracts.Session

  @max_world_id_bytes 64
  @default_mmo_max_players 200
  @region_size_m 64
  @flat_min_size_m 16
  @flat_max_size_m 1024
  @flat_min_depth_m 1
  @flat_max_depth_m 64
  @valid_kinds [:mmo, :sandbox, :floating_island]
  @valid_body_modes [:full_sim, :simple_hp, :invulnerable]
  @valid_storage_modes [:persistent, :snapshot_reset, :ephemeral]
  @valid_account_isolations [:shared_mmo, :isolated]
  @valid_supply_modes [:inventory, :creative_unlimited]
  @valid_terrain_edits [:all, :disabled]
  @unsupported_terrain_edits [:owner_only, :allowlist]
  @valid_pvps [:disabled, :enabled, :sovereignty]

  @top_keys [
    :world_id,
    :kind,
    :profile_revision,
    :template,
    :modules,
    :isolation,
    :quota,
    :rules,
    :movement_profile,
    :sim_params
  ]
  @hot_update_keys [:rules, :movement_profile, :sim_params]
  @frozen_keys [:world_id, :kind, :profile_revision, :template, :modules, :isolation, :quota]

  @module_bool_keys [
    :thermal,
    :liquid,
    :circuit,
    :magic,
    :mechanisms,
    :vehicles,
    :weather,
    :mobs,
    :sovereignty,
    :economy
  ]
  @module_keys @module_bool_keys ++ [:body_mode]
  @isolation_keys [:storage_mode, :account_isolation]
  @quota_keys [:max_players, :max_resident_regions, :sim_budget_ms_per_tick, :idle_ttl_s]
  @rule_keys [
    :supply_mode,
    :inventory_entry_policy,
    :terrain_edit,
    :pvp,
    :friendly_fire,
    :respawn_policy,
    :world_time_mode
  ]
  @sim_param_keys [:damage_scale, :structure_hp_scale, :tool_cooldown_scale, :liquid_step_scale]

  @type vec3i :: {integer(), integer(), integer()}
  @type vec3f :: {number(), number(), number()}
  @type box3i :: {vec3i(), vec3i()}
  @type kind :: :mmo | :sandbox | :floating_island
  @type body_mode :: :full_sim | :simple_hp | :invulnerable
  @type storage_mode :: :persistent | :snapshot_reset | :ephemeral
  @type account_isolation :: :shared_mmo | :isolated
  @type supply_mode :: :inventory | :creative_unlimited
  @type terrain_edit :: :all | :disabled
  @type pvp_mode :: :disabled | :enabled | :sovereignty
  @type respawn_policy :: :instant | {:delay_s, number()} | {:spawn_point, vec3f()}
  @type world_time_mode :: :follow_cluster | {:fixed_minute, 0..1439} | {:rate, number()}
  @type template ::
          {:generated, map()}
          | {:flat, %{size_m: pos_integer()}}
          | {:city_bundle,
             %{
               bundle_dir: String.t(),
               fine32_path: String.t() | nil,
               display_name: String.t(),
               subtitle: String.t(),
               badge: String.t()
             }}
          | {:snapshot, String.t()}
          | {:slice_from, String.t(), box3i()}

  @enforce_keys @top_keys
  defstruct @top_keys

  @type t :: %__MODULE__{
          world_id: String.t(),
          kind: kind(),
          profile_revision: non_neg_integer(),
          template: template(),
          modules: map(),
          isolation: map(),
          quota: map(),
          rules: map(),
          movement_profile: Session.Profile.t() | nil,
          sim_params: map()
        }

  @doc "返回 L0 区域单边尺寸（米），供模板生成、配额与场景推导唯一复用。"
  @spec region_size_m() :: pos_integer()
  def region_size_m, do: @region_size_m

  @doc "返回官方 MMO 主世界单 Scene 默认并发玩家上限（与 `mmo_default/1` 同源）。"
  @spec default_mmo_max_players() :: pos_integer()
  def default_mmo_max_players, do: @default_mmo_max_players

  @doc "返回有界平地模板合法边长闭区间 `{min_m, max_m}`。"
  @spec flat_size_bounds() :: {pos_integer(), pos_integer()}
  def flat_size_bounds, do: {@flat_min_size_m, @flat_max_size_m}

  @doc "返回有界平地模板合法地基深度闭区间 `{min_m, max_m}`。"
  @spec flat_depth_bounds() :: {pos_integer(), pos_integer()}
  def flat_depth_bounds, do: {@flat_min_depth_m, @flat_max_depth_m}

  @doc "返回合法模块布尔开关键列表（供控制面解析白名单唯一复用）。"
  @spec module_bool_keys() :: [atom()]
  def module_bool_keys, do: @module_bool_keys

  @doc "返回合法身体模式列表。"
  @spec valid_body_modes() :: [body_mode()]
  def valid_body_modes, do: @valid_body_modes

  @doc "返回合法存储模式列表。"
  @spec valid_storage_modes() :: [storage_mode()]
  def valid_storage_modes, do: @valid_storage_modes

  @doc "返回合法供料模式列表。"
  @spec valid_supply_modes() :: [supply_mode()]
  def valid_supply_modes, do: @valid_supply_modes

  @doc "返回当前已闭环支持的地形编辑策略列表。"
  @spec valid_terrain_edits() :: [terrain_edit()]
  def valid_terrain_edits, do: @valid_terrain_edits

  @doc """
  按完整三维 XYZ 推导有界平地模板的 L0 区域半开包围盒 `{{rx_min, ry_min, rz_min}, {rx_max, ry_max, rz_max}}`。

  为底部留出 4 m 移动余量，确保 `bounds_min_y < travel_min_y < spawn_min_y` 对全部合法 `floor_depth_m` 成立，
  并与 `WorldProfile` 配额校验及 `WorldManager.build_flat_scene_config/3` 共享同一公式。
  """
  @spec flat_l0_box(pos_integer(), pos_integer()) :: box3i()
  def flat_l0_box(size_m, floor_depth_m \\ 16)
      when is_integer(size_m) and size_m >= @flat_min_size_m and size_m <= @flat_max_size_m and
             rem(size_m, 2) == 0 and is_integer(floor_depth_m) and
             floor_depth_m >= @flat_min_depth_m and floor_depth_m <= @flat_max_depth_m do
    half = div(size_m, 2)
    rx_min = Integer.floor_div(-half, @region_size_m)
    rx_max = Integer.floor_div(half - 1, @region_size_m) + 1
    l0_min_y = Integer.floor_div(-(floor_depth_m + 4) - 1, @region_size_m)
    {{rx_min, l0_min_y, rx_min}, {rx_max, 1, rx_max}}
  end

  @doc "信任边界一次校验并构造合法的 `WorldProfile`；存在未知键、依赖缺失或安全红线冲突时显式失败。"
  @spec new(map()) :: {:ok, t()} | {:error, term()}
  def new(attrs) when is_map(attrs) do
    with :ok <- validate_keys(attrs, @top_keys, :profile) do
      profile = %__MODULE__{
        world_id: Map.get(attrs, :world_id),
        kind: Map.get(attrs, :kind),
        profile_revision: Map.get(attrs, :profile_revision, 0),
        template: Map.get(attrs, :template),
        modules: Map.get(attrs, :modules),
        isolation: Map.get(attrs, :isolation),
        quota: Map.get(attrs, :quota),
        rules: Map.get(attrs, :rules),
        movement_profile: Map.get(attrs, :movement_profile),
        sim_params: Map.get(attrs, :sim_params)
      }

      validate(profile)
    end
  end

  def new(_), do: {:error, :invalid_profile}

  @doc "构造官方主世界（`:mmo`）预设并允许按段覆写；所有覆写仍经 `validate/1` 统一校验。"
  @spec mmo_default(map()) :: {:ok, t()} | {:error, term()}
  def mmo_default(overrides \\ %{}) when is_map(overrides) do
    base = %{
      world_id: "main",
      kind: :mmo,
      profile_revision: 0,
      template: {:generated, %{}},
      modules: %{
        thermal: true,
        liquid: true,
        circuit: true,
        magic: true,
        mechanisms: true,
        vehicles: true,
        weather: true,
        mobs: true,
        body_mode: :full_sim,
        sovereignty: true,
        economy: true
      },
      isolation: %{
        storage_mode: :persistent,
        account_isolation: :shared_mmo
      },
      quota: %{
        max_players: @default_mmo_max_players,
        max_resident_regions: 2048,
        sim_budget_ms_per_tick: 120,
        idle_ttl_s: :infinity
      },
      rules: %{
        supply_mode: :inventory,
        inventory_entry_policy: :empty,
        terrain_edit: :all,
        pvp: :sovereignty,
        friendly_fire: false,
        respawn_policy: {:delay_s, 5},
        world_time_mode: :follow_cluster
      },
      movement_profile: nil,
      sim_params: %{
        damage_scale: 1.0,
        structure_hp_scale: 1.0,
        tool_cooldown_scale: 1.0,
        liquid_step_scale: 1.0
      }
    }

    base |> merge_overrides(overrides) |> new()
  end

  @doc """
  构造高自由度隔离沙盒世界（`:sandbox`）预设：默认剥离主权/经济/野怪/天气与拟真生存惩罚，
  采用 `256 m` 有限平地广场模板、独立快照回档存储、账户账本硬隔离与空背包 + 无限创意供料。
  """
  @spec sandbox_default(String.t(), map()) :: {:ok, t()} | {:error, term()}
  def sandbox_default(world_id, overrides \\ %{}) when is_map(overrides) do
    base = %{
      world_id: world_id,
      kind: :sandbox,
      profile_revision: 0,
      template: {:flat, %{size_m: 256}},
      modules: %{
        thermal: true,
        liquid: true,
        circuit: true,
        magic: true,
        mechanisms: true,
        vehicles: true,
        weather: false,
        mobs: false,
        body_mode: :invulnerable,
        sovereignty: false,
        economy: false
      },
      isolation: %{
        storage_mode: :snapshot_reset,
        account_isolation: :isolated
      },
      quota: %{
        max_players: 32,
        max_resident_regions: 256,
        sim_budget_ms_per_tick: 40,
        idle_ttl_s: 300
      },
      rules: %{
        supply_mode: :creative_unlimited,
        inventory_entry_policy: :empty,
        terrain_edit: :all,
        pvp: :disabled,
        friendly_fire: false,
        respawn_policy: :instant,
        world_time_mode: {:fixed_minute, 720}
      },
      movement_profile: nil,
      sim_params: %{
        damage_scale: 1.0,
        structure_hp_scale: 1.0,
        tool_cooldown_scale: 1.0,
        liquid_step_scale: 1.0
      }
    }

    base |> merge_overrides(overrides) |> new()
  end

  @doc "对已构造的 `WorldProfile` 执行全量边界校验，返回 `{:ok, profile}` 或明确错误原因。"
  @spec validate(t()) :: {:ok, t()} | {:error, term()}
  def validate(%__MODULE__{} = profile) do
    with :ok <- validate_world_id(profile.world_id),
         :ok <- validate_kind(profile.kind),
         :ok <- validate_revision(profile.profile_revision),
         :ok <- validate_template(profile.template),
         :ok <- validate_modules(profile.modules),
         :ok <- validate_isolation(profile.isolation),
         :ok <- validate_quota(profile.quota),
         :ok <- validate_rules(profile.rules),
         :ok <- validate_movement_profile(profile.movement_profile),
         :ok <- validate_sim_params(profile.sim_params),
         :ok <- validate_cross_section_invariants(profile) do
      {:ok, profile}
    end
  end

  def validate(_), do: {:error, :invalid_profile}

  @doc """
  应用运行期热调参更新：只允许修改 `rules`、`movement_profile`、`sim_params`，
  拒绝篡改启动期冻结字段；校验通过且有实际变更时返回 `profile_revision + 1` 的新不可变配置。
  """
  @spec apply_runtime_update(t(), map()) :: {:ok, t()} | {:error, term()}
  def apply_runtime_update(%__MODULE__{} = profile, updates)
      when is_map(updates) and map_size(updates) == 0,
      do: {:ok, profile}

  def apply_runtime_update(%__MODULE__{} = profile, updates) when is_map(updates) do
    with :ok <- reject_frozen_or_unknown_updates(updates) do
      merged_rules =
        case Map.fetch(updates, :rules) do
          {:ok, r} when is_map(r) -> Map.merge(profile.rules, r)
          {:ok, other} -> other
          :error -> profile.rules
        end

      merged_sim_params =
        case Map.fetch(updates, :sim_params) do
          {:ok, s} when is_map(s) -> Map.merge(profile.sim_params, s)
          {:ok, other} -> other
          :error -> profile.sim_params
        end

      next_movement =
        if Map.has_key?(updates, :movement_profile),
          do: Map.get(updates, :movement_profile),
          else: profile.movement_profile

      changed? =
        merged_rules != profile.rules or
          merged_sim_params != profile.sim_params or
          next_movement != profile.movement_profile

      candidate = %{
        profile
        | rules: merged_rules,
          movement_profile: next_movement,
          sim_params: merged_sim_params,
          profile_revision:
            if(changed?, do: profile.profile_revision + 1, else: profile.profile_revision)
      }

      validate(candidate)
    end
  end

  def apply_runtime_update(_, _), do: {:error, :invalid_runtime_update}

  @doc "查询指定布尔模块开关是否启用（仅接受已定义模块键）。"
  @spec module_enabled?(t(), atom()) :: boolean()
  def module_enabled?(%__MODULE__{modules: modules}, key) when key in @module_bool_keys do
    Map.fetch!(modules, key)
  end

  @doc "查询当前世界角色身体模拟等级（`:full_sim | :simple_hp | :invulnerable`）。"
  @spec body_mode(t()) :: body_mode()
  def body_mode(%__MODULE__{modules: %{body_mode: mode}}), do: mode

  @doc "当前世界是否开启免扣料/免能量无限创意供料。"
  @spec creative_supply?(t()) :: boolean()
  def creative_supply?(%__MODULE__{rules: %{supply_mode: mode}}), do: mode == :creative_unlimited

  @doc "当前世界是否与主世界角色/经济/身体账本硬隔离。"
  @spec isolated_account?(t()) :: boolean()
  def isolated_account?(%__MODULE__{isolation: %{account_isolation: iso}}), do: iso == :isolated

  # ---- 内部合并与单段校验

  defp merge_overrides(base, overrides) do
    Enum.reduce(overrides, base, fn {key, value}, acc ->
      case {Map.get(acc, key), value} do
        {existing, patch} when is_map(existing) and is_map(patch) ->
          Map.put(acc, key, Map.merge(existing, patch))

        _ ->
          Map.put(acc, key, value)
      end
    end)
  end

  defp reject_frozen_or_unknown_updates(updates) do
    keys = Map.keys(updates)

    case Enum.find(keys, &(&1 in @frozen_keys)) do
      nil ->
        validate_keys(updates, @hot_update_keys, :runtime_update)

      frozen ->
        {:error, {:frozen_field, frozen}}
    end
  end

  defp validate_keys(map, allowed, section) when is_map(map) do
    unknown = map |> Map.keys() |> Enum.reject(&(&1 in allowed)) |> Enum.sort()
    if unknown == [], do: :ok, else: {:error, {:unknown_keys, section, unknown}}
  end

  defp validate_world_id(id) when is_binary(id) do
    valid? =
      byte_size(id) > 0 and byte_size(id) <= @max_world_id_bytes and
        String.valid?(id) and
        not String.contains?(id, ["/", "\\", "..", "\0"]) and
        Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/, id)

    if valid?, do: :ok, else: {:error, :invalid_world_id}
  end

  defp validate_world_id(_), do: {:error, :invalid_world_id}

  defp validate_kind(kind) when kind in @valid_kinds, do: :ok
  defp validate_kind(_), do: {:error, :invalid_kind}

  defp validate_revision(rev) when is_integer(rev) and rev >= 0, do: :ok
  defp validate_revision(_), do: {:error, :invalid_profile_revision}

  defp validate_template({:generated, opts}) when is_map(opts), do: :ok

  defp validate_template({:flat, %{size_m: size} = opts}) when is_integer(size) do
    allowed_keys = Map.keys(opts) -- [:size_m, :floor_depth_m]
    depth = Map.get(opts, :floor_depth_m, 16)

    if allowed_keys == [] and size >= @flat_min_size_m and size <= @flat_max_size_m and
         rem(size, 2) == 0 and is_integer(depth) and
         depth >= @flat_min_depth_m and depth <= @flat_max_depth_m,
       do: :ok,
       else: {:error, :invalid_template}
  end

  defp validate_template(
         {:city_bundle,
          %{bundle_dir: dir, fine32_path: path, display_name: name, subtitle: sub, badge: badge} =
            city}
       )
       when map_size(city) == 5 do
    if Enum.all?(
         [name, sub, badge],
         &(is_binary(&1) and String.valid?(&1) and String.trim(&1) != "")
       ) and
         valid_path?(dir) and File.dir?(dir) and
         (is_nil(path) or (valid_path?(path) and File.regular?(path))) do
      :ok
    else
      {:error, :invalid_template}
    end
  end

  defp validate_template({:snapshot, path})
       when is_binary(path) and byte_size(path) > 0 do
    if String.valid?(path) and not String.contains?(path, "\0"),
      do: :ok,
      else: {:error, :invalid_template}
  end

  defp validate_template({:slice_from, src_id, {{x0, y0, z0}, {x1, y1, z1}}})
       when is_integer(x0) and is_integer(y0) and is_integer(z0) and
              is_integer(x1) and is_integer(y1) and is_integer(z1) and
              x1 > x0 and y1 > y0 and z1 > z0 do
    case validate_world_id(src_id) do
      :ok -> :ok
      {:error, _} -> {:error, :invalid_template}
    end
  end

  defp validate_template(_), do: {:error, :invalid_template}

  defp valid_path?(path) do
    is_binary(path) and String.valid?(path) and not String.contains?(path, ["\0", "\\"]) and
      ".." not in Path.split(path)
  end

  defp validate_modules(modules) when is_map(modules) do
    with :ok <- validate_keys(modules, @module_keys, :modules),
         :ok <- require_booleans(modules, @module_bool_keys, :invalid_module_flag) do
      if Map.get(modules, :body_mode) in @valid_body_modes,
        do: :ok,
        else: {:error, {:invalid_module_flag, :body_mode}}
    end
  end

  defp validate_modules(_), do: {:error, :invalid_modules}

  defp validate_isolation(iso) when is_map(iso) do
    with :ok <- validate_keys(iso, @isolation_keys, :isolation) do
      cond do
        Map.get(iso, :storage_mode) not in @valid_storage_modes ->
          {:error, {:invalid_isolation, :storage_mode}}

        Map.get(iso, :account_isolation) not in @valid_account_isolations ->
          {:error, {:invalid_isolation, :account_isolation}}

        true ->
          :ok
      end
    end
  end

  defp validate_isolation(_), do: {:error, :invalid_isolation}

  defp validate_quota(quota) when is_map(quota) do
    with :ok <- validate_keys(quota, @quota_keys, :quota) do
      cond do
        not positive_int?(Map.get(quota, :max_players)) ->
          {:error, {:invalid_quota, :max_players}}

        not positive_int?(Map.get(quota, :max_resident_regions)) ->
          {:error, {:invalid_quota, :max_resident_regions}}

        not positive_int?(Map.get(quota, :sim_budget_ms_per_tick)) ->
          {:error, {:invalid_quota, :sim_budget_ms_per_tick}}

        not (Map.get(quota, :idle_ttl_s) == :infinity or
                 positive_int?(Map.get(quota, :idle_ttl_s))) ->
          {:error, {:invalid_quota, :idle_ttl_s}}

        true ->
          :ok
      end
    end
  end

  defp validate_quota(_), do: {:error, :invalid_quota}

  defp validate_rules(rules) when is_map(rules) do
    with :ok <- validate_keys(rules, @rule_keys, :rules) do
      cond do
        Map.get(rules, :supply_mode) not in @valid_supply_modes ->
          {:error, {:invalid_rule, :supply_mode}}

        Map.get(rules, :inventory_entry_policy) != :empty ->
          {:error, {:unsupported_inventory_entry_policy, Map.get(rules, :inventory_entry_policy)}}

        Map.get(rules, :terrain_edit) in @unsupported_terrain_edits ->
          {:error, {:unsupported_terrain_edit, Map.get(rules, :terrain_edit)}}

        Map.get(rules, :terrain_edit) not in @valid_terrain_edits ->
          {:error, {:invalid_rule, :terrain_edit}}

        Map.get(rules, :pvp) not in @valid_pvps ->
          {:error, {:invalid_rule, :pvp}}

        not is_boolean(Map.get(rules, :friendly_fire)) ->
          {:error, {:invalid_rule, :friendly_fire}}

        not valid_respawn_policy?(Map.get(rules, :respawn_policy)) ->
          {:error, {:invalid_rule, :respawn_policy}}

        not valid_world_time_mode?(Map.get(rules, :world_time_mode)) ->
          {:error, {:invalid_rule, :world_time_mode}}

        true ->
          :ok
      end
    end
  end

  defp validate_rules(_), do: {:error, :invalid_rules}

  defp validate_movement_profile(nil), do: :ok

  defp validate_movement_profile(%Session.Profile{} = mp) do
    Session.Wire.valid_profile!(mp)

    positive_fields = [
      mp.radius,
      mp.half_height,
      mp.speed,
      mp.acceleration,
      mp.braking,
      mp.gravity,
      mp.skin
    ]

    non_negative_fields = [
      mp.air_braking,
      mp.friction,
      mp.braking_friction_factor,
      mp.air_control,
      mp.jump_speed,
      mp.step_height,
      mp.snap_distance,
      mp.slope_radians
    ]

    if Enum.all?(positive_fields, &(is_float(&1) and &1 > 0.0)) and
         Enum.all?(non_negative_fields, &(is_float(&1) and &1 >= 0.0)) and
         mp.slope_radians < :math.pi() / 2 do
      :ok
    else
      {:error, :invalid_movement_profile}
    end
  rescue
    MatchError -> {:error, :invalid_movement_profile}
    FunctionClauseError -> {:error, :invalid_movement_profile}
  end

  defp validate_movement_profile(_), do: {:error, :invalid_movement_profile}

  defp validate_sim_params(params) when is_map(params) do
    with :ok <- validate_keys(params, @sim_param_keys, :sim_params) do
      cond do
        not non_negative_number?(Map.get(params, :damage_scale)) ->
          {:error, {:invalid_sim_param, :damage_scale}}

        not positive_number?(Map.get(params, :structure_hp_scale)) ->
          {:error, {:invalid_sim_param, :structure_hp_scale}}

        not positive_number?(Map.get(params, :tool_cooldown_scale)) ->
          {:error, {:invalid_sim_param, :tool_cooldown_scale}}

        not positive_number?(Map.get(params, :liquid_step_scale)) ->
          {:error, {:invalid_sim_param, :liquid_step_scale}}

        true ->
          :ok
      end
    end
  end

  defp validate_sim_params(_), do: {:error, :invalid_sim_params}

  # ---- 跨段依赖与安全红线校验

  defp validate_cross_section_invariants(%__MODULE__{
         kind: kind,
         template: template,
         modules: modules,
         isolation: isolation,
         rules: rules,
         quota: quota
       }) do
    cond do
      match?({:city_bundle, _}, template) and
          (kind != :mmo or isolation.storage_mode != :persistent or
             isolation.account_isolation != :shared_mmo or quota.idle_ttl_s != :infinity) ->
        {:error, :invalid_city_profile}

      modules.magic and not modules.thermal ->
        {:error, {:missing_dependency, :magic, :thermal}}

      modules.circuit and not modules.thermal ->
        {:error, {:missing_dependency, :circuit, :thermal}}

      rules.pvp == :sovereignty and not modules.sovereignty ->
        {:error, {:missing_dependency, :pvp_sovereignty, :sovereignty}}

      rules.supply_mode == :creative_unlimited and isolation.account_isolation == :shared_mmo ->
        {:error, :creative_requires_isolated_account}

      isolation.storage_mode != :persistent and isolation.account_isolation == :shared_mmo ->
        {:error, :non_persistent_requires_isolated_account}

      match?({:flat, %{size_m: _}}, template) and
          flat_l0_region_count(template) > quota.max_resident_regions ->
        {:error, :flat_exceeds_resident_quota}

      true ->
        :ok
    end
  end

  defp flat_l0_region_count({:flat, %{size_m: size} = opts}) do
    depth = Map.get(opts, :floor_depth_m, 16)
    {{x0, y0, z0}, {x1, y1, z1}} = flat_l0_box(size, depth)
    (x1 - x0) * (y1 - y0) * (z1 - z0)
  end

  defp require_booleans(map, keys, error_tag) do
    case Enum.find(keys, &(not is_boolean(Map.get(map, &1)))) do
      nil -> :ok
      bad -> {:error, {error_tag, bad}}
    end
  end

  defp valid_respawn_policy?(:instant), do: true
  defp valid_respawn_policy?({:delay_s, s}) when is_number(s) and s >= 0, do: true

  defp valid_respawn_policy?({:spawn_point, {x, y, z}})
       when is_number(x) and is_number(y) and is_number(z),
       do: true

  defp valid_respawn_policy?(_), do: false

  defp valid_world_time_mode?(:follow_cluster), do: true
  defp valid_world_time_mode?({:fixed_minute, m}) when is_integer(m) and m in 0..1439, do: true
  defp valid_world_time_mode?({:rate, r}) when is_number(r) and r >= 0, do: true
  defp valid_world_time_mode?(_), do: false

  defp positive_int?(n), do: is_integer(n) and n > 0
  defp positive_number?(n), do: is_number(n) and n > 0
  defp non_negative_number?(n), do: is_number(n) and n >= 0
end
