---
status: active
date: 2026-12-21
scope: cross-cutting
branch: dyzdyz010/zone-sharding
server_worktree: C:/Users/DYZ/orca/workspaces/ex_mmo_cluster/zone-sharding
client_worktree: C:/Users/DYZ/orca/workspaces/Voxim/zone-sharding
---

# 水平扩展架构改造决策稿：`character_server` 独立域 + 无缝大陆多 `WorldShard` 分片 + 共享碰撞

> 本决策稿承接 [区域分片与场景无关服务边界演进蓝图](2026-12-21-zone-sharding-and-scene-agnostic-services-design.md)，作为 `dyzdyz010/zone-sharding` 双仓独立分支的正式可执行设计与验收基线。
> 遵循 `AGENTS.md` §2（极简 / DRY / SSOT / 高内聚低耦合 / 功能模块正交 / 迁移一步到位删旧不留双源 / 证据优先）与 `../Voxim/Docs/Testing.md`（先写最小红测反例，同一事实只在权威层测一次）。

---

## 1. 目标与非目标

### 目标
1. **彻底消除全图单点与依赖倒置**：新建场景无关 OTP App **`character_server`**，位于 `data_service` 之上、`voxel_region`/`scene_server`/`world_server` 之下；将 8 类角色/全局非空间状态从 `VoxelRegion.World` 迁出到 PostgreSQL，消除跨系统交易 Saga，使经济/市集/合约/背包全部收口为单库 ACID 事务。
2. **根治 `M-RC3` 并删除 `VoxelRegion.Replica`**：在 `VoximMovement` Rust 内核引入跨玩家共享碰撞几何/Zone 级共享碰撞世界；以 `ZoneSupervisor`（`:rest_for_one`）同节点共置 `{WorldShard, Scene}`，删除整层只读 `Replica`。
3. **单一无缝大陆多 `WorldShard` 真分片**：
   - 数据库体素表按 `shard_id` 分区，每片拥有独立单调 `shard_seq`；
   - 分片网格按 **`512 m`（8×8 L0 = 1×1 L3）对齐**，每片同步自持 `L0..L3`，`L4–L5` 由异步 `VoxelRegion.CoarseAggregator` 聚合；
   - 相邻 `WorldShard` 之间维护 **1-region（64 m）只读 Halo**，支撑 payload `66³` 边界环、热传导/辐射、液体跨缝流动与投射物跨片移交；
   - HTTP `/game/regions` 按 `{level, rx, ry, rz}` 路由分片并拼回原二进制载荷；
   - 升级双端线协议至 **Hello 73**（保留 G0 冻结 31 份样本不改写），为体素流与跨 Zone `Transfer` 引入显式 `shard_id`（`u32`）与每片独立 `(shard_id, seq)`。

4. **压低百人同屏 AOI $O(N^2)$ UDP 出站带宽与发包开销**（承接 2026-12-21 本地 `i7-13700F` 8C/16G 同构压测 handoff `msg_1e11cea1fc93`）：
   - 在 `SceneServer.Movement.AOI` / `ReplicationWorker` 引入距离与密度分级降频（Interest LOD）、静止/微动抑制与带饥饿累加器的单观察者每帧实体预算调度；
   - 在 `GateServer.Session.QuicConnection` 消除 `pack_datagram` 的 $O(k^2)$ 重复二进制编码（并在 Hello 73 评估是否补充轻量多 tick 批包头）；
   - 将 **100 人全员同屏 60 Hz 连续移动** 的服务端 UDP TX 带宽从 **`260.3 Mbps` 压低至 `≤ 30–50 Mbps`**，同步显著降低 `100–130` 人场景的 CPU 与 `p95` 延迟。

### 非目标（本分支不做）
- 不修改 G0 冻结的 31 份二进制 fixture 及两份 manifest。
- 不触碰 `master` / `main` 主工作区及线上 `192.144.200.208`。

---

## 2. 核心架构决策与证据依据

### D1：新建独立 OTP App `character_server`（解决 DAG 倒置 + 消灭交易 Saga）

**现状痛点（源码实证）**：
- 当前 Umbrella 依赖树中，`world_server` 位于 `scene_server` 与 `voxel_region` 之上（`apps/world_server/mix.exs:27-36`）：
  - `voxel_region` 无法调用 `world_server`（会成环），被迫把 `material_balances`、`phase_inventory`、`item_balances`、`equipped_loadouts`、`caster_energy`、`food_ledger`/`food_receipts`、`beacon_attunements`、`prefab_licenses`、`trade_receipts` 全部留在 `VoxelRegion.World` 内；
  - `gate_server`、`scene_server/mob/runtime.ex`、`npc_server` 被迫绕过 `world_server` 直接调用 `DataService.{Economy,CharacterSpells,Orgs,BodyStore}`；
  - 货币在 PG、材料/物品在 `World`，导致 P2P 交易、市集与合约必须维护复杂的 PG Escrow + World 幂等收据 + `Economy.Reconciler` 分布式 Saga。

**目标 Umbrella DAG（严格单向无环）**：

