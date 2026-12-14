# 魔法 v3 P2 核心端口与规则原语实施决策稿（2026-12-06）

> **分类**：全局系统功能（魔法目录 v6、纯值运行时、`VoxelRegion.World` 物理接入与 `Voxim` 客户端目录同步）。
> **状态**：P2-A/B 已闭环，P2-C/D 服务端已闭环（待客户端同步）。Hello 65、IR v2 帧结构不变，P2-D 在 P2-C 的 32 符号、29 预设基线上增量发布。
> **上游真相源**：
> - 接口与端口规范：[`TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md`](../../../../TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md)
> - 构型与热力学账目正典：[`TheWorldBook/docs/2026-11-19-glyph-composition-game-design.md`](../../../../TheWorldBook/docs/2026-11-19-glyph-composition-game-design.md)（含 §5.2、§5.3.1、§5.5、§14 Q8）
> - 前置 v3 决策稿：[`2026-11-28-magic-v3-p2-decision.md`](2026-11-28-magic-v3-p2-decision.md)
> - 测试设计唯一正文：[`../../../../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)

---

## 1. P2 四片正交拆分路线（短平快、逐片闭合）

| 切片 | 范围与交付 | 协议影响 | 状态 |
|---|---|---|---|
| **P2-A** | **热力学冷端口 + 热流读数 + 定向泄放 + 温差取能**：解除 Q8 制冷守卫（`W_cold` 最小功 + 脚下排热 + 冷 `T_lo` 限流 + 负热份额终止吸热）、`thermal.heat_in` / `thermal.heat_out` 读数、〈泄〉`geo.vent`（下标 3、`E_cap/F_cap -15%`、3 次定向泄放、旋钮 `vent.discharge_to`、信号 `vent.remaining`、状态位 `:vent_damaged`）、〈汲〉`cpl.harvest`（下标 24、卡诺效率取能 `≤ 0.8·P_run·Δt`、信号 `harvest.power`、旋钮 `harvest.enabled`） | 零线协议结构变更（沿用 IR v2 + 目录 v6） | **已闭环** |
| **P2-B** | **规则高阶原语 + 再次施法**：`cond.memo`（43，记住状态）、`resp.split`（45，拆分）、`resp.backup`（53，兜底）、`act.adjust`（1，远程调节：复用 `knobs[]` + 主动消散 + 重建泄压口） | 零线协议结构变更（沿用 IR v2 + 0x82 射线锁定） | **已闭环** |
| **P2-C** | **供能链、防篡改密钥与灵炁吸收盾**：〈纳〉`cpl.receive`（21）、〈印〉`cpl.key`（22）、〈链〉`feed.chain`（28）、〈灵〉`cpl.anima`（20：`absorb`/`disrupt` 模式、签名采样与跨结构灌能/截流） | 复用 IR v2（目录启用 `entry` / `seals`） | **服务端已闭环（待客户端同步）** |
| **P2-D** | **光学外观感知与折叠**：〈貌〉`cpl.appearance`（17：`appearance.illuminance` / `appearance.enabled`）、〈折〉`move.fold`（32：`fold.state` 信号与旋钮） | 复用 IR v2，启用既有 `:folded` | **服务端已闭环（待客户端同步）** |

---

## 2. Q8 制冷前置审计：热电石卡诺效率证明（2026-12-06 闭环）

`2026-11-19-glyph-composition-game-design.md` §5.2 / §14 Q8 / §15 要求在开放冷端口前核实 `apps/voxel_region/lib/voxel_region/circuit.ex` 中热电石（Seebeck 效应）的效率是否超过卡诺效率。

基于 `circuit.ex`（L12–15、L228–274）实查结论：
1. 接触边 $a \to b$ 界面温度 $T_i = \frac{g_a T_a + g_b T_b}{g_a + g_b} \in [\min(T_a, T_b), \max(T_a, T_b)]$；
2. 塞贝克电动势升 $\varepsilon_{ab} = -[S_a(T_i - T_a) + S_b(T_b - T_i)]$；
3. 结上佩尔捷吸热率 $\dot{Q}_{\text{Peltier}, ab} = (S_b - S_a) T_i \cdot i$，满足 Kelvin 第二关系 $\Pi = S \cdot T$；
4. 按 KCL 节点格心项 $S_a T_a \sum i = 0$ 恒消去，全网严格满足 $\sum \varepsilon_{ab} i_{ab} = \sum (S_b - S_a) T_i i_{ab}$；
5. 对任意热端温度 $T_H > T_C > 0$ 的闭合回路，热端结吸热 $\dot{Q}_H = S T_H i$、冷端结放热 $\dot{Q}_C = S T_C i$，最大理想电功率 $P_{\text{te}} = \dot{Q}_H - \dot{Q}_C = S(T_H - T_C)i$，故热电转换效率：
   $$\eta_{\text{max}} = \frac{P_{\text{te}}}{\dot{Q}_H} = 1 - \frac{T_C}{T_H} = \eta_{\text{Carnot}}$$
   计入支路焦耳热 $i^2 R > 0$ 与热传导漏热 $\dot{Q}_{\text{cond}} > 0$ 后，实际发电效率严格小于卡诺效率；
6. **边界守卫**：冷端口温度下限锁死在 $T_{\text{floor}} = 100\text{ K}$（与目录 `cpl.thermal.t0_dk.min = 1000` 一致），保证 $T_C > 0$ 永不出现非物理零温或负温。

**结论**：Q8 开放制冷的两条前提（P1 热份额闭账 + 热电石效率 $\le \eta_{\text{Carnot}}$）已全部满足。

---

## 3. P2-A 详细契约与不变量

```mermaid
flowchart LR
  Cast["World.Casting<br/>建构扣费 + W_cold 排热至脚下"] --> Str["Magic.Structure<br/>纯值步进（热份额 / 汲取 / 泄放 / 热流信号）"]
  Str -->|t_lo/t_hi/Φ_cap| Kernel["World.Thermal / voxim_thermal NIF<br/>对称守恒传热"]
  Kernel -->|net_heat_j| Str
  Str -->|harvest_exhaust / vent_discharge / release_thermal| WS["World.Structures<br/>定向泄放 / 负热份额吸热 / 热账闭合"]
```

### 3.1 Q8 冷端口制冷（`cpl.thermal`，下标 15）
1. **解除 T14 `ambient_floor` 拒单**：`cpl.thermal` 的 `numeric_checks` 移除 `"ambient_floor"`（保留 `"capacity"` 与 `"thermal_step"`，同时保留 `Cost` 对旧 v5/旧 v6 声明 `ambient_floor` 目录的兼容执行）。
2. **最小功计价（㶲公式，[Çengel & Boles *Thermodynamics*]）**：
   - 当 $T_0 < T_{\text{ref}}$ 时：
     - $E_{\text{th0}} = C_{\text{th}} \cdot (T_0 - T_{\text{ref}}) < 0$（整数 mJ，与热端口同公式）；
     - 最小制冷功 $W_{\text{cold}} = \lceil C_{\text{th}} \cdot [T_{\text{ref}} \ln(T_{\text{ref}}/T_0) - (T_{\text{ref}} - T_0)] \cdot 1000 \rceil$（整数 mJ，向上取整防浮点下偏刷能）；
     - 物理能量池 `physical["cpl.thermal"] = W_cold`（不再是 `0`）；
     - `cold_reject_mj = abs(E_th0) + W_cold`：施法建成时作为有限热源排入施法者脚下格（`Thermal.deposit_heat` + `:cast_cold_reject_j`），满足精确零和：
       $$\text{施法者 } (-W_{\text{cold}}) + \text{环境 } (+|E_{\text{th0}}| + W_{\text{cold}}) + \text{结构 } (E_{\text{th0}}) = 0$$
3. **热内核限流下界（§5.3.1）**：
   - 热端口（出生 `e_th0_mj >= 0`）：`t_lo = T_ref`；
   - 冷端口（出生 `e_th0_mj < 0`）：`t_lo = max(100.0, T_ref - (E_cap - E_op) / C_th)`。
4. **终止释放负热份额（`E_th < 0`）**：
   - 从目标接触格（或大尺度多格集合）吸热，每格最多降温到 `max(100.0, port_temperature)`：
     $$\text{cap} = \max\bigl(0, \lfloor C_{\text{cell}} \cdot (T_{\text{cell}} - T_{\text{limit}}) \cdot 1000 \rfloor\bigr)$$
   - `World.Thermal.extract_heat/3`（与 `deposit_heat/3` 对称，记录负功率有限吸热源，或直接以有界冷却项入热源并保证核内温不低于 `100 K`）从接触格扣热；未吸完的冷份额余量计入热账（`:magic_release_radiation_j` 为负项），热账闭差恒为 0。

### 3.2 热流读数信号（`cond.read`）
- 为避免 `lin16`（无符号 `0..65535`）引入偏置编码泄漏至玩家 UI（遵守 `Voxim/Docs/UI/Units-and-Dimensions.md`），在 `signals[]` 追加两个正交无符号信号（均 `provider_tags: ["coupling:thermal"]`、`reading_source: "external"`、`unit: "W"`、`units: 1`、`precision: 0.1`、`ops: ["gt", "lt", "rise", "fall"]`）：
  - `code 8`：`thermal.heat_in`（结构本拍净吸热功率 $\max(0, \text{round}(\text{net\_heat\_j} / \Delta t))$，`0..65535 W`）
  - `code 9`：`thermal.heat_out`（结构本拍净放热功率 $\max(0, \text{round}(-\text{net\_heat\_j} / \Delta t))$，`0..65535 W`）

### 3.3 定向泄放口（〈泄〉`geo.vent`，下标 3）
- **目录定义**：`section: "shape"`、`max_per_group: 1`、`units: 1`、`precision: 0`、`provides: ["capability:vent"]`；
  - 槽 0：`dir`（`enum8`：`0=up(+Y), 1=down(-Y), 2=north(-Z), 3=south(+Z), 4=east(+X), 5=west(-X)`）。
- **代价不变量（§4.4 / §14 表 #29）**：写〈泄〉使 `e_cap_mj` 乘 `0.85`（`-15%`），`cpl.contact` 承载 `f_cap` 同乘 `0.85`（`-15%`）；初始 `vent_uses = 3`。
- **端口**：
  - 信号 `code 10`：`vent.remaining`（`u8`/`lin16` `0..3`，`self`，`provider_tags: ["capability:vent"]`，`ops: ["gt", "lt", "eq"]`）；
  - 旋钮 `code 5`：`vent.discharge_to`（`lin16` `bp` `0..9500`，`provider_tags: ["capability:vent"]`，`cooldown_cs: 200`，`adjust_dissipation_j: 500`，`callable_by: ["rule", "caster_adjust"]`）。
- **泄放语义（§5.5）**：
  - **自动过载泄放**（步进第 9 步）：有〈泄〉且 `vent_uses > 0`，当 `x >= 0.95` 或 `debt >= 0.4` 时自动触发，目标装载 `target_x = clamp(0.9 * x*, 0.0, x)`；
  - **规则主动泄放**：`resp.adjust(vent.discharge_to, target_bp)` 触发，要求 `vent_uses > 0`，先按常规付 `adjust_dissipation_j`；
  - **能量卸荷顺序**：优先卸掉热份额 `|E_th|`（趋向 0，沿泄放方向按端口温度上限结算），仍高于目标装载时再卸 `E_op`（不低于 `E_min`，按 `release_split` 沿泄放方向沉积热与辐射）；`vent_uses` 减 1，降至 0 时线状态置 `:vent_damaged`（位 3）；
  - **落点**：`World.Structures` 沿 `dir` 取结构外紧邻可写热节点宏格作为泄放目标（越过保护区边界或落入空气时进入辐射账，不违背保护区隔离）。

### 3.4 温差取能（〈汲〉`cpl.harvest`，下标 24）
- **目录定义**：`section: "quality"`、`max_per_group: 1`、`units: 1`、`precision: 0.1`、`requires_all: ["coupling:thermal"]`、`provides: ["coupling:harvest"]`、`params: []`。
- **端口**：
  - 信号 `code 11`：`harvest.power`（`lin16` `0..65535 W`，`self`，`provider_tags: ["coupling:harvest"]`，`ops: ["gt", "lt", "eq"]`）；
  - 旋钮 `code 6`：`harvest.enabled`（`bool` `0..1`，`provider_tags: ["coupling:harvest"]`，`cooldown_cs: 200`，`adjust_dissipation_j: 500`，`callable_by: ["rule", "caster_adjust"]`）。
- **热机物理与严格守恒（步进第 4 步）**：
  - 仅在 `harvest_enabled == true` 且存在温差（$|T_{\text{port}} - T_{\text{env}}| > 0.01\text{ K}$）时运行；
  - $T_{\text{low}} = \min(T_{\text{port}}, T_{\text{env}})$，$T_{\text{high}} = \max(T_{\text{port}}, T_{\text{env}})$，$\eta = 1 - T_{\text{low}} / T_{\text{high}}$；
  - 单拍转入 `E_op` 上限：$\Delta E_{\text{max}} = \lfloor 0.8 \cdot P_{\text{run}}(E) \cdot \Delta t \cdot 1000 \rfloor$，且受热源可用热能与剩余容量约束：
    - **热端口（$T_{\text{port}} > T_{\text{env}}$，$E_{\text{th}} > 0$）**：最多消耗 $Q_H \le \min(E_{\text{th}}, \lfloor C_{\text{th}}(T_{\text{port}} - T_{\text{env}}) \cdot 1000 \rfloor)$，产出 $\Delta E_{\text{op}} = \min(\Delta E_{\text{max}}, \lfloor Q_H \cdot \eta \rfloor)$，反算精确消耗 $Q_H = \lceil \Delta E_{\text{op}} / \eta \rceil$（钳制到可用 $E_{\text{th}}$），向接触格/环境排废热 $Q_C = Q_H - \Delta E_{\text{op}}$；`e_th_mj -= Q_H`、`e_op_mj += ΔE_op`、发 `{:deposit_heat, Q_C, :harvest}`。总账差 $= -Q_H + \Delta E_{\text{op}} + Q_C = 0$。
    - **冷端口（$T_{\text{port}} < T_{\text{env}}$，$E_{\text{th}} < 0$）**：最多回升排冷 $Q_C \le \min(|E_{\text{th}}|, \lfloor C_{\text{th}}(T_{\text{env}} - T_{\text{port}}) \cdot 1000 \rfloor)$；因为 $\Delta E_{\text{op}} / Q_C = \eta / (1 - \eta)$，产出 $\Delta E_{\text{op}} = \min(\Delta E_{\text{max}}, \lfloor Q_C \cdot \eta / (1 - \eta) \rfloor)$，对应排入冷端废热 $Q_C = \lceil \Delta E_{\text{op}} (1 - \eta) / \eta \rceil$、从环境/接触格吸热 $Q_H = \Delta E_{\text{op}} + Q_C$；`e_th_mj += Q_C`（向 0 趋近，温度升高）、`e_op_mj += ΔE_op`、发 `{:extract_heat, Q_H, T_env, :harvest}`（最多把接触格降到 `port_temperature`，不足时按实际可得缩放或入辐射账）。总账差 $= +Q_C + \Delta E_{\text{op}} - Q_H = 0$。

---

## 4. P2-B 详细契约与不变量（规则高阶原语 + 施法者远程调节）

### 4.1 目录 v6 增量（27 已发布 / 20 预留 / 18 封存，0..64 连续无空洞）
1. `limits.backup_modes` 由 `[0]` 扩为 `[0, 1, 2]`（`0 = :none`、`1 = :unmet` 未满足、`2 = :undecidable` 无法判定）。
2. `cond.timer(35)` 槽 `from` 开启 `refs_enabled: true`（`0xFF` 仍表示从出生起算，保持 P1 字节兼容；非 `0xFF` 引用严格在前规则且须有同组 `cond.memo` 见证）。
3. 晋升 4 个原语：
   - **`cond.memo(43)`「记住状态」**：`rule.reading`、`max_per_group: 4`、`max_per_rule: 1`、`units: 1`、`precision: 0`、`reading_source: "self"`；槽 `rule: ref8 (refs_enabled: true)`，`refs: [{param: "rule", kind: "rule"}]`。签名层强制 `rule != nil` 且 `rule < priority`；同组 `cond.timer.from != nil` 强制 `from < priority` 且本组存在 `cond.memo(rule: from)`。
   - **`resp.split(45)`「拆分」**：`rule.response`、`max_per_group: 1`、`max_per_rule: 1`、`units: 1`、`precision: 0`；槽 `count: u8 [2..4]`、`spread_deg: u8 [5..60] (deg)`。
   - **`resp.backup(53)`「兜底」**：`rule.response`、`in_program: false`、`units: 1`、`precision: 0`、`params: []`。N3 禁止作为 Glyph 下标出现在字节流，仅用于编辑器与计价（`rule.backup != :none` 时给内联响应附加 `1 / 0` 单元，不偏移其他部件 `part_index`）。
   - **`act.adjust(1)`「远程调节」**：`caster_action`、`max_per_group: 1`、`units: 1`、`precision: 0`、`numeric_checks: ["domain"]`；槽 `target_op: enum8 (0=knob, 1=release, 2=rebuild_vent)`、`knob: u8 [0..255]`、`value_raw: dec`。`target_op == knob` 时信任边界一次性校验 `knob ∈ catalog.knobs`、`"caster_adjust" ∈ knob.callable_by`、`value_raw ∈ [knob.min, knob.max]`；`target_op ∈ {release, rebuild_vent}` 时强制 `knob == 0` 且 `value_raw == 0` 保证规范唯一字节。
4. 追加 2 个展示预设（原 22 个预设逐字节不变）：
   - `split_burst`（「分裂火球」）：命中碰撞后分裂为 3 片热碎片（散布 25°）；
   - `staged_beacon`（「记忆延时灯」）：规则 0 定时 2s 升功率 → 规则 1 记规则 0 + 从规则 0 起算 2s 后消散，未满足兜底调低功率。

### 4.2 运行期语义与守恒不变量
- **`cond.memo`（记住状态）**：
  - 规则按优先级 `0..n-1` 依次求值；任一规则被本组 `cond.memo` 监听且本拍首次判定为 `:met` 时，记录 `memos[rule_idx] = tick`，并从 `E_op` 扣一次写入调整耗散 `500 J`（按 `release_heat_fraction` 走常规热/辐射闭合账；若余额低于 `E_min` 则正常扣至下限并按衰竭规则处理）；
  - `cond.memo(rule: r)` 在 `r` 锁存后 `holds = true`；`cond.timer(duration_cs, from: r)` 在 `r` 锁存前不触发，锁存后按 `latched_tick + max(1, ceil(duration_cs / 50))` 到期触发。
- **`resp.backup`（兜底）**：
  - 规则求值未丢失且不满足（`:unmet`）且 `backup == :unmet` → 执行内联 `backup_response`；
  - 越线失准读数丢失（`:undecidable`）且 `backup == :undecidable` → 执行内联 `backup_response`（读数保持待决不消费）。
- **`resp.split`（拆分）**：
  - 仅能由原结构触发，生成的 `n ∈ 2..4` 片碎片 `rules == []`、`vent == nil`，永不再分裂（T7 有界生成）；
  - 原结构终止（live 6），将 `e_op_mj`、`e_th_mj`、`kinetic_mj` 整数均分（余数给前 `rem` 片）至 `n` 片子碎片，`volume_m3` / `mass_g` / `c_th_j_per_k` / `e_cap_mj` / `e_min_mj` 同步按 `n` 切分；
  - 在 `World.Structures` 中按施法者配额校验可容纳片数（受 `structures_per_caster` 约束）：成功生成的子碎片注册为新结构（ID `{orig_seq, orig_n + k}`，对称展开速度，若静止则水平对称外展、动量向量和为 0），因配额溢出未能生成的碎片能量按普通释放入热/辐射账，保证**全过程整数热账 gap == 0**。
- **`act.adjust`（远程调节）**：
  - `World.Casting` 对 `actor.eye` 沿 `request.direction` 射线求交施法者自有运行中结构（最近命中）；未命中回 `:no_target`，距离超 `local_domain_m`（6 m）由 T6 `domain` 拒绝；
  - 施法者支付构型损耗（落脚下 `cast_waste_j`）+ 调整耗散（`knob.adjust_dissipation_j` / `release: 500 J` / `rebuild_vent: 2 kJ`，按 `release_heat_fraction` 结算至目标结构所在格热/辐射账）；
  - 对目标结构调用 `Structure.caster_adjust/5`：
    - `knob`：检验目标结构具备该旋钮能力且未冷却，修改参数；
    - `release`：主动终止并释放（live 6）；
    - `rebuild_vent`：目标结构须带 `geo.vent`，将 `vent.remaining` 重置为 3（清除 `:vent_damaged`）。

---

## 5. 最小充分测试矩阵（遵循 `Voxim/Docs/Testing.md`）

1. **算法与协议测试（2.1，无 DB / 无网络）**：
   - `apps/voxel_region/test/magic_p2a_test.exs`：
     - Q8 冷端口：手算 $W_{\text{cold}}$（如 25 kJ/K 从 300 K → 100 K）、$E_{\text{th0}} < 0$、脚下排热 $C_{\text{th}}\Delta T + W_{\text{cold}}$ 严格零和、旧 v5/带 `ambient_floor` 目录仍拒冷端口；
     - `thermal.heat_in` / `thermal.heat_out`：吸热/放热触发 `cond.read`、外部入口计数 `entries_spoof`；
     - 〈泄〉`geo.vent`：`E_cap` / `F_cap` 降 15%、自动过载泄放至 `0.9·x*`、`resp.adjust(vent.discharge_to)` 主动泄放、3 次用完后置 `:vent_damaged` 且第 4 次不再泄放、热与运转储能总账差 = 0；
     - 〈汲〉`cpl.harvest`：缺少〈热〉时签名拒单；热端口与冷端口卡诺取能不超过 `0.8·P_run·Δt`、热机总账差 = 0、热端口单调消耗 $E_{\text{th}}$、冷端口单调消耗 $|E_{\text{th}}|$、`harvest.enabled = false` 停取能；
     - 向后兼容：原 20 个预设字节解码、签名、报价逐位回归不破。
2. **真实模块集成测试（2.2，真实 `VoxelRegion.World` + `voxim_thermal` NIF）**：
   - `apps/voxel_region/test/magic_p2a_world_test.exs`：
     - 施放「冷阱」预设（`T0 = 250 K`）：施法者扣 $W_{\text{cold}}$、脚下格收到排热并升温、目标热火格被冷阱持续吸热降温、冷阱终止时负热份额继续按 `T_port` 下限吸热、全过程 `thermal` 热账闭合；
     - 带〈泄〉冷阱遇大火：装载达到阈值后沿泄放方向把多余热量排向空侧，不污染原处且热账闭合；
     - 带〈汲〉结构在温差中延长寿命但无法永动（仍单调耗尽并终止）；
     - 保护区边界反例：定向泄放指向他人保护区格时不写入对方格，余量入辐射账。
3. **客户端回归（UE 5.8 Automation）**：
   - 同步新目录 JSON 至 Voxim 资产与文案映射（`VoxelSpellEditor.cpp` 中文化标签），运行 `Voxim.Magic.*` / `Voxim.Net.*` 自动化确认客户端零错误加载目录、编码新预设、逐字节对拍通过。

---

## 6. P2-C 详细契约与不变量

依据世界书组合设计 §3.2、§4.4、§5.3 R7、§13 #18、Q1/Q7/Q15/Q20 与接口设计 §4.2、V3-Q5。沿用 P2-B 施法者动作与射线，〈链〉在组内依赖〈纳〉，独立动作由目标提供〈纳〉。同一目标每位供能者最多一条链，重施同一动作撤销自己的链。结构拥有入账与密钥，World 拥有活性、授权、扣款、截流和签名到期。客户端只收既有结构状态和施法余额。

- 纯值测试从旧版发布物和手写 IR 证明 28 个符号、25 个预设、签名、计价、门禁、旋钮和整数守恒。真实 World 用独立临时目录、真实热内核、登录开户、手动时钟和 Player 契约替身，逐拍观察余额、热、储能、事件及冷恢复。验收范围为服务端，客户端同步和双机验收另行完成。
- 观测以热事务、结构 id、角色、供能实付、接收、吸收、废热、扰乱损耗和采样期限为准。空间截流采用 [Ericson §5.1.2](https://realtimecollisiondetection.net/books/rtcd/toc/) 的点到线段最近点，参数夹在两端内，处理零长度，避免误截延长线。沿用既有预付活动和径向衰减，守恒验证见下方实跑记录。

### 6.1 目录与施放

发布 SHA256 为 `f0a65c1d0a722842ed2f4cc387122ed213e3edbc9a637c2b806b344129b8e8e9`，文件在 `apps/voxel_region/priv/magic/<sha256>.json`。保留 `596cab4c…` 和旧版本。三表按原下标晋升，32 已发布、15 预留、18 封存，连续覆盖 0..64。原 28 个定义、原 25 个预设及次序、信号 0..11、旋钮 0..6 不变。

| 下标 | 符号与槽顺序 | 约束 |
|---|---|---|
| 20 | `cpl.anima(mode:enum8, activity_w:dec, radius_mm:lin16)` | 0 吸收、1 持续扰乱，1–500 kW，0.5–4 m。模式标签按目录提供，与 54 互斥。54 保留原预付寿命和字节，持续模式只要启用且能预付就继续。 |
| 21 | `cpl.receive(throughput_grade:u8)` | 1..3 级引用 `grade_multipliers`，每组一个。新增 `entry = charge`。 |
| 22 | `cpl.key(level:u8)` | 需接收或吸收。1 级本人及同队，精度 +0.2。2 级只允许本次内链，精度 +0.4，并用 `seals_by_param` 封口。 |
| 28 | `feed.chain(power_w:dec, length_m:u8)` | 1–500000 W、1–6 m。结构的能段上限从 1 开到 IR v2 已有的 2，必须先 27 后 28，签名需要 `coupling:receive`。 |

- 独立动作固定为 `02 00 01 00 1c <power_w:dec> <length_m:u8>`，不带目标 ID。0x82 的原射线选最近运行中接收口。既有动作不走结构组签名，外链由 World 在准备与出手时依次核对实际距离、对他人作用的 Harm 和端口策略。相同会话重施到已连目标即断开，仍支付动作构型损耗。原 `int.charge(58)` 继续封存。
- 读数 12 `receive.input_power`、13 `anima.absorbed_power` 为本拍实收 mJ 除以 500 ms，取整并按 lin16 饱和，均为外部读数，支持 gt、lt、rise、fall。旋钮 7 `receive.enabled`、8 `anima.enabled` 为布尔，9 `anima.activity_power` 仅持续扰乱可用。规则与〈改〉共用 200 cs 冷却和 500 J 耗散，规则从结构支付，〈改〉由施法者支付。入口审计按部件解释 `entry`、`entry_by_param`、`seals`、`seals_by_param`，任一封口则本组为零，缺字段视为未声明。
- 客户端同步原始文件和摘要、放宽能段计数、实现上述独立动作例外、模式标签、入口审计和各端口姿态。四个末尾预设依序为 `sustained_lamp`、`keyed_shield`、`anima_absorb_shield`、`chain_overcharge`，最后一个冻结为 `020001001c27d006`。客户端继续只读既有结构状态位与 0x83 余额。

### 6.2 生命周期和账目

```mermaid
flowchart LR
  C[施法者实付] --> R[沿链截流]
  R -->|实收| A[吸收体 E_op]
  R -->|扰乱损耗| L[链路辐射]
  R -->|到达| T[接收口]
  T -->|容量与吞吐内| E[目标 E_op]
  T -->|余量| W[供能者脚下有限热源]
  P[投射物 E_op] -->|真实命中前的弦段| A
  A -->|按来源累计 1 kJ| S[签名有效 600 s]
```

1. 每个供能会话每拍只查询一次。Scene Player 响应 `{VoxelRegion.World.Supply, identity}`，只返回确认眼点、脚点、角色、生命代次、战斗范围和已有队籍。工具查询在新一轮前摇中返回 `:casting`，持续供能仍有效。采用本机 OTP 29 [gen_server.send_request 与 receive_response](https://www.erlang.org/doc/apps/stdlib/gen_server.html#receive_response/2) 并行发送、共用一拍绝对截止，避免逐角色串行叠加超时。超时、离线或 NPC 卸载、死亡、换代、范围或授权失效、无法支付整拍、无合法废热落点、关阀或完全截流时断链，旧结构用自身余能继续运行。目标终止即移除其链。
2. 默认只认本人，采样者可代签。等级 1 只比较非空的权威 `actor[:party_id]` 与落成队籍，未提供队籍时仅本人可用。等级 2 用 OTP [crypto.strong_rand_bytes/1](https://www.erlang.org/doc/apps/crypto/crypto.html#strong_rand_bytes/1) 在 World 生成每次施放独有的 16 字节随机量，纯值核不读随机源。密钥不进投影、不参与采样。每吸收同一施法者 1,000,000 mJ 产生一次采样并保留余数，`thermal.sampled_signatures[{sampler, source}]` 取 ServerTime 加 600,000,000 µs，等于截止时间即失效。恢复时保留绝对期限，下一拍重新检查连接。
3. 投射物只转出被实际吸收的运转能，热份额和动能仍归原有内核。按到达顺序处理沿途吸收与扰乱，扰乱损耗上限取同一预付场的作用功率乘实付时长及距离衰减。整拍共用吞吐与容量，接收量不超过剩余吞吐和 `E_cap − E_op − |E_th|`。多条链按目标、供能者升序入账，溢出逆序逐笔归还到各供能者脚下的 `cast_waste_j`。修复上限使用到达的推送功率并受 Φ_cap 限制。E4 在灌满后撤链，按原 §5.5 的相干度和装载条件崩解，避免写入见满就炸的独立判据。
4. 整数毫焦链账满足 `chain_paid_mj = structure_feed_mj + chain_waste_mj + chain_loss_mj`。其中 `chain_absorbed_mj` 已计入 `structure_feed_mj`，`chain_loss_mj` 是链路辐射。结构账满足 `created + heat_in + feed = stored + light + anima_radiated + leak_heat + released + body + mech_work`。投射物吸收在结构间一减一加，`projectile_absorbed_mj` 只供观察。余额与结构、热源、采样共用热事务，经过 OverlayLog 和 Pages 全局行。旧记录按原键集加载。
5. 只读 `World.simulation_snapshot/3` 的 `thermal_accounting` 查看 `magic_ports`、`feed_chains`、`sampled_signatures` 和上述账目。日志检索 `voxel_feed`、`voxel_feed_cut`、`voxel_feed_input`、`voxel_feed_intercept`、`voxel_anima_absorb`、`voxel_signature_sampled`、`voxel_structure_end`。

## 7. P2-D 折叠与光感

依据 TheWorldBook 接口 §2.2、设计 §5.4、§5.6、§6.2、§13。照度只作相对读数，采用 [PBRT 第四版点光源](https://www.pbr-book.org/4ed/Light_Sources/Point_Lights) 的平方反比衰减，近场按 1 m 封顶，避免共点奇异。复用本仓 Damage.raycast 的 Amanatides–Woo 微格遍历和 Canonical.target_at 的占用判定，沿用 WorldTime.at_configured 的昼夜基准。直接按拍有界读取，以固定上限换取格写入即时可见，避免缓存失效协议。

```mermaid
flowchart LR
  Clock[世界钟] --> Light[拍首光照采样]
  Grid[结构索引与燃烧足迹] --> Light
  Light --> Core[Structure 步进与规则]
  Core --> Admission[World 折叠准入]
  Admission --> Heat[热事务与状态位]
```

- 目录 v6 只追加两符号、两读数、两旋钮和三预设。既有 glow.power 旋钮的同一 dec 编码增开 0 W，出生槽仍须正值。n_motion = 1，投掷与折叠互斥。保留 Hello 65、IR v2、七位耦合掩码；折叠和展开过渡均占位并广播 folded。
- 纯值测试以 P2-C 文件作冻结样本，覆盖容量、耗散、冷却、折叠卸荷、过渡拍数与记录恢复。真实 World 测试只替代 Scene 角色上下文和时钟，每例独占临时日志，正式开户、作者格样本与施法入口，逐热提交检查结构及链账。通过 magic_ports 观察照度、感光开关、折叠态、剩余拍与能量。昼夜、屋顶、开门、火光、限额、邻核释放剂量、重放和压实恢复由热 NIF 联合验证。客户端暗斑与输入留待 Voxim 同步。

### 7.1 目录和光感

1. `cpl.appearance(17)` 写入 appearance 性质类，`albedo_bp` 和 `opacity_bp` 各为 0..10000。感光部位 `sites = 1..4` 收取对应单元数及每个额外部位 0.1 精度，加上 `appearance.illuminance(14)` 的 1 单元、0.1 精度。P2 共用结构中心一次采样，材质参数留给外观呈现，不把相对照度当作焦耳或充能来源。
2. 每 500 ms 热提交由 `World.LightSample` 冻结光源和感光点。世界钟日内分钟 m 取天光 `max(0, round(-10000 cos(πm/720)))`，向上 64 个宏格受阻则为零。复用热提交种子及 26 邻页覆盖光线。局部取 8 m 内最近 8 个光源，等距按稳定身份及位置排序。来源为拍首展开态非自身发光结构及 `ThermalWork.burning` 的去重宏格，不扫世界体素。DDA 只认实占用非液态格，允许命中燃烧终点，不读角色及手持物。
3. 归一化约定为 100 W 在 1 m 内贡献满量程，燃烧宏格按一个这样的光源估算。逐源取 `round(100 × W / max(1, d²))`，与天光相加封顶 10000 bp。读数支持 gt、lt、rise、fall。感光开关 `appearance.enabled(10)` 关闭后读数为 nil，重新启用先建立边沿基线。E8 暗斑显示仍需客户端同步，当前线协议不传独立外观参数或感光读数。
4. `daylight_lantern` 在低于 1000 bp 时调为 100 W，高于 2000 bp 时熄灭。`door_alarm` 从不高于 20 bp 上穿 20 bp 时关闭接收阀，下一拍由 Supply 断链。`folded_guardian` 以附着面为锚，半径 450 mm、质量 1100 g、初温 900 K，折叠出生保留已付热份额。相同变亮边沿触发展开，规则 0 的记忆为 3 s 计时起点，第 2 拍末完成展开，第 6 拍释放。该时长从展开指令算起。

### 7.2 折叠与结算

- `move.fold(32)` 与〈貌〉均要求 `form:semblance`，每组至多一次。出生枚举 0 展开、1 折叠。`fold.state(15)` 自身读数只支持 eq，0 表示展开完成，1 表示核或过渡。`fold.state(11)` 旋钮 0 展开、1 折叠。两个新旋钮分别冷却 200 cs，规则从运转能收 500 J 进入待沉积泄漏，余额不足则不执行。远程调节沿 P2-B 由施法者支付同额调整耗散，避免向结构重复扣款。
- 纯值核保存完整容量，当前上限由 `Structure.capacity_mj/1` 派生。折叠出生须满足 `E_op + |E_th| ≤ div(E_cap, 4)`，超限 T5 拒绝。折叠底费只将 P_run 乘 0.1，照常计算环境温度、邻居、干预场、欠账和修复。回折时清空 memos，全部有符号热份额与超额运转能复用终止释放的沉积、冷热限幅和辐射分账。折叠卸荷不产生终止剂量。
- 展开过渡从下一热拍起按完整底费计费，持续 `ceil(unfold_cs / 50)` 拍（100..6000 cs）。完成前保持核容量，停用对外换热、发光、接触、吸收、扰乱场、供能接收、速率调制和温差取能，保留光感和规则。完成后恢复完整容量及端口配置，不返还已卸载的能量。
- `MagicAdmission` 以 World 分区内施法者为单位处理出生、远程调节和实际执行的规则响应。沿用 `quotas.folded_per_caster`，允许 1..3，缺项取 3。超额拒绝 `:folded_limit`，同拍按既有结构顺序消费名额，展开完成或移除后释放。E2 沿用邻近终止释放剂量，在下一热拍按 3 m 内距离衰减计算，可令其他核崩解。
- 记录随热事务进入 OverlayLog 与 Pages，旧键集恢复为未配备新端口的展开结构。读回时检查光感范围、过渡计时、装载、状态位与核数。查看 `World.simulation_snapshot/3` 的 `thermal_accounting.magic_ports` 和日志 `voxel_magic_ports`、`voxel_magic_adjust`、`voxel_magic_admission`。整数 mJ 沿用 §6 的结构账与供能账，热拍和重启时均核对差额。

## 8. 进度日志

- **2026-12-06**：完成 Q8 热电石卡诺效率源码审计（`circuit.ex` 严格满足 $\eta \le \eta_{\text{Carnot}}$），定稿本 P2 决策稿，进入 **P2-A** 实施。
- **2026-12-06（P2-A 双端闭环）**：
  - 发布 P2-A 目录 v6：`apps/voxel_region/priv/magic/57f8703ae396df5d6a20e4c7f8867c3ec3d7235cbb500ddc832f6fa721eade7d.json`（23 已发布 / 24 预留 / 18 封存，0..64 连续无空洞；移除 `cpl.thermal` 的 `ambient_floor`；晋升 `geo.vent(3)` 与 `cpl.harvest(24)`；新增信号 8..11 `thermal.heat_in` / `thermal.heat_out` / `vent.remaining` / `harvest.power` 与旋钮 5..6 `vent.discharge_to` / `harvest.enabled`；追加「冷阱」`cold_trap` 与「温差取能炉」`thermal_harvester` 两个预设，原 20 预设逐字节不变）。
  - 服务端纯值核与 World / Rust NIF 落地：`cost.ex`（Q8 制冷功 $W_{\text{cold}}$ 与脚下排热，按目录 `ambient_floor` 声明向后兼容 v5）、`structure.ex`（Step 4 卡诺取能 $\le 0.8 P_{\text{run}}\Delta t$、Step 9 过载自动泄放、`vent.discharge_to`/`harvest.enabled` 旋钮、热流/余次/取能信号、`:vent_damaged` 状态位、向后兼容记录恢复）、`voxim_thermal` NIF 负功率有限吸热源、`world/thermal.ex` / `casting.ex` / `structures.ex` / `observation.ex`（脚下排热记 `:cast_cold_reject_j`、冷端口下限 $T_{\text{lo}}$ 与终止吸热、定向泄放遵守保护区权限边界）。
  - 客户端 Voxim 同步：`Scripts/sync_magic_catalog.py` 同步目录 JSON 并离线烘焙 `/Game/Voxel/Magic/DA_MagicCatalogV5`；`VoxelSpellEditor.cpp` 补齐 `geo.vent` / `cpl.harvest` / 方向枚举与新信号/旋钮中文文案；`VoxelMagicTests.cpp` 新增 `Voxim.Magic.PublishedP2APresets`。
  - **实跑验证证据**：
    - Rust `voxim_thermal`：`cargo test` → **26/26 passed**；
    - Elixir `apps/voxel_region`：`MIX_ENV=test mix compile --warnings-as-errors` 零告警通过；`mix test test/magic_*_test.exs --no-start` → **182 passed, 0 failed**（含新增 `magic_p2a_test.exs` 5 条与 `magic_p2a_world_test.exs` 3 条真实 World+NIF 闭环用例）；
    - Elixir `apps/mmo_contracts`：`mix test --no-start` → **288 passed, 0 failed**；
    - UE 5.8 Voxim：`Build.bat VoximEditor Win64 Development` 编译通过；`UnrealEditor-Cmd.exe ... -ExecCmds="Automation RunTests Voxim.Magic;Quit"` → **44/44 passed, 0 failed**（含 `Voxim.Magic.PublishedP2APresets`、`Voxim.Magic.ProgramV2.CatalogV6`、`Voxim.Magic.LevelCatalogV5`）。
- **2026-12-07（全符号直白中文名 + 全量 Hover 卡片 + P2-B 双端闭环）**：
  - 客户端 UI 命名与 Hover 说明升级：`VoxelSpellEditor.cpp` 与 `DA_VoxelGameplayConfig.uasset` 将全部 33 个符号、分段标题、参数与 12 信号 / 7 可调项改为直白中文名（`form.semblance`→「形状」、`geo.vent`→「泄压口」、`cpl.harvest`→「温差取能」等），左栏符石库与中栏步骤统一挂带样式的 `BuildHoverCard`（含作用说明 + 前置依赖 + 可调参数）。
  - 发布 P2-B 目录 v6：`apps/voxel_region/priv/magic/04b76e05ab30f6dc843283cff7bbf04ba1848d39af7ecccffae6ccdd5329559b.json`（27 已发布 / 20 预留 / 18 封存，0..64 连续无空洞；开放 `backup_modes: [0, 1, 2]`；`cond.timer(35)` 启用 `from` 引用；晋升 `act.adjust(1)`、`cond.memo(43)`、`resp.split(45)`、`resp.backup(53, in_program=false)`；追加「分裂火球」`split_burst` 与「记忆延时灯」`staged_beacon`，原 22 预设逐字节不变）。
  - 服务端落地：`program.ex`（`act.adjust` 端口与零填充校验）、`signature.ex`（`cond.memo` 与 `cond.timer(from)` N1 见证，按目录是否发布 43 兼容 v5）、`cost.ex`（`resp.backup` 计价叠加与 `act.adjust` 调整耗散）、`structure.ex`（`memos` 锁存与 500 J 写入耗散、`:timer_from`、`:unmet`/`:undecidable` 兜底、`resp.split` 守恒整数切分、`caster_adjust/4` 远程调参/主动消散/重建泄压口）、`world/structures.ex` & `world/casting.ex`（分裂碎片受配额生成与溢出闭账、施法者射线锁定自有结构与远程调节事务提交）。
  - 客户端同步：`VoxelSpellProgramV2.cpp` 同步 `act.adjust` 动态 `raw` 槽校验与 N1 `cond.memo` 见证；`Scripts/sync_magic_catalog.py` 烘焙 `/Game/Voxel/Magic/DA_MagicCatalogV5`；`VoxelMagicTests.cpp` 新增 `Voxim.Magic.SpellEditor.SymbolPlainLabelsAndHover` 与 `Voxim.Magic.PublishedP2BPresets`。
  - **实跑验证证据**：
    - Elixir 编译：`MIX_ENV=test mix compile --warnings-as-errors` → **0 warnings**；
    - Elixir `apps/voxel_region`：P2-B 新增 10 条（`magic_p2b_test.exs` 7 条 + `magic_p2b_world_test.exs` 3 条真实 World+NIF 闭环）+ 签名/P2-A/v3 端口共 **34/34 passed**，连同全量魔法回归其余 **158/158 passed**（合计 **192/192 passed**）；
    - Elixir `apps/mmo_contracts`：`mix test --no-start` → **288/288 passed**；
    - UE 5.8 Voxim：`Build.bat VoximEditor Win64 Development` 增量编译通过；`UnrealEditor-Cmd.exe ... -ExecCmds="Automation RunTests Voxim.Magic;Quit"` → **46/46 passed, 0 failed**。
- **2026-12-12（P2-C 服务端已闭环，待客户端同步）**：基线 `2fb40cc7`，目录 v6 SHA256 `f0a65c1d0a722842ed2f4cc387122ed213e3edbc9a637c2b806b344129b8e8e9`。WSL Linux 使用 OTP 29.1.2、Elixir 1.20.5 和与 Hello 65 匹配的 Voxim `4ca7824d` 移动内核及空间常量。本机 Voxim 更新后的移动接口多一个参数，验证时在独立构建目录取匹配版本。未改客户端，未运行网络或压力测试。
  - `mix format --check-formatted` 通过，`MIX_ENV=test mix compile --warnings-as-errors` 通过，编译零告警。根格式化另修正既有 `magic_wire_test.exs` 中一条断言的换行与一个空行。
  - `cd apps/voxel_region && mix test test/magic_*_test.exs --no-start` 通过 210、失败 0、默认排除 3 个 `:load` 用例。其中 P2-C 纯值 7、真实 World 与热 NIF 11，各拍结构和供能整数账差为 0。覆盖 E4、同队续能、秘印与广播、规则关阀、两种路径截流、超距、余额不足、会话失效、换代、日志重放与压实后恢复。测试辅助代码仍有两条既有告警。
  - `cd apps/scene_server && mix test --no-start test/scene_server/movement/cast_action_test.exs` 通过 16、失败 0。新增回归覆盖准备施法期间工具互斥与供能连续、死亡与离线拒绝。既有错误参数反例会报告一条类型告警。
  - `cd apps/mmo_contracts && mix test --no-start` 通过 305、失败 0。既有测试文件匹配、浮点模式和位串模式合计 14 条告警。对应本次验收产物位于 `.demo/observe/magic-p2c-58c1d747/`。
- **2026-12-13（P2-D 服务端已闭环，待客户端同步）**：基线 `7967db06`，发布 `apps/voxel_region/priv/magic/d39a545d70621e3d6940e31c7f3e2d1f35e5d5ac410506362b4a7817f3eb104e.json`（文件名为 SHA256）。34 已发布、13 预留、18 封存，0..64 连续。原 32 符号、29 预设、14 信号的 JSON 数组前缀逐字节核对通过。既有旋钮仅增开 glow.power 的零值。客户端待同步新目录、编辑器端口、预设、折叠状态与外观呈现，未验收 UE 或网络链路。
  - 在 WSL Linux `/home/dyz/magic-p2c-58c1d747/server` 使用 OTP 29.1.2、Elixir 1.20.5、Voxim `4ca7824d` 验证。证据位于 `.demo/observe/magic-p2d-7967db06/`，含基线 `red.log`（原始 8 项失败）、`identity.log`、`exit-codes.txt` 和各命令日志。范围包含目录与热事务的共享使用方、Scene 施法边界和冻结协议。
  - `mix format --check-formatted` 通过。`MIX_ENV=test mix compile --warnings-as-errors` 通过，编译零告警。
  - `cd apps/voxel_region && mix test test/magic_*_test.exs --no-start` 通过 223，失败 0，默认排除 3 项 `:load`。其中 P2-D 纯值 6、真实 World 加热 NIF 7。覆盖照度阈值、八米边界和最近八源、昼夜、遮挡、采煤点火、关阀断链、过渡、回折卸荷、同拍配额、E2、重放与压实，结构及链账整数差额为 0。
  - `cd apps/scene_server && mix test --no-start test/scene_server/movement/cast_action_test.exs` 通过 16，失败 0。`cd apps/mmo_contracts && mix test --no-start` 通过 305，失败 0。三个测试入口分别有 2、1、14 条既有测试告警。
- **2026-12-13（P2-C 权威队籍注入，服务端回归）** 在 `2398fd93` 上移植 `b2be7573`，提交 `a78862cd`。单 Scene 配置与多 Scene 拓扑均注入 `WorldServer.Party.source/0`，Scene 在加入和跨区预建时传给 Player。报价、起手、检查、授权与热拍供能都按角色查询当前队号。未入队时用 `nil` 清除旧队号，查询失败或超出 50 ms 预算时返回 `:party_unavailable`。等级 1 比较结构落成队号与供能者当前队号。
  - `party_supply_test.exs` 使用真实 Party 和 Player 供能回调，隔离持久化与聊天，验证入队放行、退队和解散后拒绝、服务停止时显式失败。`cast_action_test.exs` 使用队籍替身，验证入口自报队号被覆盖、前摇中退队在授权时清空队号。未运行跨节点或 UE 联调。
  - WSL Linux、OTP 29.1.2、Elixir 1.20.5、Voxim 移动核 `6caef449`。测试环境编译通过，World 5、Scene 27、Voxel 99、协议 313 项通过。协议首轮缺 M0 夹具，补齐同版夹具后复跑通过。根格式检查仍有基线 9 个文件未通过。目录 `Catalog.published_digest/0` 与文件 SHA256 均为 `000dd48c1c0bd6001d4fe0d93803020783c2e3422b9f8045d988716d200b44d2`，整个 `apps/voxel_region` 与基线一致。命令、原始日志与范围见 `.demo/observe/magic-p2-party-on-2398fd93/report.md`。
