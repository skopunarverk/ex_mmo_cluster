# 多 World 架构现状审计与绿洲（Oasis）演进路线

> **日期**：2026-12-22
> **分类**：跨子系统架构诊断与演进记录（涵盖服务端 `ex_mmo_cluster` 与客户端 `Voxim`）
> **审查基线**：
> - 服务端 `ex_mmo_cluster`：`HEAD 733f5e4b` + 工作区未提交改动（当前协议源码 `Hello 74`，最近线上部署记录为 `Hello 73`）
> - 客户端 `Voxim`：`HEAD 1fed17f3` + 工作区未提交改动（`Hello 74`）
> **关联既有设计文档**：
> - [青岚联邦多世界概念设计](2026-12-08-qinglan-federated-worlds-concept-design.md)
> - [创世与开服数据设计](2026-12-14-world-genesis-and-launch-data-design.md)
> - [模块化沙盒与 WorldProfile 设计](2026-12-17-modular-sandbox-world-profile-design.md)
> - [水平扩展架构决策（双分片）](2026-12-21-horizontal-scaling-architecture-decision.md)
> - [Galaxia 浮空岛设计](../floating-island/2026-12-07-galaxia-floating-island-design.md)
> - [世界区域路由（含旧路径退役说明）](../../00-current-truth/design/server/world-region-routing.md)

---

## 1. 核心总判

**底层已经具备“多个独立体素世界权威 + 客户端多体素渲染树”的真实能力，但尚未收束为统一的“绿洲（Oasis）”多世界平台。**

当前代码库中并存四层形态（前三层已落地不同成熟度，第四层仍在概念文档）：

| 路线 / 形态 | 真实定位 | 代码成熟度 | 实证边界 |
|---|---|---|---|
| **① 青岚主世界静态分片** | 同一大陆按 `X` 切分多 `WorldShard + Scene`（生产 `X=512 m` 西/东两片），共享 `CoarseAggregator` 与 `ShardRouter` | 已实现 | Hello 73 同宿主双 BEAM 节点公网验收通过 |
| **② 浮空岛 Galaxia** | 第一个非主世界的独立体素权威与独立持久化存档，但采用**主世界同会话空间合成特例**，无独立 Scene | 部分闭环（可登岛/换泊/施法；普通挖建/调谐未路由进岛域） | Hello 73 公网七站往返与南港施法有实证；Hello 74 正常双端交互待实证 |
| **③ `WorldProfile + WorldManager + SwitchWorld`** | **真正接近“绿洲”的动态异构沙盒原型**：按需启停、快照重置、空闲回收、模块门控、客户端全量卸载重连 | 后端 S0–S3 已实现，客户端仅控制台命令 `Voxel.R5.SwitchWorld` | 无正式玩家 UI 入口；HTTP 控制面仅限 `dev_auto_login` |
| **④ 联邦多世界 / 绿洲海关（T0–T2）** | 跨运营方自托管、无链 Passport、跨 Host/Port QUIC 重定向、Escrow 资产海关、T2 投影体入境 | 仅设计文档 | `2026-12-08-qinglan-federated-worlds-concept-design.md` |

---

## 2. 架构全景：服务端与客户端真实结构

### 2.1 服务端拓扑与四个核心概念

```text
                      Voxim 客户端 (HTTP + QUIC)
                                  │
                  ┌───────────────┴───────────────┐
                  ▼                               ▼
             AuthServer                       GateServer
           身份 / 静态目录                    QUIC 连接 / 编解码
                  │                               │
                  └───────────────┬───────────────┘
                                  ▼
                         WorldServer.Session
                       (角色全局独占 / 会话代次)
                                  │
                         WorldServer.Movement
                                  │
                  ┌───────────────┴───────────────┐
                  ▼                               ▼
          WorldServer.Topology               WorldManager
            (青岚静态分片拓扑)              (动态沙盒实例表 ETS)
                  │                               │
          ┌───────┴───────┐               ┌───────┴───────┐
          ▼               ▼               ▼               ▼
      Zone West       Zone East       Sandbox A       Sandbox B
      Scene 1         Scene 2         Scene 10000+    Scene ...
      Shard 1         Shard 2         World           World
          │               │
          └───────┬───────┘
                  ▼
       WorldServer.FloatingIsland (Galaxia 协调器)
                  │
       独立 VoxelRegion.World (FloatingIslandStore)
       经锚点平移合入青岚空间与碰撞窗口
```

四个易混淆概念在代码中的真实含义：

