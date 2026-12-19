---
status: active
subsystem: magic
created: 2026-12-18
owner: ex_mmo_cluster + Voxim + TheWorldBook
doc_type: architecture-design
review_state: final-v2.1-dual-adversarial-approved
---

# 世界历史溯源与时间系魔法架构设计（World Chronicle & Time-Domain Magic）

> **分类**：跨子系统顶层架构与阶段决策稿（覆盖 `voxel_region`、`data_service`、`mmo_contracts`、`gate_server`、`scene_server`、`npc_server`、`Voxim` 客户端与 `TheWorldBook` 提案边界）。
>
> **状态**：`active`（**v2.1 终审封板**；已完成 **Gemini Neon (XHigh) × Gemini Carbon (High)** 三轮独立源码核实、红队对抗审查与回归封板，累计关闭 4 P0 / 8 P1 / 7 P2 / 5 P3，终审 `0 P0 / 0 P1 / 0 P2` 达成一致；待主创拍板后按 T0–T4 分片立项；**尚未进入编码排期**）。
>
> **前置事实与上游真相源**：
> - 工程铁律与系统正交：[`AGENTS.md`](../../../AGENTS.md)、[`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
> - 现行运行时边界：[`docs/00-current-truth/design/server/voxim-runtime.md`](../../00-current-truth/design/server/voxim-runtime.md)（注：该页魔法目录仍残留旧 v4 表述，本文以现役源码 `Catalog` v6 为准，进入实施切片时同步刷新该页）、[`apps/voxel_region/lib/voxel_region/world/README.md`](../../../apps/voxel_region/lib/voxel_region/world/README.md)
> - 上游世界书正典（唯一物理法则权威）：
>   - [`TheWorldBook/docs/worldbuilding/decisions/2026-11-26-magic-real-object-modulation-v3.md`](../../../../TheWorldBook/docs/worldbuilding/decisions/2026-11-26-magic-real-object-modulation-v3.md)（`WB-PROP-real-object-modulation-v3`）
>   - [`TheWorldBook/docs/worldbuilding/decisions/2026-12-01-magic-rate-coupling-bounds-v1.md`](../../../../TheWorldBook/docs/worldbuilding/decisions/2026-12-01-magic-rate-coupling-bounds-v1.md)（`WB-PROP-rate-coupling-bounds-v1`）
>   - [`TheWorldBook/docs/worldbuilding/decisions/2026-11-04-magic-caster-perception-v2.md`](../../../../TheWorldBook/docs/worldbuilding/decisions/2026-11-04-magic-caster-perception-v2.md) & [`2026-12-01-magic-nonmechanical-penetration-bounds-v4.md`](../../../../TheWorldBook/docs/worldbuilding/decisions/2026-12-01-magic-nonmechanical-penetration-bounds-v4.md)
>   - [`TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md`](../../../../TheWorldBook/docs/2026-11-28-glyph-v3-interface-design.md)（§2.3 速率耦合〈速〉`cpl.rate`）
> - 现行魔法与多世界决策：[`2026-11-28-magic-v3-p2-decision.md`](2026-11-28-magic-v3-p2-decision.md)、[`2026-12-06-magic-p2-ports-and-rules-decision.md`](2026-12-06-magic-p2-ports-and-rules-decision.md)、[`../cross-cutting/2026-12-17-modular-sandbox-world-profile-design.md`](../cross-cutting/2026-12-17-modular-sandbox-world-profile-design.md)、[`../cross-cutting/2026-12-18-magic-sense-field-plan.md`](../cross-cutting/2026-12-18-magic-sense-field-plan.md)
> - 客户端魔法设计及测试规范唯一正文：[`Voxim/Docs/Magic.md`](../../../../Voxim/Docs/Magic.md)、[`Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)

---

## 1. 现状基线、核心定位与正典硬边界

### 1.1 代码与目录现实基线（2026-12-18 逐行源码实核）

在设计“时间系”之前，先锁定三仓已验证的真实代码状态，禁止建立在过时文档或想象能力上：