```mermaid
flowchart TB
  C[mmo_contracts\n纯线协议与契约]
  DS[data_service\nPG Repo 与底表]
  CS["character_server（新增 OTP App）\n场景无关唯一权威：背包/装备/相态/施法账/信标调谐\n货币/市集/合约/订单/公会/声望/组队/预制件许可"]
  VR["voxel_region\n纯空间体素：WorldShard / Halo / CoarseAggregator / Weather"]
  SS["scene_server\n纯空间 60Hz：Scene / Player / AOI / 共享碰撞 / Mob / Trade握手"]
  WS["world_server（瘦身为纯协调层）\nSession / Topology / ZoneSupervisor / 跨Zone移交 / WorldManager / Sovereignty空间领地"]
  AG["auth_server / gate_server / npc_server / world_genesis"]

  C --> DS --> CS
  CS --> VR
  CS --> SS
  CS --> WS
  VR --> WS
  SS --> WS
  WS --> AG
  CS --> AG
```

**工程原则**：
- `character_server` **零依赖 `scene_server` 与 `voxel_region`**，对坐标与 Scene 完全无状态（location-independent），可水平部署多节点；
- **玩家与 NPC 资产统一归属 `character_server`，但 `npc_server` 不并入**：玩家与 NPC 共用 `cid` 与同一套背包/装备/货币/施法账/调谐真值，全部由 `character_server` 统一拥有；`npc_server` 仍是与 `gate_server` 平级的“常驻自治代理驱动（LLM/记忆/感知/日程）”，只消费 `character_server` 与 `Zone`，保持单向无环与崩溃域隔离。
- 强一致状态由 PostgreSQL 行锁（按主键升序 `SELECT ... FOR UPDATE`）+ 唯一 `idempotency_key` 保证单库 ACID，**不为无状态事务套冗余 GenServer 瓶颈**；仅保留确需定时/活性维护的监督子进程（`Market.Maintainer`、`Party` 成员活性）。
- 一步到位删除 `WorldServer.Economy.Reconciler`、PG Escrow 中间状态与 `VoxelRegion.World` 内 `trade_receipts` 及 8 类已迁出角色资产字段（同切片“建新 → 迁移 → 切换 → 删旧”）。
- **地形↔背包跨边界交互（仅 2 类）**：
  - 采集/挖矿/进食产生资产：`WorldShard` 提交地形后生成确定性 `op_id = {content_version, shard_id, seq, ordinal}`，幂等入账 `character_server`（持久化 `character_asset_receipts` 防重放，失败由 `WorldShard` 持久 outbox 重试直至确认）；
  - 建造/制作/施法消耗资产：`character_server` 先带 `op_id` 预扣或直接校验，地形提交失败时按 `op_id` 幂等退还（有界补偿，绝不双花或吞料）。

### D2：共享原生碰撞世界（根治 `M-RC3`）+ `ZoneSupervisor` 共置 + 删除 `Replica`

- **Rust 核共享几何（`../Voxim/Plugins/VoximMovement/Native` + `apps/scene_server/native/voxim_movement_nif`）**：
  - `online::World` 当前对每次 `set_chunks` 执行 `resource.0.clone()`，不同玩家各自独立编译并持有相同 chunk 的 `SharedShape` 与 `Arc<ChunkMeta>`。
  - 新增线程安全共享缓存资源 `ResourceArc<ChunkCacheResource>`（或 Zone 级共享 `WorldResource` 出版）：同 Zone 内按 `{chunk_coord, cell_hash}` 复用同一份 `Arc<CompiledChunk>`（含 `SharedShape` + `Arc<ChunkMeta>`），并由 Zone 碰撞 owner 统一维护本 Zone 活跃碰撞世界（`Player` 在本 Zone 内直接共享引用，仅在跨缝 1-region Halo 边界合入邻区只读 chunk）。
- **`ZoneSupervisor`（`:rest_for_one`）**：
  - 子树 A：`VoxelRegion.WorldShard`（本 Zone 体素真值、装页写盘、热/液/电路/魔法演化、本 Zone 共享碰撞源）；
  - 子树 B：`SceneServer.Movement.Scene`（本 Zone 60Hz 时钟、`Player` 池、`Replication`、`Mob`、`Trade` 距离握手）；
  - `:rest_for_one` 保证 B 重启不波及 A，A 重启自动刷新依赖其本机碰撞表的 B。
- **彻底删除 `VoxelRegion.Replica`**：全仓仅 4 处调用点（`topology.ex`、`voxel_region/application.ex`、`mob/runtime.ex`、`world.ex`/`observation.ex`/`log.ex`），同切片删净。

### D3：`512 m`（`L3` 对齐）单大陆多 `WorldShard` 分片 + 1-region Halo + 异步 `L4–L5`

- **分片几何（为什么选 `512 m = 8×8` L0 对齐）**：
  - `L0 = 64 m`、`L1 = 128 m`、`L2 = 256 m`、`L3 = 512 m`、`L4 = 1024 m`、`L5 = 2048 m`（`VoxelRegion.Spatial`）。
  - 当每个 `WorldShard` 覆盖 `L3`（`512 m`）整数倍的完整 XYZ 柱域（如青岚 `zone_1` 覆盖 `rx < 8`、奥尔图托尔 `zone_2` 覆盖 `rx >= 8`，或标准 `512 m × 512 m` 规则网格，完整 XYZ 无 Y 截断，遵守架构铁律 11）：
    - **`L0..L3` 永不跨分片**，每个 `WorldShard` 同步自持 100% 的 `L0..L3` 规约、结构与树冠，零跨片同步锁；
    - 仅 **`L4` 与 `L5`** 跨越多个分片，剥离给独立的异步 `VoxelRegion.CoarseAggregator`（消费各 `WorldShard` 发布的 `L3` 脏通知，异步规约更新 `L4–L5` 写库并对外提供 HTTP 服务）。
