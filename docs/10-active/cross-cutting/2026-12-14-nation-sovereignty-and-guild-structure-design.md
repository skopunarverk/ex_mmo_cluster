---
status: active
subsystem: cross-cutting
created: 2026-12-14
owner: ex_mmo_cluster + Voxim
doc_type: architecture-decision
---

# 国家主权、公会结构与冒险者公会架构设计（决策稿）

> **分类**：全局系统架构设计（跨 `mmo_contracts`、`data_service`、`world_server`、`scene_server`、`voxel_region`、`gate_server` 与 `Voxim` 客户端）。
>
> **状态**：**Sov-1（`b8c4693b` / `0c9c9ea6`）、Sov-2（`871d3d5c`）与 Sov-3（32 m 行政分区、建地政策与公会圈地）均已实现并实跑全绿（2026-12-14）**；Sov-4–Sov-6 待按片推进。
>
> **前置事实与相关文档**：
> - 阵营与关系蓝图：[`../../../Voxim/Docs/Factions.md`](../../../../Voxim/Docs/Factions.md)（P1 已上线：[`orgs`](../../../apps/data_service/priv/repo/migrations/20261007000001_create_orgs.exs) / [`MmoContracts.Relation`](../../../apps/mmo_contracts/lib/mmo_contracts/relation.ex)）
> - 服务端统一授权：[`2026-10-30-server-authorization-design.md`](./2026-10-30-server-authorization-design.md)（[`VoxelRegion.Access`](../../../apps/voxel_region/lib/voxel_region/access.ex) / [`VoxelRegion.Protection`](../../../apps/voxel_region/lib/voxel_region/protection.ex) / [`VoxelRegion.World.Claims`](../../../apps/voxel_region/lib/voxel_region/world/claims.ex)）
> - 经济、声望与合约：[`../economy/2026-12-02-economy-e4-reputation-and-contracts-design.md`](../economy/2026-12-02-economy-e4-reputation-and-contracts-design.md)（[`DataService.Reputation`](../../../apps/data_service/lib/data_service/reputation.ex) / [`DataService.Contracts`](../../../apps/data_service/lib/data_service/contracts.ex)）
> - 浮空岛混合领地：[`../floating-island/2026-12-07-galaxia-floating-island-design.md`](../floating-island/2026-12-07-galaxia-floating-island-design.md)（`{:guild, org_id}` 与 `claim_policy`）
> - 城市规划与地块打包：[`2026-12-10-city-planner-architecture-design.md`](./2026-12-10-city-planner-architecture-design.md)（[`WorldServer.CityProject`](../../../apps/world_server/lib/world_server/city_project.ex) / `VoxelRegion.World.Parcel`）
> - 系统正交总纲：[`../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)

---

## 1. 目标、非目标与已拍板决策

### 1.1 目标

建立一套**四层正交、可独立演进**的社会组织与空间主权架构，在现有体素保护区（`VoxelRegion.Protection`）、统一授权（`VoxelRegion.Access`）、组织与关系（`DataService.Orgs` / `MmoContracts.Relation`）以及复式经济/声望/合约（`DataService.{Economy,Reputation,Contracts}`）之上，回答四个正交问题：

1. **你是谁的人？**（政治归属主链：`个人 → 玩家公会 → 国家/联盟`）
2. **你持有什么行业/公共资格？**（非排他公共行会轴：`冒险者公会` 及未来扩展的工匠/法师/商盟等）
3. **这片大地归谁管、按什么法律与建地政策运行？**（宏观主权层：固定 32 m 行政分区 + 实体体素主权核心）
4. **这栋房子/这片院子归谁造、主权变更时怎么保住玩家心血？**（微观产权层：`VoxelRegion.Protection` 生命周期与安全打包撤离）

### 1.2 用户已拍板的核心决策（2026-12-14）

| 编号 | 决策主题 | 已拍板结论 |
| --- | --- | --- |
| **D1** | 冒险者公会定位 | **跨国中立的公共机构（非排他）**：可与玩家公会、国籍并存，靠声望与委托升级职阶，不污染敌我关系主链；同一套模型未来可扩展至工匠协会、法师学会、商盟等行业行会。 |
| **D2** | 公会 / 联盟 / 国家隶属 | **三层解耦单主链**：玩家公会可保持自由中立、可效忠 NPC 系统国家，也可由多个公会结成**联盟（Alliance）**在零安立国成为玩家国家；角色每层最多隶属一个（`个人 → 玩家公会 → 国家/联盟`）。 |
| **D3** | 玩家主权建立与维持 | **实体体素主权核心（界碑/主权塔）+ 持续物资/能量维护**（借鉴 EVE Equinox）：须在领地内真实建造并持续供能/补料，断供或失守经宽限/攻防窗口后失权。 |
| **D4** | 主权易手/停维护时的建筑处置 | **保护心血优先**：主权易手或停维护后，原地块进入**冻结宽限期**（只读、不可强拆）；原主可在宽限期内导出蓝图/地块打包撤离或与新主权方续租，期满后按规则安全封存并释放土地。 |

### 1.3 非目标（本阶段刻意不做）

- **不取代微观产权层**：主权层不管单格体素挖放、不重写物理绝热边界，那些继续由 `VoxelRegion.Protection` 与 `VoxelRegion.Access` 独占。
- **不做复杂议会选举/立法脚本引擎**：政体权力通过有限、确定的原子权限位与结构化策略字段（安全等级、税率、建地政策）表达，不发明策略 DSL（遵守 `AGENTS.md §2.2「极简哲学」`）。
- **不把多世界联邦海关揉进主权层**：T0/T1/T2 跨世界信任边界归 [`2026-12-08-qinglan-federated-worlds-concept-design.md`](./2026-12-08-qinglan-federated-worlds-concept-design.md)，本设计每个 `VoxelRegion.World` 域各自维护本地主权分区与产权。
- **不与当前已落地的 `MmoContracts.Relation` 敌我五关规则打架**：冒险者公会不介入敌我解析；玩家公会/联盟/国家沿用并自然扩展既有五关解析。

---

## 2. 证据优先决策（业界实践对照）

| 架构问题 | 采用方案 | 业界依据与来源 | 与本项目约束的对应与取舍 |
| --- | --- | --- | --- |
| 政治归属 vs 公共行会分离 | **政治主链严格排他（1 对 1）** + **行业/冒险者行会非排他（多对多）** | **FF14**（Grand Company 国家军队 vs Free Company 玩家部队分离）；**ESO**（NPC Guilds 如 Fighters/Mages/Undaunted 全部可兼任，靠专属玩法升阶，独立于玩家公会）；**EVE Online**（严格一人一 Corp → 一 Alliance） | 解决“加了政治公会还能不能当冒险者”和“独狼玩家归属感”矛盾；保证敌我关系、公会税（`orgs.tax_bps`）和宣战资格永远无歧义。 |
| 玩家公会治理 | **原子权限集合 + 自定义职位（Title）** | **EVE Online** Corporation Roles & Titles；**NIST RBAC**（ANSI INCITS 359-2004） | 替换当前“同公会全员皆可改公会地块”的粗粒度判定，且可直接映射到 `VoxelRegion.Access` 的授权上下文，避免每次加新操作全仓扫权限。 |
| 零安主权建立与维持 | **实体主权核心（Sovereignty Hub）+ 物资/能量持续补给 + 固定攻防时段** | **EVE Online Equinox**（以统一 Sov Hub 替代纯后台扣钱 TCU/IHub，由本地资源/燃料供能维持运转，补给线成为真实冲突点）；**Albion Online**（定时窗口攻防，避免凌晨偷城） | 完美契合 Voxim「真实体素建造 + 热/电/材料涌现 + 物理物流」的核心体验：保卫国家不是给数据库充值，而是建造要塞、保障燃料/能量供应链。 |
| 系统国家 vs 玩家国家共存 | **NPC 国家核心区永固 + 边境战区可轮换 + 零安联盟立国** | **Albion Online**（Royal Continent Faction Warfare vs Outlands 领地）；**EVE Online**（Empire High/Low-Sec vs Null-Sec Sov） | 给休闲/创造玩家提供永不崩塌的安全家园（青岚高安/城区），同时给大型玩家社群留出零安建国与地缘博弈舞台。 |
| 主权易手时保护玩家建筑 | **冻结宽限期 + 蓝图/地块打包撤离 + 续租谈判** | **EVE Online** Asset Safety（建筑被毁后个人资产安全转移并付取回费，防止一次失守直接劝退）；本仓已有 `VoxelRegion.World.Parcel`（`parcel_export` / `VXPL`）与 `Prefab` 机制 | 体素建筑凝结大量手工心血；用冻结宽限期 + 现有 Parcel/Prefab 打包能力，既让主权胜者拿到土地控制权，又守住“不让玩家心血一夜清零”的留存底线。 |

---

## 3. 四层正交总体架构与开工前自查

### 3.1 四层关系总图

```mermaid
flowchart TB
  subgraph L1["层 1：政治归属主链（DataService.Orgs，排他）"]
    C["Character<br/>guild_id / nation_id"]
    G["Guild（玩家公会）<br/>自定义职位 · 原子权限 · 金库 · 税率"]
    S["Sovereign（国家/联盟）<br/>system_nation | alliance<br/>外交锁定立场 · 战区/零安主权"]
    C --> G --> S
  end

  subgraph L2["层 2：公共/行业行会（DataService.Orders，非排他）"]
    O["Order（冒险者公会 / 未来工匠·法师·商盟）<br/>跨国中立 · 复现声望账本 · 职阶 · 委托板"]
    C -. "多对多注册（不进敌我链）" .-> O
  end

  subgraph L3["层 3：宏观主权层（WorldServer.Sovereignty + ZoneGrid）"]
    Z["32m 行政分区 Zone<br/>sovereign_id · security_tier · land_policy · tax_bps"]
    H["实体主权核心 SovHub（零安）<br/>World 体素结构 · 燃料/能量供能 · 状态机"]
    S -- "拥有主权" --> Z
    H -- "维持片区主权活性" --> Z
  end

  subgraph L4["层 4：微观产权层（VoxelRegion.Protection + Access）"]
    P["1m 宏格保护区 Plot<br/>holder: :reserved | {:character, cid} | {:guild, id} | {:order, id}<br/>lifecycle: active | frozen_grace"]
    Z -- "单向约束：建地政策 & 状态转换触发" --> P
    G -. "持有公会地块" .-> P
    O -. "持有特许中立分会飞地" .-> P
  end
```

### 3.2 跨层唯一事实源（SSOT）分工

| 事实 | 唯一 Owner | 持久化位置 | 派生物 / 只读消费方 |
| --- | --- | --- | --- |
| 组织结构、成员、职位、外交立场 | `DataService.Orgs` | PostgreSQL（`orgs`, `org_roles`, `org_memberships`, `org_standings`） | `SceneServer` 实体档案、`MmoContracts.Relation`、`VoxelRegion.Access` 主体权限、客户端名牌 |
| 行业行会注册与职阶 | `DataService.Orders` + `DataService.Reputation` | PostgreSQL（`order_memberships` + 既有 `character_reputations` / `reputation_entries`） | 委托准入、客户端冒险者徽章/职阶卡、NPC 分会服务 |
| 行政分区归属、安全等级、建地政策、主权核心生命周期 | `WorldServer.Sovereignty`（权威编排）+ `DataService.Sovereignty`（持久化） | PostgreSQL（`sovereignty_zones`, `sovereignty_hubs`）+ 内存只读 32 m 查表快照 | `VoxelRegion.World.Claims`（建地政策）、`SceneServer`（合法性/安全区提示）、客户端地图主权图层 |
| 地块矩形、持有者、生命周期（`active`/`frozen_grace`）与物理边界 | `VoxelRegion.World`（`Protection` + `Claims`） | `VoxelRegion` 事务日志与检查点 | `VoxelRegion.Access`（写集校验）、客户端 `FVoxelProtectionMirror` |
| 货币税收、地租、悬赏托管、组织金库 | `DataService.Economy`（复用 `{:org, org_id}` 账户） | PostgreSQL 复式账本（严格 `Σbalance == 0`） | 市集/合约/地租/公会提款回执 |

### 3.3 《系统正交》开工前自查清单

1. **本系统对外承诺哪些时间性不变量？谁持续维护？**
   - **不变量 T1（在线会话权限与立场活性）**：玩家在线期间被升职/降职/踢出公会、或公会加入联盟/宣战时，不能等下次重新登录才生效（解决目前 P1 `DataService.Orgs.profile/1` 只在登录时拉取一次的已知短板）。
     - **维护者**：`WorldServer.OrgEvents`（或复用 `WorldServer.Session` 路由）在 `DataService.Orgs` 写入成功后，按在线成员列表广播结构化事件，实时刷新 `SceneServer` 玩家实体档案、`VoxelRegion.Access` 主体缓存与 AOI `EntityRelation`。
   - **不变量 T2（零安主权核心供能活性与状态推进）**：主权核心一旦锚定，其燃料消耗、锚定倒计时、断供宽限期、攻防窗口必须由服务端按确定时钟持续推进，不能靠玩家“去点一下才结算”。
     - **维护者**：`WorldServer.Sovereignty` 持独立周期调度器（基于 `WorldTime` 与持久化截止时间戳 `next_transition_at`），重启后立即扫出到期状态机并幂等推进，杜绝“一次性建立、没人管”。
   - **不变量 T3（冻结地块宽限期到期推进）**：地块进入 `frozen_grace` 后记录确定 `grace_expires_at`，到期由 `WorldServer.Sovereignty` 触发 `VoxelRegion.World` 幂等完成安全封存与释放，不依赖原主或新主在线。
   - **不变量 T4（主权核心体素实体与主权记录一致性）**：若主权核心体素在 `VoxelRegion.World` 被物理摧毁或拆除，主权状态必须同步感知。
     - **维护者**：`VoxelRegion.World` 在核心结构损坏/毁灭提交时，发显式领域事件给 `WorldServer.Sovereignty`；`WorldServer.Sovereignty` 启动校验时也与 `World` 核对核心存活状态（自愈）。
2. **依赖别的系统的哪些行为？是否均为显式契约？**
   - 依赖 `VoxelRegion.Access` 执行保护区写拦截（显式契约：`principal` 携带 `guild_id` 与权限集，不再由 `Access` 反向查库）。
   - 依赖 `DataService.Reputation` 提供冒险者公会声望分（显式契约：唯一声望账本，禁止在 `Orders` 中复制声望计数）。
   - 依赖 `DataService.Economy` 处理所有地租、悬赏托管与组织税收（显式契约：幂等键 + 复式零和事务）。
   - 依赖 `VoxelRegion.World.Parcel` 完成冻结地块的安全导出与清理（显式契约：仅 `:operator` / `:system` 编排调用，返回确定 `VXPL` 资产包）。
3. **有没有引入隐藏耦合？**
   - **冒险者公会 vs 政治主链**：改冒险者公会职阶或发委托，完全不触碰 `MmoContracts.Relation` 与 `orgs.tax_bps`。
   - **宏观主权 vs 微观物理**：改一个 32 m 分区的归属国或税率，**零触碰** `VoxelRegion.Protection` 的热/电/液绝热缓存（只有地块本身创建/删除/状态切换时才触发 `Protection` 事务）。
   - **主世界 vs 浮空岛**：每个 `world_id` 拥有独立 `ZoneGrid`，互不干扰。

---

## 4. 组织与公会体系设计

### 4.1 统一组织模型与三层政治主链

在现有 [`orgs`](../../../apps/data_service/priv/repo/migrations/20261007000001_create_orgs.exs) 表（已有 `kind`, `name`, `nation_id`, `tax_bps`）上平滑扩展，所有组织继续共享统一 ID 空间（天然兼容 `{:org, org_id}` 复式账本金库与 `DataService.Reputation` 声望目标）：

| `orgs.kind` | 定位 | 能否拥有主权分区 | 上级归属 | 成员关系 |
| --- | --- | --- | --- | --- |
| `system_nation`（兼容原 `nation`） | NPC 系统国家（青岚国、北原国等，对应 `TheWorldBook` 政体） | 是（核心区永固 + 战区可争夺） | 无（顶层） | 国民（可直属，或经效忠该国的玩家公会隶属） |
| `alliance` | 玩家联盟 / 玩家国家 | 是（零安主权，由下属公会共同维护） | 无（顶层）；记录 `executor_guild_id`（执政公会） | 由若干 `guild` 组成 |
| `guild` | 玩家公会 | 否（直接领地权通过所属联盟取得；自身可持有公会保护区地块） | `sovereign_id` 可为 `nil`（自由中立）、某 `system_nation`、或某 `alliance` | 玩家/NPC 角色（每人最多 1 个） |
| `order` | 公共/行业行会（首推 **冒险者公会**，后续可扩展工匠/法师/商盟） | 否（仅在各主权国城区持有特许中立分会飞地） | 无（跨国中立） | 角色多对多注册（**非排他**，见 §4.3） |

**政治主链规则（严格继承并补全 [`Factions.md §2.1`](../../../../Voxim/Docs/Factions.md#L23-L29)）**：

1. 每个角色在政治轴上最多一条单链：`Character → Guild（0..1） → Sovereign（0..1，即 system_nation 或 alliance）`。
2. **公会的三种政治姿态**：
   - **自由中立公会**（`sovereign_id = nil`）：不参与国战，成员可自由出入各国城区，可在允许区域建公会基地。
   - **效忠系统国家的公会**（`sovereign_id = system_nation_id`）：成员自动同属该国国籍，享受该国市集/审批便利，并可响应国战。
   - **加入联盟的公会**（`sovereign_id = alliance_id`）：成员政治顶层为该联盟；当联盟在零安建立主权核心后，该联盟即成为**玩家国家**，对外以统一顶层政体参与外交与零安治理。
3. **关系解析（[`MmoContracts.Relation`](../../../apps/mmo_contracts/lib/mmo_contracts/relation.ex)）兼容性**：
   - 现有 `resolve/4` 的 `[:guild, :nation]` 两层抽象完全适用，只需将概念上的 `:nation` 泛化为顶层 `:sovereign`（涵盖 `system_nation` 与 `alliance`），五关优先级（硬规则 → 锁定立场 → 普通立场 → 反向敌对 → 中立）一行不改即可成立。
   - 同联盟下不同公会的成员，因为共享同一顶层 `sovereign_id`，自动命中“同属 XX 联盟（自己人）”规则。

### 4.2 玩家公会职位与原子权限（RBAC）

新增 `org_roles`（自定义职位表）与 `org_memberships`（成员职位表，仍由 `characters.guild_id` 唯一约束保证一人一公会），采用 **原子权限集合（bitmask / 枚举集）**：

| 原子权限 | 说明 | 消费方 |
| --- | --- | --- |
| `invite_member` | 发出入会邀请、审批入会申请 | `DataService.Orgs` |
| `kick_member` | 移除低级成员 | `DataService.Orgs` |
| `manage_roles` | 创建/编辑职位、授予成员职位（不能高于自身） | `DataService.Orgs` |
| `set_diplomacy` | 声明公会对外普通立场（友好/中立/敌对） | `DataService.Orgs` |
| `declare_war` | 发起宣战、投降、申请加入/退出联盟 | `WorldServer.Diplomacy` |
| `manage_treasury` | 从 `{:org, guild_id}` 金库提取或调拨资金 | `DataService.Orgs.withdraw_org_funds` |
| `set_tax` | 调整公会交易税率（`tax_bps`，0–2000） | `DataService.Orgs.set_tax_bps` |
| `build_on_guild_plot` | 在 `{:guild, guild_id}` 保护区内挖放/放置/施法/拆改 | `VoxelRegion.Access` |
| `claim_guild_plot` | 以公会名义圈定/释放/续租公会地块 | `VoxelRegion.World.Claims` |
| `manage_sov_hub` | 锚定、升级、装填维护燃料或转移联盟主权核心（执政公会授权职位） | `WorldServer.Sovereignty` |

**默认预设职位**（建会时自动生成，会长可自定义新职位）：
- `leader`（会长）：全权限 + 转让会长 / 解散公会（不可剥夺）。
- `officer`（管理）：除转让/解散与任命同级管理外的大部分治理权。
- `builder`（工匠/建设者）：`build_on_guild_plot`。
- `member`（普通成员）：默认仅共享社交/队标/公会频道，可按公会风格决定是否勾选 `build_on_guild_plot`。

### 4.3 冒险者公会（及非排他公共行会 `order`）

冒险者公会是**跨国中立的公共机构**，彻底解耦于玩家的政治立场与帮派纷争：

#### 1. 核心数据与单一真值复用

- **行会定义**：直接作为 `orgs` 表中 `kind = "order"` 的一行（例如 `Adventurer's Guild / 冒险者公会`），因此**自动拥有**：
  - 复式账本账户 `{:org, order_id}`（收委托托管手续费、发官方悬赏池）；
  - 个人声望目标 `org_id`（直接复用 [`DataService.Reputation`](../../../apps/data_service/lib/data_service/reputation.ex)，零重复记账）；
  - 保护区持有者身份 `{:order, order_id}`（用于各国城区内的中立分会馆）。
- **新增极薄表 `order_memberships`**：
  - 字段：`character_id`, `order_org_id`, `rank`（整型职阶，如 1..6 对应 `见习 / 铁 / 铜 / 银 / 金 / 秘银`）, `status`（`active | suspended`）, `joined_at`, `promoted_at`。
  - 主键：`(character_id, order_org_id)`——天然支持角色**同时加入多个行业行会**（冒险者公会 + 未来工匠行会/法师学会），且与 `characters.guild_id` / `nation_id` 完全正交。

#### 2. 职阶晋升与玩法闭环

```mermaid
flowchart LR
  Join["在任意主城分会注册<br/>成为见习冒险者（零门槛）"] --> Board["委托板（复用 DataService.Contracts）<br/>NPC 官方委托 + 玩家/公会悬赏"]
  Board --> Party["单人或组队执行<br/>（复用 WorldServer.Party 共享进度）"]
  Party --> Settle["回分会验收结算<br/>复式账本发赏金 + Reputation 记声望流水"]
  Settle --> Promote["声望达标 + 晋升考核<br/>升级职阶（铁→铜→银→金→秘银）"]
  Promote --> Unlock["解锁高阶委托 · 跨国中立驿站/信标折扣<br/>荒野临时营地特许 · 高危秘境准入"]
```

- **委托板（无缝扩展现有 `DataService.Contracts`）**：
  - 现有 `Contracts` 已实现物品打包合约与复式账本 Escrow 托管；在其基础上增加委托类别（初期支持 **材料征集/运送**、**区域清剿/采集实证**、**城市/基建施工外包（对接 `CityProject` 施工单元回执）**）。
  - 冒险者公会既发布系统/NPC 国家委托，也接受玩家个人或玩家公会出钱挂单（公会在结算时抽成少量服务费，形成自然货币 Sink）。
- **跨国中立与戒律**：
  - 冒险者公会在各国主城（青岚、北原等）均通过主权国特许获得分会飞地（`holder = {:order, adventurer_guild_id}`）。
  - 分会飞地叠加**中立停火区**属性：无论青岚国与北原国是否处于国战状态，交战双方成员在冒险者公会分会内均不得互相伤害、照常交接委托。
  - 若玩家在分会内或针对冒险者公会护送/NPC 犯罪，直接扣减其对冒险者公会的个人声望；跌破敌对阈值后 `status` 变为 `suspended`（吊销徽章、暂停接单与驿站服务），须通过赎罪委托修复声望。

---

## 5. 国家主权与行政分区设计

### 5.1 宏观主权层（ZoneGrid）与微观产权层（Protection）分离

沿用 [`Factions.md §5.1`](../../../../Voxim/Docs/Factions.md#L87-L95) 的空间分层，每个 `VoxelRegion.World` 域各自维护独立的 2D 行政分区表：

- **网格粒度**：固定 **32 m × 32 m**（对齐 2×2 chunk），查询 `floor(x / 32), floor(z / 32)` 常数时间 O(1)；16 km × 16 km 世界仅 512 × 512 格（2 字节 zone_id ≈ 512 KB 内存，常驻 ETS / 不可变二进制数组，零锁读）。
- **分区实体（`sovereignty_zones`）**：多块 32 m 格子共享同一 `zone_id`，改属性只改一行：

| 字段 | 类型 | 语义 |
| --- | --- | --- |
| `zone_id` | `uint16` | 分区唯一编号（按 `world_id` 隔离） |
| `world_id` | `string` | 所属体素域（如 `"qinglan"` / `"galaxia"`） |
| `name` | `string` | 地名（客户端进入边境横幅显示，如“青岚主城 · 西市”“苍原零安 04 区”） |
| `sovereign_id` | `org_id \| nil` | 当前主权政体（`system_nation` 或 `alliance`；`nil` 表示无主零安） |
| `security_tier` | `city \| high_sec \| low_sec \| warzone \| null_sec` | 法律与安全等级（与 `Factions.md §5.2` 逐项一致） |
| `land_policy` | `map` | 本分区对 `VoxelRegion.Protection` 的单向准入规则（见 §5.3） |
| `tax_bps` | `0..2000` | 主权地租/交易附加税率（流入 `{:org, sovereign_id}` 金库） |
| `hub_id` | `uuid \| nil` | 零安片区绑定的实体主权核心 ID（NPC 固定核心区为 `nil`） |

### 5.2 两类主权的建立与维护

#### A. NPC 系统国家主权（青岚国、北原国等）

- **城区（`city`）与高/低安郊野（`high_sec` / `low_sec`）**：由世界资产初始化，主权永固，玩家无法通过武力消灭系统国家，保障休闲玩家、市集与新手体验的长期稳定。
- **边境战区（`warzone`）**：划定在国界低安带；定时开放战区据点争夺，由参战国民兵/玩家公会协助占领。易手后切换战区归属国，向占领国国民与参战公会发放税收折扣、声望与稀有采集加成。

#### B. 玩家联盟零安主权（实体体素主权核心 · 借鉴 EVE Equinox）

零安（`null_sec`）被预划分为若干战略片区（Sector，例如每个片区覆盖数个 32 m 格并拥有明确的地理核心位或允许片区内自选锚点）。**主权必须附着在真实世界的一座体素主权核心（Sovereignty Hub / 界碑）上**：

```mermaid
stateDiagram-v2
  [*] --> Unclaimed: 无主零安片区
  Unclaimed --> Anchoring: 联盟(具 manage_sov_hub 权限)建造主权核心，进入公示倒计时(如 24h)
  Anchoring --> Unclaimed: 锚定期被摧毁或主动取消
  Anchoring --> Active: 倒计时完成且首笔燃料/能量就绪，zone.sovereign_id 切换为该联盟
  Active --> LowFuel: 燃料/能量耗尽，进入欠供预警(如 72h)
  LowFuel --> Active: 补足维护物资/能量
  LowFuel --> Expired: 宽限期满仍断供
  Active --> Contested: 敌对联盟在攻防时段攻击核心，或正式宣战触发争夺窗口
  Contested --> Active: 守方守住窗口并修复核心
  Contested --> Transferring: 核心被攻破/夺取
  Transferring --> Active: 新联盟完成接管锚定(区内旧地块转冻结宽限)
  Expired --> Unclaimed: 核心离线/拆除(区内旧地块转冻结宽限)
```

**关键机制约束**：
1. **实体燃料/能量维护（防鬼城寡头圈地）**：
   - 主权核心运行需要周期消耗真实材料或热电/灵能供应（例如燃料棒/高能材料/基础建材，直接消耗本仓既有材料体系），并可按联盟控制的片区总数施加**边际递增系数**（例如占第 1 个片区消耗 $1\times$，第 5 个片区每座消耗 $2\times$），从物理与后勤上自然限制超级寡头无成本圈光全图。
2. **固定攻防时段（Vulnerability Window）**：
   - 联盟可为自家主权核心设定每日/每周固定易伤时段（如晚上 20:00–22:00 ± 1h，修改时段须提前 48h 生效），防止凌晨三点偷家毁掉玩家作息。
3. **跨物理域正交**：
   - 浮空岛（如 Galaxia）本身就是一个独立 `VoxelRegion.World`，其主权直接按该域的 `ZoneGrid` 独立管理，不与下方主世界冲突。

### 5.3 主权对微观产权的单向契约（建地政策 + 心血保护）

#### 1. 统一的建地政策 `LandPolicy`

取代目前仅支持浮空岛的零散 `claim_policy`（[`claims.ex`](../../../apps/voxel_region/lib/voxel_region/world/claims.ex#L104-L127)），由 `WorldServer.Sovereignty` 按目标矩形覆盖的所有 32 m 分区联合下发：

| 分区类型 | 默认 `LandPolicy` |
| --- | --- |
| `city`（城区） | `free_claim: false`，`approval_mode: :government_or_city_plan`，需经城区地契租赁/购买或 `CityProject` 审批落块，并遵守城区声望下限 |
| `high_sec` / `low_sec`（系统郊野） | `free_claim: true`，限个人/公会总面积与块数上限、禁认领主城核心半径，支持基础周期维护费（防永久废墟占位） |
| `warzone`（战区） | `free_claim: false`（仅允许临时战备/据点设施，防在交火点圈无敌地皮） |
| `null_sec`（无主零安） | 允许个人/公会临时圈地，无国家卫兵保护 |
| `null_sec`（联盟主权区） | 由主权联盟在允许范围内配置：`allowed_claimants`（`:alliance_only | :friendly_and_above | :public_with_rent`）、`rent_per_m2_weekly`、是否允许个人认领 |

> 跨分区校验规则：一次认领矩形若跨越多块 `Zone`，必须同时满足所有被覆盖分区的 `LandPolicy`（最严交集），且禁止单块保护区跨越不同 `sovereign_id` 或 `security_tier`。

#### 2. 心血保护生命周期（用户拍板 D4）

为 `VoxelRegion.Protection` 的每条区域记录增加最小生命周期状态字段 `lifecycle`：

```mermaid
stateDiagram-v2
  [*] --> Active: 合法认领 / 审批 / 租赁生效
  Active --> FrozenGrace: 主权易手、核心失效、地块欠租超期或持有公会解散
  FrozenGrace --> Active: 宽限期内与新主权方达成续租或补缴欠费
  FrozenGrace --> PackedAndReleased: 原主主动触发地块打包撤离(Parcel 导出 VXPL 入安全库)
  FrozenGrace --> AutoVaultedAndReleased: 宽限期满(如 7 天)自动安全封存打包并释放土地
  PackedAndReleased --> [*]
  AutoVaultedAndReleased --> [*]
```

**冻结宽限期（`FrozenGrace`）的严格契约**：
- **不可破坏、不可新增**：原主与新主权方均不能在冻结地块内挖放/改建，物理边界依然保持绝热隔离（防止趁冻结放火烧房）。
- **原主权益**：可在宽限期内随时取走个人可搬运物资，或一键触发 **「地块安全打包」**——服务端直接复用现有 [`VoxelRegion.World.Parcel`](../../../apps/voxel_region/lib/voxel_region/world/parcel.ex) 的 `parcel_export` 管线，将地块内属于原主的体素/Prefab 打包为签名 `VXPL` 地块包存入个人/公会安全寄存库（可在新地块或沙盒中经合法扣料/校验复原），随后将原地块恢复天然基线并释放保护区。
- **新主权方权益**：宽限期内可向原主发送**续租报价**（含新税率/地租），双方互利时零损耗和平交接；若原主超期未处理，期满自动安全封存并释放土地，新主权方获得干净可用土地。

---

## 6. 现有代码接缝与必补缺口

本设计直接建立在本仓既有模块之上，只需补齐以下 5 处清晰接缝（零推倒重来）：

| 接缝模块 | 现状 | 本设计所需演进 |
| --- | --- | --- |
| [`MmoContracts.Voxel.Codec`](../../../apps/mmo_contracts/lib/mmo_contracts/voxel/codec.ex#L1556-L1600) & 客户端 [`VoxelProtection.h`](../../../../Voxim/Source/Voxim/Voxel/Net/VoxelProtection.h) | **真实缺口**：线协议 `encode_protection/1` 仅支持 `holder = 0/1/2`（删除 / `:reserved` / `{:character, cid}`），尚不支持服务端已实现的 `{:guild, org_id}` | 扩展线协议 `holder` 枚举：`3 = {:guild, org_id}`、`4 = {:order, org_id}`；并在保护区记录中补 1 字节 `flags`（表达 `active` / `frozen_grace`），同步更新客户端 HUD 与大地图着色。 |
| [`VoxelRegion.Access`](../../../apps/voxel_region/lib/voxel_region/access.ex#L255-L277) | 角色主体 `{:character, cid, guild_id}` 让**所有**同公会成员都能改 `{:guild, guild_id}` 地块 | 主体扩展为携带公会建造权限位（仅当成员当前职位含 `build_on_guild_plot` 时授予 `{:guild, guild_id}` 写权），不让 `Access` 直接查数据库。 |
| [`DataService.Orgs`](../../../apps/data_service/lib/data_service/orgs.ex) | `orgs.kind` 仅 `'nation' \| 'guild'`；无职位表；`profile/1` 只在登录时读一次 | 扩 `kind` 支持 `'alliance'` 与 `'order'`；补 `org_roles` / `org_memberships` / `order_memberships`；接入运行时组织变更事件推送（刷新在线会话 `Access` 主体与 AOI `EntityRelation`）。 |
| [`VoxelRegion.World.Claims`](../../../apps/voxel_region/lib/voxel_region/world/claims.ex) | 仅支持 `claim_policy`（主城禁建半径 + 单一 `required_guild_id`），无公会认领分支 | 改为消费 `ZoneGrid` 提供的 `LandPolicy`；支持带 `claim_guild_plot` 权限的成员以 `{:guild, guild_id}` 名义认领地块；支持冻结态 `FrozenGrace` 转换。 |
| [`DataService.Contracts`](../../../apps/data_service/lib/data_service/contracts.ex) & [`WorldServer.CityProject`](../../../apps/world_server/lib/world_server/city_project.ex) | `Contracts` 仅打包交易合约；`CityProject` 仅运维/作者批准 | `Contracts` 接入冒险者公会委托板与声望发放；`CityProject` 后续接入城区主权审批与冒险者/工匠外包工单。 |

---

## 7. 可观测面（CLI / 结构化日志 / 统计）

按 `AGENTS.md §3「先定义可观测面」`，实现前先冻结以下必出日志与 CLI 观测面：

1. **结构化日志事件**：
   - `org_membership_changed cid=… org_id=… kind=… action=join|leave|role_change perms=…`
   - `order_rank_changed cid=… order_id=… prev_rank=… new_rank=… reputation=…`
   - `sovereignty_zone_changed world_id=… zone_id=… prev_sovereign=… new_sovereign=… security_tier=… reason=…`
   - `sovereignty_hub_transition world_id=… hub_id=… from=… to=… fuel_remaining=… next_transition_at=…`
   - `protection_lifecycle_changed world_id=… region_id=… from=active to=frozen_grace grace_expires_at=… reason=…`
   - `protection_evacuated world_id=… region_id=… owner=… parcel_id=… vxpl_bytes=…`
2. **CLI / RPC 只读诊断入口**：
   - `WorldServer.Sovereignty.inspect_zone(world_id, {x, z})`：返回 `zone_id`, `sovereign_id`, `security_tier`, `land_policy`, `hub_state`。
   - `WorldServer.Sovereignty.list_hubs(world_id)`：列出全部主权核心、燃料余量、易伤窗口与下次状态跃迁时间。
   - `DataService.Orgs.inspect_member(cid)`：输出完整政治主链、公会职位原子权限、以及全部已注册行业行会（含冒险者公会职阶与声望）。
   - 客户端无头观测事件 `sovereignty.zone_enter`（进入新行政分区时输出区名、主权方、安全等级）与 `protection.hud`（区分本人 / 公会 / 冒险者分会 / 保留 / 冻结宽限）。

---

## 8. 分阶段垂直切片路线与最小充分测试矩阵

每个切片均须提供“服务端权威 + 客户端可视化/交互 + CLI 观测 + 最小充分自动化测试”闭环，按需逐片推进，不一次性堆大工程：

| 切片 | 范围与交付 | 前置依赖 | 最小充分测试（改前红 → 改后绿） |
| --- | --- | --- | --- |
| **Sov-1：线协议补缺 + 公会职位与细粒度权限** | 补齐 `Codec.encode_protection` / 客户端对 `{:guild, id}`、`{:order, id}` 与 `flags` 的编解码与 HUD/地图展示；新增 `org_roles` / `org_memberships` 原子权限；`Access` 按 `build_on_guild_plot` 细粒度裁决；运行时组织/权限变更推送在线会话。 | 无 | ① 线协议双向往返与黄金样本测试（`mmo_contracts` + UE `Voxim.R8.Protection.Wire` 修复）；② 同公会无建造权限成员修改公会地块被拒 `:protected_region`，授 `build_on_guild_plot` 后在线立即生效（无需重登）。 |
| **Sov-2：联盟实体 + 冒险者公会（公共行会 MVP）** | `orgs.kind` 扩展 `alliance` 与 `order`；新增 `order_memberships`；在青岚注册「冒险者公会」与首座中立分会飞地；打通 `Reputation` 职阶晋升与冒险者委托板（复用 `Contracts` + `Party` 协同）+ 客户端面板与名牌徽章。 | Sov-1 | ① 同时加入青岚玩家公会与冒险者公会，验证 `MmoContracts.Relation` 敌我判定零干扰；② 完成委托后声望与复式账本零和审计通过并触发职阶晋升；③ 交战两国玩家在冒险者分会飞地内攻击被拒、照常交接委托。 |
| **Sov-3：32 m 行政分区与建地政策（NPC 国家主权）** | `WorldServer.Sovereignty` + `ZoneGrid`（按 `world_id` 隔离）；青岚/北原配置城区/高安/低安/零安分区与 `LandPolicy`；`World.Claims` 改吃 `LandPolicy`（吸收旧 `claim_policy`）并开放公会圈地；客户端过境横幅与大地图主权边界图层。 | Sov-1 | ① 城区自由圈地被拒 `:claim_policy_denied`，郊野按限额通过，跨分区认领被拒；② 重启后 `ZoneGrid` 无损恢复；③ Galaxia 浮空岛与主世界同 XZ 坐标分区互不干扰。 |
| **Sov-4：零安实体主权核心（SovHub）与燃料维护** | 零安片区主权核心结构落盘、锚定公示期、周期物资/能量消耗与边际递增成本、固定攻防易伤窗口、核心被毁/断供触发状态机跃迁；冷重启到期自推进。 | Sov-3 | ① 纯状态机确定性时间推演测试（锚定/断供/修复/易伤窗口/夺取）；② 真实 World 中摧毁核心实体触发 `sovereignty_hub_transition`；③ 停服跨过到期时间戳后冷重启自动推进，零幽灵主权。 |
| **Sov-5：心血保护（冻结宽限期 + 地块安全打包撤离）** | `Protection` 接入 `active \| frozen_grace`；主权易手/欠租触发冻结（绝热只读、不可强拆）；原主触发 `Parcel` 打包入安全库并清地释放；续租谈判恢复 `active`；宽限期满自动封存释放。 | Sov-3, Sov-4 | ① 主权易手后敌方尝试拆除冻结区建筑被拒 `:protected_region_frozen`；② 原主一键打包导出 `VXPL`、校验建筑完整度并在新地块还原，原地恢复天然基线；③ 宽限期满无人在线时自动封存释放。 |
| **Sov-6：城区审批流与战区/公会宣战闭环** | 城区地块审批对接 `CityProject` 与国家声望门禁；对接 `Factions.md §5.4` 犯罪/卫兵与 `§7.2` 公会宣战（战争总部 + 续费）。 | Sov-2, Sov-3 | 承接 `Factions.md` P2–P4 验收场景（双客户端城区审批、边境战区据点轮换、宣战预告与结束冷却）。 |

---

## 9. 进度日志

- **2026-12-14**：完成现状调研（核对 `VoxelRegion.{Protection,Access,World.Claims}`、`DataService.{Orgs,Reputation,Contracts}`、`MmoContracts.{Relation,Voxel.Codec}`、`Voxim` 客户端保护区镜像与 `Factions.md`），与用户确认四项核心产品决策（D1–D4），落盘本架构设计决策稿。
- **2026-12-14（Sov-1 已实现、已实跑）**：完成 **Sov-1（线协议补缺 + 公会职位原子权限 + 在线权限热同步）** 双仓闭环：
  - **契约与线协议（`mmo_contracts`）**：新增 `MmoContracts.OrgPermissions`（10 项规范原子权限与 `leader / officer / builder / member` 4 个预设职位 SSOT）；扩展 `MmoContracts.Voxel.Codec.encode_protection/1` 与 `decode_protection/1`（保持 37 B 帧长与旧 `0/1/2` 字节逐位兼容，新增 `3 = {:guild, org_id}`、`4 = {:order, org_id}` 与最高位 `0x80 = :frozen_grace`）。
  - **持久层与公会 RBAC（`data_service`）**：新增迁移 `20261214000002_create_org_roles_and_memberships.exs`（`org_roles` / `org_memberships`）与 `DataService.Schema.{OrgRole,OrgMembership}`；`DataService.Orgs` 实现预设职位幂等初始化、自定义职位、改权、授职、成员权限查询、`inspect_member/1` CLI 诊断与 `profile/1` 权限投影，并记录 `org_membership_changed` / `org_role_permissions_updated` 结构化日志。
  - **权威授权与在线同步（`voxel_region` / `scene_server` / `world_server`）**：`VoxelRegion.Protection` 与 `World.author_regions/2` 接入 `{:order, org_id}` 与 `:frozen_grace`；`VoxelRegion.Access` 升级为 4-tuple `{:character, cid, guild_id, perms}` 按 `:build_on_guild_plot` 细粒度裁决并在冻结区显式拒绝 `:protected_region_frozen`；`SceneServer.Movement.Player` 补齐 `actor_context` 的 `guild_id` / `guild_permissions` 透传与 `refresh_org_profile/2`；新增 `WorldServer.Orgs` 编排写库并经 `WorldServer.Session.lookup_owners/2` 实时推送在线成员档案（无需重登）。
  - **客户端（`Voxim` UE 5.8）**：`VoxelProtection.{h,cpp}` 同步编解码 `3/4/0x80`；`VoxelProtectionInteraction.cpp` 补齐 `公会` / `行会` / `（冻结宽限）` HUD 展示与冻结区禁普通释放；`VoximWorldMapWidget.cpp` 区分着色公会/行会/冻结保护区；`VoxelProtectionTests.cpp` 补齐与服务端逐字节一致的扩展手写样本与反例。
  - **验证证据（先红后绿）**：
    - 改前红：`mmo_contracts` 4/8 失败、`voxel_region` `access_test` 1 失败、`data_service` `orgs_test` 2 失败；
    - 改后绿（WSL Linux OTP 29.1.2 / Elixir 1.20.5 + 隔离 `postgres:16-alpine`）：`mmo_contracts`（`org_permissions_test` + `protection_wire_test` + `relation_test`）**14/14**、`data_service`（`orgs_test`）**5/5**、`voxel_region`（`access_test` + `floating_island_f4_f6_test`）**13/13**、`scene_server`（`intent_test`）通过、`world_server`（`orgs_sync_test`）**1/1**；
    - 客户端（Windows UE 5.8 Win64 Dev）：`VoximEditor` 增量编译成功，`python Docs/R5/tools/run_tests.py filter=Voxim.R8.Protection.` **2/2 通过**（`Voxim.R8.Protection.Wire` + `Voxim.R8.Protection.Mirror`，日志 `D:\hemifuture\Voxim\Saved\Logs\Automation_20261214_043832_b0.log`）。
  - **残余项**：尚未在双客户端真实运行服上做可视化地图/HUD 实拍验收；待进入 **Sov-2（联盟实体 + 冒险者公会 MVP）**。
- **2026-12-14（Sov-2 已实现、已实跑）**：完成 **Sov-2（玩家联盟三层主链 + 非排他冒险者公会 MVP + 中立分会飞地停火契约）**：
  - **纯契约（`mmo_contracts`）**：新增 `MmoContracts.OrderRanks`（6 阶见习→秘银规范门槛与晋升规则，直接复用 `MmoContracts.Reputation.standing_tier/1` 的敌对吊销阈值）；在 `MmoContracts.StateRegistry` 登记 `DataService.Orders`（PERS-5）。
  - **持久化（`data_service`）**：新增迁移 `20261214000003_expand_orgs_alliance_and_orders.exs`（`orgs.kind` 扩展支持 `'alliance'` 与 `'order'`，新增 `orgs.executor_guild_id` 与多对多 `order_memberships`）；`DataService.Orgs` 补齐 `ensure_alliance/2`、`create_alliance/2`、`set_guild_sovereign/2`、`set_alliance_executor/2`（同事务同步更新全体成员 `characters.nation_id`）及 `inspect_member/1` 输出 `orders`；新增 `DataService.Orders` 实现非排他行会注册（含 `ensure_adventurer_guild/0`）、职阶晋升与声望同步自动吊销/复权。
  - **跨服编排与飞地停火（`world_server` / `voxel_region`）**：`WorldServer.Orgs` 补齐 `create_alliance/3` 与 `set_guild_sovereign/3` 在线成员档案热推送；新增 `WorldServer.Orders` 实现冒险者委托单笔复式零和结算（赏金 + 服务费黑洞回收 + 小队共享幂等声望）与中立分会飞地落盘 `bootstrap_enclave/3`；`VoxelRegion.Protection` 新增 `order_enclave?/2` 与 `enclave_truce?/3` 中立停火判据。
  - **验证证据（先红后绿）**：
    - 改前红：`mmo_contracts/order_ranks_test` 0/2、`data_service/orders_and_alliances_test` 0/2；
    - 改后绿（WSL Linux OTP 29.1.2 / Elixir 1.20.5 + 隔离 `postgres:16-alpine`）：`mmo_contracts` **21/21**、`data_service` **7/7**、`voxel_region` **13/13**、`world_server` **3/3**（合计 **44/44 全绿**，零警告，复式账本 `audit_zero_sum` 严格 `total_balance == 0`）。
  - **残余项**：客户端冒险者公会委托板 UI 面板与名牌徽章展示、以及战斗链路直接接入 `Protection.enclave_truce?/3` 留作 Sov-2 交互展示/Sov-6 战斗合法性闭环衔接。
- **2026-12-14（Sov-3 已实现、已实跑）**：完成 **Sov-3（32 m 行政分区 `ZoneGrid` + 统一建地政策 `LandPolicy` + 公会圈地与跨 `world_id` 隔离）**：
  - **纯契约（`mmo_contracts`）**：新增 `MmoContracts.Sovereignty`（32 m 网格 `cell_of/2` / `cells_in_rect/2`、5 级安全区默认建地政策、禁建圆盘、跨主权/跨安全等级拒绝与公会 `:claim_guild_plot` 裁决 `evaluate_claim/4`）；在 `MmoContracts.StateRegistry` 登记 `DataService.Sovereignty`。
  - **持久化与 O(1) 索引（`data_service` / `world_server`）**：新增迁移 `20261214000004_create_sovereignty_zones.exs`（`sovereignty_zones` / `sovereignty_zone_cells`，按 `world_id` 严格隔离）、`DataService.Sovereignty` 与 `WorldServer.Sovereignty`（ETS 读并发缓存，支持冷重启全量恢复、主世界/浮空岛同 XZ 隔离与 `transfer_zone` 原子切主权日志 `sovereignty_zone_changed`）。
  - **建地政策与公会圈地接入（`voxel_region` / `scene_server`）**：`VoxelRegion.World.Claims` 扩展 `claim_policy` 支持注入式 `fun/4` 回调（零反向依赖 `WorldServer`，兼容浮空岛静态 map），新增 `World.claim_guild_region/5` 并同步登记至 `Access`（`:character_intent`）与 `Closure`；`SceneServer.Movement.Player.actor_context/2` 补齐 `nation_id` 透传。
  - **验证证据（先红后绿）**：
    - 改前红：`mmo_contracts/sovereignty_test` 0/3；
    - 改后绿（WSL Linux OTP 29.1.2 / Elixir 1.20.5 + 隔离 `postgres:16-alpine`）：`mmo_contracts` **24/24**、`voxel_region`（`access_test` + `floating_island_f4_f6_test`）**13/13**、`world_server`（`sovereignty_test` + `orgs_sync_test` + `orders_and_enclave_test`）**5/5**（含真实 `VoxelRegion.World` 公会圈地与冷重启恢复，零警告）。
  - **残余项**：客户端过境横幅与大地图主权边界图层待随线协议同步阶段补齐；下一片进入 **Sov-4（零安实体主权核心 SovHub + 燃料维护与定时状态机）**。
- **2026-12-14（Sov-4 零安实体主权核心 SovHub + 燃料维护与易伤窗口状态机完成）**：
  - 纯契约（`mmo_contracts`）：新增 [`MmoContracts.SovereigntyHub`](../../../apps/mmo_contracts/lib/mmo_contracts/sovereignty_hub.ex)（6 状态生命周期 `:anchoring | :active | :low_fuel | :contested | :transferring | :expired`、按联盟持有数边际递增的 `hourly_fuel_cost/2`、支持跨午夜 UTC 的 `in_vulnerability_window?/2` 与 48 h 生效冷却改窗、确定性 `advance/3` 推进与事件流），并将 `DataService.SovereigntyHubs` 登记入 `StateRegistry`。
  - 持久化与运行时（`data_service` + `world_server`）：新增迁移 [`20261214000005_create_sovereignty_hubs.exs`](../../../apps/data_service/priv/repo/migrations/20261214000005_create_sovereignty_hubs.exs)（同 `world_id + zone_id` 非失效核心部分唯一索引）、[`DataService.SovereigntyHubs`](../../../apps/data_service/lib/data_service/sovereignty_hubs.ex) 及 [`WorldServer.SovereigntyHub`](../../../apps/world_server/lib/world_server/sovereignty_hub.ex)（周期 tick 推进、停服冷启动自愈、仅限零安区锚定校验、主权生效/争夺易手/欠费失效自动驱动 `WorldServer.Sovereignty.transfer_zone/4`，并预留 `on_sovereignty_lost_fn` 供 Sov-5 接入宽限期冻结与撤离）。
  - 最小充分验证（改前红 → 改后绿，WSL Linux OTP 29.1.2 / Elixir 1.20.5 + 隔离 `postgres:16-alpine`）：`mmo_contracts`（含 `sovereignty_hub_test`）**23/23**、`data_service`（`orgs_test` + `orders_test`）**5/5**、`world_server`（`sovereignty_hub_test` + `sovereignty_test` + `orgs_sync_test` + `orders_and_enclave_test`）**6/6**（零失败）。
  - **残余项**：下一片进入 **Sov-5（主权变更资产保护：冻结宽限期 + Parcel 撤离与到期自动打包）**。
- **2026-12-14（Sov-5 主权变更心血保护：冻结宽限期 + Parcel `VXPL` 安全撤离与到期自动封存完成）**：
  - 体素世界边界（`voxel_region`）：在 [`VoxelRegion.World.Claims`](../../../apps/voxel_region/lib/voxel_region/world/claims.ex) 与 [`VoxelRegion.World`](../../../apps/voxel_region/lib/voxel_region/world.ex) 新增 `freeze_protection_regions/3`（仅冻结 `{:character, _}` / `{:guild, _}`，永不冻结 `:reserved` 与 `{:order, _}` 中立行会飞地）、`unfreeze_protection_region/2`、`inspect_frozen_box/3` 与 `release_frozen_region/4`（还原自然基线后释放保护区），同步登记进 `VoxelRegion.Access` 与 `VoxelRegion.World.Closure`。
  - 安全寄存库与编排（`data_service` + `world_server`）：新增迁移 [`20261214000006_create_plot_vaults.exs`](../../../apps/data_service/priv/repo/migrations/20261214000006_create_plot_vaults.exs)、[`DataService.PlotVaults`](../../../apps/data_service/lib/data_service/plot_vaults.ex)（登记入 `StateRegistry`）及 [`WorldServer.PlotProtection`](../../../apps/world_server/lib/world_server/plot_protection.ex)，并扩展 `DataService.Sovereignty.zone_boxes/2` / `WorldServer.Sovereignty.zone_boxes/3`；撤离与到期自动封存复用同一条“先 `parcel_export` + `VXPL` 落库、后清场释放”崩溃安全管线，冷重启后仍按 `grace_expires_at` 准时自动封存。
  - 最小充分验证（改前红 0/1 → 改后绿，WSL Linux OTP 29.1.2 / Elixir 1.20.5 + 隔离 `postgres:16-alpine`）：`mmo_contracts/state_registry_test` **5/5**、`voxel_region/access_test` **10/10**、`world_server`（`plot_protection_test` + `sovereignty_hub_test` + `sovereignty_test` + `orgs_sync_test` + `orders_and_enclave_test`）**7/7**（含真实 `VoxelRegion.World` + `ParcelCodec.decode/1` 无损还原断言与冷重启自动封存，零警告）。
  - **残余项**：下一片进入 **Sov-6（城区审批与边境战区/宣战契约 + 飞地停火战斗接入）**。
- **2026-12-14（Sov-6 战斗合法性十关裁决 + 公会正式宣战闭环 + 城区审批流与战区占领完成）**：
  - 纯契约（`mmo_contracts`）：新增 [`MmoContracts.CombatLegality`](../../../apps/mmo_contracts/lib/mmo_contracts/combat_legality.ex)（严格按 `Factions.md §5.4` + D1 中立飞地停火十关顺序裁决：冒险者飞地停火优先级高于正式宣战与国战，城区阻止玩家伤害但放行 NPC 卫兵执法，战区/宣战/民兵命中他国国民仍扣声望）与 [`MmoContracts.GuildWar`](../../../apps/mmo_contracts/lib/mmo_contracts/guild_war.ex)（24 h 预告期 → 7 天周期续费交战 → 总部被毁/投降/欠费停战 + 7 天防重宣冷却状态机），并将 `DataService.GuildWars` 登记入 `StateRegistry`。
  - 持久化与编排（`data_service` + `world_server`）：新增迁移 [`20261214000007_create_guild_wars.exs`](../../../apps/data_service/priv/repo/migrations/20261214000007_create_guild_wars.exs)、[`DataService.GuildWars`](../../../apps/data_service/lib/data_service/guild_wars.ex)、`DataService.Orgs.delete_standing/3`、[`WorldServer.GuildWars`](../../../apps/world_server/lib/world_server/guild_wars.ex)（`:declare_war` 权限与目标组织校验、宣战费/续费原子扣入 `{:system, :sink}`、交战自动锁定双向敌对立场与停战自动解锁并热推送在线成员）及 [`WorldServer.CityPermits`](../../../apps/world_server/lib/world_server/city_permits.ex)（城区声望门禁 + 地租入主权国库 + `World.author_regions/2` 落盘保护区，以及边境战区占领切换归属国与发放参战声望）。
  - 最小充分验证（改前红 0/4 → 改后绿，WSL Linux OTP 29.1.2 / Elixir 1.20.5 + 隔离 `postgres:16-alpine`）：`mmo_contracts` **27/27**、`data_service`（`orgs_test` + `orders_and_alliances_test`）**7/7**、`world_server`（Sov-1 至 Sov-6 全部 6 个集成测试文件）**9/9**（零警告，`Economy.audit_zero_sum` 严格 `total_balance == 0`）。
  - **残余项（客户端视觉与实时联调）**：服务端 Sov-1 至 Sov-6 全部垂直切片与客户端 Sov-1 保护区编解码/HUD/地图均已落地通过；客户端后续可按需补齐冒险者公会面板 UI、32 m 过境横幅/主权地图图层、主权核心/宣战面板并在真实运行服抓图做可视化验收。
- **2026-12-14（Sov-UI 客户端 32 m 主权镜像 + 大地图主权/保护地块视觉验收完成）**：
  - 客户端（`Voxim` UE 5.8）：新增 [`VoximSovereigntyMirror.{h,cpp}`](../../../../Voxim/Source/Voxim/Map/VoximSovereigntyMirror.h)（与服务端 `Integer.floor_div/2` 逐位一致的 32 m 网格坐标、`O(1)` 查表、`FVoximZoneCrossingTracker` 过境单次触发检测、五级安全区色彩与横幅文案），并升级 [`VoximWorldMapWidget.{h,cpp}`](../../../../Voxim/Source/Voxim/Map/VoximWorldMapWidget.cpp) 在真实青岚大地图叠加 32 m 行政主权分区边界/标签/图例与四类保护地块描边徽章（个人 / 公会 / 冒险者分会停火 / 冻结宽限）。
  - 自动化与真实 GPU 视觉验收：Windows UE 5.8 `VoximEditor` Win64 Dev 增量编译通过，`python Docs/R5/tools/run_tests.py filter=Voxim.R8.Sovereignty.+Voxim.R8.Protection.+Voxim.Map.QuickNavigation` **5/5 通过**（日志 `Automation_20261214_075642_b0.log`）；通过真实 UE 5.8 GPU Slate 管线渲染 `1600×900` 视觉验收图 [`Captures/Sovereignty/sov_worldmap_acceptance.png`](../../../../Voxim/Captures/Sovereignty/sov_worldmap_acceptance.png) 并逐项目视核对无裁切、无重叠。
  - **服务端 Sov-Ops 待合并项**：已写好 [`WorldServer.Sovereignty.Supervisor`](../../../apps/world_server/lib/world_server/sovereignty/supervisor.ex)、[`WorldServer.Sovereignty.CLI`](../../../apps/world_server/lib/world_server/sovereignty/cli.ex) 及测试 [`sovereignty_supervisor_and_cli_test.exs`](../../../apps/world_server/test/world_server/sovereignty_supervisor_and_cli_test.exs)，暂未提交因同工作树并行会话的未提交文件 `apps/world_server/lib/world_server/genesis/manifest.ex` 存在编译语法错误（`non_empty_string?/1` 用于 guard），待其修复后即可实跑提交。
- **2026-12-14（用户拍板统一归属单位：全服统一 32 m × 32 m 归属单位 + 非方形无缝拼接渲染完成）**：
  - **全服单一归属单位真值（`ex_mmo_cluster` 提交 `4ae180e2`）**：在 [`MmoContracts.Sovereignty`](../../../apps/mmo_contracts/lib/mmo_contracts/sovereignty.ex) 统一冻结全服所有归属单位边长为 **32 m**（`unit_size_m/0`、`unit_area_m2/0`、`unit_bounds/1`、`unit_aligned_rect?/2`、`snap_rect_to_units/2`、`exterior_edges/1`）；在 [`VoxelRegion.World.Claims`](../../../apps/voxel_region/lib/voxel_region/world/claims.ex) 与 [`VoxelRegion.World`](../../../apps/voxel_region/lib/voxel_region/world.ex) 新增 `claim_units/5` 与 `release_units/4` 支持个人/公会按任意非方形 32 m 单位格集合拼接认领与单格释放，`claim_guild_region/5` 默认强制 32 m 单位对齐并按单位格拆分落盘（`mmo_contracts/sovereignty_test` **4/4**、`voxel_region` `ownership_unit_stitching_test` + `access_test` + `floating_island_f4_f6_test` **14/14** 全绿零警告）。
  - **客户端非方形无缝拼接与外轮廓消缝渲染（`Voxim` 提交 `636f674e`）**：在 [`VoximSovereigntyMirror.{h,cpp}`](../../../../Voxim/Source/Voxim/Map/VoximSovereigntyMirror.cpp) 实现四连通分量聚合与外轮廓边提取 `StitchUnitsIntoTerritories/1`（自动消去相邻同归属单位间的内部接缝，并将标签锚定在真实内部单位格）；新增轻量 Slate 渲染层 [`VoximMapTerritoryLayer.{h,cpp}`](../../../../Voxim/Source/Voxim/Map/VoximMapTerritoryLayer.cpp) 统一绘制非方形主权领地与 L/T/阶梯形拼接大地块；`VoximEditor` 编译通过，`run_tests.py` **5/5 通过**（日志 `Automation_20261214_165333_b0.log`），重绘 [`Captures/Sovereignty/sov_worldmap_acceptance.png`](../../../../Voxim/Captures/Sovereignty/sov_worldmap_acceptance.png) 并目视确认 4 片非方形主权领地与 L/倒L/T/阶梯形微观地块均零内缝、外轮廓清晰。
- **2026-12-14（Sov-Ops 服务端监督树与运维 CLI + Sov-UI-2 客户端 HUD 过境横幅与冒险者公会委托/职级面板完成）**：
  - **服务端 Sov-Ops 监督树与可观测 CLI（`ex_mmo_cluster` 提交 `f66afd1a`）**：落地 [`WorldServer.Sovereignty.Supervisor`](../../../apps/world_server/lib/world_server/sovereignty/supervisor.ex)（自动将 `SovereigntyHub` 失权回调与 `PlotProtection` 宽限期冻结/寄存库联动）及 [`WorldServer.Sovereignty.CLI`](../../../apps/world_server/lib/world_server/sovereignty/cli.ex)（`inspect_zone` / `list_hubs` / `inspect_member` / `list_frozen_plots` / `list_vaults` / `list_wars` / `explain_combat_legality`）；WSL Linux 实跑 `world_server` 主权全套件（`sovereignty_supervisor_and_cli_test` + `sovereignty_test` + `sovereignty_hub_test` + `plot_protection_test` + `sov6_war_and_city_permit_test`）**7/7 通过**（零警告）。
  - **客户端 Sov-UI-2（`Voxim` 提交 `d8ecf7ec`）**：
    - 新增 HUD 32 m 过境仪式感横幅 [`VoximZoneBannerWidget.{h,cpp}`](../../../../Voxim/Source/Voxim/UI/VoximZoneBannerWidget.cpp)（遵循 v0.5「素石 · 玉衡」美学，支持淡入→停留→淡出动画、五级安全区徽章、地名/主权国、执法/税率/主权核心状态与宽限期提醒）。
    - 新增冒险者公会委托板与职级徽章面板 [`VoximAdventurerGuildPanel.{h,cpp}`](../../../../Voxim/Source/Voxim/UI/VoximAdventurerGuildPanel.cpp)（六阶 `OrderRanks` 金属徽章与晋升声望条、与政治归属链并行共存展示、中立飞地绝对停火胶囊、停权锁定警示条、4 类委托筛选页签、双分录 5% 手续费与净收益明细、接取/交付/晋升回调委托）。
    - 新增自动化与视觉回归用例 `Voxim.R8.Sovereignty.BannerAndOrderPanel`（[`VoximSovereigntyTests.cpp`](../../../../Voxim/Source/VoximTestOnly/Tests/VoximSovereigntyTests.cpp)）；Windows UE 5.8 `VoximEditor` 增量编译通过，`run_tests.py filter=Voxim.R8.Sovereignty.+Voxim.R8.Protection.` **5/5 通过**（日志 `Automation_20261214_171314_b0.log`）；通过真实 GPU Slate 渲染并逐项目视验收两张验收图：[`Captures/Sovereignty/sov_zone_banner_acceptance.png`](../../../../Voxim/Captures/Sovereignty/sov_zone_banner_acceptance.png)（`1200×560` 四级安全区横幅）与 [`Captures/Sovereignty/sov_adventurer_guild_acceptance.png`](../../../../Voxim/Captures/Sovereignty/sov_adventurer_guild_acceptance.png)（`1600×900` 委托板与白银→黄金晋升面板），零裁切、左右对齐清晰。
  - **残余项**：主权实时线协议帧（Hello 68 主权分区/委托下发接入 `MmoSessionCodec` 与 `WorldServer.Application` 启动挂接）待并行会话收口 Hello 67 协议改动后统一接通。
- **2026-12-14（Sov-UI-3 主权核心与宣战指挥台 + Sov-Wire 服务端编排门面 + Hello 68 扩展帧 57..60 双端实时联机接通完成）**：
  - **客户端 Sov-UI-3 主权核心与宣战指挥台**：新增 [`VoximSovereigntyPanel.{h,cpp}`](../../../../Voxim/Source/Voxim/UI/VoximSovereigntyPanel.cpp)（遵循 v0.5「素石 · 玉衡」美学），覆盖「主权核心 SovHub（含 24 h 跨午夜 UTC 易伤窗口可视化条 + 边际递增燃料公式）」「正式宣战（24 h 预告 / 7 天交战续费 / 双向敌对锁定 / 冒险者中立飞地绝对停火警示）」「心血保护与寄存库（7 天冻结宽限一键打包 `VXPL` 撤离 + 安全寄存库只读清点）」三大页签，以及按 `[O]` 呼出/关闭入口。
  - **服务端 Sov-Wire 门面与生产监督树挂接**：新增 [`WorldServer.Sovereignty.Wire`](../../../apps/world_server/lib/world_server/sovereignty/wire.ex)（唯一信任边界聚合 32 m 分区/核心/宣战/冻结/寄存库并按 `Orgs.inspect_member/1` 权限分发 5 类指令），并将 `WorldServer.Sovereignty.Supervisor` 挂入 [`WorldServer.Application`](../../../apps/world_server/lib/world_server/application.ex)（且在无 DB 单测环境安全延后冷启动 tick）。
  - **双端 Hello 68 扩展实时线协议（控制流 57..60）**：
    - `ex_mmo_cluster`：在 `MmoContracts.Session.{Types,Codec}`、`GateServer.Session.{QuicConnection,Dispatch}` 增量接通 `SovereigntyQuery`（57）/ `SovereigntyView`（58）/ `SovereigntyAction`（59）/ `SovereigntyResult`（60），不改动既有 1..56 帧与 Hello 68 握手版本；补齐 [`sovereignty_wire_codec_test.exs`](../../../apps/mmo_contracts/test/mmo_contracts/sovereignty_wire_codec_test.exs) 与 [`sovereignty_dispatch_test.exs`](../../../apps/gate_server/test/gate_server/session/sovereignty_dispatch_test.exs)。
    - `Voxim`：在 `MmoSessionCodec.{h,cpp}`、`VoxelM1Client.{h,cpp}`、`VoxelWorldActor.cpp`、`VoximWorldMapWidget.cpp`、`VoximPlayerController.cpp` 与新模块 [`VoxelSovereigntyInteraction.cpp`](../../../../Voxim/Source/Voxim/VoxelRender/VoxelSovereigntyInteraction.cpp) 全链路接通实时快照 → 32 m 非方形大地图叠加 + 32 m 过境自动弹出 `UVoximZoneBannerWidget` + `[O]` 主权指挥台实时指令交互与回执。
  - **双端验证与真实 GPU 视觉验收**：
    - 服务端 WSL Linux：`mmo_contracts` **17/17**、`gate_server` **4/4**、`world_server` **8/8**（共计 **29/29 通过，零失败**）。
    - 客户端 Windows UE 5.8：`VoximEditor Win64 Development` 增量编译通过，`run_tests.py filter=Voxim.R8.Sovereignty.+Voxim.R8.Protection.` **7/7 通过**（日志 `Automation_20261214_183209_b0.log`）；真实 GPU Slate 渲染并逐项目视验收三张 1600×900 验收图：[`sov_command_hub_tab_acceptance.png`](../../../../Voxim/Captures/Sovereignty/sov_command_hub_tab_acceptance.png)、[`sov_command_war_tab_acceptance.png`](../../../../Voxim/Captures/Sovereignty/sov_command_war_tab_acceptance.png)、[`sov_command_vault_tab_acceptance.png`](../../../../Voxim/Captures/Sovereignty/sov_command_vault_tab_acceptance.png)。
  - **提交边界说明**：独立自包含切片（`WorldServer.Sovereignty.Wire` + 监督树守卫 + 进度文档，`VoximSovereigntyPanel.{h,cpp}`）已干净提交；与并行会话共享未提交 Hello 67/68 改动的文件（`codec.ex` / `dispatch.ex` / `MmoSessionCodec.{h,cpp}` 等）保留在工作树中已全绿通过，待与 Hello 68 统一收口合入，避免夹带并行会话未审代码。

### 主权闭环 P0 服务端验证（2026-12-14）

- 既有 CombatLegality 十关与 Protection.enclave_truce? 决定禁伤，ToolAction 筛选候选，Player 以提交位置裁决。按 [Factions §5.4](../../../../Voxim/Docs/Factions.md) 取受击者分区，停火看双方任一端，犯罪允许结算并返回后果。用真实 World、分区、宣战记录验证默认解析器，用受控 Player 回调验证伤害回执、拒绝原因及生命不变，不覆盖 UE 联调或犯罪后续处罚。
- 据本仓 Ecto.Repo「Nested transactions」和 DataService.Economy.post/4 的重放契约，同一 Repo 事务中扣联盟国库入 sink 并落盘燃料，重放不叠加。用 PostgreSQL 独立联盟投放种子金，验证不足、重放、零和及 CLI 读回。
- Hello 68 保持布局，分区上限 1024，按查询中心切比雪夫距离裁剪。WSL 各 app 运行 mix test --no-start，检查 Harm、主权编解码和 Wire、Hub、Supervisor/CLI、Scene 战斗测试输出。
- WSL 实跑通过 55 项（契约 11、World 7、Scene 集成 2、工具与冲量 22、World 消息权限与闭包登记 13）。仅既有 tool_hit_test.exs 的 0.0 模式警告，未做 UE、跨节点或性能验收。

### 主权闭环 P1 服务端决策与验证范围（2026-12-14）

- Hello 68 仅扩展动作及回执上界到 8。6 用原点 XYZ 重摆（Y 可留空），7/8 用单位格坐标认领和释放。Gate 传会话世界，Wire 从组织库派生角色；圈地在 World 提交回合内执行分区政策并保留世界原有限制。重摆先查分区政策，再由 World 在安装提交回合内检查保护区。重摆须覆盖同一持有人的活跃地块，公会建造权可重摆，不能据此新圈地。
- 依照 [PostgreSQL Read Committed](https://www.postgresql.org/docs/current/transaction-iso.html#XACT-READ-COMMITTED) 并发更新会重检条件的语义，安装成功后用条件 UPDATE 消费 stored 行。数据库与体素日志无共同事务，按本仓 World.Parcel.install 现有持久回执，以世界和包 ID 固定安装键，重试换坐标也不能再次写入。原包与平移量交由 Parcel 统一移动实例和附着物。
- WSL 各 app 运行 mix test --no-start。纯 codec 验证 6..8 与非法 9，Gate 替身只查转发、回执和视图。WorldServer 使用独立 PostgreSQL、空基底和临时日志，通过真实 Wire 与 World 验证城区拒绝、高安 L 形退格、撤离后越权拒绝与完整重摆，观察保护区、体素、仓库快照和重复取出错误；不覆盖 UE 或跨节点联调。
- WSL 实跑指定套件共 37 项通过（协议 5、Gate 8、World 10、VoxelRegion 14）。因安装入口新增持有人分支，另跑 parcel_world_test.exs:146 验证维护安装同键防重与跨盒拒绝，1 项通过。证据在 .demo/observe/sov-p1-7896/。未注入体素日志提交与数据库更新之间的故障。


## 11. 2026-12-15 修订定稿：EVE 式「公会 + 联盟」体系、Sekai 自然地貌切分与按面积核算维护账单

### 11.1 玩家面术语与政治层级（去古风、参照 EVE Online）
- **NPC 势力（NPC Faction）**：仅管辖高安 / 低安官方区与主城市场，收固定市税与城建许可费，不参与 0 安主权争霸。
- **公会（Guild）**：玩家日常社交、经营、仓库、宅地与公会战的基本单位。
- **联盟（Alliance）**：**0 安主权的唯一持有者**，由 **1 个或多个公会**组成（单公会交注册费即可自立联盟占 0 安小谷，大团体可多公会结盟共持大疆域、共摊账单与共同外交宣战）。
- **冒险者行会（Order）**：非排他公共行会，不占主权，任何公会/联盟成员均可加入。

### 11.2 Sekai 32 m 嵌套层级自然切分（已完成并经龙猫 xhigh 复审）
- Sekai `export_vxatlas` 使用 **Sethian (1996) Fast Marching Method（Eikonal `|∇T| = F`）** + 分陆块山脊分水岭（TPI）/ 坡度 / 溪涧 / 群系阻力场，按 32 m 单元产出 `sovereignty_hierarchy.json`（`schema_version: 1`，严格 `L0 32m → L1 territory → L2 district → L3 province` 嵌套、100% 4-连通、零重叠、实测干地锚点）。
- `ex_mmo_cluster` `WorldServer.Genesis` 通过 `genesis.json` 的 `sovereignty_hierarchies` 单行 `"level": "territory" | "district" | "province"` 选择生效粒度；手工显式 `sovereignty_zones` 优先覆盖自动区，单区属性与几何同事务原子提交（`seed_zone_with_cells`），冷启保留运行期主权 `sovereign_id`。

### 11.3 按 32 m 单元数核算 0 安主权维护账单（P2）
- 为平衡自然切分带来的地块面积差异，零安主权核心（Sovereignty Hub）基础每小时燃料维护成本按该分区 32 m 单元数线性核算（固定基座 + 线性面积费），再乘以联盟总活跃核心数的边际递增系数：
  - `base_hourly_fuel_for_units(unit_count) = 24 + div(unit_count + 7, 8)`（整数公式，零浮点漂移；例：126 格小型前哨 = `40/h` = `960/日`，432 格核心大领 = `78/h` = `1872/日`）；
  - 规模标签三档：`unit_count < 200` → **小型前哨**（`:outpost`），`200..360` → **标准领地**（`:domain`），`> 360` → **核心大领**（`:heartland`）。
- 联盟对领地内成员/交易征收 `tax_bps` 领地税反哺联盟金库，支撑维护账单与战争开销。

### 11.4 P2 物理主权核心落体与摧毁联动边界
- **物理落体**：联盟成员通过 Hello 68 `SovereigntyAction`（`action = 9`）或 `WorldServer.SovereigntyHub.anchor_hub/4` 在 0 安分区锚定主权核心时，服务端按分区 32 m 单元数核算基础维护费，并在 `VoxelRegion.World` 将实体核心体素块写入锚点坐标（同分区同时只允许存在一座未失效核心，体素写入失败则回滚不落库）。
- **易伤护盾与摧毁联动**：
  - 处于 `:active`（未争夺）保护态的主权核心坐标拒绝任意体素挖除/替换（返回 `{:error, :hub_invulnerable}`）；
  - 处于 `:anchoring`、`:low_fuel`、`:contested` 时允许物理破坏核心方块；核心方块一旦被挖除或替换（从 `VoxelRegion.World.Edits` 统一提交漏斗发出正交回调，绝不让 `VoxelRegion` 反向依赖 `WorldServer`），自动触发 `WorldServer.SovereigntyHub.report_core_destroyed` → 吊销 32 m 分区主权 → 联动 `PlotProtection` 将受保护地块转入 72h 宽限期；
  - 同路径联动 `WorldServer.GuildWars`：若进行中（`:announced` / `:active`）正式宣战的 `war_hq_anchor` 核心方块被物理摧毁，自动触发 `report_war_hq_destroyed` 立即结束战争并转入 14 天停战冷却（`:cooldown`）。

### 11.5 P2 服务端初版记录（时序与恢复以 §11.6 为准）

- 依据 [Ecto.Repo.transact](https://hexdocs.pm/ecto/Ecto.Repo.html#c:transact/2)，复用 PostgreSQL 部分唯一索引，插入、扣费共用事务，最后写 World，返回错误则回滚数据库。World 日志不参与 PG 事务，写成功后进程崩溃或 PG 提交失败仍有跨存储窗口。
- 依据 [ETS set](https://www.erlang.org/doc/apps/stdlib/ets.html) 在行政格变动时维护计数，按世界与分区常数时间查账。体素入口按实际 L0 变化保护，提交后按世界与完整 XYZ 分派。依据 [GenServer 消息语义](https://hexdocs.pm/elixir/GenServer.html#cast/2)，冻结需回入 World，不能在 World 内同步等待冻结完成。战争沿用 ended + cooldown_until 落盘，物理摧毁冷却 14 天。
- 纯测试核对面积边界、易伤状态、动作与回执 9/10。WSL PG 55432 隔离组织、地块和空白来源 World，经 Wire、玩家编辑与 CLI/账本观察锚定、拒绝、掉权冻结和停战，Gate 验证控制帧。命令及日志见 .demo/observe/sov-p2-server/report.md，不含 UE 或 QUIC 联机验收。

```mermaid
sequenceDiagram
    participant G as Gate / Wire
    participant H as SovereigntyHub / GuildWars
    participant W as VoxelRegion.World
    participant P as PlotProtection
    G->>H: 锚定或宣战
    H->>W: 插入和扣费事务内以 operator 写实体石材
    W-->>H: 失败则回滚
    H-->>G: 成功回执与刷新视图
    W->>W: 玩家编辑按世界和 XYZ 查易伤锁
    W-)H: 日志成功后投递命中的实体 ID
    H->>H: 失效并吊销主权或停战解锁敌对
    opt 主权核心被毁
        H->>P: core_destroyed
        P->>W: 冻结宽限 72 小时
    end
```

正式组合根由 `config/runtime.exs` 注入两个回调，测试可用 `Sovereignty.Supervisor.voxel_guard_fn/1` 与 `voxel_commit_observer_fn/1` 绑定隔离服务名。World 在返回编辑结果前完成通知投递，业务进程异步结算，不承诺编辑返回瞬间已完成跨进程冻结。投递与结算间进程崩溃暂无持久事件重放。核心使用目录中阻挡移动的 stone（11）。动作 9 参数见 `MmoContracts.Session.SovereigntyAction`，回推视图优先保留新核心。通过 `WorldServer.Sovereignty.CLI.inspect_zone("qinglan", {8, 8})` 读取格数、规模与核心维护费。战争冷却在视图投影为状态码 3，其他原因的停战和地块冻结沿用原有时长。

### 11.6 Wave 2A 评审修订

- 用 [Integer.gcd](https://hexdocs.pm/elixir/Integer.html#gcd/2) 约分得到整秒且整单位的计费步长，燃尽时间向上取首个整秒。零库存守方恢复原断供截止时间。
- 按 [ETS 原子单条更新](https://www.erlang.org/doc/apps/stdlib/ets.html) 区分预留和已生效锚点，World 同回合校验占用和操作者地块写权，实际提交序号是落体与摧毁的顺序依据。运维同样受盾，宏格变更统一守卫、成功后通知，物理失败不得留下零血行。
- 按 [PostgreSQL 事务](https://www.postgresql.org/docs/current/tutorial-transactions.html) 和 [Ecto 同进程事务](https://hexdocs.pm/ecto/Ecto.Repo.html#c:transact/2)，由行政区权威串行提交失效、撤权和待冻结标志，提交后更新 ETS。冻结跨 World 与数据库，按原始截止时间重入补建。冷启与周期按锚点核对当前物理材质，补偿通知丢失。该方案不覆盖两个存储之间的分布式原子提交。
- 回归矩阵覆盖固定费率日账、争夺断供、物理伤害和非逐格提交、落体阻塞交错、跨类型与地块拒绝、通知丢失重启、冻结补建、宣战世界与远端刷新。使用独占测试 PG 和隔离文件 World，命令及原始日志见 .demo/observe/sov-p2-server/report.md。

- 迁移 20261215000001 为两类核心添加 placed_seq，旧行以 0 为序号下界并参与启动对账。主权行额外保存 freeze_pending，失效时间直接复用 fuel_updated_at。失效、撤权与待办同事务，冻结按原截止时间重建。战争结束与两条强制立场解锁同事务。
- 正式落体调用 World.place_core/4，使用真实角色及公会地块权限，拒绝非空气和细化格。逐格写入及 GM、地块、Prefab、Parcel、热转化的区域后像共同调用 Edits.commit_geometry/4，通用 operator 同受保护。观察入口为四参数，第四个参数是该事务的 World 序号。创世导入早于主权服务启动时，护盾读 PG 已有主权，启动后读由同一真值恢复的 ETS。
- Hello 68 宣战和锚定按会话权威域校验。服务端刷新时按格坐标或宏格换算查询中心，优先展示新核心、当前区核心，按全服有效核心数计费。客户端与服务端的字段约定保持不变。

```mermaid
sequenceDiagram
    participant H as 主权核心或战争总部
    participant W as World
    participant D as PostgreSQL
    H->>H: 预留世界和坐标，不发布实体 ID
    H->>W: 按角色权限校验空格并写入
    W-->>H: 返回 placed_seq
    H->>D: 同账单保存生效序号
    H->>H: 发布带序号的活跃索引
    W-)H: 提交坐标、材料与 event_seq
    H->>H: 仅结算晚于落体的替换事件
    H->>W: 冷启及周期核对活跃锚点
    H->>D: 提交摧毁及关联状态
```

### 11.7 变费率与冷启边界（取代 §11.6 的固定步长结算）

- 依据本机 Elixir 1.20.5 的 lib/elixir/lib/kernel.ex 中 div/2、rem/2 及 calendar/datetime.ex 中 DateTime.diff/3 的整数语义，使用 3600 分之一单位结转，不把未结秒按后续费率重估。同联盟按下一次激活、燃尽、争夺结束或宽限期截止切段，同一切点的所有变化使用切点前的计费数量，下一段统一重计。按整秒计费。
- 物理读回区分存活、缺失和暂不可查。上次已确认的活跃核心在等待核验时仍计入联盟规模，本体暂不处理到期。未配置 World 的独立状态机沿用纯时间推进。
- 沿用 §11.6 的 World 序号与 PG 事务，以失守时的 World 提交序号限定冻结地块的创建上界。没有该序号的历史待办仅补建已冻结、原因与原始截止一致的记录。
- 纯测试覆盖半小时切换 97/h 到 78/h，隔离 PG 与真实 World 验证 24/25 小时合并和分步、跨重启余数、World 暂不可查及重新占领后的冻结补建。命令和结果在 .demo/observe/sov-p2-server/report.md。

### P3 Wave 3A 组织治理（Hello 68，63–66）

Gate 从会话取 cid，WorldServer.Org.Wire 按数据库当前身份裁决，提交后由 WorldServer.Orgs 刷新受影响 Player 档案。记录 cid、动作、目标、拒绝原因与同步失败。查询取一致快照，写入使用 PostgreSQL [Serializable](https://www.postgresql.org/docs/current/transaction-iso.html) 防并发转职、入会与最后会长退出的写偏差，冲突显式失败。外交用 [条件 UPSERT](https://www.postgresql.org/docs/current/sql-insert.html) 与战争写入互斥，保留锁定行。新视图保留 allied，旧敌我显示沿用 friendly。无来源字段的立场列表按公会优先、上级锁定优先，每目标只展示一条。主权地图由客户端按需查询。

先跑纯契约位序、数组/文本/动作拒绝和冻结样本，再用 MmoTest.Database 独占临时库经真实入口验证 11 动作、战争锁、层级与会长保护、刷新通知和 Dispatch 编解码。只替代在线 owner 定位，不启动 UE/QUIC。命令、版本、结果见 .demo/observe/sov-p3-server/report.md。

#### P3 在线刷新复核

- 真实 Session.claim 和移交提交前后，组织消息只投递当前 Scene Player。连接仍归 Party 等使用。按 [GenServer.call](https://hexdocs.pm/elixir/GenServer.html#call/3) 区分调用退出、超时和正常空结果，在组织同步日志报告失败，提交后不重放。测试用真实 Session、Player 和治理入口，仅替代 Scene 路由、连接与身体存储。
- AOI 依据 [UE 属性复制](https://dev.epicgames.com/documentation/en-us/unreal-engine/replicate-actor-properties-in-unreal-engine) 的按变化发送原则，按观察者比较上次名牌。Voxim 源码 Movement/MmoRemoteStore.cpp 的 ApplyEnter 要求严格递增的 interest_generation，故同一实体实例更新名牌时推进关系代次，可靠 Enter 在对应 Snapshot 前发送，不发送假 Leave。测试同一对静止实体入退会、外交和无变化帧。
- 依据 [PostgreSQL 行锁](https://www.postgresql.org/docs/current/explicit-locking.html#LOCKING-ROWS)，在公会归属事务内按编号锁定涉及的上级，空盟清理执政引用，首会加入自动执政。退出公会只保留系统国家国籍。在线招募暂限 64 人，等成员分页可用再放开。独占 PG 55432 测试末会、再入盟、退踢后重读以及第 64/65 人。日志见 .demo/observe/sov-p3-server/xhigh/。

补充回归覆盖 63 字节双名经 58 往返，以及非发起者收到会话身份绑定的 64。沿用 MmoContracts.Session.Outbound 的可靠通道与 Gate 编辑队列，受影响的连接按自身 cid 异步重读，后台刷新 request_id 为 0。按 [Unicode 标准 UTF-8 码点边界](https://www.unicode.org/versions/latest/core-spec/chapter-3/) 在摘要超过 128 字节时保留可容纳的完整码点和省略号。动作 11 按原业务层返回 invalid_bps。

### 11.8 五级自然地貌行政区划级联与 UE 5.8 大地图缩放 LOD（2026-12-15）

- **Sekai 五级严格嵌套切分**（`sekai/src/generators/human/sovereignty_partition.rs`、`export_vxatlas.rs`）：以 C 档主权核心争夺层 `territory ≈ 0.22 km²`（~215 格 / ~450 m 见方）为锚点，自底向上构建五级非中国化地理行政区划 `outpost`（聚落 `20001..55999`）→ `territory`（领地 `1001..19999`）→ `district`（管区 `56001..61999`）→ `sector`（辖区 `62001..64499`）→ `region`（大区 `64501..65535`），全部严格落在 `u16` (`1..=65535`) 内，与线协议 Control 58 及 PostgreSQL `zone_id` 原生对齐；顶层输出 `level_order`，分区统一使用 `parent_zone_id / child_zone_ids`。
- **形态学内陆填孔与离岸微礁清理**：`max_interior_hole_units = 4` 自动填平被陆地完全包围的 1–4 格道路/细溪针孔（保留大湖、干流与海洋）；`min_island_units = 4` 过滤 1–3 格离岸微礁杂点（保留真实离岸岛屿）；默认 `road_threshold = 1.0` 不因道路在领地内挖洞。真实 `4096×4096 m` 海岸样本 `s42_sc180_5lv`（`414/53/14/6/3`，`11,223` 格）与 `s42_sc550_5lv`（`314/41/12/5/3`，`8,523` 格）均实现零封闭针孔、零微礁杂点，Sekai 测试 28/28 通过（0 警告）。
- **服务端五级消费（`WorldGenesis`）**：`WorldGenesis.Domains.Society` 支持 `~w(outpost territory district sector region)` 五级单行切换并拒绝非法层级名；WSL `WorldGenesis` 测试 9/9 通过，跨仓真文件实检 `s42_sc180_5lv` 五级均 `preflight=ok`（每层精确 `11,223` 格）。
- **UE 5.8 世界地图缩放 LOD 与开图自动加载**：新增纯展示静态图集 `FVoximGeoHierarchyAtlas`、扫描线合并与视口裁剪的 `UVoximMapTerritoryLayer`、`UVoximWorldMapWidget` 自动按 `PixelsPerUnit` 在五级间切换并叠出次级界线与右侧五级面包屑，经 `AVoxelWorldActor::GeoHierarchyAtlas()` 按 `-VoximGeoHierarchy=` → `FVoximMapLayerConfig::GeoHierarchyPath` / `SovereigntyHierarchyPath` → 同版本世界包共置路径自动加载缓存。标准 `UnrealEditor-Voxim.dll` 构建 0 警告，`Voxim.R8.Sovereignty.*` 14/14、`Voxim.Map.*` 9/9 及真实 Sekai D3D12 三倍率实拍 1/1 全部通过。