1. **单写者全局序事务、WAL 压实与多世界身份边界**：
   - `VoxelRegion.World` 是唯一体素写者，全仓 20 余处写入点最终统一经 [`World.Log`](../../../apps/voxel_region/lib/voxel_region/world/log.ex)（`append_log` / `append_journal` + `remember_entry`）追加单调递增序号 `seq`。
   - [`World.Interactions`](../../../apps/voxel_region/lib/voxel_region/world/interactions.ex) 仅在 3 处玩家交互入口（`observation.ex`、`prefabs.ex`、`fine.ex`）生成有界内存摘要（`@limit = 512`，供 `NpcServer.Life` 轮询），每笔只记单代表格且不覆盖 `HeatCommit`/`Liquids`/`Parcel`/`CityConstruction`/`Claims`/`Mechanisms`。**`Interactions` 不能充当完整世界历史采集源。**
   - [`World.PageCut`](../../../apps/voxel_region/lib/voxel_region/world/page_cut.ex) / [`World.PageWriter`](../../../apps/voxel_region/lib/voxel_region/world/page_writer.ex) 在切点发布后会经 `PageStore.collect/4` 物理删除 `seq <= cut_seq` 的 `voxel_overlay_log` 与旧段版本；且 `Pages.extract/2`（[pages.ex:758-764](../../../apps/voxel_region/lib/voxel_region/world/pages.ex#L758-L764)）将稀疏 `overlay`、依赖冷 `RegionStore` 的未压实基线、跨区归属的 `home_instances` 与 `damage`（温度/HP/燃烧态）耦合封装。**现行 `voxel_overlay_log` 与 `PageCut` 段字节均不可直接兼任永久纯拓扑历史库。**
   - [`MmoContracts.WorldProfile`](../../../apps/mmo_contracts/lib/mmo_contracts/world_profile.ex#L238-L260) 中 `sandbox_default` 的默认存储模式是 **`:snapshot_reset`**（并非 `:ephemeral`），且同尺寸平地沙盒（[flat_store.ex:521-526](../../../apps/voxel_region/lib/voxel_region/flat_store.ex#L521-L526)）与同创世包的不同服**共享相同 `content_version`**，`WorldManager.reset_instance/3` 重置后会令 `seq` 回退。**`content_version` 只是地形基线指纹，绝不是世界实例唯一身份。**
   - `state.production_materials`（见 [`deploy/.env.example:76-77`](../../../deploy/.env.example#L76-L77)）的真实语义是“角色余额可持有的全部经济物料”，实含原矿（`15..18, 89, 90`）、散体（`5, 6`）、电路开关（`40, 41`）、聚灵石（`91`），部分配置还含冰/水/花草；同时 `deploy/gameplay/qinglan/properties.json` 中主力精制建材（`46..87`）均带确定性 1:1 返还自身的 `"drops"` 表。
   - `VXPD` 预制件定义当前存放在本地磁盘 `.vxpd` 目录（[`prefab/catalog.ex:28-36`](../../../apps/voxel_region/lib/voxel_region/prefab/catalog.ex#L28-L36)），PostgreSQL 中目前无定义归档表。
2. **速率耦合〈速〉`cpl.rate` 的真实接线进度**：
   - 最新正式目录 v6（`apps/voxel_region/priv/magic/17277807664736b9af6837b1a7b5c9dded80b696b9c340a6ec55b571a2ac510a.json`，38 符号 / 17 信号 / 13 旋钮 / 38 预设）已发布 **`cpl.rate`（index `62` / `0x003e`）** 与旋钮 **`rate.k`（code `1`，`2000..40000 bp`，即 `0.2× ~ 4.0×`）**，`max_cells = 27`，`cooldown_cs = 200`，`adjust_dissipation_j = 500`。
   - 四个目录块的**真实代码接线现状**（经源码核对）：
     - `:combustion_chem`：**已接线**（[thermal.ex:878-880](../../../apps/voxel_region/lib/voxel_region/world/thermal.ex#L878-L880) 缩放燃烧功率，`0.2× ~ 4.0×`）；
     - `:bio_metabolism`：**已接线（仅加速侧 `10001..40000 bp`）**（`Structures.publish_body_repair/1` 驱动自身促愈）；
     - `:mech_dissipation`：**仅接线至有质量魔法飞行物**（[structures.ex:3157-3230](../../../apps/voxel_region/lib/voxel_region/world/structures.ex#L3157-L3230) 与 `momentum.ex`，约定 **`k > 1.0` 为增黏减速、`k <= 1.0` 恒不加速**；不作用于角色 `Movement`，也未接入 `World.Liquids`）；
     - `:thermal_transport`：**目录已声明但热内核尚未消费**（`Thermal` 与 `voxim_thermal` 尚无导热边缩放代码，且 `ThermalWork.geometry` 在无体素编辑时默认复用静态接触边缓存）。
   - 相变系统 [`VoxelRegion.Phase`](../../../apps/voxel_region/lib/voxel_region/phase.ex#L70-L102) 与 `voxim_thermal/src/kernel.rs` 采用**单格单材质 + 斯特藩潜热焓平台**（液态 $T = T_m + \max(0, E - VL)/(VC)$，在 $E \in (0, VL]$ 区间恒温，不存在两相冰水混合体素）。
   - 流体/散体系统 [`VoxelRegion.Liquid`](../../../apps/voxel_region/lib/voxel_region/liquid.ex#L5-L27) 采用过阻尼格点模型（无速度/无动能），侧向阈值区分液体 `{:wetting, t}`（`Phase.liquid?(material)`）与散体 `{:repose, t}`。
3. **物理场主动感知范式**：
   - `sense.field`（index `68`，2026-12-18）已跑通 `caster_action` 感知法术规范路径（$r^3$ 超线性灵能扣费、`cast_waste_j` 闭账、`World.Closure` 精确 XYZ L0 闭包、Gate 单播响应）。

### 1.2 核心定位与世界书正典硬红线（Canon Fence）

依据 `Voxim/Docs/Magic.md` §1 原则 1–3 与上游世界书正典，青岚的“时间系”绝不做玄幻式破法时停或免费回滚，必须死守以下六条不可突破的硬边界：

1. **严禁 `k = 0`（彻底时间静止）与 `k < 0`（物理过程逆转）**：`WB-PROP-real-object-modulation-v3` R1/R2 明确限定速率耦合倍率 $k \in [k_{\min}, k_{\max}]$ 且 **$k_{\min} > 0$**，不能使自发过程反向或越过平衡。
2. **严禁“全共处体积统一时间尺度缩放”**：`WB-PROP-rate-coupling-bounds-v1` 已正式否决方向 C；所有调速必须按真实物理耦合块写明（R4），不得混改世界书标注为 `Unknown` 的静态力学阈值（如散体休止角 `{:repose, _}`）。
3. **严禁免费超感官与绕过正典读史后门**：在 `TheWorldBook` 尚未批准「历史残响感知（P-T1）」之前，`:persistent` 正式世界**严禁向普通玩家开放免费的野外/公共区历史全息透镜**，也严禁让魔法结构直接从历史库读取古代废墟生成实体（既有断桥通行直接使用目录 v6 已发布正典预设 `"semblance_bridge"`）。
4. **严禁通过“回溯”无中生有创造物质、能量、冷焓或刷概率掉落**：任何基于历史模板改写 canonical 体素的操作，必须 100% 消耗施工者真实材料、通过唯一纯准入谓词 `Chronicle.reconstructible_material?/2`（精准放行人工建材、排除原矿/植被/相变体/概率副产物/电路元件/机构核）、且仅写入当前纯空气空位。
5. **领地隐私按当前权威归属硬裁剪**：未获**当前**领主授权的查询，凡触及他人受保护领地全高柱体，无论目标历史时刻 `seq_t` 处于认领前还是施工未封顶期，100% 掩码剔除或显式拒绝，杜绝“施工期时间滑块回拉透视”。
6. **热路径与冷历史严格物理隔离**：历史系统不得同步阻塞 `VoxelRegion.World`、不得因 `Writer` 崩溃销毁 ETS 表连坐 `World`、不得无界堆积 BEAM 邮箱、不得先删 ETS 后写 PG 导致静默丢批、不得延迟 `PageWriter.collect` 清理 `voxel_overlay_log`。

### 1.3 三层正交架构总览

基于上述红线与两轮对抗审查减法收口，系统严格划分为三个职责单一、无隐式耦合的正交层：

```mermaid
flowchart TB
  subgraph Auth["既有权威写路径（零同步阻塞）"]
    W["VoxelRegion.World<br/>单写者事务 seq"]
    WAL["overlay_log + PageCut / PageWriter<br/>运行态 WAL 与分页压实（照常回收）"]
    W --> WAL
  end

  subgraph L1["Layer 1 · 世界历史旁路编年史（纯工程，无 Canon 阻塞）"]
    OWN["Chronicle.TableOwner（零 I/O 常驻宿主）<br/>持有 :ordered_set ETS + 3 单字 :atomics"]
    WR["Chronicle.Writer（独立监督树）<br/>Peek→落库确认→删键，单向 monitor + 冷启对账"]
    DB[("DataService.Chronicle（PostgreSQL）<br/>epochs / events / gaps / definitions / snapshots")]
    RET["Chronicle.Retention（voxel_region 调度 → DataService 落库）<br/>纯事件前向折叠生成 chronicle_topo_v1，再删旧分区"]
    Q["受权只读查询与重放服务<br/>仅服务：运维/创作者/沙盒房主 + 当前领主自有领地查案"]
    W -.O(1) 插入 ETS → 写 latest_seq → CAS 唤醒.-> OWN -->|Peek 批拉 + 确认后删键| WR --> DB --> Q
    RET --> DB
  end

  subgraph L2["Layer 2 · Canon 已批准时间系玩法（零 Canon 阻塞）"]
    L2A["Layer 2A · 速率耦合〈速〉补齐<br/>1) thermal_transport 接入热域（含缓存局部失效与统一导热率入口）<br/>2) mech_dissipation(k>1) 接入 World.Liquids 液体单侧减速"]
    L2B["Layer 2B · 守恒型历史蓝图施工（仅出口 A）<br/>自有领地历史切片 → 纯空气空位差集 + 整件原子 Prefab<br/>走 Access/Closure/PageLoad + reconstructible_material? 实扣"]
    Q -->|自有领地只读施工计划| L2B
    L2B -->|经 Edits / Prefabs 唯一提交| W
    L2A -->|严格 k_min>0 块级调速 + 闭合功率扰乱| W
  end

  subgraph L3["Layer 3 · 世界书提案门禁区（Proposal-Gated，未批禁写）"]
    L3A["P-T1 · 魔法版过去之眼（sense.echo）<br/>待提案界定物理/灵炁信息残响衰减律"]
    L3B["P-T2 · 个体空间闪回 / P-T3 · 生理代谢减速（k<1）<br/>待提案界定空间置换能耗与伤病作用律"]
    L3C["P-T4（延后专项）· 深过冷成核延迟（phase_nucleation）<br/>需独立热内核专项解决单格单材质斯特藩平台边界"]
    Q -.仅在 P-T1 获批后开放野外/公共区魔法感知.-> L3A
  end
```

---

## 2. 证据优先决策与原创决策报备（`AGENTS.md` §2.2）

### 2.1 工业界与学术界先例对照

| 决策项 | 本设计采用方案 | 权威依据 / 先例 | 与本项目约束的对应与取舍 |
| --- | --- | --- | --- |
| 运行态 WAL 与永久历史库分离 | 保留 `overlay_log + PageCut` 负责冷启恢复；旁路构建独立只读 `Chronicle` 投影（CQRS） | Martin Fowler, [*Event Sourcing*](https://martinfowler.com/eaaDev/EventSourcing.html) & [*CQRS*](https://martinfowler.com/bliki/CQRS.html)；PostgreSQL 官方文档 [*Chapter 28 WAL* / *Chapter 47 Logical Decoding*](https://www.postgresql.org/docs/current/logicaldecoding.html) | 吸取 PG Logical Replication Slot 慢消费导致 WAL 爆盘的运维教训：**绝不阻塞 `PageWriter.collect` 回收 WAL**；慢消费或压实断电时显式写入 `chronicle_gap`。 |
| 常驻 ETS 宿主 + Peek-Commit-Delete + 单调序号推导缺口 | 零 I/O `TableOwner` 持有 `:ordered_set` ETS + 3 个单字 `:atomics`；`Writer` 先 peek 并由 `seq > prev + 1` 自动推导一切穿插缺口，PG 事务确认后再删 ETS 键 | Erlang/OTP 官方文档 [`:atomics`](https://www.erlang.org/doc/apps/erts/atomics.html) / [`:ets`](https://www.erlang.org/doc/apps/stdlib/ets.html)；[Erlang Efficiency Guide — Processes & Mailboxes](https://www.erlang.org/doc/system/eff_guide_processes.html) | 同时杜绝 BEAM Mailbox OOM、`Writer` 崩溃删表连坐 `World`、DB 异常先删键静默丢批、双原子槽穿插假缺口与丢唤醒 5 类并发隐患。 |
| 体素审计批写与内容寻址自包含归档 | 异步批量 `INSERT` + 整数编码 + `voxel_chronicle_definitions` 内容寻址归档 `.vxpd` 字节 | Minecraft [PlayPro/CoreProtect](https://github.com/PlayPro/CoreProtect)；[QuiltServerTools/Ledger](https://github.com/QuiltServerTools/Ledger)；Git 内容寻址不可变对象思想 | 复用异步批写与紧凑存储经验；PG 历史库 100% 自包含解码 Prefab 几何；**严禁**对普通玩家开放免费方块回滚。 |
| 导热速率耦合（`thermal_transport`）与局部几何缓存失效 | 单一纯函数 `effective_conductivity/3` 供全热域消费；按 `prev_transport_mods` 差集对变动格及六邻执行 `ThermalWork.drop` 重算并同步 `ThermalDomain` | Onsager (1931) 互易关系；Patankar *Numerical Heat Transfer and Fluid Flow*；本仓 [`thermal_work.ex:192`](../../../apps/voxel_region/lib/voxel_region/thermal_work.ex#L192) 与 `voxim_thermal/src/kernel.rs` | 保证 $g_{ab} = g_{ba} > 0$、`stable_dt` 自动稳定、热账闭差为 0，同时确保无体素挖放时施放当拍立即生效、撤场下一拍精确恢复 `1.0×` 且附件扣减一致。 |
| 液体黏滞减速（`Liquids × mech_dissipation`） | 仅作用于液体 `Phase.liquid?(material)`（`{:wetting, _}`）且仅 `k_edge > 1.0` 时缩放单拍流率 `max(1, round(raw_flow / k_edge))`，沿用 `Phase.portions/3` 整数搬运 | `WB-PROP-rate-coupling-bounds-v1` 近平衡线性耗散体制；本仓 [`liquid.ex:24`](../../../apps/voxel_region/lib/voxel_region/liquid.ex#L24) CFL 稳定界与 [`phase.ex`](../../../apps/voxel_region/lib/voxel_region/phase.ex) 定点守恒 | 严格不放大 CFL 外流上限（防止负水量/棋盘震荡），不触碰散体 `{:repose, _}` 休止角 Unknown 边界，以 `1` 单位保底收敛确保静水平衡面零篡改。 |

### 2.2 原创决策报备

以下两项设计在外部公开体系中无直接等价先例，显式标为**原创决策**（开工前须由用户确认）：

1. **「常驻零 I/O ETS 宿主 + 单调序号自推导缺口 + Peek-Commit-Delete 旁路投影」**：
   - **检索范围**：PostgreSQL Logical Decoding、Kafka/Debezium CDC、Minecraft CoreProtect/Ledger、Elixir Broadway/GenStage。
   - **取舍理由**：单写者体素服在线可用性高于历史完整性；单消费者只需借助 `seq` 严格 `+1` 的自然数据流不变量即可精确推导出任意穿插缺口，无需维护脆弱的双原子槽 `[drop_from, drop_to]`。
   - **风险与验证**：极端 PG 故障期间丢失区间只能靠邻近快照对比；通过 2.1 穿插丢弃单测与 2.2 PG 挂起 + 强杀 `Writer` 故障注入测试验证零连坐、零假缺口、零丢批。
2. **「当前领地硬裁剪 + `reconstructible_material?` 白名单纯空气空位施工重修（Layer 2B）」**：
   - **检索范围**：CoreProtect Rollback、Space Engineers Projector、本仓 CityPlanner P4 草案。
   - **取舍理由**：按“当前 `Protection` 归属”一刀切裁剪历史，封堵施工期回拉与先建后认领泄密；严格用物理/经济标签谓词过滤施工材质并限定纯空气与整件原子 Prefab，结构性杜绝原矿/概率副产物/冷焓/电路上限/卡人五类漏洞。
   - **风险与验证**：被毁建筑残留半格微槽或半拆 Prefab 需玩家清理后方可自动补齐；通过 2.1/2.2 全部对抗反例验证。

---

## 3. 系统正交自查清单（开工前必过）

对照 [`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md) §3 四项必答：

1. **对外承诺哪些不变量？有没有时间性不变量？谁来维护？**
   - **不变量 1（单写者隔离、ETS 永存与内存硬上界）**：`Chronicle.TableOwner`（零 I/O 常驻进程）持有 ETS 表与 3 个单字 `:atomics`，`Writer` 崩溃绝不毁表连坐 `World`；生产者侧水位检查物理封顶 ETS 槽数 $\le M$ 且邮箱深度 $\le 1$；`Writer` 仅在 PG 事务确认后删键。
   - **不变量 2（纪元隔离与冷启连续性 — 时间性不变量）**：所有历史数据按 `(world_id, instance_epoch)` 强隔离；`Chronicle.Writer` 单向 `Process.monitor(world_pid)` 维护活性，启动或重连时立即将 PG `MAX(seq)` 与 `World` 冷启 `safe_prefix` 对账，压实断层即刻落盘 `:world_restart_pruned`。
   - **不变量 3（纯事件折叠切片与分区淘汰 — 时间性不变量）**：由 `voxel_region` 侧独立调度进程 `Chronicle.Retention` 驱动纯函数折叠并通过 `DataService` 落库（严守铁律 6：`data_service` 不反向依赖 `voxel_region`），严格按「先落盘校验新 `chronicle_topo_v1` 切片（传递 `has_gap`）→ 再 `DROP` 该切点前过期明细日分区」执行；`.vxpd` 字节随首次引用归档至 PG `voxel_chronicle_definitions` 永久自包含。
   - **不变量 4（多世界存储门禁与幽灵显示租约 — 时间性不变量）**：仅 `WorldProfile.isolation.storage_mode == :persistent` 默认启用 PG Chronicle（`:snapshot_reset` 与 `:ephemeral` 默认关闭）；客户端只读幽灵预览绑定服务端与客户端双侧有限 TTL（30 s）及离区/断线自动回收。
   - **不变量 5（冷页驻留、导热缓存一致性与守恒不变量）**：Layer 2B 必须过 `Access` + `World.Closure` + `PageLoad.gate/3`（绝不把卸载冷页当空气）；`World.Thermal` 每拍按 `prev_transport_mods` 差集触发局部 `ThermalWork.drop` 保证调速即时生效且撤场归 `1.0×` 不残留。
2. **依赖其他系统的什么行为？是显式契约还是隐式假设？**
   - 依赖 `World.Log` 单一提交出口按严格 `+1` 递增的 `seq` 产出事件 —— **显式契约**（任何跳号即自动推导为 `chronicle_gap`）。
   - 依赖 `World.Structures.rate_modifiers/1` 产出已按 `[k_min, k_max]` 钳制且经 `Protection` 过滤的当拍倍率表 —— **显式契约**。
   - 依赖 `VoxelRegion.Chronicle.reconstructible_material?/2` 单一准入谓词 —— **显式契约**。
3. **会不会让本应正交的系统产生隐藏耦合？**
   - `data_service` 只提供无业务语义的表持久化与查询（严守铁律 4/6），纯拓扑折叠与材质准入逻辑归 `mmo_contracts` / `voxel_region`；
   - `Chronicle.Retention` 纯事件前向折叠切片不读 `World` 内存、不唤醒已卸载冷页；
   - 关停或升级 `Chronicle` 对 `World`、`PageCut`、`Scene`、`NpcServer`、`Magic` 零影响；`World.Interactions` 原 512 条窗口契约零改动；T3 与 T0–T2 完全正交可独立并行。
4. **因果证据纪律**：
   - 遇到历史残缺时，先核对 `voxel_chronicle_gaps`、`snapshot.has_gap`、`instance_epoch` 与 `Protection` 裁剪掩码，区分“背压/压实缺口、连续态过滤、还是他人领地隐私裁剪”。

---

## 4. Layer 1 详细设计：世界历史旁路编年史（World Chronicle）

### 4.1 职责定位与合法消费主体（P-T1 获批前硬边界）

`World Chronicle` 是与运行态 WAL 完全解耦的只增不改（Append-Only）世界历史归档与只读重放系统。为严守 `TheWorldBook` 感知正典、避免架空未来魔法 `sense.echo`（P-T1），在 **P-T1 获批前**，查询权限严格限定为两类主体：
1. **运维 / 创作者 / 沙盒房主（带显式开关）**：用于城市演化延时摄影、AI 自治行为（`npc_server`）建造溯源分析、全服审计与宣传素材制作；
2. **正式世界当前领地持有者 / 授权同公会成员（仅限自有领地内）**：用于领地治安查案（Griefing Audit）与灾后历史蓝图重修（Layer 2B）。
- **明确禁止**：在 P-T1 未获世界书批准前，**禁止**向 `:persistent` 正式世界的普通玩家开放野外或公共区域的免费 3D 全息考古透镜。

### 4.2 采集出口与过滤规则（全提交点覆盖，不依赖 `World.Interactions`）

**采集唯一出口**：挂接在 `VoxelRegion.World.Log` 的唯一成功提交点（覆盖全仓 20 余处写入入口：`Tools`、`Prefabs`、`Fine`、`Edits`、`HeatCommit`、`Liquids`、`Phases`、`Parcel`、`CityConstruction`、`Claims`、`Beacons`、`Mechanisms`、`AirwayClearance`），不再强行复用仅覆盖 3 处且只记单格的 `World.Interactions`。

- 提交点直接从本笔已提交事务提取紧凑 **`ChronicleDelta`**（前向重放以 `after_state` 为唯一权威，已持有 `before` 态的调用路径可附带旧材质供人类审计展示）；若事务新引用了任何 Prefab / Fine64 `definition_id`，同步把对应 `.vxpd` 原字节（仅当本纪元首次出现，进程内小 Set 去重）随批次投递归档：

| 类别 | 是否进入 Chronicle | 采集粒度与过滤红线 |
| --- | --- | --- |
| **人工/作者离散拓扑变更**（挖/放/换材、Prefab 放拆换、Fine64 放拆、地块安装、城市施工、航道清障） | **必录** | 按事务聚合，记录 `(seq, at_ms, actor_cid, actor_kind, cause, affected_regions, box_lo/hi, compact_ops)`；Prefab/Fine64 记录完整实例变化（`instance_id, definition_id, anchor, orientation, op: :add | :remove`）。 |
| **物理/环境引发的离散材质跳变**（烧毁变空气、冶炼换材、冰水/岩浆相变换材、**液体/岩浆首次淹没空气或彻底干涸变空气、冲毁植被**） | **必录（同事务压缩）** | `actor_cid = 0`，`cause = :fire_burnout | :transform | :phase_change | :liquid_topology | :explosion`；同事务同区域同材质变化经 RLE/紧凑格表压缩，严禁拆成逐格独立 SQL 行。 |
| **重大领地与世界里程碑事件**（`E ≥ 25 kJ` 魔法大爆发摘要、领地认领/易主/冻结、信标建拆、动态机构建拆） | **必录（轻量事件行）** | 低频高价值叙事锚点，独立 `cause` 编码，供编年史时间轴定位。 |
| **一切高频连续态变化**（逐 500 ms 热传导温度变化、未破格 HP 磨损、电路电流波动、**纯 `liquid_units` 非零水位涨落（`1..999` 未发生材质跳变）**、广播专用字段 `liquid_falls / casts / operation / bursts`） | **严禁录入** | 彻底剔除 99% 高频噪音；不写入事件行，也不影响下方 `prev_emitted_seq` 链的连续性判定。 |

> **关键细节防假缺口**：并非每笔 `World` `seq` 都包含离散拓扑变更（大量 `thermal_tick` / `liquid_tick` / 经济事务是纯连续态或非拓扑提交）。若 `Writer` 单纯按 `seq > prev + 1` 判缺口，会把被有意过滤掉的非拓扑 `seq` 误判为丢数缺口！
> **零状态极简解**：每条入槽的 `ChronicleDelta` 携带 **`prev_emitted_seq`**（`World` 单写者进程内维护的一个整数：上一笔**有意产出 Chronicle 事件**的 `seq`；冷启时初始化为当前加载切点 `safe_prefix`——新纪元首启恰为 `base_seq`，中途重启则随 `replay_log` 自然推进）。
> - 当 `Writer` 读到 `{seq, prev_emitted_seq, delta}`：若 `prev_emitted_seq <= last_persisted_seq`，说明两笔之间**没有任何被丢弃的拓扑事件**（跳过的 `seq` 全是有意过滤的非拓扑事务或已落盘幂等项）；若 `prev_emitted_seq > last_persisted_seq`，则精确落盘缺口 **`[last_persisted_seq + 1, prev_emitted_seq]`**！
> - **零假缺口、零非拓扑占位行、零双原子槽竞态！**

### 4.3 常驻零 I/O ETS 宿主、Peek-Commit-Delete 与零漏唤醒协议

```mermaid
sequenceDiagram
  participant W as VoxelRegion.World（单写者）
  participant O as Chronicle.TableOwner（零 I/O 常驻宿主）<br/>ETS(:ordered_set) + 3单字 :atomics
  participant WR as Chronicle.Writer（独立监督树）
  participant PG as DataService.Chronicle（PostgreSQL）

  Note over W,WR: O 归属顶层 Supervisor 永不做 I/O；WR 单向 monitor(W)，WR 崩溃绝不删 ETS 表
  W->>W: 1. 事务提交 overlay_log 成功（seq=N），若含需录事件：
  W->>O: 2. 读 :atomics in_flight 与上限 M
  alt in_flight < M
    W->>O: 3a. 先 :ets.insert({N, prev_emitted_seq, delta})，再 in_flight + 1
    W->>O: 3b. 置 latest_emitted_seq = N，更新本进程 prev_emitted_seq = N
    W--)WR: 3c. CAS(wake_flag, 0→1) == :ok 时发 1 条 :wake（邮箱深度恒 ≤ 1）
  else in_flight >= M（尾丢弃，零 ETS 写、零 send）
    W->>O: 3'. 仅更新 latest_emitted_seq = N 与本进程 prev_emitted_seq = N
  end
  WR->>O: 4. 收到 :wake 或定时：按 seq 升序 Peek 最多 B 条（绝不提前删键！）
  WR->>WR: 5. 逐条比对 prev_emitted_seq 与 last_persisted_seq，精确推导任意穿插缺口
  WR->>PG: 6. 单笔 PG 事务提交 events + gaps + 新增 definitions
  PG-->>WR: :ok（确认持久化！）
  WR->>O: 7. 事务成功后才 :ets.delete 已提交键并 in_flight - B，推进 last_persisted_seq
  Note over WR,O: 排空 ETS 后：读 latest = latest_emitted_seq → 二次核对 :ets.first == :$end_of_table<br/>若 latest > last_persisted_seq 则落盘尾丢弃缺口 [last_persisted_seq+1, latest] 并同步推进 last_persisted_seq = latest；<br/>入睡前先置 wake_flag=0 再复查 :ets.first，零漏唤醒
```

**五项并发与崩溃一致性证明**：
1. **永不连坐 `World`**：`:ets` 表由永不执行 DB/网络 I/O 的 `Chronicle.TableOwner` 持有；`Chronicle.Writer` 任意崩溃重启期间，表始终存活，`World` 写槽永不抛 `:badarg`。
2. **DB 报错永不静默丢批**：严格遵循 **Peek → PG 事务确认 → `:ets.delete`** 顺序。若第 6 步 PG 报错重启，原批次仍完好留在 `:ordered_set` ETS 中，重启后幂等重试（`ON CONFLICT DO NOTHING`）。
3. **穿插丢弃零假缺口、尾丢弃零竞态**：依托单写者 `prev_emitted_seq` 链表指针精确捕捉任何穿插尾丢弃缺口（已入槽的 `4101..4200` 绝不会被错标为缺口）；生产者严格遵守“先 `:ets.insert` → 再写 `latest_emitted_seq`”，消费者严格遵守“先读 `latest` → 再验 ETS 为空”，尾缺口落盘成功后立即推进 `last_persisted_seq = latest` 防止下笔重复判缺口，保证飞行中写入绝不会被误判为尾缺口。
4. **零漏唤醒与邮箱深度 $\le 1$**：生产者“先插 ETS → 再 `CAS(wake_flag, 0→1)` 发 `:wake`”；消费者入睡前“先置 `wake_flag = 0` → 再二次检查 `:ets.first` 非空则继续拉取”，彻底消除丢通知死锁，且无论 PG 挂起多久邮箱深度恒 $\le 1$。
5. **冷启对账与压实窗口诚实语义**：`PageCut` 与 `PageWriter.collect/4` 照常清理 `overlay_log`。`Writer` 启动/重连 `World` 时立即核对 PG 当前纪元 `MAX(seq)` 与 `World` 冷启恢复起点 `safe_prefix`：凡 `safe_prefix > max_seq`，立刻落盘 `voxel_chronicle_gaps(max_seq + 1, safe_prefix, :world_restart_pruned)`，并将对账基线同步置为 `last_persisted_seq = max(max_seq, safe_prefix)`（与 `World` 冷启 `prev_emitted_seq = safe_prefix` 精确咬合）；未压实后缀（`seq > safe_prefix`）随 `World.Log.replay_log/1` 幂等补投。

### 4.4 存储 Schema 与多世界纪元隔离（PostgreSQL，归属 `DataService`）

所有 Chronicle 表严禁拿 `content_version` 当世界主键，统一以 **`(world_id, instance_epoch)`** 作为强隔离世界实例键，空间索引采用完整 3D `L0 region (rx, ry, rz)`（铁律 11）；`data_service` 只负责存储与查询，不反向引用 `voxel_region`（铁律 6）：

1. **`voxel_chronicle_epochs`（世界纪元元数据表）**：
   - 主键：`(world_id, instance_epoch)`
   - 字段：`content_version: bigint`、`storage_mode: smallint`、`base_seq: bigint`、`started_at_ms: bigint`、`ended_at_ms: bigint | null`、`reset_reason: text | null`
   - 契约：仅 `WorldProfile.isolation.storage_mode == :persistent` 默认启用 PG Chronicle；`:snapshot_reset` 与 `:ephemeral` 默认关闭（若显式开启，每次 `WorldManager.reset_instance/3` 必须封存旧纪元并递增 `instance_epoch`）。
2. **`voxel_chronicle_events`（离散变更事件表，按日时间分区）**：
   - 主键：`(world_id, instance_epoch, seq, ordinal)`
   - 3D 空间索引：`(world_id, instance_epoch, rx, ry, rz, seq DESC)`
   - 行为者索引：`(world_id, instance_epoch, actor_cid, seq DESC)`（打通 `NpcServer` Hindsight 溯源）
   - 核心字段：`at_ms: bigint`、`actor_cid: bigint`、`actor_kind: smallint`、`cause: smallint`、`box_lo/hi`、`payload: bytea`（zstd 压缩紧凑差集）。
3. **`voxel_chronicle_gaps`（显式缺口墓碑表）**：
   - 主键：`(world_id, instance_epoch, from_seq)`，字段：`to_seq: bigint`、`recorded_at_ms: bigint`、`reason: smallint`（`:queue_overflow | :db_error | :world_restart_pruned`）。
4. **`voxel_chronicle_definitions`（内容寻址 `.vxpd` 不可变归档表）**：
   - 主键：`definition_id: bytea`（32 B SHA-256），字段：`vxpd_bytes: bytea`、`first_seen_at_ms: bigint`。
   - `Chronicle.Writer` 首次见到某 `definition_id` 时以 `ON CONFLICT DO NOTHING` 归档 `.vxpd` 原字节（单件仅数 KB），确保 PG 历史库 100% 自包含、不依赖本地磁盘 `.vxpd` 文件长期留存，彻底消除“缺定义占位符”或跨 App GC 锁。
5. **`voxel_chronicle_snapshots`（独立纯拓扑周期区域切片表）**：
   - **纯事件前向折叠生成（零 `World` 内存依赖、零冷页唤醒）**：由 `voxel_region` 侧独立调度进程 `Chronicle.Retention` 针对周期内有新事件的活跃 L0 区域，从 PG 读取 `prev_snapshot`（无则为空覆盖）+ `(prev_cut_seq, target_cut_seq]` 区间事件 + `voxel_chronicle_definitions`，经纯函数前向折叠产出 **`chronicle_topo_v1`**（相对纪元 `seq=0` 冷 `RegionStore` 基底的纯拓扑覆盖：宏格材质、细化槽、附件槽及足迹触及该区的完整自包含 Prefab/Fine64 实例记录，彻底不含 `damage` 连续属性），并携带 **`has_gap: boolean`**（若折叠区间命中任何 `voxel_chronicle_gaps` 必须如实透传为 `true`，绝不洗白！）。
   - **淘汰硬顺序**：`Chronicle.Retention` 严格先落盘并校验全部活跃区最新切片，再 `DROP` 该切点之前的过期事件日分区。
   - **任意历史时刻 `seq_t` 还原**：`冷 RegionStore(content_version) seq=0 基底` + `最近一张 cut_seq <= seq_t 的 chronicle_topo_v1 覆盖` + `前向重放 (cut_seq, seq_t] 离散事件`。

### 4.5 隐私裁剪与防 DoS 查询硬预算

- **基于当前权威 `Protection` 的一刀切全高柱体硬裁剪**：
  - 查询时按**当前时刻 `Current` 的 `Protection` 权威表**核对查询盒涉及的全部宏格：
    - 凡属于非当前授权持有者（`not Protection.permitted?(current_protection, viewer_holders, [cell])`）的受保护全高柱体，**无论历史时刻 `seq_t` 处于认领前（`< created_seq`）还是敌方施工未封顶期**，该柱体内一切历史几何、事件行、事件计数、时间戳与包围盒 100% 掩码剔除；若整个查询盒均位于未授权他人领地内，直接返回 `{:error, :protected_area}`。
- **查询硬预算（信任边界一次校验）**：
  - 单次查询包围盒硬上限：`≤ 16³ m`（跨 L0 区域数 `≤ 8`）；
  - 单次事件列表返回上限：`≤ 100` 条（游标分页）；
  - 单角色限频：每 `3 s` 至多 1 次历史查询；同时至多持有 1 份活跃只读幽灵预览（30 s TTL）。

---

## 5. Layer 2 详细设计：世界书已批准边界内的时间系魔法

### 5.1 Layer 2A：速率耦合〈速〉（`cpl.rate`）补齐（零 Canon 阻塞）

> **减法收口**：移除与现役单格单材质斯特藩潜热平台冲突的 `phase_nucleation`（迁入 Layer 3 `P-T4`）。T3 精准落地两项与现役求解器 100% 兼容、闭账闭合的速率耦合能力：

#### 1. 补齐已入目录却尚未接线的 `cpl.rate(thermal_transport)`（导热桥 / 隔热膜）
- **局部几何缓存失效（修复 `ThermalWork.geometry` 静态缓存盲区）**：
  - 在 `ThermalWork` 维护 `prev_transport_mods :: %{cell => k_cell}`（对齐 `combustion_chem` 的 `work.rate_modulated` 恢复模式）；
  - 每热拍消费 [`Structures.rate_modifiers/1`](../../../apps/voxel_region/lib/voxel_region/world/structures.ex#L1475-L1511) 产出的 `:thermal_transport` 单格倍率表（已完成多结构乘积钳制 `[0.2, 4.0]`、`max_cells = 27` 与 `Protection` 边界过滤），与 `prev_transport_mods` 逐格求差集（包含新覆盖、倍率变化超过容差、以及**刚终止归 `1.0` 的格**）；
  - 对差集中的每个宏格及其 6 邻格（单结构至多 $27 \times 7 \le 189$ 格）调用 `ThermalWork.drop`，并在 `ThermalWork.refresh` 显式置 `rebuild? = true`，强制重算接触边并同步至 Rust `ThermalDomain.sync` + `reindex`，保证**无体素挖放时施放当拍立即生效、撤场下一拍导热率精确归 `1.0×` 零残留**。
- **单一等效导热率纯函数（防附件扣减负电导）**：
  - 抽出唯一纯函数 `effective_conductivity(transport_mods, cell, mat) = Map.get(transport_mods, cell, 1.0) * k_mat`，统一供给 `ThermalGeometry`、`ThermalAttachments`（含薄片遮挡 `subtract_contact`）、`structure_terms` 与 `body_contacts` 四处，代入原有调和平均 $g_{ab} = 2A / (L_a / k_a + L_b / k_b)$；
  - 严格保持 $g_{ab} = g_{ba} > 0$（Onsager 互易、熵产非负、平衡态不变）、`kernel.rs::stable_dt` 自适配防发散、热账闭差恒为 `0`。
- **闭合扰乱反噬功率（零 NIF 侵入，满足 Canon R5）**：
  - 按共处格关联接触边与当拍节点温度计算瞬时导热吞吐功率：
    $$P_{\text{cond}} = \sum_{e=(a,b) \cap \text{cells}} g_{ab} \cdot |T_a - T_b| \quad (\text{W})$$
    乘 `disturbance_per_kw / 1000` 统一喂入既有 `Structures.rate_disturbance_env/4`。

#### 2. `cpl.rate(mech_dissipation)` 扩展接入 `World.Liquids`（液体黏滞减速坝）
- **四项硬规约（与 `momentum.ex` 同向、保 CFL 稳定、保静水平衡、闭合反噬）**：
  1. **仅作用于液体，显式排除散体**：仅对 `Phase.liquid?(material)`（侧向阈值 `{:wetting, t}`）生效；散体 `{:repose, t}` 100% 跳过，不触碰世界书休止角 Unknown 边界。
  2. **跨格边合成与单侧减速（杜绝超 CFL 爆格）**：直接消费 `Structures.rate_modifiers/1` 的 `:mech_dissipation` 单格倍率，源格 `src` → 邻格 `dst` 的跨格边倍率取 **`k_edge = max(k_src, k_dst)`**：
     - **`k_edge <= 1.0`**：不改变流率（严守 [`liquid.ex:24`](../../../apps/voxel_region/lib/voxel_region/liquid.ex#L24) `div(abs(diff) - head, 8)` CFL 稳定上界）；
     - **`k_edge > 1.0`**：仅对原正向通量 `raw_flow > 0` 缩放为 **`damped_flow = max(1, round(raw_flow / k_edge))`**（`raw_flow == 0` 恒为 `0`，绝不击穿润湿门槛 `{:wetting, t}`）。
  3. **守恒与平衡态证明**：搬运仍 100% 走 [`Phase.portions/3`](../../../apps/voxel_region/lib/voxel_region/phase.ex#L120) 整数定点累计取整（总液体单位、总焓、总完整度、总燃料精确闭差 = 0）；大流量洪流/岩浆（`raw_flow = 50..125`）在 `k = 4.0` 下精准减速至 `1/4`，尾段残余（`1..3`）以 `1` 保底收口确保有限拍抵达完全相同的静水压平衡面（零假台阶，严守 Canon R2）。
  4. **闭合水头耗散扰乱功率（无虚构动能项，满足 Canon R5）**：
     - 对每条被阻滞的边，记阻滞体积 $\Delta V = \frac{\text{raw\_flow} - \text{damped\_flow}}{\text{capacity}}$（$\text{m}^3$）、目录密度 $\rho = \text{density\_kg\_m3}$、$g = 9.81\,\text{m/s}^2$、步长 $\Delta t = \text{step\_seconds}$，按水头差 $\Delta h$（重力下落步 $\Delta h = 1.0\,\text{m}$；同层侧流步静水头 $\Delta h = \frac{|q_a - q_b|}{2 \cdot \text{capacity}}\,\text{m}$）计算瞬时阻滞功率：
       $$P_{\text{liq}} = \frac{\rho \cdot g \cdot \Delta h \cdot \Delta V}{\Delta t} \quad (\text{W})$$
       液体趋静时 $\Delta V \to 0 \Rightarrow P_{\text{liq}} \to 0$；按覆盖结构权重分摊喂入 `rate_disturbance_env/4`（乘 `disturbance_per_kw / 1000`）。

---

### 5.2 Layer 2B：守恒型「历史蓝图施工重修」（Chronicle Reconstruction — 仅实体付费出口）

> **减法收口**：彻底删除出口 B（任意体素差集拟态结构），断桥通行统一使用目录 v6 既有正典预设 `"semblance_bridge"`。Layer 2B 仅保留**自有领地内守恒付费历史重修**这一唯一干净路径。

```mermaid
flowchart LR
  O["当前领主 / 授权同公会成员<br/>（距选区盒最近点 ≤ 8 m）"] -->|1. 指定自有领地内 3D 盒 ≤16³m + 目标 seq_t| Q["Chronicle 只读切片器"]
  Q -->|2. 异步 Definitions 展开候选 Prefab 足迹<br/>+ Access/Closure/PageLoad 装齐全部触及 L0 冷页| Cur["读取真实 Current 态（禁把冷页当空气）"]
  Cur -->|3. 构造 ChronicleBuildPlan：<br/>① 普通宏格：Current==Air & reconstructible_material?<br/>② 普通 Prefab：整件全足迹 All-or-Nothing 校验| CHK["全单门禁一次校验：<br/>① Protection 当前可写权限<br/>② 活体胶囊占用净空校验<br/>③ 施工者真实库存全额余额预检"]
  CHK --> COMMIT["经 World.Edits / World.Prefabs 单笔原子扣料提交<br/>（未来 CityPlanner P4 落地后亦支持导出为 CityProject 工单）"]
```

**七条不可妥协的守恒与工程合同**：
1. **唯一纯准入谓词 `Chronicle.reconstructible_material?(state, mat)`（禁止裸判 `production_materials` 或一刀切禁 `drops`）**：
   一个材质 `mat` 获准进入历史施工差集，当且仅当同时满足全部五条：
   - `mat in state.production_materials`（具备角色余额账本）；
   - `not Phase.liquid?(mat) and not Phases.phase_material?(state, mat)`（彻底排除水 `21`、岩浆 `22`、冰 `20`、雪 `4`、玄武岩 `13` 等相变与液体，杜绝绕开 `Phases.inventory_phase` 凭空造冷焓）；
   - `not VoxelMaterialCatalog.natural_vegetation?(mat)` 且 `"material.ore" not in m["tags"]` 且 `not is_map_key(m, "composition")` 且 `not m["beacon_anchor"]`（彻底排除植被、全部原矿/混合矿 `15..18, 89, 90`、聚灵石/特殊锚心石 `88`）；
   - **仅排除非确定性/异种掉落**：若存在 `drops` 表，允许且仅允许确定性 `1:1` 返还自身（`probability == 1` 且 `material_id == mat` 且 `units <= build_cost`，完整放行 `46..87` 砌石/屋瓦/木板等主力精制建材，同时彻底堵死 `edits.ex:233` 概率副产物刷料套利）；
   - 首期显式排除电路有源/开关元件（`40, 41` 等受 `CircuitAdmission.macro` 配额约束的器件），防止批量施工绕开单角色电路节点上限（后续若开放则必须逐格过 `CircuitAdmission`）。
2. **仅补纯空气空位，绝不破坏/覆盖已有实体**：
   - 仅当当前格为纯空气（`material == 0`）、无残留细化微槽（`not is_map_key(state.refined, cell)`）、无 Fine64 实体占用（`not Fine.solid_reserved?(state, cell)`）且无活体角色胶囊占据时才纳入施工差集；残留半格废墟需先清理再重修。
3. **普通 Prefab 整件全或无（All-or-Nothing）与异步展开**：
   - 历史普通 Prefab（不含机构核心、不含 Fine64 精细叶）必须先经异步 `World.Definitions` 展开完整足迹坐标（因常驻 `Descriptor` 不含展开坐标）；
   - **仅当该 Prefab 整树完整足迹 100% 落在授权选区盒与当前领地内、全部组成材质通过 `reconstructible_material?/2`、且当前全足迹均为纯空气无活体占用时**，才整件纳入 `ChronicleBuildPlan`；任意一格不满足则整件跳过，绝不“只放半座 Prefab”。
4. **100% 施工者自身库存实扣与前置依赖边界**：
   - 提交前按整张 `ChronicleBuildPlan` 汇总总材料清单并一次性校验施工者真实材料余额，缺料整笔拒单（零部分扣料）；删除一切虚构概念（无“公库”、无“周围合法残骸”、不复用仅作用于存活实例交互槽的 `BlueprintActions`）；
   - 待 [`CityPlanner P4`](../cross-cutting/2026-12-10-city-planner-architecture-design.md#L368)（`WorldServer.CityProject` 虚影工单）落地后，可将 `ChronicleBuildPlan` 直接导出为标准 `CityProject` 交由公会成员或自治 NPC 建筑工逐步填料重修。
5. **M2b 按需分页冷页驻留门禁（守住铁律 3）**：
   - 求差集与提交施工消息均在 `Access` 与 `World.Closure` 登记，闭包覆盖选区盒及所有候选 Prefab 完整足迹涉及的全部 L0 页，经 `PageLoad.gate/3` 驻留后再读 `Current`；绝不把卸载冷页当空气。
6. **选区盒距离门禁（替代单格镐 8 m 射线）**：
   - 领地重修校验施工者当前权威位置距选区 3D 包围盒最近点 `≤ 8 m`（不逐格套用单格建造 `8 m` 射线导致 `16³ m` 远角半途拒单），同时仍强制校验选区全部格位属于施工者当前可写 `Protection` 领地。
7. **单笔预算硬封顶**：单次 `ChronicleBuildPlan` 包围盒 `≤ 16³ m`、单笔原子提交体素数受服务端预算上限约束，超出显式拒绝 `{:error, :plan_too_large}`。

---

## 6. Layer 3：世界书前置提案清单（Proposal-Gated）

严格遵循 `Voxim/Docs/Magic.md` §1 原则 3（「正典先决」），以下四项能力在对应 `TheWorldBook` 提案获批并 Canon 化（或热内核专项另立闭环）前，**严禁进入正式魔法目录与生产代码**：

| 门禁项 | 对应玩法构想 | 当前阻断边界（Canon / 求解器） | 提案或专项必须先裁决的核心问题 |
| --- | --- | --- | --- |
| **P-T1：物理/灵炁历史残响感知（魔法版「过去之眼」`sense.echo`）** | 类似 `sense.field`（index 68），普通玩家消耗 $r^3$ 灵能在野外/公共区短暂投射过去事件的全息幽灵 | `structure-sensing-v3` 与 `caster-perception-v2` 仅允许感知当前存在的物理代理，无免费或无衰减历史读口 | ① 残响载体属物质微结构还是灵炁背景场？② 残响随时间与高温/大雨/剧烈施法的衰减曲线（形成反侦查与可毁尸灭迹闭环）？③ 读残响的灵能底价、前摇公开字形与防隐私/领地越界边界。 |
| **P-T2：个体空间闪回（时间锚点）** | 标记自身数秒前位置，消耗灵能瞬回锚点 | 本质属**空间置换/传送**（`Magic.md` §2.3 明确需世界书提案），涉及动量、热力学熵与背包隔离 | ① 空间置换的能量底价与距离/质量上限；② 动量归零/保持/反冲守恒归账；③ 严禁免费回滚背包、经济账与已受机械/热创伤。 |
| **P-T3：生理代谢减速急救（`bio_metabolism < 1.0×`）** | 对重伤者压低代谢率，延缓失血与毒素扩散 | `WB-PROP-real-object-modulation-v3` Unknown 明确待定伤病作用律与神经/意志后果 | ① 压低代谢时失温风险、神经反应迟缓与愈合停滞的精确耦合律；② 目标同意或经 `Harm` 战斗门禁拦截，防无脑硬控。 |
| **P-T4（热内核专项）：深过冷/过热核化延缓（`phase_nucleation`）** | 过冷水撤场骤然结冰（Derived #3） | 现役 `VoxelRegion.Phase` 与 `voxim_thermal/src/kernel.rs` 为“单格单材质 + 斯特藩潜热平台”，无法表达冰水两相混合份额 | 须另立热内核专项裁定：仅允许当总焓已跌破整格固态线 $E \le 0$（如薄水膜/深过冷）时推迟整格材质翻转并保持总焓闭差恒为 0，绝不引入两相混合体素或违背能量守恒。 |

---

## 7. 客户端呈现与可观测面（先于实现冻结）

遵循 `AGENTS.md` §3.3 与“外观 = f(权威只读视图) 单向派生”原则：

1. **客户端只读历史预览（Ghost Overlay）约束**：
   - 仅限受权主体（T2 为领地持有者/管理员/房主；未来 T4 经 P-T1 扩展至 `sense.echo` 施法者）通过 Gate **严格单播**下发，旁观者客户端不可见；
   - 不写入客户端本地 canonical 镜像、不进入 `VoximMovement` 碰撞核、不触发地形 Mesh 重建；
   - 强制绑定服务端与客户端双侧有限 TTL（30 s）+ 离区/断线即时释放，零呈现资源泄漏。
2. **结构化日志与非 GUI 调试面（必先于 UI 落地）**：
   - `chronicle_ingested`：`world_id`, `instance_epoch`, `batch_size`, `from_seq`, `to_seq`, `in_flight`, `defs_archived`, `flush_ms`；
   - `chronicle_gap`（`warning`）：`world_id`, `instance_epoch`, `from_seq`, `to_seq`, `reason`（`:queue_overflow | :db_error | :world_restart_pruned`）；
   - `chronicle_retention`：`world_id`, `instance_epoch`, `snapshots_written`, `snapshots_with_gap`, `partitions_dropped`；
   - `chronicle_query`：`actor_cid`, `world_id`, `instance_epoch`, `region_xyz`, `seq_range`, `returned_count`, `redacted_cells`, `has_gaps`, `elapsed_ms`；
   - `chronicle_reconstruct`：`actor_cid`, `world_id`, `target_seq`, `cells_requested`, `prefabs_applied`, `cells_applied`, `cells_skipped`, `materials_spent`；
   - `voxel_rate_thermal_liquid`（T3）：`tick`, `thermal_cells_invalidated`, `thermal_cond_power_w`, `liquid_edges_damped`, `liquid_drag_power_w`, `disturbance_env_total`；
   - 提供完整非 GUI 只读入口：`Chronicle.stats/1`、`Chronicle.query/2`、`Chronicle.reconstruct_preview/3`。

---

## 8. 分阶段薄片实施路线（T0–T4）

每片均可独立验收与交付，禁止跨片混改或跳过前置门禁：

| 切片 | 范围与核心交付 | 前置依赖 | 协议 / 目录影响 |
| --- | --- | --- | --- |
| **T0：旁路编年史事件流（Chronicle Core）** | `DataService.Chronicle`（`epochs` / `events` / `gaps` / `definitions` 迁移与批写）、`Chronicle.TableOwner`（零 I/O ETS 宿主 + 3 单字 `:atomics`）、`Chronicle.Writer`（Peek-Commit-Delete + `prev_emitted_seq` 缺口推导 + 单向 monitor 冷启对账）、`World.Log` 全提交点紧凑投影（仅 `:persistent` 默认开启）、非 GUI 查询 API 与 CLI | 无 | 零线协议变更、零目录变更 |
| **T1：纯事件折叠拓扑切片、保留策略与离线时间轴工具** | `voxel_region` 侧 `Chronicle.Retention`（纯事件前向折叠产出 `chronicle_topo_v1` 并传递 `has_gap` → 落库校验后 `DROP` 过期日分区，零 `World` 内存依赖）、任意 `seq_t` 精确前向重放器、基于当前 `Protection` 的全高柱体隐私硬裁剪、只读浏览器/CLI 查看器（打通 `NpcServer` 建造溯源） | T0 | 零线协议变更 |
| **T2：领地治安查案 & 守恒型历史蓝图施工重修（仅出口 A）** | 冻结受权历史查询/单播预览线协议帧与双端 golden；客户端只读幽灵预览与领地查案时间滑块 UI；服务端实现 `ChronicleBuildPlan`（`reconstructible_material?/2` 谓词、Prefab 整件 All-or-Nothing + 异步 `Definitions` 展开、`Access`/`Closure`/`PageLoad`、选区盒 ≤8 m 距离门禁、自身库存实扣、防卡人净空校验） | T1（若需 NPC 接单重修则另依赖 CityPlanner P4） | 递增 Hello 版本、新增双向 golden（G0 31 冻结不变） |
| **T3：Canon 速率耦合补齐（`thermal_transport` + `Liquids × mech_dissipation`）** | `World.Thermal` / `voxim_thermal` 接线 `:thermal_transport`（`prev_transport_mods` 差集局部 `ThermalWork.drop` + 单一 `effective_conductivity/3` + $P_{\text{cond}}$ 扰乱功率）；`World.Liquids` 接入 `:mech_dissipation`（仅 `Phase.liquid?` `{:wetting, _}`、`k_edge > 1.0` 单侧减速、`max(1, round(raw_flow / k_edge))` + $P_{\text{liq}}$ 水头扰乱功率）；同步客户端预设与刷新 `voxim-runtime.md` 目录至 v6 | 无（与 T0–T2 完全正交，可独立并行） | 零 IR v2 结构变更（沿用目录 v6 既有下标 `62`） |
| **T4：世界书提案落地（Proposal-Gated）** | 仅在 `TheWorldBook` 正式批准 P-T1 / P-T2 / P-T3（或热内核专项批准 P-T4）后另立子实施稿，开放野外魔法版 `sense.echo` 等端口 | 对应 `TheWorldBook` Canon 化决策 | 待提案批准后定 |

---

## 9. 最小充分测试矩阵（严格遵守 `Voxim/Docs/Testing.md`）

### 9.1 算法与协议层（2.1，无 DB / 无网络）
- **ETS 接收槽、穿插缺口推导与连续态过滤**：验证单写者 `prev_emitted_seq` 链在“正常写入 → 穿插尾丢弃 → 恢复写入 → 再次尾丢弃”下精确推导出每段离散缺口且零假缺口；验证有意跳过的非拓扑 `seq`（纯热/纯 `liquid_units` 水位波动）不产生缺口也不写事件行。
- **任意 `seq_t` 纯拓扑前向重放与 `has_gap` 传递**：验证 `seq=0` 冷基底与纯事件折叠切片 + 后缀重放与逐笔真值逐格一致；折叠区间命中缺口时 `chronicle_topo_v1` 精确置 `has_gap: true`；乱序或跨纪元输入显式报错。
- **`reconstructible_material?/2` 与出口 A 守恒反例**：
  - 真实生产 `deploy/gameplay/qinglan/properties.json` 与 `VOXIM_PRODUCTION_MATERIALS` 下验证：精制砌石/屋瓦/木板（`46..87`，含确定性 `1:1` 自返还 `drops`）**全部放行**；原矿/混合矿（`15..18, 89, 90`）、植被、相变冰/水（`20, 21`）、电路元件（`40, 41`）、锚心石（`88`）与任意 `probability < 1` 概率掉落方块**100% 拒绝**；
  - 验证普通 Prefab 整件 All-or-Nothing（足迹任意 1 格出盒、非空气、含未准入材质或被角色胶囊占用时整件跳过）；缺料整笔拒单零泄漏。
- **T3 导热与液体黏滞纯值验证**：
  - `thermal_transport`：`effective_conductivity/3` 在 `ThermalGeometry` 与 `ThermalAttachments` 薄片扣减间完全一致无负电导；$g_{ab}$ 对称性、平衡态不变、`k = 4.0` 下 `stable_dt` 不发散、总热账 gap = 0、$P_{\text{cond}}$ 正确产出正扰乱；
  - `Liquids × mech_dissipation`：`k_edge = max(k_src, k_dst)`；`k <= 1.0` 时流率与未调制逐位相同（CFL 零突破）；`k = 4.0` 时大流量减速至 `1/4` 且尾段收口抵达完全相同静水平衡面；散体 `{:repose, _}` 100% 不受影响；总液体单位与总焓精确守恒；$P_{\text{liq}}$ 在水流静止时归零。
- **协议双向黄金对拍（T2）**：查询/单播预览帧双端逐字节对拍与非法参数（超盒、超条数、越界）全拒收；G0 31 冻结样本零变动。

### 9.2 真实模块集成层（2.2，真实 `World` + 隔离临时 PostgreSQL）
- **ETS 宿主隔离、Peek-Commit-Delete 与邮箱 OOM 防护**：
  - 故障注入暂停 PG 写库并灌入 $3\times$ 槽上限的真实编辑，核验 `World` 提交无阻塞、`Writer` 邮箱长度恒 $\le 1$、`PageCut` 照常清理 `overlay_log`；
  - 故障注入在 PG `INSERT` 报错时强杀 `Chronicle.Writer`，核验 `World` 零崩溃（ETS 宿主存活）、未确认批次留在 ETS 中并在 `Writer` 重启后完整落库零静默丢批、随后恢复落盘精确缺口。
- **冷重启与压实窗口对账**：① 未压实后缀冷重启 → 幂等补发零漏行、零重复；② 强制 `PageCut` 清理 WAL 后模拟断电 → 重启对账 100% 落盘 `:world_restart_pruned` 墓碑；③ `.vxpd` 随事件归档进 `voxel_chronicle_definitions`，删除本地磁盘旧文件后历史重放仍完整解码 Prefab 几何。
- **多世界隔离与 `:snapshot_reset` 纪元防撞**：
  - 两个同尺寸平地沙盒（共享相同 `content_version`）并发编辑 → 互不串房，且默认 `:snapshot_reset` / `:ephemeral` 不写永久 PG 表；
  - 显式开启 Chronicle 的重置沙盒执行 `reset_instance` 使 `seq` 倒流后，新纪元 `instance_epoch + 1` 正常落盘零丢行，旧纪元查询隔离。
- **领地隐私回拉对抗反例**：玩家 B 先在野外建造秘密暗室（`seq=10`）再认领领地（`seq=20`）并封顶（`seq=30`）；未授权玩家 A 分别查询 `seq=10`（认领前）与 `seq=25`（施工未封顶期），均被 100% 掩码/拒绝，零元数据与深度泄露。
- **冷页卸载后重构、选区盒距门禁与灾害步进**：对 `Pages.retire/2` 已卸载的冷 L0 区域发起出口 A 差集计算（含跨页普通 Prefab 与 `16³ m` 远角格），证明经异步 `Definitions` + `World.Closure` + `PageLoad.gate/3` 正确装页并按选区盒距 ≤8 m 放行；按生产步长在 2.2 步进验证 `:fire_burnout` 烧毁与液体淹没/干涸离散拓扑入库。
- **T3 真实热域缓存失效与液体集成**：
  - **无体素挖放反例**：在已达活跃热态的石墙上施放 `thermal_transport`（`0.2×` 隔热膜），验证当拍立即触发局部 `ThermalWork.drop` 生效；随后驱散/终止该结构，验证下一热拍导热率精确恢复 `1.0×` 零残留且总热账 gap = 0；
  - 真实 `World.Liquids` 验证黏滞坝延缓洪水/岩浆、散体不受影响、总体积与总焓闭差 = 0、大洪峰产生可观测 `env` 扰乱反噬。

### 9.3 短小的真实客户端场景（2.3，隔离 WSL 服务端 + UE 5.8 双端）
- **场景 S1（领地治安查案与单播隔离）**：领主 A 与 NPC 在 A 的领地内共建小屋 → B 快速工具拆毁屋顶几格（不空等墙钟烧毁）→ A 开启领地历史滑块在客户端看到拆毁前的幽灵屋顶及精确操作人/时间线；同时核验旁观客户端 B **看不到** A 的单播幽灵投影，且 A 关闭/离区后呈现资源归零。
- **场景 S2（守恒重修实机闭环）**：领主 A 在自有领地对被拆空位（含普通精制砌石与普通 Prefab）执行历史蓝图实扣重修，核验 A 背包真实建材减少、双端同步复原屋顶、站立在空位上的角色 B 不被卡入实心块。
- **场景 S3（T3 导热隔热膜 & 黏滞坝实机）**：实机在活跃热墙与流动水道上施放隔热膜与液体黏滞坝，双端可观测导热速率变化与水流明显滞缓，撤场后即时恢复常态。

---

## 10. 独立审查与对抗审查台账

> 本设计稿经过 **Gemini Neon (XHigh)**（起草方 + 独立红队自查与质证方）与 **Gemini Carbon (High)**（完全独立只读架构核实与红队对抗审查方，会话 [`ef9b525b`](conversation://ef9b525b-8487-4185-8eca-69891c35d6fd)）的两轮三仓源码实证对抗。以下完整记录两轮全部 22 项发现、交叉质证与最终闭环状态：

### 10.1 首轮对抗审查台账（v1 → v2：4 P0 / 5 P1 / 4 P2 / 2 P3）

| 编号 | 级别 | 发现来源 | 核心缺陷 / 攻击路径摘要 | 质证与收口处置 | 状态 |
| --- | --- | --- | --- | --- | --- |
| **R1-01** | **P0** | Carbon High & Neon XHigh 共检 | `phase_nucleation` 过冷析出部分冰份额与现役 `Phase` / `voxim_thermal` 斯特藩潜热平台及“单格单材质”不变量根本冲突 | 从 T3 移除并迁入 Layer 3 `P-T4`；T3 改为补齐目录已有但未接线的 `thermal_transport` | **已关闭** |
| **R1-02** | **P0** | Carbon High & Neon XHigh 共检 | Layer 2B 出口 B 无法装入 163 B 单图元 `Magic.Structure` / IR v2；绕过 P-T1 读史门禁；存在预建石笼瞬发困人 PvP 漏洞；与 `"semblance_bridge"` 重复 | 彻底删除出口 B，守住极简与正典公平底线 | **已关闭** |
| **R1-03** | **P0** | Carbon High（深化）& Neon XHigh | `content_version` 是地形指纹非世界身份；`sandbox_default` 默认 `:snapshot_reset` 导致多沙盒撞库，且重置后 `seq` 倒流吞掉新历史 | 主键改为 `(world_id, instance_epoch, seq, ordinal)` + 纪元表；默认开启 PG Chronicle 收紧为仅 `:persistent` | **已关闭** |
| **R1-04** | **P0** | Carbon High & Neon XHigh 共检 | `World.Interactions` 仅 3 处调用且只记单格；`PageCut` 段缺冷基底、跨区实例悬空、且 `identity` 段混装 `damage` 连续属性 | 改为 `World.Log` 全提交出口提取紧凑 `ChronicleDelta`；T1 改为独立纯拓扑自包含格式 `chronicle_topo_v1` | **已关闭** |
| **R1-05** | **P1** | Carbon High & Neon XHigh 共检 | `World -> Ingestor` 直接 `send/cast` 存在 BEAM 邮箱 OOM 炸弹；`PageWriter.collect` 清理 WAL 后断电必丢已压实后缀 | 升级为 ETS + `:atomics` 隔离缓冲（详见二轮 R2-02 进一步收口）与启动 `MAX(seq)` 对账 `safe_prefix` 自动写 `:world_restart_pruned` | **已关闭** |
| **R1-06** | **P1** | Carbon High（实查）& Neon XHigh | 实核 `:thermal_transport` 尚未接线、`:mech_dissipation` 仅作用于飞行物且 `k>1` 增阻；`Liquids` 若允许 `k<1` 击穿 CFL、误调散体违背 Unknown、向下取整造假台阶 | 修正 §1.1 现状；限定 `Liquids` 仅对液体、单侧 `k_edge > 1.0` 减速、`max(1, round(raw_flow / k_edge))` 收口 | **已关闭** |
| **R1-07** | **P1** | Carbon High | T2 向普通玩家免费开放野外考古透镜架空 P-T1（`sense.echo`）并违背 `caster-perception-v2` | P-T1 获批前严禁正式服野外免费读史，T1/T2 仅限运维/房主与领主自有领地治安查案 | **已关闭** |
| **R1-08** | **P1** | Carbon High（深化）& Neon XHigh | “计算他人领地历史外露表面”会被施工未封顶期回拉与先建后认领 100% 透视击穿 | 砍掉外露表面计算，按当前 `Protection` 对未授权他人领地全高柱体 100% 掩码/拒查 | **已关闭** |
| **R1-09** | **P1** | Carbon High（深化）& Neon XHigh | 出口 A 错引 `BlueprintActions`、虚构“公库/合法残骸”、未标 CityPlanner P4 未落地、未封堵掉落表与冷焓套利 | 删除全部虚构概念；引入材质准入谓词（详见二轮 R2-01 进一步收口）并明确与 CityPlanner P4 边界 | **已关闭** |
| **R1-10** | **P2** | Carbon High | “液体漫灌首末变化”无状态不可判定 | 改为仅记离散材质跳变，纯 `liquid_units` 水位波动不入库 | **已关闭** |
| **R1-11** | **P2** | Carbon High | 遗漏 M2b 冷页卸载后 `Access`/`Closure`/`PageLoad.gate` 驻留门禁 | §3 与 §5.2 强制纳入三门禁并补冷页反例 | **已关闭** |
| **R1-12** | **P2** | Carbon High | 缺少切片/分区淘汰 Owner，且 `VXPD` GC 后“未知占位符”破坏重放 | 确立 `Chronicle.Retention` Owner 并改为 PG 内容寻址归档 `.vxpd`（详见二轮 R2-04 收口） | **已关闭** |
| **R1-13** | **P2** | Carbon High | §9.3 S1 违反 `Testing.md` 2.3 禁等墙钟燃尽红线，且漏测 6 项反例 | `:fire_burnout` 迁回 2.2 步进测试，2.3 改快拆验证并补全全部对抗反例 | **已关闭** |
| **R1-14** | **P3** | Carbon High | `Structures.rate_modifiers/1` 已实现单格钳制，需冻结液体跨格边合成口径 | 明确复用既有单格钳制并冻结 `k_edge = max(k_src, k_dst)` | **已关闭** |
| **R1-15** | **P3** | Carbon High | `voxim-runtime.md` 目录版本仍写 v4 | 文首注明以源码 v6 为准，纳入 T3 文档同步项 | **已关闭** |

### 10.2 二轮回归与新机制对抗台账（v2 → v2.1：0 P0 / 3 P1 / 3 P2 / 1 P3）

| 编号 | 级别 | 发现来源 | 核心缺陷 / 新机制攻击路径摘要 | 质证与 v2.1 最终收口 | 状态 |
| --- | --- | --- | --- | --- | --- |
| **R2-01** | **P1** | Carbon High | `VOXIM_PRODUCTION_MATERIALS` 实含原矿/散体/开关，且主力精制建材 `46..87` 均带确定性 1:1 `drops`，裸判会漏原矿又误杀砌石木板 | 新增唯一纯准入谓词 `Chronicle.reconstructible_material?/2`（放行确定性 1:1 自返还人工建材，精准排除原矿/植被/相变体/概率副产物/电路开关） | **已关闭** |
| **R2-02** | **P1** | Carbon High & Neon XHigh 协同深化 | ETS 若归 `Writer` 创建会随崩溃删表连坐 `World`；先删 ETS 后写 PG 报错会静默丢批；双原子槽 `[drop_from, drop_to]` 有穿插假缺口；纯非拓扑 `seq` 跳号与飞行写入尾缺口竞态 | 引入零 I/O `TableOwner` + `Peek-Commit-Delete` + 单写者 `prev_emitted_seq` 链精确推导任意穿插缺口（零非拓扑假缺口）+ 生产者先插 ETS 后写 `latest` 与 `CAS(wake_flag, 0→1)` 零漏唤醒 | **已关闭** |
| **R2-03** | **P1** | Carbon High | `ThermalWork.geometry` 在无体素编辑时 `rebuild? == false`，导致 `thermal_transport` 施放不生效、撤场永久残留；薄片附件 `subtract_contact` 易因导热率口径不一减出异常电导 | 引入 `prev_transport_mods` 差集触发局部 `ThermalWork.drop`（至多 189 格）强制重建；抽出唯一 `effective_conductivity/3` 供四处共享；§9.2 补无体素挖放施放/撤场回归测试 | **已关闭** |
| **R2-04** | **P2** | Carbon High | `data_service` 不可反向读 `World`（铁律 6），冷页卸载后不可唤醒；`.vxpd` 存本地磁盘，PG 无定义表 | 增加 `voxel_chronicle_definitions(definition_id, vxpd_bytes)` 内容寻址自包含归档；`chronicle_topo_v1` 由 `voxel_region` 侧 `Retention` 纯事件前向折叠生成并传递 `has_gap` | **已关闭** |
| **R2-05** | **P2** | Carbon High | 普通 Prefab 不可裁切半座放置，常驻 `Descriptor` 无展开坐标，且单格 8 m 射线会拒掉 `16³ m` 选区远角 | 明确 Prefab 整件 All-or-Nothing + 异步 `Definitions` 展开 + 全单预检 + 选区盒距 ≤8 m 门禁 | **已关闭** |
| **R2-06** | **P2** | Carbon High | `Liquid` 无动能、`voxim_thermal` 无逐边热流输出，T3 `env` 扰乱反噬缺闭合算式 | 冻结零 NIF 侵入的闭合功率公式 $P_{\text{cond}} = \sum g_{ab}|T_a - T_b|$ 与水头耗散功率 $P_{\text{liq}} = \rho g \Delta h \Delta V / \Delta t$ | **已关闭** |
| **R2-07** | **P3** | Carbon High | 源码液体侧向阈值名为 `{:wetting, t}` 而非 `{:wet, _}` | 全文统一修正为 `Phase.liquid?(material)` / `{:wetting, _}` | **已关闭** |

### 10.3 三轮终审封板确认（v2.1 终验：0 P0 / 0 P1 / 0 P2 / 2 P3 顺手抹平）

- **Carbon High 终验裁决**：全部 R2-01..07 及 `prev_emitted_seq` 链表与线性化尾检均实质闭环，无死锁、无假缺口竞态，**准予正式封板**。
- **两项顺手抹平的 P3**：① 明确 `World` 冷启 `prev_emitted_seq = safe_prefix` 与 `Writer` 对账 `last_persisted_seq = max(max_seq, safe_prefix)` 精确咬合，且尾缺口落盘后同步推进 `last_persisted_seq = latest`；② 清理 §4.2 表格第 4 行残留起草句。