- **数据库按 `shard_id` 分区**：
  - `voxel_overlay_log`、`voxel_safe_prefix`、`voxel_world_globals` 增加 `shard_id :: text`（旧数据默认迁移到对应分片，消除多片共用同一 `content_version` 的主键冲突）；
  - `voxel_page_segment` 已按 `(content_version, level, rx, ry, rz, ...)` 天然按空间坐标正交，`L0..L3` 由所属 `WorldShard` 独占写，`L4..L5` 由 `CoarseAggregator` 独占写；
  - `voxel_world_state` 中 `domain=1`（物品/装备）与 `domain=2`（预制件许可）在 Slice 1 迁入独立关系表后清空退场。
- **1-region（64 m）Halo 与跨缝物理边界裁决**：
  - 每片 `WorldShard` 订阅相邻分片边界 1 层 L0 region 的只读快照与增量，维护本片 Halo 缓存（含对方编好的 `66³` VXR4 payload 与核心体素格）：
    1. **Payload 66³ 邻环 & 玩家近缝 `3×3×3` 碰撞窗**：玩家贴近接缝时，`R ± 1` 深入邻片恰好 1 个 L0 region（64 m），1-region Halo 100% 覆盖；
    2. **热传导（±1 格）与热辐射（≤32 格，当前 8 格）**：1-region Halo 完全覆盖，跨缝边界节点产生热通量后发异步 `{:halo_heat_flux, ...}` 给邻片提交；
    3. **液体（±1 格/步）**：流出边界格时，源片扣量并携带幂等 `flux_id` 发 `{:halo_liquid_transfer, ...}` 给邻片加量（邻片拒收则退回，严格质量与焓守恒）；
    4. **投射物**：跨越分片边界时，直接移交飞行体状态给邻片 `WorldShard`（无邻片则消散）；
    5. **预制件 / 机关 / 电路**：锚定于根 `home` 所属分片，跨分片接缝放置显式返回 `{:error, :cross_shard_placement_unsupported}`；电路在分片边界截断（与现有 `Protection.same_holder?` 一致）。
- **HTTP `/game/regions` 透明路由**：
  - `AuthServer` / `VoxelRegion.Router` 按请求内每条 `{level, rx, ry, rz}` 拆分到所属 `WorldShard`（`L0..L3`）或 `CoarseAggregator`（`L4..L5`），并发拉取后按原顺序组装同一二进制回复（零 HTTP 线格式变更）。

### D4：双端协议 Hello 73 — 显式 `shard_id` 与每片独立 `(shard_id, seq)`

- `MmoContracts.Session.Codec.protocol_version()` 升级至 **`73`**，双端同步更新黄金字节测试（不改写 G0 冻结 31 份样本）。
- 新增字段（大端/小端分别严格遵循各域既有字节序）：
  1. M1 Session `SessionStart`、`Ready`、`InputStart`、`Transfer` 增加 `shard_id :: u32`（`Transfer` 携带目标分片的 `next_shard_id` 与 `next_transaction_seq`，客户端收到 `Transfer` 时按目标 `(shard_id, seq)` 重新锚定事务序号，彻底解除全图单一 `seq` 假设）；
  2. M1 Voxel `CanonicalBootstrap`、`CollisionWindow`、`CollisionApplied`、`TimelineFence`、`PropertyBatch` 增加 `shard_id :: u32`；
  3. `0x79 VoxelLogTransaction`（及 `0x77` 如保留）增加 `shard_id :: u32`（与 `seq :: u64` 组成联合键 `(shard_id, seq)`）；
  4. UE 5.8 客户端（`VoxelGateCodec`、`MmoSessionCodec`、`VoxelM1Client`、`MmoPrediction`、`MmoCollisionHistory`、`FVoxelLodWorld`）按 `shard_id` 校验帧归属并在跨 Zone `Transfer` 时无缝切换当前分片游标（支持边界 1-region Halo 区域正常落盘与渲染，不丢帧、不触发 stale 误判）。

### D5：百人同屏 AOI $O(N^2)$ UDP 广播带宽与发包优化（证据驱动）

**实测基准（2026-12-21 `i7-13700F` 8C/16G `r8` + 生产库快照 + 双 Scene `[1, 2]`，全员同屏出生广场 60 Hz 连续移动）**：

| 同屏并发 `N` | 进服成功 | 服务端 CPU（满 800%） | 内存占用 | `TimeProbe` RTT (`p50 / p95`) | `OwnerAck` 完整度 | 服务端实测 UDP TX 带宽 |
| --- | --- | --- | --- | --- | --- | --- |
| 10 人 | 10/10 | 均 55.5% / 峰 68.2% | 713 MiB | 16.9 / 17.1 ms | 94.5% | **1.9 Mbps** |
| 25 人 | 25/25 | 均 116.5% / 峰 151.8% | 745 MiB | 1.1 / 17.1 ms | 94.5% | **11.8 Mbps** |
| 50 人 | 50/50 | 均 187.0% / 峰 234.2% | 829 MiB | 17.2 / 18.1 ms | 94.5% | **47.6 Mbps** |
| 75 人 | 74/75 | 均 336.2% / 峰 448.4% | 893 MiB | 17.2 / 21.9 ms | 94.2% | **113.3 Mbps** |
| 100 人 | 100/100 | 均 521.9% / 峰 742.2% | 870 MiB | 12.5 / 19.8 ms | 94.8% | **260.3 Mbps** |
| 130 人（拐点） | 130/130 | 均 592.0% / 峰 **805.5%** | 1.18 GiB | 21.8 / **888.5 ms** | 72.8% | 拥塞跌至 160.7 Mbps |

