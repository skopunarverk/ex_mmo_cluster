# 高阶涌现探矿法术（`sense.field`〈探〉）双端决策稿（2026-12-18）

> **状态**：已完成待合并（2026-12-18，`feat/magic-sense-field`）  
> **分类**：全局系统功能（魔法目录 v6 增量 + 物理场感知 + 3D 显像复用）  
> **上游真相源**：`AGENTS.md` §2 铁律 1/3/7/9/11、`../Voxim/Docs/Magic.md` §1.3 / §2.3、`../../TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md`、`../Voxim/Docs/Testing.md`

---

## 1. 目标与正交设计

在保留零门槛起步「地脉透视」（免费 14 m，仅显 `[15, 16, 17, 89]` 四种基础矿）的基础上，将高阶探矿正式接入 IR v2 魔法体系与真实物理轴，不新增任何线协议帧（沿用当前 Hello 版本与既有 `0x82/0x83` + `48 ProspectResult`）：

1. **魔法目录 v6 新增唯一正交动作符号 `sense.field`（〈探〉，下标 `68` / `0x0044`，`section: "caster_action"`）**：
   - 不写死“显示金矿”等人类概念特判，全部槽位均为真实物理量：
     - `field_axis`（`enum8`）：
       - `0 = density`（材料密度 `kg/m³`）
       - `1 = thermal_cond`（热导率 `W/(m·K)`）
       - `2 = electrical`（体积电导率 `S/m`）
       - `3 = anima_cap`（灵炁容积倍率）
       - `4 = temperature`（已确认实时温度 `K` —— 同步落地 `Magic.md §2.3`「热视」）
     - `op`（`enum8`）：`0 = gt`（大于）、`1 = lt`（小于）
     - `threshold_raw`（`dec`，`0..1_000_000`，单位 `raw`，按 N7 命名规范）
     - `radius_m`（`u8`，`6..32`）
   - 追加 3 个内置预设（原有 37 符号、17 信号、13 旋钮、35 预设逐字节不变）：
     - `sense_heavy_ore`（「重金探脉」）：`density > 5800, radius_m = 24`（`02000100440000124418`）
     - `sense_anima_stone`（「聚灵感应」）：`anima_cap > 10, radius_m = 28`（`02000100440300000a1c`）
     - `sense_heat_vision`（「热源透视」）：`temperature > 500, radius_m = 24`（`0200010044040001f418`）
   - 玩家可在 `T` 法术工坊自由调节物理轴、比较方向、阈值与半径，存入云端法术书、装配技能栏，或借既有法术抄本交易系统在玩家间买卖。

2. **一本账守恒计价与闭包装页（`Magic.Cost` + `World.Closure` + `World.Casting`）**：
   - **扫描能量随球体积三次方超线性增长**：`scan_mj = 5_000 * radius_m^3`（`r=6 m` 约 `1.08 kJ`，`r=14 m` 约 `13.7 kJ`，`r=24 m` 约 `69.1 kJ`，`r=28 m` 约 `109.8 kJ`，`r=32 m` 约 `163.8 kJ`），作为物理支出计入 `Magic.Cost.quote_structure/3` 总价与注能前摇（可被前摇打断/公开字形读取）。
   - **严格闭合热/辐射账**：成交扣减角色 `caster_energy`，总支出全部按既有 `cast_waste_j` 结算至施法者脚下热/辐射账，热账闭差恒为 0。
   - **完整 XYZ 精确闭包装页**：`World.Closure` 在 `pending_cast/4` 对 `sense.field` 按 `floor(actor.feet) ± radius_m` 声明精确只读 L0 页闭包（不膨胀 L1..L5 祖页），禁止把未装入页当作空气。
   - **复用既有 48 帧单播**：`World.Items.scan_field/4` 与起步 `prospect` 共用球域扫描器（最多返回按距排序最近的 `128` 格，显像时长 `12_000 ms`）；`World.Casting` 仅在 `outcome == :ok` 时将 `prospect` 载荷挂入 `:mmo_spell_reply`，由 `GateServer.Session.QuicConnection` 单播 `48 ProspectResult` 给施法者本人。

3. **清岚金矿物理密度校准**：
   - `deploy/gameplay/qinglan/verify_pack.exs` 为金矿石（`18`）补齐真实重矿密度 `density_kg_m3 = 6800`（原 `2650` 与普通岩石完全重合），形成自然物理梯度：`普通岩 ≤2900 < 荧光石 3180 < 铜精矿 4200 < 铁矿 5200 < 金矿 6800 < 锻造金属 8400+`。

4. **客户端同步与 3D Z-穿透 Overlay 复用**：
   - 通过 `Scripts/sync_magic_catalog.py` 同步新目录 JSON 并导入 `/Game/Voxel/Magic/DA_MagicCatalogV5`。
   - `VoxelSpellEditor.cpp` 补齐 `sense.field` 及各槽位/枚举的中文文案与悬停说明，快捷参数优先暴露 `threshold_raw` 与 `radius_m`。
   - `VoxelOreRevealDisplay.cpp` 扩充高阶材料配色（金矿曜金、富铜翠绿、荧光石明黄、聚灵石秘紫、锻造金属铜/银紫，以及任意其他受热/导电格的暖中性高亮），空材料 `0` 仍无色；`ReceiveProspectResult` 区分起步「地脉透视」与法术「物理场感应」文案。

