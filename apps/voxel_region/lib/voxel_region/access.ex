defmodule VoxelRegion.Access do
  @moduledoc """
  World 写操作的统一授权：**谁（主体）可以做哪一类动作、可以改哪些格**，只在这里定义。

  设计稿：`docs/10-active/cross-cutting/2026-10-30-server-authorization-design.md`。分工沿用 XACML 的
  PEP / PDP：本模块是只求值的决策点（纯函数，不读 World、不持状态）；World 的请求入口与 Gate 会话入口是执行点；
  `VoxelRegion.Protection` 只回答"这格归谁"。

  ## 主体（principal）

  | 主体 | 由谁构造 | 含义 |
  |---|---|---|
  | `{:character, cid}` / `{:character, cid, guild_id}` / `{:character, cid, guild_id, guild_perms}` | 角色 owner（玩家与 NPC 走同一条角色路径） | 以角色身份行事，受保护区约束；携带 `guild_perms` 时仅在包含 `:build_on_guild_plot` 时具备对应 `{:guild, guild_id}` 写权；历史 3-tuple 仅向后兼容旧夹具 |
  | `{:genesis, cid}` | NPC Body，仅当注册表授予创世 | 创世 NPC 的原始地形编辑，仍受保护区约束 |
  | `:operator` | World 的运维 / 作者公共 API（release rpc、维护脚本） | 不受保护区约束 |
  | `:system` | World 内部与区域流（装页、窗口、物理推进） | 不经授权；跨区域靠物理隔离 |

  主体在进入的通道处构造一次。集群内调用是可信代码，"哪个 app 能调哪类 World API"由
  `test/access_test.exs` 的白名单测试守住，不另做签名或令牌。

  ## 怎么加一种新的 World 消息

  在 `@messages` 里给它选一个动作类。没登记的消息会被 World 拒绝（`:unregistered_message`），
  `access_test.exs` 会对照 `World.Closure.registered_entries/0` 报出漏登记的消息。
  """
  require Logger
  alias MmoContracts.OrgPermissions
  alias VoxelRegion.Protection

  @type principal ::
          {:character, integer()}
          | {:character, integer(), integer() | nil}
          | {:character, integer(), integer() | nil, [OrgPermissions.permission()]}
          | {:genesis, integer()}
          | {:mob, integer()}
          | :operator
          | :system
  @type action ::
          :character_intent
          | :wild_impact
          | :raw_edit
          | :gm_build
          | :world_authoring
          | :simulation
          | :read

  # 动作类 => 允许的主体类别。`:any` 表示只读，任何调用方都可以。
  @policy %{
    character_intent: [:character],
    wild_impact: [:mob],
    raw_edit: [:operator, :genesis],
    gm_build: [:operator],
    world_authoring: [:operator],
    simulation: [:system],
    read: :any
  }

  # World 的每条消息（按首元素标签）属于哪个动作类；与 `World.Closure.registered_entries/0` 一一对应。
  # 只有原始编辑的消息显式携带主体（第二个元素）；其余消息的主体由构造它的 World 公共 API 决定。
  @messages %{
    # 角色意图：由角色 owner 生成 actor 后经 World 公共 API 进入
    tool_intent: :character_intent,
    body_tool: :character_intent,
    spell_intent: :character_intent,
    quote_cast: :character_intent,
    prepare_cast: :character_intent,
    volley_step: :character_intent,
    volley_step_ready: :character_intent,
    volley_pose_reply: :character_intent,
    volley_pose_timeout: :character_intent,
    volley_dead: :character_intent,
    volley_disconnected: :character_intent,
    volley_moved: :character_intent,
    authorize_cast: :character_intent,
    check_cast: :character_intent,
    cancel_cast: :character_intent,
    # 发施法者状态时可能开户（一次性充能事务），以角色身份提交
    send_caster_state: :character_intent,
    caster_map_entry: :character_intent,
    blueprint_action_intent: :character_intent,
    production_intent: :character_intent,
    attachment_intent: :character_intent,
    prefab_intent: :character_intent,
    movable_part_intent: :character_intent,
    movable_due: :simulation,
    movable_window: :read,
    mechanism_intent: :character_intent,
    mechanism_window: :read,
    mechanism_accounting: :read,
    mechanism_supply: :character_intent,
    mechanism_snapshot: :read,
    mechanism_tick: :simulation,
    city_unit_intent: :character_intent,
    claim_guild_region: :character_intent,
    claim_units: :character_intent,
    release_units: :character_intent,
    publish_prefab: :character_intent,
    prepare_beacon: :character_intent,
    commit_beacon: :character_intent,
    prepare_craft: :character_intent,
    start_forge: :character_intent,
    cancel_forge: :character_intent,
    claim_craft: :character_intent,
    commit_craft: :character_intent,
    prepare_sort: :character_intent,
    commit_sort: :character_intent,
    channel_prepare: :character_intent,
    channel_commit: :character_intent,
    craft_item: :character_intent,
    prospect: :character_intent,
    set_prefab_license: :character_intent,
    body_contact: :character_intent,
    # 动量切片 3c（C4）：角色对静止结构的单向接触载荷回报（累计到 pending_contact_loads 并唤醒热拍）
    structure_contact_load: :character_intent,
    # 战斗重构 Phase 2：野怪重型动作对无主野外方块的统一完整度损伤入口（严格受保护区约束，零采掘掉落）
    wild_impact: :wild_impact,
    body_death: :character_intent,
    body_detach: :character_intent,
    body_coherence: :character_intent,
    # 魔法 v2 切片 7：Player 推送的施法者在场（只改派生的在场集合）
    caster_presence: :character_intent,
    # 进食收据退休回执：角色持久化 food_cursors 后通知 World 墓碑清理
    food_receipt_ack: :character_intent,
    retry_death_drop: :character_intent,

    # 原始格编辑：不经玩法裁决，只给运维与创世 NPC
    place_core: :character_intent,
    apply_edit: :raw_edit,
    apply_edits: :raw_edit,

    # GM 施工（另需部署开关 VOXIM_GM_TOOLS，见 `@requirements`）
    gm: :gm_build,
    gm_prepare: :gm_build,

    # 运维 / 作者 / 维护写世界
    author_regions: :world_authoring,
    freeze_protection_regions: :world_authoring,
    unfreeze_protection_region: :world_authoring,
    inspect_frozen_box: :read,
    release_frozen_region: :world_authoring,
    publish_properties: :world_authoring,
    publish_parameters: :world_authoring,
    publish_prefabs: :world_authoring,
    thermal_experiment: :world_authoring,
    liquid_experiment: :world_authoring,
    liquid_fill: :world_authoring,
    apply_liquid_cells: :world_authoring,
    material_supply: :world_authoring,
    parcel_prepare: :world_authoring,
    parcel_install: :world_authoring,
    parcel_export: :world_authoring,
    beacon_install: :world_authoring,
    service_anchor_install: :world_authoring,
    clear_airway: :world_authoring,
    place_prefab: :world_authoring,
    remove_prefab: :world_authoring,
    replace_prefab: :world_authoring,
    compact: :world_authoring,
    export_file_snapshot: :world_authoring,
    maintain_residency: :world_authoring,
    retry_simulation_io: :world_authoring,

    # World 内部与区域流：装页、窗口、物理推进、任务回执
    prepare: :simulation,
    adopt_liquid: :simulation,
    page_need: :simulation,
    page_stage: :simulation,
    page_commit: :simulation,
    page_yield: :simulation,
    page_adopt: :simulation,
    page_resident_all: :simulation,
    prefab_request: :simulation,
    prefab_inputs: :simulation,
    prefab_loaded: :simulation,
    prefab_ready: :simulation,
    prefab_known: :simulation,
    window_payloads: :simulation,
    window_finished: :simulation,
    window_geometry: :simulation,
    simulation_windows: :simulation,
    liquid_commit: :simulation,
    thermal_commit: :simulation,
    liquid_tick: :simulation,
    thermal_tick: :simulation,
    thermal_step: :simulation,
    projectile_tick: :simulation,
    # 水平扩展 D3（Slice 3）：分片间 Halo 邻环与跨缝物理通量/移交（主体 :system）
    register_halo_peer: :simulation,
    halo_heat_flux: :simulation,
    halo_liquid_transfer_send: :simulation,
    launch_meteor: :simulation,
    halo_region_update: :simulation,
    halo_liquid_transfer: :simulation,
    halo_liquid_ack: :simulation,
    halo_projectile_prepare: :simulation,
    halo_projectile_border: :read,
    halo_projectile_down: :simulation,
    halo_projectile_query: :simulation,
    halo_projectile_decision: :simulation,
    halo_projectile_abort: :simulation,
    halo_projectile_ack: :simulation,
    halo_projectile_confirm: :simulation,
    halo_projectile_retire: :simulation,
    halo_projectile_commit: :simulation,
    # 动量切片 3：爆发冲击波候选路由回报与投递回执（主体 :system）
    burst_shockwave_candidates: :simulation,
    burst_shockwave_result: :simulation,
    input_continue: :simulation,
    timeout: :simulation,
    reference: :simulation,
    DOWN: :simulation,

    # 只读查询与订阅
    content_version: :read,
    seq: :read,
    world_profile: :read,
    interactions_since: :read,
    admission_status: :read,
    residency_status: :read,
    liquid_activity: :read,
    source: :read,
    admit_island_seam: :read,
    stats: :read,
    remote_surface_query: :read,
    magic_digest: :read,
    validate_spell_program: :read,
    caster_state: :read,
    tool_range: :read,
    tool_definition: :read,
    material_balances: :read,
    enclave_truce?: :read,
    protection_holder: :read,
    item_balances: :read,
    check_craft_station: :read,
    prefab_license_owner: :read,
    prefab_closure: :read,
    inspect_consumable: :read,
    consume_item: :character_intent,
    equipment_state: :read,
    equipment_change: :character_intent,
    prefab_license_status: :read,
    production_options: :read,
    protected_cells: :read,
    property_catalog_bytes: :read,
    material_catalog: :read,
    beacon_directory: :read,
    service_anchor_directory: :read,
    beacon_check_source: :read,
    beacon_check_destination: :read,
    footing_at: :read,
    prefab_catalog: :read,
    published_prefab_metadata: :read,
    instance_cells: :read,
    replacement_cells: :read,
    sight_snapshot: :read,
    material_snapshot: :read,
    simulation_snapshot: :read,
    canonical_snapshot: :read,
    serve_cached: :read,
    serve_item: :read,
    serve_result: :read,
    subscribe: :read,
    unsubscribe_canonical: :read,
    entries_after: :read,
    canonical_deltas_after: :read,
    shard_info: :read,
    halo_liquid_state: :read,
    city_unit_receipts: :read
  }

  # 动作类除主体类别外还要求的部署开关：动作类 => {开关属性, 开关关闭时的拒绝原因}。
  # 开关的值由调用方从部署配置取来作为属性传入（`authorize/3`），这里只定义"要什么开关"。
  @requirements %{gm_build: {:gm_tools, :gm_disabled}}

  @doc "登记表：消息标签 => 动作类（测试与观测用）。"
  def messages, do: @messages

  @doc "策略表：动作类 => 允许的主体类别（测试与观测用）。"
  def policy, do: @policy

  @doc "部署开关要求：动作类 => {开关属性, 拒绝原因}（测试与观测用）。"
  def requirements, do: @requirements

  # 准备包装本身不是动作，按里面的原消息判定（见 `admit/1`）。
  @wrappers [:prepare_intent, :prepared_intent, :with_character_ctx]

  @doc "准备包装的消息标签（测试用）。"
  def wrappers, do: @wrappers

  @doc """
  主体能否发起这类动作。先看主体类别（`@policy`），再看动作类要求的部署开关（`@requirements`，开关值由 `attributes` 传入）。
  拒绝时打一行 `world_access_denied` 结构化日志，返回 `{:error, :forbidden}` 或开关对应的原因（如 `:gm_disabled`）。
  """
  @spec authorize(principal(), action(), map()) :: :ok | {:error, :forbidden | :gm_disabled}
  def authorize(principal, action, attributes \\ %{}) do
    allowed =
      case Map.fetch!(@policy, action) do
        :any -> true
        kinds -> kind(principal) in kinds
      end

    case {allowed, Map.get(@requirements, action)} do
      {false, _} ->
        deny(principal, action, :forbidden)

      {true, nil} ->
        :ok

      {true, {switch, reason}} ->
        if Map.get(attributes, switch) == true, do: :ok, else: deny(principal, action, reason)
    end
  end

  @doc """
  World 请求入口的准入：消息必须已登记；原始编辑按其携带的主体判定。
  准备包装（`prepare_intent` / `prepared_intent`）按里面的原消息判定，不能借包装绕过。
  """
  @spec admit(term()) :: :ok | {:error, :forbidden | :unregistered_message}
  def admit({:prepare_intent, message}), do: admit(message)
  def admit({:prepared_intent, _keys, message, _decoded}), do: admit(message)
  def admit({:with_character_ctx, _cid, _ctx, message}), do: admit(message)

  def admit(message) do
    tag = tag(message)

    case Map.fetch(@messages, tag) do
      :error -> deny(:unknown, tag, :unregistered_message)
      {:ok, :raw_edit} -> authorize(elem(message, 1), :raw_edit)
      {:ok, _action} -> :ok
    end
  end

  @doc """
  从角色上下文 map 构造受保护区主体：
  - 携带正整数 `guild_id` 且提供 `:guild_permissions`（含空列表）时返回 `{:character, cid, guild_id, perms}`，
    按细粒度职位权限 `:build_on_guild_plot` 裁决 `{:guild, guild_id}` 写权；
  - 仅携带正整数 `guild_id`（旧夹具未提供 `:guild_permissions`）时返回 `{:character, cid, guild_id}`；
  - 否则退回 `{:character, cid}`。
  """
  @spec character_principal(%{
          required(:cid) => integer(),
          optional(:guild_id) => integer() | nil,
          optional(:guild_permissions) => [OrgPermissions.permission()] | MapSet.t() | nil
        }) :: principal()
  def character_principal(%{cid: cid, guild_id: gid, guild_permissions: perms})
      when is_integer(gid) and gid > 0 and (is_list(perms) or is_struct(perms, MapSet)),
      do: {:character, cid, gid, perms}

  def character_principal(%{cid: cid, guild_id: gid}) when is_integer(gid) and gid > 0,
    do: {:character, cid, gid}

  def character_principal(%{cid: cid}), do: {:character, cid}

  @doc """
  主体能否改这些宏格（保护区）。运维与系统不受保护区约束；角色与创世 NPC 只能改野外和自己持有且未冻结的区域。
  只查询、不记日志：玩法挑选落点时用（例如死亡掉落找一格能放的）。要拒绝请求时用 `authorize_cells/4`。
  """
  @spec writable?(principal(), map(), [{integer(), integer(), integer()}]) :: boolean()
  def writable?(principal, _protection, _cells) when principal in [:operator, :system], do: true

  def writable?({:character, cid, guild_id, perms}, protection, cells)
      when is_integer(guild_id) and guild_id > 0 do
    holders =
      if OrgPermissions.has?(perms, :build_on_guild_plot),
        do: [{:character, cid}, {:guild, guild_id}],
        else: [{:character, cid}]

    Protection.permitted?(protection, holders, cells)
  end

  def writable?({:character, cid, _guild_id, _perms}, protection, cells),
    do: Protection.permitted?(protection, {:character, cid}, cells)

  def writable?({:character, cid, guild_id}, protection, cells) when is_integer(guild_id),
    do: Protection.permitted?(protection, [{:character, cid}, {:guild, guild_id}], cells)

  def writable?({:character, cid, nil}, protection, cells),
    do: Protection.permitted?(protection, {:character, cid}, cells)

  def writable?({kind, cid}, protection, cells) when kind in [:character, :genesis],
    do: Protection.permitted?(protection, {:character, cid}, cells)

  # 野怪 / 野外重型冲击主体只可写无主野外格，任何个人/公会/中立行会/保留/冻结保护区一律拒绝。
  def writable?({:mob, _id}, protection, cells),
    do: Protection.permitted?(protection, [], cells)

  @doc "同 `writable?/3`，不可写时记拒绝日志并返回 `{:error, :protected_region | :protected_region_frozen}`。"
  @spec authorize_cells(
          principal(),
          map(),
          [{integer(), integer(), integer()}],
          action() | :commit
        ) ::
          :ok | {:error, :protected_region | :protected_region_frozen}
  def authorize_cells(principal, protection, cells, action) do
    if writable?(principal, protection, cells) do
      :ok
    else
      reason =
        if Protection.any_frozen?(protection, cells),
          do: :protected_region_frozen,
          else: :protected_region

      deny(principal, action, reason)
    end
  end

  @doc """
  提交前的写集检查（执行点 2，由唯一提交入口 `World.Log.append_journal/3` 调用）：本笔写到的每个宏格，主体都必须可写。
  运维与系统不受保护区约束；没有保护区时直接通过。写集 `cells` 是零元函数，只在需要判定时才计算。
  """
  @spec authorize_writes(principal(), map(), (-> Enumerable.t())) ::
          :ok | {:error, :protected_region | :protected_region_frozen}
  def authorize_writes(principal, protection, cells) do
    cond do
      principal in [:operator, :system] -> :ok
      Protection.empty?(protection) -> :ok
      true -> authorize_cells(principal, protection, Enum.to_list(cells.()), :commit)
    end
  end

  defp kind({:character, _cid, _guild_id, _perms}), do: :character
  defp kind({:character, _cid, _guild_id}), do: :character
  defp kind({kind, _cid}), do: kind
  defp kind(kind) when is_atom(kind), do: kind

  # 任务回执等以引用为首元素的消息归为 :reference（与 Closure 登记同口径）。
  defp tag(message) when is_atom(message), do: message
  defp tag(message) when is_tuple(message) and is_reference(elem(message, 0)), do: :reference
  defp tag(message) when is_tuple(message), do: elem(message, 0)

  # 唯一的拒绝出口：所有授权拒绝都经这里，日志字段固定，便于检索与统计。
  defp deny(principal, action, reason) do
    Logger.warning(
      "world_access_denied principal=#{inspect(principal)} action=#{inspect(action)} reason=#{reason}"
    )

    {:error, reason}
  end

  @doc "门禁动态继承地权，野外由放置人管理。"
  def movable_holder(protection, meta) do
    case fixed_region(protection, meta) do
      nil -> {if(meta[:placed_by], do: {:character, meta.placed_by}), false}
      {_, r} -> {r.holder, r[:lifecycle] == :frozen_grace}
    end
  end

  defp fixed_region(protection, meta) do
    Enum.find_value(Map.get(meta, :fixed_cells, []), &Protection.region_at(protection, &1))
  end

  @doc "只裁决开合与改锁，拆建仍走 authorize_cells。"
  def authorize_movable_part(:operator, _, _, _, _), do: :ok

  def authorize_movable_part(p, protection, meta, policy, action)
      when is_tuple(p) and elem(p, 0) == :character do
    movable_access(p, movable_holder(protection, meta), policy, action)
  end

  def authorize_movable_part(_, _, _, _, _), do: {:error, :no_permission}

  @doc "已冻结权属的纯值门禁裁决，供窗口投影复用。"
  def movable_access(p, {holder, frozen}, policy, action) do
    manage =
      case holder do
        {:character, cid} ->
          elem(p, 1) == cid

        {:guild, gid} ->
          Enum.any?([:build_on_guild_plot, :manage_roles], &allowed?(p, {:guild_perm, gid, &1}))

        _ ->
          false
      end

    cond do
      action == :manage and frozen ->
        {:error, :frozen_region}

      manage and not frozen ->
        :ok

      action == :manage ->
        {:error, :no_permission}

      policy.mode == :public or Enum.any?(policy.allow_rules, &allowed?(p, &1)) ->
        :ok

      policy.mode == :org_members and match?({:guild, _}, holder) and allowed?(p, holder) ->
        :ok

      policy.mode == :org_permission and match?({:guild, _}, holder) and
          allowed?(
            p,
            {:guild_perm, elem(holder, 1), policy.required_perm || :build_on_guild_plot}
          ) ->
        :ok

      true ->
        {:error, :locked}
    end
  end

  defp allowed?(p, {:character, cid}), do: elem(p, 1) == cid
  defp allowed?(p, {:guild, id}), do: tuple_size(p) >= 3 and elem(p, 2) == id

  defp allowed?({:character, _, id, perms}, {:guild_perm, id, perm}),
    do: OrgPermissions.has?(perms, perm)

  defp allowed?(_, _), do: false
  @doc "开合只能写入野外或与当前框架同主的未冻结区域。启动、到达与返程均按当时地权判定。"
  def authorize_movable_cells(protection, parent, cells) do
    # 野外放置人只有操作和改锁资格，不能由此取得跨地界的空间写权。
    holders =
      case fixed_region(protection, parent) do
        nil -> []
        {_, r} -> [r.holder]
      end

    cond do
      Protection.permitted?(protection, holders, cells) -> :ok
      Protection.any_frozen?(protection, cells) -> {:error, :protected_region_frozen}
      true -> {:error, :protected_region}
    end
  end
end
