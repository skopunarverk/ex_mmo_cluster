defmodule MmoContracts.Session.Codec do
  # Hello 50：动量切片 1a——Session.Profile 追加 mass_kg / ground_slide_friction / air_drag_coeff / max_speed_mps
  # （122 B → 154 B，profile_id 前缀升 voxim-profile-v2）；Movement.InputFrame 末字节改为 action_flags（bit 0=jump, bit 1=brace）。
  # Hello 51：动量切片 2——Movement.Codec 新增 kind 5 `Movement.Impulse`（65 B 载荷，走可靠 `:voxel` 流）；
  #           Voxel.Relocate（kind 6）末尾追加 `flags: :u8`（bit 0 清除待应用冲量，默认 1；bit 1 保留现有速度，默认 0）。
  # Hello 52：动量切片 3b——Voxel.Codec 结构 `coupling_mask` 开放位 4（`:contact`）与位 5（`:rate`），
  #           `PropertyBatch.bursts`（69 B 不变）扩展 `source = 2`（`:mechanical_impact`，用于结构/体素机械撞击广播）。
  # Hello 53：动量切片 3c（C4）——Voxel.CollisionApplied 末尾追加 `solid_ops`（LE `SolidOp` 数组），
  #           Voxel.CanonicalBootstrap 与 Voxel.CollisionWindow 末尾追加 `solids`（LE 60 B `SolidCollider` 数组）。
  # Hello 54：合并 master 云端法术书与 9 格战斗技能栏帧（control 流 kind 27..29：SpellBookState / SpellBookAction / SpellBookResult），
  #           与动量切片 Hello 50..53 全量线契约并存。
  # Hello 55：动量切片 4b（C5）——SessionStart 与 Transfer 尾部追加 timeline_origin_us:u64（+8 B BE）；
  #           SolidCollider / SolidOp（LE）扩展 motion_kind:u8（0=static 61 B / 1=linear 101 B / 2=revolute 141 B）。
  # Hello 56：经济切片 E4——新增 control 流 kind 30..33（ContractQuery / ContractView / ContractAction / ContractResult）
  #           承载阵营声望/费率/金库摘要与 EVE 式多物料打包合约；MarketDeliveryEntry.source_kind 开放 5..7 承载合约交割与退货。
  # Hello 57：动量切片 4——voxim-blocking-v3 纳入表面响应表与每材质 surface_class、冰面滑行、软垫减伤与纯水体阻力。
  # Hello 58：对话扩展——Session.Say（kind 15）与 Session.Speech（kind 16）末尾追加 channel: :u8（0=附近公开，1=密语私聊），
  #           Session.SayResult（kind 17）新增 target_offline / invalid_target，新增 control 流 kind 34 Session.NpcStatus。
  # Hello 59：PropertyBatch 结构记录的 anchor_type 开放 2（施法者身体）；记录字节布局不变。
  # Hello 60：全服权威天气与世界钟（control 流 kind 35..36：WorldClock / WeatherFrame；新增 `:i64` 线类型；
  #           WorldClock 使用 `day_duration_s: :u32` 精确支持 70 分钟游戏日，WeatherFrame 携带四季与时空平滑语义）。
  # Hello 61：大窗口 PropertyBatch 透明 zlib 压缩（voxel 流新增 kind 7，承载 identity 24 B + raw_bytes:u32 + zlib(kind 5 尾段)；
  #           小批次仍发 kind 5，冻结样本字节不变，两端解码统一产出同一 `Voxel.PropertyBatch` 契约值）。
  # Hello 62：浮空岛权威锚点同步（control 流新增 kind 37 Session.FloatingIslandState，携带 island_id、active_step、
  #           16 m 对齐三维锚点、next_move_at_us 与 flags，客户端零重建平移浮空岛渲染根并自动初始化外部域）。
  # Hello 63：0x87 上行传送信标出发允许 `from == ""` 表示从大地图任意位置无源信标出发，
  #           由服务端按玩家当前位置到目的信标核心计算读条时长；目的信标仍须非空、完好且已调谐（公共信标除外）。
  # Hello 64：水陆通用单次蹬墙跳 + 摸沿翻越——Session.State 扩展 wall_kick_used / mantle_phase / mantle_ticks_left / mantle_target
  #           （51 B → 78 B）；Movement.InputFrame.action_flags 开放 bit 2 = ACTION_JUMP_HOLD (4)（@valid_action_mask = 7）。
  # Hello 65：超电磁炮双路线——Voxel.Codec 结构 `coupling_mask` 开放位 6（`:conduct` = 64），允许 `caster == 0` 承载世界电路发射的物理轨道炮弹丸。
  # Hello 66：控制流追加载具动作、回执和视野复制（38..42），旧帧布局不变。
  # Hello 67：玩法闭环线协议——控制流追加物品库存与制作（43..46）、权威探矿（47..48）、
  #           蓝图商业授权与法术抄本交易（49..50），既有帧 1..42 字节布局不变。
  # Hello 68：装备、消耗品与持续效果控制流 51..55。
  # Hello 69：统一服务入口与委托板（56..61），组织治理查询/视图/动作/回执（63..66），
  #           国家主权 32 m 分区、主权核心（SovHub）、公会宣战与心血保护（67..70）；
  #           结构快照追加 RGB444 与贴面编号，状态增量追加 RGB444；既有帧布局不变。
  # Hello 70：48 Session.ProspectResult 升级为多格显像 world_seq/duration_ms/radius_m/cells，其余帧字节布局不变。
  # Hello 71：体素可靠流新增 0x89 `VoxelBlueprintActionIntent`（36 B）与 VXPD v10 显式蓝图作业绑定（含挂载炉体方块 triggers），其余帧字节布局不变。
  # Hello 72：升级 VXRF/15（统一局部格破坏 local_damage 位图 + Fine64 Solid 条件 live_mask）与 VXPD v11 独立精细叶。
  # Hello 73：水平扩展多 WorldShard 分片——Session（SessionStart/Ready/InputStart/Transfer）与 Voxel
  #           （CanonicalBootstrap/CollisionWindow/CollisionApplied/TimelineFence/PropertyBatch）尾部追加 shard_id:u32 BE；
  #           0x79 VoxelLogTransaction 增加可选小端元数据 tag 4（shard_id:u32 LE，零分片零字节保持 G0 冻结样本不变）。
  # Hello 74：施放方向、落位与齐射驻留。
  # Hello 75：显式单包 InfoWave 状态位 transmitting / decoding。
  # Hello 76：可靠控制流新增 71 ForgeProgress，制作请求号从 1 起。
  # Hello 77：可靠控制流新增 72 远距首面查询、73 首面观察结果。
  # Hello 78：可靠控制流 41 的每名乘员追加甲板局部位置和偏航。
  # 可动件 VXPD 13、上行 0x8B、M1 域 3 类型 9；合并时对齐主线更高版本。
  @protocol_version 79
  @max_weather_frame_span_us 86_400_000_000
  @doc "全局系统功能：当前 Hello 版本，部署组合与线编解码共用。"
  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @protocol_version
  alias MmoContracts.Session

  @spell_entry [
    spell_id: :u64,
    name: :utf8,
    program: :bytes,
    catalog_digest: :hash,
    updated_at_ms: :u64
  ]
  @skill_bar_slot [
    kind: :u8,
    tool_id: :u16,
    spell_id: :u64,
    preset_id: :utf8
  ]

  @material_asset {:struct, Session.TradeAsset, [kind: :u8, id: :u32, amount: :u64]}
  @trade_count {:bounded_count, :u16, 16}
  @market_order_entry {:struct, Session.MarketOrderEntry,
                       [
                         order_id: :u64,
                         side: :u8,
                         asset_kind: :u8,
                         asset_id: :u32,
                         unit_pack: :u64,
                         unit_price: :u64,
                         qty_remaining: :u64,
                         owner_kind: :u8,
                         expires_at_ms: :u64
                       ]}
  @market_delivery_entry {:struct, Session.MarketDeliveryEntry,
                          [
                            delivery_id: :u64,
                            asset_kind: :u8,
                            asset_id: :u32,
                            amount: :u64,
                            source_kind: :u8
                          ]}
  @max_market_entries 64
  @contract_entry {:struct, Session.ContractEntry,
                   [
                     contract_id: :u64,
                     status: :u8,
                     issuer_cid: :u64,
                     issuer_name: :utf8,
                     assignee_cid: :u64,
                     offer_currency: :u64,
                     ask_currency: :u64,
                     offer_assets: {:array, @trade_count, @material_asset},
                     ask_assets: {:array, @trade_count, @material_asset},
                     expires_at_ms: :u64
                   ]}
  @max_contract_entries 32

  @weather_sample {:struct, Session.WeatherSample,
                   [
                     month: :u8,
                     air_temperature_c: :f64,
                     precipitation_mm_per_h: :f64,
                     snow_share: :f64,
                     wind_direction_deg: :f64,
                     wind_speed_mps: :f64,
                     wind_gust_intensity: :f64,
                     cloud_coverage: :f64,
                     fog: :f64,
                     dust: :f64,
                     thunder_lightning: :f64,
                     season_phase: :f64,
                     season_spring: :f64,
                     season_summer: :f64,
                     season_autumn: :f64,
                     season_winter: :f64,
                     season_frost: :f64,
                     season_aridity: :f64
                   ]}
  @world_clock_day_us 86_400_000_000

  @vehicle_rider {:struct, Session.VehicleRider,
                  [cid: :u64, local_pos: :vec3, local_yaw_rad: :f64]}
  @vehicle_cell {:struct, Session.VehicleCell,
                 [x: :i16, y: :i16, z: :i16, material: :u16, role: :u8]}
  @effects {:array, {:bounded_count, :u16, MmoContracts.Consumables.limit()},
            {:struct, Session.ActiveEffectEntry,
             [
               effect_id: :utf8,
               effect_name: :utf8,
               remaining_s: :f64,
               duration_s: :f64,
               heal_rate_mult: :f64,
               warmth_clo_bonus: :f64,
               heat_resist_bonus_pct: :f64,
               armor_bonus: :f64,
               coherence_bonus: :f64
             ]}}
  @equipment_slots {:array, :u16,
                    {:struct, Session.EquipmentSlotEntry,
                     [
                       slot: :u8,
                       item_id: :u16,
                       slots_text: :utf8,
                       name: :utf8,
                       holdable_id: :utf8,
                       category: :u8,
                       mass_kg: :f64,
                       power: :f64,
                       armor: :f64,
                       insulation_clo: :f64,
                       thermal_shield: :f64
                     ]}}
  @prospect_cell_entry {:struct, Session.ProspectCell,
                        [x: :i32, y: :i32, z: :i32, material_id: :u16]}
  @item_stack_entry {:struct, Session.ItemStackEntry,
                     [item_id: :u16, slots_text: :utf8, count: :u32, name: :utf8, power: :f64]}
  @sovereignty_zone_entry {:struct, Session.SovereigntyZoneEntry,
                           [
                             zx: :i32,
                             zz: :i32,
                             zone_id: :u16,
                             security_tier: :u8,
                             sovereign_id: :u64,
                             tax_bps: :u16,
                             name: :utf8,
                             sovereign_name: :utf8
                           ]}
  @sovereignty_hub_entry {:struct, Session.SovereigntyHubEntry,
                          [
                            hub_id: :u64,
                            zone_id: :u16,
                            zone_name: :utf8,
                            alliance_id: :u64,
                            alliance_name: :utf8,
                            state: :u8,
                            fuel_units: :u64,
                            base_hourly_fuel: :u32,
                            effective_hourly_fuel: :u32,
                            alliance_hub_count: :u16,
                            vuln_start_utc: :u8,
                            vuln_end_utc: :u8,
                            anchor_x: :i32,
                            anchor_z: :i32,
                            can_manage: :u8,
                            can_contest: :u8,
                            next_transition_text: :utf8
                          ]}
  @guild_war_entry {:struct, Session.GuildWarEntry,
                    [
                      war_id: :u64,
                      attacker_org_id: :u64,
                      defender_org_id: :u64,
                      attacker_name: :utf8,
                      defender_name: :utf8,
                      state: :u8,
                      weekly_fee: :u64,
                      locked_hostile: :u8,
                      can_renew: :u8,
                      phase_timer_text: :utf8
                    ]}
  @frozen_plot_entry {:struct, Session.FrozenPlotEntry,
                      [
                        grace_id: :u64,
                        zone_name: :utf8,
                        holder_label: :utf8,
                        bounds_text: :utf8,
                        grace_remaining_hours: :f64,
                        can_evacuate: :u8
                      ]}
  @plot_vault_entry {:struct, Session.PlotVaultEntry,
                     [
                       vault_id: :u64,
                       zone_name: :utf8,
                       label: :utf8,
                       block_count: :u32,
                       payload_bytes: :u32,
                       reason_text: :utf8
                     ]}
  @max_sovereignty_zones 1024

  @doc "主权视图单帧行政分区格上限，供服务端裁剪使用。"
  def max_sovereignty_zones, do: @max_sovereignty_zones

  @max_sovereignty_entries 32

  @max_org_members 64
  @max_actor_chain_bytes 128

  @doc "组织视图成员容量，当前在线招募上限与此一致。"
  def max_org_members, do: @max_org_members

  @doc "主权视图的角色组织摘要字节上限。"
  def max_actor_chain_bytes, do: @max_actor_chain_bytes

  @org_member_entry {:struct, Session.OrgMemberEntry,
                     [
                       cid: :u64,
                       name: :utf8,
                       role_id: :u64,
                       role_name: :utf8,
                       priority: :u16,
                       is_leader: :u8
                     ]}
  @org_role_entry {:struct, Session.OrgRoleEntry,
                   [
                     role_id: :u64,
                     system_key: :utf8,
                     name: :utf8,
                     priority: :u16,
                     is_default: :u8,
                     permissions_mask: :u32
                   ]}
  @org_standing_entry {:struct, Session.OrgStandingEntry,
                       [
                         target_org_id: :u64,
                         target_name: :utf8,
                         target_kind: :u8,
                         relation: :u8,
                         locked: :u8
                       ]}
  @org_directory_entry {:struct, Session.OrgDirectoryEntry,
                        [
                          org_id: :u64,
                          name: :utf8,
                          kind: :u8,
                          sovereign_id: :u64
                        ]}

  @service_endpoint_entry {:struct, Session.ServiceEndpointEntry,
                           [
                             endpoint_id: :utf8,
                             carrier_kind: :u8,
                             service_kind: :u8,
                             target_id: :utf8,
                             label: :utf8,
                             reach_m: :f64,
                             carrier_entity_id: :u64,
                             core_x: :i64,
                             core_y: :i64,
                             core_z: :i64
                           ]}
  @order_commission_entry {:struct, Session.OrderCommissionEntry,
                           [
                             commission_key: :utf8,
                             title: :utf8,
                             region_name: :utf8,
                             issuer_name: :utf8,
                             description: :utf8,
                             min_rank: :u8,
                             gross_bounty: :u64,
                             service_fee_bps: :u16,
                             reputation_reward: :i32,
                             party_shared_rep: :u8,
                             accepted: :u8,
                             ready_to_turn_in: :u8,
                             objectives_text: :utf8
                           ]}

  @m1_messages %{
    1 =>
      {Session.Hello,
       [
         protocol_version: {:constant, :u16, @protocol_version},
         kernel_id: :hash,
         profile_id: :hash
       ]},
    2 =>
      {Session.Join, [request_id: :u64, username: :utf8, token: :utf8, cid: :u64, scene_id: :u64]},
    3 =>
      {Session.SessionStart,
       [
         identity: :identity,
         entity_id: :u64,
         entity_epoch: :u64,
         server_tick: :u64,
         server_time_us: :u64,
         content_version: :u64,
         collision_revision: :u64,
         baseline_transaction_seq: :u64,
         state: :state,
         profile: :profile,
         timeline_origin_us: :u64,
         shard_id: :u32
       ]},
    4 =>
      {Session.Ready,
       [
         identity: :identity,
         baseline_transaction_seq: :u64,
         collision_revision: :u64,
         shard_id: :u32
       ]},
    5 =>
      {Session.InputStart,
       [
         identity: :identity,
         anchor_tick: :u64,
         transaction_seq: :u64,
         collision_revision: :u64,
         state: :state,
         origin_tick: :u64,
         first_input_seq: {:constant, :u32, 1},
         prediction_lead_ticks: {:constant, :u16, 8},
         shard_id: :u32
       ]},
    6 => {Session.TimeProbe, [request_id: :u64, client_send_us: :u64]},
    7 =>
      {Session.TimeReply,
       [
         request_id: :u64,
         client_send_us: :u64,
         server_receive_us: :u64,
         server_send_us: :u64,
         server_tick: :u64
       ]},
    8 =>
      {Session.EntityEnter,
       [
         identity: :identity,
         entity_id: :u64,
         entity_epoch: :u64,
         interest_generation: :u64,
         server_tick: :u64,
         state: :state,
         kind: :u8,
         # 阵营 P1（Hello 39）：名牌显示的名字与组织名、按观察者解析的关系字节与来源（Voxim Docs/Factions.md §10）。
         name: :utf8,
         guild_name: :utf8,
         nation_name: :utf8,
         relation: :u8,
         relation_source: :utf8,
         life_generation: :u64,
         body_status: :u8
       ]},
    9 =>
      {Session.EntityLeave,
       [
         identity: :identity,
         entity_id: :u64,
         entity_epoch: :u64,
         interest_generation: :u64,
         server_tick: :u64
       ]},
    10 => {Session.SessionEnd, [identity: :identity, reason: :reason]},
    11 =>
      {Session.Transfer,
       [
         identity: :identity,
         next_identity: :identity,
         cut_tick: :u64,
         processed_input_seq: :u32,
         transaction_seq: :u64,
         collision_revision: :u64,
         state: :state,
         timeline_origin_us: :u64,
         shard_id: :u32
       ]},
    # 魔法增量 4（Hello 26）：本人身体的推导视图，有变化才发（Voxim Docs/Magic.md §6）。
    # 生命 0..100、状态 0 存活 / 1 濒死 / 2 死亡、核心与皮肤温度 K、伤病 [标签 utf8, 严重度 u8, 愈合进度 u8 0..100 %]、
    # 蛋白质储备 g（f64，玩家看到的“营养”）。身体闭环 H1（Hello 29）追加每条伤病的 heal 与末尾 protein_g。
    # 生命条可恢复段（Hello 30）：life 后追加 recoverable u8（伤口愈合后会回来的生命，life + recoverable ≤ 100），
    # 每条伤病 heal 后追加 remaining_s f64（按此刻速度估算的剩余愈合秒数 ≥ 0；−1 愈合停止：营养为 0；−2 愈合停止：速率为 0；
    # 不愈合的伤病为 0）。身体闭环 H2（Hello 31）线格式不变：新增复活 debuff 标签 recovery.weakness / nervous.daze（进度 = 已过时间比例，
    # remaining_s = 剩余秒数），死亡时先发一帧 status 2、下一秒复活；复活瞬移见 Voxel.Relocate。
    12 =>
      {Session.BodyState,
       [
         identity: :identity,
         life: :u8,
         recoverable: :u8,
         status: :u8,
         core_k: :f64,
         skin_k: :f64,
         injuries:
           {:array, :u16,
            {:struct, Session.BodyInjury,
             [tag: :utf8, severity: :u8, heal: :u8, remaining_s: :f64]}},
         protein_g: :f64
       ]},
    13 =>
      {Session.ToolState,
       [
         identity: :identity,
         request_id: :u64,
         source_id: :u64,
         source_session: :u64,
         source_life: :u64,
         action_seq: :u32,
         target_id: :u64,
         target_life: :u64,
         part: :utf8,
         life: :u8,
         recoverable: :u8
       ]},
    14 =>
      {Session.ProjectileHit,
       [
         identity: :identity,
         world_seq: :u64,
         projectile_seq: :u64,
         projectile_n: :u32,
         source_id: :u64,
         source_life: :u64,
         target_id: :u64,
         target_life: :u64,
         q_j: :f64,
         position: :vec3
       ]},
    15 =>
      {Session.Say,
       [
         identity: :identity,
         request_id: :u64,
         target_id: :u64,
         conversation_id: :u64,
         text: :utf8,
         channel: :u8
       ]},
    16 =>
      {Session.Speech,
       [
         identity: :identity,
         conversation_id: :u64,
         turn: :u32,
         speaker_id: :u64,
         speaker_epoch: :u64,
         speaker_kind: :u8,
         speaker_name: :utf8,
         target_id: :u64,
         at_ms: :u64,
         text: :utf8,
         channel: :u8
       ]},
    17 =>
      {Session.SayResult,
       [identity: :identity, request_id: :u64, conversation_id: :u64, turn: :u32, reason: :utf8]},
    # 经济 E1（Hello 46）：钱包只读查询与权威余额下发（不修改既有 1..17 及 G0 冻结样本）。
    18 => {Session.WalletQuery, [identity: :identity, request_id: :u64]},
    19 => {Session.WalletState, [identity: :identity, balance: :u64, revision: :u64]},
    # 经济 E2（Hello 47）：面对面双边安全交易（含单向给予）。
    20 =>
      {Session.TradeAction,
       [
         identity: :identity,
         request_id: :u64,
         trade_id: :u64,
         action: :u8,
         target_id: :u64,
         revision: :u64,
         currency: :u64,
         assets: {:array, @trade_count, :trade_asset}
       ]},
    21 =>
      {Session.TradeUpdate,
       [
         identity: :identity,
         trade_id: :u64,
         state: :u8,
         revision: :u64,
         peer_id: :u64,
         peer_name: :utf8,
         self_currency: :u64,
         self_assets: {:array, @trade_count, :trade_asset},
         peer_currency: :u64,
         peer_assets: {:array, @trade_count, :trade_asset},
         self_locked: :bool,
         peer_locked: :bool,
         self_confirmed: :bool,
         peer_confirmed: :bool,
         tax_bps: :u16,
         reason: :utf8
       ]},
    22 =>
      {Session.TradeResult,
       [
         identity: :identity,
         request_id: :u64,
         trade_id: :u64,
         status: :u8,
         reason: :utf8,
         world_seq: :u64
       ]},
    # 经济 E3（Hello 48）：EVE 式区域订单簿市场（盘口查询、限价/即时买卖、撤单与待领箱）。
    23 =>
      {Session.MarketQuery,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         asset_kind: :u8,
         asset_id: :u32
       ]},
    24 =>
      {Session.MarketView,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         buy_orders: {:array, :u16, @market_order_entry},
         sell_orders: {:array, :u16, @market_order_entry},
         my_orders: {:array, :u16, @market_order_entry},
         deliveries: {:array, :u16, @market_delivery_entry},
         broker_fee_bps: :u16,
         sales_tax_bps: :u16
       ]},
    25 =>
      {Session.MarketAction,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         action: :u8,
         order_id: :u64,
         asset_kind: :u8,
         asset_id: :u32,
         unit_price: :u64,
         quantity: :u64
       ]},
    26 =>
      {Session.MarketResult,
       [
         identity: :identity,
         request_id: :u64,
         status: :u8,
         reason: :utf8,
         order_id: :u64,
         filled_qty: :u64,
         balance: :u64,
         world_seq: :u64
       ]},
    # Hello 50：服务端权威云端法术书（character_spells）与 9 格战斗技能栏（character_skill_bars）。
    27 =>
      {Session.SpellBookState,
       [
         identity: :identity,
         request_id: :u64,
         max_spells: :u16,
         spells: {:array, :u16, {:struct, Session.SpellEntry, @spell_entry}},
         has_skill_bar: :u8,
         skill_bar: {:array, :u16, {:struct, Session.SkillBarSlot, @skill_bar_slot}}
       ]},
    28 =>
      {Session.SpellBookAction,
       [
         identity: :identity,
         request_id: :u64,
         action: :u8,
         spell_id: :u64,
         name: :utf8,
         catalog_digest: :hash,
         program: :bytes,
         skill_bar: {:array, :u16, {:struct, Session.SkillBarSlot, @skill_bar_slot}}
       ]},
    29 =>
      {Session.SpellBookResult,
       [
         identity: :identity,
         request_id: :u64,
         action: :u8,
         status: :u8,
         reason: :utf8,
         spell_id: :u64,
         updated_at_ms: :u64
       ]},
    # 经济 E4（Hello 56）：阵营声望/费率/金库摘要与多物料打包合约（公开/定向、创建/承接/撤销）。
    30 =>
      {Session.ContractQuery,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         scope: :u8
       ]},
    31 =>
      {Session.ContractView,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         reputation_score: :i32,
         standing_tier: :u8,
         broker_fee_bps: :u16,
         sales_tax_bps: :u16,
         guild_tax_bps: :u16,
         hub_org_share_bps: :u16,
         hub_org_balance: :u64,
         guild_org_balance: :u64,
         contracts: {:array, :u16, @contract_entry}
       ]},
    32 =>
      {Session.ContractAction,
       [
         identity: :identity,
         request_id: :u64,
         hub_id: :utf8,
         action: :u8,
         contract_id: :u64,
         assignee_cid: :u64,
         offer_currency: :u64,
         ask_currency: :u64,
         offer_assets: {:array, @trade_count, @material_asset},
         ask_assets: {:array, @trade_count, @material_asset},
         ttl_hours: :u32
       ]},
    33 =>
      {Session.ContractResult,
       [
         identity: :identity,
         request_id: :u64,
         status: :u8,
         reason: :utf8,
         contract_id: :u64,
         balance: :u64,
         world_seq: :u64
       ]},
    # 对话扩展（Hello 58）：NPC 当前活动与思考中状态投影（仅控制流推送给同 Scene 可用玩家）。
    34 =>
      {Session.NpcStatus,
       [
         identity: :identity,
         entity_id: :u64,
         entity_epoch: :u64,
         flags: :u8,
         activity: :utf8
       ]},
    # Hello 60：全服权威昼夜世界钟（kind 35，day_duration_s 精确支持 70 分钟游戏日）与天气语义关键帧区间（kind 36）。
    35 =>
      {Session.WorldClock,
       [
         identity: :identity,
         epoch_us: :i64,
         game0_us: :i64,
         day_duration_s: :u32,
         offset_us: :i64
       ]},
    36 =>
      {Session.WeatherFrame,
       [
         identity: :identity,
         source: :u8,
         t0_us: :i64,
         t1_us: :i64,
         from: @weather_sample,
         to: @weather_sample
       ]},
    # Hello 62：浮空岛权威锚点与换泊步态（kind 37，控制流 S->C 推送，供客户端自动挂接与零重建平移）。
    37 =>
      {Session.FloatingIslandState,
       [
         identity: :identity,
         island_id: :utf8,
         active_step: :u32,
         anchor_x: :i32,
         anchor_y: :i32,
         anchor_z: :i32,
         next_move_at_us: :i64,
         flags: :u8
       ]},
    38 =>
      {Session.VehicleAction,
       [
         identity: :identity,
         request_id: :u64,
         vehicle_id: :u64,
         action_kind: :u8,
         target_id: :utf8,
         surge: :f64,
         yaw: :f64,
         heave: :f64,
         value: :f64,
         flags: :u8
       ]},
    39 =>
      {Session.VehicleActionResult,
       [
         identity: :identity,
         request_id: :u64,
         vehicle_id: :u64,
         action_kind: :u8,
         ok: :u8,
         reason: :utf8
       ]},
    40 =>
      {Session.VehicleEnter,
       [
         identity: :identity,
         vehicle_id: :u64,
         spec_id: :utf8,
         name: :utf8,
         vehicle_kind: :u8,
         server_tick: :u64,
         pos: :vec3,
         vel: :vec3,
         yaw_rad: :f64,
         pitch_rad: :f64,
         roll_rad: :f64,
         helm_holder_cid: :u64,
         grounded: :u8,
         cells: {:array, :u16, @vehicle_cell}
       ]},
    41 =>
      {Session.VehicleState,
       [
         identity: :identity,
         vehicle_id: :u64,
         server_tick: :u64,
         pos: :vec3,
         vel: :vec3,
         yaw_rad: :f64,
         pitch_rad: :f64,
         roll_rad: :f64,
         helm_holder_cid: :u64,
         grounded: :u8,
         flags: :u8,
         port_rpm: :f64,
         starboard_rpm: :f64,
         lift_current_a: :f64,
         repulsor_q: :f64,
         repulsor_potential_j: :f64,
         attraction_reserve_j: :f64,
         substrate_kind: :u8,
         riders: {:array, :u8, @vehicle_rider}
       ]},
    42 => {Session.VehicleLeave, [identity: :identity, vehicle_id: :u64, reason: :u8]},
    # Hello 67：物品库存、锻台制作、权威探矿、蓝图授权与法术抄本交易（43..50）。
    43 => {Session.ItemQuery, [identity: :identity, request_id: :u64]},
    44 =>
      {Session.ItemInventoryState,
       [
         identity: :identity,
         request_id: :u64,
         items: {:array, :u16, @item_stack_entry}
       ]},
    45 =>
      {Session.ItemCraftAction,
       [
         identity: :identity,
         request_id: :u64,
         item_id: :u16,
         slots_text: :utf8,
         has_station: :u8,
         station_x: :i32,
         station_y: :i32,
         station_z: :i32
       ]},
    46 =>
      {Session.ItemActionResult,
       [
         identity: :identity,
         request_id: :u64,
         ok: :u8,
         reason: :utf8,
         item_id: :u16,
         name: :utf8,
         count: :u32,
         world_seq: :u64
       ]},
    47 =>
      {Session.ProspectAction,
       [
         identity: :identity,
         request_id: :u64,
         origin_x: :i32,
         origin_y: :i32,
         origin_z: :i32
       ]},
    48 =>
      {Session.ProspectResult,
       [
         identity: :identity,
         request_id: :u64,
         ok: :u8,
         reason: :utf8,
         world_seq: :u64,
         duration_ms: :u32,
         radius_m: :u16,
         cells: {:array, :u16, @prospect_cell_entry}
       ]},
    49 =>
      {Session.CreativeLicenseAction,
       [
         identity: :identity,
         request_id: :u64,
         action: :u8,
         target_id: :utf8,
         target_cid: :u64,
         mode: :u8,
         price: :u64,
         spell_name: :utf8
       ]},
    50 =>
      {Session.CreativeLicenseResult,
       [
         identity: :identity,
         request_id: :u64,
         action: :u8,
         ok: :u8,
         reason: :utf8,
         target_id: :utf8,
         mode: :u8,
         price: :u64,
         licensed: :u8,
         new_spell_id: :u64
       ]},
    # Hello 68：装备、消耗品与持续效果控制流（51..55）。
    51 => {Session.EquipmentQuery, [identity: :identity, request_id: :u64]},
    52 =>
      {Session.EquipmentAction,
       [
         identity: :identity,
         request_id: :u64,
         action: :u8,
         slot: :u8,
         item_id: :u16,
         slots_text: :utf8
       ]},
    53 =>
      {Session.EquipmentState,
       [
         identity: :identity,
         request_id: :u64,
         ok: :u8,
         reason: :utf8,
         slots: @equipment_slots,
         attack_power: :f64,
         mining_power: :f64,
         total_armor: :f64,
         damage_reduction_pct: :f64,
         head_armor: :f64,
         torso_armor: :f64,
         legs_armor: :f64,
         total_clo: :f64,
         warmth_score: :u16,
         comfort_min_c: :f64,
         heat_resist_pct: :f64,
         total_mass_kg: :f64,
         move_speed_factor: :f64,
         coherence_bonus: :f64,
         energy_cap_bonus_j: :u64
       ]},
    54 =>
      {Session.ItemUseAction,
       [identity: :identity, request_id: :u64, item_id: :u16, slots_text: :utf8]},
    55 =>
      {Session.ActiveEffectsState,
       [
         identity: :identity,
         request_id: :u64,
         ok: :u8,
         reason: :utf8,
         effects: @effects,
         total_heal_rate_mult: :f64,
         total_warmth_clo_bonus: :f64,
         total_heat_resist_bonus_pct: :f64,
         total_armor_bonus: :f64,
         total_coherence_bonus: :f64
       ]},
    # Hello 69：统一服务入口目录（56..57）与冒险者公会委托板（58..61）。
    56 => {Session.ServiceDirectoryQuery, [identity: :identity, request_id: :u64]},
    57 =>
      {Session.ServiceDirectory,
       [
         identity: :identity,
         request_id: :u64,
         endpoints: {:array, :u16, @service_endpoint_entry}
       ]},
    58 => {Session.OrderBoardQuery, [identity: :identity, request_id: :u64, target_id: :utf8]},
    59 =>
      {Session.OrderBoardView,
       [
         identity: :identity,
         request_id: :u64,
         order_id: :u64,
         order_name: :utf8,
         character_name: :utf8,
         political_chain: :utf8,
         registered: :u8,
         rank: :u8,
         reputation: :i32,
         suspended: :u8,
         in_enclave: :u8,
         enclave_name: :utf8,
         commissions: {:array, :u16, @order_commission_entry}
       ]},
    60 =>
      {Session.OrderBoardAction,
       [
         identity: :identity,
         request_id: :u64,
         target_id: :utf8,
         action: :u8,
         commission_key: :utf8
       ]},
    61 =>
      {Session.OrderBoardResult,
       [
         identity: :identity,
         request_id: :u64,
         ok: :u8,
         reason: :utf8,
         rank: :u8,
         reputation: :i32,
         payout: :u64,
         balance: :u64
       ]},
    # 组织治理查询/视图/动作/回执（63..66）。
    63 =>
      {Session.OrgQuery,
       [
         identity: :identity,
         request_id: :u64
       ]},
    64 =>
      {Session.OrgView,
       [
         identity: :identity,
         request_id: :u64,
         guild_id: :u64,
         guild_name: :utf8,
         guild_tax_bps: :u16,
         guild_treasury: :u64,
         alliance_id: :u64,
         alliance_name: :utf8,
         alliance_kind: :u8,
         alliance_treasury: :u64,
         is_alliance_executor: :u8,
         my_role_id: :u64,
         my_role_name: :utf8,
         my_permissions_mask: :u32,
         members: {:array, :u16, @org_member_entry},
         roles: {:array, :u16, @org_role_entry},
         standings: {:array, :u16, @org_standing_entry},
         known_orgs: {:array, :u16, @org_directory_entry}
       ]},
    65 =>
      {Session.OrgAction,
       [
         identity: :identity,
         request_id: :u64,
         action: :u8,
         target_id: :u64,
         secondary_id: :u64,
         value: :u64,
         text_param: :utf8
       ]},
    66 =>
      {Session.OrgResult,
       [
         identity: :identity,
         request_id: :u64,
         ok: :u8,
         action: :u8,
         reason: :utf8,
         target_id: :u64,
         balance: :u64
       ]},
    # 国家主权 32 m 分区、主权核心（SovHub）、公会宣战与心血保护实时同步（67..70）。
    67 =>
      {Session.SovereigntyQuery,
       [
         identity: :identity,
         request_id: :u64,
         world_id: :utf8,
         zone_x: :i32,
         zone_z: :i32,
         radius_units: :u8
       ]},
    68 =>
      {Session.SovereigntyView,
       [
         identity: :identity,
         request_id: :u64,
         world_id: :utf8,
         actor_chain_text: :utf8,
         can_declare_war: :u8,
         current_utc_hour: :u8,
         zones: {:array, :u16, @sovereignty_zone_entry},
         hubs: {:array, :u16, @sovereignty_hub_entry},
         wars: {:array, :u16, @guild_war_entry},
         frozen_plots: {:array, :u16, @frozen_plot_entry},
         vaults: {:array, :u16, @plot_vault_entry}
       ]},
    69 =>
      {Session.SovereigntyAction,
       [
         identity: :identity,
         request_id: :u64,
         world_id: :utf8,
         action: :u8,
         target_id: :u64,
         amount: :u64,
         param_a: :i32,
         param_b: :i32,
         text_param: :utf8
       ]},
    70 =>
      {Session.SovereigntyResult,
       [
         identity: :identity,
         request_id: :u64,
         ok: :u8,
         action: :u8,
         reason: :utf8,
         target_id: :u64,
         balance: :u64
       ]},
    71 =>
      {Session.ForgeProgress,
       [
         identity: :identity,
         request_id: :u64,
         item_id: :u16,
         station_x: :i32,
         station_y: :i32,
         station_z: :i32,
         station_kelvin: :f64,
         blank_kelvin: :f64,
         min_kelvin: :f64,
         work_ms: :u32,
         required_ms: :u32,
         world_seq: :u64
       ]},
    72 =>
      {Session.RemoteSurfaceQuery,
       [identity: :identity, request_id: :u64, purpose: :u8, direction: :vec3]},
    73 =>
      {Session.RemoteSurfaceResult,
       [
         identity: :identity,
         request_id: :u64,
         ok: :u8,
         reason: :utf8,
         world_seq: :u64,
         micro_x: :i64,
         micro_y: :i64,
         micro_z: :i64,
         granularity: :u8,
         material: :u16,
         owner_birth: :u64,
         owner_occurrence: :u32,
         incarnation: :u64,
         hit_point: :vec3,
         hit_normal: :vec3,
         distance_m: :f64
       ]}
  }

  @moduledoc "现行认证、入场、心跳的纯字节契约；大端，入场位置仍为旧 UE/cm，不是 canonical 米。"

  @msg_enter_scene 0x02
  @msg_heartbeat 0x04
  @msg_auth_request 0x05
  @msg_result 0x80
  @msg_enter_scene_result 0x84
  @msg_heartbeat_reply 0x86
  @status_ok 0x00
  @status_error 0x01
  @max_username_bytes 1024
  @max_auth_code_bytes 4096

  @doc "当前上行 opcode 的归属，用于 Gate 纯路由选择。"
  defguard is_opcode(opcode) when opcode in [@msg_enter_scene, @msg_heartbeat, @msg_auth_request]

  @doc "当前下行消息的归属，用于 Gate 纯路由选择。"
  defguard is_message(message)
           when is_tuple(message) and tuple_size(message) > 0 and
                  elem(message, 0) in [:result, :enter_scene_result, :heartbeat_reply]

  @doc "现行帧字节（不含传输长度前缀）解码。"
  @spec decode(binary()) :: {:ok, struct() | tuple()} | {:error, term()}
  def decode(<<255, _::binary>> = bytes),
    do: MmoContracts.Session.Wire.decode(1, bytes, @m1_messages, &accept_m1/1)

  def decode(<<@msg_enter_scene, request_id::64-big, cid::64-big>>) do
    {:ok, {:enter_scene, cid, request_id}}
  end

  def decode(<<@msg_enter_scene, _rest::binary>>), do: {:error, :invalid_message}

  def decode(<<@msg_heartbeat, timestamp::64-big>>) do
    {:ok, {:heartbeat, timestamp}}
  end

  def decode(<<@msg_heartbeat, _rest::binary>>), do: {:error, :invalid_message}

  def decode(
        <<@msg_auth_request, request_id::64-big, ulen::16-big, username::binary-size(ulen),
          clen::16-big, code::binary-size(clen)>>
      )
      when ulen <= @max_username_bytes and clen <= @max_auth_code_bytes do
    {:ok, {:auth_request, username, code, request_id}}
  end

  def decode(<<@msg_auth_request, _rest::binary>>), do: {:error, :invalid_message}

  def decode(<<type::8, _::binary>>), do: {:error, {:unknown_message_type, type}}
  def decode(_), do: {:error, :invalid_message}

  @doc "协议值编码为现行帧 iodata。"
  @spec encode(struct() | tuple()) :: {:ok, iodata()} | {:error, term()}
  def encode(%{__struct__: module} = message)
      when module in [
             Session.VehicleState,
             Session.OrgQuery,
             Session.OrgView,
             Session.OrgAction,
             Session.OrgResult,
             Session.ProspectResult,
             Session.ForgeProgress,
             Session.RemoteSurfaceQuery,
             Session.RemoteSurfaceResult
           ] do
    accept_m1(message)
    MmoContracts.Session.Wire.encode(1, @m1_messages, message)
  rescue
    _ in [MatchError, FunctionClauseError, ArgumentError, KeyError] ->
      {:error, :invalid_m1_message}
  end

  def encode(%mod{} = message)
      when mod in [
             Session.TradeAction,
             Session.TradeUpdate,
             Session.EquipmentAction,
             Session.EquipmentState,
             Session.ItemUseAction,
             Session.ActiveEffectsState
           ] do
    if mod in [
         Session.EquipmentAction,
         Session.EquipmentState,
         Session.ItemUseAction,
         Session.ActiveEffectsState
       ],
       do: accept_m1(message)

    MmoContracts.Session.Wire.encode(1, @m1_messages, message)
  rescue
    _ in [MatchError, FunctionClauseError, ArgumentError] -> {:error, :invalid_m1_message}
  end

  def encode(%{__struct__: _} = message),
    do: MmoContracts.Session.Wire.encode(1, @m1_messages, message)

  def encode({:result, :ok, packet_id}) do
    {:ok, <<@msg_result, packet_id::64-big, @status_ok>>}
  end

  def encode({:result, :error, packet_id}) do
    {:ok, <<@msg_result, packet_id::64-big, @status_error>>}
  end

  def encode({:enter_scene_result, :ok, packet_id, {x, y, z}, expected_seq})
      when is_integer(expected_seq) and expected_seq >= 0 do
    {:ok,
     <<@msg_enter_scene_result, packet_id::64-big, @status_ok, x::float-64-big, y::float-64-big,
       z::float-64-big, expected_seq::32-big>>}
  end

  def encode({:enter_scene_result, :error, packet_id}) do
    {:ok, <<@msg_enter_scene_result, packet_id::64-big, @status_error>>}
  end

  def encode({:heartbeat_reply, timestamp}) do
    {:ok, <<@msg_heartbeat_reply, timestamp::64-big>>}
  end

  def encode(_), do: {:error, :unknown_message}

  @doc "profile 身份所用的规范 154 字节，导出时把 −0 变为 +0。"
  defdelegate encode_profile(profile), to: MmoContracts.Session.Wire

  @doc "Profile 浮点区字节数（152 B，不含末尾 2 字节 fixed_hz）。"
  defdelegate profile_float_bytes(), to: MmoContracts.Session.Wire

  @doc "信任边界校验 Profile 物理域。"
  defdelegate valid_profile!(profile), to: MmoContracts.Session.Wire

  @doc "SHA256(profile v2 前缀、规范 profile、raw32 blocking_hash)。"
  defdelegate profile_id(profile, blocking_hash), to: MmoContracts.Session.Wire

  # SessionEnd 与 pre-auth close 的原因码（Voxim `Docs/M1/plan.md` §2.7）。0 与其他值保留，decoder 拒绝；
  # auth_rejected 只用于未分配 identity 的 close，不进 SessionEnd。
  @end_reasons [
    client_leave: 1,
    duplicate_character: 2,
    transport_closed: 3,
    unsupported_range: 4,
    canonical_incomplete: 5,
    history_unavailable: 6,
    clock_start_missed: 7,
    protocol_violation: 8,
    identity_mismatch: 9,
    spawn_unavailable: 10,
    scene_unavailable: 11,
    input_sequence_exhausted: 12,
    auth_rejected: 13
  ]

  @doc "原因名 => 线上数值，例如 `end_reason(:protocol_violation) == 8`。"
  @spec end_reason(atom()) :: 1..13
  def end_reason(name), do: Keyword.fetch!(@end_reasons, name)

  @doc "线上数值 => 原因名；不在表里的数值返回 nil。"
  @spec end_reason_name(integer()) :: atom() | nil
  def end_reason_name(code),
    do: Enum.find_value(@end_reasons, fn {name, value} -> if value == code, do: name end)

  @doc "全部原因名与数值（测试与日志用）。"
  @spec end_reasons() :: keyword(1..13)
  def end_reasons, do: @end_reasons

  @doc "未分配 identity 的 application close code；13（`:auth_rejected`）仅用于认证拒绝。接受原因名或数值。"
  @spec pre_auth_close(atom() | 1..13) :: pos_integer()
  def pre_auth_close(reason) when is_atom(reason), do: pre_auth_close(end_reason(reason))
  def pre_auth_close(reason) when reason in 1..13, do: 0x10000 + reason

  @doc "canonical Y-up yaw 对应水平朝向。"
  @spec yaw_forward(number()) :: {float(), float(), float()}
  def yaw_forward(yaw),
    do: {:math.cos(yaw * 2 * :math.pi() / 65536), 0.0, :math.sin(yaw * 2 * :math.pi() / 65536)}

  @doc "最短 yaw 差（量化角单位）；恰半圈选正向。"
  @spec yaw_delta(integer(), integer()) :: integer()
  def yaw_delta(from, to) do
    delta = Integer.mod(to - from, 65536)
    if delta > 32768, do: delta - 65536, else: delta
  end

  # BEAM 浮点数均有限，先限制分量，避免极大输入平方溢出。
  defp unit_vector?({x, y, z})
       when is_number(x) and is_number(y) and is_number(z) and abs(x) < 1.01 and abs(y) < 1.01 and
              abs(z) < 1.01 do
    n = x * x + y * y + z * z
    n > 0.99 and n < 1.01
  end

  defp unit_vector?(_), do: false

  defp accept_m1(%Session.SessionStart{profile: profile}),
    do: MmoContracts.Session.Wire.valid_profile!(profile)

  defp accept_m1(%Session.InputStart{anchor_tick: a, origin_tick: origin}),
    do: true = origin == a + 30

  defp accept_m1(%Session.Transfer{
         identity: old,
         next_identity: next,
         cut_tick: tick,
         processed_input_seq: seq
       }) do
    true =
      old.session_epoch > 0 and old.scene_id > 0 and old.scene_epoch > 0 and
        next.session_epoch > old.session_epoch and next.scene_id > 0 and
        next.scene_id != old.scene_id and
        next.scene_epoch > 0 and seq > 0 and tick >= seq
  end

  defp accept_m1(%Session.BodyState{
         life: life,
         recoverable: recoverable,
         status: status,
         injuries: injuries,
         protein_g: protein
       }),
       do:
         true =
           life + recoverable <= 100 and status <= 2 and protein >= 0 and
             Enum.all?(
               injuries,
               &(&1.severity > 0 and &1.heal <= 100 and
                   (&1.remaining_s >= 0 or &1.remaining_s in [-1.0, -2.0]))
             )

  defp accept_m1(%Session.ToolState{
         target_id: id,
         target_life: generation,
         part: part,
         life: life,
         recoverable: recoverable
       }),
       do:
         true =
           id > 0 and generation > 0 and part in ["head", "torso", "legs"] and
             life + recoverable <= 100

  defp accept_m1(%Session.EntityEnter{life_generation: life, body_status: status}) do
    true = life > 0 and status in 0..2
    :ok
  end

  defp accept_m1(%Session.TradeAction{action: action, assets: assets}) do
    true = action in 1..6
    valid_trade_assets!(assets)
    :ok
  end

  defp accept_m1(%Session.TradeUpdate{
         state: state,
         self_assets: self_assets,
         peer_assets: peer_assets,
         tax_bps: tax_bps
       }) do
    true = state in 1..5 and tax_bps <= 5000
    valid_trade_assets!(self_assets)
    valid_trade_assets!(peer_assets)
    :ok
  end

  defp accept_m1(%Session.TradeResult{status: status}) do
    true = status in 0..3
    :ok
  end

  defp accept_m1(%Session.MarketQuery{hub_id: hub_id, asset_kind: kind}) do
    true = byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and kind in 0..1
    :ok
  end

  defp accept_m1(%Session.MarketView{
         hub_id: hub_id,
         buy_orders: buys,
         sell_orders: sells,
         my_orders: mine,
         deliveries: deliveries,
         broker_fee_bps: broker_bps,
         sales_tax_bps: tax_bps
       }) do
    true =
      byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and
        broker_bps <= 5000 and tax_bps <= 5000

    valid_market_orders!(buys)
    valid_market_orders!(sells)
    valid_market_orders!(mine)
    valid_market_deliveries!(deliveries)
    :ok
  end

  defp accept_m1(%Session.MarketAction{hub_id: hub_id, action: action, asset_kind: kind}) do
    true =
      byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and
        action in 1..6 and kind in 0..1

    :ok
  end

  defp accept_m1(%Session.MarketResult{status: status}) do
    true = status in 0..2
    :ok
  end

  defp accept_m1(%Session.SpellBookState{
         max_spells: max_spells,
         spells: spells,
         has_skill_bar: has_skill_bar,
         skill_bar: skill_bar
       }) do
    true =
      max_spells > 0 and length(spells) <= max_spells and
        Enum.all?(spells, &valid_spell_entry?/1) and
        has_skill_bar in [0, 1] and
        ((has_skill_bar == 0 and skill_bar == []) or
           (has_skill_bar == 1 and length(skill_bar) == 9 and
              Enum.all?(skill_bar, &valid_skill_bar_slot?/1)))

    :ok
  end

  defp accept_m1(%Session.SpellBookAction{
         action: action,
         spell_id: spell_id,
         name: name,
         program: program,
         skill_bar: skill_bar
       }) do
    true = action in 0..4 and byte_size(name) <= 64 and byte_size(program) <= 512

    true =
      case action do
        0 ->
          spell_id == 0 and name == "" and program == <<>> and skill_bar == []

        1 ->
          spell_id == 0 and byte_size(name) in 1..64 and byte_size(program) in 1..512 and
            skill_bar == []

        2 ->
          spell_id > 0 and byte_size(name) in 1..64 and byte_size(program) in 1..512 and
            skill_bar == []

        3 ->
          spell_id > 0 and name == "" and program == <<>> and skill_bar == []

        4 ->
          spell_id == 0 and name == "" and program == <<>> and
            length(skill_bar) in [0, 9] and Enum.all?(skill_bar, &valid_skill_bar_slot?/1)
      end

    :ok
  end

  defp accept_m1(%Session.SpellBookResult{action: action, status: status, reason: reason}) do
    true = action in 0..4 and status in [0, 1] and byte_size(reason) in 1..64
    :ok
  end

  defp accept_m1(%Session.ContractQuery{hub_id: hub_id, scope: scope}) do
    true = byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and scope in 0..3
    :ok
  end

  defp accept_m1(%Session.ContractView{
         hub_id: hub_id,
         standing_tier: tier,
         broker_fee_bps: broker_bps,
         sales_tax_bps: tax_bps,
         guild_tax_bps: guild_bps,
         hub_org_share_bps: org_share_bps,
         contracts: contracts
       }) do
    true =
      byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and
        tier in 0..5 and broker_bps <= 5000 and tax_bps <= 5000 and
        guild_bps <= 2000 and org_share_bps <= 10_000 and
        length(contracts) <= @max_contract_entries

    Enum.each(contracts, &valid_contract_entry!/1)
    :ok
  end

  defp accept_m1(%Session.ContractAction{
         hub_id: hub_id,
         action: action,
         offer_assets: offer_assets,
         ask_assets: ask_assets,
         ttl_hours: ttl_hours
       }) do
    true =
      byte_size(hub_id) > 0 and byte_size(hub_id) <= 64 and
        action in 1..3 and ttl_hours <= 168

    valid_contract_assets!(offer_assets)
    valid_contract_assets!(ask_assets)
    :ok
  end

  defp accept_m1(%Session.ContractResult{status: status}) do
    true = status in 0..2
    :ok
  end

  defp accept_m1(%Session.Say{channel: channel}) do
    if channel in 0..1, do: :ok, else: {:error, :invalid_channel}
  end

  defp accept_m1(%Session.Speech{channel: channel}) do
    if channel in 0..1, do: :ok, else: {:error, :invalid_channel}
  end

  defp accept_m1(%Session.NpcStatus{flags: flags, activity: activity}) do
    true = flags in 0..1 and byte_size(activity) <= 128
    :ok
  end

  defp accept_m1(%Session.WorldClock{game0_us: game0_us, day_duration_s: day_duration_s}) do
    true = game0_us >= 0 and game0_us < @world_clock_day_us and day_duration_s > 0
    :ok
  end

  defp accept_m1(%Session.WeatherFrame{
         source: source,
         t0_us: t0_us,
         t1_us: t1_us,
         from: from,
         to: to
       }) do
    true = source in [0, 1] and t1_us > t0_us and t1_us - t0_us <= @max_weather_frame_span_us
    valid_weather_sample!(from)
    valid_weather_sample!(to)
    :ok
  end

  defp accept_m1(%Session.FloatingIslandState{
         island_id: island_id,
         anchor_x: ax,
         anchor_y: ay,
         anchor_z: az,
         flags: flags
       }) do
    true =
      byte_size(island_id) in 1..64 and
        flags in 0..1 and
        rem(ax, 16) == 0 and rem(ay, 16) == 0 and rem(az, 16) == 0

    :ok
  end

  # 所有浮点（含向量）和字符串已由 Wire 排除非有限数与非法 UTF-8。
  defp accept_m1(%Session.VehicleAction{} = a) do
    true = a.action_kind in 0..7 and a.flags in 0..31 and byte_size(a.target_id) <= 128
    true = if a.action_kind == 0, do: a.vehicle_id == 0, else: a.vehicle_id > 0
    :ok
  end

  defp accept_m1(%Session.VehicleActionResult{} = r) do
    true = r.action_kind in 0..7 and r.ok in 0..1 and byte_size(r.reason) in 1..128
    true = if r.ok == 1, do: r.reason == "ok" and r.vehicle_id > 0, else: r.reason != "ok"
    :ok
  end

  defp accept_m1(%Session.VehicleEnter{} = e) do
    true = e.vehicle_id > 0 and e.vehicle_kind in 0..3 and e.grounded in 0..1

    true =
      byte_size(e.spec_id) in 1..128 and byte_size(e.name) in 1..128 and length(e.cells) <= 2048

    :ok
  end

  defp accept_m1(%Session.VehicleState{} = s) do
    true =
      s.vehicle_id > 0 and s.grounded in 0..1 and s.flags in 0..31 and s.substrate_kind in 0..2

    true = length(s.riders) <= Session.VehicleState.max_riders()

    # BEAM 浮点值均有限，wire 读浮点时已拒绝 Inf / NaN。
    ids =
      Enum.map(s.riders, fn %Session.VehicleRider{
                              cid: cid,
                              local_pos: {x, y, z},
                              local_yaw_rad: yaw
                            } ->
        true =
          is_integer(cid) and cid > 0 and is_float(x) and is_float(y) and is_float(z) and
            is_float(yaw)

        cid
      end)

    true = Enum.uniq(ids) == ids
    true = s.helm_holder_cid == 0 or s.helm_holder_cid in ids
    :ok
  end

  defp accept_m1(%Session.VehicleLeave{vehicle_id: id, reason: reason}) do
    true = id > 0 and reason in 0..2
    :ok
  end

  defp accept_m1(%Session.ItemUseAction{} = a) do
    true = a.request_id in 0..0xFFFFFFFFFFFFFFFF

    true =
      a.item_id in 1..65535 and byte_size(a.slots_text) <= 128 and
        MmoContracts.Consumables.valid_text?(a.slots_text)

    :ok
  end

  defp accept_m1(%Session.ActiveEffectsState{} = s) do
    true = s.request_id in 0..0xFFFFFFFFFFFFFFFF

    true =
      s.ok in 0..1 and byte_size(s.reason) in 1..128 and
        MmoContracts.Consumables.valid_text?(s.reason) and
        s.ok == 1 == (s.reason == "ok")

    true = length(s.effects) <= MmoContracts.Consumables.limit()
    MmoContracts.Session.Wire.ordered!(Enum.map(s.effects, & &1.effect_id))

    Enum.each(s.effects, fn e ->
      true =
        MmoContracts.Consumables.valid_id?(e.effect_id) and
          MmoContracts.Consumables.valid_name?(e.effect_name)

      true =
        nonnegative?(e.remaining_s) and nonnegative?(e.duration_s) and
          e.remaining_s <= e.duration_s + 1.0e-6

      effect_values!(
        e.heal_rate_mult,
        e.warmth_clo_bonus,
        e.heat_resist_bonus_pct,
        e.armor_bonus,
        e.coherence_bonus
      )
    end)

    effect_values!(
      s.total_heal_rate_mult,
      s.total_warmth_clo_bonus,
      s.total_heat_resist_bonus_pct,
      s.total_armor_bonus,
      s.total_coherence_bonus
    )
  end

  defp accept_m1(%Session.EquipmentAction{} = a) do
    true = MmoContracts.Consumables.valid_text?(a.slots_text)

    true =
      case a.action do
        1 -> a.slot in 1..8 and a.item_id in 1..65535 and byte_size(a.slots_text) <= 128
        2 -> a.slot in 1..8 and a.item_id == 0 and a.slots_text == ""
        3 -> a.slot == 0 and a.item_id == 0 and a.slots_text == ""
        _ -> false
      end

    :ok
  end

  defp accept_m1(%Session.EquipmentState{} = s) do
    true =
      s.ok in 0..1 and MmoContracts.Consumables.valid_text?(s.reason) and
        byte_size(s.reason) in 1..128 and
        s.ok == 1 == (s.reason == "ok")

    :ok = equipment_domain!(s)
  end

  defp accept_m1(%Session.ItemInventoryState{items: items}) do
    true = length(items) <= 256

    Enum.each(items, fn %Session.ItemStackEntry{} = e ->
      true =
        e.item_id > 0 and e.count > 0 and byte_size(e.slots_text) <= 128 and
          byte_size(e.name) in 1..64 and e.power >= 0.0
    end)

    :ok
  end

  defp accept_m1(%Session.ItemCraftAction{} = a) do
    true =
      a.request_id > 0 and a.item_id > 0 and a.has_station in 0..1 and
        byte_size(a.slots_text) <= 128

    :ok
  end

  defp accept_m1(%Session.RemoteSurfaceQuery{} = q) do
    true = q.request_id > 0 and q.purpose === 1 and unit_vector?(q.direction)
    :ok
  end

  defp accept_m1(%Session.RemoteSurfaceResult{} = r) do
    true =
      r.request_id > 0 and byte_size(r.reason) in 1..64 and
        MmoContracts.Consumables.valid_text?(r.reason)

    true = r.ok in [0, 1]

    if r.ok == 1 do
      true = r.granularity in 0..2 and unit_vector?(r.hit_normal)
      {x, y, z} = r.hit_point
      true = is_number(x) and is_number(y) and is_number(z)
      true = is_number(r.distance_m) and r.distance_m >= 0
      true = r.material in 0..0xFFFF and r.owner_occurrence in 0..0xFFFFFFFF

      true =
        Enum.all?(
          [r.micro_x, r.micro_y, r.micro_z],
          &(&1 in -0x8000000000000000..0x7FFFFFFFFFFFFFFF)
        )
    else
      true =
        r === %Session.RemoteSurfaceResult{
          identity: r.identity,
          request_id: r.request_id,
          reason: r.reason
        }
    end

    :ok
  end

  defp accept_m1(%Session.ForgeProgress{} = p) do
    true = p.request_id > 0 and p.item_id > 0 and p.world_seq > 0
    true = p.station_kelvin > 0 and p.blank_kelvin > 0 and p.min_kelvin > 0
    true = p.required_ms > 0 and p.work_ms in 0..p.required_ms
    :ok
  end

  defp accept_m1(%Session.ItemActionResult{} = r) do
    true =
      r.ok in 0..1 and byte_size(r.reason) in 1..128 and byte_size(r.name) <= 64 and
        if(r.ok == 1,
          do: r.reason == "ok" and r.item_id > 0 and r.count > 0,
          else: r.reason != "ok" and r.count == 0 and r.world_seq == 0
        )

    :ok
  end

  defp accept_m1(%Session.ProspectResult{} = r) do
    # 身份、请求号和事务序号的 u64 位宽由 Wire 统一约束。
    %Session.Identity{} = r.identity

    true =
      r.ok in 0..1 and byte_size(r.reason) in 1..128 and
        MmoContracts.Consumables.valid_text?(r.reason) and
        r.ok == 1 == (r.reason == "ok")

    true = r.ok == 1 or r.world_seq === 0

    if r.ok == 0 or r.cells == [] do
      true = r.duration_ms === 0 and r.radius_m === 0 and r.cells == []
    else
      true = r.duration_ms in 1..60_000 and r.radius_m in 1..64 and length(r.cells) <= 128

      true =
        Enum.all?(r.cells, fn %Session.ProspectCell{} = cell ->
          cell.material_id in 1..65_535 and
            Enum.all?([cell.x, cell.y, cell.z], &(&1 in -2_147_483_648..2_147_483_647))
        end)

      true = Enum.uniq_by(r.cells, &{&1.x, &1.y, &1.z}) == r.cells
    end

    :ok
  end

  defp accept_m1(%Session.CreativeLicenseAction{} = a) do
    true =
      a.action in 1..6 and a.mode in 0..1 and byte_size(a.target_id) in 1..128 and
        byte_size(a.spell_name) <= 64 and (a.action != 5 or a.mode != 0 or a.price == 0)

    :ok
  end

  defp accept_m1(%Session.CreativeLicenseResult{} = r) do
    true =
      r.action in 1..6 and r.ok in 0..1 and r.mode in 0..1 and r.licensed in 0..1 and
        byte_size(r.reason) in 1..128 and byte_size(r.target_id) <= 128 and
        (r.action == 4 or r.new_spell_id == 0) and
        if(r.ok == 1,
          do: r.reason == "ok",
          else: r.reason != "ok" and r.licensed == 0 and r.new_spell_id == 0
        )

    :ok
  end

  defp accept_m1(%Session.ServiceDirectory{endpoints: endpoints}) do
    true = length(endpoints) <= MmoContracts.Services.max_endpoints()

    Enum.each(endpoints, fn %Session.ServiceEndpointEntry{} = e ->
      true =
        MmoContracts.Services.valid_endpoint_text?(e.endpoint_id, e.target_id, e.label) and
          e.carrier_kind in 1..2 and
          e.service_kind in 1..2 and
          MmoContracts.Services.valid_reach?(e.reach_m) and
          if(e.carrier_kind == 2, do: e.carrier_entity_id > 0, else: e.carrier_entity_id == 0)
    end)

    :ok
  end

  defp accept_m1(%Session.OrderBoardQuery{target_id: target_id}) do
    true = byte_size(target_id) <= 64
    :ok
  end

  defp accept_m1(%Session.OrderBoardView{} = v) do
    true =
      MmoContracts.Services.valid_board_text?(v) and
        v.registered in 0..1 and
        v.rank in 0..6 and
        v.suspended in 0..1 and
        v.in_enclave in 0..1 and
        length(v.commissions) <= MmoContracts.Services.max_commissions()

    Enum.each(v.commissions, fn %Session.OrderCommissionEntry{} = c ->
      true =
        MmoContracts.Services.valid_commission?(c) and
          c.party_shared_rep in 0..1 and
          c.accepted in 0..1 and
          c.ready_to_turn_in in 0..1
    end)

    :ok
  end

  defp accept_m1(%Session.OrderBoardAction{} = a) do
    true =
      byte_size(a.target_id) <= 64 and
        a.action in 1..4 and
        byte_size(a.commission_key) <= 64 and
        if(a.action in 3..4, do: byte_size(a.commission_key) > 0, else: true)

    :ok
  end

  defp accept_m1(%Session.OrderBoardResult{} = r) do
    true =
      r.ok in 0..1 and
        byte_size(r.reason) in 1..128 and
        r.rank in 0..6 and
        if(r.ok == 1, do: r.reason == "ok", else: r.reason != "ok")

    :ok
  end

  defp accept_m1(%Session.SovereigntyQuery{world_id: world_id}) do
    true = byte_size(world_id) <= 64
    :ok
  end

  defp accept_m1(%Session.SovereigntyView{} = v) do
    true =
      byte_size(v.world_id) <= 64 and
        byte_size(v.actor_chain_text) <= @max_actor_chain_bytes and
        v.can_declare_war in 0..1 and
        v.current_utc_hour in 0..23 and
        length(v.zones) <= @max_sovereignty_zones and
        length(v.hubs) <= @max_sovereignty_entries and
        length(v.wars) <= @max_sovereignty_entries and
        length(v.frozen_plots) <= @max_sovereignty_entries and
        length(v.vaults) <= @max_sovereignty_entries

    Enum.each(v.zones, fn %Session.SovereigntyZoneEntry{} = z ->
      true =
        z.security_tier in 1..5 and z.tax_bps <= 2_000 and
          byte_size(z.name) <= 64 and byte_size(z.sovereign_name) <= 64
    end)

    Enum.each(v.hubs, fn %Session.SovereigntyHubEntry{} = h ->
      true =
        h.hub_id > 0 and h.state in 1..5 and
          h.vuln_start_utc in 0..23 and h.vuln_end_utc in 0..23 and
          h.can_manage in 0..1 and h.can_contest in 0..1 and
          byte_size(h.zone_name) <= 64 and byte_size(h.alliance_name) <= 64 and
          byte_size(h.next_transition_text) <= 128
    end)

    Enum.each(v.wars, fn %Session.GuildWarEntry{} = w ->
      true =
        w.war_id > 0 and w.state in 1..4 and
          w.locked_hostile in 0..1 and w.can_renew in 0..1 and
          byte_size(w.attacker_name) <= 64 and byte_size(w.defender_name) <= 64 and
          byte_size(w.phase_timer_text) <= 128
    end)

    Enum.each(v.frozen_plots, fn %Session.FrozenPlotEntry{} = f ->
      true =
        f.grace_id > 0 and f.grace_remaining_hours >= 0.0 and f.can_evacuate in 0..1 and
          byte_size(f.zone_name) <= 64 and byte_size(f.holder_label) <= 64 and
          byte_size(f.bounds_text) <= 64
    end)

    Enum.each(v.vaults, fn %Session.PlotVaultEntry{} = pv ->
      true =
        pv.vault_id > 0 and byte_size(pv.zone_name) <= 64 and byte_size(pv.label) <= 64 and
          byte_size(pv.reason_text) <= 64
    end)

    :ok
  end

  defp accept_m1(%Session.SovereigntyAction{} = a) do
    true =
      byte_size(a.world_id) <= 64 and
        a.action in 1..9 and
        byte_size(a.text_param) <= 64

    :ok
  end

  defp accept_m1(%Session.SovereigntyResult{} = r) do
    true =
      r.ok in 0..1 and r.action in 0..9 and byte_size(r.reason) in 1..128 and
        if(r.ok == 1, do: r.reason == "ok", else: r.reason != "ok")

    :ok
  end

  defp accept_m1(%Session.OrgAction{} = a) do
    true = a.action in 1..11 and byte_size(a.text_param) <= 64 and String.valid?(a.text_param)
    true = a.action != 10 or a.value in 1..4
    :ok
  end

  defp accept_m1(%Session.OrgResult{} = r) do
    true = r.ok in 0..1 and r.action in 0..11 and byte_size(r.reason) in 1..128
    true = String.valid?(r.reason) and r.ok == 1 == (r.reason == "ok")
    :ok
  end

  defp accept_m1(%Session.OrgView{} = v) do
    true =
      v.alliance_kind in 0..2 and v.is_alliance_executor in 0..1 and v.guild_tax_bps in 0..2000

    {:ok, _} = MmoContracts.OrgPermissions.from_mask(v.my_permissions_mask)

    true =
      length(v.members) <= @max_org_members and length(v.roles) <= 16 and
        length(v.standings) <= 64 and length(v.known_orgs) <= 64

    true = Enum.all?([v.guild_name, v.alliance_name, v.my_role_name], &org_text?/1)

    Enum.each(v.members, fn %Session.OrgMemberEntry{} = m ->
      true =
        m.is_leader in 0..1 and m.priority in 0..65535 and org_text?(m.name) and
          org_text?(m.role_name)
    end)

    Enum.each(v.roles, fn %Session.OrgRoleEntry{} = r ->
      {:ok, _} = MmoContracts.OrgPermissions.from_mask(r.permissions_mask)

      true =
        r.is_default in 0..1 and r.priority in 0..65535 and org_text?(r.name) and
          org_text?(r.system_key)
    end)

    Enum.each(v.standings, fn %Session.OrgStandingEntry{} = s ->
      true =
        s.target_kind in 1..3 and s.relation in 1..4 and s.locked in 0..1 and
          org_text?(s.target_name)
    end)

    Enum.each(v.known_orgs, fn %Session.OrgDirectoryEntry{} = o ->
      true = o.kind in 1..3 and org_text?(o.name)
    end)

    :ok
  end

  defp accept_m1(_), do: :ok

  defp org_text?(text), do: byte_size(text) <= 65535 and String.valid?(text)

  defp valid_contract_entry!(%Session.ContractEntry{
         contract_id: id,
         status: status,
         issuer_cid: issuer,
         issuer_name: name,
         offer_assets: offer_assets,
         ask_assets: ask_assets
       }) do
    true = id > 0 and status in 1..4 and issuer > 0 and byte_size(name) <= 64
    valid_contract_assets!(offer_assets)
    valid_contract_assets!(ask_assets)
    :ok
  end

  defp valid_weather_sample!(%Session.WeatherSample{
         month: month,
         air_temperature_c: air_t,
         precipitation_mm_per_h: precip,
         snow_share: snow,
         wind_direction_deg: wind_dir,
         wind_speed_mps: wind_speed,
         wind_gust_intensity: gust,
         cloud_coverage: cloud,
         fog: fog,
         dust: dust,
         thunder_lightning: thunder,
         season_phase: phase,
         season_spring: sp,
         season_summer: su,
         season_autumn: au,
         season_winter: wi,
         season_frost: frost,
         season_aridity: aridity
       }) do
    true =
      month in 1..12 and
        air_t >= -100.0 and air_t <= 100.0 and
        precip >= 0.0 and precip <= 10_000.0 and
        snow >= 0.0 and snow <= 1.0 and
        wind_dir >= 0.0 and wind_dir < 360.0 and
        wind_speed >= 0.0 and wind_speed <= 500.0 and
        gust >= 0.0 and gust <= 1.0 and
        cloud >= 0.0 and cloud <= 1.0 and
        fog >= 0.0 and fog <= 1.0 and
        dust >= 0.0 and dust <= 1.0 and
        thunder >= 0.0 and thunder <= 1.0 and
        phase >= 0.0 and phase < 4.0 and
        sp >= 0.0 and sp <= 1.0 and
        su >= 0.0 and su <= 1.0 and
        au >= 0.0 and au <= 1.0 and
        wi >= 0.0 and wi <= 1.0 and
        abs(sp + su + au + wi - 1.0) <= 1.0e-6 and
        frost >= 0.0 and frost <= 1.0 and
        aridity >= 0.0 and aridity <= 1.0

    :ok
  end

  defp valid_spell_entry?(%Session.SpellEntry{
         spell_id: spell_id,
         name: name,
         program: program
       }) do
    spell_id > 0 and byte_size(name) in 1..64 and byte_size(program) in 1..512
  end

  defp valid_skill_bar_slot?(%Session.SkillBarSlot{
         kind: 0,
         tool_id: 0,
         spell_id: 0,
         preset_id: ""
       }),
       do: true

  defp valid_skill_bar_slot?(%Session.SkillBarSlot{
         kind: 1,
         tool_id: tool_id,
         spell_id: 0,
         preset_id: ""
       })
       when tool_id > 0,
       do: true

  defp valid_skill_bar_slot?(%Session.SkillBarSlot{
         kind: 2,
         tool_id: 0,
         spell_id: 0,
         preset_id: preset_id
       })
       when byte_size(preset_id) in 1..64,
       do: true

  defp valid_skill_bar_slot?(%Session.SkillBarSlot{
         kind: 3,
         tool_id: 0,
         spell_id: spell_id,
         preset_id: ""
       })
       when spell_id > 0,
       do: true

  defp valid_skill_bar_slot?(_), do: false

  defp valid_market_orders!(orders) do
    true = length(orders) <= @max_market_entries

    true =
      Enum.all?(orders, fn %Session.MarketOrderEntry{
                             order_id: id,
                             side: side,
                             asset_kind: ak,
                             asset_id: aid,
                             unit_pack: pack,
                             unit_price: price,
                             owner_kind: ok
                           } ->
        id > 0 and side in 1..2 and ak == 1 and aid > 0 and pack > 0 and price > 0 and ok in 1..2
      end)
  end

  defp valid_market_deliveries!(deliveries) do
    true = length(deliveries) <= @max_market_entries

    true =
      Enum.all?(deliveries, fn %Session.MarketDeliveryEntry{
                                 delivery_id: id,
                                 asset_kind: ak,
                                 asset_id: aid,
                                 amount: amount,
                                 source_kind: sk
                               } ->
        id > 0 and ak == 1 and aid > 0 and amount > 0 and sk in 1..7
      end)
  end

  @doc "装备提交与 53 共用可表示域，提交前只检查载荷，不创建网络帧。"
  def validate_equipment(sheet) do
    equipment_domain!(sheet)
  rescue
    _ in [MatchError, ArgumentError, FunctionClauseError] -> {:error, :invalid_equipment_stats}
  end

  defp equipment_domain!(s) do
    true = s.warmth_score in 0..65535 and s.energy_cap_bonus_j in 0..0xFFFFFFFFFFFFFFFF
    true = is_float(s.comfort_min_c)

    true =
      Enum.all?(
        [
          s.attack_power,
          s.mining_power,
          s.total_armor,
          s.head_armor,
          s.torso_armor,
          s.legs_armor,
          s.total_clo,
          s.total_mass_kg,
          s.coherence_bonus,
          s.move_speed_factor,
          s.damage_reduction_pct,
          s.heat_resist_pct
        ],
        &nonnegative?/1
      )

    true = s.move_speed_factor <= 1 and s.damage_reduction_pct <= 100 and s.heat_resist_pct <= 100
    true = length(s.slots) <= 8

    Enum.reduce(s.slots, 0, fn e, prev ->
      true = e.slot in 1..8 and e.slot > prev and e.item_id in 1..65535 and e.category in 1..7

      true =
        byte_size(e.slots_text) <= 128 and byte_size(e.name) in 1..64 and
          byte_size(e.holdable_id) <= 64

      true =
        Enum.all?([e.name, e.slots_text, e.holdable_id], &MmoContracts.Consumables.valid_text?/1)

      true =
        Enum.all?(
          [e.mass_kg, e.power, e.armor, e.insulation_clo, e.thermal_shield],
          &nonnegative?/1
        ) and e.thermal_shield <= 0.95

      e.slot
    end)

    :ok
  end

  defp effect_values!(heal, clo, heat, armor, coherence) do
    true = Enum.all?([heal, clo, heat, armor, coherence], &nonnegative?/1)
    true = heal >= 1 and heal <= 4 and clo <= 6 and heat <= 85 and armor <= 120 and coherence <= 4
    :ok
  end

  defp nonnegative?(v), do: is_float(v) and v >= 0

  defp asset_key(asset), do: {asset.kind, asset.id, asset.slots_text}

  defp valid_trade_assets!(assets) do
    MmoContracts.Session.Wire.ordered!(Enum.map(assets, &asset_key/1))
  end

  defp valid_contract_assets!(assets) do
    true =
      Enum.all?(assets, fn %Session.TradeAsset{kind: kind, id: id, amount: amount} ->
        kind == 1 and id > 0 and amount > 0
      end)

    MmoContracts.Session.Wire.ordered!(Enum.map(assets, &{&1.kind, &1.id}))
  end
end