---

## 2. 验证矩阵（遵循 `Voxim/Docs/Testing.md`）

- **服务端（WSL Linux，OTP 29 / Elixir 1.20.5）**：
  - `Magic.Catalog` 加载新目录（38 符号 + 38 预设零错解码）；原有 35 预设逐字节回归不破。
  - `Magic.Cost` 验证 `sense.field` 耗能严格按 $r^3$ 单调增长，且能量不足时正确中断、余额归账零差。
  - 真实 `VoxelRegion.World` 集成：
    - 「重金探脉」(`density > 5800, r=24`) 跨页装入后精准命中金矿（`18`）与锻造铜（`24`），自动过滤岩石（`11`）、铜精矿（`16`）与铁矿（`17`）；
    - 「聚灵感应」(`anima_cap > 10, r=28`) 精准命中聚灵石（`91`）；
    - 「热源透视」(`temperature > 500, r=24`) 加热目标格达温后命中，冷格不命中；
    - `World.Closure.needs` 完整覆盖球域 L0 页闭包；
    - Gate `QuicConnection` 仅向施法者单播 `48 ProspectResult`；
    - 清岚 `verify_pack.exs` 通过且金矿密度 = `6800`。
- **客户端（Windows UE 5.8 + Rust 1.98.0）**：
  - `sync_magic_catalog.py` 成功导入 `DA_MagicCatalogV5`；
  - `Voxim.Magic.*`（含 `SymbolPlainLabelsAndHover`）+ `Voxim.GameplayLoop.*` 全绿，新增 `sense.field` 编解码、高阶矿色与图例、法术显像反馈测试；
  - **D3D12 实机录屏**：青岚地下埋设石头、铁矿、金矿与聚灵石，施放「重金探脉」实拍只穿透显现金色金矿方块（不误显普通石头与铁矿），并核验灵能扣除与挖除即灭。

---

## 3. 验收记录与产物（2026-12-18）

- **已发布目录摘要**：`17277807664736b9af6837b1a7b5c9dded80b696b9c340a6ec55b571a2ac510a`（`57,796` 字节，38 符号 / 38 预设，双端同步导入）。
- **清岚发布包摘要**：`5801c0b003a6b9c4838bf7f57d869d43f74154864744878acd2a4aa1532b3e77`（金矿石 `18` `density_kg_m3 = 6800`）。
- **服务端回归（WSL OTP 29 / Elixir 1.20.5）**：
  - `mix compile --warnings-as-errors`（`mmo_contracts` / `voxel_region` / `gate_server`）：零警告通过。
  - `deploy/gameplay/qinglan/verify_pack.exs`：通过。
  - `voxel_region`（`magic_sense_field_test.exs` + 魔法/目录/物品/闭包套件）：`89/89` 通过。
  - `gate_server/test/gate_server/session/gameplay_loop_dispatch_test.exs`（含 `sense.field` 单播 `48` 帧）：`8/8` 通过。
- **客户端回归（Windows UE 5.8 + Rust 1.98.0）**：
  - `VoximEditor Win64 Development` 构建通过。
  - 9 组回归（`Voxim.Magic+Voxim.GameplayLoop+Voxim.M1.Codec+Voxim.Inventory+Voxim.Map+Voxim.Interaction.Holdable+Voxim.Targeting+Voxim.Equipment+Voxim.Mechanism.PublishedCatalog`）：`159/159` 通过（`failed=0 missing=0 unexpected=0 excluded_environment=0 rc=0`，报告 `Saved/Automation/sense-field5.txt`）。
- **冷启动 D3D12 实机联调验收**（隔离端口 `PG=28356 / AUTH=28353 / QUIC=28355`，输出 `.demo/observe/2026-12-18-magic-sense-field/`）：
  - `00_wall_before.png`：纯石墙无泄漏，灵能 `5,000 kJ`。
  - `01_heavy_ore_gold.png`：施放「重金探脉」仅穿透显现 2 格曜金金矿石（过滤铁矿与聚灵石），HUD 显示 `物理场感应 10s ■ 金矿石 ×2` 与准星读数 `■ 物理场感应 · 金矿石 · 4.6 m · 同层`，服务端实扣 `70,799.8 J`（余额 `4,929 kJ`）。
  - `02_anima_stone_violet.png`：施放「聚灵感应」仅穿透显现 2 格秘紫聚灵石，HUD 显示 `物理场感应 9s ■ 聚灵石 ×2`，服务端实扣 $r^3$ 能量后余额 `4,840 kJ`。
  - `03_starter_iron_blue.png`：施放免费起步「地脉透视」仅显现 2 格钢蓝铁矿石（`10 s`），不耗灵能（自动回充至 `4,862 kJ`）。
  - 汇总对比动图：`sense_field_demo.gif`（474 KB），端侧 `alice_2.log` 全部记录 3 条 `gameplay.prospect_res` 事件。
- **未验证 / 残余项**：
  - 未在实机内执行双客户端并行施放隔离观测（Gate 单播隔离由 `gameplay_loop_dispatch_test.exs` 验证，客户端会话身份过滤与 12 s 服务端推送接纳由 `Voxim.GameplayLoop.OreReveal` 验证）。
  - 未实机录屏「热源透视」加热升温场景（已在真实 `VoxelRegion.World` 集成测试 `magic_sense_field_test.exs` 中以真实加热后的体素温度验证通过）。
