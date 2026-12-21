---
status: active
---

# 公网奥尔图托尔连续行走停顿：排查与独立审查

前段为只读排查的改前证据；用户随后授权根因修复、独立审查与长距离跨权威区实测，修复进度见文末。用户确认现场为公网青岚。取证时间为 2026-12-20 UTC（用户时区 2026-12-19）。生产服务、配置和世界未被本任务修改。

## 结论与证据等级

**已证实的主缺陷：权威碰撞窗口供应延迟达到 11–23 秒，随后 Player 内的同步碰撞安装再阻塞约 0.5–0.7 秒。滑动 LOD 没有为这条移动关键路径提供连续可行走的时间保证。**

已有移动内核会拒绝越出尚未更新的合法行程域。这条机制与本次严重延迟足以解释连续行走撞空气墙；但本次没有对应客户端输入、位置、预测及 ACK 日志，尚不能声称每一次用户撞墙均由此触发，也不能把窗口准备时长直接称为实际停步时长。

由服务端、客户端两名独立代理审查源码，再由第三名代理独立复算线上日志并审查归因边界。独立复核纠正了一个重要措辞：**服务端 native 已做窗口差分，不能说它每次全量重建 1728 chunks；客户端仍有整窗重建。**

## 版本和采样范围

- 本地服务端审查提交 `51668a99`，工作树排查前干净；客户端 `ac37610f`，存在其他任务未提交修改，本次未触碰。
- 实际生产容器 `voxim-server:20261218-qinglan-r5`，镜像 ID `sha256:82bbf5c7a5cb9149d55457d17cf734a77ddc18ae7458614781e971c6e5cc1108`，启动于 `2026-12-20T04:57:01Z`，采样时重启数 0、OOM false。
- 服务器 `/data/voxim_qinglan/release-manifest.json` 仍指 r4 / `0cef916f`；线上 r5 的精确源码身份没有在本次闭合。公开 Windows 频道记录为 r3 / `530ff498`。不得将本地 HEAD 的所有细节冒称已验证的部署字节。
- `MmoBootstrap.cpp`、`MmoCollisionHistory.cpp`、`MmoPrediction.cpp`、`VoxelM1Client.cpp` 相对于客户端发布提交 `530ff498` 无 diff；`VoxelCollision.cpp` 有后续 Fine64 修改，现码细节与发布版本须分别处理。另经 `git show 530ff498:Source/Voxim/Voxel/VoxelCollision.cpp` 确认，发布版本也已存在 refined/FineSolid 触发整 chunk 128³ 占用数组的规则。
- 日志中的同一 Scene 2、同一角色会话从 `[21,4,-22]` 连续换到 `[20,4,-22]`、`[19,4,-22]`、`[18,4,-21]`。这里分析后面三次邻窗，排除先前跨城传送首窗。

## 实测

请求和接收间隔以同一 Player 的 `monotonic_us` 相减，避免跨节点时钟误差。

| 请求 UTC | 新窗口 L0 最小 XYZ | 请求→服务端收到窗口 | Player 安装 | 其中 native |
|---|---|---:|---:|---:|
| 05:48:12.057 | `[20,4,-22]` | 20.722458 s | 542.068 ms | 536.708 ms |
| 05:48:55.290 | `[19,4,-22]` | 11.164925 s | 468.664 ms | 461.171 ms |
| 05:49:15.089 | `[18,4,-21]` | 22.699674 s | 716.989 ms | 710.517 ms |

同三窗的已有阶段指标：

| 阶段 | 第一次 | 第二次 | 第三次 |
|---|---:|---:|---:|
| prepare_start→done | 7.293 s | 0.331 s | 3.596 s |
| regions_us | 1.111 s | 1.244 s | 4.125 s |
| properties_us | 3.005 s | 3.478 s | 2.734 s |
| 完整属性行数 | 99,698 | 107,907 | 101,559 |
| 世代记录数 epochs | 956,259 | 956,112 | 833,969 |
| 属性正文 bytes | 34,271,886 | 35,537,043 | 32,116,435 |
| 压缩后 wire bytes | 3,965,187 | 4,090,366 | 3,777,577 |

每窗均 27 regions / 1728 chunks。区域 payload 约 1.10–1.17 MB，上表属性流量另外计算。压缩已经存在，不能建议“只要加压缩即可解决”。

请求→收到的 11–23 秒发生在服务端内部，不包含随后公网下发和客户端安装，所以不能用公网 RTT 解释这个区间。现有阶段指标仍有约 5.8–12 秒未拆清，可能分布在队列、冻结输入搬运、索引／组件几何、GC、碰撞投影等；本次没有足够计时把它们分别定罪。

事后 05:58 UTC 宿主机 load average 为 `0.19/0.50/0.89`，可用内存约 3890 MiB，app 约 1.81 GiB / 4.492 GiB；06 时附近 app 约 1.843 GiB，压力阈值配置 3072 MB。**这只是事后快照，不证明故障窗口内没有 CPU/内存竞争。** 不应直接复用 12/6 Hindsight 抢占的历史归因。

## 因果链与 owner

```mermaid
flowchart LR
  P[连续移动] --> R[触发新碰撞窗口]
  R --> W[World prepare 与冻结输入]
  W --> F[Feed 整窗区域与完整属性组装]
  F --> C[碰撞投影]
  C --> I[Player 同步差分安装]
  I --> D[窗口与属性可靠下发]
  D --> U[客户端整窗碰撞准备及时间线接纳]
  P --> G[旧窗口合法行程域]
  G --> B[新窗未就绪而到达边界：限制前进]
```

### 1. 只有约四秒的正常速度提前量，却需要十几至二十几秒

生产 Scene 2 配置确认 `collision_window_radius_tiles=1`、`speed=8 m/s`、`fixed_hz=60`。`CollisionStream.box/3` 保留四分之一 tile 滞回；tile 为 64m，`PlayerWire.window_domain/1` 将窗口边缘内缩 16m。

沿单轴持续前进，在触发下一窗时，旧 travel 边界通常只剩约 32m，即按配置速度约 **4秒**（并非本次实际速度测量）。`Player.stream_window/1` 前一窗口 pending 时不会再请求下一窗。实际供给 11–23秒明显超过这个预算。

`Player` 每步调用共享内核 `constrain_travel`，越出 travel 域时回退位置并清零速度。它是防止在未知权威空间继续移动的正确边界；问题是上游没有及时履行覆盖承诺。删除这个保护会把停步变为穿透或失去权威碰撞。

代码：`collision_stream.ex:39`、`player_wire.ex:36`、`player.ex:3995,4980`；共享核 `../Voxim/Plugins/VoximMovement/Native/src/online.rs:363`。

### 2. 移动窗口被完整属性快照拖住

`CanonicalFeed.snapshot/7` 先 assemble，再构造碰撞 chunks，成功后才发送。`Observation.capture_canonical_snapshot/5` 在同一 snapshot 中准备区域与完整属性；`Player.emit_transactions/3` 发送 CollisionWindow 后又发送 complete=true 属性批。

这份非碰撞属性投影不是占用构建的输入，但其准备已经成为窗口可用性的前置条件。实测 properties_us 单独就占 **2.7–3.5秒**。后台预编码避免了 Player 编码，但没有解除这条前置依赖。整窗约十万属性、近百万世代记录说明相邻移动仍在承担大量重复观察成本。

代码：`canonical_feed.ex:37,68,88`、`world/observation.ex:47,373`、`player.ex:4503`。

### 3. 差分 native 安装仍同步挡住角色进程

`Player.private_ticks/2` 在回调内直接调用 `CollisionUpdates.replace_window/3`，后者差分后同步执行 `native.set_chunks/apply_updates`。实测 native 占安装 **98.4%–99.1%**。这些时段 Player 不能处理后续输入或继续发送移动 ACK，独立构成半秒级延迟。