- **`World` (`VoxelRegion.World`)**：持有 canonical 体素、材料模拟（热/液/燃/电/魔）与统一日志提交边界（`world/log.ex:50–83`）。
- **`WorldShard`**：同一大陆的 XZ 空间权威分片（`shard_bounds.ex:85–102`、`shard_router.ex:129–169`）。
- **`Scene` (`SceneServer.Movement.Scene`)**：角色移动、碰撞历史、AOI、实体复制与野怪运行域。
- **`WorldInstance` (`WorldServer.WorldManager`)**：动态托管的一对 `World + Scene`（默认 Scene ID ≥ 10000，支持快照、重置、空闲回收与故障配对清理）。

### 2.2 服务端隔离边界矩阵

| 作用域 | 具体子系统 |
|---|---|
| **按 World / WorldShard 独立** | Canonical 体素与 Overlay 日志、热/液体/燃烧/电路/魔法结构模拟、页驻留与快照 ETS |
| **按 Scene 独立** | 玩家进程池、AOI 与实体复制、野怪 `Mobs`、身体存储（PG 或隔离临时存储） |
| **全集群共享 / 单例** | 游戏时钟（`mmo_contracts/world_time.ex`）、天气（主节点 `Weather` + `:pg`）、在线角色独占（`WorldServer.Session` 按 `cid`）、队伍/市场/组织、浮空岛协调器（全局单名）、分片路由与唯一 `CoarseAggregator`、节点级 `ServeGate` 与 Rust `ChunkGeometryCache` |
| **部分感知 / 混合** | NPC 人生系统（应用级监督树按 `cid`）、主权与领地（部分表带 `world_id`）、角色资产（`character_assets` 独立 PG 表 + `CharacterBridge`） |

### 2.3 客户端（Voxim UE 5.8）承载与五种“切换”

分发包仅含两张正式关卡：`L_FrontEnd`（独立前厅大厅，零 `AVoxelWorldActor` 负担）与 `L_Qinglan`（承载在线玩法、主域与浮空岛）。单个 `UWorld` 下 `UVoximWorldSubsystem` 只注册一个主 `AVoxelWorldActor`，其内部固定持有：一个 `FVoxelM1Client` / Gate 会话、一套主域流水线（`Fetcher + LodWorld + Presentation`）、一套浮空岛流水线、以及按需启用的城市规划沙盒副本。

| 行为 | 真实机制 | 是否重建 Gate |
|---|---|---|
| 登录进入青岚 | UE `OpenLevel(L_Qinglan)` | 新建 |
| 青岚 ↔ Galaxia 浮空岛 | 同一 UE 关卡内信标 `0x87` + `FMmoRelocate`（若岛在邻片可能附带 `Transfer`） | 通常否 |
| 青岚西区 ↔ 东区 | `FMmoTransfer` 同连接移交 Scene / Shard 并重锚定事务序号 | 否 |
| 通用 `SwitchWorld` | `TeardownWorldSession` 拆除全链路 → 更新 `ActiveWorldId/SceneId` → 重建并重连 | 是 |
| 世界地图切层 | 仅切换地图图集、投影与标记 | 否 |

---

## 3. 浮空岛 Galaxia 现状拆解

### 3.1 已真实落地的能力
- **独立地形与持久化**：专属 Rust 生成器（`apps/voxel_region/native/voxim_floating_island/src/island.rs:310–491`，种子 `20261207`，领地半径 2500 m / 直径 5 km，默认锚点 `Y=3008 m`，局部垂直包络 `[-640, 384] m`，含 L0–L5 与城建/大教堂/桥梁/信标布局）；独立 `FloatingIslandStore` 与 `<root>/<cv>/{baseline,overlay.log,pages.etf,prefabs}` 目录。
- **零重建空间合成与换泊**：青岚统一坐标 = 岛局部坐标 + 当前锚点（`VoxelWorldActor.cpp:499–507` `FloatingIslandRoot` 为 `Movable`）；服务端支持按游戏日自动换泊、目标包络航道清障、岛内玩家随岛平移、旧桥留在原处形成断桥（`floating_island.ex:344–529`）。
- **在线游玩实证**：
  - `Voxim/Docs/Playtest/release-20261218-qinglan-r3.md:27–31` 记录了公网打包版七站往返（青岚驿 → 奥图托尔广场 → 如苑 → 帕尔明星环大教堂圣台 → 南星环御门广场 → 云端天桥南港 → 青岚驿）与大教堂/御门保护区拦截、南港开放区照明/火球/法杖施法。
  - `.demo/observe/galaxia-e2e/e2e_summary.json` 记录了自动挂接、换泊步号 `132 → 133`（锚点 `X: 0 → 1600 m`）、同会话同 epoch 随岛平移并着地（脚本使用了 `gm_teleport` 站位与 `force_step` 触发换泊）。

