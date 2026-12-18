---
status: active
subsystem: cross-cutting
created: 2026-12-15
updated: 2026-12-17
owner: ex_mmo_cluster
doc_type: architecture-decision
---

# 蓝图显式 `[F]` 作业绑定架构决策稿（无类型涌现建筑的专属功能交互）

> **分类**：跨仓库全局系统架构设计（`ex_mmo_cluster` + 同级 `../Voxim`）。
> **状态**：已完成双端实现、微格青岚锻炉、方案 A 挂载方块可见性修订与 **Hello 71** 主线合入验证（附带现役预制锻台 `owner` 温度查询缺陷已同步修复）。
> **遵循基准**：
> - [`AGENTS.md`](../../../AGENTS.md)（系统正交、极简哲学、禁止过度防御、SSOT、自然数据流、证据优先）
> - [`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
> - [`../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)（测试设计与验收唯一正文）
> - [`../Voxim/Docs/R8/Design-decisions.md`](../../../../Voxim/Docs/R8/Design-decisions.md)（参与式物质占体积、按属性轴扩展、无抽象容器格子 UI）
> - [`../Voxim/Docs/Items.md`](../../../../Voxim/Docs/Items.md)（三层模型、散体/整格冶炼、设施核心）

---

## 1. 背景与核心问题

在 Voxim 中，生产建筑（炼铜炉、玻璃窑、温差发电站、洗矿场等）的功能由体素几何、灰体辐射锁热、燃烧、单向转化、局部通路（`VoxelRegion.Passage`）与散体沉降**自动涌现**，系统不预设 `BuildingType`，也不为建筑提供抽象仓储格子 UI。

这一设计保证了极高的创造自由度，但带来了一个实操痛点：**无法针对特定用途的建筑提供专属快捷操作**（例如玩家走近炼铜炉后一键填满燃料、一键装入冶炼原料、一键供热点火、一键取出成品而不误掏燃煤）。

经过多轮推演与源码级 `xhigh` 评审，最终拍板以下四项核心原则：

1. **系统零猜测 UGC**：系统绝不自动扫描拓扑、猜测空腔类型或擅自把装饰堆/窗洞识别为投料口；**只有蓝图设计者显式绑定的 `[F]` 作业条目才会出现在交互菜单中**。
2. **静态蓝图定义即唯一事实源（SSOT）**：作业绑定只存储在不可变的 `VXPD v10` 蓝图定义中，每个 `occurrence` 只认自身定义的本地绑定表，运行期按 `World.instances` 的 `{definition_id, anchor, orientation}` 经 24 向旋转实时投影；**实例层零额外可变配置状态、拆建筑自然失效**。
3. **物理与交互正交解耦（跳过手动准星视线，绝不过度防御）**：绑定动作底层复用既有的真实体素物质写入/取出/燃烧结算（零虚拟燃料槽、严格守恒），但**不再套用专门为手动倾倒设计的 `liquid_sight` 格心直线视线**。全封闭实心棺材的散热、过热自毁与通风问题留给后续独立的热/燃烧通气涌现议题解决，交互层不越界充当物理警察。
4. **全相态按域分流、属性轴通配、一次填满/取空**：
   - `fill`（装填）与 `take`（取出）按真实物理域分流支持域内流动散体/液体、非散体实心材料及相态固相；
   - 筛选支持**目录属性轴通配**（`fuel` / `smeltable` / `smelt_product` / `coolant`）与精确 `material_id`，同一座通用熔炼炉无需任何实例级改配 UI 即可兼顾炼铜、炼铁、烧玻璃、烧热电石；
   - 按一下 `[F]` **一次填满或取空近距区域内首个合法单宏格（最多 `1 m³`）**，消除反复 `0.25 m³` 读条的运营疲惫。

```mermaid
flowchart LR
  subgraph Author["设计期（Prefab 编辑器）"]
    D["框选 1..16 个局部宏格<br/>配置 label · action · filter"] --> V["VXPD v10 不可变定义<br/>（继承 v4 大蓝图 + VXPZ 压缩）"]
  end

  subgraph Runtime["运行期（Descriptor 轻投影 + 装页闸）"]
    I["Closure 三步装页<br/>1. locator 恢复冷实例<br/>2. Descriptor 读本定义绑定<br/>3. 先滤近距再交 edit_keys 页闸"] --> T["纯函数 24 向旋转映射<br/>{birth, occ} + local_index → 近距世界宏格"]
  end

  subgraph Interact["交互与执行（玩家 / NPC 共用）"]
    U["客户端 [F] 附近列表（body ≤ 3m）<br/>选中时淡线框高亮目标格"] -->|0x89 36 B（含显式点/灭位）| W["World.BlueprintActions<br/>近格优先选格 + 完整公会主体权<br/>+ 既有工具 GCRA（跳过 liquid_sight）"]
  end

  subgraph Physics["既有权威物理结算（零虚拟容器）"]
    L["Liquids.move_flowing<br/>域内已接纳液体与带量散体"]
    P["Production 共同整格写/收<br/>placed_by 来源 + 唯一结算防双付"]
    C["Tools.operate_combustion<br/>显式点燃 / 显式熄灭"]
  end

  V --> I
  T --> U & W
  W --> L & P & C
```

