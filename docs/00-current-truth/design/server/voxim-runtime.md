# Voxim 当前运行时边界

本文按 owner、正常入口和验收边界组织当前实现。Voxim 是唯一客户端；服务端只在 Linux 开发、构建与运行。

## 当前事实

### 组合根与权威边界

- 唯一服务端 release 是 `voxim_server`，由根 `config/runtime.exs` 与各 app 的 `Application` 组合。专用 probe 与作者工具不成为第二条生产路径。
- `VoxelRegion.Application` 在配置 root / manifest 后先完成 Bake，再启动唯一 `VoxelRegion.World`。显式生成基底与持久化 overlay 构成 canonical 真值；World 拥有体素、材料、库存、损伤、热、燃烧、相变、电路与魔法世界效果的接纳和提交。`CanonicalFeed` 按订阅窗口发送冻结快照和有序增量，`CollisionStream` 负责角色端交付。
- `WorldServer` 负责路由与受控移交，同时拥有跨 World 货币/材料幂等结算编排与超时恢复（`WorldServer.Economy` / `Reconciler`）及区域订单簿市集枢纽与种子补货（`WorldServer.Market` / `Maintainer`）；`SceneServer.Movement.Scene`、`Player`、`Replication` 与 `SceneServer.Trade` 分别负责场景成员、每玩家移动／身体／动作与碰撞历史、AOI 与面对面交易会话。货币复式账本与订单簿/待领箱真值由 `DataService.{Economy,Market}` 在 PostgreSQL 拥有，材料余额与幂等交易收据仍由 `VoxelRegion.World` 拥有（详见 [流通与经济系统设计](../../../10-active/economy/2026-11-26-circulation-and-economy-design.md)）。碰撞派生物从 canonical World 的窗口快照与增量建立，不拥有第二份可写体素世界。
- `NpcServer.Application` 是与 Gate 平级的常驻自治行为组合根，随 release 启停。玩家与 NPC 共用 `WorldServer.Session` 会话占用与移交，编辑边界共用 `VoxelRegion.EditBounds`；NPC 不依赖 Gate 生命周期。详见 [NPC 应用](../../../../apps/npc_server/README.md)。
- `GateServer.Transport.QuicListener` 与 `Session.QuicConnection` 是正式网络入口。Hello / Join、鉴权、身份 epoch、Ready、可靠流与 DATAGRAM 已实现。TCP / WS 与 `VOXIM_TRANSPORT` / `legacy_reference` 选择已删除。
- 跨 Scene 时 Gate 以原调用者身份异步请求 seal / prepare / commit，持续采集输入到达戳；目标未创建前只运输有界原始批次，随后按 FIFO 转交目标。装备准备由连接拥有的单个任务完成，避免等候无关体素编辑；失败明确关闭。目标 Player 在身体接管后先消费已排队输入，再完成激活，不改变输入截止与固定步长。
- Ready 后普通可靠请求（包括提交屏障 TimeProbe）及装备失效通知等到 commit 成功，再由新 owner 按原 FIFO 处理；移动输入继续直通。已排队旧意图遇到明确退休的 Player 时返回既有拒绝，不重绑新身份或位置；超时和其他故障不冒充退休。
- `MmoContracts.Session`、`Movement`、`Voxel` 是当前字节契约。Hello 版本直接读取 [Session codec](../../../../apps/mmo_contracts/lib/mmo_contracts/session/codec.ex)，本页不维护第二份版本号。CanonicalBootstrap 的完整 L0 payload 进入客户端既有 canonical 管线，规定 L0 驻留、初始 collider 建好且同 T/N/R 的 TimelineFence 已接纳后才 Ready。