### 3.2 尚未闭环的关键缺口
1. **单座共享公共岛，非个人/多岛平台**：服务端通过单一环境变量 `VOXIM_FLOATING_ISLAND_ROOT` 启动单个全局协调器；客户端固定单岛字段，`ApplyServerFloatingIslandState` 仅默认主域自动挂岛且不替换已有岛。无个人岛分配、创建/销毁、访客白名单。
2. **普通挖建、生产、Prefab 与信标调谐未接入岛域路由**：
   - 服务端 `SceneServer.Movement.Intent`（`intent.ex:65–87`）将 `voxel_tool_intent`、`voxel_production_intent`、`voxel_attachment_intent`、`voxel_mechanism_intent`、`voxel_prefab_*` 全部发往当前 Scene 的主世界 `session.world_ref`；`FloatingIslandBridge`（`floating_island_bridge.ex:180–248`）仅覆盖**信标传送**与**施法脚下只读材质/保护区查询**。
   - 客户端 `VoxelDamageInteraction.cpp`、`VoxelSpellInteraction.cpp`、`VoxelMagicPresentation.cpp`、脚步音效与涉水波纹仍直接查询主域 `World->ResidentWorld()`。
   - 信标调谐 `World.Beacons.use_tool` 查当前 World 原始信标表，不走跨域 `galaxia:` 前缀解析。
3. **岛侧碰撞缺少持续增量订阅**：`collision_stream.ex:113–158` 与 `floating_island_seam.ex:136–193` 采用短生命周期只读快照合并（要求 16 m 碰撞 / 64 m L0 对齐，显式拒绝 Fine `VXRE`），岛侧读取失败记警告并降级回主世界快照，无法保证岛上多人实时编辑时的碰撞强一致。
4. **Test-only 边界区分**：`Voxim/Docs/Gameplay/IslandWorkshop.md`（`Source/VoximTestOnly/VoxelRender/VoxelIslandWorkshop.*`）是 Editor 本地 R0 离线装配/动力学实验工具，未接入正式在线库存、复制与分发，不能视为线上造岛功能。

---

## 4. 现有五大核心特色（面向“绿洲”的保留基因）

1. **真值 / 角色空间 / 渲染三层解耦**：`World`、`Scene`、`Surface → Hidden Candidate ISM → Atomic Swap` 边界清晰，允许同一引擎灵活组合多世界形态。
2. **空间合成（Spatial Composition）**：独立持久化体素世界通过锚点动态嵌合进母世界，适合移动城邦、空艇、空间站、巨型载具内舱。
3. **`WorldProfile` 规则契约与强安全不变量**：已实质落地模块门控、身体模式、移动 Profile 与经济隔离红线（创意供料 / 非持久化世界禁止绑定主世界共享账本，`world_profile.ex:18–73,188–290`）。
4. **角色资产外置与声明式 `WorldGenesis`**：`character_assets` PG 表开始把角色资产从单个地形 World 解耦；`WorldGenesis` 支持将地形、居民、组织、经济按清单装配。
5. **同连接无缝分片移交（`FMmoTransfer`）+ 完整会话卸载（`TeardownWorldSession`）双轨并存**：前者支撑单个大世界水平扩展，后者支撑跨异构世界完整切换。

---

## 5. 分级限制与具体隐患清单

### P0 · 架构硬限制（通往“绿洲”的根本缺口）

