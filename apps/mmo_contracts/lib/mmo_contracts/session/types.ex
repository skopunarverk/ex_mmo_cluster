defmodule MmoContracts.Session.Identity do
  @moduledoc "M1 Identity 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:session_epoch, :scene_id, :scene_epoch]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          session_epoch: non_neg_integer(),
          scene_id: non_neg_integer(),
          scene_epoch: non_neg_integer()
        }
end

defmodule MmoContracts.Session.State do
  @moduledoc "M1 State 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2；Hello 62 扩展单次蹬墙与摸沿翻越状态。"
  @enforce_keys [:position, :velocity, :grounded, :yaw]
  defstruct @enforce_keys ++
              [
                wall_kick_used: 0,
                mantle_phase: 0,
                mantle_ticks_left: 0,
                mantle_target: {0.0, 0.0, 0.0}
              ]
end

defmodule MmoContracts.Session.Profile do
  @moduledoc "M1 Profile 不可变契约值；Hello 50 起追加 4 个动量标量（共 19 个 f64 + fixed_hz）。"
  @enforce_keys [
    :radius,
    :half_height,
    :speed,
    :acceleration,
    :braking,
    :air_braking,
    :friction,
    :braking_friction_factor,
    :air_control,
    :gravity,
    :jump_speed,
    :step_height,
    :snap_distance,
    :skin,
    :slope_radians,
    :mass_kg,
    :ground_slide_friction,
    :air_drag_coeff,
    :max_speed_mps,
    :fixed_hz
  ]
  defstruct @enforce_keys

  @doc "标准 M0 角色移动物理默认参数（字符串键，供 `Scene.config!/1` 与动态世界模板单一真源复用）。"
  @spec default_map() :: %{String.t() => number()}
  def default_map do
    %{
      "radius" => 0.35,
      "half_height" => 0.9,
      "speed" => 8.0,
      "acceleration" => 20.48,
      "braking" => 20.0,
      "air_braking" => 15.0,
      "friction" => 8.0,
      "braking_friction_factor" => 2.0,
      "air_control" => 0.35,
      "gravity" => 9.8,
      "jump_speed" => 7.0,
      "step_height" => 1.0,
      "snap_distance" => 0.2,
      "skin" => 0.01,
      "slope_radians" => 0.7812980937412168,
      "mass_kg" => 70.0,
      "ground_slide_friction" => 8.0,
      "air_drag_coeff" => 0.015,
      "max_speed_mps" => 30.0,
      "fixed_hz" => 60
    }
  end

  @doc "返回允许通过外部配置覆写的移动物理标量字符串键到原子键映射表（排除固定步频 `fixed_hz`）。"
  @spec scalar_key_map() :: %{String.t() => atom()}
  def scalar_key_map do
    default_map()
    |> Map.delete("fixed_hz")
    |> Map.new(fn {k, _v} -> {k, String.to_existing_atom(k)} end)
  end

  @doc "构造标准 M0 `%MmoContracts.Session.Profile{}`，支持以 map 或 keyword 覆盖单项标量。"
  @spec default(map() | keyword()) :: %__MODULE__{}
  def default(overrides \\ %{}) do
    base =
      Map.new(default_map(), fn {k, v} -> {String.to_existing_atom(k), v} end)

    merged =
      Enum.reduce(overrides, base, fn {k, v}, acc ->
        key = if is_binary(k), do: String.to_existing_atom(k), else: k
        val = if key == :fixed_hz, do: v, else: v / 1
        Map.put(acc, key, val)
      end)

    struct!(__MODULE__, merged)
  end
end

defmodule MmoContracts.Session.Hello do
  @moduledoc "M1 Hello 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:protocol_version, :kernel_id, :profile_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.Join do
  @moduledoc "M1 Join 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:request_id, :username, :token, :cid, :scene_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SessionStart do
  @moduledoc "M1 SessionStart 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2；Hello 55 尾部追加 timeline_origin_us；Hello 73 尾部追加 shard_id。"
  @enforce_keys [
    :identity,
    :entity_id,
    :entity_epoch,
    :server_tick,
    :server_time_us,
    :content_version,
    :collision_revision,
    :baseline_transaction_seq,
    :state,
    :profile
  ]
  defstruct @enforce_keys ++ [timeline_origin_us: 0, shard_id: 0]
end

defmodule MmoContracts.Session.Ready do
  @moduledoc "M1 Ready 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2；Hello 73 尾部追加 shard_id。"
  @enforce_keys [:identity, :baseline_transaction_seq, :collision_revision]
  defstruct @enforce_keys ++ [shard_id: 0]
end