```mermaid
flowchart LR
  Client[Voxim canonical mirror] <-->|QUIC| Gate[Gate 鉴权与传输]
  Gate --> Route[WorldServer 路由与移交]
  Gate --> Session[WorldServer.Session 共享会话]
  NPC[NpcServer 常驻自治行为] --> Session
  Session --> Movement[Scene / Player / AOI]
  Gate --> Movement
  Route --> Authority[VoxelRegion.World]
  Movement -->|权威意图 / 只读碰撞与历史| Authority
  Authority --> Log[OverlayLog / DataService]
  Authority --> Feed[CanonicalFeed] --> Stream[CollisionStream] --> Movement
```

### World 的读取、提交与持续演化

连续移动的碰撞窗口与非碰撞属性在同一权威切点冻结，普通换窗由同一 Feed 依次发送碰撞窗口、同 N 完整属性及后续 FIFO 增量；首次 bootstrap 保持完整接纳。Player 在受自身生命周期约束的任务中准备差分碰撞资源，等待时继续旧合法域内移动，在自然 tick 安装已完成资源；跨 Scene 仍运输原 marker，由目标建立本机资源。缓存按实际区域／整件输入失效，不因无关世界 seq 前进重新构造。实现与实测边界见[连续行走修复记录](../../../10-active/movement-sync/2026-12-19-ortutol-walking-stall-audit.md)，本地代码状态不代表公网部署已更新。

[World 子系统 README](../../../../apps/voxel_region/lib/voxel_region/world/README.md) 是目录职责与请求流程入口。`Access` 接纳主体与动作，`Closure` 定义读取闭包，`PageLoad` 在缺页时挂起请求、装页后重放；World 回合内不读库，不把未装入当空气。`Log` 统一追加事务，再发布订阅与 canonical 增量；`PageCut` / `PageWriter` 负责脏页切点与 PostgreSQL 写回，`CoarseRebuild` 负责粗层重建。旧整世界同步 compact 的性能数字不能代替当前分页写回验收。

热、液体、飞行体由 World 的模拟消息持续推进，没有在线玩家也保持已接纳的演化义务。材料内核只产出结果，由 World 统一提交；批次或观察窗口不成为第二真值。

- **液体与散体**均已进入当前实现。液体侧流用润湿门槛，湿格间按整数差量平衡；散体用材料 `loose_threshold_units` 休止角，共用 `Liquid.step_transfers`。有限格的 `liquid_units` 与 `World.finite_volume/2` 服务数量、热、燃料与损伤折算，数量和焓随权威通量搬运。工具 11 / 12 同时处理液体与散体。
- **下落展示**由权威重力通量派生，按完整 XYZ 窗口投影，不构成第二份世界数量。当前线格式以 [Voxel codec](../../../../apps/mmo_contracts/lib/mmo_contracts/voxel/codec.ex) 为准；`liquid_falls` 与 `casts` 从持久日志和保留历史投影中排除，实时展示不参与冷恢复。
- **提交热路径**使用 `Canonical.put_refined/3` 维护的 owner / region 派生索引、变动身份投影与随写入失效的编码缓存。早期全量扫描的修复过程、比较范围与实测数字见历史证据，不作为新的性能承诺。

### 魔法与动作生命周期

取能、远程点火、拟态、投掷、驱散、命中瓦解、前摇与符文预警均已有当前源码，不再等待 Hello 23 / 24 / 25 / 27 分支合并。规则正文见 [Voxim Magic](../../../../../Voxim/Docs/Magic.md)，本页只索引服务端边界：