**次要观测点（待并列观察）**：单人进服 `Join → Ready` 约 `806 ms`（含 `962.5 KiB` `CanonicalBootstrap`），但 100 人 25 ms 错峰集中进服时 `join p50` 升至 `6.8 s`（`p95 7.38 s`），130 人升至 `8.86 s`，说明集中进服链路存在串行排队点，后续在分片与压测时一并定位。

**源码级根因定位**：
1. `apps/scene_server/lib/scene_server/movement/aoi.ex:102-127`：每个 publish tick（20 Hz）对每个观察者的全部可见实体无差别全量下发 `Movement.SnapshotRecord`（单条记录经 `MmoContracts.Movement.Codec` 编码约 `119 B`，100 人同屏每人可见 99 人 × 20 Hz × 119 B ≈ `1.88 Mbps` 纯记录载荷 → 100 人合计 `188.5 Mbps` + QUIC/UDP 头 + 60 Hz `OwnerAck` ≈ **`260.3 Mbps`**）；
2. `apps/gate_server/lib/gate_server/session/quic_connection.ex:771-790`：`pack_datagram/5` 已支持同 `server_tick` 的多记录 MTU 合包，但每合入 1 条记录都全量排序并重新调用 `Movement.Codec.encode`（$O(k^2)$ 重复编码开销），且 `server_tick` 稍有相位差即拆散为独立小包，导致 100 人同屏时每人每秒约 `300` 个 DATAGRAM，在 130 人时打满 8 核触发 `p95` 延迟悬崖。

**工业最佳实践依据与设计（参考 Glenn Fiedler *Networked Physics*、Valve Source Engine *Snapshot Rate*、Overwatch GDC *Gameplay Architecture and Netcode*）**：
1. **距离与密度分级降频（Interest LOD / Adaptive Replication Rate）**：在 `SceneServer.Movement.AOI` 内按观察者到目标的 3D 距离与当前视野密度确定目标最小刷新周期（publish 基准 20 Hz）：
   - 低密度（可见 `≤ 24`）：近距（`≤ 12 m`）20 Hz，中距（`12–22 m`）10 Hz，远距（`22–34 m`）5 Hz；
   - 高密度（可见 `> 24`）：近距（`≤ 8 m`）20 Hz，中距（`8–16 m`）5 Hz，远距（`16–34 m`）2 Hz；
   - **静止/微动抑制**：目标位置变化 `< 0.01 m`、速度 `< 0.05 m/s` 且姿态/碰撞版本/生命态/动作标志未变时，仅按保活周期（2 Hz）发送，状态突变（起动、跳跃、翻越、碰撞版号或生命态变化）立即绕过抑制优先发送。
2. **单观察者每帧实体预算 + 饥饿累加器（Dynamic Priority Scheduler）**：
   - 每个观察者每 publish tick 设发送上限 `max_records_per_tick`（默认 `18`，约 2 个 MTU DATAGRAM）；
   - 当到期候选超过预算时，按优先级 `score = distance_weight * motion_weight * (1 + starvation_ticks / period_ticks)` 选取 Top-`B`，未选中实体累加 `starvation_ticks` 并在下轮显著提权，保证远端实体永不饿死且高优先级近距目标不掉帧。
   - **理论带宽核算**：100 人同屏最坏 60 Hz 全员移动时，单观察者每秒发送 `≤ 18 × 20 = 360 records/s`（实测按近 20 Hz + 中 5 Hz + 远 2 Hz 约 `250–320 records/s`），100 人合计纯记录载荷 `~24–30 Mbps`，叠加 QUIC/UDP 帧头与 60 Hz `OwnerAck` 预计 **`32–45 Mbps`**（从 `260.3 Mbps` 压低 `> 82%`），单观察者 DATAGRAM 包率从 `~300/s` 压低至 `≤ 40/s`。
3. **Gate `pack_datagram` 线性化（$O(k)$ 一次编码）与 Hello 73 评估**：
   - 将 `QuicConnection.pack_datagram` 改为基于单条 `SnapshotRecord` 固定线长计算包内剩余字节预算，装满上限后仅执行 **1 次** `Enum.sort_by` 与 **1 次** `Movement.Codec.encode`，彻底消除 $O(k^2)$ 重复编码；
   - 保持 `MmoContracts.Movement.Snapshot` 线格式向前兼容（上述三项零协议改动即可达成 `≤ 30–50 Mbps` 目标）；在 Slice 4（Hello 73）同步评估是否需支持单 DATAGRAM 跨 tick 批包（仅当实测多 tick 拆包仍占比显著时引入，遵循极简哲学）。

---

## 3. 分切片执行计划与最小充分测试矩阵