defmodule MmoContracts.Session.InputStart do
  @moduledoc "M1 InputStart 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2；Hello 73 尾部追加 shard_id。"
  @enforce_keys [
    :identity,
    :anchor_tick,
    :transaction_seq,
    :collision_revision,
    :state,
    :origin_tick,
    :first_input_seq,
    :prediction_lead_ticks
  ]
  defstruct @enforce_keys ++ [shard_id: 0]
end

defmodule MmoContracts.Session.TimeProbe do
  @moduledoc "M1 TimeProbe 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:request_id, :client_send_us]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TimeReply do
  @moduledoc "M1 TimeReply 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:request_id, :client_send_us, :server_receive_us, :server_send_us, :server_tick]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.EntityEnter do
  @moduledoc """
  M1 EntityEnter 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。
  `kind`（协议 16 起，末尾 1 字节）：0 = 玩家，1 = NPC；真值是 characters 表的 kind 列。
  阵营 P1（协议 39，kind 之后）：`name`、`guild_name`、`nation_name`（无则空串）、`relation`（`MmoContracts.Relation.code/1`）、
  `relation_source`（玩家悬停名牌时看到的来源文字）。关系按本条消息的观察者计算（Voxim Docs/Factions.md §3）。
  """
  @enforce_keys [
    :identity,
    :entity_id,
    :entity_epoch,
    :interest_generation,
    :server_tick,
    :state,
    :kind,
    :name,
    :guild_name,
    :nation_name,
    :relation,
    :relation_source,
    :life_generation,
    :body_status
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.EntityLeave do
  @moduledoc "M1 EntityLeave 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:identity, :entity_id, :entity_epoch, :interest_generation, :server_tick]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.Transfer do
  @moduledoc "同一角色在公共时间线上移交的不可变切点；Hello 55 尾部追加 timeline_origin_us；Hello 73 尾部追加目标分片 shard_id。"
  @enforce_keys [
    :identity,
    :next_identity,
    :cut_tick,
    :processed_input_seq,
    :transaction_seq,
    :collision_revision,
    :state
  ]
  defstruct @enforce_keys ++ [timeline_origin_us: 0, shard_id: 0]
end

defmodule MmoContracts.Session.SessionEnd do
  @moduledoc "M1 SessionEnd 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。"
  @enforce_keys [:identity, :reason]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.BodyState do
  @moduledoc "魔法增量 4（Hello 26）：本人身体的推导视图（生命、状态、核心/皮肤温度、伤病）；Hello 29 追加蛋白质储备 protein_g（g）；Hello 30 追加可恢复生命 recoverable（生命条另一色的那一截）。真值在 Scene 的 SceneServer.Body。"
  @enforce_keys [:identity, :life, :recoverable, :status, :core_k, :skin_k, :injuries, :protein_g]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.BodyInjury do
  @moduledoc "BodyState 的一条伤病：标签（如 trauma.thermal.burn）、严重度 1..、愈合进度 0..100 %（Hello 29；不愈合的伤病为 0）、剩余愈合秒数估算 remaining_s（Hello 30；−1 停止：营养为 0，−2 停止：速率为 0，不愈合的伤病为 0）。复活 debuff（Hello 31 起出现，线格式不变）：`recovery.weakness`、`nervous.daze` 的愈合进度 = 已过时间比例，remaining_s = 剩余秒数。"
  @enforce_keys [:tag, :severity, :heal, :remaining_s]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ProjectileHit do
  @moduledoc "全局系统功能 Hello37：World 命中事务与 Player 已接纳的局部热能收据，双方字段一致；身体状态仍由 BodyState 表达。"
  @enforce_keys [
    :identity,
    :world_seq,
    :projectile_seq,
    :projectile_n,
    :source_id,
    :source_life,
    :target_id,
    :target_life,
    :q_j,
    :position
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ToolState do
  @moduledoc "Global system Hello35：准星人物确认或机械命中回执。source_id=0 为只读确认；有来源则双方共享动作与目标生命身份。"
  @enforce_keys [
    :identity,
    :request_id,
    :source_id,
    :source_session,
    :source_life,
    :action_seq,
    :target_id,
    :target_life,
    :part,
    :life,
    :recoverable
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.Say do
  @moduledoc "全局对话 Hello40 / Hello58：已鉴权角色的发言意图；channel 0 = 附近公开（0 目标为附近公开），1 = 密语私聊；0 会话为新话题。"
  @enforce_keys [:identity, :request_id, :target_id, :conversation_id, :text]
  defstruct @enforce_keys ++ [channel: 0]
end

defmodule MmoContracts.Session.Speech do
  @moduledoc "全局对话 Hello40 / Hello58：权威发言；identity 是接收者，conversation_id/turn 是事件唯一键；channel 0 = 附近公开，1 = 密语私聊。"
  @enforce_keys [
    :identity,
    :conversation_id,
    :turn,
    :speaker_id,
    :speaker_epoch,
    :speaker_kind,
    :speaker_name,
    :target_id,
    :at_ms,
    :text
  ]
  defstruct @enforce_keys ++ [channel: 0]
end

defmodule MmoContracts.Session.SayResult do
  @moduledoc "全局对话 Hello40 / Hello58：request_id 关联受理回执；reason=ok 表示排入当时听众的可靠出口，密语新增 target_offline / invalid_target。"
  @enforce_keys [:identity, :request_id, :conversation_id, :turn, :reason]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WalletQuery do
  @moduledoc "全局经济 Hello46：已鉴权角色查询自身权威基础货币余额（底层中性字段，玩家层默认显示为维尔 / Vael）。"
  @enforce_keys [:identity, :request_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WalletState do
  @moduledoc "全局经济 Hello46：服务端权威基础货币余额快照；balance 为非负整数最小单位，revision 随账本入账单调递增。"
  @enforce_keys [:identity, :balance, :revision]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TradeAsset do
  @moduledoc "交易报价，材料沿用固定 13 字节，成品物件附加槽材料串。"
  @enforce_keys [:kind, :id, :amount]
  defstruct [:kind, :id, :amount, slots_text: ""]

  @doc "报价合并与线协议共用的数量域。"
  def valid_amount?(1, n), do: n in 1..0xFFFFFFFFFFFFFFFF
  def valid_amount?(2, n), do: n in 1..0xFFFFFFFF

  @doc "单条资产的数值与槽字段域。"
  def valid?(%__MODULE__{kind: 1, id: id, amount: n, slots_text: text}),
    do: id in 1..0xFFFFFFFF and valid_amount?(1, n) and text in ["", nil]

  def valid?(%__MODULE__{kind: 2, id: id, amount: n, slots_text: text}),
    do:
      id in 1..65535 and valid_amount?(2, n) and is_binary(text) and byte_size(text) <= 128 and
        String.valid?(text)

  def valid?(_), do: false
end

defmodule MmoContracts.Session.TradeAction do
  @moduledoc """
  全局经济 Hello47：面对面双边交易上行操作（含单向给予）。
  action: 1=invite, 2=accept, 3=set_offer, 4=lock, 5=confirm, 6=cancel。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :trade_id,
    :action,
    :target_id,
    :revision,
    :currency,
    :assets
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TradeUpdate do
  @moduledoc """
  全局经济 Hello47：面对面交易双端视角推送；每方收到以自己为 self、对端为 peer 的不可变快照。
  state: 1=invited, 2=negotiating, 3=locked, 4=settled, 5=cancelled。
  """
  @enforce_keys [
    :identity,
    :trade_id,
    :state,
    :revision,
    :peer_id,
    :peer_name,
    :self_currency,
    :self_assets,
    :peer_currency,
    :peer_assets,
    :self_locked,
    :peer_locked,
    :self_confirmed,
    :peer_confirmed,
    :tax_bps,
    :reason
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.TradeResult do
  @moduledoc """
  全局经济 Hello47：与 TradeAction.request_id 关联的受理/结算回执。
  status: 0=ok, 1=rejected, 2=settled, 3=failed。
  """
  @enforce_keys [:identity, :request_id, :trade_id, :status, :reason, :world_seq]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketOrderEntry do
  @moduledoc """
  全局经济 Hello48：区域订单簿单条挂单快照。
  side: 1=buy, 2=sell；asset_kind: 1=material；owner_kind: 1=character, 2=npc_seed。
  """
  @enforce_keys [
    :order_id,
    :side,
    :asset_kind,
    :asset_id,
    :unit_pack,
    :unit_price,
    :qty_remaining,
    :owner_kind,
    :expires_at_ms
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketDeliveryEntry do
  @moduledoc """
  全局经济 Hello48 / Hello56：区域市集与打包合约共用待领交付箱单条条目。
  source_kind: 1=buy_fill, 2=sell_cancel, 3=sell_expired, 4=sell_refund,
               5=contract_offer, 6=contract_ask, 7=contract_refund。
  """
  @enforce_keys [:delivery_id, :asset_kind, :asset_id, :amount, :source_kind]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketQuery do
  @moduledoc "全局经济 Hello48：查询指定枢纽的订单簿、本人挂单与待领交付箱；asset_kind=0 表示不过滤。"
  @enforce_keys [:identity, :request_id, :hub_id, :asset_kind, :asset_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketView do
  @moduledoc "全局经济 Hello48：区域市集盘口与个人待领交付箱快照。"
  @enforce_keys [
    :identity,
    :request_id,
    :hub_id,
    :buy_orders,
    :sell_orders,
    :my_orders,
    :deliveries,
    :broker_fee_bps,
    :sales_tax_bps
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketAction do
  @moduledoc """
  全局经济 Hello48：区域订单簿市场上行操作。
  action: 1=place_buy, 2=place_sell, 3=instant_buy, 4=instant_sell, 5=cancel_order, 6=claim_delivery。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :hub_id,
    :action,
    :order_id,
    :asset_kind,
    :asset_id,
    :unit_price,
    :quantity
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.MarketResult do
  @moduledoc """
  全局经济 Hello48：与 MarketAction.request_id 关联的受理/成交回执。
  status: 0=ok, 1=rejected, 2=failed。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :status,
    :reason,
    :order_id,
    :filled_qty,
    :balance,
    :world_seq
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SpellEntry do
  @moduledoc "全局系统功能 Hello50：角色云端法术书单条已保存咒语。"
  @enforce_keys [:spell_id, :name, :program, :catalog_digest, :updated_at_ms]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SkillBarSlot do
  @moduledoc """
  全局系统功能 Hello50：角色 9 格战斗技能栏单格定义。
  kind: 0=Empty, 1=Tool (tool_id>0), 2=Preset (preset_id 1..64B), 3=Mine (spell_id>0)。
  """
  @enforce_keys [:kind, :tool_id, :spell_id, :preset_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SpellBookState do
  @moduledoc "全局系统功能 Hello50：服务端权威云端法术书与 9 格战斗技能栏完整快照。"
  @enforce_keys [:identity, :request_id, :max_spells, :spells, :has_skill_bar, :skill_bar]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SpellBookAction do
  @moduledoc """
  全局系统功能 Hello50：云端法术书与战斗技能栏上行操作。
  action: 0=list, 1=create, 2=update, 3=delete, 4=save_skill_bar。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :action,
    :spell_id,
    :name,
    :catalog_digest,
    :program,
    :skill_bar
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SpellBookResult do
  @moduledoc """
  全局系统功能 Hello50：与 SpellBookAction.request_id 关联的受理回执。
  action: 0..4；status: 0=ok, 1=rejected。
  """
  @enforce_keys [:identity, :request_id, :action, :status, :reason, :spell_id, :updated_at_ms]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractEntry do
  @moduledoc """
  全局经济 Hello56（切片 E4b）：单条多物料打包合约快照。
  status: 1=open, 2=completed, 3=cancelled, 4=expired；assignee_cid=0 表示公开合约。
  """
  @enforce_keys [
    :contract_id,
    :status,
    :issuer_cid,
    :issuer_name,
    :assignee_cid,
    :offer_currency,
    :ask_currency,
    :offer_assets,
    :ask_assets,
    :expires_at_ms
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractQuery do
  @moduledoc """
  全局经济 Hello56（切片 E4）：查询指定枢纽的可见合约列表与声望/费率/金库摘要。
  scope: 0=all_visible, 1=public, 2=mine, 3=assigned_to_me。
  """
  @enforce_keys [:identity, :request_id, :hub_id, :scope]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractView do
  @moduledoc """
  全局经济 Hello56（切片 E4）：指定枢纽的声望档位、有效费率、公会税、金库余额与可见合约快照。
  standing_tier: 0=hostile, 1=unfriendly, 2=neutral, 3=amiable, 4=friendly, 5=honored。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :hub_id,
    :reputation_score,
    :standing_tier,
    :broker_fee_bps,
    :sales_tax_bps,
    :guild_tax_bps,
    :hub_org_share_bps,
    :hub_org_balance,
    :guild_org_balance,
    :contracts
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractAction do
  @moduledoc """
  全局经济 Hello56（切片 E4b）：多物料打包合约上行操作。
  action: 1=create, 2=accept, 3=cancel。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :hub_id,
    :action,
    :contract_id,
    :assignee_cid,
    :offer_currency,
    :ask_currency,
    :offer_assets,
    :ask_assets,
    :ttl_hours
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ContractResult do
  @moduledoc """
  全局经济 Hello56（切片 E4b）：与 ContractAction/ContractQuery.request_id 关联的受理回执。
  status: 0=ok, 1=rejected, 2=failed。
  """
  @enforce_keys [:identity, :request_id, :status, :reason, :contract_id, :balance, :world_seq]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.NpcStatus do
  @moduledoc """
  全局对话 Hello58：NPC 当前活动与思考中状态投影（仅控制流推送给同 Scene 可用玩家）。
  flags: bit 0 = thinking (0/1)；activity: 当前活动简短中文短语（UTF-8 <= 128 bytes，空闲为空串）。
  """
  @enforce_keys [:identity, :entity_id, :entity_epoch, :flags, :activity]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WorldClock do
  @moduledoc """
  全局系统功能 Hello60：服务端权威昼夜世界钟参数（kind 35，可靠 `:control` 流，按到达顺序生效）。
  `day_duration_s` 为一游戏日对应的现实秒数（默认 4200 = 70 分钟），客户端按精确整数向下取整除模算 `Time of Day`，
  不再持有本地纪元／昼夜时长常量。
  """
  @enforce_keys [:identity, :epoch_us, :game0_us, :day_duration_s, :offset_us]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WeatherSample do
  @moduledoc """
  全局系统功能 Hello60：参考海拔 `z_ref` 的宏观背景天气与四季呈现语义样本（137 B）。
  不含任何气候模型私有状态（无 `regime`/`segment_index`）；`wind_direction_deg`（mod 360）与
  `season_phase`（mod 4）为循环量，客户端插值必须走最短弧。
  """
  @enforce_keys [
    :month,
    :air_temperature_c,
    :precipitation_mm_per_h,
    :snow_share,
    :wind_direction_deg,
    :wind_speed_mps,
    :wind_gust_intensity,
    :cloud_coverage,
    :fog,
    :dust,
    :thunder_lightning,
    :season_phase,
    :season_spring,
    :season_summer,
    :season_autumn,
    :season_winter,
    :season_frost,
    :season_aridity
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.WeatherFrame do
  @moduledoc """
  全局系统功能 Hello60：服务端权威天气语义关键帧区间 `[t0_us, t1_us]`（kind 36，可靠 `:control` 流）。
  `source`: `0 = natural`（自然演化），`1 = override`（GM／事件覆写）。
  依赖有序 `:control` 流“最后到达即生效”，不附带跨进程全局单调 revision。
  """
  @enforce_keys [:identity, :source, :t0_us, :t1_us, :from, :to]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.FloatingIslandState do
  @moduledoc """
  全局系统功能 Hello62：服务端权威浮空岛锚点与换泊状态（kind 37，可靠 `:control` 流）。
  - `island_id`: 浮空岛世界标识（1..64 B UTF-8，如 `"galaxia"`）；
  - `active_step`: 当前已生效换泊步号；
  - `anchor_x / anchor_y / anchor_z`: 主世界对齐锚点（严格 16 m 整除，canonical 米）；
  - `next_move_at_us`: 下次预定换泊的 Unix 微秒时刻；
  - `flags`: bit 0 = active（1 激活，0 停用）。
  客户端收到后零网格重建平移 `FloatingIslandRoot`，并按 `island_id` 懒初始化外部浮空岛域。
  """
  @enforce_keys [
    :identity,
    :island_id,
    :active_step,
    :anchor_x,
    :anchor_y,
    :anchor_z,
    :next_move_at_us,
    :flags
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.VehicleCell do
  @moduledoc "Hello 66 局部米格坐标、目录材质与功能编号。"
  @enforce_keys [:x, :y, :z, :material, :role]
  defstruct @enforce_keys

  # 只追加，编号与列表位置一一对应。
  @roles ~w(
    hull keel railing ornament glass lantern furnace_wall fuel battery switch switch_port switch_starboard
    conductor thruster thruster_port thruster_starboard rotor_fl rotor_fr rotor_rl rotor_rr duct
    repulsor_fl repulsor_fr repulsor_rl repulsor_rr anima generator track_pod helm rigging envelope envelope_stripe fin
  )a |> Enum.with_index() |> Map.new()
  @doc "将本地功能角色投影为冻结的线编号。"
  def role_id(role), do: Map.fetch!(@roles, role)
end

defmodule MmoContracts.Session.VehicleAction do
  @moduledoc "Hello 66 载具请求，操作者由会话决定。"
  @enforce_keys [
    :identity,
    :request_id,
    :vehicle_id,
    :action_kind,
    :target_id,
    :surge,
    :yaw,
    :heave,
    :value,
    :flags
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.VehicleActionResult do
  @moduledoc "Hello 66 载具动作回执，生成成功时返回新船号。"
  @enforce_keys [:identity, :request_id, :vehicle_id, :action_kind, :ok, :reason]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.VehicleEnter do
  @moduledoc "Hello 66 进入视野的载具与完整局部网格。"
  @enforce_keys [
    :identity,
    :vehicle_id,
    :spec_id,
    :name,
    :vehicle_kind,
    :server_tick,
    :pos,
    :vel,
    :yaw_rad,
    :pitch_rad,
    :roll_rad,
    :helm_holder_cid,
    :grounded,
    :cells
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.VehicleRider do
  @moduledoc "与船体同拍的甲板局部姿态。"
  @enforce_keys [:cid, :local_pos, :local_yaw_rad]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.VehicleState do
  @moduledoc "Hello 78 载具绝对状态、能量遥测与乘员。"
  @enforce_keys [
    :identity,
    :vehicle_id,
    :server_tick,
    :pos,
    :vel,
    :yaw_rad,
    :pitch_rad,
    :roll_rad,
    :helm_holder_cid,
    :grounded,
    :flags,
    :port_rpm,
    :starboard_rpm,
    :lift_current_a,
    :repulsor_q,
    :repulsor_potential_j,
    :attraction_reserve_j,
    :substrate_kind,
    :riders
  ]
  defstruct @enforce_keys

  @doc "单艘载具可复制的最大乘员数。"
  def max_riders, do: 32
end

defmodule MmoContracts.Session.VehicleLeave do
  @moduledoc "Hello 66 离开视野，原因依次为删除、移交、超距。"
  @enforce_keys [:identity, :vehicle_id, :reason]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ItemStackEntry do
  @moduledoc "Hello 67 物品堆叠条目（含服务端权威派生显示名与威力）。"
  @enforce_keys [:item_id, :slots_text, :count, :name, :power]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ItemQuery do
  @moduledoc "Hello 67 查询当前角色权威物品库存。"
  @enforce_keys [:identity, :request_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ItemInventoryState do
  @moduledoc "Hello 67 角色权威物品库存快照。"
  @enforce_keys [:identity, :request_id, :items]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ItemCraftAction do
  @moduledoc "Hello 67 制作/锻造物品意图（has_station=1 时校验站台坐标与温度）。"
  @enforce_keys [
    :identity,
    :request_id,
    :item_id,
    :slots_text,
    :has_station,
    :station_x,
    :station_y,
    :station_z
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ItemActionResult do
  @moduledoc "Hello 67 物品制作回执（冷锻台返回明确失败原因）。"
  @enforce_keys [:identity, :request_id, :ok, :reason, :item_id, :name, :count, :world_seq]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.RemoteSurfaceQuery do
  @moduledoc "沿权威眼点查询首面，唯一用途 1 为远程显现。"
  @enforce_keys [:identity, :request_id, :purpose, :direction]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.RemoteSurfaceResult do
  @moduledoc "首面观察结果。拒绝时只保留身份、请求号和原因。"
  @enforce_keys [:identity, :request_id, :reason]
  defstruct @enforce_keys ++
              [
                ok: 0,
                world_seq: 0,
                micro_x: 0,
                micro_y: 0,
                micro_z: 0,
                granularity: 0,
                material: 0,
                owner_birth: 0,
                owner_occurrence: 0,
                incarnation: 0,
                hit_point: {0.0, 0.0, 0.0},
                hit_normal: {0.0, 0.0, 0.0},
                distance_m: 0.0
              ]
end

defmodule MmoContracts.Session.ForgeProgress do
  @moduledoc "热锻提交后的单件进度。满工时仍须等待 ItemActionResult 确认入库。"
  @enforce_keys [
    :identity,
    :request_id,
    :item_id,
    :station_x,
    :station_y,
    :station_z,
    :station_kelvin,
    :blank_kelvin,
    :min_kelvin,
    :work_ms,
    :required_ms,
    :world_seq
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ProspectAction do
  @moduledoc "地脉透视施法意图，服务端采用权威脚点。"
  @enforce_keys [:identity, :request_id, :origin_x, :origin_y, :origin_z]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ProspectCell do
  @moduledoc "地脉透视显像的权威宏格坐标与矿材。"
  @enforce_keys [:x, :y, :z, :material_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ProspectResult do
  @moduledoc "Hello 70 地脉透视单播回执，world_seq 为扫描时的权威事务序号，拒绝时为零。"
  @enforce_keys [
    :identity,
    :request_id,
    :ok,
    :reason,
    :world_seq,
    :duration_ms,
    :radius_m,
    :cells
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.CreativeLicenseAction do
  @moduledoc "蓝图商业授权与法术抄本交易意图（1 设价、2 买授权、3 查授权、4 买抄本、5 上下架抄本、6 查抄本报价）。"
  @enforce_keys [
    :identity,
    :request_id,
    :action,
    :target_id,
    :target_cid,
    :mode,
    :price,
    :spell_name
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.CreativeLicenseResult do
  @moduledoc "蓝图授权与法术抄本交易回执，仅购买抄本可返回副本 ID。"
  @enforce_keys [
    :identity,
    :request_id,
    :action,
    :ok,
    :reason,
    :target_id,
    :mode,
    :price,
    :licensed,
    :new_spell_id
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SovereigntyZoneEntry do
  @moduledoc "Hello 68 国家主权 32 m 行政单位格条目（与服务端全服统一 32 m 归属单位一致）。"
  @enforce_keys [
    :zx,
    :zz,
    :zone_id,
    :security_tier,
    :sovereign_id,
    :tax_bps,
    :name,
    :sovereign_name
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SovereigntyHubEntry do
  @moduledoc "Hello 68 零安实体主权核心（SovHub）实时投影条目。"
  @enforce_keys [
    :hub_id,
    :zone_id,
    :zone_name,
    :alliance_id,
    :alliance_name,
    :state,
    :fuel_units,
    :base_hourly_fuel,
    :effective_hourly_fuel,
    :alliance_hub_count,
    :vuln_start_utc,
    :vuln_end_utc,
    :anchor_x,
    :anchor_z,
    :can_manage,
    :can_contest,
    :next_transition_text
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.GuildWarEntry do
  @moduledoc "Hello 68 公会/联盟正式宣战实时条目。"
  @enforce_keys [
    :war_id,
    :attacker_org_id,
    :defender_org_id,
    :attacker_name,
    :defender_name,
    :state,
    :weekly_fee,
    :locked_hostile,
    :can_renew,
    :phase_timer_text
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.FrozenPlotEntry do
  @moduledoc "Hello 68 主权失守后进入 7 天冻结宽限期的保护区条目。"
  @enforce_keys [
    :grace_id,
    :zone_name,
    :holder_label,
    :bounds_text,
    :grace_remaining_hours,
    :can_evacuate
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.PlotVaultEntry do
  @moduledoc "Hello 68 已通过 VXPL 无损封存入安全寄存库的地块包只读条目。"
  @enforce_keys [:vault_id, :zone_name, :label, :block_count, :payload_bytes, :reason_text]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SovereigntyQuery do
  @moduledoc "Hello 68 查询当前世界的 32 m 主权分区、SovHub、宣战、冻结地块与寄存库快照。"
  @enforce_keys [:identity, :request_id, :world_id, :zone_x, :zone_z, :radius_units]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SovereigntyView do
  @moduledoc "Hello 68 主权权威视图快照（驱动客户端大地图非方形主权叠加、32 m 过境横幅与主权指挥台）。"
  @enforce_keys [
    :identity,
    :request_id,
    :world_id,
    :actor_chain_text,
    :can_declare_war,
    :current_utc_hour,
    :zones,
    :hubs,
    :wars,
    :frozen_plots,
    :vaults
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SovereigntyAction do
  @moduledoc """
  Hello 68 主权指挥台操作意图。动作 1 至 9 依次为补燃料、争夺、宣战、续费、撤离、重摆、圈地、退地、锚定。
  动作 9 的 target_id 为分区，amount 为联盟付费初始燃料，param_a / param_b 为 X / Z，
  text_param 为十进制整数 Y（空串表示零）。成功回执的 target_id 为新核心 ID。
  """
  @enforce_keys [
    :identity,
    :request_id,
    :world_id,
    :action,
    :target_id,
    :amount,
    :param_a,
    :param_b,
    :text_param
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.SovereigntyResult do
  @moduledoc "Hello 68 主权指挥台操作权威回执。"
  @enforce_keys [:identity, :request_id, :ok, :action, :reason, :target_id, :balance]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrgMemberEntry do
  @moduledoc "组织治理成员条目。"
  @enforce_keys [:cid, :name, :role_id, :role_name, :priority, :is_leader]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrgRoleEntry do
  @moduledoc "组织治理职位条目。"
  @enforce_keys [:role_id, :system_key, :name, :priority, :is_default, :permissions_mask]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrgStandingEntry do
  @moduledoc "组织治理外交条目。"
  @enforce_keys [:target_org_id, :target_name, :target_kind, :relation, :locked]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrgDirectoryEntry do
  @moduledoc "组织治理目录条目。"
  @enforce_keys [:org_id, :name, :kind, :sovereign_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrgQuery do
  @moduledoc "组织治理查询。"
  @enforce_keys [:identity, :request_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrgView do
  @moduledoc "组织治理权威视图。"
  @enforce_keys [
    :identity,
    :request_id,
    :guild_id,
    :guild_name,
    :guild_tax_bps,
    :guild_treasury,
    :alliance_id,
    :alliance_name,
    :alliance_kind,
    :alliance_treasury,
    :is_alliance_executor,
    :my_role_id,
    :my_role_name,
    :my_permissions_mask,
    :members,
    :roles,
    :standings,
    :known_orgs
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrgAction do
  @moduledoc "组织治理动作。"
  @enforce_keys [:identity, :request_id, :action, :target_id, :secondary_id, :value, :text_param]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrgResult do
  @moduledoc "组织治理回执。"
  @enforce_keys [:identity, :request_id, :ok, :action, :reason, :target_id, :balance]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.EquipmentQuery do
  @moduledoc "Hello 68 角色装备查询。"
  @enforce_keys [:identity, :request_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.EquipmentAction do
  @moduledoc "Hello 68 角色装备意图。"
  @enforce_keys [:identity, :request_id, :action, :slot, :item_id, :slots_text]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.EquipmentSlotEntry do
  @moduledoc "Hello 68 角色装备槽位条目。"
  @enforce_keys [
    :slot,
    :item_id,
    :slots_text,
    :name,
    :holdable_id,
    :category,
    :mass_kg,
    :power,
    :armor,
    :insulation_clo,
    :thermal_shield
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.EquipmentState do
  @moduledoc "Hello 68 角色装备权威快照。"
  @enforce_keys [
    :identity,
    :request_id,
    :ok,
    :reason,
    :slots,
    :attack_power,
    :mining_power,
    :total_armor,
    :damage_reduction_pct,
    :head_armor,
    :torso_armor,
    :legs_armor,
    :total_clo,
    :warmth_score,
    :comfort_min_c,
    :heat_resist_pct,
    :total_mass_kg,
    :move_speed_factor,
    :coherence_bonus,
    :energy_cap_bonus_j
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ItemUseAction do
  @moduledoc "Hello 68 使用一件成品的意图。"
  @enforce_keys [:identity, :request_id, :item_id, :slots_text]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ActiveEffectEntry do
  @moduledoc "限时效果的剩余游戏秒与属性。"
  @enforce_keys [
    :effect_id,
    :effect_name,
    :remaining_s,
    :duration_s,
    :heal_rate_mult,
    :warmth_clo_bonus,
    :heat_resist_bonus_pct,
    :armor_bonus,
    :coherence_bonus
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ActiveEffectsState do
  @moduledoc "角色限时效果与合计，主动推送请求号为零。"
  @enforce_keys [
    :identity,
    :request_id,
    :ok,
    :reason,
    :effects,
    :total_heal_rate_mult,
    :total_warmth_clo_bonus,
    :total_heat_resist_bonus_pct,
    :total_armor_bonus,
    :total_coherence_bonus
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ServiceEndpointEntry do
  @moduledoc "Hello 69 统一服务入口条目（carrier_kind: 1物理锚点/2功能NPC；service_kind: 1市集/2冒险者公会）。"
  @enforce_keys [
    :endpoint_id,
    :carrier_kind,
    :service_kind,
    :target_id,
    :label,
    :reach_m,
    :carrier_entity_id,
    :core_x,
    :core_y,
    :core_z
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ServiceDirectoryQuery do
  @moduledoc "Hello 69 查询当前 Scene 的统一服务入口目录（物理设施锚点 + 功能 NPC）。"
  @enforce_keys [:identity, :request_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.ServiceDirectory do
  @moduledoc "Hello 69 当前 Scene 存活服务入口目录快照。"
  @enforce_keys [:identity, :request_id, :endpoints]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrderCommissionEntry do
  @moduledoc "Hello 69 冒险者公会委托板单条委托快照。"
  @enforce_keys [
    :commission_key,
    :title,
    :region_name,
    :issuer_name,
    :description,
    :min_rank,
    :gross_bounty,
    :service_fee_bps,
    :reputation_reward,
    :party_shared_rep,
    :accepted,
    :ready_to_turn_in,
    :objectives_text
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrderBoardQuery do
  @moduledoc "Hello 69 查询公共行会（冒险者公会）档案与委托板。"
  @enforce_keys [:identity, :request_id, :target_id]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrderBoardView do
  @moduledoc "Hello 69 公共行会成员档案与委托板权威投影。"
  @enforce_keys [
    :identity,
    :request_id,
    :order_id,
    :order_name,
    :character_name,
    :political_chain,
    :registered,
    :rank,
    :reputation,
    :suspended,
    :in_enclave,
    :enclave_name,
    :commissions
  ]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrderBoardAction do
  @moduledoc "Hello 69 公共行会动作（action: 1注册/2晋升/3接取委托/4交付委托）。"
  @enforce_keys [:identity, :request_id, :target_id, :action, :commission_key]
  defstruct @enforce_keys
end

defmodule MmoContracts.Session.OrderBoardResult do
  @moduledoc "Hello 69 公共行会动作回执。"
  @enforce_keys [:identity, :request_id, :ok, :reason, :rank, :reputation, :payout, :balance]
  defstruct @enforce_keys
end
