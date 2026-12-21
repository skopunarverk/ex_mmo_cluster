---
status: active
date: 2026-12-21
scope: cross-cutting
implementation_status: roadmap-only (not scheduled for current r8 milestone)
---

# 区域分片（Zone）与场景无关服务边界演进蓝图

> 本文记录 `r8`（`b695f4e7`）多人压测与上线收口后的长期水平扩展架构共识。**当前阶段（`r8`）暂不实施**，待实际在线规模跨过百人或需要无缝大世界横向扩容时，按本文分阶段立项落地。

相关现行真相源：
- [Voxim 当前运行时边界](../../00-current-truth/design/server/voxim-runtime.md)
- [系统正交设计纲领](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
- [奥尔图托尔连续行走与 `r8` 多人压测审计](../movement-sync/2026-12-19-ortutol-walking-stall-audit.md)
- [流通与经济系统设计](../economy/2026-11-26-circulation-and-economy-design.md)

---

## 1. 背景与当前实测边界（`r8` 基线）

`r8` 已在 `2 vCPU / 4,600 MiB` 1:1 生产复刻及公网 `192.144.200.208` 验证收口：
- **安全容量**：`2 vCPU / 4,600 MiB` 在奥尔图托尔密集城区的安全并发上限为 **8–10 人**（8p 峰值 `3,655 / 4,600 MiB`）。
- **已暴露的三类扩展天花板**：
  1. **`M-RC3` 每玩家独立碰撞世界内存**：同城每名玩家在 `Scene` 侧独立持有原生 `128³` 碰撞世界（密集城建 ~150–200 MiB/人，野外 ~30–60 MiB/人），16 人同城步行滑窗即触达 `4,600 MiB` OOM。
  2. **单一全图 `VoxelRegion.World` 进程**：当前 `Scene` 已按区域分块并支持 peer 节点与无缝移交，但主世界 `"main"` 的全部体素提交、装页、热/液/电路/魔法演化与角色材料/物品库存仍收口于唯一 `VoxelRegion.World` GenServer；各 Scene 需额外挂载只读 `Replica` 跨节点拷贝数据。
  3. **无上限 `O(N²)` AOI 广播（单点同屏极限）**：`SceneServer.Movement.AOI`（30/34m 滞回）当前无可见人数上限、`SnapshotRecord` 单条 119 B、`Replication` 固定 4 个 worker；单纯堆硬件无法支撑「真·同屏千人」。

### 容量与硬件直觉对照（参考）

| 目标形态 | 核心瓶颈 | 架构前提 | 参考硬件（改造后） |
| --- | --- | --- | --- |
| **同屏千人**（30m 广场千人互看） | AOI `O(N²)`、19–57 Gbps 出口带宽、4 worker CPU、UE 骨骼渲染 | AOI 可见上限（60–100 人分层降频）+ 协议量化（~25 B/条 + MTU 分片）+ 共享碰撞世界 + 多 Gate + CDN + 客户端人群 LOD | 多机合计 `64–96 vCPU` / `128–192 GiB RAM` / `500M–1G BGP` + CDN |
| **散落千人**（1,000 人分布于 20–50 个区域，单热点 ≤ 100 人） | 空间工作集内存、单 `VoxelRegion.World` 吞吐、跑图视觉块 HTTP 带宽 | 按区域拆多 `World`/`WorldShard` + 多 `Scene` + 视觉块接 CDN | 单台 `32 vCPU / 128 GiB RAM / NVMe / 200–300M` + CDN，或 3–6 台轻量集群 |

---

## 2. 目标架构：空间自治 `Zone` + 场景无关服务层

### 2.1 四层 OTP 边界澄清

1. **Umbrella App 层（编译依赖 DAG，严格单向无环）**：定义领域边界，不直接等同于部署进程数。
2. **节点拓扑层（BEAM 节点部署）**：按角色拆为 `Gate 接入节点`、`Zone 区域计算节点`、`场景无关业务节点（或合并于 WorldServer 节点）`、`PostgreSQL`。
3. **节点内顶层监督树**：每个 `Zone` 节点以独立 `ZoneSupervisor`（`:rest_for_one`）托管一对正交子树。
4. **领域内部工作子树**：`Scene` 内部的 `Player` 池/`Replication`/`Mob`，与 `WorldShard` 内部的 `PageWriter`/`Thermal`。

```mermaid
flowchart TB
  Client[Voxim UE 5.8] <-->|QUIC / HTTP| Gate[Gate / Auth 接入层\n水平扩展]
  Client <-->|静态体素块缓存| CDN[CDN / 对象存储]

  Gate -->|空间意图: 移动 / 挖建 / 施法 / 面对面握手| Z1
  Gate -->|空间意图| Z2
  Gate -->|位置无关请求: 背包 / 钱包 / 市场 / 合约 / 公会 / 声望| Assets[场景无关服务层\n对场景无状态 · 对资产强 ACID]
  Gate -->|登录 / 跨区路由与移交| Coord[WorldServer\n纯拓扑与会话协调]

  subgraph Z1["Zone 1 节点（ZoneSupervisor :rest_for_one）"]
    direction LR
    W1["子树 A: VoxelRegion.WorldShard 1\n本区体素 / 热液电路 / 装页落盘 / 共享碰撞表"]
    S1["子树 B: SceneServer 1\n60Hz 移动 / AOI / 野怪 / 交易距离会话"]
    W1 <-->|同节点零拷贝共享碰撞\n彻底删掉 Replica| S1
  end

  subgraph Z2["Zone 2 节点（ZoneSupervisor :rest_for_one）"]
    direction LR
    W2["子树 A: VoxelRegion.WorldShard 2\n本区体素 / 热液电路 / 装页落盘 / 共享碰撞表"]
    S2["子树 B: SceneServer 2\n60Hz 移动 / AOI / 野怪 / 交易距离会话"]
    W2 <-->|同节点零拷贝共享碰撞\n彻底删掉 Replica| S2
  end

  S1 <-->|跨 Scene 移交 + 邻区 AOI| S2
  W1 <-->|1-region Halo 边界通量| W2
  W1 -.->|仅采集/建造走幂等凭证| Assets
  W2 -.->|仅采集/建造走幂等凭证| Assets
  Assets --> PG[(PostgreSQL\n货币 / 背包 / 市场 / 合约 / 公会\n单库 ACID 真值)]
  W1 --> PG
  W2 --> PG
```

### 2.2 `ZoneSupervisor` 同节点两棵正交子树（为什么同域共置、但进程分离）

- **空间归属统一**：每个地理区域（Zone）在部署上是一个完整自治单元，随地图扩张与人数增长按 Zone 水平加节点；局部热点或异常严格隔离在单 Zone 内。
- **进程与实时性正交**：
  - **子树 A（`VoxelRegion.WorldShard`）**：拥有本片区体素提交、装页写盘、热/液/电路/魔法演化与本区共享原生碰撞表（ETS / Rust `Arc`，**彻底消除 `M-RC3` 每人一份碰撞拷贝并删除整层 `Replica`**）。
  - **子树 B（`SceneServer`）**：拥有本片区 60Hz 移动时钟、`Player` 池、AOI、野怪与面对面交易的距离/在线校验会话。
- **监督策略 `:rest_for_one`（A 在前、B 在后）**：
  - 子树 B 异常重启时，子树 A 的本区体素真值与事务完全不受影响；
  - 子树 A 重启时，自动带动依赖本机共享碰撞表的子树 B 干净重建，不留悬挂引用。
- **放置位置取舍**：
  - 挂在 `scene_server`（去掉 `mix.exs` 中 `voxel_region` 的 `runtime: false`）：部署心智最直觉（“一个 `scene` 节点即一片自治区域”）；
  - 或由薄组合根（如 `world_server` / 独立 `zone_node` app）把两棵子树装配到同节点：`scene_server` 与 `voxel_region` 继续保持零运行期耦合、各自单测极简（沿用现有 `WorldManager` 给浮空岛/动态沙盒配对启 `World + Scene` 的模式）。

### 2.3 场景无关内容是否单独拆 OTP App？（关键澄清与选型）

1. **概念澄清——“对场景无状态（Location-Independent）”，但“对资产强事务（Stateful ACID）”**
   - 背包、货币、订单簿市场、合约、公会、声望、邮件、角色外观/法术表，**不依赖玩家当前站在哪个 `(x, y, z)` 或哪个 `Scene`**，服务进程本身无需绑定 Zone，可水平多实例扩展；
   - 但它们**绝不是无约束的缓存态**——防双花、防刷物品、防并发扣负必须以 **PostgreSQL 行锁（`SELECT ... FOR UPDATE` 按主键升序）+ 唯一 `idempotency_key` + 单库 ACID 事务** 作为唯一权威真值（沿用 [流通与经济系统设计](../economy/2026-11-26-circulation-and-economy-design.md) 已验证成功的复式账本模型）。

2. **哪些归“场景无关域”，哪些必须留在“场景域”？**

| 能力 | 归属域 | 理由 |
| --- | --- | --- |
| 货币账本、材料背包、物品堆叠、装备栏、相态库存、施法者持久账、信标调谐、角色身体存档 | **场景无关域（PG 真值）** | 角色跨区/离线/重连均随人走，与当前坐标无关 |
| 订单簿市场、待领交付箱、多物料合约、公会/声望/阵营、组队、好友/邮件 | **场景无关域** | 全服/大区级社会与流通行为，不依赖实时物理帧 |
| **面对面交易的“握手机制”（6m 距离、活体、未断线、改价重置锁定）** | **场景域（`SceneServer.Trade`）** | 强依赖双方实时坐标与会话状态；双方确认后只吐出不可变结算单给场景无关域执行单库 ACID 交割 |
| 移动物理、碰撞、AOI、投射物/受击、野怪、体素网格、热/液/电路/魔法空间效果、本地雾 | **场景域（`Zone = {Scene, WorldShard}`）** | 强依赖 `(x, y, z)` 与 60Hz/物理空间邻域 |

3. **剥离角色背包的额外架构红利：消灭跨系统交易 Saga**
   - 现状中，货币在 PG（`DataService.Economy`）、材料/物品在 `VoxelRegion.World`，导致 P2P 交易与市场成交必须跑复杂的「PG Escrow → World 幂等收据 → PG 终结/退款 + Reconciler 崩溃恢复」分布式 Saga。
   - 一旦材料/物品背包迁入 PG，**货币扣款 + 物品/材料划转合并为同一 PG 事务的原子 ACID 提交**，P2P 交易、市场撮合与合约交割完全不经过 `VoxelRegion.World`，彻底消除跨系统 Saga 与托管悬空风险；**仅“挖矿入包 / 扣料建造”两类地形交互**保留轻量幂等凭证（按 `operation_id` 保证不重复发料或吞料）。

4. **何时新建独立 OTP App？（遵循 `AGENTS.md §2.2` 极简哲学）**
   - **现状对照**：`data_service` 已承载货币、市场、合约、订单、公会、声望、组队、身体存档等全部场景无关 PG 真值；`world_server` 同时承载「世界路由/会话/移交」与「经济/市场/公会编排」。
   - **阶段 2（先迁资产、不急拆新 App）**：先把角色背包/装备/相态库存真值迁入 `data_service`（与货币同库 ACID），业务入口先收敛在 `world_server` 既有边界内，避免过早多出一个平行 App。
   - **阶段 2.5 / 阶段 3（独立扩缩容或解耦 `world_server` 时拆出新 App）**：将场景无关的角色资产、经济、市集、合约、公会、声望从 `world_server` 整体水平切出为一个独立 OTP App（如 `economy_server` / `player_services`，仅依赖 `mmo_contracts` + `data_service`，**不依赖 `scene_server` 也不依赖 `voxel_region`**）：
     - `world_server` 回归极薄的拓扑/会话/跨区移交协调者；
     - `Gate` 将非空间请求直接路由到该无状态水平扩容节点群，彻底绕开 `Scene` 与 `WorldShard`。

---

## 3. 跨区三大数据契约（真正的工作量边界）

将单全图 `VoxelRegion.World` 拆为多 `WorldShard` 时，OTP 监督树装配本身极轻，核心契约集中在 3 项：

1. **角色资产剥离与地形↔背包幂等凭证**：
   - 将 `material_balances`、`phase_inventory`、`item_balances`、`equipped_items`、`caster_state`、`food_ledger`、`beacon_attunement` 从 `VoxelRegion.World` 迁入 PG（`data_service`）；
   - 采集（`WorldShard` 写地形成功后凭 `op_id` 入账）与建造/施法消耗（预扣/校验后 `WorldShard` 写地形，失败按 `op_id` 幂等退还）走明确的有界补偿契约。
2. **双端多片订阅 `(zone_id, seq)`**：
   - 将现有单调全局 `seq`（`0x76` / `0x77` / `CanonicalBootstrap`）升级为按分片独立递增的 `(zone_id, seq)`；
   - 玩家处于 Zone 接缝 `< 96m` 内时，碰撞窗与订阅可同时覆盖 1–4 个相邻分片，跨界切换无断流。
3. **1-region Halo 边界与异步 L3–L5 远景聚合**：
   - 分片边界维护 1-region 邻片只读镜像，跨界热/流体通量通过异步边界消息传递（地图设计上尽量将分片切线置于山脊/海面/保护带，消解大部分跨界建造与水流）；
   - 单块 L5 粗层跨越 2,048m，横跨多个分片，将 L3–L5 远景从分片同步提交拆出为独立异步聚合服务。

---

## 4. 证据优先依据

| 决策项 | 行业/官方依据 | 与本项目的对应与取舍 |
| --- | --- | --- |
| 场景无关资产单库 ACID + 行锁排序 | Martin Fowler *Analysis Patterns*；PostgreSQL Official Docs (*Explicit Locking*)；EVE Online 账本/市场与星系模拟分离实践 | 将角色背包与货币统一到 PG ACID 事务，消除交易/市场跨 World Saga，同时让非空间服务摆脱 Scene 绑定。 |
| 空间分片 + 1-region Halo 边界 | 分布式科学计算/体素引擎标准 Halo Exchange；PaperMC/Folia 区域化 Tick 隔离；无缝 MMO 区域服务器（WoW / GW2 / Albion） | 同 Zone 内移动与体素共置零拷贝，跨 Zone 仅同步边界通量，避免全服单点并隔离局部峰值故障。 |
| `:rest_for_one` 双子树隔离 | Erlang/OTP `Supervisor` 官方规范（`:rest_for_one` 依赖启动/重启序） | 移动/AOI 子树异常不冲击本区体素真值，体素子树重启自动刷新依赖它的碰撞子树，保持不变量自维护。 |

---

## 5. 分阶段演进路线（渐进落地、零返工）

| 阶段 | 触发条件 | 核心动作 | 收益与代价 |
| --- | --- | --- | --- |
| **阶段 1（当前 `r8`）** | 10–50 人内测验证 | 保持现行架构，按需升级硬件规格与 CDN，聚焦核心玩法 | 零架构风险 |
| **阶段 2（多大陆扩展 + 资产解耦）** | 冲 300–1,000+ 人分散在线 | 1) 将角色背包/装备/相态库存从 `VoxelRegion.World` 迁至 PG（与货币同库 ACID）；<br/>2) 可选将场景无关业务从 `world_server` 拆出独立 OTP App；<br/>3) 复用现有 `WorldRegistry` 做多大陆/群岛独立 Zone（信标/航线联通） | **不动跨界水流、不动 UE 多 `seq`、不拆 L3–L5**，以 ~1/3 代价拿到 80% 横向扩展能力，且直接消灭交易 Saga |
| **阶段 3（无缝大世界真分片 + 热点限流）** | 单一超大无缝大陆破千人或需支撑单点千人同屏 | 1) 落地 `ZoneSupervisor`（`WorldShard` + `Scene` 同节点共享碰撞，砍掉 `Replica`）；<br/>2) 补齐 `(zone_id, seq)` 双端订阅 + 1-region Halo + 异步 L3–L5；<br/>3) 热点广场叠加 AOI 可见上限（60–100）+ 协议量化与分片 | 支撑万人无缝大世界与单点热点，无前期返工 |