- [Magic.Catalog](../../../../apps/voxel_region/lib/voxel_region/magic/catalog.ex) 是发布目录的唯一服务端读取与校验入口。当前发布 **v7**，保留历史 v5 与不含〈传〉的 v6 目录解码。显式单包由 `World.Projectiles` 推进，热拍在目标格解码成功后接管，详见[结构运行时](../../../../apps/voxel_region/lib/voxel_region/world/README.md)。目录要求 `rest_pose`、`release_lead_s`；姿态为六关节整数角、5° 的倍数、绝对值不超过 175°。目录字节的 SHA-256 标识发布物；运行时不兼容旧 v2 四关节目录。
- `Magic.Program` 在信任边界解析程序；`Magic.Cost` 是报价、构型损耗与前摇时长的共同计算源。`World.Casting` 接纳领域目标、权限与能量账并提交效果。施法者能量、蓄能石、热源与拟态沿既有 World 日志和检查点持久化。施法者账是整数 mJ（旧浮点 J 余额按 trunc 读入，迁移兼容），玩家 `send_caster_state` 对无账角色提交一次开户充能（热账源项 `caster_granted_j`）；法杖光弹即普通 v1 施法意图，数值与规则见 [施法分段 · 法杖光弹](../../../10-active/magic/cast-phases-2026-10-05.md#法杖光弹整数-mj-施法者账与开户充能2026-11-20服务端已实现客户端与真实双端待接)。
- **Player 拥有前摇与出手授权**：`Casting.begin_cast` 保存待支付领域负载并发送 `cast_prepared`；Player 设置 timer，到期从当前 `actor_context` 取位置、身份、身体状态与相干度，发送 `authorize_cast`。World 在 `prepare_cast` 锁定方向、体素身份与命中面、连施圆盘或远端结构编号。旧版方向控制包只幂等应答。检查点与出手仅刷新施法者快照，复核当前目标身份、权限、施法域、通视与准入。目标替换返回 `stale_target`，实墙或天顶阻挡返回 `cast_obstructed`。
- 通视沿用工具实心遮挡判定。参考 [PBRT 第四版 §6.8](https://www.pbr-book.org/4ed/Shapes/Managing_Rounding_Error) 的表面自交处理，终点沿冻结面法线向外偏移 1 µm，远小于 125 mm 微格。偏移仅用于可见性，生成点和广播保持原始交点。
- 施法、连施、挂载与供能不要求落脚。构型废热和制冷排热分别计入 `cast_waste_j` 与 `cast_cold_reject_j`，只向可写、未细分且有热容的主世界非液体脚格沉积。无热沉时日志显示 `foot=none`。主世界作用格独立判权，浮空岛手边空域按岛内落脚权限判定。
- `pending_casts` 与符文 `casts` 是运行状态，冷重启不恢复未支付施法。取消／结算拒绝返回明确原因；成功提交的结束记录可以发布 `outcome 2`，不能把拒绝概括为所有内存与观察状态都毫无变化。`quote_windup_s` 来自同一次 `Cost.quote`，登录与结算状态为 0。

```mermaid
sequenceDiagram
  participant P as Movement.Player
  participant W as World / Casting
  P->>W: prepare_cast（动作身份、意图）
  W->>W: 立即裁决并保存 pending_cast
  W-->>P: cast_prepared（windup_s）
  P->>P: timer 到期，读取当前 actor_context
  P->>W: authorize_cast（同一动作、当前 actor、方向）
  W->>W: 重裁目标与权限，提交支付和效果
  W-->>P: 完成／明确拒绝
```

### 身体、库存与作者入口

- Player 是唯一身体 owner；`SceneServer.Body` 负责体温、伤病合成、修复、营养、死亡与复活规则。[身体子系统 README](../../../../apps/scene_server/lib/scene_server/body/README.md) 保存规则与参数。DataService 按角色保存完整 Body、待吸收热、生命代次和分世界消费游标，session epoch 拒绝旧会话覆盖；离线冻结，在线后按既有节奏继续。
- 进食由 World 扣料并同笔保存 `food_ledger` / `food_receipts`；Player 按 content version 游标吸收并保存身体，不向旧 PID 直接补发身体真值。Scene seal / 正常退出先等待热接触 fence。连续性边界见 [身体连续性 P0](../../../20-archive/cross-cutting/2026-10-05-body-continuity-p0.md)。
- `World.material_supply` 与 `World.liquid_fill` 是 server-only 作者入口，未接 Gate；来源 key 回执与数量／焓同笔持久化，重试不能补料。有限作者样本不替代正常玩家消费，具体约束以对应公共 API 与测试为准。
- `World.gm` 与 `Player.gm_teleport` 是 Test-only 工具；`VOXIM_GM_TOOLS=1` 显式开启，默认 `gm_disabled`，不进入分发。传送信标由 World 维护安装与调谐，Player 维护读条；`VOXIM_BEACONS_ALL_ATTUNED=1` 是开发期开关，不写调谐账，不放宽距离与完好校验。

## 已删除的旧链路

`SceneServer.Voxel.ChunkProcess`、`ChunkDirectory`、`FieldRuntime`、`FieldTickWorker` 及服务归档客户端的旧 TCP / WS / chunk / field 链路已在 `af180c98` 删除。它们不是活跃兼容 owner，不应恢复为 Voxim 缺失数据的兜底。旧设计与操作日志只能作为归档证据。

## Hello 78 载具与乘员（服务端 6A）

Scene 启动选项 `vehicle_max_speed_mps` 允许 30–60，默认 60。公共 60 Hz 步首先安装碰撞前缀。固定场景共享版本，流送船按独立生命周期维护一条 CollisionStream，换窗时以旧域和待装域的重叠范围约束运动。用 `Scene.observe/1` 的 `vehicle_windows` 查在途盒、已装盒与序号，用 `Scene.observe_vehicles/1` 查船体、乘员、舵锁和移交。接触日志 `vehicle_contact` 提供版本、TOI 与法线。

载具原点越区时，Scene 保留域内停靠姿态，邻区预留不可见本地编号与初始窗口，准备完成后整船冻结。乘员沿 Gate 既有 Transfer/Ready 各自确认，Session 收齐同一 cut 后一次替换全体 owner 并批量发布 ETS，WorldServer.Movement 协调整组退休和激活。空船直接由 Movement 决定。旧区发 Leave 1，目标以 cut 拍发 Enter 和带甲板局部姿态的 State。观察 `vehicle_transfer_cut`、`vehicle_transfer_commit` 和 `WorldServer.Session.lookup_owners/2`。UE 对接属于 6B。

整船移交在通知 Gate 前向 Session 登记全部身份。固定目标先核对完整包络，窗口预留沿用 25 秒准备时限。决定前断线、取消或目标源失败均撤回全组预备成员及窗口，源身体恢复接触和原碰撞流游标，已收到 Transfer 的 Gate 仍按失败关闭协议处理。决定后由受监视的提交进程运行 Scene 调用，目标先为全体领取身体写权，再统一发布船帧。激活失败整组退出，不把旧源重新当成权威。碰撞后切向扫掠继续使用同一确认域，按本步剩余时间限制行程。

## Hello 77 远程显现

客户端在可靠控制流发送 72 `RemoteSurfaceQuery`，只提交身份、请求号、用途 1 和方向。Ready 后装备与提交期间，Gate 把查询放入既有可靠移交队列，提交成功后按新身份依序分发。Gate 编辑队列从 Player 取当前眼点，World 按每角色报价滑窗接纳查询，73 `RemoteSurfaceResult` 回传当前序号、首面身份与几何，失败时观测字段归零。查询不锁定或扣费。客户端沿用 0x82 施法，World 再次求交并在前摇结束前复核冻结面。仅合法 `move.transmit` 程序使用 500 m 射程，其他法术保留 30 m，形成域 6 m，工具 8 m。射线先命中本片表面即返回，先出片则返回 `:outside_shard`。

魔法目录 v7 发布摘要为 `f4f248beebf05f0d13f2cfa5557ac4b20a4c85c4445c437313a74360c60a4aa1`（43 符号 `0..70`、49 预设，含连施三元锚 `anchor.volley` / `anchor.halo` / `anchor.sphere`）。空气衰减为 0.0035/m，传输速度由目录固定为 600 m/s，程序仅选择紧凑度。高温结构按操作能与热焓占比同步承担传播衰减；远传自然终止热爆与常态热拍共用 `reserve_burst_mech` 机械冲击预留。抵达后依剩余装载、相干和修复能力冻结解码计划，构型费按微秒区间分摊。〈握〉〈指〉〈传〉仅成组开放，排除投掷、追踪、折叠和刚性接触。远距爆裂显式装载 1150 kJ，显现后 100 cs 触发；另提供远距天光柱（`remote_sky_pillar`，180 kW 纯辉光无热伤）、远距炎阳新星（`remote_nova`，500 mm / 1500 g / 2500 K / 80 kW / 2.55 MJ 紧凑远传，热步长 ≥ 25 ms，极寒 240 K 仍合法、500 m 内可显形并定时释放）、光环齐射（`halo_barrage`）与球壳会聚（`sphere_convergence`）。World 抵达与解码提交均复核锚、完整占用格、地权与主权停火。解码失锚或无权显现时只辐射，不产生爆发。多格释放时外围热节点另验地权与主权，无权份额转入辐射。

抄本交易由 Gate 读取当前 World 的活动目录摘要，经 CharacterServer 传入 DataService。按 [PostgreSQL 行锁规则](https://www.postgresql.org/docs/current/explicit-locking.html#LOCKING-ROWS)，新单在事务内以 `FOR SHARE` 锁定卖方记录，校验挂牌、价格和摘要后才扣款。旧摘要返回 `:obsolete_catalog`，已提交的购买号沿用原收据。

## 证据源与验收边界

- 2026-12-13 [有限连施、局部凝结与电磁落雷](../../../10-active/magic/2026-12-13-bounded-volley.md)已在本机青岚双端实跑。World 持有有界连施与逐次结算，Scene 按天气和冷源给观察者合成局部雾，正式客户端仍用既有结构记录和天气帧。发布目录看 `Catalog.published_digest/0`。

- **已实现**以当前源码、目录契约与正式组合根接线为准；实现存在不证明当前部署已更新。
- **已实跑**须保留当次源码／协议／资产身份、日志与实际覆盖范围。局部 World、wire 或传输测试不代替真实双客户端。
- **已验收**：[M1 路线与验收入口](../../../../../Voxim/Docs/M1/plan.md)覆盖 bootstrap / Ready、移动与真实双客户端；[M4a 验收](../../../../../Voxim/Docs/M4a/acceptance.md)记录当时的两 Scene、旧版只读副本与受控移交（副本已于 `2e7a68ed` 退役）。同主机多 VM 不扩为跨主机时钟或故障接管验收。
- 魔法与身体的历史双端场景、目录身份及剩余视觉／性能边界见 [Magic](../../../../../Voxim/Docs/Magic.md) 与 [施法动作](../../../../../Voxim/Docs/Gameplay/CastActions.md)，各记录只证明其声明的版本、输入与窗口。
- [R7 工程审计](../../../../../Voxim/Docs/R7/Engineering-audit-2026-09-19.md)保存 Linux / CI / cook 的当次证据。本地单测、cook、远端 CI、同版本镜像加打包客户端冒烟和最终分发各证明不同事实。
- [迁出的 runtime 历史证据](../../../20-archive/cross-cutting/2026-11-03-voxim-runtime-historical-evidence.md)完整保存本页旧日志，包括早期散体／魔法分支、P0 下落展示、Hello14 / Hello15 与同步历史维护的命令、测试数、产物位置和限制。该快照不是当前运行指南。

## 被取代结论与后续缺口

“M1 authority / QUIC / bootstrap 尚未实施”“散体与魔法仍在未合并分支”“World timer 使用起手姿态结算”“v2 四关节魔法目录”和“旧 ChunkProcess / FieldRuntime 仍有活调用”均已被当前实现取代。

性能、视觉、分发与部署状态须按各自版本证据判断。后续明确缺口统一见 [已知缺口](../../impl/known_gaps.md)，不以早期日志中的“实施中”推断当前未完成。