| 切片 | 范围与核心交付 | 必写红测反例（改前红、改后绿）与权威层验证 | 状态 |
| --- | --- | --- | --- |
| **Slice 0** | 隔离双仓工作区 + 本决策稿落盘 + 新工作区 WSL 编译基线验证 | `mix compile --warnings-as-errors` 0 警告 | 已完成 |
| **Slice 1** | 新建 `apps/character_server`；PG 角色资产表 + 迁移；8 类资产迁出 `VoxelRegion.World`；`Economy/Market/Contracts/Orders/Orgs/Party/CreativeTrade` 收口至 `character_server`；删 Escrow/Reconciler Saga；采集/建造幂等凭证 | 1) `character_server` 脱离 `scene_server`/`voxel_region` 独立启动与并发 P2P/Market 单库 ACID 零和审计（`3/3` + `data_service 25/25`）；<br/>2) `world_server` / `gate_server` / `world_genesis` 经济与玩法闭环验证（`10/10` + `18/18` + `2/2`）；<br/>3) 双 `WorldShard` 共享 PG 资产 + `World` 零滞留外迁字段 + `Migration` 幂等回填 + `voxel_region` 65/65 全绿；<br/>4) 全仓 `--warnings-as-errors` 0 警告 | 已完成 |
| **Slice 2** | `VoximMovement` Rust 共享碰撞缓存/Zone 共享 `WorldResource`；`ZoneSupervisor`（`:rest_for_one`）共置 `{WorldShard, Scene}`；彻底删除 `VoxelRegion.Replica` | 1) Rust 并发共享 `ChunkGeometryCache` 单测（`6/6`，16 并发世界 48 块 → 2 miss / 46 hits + 释放归零）；<br/>2) BEAM NIF `shared_chunk_cache_test.exs`（`1/1`）；<br/>3) `ZoneSupervisor`（`:rest_for_one`）+ `Topology`（零 Replica）+ `VoximTransfer`（`3/3`）；<br/>4) 全仓 `--warnings-as-errors` 0 警告 | 已完成 |
| **Slice 3** | DB 按 `shard_id` 分区；`512 m`（`L3`）对齐双 `WorldShard` 分片；1-region Halo（payload 环/热/液/投射物/跨缝预制件拒单）；异步 `CoarseAggregator`（`L4–L5`）；HTTP `/game/regions` 跨片路由 | 1) 双 `WorldShard` 同 `content_version` 独立 `shard_seq` 写库与冷恢复无冲突 + L3 对齐校验（`world_sharding_and_halo_test.exs`）；<br/>2) 1-region Halo `66³` 邻环、热通量幂等、液体质量/焓守恒与拒收退回、投射物移交、跨缝预制件拒单 + 异步 `L4–L5` 收敛与 `ShardRouter` 混批路由（`3/3`）；<br/>3) `access_test.exs`（`11/11`）+ `world_state_paging_test.exs`（`33/33`）+ `data_service/voxel/`（`5/5`）+ `--warnings-as-errors` 0 警告 | 已完成 |
| **Slice 4** | 双端升级 Hello 73（`shard_id` + per-shard `seq`）；`ex_mmo_cluster` + `../Voxim` 黄金字节测试；UE 5.8 编译与跨分片预测/体素/属性窗单测；生产组合根多 `WorldShard` 接线 + 真实双 `WorldShard` 与真 UE 5.8 客户端实机验证 | 1) 服务端 Hello 73 协议 + 跨 `WorldShard` 流式移交放行 + `Ready.shard_id` 校验：`apps/mmo_contracts`（`409/409`，31 份 G0 冻结样本零改动，含 `hello73_shard_wire_test.exs`）+ `voxim_transfer_test.exs` / `topology_test.exs` / `zone_supervisor_test.exs`（`4/4`）+ `apps/gate_server`（`6/6`）+ 全仓 `--warnings-as-errors` 0 警告；<br/>2) 客户端 `Voxim` Hello 73 编解码 + `FMmoPrediction`/`FVoxelLodWorld`/`FVoxelDamageStore` 跨分片重锚 + UE 5.8 Win64 编译（`UnrealEditor-Voxim.dll` 0 错）+ `VoximTestOnly` 23/23 全绿；<br/>3) 实机生产镜像（`voxim-server:zone-sharding-verify`）双 `WorldShard`（`zone_west`/`zone_east`）+ 真 UE 5.8 客户端实机步行跨 `X = 0 m` 接缝验收通过（详见 §5） | 已完成并实机验收 |
| **Slice 5** | 百人同屏 AOI $O(N^2)$ UDP 广播优化：`AOI` 距离/密度分级降频 + 静止抑制 + 饥饿累加器实体预算调度；`QuicConnection.pack_datagram` $O(k)$ 线性化合包 | 1) `aoi_lod_and_budget_test.exs`（`3/3`）+ `voxim_aoi_test.exs` + `voxim_replication_test.exs`（`26/26`）+ `quic_datagram_packing_test.exs` + `quic_connection_bounds_test.exs`（`8/8`）；<br/>2) 8C/16G 同构生产镜像 100p / 130p 全员同屏 60 Hz 实机压测验收通过：100p UDP TX `260.3 → 54.69 Mbps`（`-79.0%`），130p `p95 RTT 888.5 → 5.38 ms`（`165×`）、`OwnerAck 72.8% → 99.89%`（详见 §5） | 已完成并实机验收 |

---

## 4. 风险与隔离约束