| 编号 | 限制 | 关键代码证据 |
|---|---|---|
| **P0-1** | **世界身份体系分裂**：`"main"` / `"qinglan"` / `"galaxia"` / `content_version` hex（`world/interactions.ex:144`）/ `scene_id` / `shard_id` 混用；协议 `Session.Identity` 缺通用 `world_id` / `world_epoch` | `world_registry.ex:10–39`, `world.ex:1725–1730`, `session/types.ex:1–11` |
| **P0-2** | **PG 不支持同模板世界共库**：体素表主键基于 `content_version + shard_id`，无通用 `world_id` 分区；同 seed 独立世界目前靠独立文件目录绕开 | `page_store.ex:39–67`, `20261221000002_add_shard_id_to_voxel_tables.exs:14–48` |
| **P0-3** | **`Transfer` 仅限同构世界**：强制要求 `origin_us`、`profile`、`content_version` 全等；客户端强制本地运动 Profile 与服务端一致 | `movement.ex:279–296`, `VoxelM1Client.cpp:1698–1709` |
| **P0-4** | **无跨独立节点与联邦协议**：客户端 `SwitchWorld`/`ReconnectGate` 复用单一登录/区域/Gate 地址；无跨 Host/Port 重定向票据；T0/T1/T2 信任分级、Passport、Escrow 海关、T2 投影体入境均停留在 12/08 概念设计 | `VoxelWorldActor.cpp:1934–1957,2510–2538`, `2026-12-08-qinglan-federated-worlds-concept-design.md:55–105` |
| **P0-5** | **无正式玩家选界/建界与世界级权限**：`/ingame/worlds` 仅限 `dev_auto_login`；`WorldProfile` 拒绝 `owner_only`/`allowlist`；客户端仅控制台命令 `Voxel.R5.SwitchWorld`，UI 与主权/市场多处硬编码 `qinglan` | `world_instance_controller.ex:56–75`, `world_profile.ex:514–526`, `VoxelWorldActor.cpp:190,2476–2507`, `VoxelSovereigntyInteraction.cpp:165–171` |

### P1 · 具体代码隐患与跨界正确性风险

| 编号 | 端 | 隐患描述 | 关键代码证据 | 状态 |
|---|---|---|---|---|
| **P1-1** | 客户端 | **缓存换版清理误删浮空岛与他界缓存**：主域 `CacheRoot = CacheDirectory`，岛域在其直接子目录 `CacheDirectory/worlds/<IslandId>`；`AdoptContentVersion` 删除 `CacheRoot/*` 下一切 `!= "%016llx"` 的目录，会直接删光 `worlds/` 及其他世界缓存（且启动扫描目录数也会因 `worlds/` 掩盖主域缓存版本） | `VoxelWorldActor.cpp:519,1957`, `VoxelRegionFetcher.cpp:319,604–645` | 已修复并过回归（Step 1） |
| **P1-2** | 客户端 | **旧分片滞留事务拒收偏晚，副作用提前执行**：`ShardId != ActiveShardId` 过滤位于 `ApplyLogTransactionTo:1642`，此前已播音效、生碎屑、改 `LiquidFalls`/`LiquidRibbons`，之后仍执行矿物揭示、水波纹、伤害失效、编辑账本与遥测 | `VoxelWorldActor.cpp:1831–1925`, `VoxelLodWorld.cpp:1592–1647` | 已修复并过回归（Step 1） |
| **P1-3** | 客户端 | **登岛加载幕布揭幕未检查岛域就绪**：`Covered → Settle` 揭幕门禁与进度条只看主域 `World->IsNearFieldComplete`，而主域岛包络内被清空为空壳，可能导致提前揭幕露出未加载完的浮空岛 | `VoxelTravelLoading.cpp:155–193`, `VoxelWorldActor.cpp:628–664` | 已修复并过回归（Step 1） |
| **P1-4** | 客户端 | **主域高空载荷裁剪缺少水平包络**：只判 `Coord.Y * 64 >= AnchorY - 640`，无水平半径与顶界判据，会误清同高度远处的高空地形；与地图/主权判岛口径不一致 | `MmoBootstrap.h:9–31`, `VoxelM1Client.cpp:1408–1414,1728–1734`, `VoxelWorldActor.cpp:3104–3115` | 已修复并过回归（Step 1） |
| **P1-5** | 服务端 | **浮空岛普通挖建/调谐与碰撞增量缺口**：`Movement.Intent` 直发主世界 `world_ref`，岛侧碰撞为短生命周期只读合并 | `intent.ex:65–87`, `floating_island_bridge.ex:180–248`, `collision_stream.ex:113–158` | 需结合产品定位专项推进 |
| **P1-6** | 服务端 | **`CharacterBridge` 两阶段提交与施法能量未完全收敛**：地形提交与 PG 落盘分离，`op_id` 含 `System.unique_integer` 跨重试非幂等；`caster_energy` 仍有直写 World 状态旧路径 | `character_bridge.ex:596–626`, `world.ex:1194–1239`, `casting.ex:153–170` | 后续专项收口 |
| **P1-7** | 服务端 | **`WorldGenesis` 与分片启动时序缺口**：Release 启动序 `world_genesis` 先于 `world_server`，分片模式下延迟启动 World 可致 `WorldFeatures.converge` 返回 `:world_not_running` | `mix.exs:22–36`, `world_features.ex:169–174` | 后续专项收口 |
| **P1-8** | 客户端 | **完整换界长生命周期残留与同步阻塞**：`FVoxelIntentLedger` 未随 `Disconnect` 清空、本地快捷栏存档仅按 `Cid`、旧 Ticket 回调缺代次校验、非 M1 碰撞组件未显式销毁、卸载 `Writer.WaitAll()` 同步阻塞 | `VoxelIntentLedger.cpp:10–94`, `VoxelBarInteraction.cpp:18–55`, `VoxelWorldActor.cpp:2516–2535`, `VoxelRegionFetcher.cpp:553–558` | 随 Step 2 正式开放选界一并收口 |