DirtyCpu 将工作安排到独立调度器，不使当前调用者的后续代码并行执行。官方依据：[Erlang NIF 文档](https://www.erlang.org/doc/apps/erts/erl_nif.html)。适用于本项目的是把长计算与 Player 消息处理解耦、在明确版本切点接纳结果；不是把 DirtyCpu 标记当异步完成保证。

代码：`player.ex:4611`、`collision_updates.ex:117,149,169`。当前实现已有未变化 chunk/shape 复用；优化方向须基于已有差分继续减少成本并移出输入处理回调，不能重复发明差分层。

### 4. 客户端仍有整窗重复工作，属于已查实实现、待测贡献

`MmoBootstrap.cpp:35` 每次解码全部 regions、每 region 捕获64 chunks，建立完整新 collision history；`MmoCollisionHistory.cpp:19` 复制 occupancy cores 并建立 native world。`VoxelLodWorld.cpp:1821` 最终对保留 region 不再重复接纳 canonical 数据，但此前碰撞工作已做。

当前 `VoxelCollision.cpp:13` 的 refined/FineSolid 规则可将一个 chunk 占用从16³提升至128³，数组4KiB→2MiB。**512倍是该数组容量倍率，不是耗时倍率，也不是全城倍率。** 密集城市会放大整窗构建和复制成本，需以发布版本及客户端 capture/history 指标量化。

`MmoPrediction.cpp:109` 在 pending 时允许新旧查询域交集内继续预测，并非换窗立即全停。`VoxelWorldPipeline.cpp:192` 直接接纳 canonical，未等待远景表面。`VoxelM1Client.cpp:748` 的窗口时间线准备仍会阻挡后续可靠事件及 fence。ACK 回放跨版本的同步 native 更新也是可达长帧风险，未在本次量化。

角色 UE capsule 为 NoCollision，位置设置不 Sweep；不能把问题直接归为远景 ISM 的另一套碰撞墙。仍未完全排除权威实体几何不正确导致的个别撞墙。

### 5. World 物理接纳门是放大器，不是已证实的全部原因

`canonical_snapshot_and_subscribe` 仍先调用 prepare；prepare 归入 physical_input，等待既有热／液体接纳时刻。`0cef916f` HTTP serve 缓存快路径没有替换此路径。

三次 prepare 内 ready→accepted 约0.153/0.053/1.676秒，第三次有较长热准备。它解释部分等待；其他阶段也明确耗秒，不能写成“全是热模拟”。任何拆分必须保留源数据、液体采纳及 FIFO 快照的一致性，不能绕过权威接纳。

## 验收与版本管理缺口

r4 `live-5stop/tour-r4-meta.json` 证明五个信标到站、存活、截图和内存观察，其中奥尔图托尔 done_s=62.755。没有普通输入连续跨窗、预测停步、纠偏和碰撞安装预算的判据。它不能证明城内连续行走顺畅；12/6 如园局部基准也不能外推到今天的奥尔图托尔。

线上实际 r5 而 manifest 仍 r4，使性能观察与代码来源难以严格对应。这是证据溯源缺口，不是空气墙的直接根因。

## 后续修复顺序及最小验证矩阵

用户已授权实施根因修复、独立审查和长距离跨权威区域实测。以下排查数字保留为改前证据，实施与验收结果在本节续写，不覆盖原始失败。

### 本轮实施决策

- World 在原有同一冻结切点构造碰撞与属性两个只读输入；普通换窗先发送碰撞窗口，再发送同 N 的完整属性投影，之后继续原 FIFO 增量。初次 bootstrap 继续完整快照。沿既有线协议，不添加网络重试或第二权威来源。
- 当前窗口载荷/组件缓存回填按其实际依赖失效，不能被无关区域的世界 seq 前进一律废弃。复用已有请求作用域和失效入口；测试必须证明相关编辑仍拒绝旧结果。
- Player 保留现有差分算法，单个生命周期受控任务构造不可变碰撞结果，原 FIFO marker 到达后在自然 tick 安装；等待期间继续旧合法域的移动。移交只运输原 marker/数据，不运输本机任务或 native资源。
- 客户端通过既有 Rust World 的 Clone/SharedShape 复用未变区域，按已消费 FIFO 最新版本准备新窗；历史版本保留各自不可变 native引用，ACK回放不重复重建。
- 可观测面复用 window阶段、输入/ACK、碰撞构建和Scene移交记录。判定预算仅属测试；正式运行不增加兜底、重试、自愈或重复校验。

开工自查：World维护切点及增量连续性，Player维护移动与碰撞版本，客户端只消费权威数据；新任务随owner结束释放；缓存是派生物，失效走原owner；属性准备的延迟不再决定碰撞供给。依据为上文Erlang官方NIF语义及本仓已存在的不可变World/SharedShape实现，不新建另一套碰撞算法。

1. 补齐同一请求的 freeze/input/index/geometry/projection 阶段耗时；先解释现有未分解区间，避免盲目增并发或扩窗。
2. 在同一权威版本/FIFO 契约下，避免完整非碰撞属性准备阻塞运动所需碰撞数据；复用重叠区域与既有版本，不另设世界真值。
3. 将重型碰撞准备移出 Player 输入处理回调，明确异步结果版本、期间增量和安装切点。客户端复用未变 occupancy/shape，避免重叠区反复全量构造。
4. 依正常最大速度与实测准备上界确定有界预取提前量，保持完整 XYZ。仅增大窗口会增加快照和内存负担，不能作为根治。
5. 保留未知空间保护与显式失败；验收预算只在测试侧，不添加生产兜底门禁。

| 要证明的事实 | 最小验证 |
|---|---|
| 慢窗口期间重叠已知域仍能移动 | 现有预测集成反例：延迟窗口、继续输入、未知边界拒绝、新墙不穿透 |
| 属性准备不再拖住碰撞 | 同一权威切点、有意延迟属性构造，验证碰撞及后续可靠事务顺序 |
| Player 不因构建停处理 | 真实 native 与密集城市样本，测输入处理/ACK间隔及 install耗时，不用空Source替代 |
| 城内连续行走达到目标 | 同版本公网或等价镜像，1个受控客户端、1连接、明确120秒路线及清理；跨至少3个相邻窗，对齐输入/位置/travel/预测/ACK/服务端阶段时延；启动前记录UDP基线，过程中观察 |
| 不破坏共享契约 | 新旧窗口交集、XYZ负坐标与垂直跨窗、期间权威增量、真实障碍和有限回放；协议变更再扩大到双端兼容验证 |

流送先于到达的工程参照：[Epic World Partition](https://dev.epicgames.com/documentation/en-us/unreal-engine/world-partition-in-unreal-engine)。这里只借鉴 loading source 与预加载职责，**不引入 UE World Partition 作为第二套体素权威**。

## 产物、复现命令与未验证项

产物目录：`.demo/observe/ortutol-walk-audit-20261219/`。

- `production-filtered.log`：70分钟范围内按关键事件过滤，451行；三次邻窗请求始于403、414、434行。
- `production-window-detail.log`：05:41–05:51 UTC 关键词采样，取最后18000行；不是完整无截断服务器日志。
- `production-movement.log`：05:48–05:50 UTC 窗口、属性、contact等事件；当前info级没有逐输入/逐位置证据。
- `production-scene.txt`：实际生产 Scene2、拓扑和事后资源配置。
- `analyze.py` / `analysis.json`：完全离线的窗口配对和数值复算，无网络、无服务端启动。

```powershell
python .demo/observe/ortutol-walk-audit-20261219/analyze.py
```

只读远端日志原始采集命令（SSH连接已退出）：

```sh
docker logs --since 70m voxim_qinglan-app-1 2>&1 | grep -E 'collision_window|canonical_snapshot|canonical_feed|voxel_prepare|voxel_serve_item|voxel_page_load|voxel_residency|voxim_session|movement_tick|tick_overrun|input_expired' | tail -10000
docker logs --since 2026-12-20T05:48:00Z --until 2026-12-20T05:50:00Z voxim_qinglan-app-1 2>&1 | grep -E 'region_tick|voxel_property_batch|voxel_window_|movement_embedded|movement_geometry|input_start|movement_contact' | tail -2000
docker exec voxim_qinglan-app-1 cat /demo-20261204/topology.json /demo-20261204/scene-2.json
```

初次只读排查未运行：新客户端复现、性能压测、服务端/客户端构建与功能测试。未闭合：本次用户逐帧停步的直接关联、线上r5准确源码身份、改前服务端剩余等待的完整细分。以下修复与实测单独记录。

## 修复与分阶段验证

已实现碰撞／属性同切点分开发送、逐区域载荷回填失效、按整件输入回填几何、碰撞投影比较归一化世界前缀seq、Player异步差分构建，以及客户端未变chunk与历史native复用。没有新增生产重试、自愈或未知数据兜底，未改冻结协议样本。

- World/Feed/投影相关回归 **40/40**；最小反例已记录分离属性的改前红、无关提交使缓存失效的改前红，相关编辑仍拒绝旧结果，split期间真实编辑严格验证window→properties→delta顺序。
- Player关联回归 **20/20**；另补真实Player构建途中seal/import与正常stop清理 **2/2**。延迟构建替身仅证明owner持续响应与FIFO语义，不代表城市耗时。
- 客户端两个改前重复构建反例失败；修复后M1 WindowReuse/Prediction/CollisionTimeline/ClientEntry **65/65**，missing/unexpected均0。Native正式online_ffi **3/3**。
- 服务端、客户端分别独立审查。审查中发现并修正世界seq打失效碰撞投影缓存、碰撞专用路径多做几何输入捕获、测试暂停/恢复进程归属问题；补齐构建途中实际移交与任务退出反例。
- 客户端历史native增加了Rapier容器/BVH保留，长路线必须测RSS与版本退休；不以ArtifactBytes下降冒充总内存改善。

实跑准备及失败均保留于 `.demo/observe/ortutol-walk-fix-20261220/`。原12/8城市副本缺完整基底、粗层混有MapExtent=4；run-01在行走前触发当前MapExtent=2的尺寸断言，不能计移动验证。改用2026-12-20只读pg_dump取得的生产一致性数据库、生产不可变基底与发布定义；复制生产主世界系统目录范围，未将其他独立内容版本的Fine目录混入该世界。匹配现有生产驻留压力参数3072MB，保留本轮12GiB进程树资源上限。副本NPC通过现有公开注册表API停用，避免测试调用外部模型；三Scene分界1280/1408仅为测试配置。原生产和原旧副本均不改。

### run-02 新发现与后续切片

服务端两次请求→安装为1.183/1.450秒，后台构建173/237ms，owner安装均2µs；Scene1→2的cut/resumed输入号4859→4860、模拟tick12561→12562连续，移交约381ms。

但客户端frame893→894间隔7.636秒。该帧补录458个序号，其中已确认前缀不再积分，其后仍从旧状态沿旧采样轴预测，冲到1277.72；后续ACK4301记录raw_error=54.448m。另有9.011秒长帧。测试未完成，累计预测路径不能作为真实路线成绩。

`replay.command`原来经异步日志队列、B5到点记录为同步日志，外层时间和文件行顺序会错位；第一段实际上成功，随后第二段超时。测试驱动已补采样时wall/engine_frame及目标/起点时刻；超时释放键并立即终止后续步骤，不改10秒或20cm门槛。

输入补录放大器已定位：PendingAck只保首个，后续更新ACK直接丢弃；碰撞就绪后从过旧锚点重放大量已经由权威处理的输入。最小决策为保留首个固定fence目标及最新ACK两个有界样本，避免确认饥饿又不丢最新事实；预测是否等待直接从待接纳ACK的SimulationTick与CurrentTick派生，墙钟采样序号仍按原60Hz记录，不跳号、不改dt、不引入额外超时/恢复状态。正常预测领先ACK时仍按原已知域前进。依据为既有M2a固定fence契约及[已确认状态只重放未处理后缀](https://www.gabrielgambetta.com/client-side-prediction-server-reconciliation.html)原则，不照搬其他引擎的变dt批次。

7–9秒长帧的具体owner还需CPU/GPU/任务Trace。`GGameThreadTime`扣除了等待，Actor GT统计不能排除完整帧停顿；诊断轮与最终性能轮分开。共享Voxim目录另有前厅任务持续修改并曾破坏构建，因此客户端后续在 `../Voxim-walk-fix-20261220` 的同一HEAD加本任务变更上构建，最终只同步本任务拥有的文件，不覆盖其他工作。

### long-06 移交输入接纳切片（实施前决策）

此前独占 GPU 的 `profile-04` 两段诊断路线共约 53m，CPU/GPU trace 的完整 FrameLoop 最大 117.860ms，
p95 26.073ms，未重现 run-02 的 7–9 秒长帧。它不能区分此前其他渲染争用与并行 UI 修改各自的贡献，
也不能代替后续长路线。客户端首个固定 ACK 加最新 ACK 的实现经过健康预测领先场景复核，
最终 Prediction / Transfer / WindowReuse / 行走超时 harness 共 61 项通过；该修复已同步回主客户端目录。

World canonical 编码任务另发现整个 World state 被闭包捕获，每个并发编码进程复制大堆。
改为 owner 按区域冻结现有 serve_input，复用原编码函数；最小 worker 堆反例由 13,819,864 B 降至 2,840 B。
25 项直接测试、8 项关联集成和 1 项 Fine 边界通过；城市三 Scene 启动采样峰值约 5.25GiB，
先前失败为 14.46GiB 触发原 12GiB 守护上限。未扩大上限、强制 GC 或新增缓存兜底。

`long-05` 只遇到其他 UE 构建占据全局 UBT 锁，未开始移动，不计作行为验收。
`long-06` 的 88 段目标全部到达，计划路线 1,845.923m、实际测量 237.288s，
Scene 为 1→2→3→2→1→2→3→2→1；14,238 条输入样本中预测暂停为 0。
帧间隔 p95/p99/max 为 19.096/47.417/155.652ms；28 个窗口的服务端请求→安装 p95/max 为 2.300/2.467s，
owner 安装 p95/max 为 3/9µs。客户端只完成 27 个窗口，最后一个在测量结束后到达并在退出前未驻留，
原报告保持 incomplete；后续恢复既有 harness 默认 5 秒收尾期，只用于已发出窗口交付，不扩大移动测量时段。
行走期客户端 RSS 峰值约 8.68GiB，服务进程树约 3.94GiB；客户端 UDP 2、服务端 24，清理后本轮占用为 0。
1,912.9m 是客户端预测轨迹累计值，不能作为权威路程。以下移交纠偏阻止本轮整体体验验收。

88段普通行走和8次Scene身份移交完成，但8次新epoch均出现0.785–3.849m ACK纠偏。Gate在seal/prepare/commit中同步等待，quicer消息不携带原到达戳，恢复后才采now；目标Player还会在claim/persist等待结束后立即追帧，抢在邮箱内合法输入之前最终处理槽。不能以输入号连续或predicted=0为零宣称丝滑。

- Gate继续独占入站时间和路由，使用OTP `:gen_server.send_request/check_response`调用Player seal与Session prepare/commit的公开异步入口，caller仍是Gate。禁止Task包装这些有caller身份和同发送者顺序要求的调用。
- seal/prepare期间每个已解码InputBatch一次冻结`{node, monotonic_us, server_us}`，原样FIFO运输到目标`Player.input/4`；不做第二套InputSlots接纳、去重或冲突规约。暂存字节与现有出站reliable队列共用16MiB连接预算，不新增配置。既有transfer_ready_timeout覆盖整个异步移交，关闭/超时释放alias、队列及目标预留。
- 装备准备使用单个Gate生命周期内的临时Task，context在Gate构造、sink仍指向Gate；Session调用仍由Gate发起。已有冷编辑反例证明装备排入串行edit_worker会让移交等待无关的慢编辑，因此不共享该运输队列。任务结果与停止清理沿 [Elixir Task 生命周期](https://hexdocs.pm/elixir/Task.html#module-async-and-await)，不新增任务池或重试。Player在claim/persist后保持prepared，最终激活消息排邮箱尾部，先处理已排队输入，再advance并回复。
- 不改变线协议、origin、固定60Hz、deadline、3tick hold、旧槽不可重写规则。正常缺包仍held→neutral，真实迟到仍拒绝。
- 最小红例：Gate seal/prepare/装备/commit屏障中仍接纳输入，释放后ingress早于屏障；合法重复/冲突批完整保留；预算超限与等待超时清理；真实Session证明异步caller仍是Gate；真实prepared Player在body claim等待期间已有合法输入先于激活追帧消费。只启动必要模块，不启动网络。通过后才做同一长路线8次实际移交复验。

依据：[OTP异步GenServer请求](https://www.erlang.org/doc/apps/stdlib/gen_server.html#send_request/2)和[同发送者信号顺序](https://www.erlang.org/doc/system/ref_man_processes.html#signals)。改动owner为Gate连接、WorldServer.Session公开请求边界和Player激活生命周期；InputSlots算法保持不变。阶段证据保存在`.demo/observe/ortutol-walk-fix-20261220/`。

Player 最小反例改前误替代 6 槽，改后为 0；4 项激活生命周期和相关 5 个文件共 30 项通过。
Gate 最小反例改前在 seal 屏障内不能响应 500ms 的状态查询，改后四个等待点持续收输入且保持原 ingress。
独立审查发现并修正 fresh 身份在 commit 回复前发出的关闭通知被丢弃，另补装备任务取消、异常与旧编辑任务存活反例。
最终 Gate 生命周期 14、既有 M4a 11、Session 6 项通过；M4a 文件中另 94 项未选，不计通过。
复跑为 WSL 执行 `bash .demo/observe/ortutol-walk-fix-20261220/test-handoff-gate-session.sh <新的输出目录>`；
本轮证据在 `handoff-verification-final/`。独立审查放行代码，但不以这些替身测试替代真实路线。

### long-07 联合验收配置

服务端基线 `a1f34508bd719a2317328209e973aab153c43407` 加本轮修复，客户端隔离树基线
`ac37610f8fc27ec2f0a8f7138240c15d8731f4e5` 加本轮修复；运行前补丁与摘要分别保存为
`long-07-source-{server,client}.patch`、`long-07-source.json`，实际客户端二进制身份由 harness manifest 记录。
正式 release 经 `build-release.sh` 在 WSL 重新构建，退出 0，日志 `release-handoff-build.log`。
三 Scene 已加载同一生产副本，未修改公网；只在三个测试 VM 使用官方
[Logger 模块级配置](https://hexdocs.pm/logger/Logger.html#put_module_level/2) 开启 Player 原有 debug 输入事件，
其余模块仍为 info。配置命令见 `enable-player-input-observation.exs`，实际输出在 `long-07-player-debug.log`。
额外输入观测成本计入此次样本，不能把不同日志配置当严格同条件性能对照。

本轮仍为单真实 RHI 客户端、单连接、原 88 段路线及 600 秒客户端总上限，服务器守护最多 900 秒、12GiB 进程树上限。
GPU 和 UE 全局构建锁已向实际占用者协调；结束由驱动清理自己的 UE、release、PG，并保存双端 UDP 基线和运行采样。

### long-07 失败与后续范围

本轮到达 40/88 个目标，第 41 段未闭合，第四次 Scene 2→1 提交前连接关闭，不能验收完整路线。
前三次移交共 106 个恢复槽全部 `received_once`，轴和动作与客户端原输入一致，首个新 epoch ACK 的
raw/replay 误差均为 0，substituted 水位 434 没有新增。第四次目标已经收到 198 条 arrival（197 accepted、
1 条 late 冗余），但无积分、transfer_resumed 或新 ACK。客户端 08:38:26.914 UTC 记录
`QUIC closed status=0 app=0`，随后 session_end reason=3，harness 按既有故障规则中断。
服务端没有 mmo_session_closed / transfer_failed，流 DOWN 与 Scene 清理 reason=2 是结果，不能当成重复登录根因。

独立代码排查发现异步 commit 后的请求归属竞态：客户端 Ready 后立即发出新 Scene 的 mechanism subscribe，
Gate 此时 `state.player/state.identity` 尚指旧 owner，串行编辑 worker 冻结了旧 context。
`Intent.execute → Player.tool_context` 可能撞上旧 Player 退场，进程调用退出沿链接终止 Gate。
前三次同类请求在旧 Player 尚活时返回 invalid_state；第四次该请求只有 ingress、没有完成日志。
下一切片先用正常订阅入口写最小反例，再修复请求的自然 FIFO 和 owner 切换；不以吞掉 noproc、重试、
放宽输入截止或永久返回 invalid_state 代替修复。日志本身尚不足以单独证明具体调用的退出原因。

独立审查随后找到现有双端契约的精确入口：客户端 `FVoxelGateSession::SubscribeMechanismsAfterReady`
把 Ready 后同一 control 流的 TimeProbe / TimeReply 作为移交已提交屏障，再从独立 voxel 流订阅。
Gate 异步等待期间提前把 TimeProbe 发给旧 Player，破坏了该既有屏障。修复切片恢复 Ready 后普通可靠请求
在 commit 完成后处理的自然顺序，包括 TimeProbe；移动 InputBatch 仍先匹配并即时转发。
运输缓冲沿同一连接预算，不添加新的确认协议，不改客户端屏障、输入截止、路线或容差。

产物：`long-07/walk-analysis.json` 为 incomplete；独立 `handoff-input-audit-20261220T084139948339Z.json` 为 failed，
实际 4 / 配对 3 / 预期 8。审计器 9 个离线反例通过；未闭合移交也保留在报告中。驱动退出 1，
所有自身 UE / release / PG 已清理，guard returncode=0、reason=null、owned UDP=0，未触发资源上限。
GPU/构建窗口已经归还，修复后另开新输出目录重跑原路线。

### postReady 修复的红绿与复核

`post-ready-barrier-red.log` 中两项明确失败：TimeProbe 在 commit 前已到旧身份；装备通知未刷新。
修复后 control 消息仅解码一次并暂存合法值，voxel 暂存原帧，内部通知与外部帧按接收顺序运输；
只有 InputBatch、Ready 和 SessionEnd 保持即时处理。commit 先切新身份，再经原入口顺序处理，
首帧拒绝关闭后清空剩余队列。未知身份没有放宽；fresh 身份的正常退出仍立即清理。

`tool-context-retired-red.log` 通过真实 Intent 入口复现旧 PID 的 noproc；最终只将 tool_context 明确退休
（noproc/normal/shutdown）归为原 invalid_state，不联系新 owner、不执行第二次 World 工作、不重试。
未知错误和真实 5 秒调用超时继续传播，其余 Player API 保持原语义。

相关结果：Gate 生命周期 20/20、M4a 12/12（94 未选）、Session 6/6；Player 新生命周期 5 加既有 Intent 6，
共 11/11。产物 `post-ready-lifecycle.log`、`post-ready-m4a-final.log`、`tool-context-retired-regression.log`。
独立审查逐项核对原屏障、字节预算、通知、关闭短路和旧付费请求不重绑，未发现确定阻塞缺陷。
`release-barrier-build.log` 记录 WSL prod 正式 release 构建退出 0；以上仍不代替下一轮 88 段真实路线。

## 最终真实路线：long-08

**连续行走行为在本轮生产数据副本中完成；严格全量诊断仍为 incomplete，公网未部署。**
实际经过 `1→2→3→2→1→2→3→2→1`，88/88 个目标全部到达，测量 233.788925 秒，
计划路线 1,845.923m。全程通过正常移动输入行走，未传送或放宽 10 秒 / 20cm 判定。
本轮属同一自有隔离副本修复套件，使用新账号；未手工回填在线权威状态。服务端来源补丁为
`long-08-source-server.patch`，客户端二进制与 long-07 相同，来源身份见 `long-08-source.json` 和运行 manifest。

| 已直接观察的事实 | long-08 结果 |
|---|---|
| 输入样本与预测暂停 | 14,028 条；暂停 0；持续输入静止区间 0 |
| 跨区 | 8 次客户端移交；8 次首次 ACK 的 raw/replay 误差均为 0 |
| 全行走段 ACK | 4,277 个可比较样本；最大误差 0.000003922m；substituted 水位始终为 280，未新增 |
| 客户端提交帧间隔 | 13,410 个间隔；p50 16.680ms / p95 18.687ms / p99 45.105ms / max 108.251ms |
| 换窗交付 | 28 次 received / installed / client begin / resident 一一对应，R 连续 2..29，N 单调；最后一窗在行走结束后 123.296ms 完成 |
| 完整请求链时延 | 有 request 记录的 27 窗：中位 920.117ms / p95 1749.760ms / max 2383.803ms；另一窗不补算 |
| Player 碰撞安装 | 28 窗中位 2µs / p95 8µs / max 230µs；后台 native 构建 max 266.083ms，未移回输入回调 |
| 内存采样峰值 | 服务启动全段 5.313GiB、行走期 4.299GiB；UE 8.922GiB。采样峰值不等于瞬时上界 |
| UDP | 行走期客户端 2、服务端 24，均稳定；结束本轮 owned=0 |
| 客户端退出 | 正常 ClientLeave；驱动退出 0、replay_completed |
| 本轮清理 | UE、release、PG 已退出；guard reason=null / returncode=0；owned UDP=0 |

`client_prediction_distance_m=1863.945` 是客户端轨迹累计，不称为独立权威里程。
第 22 / 44 / 66 段的三个低目标进展候选均紧接折返：输入轴已反向，原速度连续减速穿零后反向，
位置持续变化且 ACK 一致；它们不是预测停步或空气墙。p99 和最大帧间隔仍保留，不能把 p95 数值写成每帧恒定 60fps，
也不把提交时刻冒充显示器实际呈现延迟。

### 独立复核与证据缺口

独立输入审计见 `long-08/handoff-final-review.md`、`handoff-direct-evidence.json`，
独立窗口/资源审计见 `independent-server-review.json`，主会话客户端复核见 `root-client-review.json`。
8 次移交恢复前缀共 307 槽，实际有 selection 记录的 228 槽
全部 received 且轴/动作逐条一致；第 4 次缺 5 槽、第 8 次缺 74 槽，并缺对应两条 transfer_resumed。
另外一笔窗口缺原始 request 日志，Gate commit 日志只有 7 条，第 8 条也缺失；第 8 次仍有新身份 ACK 和
提交屏障后的正常订阅结果，不能拿这些结果补造日志。缺口在未裁剪源日志也存在，不是身份配对规则可修复的问题。
因此原 `walk-analysis.json`、严格移交审计和其非零诊断退出码保留，不跳过、补写或把缺日志计作通过。

同一 release 的实际启动 handler 配置为 burst 500 条 / 1000ms、sync queue 10 / drop 200 / flush 1000，
见 `release-logger-default.log`（通过 release eval 读取，未启动项目应用或网络服务）；本轮只增加 Player 模块 debug，
未修改 handler。该配置支持限流造成高频诊断缺口的解释，但不足以重建缺失事件或证明每条具体丢弃原因。
六次完整记录的 cut→resume 可报实测值，另两次精确时延与逐槽完整性保持未验证。
28 个窗口的服务端完整 PropertyBatch（加初始共 29 批）均有发送记录，客户端属性收妥未独立逐批记录；
只将 28 个碰撞窗口驻留计作完整交付。未采集 CPU 利用率或显示器实际呈现时延，不从安装耗时推断整机 CPU 降幅。

本次完成结论限定为：根因代码修复、独立代码审查，以及上述单客户端实际路线的行为结果。
不扩为公网网络、多玩家容量、跨主机时钟、故障接管、完整画面质量或打包分发验收。
公网青岚仍运行原版本；本轮 native 接口导致 kernel 身份更新，发布时客户端和服务端必须使用匹配构建。

### 复现与复判命令

以下使用本轮已经准备好的隔离生产副本和匹配客户端；运行前仍须协调 GPU / UE 构建锁，输出目录每次取新名字。

```powershell
wsl -d Ubuntu-22.04 --exec bash /mnt/d/hemifuture/ex_mmo_cluster/.demo/observe/ortutol-walk-fix-20261220/build-release.sh
python .demo/observe/ortutol-walk-fix-20261220/server/native-server.py start
Get-Content .demo/observe/ortutol-walk-fix-20261220/enable-player-input-observation.exs -Encoding utf8 | python .demo/observe/ortutol-walk-fix-20261220/server/native-server.py rpc
python .demo/observe/ortutol-walk-fix-20261220/run_walk.py --run <新的运行名>
```

`run_walk.py` 的 finally 清理自身 UE / release / PG 并保存资源记录。离线复判保留原报告，单独输出新文件：

```powershell
python .demo/observe/ortutol-walk-fix-20261220/analyze_walk.py .demo/observe/ortutol-walk-fix-20261220/long-08 --output .demo/observe/ortutol-walk-fix-20261220/long-08/new-walk-review.json
python .demo/observe/ortutol-walk-fix-20261220/audit_handoff_inputs.py .demo/observe/ortutol-walk-fix-20261220/long-08
```

当前诊断退出非零表示上述已保留的证据缺口，不与实际路线完成或驱动退出 0 混为一谈。

## 公网 2-vCPU 发版实测闭合（`r1` → `r2` → `r3` → `r4`）

以下为上线生产服务器（`192.144.200.208`，2 vCPU / 8 GiB，两 Scene `X=41` 拓扑）后的连续迭代与公网实测证据；历次失败与中断轮次均原样保留。完整发布明细同时见 `../Voxim/Docs/Playtest/release-20261220-qinglan.md`。

| 轮次 / 版本 | 服务端提交 / 镜像 | 客户端提交 / 版本 | 实测结果 | 暴露问题与处置 |
|---|---|---|---|---|
| `public-city-long-02` (`r1`) | `a8768d9e` / `20261220-qinglan` | `96237795` / `20261220-qinglan` | 接入 9/18 段后崩溃，原 88 段未执行 | ① 首个冷滑窗 `6.230s` 致 `2.182s` 空气墙停步；② `FMmoPrediction::RelocationWaits()` 跨 Scene 传送后未清理陈旧 `Relocation` 触发空指针崩溃（同源触发 60s `relocated=false`）。 |
| `public-city-long-03` (`r2`) | `2aa3fa89` / `20261220-qinglan-r2` | `d684b3f3` / `20261220-qinglan-r2` | 接入 18/18 完成（`53.084s`，0 崩溃），未执行 88 段 | 客户端崩溃闭合；但双核冷滑窗仍达 **12.49–13.38s**（`leg 9 = 9.532s`）。日志与 WSL 微基准定位出 5 项双核服务端残余瓶颈。 |
| `public-city-long-04` (`r3`) | `e6d90d5f` / `20261220-qinglan-r3` | `d684b3f3` / `20261220-qinglan-r2` | 青岚登录 `36s`（`W00 e2e=326ms`），600s 停止未离青岚 | 地图卡片标题折行使「传送」按钮下移至 `(1226, 312)` 致点击落空；奥尔图托尔保持 100% 冷态。 |
| **`public-city-long-05` (`r3`)** | **`e6d90d5f` / `20261220-qinglan-r3`** | **`d684b3f3` / `20261220-qinglan-r2`** | **冷接入 19/19（`38.131s`）+ 原 88/88 路线（`1,845.923 m`，`239.199s`）一次走通** | **0 崩溃、0 腿超时、0 ACK 误差、0 `predicted=0`；32 个滑窗 p50 `580.7 ms`（较改前 11–23s 降 20×+）；诚实检出 `W17`/`W31` 两次 `180–229 ms` 短边界停顿与冷传送 60s 揭幕超时残余项。** |
| `public-city-long-06` (`r4`) | `64e85648` / `20261220-qinglan-r4` | `d684b3f3` / `20261220-qinglan-r2` | 冷青岚登录 `47.629s` ready / `48.733s` done（`feed_sent 233.5 ms`、`pulls=1` `9.1 ms`），未离青岚 | 0 ms 鼠标点击未触发地图按钮 hover；600s `bounded_stop`，奥尔图托尔保持 100% 冷态。 |
| **`public-city-long-07` (`r4`)** | **`64e85648` / `20261220-qinglan-r4`** | **`d684b3f3` / `20261220-qinglan-r2`** | **冷奥尔图托尔 `relocated 29.746s` / `progress 98.0%`；冷接入 19/19（`36.085s`）+ 主路线前 21/88（`53.965s`）全程 `0` 停顿（第 22 段窗口失焦中断）** | **S1–S4 全部兑现：空页查询 `258 → 0`、`feed_input` `4,842ms → 0.09–27.1ms`、冷传送 345 区 details `23.8s → 4.00s`、`access/route` 0 停顿（`max_zero_disp 0.0ms`）；同时暴露出被遮蔽的下一层瓶颈（真页 `stage_us 19.67s` + 每窗 `33.9 MiB` `PropertyBatch` zlib 压缩 `1.8–2.9s`）。** |
| **`public-city-long-08` (`r5`)** | **`ef64b1ec` / `20261220-qinglan-r5`** | **`d684b3f3` / `20261220-qinglan-r2`** | **冷奥尔图托尔 `relocated 25.450s`（`-4.30s`）；冷接入 19/19（`37.754s`）+ 完整 88/88 主路线（`1,845.923 m`，`234.266s`）全程 `0` 停顿一次走通** | **首次在双核公网以 `0` 停顿（`max_zero_disp 0.0ms`）、`0` ACK 误差、`0` `predicted=0` 跑通全部 19+88 段（`2,131.31 m`、`16,307` 持键样本）；32 滑窗 `sum p50 1,544.8 ms`、`>4.0s` 为 `0/32`；冷页 `closure 1,466→197ms`、`stage 19.67→14.74s`；诚实保留冷传送后半程 HTTP 粗层编码（`L1–L3 16.77s / 总 20.09s`）致 `60.008s` 擦边揭幕超时（`progress 96.2%`、`60.610s` 完成）与峰值期间 `5` 次 `mob_world_unavailable` 超时日志。** |

### `r3` 服务端 5 项双核瓶颈根因修复（提交 `e6d90d5f`）

1. **批量装页快路径**：`Canonical.put_*_loaded`、`Edits.put_overlay_loaded/3` 与 `Pages.snapshot_chunk/3` 消除装页期间逐格 60-key map 拷贝与废弃脏标记（WSL 65k 格：`stage_macro` 200ms → 68ms、`stage_overlay` 99ms → 74ms；公网 2,748 次 `voxel_page_stage` p50 `0.4 ms` / p95 `32.9 ms`）。
2. **可抢占延迟属性构造**：`CanonicalFeed` 将延迟 `WindowSnapshot.build_properties/3` 移入受监控子任务，新滑窗到达立即终止过时任务、清理延迟 `{:property_worker, _, _}` 并按原 FIFO 发送 `S1+1..S2` 增量，不再阻塞下一滑窗。
3. **属性冻结与编码裁剪**：`WindowSnapshot.freeze_properties/3` 裁剪覆盖表、跳过无用索引，`MmoContracts.Voxel.Codec.encode_default_macro_property_state/13` 提供未损毁宏格直编路径（WSL 65k 格：`build_props` 572ms → 227ms）。
4. **干液体快速判定与 `liquid_checked` 透传**：`Payloads.region_materials/3` 跳过整区完整解包，仅收集液体覆盖计算摘要；`Liquids.adopt_liquid_regions_with_checked/2` + `PageLoad` 透传并在编辑/失效时清除（WSL 65k 覆盖：`104ms → 10ms`；公网 431 次 `adopt_us` p50 `0.0 ms` / p95 `0.1 ms` / max `71.6 ms`）。
5. **索引化 Canopy / Details 与分批 HTTP 缺页**：`Canopy.candidates/2` 与 `Payloads.span_macro_owners/3` 改走 `macro_region_owners`/`macro_owner_cells` 索引（消除 125k 双扫），`World.serve/2` 缺页按 8 个 region 分批（公网 2,436 次 `voxel_serve_prepare` p50 `0.0 ms` / p95 `72.9 ms`）。

红绿验证与独立审查：`voxel_region` 66/66、`mmo_contracts` 404/404、`mix compile --warnings-as-errors` 0 警告；独立只读审查发现并全部补红绿修复 3 项阻塞问题（`liquid_checked` 编辑/湿态/冷缺失陈旧、液体基线掩码丢失、`CanonicalFeed` 抢占后迟到消息滞留邮箱）及 5 项非阻塞改进。

### `public-city-long-05` 公网关键实测数据与残余项

- **路线与移动行为**：
  - `public-city-access-05`：19/19 段、`289.165 m`、`38.131 s`（平均 `7.583 m/s`），`2,290` 持键样本 `predicted=0` 为 `0`，`>=150ms` 静止 `0` 次，`747` 条 ACK 误差恒 `0`。
  - `public-city-route-05`（未改动 `route-plan.json`，SHA256 `e38e6a5bb5661b3dd1f907db8efa86a3c41976117c308d3d020ef58df31eb60b`）：**88/88 段、`1,845.923 m`、`239.199 s`**（平均 `7.717 m/s`，最长单段 `5.084 s`），`14,362` 持键样本 `predicted=0` 为 `0`，`4,302` 条 ACK（全会话 `10,017` 条）`max_raw_err_m = 0.000000000`、`max_replay_delta_m = 0.000000000`、`substituted` 增量 `0`。
  - 客户端帧间隔（`24,051` 帧）：`p50 = 9.12 ms`、`p95 = 14.86 ms`、`p99 = 35.42 ms`、`p99.9 = 68.86 ms`、`max = 110.73 ms`。
- **滑窗与资源表现**：
  - 全 32 个奥尔图托尔滑窗（`W02..W33`）：服务端 `stream_request→stream_sent` **`min 230.9 ms` / `p50 580.7 ms` / `p95 3,579.6 ms` / `max 3,688.3 ms`**；客户端全 33 窗 `B3 window_resident`：`resident_ms max = 0.009 ms`、`apply_ms p50 = 0.380 ms / max = 0.887 ms`。
  - 服务端 116 个资源样本：`restarts=0`、`oom=false`、cgroup `memory_events` 全 0、容器日志 `[error]` 为 `0`；`memory_current` `833.1 → 峰 3,517.2 → 末 2,123.4 MiB`（`memory_peak = 3,916.5 / 4,600.0 MiB`）、`cpu_single_core` p50 `63.3%` / max `154.9%`、`quic_port_20003_endpoints` 恒为 `2`；客户端 UDP `147 → 145` 回到基线，零残留进程。
- **诚实保留的残余项与未验证项**：
  1. **2/32 滑窗尾延迟微顿**：`W17`（`3,688.3 ms`，Leg 38）与 `W31`（`3,579.6 ms`，Leg 82）两次西行进入 `{{19,4,-22},{22,7,-19}}` 时，双核宿主机叠加 HTTP 预取 `voxel_page_stage`（448–498 ms）与热核步进竞争，导致到达 `x = 1296.005`（`1280 + 16m` 内缩边界）时各短停 **`229.2 ms`（14 tick）与 `180.0 ms`（11 tick）** 后平滑续行（其余 30/32 滑窗 0 停顿）。
  2. **冷态长距信标传送揭幕超时**：`ortutol_plaza` 冷传送 `W01 e2e = 14.165 s`、`relocated = 34.127 s`，仍于 `60.017 s` 触发 `travel.loading_timeout`（`progress = 0.845`，`60.624 s` 揭幕完成）。
  3. **未验证范围**：音频静音未测、macOS 旧版不兼容未测、多人并发与公网三 Scene 移交未测。

### `r4` 服务端 4 项残余根因修复与公网实测（提交 `64e85648`）

针对 `r3` 暴露的 4 个热点（空心邻区 `with_existing_details` 125k 扫表、空页重复 DB 读、524 次串行 `{:window_input, ...}` GenServer.call 阻塞、`put_structure_loaded`/空缓存失效开销），按极简/DRY/SSOT 实施 S1–S4（零协议/kernel 变更，客户端保持 `r2`）：

1. **S1 邻区 1-格边界探测 + `:maps.fold`**：`Payloads.with_existing_details/2`（`level: 0`）与 `span_macro_owners/2` 复用单一尾递归边界探测 `probe_x/y/z` + `:maps.fold`（`reduce_neighbor_span/5`），邻区表规模大于 1-格边界（面 4096 / 边 64 / 角 1）时只探测边界格；中心区直接消费，`span_attachments/2` 改用 `:maps.fold`；同步修复 `Log.checkpoint_input/1` 补入 `:refined_region_owners`（WSL 微基准空心+6 密邻：`59 ms → 4.6 ms`，`12.7×`）。
2. **S2 持久化页键索引 `persisted_pages`**：`Pages.persisted_keys/1` 与 `PageStore`/`OverlayLog.File` 精确双射；`restore_pages/1` 一次性载入已持久化页集合，`PageCut.published/3` 与 `World.init` 的 `PageCut.publish_now/1` 原子增量更新；`PageLoad.resolve_missing/2` 与 `resolve_need/5` 直接将已知未持久化空页标为驻留，零 DB 空读。
3. **S3 只读 ETS 窗口快照视图**：`World` 拥有 `:protected, read_concurrency: true` ETS 表 `snapshot_ets`（`:collision` / `:properties` 子键），`WindowSnapshot.freeze_view/3` 与 `freeze_properties_view/3` 发布视图，`CanonicalFeed` 以单次 `:ets.lookup` 替代 65–524 次串行 `GenServer.call`，于 `:window_finished` 与订阅者/feed `:DOWN` 时回收，并删除失效的 `:window_input` 分支。
4. **S4 结构装载快路径与空缓存短路**：`Canonical.put_structure_loaded/3` 以 C 层 `Map.merge`/`MapSet.union` 跳过 `Pages.mark`；`Pages.invalidate_keys/2` 与 `PageLoad.invalidate_payload/2` 在缓存与在途快照为空时跳过 L1..L5 粗层展开。

- **最小红绿与独立审查**：4 项最小反例改前红、改后绿（`window_snapshot_test.exs:864`、`page_on_demand_test.exs:1100`、`collision_source_test.exs:673`、`page_stage_bulk_test.exs:226`），`mix compile --warnings-as-errors` 0 警告；独立只读审查查出并修复 2 项阻塞（`world.ex:1808` `publish_now` 补更新 `persisted_pages`、`log.ex:377` 补 `:refined_region_owners`）。
- **上线与切换证据（`.demo/observe/ortutol-release-20261220-r4/`）**：
  - 镜像 `voxim-server:20261220-qinglan-r4`（远端 OCI ID `sha256:50565580948da0f9837ae7467a2c9d1f1f19e2c9979b7753677398aaff66b02a`），于 `2026-12-20T15:39:42Z` 无回滚切换（耗时 `84.01s`，restarts=0、OOM=false、4 份停机校验备份于 `/data/voxim_qinglan/releases/20261220-qinglan-r4/backup-20261220T153839Z/`）。
- **公网实测（`public-city-long-06` + `public-city-long-07`）**：
  - **S1–S4 在真实双核公网全数兑现**：
    - 空页 `voxel_page_load_round`（`rows=0`）：`r3` `258` 轮（`4,241` 页、`17.39s`）→ **`r4` `0 / 72` 轮（100% 消除）**；
    - `CanonicalFeed` `feed_input`：`r3` `W00 4,842 ms` + 滑窗 `462–1,688 ms` → **`r4` 全 12 个奥尔图托尔窗 `0.09–27.11 ms`（12 窗合计 `70.99 ms`）**；
    - 冷传送 345 区 `voxel_payload_details` 合计：`r3` `23.8 s` → **`r4` `4.00 s`（`6.0×`）**；
    - 冷奥尔图托尔信标传送：`relocated` **`34.127s → 29.746s`（`-4.38s`）**，60s 进度 **`84.5% → 98.0%`**（仍于 `60.005s` 擦边触发 `travel.loading_timeout`，`60.616s` 揭幕完成，FPS 91）。
  - **步行与资源**：`public-city-access-07`（19/19，`285.447 m`，`36.085s`，均速 `7.910 m/s`）与 `public-city-route-07` 前 21/88 段（`428.535 m`，`53.965s`，均速 `7.941 m/s`）共 `5,396` 持键样本实现 **`0` 停顿（`max_zero_disp_dur_ms = 0.0 ms`）、`0` `predicted=0`、`0.0 m` ACK 误差、`0` `>100ms` 帧间隔**；第 22 段因游戏窗口失去前台焦点由 `normal_walk.py` 安全中止（`route-07` 保留为未完成，不冒称 88/88 通过）。服务端 79 样本：`restarts=0`、`oom=false`、容器 `[error]=0`、`memory_current 775.6–3,193.6 MiB`、`memory_peak 3,352.5 / 4,600 MiB`、`quic_port_20003_endpoints` 恒 `2`；结束后 0 残留进程、本机 UDP 114。
  - **新暴露的下一层瓶颈（此前被 S1–S4 遮蔽）**：
    1. **冷传送真实非空页 `stage_us = 19.67 s`（190 页、`decode = 8.16 s`）**：S2 清除空页后，190 个真实奥尔图托尔城建页的 `Pages.put_unit`/`index_loaded` 仍是冷传送 `29.7s` 的主要耗时。
    2. **每滑窗全量 `33.9 MiB` `PropertyBatch` 预编码与 zlib 压缩（`1.8–2.9 s/窗`、`W00 11.04 s`）**：虽 `feed_input` 已降至 `0.1 ms`、`properties_us` 已降至 `0.03 ms`，但 `Observation.compact_property_snapshot/3` 每换窗仍将 `~100k states + ~1.0M epochs`（`33.9 MiB`）重编码并以默认 zlib 压缩至 `~4.0 MiB`，使 `W07=3.87s` / `W08=3.66s` 仍紧贴 4s 提前量。

### `r5` 真实非空页装载与属性窗口流水线优化及公网实测（提交 `ef64b1ec`）

基于 `r4` 真实奥尔图托尔 SQL 转储实测剖析，针对冷页解码/闭包/装载与每窗属性冻结/编码热路径实施最小极简改动（零协议/kernel 变更，客户端保持 `r2`）：

1. **`OverlayLog.term/1` 一次性元数据模块加载**：以 `:persistent_term` 替代每行 VXP3 kind-0 重复调用 ~50 次 `Code.ensure_loaded/1`（消除冷装页期间 `620k+` `:code_server` 同步开销，WSL 446 覆盖行热态解码 `~440–528 ms → 6 ms`）。
2. **精细槽直读与单趟解包**：`RefinedSlots.owners/1`、`owners_into/2`（含单归属热路）直接扫描二进制跳过 `Enumerable`；`from_vxp3_packed/5` 单趟校验构建并由 `PageCodec.decode_refined_cells` 直调（净删 25 行，WSL `closure_add` `257 ms → 30 ms`）。
3. **非空页批量装载与内块 O(1) 快照**：`Canonical.put_refined_loaded/2` 冷态批量直装、`put_attachments_loaded/2` 单区单趟零列表直写、`Pages.put_unit(:attachments)` 对内块改走 `snapshot_attachments_chunk/3`、`Pages.index_loaded_damage/2` 批量合并新损毁行（WSL 精细 `Pages.stage` `99 ms → 29 ms`）。
4. **免合并属性视图冻结与直编**：`WindowSnapshot.freeze_properties_view/3` 保留 27 区 `macro_owner_regions`（跳过 100k–125k 格同步合并）、按 `overlay_regions` 裁剪覆盖、内区附件走 `attachment_region_aids` + C 层 `Map.merge`；`Observation.encode_compact_property_states/3` 与 `owned_macro_observations/3` 按区懒解包 `region_bases.cells` 并走统一 `emit_fast_macro` 路径（WSL `freeze_properties_view` 冷 `115 → 52 ms`、温 `31 → 16 ms`）。
5. **Rust `encode_epoch_chunks` O(N) 分桶直写 NIF**：`voxim_projection/src/lib.rs` 将 1M epoch 的 `O(N log N)` 排序 + 双次 20 MiB 拷贝改为按 chunk 分桶直写 `OwnedBinary`（兼容未排序/重复输入回退，WSL `epochs_nif` `101 ms → 51 ms`）。

- **最小红绿验证**：新增 `page_stage_bulk_test.exs` 与 `window_snapshot_test.exs` 最小反例（均改前红、改后绿）与 Rust 单元测试；验证 `cargo test --lib` 7/7、`mix compile --warnings-as-errors` 0 警告、`mix test --no-start test/page_stage_bulk_test.exs test/window_snapshot_test.exs test/epoch_chunk_test.exs` 33/33 全通过。
- **上线与切换证据（`.demo/observe/ortutol-release-20261220-r5/`）**：
  - 镜像 `voxim-server:20261220-qinglan-r5`（本地 `sha256:4c333dca…`、远端 OCI `sha256:852109577e17058648609c8389ec0a2a219fb4c57254de43bb521cd85c78e8de`；`image.tgz` `109,275,013 B`），于 **`2026-12-20T17:03:59Z` 无回滚切换成功**（耗时 `84.0s`，容器 `ac734d7066be…`，`restarts=0`、`oom=false`，4 份停机校验备份位于 `/data/voxim_qinglan/releases/20261220-qinglan-r5/backup-20261220T170239Z/`）。
- **公网实测（`public-city-long-08`，PID `103920`）**：
  - **完整 19/19 冷接入 + 88/88 主路线一次零停顿闭环**：
    - `public-city-access-08`：19/19 段、`285.387 m`、`37.754 s`（均速 `7.559 m/s`），`2,260` 持键样本 **`0` 停顿（`max_zero_disp 0.0 ms`）、`0` `predicted=0`、`693` 条 ACK 误差恒 `0`、`substituted` 增量 `0`**；
    - `public-city-route-08`（原未改 88 段 `route-plan.json`）：**88/88 段、`1,845.923 m`、`234.266 s`（均速 `7.880 m/s`，最长单段 `5.058 s`）**，`14,047` 持键样本（合计 `16,307` 样本 / `2,131.31 m`）实现 **`0` 停顿（`stalls_ge_150ms = 0`、`max_zero_disp_dur_ms = 0.0 ms`）、`0` `predicted=0`、`4,235` 条 ACK `max_raw_error_m = 0.0` / `max_replay_delta_m = 0.0` / `substituted_delta = 0`**；帧间隔 `p50 = 8.05 ms`（~124 FPS）、`p95 = 14.01 ms`、`p99 = 32.22 ms`、`max = 120.61 ms`；`0` 崩溃/断言/ensure。
  - **32 个奥尔图托尔滑窗（`W01..W32`）全量达标**：
    - `wsend` `p50 = 224.6 ms` / `max = 732.0 ms`；`feed_input` `0.08–22.81 ms`（33 窗合计 `122.90 ms`）；`feed_sent` `p50 = 1,198.6 ms` / `p95 = 2,472.6 ms` / `max = 3,369.9 ms`（较 `r4` 滑窗 `1.8–2.9s` 显著下降）；
    - 总耗时（`prep + wsend + feed`）：**`min 807.0 ms` / `p50 1,544.8 ms` / `p95 3,278.9 ms` / `max 3,826.6 ms`**，**`>4,000 ms` 为 `0 / 32`**（仅 `W03` 首访西区叠冷页加载达 `3,826.6 ms`）。
  - **冷奥尔图托尔信标传送与残余拆解**：
    - 空页 `voxel_page_load_round` 维持 `0 / 130` 轮；冷传送真实页 `closure_us` 由 `r4` `1,466.3 ms` 降至 **`196.6 ms`（`7.5×`）**、`decode_us` `8,157.6 → 6,734.2 ms`、`stage_us` `19,673.7 → 14,735.9 ms`（`-4.94 s`）；冷传送 344 区 HTTP `details` 合计由 `4.00 s` 降至 **`2.64 s`**；
    - **`relocated` 降至 `25.450 s`**（`r2 46.38s → r3 34.13s → r4 29.75s → r5 25.45s`，累计降 `20.9s`）；
    - 仍于 `60.008 s` 擦边触发 `travel.loading_timeout`（`relocated=true, progress=0.962`，`60.610 s` 揭幕完成，FPS 94）：实测日志定位后半程 `34.5 s` 的主因为冷 HTTP 344 区 `voxel_payload_encode` 合计 **`20.09 s` CPU**（墙钟 `17:08:51.7..17:09:31.1 = 39.32 s`，线载 `15.24 MiB`），其中 **`L1`（`6.12s`）+ `L2`（`7.14s`）+ `L3`（`3.51s`）粗层占 `16.77 s`（`83.5%`）**，单区最高达 `911.5 ms`（`L3 {2,0,-3}` `581.8 KiB`）。
  - **服务端资源与诚实异常记录**：105 采样，`restarts=0`、`oom=false`、`memory_current 667.0–3,462.1 MiB`、`memory_peak 3,711.3 / 4,600 MiB`、`cpu_single_core max 151.9%`、`quic_port_20003_endpoints` 恒 `2`；容器日志检出 **`5` 条 `mob_world_unavailable`（`:timeout` on `material_snapshot`）**，均发生在冷页/峰值滑窗期间，未导致重启或玩家停顿，已如实记录待后续治理。

### `r6` 冷信标 `<60s` 零超时收口：流式粗层编码与装页/热唤醒减负（提交 `f56e4127`）

针对 `r5` `public-city-long-08` 暴露的最后两段冷信标耗时（前半程 `World` 装页 `stage_us = 14.74 s` + `Thermal.touch_loaded` 扫 39 万静息水格；后半程 344 区 HTTP `L1–L3` 粗层 `Structure` 三重 `54 MiB` 展平拷贝 + 默认 zlib 耗时 `16.77 s`），按极简/DRY/SSOT 实施 `r6`（零协议/kernel 变更，客户端保持 `r2`）：

1. **零展平 `Structure` / `Payload` `iodata` + DirtyCpu 流式 SIMD `zlib-rs` & MD5**：
   - `MmoContracts.Voxel.Structure.encode_iodata/1` 与 `Payload.encode_iodata/4` 保持结构网格引用为 `iodata`，消除每粗层区 `3 × 54 MiB` 中间大二进制分配与拷贝；`Structure.valid?/1` 改为零列表分配尾递归校验；`Codec.pack_encoded_payload/8` 提取单一 VXR4..VXRF 头封装真值（DRY）。
   - `voxim_projection` 启用离线缓存内的 `flate2` `zlib-rs` SIMD 后端，新增 64 KiB 连续块合并的 `ProjectionNative.zlib_md5_iodata/2`（DirtyCpu NIF），单趟流式完成 RFC-1321 MD5 前 8 字节哈希与 RFC-1950 level-6 压缩（不膨胀公网 3.7 Mbps 带宽线字节）；`Payloads.encode_input/2` 对带 `structure` 的粗层载荷走该流式路径（WSL 51–53 MiB `L2/L3` 粗层编码 `236–278 ms → 155–158 ms`，线长反降 `4–6 KiB`）。
2. **装页批度、老年代堆下界与静息水格热唤醒快路径**：
   - `PageLoad` 暂存批度由 `64 KiB / 16 行` 提升至 `256 KiB / 64 行`，`World.start_link/1` 配置 `min_heap_size: 1_048_576` / `min_bin_vheap_size: 524_288`（~8 MB 年轻代），减少冷装页期间全表 HAMT 路径节点过早晋升 `old_heap`（WSL 奥尔图托尔全量装页 `World` 峰值堆由 `79.47M → 66.22M words`）。
   - `Canonical.put_liquid_loaded/2` 单区正量快路径与 `Edits.put_overlay_loaded/3` 增量 `Map.merge` 替代逐格 `Map.put`；`Thermal.touch_loaded/2` 对非气候区免去逐行 `Damage.macro/1` + `Climate.at/2` 分配，并对 `phase_energy_j > 0` 的静息液态水格（奥尔图托尔 `390,247 / 391,256` 行）代数短路 `phase_change_due?`（WSL `touch_loaded` `1,343 ms → 537–704 ms`）。
3. **单归属 `RefinedSlots` O(1) 缓存与纯碰撞快照瘦身**：
   - `RefinedSlots` 构造时单趟缓存单一归属者（99% 微格），使 `owners/1` 与 `owners_into/2` 在单归属格上 O(1) 零二进制重扫；`WindowSnapshot.freeze_view(..., include_properties: false)` 邻区边界改调 `owners_into/2` 且不再向 `snapshot_ets` 深拷贝 `:properties` 目录与 `:food_receipts`。

- **最小红绿验证**：先补 `mmo_contracts/payload_test.exs`、`voxel_region/page_stage_bulk_test.exs`、`voxel_region/window_snapshot_test.exs` 最小反例（确认改前红、改后绿）与 Rust `streaming_md5_and_zlib_sink_match_rfc1321_and_enforce_capacity` 单测；`cargo test --lib --offline` **8/8**、`mmo_contracts` `payload_test.exs` **9/9**、`voxel_region` `page_stage_bulk_test.exs` + `window_snapshot_test.exs` + `lazy_payload_cache_test.exs` **34/34**，`--warnings-as-errors` 0 警告。
- **上线与切换证据（`.demo/observe/ortutol-release-20261220-r6/`）**：
  - 镜像 `voxim-server:20261220-qinglan-r6`（本地 `sha256:a61273a6…`、远端 OCI `sha256:f14f0ed615337996cea49c034e080ed6b9ba6415ee9f257cacf837a68d21c657`；`image.tgz` `109,329,663 B`），于 **`2026-12-20T23:43:49Z` 无回滚切换成功**（耗时 `81.0 s`，容器 `fa011ecad7b4…`，`restarts=0`、`oom=false`，4 份停机校验备份位于 `/data/voxim_qinglan/releases/20261220-qinglan-r6/backup-20261220T234229Z/`）。
- **公网实测（`public-city-long-09`，PID `5972`）——冷信标 `<60s` 零超时 + 全路线零停顿双闭环**：
  - **冷青岚登录与冷奥尔图托尔信标传送双双零超时**：
    - 冷青岚登录：`ready = 36.210 s` / **`done = 37.311 s`**（较 `r5` `49.457 s` 缩短 **`12.15 s`**，FPS 172）；
    - 冷奥尔图托尔信标传送（2.0 km）：`view_override` **`16.457 s → 11.710 s`（`-4.75 s`）**，`relocated` **`25.450 s → 19.791 s`（`-5.66 s`，累计较 `r2` `46.38 s` 缩短 `26.59 s`）**，`ready = 56.112 s`（`progress = 0.999`），`reveal = 56.624 s`，**`done = 57.231 s`（`progress = 1.000`，`travel.loading_timeout` 计数 = `0`，FPS 124）**！
    - 服务端冷信标拆解（`23:45:44..23:46:48`）：空页 `page_load_round` 维持 `0 / 131`；真实页装页轮次由 `66 → 36` 轮，`stage_us` 由 **`14.74 s → 10.83 s`（`-3.91 s`）**；`W00` `feed_sent` 降至 `8.53 s`；冷 HTTP 355 区 `L1+L2+L3` 粗层编码 CPU 由 `16.77 s`（344 区，单区峰值 `911.5 ms`）降至 **`12.55 s`（355 区，单区峰值降至 `306.2 ms`，削峰 `3.0×`）**。
  - **完整 19/19 接入 + 88/88 主路线复测零停顿保持**：
    - `public-city-access-09`：**19/19**、`285.367 m`、`37.988 s`（均速 `7.512 m/s`），`2,276` 持键样本 **`0` 停顿（`stalls_ge_150ms = 0`）、`0` `predicted=0`、`701` 条 ACK 误差恒 `0`**；
    - `public-city-route-09`：**88/88**、`1,845.923 m`、`234.082 s`（均速 **`7.886 m/s`**，最长单段 `5.058 s`），`14,038` 持键样本（合计 `16,314` 样本 / `2,131.29 m`）实现 **`0` 停顿（`stalls_ge_150ms = 0`、`max_zero_disp_dur_ms = 0.0 ms`）、`0` `predicted=0`、`4,161` 条 ACK 误差恒 `0`、`substituted_delta = 0`**；帧间隔 `p50 = 7.71 ms`（~130 FPS）、`p95 = 13.68 ms`、`p99 = 29.63 ms`、`max = 105.84 ms`；`0` 崩溃/断言/ensure。
  - **32 个奥尔图托尔滑窗（`W01..W32`）**：`sum_ms` **`min 646.0 ms / p50 1,471.2 ms / p95 3,675.8 ms / max 3,700.0 ms`**，**`>4,000 ms` 为 `0 / 32`**。
  - **服务端资源与残余项定位**：93 采样，`restarts=0`、`oom=false`、`memory_current 665.1–3,219.6 MiB`、`memory_peak 3,791.5 / 4,600 MiB`、`cpu_single_core max 145.6%`、`quic_port_20003_endpoints` 恒 `2`，结束后正常菜单退出、0 残留进程。奥尔图托尔（`scene_id: 2`）全程 `0` 错误；容器 5 条 `mob_world_unavailable` 均来自青岚野外刷怪点（`scene_id: 1`）：4 条发生于冷青岚登录期 `23:45:15..16`（首次热域激活 `voxel_thermal_prepare rebuild_us = 1,728.8 ms` 叠加野外未驻留页按需装页 `3.64 s`，超出 `SceneServer.Mob.Runtime.read/4` 为保护刷怪 tick 设定的 `500 ms` 硬超时上限并显式记录），1 条发生于 `23:48:45` 青岚退页后野外刷怪重装页期间；属 `Mob.Runtime` 既定有界只读探针超时日志，不影响玩家会话与刷怪下一周期恢复。

### `r7` 全量根因清零：热核 DirtyCpu 饥饿、World 整堆 GC 风暴、L1 表皮 CSR 重建、ServeGate 均匀区阻塞、冷信标双等与野猪锚点修复（提交 `693f7ae0`）

针对 `r6` `public-city-long-09` 的完整 X 光排查与线上只读 RPC 取证（2 vCPU 容器 `dirty_cpu: 1`、`ServeGate limit: 1`、`World` 堆 505 MiB 触发 `542 ms` fullsweep GC），按极简/DRY/SSOT 一次性根除全部 5 项残余根因（零协议/kernel 变更，客户端保持 `r2`）：

1. **`RC1` 消除 `voxim_thermal` DirtyCpu 队尾饥饿（`14.51 s` / 峰值 `2,653.5 ms` → 常规调度器亚毫秒）**：
   - `voxim_thermal/src/lib.rs` 将亚毫秒级拓扑与状态更新（`domain_put` / `domain_load` / `domain_reload` / `domain_index`）移至常规调度器，提取共享 `do_domain_step` 并暴露常规调度器快路径 `domain_step_fast/12`（`ThermalDomain.step/11` 对 `≤512` 节点且 `≤0.5 s` 走快路径，大型野火仍走 `DirtyCpu`）；`ThermalDomain.sync/8` 跳过空表调用。
2. **`RC2` 消除冷信标 `5.0 s` 空等双倍读条**：
   - `SceneServer.Movement.Player` 在 `:preparing` 阶段同步记录 `started_ms` 与 `origin` 并沿用 `0.25 m` 移动打断规则；收到 `{:beacon_prepared, key, {:ok, windup_s}}` 时扣除已耗时，剩余为 `0` 则立即触发 `{:release_cast, key}`（冷奥尔图托尔从 `4.993 s` 空等降至 `22 ms`）。
3. **`RC3` 消除 `World` `542 ms` Fullsweep GC 风暴与 `seg=10` damage 装页/堆膨胀**：
   - `World.Residency` 将主动 `:erlang.garbage_collect(self())` 阈值 `@gc_retire_threshold` 由 `16` 提至 `256`（仅在 RSS 压力退休或跨城大退页时整堆 GC，常态交 BEAM 分代回收保 `old_heap`）；`World.start_link/1` 提升年轻代/二进制下界至 `4_194_304 / 2_097_152` words。
   - `World.Pages` 不再为静态可定位的 `g ∈ [0, 1, 4]` 逐格属性写入 `damage_home`（线上 `damage_home` 由 `179,619` 降至 **`1`**，释放约 55 MiB 活堆），`Pages.install/3` 按批合并 `{:chunk, :damage, _}` 并直接以键集建 `unit_damage`（免 20k 次/页 `Damage.key` + `damage_unit` 重算）。
4. **`RC4` 消除 `L1` `818–978 ms` 表皮 CSR 重建、均匀空气重复压缩与 `ServeGate` 误阻塞**：
   - `MmoContracts.Voxel.Payload.terrain_raw/2` 增加平凡覆盖零重建快路径；`voxim_projection` 新增常规调度器线性归并 NIF `ProjectionNative.patch_skin_field/9`（WSL 20,480 记录修补 `59.1 ms → 0.99 ms`，全路径含 SIMD zlib/MD5 `2.93 ms`，逐字节等价）；`Payloads.encode_input/2` 对 `level > 0` 及带 `structure`/`liquid_units` 的载荷统一走 `zlib_md5_iodata/2`；`Payloads.serve_cached/3` 先判 `cached?/2` 消除冷未命中重复计 miss。
   - `GeneratedStore` 与 `FloatingIslandStore` 对 `{:uniform, material}` 通过 `:persistent_term` 缓存压缩正文（WSL 均匀空气读 `2.63 ms → 0.74 µs`，`3,500×`），`FloatingIslandStore.bounds/3` 纯 Elixir 短路岛外列避免进 DirtyCpu / 污染 ETS；`ServeGate.run` 收敛至 `generate_locked` 与重编解码边界，O(1) 均匀区与命中磁盘缓存的 `ensure`/`read` 不再被闸门队头阻塞且杜绝嵌套死锁。
5. **`RC5` 修正 `qinglan_south_boar_ridge` 锚点标高**：
   - 实测中心地表 `493 m`（半径内 `489–504 m`），原 `anchor` Y=`516.0` 搜索带 `500..532` 漏掉中心地表且跨双 L0 区；将 `deploy/mobs/qinglan/territories.json` 及生产宿主机挂载目录（留 `.bak-20261220-r7` 备份）修正为 `[16.0, 495.0, -168.0]`（全半径落入单 L0 区 `ry=7`）。

- **最小红绿验证**：先补 `beacon_travel_test.exs`、`serve_offload_test.exs`、`page_stage_bulk_test.exs` 三项改前红测反例（均确认改前红、改后绿）；验证 `voxim_thermal` `cargo test --lib --offline` **26/26**、`voxim_projection` **8/8**、`mix compile --warnings-as-errors` **0 警告**、`mmo_contracts` `payload_test` + `payload_reuse_test` **16/16**、`scene_server` `beacon_travel_test` + `territories_test` **25/25**、`voxel_region` 9 份权威测试（`page_stage_bulk`、`serve_offload`、`lazy_payload_cache`、`window_snapshot`、`thermal_domain`、`thermal_domain_equivalence`、`floating_island_f2_f3`、`generated_store`、`residency_logging`）**70/70** 全绿。
- **上线与切换证据（`.demo/observe/ortutol-release-20261220-r7/`）**：
  - 镜像 `voxim-server:20261220-qinglan-r7`（本地 `sha256:c638e034…`、远端 OCI `sha256:c72e8953ebb1741b4c77e30c3c5260e453259fd38bb44be6cfca001e16354bdc`；`image.tgz` `109,358,705 B`），于 **`2026-12-21T00:53:42Z` 无回滚切换成功**（耗时 `81.0 s`，容器 `b11d3f548712…`，`restarts=0`、`oom=false`，Hello 72 / `kernel_id` / `profile_id` 不变，4 份停机校验备份位于 `/data/voxim_qinglan/releases/20261220-qinglan-r7/backup-20261221T005226Z/`）。
- **公网实测（`public-city-long-10`，PID `100952`）——全量根因清零验收**：
  - **容器零错误 + 零刷怪跳过 + 峰值内存大降**：`container_errors = 0`（`r5/r6` 各 `5 → 0`）、`mob_spawn_skipped = 0`（7/7 野外领地全部满编 `30/30`，含 `qinglan_south_boar_ridge 4/4`）、`restarts = 0`、`oom = false`；109 采样 `memory_current 659.5–2,932.2 MiB`、`working_set 653.2–2,903.9 MiB`、**`memory_peak 3,133.6 / 4,600 MiB`（较 `r6` `3,791.5 MiB` 下降 `657.9 MiB`）**、`cpu_single_core max 154.0%`、`quic_port_20003_endpoints` 恒 `2`。
  - **冷登录与冷奥尔图托尔信标传送断崖式加速**：
    - 冷青岚登录：`ready = 24.273 s` / **`done = 25.379 s`**（较 `r6` `37.311 s` 缩短 **`11.93 s` / `-32.0%`**，FPS 173）；
    - 冷奥尔图托尔信标传送（2.0 km）：`view_override = 1.463 s`（`r6` `11.710 s`）、`relocated = 14.815 s`（`r6` `19.791 s`）、`ready = 32.548 s`（`r6` `56.112 s`）、`reveal = 33.048 s`、**`done = 33.652 s`（较 `r6` `57.231 s` 缩短 `23.58 s` / `-41.2%`，距 60 s 超时留出 `26.35 s` 充裕安全边际，`travel.loading_timeout = 0`，FPS 130）**；服务端 `beacon_channel → beacon_depart` 实测 `22 ms`（原 `4,993 ms` 空等彻底消失）。
  - **五项根因 X 光实测对照（全运行期）**：
    - `voxel_thermal_prepare rebuild_ms`：`p50 = 0.1 ms`、`p95 = 0.3 ms`、`max = 238.14 ms`、`sum = 2,223.2 ms`、`≥100 ms: 3`（较 `r6` `max 2,653.5 ms`、`sum 14,510 ms`、`≥100 ms: 35` 分别降 **`11.1×` / `6.5×`**）；
    - `voxel_page_stage_ms`：`p50 = 1.2 ms`、`p95 = 40.8 ms`、`max = 341.18 ms`（较 `r6` `max 1,883.1 ms` 降 **`5.5×`**），冷信标 `stage` 由 `10,831.8 ms` 降至 **`2,694.5 ms`（`4.0×`）**；`voxel_page_cut_ms max` 由 `1,229.0 ms` 降至 **`378.94 ms`（`3.2×`）**；`voxel_serve_prepare_ms` `p50 = 0.0 ms / p95 = 13.5 ms / max = 371.23 ms`；
    - 冷信标 HTTP 编码：`L1 sum` `5,291.3 → 3,207.7 ms`（`max` `977.6 → 270.6 ms`，**`3.6×`**）、`L2 sum` `4,777.1 → 1,838.6 ms`（`-61.5%`）、`L3 sum` `2,481.3 → 874.3 ms`（`-64.8%`），全程无 6 s HTTP 死窗；
    - **32 个奥尔图托尔滑窗（`W01..W32`）**：`sum_ms` **`min 485.1 ms / p50 1,423.4 ms / p95 2,277.5 ms / max 2,769.1 ms`**（较 `r6` `p95 3,675.8 ms / max 3,700.0 ms` 再降 `931–1,398 ms`，**`>3,500 ms` 为 `0 / 32`、`>4,000 ms` 为 `0 / 32`**）。
  - **完整 19/19 接入 + 88/88 主路线零停顿验收**：
    - `public-city-access-10`：**19/19**、`285.400 m`、`37.824 s`（均速 `7.545 m/s`），`2,264` 持键样本 **`0` 停顿（`max_zero_disp_dur_ms = 0.0 ms`）、`0` `predicted=0`、`698` 条 ACK 误差恒 `0`、`0` 帧 `>100 ms`**；
    - `public-city-route-10`：**88/88**、`1,845.923 m`、`234.069 s`（均速 **`7.886 m/s`**，最长单段 `5.077 s`），`14,035` 持键样本（合计 `16,299` 样本 / `2,131.323 m`）实现 **`0` 停顿（`stalls_ge_150ms = 0`、`max_zero_disp_dur_ms = 0.0 ms`）、`0` `predicted=0`、`4,129` 条 ACK 误差恒 `0`**；帧间隔 `p50 = 7.56 ms`（~132 FPS）、`p95 = 13.67 ms`、`p99 = 30.98 ms`；`0` 崩溃/断言/ensure；终点 `东 1196 · 北 1298 · 319m`（FPS 149），正常退出且 0 残留 `Voxim.exe`。

### `r8` 多人并发压测、根因治理与上线切换（提交 `b695f4e7`）

在本地 1:1 生产复刻环境（`2 vCPU / 4,600 MiB` cgroup、`protocol 72`、生产库快照）上按三层方案（Tier 1 双真实打包 UE 5.8 客户端、Tier 2 `4p → 8p → 16p` 完整 QUIC+HTTP 并发、Tier 3 `8p` 协作经济/聊天/施法/权限）对线上基线 `r7` 压测，暴露并按极简/DRY/SSOT 根除了三项多人根因（零线协议/kernel 变更，客户端保持 `r2`）：

1. **`M-RC0` 线上硬 4 人容量上限（`r7` `tier2-8p-base-01` 第 5–8 人被 `spawn_unavailable` 踢断）**：
   - 根因：`WorldServer.Topology` 与单场景 `config/runtime.exs` 未向 `SceneServer.Movement.Scene` 传 `world_profile` 或显式人数上限，`Scene` 以 `length(spawn_probes_m) == 4` 作为 `max_players`。
   - 根治：`MmoContracts.WorldProfile` 提取 SSOT `default_mmo_max_players/0`（`@default_mmo_max_players 200`，与 `mmo_default/1` 共用）；`Scene.init_with_profile/2` 接受可选校验项 `max_players`，容量按 `world_profile.quota.max_players -> max_players -> length(probes)` 裁决；`Topology`（`start_local/5`、`start_peer/4`）与 `config/runtime.exs` 显式接入 `200`。
2. **`M-RC1` + `M-RC1b` + `M-RC1c` 并发单飞合并与按层精确失活（`r7` 双真实 UE 冷传双双 60s 超时、4p 重复编码浪费 `8,221 ms` CPU）**：
   - 根因：并发 `World.serve`（HTTP + `CanonicalFeed`）缺少按 `(coalesce_id, level, region, epoch)` 单飞合并；并发错峰 `CanonicalFeed` 碰撞滑窗重复构建同盒；`World.Pages.install/3` 中 `unit_key` 丢弃 `level` 并在装入 `L0`/纯属性页时扩散失活 `L1..L5 × 27` 邻区缓存。
   - 根治：`ServeGate.coalesce/3`（`Process.monitor` + O(1) 队列与 leader 崩溃自动交接，严格无环外层于 `ServeGate.run/2`）；`World` 引入每实例 `coalesce_id` 与单一写入口 `Payloads.cache_delete/2` 递增的 `payload_epoch`；`CanonicalFeed` 在纯碰撞窗构建完成后立即经 `:window_payloads` 落缓存并对并发同盒碰撞窗做单飞合并（follower 按自身 `view.seq` 经 `Codec.stamp_payload_seq/2` 覆写序号）；`Pages.payload_invalidation_key/1` 按层精确失活（纯属性/元数据 chunk 零失活，L0 仅失活 L0+1-ring，粗层片段仅失活对应单 `level`+1-ring）。
3. **`M-RC2` `PropertyBatch` SIMD `zlib-rs` Level-2 流式压缩与同盒单飞合并**：
   - 根因：`Observation.compact_property_snapshot/3` 每次换窗将 ~33 MiB 属性快照展平后走 Erlang `:zlib` level 1（33.3 MiB 实测 `119.2 ms`、`4.76 MiB`），且同盒并发换窗重复压缩。
   - 根治：`voxim_projection` 复用共享 `walk_iodata/2` 新增 DirtyCpu NIF `ProjectionNative.zlib_compress_iodata/2`（`flate2` `zlib-rs` `Compression::new(2)` `deflate_fast`，64 KiB 暂存，零 33 MiB 展平拷贝；实测 `67.1 ms`、`1.78×` 提速，且线长反降至 `3.49 MiB` / `-26.6%`；已验证 level 1 `deflate_quick` 会膨胀至 `8.71 MiB` 故否决）；`Wire.encode_fields_iodata/2` + `Codec.encode_property_batch_payload/2` 支持流式压缩；`Observation.compact_property_snapshot/3` 按 `{:property_batch, coalesce_id, box, seq, hash}` 单飞合并。

- **最小红绿验证**：先写 4 组改前红测反例（`M-RC0` `world_profile_scene_test.exs`、`M-RC1` + `M-RC1c` `serve_offload_test.exs`、`M-RC2` `window_snapshot_test.exs`，均确认改前红、改后绿）；验证 `voxim_projection` `cargo test --lib --offline` **9/9**、`mix compile --warnings-as-errors` **0 警告**、`mmo_contracts` `property_batch_zlib_wire_test.exs` **4/4**、`scene_server` `world_profile_scene_test.exs` **5/5**、`voxel_region` `serve_offload_test` + `window_snapshot_test` + `lazy_payload_cache_test` **40/40**、`world_server` `topology_test.exs` **1/1** 全绿。
- **本地 `2 vCPU / 4,600 MiB` 复刻三层多人复测结果（镜像 `voxim-server:20261220-qinglan-r8-mp`）**：

| 压测层级与场景 | `r7` 复刻基线 | `r8` 复刻实测 | 关键变化 |
| --- | --- | --- | --- |
| **Tier 1 双真实打包 UE 5.8**（冷登录 + 同步冷传奥尔图托尔 + 步行互看） | 登录 `29.83s / 31.04s`；冷传 `relocated 17.56s / 17.69s`、**`60.66s / 60.61s` 双双超时** | 登录 **`21.06s / 19.13s`**；冷传 `relocated` **`4.29s / 2.93s`**、**`done 26.28s / 24.16s`（`0` 超时）**；`0` `[error]`/`[warning]`；`window_p95 1,855 ms`；实机 DWM 截图确认双人雪地广场同框与 `[F] 交易` 铭牌 | 登录 `-34%`；`relocated` **`4.7×`**；彻底消除双人冷传 60s 超时 |
| **Tier 2 `4p` 冷启动全流程**（青岚登录 → 跨 Scene `1↔2` → 冷传奥尔图托尔 1,071 区 → 步行 → 幽灵检查） | 登录 `10.56s`；冷传 `22.78s`；重复编码 `508` 次 / 浪费 **`8,221 ms`** CPU；`window_p95 5,732 ms`；内存峰值 `3,085 MiB` | `4/4` 登录 **`9.36s`**；冷传 **`17.73s`**；重复编码 **`36` 次（`-92.9%`）** / 浪费 **`330 ms`（`-96.0%`）**；`window_p95` **`2,266 ms`（`-60.5%`）**；`0` 幽灵/`0` 错误/`0` 警告；内存 `2,818 / 3,126 MiB` | 重复编码浪费降 **`96%`**；滑窗 p95 降 **`60.5%`** |
| **Tier 2 `8p` 冷启动全流程** | **4/8 被 `spawn_unavailable` 踢断（`M-RC0`）**；重复编码 `694` 次 / 浪费 `9,972 ms` | **`8/8` 登录 `11.69s`**；AOI `[7×8]`；跨 Scene `[2×8]`；**`8/8` 冷传 `25.26s`（`0` 超时）**；步行 `272–299 m`；`0` 幽灵/`0` 异常断连/`0` OOM；内存 **`3,616 / 3,655 MiB`**（余量 `~945 MiB`）；浪费 CPU `986 ms`（较 `r7` 4p 仍低 `8.3×`）；峰值冷传期出现 3 次有界 `500 ms` `mob_world_unavailable` 跳过并自动恢复 | 突破 4 人硬上限；`8p` 全程零断连零 OOM |
| **Tier 2 `16p` 冷启动容量探测** | 未通过 `4p` 以上 | **`16/16` 登录 `16.67s`**、AOI `[15×16]`、**`16/16` 冷传 `40.1–41.0s`（`0` 超时）**；Phase D 16 人同步奥尔图托尔步行 3 窗期间容器内存升至 `4,328 / peak 4,476 MiB` 后触发 **cgroup `4,600 MiB` OOM Kill（`oom: true`）** | 定位容量天花板 **`M-RC3`** |
| **Tier 3 `8p` 协作玩法与经济零和审计** | — | 4 组并发 P2P 交易 × 5 轮 **`20/20` 结算**，Vael 守恒 `80,000 → 80,000`；超额 `999,999,999` 拒单 `insufficient_funds`；`Economy.audit_zero_sum()` `ok: true, tx_imbalanced_count: 0, orphan_escrows: 0`；公聊全收、私聊零泄露（`p3_leaked_whisper: false`）；保护区施法拒绝 `protected_region` 且能量零扣除（`5.0e6 → 5.0e6`）；野外并发 `lamp` 施法服务端正常 `prepare → release`；`0` `[error]` | 并发交易/聊密/权限/零和账本全部通过 |

- **已识别残余容量瓶颈（`M-RC3`，非本次回归，为当前 2 vCPU / 4,600 MiB 宿主机实测边界）**：
  - 实测安全容量：当前 `2 vCPU / 4,600 MiB` 生产机在奥尔图托尔密集城区的安全并发上限为 **8–10 人**（8p 峰值 `3,655 / 4,600 MiB`，留 `~945 MiB` 余量）。
  - `16p` OOM 根因：即便 `World` 已退休至 `642` 页，16 名位于同一奥尔图托尔街区的玩家仍在 `voxim_scene2` 各持有一份独立 `VoximMovement` 原生 `128³` 碰撞世界（单人约 `150–200 MiB`），叠加跨节点 `16 × 1,728` chunk 拷贝与并发 `snapshot_ets` 快照，突破 `4,600 MiB` 上限。若需在同等 4.6 GiB 内存下支撑 16+ 同城玩家，后续需单独做 Scene 共享/引用计数碰撞世界或扩容宿主机内存。
- **上线与切换证据（`.demo/observe/ortutol-release-20261220-r8/`）**：
  - 镜像 `voxim-server:20261220-qinglan-r8`（本地 `sha256:21497973…`、远端 OCI `sha256:f5ea427f6a059fbc894d43438fbe7d4f013f90fbf7336850cf9c237a7228caba`；`image.tgz` `109,363,106 B`），于 **`2026-12-21T04:58:11Z` 无回滚切换成功**（耗时 `81.02 s`，容器 `c417137bc182…`，`restarts=0`、`oom=false`、`[error]=0`，内存 `656.6 MiB / 4.492 GiB`，Hello 72 / `kernel_id` / `profile_id` 不变，DB 与 Hindsight 未受影响，4 份停机校验备份位于 `/data/voxim_qinglan/releases/20261220-qinglan-r8/backup-20261221T045655Z/`）；线上只读 RPC 实证确认 `Scene 1` 与 `Scene 2` 均为 `initialized: true, max_players: 200`，`ServeGate.coalesce/3` 与 `ProjectionNative.zlib_compress_iodata/2` 已在线生效。
- **未验证项**：
  1. 公网真实 WAN 多客户端实机联机（当前多人全三层复测在本地 `2 vCPU / 4,600 MiB` 1:1 生产复刻完成，线上已验证容器健康、5 项就绪探针、双 Scene `max_players: 200` 与零错误）；
  2. Tier 3 `mp_harness.exs` 中 `0x7A` 预制件放置/跨人拆除用例因脚本侧预制件 `definition_id` 哈希未匹配返回 `:unknown_prefab`（属压测脚本构造参数问题，服务端跨玩家所有权隔离由既有服务端单测覆盖）；脚本侧 `0x68` 施法结果帧未捕获（服务端日志已确认 6–8 路野外并发 `lamp` 正常 `prepare → release`）。

### 复现与产物位置

- 服务端 `r3`..`r8` 最小单元测试（WSL）：
  ```bash
  cd /mnt/d/hemifuture/ex_mmo_cluster/apps/voxel_region/native/voxim_thermal && cargo test --lib --offline
  cd /mnt/d/hemifuture/ex_mmo_cluster/apps/voxel_region/native/voxim_projection && cargo test --lib --offline
  cd /mnt/d/hemifuture/ex_mmo_cluster/apps/mmo_contracts && mix test --no-start test/mmo_contracts/payload_test.exs test/mmo_contracts/payload_reuse_test.exs test/mmo_contracts/property_batch_zlib_wire_test.exs
  cd /mnt/d/hemifuture/ex_mmo_cluster/apps/scene_server && mix test --no-start test/scene_server/movement/beacon_travel_test.exs test/scene_server/mob/territories_test.exs test/scene_server/movement/world_profile_scene_test.exs
  cd /mnt/d/hemifuture/ex_mmo_cluster/apps/voxel_region && mix test --no-start test/page_stage_bulk_test.exs test/serve_offload_test.exs test/lazy_payload_cache_test.exs test/window_snapshot_test.exs test/thermal_domain_test.exs test/thermal_domain_equivalence_test.exs test/floating_island_f2_f3_test.exs test/generated_store_test.exs test/residency_logging_test.exs
  cd /mnt/d/hemifuture/ex_mmo_cluster/apps/world_server && mix test --no-start test/world_server/topology_test.exs
  ```
- 产物位置：
  - 服务端 `r3`..`r8` 构建、预传、切换与健康核验证据：`.demo/observe/ortutol-release-20261220-{r3,r4,r5,r6,r7,r8}/`
  - 客户端 `public-city-long-05`（`r3` 88/88）、`long-06`/`long-07`（`r4`）、`long-08`（`r5` 88/88 零停顿）、`long-09`（`r6` 冷信标 `57.231 s` 零超时 + 88/88 零停顿）与 `long-10`（`r7` 冷信标 `33.652 s` + 零 `[error]` + 88/88 零停顿）汇总、日志、采样与截图：`../Voxim/Saved/Playtest/release-20261220-qinglan/public-city-long-{05,06,07,08,09,10}/`、`../Voxim/Captures/Playtest/release-20261220-qinglan/public-city-long-{05,06,07,08,09,10}-*.png`
  - 多人并发复刻基线与 `r8` 全三层验收证据（`tier1-dual-ue-r8-03`、`tier2-{4p-r8-v2,8p-r8,16p-r8}`、`tier3-8p-r8-v2`）：`.demo/observe/ortutol-multiplayer-20261221/`