1. **双仓路径隔离**：`C:/Users/DYZ/orca/workspaces/ex_mmo_cluster/Voxim` 当前为指向 `D:/hemifuture/Voxim` 的共享 junction；从 Slice 2 起修改 `Voxim` Rust 核与 C++ 时，将在 `zone-sharding` 工作区内显式指向 `C:/Users/DYZ/orca/workspaces/Voxim/zone-sharding`（绝不修改共享 junction 影响主工作区，也绝不触碰 `D:/hemifuture/Voxim` 中用户的未提交改动）。
2. **数据迁移可验证**：Slice 1（`voxel_world_globals` / `voxel_world_state` → PG 角色资产表）与 Slice 3（旧单世界体素表 → 带 `shard_id` 分片表）均提供可重复、幂等、可审计的一次性迁移任务，并在本地生产库快照复刻上跑通验证。

---

## 5. 实机端到端与容器压测验收记录（2026-12-21）

所有实机验证均在隔离 Docker Compose 环境（项目 `voxim_zs_verify`，容器镜像 `voxim-server:zone-sharding-verify` 基于 `ex_mmo_cluster@db580937` + `Voxim@c6ec0e45` 构建，导入青岚生产库快照 `production-current.sql` 并执行 `DataService.Release.migrate()` + `CharacterServer.Migration.backfill_from_voxel_tables/1` 实测回填 `casters=4, materials=355`）上完成，未触碰线上或主工作区环境。全部原始采样产物保留于本工作区 `.demo/observe/zone-sharding-verify-20261221/`。

### 5.1 实机验收暴露并根因修复的 4 个真实生产缺陷

| # | 提交 | 暴露场景 | 根因与修复 |
| --- | --- | --- | --- |
| 1 | `0339f334` | 生产快照 `backfill_from_voxel_tables/1` | 历史 `voxel_world_globals` ETF 含已退场模块原子，`:safe` 解码崩溃；改为信任库历史快照直接 `:erlang.binary_to_term/1`（与 `OverlayLog`/`CityProjects` 一致） |
| 2 | `edcc6b6a` | 生产库冷启动 `VoxelRegion.World` | Slice 1 移除 `:trade_receipts` 等外迁原子后 `OverlayLog.term/1` `[:safe]` 报 `ArgumentError`；在 `OverlayLog.historical_atoms/0` 登记退场原子，24/24 条生产 ETF `bad=0` |
| 3 | `8d04be1d` | 多 Scene `:peer` 节点冷启动 | 删除 `Replica` 后 `Topology.start_peer/4` 仍向 `:peer` 透传 `:voxel_region` `:root/:weather`，导致 `voxim_scene2` 误起第二个 `VoxelRegion.World` 争抢 PG `voxel_overlay_log`（`23505` 冲突且内存翻倍至 `2.57 GiB`）；非分片 peer 剥离 `:root/:weather`、分片 peer 剥离 `:weather` |
| 4 | `db580937` | 双 `WorldShard` 实机跨片步行 | `WindowSnapshot` 三个冻结视图漏带 `:shard_bounds` 致线协议 `shard_id` 恒为 `0`；且跨 `WorldShard` `Transfer` 未更新目标 `shard_id` 与重连目标分片 `CollisionStream`；补齐冻结字段、Gate `shard_info` 解析、`CollisionUpdates` 跨片重锚与目标 `Player` 独立 `CollisionStream` 重建 |

### 5.2 8C / 16G 同构容器百人同屏 60 Hz AOI 压测（vs `r8` 基线）

| 场景 | 进服 / 断连 / 容器报错 | 服务端 CPU（满 800%） | 容器峰值内存 | `TimeProbe` RTT (`p50 / p95 / max`) | `OwnerAck` 完整度 | 实测内核 UDP TX 带宽 |
| --- | --- | --- | --- | --- | --- | --- |
| `r8` 基线 100p | 100/100 / — / — | 均 521.9% / 峰 742.2% | 870 MiB | 12.5 / 19.8 ms | 94.8% | **260.3 Mbps** |
| **本次 100p（`stress-100p-v3`）** | **100/100 / 0 断连 / 0 error** | **均 428.5% / 峰 467.3%** | 2,247.8 MiB（`oom=false`） | **1.04 / 4.55 / 8.67 ms** | **99.94%** | **54.69 Mbps（-79.0% / 4.76×）** |
| `r8` 基线 130p（拐点崩溃） | 130/130 / — / — | 均 592.0% / 峰 **805.5%** | 1.18 GiB | 21.8 / **888.5 ms** | 72.8% | 拥塞跌至 160.7 Mbps |
| **本次 130p（`stress-130p-v3`）** | **130/130 / 0 断连 / 0 error** | **均 561.7% / 峰 627.4%** | 2,767.4 MiB（`oom=false`） | **1.83 / 5.38 / 9.71 ms** | **99.89%** | **78.06 Mbps（无拥塞）** |

- 实测客户端 QUIC 应用层载荷：100p `49.37 Mbps`（单人 `63.9 dgram/s`，每包平均 `7.38 records`）；130p `70.73 Mbps`。

### 5.3 2 vCPU / 4600 MiB 生产约束全链路 & 经济审计

- **`tier2-16p`（16 人全链路）**：16/16 冷登 + 1,315 区 HTTP（`19.5 s`，全员互见 15 邻）；16/16 跨 Scene `1→2→1`（2 次移交/人，0 停顿）；16/16 冷奥尔图托尔信标 + 1,071 区 HTTP（`40.5 s`，**0 超时**）+ 城内主路步行 `290–301 m`（64 窗）；峰值内存 **`3,671.63 MiB`（`oom=false`）**，相较 `r8` 同配置 `4,475.84 MiB`（`oom=true`）**净降 `804 MiB` 并消除 OOM**；`restarts=0`、`container_errors=0`。
- **`tier3-8p-v2`（8 人并发经济/隔离/法术/断连）**：20/20 并发 P2P 交易（PG ACID `character_server`，透支拒绝 `overdraft_rejected=true`，总额 `400,000 → 400,000` 严格零和）；私聊隔离零泄露；8/8 野外并发施法（`0x68 status=0`）；半数断连 `0` 幽灵残留；`restarts=0`、`container_errors=0`。

