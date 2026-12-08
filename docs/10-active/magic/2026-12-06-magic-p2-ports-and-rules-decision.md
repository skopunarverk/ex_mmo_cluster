# 魔法 v3 P2 核心端口与规则原语实施决策稿（2026-12-06）

> **分类**：全局系统功能（魔法目录 v6、纯值运行时、`VoxelRegion.World` 物理接入与 `Voxim` 客户端目录同步）。
> **状态**：**P2-A 实施中**（用户 2026-12-06 批准优先推进 P2 核心端口与规则原语）；不改动已有 P1/v3 21 个已发布符号与 20 个既有预设字节，不改 IR v2 帧结构。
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
| **P2-C** | **供能链、防篡改密钥与灵炁吸收盾**：〈纳〉`cpl.receive`（21）、〈印〉`cpl.key`（22）、〈链〉`feed.chain`（28）、〈灵〉`cpl.anima`（20：`absorb`/`disrupt` 模式、签名采样与跨结构灌能/截流） | 复用 IR v2（目录启用 `entry` / `seals`） | 待启动 |
| **P2-D** | **光学外观感知与折叠**：〈貌〉`cpl.appearance`（17：`appearance.illuminance` / `appearance.enabled`）、〈折〉`move.fold`（32：`fold.state` 信号与旋钮） | 复用 IR v2 | 待启动 |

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

## 5. 进度日志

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