---

## 2. 业界依据与设计取舍（证据优先）

| 决策点 | 采用方案 | 业界 / 仓内依据 | 本项目对应与取舍 |
| :--- | :--- | :--- | :--- |
| 语义声明与物理求解分离 | 蓝图声明只读 `action_bindings`（Signifier），运行期按单 `occurrence` 纯映射为真实世界宏格并走既有物理结算 | Don Norman *Signifiers*；本仓 `Vehicle.ControlCompiler`（[universal-vehicle-control-and-mainline-design.md](../vehicles/2026-12-13-universal-vehicle-control-and-mainline-design.md)）操控绑定不创造燃料或绕过物理 | 彻底杜绝 Minecraft Multiblock / Terraria 房间识别器式的启发式拓扑扫描，不限制玩家发明异形炉型，也不在非目标建筑上误弹菜单。 |
| 过滤谓词按属性轴派生 | 以目录现有真实字段（`ignition_kelvin`、`fuel_energy_per_macro_j`、`burn_power_per_macro_w`、`transform_material_id`、`material.water` 相变对）派生 | 本仓 `R8 §3`（[Design-decisions.md](../../../../Voxim/Docs/R8/Design-decisions.md)）“目录按属性轴扩展，不按名字填表” | 避免按用途硬编码材料白名单或新增实例级现场配置表；未来新增木炭、锡矿、陶瓷时既有蓝图零改动自动兼容。 |
| 跳过手动直线视线（选项 A） | 绑定动作只验实例存活、**实际目标格心距角色中心 `≤ 3m`**、完整主体地块权限、物理容量与既有工具 GCRA，不调用 `liquid_sight` | 本仓 [架构设计指导思想（系统正交）](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md) 与 `AGENTS.md §2.2 #1`（禁止过度防御） | 核查 `liquids.ex:485-513` 确认 `liquid_sight` 是为手动准星倾倒设计的格心直线射线；强套给菜单会导致深膛/侧门炉频报遮挡。全封闭石棺问题归后续独立通气议题解决。 |
| 大蓝图格式隔离扩展 | 顺延 `VXPD v10` 继承 `v4` 大蓝图线并接入 `VXPZ` 压缩，每个 `occurrence` 只读自身绑定表，不碰 `v5–v9` | 核查 `prefab.ex:78-92`、`disk_codec.ex:18-40`、`prefab/catalog.ex:6-18` 与 [OTP 二进制匹配说明](https://www.erlang.org/doc/system/binaryhandling.html) | 保留 `v1–v9` 逐字节与 SHA-256 身份不变；在 `Descriptor` 中存独立复制的小型动作投影，既免读盘又不钉住整份 VXPD 父二进制；单 `occurrence` 本地索引消除子件替换与重复嵌套歧义。 |
| **原创决策声明** | 整格实心 `take` 以独立持久化的 `placed_by != nil` 且排除其他实例/核心格作为来源判据，不走掉落表防双付 | 实查 `page_cut.ex:212-215`（压实会清空 `overlay`）、`world.rs:389-405`（44–52 m 天然铜 24 矿带仍在 WorldGen）与 `qinglan/properties.json`（材料 46 100% 返整格、32–39 放置成本仅 `262,144`） | **为什么不用 `overlay` 或 `incarnation != 0`**：`overlay` 压实即失真；`incarnation != 0` 会放行 GM 改写等非投料格。选用 `placed_by != nil` 仅允许收回玩家投放过的整格及其热转化成品（明确不含无放置来源的天然矿原位转化），且排除 `macro_owners != nil` 的实例本体/锻台核心格。风险：玩家在自家蓝图炉内可快速取回刚放入的未烧整格料（仍受地块写权与冷却约束，无凭空造物）。验证：天然铜矿带、压实冷重启、材料 46 与 32–39、锻台核心全进反例测试。 |

---

## 3. 开工前系统正交自查清单

按 [架构设计指导思想（系统正交）](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md#L59-L70) 逐项核验：

| 检查项 | 结论 |
| :--- | :--- |
| 1. 本系统对外承诺哪些不变量？有无时间性不变量？ | 唯一真值在不可变 `VXPD v10` 定义（`Descriptor` 常驻小型投影）与 `World.instances`；**无新增实例可变表、无租约/定时任务**。实例退休时由 `Closure` locator 按需恢复；实例被拆或被替时 `World.Prefabs.clear_subtree` 移出原 `instances` 身份，旧绑定天然失效。 |
| 2. 依赖其他系统的哪些行为？是显式契约还是隐式假设？ | 显式依赖：`Prefab` 24 向体积旋转与递归 `macro_aligned`（锚点 8 的倍数）；`Closure` / `PageLoad` 三步装页与 26 邻页自动扩展；`Access.character_principal(actor)` 完整主体授权（保留公会建造权）；`Liquids.move_flowing`、`Production` 整格结算、`BodyAdmission`（含同场景其他角色胶囊快照）、`CircuitAdmission.macro`、`Tools.operate_combustion` 与既有每角色每工具 GCRA。 |
| 3. 会不会让本应正交的系统产生耦合？ | 不会。热/燃烧/转化/散体内核**零修改**；手动倾倒 `0x7F`（仍保留 `liquid_sight`）与蓝图快捷动作 `0x89` 互不干扰；`VXPD v1–v9` 与 G0 31 份冻结样本零改动。 |
| 4. 可观测面是否先行定义？ | 是。服务端记结构化日志 `voxel_blueprint_action`（`request_id`, `client_seq`, `seq`, `cid`, `instance`, `action_index`, `kind`, `cell`, `material`, `removed_units`, `credited_units`, `outcome`）；客户端记 `blueprint.action` 遥测事件，并提供 CLI `Voxel.BlueprintAction.List` / `Voxel.BlueprintAction.Run <instance> <index> [material] [extinguish]`。 |

---

## 4. 权威契约规范

### 4.1 共享契约 SSOT：`MmoContracts.BlueprintActions`

新增纯函数模块 `apps/mmo_contracts/lib/mmo_contracts/blueprint_actions.ex`（客户端 `Voxim` 保持逐规则镜像），作为常量、枚举与目录属性轴谓词的唯一来源（`VoxelRegion.Combustion.combustible?/1` 同步委托至此，禁止 `mmo_contracts` 反向依赖 `voxel_region`）：

| 常量 / 枚举 | 取值与边界 | 说明 |
| :--- | :--- | :--- |
| `@max_actions_per_definition` | `8` | 单个蓝图定义（自身，不跨子件合并）最多绑定 8 条 `[F]` 快捷动作 |
| `@max_cells_per_action` | `16` | 单条动作最多绑定 16 个去重且保留作者顺序的局部宏格 |
| `@max_label_bytes` | `24` | 合法 UTF-8、无 Unicode `Cc` 控制字符；允许为空（空时客户端按 `action + filter` 自动派生中文名） |
| `action_kind` (`u8`) | `1 = :fill`, `2 = :take`, `3 = :ignite` | 仅 3 种正交边界原语 |
| `filter_kind` (`u8`) | `0 = :exact`, `1 = :fuel`, `2 = :smeltable`, `3 = :smelt_product`, `4 = :coolant` | `filter_kind == 0` 时要求 `material_id != 0` 且为目录合法非空气材料；`filter_kind in 1..4` 时强制 `material_id == 0` |
| `reach_macro_m` | `3.0` | **先按实际目标格心距角色确认中心（`actor.body_position` / UE `S.Body`）`≤ 3.0 m` 过滤**，再选格；两端统一基准 |

**属性轴通配谓词（纯由已发布材料目录派生，且运行期全部受当前 World 的 `production_materials` 集合约束）**：
- `:fuel`：目录中 `ignition_kelvin > 0`、`fuel_energy_per_macro_j > 0` 且 `burn_power_per_macro_w > 0`（复用 `Combustion.combustible?/1` 同一三字段契约）；
- `:smeltable`：目录中存在 `transform_material_id != nil`；
- `:smelt_product`：材料 ID 属于目录中任一已接纳材料的 `transform_material_id` 集合；
- `:coolant`：由目录已发布标签 `material.water`（水）及其已声明的固相 `phase_peer_material_id`（冰）精确派生，不凭“无高温属性”猜测；
- `:ignite` 动作约束：仅允许 `filter_kind == :fuel (1)`，或 `filter_kind == :exact (0)` 且该材料满足 `:fuel`。

### 4.2 蓝图二进制格式：`VXPD v10`（大蓝图线）与 `VXPZ` 压缩

保留 `VXPD v1–v9` 逐字节与 SHA-256 身份不变，所有机构分支严格限定 `version in 5..9`（禁止写 `version >= 5` 误吞 `v10`）。当且仅当定义含非空 `action_bindings`（且 `mechanism == nil`）时，编码为 **`VXPD v10`**（小端）：

1. **前缀与体素段**（与 `VXPD v4` 逐字节同序，`v10` 允许 `b == 0` 个呈现绑定；`v4` 保持 `b > 0`）：
   - `<<"VXPD", 10::32-little>>`
   - `micro_cells` (`n::32-little`, `n × 14 B`)
   - `children` (`c::32-little`, `c × 49 B`)
   - `attachments` (`a::32-little`, `a × 21 B`)
   - `macro_cells` (`m::32-little`, `m × 14 B`)
   - `presentation_bindings` (`b::32-little`, `b × 4 B`，`b >= 0`)
2. **追加段 `action_bindings`**（恰好至 EOF，不允许 `action_count == 0` 伪 `v10`，旧版不得接受尾随字节）：
   - `action_count: u8`（`1..8`）
   - 紧随 `action_count` 条变长记录，每条按序为：
     - `action_kind: u8`（`1..3`）
     - `filter_kind: u8`（`0..4`）
     - `material_id: u16-little`（`filter_kind == 0` 时非零，其余强制 `0`）
     - `label_len: u8`（`0..24`）+ `label: utf8[label_len]`
     - `cell_count: u8`（`1..16`）+ `cell_count × {x: i32-little, y: i32-little, z: i32-little}`（局部宏格坐标，要求去重，保留作者声明顺序）
3. **单 `occurrence` 语义、对齐透传、字节预算与 `VXPZ`**：
   - **禁止跨子件扁平合并**：每个 `occurrence` 只拥有其自身 `definition_id` 对应的本地 `action_bindings`（最多 8 条），通过 `{birth_seq, occurrence} → definition_id → local action_index` 唯一定位，彻底消除子件重复引用与运行期 `replace` 重编号歧义。
   - **递归宏格对齐透传**：修复 `Prefab.references/3` 递归布尔结果被忽略的既有接缝——凡本定义或任意子件包含宏格或 `action_bindings`，均置 `macro_aligned: true`（锚点必须为 `@micro = 8` 的整数倍，否则 `:misaligned`）；空腔动作格**不计入**材料清单、碰撞体积或实例存活。两端以宽整数完成 24 向旋转与平移后再校验 `Edits.valid_edit_coord?/1`（放置时连同动作目标格坐标边界一起校验）。
   - **轻量 `Descriptor` 投影**：`Prefab.Catalog.Descriptor` 新增不可变 `action_bindings` 字段（含 `:binary.copy/1` 拷贝后的短标签，不捕获原 VXPD 父二进制），启动、运行期发布、导入三条路径同构填充，`Definitions.compact/1` 无需另存第二份。
   - **总字节预算**：`Prefab.@runtime_bytes` 在原有基头之外计入呈现段与最大动作段（`1 + 8 × (6 + 24 + 16 × 12) = 1,777 B`），发布与草稿入口统一复用 `Prefab.limits/0`（仍在 Gate `32 MiB` 上限内）。
   - **磁盘压缩 `VXPZ`**：`VoxelRegion.Prefab.DiskCodec` 扩展支持 `version == 10`（复用 `pack_cells` 压缩微/宏格，在 `bindings` 后原样附带 `action_bindings` 字节并严校精确 EOF），还原逐字节一致的 `VXPD v10` 与 SHA-256；历史 `v1/v2` 原字节绝不重编码。

### 4.3 线协议增量（可靠体素流 `0x89`，不触碰 G0 31 份冻结样本）

随合并时当前 `MmoContracts.Session.Codec.protocol_version/0` 顺延 `+1`（基于当前 Hello `69` → `70`），在可靠体素流（purpose 2，大端，外层 `u32` 长度不变）新增上行 opcode **`0x89` (`Voxel.BlueprintActionIntent`)**，同步接入 `MmoContracts.Voxel.Codec`、`GateServer`、`SceneServer.Movement.Intent` 与 UE `VoxelGateCodec` / `VoxelGateConnection`。回执直接复用现有 **`0x68` (`VoxelIntentResult`)** 与 `gate_server/voxel/result_frame.ex`（复用既有原因码 `out_of_reach`、`tool_cooldown`、`protected_region`、`insufficient_material`、`needs_macro_opening` 等，不造同义词）：

| 偏移 | 类型 | 字段 | 约束与含义 |
| :--- | :--- | :--- | :--- |
| `0` | `u8` | `opcode = 0x89` | 蓝图绑定作业意图 |
| `1` | `u64` | `request_id` | 关联 `0x68` 回执与遥测 |
| `9` | `u32` | `client_intent_seq` | 复用连接的 `build_sessions` 最近一笔防重（仅缓存每连接最后一次请求与最终结果，不缓存 `{:pages_missing, _}`） |
| `13` | `u64` | `logical_scene_id` | 逻辑场景身份校验 |
| `21` | `u64` | `birth_seq` | 目标 Prefab 实例 `birth_seq` |
| `29` | `u32` | `occurrence` | 目标 Prefab 实例 `occurrence` |
| `33` | `u8` | `action_byte` | **显式意图编码**：`bit 0..2` = 本地 `action_index`（`0..7`）；`bit 7` = `extinguish_flag`（`0` = 默认/期望点燃，`1` = 期望熄灭）；`bit 3..6` 必须为 `0`（越界或非 `:ignite` 动作置位 `bit 7` 显式拒绝） |
| `34` | `u16` | `material_id` | 选定材料 ID（`:fill` 必填非零；`:take` 可为 `0` 按顺序取首个匹配料，或非零指定某料；`:ignite` 必填 `0`） |

总长度保持固定 **`36 B`**。由于 `:ignite` 请求显式声明“期望点燃”或“期望熄灭”，两人同时按 `[F]` 点燃最后一块煤时，后到者看到该格已燃直接拒单，绝不会付费帮队友灭火。

### 4.4 服务端权威执行边界（`VoxelRegion.World.BlueprintActions`）

新增状态函数模块 `VoxelRegion.World.BlueprintActions`，在 `VoxelRegion.Access`（`:blueprint_action => :character_intent`）与 `World.Closure` 完成登记，同时在 `world.ex` 接通写入积压门禁、来源预备与液体接纳，在 `SceneServer.Movement.Intent` 为潜在实心填入附带同场景角色身体胶囊快照（供 `BodyAdmission` 检查）：

#### 1. 三步装页闸与前置一次校验（解决冷实例退休与远距写入）
1. **同请求优先回放**：若 `build_sessions[actor.gate]` 命中完全相同请求且上次已有最终结果，直接回放（尤其上一笔已取空或实例已被拆）；`client_intent_seq <= prev` 拒 `:replayed_build`。
2. **三步装页重放（`Closure` + `prepare_intent`）**：
   - **步 1（冷实例恢复）**：若 `not Pages.tree_complete?(state, {birth_seq, occurrence})`，返回 `{[], [{birth_seq, occurrence}]}` 交 locator 补装实例根与覆盖页；装页重放后仍无记录才返 `:instance_not_found`（绝不直接把退休冷实例判死）；
   - **步 2（Descriptor 取绑定并先滤近距）**：从 `state.prefabs[instance.definition_id]` 的常驻 `Descriptor` 读本定义 `action_bindings[action_index]`；以纯函数按作者顺序将 `local_macro_cells` 变换为世界宏格，校验 `Edits.valid_edit_coord?/1`，**立即按角色确认中心距离 `≤ 3.0 m` 过滤出近距候选列表 `near_cells`**（避免先拉远格冷页，且彻底堵死远距写入漏洞）；
   - **步 3（最小坐标闭包交页闸）**：对去重后的 `near_cells` 调用 `Edits.edit_keys(near_cells)` 交给 `PageLoad`（已含 L0 至全部祖层，PageLoad 自动扩 26 邻页覆盖六邻与后像，不再手动扩页）；若挂起装页，重放时按当下最新实例、角色位置与占用重新求值；实心填入遇 `CircuitAdmission` 跨页分量时沿用 `world.ex` 既有延后重放，缺页不消费序号、冷却或材料。
3. **近距判空、选格与权限**：
   - `near_cells == []` → 返 `:out_of_reach`；
   - 按 `near_cells`（已保作者序且全部 `≤ 3.0 m`）执行对应动作的选格与结算；
   - 对选中的 `target_cell` 使用**完整主体 `Access.character_principal(actor)`**（含 `guild_id` 与 `guild_perms`，贯穿整个 `Liquids` / `Production` 提交链，绝不降格成二元 `{:character, cid}`）校验 `Access.authorize_cells`，失败立即终止并返回 `:protected_region`；
   - **冷却限频**：复用既有每角色每工具 GCRA（`Damage.admit_attack` 按目录对应工具 `liquid.pour` / `liquid.scoop` / `combustion.*` / 作业工具取间隔并保存新会话），删除自造的独立 `0.25 s` 限频表。

#### 2. 三种正交动作的精确物理分流与守恒边界
- **`action_kind == :fill`（一次填满单格）**：
  - 校验 `request.material_id` 满足 `spec.filter`、在 `state.production_materials` 内且余额 `> 0`；
  - **严格按物理域分流**（逐格按 `near_cells` 顺序找到首个合法格，绝不用“无数量记录=0”预筛）：
    - **流动域（`Phases.flowing_material?` 且 `liquid_enabled?` 且 `liquid_inside?(cell, liquid_bounds)`）**：空气、可替换花草、或带 `liquid_units` 记录的同材质未满散体/液体格可接（无数量记录的同种散体满格视作实心墙跳过）；直调 `Liquids.move_flowing(state, principal, cell, mat, 3, liquid_capacity(state))`（导入量 = `min(余额, capacity, 空余容量)`，余额不足 1 格做一次部分转移，提交后照常重力沉降，相态焓与显热走原账）。
    - **真液体越域/禁用**：若 `Phase.liquid?(mat)` 但液体系统关闭或 `cell` 在 `liquid_bounds` 外，显式拒单 `:invalid_liquid_operation`，**绝不回退为实心放置**。
    - **实心整格域（非流动实体如原木/大理石，或 `liquid_bounds` 外静态散体）**：抽出 `Production` 整格放置共同结算（不强造假 `tool_id`），仅接受未细分空气或可替换花草（不扩成自动排液），完整校验 `build_cost`、相态完整性、`plant_support`、`BodyAdmission.check_macro`（含同场景其他角色胶囊）、`CircuitAdmission.macro`，扣料、写格、同事务写入 `placed_by[cell] = actor.cid` 并更新相态库存与 `liquid_changes / phase_values`。
- **`action_kind == :take`（一次取空单格）**：
  - 在 `near_cells` 中按序找首个未细分、非空且材质 `mat` 满足 `spec.filter`（若 `request.material_id != 0` 且 `mat == request.material_id`）且在 `production_materials` 内的格：
    - **已接纳流动散体/液体**：仅对 `liquid_enabled?`、在 `liquid_bounds` 内且（带 `liquid_units` 记录的流动散体，或已接纳流动液体）调用 `Liquids.move_flowing(state, principal, cell, mat, 2, liquid_capacity(state))`——一次取空单格（散体燃烧余量按 `Combustion.recover_units` 向下取整，显热记 `removed_j`，相态库存携带焓不重复记 `removed_j`）；不直接把未接纳天然水或带 `liquid_units` 的固相（冰/雪/玄武岩）送进未校验的流动 `scoop`。
    - **固相与非流动实心整格**：
      1. 必须满足 **`Canonical.chunk_get(state.placed_by, cell) != nil`**（仅允许收回玩家投过的整格及其热转化成品；排除无放置来源的天然矿与天然初生格），且 **`Map.get(state.macro_owners, cell) == nil`**（严禁抠走归属任何 Prefab 实例本体、机构或锻台核心的格）；
      2. **唯一结算防双付**：按该材料既定 `build_cost`（如材料 `32–39` 为 `262,144` 而非硬编码 `2,097,152`；燃烧中按 `Combustion.recover_units` 向下折算，固相按既有实际 `q`、完整度与焓搬运进相态库存）结算入账，清格时**明确不触发 `Edits` 概率掉落表**（彻底堵死材料 `46` 退料+掉落双付刷料），显热/余燃料/储能移除沿用 `Edits` / `Tools` 唯一记账入口绝不重复记账。
- **`action_kind == :ignite`（显式供热点燃 / 显式熄灭）**：
  - 按 `extinguish_flag` 明确区分方向，**绝不反向切换**：
    - `extinguish_flag == 0`（期望点燃）：在 `near_cells` 中选首个未细分、匹配 `spec.filter`、未燃且未耗尽（`not Combustion.exhausted?`）的可燃格，用 `Canonical.fetch_target_at(bottom_micro, state)` 取完整权威目标（`granularity: 0`、保留真实 `owner` 与 `incarnation`），调用 `Tools.operate_combustion` 执行目录点火工具（单次供热，如冷煤单次 `+190.78 K` 达 `483.93 K`，`accepted` 仅代表当次供热已提交，**绝不后台循环补扣至着火**）；
    - `extinguish_flag == 1`（期望熄灭）：在 `near_cells` 中选首个匹配 `spec.filter` 且正在燃烧的格，调用 `Tools.operate_combustion` 执行目录灭火工具；无匹配燃烧格直接拒单。

### 4.5 客户端交互、Prefab 编辑器与有效样炉验证（`../Voxim`）

1. **Prefab 编辑器与 `.vxdraft`（`VoxelPrefabDraft` / `WBP_PrefabEditor`）**：
   - 支持框选或点选 `1..16` 个局部宏格（可为空腔），配置 `label`、`action_kind`、`filter_kind` / `material_id`；
   - 沿用现有 Undo/Redo 定义快照，编组/拆组/旋转/复制同步变换绑定坐标；升级 `.vxdraft` 版本号（兼容读取旧 `version = 1` 草稿，确保 `v10` 合法的 `presentation_bindings + action_bindings` 无损往返）；
   - 修复客户端 `HasMacro` / `ChildAnchor` 递归宏格对齐判定（覆盖纯微格但带动作绑定的定义）。
2. **世界内 `[F]` 附近交互（`VoxelNearbyInteraction.cpp`）**：
   - 仅对客户端已驻留确认的 Prefab 实例与已加载 `VXPD v10` 定义渲染绑定行（缺定义或缺格保持未知，不猜作空气或首项可用）；
   - 按角色确认中心 `S.Body` 到目标格心 `≤ 3.0 m` 筛选并入列，**仅对绑定行绕过 `Add` 里的射线遮挡剔除**，保留距离排序与去重；
   - 点燃与熄灭在列表里明确分态呈现（炉内有未燃燃料显 `供热点燃`，有燃烧中燃料显 `熄灭`，发出对应 `extinguish_flag`），并自动折叠同坐标区域内重复的零散煤块 `Ignite` 行；
   - 选中 `[F]` 绑定行时，在视口对近距有效目标格绘制淡色定位线框，确认落点直观清晰；`0x68` 不回传具体落点，客户端预览与权威增量保持严格分离。
3. **青岚系统样炉前置验证**：
   - 实查 `deploy/gameplay/qinglan/prefabs/stone_hearth_forge.vxpd`（68 B `VXPZ`，`v3`，18 石 + `(0,1,0)` 1 块铜锻台 `24`）：铜 `24` 本身属于 `smelt_product`，绝不可把锻台格放进 `take(smelt_product)` 范围；且该开放结构尚未经热模拟证实能达 `1373.15 K` 炼铜；
   - 制作或升级 `VXPD v10` 系统样炉前，**必须先在真实 `World` 热模拟中以正式青岚目录逐提交证实**：留料不洒、合法供热点燃、达 `1373.15 K` 消耗还原剂炼出铜、`take` 取出成品且完好保住锻台核心；原有 `v3` 定义仍被旧实例引用时保持可读，不给旧实例回溯强加新绑定。

---

## 5. 分片实施计划与测试矩阵（严格遵守 `../Voxim/Docs/Testing.md`）

| 切片 | 范围与核心交付 | 最小充分测试与必含反例（先红后绿） |
| :--- | :--- | :--- |
| **Slice 0（前置现役缺陷）** | 修复 `W/items.ex:492-516` `check_station` 手造 `owner: {0, 0}` 导致 Prefab 铜锻台温度误读的现役真 Bug，改用 `Canonical.fetch_target_at/2`。 | **Layer 2.2**：真实 `World` 放置含铜锻台宏格的 Prefab（真实 `owner != {0,0}`）→ 冷态拒锻 → 加热达温后成功锻造铜刃长剑（改前红、改后绿）。 |
| **Slice 1：共享契约、`VXPD v10`、`VXPZ` 与 `0x89` 线协议** | • `mmo_contracts`：`BlueprintActions`（含共享燃料/冷却/冶炼谓词）+ `0x89`（36 B 含 `extinguish_flag`）+ 顺延 Hello；<br/>• `voxel_region`：`Prefab` `VXPD v10`（单 `occurrence` 语义 + 递归对齐透传 + 预算核定）、`Catalog.Descriptor` 轻量投影、`DiskCodec` `VXPZ` 压缩；<br/>• `Voxim`：`VoxelPrefabDefinition` `v10` 与 `VoxelGateCodec` `0x89`。 | **Layer 2.1（双端手算黄金 + 越界反例）**：<br/>• 同一子件引用两次、负坐标 + 24 向旋转、纯微格带动作对齐、`v10` 无呈现绑定（`b=0`）、`v4` `b=0` 拒绝、旧版尾随垃圾、越界字节（`>8` 条、`>16` 格、非 `:ignite` 置 `bit 7`）；<br/>• `VXPZ` 压缩/还原 SHA-256 逐位一致；<br/>• G0 31 份冻结样本与 `VXPD v1–v9` 全绿。 |
| **Slice 2：服务端 `World.BlueprintActions`、三步装页与 Gate/Scene 派发** | • `voxel_region`：`World.BlueprintActions`、`Closure` / `prepare_intent` 三步装页、`Access` 登记、完整公会主体透传、`Production` 整格共同结算；<br/>• `gate_server` / `scene_server`：`0x89` 派发与实心填入附带角色身体胶囊快照。 | **Layer 2.2（真实 `World` 文件日志 + 必含反例）**：<br/>• **远空近满反例**（远格空格排第 1、近格满格排第 2，必拒而非远距写入）；<br/>• **冷实例退休 → locator 恢复 → 跨页空腔装页 → 电路跨页延后重放**（缺页不扣序号/冷却/料，同序重放只结一笔）；<br/>• **压实 + 冷重启**：玩家整格放矿热变铜后压实重启仍可 `take`；**天然铜初生格必拒**；**Prefab 锻台核心格必拒**；<br/>• **双付/相态反例**：材料 `46`（无掉落双付）、`32–39`（`262,144` 精确成本）、无数量天然水、带量冰、半燃煤余量折算、两人并发点最后一块冷煤（后到者拒单绝不付费灭火）、公会地块授权、角色身体阻挡、拆/替实例后失效。 |
| **Slice 3：客户端 `[F]` 交互、编辑器草稿、验证样炉与双端短场景** | • `Voxim`：`.vxdraft` 兼容升级与编辑器区域绑定、`VoxelNearbyInteraction` 绑定行（仅绕过射线剔除）与淡线框高亮、`Voxel.BlueprintAction.*` CLI；<br/>• 经真实热模拟验证的 `VXPD v10` 系统样炉；<br/>• 双端真实 QUIC 短场景验收。 | **Layer 2.1 + 2.3（遵循 `Testing.md §2.2–2.3`）**：<br/>• UE Automation 覆盖 `.vxdraft` 含呈现+动作往返、旋转/撤销、附近列表近距/去重/显式点灭分态；<br/>• **短场景不靠墙钟空等长时冶炼**：长时热演化在 Layer 2.2 用正式参数逐提交证实；Layer 2.3 双端实机用合法前序准备可取成品，真实按 `[F]` 完成装煤、供热点火、取铜并逐笔核对双端 `seq`/余额/拒绝提示与截图。 |

---

### 2026-12-17 方案 A 修订（炉体挂载块与 Hello 71 主线集成）

- **挂载方块 `triggers` 与既有开关/信标可见性统一**：`VXPD v10` 每条绑定增加 `triggers`（1..16 个须被蓝图自身实心宏格或微格占用的本地宏格，拒绝挂空气），与作业目标格 `cells` 分离。客户端删除 `VoxelNearbyInteraction.cpp` 中针对蓝图的射线绕过特例，挂载块直接复用 `CollectNearby::Add` 的 `RaycastVoxels` 精确遮挡、距离（≤ 3.0 m）、视角+距离排序与最近可见载体去重；服务端按存活挂载块核验 3 m 距离，全部挂载块被毁或易主时显式拒单 `:trigger_missing`。动态按炉内状态隐藏/禁用菜单项留给后续玩家魔法传感与逻辑接线系统，不在此硬编码。
- **青岚微格欧式熔炼锻炉**：`stone_smelting_furnace.vxpd` 以 23 宏格热核 + 薄壳 1/8 m 微格立面呈现，`加燃料`/`炉火` 挂在下层火门石拱 `{0, 1, -1}`，`投矿料`/`取成品` 挂在上层铆钉锻铁矿门 `{0, 2, -2}`。
- **主线版本号协调**：因主线 `master`/`main` 已由地脉透视（48 `ProspectResult` 多格显像）占用 **Hello 70**，本特性在保留全部 Hello 70 帧布局的基础上顺延至 **Hello 71**，启用体素可靠流 `0x89`（36 B）与 `VXPD v10`。

## 6. 明确不做清单（反模式约束）

1. **不做**任何 UGC 拓扑识别、`BuildingType` 枚举或“自动发现房间/炉口”的启发式规则。
2. **不做**实例级可写配置表、世界自由空气格绑定或跨子件递归扁平合并。
3. **不做**端口内部缓存/虚拟燃料槽/抽象容器格子 UI（严守 `R8 §4、§5`）。
4. **不做**后台定时抽送、管道或漏斗自动搬运，也不做点火失败后台循环补扣（严守 `R8 §11`）。
5. **不做**第二套自定义限频表或绕过 `Closure` 的裸冷页读写。
6. **不做**在投料菜单中强塞 `liquid_sight` 或“防全封闭石棺材”的越界物理审查。

---

## 7. 生产玩法能力地图与后续独立议题边界（不一次封版）

根据 2026-12-15 `xhigh` 评审结论，以下能力作为**现状边界地图**供后续设计对齐，**撤销“一次封版通用空框架”的设想**；本决策稿（蓝图显式 `[F]` 作业绑定）完全独立交付，不等待以下任一议题：

- **现有已落地底座**：空间占用/散体/水冰岩浆相变（`Canonical`/`Phase`/`Liquids`）、热传导/灰体辐射/耐热（`Thermal`）、直流电/温差石/蓄能石/温敏电导（`Circuit`）、灵炁结构与多部件刚体（`Magic.Structure`/`Mechanisms`）、局部还原剂通路（`Passage`/`ReactionSupply`）、燃烧与单向转化（`Combustion`/`Transform`）、设施核心（`Items.md §5.1` 锻台/溜槽）。
- **后续按真实调用方独立立项的议题（绝不提前写空语法）**：
  1. **通气度与闷窑炭化**（独立立项）：需先定义有限 XYZ 下的外气/封堵局部语义、Rust 热内核熄火与魔法倍率叠加的守恒账、半烧木材炭化的余燃料收支，并以 `thermal_fire_benchmark_test.exs` 实测 1000+ 燃烧格火场性能。
  2. **液态相族去硬编码迁移**（等首个新液态材料如液态铜真正立项）：实查涉及服务端 14 个 `.ex` 与客户端 13 个非测试 `.h/.cpp` 文件（水/岩浆专用碰撞、雪→水→冰非对称回凝、水面渲染与落液解码），作为独立双端迁移切片推进。
  3. **普通导体电流消费与有序多去向转化**（等首个电解工艺或首个同源双去向材料出现）：电流仅限热拍内存态 `run → commit → HeatCommit` 短命传递（不落盘、不改协议），并先定义真实电解耗电、多料体积配比、冷却历史或炉渣占位失败语义，再按需扩展数据结构。
  4. **未覆盖域（按未来玩法阶段再议）**：农业生长与环境时间、转矩机械加工、多成分溶液混合、多产物排放与 NPC 守炉技能（`NpcServer` 届时直接复用本文 `World.BlueprintActions` 权威入口）。