### P2 · 大规模“绿洲”演进与异构承载瓶颈

- **空世界常驻成本高、无真正休眠**：每个动态沙盒空跑至少占 **8 个长期进程**（World + Scene + PlayerSup + Replication + 4 Workers）及初始碰撞快照；Galaxia S2 历史实测 27 个密集 L0 区域达 **1.33–1.52 GiB RSS**（`deploy/README.md:133–136`）；当前只有“页驻留回收”，缺空世界整实例休眠与按访问冷唤醒；文件日志全局 ETS 缓存满 32 份整表清空，小世界交错易抖动（`overlay_log.ex:497–533`）。
- **控制面单节点集中**：`WorldManager` 调度、空闲扫描、路由 ETS 均在单节点，未实现多机容量编排与迁移。
- **客户端大气/物理/资源未世界化**：天空/光照/天气（UDS/UDW）、材质表、VFX/MetaSound 目录与地图底图仍绑死在 `L_Qinglan` 与随包静态资产，缺少世界描述驱动环境切换与动态资源包兼容加载；`WorldProfile` 的 PvP、重生策略、独立世界时钟、每 tick 预算与运行期热调尚未全量接通。

---

## 6. 四阶段演进路线图

1. **第 1 步：解决已检出客户端 P1 隐患 + 明确/闭环浮空岛定位**
   - 修复 **P1-1 ~ P1-4**（缓存目录隔离防误删、旧分片事务前置过滤、登岛揭幕纳入岛域就绪、高空主域裁剪统一水平+垂直包络）并补齐最小可证伪回归测试。
   - 明确 Galaxia 玩法定位（纯探索/施法公共岛 vs 完整可挖建/可调谐独立域），若选后者则补齐 `P1-5` 并用 Hello 74 跑通双客户端登岛/交互/换泊/返程实测。
2. **第 2 步：统一世界身份 + 开放 `WorldManager + SwitchWorld` 正式产品入口**
   - 建立 `world_id / world_epoch / template_cv / shard_id` 唯一契约，补齐 PG 的 `world_id` 隔离（`P0-1/P0-2`）与 `CharacterBridge` 幂等提交（`P1-6`）及 `WorldGenesis` 分片后置收敛（`P1-7`）。
   - 清理青岚/单岛硬编码，提供服务端权威世界列表、前厅/局内选界与切换失败回滚，并收口 `P1-8`。
3. **第 3 步：官方多异构世界（T0 绿洲雏形）**
   - 补齐 `WorldProfile` 剩余执行项（独立世界时钟、重生、模拟预算、所有者/白名单权限）、客户端世界描述驱动天空/地图/运动 Profile，以及真正的空世界整实例休眠/唤醒与多机调度。
4. **第 4 步：开放联邦多世界（T1/T2 绿洲）**
   - 按 12/08 联邦概念设计落地无链 Passport、跨 Host/Port QUIC 重定向、Escrow 资产海关、T2 投影体入境与动态内容包兼容校验，不将同集群 BEAM 移交外溢到跨运营方边界。

---

## 7. 第 1 步客户端隐患整改记录

> 状态区分：**已实现并合入 `Voxim` `origin/main`（commit `46cf8999`，基于 `b9764c69`），通过无头本地/slow Automation 回归（未含 soak、联网双端及实机渲染验收）**。对应源码：11 个改动文件。

