defmodule VoxelRegion.Magic.Structure do
  @moduledoc """
  符号组合魔法 v2（切片 0c）：运行中结构对象的纯值步进。

  设计来源：TheWorldBook `docs/2026-11-19-glyph-composition-game-design.md` v2.9（下称“设计”）§4.3、§5.1–5.5、§5.8、
  §7.3；落地决策见 `docs/10-active/magic/2026-11-19-glyph-v2-server-landing.md`（D3 整数 mJ 即真值、D4 按热提交拍号推进）。
  运行期常数全部读目录 v5 `runtime`（schema 文档 §4）；本模块只保留设计正文写死、目录没有字段的归一常数。

  §4.3 运行期公式（`environment/4`、`disruption_rate/4`、`repair_unit_cost_j/2`、`repair_cap/3`、`running_loss_w/3`、
  `steady_load/4`）在这里唯一定义并公开；报价 `Magic.Cost` 直接调用，不复制。它们接受结构值或报价值（二者都带
  `units`、`precision`、`volume_m3`、`phi_cap_w`、`r_base_per_s`）。

  ## 职责边界

  本模块只做纯计算：不读 World、不发消息、不写世界、不读墙钟、不用随机源（铁律 5）。调用方（World 的热提交点）
  每拍先用**拍首**的结构值为每个目标取齐干预场（`disruption_field/4`），再调用各结构的 `step/4`，把显式读数交进来，
  最后把返回的 **请求** 与热结算放进同一笔 commit。暂停或积压冻结时调用方不调用即可，本模块没有“暂停”概念（D4）。

  ```mermaid
  flowchart LR
    W[World 热提交点] -->|拍首结构值| F[disruption_field/4<br/>t_eff 由拍首 E_op 定]
    F -->|本拍干预场| W
    W -->|拍号 + 环境读数 + 净热 + 供能 + 干预场| S[Structure.step/4]
    S -->|新结构值| W
    S -->|沉积/热释放/施法者侧热 请求| W
    S -->|事件、触发、账目、观测量| W
  ```

  ## 干预活动拍首预付（设计 §5.3 第 0′ 步、§5.3.3，v2.9 A1）

  发出者（带〈乱〉的结构）本拍的活动在任何结构步进之前、按它自己的拍首 E_op 预付：
  t_eff = min(名义存续, max(0, E_op拍首 − E_min) ÷ P_act)，扣除 t_eff × P_act。t_eff 只依赖发出者自身的拍首状态，
  所以由同一个私有函数（`prepayment/2`）算出，`disruption_field/4` 用它给目标场的存续，发出者自己的 `step/4` 在第一步
  用它扣款，二者按构造一致。`disruption_field/4` 只接受拍首状态（`tick = last_tick + 1` 的运行中结构），对已步进的
  结构没有匹配子句、显式失败——这样“结果与处理顺序无关”由函数契约保证，不依赖 World 按 id 升序步进。

  不另设公开的 `prepay_activity` 函数，理由：预付额是拍首状态的纯函数，在发出者自己的 `step/4` 里第一步扣除与
  “第 0′ 步立即扣除”逐位等价（第 0′ 步与第 3 步之间没有任何量读发出者的 E_op；热内核限流参数按第 0 步的值取）；
  单独的预付函数则要在结构里记“本拍已预付”的标记、让 `step/4` 依赖调用先后，并多出一份账目输出。

  ## 能量与账目（整数 mJ）

  储能分四个池，全部为整数 mJ：运转储能 `e_op_mj`、热份额 `e_th_mj`、动能 `kinetic_mj`、未沉积泄漏 `pending_leak_mj`。
  每次调用返回的账目满足：`Σ 流入 = Σ 流出 + (stored_after − stored_before)`，逐项为整数，无舍入吞没。
  唯一的跨系统舍入是热内核的 f64 净热换算为 mJ（四舍五入、半数远离零，设计 §5.8），残差以 `heat_rounding_mj`
  单列交给 World 记入分区账目 `structure_rounding_mj`。

  动能单列，只经 `settle_kinetic/1` 与终止释放离开结构，一律在落点或命中点所在格沉积为热、不进热份额
  （设计 §5.3.3 R7③）；该出口是动量接触（决策稿风险 4）将要替换的唯一位置。

  出账细则按设计 §5.3.3：活动在拍首预付（见上节，A1）；其余出账按 泄漏 → 发光 的顺序从预付后的余额支付、E_op
  不为负，未付的部分不发生（R7②）；活动能整笔计为灵炁辐射 `activity_mj`，不进 pending_leak（R3）；
  R_max 中的供能取施法者本拍推送的链功率（R7④）；〈散〉不收调整耗散（R7①）。

  ## 每拍顺序（设计 §5.3，P1 范围）

  第 0′ 步活动预付 → 第 2 步热 → 第 3 步供能 → 第 1、5 步 env、装载、扰乱、修复上限 → 第 6 步修复与欠账（含干预剂量
  与邻近终止释放剂量）→ 第 7 步出账 → 第 8 步泄漏沉积 → 第 10 步终止检查 → 第 12 步条件求值。第 0 步与热内核限流属于
  切片 1；第 4 步〈汲〉、第 9 步分段与泄放口为 P2；第 11 步热节点休眠需要接触节点温差，由 World 侧判定（切片 1/5）。

  ## 终止类型（设计 §5.5、§11.3）

  `:exhausted` 断供衰竭（3）、`:collapsed` 过载崩解（4）、`:dispelled` 驱散（5）、`:released` 主动终止（6）。
  第 10 步按设计 §5.5（v2.7 R4）的顺序取第一个成立的：相干跌破且 debt_int > debt/2 → 驱散；相干跌破且
  x ≥ 0.8·x* → 过载崩解；其余（含 E_op < E_min）→ 断供衰竭。线上编号属于协议切片，本模块只给类型。
  """

  alias VoxelRegion.Magic.{Catalog, Program}
  alias VoxelRegion.Magic.Program.{Glyph, Group, Rule}

  # 热提交拍长（D4：结构时钟 = 热提交拍号，每拍 0.5 模拟秒）。这是全仓唯一的拍长定义（设计 v2.7 R9、决策稿 Q4-9）：
  # `world/thermal.ex` 的定时提交间隔与每次提交的模拟时长都引用 `tick_ms/0`。
  @tick_ms 500
  @tick_s @tick_ms / 1000

  # 设计正文写死、目录 v5 没有字段的归一常数（其余运行期常数都读目录 `runtime`）：
  # env 邻居项按 1 kW 归一（§4.3）；驱散剂量按 1 kW 归一（§7.3 写明的“1 kW × 1 s”常数）；终止释放剂量按 1 kJ 归一（§5.5）。
  @neighbor_power_unit_w 1000
  @dose_power_unit_w 1000
  @release_energy_unit_mj 1_000_000
  @sample_threshold_mj 1_000_000
  # 过载崩解要求 x ≥ 0.8·x*（§5.5）。
  @overload_share 0.8
  # 〈满〉读数按 1/32 量化（§5.4）；阈值槽单位为基点（1/10000）。
  @load_steps 32
  @basis_points 10_000
  # debt 与 debt_int 的整数存储单位：1e-6 无量纲相干度单位，C = 1 − c_d·debt（§5.1，v2.7 R6）。
  @micro 1_000_000

  @typedoc "结构 id：`{创建事务 seq, n}`（与现行拟态记录同法；设计 §11.2 B6）。"
  @type id :: {non_neg_integer(), non_neg_integer()}

  @typedoc "终止类型，见 moduledoc。"
  @type termination :: :exhausted | :collapsed | :dispelled | :released

  @typedoc """
  报价（`Cost.quote_structure/3` 的产出）中本模块消费的字段。能量为整数 mJ，由报价方按设计 §11.4.7 的整数公式
  一次算定，与向施法者收取的物理能量是同一个整数，从而施放前后账目闭合。

  - `units`、`precision`、`volume_m3`：S、P、V（§4.5、§4.2）。
  - `e_cap_mj`：储能硬上限 E_cap（§4.4，含〈容 储能〉倍率）；`e_min_mj`：E_min = 目录 `min_energy_per_complexity_j` × S·P。
  - `phi_cap_w`：吞吐上限 Φ_cap（§4.4）。
  - `r_base_per_s`：修复基值 r0·Q·g_R（§4.3、§5.1 `r_base`）。
  - `e_th0_mj`、`c_th_j_per_k`、`t_ref_k`：出生热份额 C_th·(T0 − T_ref)、热容（无〈热〉时为 `nil`）、施放处环境温度
    （按 0.1 K 量化，§11.4.7 的 T_ref_dk）。
  - `kinetic_mj`：〈投〉的 ½·m·v²（无质量或无〈投〉时为 0）。
  """
  @type structure_quote :: %{
          units: number(),
          precision: number(),
          volume_m3: number(),
          e_cap_mj: pos_integer(),
          e_min_mj: pos_integer(),
          phi_cap_w: number(),
          r_base_per_s: number(),
          e_th0_mj: integer(),
          c_th_j_per_k: number() | nil,
          t_ref_k: number(),
          kinetic_mj: non_neg_integer()
        }

  @typedoc """
  一个干预场在本拍对某个目标的作用（`disruption_field/4` 的结果）：`env` 是环境因子增量，`seconds` 是本拍内
  从拍首起的存续时长，即发出者拍首预付的 t_eff（0 < seconds ≤ 0.5）。波包以相对区间 start_s、end_s 表示场与采样段的交集。
  """
  @type field :: %{
          optional(:start_s) => number(),
          optional(:end_s) => number(),
          env: float(),
          seconds: float()
        }

  @typedoc """
  `step/4` 的显式读数，全部由 World 提供：

  - `net_heat_j`：热内核本拍给本节点的净热（J，f64，流入为正；已限流；飞行中或无热耦合为 0）。
  - `feed_w`：供能链本拍功率上限（整数 W；无链为 0）。
  - `temperature_k`：测点温度；`local_temperature_k`：测点与结构分离时的结构环境温度；`cell_heat_capacity_j_per_k`：所在格热容（泄漏沉积阈值用）；`embedded`：是否嵌在固体内。
  - `neighbors`：World 在目录 `env_neighbor_radius_m` 内选出的贡献最大的 ≤ `env_neighbor_max` 个邻近结构
    `%{leak_w, distance_m}`（§5.3 第 1 步、§5.3.2）。
  - `fields`：本拍存续中的干预场（`disruption_field/4`）；不含结构自身发出的场（§7.3 R2：发出者不受自身场）。
  - `release_doses`：邻近终止释放 `%{energy_mj, distance_m}`（终止事件的 `released_mj` 与 < `release_dose_radius_m` 的
    距离）。由 World 给出：上一热拍以来终止的结构，按本拍拍首位置作用于释放时已存在的结构（决策稿 §11.3 #6，下一热拍生效，
    与处理顺序无关）；本模块只按 §5.5 逐项求和、不计入 `debt_int`。World 按（距离, 能量）排序给出，浮点和与释放先后无关。
  - `illuminance_bp`：拍首光感样本，关阀或无感光能力时为空。
  - `contact`：本拍是否发生〈遇〉接触（热拍中首次出现导热边，或投射物命中）。
  """
  @type inputs :: %{
          optional(:illuminance_bp) => non_neg_integer() | nil,
          optional(:local_temperature_k) => number(),
          net_heat_j: number(),
          feed_w: non_neg_integer(),
          temperature_k: number(),
          cell_heat_capacity_j_per_k: number(),
          embedded: boolean(),
          neighbors: [%{leak_w: number(), distance_m: number()}],
          fields: [field()],
          release_doses: [%{energy_mj: non_neg_integer(), distance_m: number()}],
          contact: boolean()
        }

  @typedoc """
  交给 World 提交的请求（本模块不写世界）：

  - `{:deposit_heat, mj, cause}`：在结构所在格沉积有限热源；`cause` 为 `:leak`（泄漏批量沉积中的热份额
    `leak_heat_fraction`）、`:release`（终止时运转储能中的热份额 `release_heat_fraction`）或 `:kinetic`（动能出口）。
  - `{:release_thermal, mj, port_temperature_k}`：终止时的热份额，每格至多加热（或冷却）到端口温度，余下计入辐射账（§5.2）。
  - `{:caster_heat, mj}`：供能推不进的部分，留在施法者一侧发热（§4.4，现有 `cast_waste` 科目）。
  - `{:split_spawn, spec}`：按序均分的碎片在接纳前无身份（`id: nil`），仅由 World 分配结构编号。
  """
  @type request ::
          {:deposit_heat, pos_integer(), :leak | :release | :kinetic}
          | {:release_thermal, integer(), float()}
          | {:caster_heat, pos_integer()}
          | {:split_spawn, %{count: 2..4, spread_deg: non_neg_integer(), fragments: [t()]}}

  @typedoc """
  一条被触发的规则：优先级、判定结果与要执行的响应（交给 World 按触发预算调度，再调 `respond/2`）。`contact` 是该规则
  是否读〈遇〉：World 据此区分〈散〉的线上事件（读〈遇〉的规则触发 → live 2，其余 → live 6，设计方答复 Q4-W3）。
  """
  @type trigger :: %{
          rule: non_neg_integer(),
          priority: non_neg_integer(),
          outcome: :met | :unmet | :undecidable,
          responses: [Glyph.t()],
          contact: boolean()
        }

  @typedoc """
  一次调用的输出。`ledger` 全部为整数 mJ（`heat_rounding_mj` 除外）：

  - `in`：`heat_mj`（净热，有符号）、`feed_mj`（供能链提供的全部能量）。
  - `out`：`feed_rejected_mj`、`light_mj`（发光）、`activity_mj`（干预活动）、`leak_heat_mj` / `leak_radiation_mj`
    （泄漏沉积的热半与灵炁辐射半）、`release_heat_mj` / `release_radiation_mj`（终止时运转储能两半）、
    `release_thermal_mj`（终止时热份额，有符号）、`kinetic_mj`（动能出口）。
  - `stored_before_mj` / `stored_after_mj`：四个储能池之和。

  `metrics` 是本拍可观测量（切片 1 的 `voxel_structure_*` 日志直接取用）。
  """
  @type outputs :: %{
          requests: [request()],
          events: [{:terminated, termination(), %{released_mj: non_neg_integer()}}],
          triggered: [trigger()],
          ledger: map(),
          metrics: map()
        }

  @type t :: %__MODULE__{}

  @enforce_keys [
    :id,
    :born_tick,
    :last_tick,
    :units,
    :precision,
    :volume_m3,
    :e_cap_mj,
    :e_min_mj,
    :phi_cap_w,
    :r_base_per_s,
    :t_ref_k,
    :e_op_mj
  ]
  defstruct [
    # 身份与时钟（热提交拍号）
    :id,
    :born_tick,
    :last_tick,
    # 计价与容量（来自报价）
    :units,
    :precision,
    :volume_m3,
    :e_cap_mj,
    :e_min_mj,
    :phi_cap_w,
    :r_base_per_s,
    # 热耦合：无〈热〉时 c_th 为 nil
    :t_ref_k,
    :e_op_mj,
    c_th_j_per_k: nil,
    e_th_mj: 0,
    kinetic_mj: 0,
    pending_leak_mj: 0,
    # 光学配置、最近一次权威样本和折叠计时（fold 为展开所需厘秒）。
    appearance: nil,
    appearance_enabled: nil,
    illuminance_bp: nil,
    fold: nil,
    fold_state: :unfolded,
    unfold_remaining_ticks: 0,
    # 耦合：发光功率（W）；干预活动 %{power_w, radius_m, duration_s}（duration_s 为名义存续 τ）
    glow_w: 0,
    glow_color: 0,
    activity: nil,
    receive_enabled: nil,
    receive_policy: :owner_only,
    caster_party_id: nil,
    anima_enabled: nil,
    absorber: nil,
    absorbed_mj: 0,
    samples: %{},
    # 魔法 v3：速率耦合倍率表（%{block_atom => rate_k_bp}）、旋钮防振荡冷却（%{knob_id => until_tick}）、热端口开关
    rate_mods: %{},
    knob_cooldowns: %{},
    thermal_enabled: true,
    # 动量切片 3b（C3）：接触层〈层〉配置与累计承载（%{load_cap_mj, thickness_mm, enabled, absorbed_mj}）及最弱处失效段数（0..4）
    contact_layer: nil,
    failed_segments: 0,
    # 动量切片 4b（C5）：〈铰〉geo.hinge 确定性分段运动状态
    hinge: nil,
    # 魔法 v3 P2-A：Q8 冷端口标记、〈泄〉定向泄放口（%{dir: atom, remaining: 0..3}）与〈汲〉温差取能开关
    cold_port: false,
    vent: nil,
    harvest_enabled: nil,
    # 魔法 v3 P2-B：〈记〉规则记忆锁存（%{rule_idx => latched_tick}）与发光耦合存在标记（便于远程调 0 W 后再调亮）
    memos: %{},
    glow_capable: false,
    # 欠账（1e-6 相干度）与其中来自干预剂量的部分
    debt_micro: 0,
    debt_int_micro: 0,
    rules: [],
    status: :running
  ]

  @out_keys [
    :feed_rejected_mj,
    :light_mj,
    :activity_mj,
    :leak_heat_mj,
    :leak_radiation_mj,
    :release_heat_mj,
    :release_radiation_mj,
    :release_thermal_mj,
    :kinetic_mj,
    :structure_mech_work_mj,
    :harvest_heat_mj,
    :vent_heat_mj,
    :vent_radiation_mj,
    :vent_thermal_mj,
    :memo_heat_mj,
    :memo_radiation_mj,
    :split_transfer_mj
  ]

  @vent_dirs [:up, :down, :north, :south, :east, :west]

  @doc "热提交拍长（毫秒）。结构的一切计时都按拍号乘以它（D4）；World 的热提交节拍也取这个值（R9）。"
  def tick_ms, do: @tick_ms

  # ---------------------------------------------------------------------------
  # 持久化记录（切片 4c；决策稿 `2026-11-26-p1-closure-slices4-8.md` Q4-7）
  # ---------------------------------------------------------------------------

  # 记录的键与结构字段一一对应（规则、读数、响应符号都展开为普通 map），不含结构体标签：持久化格式由本表定义，
  # 不随 defstruct 的内部布局漂移。from_record 同时兼容旧版 v5 22 键记录与新版 v6 25 键记录。
  @v5_record_keys [
    :id,
    :born_tick,
    :last_tick,
    :units,
    :precision,
    :volume_m3,
    :e_cap_mj,
    :e_min_mj,
    :phi_cap_w,
    :r_base_per_s,
    :t_ref_k,
    :c_th_j_per_k,
    :e_op_mj,
    :e_th_mj,
    :kinetic_mj,
    :pending_leak_mj,
    :glow_w,
    :activity,
    :debt_micro,
    :debt_int_micro,
    :rules,
    :status
  ]
  @v6_record_keys @v5_record_keys ++ [:rate_mods, :knob_cooldowns, :thermal_enabled]
  @v6_contact_record_keys @v6_record_keys ++ [:contact_layer, :failed_segments]
  @v6_hinge_record_keys @v6_contact_record_keys ++ [:hinge]
  @v6_p2a_record_keys @v6_hinge_record_keys ++ [:cold_port, :vent, :harvest_enabled]
  @v6_p2b_record_keys @v6_p2a_record_keys ++ [:memos, :glow_capable]
  @ports [
    :receive_enabled,
    :receive_policy,
    :caster_party_id,
    :anima_enabled,
    :absorber,
    :absorbed_mj,
    :samples
  ]
  @v6_p2c_record_keys @v6_p2b_record_keys ++ @ports
  @optics_fold [
    :appearance,
    :appearance_enabled,
    :illuminance_bp,
    :fold,
    :fold_state,
    :unfold_remaining_ticks
  ]
  @record_keys @v6_p2c_record_keys ++ @optics_fold
  @rate_blocks [:thermal_transport, :combustion_chem, :mech_dissipation, :bio_metabolism]

  @doc """
  运行中结构 → 显式字段 map（持久化形态，Q4-7）。规则里的响应符号写成 `%{index, id, params}`；只有运行中的结构会被
  持久化（已终止的结构在同一拍就从 World 移除），所以记录的 `status` 恒为 `:running`。
  """
  @spec to_record(t()) :: map()
  def to_record(%__MODULE__{status: :running} = s) do
    s
    |> Map.take(
      cond do
        s.appearance != nil or s.fold != nil ->
          @record_keys

        s.receive_enabled != nil or s.anima_enabled != nil or s.caster_party_id != nil ->
          @v6_p2c_record_keys

        true ->
          @v6_p2b_record_keys
      end
    )
    |> Map.put(:glow_color, s.glow_color)
    |> Map.update!(:rules, fn rules -> Enum.map(rules, &rule_record/1) end)
  end

  defp rule_record(rule) do
    %{
      rule
      | responses: Enum.map(rule.responses, &glyph_record/1),
        backup_response: rule.backup_response && glyph_record(rule.backup_response)
    }
  end

  defp glyph_record(%Glyph{index: index, id: id, params: params}),
    do: %{index: index, id: id, params: params}

  @doc """
  持久化记录 → 运行中结构：持久化加载是信任边界（AGENTS.md §2.2「极简哲学·信任边界校验一次」），这里一次校验全部字段，返回 `{:ok, 结构}` 或
  `{:error, {:invalid_structure_record, 字段}}`。校验：键集合与 `to_record/1` 完全相同；拍号 `0 ≤ born ≤ last`；
  计价与容量量为正（Φ_cap、修复基值非负）；储能池为整数且运转储能、动能、待沉积泄漏非负（热份额可为负）；
  欠账非负且 `debt_int ≤ debt`；信号、算子、阈值与主备响应的身份及槽值须符合目录，读数与调节须由结构自身提供。
  通过后的结构由内部链路直接消费，不再复核。
  """
  @spec from_record(term(), Catalog.t()) ::
          {:ok, t()} | {:error, {:invalid_structure_record, atom()}}
  def from_record(%{} = record, %Catalog{} = catalog) do
    sorted_keys = record |> Map.keys() |> List.delete(:glow_color) |> Enum.sort()

    with :ok <-
           check(
             sorted_keys == Enum.sort(@record_keys) or
               sorted_keys == Enum.sort(@v6_p2c_record_keys) or
               sorted_keys == Enum.sort(@v6_p2b_record_keys) or
               sorted_keys == Enum.sort(@v6_p2a_record_keys) or
               sorted_keys == Enum.sort(@v6_hinge_record_keys) or
               sorted_keys == Enum.sort(@v6_contact_record_keys) or
               sorted_keys == Enum.sort(@v6_record_keys) or
               sorted_keys == Enum.sort(@v5_record_keys),
             :keys
           ),
         record <-
           Map.merge(
             %{
               rate_mods: %{},
               knob_cooldowns: %{},
               thermal_enabled: true,
               contact_layer: nil,
               failed_segments: 0,
               hinge: nil,
               cold_port: false,
               vent: nil,
               harvest_enabled: nil,
               memos: %{},
               glow_color: 0,
               glow_capable: Map.get(record, :glow_w, 0) > 0
             },
             Map.merge(Map.take(struct(__MODULE__), @ports ++ @optics_fold), record)
           ),
         %{id: {seq, n}} when is_integer(seq) and seq >= 0 and is_integer(n) and n >= 0 <- record,
         :ok <- check(record.glow_color in 0..4095, :glow_color),
         :ok <- check(tick_pair?(record.born_tick, record.last_tick), :ticks),
         :ok <-
           check(
             Enum.all?(
               [record.units, record.precision, record.volume_m3, record.t_ref_k],
               &positive?/1
             ),
             :quote
           ),
         :ok <-
           check(
             Enum.all?([record.e_cap_mj, record.e_min_mj], &(is_integer(&1) and &1 > 0)),
             :capacity
           ),
         :ok <-
           check(Enum.all?([record.phi_cap_w, record.r_base_per_s], &non_negative?/1), :capacity),
         :ok <- check(record.c_th_j_per_k == nil or positive?(record.c_th_j_per_k), :c_th_j_per_k),
         :ok <-
           check(
             Enum.all?(
               [record.e_op_mj, record.kinetic_mj, record.pending_leak_mj, record.glow_w],
               &(is_integer(&1) and &1 >= 0)
             ),
             :energy
           ),
         :ok <- check(is_integer(record.e_th_mj), :e_th_mj),
         :ok <- check(activity?(record.activity), :activity),
         :ok <- check(optics?(record), :appearance),
         :ok <- check(fold_record?(record), :fold),
         :ok <- check(ports?(record), :ports),
         :ok <- check(rate_mods?(record.rate_mods), :rate_mods),
         :ok <- check(knob_cooldowns?(record.knob_cooldowns), :knob_cooldowns),
         :ok <- check(is_boolean(record.thermal_enabled), :thermal_enabled),
         :ok <- check(contact_layer?(record.contact_layer), :contact_layer),
         :ok <-
           check(
             is_integer(record.failed_segments) and record.failed_segments in 0..255,
             :failed_segments
           ),
         :ok <- check(hinge?(record.hinge), :hinge),
         :ok <- check(is_boolean(record.cold_port), :cold_port),
         :ok <- check(vent?(record.vent), :vent),
         :ok <-
           check(
             record.harvest_enabled == nil or is_boolean(record.harvest_enabled),
             :harvest_enabled
           ),
         :ok <- check(memos?(record.memos), :memos),
         :ok <- check(is_boolean(record.glow_capable), :glow_capable),
         :ok <-
           check(
             is_integer(record.debt_micro) and record.debt_micro >= 0 and
               is_integer(record.debt_int_micro) and
               record.debt_int_micro >= 0 and record.debt_int_micro <= record.debt_micro,
             :debt
           ),
         :ok <- check(record.status == :running, :status),
         {:ok, rules} <- rules_from_record(record, catalog) do
      {:ok, struct!(__MODULE__, %{record | rules: rules})}
    else
      {:error, _} = error -> error
      _ -> {:error, {:invalid_structure_record, :id}}
    end
  end

  def from_record(_record, %Catalog{}), do: {:error, {:invalid_structure_record, :record}}

  defp check(true, _field), do: :ok
  defp check(_false, field), do: {:error, {:invalid_structure_record, field}}

  defp positive?(v), do: is_number(v) and v > 0
  defp non_negative?(v), do: is_number(v) and v >= 0

  defp tick_pair?(born, last),
    do: is_integer(born) and is_integer(last) and born >= 0 and last >= born

  defp optics?(%{appearance: nil, appearance_enabled: nil, illuminance_bp: nil}), do: true

  defp optics?(%{
         appearance: %{albedo_bp: a, opacity_bp: o, sites: n} = config,
         appearance_enabled: on,
         illuminance_bp: bp
       }) do
    map_size(config) == 3 and a in 0..10000 and o in 0..10000 and n in 1..4 and
      is_boolean(on) and (is_nil(bp) or (on and bp in 0..10000))
  end

  defp optics?(_), do: false

  defp fold_record?(%{fold: nil, fold_state: :unfolded, unfold_remaining_ticks: 0}), do: true

  defp fold_record?(%{fold: cs, fold_state: phase, unfold_remaining_ticks: n} = r)
       when cs in 100..6000 do
    load_mj(r) <= capacity_mj(r) and
      case phase do
        :unfolding -> is_integer(n) and n > 0 and n <= unfold_ticks(cs)
        other -> other in [:folded, :unfolded] and n == 0
      end
  end

  defp fold_record?(_), do: false

  defp ports?(r) do
    policy =
      case r.receive_policy do
        {:secret, token} -> is_binary(token) and byte_size(token) == 16
        other -> other in [:owner_only, :party]
      end

    absorb =
      case r.absorber do
        nil ->
          r.absorbed_mj == 0 and r.samples == %{}

        %{power_w: w, radius_m: m} ->
          is_integer(w) and w > 0 and positive?(m) and r.activity == nil

        _ ->
          false
      end

    policy and absorb and r.receive_enabled in [nil, false, true] and
      (is_nil(r.anima_enabled) or
         (is_boolean(r.anima_enabled) and (r.activity != nil or r.absorber != nil))) and
      is_integer(r.absorbed_mj) and r.absorbed_mj >= 0 and is_map(r.samples) and
      Enum.all?(r.samples, fn {cid, n} ->
        is_integer(cid) and is_integer(n) and n >= 0 and n < @sample_threshold_mj
      end)
  end

  defp activity?(nil), do: true

  defp activity?(%{power_w: p, radius_m: r, duration_s: d} = a) when map_size(a) == 3,
    do: positive?(p) and positive?(r) and non_negative?(d)

  defp activity?(_), do: false

  defp contact_layer?(nil), do: true

  defp contact_layer?(
         %{
           load_cap_mj: cap,
           thickness_mm: thick,
           enabled: enabled,
           absorbed_mj: absorbed
         } = c
       )
       when map_size(c) == 4 do
    is_integer(cap) and cap > 0 and is_integer(thick) and thick > 0 and is_boolean(enabled) and
      is_integer(absorbed) and absorbed >= 0
  end

  defp contact_layer?(_), do: false

  defp hinge?(nil), do: true

  defp hinge?(
         %{
           motion_kind: mk,
           axis: ax,
           axis_vec: {ax_x, ax_y, ax_z},
           pivot_m: {px, py, pz},
           arm_m: {rx, ry, rz},
           travel_cdeg: travel,
           speed_cdeg_s: speed,
           angle0_cdeg: a0,
           target_cdeg: target,
           t0_us: t0,
           t1_us: t1
         } = h
       )
       when map_size(h) == 11 do
    mk in [:revolute, :slider] and
      ax in [:yaw, :pitch, :roll] and
      Enum.all?([ax_x, ax_y, ax_z, px, py, pz, rx, ry, rz], &is_number/1) and
      abs(:math.sqrt(ax_x * ax_x + ax_y * ax_y + ax_z * ax_z) - 1.0) <= 1.0e-3 and
      is_integer(travel) and travel > 0 and
      is_integer(speed) and speed > 0 and
      is_number(a0) and a0 >= 0 and
      is_number(target) and target >= 0 and
      is_integer(t0) and t0 >= 0 and
      is_integer(t1) and t1 >= t0
  end

  defp hinge?(_), do: false

  defp vent?(nil), do: true

  defp vent?(%{dir: dir, remaining: rem} = v) when map_size(v) == 2,
    do: dir in @vent_dirs and is_integer(rem) and rem in 0..3

  defp vent?(_), do: false

  defp memos?(%{} = m) do
    Enum.all?(m, fn {k, v} -> is_integer(k) and k >= 0 and is_integer(v) and v >= 0 end)
  end

  defp memos?(_), do: false

  defp rate_mods?(mods) when is_map(mods) do
    Enum.all?(mods, fn {block, bp} ->
      block in @rate_blocks and is_integer(bp) and bp > 0
    end)
  end

  defp rate_mods?(_), do: false

  defp knob_cooldowns?(cds) when is_map(cds) do
    Enum.all?(cds, fn {id, until_tick} ->
      is_binary(id) and is_integer(until_tick) and until_tick >= 0
    end)
  end

  defp knob_cooldowns?(_), do: false

  defp rules_from_record(%{rules: rules} = s, catalog) when is_list(rules) do
    Enum.reduce_while(rules, {:ok, []}, fn rule, {:ok, acc} ->
      case rule_from_record(rule, catalog, s) do
        {:ok, rule} -> {:cont, {:ok, [rule | acc]}}
        :error -> {:halt, {:error, {:invalid_structure_record, :rules}}}
      end
    end)
    |> case do
      {:ok, rules} -> {:ok, Enum.reverse(rules)}
      error -> error
    end
  end

  defp rules_from_record(_rules, _catalog), do: {:error, {:invalid_structure_record, :rules}}

  defp rule_from_record(
         %{
           priority: priority,
           readings: readings,
           responses: responses,
           backup: backup,
           backup_response: backup_response,
           fired_tick: fired
         } = rule,
         catalog,
         s
       )
       when map_size(rule) == 6 and is_integer(priority) and priority >= 0 and is_list(readings) and
              is_list(responses) and backup in [:none, :unmet, :undecidable] and
              (fired == nil or (is_integer(fired) and fired >= 0)) do
    glyphs = Enum.map(responses, &restore_response(&1, catalog, s))

    backup_glyph =
      case {backup, backup_response} do
        {:none, nil} -> nil
        {:none, _} -> :error
        _ -> restore_response(backup_response, catalog, s)
      end

    if Enum.all?(readings, &reading?(&1, {catalog, s})) and :error not in glyphs and
         backup_glyph != :error,
       do: {:ok, %{rule | responses: glyphs, backup_response: backup_glyph}},
       else: :error
  end

  defp rule_from_record(_, _, _), do: :error

  defp restore_response(record, catalog, s) do
    case Program.restore_response(record, catalog) do
      %Glyph{id: "resp.adjust", params: %{"knob_id" => id}} = glyph ->
        if supports_knob?(s, Map.fetch!(catalog.knobs, id)), do: glyph, else: :error

      other ->
        other
    end
  end

  defp reading?(%{kind: :contact, pending: p} = r, _) when map_size(r) == 2, do: is_boolean(p)

  defp reading?(%{kind: :timer, due_tick: due, done: done} = r, _) when map_size(r) == 3,
    do: is_integer(due) and due >= 0 and is_boolean(done)

  defp reading?(%{kind: :load, quantity: q, dir: dir, threshold: t, last_q: last} = r, _)
       when map_size(r) == 5,
       do:
         q in [:load, :coherence] and dir in [:above, :below] and is_number(t) and
           (last == nil or is_integer(last))

  defp reading?(
         %{
           kind: :signal,
           signal: sig,
           op: op,
           threshold: t,
           pending: p,
           last_holds: last
         } = r,
         {catalog, s}
       )
       when map_size(r) == 6,
       do:
         Program.valid_reading?(catalog, sig, op, t) and
           Enum.all?(catalog.signals[sig].provider_tags, &provides?(s, &1)) and is_boolean(p) and
           (last == nil or is_boolean(last))

  defp reading?(%{kind: :timer_from, from: f, ticks: t, done: d} = r, _) when map_size(r) == 4,
    do: is_integer(f) and f >= 0 and is_integer(t) and t >= 1 and is_boolean(d)

  defp reading?(%{kind: :memo, rule: rule_idx, last_holds: last} = r, _) when map_size(r) == 3,
    do: is_integer(rule_idx) and rule_idx >= 0 and (last == nil or is_boolean(last))

  defp reading?(_, _), do: false

  # ---------------------------------------------------------------------------
  # 出生
  # ---------------------------------------------------------------------------

  @doc """
  由合法结构组（`Program.decode_ir/2` 的产出）与报价构造运行中的结构。`born_tick` 是出生时最近一次已完成的热提交
  拍号，第一次 `step/4` 的拍号为 `born_tick + 1`。

  - 运转储能取〈蓄〉的 `energy_mj`；发光取〈辉〉的 `power_w`；〈乱〉的存续 τ = (E₀_op − E_min) / P_act（§7.3）。
  - 〈时〉的到期拍号 = born_tick + ⌈时长 / 拍长⌉（向上取整，不早于写明时长触发）。
  """
  @spec new(id(), Group.t(), structure_quote(), non_neg_integer()) :: t()
  def new({seq, n} = id, %Group{} = group, structure_quote, born_tick)
      when is_integer(seq) and is_integer(n) and is_integer(born_tick) do
    %{
      units: units,
      precision: precision,
      volume_m3: volume,
      e_cap_mj: e_cap,
      e_min_mj: e_min,
      phi_cap_w: phi,
      r_base_per_s: r_base,
      e_th0_mj: e_th0,
      c_th_j_per_k: c_th,
      t_ref_k: t_ref,
      kinetic_mj: kinetic
    } = structure_quote

    %Glyph{params: %{"energy_mj" => e_op}} = glyph!(group.energy, "energy.load")

    appearance =
      Enum.find_value(group.quality, fn
        %Glyph{id: "cpl.appearance", params: p} ->
          %{albedo_bp: p["albedo_bp"], opacity_bp: p["opacity_bp"], sites: p["sites"]}

        _ ->
          nil
      end)

    fold = Enum.find_value(group.motion, &(&1.id == "move.fold" && &1.params["unfold_cs"]))
    vent_state = vent(group.shape)

    %__MODULE__{
      id: id,
      born_tick: born_tick,
      last_tick: born_tick,
      units: units,
      precision: precision,
      volume_m3: volume,
      e_cap_mj: e_cap,
      e_min_mj: e_min,
      phi_cap_w: phi,
      r_base_per_s: r_base,
      c_th_j_per_k: c_th,
      t_ref_k: t_ref,
      e_op_mj: e_op,
      e_th_mj: e_th0,
      kinetic_mj: kinetic,
      appearance: appearance,
      appearance_enabled: if(appearance, do: true),
      fold: fold,
      fold_state: if(born_folded?(group), do: :folded, else: :unfolded),
      glow_w: glow_w(group.quality),
      activity: activity(group.quality, e_op, e_min),
      receive_enabled: if(Enum.any?(group.quality, &(&1.id == "cpl.receive")), do: true),
      receive_policy: policy(group.quality, id),
      anima_enabled: if(Enum.any?(group.quality, &(&1.id == "cpl.anima")), do: true),
      absorber: absorber(group.quality),
      rate_mods: rate_mods(group.quality),
      contact_layer: contact_layer(group.quality, vent_state != nil),
      hinge: hinge(group.shape),
      cold_port: e_th0 < 0,
      vent: vent_state,
      harvest_enabled: harvest_init(group.quality),
      memos: %{},
      glow_capable: Enum.any?(group.quality, &(&1.id == "cpl.glow")),
      rules: Enum.map(group.rules, &rule(&1, born_tick))
    }
  end

  @doc "报价、准入与建构共用的折叠出生条件。"
  def born_folded?(group),
    do:
      Enum.any?(group.motion, &(&1.id == "move.fold" and &1.params["initial_state"] == "folded"))

  @doc "展开完成前，保持核容量、名额和折叠状态位。"
  def folded?(s), do: s.fold_state != :unfolded

  @doc "结构当前可用的储能上限，单位 mJ。"
  def capacity_mj(s), do: if(folded?(s), do: div(s.e_cap_mj, 4), else: s.e_cap_mj)

  @doc "对外实际发光功率，保留折叠前设定值供展开恢复。"
  def emission_w(s), do: if(folded?(s), do: 0, else: s.glow_w)

  defp unfold_ticks(cs), do: max(1, div(cs * 10 + @tick_ms - 1, @tick_ms))

  defp advance_fold(%{fold_state: :unfolding, unfold_remaining_ticks: n} = s) do
    %{s | fold_state: if(n == 1, do: :unfolded, else: :unfolding), unfold_remaining_ticks: n - 1}
  end

  defp advance_fold(s), do: s

  @doc "为带〈铰〉geo.hinge 的结构绑定世界空间枢轴、臂向量、单位轴与起始时间戳。"
  @spec bind_hinge(t(), map()) :: t()
  def bind_hinge(%__MODULE__{hinge: nil} = s, _geom), do: s

  def bind_hinge(
        %__MODULE__{hinge: %{} = h} = s,
        %{axis_vec: axis_vec, pivot_m: pivot_m, arm_m: arm_m, t0_us: t0_us}
      ) do
    %{
      s
      | hinge: %{
          h
          | axis_vec: axis_vec,
            pivot_m: pivot_m,
            arm_m: arm_m,
            t0_us: t0_us,
            t1_us: t0_us
        }
    }
  end

  @doc "在整数微秒时刻 `now_us` 解析求值〈铰〉的当前角度/行程（cdeg；滑轨按 1000 cdeg = 1.0 m）。"
  @spec hinge_angle_cdeg(t(), non_neg_integer()) :: float()
  def hinge_angle_cdeg(%__MODULE__{hinge: nil}, _now_us), do: 0.0

  def hinge_angle_cdeg(%__MODULE__{hinge: h}, now_us) do
    cond do
      h.t1_us <= h.t0_us or now_us >= h.t1_us ->
        h.target_cdeg * 1.0

      now_us <= h.t0_us ->
        h.angle0_cdeg * 1.0

      true ->
        frac = (now_us - h.t0_us) / (h.t1_us - h.t0_us)
        h.angle0_cdeg + (h.target_cdeg - h.angle0_cdeg) * frac
    end
  end

  defp hinge(shape) do
    case Enum.find(shape, &(&1.id == "geo.hinge")) do
      %Glyph{
        params: %{
          "motion_kind" => mk,
          "axis" => ax,
          "travel_cdeg" => travel,
          "speed_cdeg_s" => speed
        }
      } ->
        motion_kind = Map.fetch!(%{"revolute" => :revolute, "slider" => :slider}, mk)
        axis = Map.fetch!(%{"yaw" => :yaw, "pitch" => :pitch, "roll" => :roll}, ax)

        axis_vec =
          case axis do
            :yaw -> {0.0, 1.0, 0.0}
            :pitch -> {1.0, 0.0, 0.0}
            :roll -> {0.0, 0.0, 1.0}
          end

        %{
          motion_kind: motion_kind,
          axis: axis,
          axis_vec: axis_vec,
          pivot_m: {0.0, 0.0, 0.0},
          arm_m: {0.0, 0.0, 0.0},
          travel_cdeg: travel,
          speed_cdeg_s: speed,
          angle0_cdeg: 0.0,
          target_cdeg: 0.0,
          t0_us: 0,
          t1_us: 0
        }

      nil ->
        nil
    end
  end

  defp rate_mods(quality) do
    for %Glyph{id: "cpl.rate", params: %{"block" => block, "rate_k_bp" => bp}} <- quality,
        into: %{} do
      {Map.fetch!(
         %{
           "thermal_transport" => :thermal_transport,
           "combustion_chem" => :combustion_chem,
           "mech_dissipation" => :mech_dissipation,
           "bio_metabolism" => :bio_metabolism
         },
         block
       ), bp}
    end
  end

  defp contact_layer(quality, has_vent?) do
    case Enum.find(quality, &(&1.id == "cpl.contact")) do
      %Glyph{
        params: %{
          "load_cap_mj" => load_cap_mj,
          "thickness_mm" => thickness_mm,
          "enabled_init" => enabled_init
        }
      } ->
        cap = if has_vent?, do: round(load_cap_mj * 0.85), else: load_cap_mj

        %{
          load_cap_mj: cap,
          thickness_mm: thickness_mm,
          enabled: enabled_init == "on" or enabled_init == 1,
          absorbed_mj: 0
        }

      nil ->
        nil
    end
  end

  defp vent(shape) do
    case Enum.find(shape, &(&1.id == "geo.vent")) do
      %Glyph{params: %{"dir" => dir}} -> %{dir: vent_dir(dir), remaining: 3}
      nil -> nil
    end
  end

  defp vent_dir("up"), do: :up
  defp vent_dir("down"), do: :down
  defp vent_dir("north"), do: :north
  defp vent_dir("south"), do: :south
  defp vent_dir("east"), do: :east
  defp vent_dir("west"), do: :west

  defp harvest_init(quality) do
    if Enum.any?(quality, &(&1.id == "cpl.harvest")), do: true, else: nil
  end

  defp glyph!(glyphs, id),
    do: Enum.find(glyphs, &(&1.id == id)) || raise(ArgumentError, "结构组缺少 #{id}")

  defp glow_w(quality) do
    case Enum.find(quality, &(&1.id == "cpl.glow")) do
      %Glyph{params: %{"power_w" => power}} -> power
      nil -> 0
    end
  end

  # 纯值构造以结构唯一标识作占位，World 在提交前绑定本次施放的私有随机值。
  defp policy(quality, {seq, n}) do
    case Enum.find_value(quality, &(&1.id == "cpl.key" && &1.params["level"])) do
      2 -> {:secret, <<seq::64, n::64>>}
      1 -> :party
      nil -> :owner_only
    end
  end

  @doc "〈纳〉的身份选择；签名只代替默认匹配，不代替队籍或本次密钥。"
  def admits?(s, owner, actor, sampled, token) do
    s.receive_enabled == true and
      case s.receive_policy do
        :owner_only ->
          actor.cid == owner or sampled

        :party ->
          actor.cid == owner or
            (s.caster_party_id != nil and actor[:party_id] == s.caster_party_id)

        {:secret, key} ->
          actor.cid == owner and key == token
      end
  end

  defp absorber(quality) do
    Enum.find_value(quality, fn
      %Glyph{id: "cpl.anima", params: %{"mode" => "absorb"} = p} ->
        %{power_w: p["activity_w"], radius_m: p["radius_mm"] / 1000}

      _ ->
        nil
    end)
  end

  # 当前热拍内已结算的吸收与内核热通量共用吞吐。吸收可在两次热提交之间发生。
  defp intake(_s, 0, _heat_mj), do: 0

  defp intake(s, offer, heat_mj) do
    phi = trunc(s.phi_cap_w * @tick_ms) - abs(heat_mj) - s.absorbed_mj
    capacity = capacity_mj(s) - s.e_op_mj - abs(s.e_th_mj + heat_mj)
    max(0, min(offer, min(phi, capacity)))
  end

  @doc "灵炁转入运转池，返回新结构、实收量与每满 1 kJ 的采样事件。调用者只转出实收量。"
  def absorb(
        %{fold_state: :unfolded, absorber: %{power_w: w}, anima_enabled: true} = s,
        sampler,
        source,
        offer,
        heat_mj
      ) do
    accepted = intake(s, min(offer, w * @tick_ms - s.absorbed_mj), heat_mj)
    s = %{s | e_op_mj: s.e_op_mj + accepted, absorbed_mj: s.absorbed_mj + accepted}

    if accepted > 0 and source != nil and source != sampler do
      total = Map.get(s.samples, source, 0) + accepted

      events =
        if total >= @sample_threshold_mj, do: [{:signature_sampled, sampler, source}], else: []

      {%{s | samples: Map.put(s.samples, source, rem(total, @sample_threshold_mj))}, accepted,
       events}
    else
      {s, accepted, []}
    end
  end

  def absorb(s, _, _, _, _), do: {s, 0, []}

  defp activity(quality, e_op, e_min) do
    case Enum.find(
           quality,
           &(&1.id == "int.disrupt" or (&1.id == "cpl.anima" and &1.params["mode"] == "disrupt"))
         ) do
      %Glyph{params: %{"activity_w" => power, "radius_mm" => radius}} ->
        # τ = 有效能量 / 活动功率（模拟秒）；mJ / W = ms。
        %{
          power_w: power,
          radius_m: radius / 1000,
          duration_s: max(0, e_op - e_min) / power / 1000
        }

      nil ->
        nil
    end
  end

  defp rule(%Rule{} = rule, born_tick) do
    %{
      priority: rule.priority,
      readings: Enum.map(rule.readings, &reading(&1, born_tick)),
      responses: rule.responses,
      backup: rule.backup,
      backup_response: rule.backup_response,
      fired_tick: nil
    }
  end

  # 读数状态只记录“待决”的事实（§5.4 v2.7 R5）：〈遇〉的接触在被一次未丢失的求值消费前保持待决（`pending`）；
  # 〈时〉到期后在被消费前保持待决（`done` 为 false）；〈满〉的“上次量化值”只在未丢失的求值后更新（`last_q`）。
  defp reading(%Glyph{id: "cond.contact"}, _born_tick), do: %{kind: :contact, pending: false}

  # P1 的〈时〉从出生起计（`from == nil`）；P2-B 起允许 `from` 指向严格在前的规则号（须有同组〈记〉见证）。
  # 到期拍 = 起点拍 + ⌈duration ÷ 拍长⌉（§5.4）。
  defp reading(
         %Glyph{id: "cond.timer", params: %{"duration_cs" => cs, "from" => nil}},
         born_tick
       ),
       do: %{
         kind: :timer,
         due_tick: born_tick + div(cs * 10 + @tick_ms - 1, @tick_ms),
         done: false
       }

  defp reading(
         %Glyph{id: "cond.timer", params: %{"duration_cs" => cs, "from" => from_rule}},
         _born_tick
       )
       when is_integer(from_rule),
       do: %{
         kind: :timer_from,
         from: from_rule,
         ticks: max(1, div(cs * 10 + @tick_ms - 1, @tick_ms)),
         done: false
       }

  defp reading(%Glyph{id: "cond.memo", params: %{"rule" => rule_idx}}, _born_tick)
       when is_integer(rule_idx),
       do: %{kind: :memo, rule: rule_idx, last_holds: nil}

  defp reading(
         %Glyph{
           id: "cond.load",
           params: %{"quantity" => quantity, "dir" => dir, "threshold_bp" => bp}
         },
         _
       ) do
    %{
      kind: :load,
      quantity: Map.fetch!(%{"load" => :load, "coherence" => :coherence}, quantity),
      dir: Map.fetch!(%{"above" => :above, "below" => :below}, dir),
      threshold: bp / @basis_points,
      last_q: nil
    }
  end

  defp reading(
         %Glyph{
           id: "cond.read",
           params: %{"signal_id" => signal_id, "op" => op, "threshold_raw" => threshold}
         },
         _born_tick
       ) do
    %{
      kind: :signal,
      signal: signal_id,
      op:
        Map.fetch!(
          %{
            "trigger" => :trigger,
            "gt" => :gt,
            "lt" => :lt,
            "eq" => :eq,
            "rise" => :rise,
            "fall" => :fall
          },
          op
        ),
      threshold: threshold,
      pending: false,
      last_holds: nil
    }
  end

  # ---------------------------------------------------------------------------
  # 每拍步进
  # ---------------------------------------------------------------------------

  @doc """
  在热提交拍 `tick`（必须等于 `last_tick + 1`）推进一拍，返回 `{新结构, outputs}`。

  已终止的结构不能再步进（函数子句不匹配即显式失败）。终止时本拍同时清空全部储能池并给出释放请求。
  """
  @spec step(t(), inputs(), non_neg_integer(), Catalog.t()) :: {t(), outputs()}
  def step(%__MODULE__{status: :running, last_tick: last} = s, inputs, tick, %Catalog{} = catalog)
      when tick == last + 1 do
    %{
      net_heat_j: net_heat_j,
      feed_w: feed_w,
      temperature_k: temperature_k,
      cell_heat_capacity_j_per_k: cell_c,
      embedded: embedded,
      neighbors: neighbors,
      fields: fields,
      release_doses: release_doses,
      contact: contact
    } = inputs

    rt = catalog.runtime
    before = stored_mj(s)

    # 第 0′ 步：干预活动按拍首 E_op 预付并立即扣除（§5.3.3 v2.9 A1）；目标收到的场存续即同一个 t_eff。
    {activity, field_s} = prepayment(s, tick)
    s = if activity == 0, do: s, else: %{s | e_op_mj: s.e_op_mj - activity}

    # 第 2 步：热份额吃进内核净热（换算 mJ 时四舍五入、半数远离零，残差单列）。
    heat_mj = round(net_heat_j * 1000)

    # 第 3 步：供能 min(链功率, Φ_cap, (E_cap − E)/Δt)·Δt；推不进的部分留在施法者一侧。W × ms = mJ。
    offered = Map.get(inputs, :feed_mj, round(feed_w * @tick_ms))
    closed = folded?(s) or s.receive_enabled == false
    accepted = if closed, do: 0, else: intake(s, offered, heat_mj)
    feed_w = if closed, do: 0, else: feed_w
    input_power_w = round(accepted / @tick_ms)
    absorbed_power_w = round(s.absorbed_mj / @tick_ms)

    s =
      if heat_mj == 0 and accepted == 0 and s.absorbed_mj == 0,
        do: s,
        else: %{s | e_th_mj: s.e_th_mj + heat_mj, e_op_mj: s.e_op_mj + accepted, absorbed_mj: 0}

    # 第 4 步：〈汲〉温差取能（P2-A，设计 §5.2）：按卡诺效率 η = 1 − T_low/T_high 从热份额与环境温差转入 E_op，
    # 每拍产出 ≤ 0.8·P_run·Δt（不能净覆盖底费），严格热力学闭账。
    {s, harvest_requests, harvest_in, harvest_out, harvest_w} =
      harvest_step(s, temperature_k, catalog)

    # 第 1、5 步：env、装载、修复上限；第 6 步：修复与欠账（含干预剂量），再加邻近终止释放剂量（不计入 debt_int，§5.5 R4）。
    local_k = Map.get(inputs, :local_temperature_k, temperature_k)
    env = environment(local_k, neighbors, embedded, catalog) + Map.get(inputs, :rate_env, 0.0)
    x = load_ratio(s)
    fields = intervals(fields, @tick_s)
    {initial, advance} = line(s, x, env, feed_w, catalog)
    line = Enum.reduce(pieces(fields, @tick_s), initial, advance)
    debt = line.debt + release_debt(s, x, release_doses, catalog)

    # 第 7 步：出账。运行损耗按本拍装载计；泄漏部分（运行、修复、越线、偿还）进 pending_leak。
    # 活动已在第 0′ 步预付；其余按 泄漏 → 发光 的顺序从余额支付，E_op 不为负；未付的部分不发生（§5.3.3 R7②）。
    run_j = running_loss_w(s, load_mj(s), catalog) * @tick_s
    leak_mj = round((run_j + line.repair_j + line.overline_j + line.repay_j) * 1000)
    leak_paid = min(leak_mj, s.e_op_mj)
    balance = s.e_op_mj - leak_paid
    light = min(emission_w(s) * @tick_ms, balance)
    e_op = balance - light

    debt_micro = round(debt * @micro)

    s = %{
      s
      | e_op_mj: e_op,
        pending_leak_mj: s.pending_leak_mj + leak_paid,
        last_tick: tick,
        debt_micro: debt_micro,
        debt_int_micro: min(debt_micro, round(line.debt_int * @micro))
    }

    # 第 8 步：泄漏批量沉积，阈值 Q_dep = min(10 kJ, 2 K × 所在格热容)。
    {s, deposit_requests, deposit_out} = deposit_leak(s, cell_c, rt)

    # 第 9 步：自动过载泄放（P2-A，设计 §5.5）：有〈泄〉且剩余次数 > 0，当 x ≥ 0.95 或欠账 ≥ 0.4 时沿泄放方向卸荷到 0.9·x*。
    effective_env = env + field_average(fields, @tick_s)

    # 本拍修复上限只取决于额定参数及供能功率，不随第 7、8 步的支出改变。
    x_star = steady_load_at_cap(s, effective_env, line.repair_cap, rt)
    {s, auto_vent_requests, auto_vent_out} = auto_vent(s, x_star, rt)

    # 第 10 步：终止检查。x* 用本拍按存续时长加权的 env（§7.3“按存续时长比例计入”）。
    # 展开最后一拍仍不对外输出，拍末恢复全容量和端口，供下一次热提交使用。
    s =
      advance_fold(%{
        s
        | illuminance_bp: if(s.appearance_enabled, do: Map.get(inputs, :illuminance_bp))
      })

    x_now = load_ratio(s)

    metrics = %{
      env: effective_env,
      load: x_now,
      steady_load: x_star,
      disruption_per_s: line.base_rate,
      repair_cap_per_s: line.repair_cap,
      debt: s.debt_micro / @micro,
      coherence: coherence(s, rt),
      dose: line.dose,
      leak_w: leak_paid / @tick_ms,
      field_s: field_s,
      harvest_w: harvest_w,
      input_power_w: input_power_w,
      absorbed_power_w: absorbed_power_w
    }

    inflow = Map.merge(%{heat_mj: heat_mj, feed_mj: offered}, harvest_in)

    outflow =
      %{feed_rejected_mj: offered - accepted, light_mj: light, activity_mj: activity}
      |> add_out(harvest_out)
      |> add_out(deposit_out)
      |> add_out(auto_vent_out)

    rejected = if offered > accepted, do: [{:caster_heat, offered - accepted}], else: []
    requests = rejected ++ harvest_requests ++ deposit_requests ++ auto_vent_requests

    {s, requests, outflow, events, triggered} =
      case termination(s, x_now, x_star, rt) do
        nil when s.rules == [] ->
          {s, requests, outflow, [], []}

        nil ->
          # 第 12 步：条件求值（只产出触发，响应由 World 按触发预算调用 `respond/2` 执行）。
          obs = %{
            contact: contact,
            env_temperature_dk: temperature_dk(temperature_k),
            contact_hit: Map.get(inputs, :contact_hit, contact),
            contact_pressure: Map.get(inputs, :contact_pressure, 0),
            heat_in_w: max(0, round(net_heat_j / @tick_s)),
            heat_out_w: max(0, round(-net_heat_j / @tick_s)),
            harvest_w: harvest_w,
            input_power_w: input_power_w,
            absorbed_power_w: absorbed_power_w,
            now_us: Map.get(inputs, :now_us, tick * @tick_ms * 1000)
          }

          memos_before = map_size(s.memos)
          {s, triggered} = evaluate_rules(s, obs, tick, catalog)
          new_memos = map_size(s.memos) - memos_before

          # 〈记〉写入锁存耗散（§2.3：每次新写入付 500 J 调整耗散，按释放热/辐射比例闭合出账）。
          {s, memo_reqs, memo_out} =
            if new_memos > 0 do
              paid = min(new_memos * 500_000, max(0, s.e_op_mj - s.e_min_mj))
              {m_heat, m_rad} = split(paid, rt.release_heat_fraction)

              {%{s | e_op_mj: s.e_op_mj - paid}, deposit(m_heat, :memo),
               %{memo_heat_mj: m_heat, memo_radiation_mj: m_rad}}
            else
              {s, [], %{}}
            end

          {s, requests ++ memo_reqs, add_out(outflow, memo_out), [], triggered}

        type ->
          {s, release_requests, release_out, event} = terminate(s, type, rt)
          {s, requests ++ release_requests, add_out(outflow, release_out), [event], []}
      end

    ledger =
      ledger(before, s, inflow, outflow)
      |> Map.put(:heat_rounding_mj, net_heat_j * 1000 - heat_mj)

    {s,
     %{requests: requests, events: events, triggered: triggered, ledger: ledger, metrics: metrics}}
  end

  # 第 6 步（§4.3 拍内分段，v2.7 R1；§7.3）：本拍按各干预场的结束时刻切成若干段，段内扰乱速度恒定。
  # - 越线段（D > R_max）：欠账 += (D − R_max)·t；修复按 R_max 付；越线部分 overline_leak_factor·e_r·(D − R_max)·t
  #   计入泄漏。干预剂量 = (有场时的越线量 − 无场时的越线量)·t，累加进 debt_int（§5.1）。
  # - 线内段：修复按 D 付；偿还 min(debt, (R_max − D)·t)，偿还耗能 e_r·偿还量计入泄漏；debt_int 按偿还比例同步减少。
  # 调用方再把 debt_int 截到不超过 debt（§5.1“始终 ≤ debt”）。
  defp line(s, x, env, feed_w, %Catalog{runtime: rt} = catalog) do
    unit_rate = disruption_rate(s, x, 1, catalog)
    unit_cost = repair_unit_cost_j(s, catalog)
    repair_cap = repair_cap_at_cost(s, feed_w, unit_cost)
    base_rate = unit_rate * env
    base_over = max(0.0, base_rate - repair_cap)

    start = %{
      debt: s.debt_micro / @micro,
      debt_int: s.debt_int_micro / @micro,
      dose: 0.0,
      repair_j: 0.0,
      overline_j: 0.0,
      repay_j: 0.0,
      base_rate: base_rate,
      repair_cap: repair_cap
    }

    advance = fn {t, extra_env, _stop}, acc ->
      rate = unit_rate * (env + extra_env)

      if rate > repair_cap do
        over = rate - repair_cap
        dose = (over - base_over) * t

        %{
          acc
          | debt: acc.debt + over * t,
            debt_int: acc.debt_int + dose,
            dose: acc.dose + dose,
            repair_j: acc.repair_j + unit_cost * repair_cap * t,
            overline_j: acc.overline_j + rt.overline_leak_factor * unit_cost * over * t
        }
      else
        repaid = min(acc.debt, (repair_cap - rate) * t)
        debt_int = if acc.debt > 0, do: acc.debt_int * (1 - repaid / acc.debt), else: 0.0

        %{
          acc
          | debt: acc.debt - repaid,
            debt_int: debt_int,
            repair_j: acc.repair_j + unit_cost * rate * t,
            repay_j: acc.repay_j + unit_cost * repaid
        }
      end
    end

    {start, advance}
  end

  # 将场的真实起止时刻裁到本段，普通热拍默认从零开始。
  defp pieces([], dt), do: [{dt, 0, dt}]

  defp pieces(fields, dt) do
    bounds =
      fields
      |> Enum.flat_map(&[&1.start_s, &1.end_s])
      |> Enum.concat([0.0, dt])
      |> Enum.uniq()
      |> Enum.sort()

    for [a, b] <- Enum.chunk_every(bounds, 2, 1, :discard), b > a do
      {b - a, Enum.sum(for f <- fields, f.start_s <= a and f.end_s >= b, do: f.env), b}
    end
  end

  defp field_average(fields, dt),
    do: Enum.sum(for f <- fields, do: f.env * (f.end_s - f.start_s) / dt)

  defp intervals(fields, dt) do
    for f <- fields,
        a = max(0.0, Map.get(f, :start_s, 0.0)),
        b = min(dt, Map.get(f, :end_s, f.seconds)),
        b > a,
        do: %{start_s: a, end_s: b, env: f.env}
  end

  # §5.5：Δdebt = D0·P·(1 + κx²)·a_X·k_rel·(E_释放 / 1 kJ)·(1 − d / release_dose_radius_m)²。
  defp release_debt(_, _, [], _), do: 0

  defp release_debt(s, x, doses, %Catalog{runtime: rt} = catalog) do
    unit = disruption_rate(s, x, 1, catalog) * rt.disruption_dose_gain * rt.release_dose_ratio

    Enum.sum(
      Enum.map(doses, fn %{energy_mj: energy, distance_m: d} ->
        falloff = max(0.0, 1 - d / rt.release_dose_radius_m)
        unit * energy / @release_energy_unit_mj * falloff * falloff
      end)
    )
  end

  defp deposit_leak(s, cell_c, rt) do
    threshold = round(min(rt.leak_deposit_max_j, rt.leak_deposit_temperature_k * cell_c) * 1000)

    if s.pending_leak_mj >= threshold do
      {heat, radiation} = split(s.pending_leak_mj, rt.leak_heat_fraction)

      {%{s | pending_leak_mj: 0}, deposit(heat, :leak),
       %{leak_heat_mj: heat, leak_radiation_mj: radiation}}
    else
      {s, [], %{}}
    end
  end

  # 第 10 步，判定顺序见 moduledoc（§5.5 v2.7 R4）。debt_int > debt/2 用整数写作 2·debt_int > debt。
  defp termination(s, x, x_star, rt) do
    collapsed = coherence(s, rt) < rt.coherence_min

    cond do
      collapsed and 2 * s.debt_int_micro > s.debt_micro -> :dispelled
      collapsed and x >= @overload_share * x_star -> :collapsed
      collapsed or s.e_op_mj < s.e_min_mj -> :exhausted
      true -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # 终止与出口
  # ---------------------------------------------------------------------------

  @doc """
  执行一个已触发的响应（World 按触发预算调度后调用）。P1 只有〈散〉：主动终止并释放（§5.4“〈散〉直接进入终止”），
  不收调整耗散（§5.3.3 R7①）。返回值与 `step/4` 同形；`metrics` 为空。
  """
  @spec respond(t(), Glyph.t(), Catalog.t(), non_neg_integer() | nil) :: {t(), outputs()}
  def respond(s, glyph, catalog, now_us \\ nil)

  def respond(
        %__MODULE__{status: :running} = s,
        %Glyph{id: "resp.release"},
        %Catalog{runtime: rt},
        _now_us
      ) do
    before = stored_mj(s)
    {s, requests, out, event} = terminate(s, :released, rt)

    {s,
     %{
       requests: requests,
       events: [event],
       triggered: [],
       ledger: ledger(before, s, %{}, out),
       metrics: %{}
     }}
  end

  # 通用调参〈调〉（目录 v6，非终止响应）：
  # - 冷却未到或光感、折叠、调色端口无法全额支付：空操作（零耗散、零修改）；
  # - 冷却已过：从 E_op 扣除调整耗散进入 pending_leak_mj（不超过 max(0, E_op - E_min)，账目严格守恒），
  #   改写对应旋钮并登记下一次允许触发拍号（tick + ⌈cooldown_cs * 10 / tick_ms⌉）。
  def respond(
        %__MODULE__{status: :running, last_tick: tick} = s,
        %Glyph{id: "resp.adjust", params: %{"knob_id" => knob_id, "value_raw" => value}},
        %Catalog{} = catalog,
        now_us
      ) do
    knob = Map.fetch!(catalog.knobs, knob_id)
    before = stored_mj(s)
    effective_now_us = now_us || tick * @tick_ms * 1000

    dissipation_mj = round(knob.adjust_dissipation_j * 1000)
    available = max(0, s.e_op_mj - s.e_min_mj)

    {s, requests, out} =
      if tick < Map.get(s.knob_cooldowns, knob.id, 0) or
           (knob.id in ["fold.state", "appearance.enabled", "glow.color"] and
              available < dissipation_mj) do
        {s, [], %{}}
      else
        paid_mj = min(dissipation_mj, available)
        cooldown_ticks = div(knob.cooldown_cs * 10 + @tick_ms - 1, @tick_ms)

        %{
          s
          | e_op_mj: s.e_op_mj - paid_mj,
            pending_leak_mj: s.pending_leak_mj + paid_mj,
            knob_cooldowns: Map.put(s.knob_cooldowns, knob.id, tick + cooldown_ticks)
        }
        |> apply_knob(knob.id, value, catalog, effective_now_us)
      end

    {s,
     %{
       requests: requests,
       events: [],
       triggered: [],
       ledger: ledger(before, s, %{}, out),
       metrics: %{}
     }}
  end

  # 〈分〉resp.split（P2-B，设计 §2.3 / T7）：
  # 终止原结构，将全部剩余运转能、热份额、动能按整数均分（余数依次归前 rem 片）转移到 n 片无规则子碎片；
  # 待沉积泄漏按常规热/辐射比例立刻结算。碎片无规则、无泄放口，永不再分裂，整笔账严格零和。
  def respond(
        %__MODULE__{status: :running} = s,
        %Glyph{id: "resp.split", params: %{"count" => n, "spread_deg" => spread_deg}},
        %Catalog{runtime: rt},
        _now_us
      )
      when is_integer(n) and n in 2..4 do
    before = stored_mj(s)

    {leak_heat, leak_rad} =
      if s.pending_leak_mj > 0,
        do: split(s.pending_leak_mj, rt.leak_heat_fraction),
        else: {0, 0}

    op_shares = divide_signed_int(s.e_op_mj, n)
    th_shares = divide_signed_int(s.e_th_mj, n)
    kin_shares = divide_signed_int(s.kinetic_mj, n)

    fragments =
      for i <- 0..(n - 1) do
        %__MODULE__{
          # 此时只有能量份额；World 在同一笔提交中为获准的碎片分配最终身份。
          id: nil,
          born_tick: s.last_tick,
          last_tick: s.last_tick,
          units: max(1, s.units / n),
          precision: s.precision,
          volume_m3: s.volume_m3 / n,
          e_cap_mj: max(1, div(s.e_cap_mj, n)),
          e_min_mj: max(1, div(s.e_min_mj, n)),
          phi_cap_w: s.phi_cap_w / n,
          r_base_per_s: s.r_base_per_s,
          c_th_j_per_k: s.c_th_j_per_k && s.c_th_j_per_k / n,
          t_ref_k: s.t_ref_k,
          e_op_mj: Enum.at(op_shares, i),
          e_th_mj: Enum.at(th_shares, i),
          kinetic_mj: Enum.at(kin_shares, i),
          pending_leak_mj: 0,
          glow_w: div(s.glow_w, n),
          activity: nil,
          rate_mods: %{},
          knob_cooldowns: %{},
          thermal_enabled: s.thermal_enabled,
          contact_layer: nil,
          failed_segments: 0,
          hinge: nil,
          cold_port: s.cold_port,
          vent: nil,
          harvest_enabled: nil,
          memos: %{},
          glow_capable: s.glow_capable,
          debt_micro: s.debt_micro,
          debt_int_micro: s.debt_int_micro,
          rules: [],
          status: :running
        }
      end

    transferred_mj = Enum.sum(Enum.map(fragments, &stored_mj/1))

    s_end = %{
      s
      | e_op_mj: 0,
        e_th_mj: 0,
        kinetic_mj: 0,
        pending_leak_mj: 0,
        status: {:terminated, :released}
    }

    out = %{
      leak_heat_mj: leak_heat,
      leak_radiation_mj: leak_rad,
      split_transfer_mj: transferred_mj
    }

    reqs =
      deposit(leak_heat, :leak) ++
        [{:split_spawn, %{count: n, spread_deg: spread_deg, fragments: fragments}}]

    {s_end,
     %{
       requests: reqs,
       events: [{:terminated, :released, %{released_mj: 0, split_count: n}}],
       triggered: [],
       ledger: ledger(before, s_end, %{}, out),
       metrics: %{}
     }}
  end

  @doc """
  施法者远程调节（P2-B `act.adjust`，设计 §2.3 / v3 §3.1）：
  调整耗散已由施法者远程支付，本函数不扣目标结构自身 `e_op_mj`。支持三种操作：
  - `"knob"`：校验目标具备该旋钮对应能力且冷却已满，改写旋钮并登记冷却；
  - `"release"`：主动终止并闭合释放目标结构；
  - `"rebuild_vent"`：校验目标带有 `geo.vent`，将泄放余次重置为 3（清除 `:vent_damaged`）。
  """
  @spec caster_adjust(t(), Glyph.t(), Catalog.t(), non_neg_integer() | nil) ::
          {:ok, t(), outputs()} | {:error, atom()}
  def caster_adjust(s, glyph, catalog, now_us \\ nil)

  def caster_adjust(
        %__MODULE__{status: :running} = s,
        %Glyph{id: "act.adjust", params: %{"target_op" => "release"}},
        %Catalog{runtime: rt},
        _now_us
      ) do
    before = stored_mj(s)
    {s_end, requests, out, event} = terminate(s, :released, rt)

    {:ok, s_end,
     %{
       requests: requests,
       events: [event],
       triggered: [],
       ledger: ledger(before, s_end, %{}, out),
       metrics: %{}
     }}
  end

  def caster_adjust(
        %__MODULE__{status: :running, vent: nil},
        %Glyph{id: "act.adjust", params: %{"target_op" => "rebuild_vent"}},
        %Catalog{},
        _now_us
      ),
      do: {:error, :no_vent}

  def caster_adjust(
        %__MODULE__{status: :running, vent: %{} = v} = s,
        %Glyph{id: "act.adjust", params: %{"target_op" => "rebuild_vent"}},
        %Catalog{},
        _now_us
      ) do
    before = stored_mj(s)
    s_new = %{s | vent: %{v | remaining: 3}}

    {:ok, s_new,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, s_new, %{}, %{}),
       metrics: %{}
     }}
  end

  def caster_adjust(
        %__MODULE__{status: :running, last_tick: tick} = s,
        %Glyph{
          id: "act.adjust",
          params: %{"target_op" => "knob", "knob_id" => knob_id, "value_raw" => value}
        },
        %Catalog{} = catalog,
        now_us
      ) do
    knob = Map.fetch!(catalog.knobs, knob_id)

    cond do
      not supports_knob?(s, knob) ->
        {:error, :unsupported_knob}

      tick < Map.get(s.knob_cooldowns, knob.id, 0) ->
        {:error, :knob_cooldown}

      true ->
        before = stored_mj(s)
        effective_now_us = now_us || tick * @tick_ms * 1000
        cooldown_ticks = div(knob.cooldown_cs * 10 + @tick_ms - 1, @tick_ms)

        {s_new, requests, out} =
          %{s | knob_cooldowns: Map.put(s.knob_cooldowns, knob.id, tick + cooldown_ticks)}
          |> apply_knob(knob.id, value, catalog, effective_now_us)

        {:ok, s_new,
         %{
           requests: requests,
           events: [],
           triggered: [],
           ledger: ledger(before, s_new, %{}, out),
           metrics: %{}
         }}
    end
  end

  def caster_adjust(_s, _glyph, _catalog, _now_us), do: {:error, :not_running}

  # 目录声明每个端口所需的能力。恢复规则与施法者调整共用判据，关闭端口不会移除能力。
  defp supports_knob?(s, knob) do
    knob.provider_tags != [] and Enum.all?(knob.provider_tags, &provides?(s, &1))
  end

  defp provides?(s, "coupling:appearance"), do: s.appearance != nil
  defp provides?(s, "capability:fold"), do: s.fold != nil
  defp provides?(s, "coupling:glow"), do: s.glow_capable or s.glow_w > 0
  defp provides?(s, "coupling:rate"), do: map_size(s.rate_mods) > 0
  defp provides?(s, "coupling:thermal"), do: s.c_th_j_per_k != nil
  defp provides?(s, "coupling:contact"), do: s.contact_layer != nil
  defp provides?(s, "capability:hinge"), do: s.hinge != nil
  defp provides?(s, "capability:vent"), do: s.vent != nil
  defp provides?(s, "coupling:harvest"), do: is_boolean(s.harvest_enabled)
  defp provides?(s, "coupling:receive"), do: is_boolean(s.receive_enabled)
  defp provides?(s, "coupling:anima"), do: is_boolean(s.anima_enabled)

  defp provides?(s, "coupling:anima#disrupt"),
    do: is_boolean(s.anima_enabled) and s.activity != nil

  defp provides?(s, "coupling:anima#absorb"),
    do: is_boolean(s.anima_enabled) and s.absorber != nil

  defp provides?(_, _), do: false

  # 整数有符号守恒均分：保证所有份额之和精确等于 total（支持负热份额）。
  defp divide_signed_int(total, n) when is_integer(total) and is_integer(n) and n > 0 do
    q = div(total, n)
    r = rem(total, n)
    step = if r >= 0, do: 1, else: -1
    count = abs(r)
    for i <- 0..(n - 1), do: if(i < count, do: q + step, else: q)
  end

  defp apply_knob(s, "appearance.enabled", v, _, _) do
    {%{s | appearance_enabled: v != 0, illuminance_bp: if(v != 0, do: s.illuminance_bp)}, [], %{}}
  end

  defp apply_knob(%{fold_state: :folded} = s, "fold.state", 0, _, _) do
    {%{s | fold_state: :unfolding, unfold_remaining_ticks: unfold_ticks(s.fold)}, [], %{}}
  end

  defp apply_knob(%{fold_state: phase} = s, "fold.state", 1, catalog, _) when phase != :folded do
    core = %{s | fold_state: :folded, unfold_remaining_ticks: 0, memos: %{}}

    # 只结算卸出的两份能量，不向邻居发送终止剂量，未沉积的底费仍归核所有。
    excess = max(0, s.e_op_mj - capacity_mj(core))
    {requests, out} = release_energy(s, excess, catalog.runtime)
    {%{core | e_op_mj: s.e_op_mj - excess, e_th_mj: 0}, requests, out}
  end

  defp apply_knob(s, "fold.state", _, _, _), do: {s, [], %{}}

  defp apply_knob(s, "receive.enabled", v, _, _), do: {%{s | receive_enabled: v != 0}, [], %{}}
  defp apply_knob(s, "anima.enabled", v, _, _), do: {%{s | anima_enabled: v != 0}, [], %{}}

  defp apply_knob(s, "anima.activity_power", v, _, _),
    do: {%{s | activity: %{s.activity | power_w: v}}, [], %{}}

  defp apply_knob(s, "glow.color", value, _catalog, _now_us) when value in 0..4095,
    do: {%{s | glow_color: value}, [], %{}}

  defp apply_knob(s, "glow.power", value, _catalog, _now_us),
    do: {%{s | glow_w: min(value, trunc(s.phi_cap_w))}, [], %{}}

  defp apply_knob(s, "rate.k", value, %Catalog{rate_modulation: rm}, _now_us) do
    clamped = value |> max(rm.rate_k_bp_min) |> min(rm.rate_k_bp_max)
    {%{s | rate_mods: Map.new(s.rate_mods, fn {block, _} -> {block, clamped} end)}, [], %{}}
  end

  defp apply_knob(s, "thermal.enabled", value, _catalog, _now_us),
    do: {%{s | thermal_enabled: value != 0}, [], %{}}

  defp apply_knob(
         %__MODULE__{contact_layer: %{} = layer} = s,
         "contact.enabled",
         value,
         _catalog,
         _now_us
       ),
       do: {%{s | contact_layer: %{layer | enabled: value != 0}}, [], %{}}

  defp apply_knob(s, "contact.enabled", _value, _catalog, _now_us), do: {s, [], %{}}

  defp apply_knob(%__MODULE__{hinge: %{} = h} = s, "hinge.target_angle", value, _catalog, now_us) do
    target = value |> max(0) |> min(h.travel_cdeg) |> Kernel.*(1.0)
    cur = hinge_angle_cdeg(s, now_us)
    delta = abs(target - cur)

    duration_us =
      if delta < 1.0e-6 do
        0
      else
        max(1, round(delta / h.speed_cdeg_s * 1_000_000))
      end

    {%{
       s
       | hinge: %{
           h
           | angle0_cdeg: cur,
             target_cdeg: target,
             t0_us: now_us,
             t1_us: now_us + duration_us
         }
     }, [], %{}}
  end

  defp apply_knob(s, "hinge.target_angle", _value, _catalog, _now_us), do: {s, [], %{}}

  defp apply_knob(
         %__MODULE__{vent: %{remaining: rem}} = s,
         "vent.discharge_to",
         value,
         %Catalog{runtime: rt},
         _now_us
       )
       when rem > 0 do
    target_x = min(max(value, 0), 9500) / @basis_points
    discharge_vent(s, target_x, rt)
  end

  defp apply_knob(s, "vent.discharge_to", _value, _catalog, _now_us), do: {s, [], %{}}

  defp apply_knob(
         %__MODULE__{harvest_enabled: h} = s,
         "harvest.enabled",
         value,
         _catalog,
         _now_us
       )
       when is_boolean(h),
       do: {%{s | harvest_enabled: value != 0}, [], %{}}

  defp apply_knob(s, "harvest.enabled", _value, _catalog, _now_us), do: {s, [], %{}}

  # 〈汲〉温差取能（P2-A，设计 §5.2）：按卡诺效率 η = 1 − T_low/T_high 将温差热能转入 E_op，
  # 单拍转入量 ≤ 0.8 × P_run(E) × Δt（无法净覆盖底费），且热/冷两方向严格守恒。
  defp harvest_step(
         %__MODULE__{fold_state: :unfolded, harvest_enabled: true, c_th_j_per_k: c_th} = s,
         t_env,
         catalog
       )
       when is_number(c_th) do
    t_port = port_temperature(s)
    dt_k = abs(t_port - t_env)

    if dt_k < 0.01 or t_port <= 0.0 or t_env <= 0.0 do
      {s, [], %{}, %{}, 0}
    else
      t_low = min(t_port, t_env)
      t_high = max(t_port, t_env)
      eta = 1.0 - t_low / t_high
      max_gain_mj = floor(0.8 * running_loss_w(s, load_mj(s), catalog) * @tick_s * 1000)
      room_mj = max(0, s.e_cap_mj - load_mj(s))

      cond do
        # 热端口（T_port > T_env 且 E_th > 0）：从热份额消耗 q_h，转入 E_op 为 gain，余量 q_c 排废热。
        t_port > t_env and s.e_th_mj > 0 ->
          avail_qh = min(s.e_th_mj, floor(c_th * (t_port - t_env) * 1000))
          gain = min(max_gain_mj, floor(avail_qh * eta))

          if gain > 0 do
            q_h = min(avail_qh, ceil(gain / eta))
            gain = min(gain, q_h)
            q_c = q_h - gain
            s = %{s | e_th_mj: s.e_th_mj - q_h, e_op_mj: s.e_op_mj + gain}
            reqs = if q_c > 0, do: [{:deposit_heat, q_c, :harvest}], else: []
            {s, reqs, %{}, %{harvest_heat_mj: q_c}, round(gain / @tick_ms)}
          else
            {s, [], %{}, %{}, 0}
          end

        # 冷端口（T_port < T_env 且 E_th < 0）：从环境吸热 q_h = gain + q_c，转入 E_op 为 gain，冷端升温 q_c。
        # 注意 |E_th| 减少 q_c，同时 E_op 增加 gain，净装载变化为 gain - q_c。
        t_port < t_env and s.e_th_mj < 0 and eta < 1.0 ->
          avail_qc = min(abs(s.e_th_mj), floor(c_th * (t_env - t_port) * 1000))
          max_by_qc = floor(avail_qc * eta / (1.0 - eta))

          # 装载增量 gain - q_c <= room_mj 必然对低 eta 成立，保守再钳制到 room_mj + avail_qc
          gain = Enum.min([max_gain_mj, max_by_qc, room_mj + avail_qc])

          if gain > 0 do
            q_c = min(avail_qc, max(1, ceil(gain * (1.0 - eta) / eta)))
            q_h = gain + q_c
            s = %{s | e_th_mj: s.e_th_mj + q_c, e_op_mj: s.e_op_mj + gain}
            reqs = [{:extract_heat, q_h, t_port, :harvest}]
            {s, reqs, %{harvest_extract_mj: q_h}, %{}, round(gain / @tick_ms)}
          else
            {s, [], %{}, %{}, 0}
          end

        true ->
          {s, [], %{}, %{}, 0}
      end
    end
  end

  defp harvest_step(s, _t_env, _catalog), do: {s, [], %{}, %{}, 0}

  # 第 9 步自动过载泄放（设计 §5.5）：有〈泄〉且剩余次数 > 0，x ≥ 0.95 或欠账 ≥ 0.4 时泄放至 0.9·x*。
  defp auto_vent(%__MODULE__{vent: %{remaining: rem}} = s, x_star, rt) when rem > 0 do
    x_now = load_ratio(s)

    if x_now >= 0.95 or s.debt_micro / @micro >= 0.4 do
      target_x = min(max(0.9 * x_star, 0.0), x_now)
      discharge_vent(s, target_x, rt)
    else
      {s, [], %{}}
    end
  end

  defp auto_vent(s, _x_star, _rt), do: {s, [], %{}}

  # 定向泄放执行：优先卸热份额 |E_th|，不足再卸 E_op（不低于 E_min），剩余次数减 1；严格闭账。
  defp discharge_vent(%__MODULE__{vent: %{dir: dir, remaining: rem} = v} = s, target_x, rt)
       when rem > 0 do
    target_load_mj = floor(target_x * capacity_mj(s))
    excess_mj = max(0, load_mj(s) - target_load_mj)

    if excess_mj <= 0 do
      {s, [], %{}}
    else
      # 1. 优先卸热份额（保持原有符号方向：热端口排正热，冷端口排负热份额吸热）
      abs_th = abs(s.e_th_mj)
      drop_th_abs = min(abs_th, excess_mj)
      signed_th = if s.e_th_mj >= 0, do: drop_th_abs, else: -drop_th_abs
      port_t = port_temperature(s)

      # 2. 余量从 E_op 卸出（保底不低于 E_min）
      rem_excess = excess_mj - drop_th_abs
      drop_op = min(rem_excess, max(0, s.e_op_mj - s.e_min_mj))

      if drop_th_abs == 0 and drop_op == 0 do
        {s, [], %{}}
      else
        {vent_heat, vent_rad} = split(drop_op, rt.release_heat_fraction)

        reqs =
          if(signed_th != 0, do: [{:vent_thermal, dir, signed_th, port_t}], else: []) ++
            if vent_heat > 0, do: [{:vent_heat, dir, vent_heat}], else: []

        out = %{
          vent_thermal_mj: signed_th,
          vent_heat_mj: vent_heat,
          vent_radiation_mj: vent_rad
        }

        s = %{
          s
          | e_th_mj: s.e_th_mj - signed_th,
            e_op_mj: s.e_op_mj - drop_op,
            vent: %{v | remaining: rem - 1}
        }

        {s, reqs, out}
      end
    end
  end

  @doc "结构是否带有开启状态的接触层〈层〉（C3 护盾/硬墙阻挡判定）。"
  @spec contact_enabled?(t()) :: boolean()
  def contact_enabled?(%__MODULE__{
        fold_state: :unfolded,
        status: :running,
        contact_layer: %{enabled: true}
      }),
      do: true

  def contact_enabled?(_), do: false

  @doc """
  计算击溃当前 `cpl.contact` 结构所需的最小整数载荷（mJ，与 `apply_contact_load/3` 共用同一微单位取整与严格小于判定）。
  非运行态或未开启接触层时返回 `:none`。
  """
  @spec break_load_mj(t(), Catalog.t()) :: {:ok, pos_integer()} | :none
  def break_load_mj(
        %__MODULE__{status: :running, contact_layer: %{enabled: true} = layer} = s,
        %Catalog{runtime: rt}
      ) do
    cap_break = max(1, layer.load_cap_mj - layer.absorbed_mj)

    debt_break =
      if rt.segment_debt_limit > 0 and rt.coherence_loss_per_debt > 0 do
        need_debt_micro =
          max(0.0, (1.0 - rt.coherence_min) / rt.coherence_loss_per_debt * @micro - s.debt_micro)

        est =
          need_debt_micro
          |> Kernel./(rt.segment_debt_limit * @micro)
          |> Kernel.*(layer.load_cap_mj)
          |> floor()
          |> max(1)
          |> min(cap_break)

        refine_break_load_mj(s, layer.load_cap_mj, rt, est, cap_break)
      else
        cap_break
      end

    {:ok, min(cap_break, debt_break)}
  end

  def break_load_mj(_s, _catalog), do: :none

  defp refine_break_load_mj(s, cap_mj, rt, mj, cap_break) do
    cond do
      mj < cap_break and not load_breaks_coherence?(s, cap_mj, rt, mj) ->
        refine_break_load_mj(s, cap_mj, rt, mj + 1, cap_break)

      mj > 1 and load_breaks_coherence?(s, cap_mj, rt, mj - 1) ->
        refine_break_load_mj(s, cap_mj, rt, mj - 1, cap_break)

      true ->
        mj
    end
  end

  defp load_breaks_coherence?(s, cap_mj, rt, load_mj) do
    delta_debt = max(1, round(load_mj / cap_mj * rt.segment_debt_limit * @micro))
    coherence(%{s | debt_micro: s.debt_micro + delta_debt}, rt) < rt.coherence_min
  end

  @doc """
  动量切片 3b（C3-B 护盾挡弹 / 〈破〉最弱处失效，3b-E1）：
  结构承受一次法向机械冲击载荷 `load_mj`（整数 mJ）：
  - 累计 `absorbed_mj`，按 `load_mj / load_cap_mj * segment_debt_limit` 增加相干欠账 `debt_micro`；
  - 累计载荷跨越 `25% / 50% / 75% / 100%` 承载上限时，最弱分段依次失效（`failed_segments` 升至 `1..4`）；
  - 若相干度跌破 `coherence_min` 或 `failed_segments >= 4`，立即触发 `:collapsed`（过载崩解，live 4）并闭合释放全部储能。
  返回 `{new_structure, outputs}`，账目严格整数闭合。
  """
  @spec apply_contact_load(t(), non_neg_integer(), Catalog.t()) :: {t(), outputs()}
  def apply_contact_load(
        %__MODULE__{fold_state: :unfolded, status: :running, contact_layer: %{} = layer} = s,
        load_mj,
        %Catalog{
          runtime: rt
        }
      )
      when is_integer(load_mj) and load_mj > 0 do
    before = stored_mj(s)
    absorbed = layer.absorbed_mj + load_mj

    # 载荷折算为欠账：单次承受满额 load_cap_mj 时欠账增量为 segment_debt_limit（与最弱处失效一致）。
    delta_debt = max(1, round(load_mj / layer.load_cap_mj * rt.segment_debt_limit * @micro))
    next_failed = min(4, max(s.failed_segments, div(absorbed * 4, layer.load_cap_mj)))

    next_s = %{
      s
      | contact_layer: %{layer | absorbed_mj: absorbed},
        debt_micro: s.debt_micro + delta_debt,
        failed_segments: next_failed
    }

    if coherence(next_s, rt) < rt.coherence_min or next_failed >= 4 do
      {ended, requests, out, event} = terminate(next_s, :collapsed, rt)

      {ended,
       %{
         requests: requests,
         events: [event],
         triggered: [],
         ledger: ledger(before, ended, %{}, out),
         metrics: %{load_mj: load_mj, failed_segments: next_failed, collapsed: true}
       }}
    else
      {next_s,
       %{
         requests: [],
         events: [],
         triggered: [],
         ledger: ledger(before, next_s, %{}, %{}),
         metrics: %{load_mj: load_mj, failed_segments: next_failed, collapsed: false}
       }}
    end
  end

  def apply_contact_load(%__MODULE__{} = s, _load_mj, _catalog) do
    before = stored_mj(s)

    {s,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, s, %{}, %{}),
       metrics: %{load_mj: 0, failed_segments: s.failed_segments, collapsed: false}
     }}
  end

  @doc """
  动量切片 4b（C5 `mgh` 抬升与推挡机械做功出账）：
  从结构运转储能 `e_op_mj` 扣除 `paid = min(work_mj, s.e_op_mj)` 并记入 `structure_mech_work_mj`；
  若余额跌破 `e_min_mj`，以 `:exhausted` 退场（传入 `%Catalog{}` 时同时执行释放形态清空储能池，
  全账严格满足 `Σ in == Σ out + Δstored`）。
  """
  @spec apply_mech_work(t(), non_neg_integer(), Catalog.t() | nil) :: {t(), outputs()}
  def apply_mech_work(s, work_mj, catalog \\ nil)

  def apply_mech_work(%__MODULE__{status: :running} = s, work_mj, catalog)
      when is_integer(work_mj) and work_mj > 0 do
    before = stored_mj(s)
    paid = min(work_mj, s.e_op_mj)
    next_s = %{s | e_op_mj: s.e_op_mj - paid}
    work_out = %{structure_mech_work_mj: paid}

    if next_s.e_op_mj < next_s.e_min_mj do
      case catalog do
        %Catalog{runtime: rt} ->
          {ended, requests, rel_out, event} = terminate(next_s, :exhausted, rt)

          {ended,
           %{
             requests: requests,
             events: [event],
             triggered: [],
             ledger: ledger(before, ended, %{}, add_out(work_out, rel_out)),
             metrics: %{mech_work_mj: paid, exhausted: true}
           }}

        nil ->
          ended = %{next_s | status: {:terminated, :exhausted}}
          event = {:terminated, :exhausted, %{released_mj: next_s.e_op_mj + abs(next_s.e_th_mj)}}

          {ended,
           %{
             requests: [],
             events: [event],
             triggered: [],
             ledger: ledger(before, ended, %{}, work_out),
             metrics: %{mech_work_mj: paid, exhausted: true}
           }}
      end
    else
      {next_s,
       %{
         requests: [],
         events: [],
         triggered: [],
         ledger: ledger(before, next_s, %{}, work_out),
         metrics: %{mech_work_mj: paid, exhausted: false}
       }}
    end
  end

  def apply_mech_work(%__MODULE__{} = s, _work_mj, _catalog) do
    before = stored_mj(s)

    {s,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, s, %{}, %{}),
       metrics: %{mech_work_mj: 0, exhausted: false}
     }}
  end

  @doc """
  动量切片 3b（C3-C `cpl.rate(mech_dissipation)`）：从飞行结构的 `kinetic_mj` 中扣除黏滞耗散 `dissipated_mj`，
  作为有限热源沉积到共处体素格；账目严格整数闭合。
  """
  @spec dissipate_kinetic(t(), non_neg_integer()) :: {t(), outputs()}
  def dissipate_kinetic(%__MODULE__{status: :running, kinetic_mj: kinetic} = s, dissipated_mj)
      when is_integer(dissipated_mj) and dissipated_mj > 0 do
    before = stored_mj(s)
    actual = min(kinetic, dissipated_mj)
    next_s = %{s | kinetic_mj: kinetic - actual}

    {next_s,
     %{
       requests: deposit(actual, :kinetic),
       events: [],
       triggered: [],
       ledger: ledger(before, next_s, %{}, %{kinetic_mj: actual}),
       metrics: %{dissipated_mj: actual}
     }}
  end

  def dissipate_kinetic(%__MODULE__{} = s, _dissipated_mj) do
    before = stored_mj(s)

    {s,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, s, %{}, %{}),
       metrics: %{dissipated_mj: 0}
     }}
  end

  @doc """
  电磁穿甲动能机械做功出账（路线 B / C）：高速穿甲击碎体素格时，从飞行结构的 `kinetic_mj` 中扣除实际机械做功
  `actual = min(kinetic_mj, work_mj)` 并记入 `structure_mech_work_mj`（不再重复沉积为热）；账目严格整数闭合。
  """
  @spec consume_kinetic_work(t(), non_neg_integer()) :: {t(), outputs()}
  def consume_kinetic_work(%__MODULE__{status: :running, kinetic_mj: kinetic} = s, work_mj)
      when is_integer(work_mj) and work_mj > 0 do
    before = stored_mj(s)
    actual = min(kinetic, work_mj)
    next_s = %{s | kinetic_mj: kinetic - actual}

    {next_s,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, next_s, %{}, %{structure_mech_work_mj: actual}),
       metrics: %{mech_work_mj: actual}
     }}
  end

  def consume_kinetic_work(%__MODULE__{} = s, _work_mj) do
    before = stored_mj(s)

    {s,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, s, %{}, %{}),
       metrics: %{mech_work_mj: 0}
     }}
  end

  @doc """
  跟踪转向（`move.track`）的运转能耗出账：从 `e_op_mj` 扣除整数 `actual = min(e_op_mj, steer_mj)` 并记为灵炁辐射
  `activity_mj`（同干预活动，不进 `pending_leak`），账目严格整数闭合。
  """
  @spec spend_steering(t(), non_neg_integer()) :: {t(), outputs()}
  def spend_steering(%__MODULE__{status: :running, e_op_mj: e_op} = s, steer_mj)
      when is_integer(steer_mj) and steer_mj > 0 do
    before = stored_mj(s)
    actual = min(e_op, steer_mj)
    next_s = %{s | e_op_mj: e_op - actual}

    {next_s,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, next_s, %{}, %{activity_mj: actual}),
       metrics: %{steer_mj: actual}
     }}
  end

  def spend_steering(%__MODULE__{} = s, _steer_mj) do
    before = stored_mj(s)

    {s,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, s, %{}, %{}),
       metrics: %{steer_mj: 0}
     }}
  end

  @doc """
  单弹重力做功整数账目更新（设计稿 §8 L298）：带质量飞行结构从高度 `y0` 到 `y1` 时，重力做功
  `delta_g_mj = round(mass_g * g * (y0 - y1))` 直接同步到 `kinetic_mj`（下限 0），并在账本流入端
  `in.gravity_work_mj` 记 `actual_delta`，严格保持整数账闭合。
  """
  @spec apply_gravity_work(t(), integer()) :: {t(), outputs()}
  def apply_gravity_work(%__MODULE__{status: :running, kinetic_mj: kinetic} = s, delta_g_mj)
      when is_integer(delta_g_mj) and delta_g_mj != 0 do
    before = stored_mj(s)
    next_k = max(0, kinetic + delta_g_mj)
    actual_delta = next_k - kinetic
    next_s = %{s | kinetic_mj: next_k}

    {next_s,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, next_s, %{gravity_work_mj: actual_delta}, %{}),
       metrics: %{gravity_work_mj: actual_delta}
     }}
  end

  def apply_gravity_work(%__MODULE__{} = s, _delta_g_mj) do
    before = stored_mj(s)

    {s,
     %{
       requests: [],
       events: [],
       triggered: [],
       ledger: ledger(before, s, %{}, %{}),
       metrics: %{gravity_work_mj: 0}
     }}
  end

  @doc """
  散解即终止（断供衰竭类型 `:exhausted`，线上 live 3）：不经规则、不收调整耗散，按释放形态一次释放全部储能。
  World 只在两处调用（决策稿 §5.1“恢复”、切片 5 §14）：冷重启恢复时仍在飞行的结构（飞行以墙钟与当时人物为准，
  停机间隙不可追溯，W5-5），以及飞行离开 World 能读出 canonical 的范围（`World.Projectiles` 的显式终止规则）。
  返回值与 `respond/3` 同形；`metrics` 为空。
  """
  @spec dissipate(t(), Catalog.t()) :: {t(), outputs()}
  def dissipate(%__MODULE__{status: :running} = s, %Catalog{runtime: rt}) do
    before = stored_mj(s)
    {s, requests, out, event} = terminate(s, :exhausted, rt)

    {s,
     %{
       requests: requests,
       events: [event],
       triggered: [],
       ledger: ledger(before, s, %{}, out),
       metrics: %{}
     }}
  end

  @doc """
  动能的唯一出口：飞行结束（命中或落地）时由 World 调用。整笔动能作为有限热源沉积到落点或命中点所在格，不进热份额，
  有无〈热〉都一样（设计 §5.3.3 R7③）；动量接触（P4，决策稿风险 4）落地时替换本函数，不改其他步进逻辑。
  """
  @spec settle_kinetic(t()) :: {t(), outputs()}
  def settle_kinetic(%__MODULE__{status: :running, kinetic_mj: kinetic} = s) do
    before = stored_mj(s)
    s = %{s | kinetic_mj: 0}

    {s,
     %{
       requests: deposit(kinetic, :kinetic),
       events: [],
       triggered: [],
       ledger: ledger(before, s, %{}, %{kinetic_mj: kinetic}),
       metrics: %{}
     }}
  end

  # 释放形态（§5.5、§5.2）：pending_leak 一次清空（按 leak_heat_fraction 分热与辐射）；E_op 按 release_heat_fraction
  # 一份作为有限热源沉积、其余计入辐射账；E_th 按端口温度上限交 World 沉积；剩余动能经同一动能出口沉积。
  # `released_mj` 供 World 计算邻近释放剂量。
  defp terminate(s, type, rt) do
    {leak_heat, leak_radiation} = split(s.pending_leak_mj, rt.leak_heat_fraction)
    {requests, out} = release_energy(s, s.e_op_mj, rt)
    requests = deposit(leak_heat, :leak) ++ requests ++ deposit(s.kinetic_mj, :kinetic)

    out =
      Map.merge(out, %{
        leak_heat_mj: leak_heat,
        leak_radiation_mj: leak_radiation,
        kinetic_mj: s.kinetic_mj
      })

    event =
      {:terminated, type,
       %{
         released_mj: s.e_op_mj + abs(s.e_th_mj),
         positive_released_mj: s.e_op_mj + max(0, s.e_th_mj)
       }}

    s = %{
      s
      | e_op_mj: 0,
        e_th_mj: 0,
        kinetic_mj: 0,
        pending_leak_mj: 0,
        status: {:terminated, type}
    }

    {s, requests, out, event}
  end

  # 折叠卸荷与终止共享同一释放比例、冷热端口和整数余数分配。
  defp release_energy(s, op, rt) do
    {heat, radiation} = split(op, rt.release_heat_fraction)

    thermal =
      if s.e_th_mj != 0, do: [{:release_thermal, s.e_th_mj, port_temperature(s)}], else: []

    {deposit(heat, :release) ++ thermal,
     %{release_heat_mj: heat, release_radiation_mj: radiation, release_thermal_mj: s.e_th_mj}}
  end

  defp deposit(0, _cause), do: []
  defp deposit(mj, cause), do: [{:deposit_heat, mj, cause}]

  @doc """
  释放形态的分账（设计 §5.5 “释放形态”）：整数 mJ 按目录 `runtime.release_heat_fraction` 分成
  `{作为有限热源沉积的热, 计入辉光与灵炁辐射账的部分}`，二者之和恒等于原值。结构终止释放运转储能与建构中断
  （设计 v2.11 W7，`World.Casting`）共用这一个规则。
  """
  @spec release_split(integer(), VoxelRegion.Magic.Catalog.t()) :: {integer(), integer()}
  def release_split(mj, %{runtime: rt}), do: split(mj, rt.release_heat_fraction)

  # 把整数 mJ 按热份额分成 {热, 辐射}：热取四舍五入（半数远离零，§11.4.7 入账规则），辐射取余数，二者之和恒等于原值。
  defp split(mj, heat_fraction) do
    heat = round(mj * heat_fraction)
    {heat, mj - heat}
  end

  # ---------------------------------------------------------------------------
  # 干预剂量（§7.3）
  # ---------------------------------------------------------------------------

  @doc """
  干预结构（〈乱〉）在拍 `tick` 对距离 `distance_m` 处目标的作用；无作用时为 `nil`。

  env 增量 = a_X·(P_act / 1 kW)·(1 − d/r)²（平方型衰减、到半径边缘为零）；存续时长是发出者本拍拍首预付的
  t_eff = min(名义存续, max(0, E_op拍首 − E_min) ÷ P_act)，从拍首起计（§5.3.3 v2.9 A1；A.4 驱散脉冲：第 1 拍 0.5 s、
  第 2 拍 0.0933 s）。发出者自己的 `step/4` 扣的正是这笔预付，二者由同一函数算出。

  `s` 必须是发出者在拍 `tick` 的**拍首**状态（运行中且 `tick = last_tick + 1`）：World 在本拍任何结构步进之前为全部
  目标取齐场，所以结果与结构的处理顺序无关。对已步进或已终止的发出者没有匹配子句，显式失败。
  场不作用于发出它的结构自身（§7.3 R2）：World 不把发出者自己的场交给它的 `step/4`。
  """
  @spec disruption_field(t(), number(), non_neg_integer(), Catalog.t()) :: field() | nil
  def disruption_field(%__MODULE__{activity: nil}, _distance_m, _tick, %Catalog{}), do: nil

  def disruption_field(
        %__MODULE__{status: :running, last_tick: last, activity: activity} = s,
        distance_m,
        tick,
        %Catalog{runtime: rt}
      )
      when tick == last + 1 do
    {_prepaid_mj, seconds} = prepayment(s, tick)

    if seconds > 0 and distance_m < activity.radius_m do
      falloff = 1 - distance_m / activity.radius_m

      %{
        env: rt.disruption_dose_gain * activity.power_w / @dose_power_unit_w * falloff * falloff,
        seconds: seconds
      }
    end
  end

  @doc """
  一个干预场在施法者处造成的前摇扰乱量（无量纲）：按“单位精度、零装载”的结构计，D0·a_X·(P_act / 1 kW)·(1 − d/r)²·t_eff
  （设计 §7.3“打断前摇”、§5.5 打断行）。即 `disruption_rate/4` 在 P = 1、x = 0 时乘以场的存续时长；`field` 是
  `disruption_field/4` 的结果（env 已含 a_X·(P/1 kW)·(1 − d/r)²）。World 在每个热提交拍为前摇中的施法者累计，
  累计达到目录 `runtime.windup_interrupt_dose` 即通知前摇 owner（Player）打断（落地稿 D7）。
  附录 A.4：〈乱 100 kW，3 m〉脉冲两拍合计存续 0.593 s，1 m 处 0.527、1.5 m 处 0.297。
  """
  @spec windup_dose(field(), Catalog.t()) :: float()
  def windup_dose(%{env: env, seconds: seconds}, %Catalog{} = catalog),
    do: disruption_rate(%{precision: 1}, 0, env, catalog) * seconds

  @doc "按实付时长与径向衰减后的剂量折算链损上限（毫焦），和前摇扰乱共用同一场。"
  def disruption_energy_mj(field),
    do: round(field.env * field.seconds * @dose_power_unit_w * 1000)

  # 第 0′ 步的预付（§5.3.3 v2.9 A1），只读拍首状态：返回 {预付活动能 mJ, t_eff 秒}。
  # 预付额 = min(名义存续内的活动能, max(0, E_op − E_min))，整数 mJ；t_eff = 预付额 ÷ P_act（mJ / W = ms），
  # 所以扣款与场的存续逐位对应。无〈乱〉时为 {0, 0.0}。
  defp prepayment(%__MODULE__{fold_state: phase}, _) when phase != :unfolded, do: {0, 0.0}
  defp prepayment(%__MODULE__{anima_enabled: false}, _tick), do: {0, 0.0}
  defp prepayment(%__MODULE__{activity: nil}, _tick), do: {0, 0.0}

  defp prepayment(%__MODULE__{activity: activity} = s, tick) do
    nominal_mj = round(activity.power_w * nominal_field_seconds(s, tick) * 1000)
    prepaid_mj = min(nominal_mj, max(0, s.e_op_mj - s.e_min_mj))
    {prepaid_mj, prepaid_mj / activity.power_w / 1000}
  end

  # 名义存续时长：τ = (E₀_op − E_min) / P_act 在拍 `tick` 内剩余的部分（A.4：τ = 0.595 s 时第 1 拍 0.5 s、第 2 拍 0.095 s）。
  defp nominal_field_seconds(%__MODULE__{anima_enabled: true}, _tick), do: @tick_s

  defp nominal_field_seconds(%__MODULE__{activity: activity, born_tick: born}, tick),
    do: min(@tick_s, max(0.0, activity.duration_s - (tick - born - 1) * @tick_s))

  # ---------------------------------------------------------------------------
  # §4.3 运行期公式（唯一定义处；报价 `Magic.Cost` 调用这里而不是复制）
  # ---------------------------------------------------------------------------

  @typedoc "§4.3 公式需要的结构几何与计价量：结构值或报价值（`structure_quote/0`）都满足。"
  @type upkeep_params :: %{
          :units => number(),
          :precision => number(),
          :volume_m3 => number(),
          :phi_cap_w => number(),
          :r_base_per_s => number(),
          optional(atom()) => term()
        }

  @doc """
  环境因子 env = 1 + a_T·max(0, (T − T_ref,env)/T_scale) + a_N·Σ (P_leak/1 kW)·max(0, 1 − d/r_N) + a_M·[嵌在固体内]（§4.3）。
  T_ref,env、T_scale、r_N 取目录 `env_temperature_ref_k`、`env_temperature_scale_k`、`env_neighbor_radius_m`。
  """
  @spec environment(number(), [%{leak_w: number(), distance_m: number()}], boolean(), Catalog.t()) ::
          float()
  def environment(temperature_k, neighbors, embedded, %Catalog{runtime: rt}) do
    neighbor = neighbor_sum(neighbors, rt.env_neighbor_radius_m, 0)

    1 +
      rt.env_temperature_gain *
        max(0.0, (temperature_k - rt.env_temperature_ref_k) / rt.env_temperature_scale_k) +
      rt.env_neighbor_gain * neighbor + if(embedded, do: rt.env_embedded_gain, else: 0)
  end

  # 保留贡献排序后的浮点累加次序，整段共用同一个半径。
  defp neighbor_sum([], _, sum), do: sum

  defp neighbor_sum([%{leak_w: w, distance_m: d} | rest], radius, sum) do
    neighbor_sum(rest, radius, sum + w / @neighbor_power_unit_w * max(0.0, 1 - d / radius))
  end

  @doc "扰乱速度 D = D0·P·env·(1 + κ·x²)（相干度单位 / s，§4.3；P1 无承载项）。"
  @spec disruption_rate(upkeep_params(), number(), number(), Catalog.t()) :: float()
  def disruption_rate(params, x, env, %Catalog{runtime: rt}),
    do: rt.disruption_rate_per_s * params.precision * env * (1 + rt.disruption_load_gain * x * x)

  @doc "修复单价 e_r = e_r0·(1 + V/V_ref)^(2/3)（J / 相干度单位，§4.3）。"
  @spec repair_unit_cost_j(upkeep_params(), Catalog.t()) :: float()
  def repair_unit_cost_j(params, %Catalog{runtime: rt}),
    do: rt.repair_unit_cost_j * :math.pow(1 + params.volume_m3 / rt.reference_volume_m3, 2 / 3)

  @doc """
  修复上限 R_max = r_base + min(P_feed, Φ_cap) / e_r（相干度单位 / s，§4.3）；P_feed 是施法者本拍向链推送的功率，
  不是实际被接受的功率（§5.3.3 R7④）。
  """
  @spec repair_cap(upkeep_params(), number(), Catalog.t()) :: float()
  def repair_cap(params, feed_w, %Catalog{} = catalog),
    do: repair_cap_at_cost(params, feed_w, repair_unit_cost_j(params, catalog))

  defp repair_cap_at_cost(params, feed_w, unit_cost),
    do: params.r_base_per_s + min(feed_w, params.phi_cap_w) / unit_cost

  @doc "将热拍和事件现场的开尔文测值量化为 env.temperature 的 0.1 K 读数。"
  def temperature_dk(k), do: min(65_535, max(0, round(k * 10)))

  @doc """
  运行损耗 P_run = ρ_run·b0·max(b_floor, S·P + V/V_ref + E/E_ref)^α（W，§4.3；底数下限见 §11.4.7）。
  `load_mj` 是总装载 E = E_op + |E_th|（整数 mJ）。
  """
  @spec running_loss_w(upkeep_params(), integer(), Catalog.t()) :: float()
  def running_loss_w(params, load_mj, %Catalog{runtime: rt} = catalog) do
    factor = if match?(%{fold_state: :folded}, params), do: 0.1, else: 1.0

    factor * rt.run_loss_ratio *
      maintenance_power_w(params.units * params.precision, params.volume_m3, load_mj, catalog)
  end

  @doc "建构、维持与解码共用的基准维护功率 b（W）。"
  def maintenance_power_w(complexity, volume_m3, load_mj, %Catalog{runtime: rt, construction: c}) do
    c.b0_w *
      :math.pow(
        max(
          c.b_floor,
          complexity + volume_m3 / rt.reference_volume_m3 +
            load_mj / 1000 / c.e_ref_j
        ),
        c.alpha
      )
  end

  @doc """
  稳态线 x* = √(max(0, (R_max / (D0·P·env) − 1) / κ))，上限 1（§4.3）；R_max 见 `repair_cap/3`。
  """
  @spec steady_load(upkeep_params(), number(), number(), Catalog.t()) :: float()
  def steady_load(params, env, feed_w, %Catalog{runtime: rt} = catalog),
    do: steady_load_at_cap(params, env, repair_cap(params, feed_w, catalog), rt)

  defp steady_load_at_cap(params, env, cap, rt) do
    ratio = cap / (rt.disruption_rate_per_s * params.precision * env)

    min(1.0, :math.sqrt(max(0.0, (ratio - 1) / rt.disruption_load_gain)))
  end

  # ---------------------------------------------------------------------------
  # 条件求值（§5.4）
  # ---------------------------------------------------------------------------

  @doc """
  按脏标记求值全部规则，返回 `{新结构, 触发列表}`（按优先级升序）。热拍由 `step/4` 在第 12 步调用；
  投射物命中时 World 以 `contact: true` 直接调用（`tick` 取当前热提交拍号）。

  - 何时求值（脏）：〈遇〉有待决接触时；〈时〉到期拍起、直到被消费；〈满〉的 1/32 量化读数成立状态相对上次量化值
    改变时（首次求值必求）。
  - 越线失准：debt > 0 时以 p = min(dropout_max, debt / dropout_debt_scale) 判为无法判定，伪随机只用
    hash(id, tick)（§5.8 R8）。丢失作用于全部读数，且**不消费读数**（§5.4 R5）：接触、到期保持待决，〈满〉不更新
    上次量化值，下一拍重新求值，直到某一拍未丢失或结构终止。
  - 未丢失的求值消费本规则的全部读数：满足则执行响应；未满足时若规则的 `backup` 为 `:unmet` 则执行〈否〉内联响应。
    丢失时若 `backup` 为 `:undecidable` 则执行〈否〉内联响应，读数照样保持待决。
  - 每拍每条规则至多触发一次（本拍已触发的规则不再求值，新到的接触保持待决）；触发预算与推迟队列跨结构，由 World 持有。
  """
  @spec evaluate_rules(t(), %{contact: boolean()}, non_neg_integer(), Catalog.t()) ::
          {t(), [trigger()]}
  def evaluate_rules(%__MODULE__{status: :running} = s, %{contact: contact} = obs, tick, %Catalog{
        runtime: rt
      }) do
    contact_hit = Map.get(obs, :contact_hit, contact)

    obs_ctx = %{
      contact: contact,
      contact_hit: contact_hit,
      env_temperature_dk: Map.get(obs, :env_temperature_dk, :absent),
      contact_pressure: Map.get(obs, :contact_pressure, :absent),
      heat_in_w: Map.get(obs, :heat_in_w, 0),
      heat_out_w: Map.get(obs, :heat_out_w, 0),
      harvest_w: Map.get(obs, :harvest_w, 0),
      input_power_w: Map.get(obs, :input_power_w, 0),
      absorbed_power_w: Map.get(obs, :absorbed_power_w, 0),
      now_us: Map.get(obs, :now_us, tick * @tick_ms * 1000)
    }

    lost = reading_lost?(s, tick, rt)
    watched = watched_memo_rules(s.rules)

    {rules, {memos, triggered}} =
      s.rules
      |> Enum.with_index()
      |> Enum.map_reduce({s.memos, []}, fn {rule, index}, {memos_acc, acc} ->
        s_view = %{s | memos: memos_acc}
        observed = Enum.map(rule.readings, &observe(&1, s_view, obs_ctx, tick, rt))
        pending = %{rule | readings: Enum.map(observed, & &1.pending)}

        if rule.fired_tick == tick or not Enum.any?(observed, & &1.dirty) do
          {pending, {memos_acc, acc}}
        else
          {outcome, rule} =
            cond do
              lost or Enum.any?(observed, &(&1.holds == :unknown)) -> {:undecidable, pending}
              Enum.all?(observed, & &1.holds) -> {:met, consumed(rule, observed)}
              true -> {:unmet, consumed(rule, observed)}
            end

          # 被本组〈记〉监听的规则首次满足时，锁存发生拍号供后续规则读取或起算计时。
          memos_next =
            if outcome == :met and MapSet.member?(watched, index) and
                 not Map.has_key?(memos_acc, index) do
              Map.put(memos_acc, index, tick)
            else
              memos_acc
            end

          case responses(rule, outcome) do
            [] ->
              {rule, {memos_next, acc}}

            responses ->
              {%{rule | fired_tick: tick},
               {memos_next,
                [
                  %{
                    rule: index,
                    priority: rule.priority,
                    outcome: outcome,
                    responses: responses,
                    contact: Enum.any?(rule.readings, &contact_reading?/1)
                  }
                  | acc
                ]}}
          end
        end
      end)

    {%{s | rules: rules, memos: memos}, Enum.reverse(triggered)}
  end

  defp watched_memo_rules(rules) do
    for rule <- rules,
        %{kind: :memo, rule: r} <- rule.readings,
        into: MapSet.new(),
        do: r
  end

  defp consumed(rule, observed), do: %{rule | readings: Enum.map(observed, & &1.consumed)}

  @doc """
  第 `index` 条规则在结果 `outcome` 下要执行的响应（与 `evaluate_rules/4` 触发项的 `responses` 同一规则）。World 的触发
  预算把超额的触发推迟到之后的拍（设计 §5.4），推迟项只记规则下标与结果，执行时由这里取回响应，不另存字形。
  """
  @spec trigger_responses(t(), non_neg_integer(), :met | :unmet | :undecidable) :: [Glyph.t()]
  def trigger_responses(%__MODULE__{rules: rules}, index, outcome),
    do: responses(Enum.at(rules, index), outcome)

  defp responses(rule, :met), do: rule.responses
  defp responses(%{backup: outcome, backup_response: response}, outcome), do: [response]
  defp responses(_rule, _outcome), do: []

  # 一个读数在本拍的观察：`pending` 为不消费时的新状态（吸收本拍新事件），`consumed` 为被未丢失的求值消费后的状态，
  # `dirty` 为本拍是否需要求值，`holds` 为条件是否成立。
  defp observe(
         %{kind: :contact} = reading,
         _s,
         %{contact: contact, contact_hit: contact_hit},
         _tick,
         _rt
       ) do
    pending = reading.pending or contact or contact_hit

    %{
      pending: %{reading | pending: pending},
      consumed: %{reading | pending: false},
      dirty: pending,
      holds: pending
    }
  end

  defp observe(%{kind: :timer, due_tick: due} = reading, _s, _obs, tick, _rt) do
    due? = tick >= due

    %{
      pending: reading,
      consumed: %{reading | done: due?},
      dirty: due? and not reading.done,
      holds: due?
    }
  end

  defp observe(%{kind: :timer_from, from: r, ticks: dt, done: done} = reading, s, _obs, tick, _rt) do
    case Map.get(s.memos, r) do
      nil ->
        %{pending: reading, consumed: reading, dirty: false, holds: false}

      latched ->
        due? = tick >= latched + dt

        %{
          pending: reading,
          consumed: %{reading | done: due?},
          dirty: due? and not done,
          holds: due?
        }
    end
  end

  defp observe(%{kind: :memo, rule: r, last_holds: last} = reading, s, _obs, _tick, _rt) do
    holds = Map.has_key?(s.memos, r)

    %{
      pending: reading,
      consumed: %{reading | last_holds: holds},
      dirty: last == nil or holds != last,
      holds: holds
    }
  end

  defp observe(%{kind: :load} = reading, s, _obs, _tick, rt) do
    value = if reading.quantity == :load, do: load_ratio(s), else: coherence(s, rt)
    q = floor(value * @load_steps)
    holds = holds?(reading, q)

    %{
      pending: reading,
      consumed: %{reading | last_q: q},
      dirty: reading.last_q == nil or holds?(reading, reading.last_q) != holds,
      holds: holds
    }
  end

  # 通用端口读数（目录 v6 `cond.read`）：接触触发信号沿用待决语义；数值信号按算子判成立与脏标记。
  defp observe(
         %{kind: :signal, signal: "thermal.contact"} = reading,
         _s,
         %{contact: contact},
         _tick,
         _rt
       ) do
    pending = reading.pending or contact

    %{
      pending: %{reading | pending: pending},
      consumed: %{reading | pending: false},
      dirty: pending,
      holds: pending
    }
  end

  defp observe(
         %{kind: :signal, signal: "contact.hit"} = reading,
         _s,
         %{contact_hit: contact_hit},
         _tick,
         _rt
       ) do
    pending = reading.pending or contact_hit

    %{
      pending: %{reading | pending: pending},
      consumed: %{reading | pending: false},
      dirty: pending,
      holds: pending
    }
  end

  defp observe(
         %{kind: :signal, signal: "appearance.illuminance"} = r,
         %{illuminance_bp: nil},
         _,
         _,
         _
       ) do
    # 关阀期间无样本，重新开启时先建立边沿基线。
    reset = %{r | last_holds: nil}
    %{pending: reset, consumed: reset, dirty: r.last_holds != nil, holds: :unknown}
  end

  # 未采样的事件保留上次比较结果，不能构造零温或零压力边沿。
  defp observe(
         %{kind: :signal, signal: "env.temperature"} = reading,
         _s,
         %{env_temperature_dk: :absent},
         _tick,
         _rt
       ) do
    %{pending: reading, consumed: reading, dirty: false, holds: false}
  end

  defp observe(
         %{kind: :signal, signal: "contact.pressure"} = reading,
         _s,
         %{contact_pressure: :absent},
         _tick,
         _rt
       ) do
    %{pending: reading, consumed: reading, dirty: false, holds: false}
  end

  defp observe(%{kind: :signal} = reading, s, obs, _tick, rt) do
    val = read_signal(reading.signal, s, obs, rt)

    case reading.op do
      :rise ->
        above = val > reading.threshold
        holds = reading.last_holds == false and above

        %{
          pending: reading,
          consumed: %{reading | last_holds: above},
          dirty: reading.last_holds == nil or above != reading.last_holds,
          holds: holds
        }

      :fall ->
        below = val < reading.threshold
        holds = reading.last_holds == false and below

        %{
          pending: reading,
          consumed: %{reading | last_holds: below},
          dirty: reading.last_holds == nil or below != reading.last_holds,
          holds: holds
        }

      op ->
        holds = compare_signal(op, val, reading.threshold)

        %{
          pending: reading,
          consumed: %{reading | last_holds: holds},
          dirty: reading.last_holds == nil or holds != reading.last_holds,
          holds: holds
        }
    end
  end

  defp contact_reading?(%{kind: :contact}), do: true
  defp contact_reading?(%{kind: :signal, signal: "thermal.contact"}), do: true
  defp contact_reading?(%{kind: :signal, signal: "contact.hit"}), do: true
  defp contact_reading?(_), do: false

  defp read_signal("env.temperature", _, obs, _), do: obs.env_temperature_dk
  defp read_signal("appearance.illuminance", s, _, _), do: s.illuminance_bp
  defp read_signal("fold.state", s, _, _), do: if(folded?(s), do: 1, else: 0)
  defp read_signal("load.ratio", s, _obs, _rt), do: round(load_ratio(s) * @basis_points)

  defp read_signal("coherence.ratio", s, _obs, rt),
    do: round(max(0.0, coherence(s, rt)) * @basis_points)

  defp read_signal("glow.power", s, _obs, _rt), do: emission_w(s)

  defp read_signal("rate.k", s, _obs, _rt) do
    case Enum.sort(s.rate_mods) do
      [{_block, bp} | _] -> bp
      [] -> @basis_points
    end
  end

  defp read_signal("contact.pressure", _s, obs, _rt), do: Map.get(obs, :contact_pressure, 0)
  defp read_signal("hinge.angle", s, obs, _rt), do: round(hinge_angle_cdeg(s, obs.now_us))
  defp read_signal("thermal.heat_in", _s, obs, _rt), do: min(65_535, Map.get(obs, :heat_in_w, 0))

  defp read_signal("thermal.heat_out", _s, obs, _rt),
    do: min(65_535, Map.get(obs, :heat_out_w, 0))

  defp read_signal("vent.remaining", %__MODULE__{vent: %{remaining: rem}}, _obs, _rt), do: rem
  defp read_signal("vent.remaining", _s, _obs, _rt), do: 0
  defp read_signal("receive.input_power", _, obs, _), do: min(65_535, obs.input_power_w)
  defp read_signal("anima.absorbed_power", _, obs, _), do: min(65_535, obs.absorbed_power_w)
  defp read_signal("harvest.power", _s, obs, _rt), do: min(65_535, Map.get(obs, :harvest_w, 0))

  defp compare_signal(:gt, val, threshold), do: val > threshold
  defp compare_signal(:lt, val, threshold), do: val < threshold
  defp compare_signal(:eq, val, threshold), do: val == threshold
  defp compare_signal(:trigger, val, threshold), do: val > threshold

  defp holds?(%{dir: :above, threshold: threshold}, q), do: q / @load_steps > threshold
  defp holds?(%{dir: :below, threshold: threshold}, q), do: q / @load_steps < threshold

  defp reading_lost?(%__MODULE__{debt_micro: 0}, _tick, _rt), do: false

  defp reading_lost?(s, tick, rt),
    do: unit_draw(s.id, tick) < min(rt.dropout_max, s.debt_micro / @micro / rt.dropout_debt_scale)

  # 设计 §5.8（v2.7 R8）规定的计数器式伪随机（对照 Salmon et al., SC 2011）：SplitMix64 终混函数 mix64
  # （Steele, Lea & Flood, OOPSLA 2014，即 Java SplittableRandom 的 mix64）依次吸收 seq、n、tick：
  # h = mix64(mix64(mix64(seq) xor n) xor tick)，u = (h >> 11) / 2^53 ∈ [0, 1)。纯整数运算，跨平台逐位一致。
  @mask64 0xFFFF_FFFF_FFFF_FFFF
  defp unit_draw({seq, n}, tick) do
    h = seq |> mix64() |> Bitwise.bxor(n) |> mix64() |> Bitwise.bxor(tick) |> mix64()
    Bitwise.bsr(h, 11) / 9_007_199_254_740_992
  end

  defp mix64(z) do
    z = Bitwise.band(z + 0x9E37_79B9_7F4A_7C15, @mask64)
    z = Bitwise.band(Bitwise.bxor(z, Bitwise.bsr(z, 30)) * 0xBF58_476D_1CE4_E5B9, @mask64)
    z = Bitwise.band(Bitwise.bxor(z, Bitwise.bsr(z, 27)) * 0x94D0_49BB_1331_11EB, @mask64)
    Bitwise.bxor(z, Bitwise.bsr(z, 31))
  end

  # ---------------------------------------------------------------------------
  # 派生量
  # ---------------------------------------------------------------------------

  @doc "热内核看到的端口温度 T_port = T_ref + E_th / C_th（§5.2）；无热耦合时为 `nil`。"
  @spec port_temperature(t()) :: float() | nil
  def port_temperature(%__MODULE__{c_th_j_per_k: nil}), do: nil
  def port_temperature(%__MODULE__{} = s), do: s.t_ref_k + s.e_th_mj / 1000 / s.c_th_j_per_k

  @doc "读取终止热释放请求记录的端口温度（无请求时回退结构当前端口温度，供 `wire/1` 与 `World.Structures.end_wave/6` 共用）。"
  def terminal_port_temperature(%__MODULE__{} = s, requests) do
    Enum.find_value(requests, port_temperature(s), fn
      {:release_thermal, _mj, port} -> port / 1
      _ -> nil
    end)
  end

  @doc "结构当前相干度 C = 1 − c_d·debt（§4.3），供速率耦合等运行期读取。"
  @spec coherence_value(t(), Catalog.t()) :: float()
  def coherence_value(%__MODULE__{} = s, %Catalog{runtime: rt}), do: coherence(s, rt)

  # ---------------------------------------------------------------------------
  # 线上状态量（切片 4a；决策稿 `2026-11-26-p1-closure-slices4-8.md` §3.1、§3.3）
  # ---------------------------------------------------------------------------

  @typedoc """
  结构记录 v2 与状态增量中由本模块拥有的动态字段（编码见 `MmoContracts.Voxel.Codec.encode_structures/1`）：

  - `load` = round(x·255)、`coherence` = round(clamp(C, 0, 1)·255)，u8；
  - `status`：本模块能判定的状态位名字（`:overline` 越线 x > x*、`:feeding` 本拍有供能），按线上位序；
    `:flying`、`:asleep` 由 World 判定后追加，`:folded` 包括展开过渡，`:vent_damaged` 由泄放次数派生；
  - `failed_segments`：P1 恒为 0；
  - `temperature_k`：端口温度 T_port（无〈热〉为 0.0）；`glow_w`：本拍实际发出的光功率（W）；`glow_color`：RGB444，0 为默认暖光。

  形状、尺寸、质量、耦合、锚、`ends_on_contact` 与运动字段由程序与 World 的物理体给出，不在这里。
  """
  @type wire_fields :: %{
          load: 0..255,
          coherence: 0..255,
          status: [:overline | :feeding],
          failed_segments: 0,
          temperature_k: float(),
          glow_color: 0..4095,
          glow_w: float()
        }

  @doc """
  把结构量化为线上动态字段（`t:wire_fields/0`）。参数是结构与产生它的那次计算的伴随值：

  - `{结构, 报价}`：刚由 `new/4` 出生、尚未步进。装载取出生储能，相干为 1（无欠账），越线按报价的 x₀ > x*，
    发光取〈辉〉标称功率，无供能。
  - `{结构, outputs}`：`step/4` 的返回值。装载、x*、相干取本拍 `metrics`（终止拍也是终止判定那一刻的值，
    不是清空后的 0）；发光 = 本拍 `light_mj` ÷ 拍长；供能中 = 本拍链上有功率；温度取步后 T_port，终止拍取终止
    释放请求里的端口温度。

  `respond/3`、`settle_kinetic/1` 的 outputs 没有 `metrics`，不匹配任何子句（显式失败）：它们与同拍的步进一起由
  World 结算，记录取同拍 `step/4` 的结果。
  """
  @spec wire({t(), map()}) :: wire_fields()
  def wire(
        {%__MODULE__{status: :running, born_tick: tick, last_tick: tick} = s,
         %{x0: x0, x_star: x_star}}
      ) do
    %{
      load: unit_byte(load_ratio(s)),
      coherence: unit_byte(coherence_without_debt(s)),
      status: fold_flag(s, if(x0 > x_star, do: [:overline], else: [])),
      failed_segments: s.failed_segments,
      temperature_k: wire_temperature(s, port_temperature(s)),
      glow_color: s.glow_color,
      glow_w: emission_w(s) / 1
    }
  end

  def wire(
        {%__MODULE__{} = s,
         %{
           metrics: %{load: x, steady_load: x_star, coherence: coherence},
           ledger: %{in: %{feed_mj: feed_mj}, out: %{light_mj: light_mj} = out},
           requests: requests
         }}
      ) do
    # 终止拍的储能池已清空，端口温度取终止释放请求里记下的值（终止前一刻）。
    port = terminal_port_temperature(s, requests)

    x = if s.status == :running, do: load_ratio(s), else: x

    # 从末位往前构造，保持线上状态顺序。
    status = if match?(%{remaining: 0}, s.vent), do: [:vent_damaged], else: []

    status =
      if feed_mj > Map.get(out, :feed_rejected_mj, 0), do: [:feeding | status], else: status

    status = if x > x_star, do: [:overline | status], else: status

    %{
      load: unit_byte(x),
      coherence: unit_byte(coherence),
      status: fold_flag(s, status),
      failed_segments: s.failed_segments,
      temperature_k: wire_temperature(s, port),
      # 运行中结构本拍必然已全额支付发光（未付全必触发 E_op < E_min 衰竭终止），
      # 取拍末有效功率，立即反映调亮、熄灭和折叠状态变化。
      glow_color: s.glow_color,
      glow_w: if(s.status == :running, do: emission_w(s) / 1, else: light_mj / @tick_ms)
    }
  end

  @doc "投射物接触/受击后按最新结构状态刷新线上动态字段（相干度、失效分段、装载与发光），供即时推送 `structure_states`。"
  @spec refresh_wire(t(), map(), Catalog.t()) :: wire_fields()
  def refresh_wire(%__MODULE__{} = s, wire, %Catalog{runtime: rt}) do
    %{
      wire
      | status: fold_flag(s, wire.status),
        temperature_k:
          if(s.status == :running,
            do: wire_temperature(s, port_temperature(s)),
            else: wire.temperature_k
          ),
        load: if(s.status == :running, do: unit_byte(load_ratio(s)), else: wire.load),
        coherence: unit_byte(coherence(s, rt)),
        failed_segments: s.failed_segments,
        glow_color: s.glow_color,
        glow_w: if(s.status == :running, do: emission_w(s) / 1, else: wire.glow_w)
    }
  end

  defp fold_flag(s, flags) do
    flags = flags -- [:folded]
    if folded?(s), do: [:folded | flags], else: flags
  end

  # 出生时没有欠账：C = 1 − c_d·0 = 1，与目录 c_d 无关。
  defp coherence_without_debt(%__MODULE__{debt_micro: 0}), do: 1.0

  # [0, 1] 上的量 → u8：round(max(v, 0)·255)。相干 C ≤ 1 由定义保证、可因欠账为负，故只截下沿；装载 x ≤ 1 是结构
  # 不变量（热内核限流，决策稿 Q4-1），这里不截上沿，越界时由编码端按字段宽度显式失败。
  defp unit_byte(v), do: round(max(v, 0.0) * 255)

  # 无〈热〉（C_th 为 nil）的结构线上温度为 0。
  defp wire_temperature(%{fold_state: phase}, _) when phase != :unfolded, do: 0.0
  defp wire_temperature(%__MODULE__{c_th_j_per_k: nil}, _port), do: 0.0
  defp wire_temperature(_s, port), do: port / 1

  # 总装载 E = E_op + |E_th|（mJ）与装载比 x = E / E_cap（§4.3、§5.2）。
  @doc "运行装载为操作能量加热能绝对值（mJ）。"
  def load_mj(s), do: s.e_op_mj + abs(s.e_th_mj)

  @doc "结构当前装载比 x = (E_op + |E_th|) / E_cap（§4.3、§5.2）。"
  @spec load_ratio(t()) :: float()
  def load_ratio(s), do: load_mj(s) / capacity_mj(s)

  # 相干度 C = 1 − c_d·debt（§4.3）。
  defp coherence(s, rt), do: 1 - rt.coherence_loss_per_debt * s.debt_micro / @micro

  defp decode_duration_s(mode, catalog),
    do: elem(catalog.infowave.decode_duration_s, mode_index(mode))

  defp mode_index("standard"), do: 0
  defp mode_index("compact"), do: 1

  @doc "抵达瞬间按实际装载、相干及修复余量冻结解码计划，时长向上取整到微秒。"
  def decode_plan(s, inputs, launch_load_mj, start_us, catalog) do
    mode = inputs.compactness
    q = load_mj(s) / launch_load_mj
    coh = coherence(s, catalog.runtime)

    env =
      wave_environment(inputs, catalog) +
        Enum.sum(for field <- Map.get(inputs, :fields, []), do: field.env)

    rate = disruption_rate(s, load_ratio(s), env, catalog)
    h = min(1.0, repair_cap(s, 0, catalog) / rate)

    if q > 0 and coh > 0 and h > 0 do
      dt = decode_duration_s(mode, catalog) / (q * coh * :math.sqrt(h))
      n = ceil(dt * 1.0e6)
      rad = elem(catalog.infowave.decode_rad, mode_index(mode))
      a = catalog.construction.eta_j_s_per_rad2 * rad * rad
      b = maintenance_power_w(s.units * s.precision, s.volume_m3, load_mj(s), catalog)

      {:ok,
       %{
         decode_start_us: start_us,
         decode_sampled_us: start_us,
         decode_end_us: start_us + n,
         decode_cost_mj: round(1000 * (a / dt + b * dt))
       }}
    else
      {:error, :cannot_decode}
    end
  end

  defp wave_environment(inputs, catalog),
    do:
      environment(
        inputs.temperature_k,
        Map.get(inputs, :neighbors, []),
        inputs.medium == :solid,
        catalog
      )

  @doc "未显现的单包只支付紧凑维持、修复与介质传播。时长为秒，路程为米。"
  def step_transmit(s, inputs, dt, ds, catalog) when dt > 0 and ds >= 0 do
    wave = catalog.infowave

    alpha =
      case inputs.medium do
        :air -> wave.air_atten_per_m
        :liquid -> wave.liquid_atten_per_m
        :solid -> wave.solid_atten_per_m
      end

    factor = compact_factor(inputs.compactness, catalog)

    wave_step(s, inputs, dt, factor, catalog, fn elapsed ->
      {round(load_mj(s) * (1 - :math.exp(-alpha * ds * (elapsed / dt)))), 0}
    end)
  end

  defp compact_factor(mode, catalog),
    do: elem(catalog.infowave.compact_run_factor, mode_index(mode))

  @doc "邻域使用拍首运行功率，只在传输飞行时按紧凑度折算。"
  def neighbor_leak_w(s, body, catalog) do
    factor =
      case body do
        %{infowave: %{mode: mode}, flight: flight} when flight != nil ->
          compact_factor(mode, catalog)

        _ ->
          1.0
      end

    factor * running_loss_w(s, load_mj(s), catalog)
  end

  @doc "计划内截至给定时刻的累计应付额，按整数微秒四舍五入。"
  def decode_due_mj(wave, at) do
    n = wave.decode_end_us - wave.decode_start_us
    div(wave.decode_cost_mj * (at - wave.decode_start_us) + div(n, 2), n)
  end

  @doc "将有权场裁到本次采样，按时间返回 {段长秒数, 叠加强度, 段末秒数}，供解码调度与各前缀共用。"
  def field_segments(fields, dt), do: pieces(intervals(fields, dt), dt)

  @doc "按累计应付额之差分摊构型费，首次终止后不再偿债或收费。"
  def step_decode_interval(s, inputs, wave, until_us, catalog) do
    start = wave.decode_sampled_us
    before = decode_due_mj(wave, start)
    dt = (until_us - start) / 1.0e6

    {final, out} =
      wave_step(s, inputs, dt, 0.0, catalog, fn elapsed ->
        {0, decode_due_mj(wave, start + round(elapsed * 1.0e6)) - before}
      end)

    if until_us == wave.decode_end_us and final.status == :running do
      elapsed = final.last_tick - final.born_tick

      rules =
        for rule <- final.rules do
          readings =
            Enum.map(rule.readings, fn
              %{kind: :timer} = timer -> %{timer | due_tick: timer.due_tick + elapsed}
              reading -> reading
            end)

          %{rule | readings: readings}
        end

      {%{final | born_tick: final.last_tick, rules: rules}, out}
    else
      {final, out}
    end
  end

  # 同一区间沿用起始装载和修复能力。每个场边界只结算累计前缀，首次终止冻结该前缀的账。
  defp wave_step(s, inputs, dt, factor, catalog, charges) do
    rt = catalog.runtime
    env = wave_environment(inputs, catalog)

    segments =
      Map.get_lazy(inputs, :field_segments, fn ->
        field_segments(Map.get(inputs, :fields, []), dt)
      end)

    {initial, advance} = line(s, load_ratio(s), env, 0, catalog)
    power = factor * running_loss_w(s, load_mj(s), catalog)

    {next, prop, upkeep, paid, elapsed, effective, cap} =
      Enum.reduce_while(segments, {initial, 0.0}, fn {t, extra, elapsed} = part, {acc, dose} ->
        line = advance.(part, acc)
        dose = dose + t * extra
        {prop, decode} = charges.(elapsed)
        {prop_op, prop_th} = split_prop_charge(s, prop)
        prop_total = prop_op + prop_th
        cost = round((power * elapsed + line.repair_j + line.overline_j + line.repay_j) * 1000)
        upkeep = min(s.e_op_mj - prop_op, cost)
        paid = min(s.e_op_mj - prop_op - upkeep, decode)
        debt = round(line.debt * @micro)

        next = %{
          s
          | e_op_mj: s.e_op_mj - prop_op - upkeep - paid,
            e_th_mj: s.e_th_mj - prop_th,
            debt_micro: debt,
            debt_int_micro: min(debt, round(line.debt_int * @micro))
        }

        if elapsed >= dt or coherence(next, rt) < rt.coherence_min or next.e_op_mj < next.e_min_mj do
          {:halt, {next, prop_total, upkeep, paid, elapsed, env + dose / elapsed, line.repair_cap}}
        else
          {:cont, {line, dose}}
        end
      end)

    {heat, rad} = split(paid, rt.leak_heat_fraction)
    {leak, radiation} = split(upkeep, rt.leak_heat_fraction)
    requests = deposit(leak, :leak) ++ deposit(heat, :decode)

    out = %{
      prop_radiation_mj: prop,
      decode_heat_mj: heat,
      decode_radiation_mj: rad,
      leak_heat_mj: leak,
      leak_radiation_mj: radiation
    }

    x_star = steady_load_at_cap(next, effective, cap, rt)
    x = load_ratio(next)
    metrics = %{load: x, steady_load: x_star, coherence: coherence(next, rt), elapsed_s: elapsed}

    {final, requests, out, events} =
      case termination(next, x, x_star, rt) do
        nil ->
          {next, requests, out, []}

        reason ->
          {ended, release, released, event} = terminate(next, reason, rt)
          {ended, requests ++ release, add_out(out, released), [event]}
      end

    {final,
     %{
       requests: requests,
       events: events,
       triggered: [],
       metrics: metrics,
       ledger: ledger(stored_mj(s), final, %{}, out)
     }}
  end

  # 高温结构（e_th_mj > 0）的总装载同时包含操作能与正热焓，按二者占比同步承担传输传播衰减，
  # 避免把整份热焓衰减转嫁到 e_op_mj 而导致高能热结构在百米内空中耗尽；无热或冷阱结构（e_th_mj <= 0）
  # 仍只从 e_op_mj 扣除以保持负热焓账目闭合。
  defp split_prop_charge(_s, 0), do: {0, 0}

  defp split_prop_charge(%{e_op_mj: op, e_th_mj: th}, prop) when th > 0 do
    total = op + th
    clamped = min(prop, total)
    prop_th = div(clamped * th + div(total, 2), total)
    {clamped - prop_th, prop_th}
  end

  defp split_prop_charge(%{e_op_mj: op}, prop), do: {min(prop, op), 0}

  defp stored_mj(s), do: s.e_op_mj + s.e_th_mj + s.kinetic_mj + s.pending_leak_mj

  defp add_out(a, b) when map_size(b) == 0, do: a
  defp add_out(a, b), do: Map.merge(a, b, fn _key, x, y -> x + y end)

  @empty_out Map.from_keys(@out_keys, 0)

  defp ledger(before, s, inflow, outflow) do
    %{
      stored_before_mj: before,
      stored_after_mj: stored_mj(s),
      in: Map.merge(%{heat_mj: 0, feed_mj: 0, harvest_extract_mj: 0, gravity_work_mj: 0}, inflow),
      out: Map.merge(@empty_out, outflow),
      heat_rounding_mj: 0.0
    }
  end
end