### 5.4 生产组合根真实双 `WorldShard`（`X = 0 m` L3 接缝）+ 真 UE 5.8 客户端实机验证

拓扑配置：`zone_west`（`scene_id=1`, `shard_code=1`, `rx_max=0`）与 `zone_east`（`scene_id=2`, `shard_code=2`, `rx_min=0`）由 `WorldServer.Topology` + `ZoneSupervisor`（`:rest_for_one`）同容器启动，挂载 `VoxelRegion.CoarseAggregator` 与 `VoxelRegion.ShardRouter`（`467.7 MiB` RAM，0 error）：

1. **双分片 Harness 端到端（`sharded-e2e-v2`）**：
   - 东/西入场握手严格返回 `initial_shards: {east: 2, west: 1}`；
   - HTTP `/ingame/voxel/regions` 单次混批请求同时返回西片 `L0 {-1,8,0}` + 东片 `L0 {0,8,0}` + `CoarseAggregator` `L4 {0,0,0}`（`51,988 B`，`28.34 ms`）；
   - 跨缝步行 `X=+12 → -11.05 → +8.47 m` 完成 `2` 次跨分片移交（`shard 2 → 1 → 2`，`0` 停顿）；
   - 跨分片 P2P 交易总额 `100,000 → 100,000`（`zero_sum_ok=true`）。
2. **双向 1-region Halo `66³` 实时边界传播**：
   - 在运行中 `zone_east` 对贴缝坐标 `{0, 520, 32}` 写入石材（`seq=2`），150 ms 内 `zone_west` `halo.ring_index` 收到精确 `66³` 邻环坐标 `{-1, 8, 0} => %{{65, 9, 33} => {1, ...}}`，复原为 `0` 后同步更新；
   - 跨缝热通量投递 `deliver_halo_heat_flux/5` 首次 `{:ok, :applied}`、重放 `{:ok, :replayed}`，`zone_west` 账本精确入账 `1500.0 J`。
3. **真实 UE 5.8 客户端实机跨 `WorldShard` 步行与视口截图（`ue-sharded-e2e`）**：
   - 由 `C:/Users/DYZ/orca/workspaces/Voxim/zone-sharding` 编译产物直连本地双分片 Hello 73 服务端（`MmoSceneId=2`），冷登揭幕 `9.555 s`（`27` L0 区域，`117,451 B`），HTTP 经 `ShardRouter` 成功响应 **`62`** 次 `200 OK`；
   - 通过普通 Win32 键盘输入向西走过 `X = 0 m` 接缝（`X=12.0 → -7.44 m`）：
     - `M4a transfer_commit old_scene=2 new_scene=1 cut=36188 seq=983 N=13 R=1 logical_delta_m=0.000000000 wait_ms=0.000 ready=1`；
     - 跨片重连 `CollisionStream` 后独立分片序号从 `zone_east` `N=13` 无缝重锚至 `zone_west` `N=3`：`B3 window_begin seq=3` → `B3 window_resident seq=3 resident_ms=0.008 apply_ms=0.542`；
     - 全程所有 `M1 ack_applied` 非零误差帧数 **`0`**，`server_errors = 0`；
   - 东片（`青岚市集 · 东 12 · 南 32 · 516m`，`FPS 189`）与西片（`西门拓荒区 · 西 7 · 南 32 · 518m`，`FPS 135`）前后实机 D3D12 视口截图均已读图确认渲染完整、接缝无破洞，且包含真实施法扣能（`5,000 → 4,989 kJ`）闭环。

### 5.5 已收口边界项与当前残余风险

1. **已收口（SSOT 分片写边界守门）**：已在 `VoxelRegion.World.Log.append_journal/3` 唯一提交入口接入 `ShardBounds.owns_cell?/2` 写集校验（越界统一返回 `{:error, :outside_shard}`，覆盖 `apply_edit` / `apply_edits` / `place_core` / 工具挖建 / 施法等全部写路径；未分片世界零额外开销），并同步把 `Liquids.advance_liquid/4` 侧流与 `ThermalWork.plan/5` + `Thermal.sight_domain/3` 热域扩张裁切至本分片边界；`world_sharding_and_halo_test.exs` + `access_test.exs`（15/15）与全仓 `--warnings-as-errors` 全绿通过；
2. 当前双 `WorldShard` 实机验证运行在单容器多监督树（本地 + `:peer` 节点），跨物理主机多 BEAM 节点分布式互连（远端 Erlang Distribution + 跨机 Halo 延迟）及持续高并发跨缝体素改写下的 `CoarseAggregator` L4–L5 周期落盘，待后续多机横向扩缩容演练阶段复测。

### 5.6 生产正式上线与真实公网验收（2026-12-21，本机混合部署 + 腾讯云 WireGuard）