| 隐患 | 实际改动 | 回归用例与结果 |
|---|---|---|
| **P1-1** 缓存换版误删 `worlds/` 与他界缓存 | `VoxelRegionFetcher.cpp` 新增 `IsContentVersionDirectory`（严格 16 位 hex），同时修正启动版本探测（不被 `worlds/` 掩盖）与 `AdoptContentVersion` 淘汰范围；`VoxelWorldActor.cpp` 抽取 `WorldCacheDirectory` 将非空 `ActiveWorldId` 与浮空岛统一分置于 `worlds/<WorldId>` | `Voxim.Net.FetcherCacheIsolatesWorldVersions`：改前 Fail（`P1-9480-before.txt`）→ 改后及合入复验均为 Success |
| **P1-2** 旧分片滞留事务晚过滤 | `FVoxelLodWorld` 新增唯一判定 `AcceptsTransactionShard(uint32)`（保留完整 32 位宽度）与 `FVoxelLodWorldEditResult(int32 LevelCount)`；前置拦截 `AVoxelWorldActor::ApplyLogTransaction` 入口与 `FVoxelLodWorld::ApplyLogTransaction` 入口，彻底阻断音画/碎屑/液体/伤害/账本副作用 | `Voxim.R7.B7.LiquidShardIsolation`：改前 Fail（`P1-9480-before.txt`）→ 改后及合入复验均为 Success |
| **P1-3** 登岛加载幕布揭幕未验岛域就绪 | `AVoxelWorldActor::MeasureTravelNear` 统一双域上屏进度与揭幕门禁；当目标视点落入浮空岛时要求 `FloatingIslandWorld` 已初始化（`Generation != 0`）、局部视点对齐且近场完整，主/岛等权计入进度与 `bReceiving`（`TickFloatingIsland` 已确认跟随 `TravelViewOverride`） | `Voxim.M1.Prediction.FloatingIslandTravel`：Success |
| **P1-4** 主域高空载荷裁剪缺水平包络 | `MmoBootstrap.h` 抽取 `MmoL0OverlapsFloatingIsland` 与 `MmoClipFloatingIslandPayload`（对齐服务端 `MmoContracts.FloatingIsland.galaxia_default` 半径 2500 m 与局部 Y `[-640, 384)` 盒-圆相交），消除 `VoxelM1Client.cpp` 两处重复裁剪并保留远处同高地形 | `Voxim.M1.Prediction.FloatingIslandEnvelope`：Success |

**验证命令与原始记录（`D:\hemifuture\Voxim`）**：
- 增量构建（`46cf8999` 复验，exit 0）：
  ```powershell
  $env:RUSTUP_TOOLCHAIN='1.98.0-x86_64-pc-windows-msvc'
  & 'C:\Program Files\Epic Games\UE_5.8\Engine\Build\BatchFiles\Build.bat' VoximEditor Win64 Development -Project=D:\hemifuture\Voxim\Voxim.uproject -WaitMutex
  ```
- 改前证伪（`1fed17f3`，exit 1 / UE rc=255，2/2 Fail）：`Saved/Automation/P1-9480-before.txt`
  ```powershell
  python Docs/R5/tools/run_tests.py filter=Voxim.Net.FetcherCacheIsolatesWorldVersions+Voxim.R7.B7.LiquidShardIsolation out=Saved/Automation/P1-9480-before.txt
  ```
- 合入 `b9764c69` 后全量相关回归（`46cf8999`，exit 0 / UE rc=0，**152/152 Success**，零缺失/意外，excluded_environment=2 为 soak）：`Saved/Automation/multiworld-p1-post-rebase.txt`
  ```powershell
  python Docs/R5/tools/run_tests.py filter=Voxim.Net.+Voxim.LodEdit.+Voxim.R7.B7.Liquid+Voxim.R8.Switch.+Voxim.R8.Properties.SwitchPublication+Voxim.M1.Prediction.+Voxim.M1.WindowReuse.+Voxim.M1.Timeline.+Voxim.M1.Codec.+Voxim.Interaction.NearbyFloatingIslandBeacon+Voxim.Beacon.Wire+Voxim.Map.BeaconFreeTravelCodec+Voxim.LodRuntime.NearField scope=local+slow out=Saved/Automation/multiworld-p1-post-rebase.txt
  ```
- 魔法阵/施法核心冒烟（`46cf8999`，exit 0 / UE rc=0，**18/18 Success**）：`Saved/Automation/multiworld-p1-magic-smoke.txt`
  ```powershell
  python Docs/R5/tools/run_tests.py filter=Voxim.Magic.SpellCircle+Voxim.Magic.Cast+Voxim.Cast. out=Saved/Automation/multiworld-p1-magic-smoke.txt
  ```
- **未覆盖边界**：未跑 `soak` 两项、未做联网双端实机登返岛与渲染目视验收；后续仍待接入 `Hello 74` 实机场景验证。
