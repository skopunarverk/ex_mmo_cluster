---
status: active
subsystem: cross-cutting
created: 2026-12-14
owner: ex_mmo_cluster
doc_type: architecture-decision
---

# 统一服务入口架构决策稿（人与物理实体双载体触发 · 市集与冒险者公会闭环）

> **分类**：跨仓库全局系统架构设计（`ex_mmo_cluster` + 同级 `../Voxim`）。
> **状态**　记录 Hello 69 帧 56..61 的服务端实现与验证范围。客户端行为为对接目标，本轮未执行 UE、真实 QUIC 或跨场景实机验证。
> **遵循基准**：
> - [`AGENTS.md`](../../../AGENTS.md)（系统正交、唯一事实源、信任边界一次校验、自然数据流、最小充分测试、中文注释）
> - [`../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)（测试设计与验收唯一正文）
> - [`../economy/2026-11-26-circulation-and-economy-design.md`](../economy/2026-11-26-circulation-and-economy-design.md)（复式零和账本与区域订单簿市场）
> - [`2026-12-14-world-genesis-and-launch-data-design.md`](./2026-12-14-world-genesis-and-launch-data-design.md)（World Genesis 创世包与公共行会）

---

## 1. 目标与核心问题

初始设计要解决以下三个结构性问题：
1. **市集无实体锚点与单枢纽硬编码**：原客户端通过写死单个默认坐标 `DefaultMarketHubCanonicalPos = (16, 517, 32)` 触发青岚市集，玩家对着空气按 `F`，且无法发现云海交易所 `galaxia_exchange` 等其他枢纽。
2. **NPC 与物理设施交互路径割裂**：功能服务缺少统一抽象，若分别为市集、冒险者委托板、未来城建/银行各自硬编码发现逻辑与距离校验，会产生多套平行系统。
3. **冒险者公会委托板未接入真实联机闭环**：客户端 `UVoximAdventurerGuildPanel` 控件与服务端 `DataService.Orders` / `WorldServer.Orders` 已有基础，初始设计需补齐线协议、服务入口与实机绑定。

### 核心架构原则：载体（Carrier）与服务（Service）正交分离

```mermaid
flowchart LR
  subgraph Carriers["载体层（谁提供入口）"]
    Anchor["物理实体 / 预制件<br/>VoxelRegion.World.ServiceAnchors"]
    Npc["功能 NPC<br/>在线角色权威坐标 + 业务绑定"]
  end

  subgraph SSOT["统一服务契约（Hello 69）"]
    Endpoint["ServiceEndpoint<br/>endpoint_id · carrier_kind · service_kind<br/>target_id · label · reach_m"]
  end

  subgraph Client["客户端统一路由"]
    Nearby["附近列表 [F]（选项 A 去重）"]
    Conv["NPC 对话窗快捷服务按钮"]
    Market["WBP_MarketPanel (hub_id)"]
    Guild["UVoximAdventurerGuildPanel (order)"]
  end

  subgraph Server["服务端唯一信任边界"]
    Dir["WorldServer.ServiceDirectory<br/>同 Scene + 至少一个存活载体在 reach_m 内"]
  end

  Anchor --> Endpoint
  Npc --> Endpoint
  Endpoint --> Nearby & Conv
  Nearby & Conv --> Market & Guild
  Market & Guild -.->|带 target_id 发意图| Dir
```

---

## 2. 业界依据与取舍（证据优先）

| 决策点 | 采用方案 | 业界依据 | 本项目对应与取舍 |
| --- | --- | --- | --- |
| 交易能否抽象为物理实体 | 异步订单簿市场与委托板均可由物理实体承载（行情柜台 / 委托公告板），同时允许功能 NPC 绑定同一服务 | **FFXIV**（Market Board 市场布告板）、**Albion Online**（Marketplace Stall 商行柜台）、**Minecraft 沙盒商业体系** | 物理设施保证 24 小时不走丢且适配玩家/公会自建商业区（E4c）；主城仍可站市集官/执事 NPC 增强世界观与人格交互。 |
| 统一交互抽象 | 服务端下发独立 `ServiceDirectory` 帧承载物理锚点与 NPC 绑定，不修改 `EntityEnter` 既有布局 | 组件/能力驱动交互架构（Entity-Component Interaction）；本仓 `AGENTS.md §2.1` 系统正交 | 零破坏 G0 冻结样本及既有 M1/Factions `EntityEnter` 黄金字节；物理锚点完全复刻 `Beacons` 的核心格存活与 Prefab 子树驻留，服务端按距离裁决。 |
| 人与物共存的 `[F]` 展示（选项 A） | 物理设施在 `[F]` 直接显示主功能入口；同处若存在该物理设施，旁边的服务 NPC 在 `[F]` 仅显示「交谈」（对话窗内提供直达服务按钮）；若附近**无同服务物理设施**，则服务 NPC 直接在 `[F]` 显示该服务主入口 | 减少高频交互噪音与重复行，保留“点柜台直达、点人能聊也能办业务”的直觉 | 列表不刷屏，且无论是纯物理设施、纯功能 NPC 还是“柜台+掌柜”组合都能自然触发。 |

---

## 3. 线协议增量（Hello 68 → Hello 69）

2026-12-16 合并裁定以 `80d3e96c` 为基线。Hello 68 装备与消耗品保留 `51..55`。服务入口与热电偶共用 Hello 69，Gate 仅接收 `56/58/60` 三种服务请求，`57/59/61` 为服务端下行。旧版服务草案的编号已废弃，第 7 节以后的历史记录沿用实测时的版本与路径。

本设计覆盖控制流 `56..61`，本轮修复保留字段顺序和类型，不改 G0 的 31 个冻结样本：

- `56` `Session.ServiceDirectoryQuery`（上行）：`identity, request_id: u64`
- `57` `Session.ServiceDirectory`（下行）：`identity, request_id: u64, endpoints: [ServiceEndpointEntry]`（上限 64）
  - `ServiceEndpointEntry`：`endpoint_id: utf8`, `carrier_kind: u8`（`1=physical_anchor`, `2=npc_entity`）, `service_kind: u8`（`1=market`, `2=adventurer_guild`）, `target_id: utf8`, `label: utf8`, `reach_m: f64`, `carrier_entity_id: u64`, `core_x: i64`, `core_y: i64`, `core_z: i64`
- `58` `Session.OrderBoardQuery`（上行）：`identity, request_id: u64, target_id: utf8`
- `59` `Session.OrderBoardView`（下行）：`identity, request_id: u64, order_id: u64, order_name: utf8, character_name: utf8, political_chain: utf8, registered: u8, rank: u8, reputation: i32, suspended: u8, in_enclave: u8, enclave_name: utf8, commissions: [OrderCommissionEntry]`（上限 32）
  - `OrderCommissionEntry`：`commission_key: utf8`, `title: utf8`, `region_name: utf8`, `issuer_name: utf8`, `description: utf8`, `min_rank: u8`, `gross_bounty: u64`, `service_fee_bps: u16`, `reputation_reward: i32`, `party_shared_rep: u8`, `accepted: u8`, `ready_to_turn_in: u8`, `objectives_text: utf8`
- `60` `Session.OrderBoardAction`（上行）：`identity, request_id: u64, target_id: utf8, action: u8`（`1=register`, `2=promote`, `3=accept_commission`, `4=turn_in_commission`）, `commission_key: utf8`
- `61` `Session.OrderBoardResult`（下行）：`identity, request_id: u64, ok: u8, reason: utf8, rank: u8, reputation: i32, payout: u64, balance: u64`

---

## 4. 模块所有权与边界

1. **`MmoContracts.Services`**：`carrier_kind` / `service_kind` / `order_action` 唯一枚举与校验 SSOT。
2. **`VoxelRegion.World.ServiceAnchors`**：复刻 `Beacons` 契约，将物理服务锚点持久化至 `OverlayLog` / `World.Pages` / `CoarseRebuild`，核心格为实心才有效，被挖毁为空气即自动失效。
3. **`WorldServer.ServiceDirectory`**：汇总当前 Scene 内的存活物理锚点 + 绑定服务的在线 NPC（支持 `genesis.json` 声明的 `world_features.service_anchors` 与 `residents[].services` 绑定），提供唯一 `list_for_scene/2` 与 `check_proximity/5`；`WorldServer.Economy.HubPolicy` 与 `WorldServer.Orders` 共享此信任边界。
4. **`WorldServer.Orders`**：扩展委托板查询与动作编排（注册行会、晋升职阶、接取/交付冒险者委托并经 `DataService.OrderCommissions.complete/6` 完成零和赏金与声望结算）。
5. **客户端设计目标，以下不作为本轮实测结论**。**客户端 `Voxim`**：
   - `MmoSessionCodec` / `VoxelM1Client` 解码 `56..61` 并维护 `ServiceEndpoints` 与 `OrderBoard` 只读投影；
   - `VoxelNearbyInteraction.cpp` 按选项 A 统一扫描物理服务锚点与功能 NPC；
   - `VoximNpcConversationWidget.cpp` 自动将带服务绑定 NPC 的快捷服务键切换为直达对应服务面板；
   - `VoxelProductionInteraction.cpp` 提供统一 `OpenService(kind, target_id)` 路由，接入 `UVoximAdventurerGuildPanel` 生命周期与 `Voxel.Service.*` / `Voxel.Order.*` CLI 观测面。

---

## 5. 服务端审查修复与验证计划

沿用 PostgreSQL [行锁](https://www.postgresql.org/docs/current/explicit-locking.html) 与 [唯一键冲突处理](https://www.postgresql.org/docs/current/sql-insert.html)，对应仓内 DataService.Orders.promote、Economy.post_in_tx 和 Reputation.adjust_in_tx 源码。按角色、行会、委托串行化交付，小队成员按角色 ID 升序锁定，赏金、声望、完成记录一起提交。零赏金仍有完成记录。仅保存接取与完成两态，默认任务接取即可回报，不核验探索轨迹。按 World.Closure.beacon_seeds 和 Residency.required 复用分页依赖，保护区归属由 Protection.holder 判定。在线读取失败必须可见，只有无载体上下文的离线路径使用静态位置。

WSL 测试构建，日志写入 .demo/observe/hello68。协议层手写 56..61 样本。World 用独占临时目录编辑、压缩、退页、重启检查目录。创世预检覆盖无效目标、重复和超限，Gate 替身测试校验派发及失败响应。MmoTest.Database 建临时库并迁移，通过真实注册、接取、交付、进程退出后重查和晋升验证账本与进度，另跑创世启动检查居民绑定。范围不含 UE、真实 QUIC 移交或实机地图验收。

## 6. 实现与证据边界

- 创世包将周衡、林疏、沈澜三名执事同时登记为居民，按实际角色 ID 绑定。根据 `NpcServer.Registry.brain/2` 和 `Brain.Patrol.init/1`，使用柜台附近相距一米的两点巡逻，不要求模型密钥。此大脑不回复对话。两名旧工匠未绑定服务，未验证其启动。包内没有预置物理柜台。
- Scene 只返回活跃且存活的 NPC。Gate 查询目录只取场景与世界，六类业务请求另取玩家权威位置。跨 Scene 的 Ready 提交后按新身份排队请求目录。目录帧没有错误字段，读取失败时记录 `services.directory_failed` 和原因，不发送成功帧，连接退避重查。只有查询成功且确实无服务的场景才发送空目录。业务请求沿原结果帧拒绝。无场景、世界及注入载体的离线市场调用保留静态坐标。
- 委托板必须先接取。原有内部直接结算入口在同一事务中建立进度。默认前三单累计声望 120、280、620，可依次晋升铁阶、铜阶。在线队员由 Party 和 Session 推导，资格在事务内按成员状态裁决。既有 `Reputation.adjust_in_tx/6` 复用原流水机制。升级前完成记录的回填与异常中止条件见第 8 节。
- 观察面包括 `services.directory`、`service_position_failed`、`service_read_failed`、`orders.action`、`order_commission_settled`、`World.maintain_residency/1` 的 `reasons.service_anchors` 与 `Economy.audit_zero_sum/0`。冷恢复验证 World 检查点和委托请求进程退出，不涵盖数据库进程崩溃或完整集群重启。

## 7. 首审 WSL 历史记录（2026-12-14 工作区）

根目录 `MIX_ENV=test mix compile --warnings-as-errors` 两次退出 0，最终复查无警告。下列套件合计 394 项通过。运行中其他工作区改动曾触发 Mob 编译警告，最终根级复查见 `.demo/observe/hello68/compile-recheck.log`。同目录保留各套件日志、改前失败记录及 `files.txt`。数据库测试使用 WSL PostgreSQL 14.25 临时实例，`MmoTest.Database` 按 VM 独立建库、迁移和删库。测试后停止实例并清理其目录。以下在仓库根目录执行，PG 命令假定已将 PostgreSQL 14 的 bin 加入 PATH。

```bash
export PATH="$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
MIX_ENV=test mix compile --warnings-as-errors
(cd apps/mmo_contracts && mix test --no-start) # 350
(cd apps/voxel_region && mix test --no-start test/world_service_anchors_test.exs test/access_test.exs) # 12
(cd apps/world_server && mix test --no-start test/world_server/{service_directory_and_orders,genesis_preflight}_test.exs) # 8
(cd apps/npc_server && mix test --no-start test/npc_server/service_residents_test.exs) # 1
export MMO_DB_HOST=127.0.0.1 MMO_DB_PORT=56468
root=$(mktemp -d /tmp/hello68.XXXXXX)
initdb -U postgres -D "$root/data" -A trust --locale=C.UTF-8
pg_ctl -D "$root/data" -l "$root/pg.log" -o "-k $root -h 127.0.0.1 -p $MMO_DB_PORT" start || exit 1
trap 'pg_ctl -D "$root/data" stop -m fast' EXIT
(cd apps/gate_server && mix test --no-start test/gate_server/session/{service_endpoints,gameplay_loop,market,contract}_dispatch_test.exs) # 11
(cd apps/world_server && mix test --no-start test/world_server/{orders_board_integration,genesis_launch,orders_and_enclave}_test.exs) # 5
(cd apps/data_service && mix test --no-start test/data_service/{orders_and_alliances,economy_ledger}_test.exs) # 7
```

创世测试使用真实 PG 和 World，Scene 位置为测试替身。NPC 测试只解析三名服务执事。Gate 测试覆盖请求派发、合约上下文和位置失败，未运行真实 Transfer。小队结算验证指定成员的共享声望，未运行真实多人在线组队。未执行客户端测试。

## 8. 二审修复与验证

旧账身份以仓内最初的 WorldServer.Orders.settle_commission/3 和板单拼接规则为依据。复用 Ecto.Migration.execute/2 事务迁移及 PostgreSQL 唯一约束和行锁，进度先于成员，账本沿用原来的键。缺失、冲突、无法证明声望已发的旧记录须使迁移中止。隔离 PG 验证旧账回填、换人拒绝、并发交付、吊销与范围回滚。协议算术按基点商余恒等式并验证上下界。以 Scene 的 Player.observation 判定服务资格；按现有 AOI 生命周期与连接 FIFO 触发目录刷新，回调测试用消息接收进程替代具体传输，不启动 QUIC。多场景从部署拓扑和创世清单判断。测试日志位于 .demo/observe/hello68-review2/。

### 结算身份与升级（三审更新）

| 入口 | 进度中的 settlement_key | 账本与回执 |
| --- | --- | --- |
| 直接结算 | `direct:<委托键>` | 同一键绑定原交付者与行会，换人重放拒绝 |
| 委托板 | `board:<行会>:cid:<交付者>:<委托键>` | 进度按原委托名展示，允许不同角色各领一次 |

账本保留旧的幂等键文本。直接结算前缀为原始委托键，板单前缀为 `<委托键>:cid:<交付者>`。赏金追加 `:bounty`，声望追加 `:rep:<成员>`。接取、交付均先锁进度再按 ID 升序锁成员并检查资格。队伍查询仅在明确未组队时按单人发奖；服务异常返回 `:party_unavailable`。内部重放返回原结算值，Gate 保持 `ok=1, reason="ok"`，当次 `payout=0` 且不另推钱包变化。基点先拆商余，纯算法接纳 u64，实际委托赏金受 PG bigint 正值范围限制。完成时若任一成员声望超出 i32，事务整体回滚。

针对尚未执行 `20261214000008` 的数据库，迁移在同一事务内锁住旧流水表，分批核对交易元数据、收支账户、服务费、交付者声望及队员流水，然后恢复已完成进度。旧账没有接取时刻，两个时间字段都取赏金交易时间。重复身份、缺失元数据、分录不平或无法证实完整性时中止。旧版允许的零声望或只有声望没有赏金的流水与半完成状态不可区分，需先人工核账。无任何流水的旧委托无法重建。迁移适用范围与歧义处置见第 9 节。

### 目录刷新

拓扑预检与启动共用拓扑文件解析器，多场景锚点必须显式归属；市集锚点必须与枢纽场景相同。旧无场景物理记录仅映射至唯一部署场景。Player 的 `dialogue_available` 要求 ready、无故障且 transfer 为 nil，Scene 同时要求 active、身体存活和有效位置。QuicConnection 在订阅、移交提交及 NPC 可见世代进出时走同一刷新入口。Leave 没有 kind，因此连接仅保存 NPC 的实体、世代与可见代号，沿用 Scene 移交的观察者关系，不缓存服务真值。

### 二审实测（2026-12-14）

WSL Linux、OTP 29.1.2、Elixir 1.20.5。根目录严格编译退出 0，无编译警告。下表共 410 项通过。用第 7 节同一工具链，临时实例为本地包缓存中的 PostgreSQL 14.24，`initdb -U postgres -D "$root/data" -A trust --locale=C.UTF-8`，`pg_ctl -D "$root/data" -l "$root/pg.log" -o "-k $root -h 127.0.0.1 -p 56469" start`。数据库用例设置 `MMO_DB_HOST=127.0.0.1 MMO_DB_PORT=56469`，各 VM 独占建库、迁移和清理。结束后已用 `pg_ctl -D "$root/data" stop -m fast` 停止并删除临时目录。日志与改动路径见 `.demo/observe/hello68-review2/` 下各 app 同名日志、`compile.log` 和 `files.txt`。

| 目录 | 命令 | 通过 |
| --- | --- | ---: |
| 根目录 | `MIX_ENV=test mix compile --warnings-as-errors` | 退出 0 |
| apps/mmo_contracts | `mix test --no-start` | 350 |
| apps/voxel_region | `mix test --no-start test/world_service_anchors_test.exs test/access_test.exs` | 12 |
| apps/world_server | `mix test --no-start test/world_server/{orders_board_integration,genesis_preflight,genesis_launch,service_directory_and_orders,orders_and_enclave,party}_test.exs` | 21 |
| apps/gate_server | `mix test --no-start test/gate_server/session/{service_endpoints,contract,market,gameplay_loop}_dispatch_test.exs` | 13 |
| apps/data_service | `mix test --no-start test/data_service/{orders_and_alliances,economy_ledger}_test.exs` | 7 |
| apps/npc_server | `mix test --no-start test/npc_server/{service_residents,party_mind_core}_test.exs` | 5 |
| apps/scene_server | `mix test --no-start test/scene_server/movement/dialogue_scene_test.exs --only transfer` | 2 |

真实 PG 中先用账本与声望公共入口生成旧流水，通过临时视图限定迁移输入，执行本次迁移的回填函数并提交，再独立重放。两进程先各自就绪再同时放行，用 `Task.await_many` 收集，只有一份首次结算，核对一笔赏金、一笔声望与零和审计。还覆盖换人、缺元数据、无声望、吊销接取和溢出回滚。真实 Scene/Player 以测试时钟驱动至移交请求和封存，Gate 以连接回调验证 AOI 刷新和重放回执；未执行真实 QUIC 或 UE 联机。

## 9. 三审验证计划

沿用 PostgreSQL 组合唯一索引与生成列机制（参见仓内旧账本唯一索引迁移和 [PostgreSQL 14 生成列](https://www.postgresql.org/docs/14/ddl-generated-columns.html)）。保持原始幂等键文本，对板单独立按行会裁决账本冲突，其余业务维持全局去重。真实 PG 独立验证跨行会同名板单、直接单同名、缺少 scope 的歧义回填、无 Session 及越界声望拒绝。按现有 World 监控订阅和 GenServer 超时消息契约验证目录变更、失败重试与成功撤销，Gate 回调替代网络，执行记录写入 .demo/observe/hello68-review3。

### 三审迁移范围与行为

按本分支交付说明，`20261214000008` 是尚未提交、未部署至任何持久数据库或生产服的新迁移。本次验证仅使用一次性隔离 PG，实际运行于 WSL 临时数据目录和独立端口，未使用 Docker。未连接持久库或生产服。

- 进度主键包含 `scope`。全局唯一 `settlement_key` 区分直接结算与行会板单，目录只读取当前角色和行会的 board 进度。交易和声望的 meta 均记录 scope，板单另存 board_commission_key。两个账本的唯一索引改为 `(idempotency_key, board_org_id)`。生成列对板单取行会 ID，其他流水取 0，因此键字符串不变，跨行会发奖和同名直接结算互不占用对方的键。已有跨行会相同文本键时无法直接回滚至旧唯一索引。
- 无 scope 且键以本次交付者的 `:cid:<交付者>` 结束时，回填抛出 `commission_backfill_ambiguous` 并附交易 ID。须人工核实归属，再以一致的交易与声望元数据重新执行迁移，不自动剥离后缀。缺元数据、费用不平、孤立声望仍中止。
- 组队交付通过 `Session.online_cids/1` 固定同一代 ETS 表并验证所有者。会话服务不可用返回 `:session_unavailable`，不进入结算。委托查询与动作、结算声望累加和 Gate 下行构造复用 `Services.check_reputation/1`，超出有符号 32 位返回 `:reputation_out_of_range`。
- 连接每次成功读取真实物理目录时保持同一份 World 订阅。安装或核心宏格相关的已提交增量通知连接重读；订阅随接收进程退出清理。World 退出或读取失败时连接仅保留一个重试定时器，250 毫秒起逐次加倍，最多 5 秒，同一 worker 串行重读，不重建网络端点。成功或移交后停止旧定时器，旧身份和过期计时消息不再生效。依赖持续不可用时客户端保留上一次目录，具体操作仍走实时权威校验。

### 三审实测（2026-12-14）

WSL Linux，OTP 29.1.2 和 Elixir 1.20.5，`MIX_ENV=test mix compile --warnings-as-errors` 零警告、退出 0。下列 416 项通过。构建和各 app 日志、改前失败日志、文件列表分别在 `.demo/observe/hello68-review3/{compile.log,<app>.log,*red.log,files.txt}`。隔离 PostgreSQL 14.24 按第 8 节方法启动，本次端口 56470，`MMO_DB_HOST=127.0.0.1 MMO_DB_PORT=56470`，各测试 VM 单独建库、迁移与删库，已停止实例并删除临时目录。

| 目录 | 命令 | 通过 |
| --- | --- | ---: |
| apps/mmo_contracts | `mix test --no-start` | 350 |
| apps/voxel_region | `mix test --no-start test/world_service_anchors_test.exs test/access_test.exs` | 12 |
| apps/scene_server | `mix test --no-start test/scene_server/movement/dialogue_scene_test.exs --only transfer` | 2 |
| apps/world_server | `mix test --no-start test/world_server/{orders_board_integration,genesis_preflight,genesis_launch,service_directory_and_orders,orders_and_enclave,party}_test.exs` | 25 |
| apps/gate_server | `mix test --no-start test/gate_server/session/{service_endpoints,contract,market,gameplay_loop}_dispatch_test.exs` | 15 |
| apps/data_service | `mix test --no-start test/data_service/{orders_and_alliances,economy_ledger}_test.exs` | 7 |
| apps/npc_server | `mix test --no-start test/npc_server/{service_residents,party_mind_core}_test.exs` | 5 |

真实 PG 验证同一玩家在两个行会独立接取并结算同名板单、直接结算复用相同文本键、歧义停迁、Session 不可用时不扣发且接取保留、服务恢复后离线成员不获奖、声望越界拒绝及累计溢出整笔回滚。Gate 失败重试测试使用目录替身和真实计时消息。静止柜台测试用真实 World、ServiceDirectory、Dispatch 和 QuicConnection 回调，以测试进程邮箱代替编辑 worker 和传输，验证新装、挖除、复原三次重读。

## 10. Layer 3 实机联调与视觉实拍验收（2026-12-14）

在龙猫模式（`gpt-6.3-astra xhigh`）正式签署 `PASS` 后，基于完整真实 WSL Linux 服务端与 Windows UE 5.8 客户端（`-game`，1280×720，真实 QUIC 链路）完成 Layer 3 实拍验收，全部日志与截图保留于 `.demo/observe/2026-12-14-hello68-live-shoot/`：

- **服务端环境**：独立隔离数据库 `hello68_live_shoot`（全量 Ecto 迁移含 `20261214000008`）、独立节点 `hello68_live_shoot@127.0.0.1`（HTTP `127.0.0.1:28300`，QUIC `127.0.0.1:28303`，Hello `protocol_version=68`）、加载正式 `deploy/genesis/qinglan/genesis.json`，启动 Scene 1 常驻服务执事 NPC（`青岚市集官·周衡`、`冒险者委托官·林疏`），并在出生点前方实心微格 `{160, 4100, 240}` 幂等安装真实物理服务锚点 `anchor:qinglan_plaza_guild_board`（`adventurer_guild` / `冒险者委托板`）。`WorldServer.ServiceDirectory.list_for_scene(1, ...)` 实测返回 3 条入口（1 座物理实体 + 2 名功能 NPC）。
- **客户端链路**：UE 5.8 `L_Qinglan` 以新角色 `hello68_live_v2` 经真实 QUIC 连入 `127.0.0.1:28303`，通过 `capture-window-shot.ps1`（DWM 桌面矩形抓帧）在登录揭幕（`travel.loading stage=done`）后同步抓拍 5 张 PNG 并逐张人工视觉核验：
  1. `01_nearby_dual_carriers.png`（1062 KB，60 FPS）：青岚广场 3D 视口内同时出现巡逻中的功能 NPC `青岚市集官·周衡`（头顶显示 `中立·青岚商会·青岚国`，距玩家 `3.0 m`）与 `[F]` 附近交互列表 3 行——`青岚市集`（`市集 · 打开区域市集`，NPC 载体）、`青岚市集官·周衡`（`交谈 · 正式交谈`）、高亮选中项 `[F] 冒险者委托板`（`委托板 · 公会委托`，`2.4 m`，物理锚点载体）。
  2. `02_guild_board_via_f_key.png`（206.3 KB）：真实键盘按 `[F]`（`nearby.press selected_key="service:anchor:qinglan_plaza_guild_board" accepted=true submitted=true`）打开 `冒险者公会 · 跨国中立委托板`，未登记态清晰展示 4 条委托全部标为 `需先入会`、顶部 `登记入会 · 见习` 按钮可点、底部主操作按钮禁用并提示 `请先登记加入冒险者公会`。
  3. `03_guild_board_after_payout.png`（201.6 KB）：经真实 QUIC 依次执行 `register` → `accept adv_starter_patrol` → `turnin adv_starter_patrol` 后实时刷新：公共行会声望更新为 `120`，职阶进度条推进至 `见习（120）→ 铁级（200 声望）`，委托清单缩减为 3 项（`铜脉勘采回报` 变为 `可接取`，`铁级+`/`铜级+` 标红 `职阶不足`），底部显示 `委托已结算：实得 114 维尔，当前声望 120`。
  4. `04_market_panel_live.png`（496.5 KB）：从委托板直接切换到 `青岚市集`（`Voxel.Service.Open market qinglan_market`，经 NPC 载体 `青岚市集官·周衡` 放行并互斥关闭委托板），展示真实 Genesis 种子盘口（`buys=30, sells=27`，如 `铜精矿 最低卖价 45 / 最高买价 25`，`打包合约 4`，`中立(0) 挂单费 1.5% · 成交税 2.5%`），且右上角钱包实时同步为刚结算的 `114 维尔`。
  5. `05_hud_after_close.png`（495 KB）：记录 `ReplayInputs` 自动化脚本末尾状态（注：`WBP_MarketPanel` 持有 UIOnly 焦点，自动化脚本的视口级 `@press Escape` 注入未关闭市集窗；同时顺带观测到既有 `WBP_MarketPanel` 左侧货品列名称区宽度偏窄导致品名省略号截断，属既有市集面板样式问题，非 Hello 68 引入）。
- **零和复式记账审计**：实拍结束后对在线节点执行 `DataService.Economy.audit_zero_sum/0`，返回 `%{ok: true, faucet_issued: 160770, orphan_escrows: 0, sink_collected: 12, total_balance: 0, tx_imbalanced_count: 0}`。
- **环境清理**：已停止临时节点 `hello68_live_shoot@127.0.0.1`，删除隔离库 `hello68_live_shoot` 与 `/tmp/hello68_live_shoot_world`，确认端口 `28300`/`28303` 已释放且无残留 `UnrealEditor.exe` 进程。

### 补拍：日式西幻城镇广场实体设施地块与原生创世接入（2026-12-15）

- **创世包实体建筑（日式西幻 / KonoSuba 城镇风格，无中式建筑约束）**：新增生成器 [build_plaza_service_parcel.exs](../../../deploy/genesis/qinglan/build_plaza_service_parcel.exs) 与正式地块 `deploy/genesis/qinglan/parcels/qinglan_plaza_service_facilities.vxparcel`（欧式拼花方石广场 + 2 座 `1/8 m` 微格 Prefab 实例），接入 `deploy/genesis/qinglan/genesis.json` 的 `world_features.parcels` 与 `world_features.service_anchors`：
  - `anchor:qinglan_guild_board`（`core: [164, 4116, 288]`）：**冒险者公会委托板**（陡坡人字屋顶、公会盾徽、深橡木斜撑框架、错落羊皮纸悬赏单与蜡封、侧挂铜架提灯、橡木酒桶），位于出生点正前方 `z=35..37`，面向 `-Z`；
  - `anchor:qinglan_market_counter`（`core: [132, 4112, 278]`）：**红白条纹棚露天市集摊**（经典 JRPG 红白条纹斜坡遮阳帆布棚与波浪垂边、X 型交叉木框柜台、魔药瓶、铜秤与发光魔石），位于右前方 `z=34..37`，面向 `-Z` 紧邻摊前执事 `青岚市集官·周衡`。
- **测试验证**：`WorldGenesis.preflight!("deploy/genesis/qinglan/genesis.json")` 零错误通过；`apps/world_genesis` 全套 **11/11** 测试全部通过（含 `WorldGenesis.LaunchTest` 真实 PG 空库创世安装地块与双锚点，验证物理板前直接放行与远端超距）。
- **实机视觉验收**：在对齐上午 10:30 日光的隔离节点 `hello68_fantasy_live@127.0.0.1`（`28320`/`28323`）+ UE 5.8 抓取 `.demo/observe/2026-12-15-hello68-fantasy-live/01_fantasy_plaza_f_menu.png` 与 `02_fantasy_guild_opened_f.png`：
  - 画面中欧式方石广场、陡坡人字顶冒险者委托板（整件青色 Prefab 轮廓高亮）、红白条纹遮阳棚市集摊与摊前 `青岚市集官·周衡` 同屏呈现；
  - `[F]` 列表同时显示 `[F] 冒险者委托板（↑ 4.2 m）`、`青岚市集（→ 2.9 m）` 与选项 A 去重后的 `青岚市集官·周衡（交谈）`，按下 `[F]` 直接打开 `冒险者公会 · 跨国中立委托板`。
  - 实拍结束后已停止临时节点并删除隔离库 `hello68_fantasy_live` 与 `/tmp` 临时目录，端口 `28320`/`28323` 已释放。