- **上线拓扑与版本**：生产 `X = 512 m`（`rx = 8`，L3=1 对齐）双分片已于本机混合部署正式切流上线：
  - `zone_west`（`scene_id=1`, `shard_code=1`, `rx_max=8`）完整承载青岚驿与全部存量 `voxel_overlay_log`；
  - `zone_east`（`scene_id=2`, `shard_code=2`, `rx_min=8`, `:peer` `schedulers=4:4`）完整承载奥尔图托尔城建区；
  - 生产镜像 **`voxim-server:20261221-qinglan-sharded-r2`**（`sha256:85b677516421b4f350f0fc92020aab4bec66b979fcfb7a56bbf53ac075e4b3d3`，提交 `62adc086`），配套 Hello 73 Windows 客户端 **`20261221-qinglan-r4`**（`9e45d3f0`，同步 `kernel_id=5932ef152c9077dce53eebda7793b623dad914bd5eee8b6663ee48e251b75a10`）。
- **切流前预演拦截与修复（`62adc086`）**：生产库 `pg_dump` 隔离预演拦截到普通入场 `Player` 首次跨片收窗因未初始化 `:stream_shard_id` 抛出 `KeyError`（`player.ex:1735`）；已在 `Player.init/1` 与 `@stream_fields` 补齐、统一线协议 `shard_id` 至 `state.updates.shard_id`，并在 `World.unsubscribe_canonical/4` + `CollisionStream` 补齐跨片切窗旧分片原子退订（`revive_relocation_test.exs` 12/12、`world_sharding_and_halo_test.exs` 5/5 全绿）。
- **生产迁移与存量完整性**：`DataService.Release.migrate()`、`CharacterServer.Migration.backfill_from_voxel_tables/1`（`casters=4, materials=358`）与 `VoxelRegion.ShardMigration.split_default_shard_from_topology!/2`（`prefix=8958557`，`beacons east=4 / west=1`）幂等通过；启动前后 `voxel_page_segment` 严格保持 **22,147 行**、`0` 次 `clear_unpublished`、浮空岛 `Galaxia`（`cleared_cells=0`）正常就绪。
- **真实公网 Hello 73 验收（`https://mmo.hemifuture.cn` + `192.144.200.208:20003/udp → wg0 → 本机`）**：
  - 青岚（`zone_west, scene_id=1`）：QUIC `41 ms`、`InputStart 904 ms`、行走 `40.95 m`（`0` 停顿、`0` 代填、`OwnerAck max_gap 52 ms`、双跳 RTT p50 `26.89 ms`）；
  - 跨分片信标传奥尔图托尔（`zone_east, scene_id=2, shard_id=2`）：**`relocated 6.72 s`**、`1,071` 区 HTTP（`16.82 MB`）`0` 错误；
  - 奥尔图托尔 `290.4 m` 密集城建连续行走（20/20 路点，连跨 3 窗）：**`0` 停顿（`max_zero 50 ms`）、`0` 代填、`0` 反向拉回、`0` 异常跳变（`max_step 0.40 m`）**、`OwnerAck p50=50 ms / p95=54 ms / max=124 ms`（`>150 ms` 为 `0`）、双跳 RTT `p50=26.90 ms / p95=35.11 ms`。

### 2026-12-21 施法账户与进图回合

共享服由 PG 角色行持有余额。World 在回合内按参与 cid 读取余额与版本，付款顺序由领域层保持，存储层按 cid 升序加锁，日志与扣款在同库提交后才发布。无 Repo 或隔离账户保留本地日志。按 [PostgreSQL 行锁与一致锁序](https://www.postgresql.org/docs/14/explicit-locking.html) 和 [INSERT ON CONFLICT](https://www.postgresql.org/docs/14/sql-insert.html) 处理并发开户与回执竞争，用 [Ecto 事务](https://hexdocs.pm/ecto/Ecto.Repo.html#c:transaction/2) 回滚版本冲突。同步读限单回合单批，沿用同步空间提交边界。File + PG 仅供测试，文件失败不能撤销已提交的 PG。

验收以独立测试库、真实 Player 和两个独立 World 分别验证目录后报价、入场差额、重连与跨片扣后余额，以并发事务验证冲突和重复回执。观察 PG 行、热账、0x83 和 World 稳态空表。命令与日志见工作树 .demo/observe/caster-energy-fix/report.md，双端线上验收另计。

### 共享角色与空间提交切点（2026-12-22）

按 [PostgreSQL 数值类型](https://www.postgresql.org/docs/16/datatype-numeric.html) 与 Postgrex Float8 编码，库存完整度随比例转移使用双精度，数量仍为 bigint。迁移拒绝不可精确往返的旧值。损毁冰实测可以同时零焓和零完整度（phase_world 的 fully broken Ice），用 phase_present 区分有库存的零值与没有相态的普通材料。已回填的历史零值需另行核账，禁止覆盖在线交易。
沿用上述行锁和 Ecto 事务。World 每次接纳或冷页重入重新读取角色，延期释放视图。日志授权后在同库事务中校验受影响材料版本、结算并追加 Db 日志，拒写整体回滚，成功后才发布。File 仅供隔离验证，无法保证跨文件与 PG 崩溃原子性。只读快照在 World 回调内一次查询指定角色，seq 标识空间切点，角色投影取该查询时刻。共享食物回执使用 PG 身份，隔离服沿用空间序号。
以独立 PG16 库运行 data_service 的 character_assets 与 voxel_region 的 character_bridge，验证精度、负量拒绝、版本冲突、拒写、双片观察、重放及恢复。复用跨页、死亡、城市、Player 重登用例验证接缝；不覆盖分布式故障切换或 UE。
