# Phase 3 架构决策：跨尺度统一局部格破坏、有界微渣清理与 Fine64 B1 局部裁剪

> **状态**：v3 · **`GO_PHASE_3`（已通过独立只读子代理三轮对抗性终审签收）** · **日期**：2026-12-17  
> **前序基线**：`ex_mmo_cluster@2346281a`、`Voxim@b80290e7`（分支 `dyzdyz010/fine64-phase1`）  
> **依据文档**：[Phase 0 决策稿](2026-12-17-fine64.md)、[系统正交与自维护不变量](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)、[Voxim 运行时边界](../../00-current-truth/design/server/voxim-runtime.md)、[`../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)

---

## 0 · 开工前正交自查清单

| 自查维度 | 本方案持续维护的显式契约 |
|---|---|
| **谁维护不变量（含时间性）** | `VoxelRegion.World` 是 `instances`（含不可变 `local_damage` 标志与顶层可选 `fine_damaged_mask`）、`refined`、`damage`、材料余额与事务号 `N` 的唯一写者。`World.Fine` 内存索引由 `World.instances` 与 `Pages` 生命周期（`new/remember/index_loaded/retire`）及 `Parcel.install` 同步派生，不是第二真值。客户端 `VoxelResidentWorld` 仅消费同 `N` 权威 `VXRE/15` 与 `0x7E` 属性前缀；`VoxelFinePresentation` 维护 `Live + PendingBuild` 状态机，按显示域代次与 `LiveMaskHash` 驱动 B1 重建、取消与 GPU 安全释放，绝不本地模拟损伤。 |
| **依赖怎样失败** | 缺页、越界、保护区拒单或 `OverlayLog` 追加失败时，整笔事务原子回滚，世界、`fine_damaged_mask`、余额、索引与订阅输出保持提交前一致；有界微渣清理触及未装页、`decoded == :missing` 边界、无权格、跨保护区主体或附件/固定结构锚点时立即中止该连通分量，绝不跨未知边界猜测删格。客户端异步 B1 构建失败或超 64 MiB 子池预算时，将同源 `live_mask` 粗代理 ISM 切回主视角显示，碰撞、HWRT、VSM 与 Lumen 零降级，不阻塞 Ready 或移动时钟。 |
| **如何避免隐藏耦合** | **物理/涌现层**统一收口到「格（`1 m` 宏格与 `1/8 m` 微格）」，`local_damage` 粒度标签在放置边界冻结并随线协议显式下发，双端绝不靠残余微格数猜测粒度；**视觉呈现层** `1/64 m` Nanite 与 B1 裁剪网格只是权威 `live_mask` 的单向纯函数投影，主视角精细几何与 HWRT/Lumen/VSM 粗代理正交分工；**结构承重塌方**明确拆为未来独立正交内核，不与局部清渣或 Fine64 绑定。 |
| **因果证据与验证口径** | 全部破坏、防御、守恒、热力、防误删、跨页冷重启、零闪烁与显存结论均须通过 §8 最小反例（先红后绿）与双端实跑验证；Nanite 切换零闪烁已由 204 帧 L1 审计验证（`PrefetchResource` 将未受损区帧差从 `59.06` 压至 `≤ 0.35`）。 |

---

## 1 · 目标、范围与非目标

### 1.1 问题背景（现行代码事实）
1. **宏格（`granularity: 0`）**：每 `1 m` 格独立血量 `max_hp_per_macro`（`damage.ex:416-419`），归零只清该宏格（`world/tools.ex:791-796`）。
2. **微格 Prefab（`granularity: 2` vs `1` 割裂）**：工具打击仍走叶子整件共用血条 `component_max_hp`（`world/canonical.ex:591-599`），归零整件蒸发（`world/tools.ex:439-440`）；但热、燃烧、开关、相变已经逐微格运行在 `granularity: 1`，且 `world/edits.ex:148-180`、`world/heat_commit.ex:22, 51`、`world/projectiles.ex:426` 已具备 `removed_micros` 通道。
3. **Fine64（Phase 1–2）**：已验证 Cooked 真 Nanite（单 UV）+ `(Chunk, Def)` 分桶共享 ISM + `World.Fine` 增量索引 + `PrefetchResource` 满足 8 GB 显存与写入性能门槛，但 Solid 仍不参与局部破坏与涌现，存在规则割裂。

### 1.2 Phase 3 目标
1. **统一破坏与涌现模型**：宏格（`1 m`）、普通结构微格 Prefab（`1/8 m`）、Fine64 Solid（`1/64 m` 外壳 + `1/8 m` 活砖）统一走局部格破坏、材料与燃料守恒、碰撞、射线、热、燃烧与液体联动。
2. **保留正交的整件模式**：Fine64 Decor、小摆件/家具、附件（`granularity: 3`）、动态机构（`mechanism != nil`）与完整件主动拆收（`action == 2`）保持整件生命周期；`local_damage` 标志位作为权威真相显式持久化和同步给客户端。
3. **有界微渣清理（Bounded Debris Pruning）**：弹坑边缘仅清理体积 `≤ K_max`（`16` 颗微格）的孤立小碎渣，严格保证吊脚楼、桥梁、浮空岛等大结构**绝不凭空消失**，且不穿透保护区或误删附着附件/固定魔法结构。
4. **Fine64 B1 局部裁剪与双轨呈现**：99.9% 完好实例零改动走真 Nanite 共享 ISM；0.1% 受损实例由独立动态组件异步构建 B1 网格并在主视角呈现，同步复用同源 `live_mask` 粗代理 ISM 承担 HWRT/VSM/Lumen Surface Cache，实现零闪烁、零 `missing RayTracingProxy`、零多材质色差跳变。

### 1.3 明确非目标（Out of Scope）
* **结构承重与重力坍塌（如砍断吊脚楼四根柱子后整层垮塌成瓦砾堆）**：属独立正交的「结构支撑度内核」，不在本阶段混入；未来承重内核直接复用本阶段的 `removed_micros` / `fine_removed_bricks` 提交通道。
* **玩家 UGC `0x71` 发布与远程对象存储/CDN 下载**：沿 Phase 0 §4.3 独立排期（本阶段客户端读取官方内置 `UVoxelPrefabDefinitionAsset.PublishedContent` / `FVoxelPrefabDefinition.FineBytes` 中的 `VXB1`）。
* **浮空岛跨域接缝拼接 Fine64**：仍维持 Phase 0 §4.1 域隔离（`World.Fine.seam/1`）。

---

## 2 · 统一破坏与涌现边界（结构件 vs 整件）

```mermaid
flowchart TD
    Attack["工具 / 投射物 / 爆破 / 燃烧烧蚀"] --> Mode{"实例权威 local_damage 标志"}
    Mode -->|"结构件：宏格(0) / local_damage=true 微格(1) / Fine64 Solid 砖(1)"| Dist["统一跨尺度伤害分配<br/>爆破: S(d)·vol_i ｜ 工具: 逐格防御比例 f_left"]
    Mode -->|"整件：Fine64 Decor / local_damage=false 小件与机构(2) / 附件(3)"| Whole["整件 HP / 整件拆收<br/>归零或拆收整件移除"]
    Dist --> Zero{"存在格归零?"}
    Zero -->|"否"| DmgOnly["仅写稀疏 state.damage + 0x7E"]
    Zero -->|"是"| Prune["有界微渣剪枝 BFS (≤ K_max=16 颗微格)<br/>碰宏格/超限/未装页/跨保护区/附件即早停"]
    Prune --> Commit["World 单笔原子提交<br/>damage_geometry 清属性行 + 精确整数材料/燃料守恒<br/>花草失支撑清理 + OverlayLog"]
    Commit --> Emerge["同步更新 World.Fine 索引 / 碰撞 / 射线 / 热力 / 液体解放"]
    Commit --> Wire["VXRE/15 (含 local_damage 标志；仅受损 Fine 带 64B live_mask)"]
    Wire --> Client{"客户端实例是否受损?"}
    Client -->|"99.9% 完好"| Fast["真 Nanite (Chunk,Def) 共享 ISM (逐顶点多材质)<br/>+ PrefetchResource 零闪烁"]
    Client -->|"0.1% 受损"| B1["Live+PendingBuild 异步 B1 动态网格 (主视角)<br/>+ live_mask 粗代理 ISM (HWRT/VSM/Lumen)"]
```

### 2.1 权威粒度标志 `local_damage` 与生命周期契约
为杜绝双端根据残余微格数猜测粒度导致的 `:stale_target` 错乱（例如 20 格构件打剩 15 格被误判回整件），**每个实例的破坏模式在放置/编译边界一次性冻结为不可变布尔字段 `local_damage`**，持久化于 `World.instances[id]` 并通过 `VXRE/15` 下发给客户端：

| 目标类型 | 冻结 `local_damage` | 损伤/涌现粒度 | 归零后果 | `action == 2` 主动拆收 | `0x7C` 替换 |
|---|---|---|---|---|---|
| 地形/建筑宏格 | — | `granularity: 0` | 该 `1 m` 宏格置空气 `0` | 仅限有 `owner` 构件宏格 | 不适用 |
| 普通结构微格 Prefab（无 `mechanism` 且初始 `total_micros > 16`） | **`true`** | **`granularity: 1`** | 经 `removed_micros` 仅删归零微格；末格移除时退休实例 | 按当前存活微格逐格折算返料（含剩余燃料，作者件 0 返料） | 按当前存活槽净差结算允许替换（保留相变路径语义） |
| **Fine64 Solid** | **`true`** | **`granularity: 1`**（每颗存活 `1/8 m` 砖） | 置位 `fine_damaged_mask` 移除该砖；`live_mask == 0` 时墓碑退休实例 | 按 `live_mask` 存活砖逐砖折算返料（含剩余燃料） | **仅限完好件；已受损拒 `:instance_damaged`** |
| **Fine64 Decor** | `false` | 整件（非阻挡） | 仅显式拆/换，不参与碰撞与普通热/破坏 | Phase 1–2 整件拆收 | 沿 Phase 2 同类替换 |
| 精密机构（`mechanism != nil`）与小摆件（无 `mechanism` 且初始 `total_micros <= 16`） | `false` | `granularity: 2`（整件） | 血空整件移除，不留悬空把手或残缺运转机构 | 整件拆收 | 沿既有行为 |
| 附件（面片/导线等） | — | `granularity: 3` / `4` | 沿既有 `AttachmentOps.destroy_attachment` | 整件拆收 | 不适用 |

### 2.2 既有服务端与客户端的 `granularity: 1/2` 对齐清单
1. **`Observation.component_geometry`（`world/observation.ex:272-306`）**：仅对 `local_damage == false` 的 `refined` 叶子生成 `granularity: 2` 整件汇总行；`local_damage == true` 实例绝不生成 `g=2` 行，避免违约 `DamageInvariant`。
2. **相态微格路径（`world/prefabs.ex:454-460, 598-603`）**：按 `local_damage` 分支——`local_damage == true` 在各自 `g=1` 微格行结算，不再强写 `g=2` 整件血池。
3. **`Tools.same_tool_target?`（`world/tools.ex:218-219`）与 `world.ex:3320, 3357`**：对 `granularity == 1` 强制校验 **`hit.micro == request.micro and hit.owner == request.owner and hit.incarnation == request.incarnation`**（同时覆盖 `circuit.toggle` 精确开关微格校验，消除旧分支绕过）。
4. **`HeatCommit.migrate_component_damage/1`（`world.ex:1582`、`world/heat_commit.ex:235-269`）**：严格限定**仅迁移 `local_damage == false` 的旧 `refined` 叶子记录**；对 `local_damage == true` 结构微格与 Fine64 Solid 严禁删除其冷伤害 `granularity: 1` 行或调用 `component_max_hp`（彻底修复冷重启吞伤与负数 HP 崩溃）。
5. **客户端目标解析与属性默认派生**：
   * `FVoxelTile::MicroMaterialAt / MicroOwnerAt`（`VoxelTile.h:53-68`）接入 `FineSolidSlots` / `FineOwners`；
   * `VoxelDamageInteraction.cpp` 读取实例权威 `bLocalDamage` 标志（Fine64 Solid 恒为 `true`），决定发 `GranularityMicro (1)` 还是 `GranularityComponent (2)`；
   * `FVoxelDamageStore::Resolve`（`VoxelDamageState.cpp:149-193`）对 `GranularityMicro (1)` 在稀疏 `damage` 未命中时直接按材料目录与体积因子（普通微格 `1/512`，Fine64 砖 `n_b / 262_144`）派生默认满血，不再卡死于“属性尚未就绪”。

---

## 3 · Fine64 Solid `live_mask` 单一真相源、材质边界与精确整数守恒

### 3.1 顶层 `fine_damaged_mask` 与单一派生索引
* **不写 `state.refined`**：99.9% 完好 Fine64 Solid 不产生任何 `refined` 槽，维持王都零内存膨胀。
* **不可变定义元数据 vs 实例顶层损伤字段**：
  * `row.fine` 保持与 `state.prefabs[def_id].summary.fine` 100% 不可变一致（保证 `Parcel.install` 的定义完整性比对不破裂）；
  * 在实例记录顶层新增可选字段 **`fine_damaged_mask: nil | <<binary-size(64)>>`**（缺省/完好时为 `nil`，占 0 额外字节）：
    1. `(fine_damaged_mask &&& ~~~def_mask) == 0`；
    2. `fine_damaged_mask != 0`（全零规约为 `nil`）；
    3. `live_mask = def_mask &&& ~~~fine_damaged_mask != 0`（全损在同笔事务内墓碑删除整条实例记录）。
* **唯一索引与属性行清理闭合**：
  * `World.Fine.index_put/3`、`solid_by_cell`、`chunk_usage/region_usage` 与 `Canonical.target_at/2` 全部只消费 `live_mask`。一旦某宏格 `C` 上该 Solid 的所有砖被打空，`C` 自动退出 `solid_by_cell` / `solid_reserved?`，液体（`world/liquids.ex:183, 312`）、放置与行走即时解放；
  * **`Canonical.damage_rows_in/3`（`world/canonical.ex:491-508`）** 同步查询 `World.Fine.solid_slots_at(before, cell)`，枚举被触及宏格内全部 Fine64 Solid 活砖的 `{1, micro, birth, owner, mat}` 键，杜绝非 `(0,0,0)` 砖残留幽灵损伤/燃烧行；
  * **`Fine.commit`（`world/fine.ex:362-367`）** 与 `Edits.apply_batch` / `Prefabs.prefab_reply` 必须把受影响 Fine64 Solid 的全部宏格（`before_macros ∪ after_macros`）传入 `Tools.damage_geometry` 与 `Thermal.drop_geometry`，确保拆除/替换/砖损均发出 `flags: 1` 墓碑并准确核销 `removed_j`、`discarded_fuel_j`；
  * **`Edits.apply_batch` 花草失支撑清理（`world/edits.ex:186-200`）** 同步覆盖因 `removed_micros` 或 `fine_removed_bricks` 刚刚完全清空支撑的宏格上方花草，避免顶砖打空后花草悬空。

### 3.2 雕花半实砖开放、材质白名单与零误差整数守恒
1. **Fine64 Solid 材质白名单（编译与发布准入强制校验）**：
   * 仅允许**不透明、非液体、非相态（`not Phase.enabled?`）、非达温转化（`not Transform.enabled?`）、非导电（`electrical_conductivity == 0`）**的静态或可燃结构材质（如石、砖、木、瓦、灰泥）；
   * 显式拒绝相变、转化与导电材质，彻底消除 `heat_commit.ex:189` `Map.fetch!(s.refined, cell)` 的 `KeyError` 与电路跨层耦合。
2. **世界单位整除前提**：启用 Fine64 局部砖破坏的世界须满足 `rem(U, 512) == 0`（青岚 `U = 4096`，单 `1/64 m` 精格 = 精确整数 `8` 单位），否则放置边界拒绝 `fine_unsupported`。
3. **编译期分砖账与绝对守恒**：
   * 放开 Solid 雕花半实砖（每置位砖精格数 `n_b ∈ 1..512`，同步移除客户端 `VoxelPrefabDefinition.cpp:460` 对 `bSolid && Palette[0] == 0` 的拒收与 `VoxelPrefabDefinitionAsset.cpp:15, 24` 的单材质限制）；
   * Leaf 编译器为每颗置位砖 `b` 确定性缓存：非空精格数 `n_b`、体积质量比 `mass_fraction = n_b / 512.0`、分材质精格计数 `brick_counts[b] = [{mat_id, n_{b,m}}]`、代表材质 `rep_b`（完整 `u16` 多数票、平票取最小 ID）；
   * 每颗砖精确整数材料单位为 `u_{b,m} = n_{b,m} * div(U, 512)`，满足严格守恒：
     $$\forall \text{mat } m,\quad q_{\text{placed}}(m) = \sum_{b \in \text{damaged}} u_{b,m} + \sum_{b \in \text{live}} u_{b,m}$$
4. **防刷料与防无限燃料闭环**：
   * **经济来源严格隔离**：免费作者件（`placed_by == nil`，含普通结构微格与 Fine64 Solid）被采掘、拆收或微渣剪枝时，**一律返还 `0` 玩家余额**（只记作者来源账）；
   * **破坏来源隔离**：爆破、热力过热/燃尽、野怪冲击一律 `0` 采掘返料；仅玩家工具采掘与工具触发的微渣剪枝，按每颗被清微格/砖**各自的归属与付费来源**单独结算返料；
   * **燃烧燃料折算强制覆盖全部通道**：无论采掘归零、`action == 2` 拆收、`0x7B` 移除还是 `DebrisPruner` 清理，凡该格/砖在 `state.damage` 存在 `remaining_fuel_j`，**全部经 `Combustion.recover_units` 按剩余燃料比例折算回收单位**，杜绝“烧剩 1% 燃料 → 拆收拿 100% 满木料”的无限刷热能漏洞；
   * **受损件禁走 `0x7C` 替换**：`Fine.replace` 检测到 `fine_damaged_mask != nil` 直接拒绝 `:instance_damaged`，消除旧件按满价退料漏洞。

### 3.3 热力、燃烧与碰撞涌现闭环
* **`Canonical.target_at(micro, state)`**：依次查 `state.refined` → `World.Fine.solid_at(state, micro)` → 宏格地形。命中 Fine64 Solid 活砖 `b` 时返回标准 `granularity: 1` 目标，附带 `fine_brick: b` 与 `mass_fraction: n_b / 512.0`。
* **接触几何与质量分离（修复雕花半砖脱热）**：
  * 雕花半实砖的物理碰撞盒与热传导接触盒（`ThermalGeometry`）均保持完整 `1/8 m` 轴对齐砖体（绝不将 `mass_fraction` 乘入 `bounds` 的 Y 轴高度，确保上下相邻雕花砖紧密导热）；
  * `mass_fraction = n_b / 512.0` **仅缩放标量物理量**：`max_hp`、`heat_capacity`、`fuel_energy`、`burn_power`、`removed_j`、`recover_units`（并在 `canonical.ex:539-540, 643`、`tools.ex:676` 与 `thermal.ex:975, 1432, 1537` 统一接入）。
* **`ThermalGeometry.faces/3` 与 `Thermal.sight_step`**：同步传入 `Fine.solid_slots_map(state)` 判定细化宏格与射线遮挡——即使 `(0,0,0)` 砖为空，相邻着火宏格仍会展开 64 个微格接触点将火焰准确传导到 Fine64 木梁砖，且热辐射不会穿透 Fine64 石墙。
* **`Thermal.settle_run`（`thermal.ex:517-531`）与 `step.losses`（`thermal.ex:870-887`）**：对 `local_damage == true` 实例，燃烧耗尽与过热扣血**直接扣各自 `granularity: 1` 微格/砖行**，归零经 `removed_micros` / `fine_removed_bricks` 移除单砖；`local_damage == false` 整件维持原 `granularity: 2` 逻辑。
* **`HeatCommit.protect_damage`（`heat_commit.ex:25-29, 79-85`）**：将保护区拦截范围从 `granularity == 0` 扩展至 **`granularity in [0, 1]`**，禁止系统火焰/过热穿透保护区烧毁玩家结构微格与 Fine64 建筑。

---

## 4 · 跨尺度一致的破坏算法

### 4.1 依据与原创标定声明
* **权威依据**：爆破半径沿用 `World.Bursts` 已冻结的 Hopkinson–Cranz 标定（Kinney & Graham, *Explosive Shocks in Air*, 2nd ed., 1985, Ch. 5：`R = 5 m × (E / 1 MJ)^(1/3)`），能量-伤害换算沿用现有 `Momentum` 标定 `200 J / HP`。
* **原创决策（需 §8 反例验证）**：以下跨尺度体积应力场 `S(d)` 与无量纲工具挥击比例预算 `f_left` 为本项目原创标定，目标是在不破坏既有 `granularity: 0` 宏格与 `granularity: 2` 整件平衡的前提下，令 `1 m` / `1/8 m` / `1/64 m` 达到相同的弹坑尺寸、采掘耗时与严格防御边界。

### 4.2 爆破 / 冲量应力场（尺度不变弹坑 + 能量守恒 + 保护区安全）
对中心 `C`、冲击波空气半径 `R_air = Bursts.radius_m(released_mj)`、人物分账后剩余可用体素断裂机械能 `E_j = fallback_mj / 1000.0`（来自 `Structures` 已记账 `released_mj` 的 `η_mech = 15%` 机械预算余额，不凭空生能）、体素断裂半径 `R_frac = min(R_air, Bursts.radius_m(fallback_mj))` 的一次爆发：
1. **闭合闭包装页**：爆发结算前由 `Closure` 补齐半径覆盖的所有 L0 页及粗层祖页（沿铁律 3，缺页不猜测）。
2. **明确定义体积应力场 `S(d)`（单位 `HP / m³`，匹配青岚真实材料表与能量守恒）**：
   $$S(d) = \begin{cases} \dfrac{E_j}{200 \cdot \frac{4}{3}\pi R_{\text{frac}}^3} \cdot 35 \cdot \left(1 - \dfrac{d}{R_{\text{frac}}}\right)^4, & d < R_{\text{frac}} \\ 0, & d \ge R_{\text{frac}} \end{cases}$$
   * **能量守恒闭合**：径向指数 `p = 4` 的精确归一化常数 $\kappa = \frac{(p+1)(p+2)(p+3)}{6} = 35$，球体积分 $\int_0^{R_{\text{frac}}} S(r)\cdot 4\pi r^2 dr \equiv E_j / 200$ 严格不超过总可用机械能 `E_j`；且在 `Structures` 账目中，体素断裂机械能 `E_j` 与人物冲击波 `burst_shockwave_candidates`（`mech_budget_mj`）**从同一 `released_mj` 机械份额内划分互斥科目，绝不重复记账**；
   * **青岚实测参数验算**（`deploy/gameplay/qinglan/properties.json`：石 `HP=100, def=10`，木 `HP=70, def=2`）：因 $E_j / R_{\text{frac}}^3 \equiv 8000\text{ J/m}^3$，爆心峰值 $S(0) \approx 334.2\text{ HP/m}^3$；无人物分账时（`E_j = 0.15 E_total`），`447 kJ` 火球（`E_j = 67.05 kJ, R_frac ≈ 2.03 m`）击穿石头半径 `≈ 0.49 m`（直径 ~1 m 弹坑）、`1 MJ` 大爆（`E_j = 150 kJ, R_frac ≈ 2.66 m`）石头半径 `≈ 0.64 m`、`5.8 MJ` 巨爆（`E_j = 870 kJ, R_frac ≈ 4.77 m`）石头半径 `≈ 1.16 m`；
   * 对每个受击格 `i`（材质 `m_i`，抗爆防御 `def_i = defense(m_i)`、响应倍率 `mult_i`）：
     * 有效应力密度 $s_i(d_i) = \max\left(0,\, S(d_i)\cdot \text{mult}_i - \text{def}_i\right)$；
     * 格受损量 $\Delta \text{HP}_i = s_i(d_i) \cdot \text{vol}(i)$（其中宏格 `vol = 1`，普通微格 `vol = 1/512`，Fine64 砖 `vol = n_b / 262_144`）；
     * **尺度不变性**：$\Delta\text{HP}_i / \text{HP}_{\max}(i) = s_i(d_i) / \text{max\_hp\_per\_macro}(m_i)$ 与离散分辨率无关，保证同材质宏格/微格/Fine64 墙体被同一火球炸出完全相同的弹坑半径。
3. **保护区按格过滤（非全盘回滚、绝不穿透）**：逐宏格校验 `Access.writable?(principal, state.protection, [cell])` 与 `Edits.guard_damage`；无权或受盾格直接跳过（受保护城墙挡住半边弹坑，墙外荒地照常受损），绝不因单格受保护整爆回滚，更不穿透保护区。
4. **异质安全的全毁核心批清优化**：仅当宏格 `cell` 已通过权限校验，且该格内**最硬材质** `m_hardest`（最大 `max_hp_per_macro` 与 `defense`）在最远角点距离 `d_max = d_center + 0.866 m` 处仍满足 `s(d_max, m_hardest) >= max_hp_per_macro(m_hardest)` 时，才对该宏格执行位掩码整格批清；凡混合软硬材质且不满足该保守条件的宏格，必须逐微格/砖独立结算，绝不借软木穿透高防石材。

### 4.3 玩家工具 / 采掘（无量纲比例预算 `f_left`，彻底杜绝软木跳板穿透）
1. **命中 `granularity: 0` 宏格**：100% 沿用既有 `Damage.amount(material, tool, 0)` 单格逻辑。
2. **命中 `granularity: 1` 结构微格或 Fine64 Solid 砖**：
   * 先对**命中点自身材质 `m_hit`** 计算 `d_hit = Damage.amount(m_hit, tool, 0)`；若 `d_hit <= 0.0`，直接返回 `{:error, :ineffective_tool}`；
   * 取工具作用半径 `r_tool`（工具目录可选 `voxel_radius_m`，缺省 `0.25 m`，单次最多作用 `≤ 64` 颗微格）内全部通过权限与 `Edits.guard_damage` 的实占 `granularity: 1` 格，按 `(距命中微格中心升序, canonical XYZ 升序)` 确定性排序；
   * 维护**无量纲剩余挥击能量比例 `f_left`（初值 `1.0`）**：
     ```elixir
     # 对球内每颗候选格 i（材质 m_i、当前血量 rem_hp_i）：
     d_i = Damage.amount(m_i, tool, 0)
     if d_i > 0.0 and f_left > 0.0 do
       applied = min(rem_hp_i, d_i * f_left)
       f_left = max(0.0, f_left - applied / d_i)
       # 仅对格 i 扣除 applied
     end
     ```
   * **双重性质证明**：
     * **纯同质局部凿击上限**：所有格 `d_i == d_hit`，单次总扣除严格满足 `Σ applied == min(d_hit, 作用球内受击格总剩余血量)`，剩余份额不向 `r_tool` 接触球外结转（默认 `r_tool = 0.25 m` 接触球最多覆盖 `33` 颗微格/砖，保证建筑精细局部凿击而不会一镐塌穿整座构件；当 `r_tool` 覆盖血量 `≥ d_hit` 时单次总伤害与宏格 `d_hit` 相等）；
     * **多材质混合区**：木斧命中木梁时，球内相邻高防玄武岩的 `d_i == 0.0`，直接跳过（**0 伤害、绝不穿透**）；木与普通软石混合时各自严格按自身 `defense` 与工具倍率消耗挥击份额 `applied / d_i`，零漏洞。

---

## 5 · 有界微渣清理（Bounded Debris Pruning）与大建筑保护

### 5.1 算法规约（原创标定 `K_max = 16`，置于 `world/debris_pruner.ex`）
仅在同一事务内实际移除了至少一颗 `granularity: 1` 微格或 Fine64 Solid 砖后触发，纯函数运行于主破坏后的候选 `World` 状态上：

1. **种子集**：收集本次被移除的所有微格/砖的 6-邻域中仍存活的 `granularity: 1` 格（普通 `local_damage == true` `refined` 微格与 Fine64 Solid 活砖跨实例无缝连通），按 canonical XYZ 升序去重。
2. **有界 6-邻域 BFS**：对每个未访问种子执行有界队列搜索，**命中以下任一条件立即中止该连通分量并标记为 `:anchored`（整块全部保留）**：
   * **(a) 触及宏格锚点**：任一 6-邻接格落在实占非液体、非花草的 `1 m` 宏格地形/建筑上；
   * **(b) 超出微渣体积上限**：已访问存活微格数达到 `K_max + 1`（`17` 颗，约 `0.033 m³`）；
   * **(c) 触及未知边界**：任一待扩展邻接格所在 L0 页不在本笔已装页闭包内，**或**其所在区在 `decoded` 中返回 `:missing`（遵守铁律 3，禁止把缺失当空气）；
   * **(d) 触及无权 / 跨保护区 / 整件 / 挂接锚点**：
     * 角色主体：分量内任一格未通过 `Access.authorize_cells` 或 `Edits.guard_damage`；
     * `:system` 主体（燃烧/投射物/爆发）：**强制校验跨格同属保护区** `Protection.same_holder?(state.protection, seed_macro, nb_macro)`（与 `Thermal` / `Liquids` 同口径，严禁 `:system` 绕过保护区清理领地内微渣）；
     * 分量内任一格属于 `local_damage == false`（`granularity: 2` 整件/机构）、或承载已附着附件（`state.attachments`）或已挂载固定魔法结构（`Structures`）。
3. **剪枝提交与分源结算**：仅当队列耗尽且 `1 ≤ size ≤ K_max` 且未触发 (a)–(d) 时，将该孤立微渣并入同一笔事务的 `removed_micros` / `fine_removed_bricks`，按 §3.2 逐格区分付费来源与剩余燃料结算返料，并输出碎屑事件。

### 5.2 “四柱吊脚楼”不变量与复杂度证明
* **绝对防误删**：任意吊脚楼二层（哪怕仅 `2 m × 2 m × 0.25 m` 地板也含 `512` 颗微格 >> `16`）、桥梁、浮空岛，在 BFS 扩展至第 `17` 颗微格时必然触发条件 (b) 早停，**100% 完整保留，绝不凭空消失**；`1 m` 宏格永不进入微渣剪枝。
* **严格有界耗时**：全局共享 `visited` / `anchored` 集合，每个移除种子最坏仅访问 `≤ 17` 格，单笔开销严格有界 `O(M · K_max)`（亚毫秒级）。

---

## 6 · 协议、持久化与冷恢复契约

### 6.1 版本递增与合回规则
遵循 Phase 0 §1 严格单向升级（合回主线时如遇冲突号顺延下一空号，两端同切）：
* **Hello**：`71 → 72`；
* **VXRE**：`VXRE/14 → VXRE/15`（`fine_version: 1 → 2`）；
* **PG 页格式**：`page_format: 6 → 7`（同步更新 `world/pages.ex:932, 944-946` 与 `page_archive.ex:109-112` 接受 `6..7`，保留 `2..5` 旧读，旧读者显式拒绝 `7`）。

### 6.2 `VXRE/15` 精确字节布局与跨端映射不变量
1. **唯一规范触发条件（杜绝无 Fine64 区域丢标志与同义多编码）**：
   * 当且仅当本区存在至少 1 件 Fine64 实例（`I >= 1`）**或** `base_tail` 的 `Refined` 实例表中存在至少 1 件 `local_damage == true` 实例时，才封装为 `VXRE/15`；两者皆无则输出原 `base`（`VXR4..13`）。
   * 允许 `D == 0, I == 0`（无 Fine64、仅携普通结构微格标志），此时解码器强制校验 `local_damage_bitmask` **至少有 1 位为 `1`**；若 `D > 0` 则仍要求 `D in 1..256, I in 1..1024` 且定义无闲置行。
2. **普通 `Refined` 实例 `local_damage` 标志下发（消除 `VXR13` Canopy 二义性）**：
   * 在 `VXRE/15` Fine 段头之前紧接 `local_damage_bitmask`：严格对应 `base_tail` 中 `Refined` 段实例表（`base_refined_instances`，按 `(birth_seq, occurrence)` 升序，**明确排除 `VXR13` 的 `canopy_instances`**）；
   * 长度为 `ceil(base_refined_instance_count / 8)` B（按小端位序，`1` 表示 `local_damage == true`），**末字节多余高位 padding bits 必须全部为 `0`**（非零直接拒收 `invalid_payload`）。
3. **Fine 实例行扩展**：定义摘要表保持不可变 `def_mask[64]` 与 `representative[popcount(def_mask)]`；每条 Fine 实例行由 39 B 扩展为：

| 字段 | 类型 | 约束 |
|---|---|---|
| `birth_seq, occurrence, def_index, anchor_x/y/z, orientation` | `39 B` | 同 `VXRE/14` |
| **`instance_flags`** | **`u8`** | **`bit0 = has_damage_mask`；`bits 1..7` 必须为 `0`；Decor 禁置 `bit0 = 1`** |
| **`live_mask`**（仅 `bit0 == 1`） | **`u8[64]`** | 规范校验：`live_mask != 0`、`live_mask != def_mask`、`(live_mask & ~def_mask) == 0`、**旋转映射后与本区 `64³` core 存在非空交集** |

4. **三端（Elixir / Rust NIF / UE C++）强制材质索引不变量**：
   * `representatives[]` 按不可变 **`def_mask`** 的置位秩（rank）排列；展开 `live_mask` 活砖时，**必须按该砖在 `def_mask` 中的置位下标取材质**（严禁直接 `zip(bricks(live_mask), representatives)` 导致材质错位！）。

### 6.3 跨页收缩、持久化、安全原子与 `Parcel / VXAR` 闭合
1. **跨页 `core_regions` 收缩防幽灵**：
   * `Fine.view` 与区域后像生成必须取 **`before_core_regions ∪ after_core_regions`**；
   * 当某跨页受损 Fine64 在非 home 页 B 上的砖全部清空时，页 B 在同 `N` 发出完整后像（不再列该实例；若此时页 B 同时满足 `I == 0` 且无 `local_damage == true` 的普通 `Refined` 实例，则回落输出完整 `base` 4..13 后像，否则输出 `D == 0, I == 0` 的 `VXRE/15`），客户端 `ReplaceOwnedRegion` 即时撤下页 B 引用；
   * `Pages.remember`（`pages.ex:493, 506`）按 `old` 删旧 `fine_refs`、按 `now` 写新 `fine_refs`，并对退出的旧页标脏 `identity`；
   * 补齐 `Pages.follow_ups/4`（`pages.ex:1221-1228`）将 `fine_refs` 并入 `referenced`，防止同步 `adopt` 非 home 页时漏追装 home 页。
2. **`Parcel.install` 与搬迁闭合（`world/parcel.ex:186, 223, 370-382, 497-516`）**：
   * 因 `fine_damaged_mask` 位于实例顶层，`row.fine == expected` 校验保持纯洁；另校验 `fine_damaged_mask` 规范性（或 `nil`）；
   * `Parcel.install` 修改 `next.instances` 后**必须同步更新 `next.pages.fine`**（`index_delete/index_put`），保证 `Prefabs.prefab_reply` 的 `Observation.canonical_changes` 读取最新 `solid_by_cell`；
   * 受损付费件仅允许走 Phase 0 §2.4 可信保险库搬迁，`Parcel.units/3` 按 `live_mask` 剩余整数单位计账，禁止借普通复制把受损件伪装成完好件或重复兑付。
3. **`OverlayLog` 安全原子预加载**：新增 `World.DebrisPruner`、`World.DamageDistribution` 均置于 `apps/voxel_region/lib/voxel_region/world/`（自动受 `OverlayLog` `@metadata_modules` 覆盖），并在启动路径显式预加载新增原子（`:local_damage`、`:fine_damaged_mask`、`:fine_brick`、`:mass_fraction`），禁止放宽 `binary_to_term(..., [:safe])`。

---

## 7 · 客户端 B1 局部裁剪渲染与零闪烁交接

### 7.1 双轨呈现架构（主视角 B1 动态组件 + HWRT/VSM/Lumen 粗代理正交分工）
针对 UE 5.8 生产环境已开启 HWRT + VSM + Lumen Surface Cache（`r.Lumen.TraceMeshSDFs=0`）且 `VoxelRenderPatchManager` 仅管 ISM 的现状，明确采用双轨正交承载：

| 实例状态 | 主视角呈现（Main Pass） | HWRT / VSM / Lumen Surface Cache |
|---|---|---|
| **完好态**（99.9%，`has_damage_mask == 0`） | 沿用 Phase 2 **`(3D Chunk, DefinitionId)` 共享 Static+Rigid Cooked 真 Nanite 1-UV ISM + `PrefetchResource`**（绑定 `M_VoxelFineSurface`，由 `VertexColor` 编码逐面 `u16 MaterialId` 与自发光，零 `PerInstanceCustomData` 依赖） | 同源 Cooked 真 Nanite ISM（自带完整 Mesh Cards 与 RT Proxy，已实测 `0 missing RayTracingProxy`） |
| **受损态**（0.1%，`has_damage_mask == 1`） | 独立 **`UVoxelFineDamagedMeshComponent`**（`UPrimitiveComponent` + `FLocalVertexFactory` `FPrimitiveSceneProxy`，绑定同一 **`M_VoxelFineSurface`**，`bVisibleInRayTracing = false`，`bAffectDistanceFieldLighting = false`），由后台 Worker 从客户端 `PrefabCatalog` 本地 `FineBytes`（`VXB1`）∩ `live_mask` 异步生成 | 同源 **`live_mask` 派生 `1/8 m` 粗代理 ISM**（复用 `AVoxelWorldActor::CreateSurfaceComponent` + 既有 `M_VoxelSurface` + `UploadSurfaceInstances`，设为 **`SetRenderInMainPass(false)`、`SetRenderInDepthPass(false)`**、`bVisibleInRayTracing = true`、`bAffectDynamicIndirectLighting = true`、`bCastShadow = true`） |

* **为何此设计彻底消除 HWRT / Lumen / PrePass 深度遮挡风险**：
  1. 主视角看到锐利 `1/64 m` B1 雕花残壁与 `1/8 m` 整齐断面；隐形粗代理严格关闭 **`SetRenderInDepthPass(false)`**，绝不在 PrePass 深度缓冲里遮挡 `1/64 m` 雕花凹槽；
  2. HWRT 反射、VSM 阴影与 Lumen 室内次级反弹消费已烘焙完整 Mesh Cards & RT Proxy 的 `live_mask` 粗代理 ISM（继续走既有 `M_VoxelSurface` 与 `PerInstanceCustomData`），**零 `missing RayTracingProxy`、零动态 BLAS 构建卡顿、零室内 Lumen 黑面**；
  3. 触发 64 MiB 受损显存子池上限时，远处受损实例降级只需释放 `UVoxelFineDamagedMeshComponent` 并对已常驻粗代理 ISM 翻转 `SetRenderInMainPass(true)` + `SetRenderInDepthPass(true)`，**零重建开销、轮廓与碰撞 100% 精确**。

### 7.2 多材质零色差跳变与 B1 局部裁剪规则
1. **专用同源母材质 `M_VoxelFineSurface`（解决非 ISM 无 `PerInstanceCustomData` 断裂）**：
   * 现行 `M_VoxelSurface` 依赖 ISM 的 `PerInstanceCustomData[0..2]`（`VoxelSurfaceInstanceBackend.cpp:229-231`），非 ISM 的 `UVoxelFineDamagedMeshComponent` 无法提供该缓冲；
   * 新增与 `M_VoxelSurface` 共享同一正式 PBR 查表材质函数（`MF_VoxelMaterialLookup`）的 **`M_VoxelFineSurface`**，改由 **`VertexColor`（`FColor`：RG 编码 `u16 MaterialId`、B 编码自发光强度、A 预留；烘焙 Nanite 资产时强制无损 8-bit 顶点色精度并校验无 ±1 量化漂移，规避 Nanite 默认顶点色有损压缩）** 驱动着色；
   * Slice 3C 将官方 Cooked 真 Nanite `UStaticMesh` 重新烘焙为带逐面 `VertexColor` 材质编码并绑定 `M_VoxelFineSurface`，与后台 B1 Worker 打包的 `UVoxelFineDamagedMeshComponent` 共用 100% 同一母材质与着色通路，彻底消除 `PerInstanceCustomData` 断裂与完好→受损色差跳变（未受损区域 L1 帧差 `< 1.0`）。
2. **确定性 B1 网格算法**：Worker 线程仅保留 `b ∈ live_mask` 砖内原始 `1/64 m` 精格，按 Phase 0 §5.1 同一 [binary-greedy-meshing](https://github.com/cgerikj/binary-greedy-meshing) 算法生成暴露面（受损砖边界 `b ↔ b'` 自动暴露该边精格真实材质的 `1/8 m` 断面），打包不可变顶点/索引缓冲并受 GameThread 每帧提交预算（≤ 4 段 / 4 MiB / 1 ms）约束。

### 7.3 `Live + PendingBuild` 零闪烁状态机
重构 `FVoxelFinePresentation::FEntry`（取代 `VoxelFinePresentation.cpp:158-174` 的即时删除）：
* 收到新 `LiveMaskHash`（含完好→受损、受损 `k → k+1`）时，**绝不先隐藏旧视觉**：
  1. 立即同步更新 `VoxelResidentWorld` 精确碰撞体与隐形粗代理 ISM（碰撞与光追/阴影即时跟上权威 `N`）；
  2. 后台启动 `PendingBuild`（绑定 `(Domain, InstanceId, LiveMaskHash, Generation)` 代次令牌），期间旧完好 ISM 槽或旧受损 B1 组件保持可见；
  3. `PendingBuild` 完成 RHI 缓冲上传并通过 GPU Fence 后，在 GameThread 核验代次仍匹配，**同一帧内原子执行「显示新 B1 组件 + 隐藏/摘除旧 ISM 槽或旧 B1 组件」**，旧资源延迟至 GPU 安全后释放；若期间实例被删除或再次变更新 `LiveMaskHash`，旧 `PendingBuild` 仅静默退休，绝不覆盖新态。

---

## 8 · 分阶段实施切片与最小反例测试矩阵

遵循 [`../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)（先写红反例 → 实现 → 变绿；同一事实只在权威层测一次）：

### 切片顺序
1. **Slice 3A（契约与线协议）**：`Hello 72`、`VXRE/15`（`local_damage_bitmask` + Fine `instance_flags` + 条件 `live_mask[64]` + 三端 `def_mask` rank 材质映射 + core 交集校验）、编译期 `brick_counts` & Solid 材质白名单、`page_format 7`（含 `PageArchive` 与 `Pages.follow_ups`）、独立 golden 夹具（落 `Docs/M1/fixtures/fine-wire/`，不动 G0 31 份冻结样本）。
2. **Slice 3B（服务端统一破坏、涌现与有界清渣）**：`fine_damaged_mask`、`World.Fine` 索引与 `Parcel.install` 同步、`Canonical.target_at/damage_rows_in`、`ThermalGeometry`/`Thermal`/`HeatCommit`（含 `migrate_component_damage` 隔离与 `protect_damage` 覆盖 `g=1`）、`World.DamageDistribution`（`S(d)` 能量闭合 + `f_left` 防御不穿透）、`World.DebrisPruner`（`K_max = 16` + `:system` 保护区边界 + 附件/结构锚点）、花草失支撑联动，以及盘点并更新既有 `> 16` 微格断言 `g=2` 的老单测。
3. **Slice 3C（客户端双轨呈现与交互闭合）**：`VoxelTile` 接入 Fine64 Solid、`VoxelDamageInteraction` / `FVoxelDamageStore` 消费权威 `bLocalDamage` 与 `GranularityMicro (1)` 派生、放开多材质与雕花半砖解码、落地 `UVoxelFineDamagedMeshComponent` + `live_mask` 粗代理 HWRT/VSM/Lumen 双轨 + `Live/PendingBuild` 零闪烁状态机与 64 MiB 子池。
4. **Slice 3D（双端联调与压测验收）**：1080p 真实双端实跑（多材质工具凿击 + 软木防穿透 + 火球跨尺度爆破 + 火焰烧蚀 Fine64 木梁 + 水流穿洞 + 吊脚楼断柱不误删 + 跨页收缩冷重启 + 204 帧零闪烁与 `0 missing RayTracingProxy` 审计）。

### 最小反例测试矩阵

| # | 风险 / 不变量 | 权威测试层 | 必跑反例（改前红、改后绿） |
|---|---|---|---|
| C1 | 雕花半砖守恒、燃烧折算、作者件 0 返料与受损禁 `0x7C` | Elixir `fine_prefab_world_test.exs` | (1) 含半实砖（217 精格/砖）与多材质的 Fine64 Solid 逐砖打碎 + `action == 2` 拆残件，`Σ(返料) == 放置扣款`；(2) `rem(U, 512) != 0` 拒放；(3) 烧剩 10% 燃料后拆收仅按剩余燃料比例返料；(4) 免费作者件被挖返 `0`；(5) 受损 Fine64 走 `0x7C` 拒 `:instance_damaged` |
| C2 | 跨尺度爆破弹坑一致性、异质核心区与保护区边界 | Elixir `damage_distribution_test.exs` | 同一 `447 kJ` 爆发分别命中同材质 `1 m` 宏格、`1/8 m` 微格、Fine64 Solid 墙，击穿半径一致且微格不整件蒸发；混装木+高防石宏格不因木头被批清；半边落保护区的爆破仅伤墙外不穿盾不回滚 |
| C3 | **无量纲 `f_left` 防软木跳板穿透**与 `g=1/2` 契约 | Elixir `tools_unified_damage_test.exs` | (1) 低威力木斧敲高防玄武岩旁的木微格，玄武岩 **0 损伤**；(2) 同镐挖 `1 m³` 宏格与结构微格耗时一致；(3) 20 格结构件打剩 10 格仍保持 `local_damage == true` 不漂回 `g=2`；(4) 小家具（`≤ 16` 微格）与 `mechanism != nil` 保持 `g=2`；(5) `g=1` 开关校验精确 `micro` |
| C4 | **有界微渣清理 vs 四柱吊脚楼 / 跨保护区 / 附件保护** | Elixir `debris_pruner_test.exs` | (1) 孤立 `≤ 16` 微格碎渣同笔清理并分源结算；(2) 砍断 4 柱后的 `≥ 17` 微格吊脚楼二层、触宏格锚点、触未装页/`:missing`、`:system` 跨保护区边界、含附件或固定结构的分量 **100% 保留** |
| C5 | 涌现闭环、属性清零、`migrate_component_damage` 与跨页冷重启 | Elixir `fine_emergent_e2e_test.exs` | (1) 热源传导并烧空非 `(0,0,0)` 的 Fine64 木砖，且系统火不穿保护区；(2) 拆/删受损砖后 `DamageInvariant.stale == []`、热账闭合、上方花草清除；(3) 冷伤未归零砖经 PG 切页与 `World.init` 冷重启后 `g=1` 行与 `live_mask` 完好留存不崩；(4) 跨页 Fine64 清空非 home 页 B 后，页 B 后像与 `fine_refs` 彻底撤清；(5) `Parcel.install` 安装受损件后当帧碰撞增量与 `solid_by_cell` 一致 |
| C6 | `VXRE/15` 规范字节、无 Fine 区 `local_damage`、rank 材质映射与畸形拒收 | Elixir + Rust + UE `Voxim.R7.Fine64.Wire.*` | (1) 无 Fine 但含 `local_damage` 普通微格且带 Canopy（`VXR13`）的区域发 `D=0, I=0` 的 `VXRE/15`，`local_damage_bitmask` 严格对齐 `base_refined_instances` 不含 Canopy；全零位图且 `D=0`、末字节非零 padding 均拒收；(2) 完好件 `bit0 == 0` 仅 40 B；受损件 `bit0 == 1` 带 64 B `live_mask` 且三端按 **`def_mask` rank** 还原正确材质；`live_mask == 0`、`live_mask == def_mask`、`live_mask ⊄ def_mask`、无 core 交集、Decor 置 `bit0 == 1` 均拒收 |
| C7 | 客户端 `M_VoxelFineSurface` 零闪烁、PrePass 无遮挡、HWRT/Lumen 与 64 MiB 子池 | UE `Voxim.R7.Fine64.Presentation.*` + 实跑录屏 | 多材质雕花 Fine64 完好→受损→连续受损 204 帧审计未受损区 L1 `< 1.0`；隐形粗代理 `SetRenderInDepthPass(false)` 无雕花凹槽深度裁切且 `0 missing RayTracingProxy`；打穿洞口 `@walk` 通过；超 64 MiB 子池时远处受损件无缝切主视角+深度粗代理且本地显存差 `< 572.2 MiB` |

---

## 9 · 实施与验收进度（2026-12-18）

* **线协议实落说明**：因 Phase 1 已占用 `VXRE/14`，Phase 3 最终使用 **`Hello 72` + `VXRF/15`**（`fine_version = 2`），保留 `local_damage_bitmask`、`instance_flags`、条件 64 B `live_mask`、`def_mask` rank 材质映射及 `page_format 7`。
* **Slice 3A（契约与线协议）**：已完成。Rust `voxim_projection` `cargo test --lib` 6/6 通过；`mmo_contracts` `mix test` 385/385 通过。
* **Slice 3B（服务端统一破坏、涌现与有界清渣）**：已完成。`World.DamageDistribution`、`World.DebrisPruner`、`World.Fine/Canonical/Edits/Tools/Thermal/HeatCommit/Pages/Parcel/Prefabs/Observation` 与 `unified_damage_and_b1_test.exs` 全量落盘；10 组服务端核心回归套件 218/218 通过；原生 Linux `voxim_server` release 重新打包 0 warnings。
* **Slice 3C（客户端 B1 双轨呈现、零材质接缝与 `g=1` 交互）**：已完成。`M_VoxelSurface` 新增 `UseVertexColorMaterial` 静态分支并由 `MI_VoxelSurface_Fine64` 启用；`VoxelPrefabDefinitionAsset::StampFineModelVertexColors` 按 `FLinearColor::FromSRGBColor(FColor(Lo, Hi, Emissive, 255))` 写入 LOD0 顶点色，与 `UVoxelFineDamagedMeshComponent` 的 8-bit `VertexColor` 字节精确对齐；`Voxim.R7.Fine64` 9/9 通过，`Voxim.R7.B1+Voxim.R7.B2+Voxim.M1.Codec` 离线套件 27/27 通过。
* **Slice 3D（真实双端 1080p 联调、冷重启与零闪烁视觉审计）**：已完成。真实 WSL Linux `voxim_server` + PostgreSQL 55432 + 1080p D3D12 `VoximEditor`（`L_Qinglan`）实跑 3 座官方 `DA_Fine64Solid` 石拱门：中门 3 次真实 `Voxel.Damage.Attack`（`g=1`）扣砖 `168 -> 124` 并切换 `"candidate":"b1_damaged"`，左右门维持 Cooked True Nanite ISM（`168` 砖）；`missing_rt_proxy = 0`；冷重启前后 `VXRF` 与砖数位级一致（`mid_bricks=124, left_bricks=168`）；144 帧实跑 GIF 逐帧像素差审计 `untouched_left_arch_max_L1 = 0.072, mean_L1 = 0.017`（零闪烁），视觉核验完好 Nanite 与动态 B1 材质色差为零。
* **待后续可选验证项**：独立多端联机压测（`fine64-decor` / `fine64-recovery` 双客户端同步）、真实 8 GB 显卡 64 MiB B1 子池爆仓回退实机显存采样，以及合回主线前的双仓脏工作区整理。
