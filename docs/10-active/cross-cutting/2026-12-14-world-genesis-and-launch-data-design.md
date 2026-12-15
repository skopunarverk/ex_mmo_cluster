---
status: active
subsystem: cross-cutting
created: 2026-12-14
owner: ex_mmo_cluster
doc_type: architecture-decision
---

# 全新开服初始数据与 World Genesis 引导架构（决策稿）

> **分类**：全局系统架构设计（跨 `data_service`、`world_server`、`voxel_region`、`auth_server`、`npc_server`、`deploy/`）。
>
> **状态**：**实施中（用户已批准按 4 阶段路线落地）**。
>
> **遵循基准**：
> - [`AGENTS.md`](../../../AGENTS.md)（服务端权威、系统正交、信任边界校验一次、自然数据流、最小充分测试、中文注释）
> - [`../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)（测试设计与验收唯一正文）
> - [`../economy/2026-11-26-circulation-and-economy-design.md`](../economy/2026-11-26-circulation-and-economy-design.md)（复式零和账本与区域订单簿市场）
> - [`../economy/2026-12-02-economy-e4-reputation-and-contracts-design.md`](../economy/2026-12-02-economy-e4-reputation-and-contracts-design.md)（声望阶梯、组织税与多物料打包合约）
> - [`2026-12-10-city-planner-architecture-design.md`](./2026-12-10-city-planner-architecture-design.md)（城市规划与 `WorldServer.CityProject`）

---

## 1. 目标与问题定义

解决服务器全新空库启动时「市场残缺/错配、合约板为空、组织与声望为空、城建计划重启即丢、地标与准入依赖人工 RPC」的系统性缺口，使任意全新部署挂载一份声明式创世包（World Genesis Pack）即可一键达到**公测完备态**。

### 核心不变量

1. **单一事实源（SSOT）**：开服初始社会骨架（组织与立场）、多枢纽经济配置（盘口做市 + 官方委托合约）、物理世界地标（地块/保护区/信标）、初始准入策略均声明于版本化创世包 `genesis.json`（及同目录资产），取代源码硬编码与手工 RPC。
2. **信任边界校验一次（Fail-Fast Preflight）**：在应用创世或开放玩家流量前，一次性校验全部跨系统引用：
   - 枢纽引用的 `org_name` 必在组织清单中声明；
   - 所有 `seed_orders` 与 `seed_contracts` 引用的 `asset_id` 必在 `MmoContracts.VoxelMaterialCatalog` 中存在，且当服务端配置了 `production_materials` 白名单时必须 100% 落入白名单（彻底消灭 `VOXIM_PRODUCTION_MATERIALS` 与市场挂单错配）；
   - 枢纽坐标合法、价格/打包量/目标库存为正、所有 `seed_key` 唯一；
   - 引用的地块文件存在且合法。校验失败立即阻断启动并输出结构化诊断。
3. **两类写语义严格分离**：
   - **Genesis-Once（只写一次，不覆写玩家历史）**：地块安装（复用 `VoxelRegion.World.Parcel` 的 `{0, {:parcel, key}}` 幂等回执）、初始组织金库启动金（`idempotency_key`）、初始邀请码批次（按 `batch` 幂等）、NPC 一次性创世补给；二次重启绝不回滚玩家改建或消费后的状态。
   - **Self-Maintaining（持续自维护）**：组织记录、市场枢纽配置与 `npc_seed` 补单、官方执事 NPC 周期委托合约补货、城建计划持久化恢复。
4. **经济严格零和守恒**：官方执事 NPC 发布的委托合约与 `npc_seed` 挂单均经 `DataService.Economy` 复式账本记账，引导前后 `DataService.Economy.audit_zero_sum/0` 始终满足 `total_balance == 0`、`tx_imbalanced_count == 0`、`orphan_escrows == 0`。

---

## 2. 业界依据与取舍（证据优先）

| 决策点 | 采用方案 | 业界依据 | 本项目对应与取舍 |
| --- | --- | --- | --- |
| 市场冷启动 | **宽价差分级 `npc_seed` 做市 + 势力官方执事 NPC 委托合约** | **EVE Online**（NPC 最后流动性提供者 + T1 蓝图/基础物资恒定锚价，由玩家更优价自然挤出）；**Albion Online**（系统收购单将首日采集/加工劳动转为初始流动性） | 恪守 `2026-11-26` §5.1「新角色 0 现金起步防小号刷币」；T0 基础原料双向宽价差做市，T1 精炼建材高溢价卖单鼓励玩家建炉切入，T2 稀缺/魔导材料仅限量收购或极低深度保护探索价值；官方执事用真实 `issuer_cid` 发布公开委托合约，零新表特例复用全部 E4 声望/托管/交割链。 |
| 创世编排 | **声明式幂等 Genesis Pack + 启动前 DAG 引导** | 分布式游戏服 / IaC 声明式收敛模式（自然键 upsert + 幂等回执 + 启动前预检） | 拒绝散落的一次性 imperative 脚本；`orgs.name`、`seed_key`、`idempotency_key`、`{:parcel, key}` 天然幂等，支持任意次重跑与滚动升级。 |
| 城建重启恢复 | **`city_projects` PG 持久化 + World 施工回执派生进度** | 事件回执单一真值 + 定义表持久化 | 批准后的项目定义（只读静态计划）落 PG `city_projects`，施工进度继续 100% 从 `VoxelRegion.World.city_unit_receipts/3` 派生，零双真值。 |

---

## 3. 启动引导拓扑（DAG）

```mermaid
flowchart TD
    S0["Stage 0: DataService.Release.migrate()"]
    S1["Stage 1: Genesis.Preflight 交叉校验<br/>组织 / 材质目录 / PRODUCTION_MATERIALS / 枢纽 / 合约 / 地块"]
    S2["Stage 2: 准入策略<br/>auth_registration_policy & 幂等初始邀请批次"]
    S3["Stage 3: 社会骨架 (PG)<br/>Orgs (nation/guild, tax_bps) · OrgStandings · 初始组织启动金"]
    S4["Stage 4: 执事角色与编队<br/>官方执事 NPC (kind='npc', 入组) · 创世队伍 Parties"]
    S5["Stage 5: 经济冷启动 (PG + WorldServer)<br/>按 org_name 解析全部 Hubs · 分层 seed_orders · 执事 seed_contracts · 零和审计"]
    S6["Stage 6: 物理世界创世 (可选, Genesis-Once)<br/>Parcels · Protection 安全区 · Beacons 信标 · CityProjects 恢复"]
    S7["Stage 7: Audit 报告 & 放行流量"]

    S0 --> S1 --> S2 --> S3 --> S4 --> S5 --> S6 --> S7
```

---

## 4. 关键契约与持久化变更

1. **`economy_contracts` 扩展 `seed_key`**（向后兼容可空列 + 部分唯一索引 `(hub_id, seed_key) WHERE status = 'open' AND seed_key IS NOT NULL`）：
   - `DataService.Contracts.ensure_seed_contracts/3` 幂等维持官方执事 NPC 在指定枢纽的公开委托合约（到期或被玩家完成后，由 `WorldServer.Market.Maintainer` 在下一轮 sweep 自动补挂，并按需由 `{:system, :faucet}` 向执事账户补足本笔托管所需维尔，全程零和记账、绝不超发）。
2. **`city_projects` 持久化表**：
   - 主键 `project_id`，保存 `plan_rev`、`plan_id`、`display_name`、`payload`（完整序列化批准项目，含 `bounds_macro_xyz`、`phases`、`units`）。
   - `WorldServer.CityProject` 写入时同步落库，启动时自动从 PG 加载（无 Repo 时静默回退纯内存，不破坏纯单测）。
3. **组织自然键解耦**：
   - `WorldServer.Market` 枢纽支持 `org_name`（优先用 `org_id`，当配置仅给 `org_name` 或经 `Genesis` 加载时自动按 `orgs.name` 解析真实 `org_id`）。
   - `WorldServer.FloatingIsland.Boot` 支持 `VOXIM_FLOATING_ISLAND_REQUIRED_GUILD_NAME` 按名解析 `required_guild_id`（未设时兼容 `VOXIM_FLOATING_ISLAND_REQUIRED_GUILD_ID` / 默认 `1`）。
4. **默认公测创世包**（[`deploy/genesis/qinglan/genesis.json`](../../../deploy/genesis/qinglan/genesis.json)）：
   - 组织与外交：青岚国（`nation`）、星穹公国/北原联邦（示例友邦/邻邦）、青岚商会（`guild`）、云海星桥公会（`guild`，对应浮空岛领地）及初始立场与税率；
   - 双枢纽与区位价差：`qinglan_market`（青岚市集，矿木产区）+ `galaxia_exchange`（云海交易所，浮空岛高阶消费区）；
   - 分级做市挂单：覆盖 T0 基础原料（石、土、沙、砾石、黏土、原木/多树种、煤矿、铜矿、贫/富铜矿、铁矿）、T1 精炼建材（铜、玻璃、石砌块、琢石、瓦片、木板、灰砖、开关等）、T2 稀缺魔导收购（金矿、荧光石、灵石等）；
   - 官方执事公开委托合约：青岚开荒采集包、冶炼建材包、深矿探索包、云海补给包，让玩家 Day-0 即有可接可交、可涨声望的完整闭环；
   - 配套更新 [`deploy/.env.example`](../../../deploy/.env.example) 对齐 `VOXIM_PRODUCTION_MATERIALS`、`VOXIM_WEATHER_CLIMATE_PATH`、`VOXIM_GENESIS_PATH`。

---

## 5. 测试与验收契约（遵循 `Voxim/Docs/Testing.md`）

- **契约**：
  - Preflight 必须拒绝未知组织引用、未知材质 ID、超出 `production_materials` 白名单的挂单/合约、重复 `seed_key`、非法价格/数量/坐标。
  - 空库执行 `WorldServer.Genesis.bootstrap!/2` 后：全部组织/立场/枢纽/分层种子挂单/执事委托合约/准入策略就绪；玩家可真实完成卖料→赚维尔→买料→提货→接交合约→涨声望全链路；`DataService.Economy.audit_zero_sum/0` 严格为 0 偏差；二次重跑 `bootstrap!/2`（模拟重启）零重复条目且不覆盖玩家余额与已完成合约。
  - `WorldServer.CityProject` 批准项目后进程重启，仍可正常 `get_project/2` 与 `status/3`。
- **层次与依赖**：
  - **Layer 2.1（纯算法测试，无 DB）**：`apps/world_server/test/world_server/genesis_preflight_test.exs` 覆盖 Manifest 解析与全部反例拦截。
  - **Layer 2.2（真实 PG + 模块集成测试）**：
    - `apps/world_server/test/world_server/genesis_launch_test.exs`：空库导入 `deploy/genesis/qinglan/genesis.json`，跑通冷启动 → 交易/合约闭环 → 零和审计 → 模拟重启幂等验证 → `Genesis.audit/1` CLI 诊断。
    - `apps/world_server/test/world_server/city_project_persistence_test.exs`：验证城建项目 PG 持久化与重启恢复。
- **执行与证据**：WSL Linux + 独立隔离 `postgres:16-alpine` 容器，执行受影响测试集及既有 `market` / `contracts` / `economy` / `city_project` / `npc` 回归。

---

## 6. 执行进度日志

- **2026-12-14**：建立本决策稿，完成数据层迁移、声明式 `WorldServer.Genesis` 引导器 + `Preflight` 启动前交叉校验（含跨枢纽 NPC 防套利与 `VOXIM_PRODUCTION_MATERIALS` 白名单强校验）、官方执事 NPC 周期委托合约（`economy_contracts.seed_key`）、`WorldServer.CityProject` PG 持久化与重启恢复、浮空岛公会自然名解析、`deploy/genesis/qinglan/genesis.json` 公测创世包与 `deploy/.env.example` 基线对齐。
- **2026-12-14（WSL Linux + PostgreSQL 16 实测验收）**：
  - `cd apps/world_server && mix test --no-start test/world_server/genesis_preflight_test.exs test/world_server/genesis_launch_test.exs test/world_server/city_project_persistence_test.exs test/world_server/economy_e4_contracts_test.exs test/world_server/economy_e4_reputation_test.exs test/world_server/market_order_book_integration_test.exs test/world_server/orgs_sync_test.exs test/world_server/economy_settlement_test.exs` → **15/15 通过**（含空库创世 → 卖料/买料/交付箱提货/执事合约/声望/自动补单/零和审计/模拟重启严格幂等）。
  - `cd apps/world_server && mix test --no-start test/world_server/floating_island_test.exs test/world_server/party_test.exs` → **7/7 通过**。
  - `cd apps/data_service && mix test --no-start test/data_service/economy_ledger_test.exs` → **5/5 通过**。
  - **2026-12-14（第二波：公共行会 `order` / 32m 国家主权分区 / 声明式居民 / 物理地块与信标 / 一键演练闭环）**：
    - 升级 `Manifest` / `Preflight` / `Genesis` 原生支持：`orgs.kind = "order"`（`冒险者公会` 升级为跨国中立公共行会）、`sovereignty_zones`（4 个 32m 主权分区落 PG 并同步进 `WorldServer.Sovereignty` ETS，启动链 `WorldServer.Application` 在 `Genesis.Boot` 前自动挂载 `WorldServer.Sovereignty`）、`residents`（幂等写入 `npc_specs`、组织/行会归属、一次性运营金与 `genesis_supply` 物资、`parties` 编队）、`world_features.protection_regions` 支持 `{:order, order_id}` 中立分会飞地；
    - 落地公测前一键空库冷启动演练脚本 [`deploy/scripts/genesis-drill.sh`](../../../deploy/scripts/genesis-drill.sh)（兼容纯 Linux 与 WSL `docker.exe`）并同步 [`deploy/README.md`](../../../deploy/README.md)；
    - 实跑 `./deploy/scripts/genesis-drill.sh`（自动拉起隔离 PG 16 → 空库迁移 → Preflight 校验 → `deploy/genesis/qinglan/genesis.json` 全量创世 → 0 维尔玩家交易/合约/声望/补单/主权分区查询与重启恢复/常驻居民与队伍/保护区与飞地/重启幂等 → 真实 `.vxparcel` 导出→创世安装+传送信标+重跑幂等 → `CityProject` 持久化重启恢复 → `audit_zero_sum` `0/0/0`）→ **8/8 全部通过（exit 0）**。
  - **剩余项（后续按需）**：1) 美术/策划侧用 `World.parcel_export/2` 导出正式主城/集市静态建筑 `.vxparcel` 与正式信标坐标，登记进 `genesis.json` 的 `world_features.{parcels,beacons}` 即可开服自动落成；2) `VoxelRegion.World` 动态机关 `mechanisms` 持久化（若创世地块含需重启保活的动态机关时再开专项切片）。
- **2026-12-14（正交模块化重构：`apps/world_genesis` 独立 Umbrella App）**：
  - 将原先内嵌在 `apps/world_server` 的创世代码彻底拆离为独立 Umbrella App [`apps/world_genesis`](../../../apps/world_genesis/README.md)，按正交变化轴拆分为 `Domains.{Auth, Society, Economy, Residents, WorldFeatures}`，并提供统一运维入口 `WorldGenesis.Release.{preflight!/2, apply!/2, audit/1}`；
  - 业务域 app 对创世包零感知（单向依赖，`world_server` 声明 `runtime: false`），在 `voxim_server` Release 启动序中将 `world_genesis` 置于 `data_service/voxel_region/scene_server/auth_server` 之后、`world_server/gate_server/npc_server` 之前，确保 `WorldServer.Sovereignty`、`WorldServer.Party`、`WorldServer.Market.Maintainer` 与 `WorldServer.FloatingIsland.Boot` 启动时即可见完备世界状态，同时支持上线后通过 `Release.apply!/2` 热补跑同步更新运行中进程；
  - `deploy/scripts/genesis-drill.sh` 与 `deploy/README.md` 已同步切换至 `apps/world_genesis` 与 `WorldGenesis.Release`。
