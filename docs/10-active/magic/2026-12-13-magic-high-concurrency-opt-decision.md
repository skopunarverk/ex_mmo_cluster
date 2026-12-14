# 魔法多人步进与日志增量决策（2026-12-13）

## 目标与基线

保持 `magic_load_test.exs` 六项数值门槛、组成、两路广播、真实数据库追加与切点。只改 World 内的数据组织与日志表示，保持目录、协议和物理结果。原测试的 `step_us` 覆盖读数、邻居、纯步进、触发、执行、记账、记录和日志，按单结构墙钟累计，保留调度、抢占、GC 尖峰。另看 `elapsed_us`（含拍首准备）、整拍回调、GC 与各字段 ETF 大小。

WSL2 Ubuntu 22.04，i7-13700F，24 调度器，OTP 29 / Elixir 1.20.5，独立 PG 14.24（127.0.0.1:58147，每 VM 创建并销毁新库）。从 2fb40cc7 进入 apps/voxel_region，`mix test --no-start --only load test/magic_load_test.exs`，seed 600234，789.7 s，0/3。以下时间均为 µs。三档各预热 120 拍，每 500 ms 一拍，顺序为 probe、正常准入、最小热容反例。产物根为本工作树 `.demo/observe/magic/`，基线见 `baseline/{run.log,tier_a.json,tier_b.json,l8_2.json}`。压测只启动进程内 World 与 PG 连接池，单 VM 串行三档，单轮超时 1080 s，无 UDP/QUIC。

|档|完成拍|平均|单步 p50 / max|分区 p50 / p95 / max|热事务 p95 B|回调 p95|子步/50 ms 最大|
|---|---:|---:|---:|---:|---:|---:|---:|
|a|480/480|73.11|1920 / 10203|18436 / 23743 / 63696|29846|47122|1.0000000000000018|
|b|480/480|65.46|1664 / 18797|13891 / 21584 / 44139|25890|45523|1.0000000000000007|
|L8-2|240/240|76.37|1716 / 16899|13307 / 40756 / 63599|24432|74082|1.4444444444444446|

### 成本拆解

- 独立诊断（`profile.exs`、`profile/profile.log`、`profile/events.etf`），复用原测试档 b。第 121–130 拍在 World 跟踪 step_one、进出调度与 GC，2240 次中 38 次跨 GC，这组单步中位 1814，最慢 2743（其中 minor GC 2437）。跟踪本身放大调度成本，不能把所有尖峰都归结为 GC。
- 第 131–140 拍用 OTP call_time / call_memory（下列为所选函数的归属时间 / 堆字，含跟踪开销，部分函数也被其他入口调用）。2240 次 step_one 对应 2240 次 Structure.step，无重复。neighbors_of 37450 / 4058878，distance 214587 次 34726 / 3862566，site 26570 / 217920，target_at 7602 / 692935，contact_temperatures 528 / 62643，rate_disturbance_env 410 / 0，step 8443 / 1085955，line 1796 / 241280，evaluate_rules 3644 / 163503，environment 1626 / 373835，wire 700 / 70789，execute 337 / 37663，account 3886 / 440840，put_entry 955 / 214041，run_triggers 214 / 15659，release 87 / 1605，Logger.__do_log__ 370 次 30314 / 237414（含诊断处理器），to_record 2909 次 10866 / 891064。未把嵌套时间当作无插桩实耗。
- 对档 a 直接从本任务库只读提取 kind 3 payload（`mid.hex`），由 World.Structures.restore 恢复。256 个结构只有 44 个不同 XYZ。16 次微基准的较低中位（`micro.exs`）为索引 117、邻居 6924、纯步进 1178（固定环境、无强制干预）、结构记录转换 517、thermal 压缩 954。
- 档 a 后段 `end1.hex` 取两笔含属性行的热事务，`bytes.exs` 按 ETF level 1 分别重新编码（压缩词典与 map 顺序会影响大小，不可相加）。代表样本 28989 B，663 属性行 9481，结构 17868（body 7060、wire 1932、六个常变字段 2311、其余结构字段含报价和规则 4486；没有独立 quote），config 146、sources 170、structure_releases 143。仅换结构动态后像估算 14041 B，level 6 为 12249 B。先保留其它字段语义，避免让属性回放与结构耦合。

## 决策与不变量

1. 8 m 桶保留，按拍首完全相同的 XYZ 共享候选排序。先按原贡献降序和 id 升序取 K+1，再去掉自身并取 K（最多只排除一个）。保持距离运算和浮点累加次序。局部值只存活一拍，不能跨拍复用。World 仍按 id 顺序独占预算、沉积、释放与日志。空规则、空干预等使用等价恒等值，减少 map、列表与闭包。优先减少分配，实测后按工作量在拍首准备短期堆空间。
2. [OTP Efficiency Guide](https://www.erlang.org/docs/26/efficiency_guide/processes.html) 说明短计算可用预分配堆及进程复制代价。[OTP 29 erlang](https://www.erlang.org/doc/apps/erts/erlang.html)（本机 erts 源码 erlang.erl 的 process_flag、spawn_opt、garbage_collect、term_to_binary）说明 min_heap_size 以字计，fullsweep_after=0 会反复复制所有活值，off_heap 只作用于信箱，显式 GC 需有时机证据并量化整体代价。整 World 搬运会复制大表并改变 self() 语义，单独拆纯算子又留住主要分配与 GC，先在原 owner 内验证。WSL/BEAM 没有硬实时保证，不截断或扣除被抢占的样本。
3. 依照 [PostgreSQL WAL/REDO](https://www.postgresql.org/docs/current/wal-intro.html) 的持久前缀加有序后缀原则及现有 instances_delta，日志的 thermal 用 structures_delta。新建或一般变更写显式完整记录，普通步进仅写拍号、两个能量池、待泄漏、两笔欠账及精确 wire，删除用 nil，未变不写。仅当叠加后与新条目严格相等才用短记录，规则、飞行、交付和可选键变化自动写完整记录。账、释放队列、sources 与 config 随原事务全值替换，临时载荷仍剔除。
4. HeatCommit.thermal_commit 的 before 已含步进后值，飞行亦有未提交进度。因此日志编码比较上次成功提交时保留的不可变表引用，只在带 thermal 的 remember_entry 推进，失败不推进。不参与任何仿真或读路径。页全局行和整世界检查点始终自足，旧全量记录直接替换。回放对缺基底、错拍和混合表示显式拒绝，重建后由原 restore 校验一次。日志升级后旧二进制不支持直接回读新后缀，回滚前须恢复升级前备份。

```mermaid
flowchart LR
 W[World 按 id 步进] --> A[同一事务追加结构增量与热账]
 A -->|成功| M[记住已提交表引用]
 M -->|仅用于比较| A
 W --> P[页切点或检查点全量结构]
 P --> R[按 seq 应用后缀]
 A --> R
 R --> V[restore 校验并继续下一拍]
```

## 最小验证矩阵

- 纯值层复用 magic_structure_neighbors_test 的边界、并列、随机稠密与规模对照，扩展共享位置和自身排除反例。复用 magic_structure_test、wire golden 及真实 World 热账、释放和触发断言，按冻结输入对照改前结果。
- 真实 World 通过手动时钟、合法施法与独立文件后端生成样本。核对日志短记录、删除、损坏拒绝、旧检查点与页前缀接后缀、重启完整条目及整数账。PG 行转换单独用 OverlayLog.rows/transactions 验证。只证明服务端，未启动客户端。
- 运行 test 环境 warnings-as-errors 编译、magic 定向套件、共享存储/热/页回放相关测试和三档原命令。仅三档自动全通过才删除 known_gaps 对应例外。

## 实现与验证记录

### 步进与堆实验

- 位置共享分两层。8 m 桶内完全重合的结构只算一次距离，保留各自功率和 id。排序结果在首次查询时生成并记在本拍归约值里，该成本仍计入首次查询。二次查询只排除自身。36 个结构分布在两个位置的反例，距离调用从 35 次变为 1 次，逐项严格等于原扫描。空干预场、空规则和空释放剂量不再构造中间集合，账目零值用模块常量，环境项保持原累加顺序。
- 只在当前年轻代可用量小于每结构 4096 字的分配估算时发起一次 minor 回收请求（OTP 可选择 major）。按优化后消除了重复距离计算的分配量级估算，短期最小堆取该量的两倍容纳活值，256 个结构约 16 MiB，请求前后的进程标志由 try/after 恢复。阈值来自分配而非验收耗时，不承诺密集重叠和任意世界尺寸下没有 GC。详见本机 OTP 29 的 trace.erl 中 gc_minor_start 字段定义。此 API 形状随 OTP 版本可能变化，升级需复核。早期离线实验错误地按回收前已用堆加预留量，重复估算把垃圾计入，探针 VM 因申请巨量内存失败（`heap-experiment.dump`），已舍弃。
- 从独立诊断档 b 第 118 拍冻结真实输入、原 thermal 和 extra（`snap/tick.etf`）。`elixir -pa '../../_build/test/lib/*/ebin' $d/replay.exs $d/snap/tick.etf 400`（d 为上述绝对产物根）以同一服务器时间读数回放，输出严格相等。去掉单独首拍加载，旧版 30 次分区中位 22464，改后 400 次中位 2267、最大 4540，单步最大值的中位 52、窗口最大 809（`replay-before`、`r6`），不代替正式窗口。中间版本试过 +sbt db、+S 4:4 +sbt db、关闭 busy wait（`r5`），单步最坏均超标，正式压测用默认调度配置。中间版本另在冻结拍上跟踪 300 次，133 个超时样本中没有跨 GC 的样本，87 个有 BEAM 调出，最长单步 1044 中有 1024 落在 out/in 之间，46 个未见调出或 GC（`traces.etf`、`showtrace.exs`）。这些探针不能断定正式窗口某一次最坏值的具体根因。

### 命令与验收

在 WSL 原生 Linux 的 apps/voxel_region 下执行，PATH 前缀为 `$HOME/toolchains/elixir-1.20.5/bin:$HOME/toolchains/otp-29/bin:$HOME/.cargo/bin`，MMO_DB_HOST=127.0.0.1、MMO_DB_PORT=58147、MMO_DB_USER=postgres，未设置 MMO_TEST_DB_NAME。单次压测只设 LOAD_OUT，不覆盖预热或窗口。

|命令|结果与产物|
|---|---|
|`MIX_ENV=test mix compile --warnings-as-errors`|通过，0 警告（compile）。初次准备第三方依赖有既有警告。|
|`mix test --no-start test/magic_structure_world_test.exs:535`、`mix test --no-start test/magic_structure_neighbors_test.exs:236`|分别以缺少增量、35 ≠ 1 失败（red、red2）。初版写入器对新 id 的 nil 旧值错误过滤，改为按键归约；最终用下列回归验证。|
|`mix test --no-start test/magic_structure_world_test.exs`|40 passed（persist）。补删除断言后另跑 `:493`，1 passed，39 excluded（delete）。|
|`mix test --no-start test/magic_structure_neighbors_test.exs test/magic_structure_test.exs`|25 passed（near）。|
|`mix test --no-start test/magic_*_test.exs`|194 passed，3 excluded（load，magic）。|
|`mix test --no-start test/overlay_log*_test.exs test/page_*_test.exs test/thermal*_test.exs test/momentum_slice*_test.exs`|186 passed，8 excluded（related）。覆盖日志共享入口、按需页恢复、热提交及直接调用步进的接触载荷。测试编译有既有 unused require、浮点模式等警告。|
|`mix test --no-start --only load test/magic_load_test.exs`|seed 324909，791.7 s，**0/3 passed**，三档只剩 structure_step_max 未通过（final/run.log 与三份 JSON）。|

压测期间从本次独占库只读抽取实际页全局行和连续 kind 3 后缀。另起新 VM 执行 `elixir -pa '../../_build/test/lib/*/ebin' $d/cold.exs $d/final/pg-5.hex`，解码前缀 707 的 222 个结构，连续回放至 790（11631 短记录、15 完整、13 删除），restore 后 224 个结构、拍号 170，重新持久化严格等于恢复输入（cold.log）。完整 World 跨重启验证由文件后端用例承担。

|档|完成拍|平均|单步 p50 / max|分区 p50 / p95 / max|热事务 p95 B|回调 p95|子步/50 ms 最大|结果|
|---|---:|---:|---:|---:|---:|---:|---:|---|
|a|480/480|12.87|118 / 5943|2811 / 5779 / 11318|13807|31669|1.0000000000000018|失败|
|b|480/480|14.99|112 / 7879|2890 / 5260 / 17905|12033|21087|1.0000000000000007|失败|
|L8-2|240/240|13.67|98 / 395|2811 / 4220 / 5715|9617|16598|1.4444444444444446|失败|

所有组成、窗口、广播与积压判定保持原样。L8-2 观察到高温反例 30 拍。保留 known_gaps 的历史例外，没有扩大接纳范围。未改协议、目录或任何 golden 数据。后续合入 magic-p2c-server 时优先检查 World.Structures 中的步进、邻居索引、释放剂量与持久化，Magic.Structure 中规则及账本，以及 World.Log 中 thermal 的记忆和回放。新动态字段必须进入原完整记录契约，短记录无法精确表达时走完整后像。原始日志诊断读者需按序回放，不能再从末帧提取全表。未读取或修改该分支工作树。

### 尾延迟边界与清理

另用 `LOAD_WINDOW_S=22 MIX_ENV=test mix run --no-start $d/tail.exs` 观测档 b（单独 44 拍，0/1，2 excluded；`postprofile/out`、`postprofile/stats`）。在第 119–160 拍的日志边界间采集运行切换、GC 和部分调用时间戳，按相邻两次 step_one 入口作差，**不含每拍最后一个，也不代替测试原计时**。9141 段中 81 段超过 100 µs，均未观察到段内 GC。按释放、日志、调出、其余的优先次序分组为 6 / 36 / 15 / 24。最长一段 696 µs，其中 evaluate_rules 在第 7 µs 被调出，第 670 µs 才调入。其余样本也有分布在读数、排序和算子内的慢段，不能归结为单一函数。正式测试仍保留全部墙钟成本。单次可观察的调度间隔已超过整步预算，现有主机与普通 BEAM 调度条件下未能达成硬上限。没有改计时为 CPU 时间、搬移日志到采样外、减载或用重试选择通过窗口。

主机 UDP 基线 117，验收前 105、期间 111 / 107、诊断期 109（按进程明细 `udp-*.txt`）。测试 VM 退出后独占库均已销毁，本任务 PG 进程已停止，临时集群目录已移除，无遗留测试 VM。

## 第二轮单步尾延迟诊断计划

先复测 f832753d 的档 b（默认预热 60 s、窗口 240 s），再决定改动。上表单步 p50 是每拍最大值的中位数。新增只读观测保留原计时位置与单位，逐个保存 {id, start_us, end_us}，用原差值做同一日志的 sum/max。测试侧按拍号和真实完成窗口导出，与上表同口径逐拍复核；缺样、丢事件、无法对齐必须报告。按整段和相交时长区分执行位置、GC、BEAM 调度与 Linux 线程切换，不能把未见客体事件的剩余时间直接认定为计算或 Windows 抢占。页库写回仅标相关性。
依据 [OTP trace](https://www.erlang.org/docs/29/apps/kernel/trace.html) 的 running、garbage_collection、monotonic_timestamp，以及 [Linux perf_event_open](https://man7.org/linux/man-pages/man2/perf_event_open.2.html) 的 PERF_RECORD_SWITCH 与 sample_id_all。用进程内调度编号关联本测试 VM 的同名调度线程，普通权限和 CLOCK_MONOTONIC，不修改系统设置。探针独立标注；不引入 CPU 计时门槛。保留第一次结论与窗口。

### 480 拍诊断与实施决定

独立临时探针在同一 World 进程跟踪调用（只记 MFA）、GC 和调入调出，按拍末汇总的真实 step 起止对齐，并对页写入与发布、24 个 BEAM 普通调度线程的 Linux 切换单独计时。诊断档 b（seed 348269）实际 107520 步，480 拍，307.3 s，含插桩，0/1。全部单步 p50/p95/p99/p99.9/max 为 17/58/108/416/9226 µs，超 100 共 1326，超 500 共 104，全部未见重叠 GC 或页写回。单一 BEAM 调出累计已能解释超出 500 µs 样本中 85 个的超预算部分。探针也会竞争调度，不能将数值视为无插桩基准。

- tick 486 结构 {1238, 0} 最坏 9226 µs，前 9041.5 µs 在首条 site 调用之前，之后在纯步进中调出 49.46 µs。tick 474 结构 {1649, 0} 8568 µs 中 8377.4 µs 在 step 进入至 run_triggers 进入之间。tick 547 的 6544 µs 慢段在 site，tick 489 的 6398 µs 慢段在 wire 进入至 Logger 进入之间。未见对应 Linux 调度切出、GC 或写回。分布跨越无重活的计时入口与多个完全不同的函数，宿主机暂停是可能解释。WSL 未暴露硬件指令计数，客体没有 Windows vCPU 调出记录。无法反向还原无详细追踪的历史 5943 / 7879 µs 两笔，不将推测写成结论。
- 采用拍首统一构建 XYZ 候选排序（含自身 K+1，共享开销计入结构整拍），与拍首干预场共用 position。按微格和接触身份复用读数，不能仅凭宏格跨越细分占用、有限液面或权限。步进只改有限热源与账本，格属性、占用与权限在这一段不变。事件以结构 id 顺序在同一次 tick 结束前同步格式化与发出，保持日志内容、顺序和噪声量，不跨拍。原采样边界仍包住完整 step_one；独立比较含准备、日志及 GC 的整拍 elapsed_us。按 [OTP Maps](https://www.erlang.org/docs/26/efficiency_guide/maps.html) 合并静态键更新并消除空集合热路径，保持原 mJ 运算和浮点顺序。未见单步内 GC，先保留预留策略，复测后再判。最小测试包括同一接触格不同身份的权限与事件顺序、一次建索引后全部重合查询零次重复距离计算、冻结拍 thermal / extra 与日志逐字节对照。上述统计与全部单步清单位于 `.demo/observe/magic2/diag/`。

### 实施及等价性

World 在邻居索引中给每个不同位置计算一次前 K+1。步进取自己的 K 项，独立查询仍能查任意 XYZ。格读数缓存只保留本拍，键含完整微格坐标，落地且有接触时还含接触身份和施法者，位置与尺寸单独取本体值。释放仍由 World 按 id 实时执行并入账，达到爆发门槛才读爆发时钟。接触、状态、爆发与终止事件按原序在同一次回调内同步输出，仍先于触发与睡眠摘要。没有跨进程发日志或异步提交。

纯值模块合并能量池更新、按次序直接支付泄漏和光、跳过无规则的观测构造、直接构造有序状态列表。World 一次归约各响应账，按相同顺序累加舍入尾差。[Elixir Stream](https://hexdocs.pm/elixir/Stream.html) 的惰性枚举让准入模块继续独占平静判据，净热流已超出平静条件时不查询接触温差；唤醒仍按原语义查实有接触。

```mermaid
flowchart LR
    X[拍首位置与 8 m 桶] --> Y[每个不同 XYZ 排序一次]
    Y --> S[按 id 步进并排除自身]
    S --> V[按接触身份取格读数]
    V --> A[触发、执行、提交账目]
    A --> Q[按原顺序发出本拍日志]
    Q --> L[结构摘要与热提交]
```

复用上一轮冻结的真实 222 结构拍，比较事件文本、thermal 和 extra。两轮独立 VM 的结果 ETF 与日志逐字节相同（去除带耗时的 tick 摘要；`before/`、`lazy/`）。120 次回放中位，整段 reductions 278555 → 206809，步进合计 2440 → 1009 µs，结构整拍含排序、日志和 GC 2712 → 2047 µs，每拍单步最大值的中位 50 → 33 µs。这里的改前包含采集起止时间的改动。额外 16 次 OTP call_memory 归属量（`mem2`，每拍取整）为排序 153489、step_one 50391、格采样 37549、纯步进 115754、account 15318、wire 3542、事件输出 6611 字，触及接触温度查询 0 次。相同冻结拍在加惰性求值前每拍查 14 次接触温度、10222 字。以现有预留量对照，步进段的归属量级约为每结构千字，保留每结构 4096 字预留，不再抬高最小堆。GC 仍计入结构整拍。

新增反例对两个重合位置的 36 次查询独立计数，改前在建索引时算 0 次，改后两个方向共算 2 次，随后查询不再算距离。两名施法者在同一叶格施放，施放后归第二人持有，第一人到期只辐射，第二人沉积，分别断言完整事件顺序及整账。初版用首次接触触发，保护区隔热使夹具没有接触，改为定时触发以隔离读数权限。这两项与现有精确邻居、首次导热、冻结 wire、热账用例共同覆盖本轮变更。

### 首项慢步对照计划

完整窗口复测发现每拍第一项占超预算的 24/92，三档第一项中位均为 59 µs，第二项均为 8 µs。第一项多数紧随主动回收且刚刚被调入。档 b 早期插桩中第一项 site、邻居和纯步进的中位分别为 33.2、19.8、22.6 µs，第二项为 6.0、1.0、5.5 µs，慢段跨函数。以此为依据尝试只改回收位置，将同一预留提前到拍首共享索引创建前，避免将本拍临时值复制到新一代。先用档 b 60 s 正常预热、30 s 诊断窗口对照首项与整体分布、GC 交叠。仅在证据支持时保留新方案，并按原验收重新跑完整窗口。

同规模同拍号的档 b 前 60 拍对照（两次均为 13440 个单步）。提前回收后的首项 p50 无变化（55），p95 从 73 降为 64，p99 从 84 降为 66。全部单步均值从 6.80 降为 6.04，p99.9 从 68 降为 61，最大从 125 降为 81，未见单步内 GC（`early/`，短窗 1/1，2 excluded）。保留前置回收，不能从此推断长窗口能通过。首项冷读仍有额外开销：`Canonical.property_state/3` 为完整属性读者构造 HP、防御与灵炁，而本模块只需热值。已核查所有调用只传入 target_at 的当前实占用身份，热域在热拍步进前已经结算。按原 Damage.key 读同一份稀疏记录，缺温度仍按同一个 ambient_at 取值，避免首次读数无关的属性构造。用原冻结拍、保护区及热模块回归检查逐位等价。

### 第一版完整复测与 NIF 边界

第一次三档全窗（seed 209142，788.7 s，`magic2/final`）仍为 0/3，仅单步最大值失败。每档原始逐步清单与汇总在 `*-all.csv`、`over-100us.csv`、`analysis`。全体 285004 步中 92 步超过 100 µs，占 0.03228%。均无步内 GC，25 步中 BEAM 调出累计时长足以覆盖超额，其中 6 步调出本身超过 100 µs；其余 67 步仍有无法解释的残差。最长的三步均未见调度线程在 Linux 客体切走。未证明“全部是系统抢占”。

|档|样本|单步 p50 / p95 / p99 / p99.9 / max|每拍最大值 p50 / p95 / p99|超过 100 µs|均值|分区最大|整段 tick/4 p95|
|---|---:|---:|---:|---:|---:|---:|---:|
|a|123724|4 / 15 / 31 / 71 / 380|61 / 111 / 233|39|6.10|5028|6993|
|b|107520|5 / 19 / 38 / 74 / 496|61 / 122 / 179|40|7.05|2686|7207|
|L8-2|53760|5 / 16 / 34 / 72 / 486|61 / 109 / 176|13|6.85|2323|7169|

**Rust 评估。** [OTP erl_nif](https://www.erlang.org/docs/26/man/erl_nif.html) 建议不可拆且可能超过约 1 ms 的任务移到 dirty scheduler。小型普通 NIF 在一次调用中可以减少 BEAM 分配和 reductions 调出，却仍运行在可被操作系统和宿主机抢占的线程上，也不能省掉 World 读数、触发预算、沉积和计账。整批进入 dirty CPU 池还会增加排队、切换及参数转换。只迁移纯计算需要重新验证 mJ 舍入、浮点运算顺序、同分排序和规则状态，保持 World 为唯一写者，避免复制第二份运行态；单步全链路最大墙钟不会因此获得硬保证。不应以批均值替代单步，更不能从墙钟扣除暂停。按当前证据不额外引入 NIF。

### 观测说明

这次主动把共享排序移入拍首索引，并在步进循环后统一输出事件。故 step_us 包含实际读数、排除自身、纯步进、触发、沉积、记账、生成事件及线上记录，跨版本比较还必须看含共享准备和全部日志开销的结构 elapsed_us 与整拍回调。原始指标始终取实际差值，保留分母、峰值、采样窗口、阈值和所有异常样本。

可设置 LOAD_STEP_TRACE_DIR 指向本次独占的 WSL 本地目录。测试用例用 OTP runtime_tools 的原生文件跟踪端口，在 World 调度、GC 和每拍一次 step_times/2 入口采样，附带同一份逐步起止时间，文件按场景隔离。没有逐函数回调或按耗时触发的生产分支，开启跟踪仍有开销。Linux 辅助观测在外部按目录记录的本次 PID 关联普通调度线程，只用普通权限，未改宿主机或系统调度参数。每档切换文件由子进程持有并在结束时关闭。每次压测单 VM、单独测试库、逐档执行，整轮限时 1100 s，不启用网络服务或 QUIC。

`magic2` 即本机工作树下 `.demo/observe/magic2`。本轮复判脚本 `decode_port.exs`、`analyze.py`、`aggregate.py` 和原始跟踪留在该观察目录。CSV 字段中，tick 为热提交拍号，ordinal 为当拍真实次序，beam_out_us 为 BEAM 调出时长，linux_off_us 为在 BEAM 仍调入期间该线程被 Linux 切出的时长，gc_us 为 GC 相交时长，remaining_us 含执行、未观测暂停与约 1 µs 的时间量化误差。evidence 表示观测到的哪一项在时长上足以覆盖超额，residual 表示不足以解释。不能由未切出直接推出在执行 Elixir，更不能推出被 Windows 抢占。正式窗口不记录每个函数调用，函数轨迹来自独立诊断。各分位数取升序下标 floor(n×p)，最大值取末项。按 tick 重算 p50/p95/max、分区合计和均值，与原判定 JSON 交叉核对。档 a 有些拍补施后超过 256 个结构，按实际步数统计。

### 最终复测（提前回收与精简格温读取）

WSL 原生、工具链和场景同基线，独占本地 PG 14.24 端口 58149，每个 Mix VM 独立建库销毁。以下命令在 `apps/voxel_region` 下执行。全部观察产物保留在 `.demo/observe/magic2/`，第一版见 `final/`，最终版见 `accept/`。

- `MIX_ENV=test mix compile --warnings-as-errors` 通过，0 警告（`build-accept` 和 `compile-accept`）。
- `mix test --no-start test/magic_*_test.exs` 195 passed，3 excluded（单独跑的 load），53.8 s（`magic-accept`）。
- `mix test --no-start test/overlay_log*_test.exs test/page_*_test.exs test/thermal*_test.exs test/momentum_slice*_test.exs` 186 passed，8 excluded，41.3 s（`related-accept`）。测试文件有原有 unused require、0.0 模式等警告。早期探针直接引用未加载的 dbg 出现警告，已改为只在启用诊断时显式从本机 OTP 加载 runtime_tools。
- 最小验证命令为 `mix test --no-start test/magic_structure_world_test.exs:1373 test/magic_structure_world_test.exs:1400 test/magic_structure_neighbors_test.exs test/magic_structure_test.exs test/magic_structure_wire_samples_test.exs`（28 passed，39 excluded，`green2`）。原版、每轮及最终冻结输入比较均保留。最终 `replay-accept` 日志文本和 thermal / extra 确定性 ETF 与 `before` 经 cmp 完全相同；120 次回放中位为 205502 reductions、981 µs 总步进、1962 µs 结构整拍。
- `mix test --no-start --only load test/magic_load_test.exs`，LOAD_OUT 指向 `accept`，LOAD_STEP_TRACE_DIR 指向 WSL 本地本次专属目录，未覆盖任何时长，seed 21381，788.9 s，**0/3 passed**。b → L8-2 → a，全部 1200 拍完成。唯一未通过项为单结构最坏 100 µs，已保留 known_gaps 的例外。

|档|实际步数|全部单步 p50 / p95 / p99 / p99.9 / max（µs）|每拍最大值 p50 / p95 / p99（µs）|超 100 µs|占比|
|---|---:|---:|---:|---:|---:|
|a|123724|4 / 12 / 30 / 61 / 559|51 / 101 / 225|26|0.02101%|
|b|107520|5 / 12 / 33 / 64 / 193|51 / 106 / 155|35|0.03255%|
|L8-2|53760|5 / 13 / 33 / 63 / 160|51 / 82 / 113|7|0.01302%|

|档|平均 µs|分区最大 µs|整段 tick/4 p50 / p95 / max µs|热事务 p95 B|World 回调 p95 µs|子步/50 ms 最大|
|---|---:|---:|---:|---:|---:|---:|
|a|5.61|2748|3923 / 6199 / 7934|13809|20062|1.0000000000000018|
|b|6.27|2575|4051 / 6304 / 9181|12036|18286|1.0000000000000007|
|L8-2|6.46|2422|4091 / 6218 / 7652|9617|16764|1.4444444444444446|

共 285004 次、68 次超标（0.02386%），第一项超标从 24 次降到 10 次。三个场景逐拍重建的分区和单步统计与 JSON 一致，采样覆盖、身份唯一、连续拍号均通过。未发现任何单步区间跨 GC。68 次中 22 次有 BEAM 调出，9 次调出总时长足以覆盖超额；其中 5 次调出本身超过整个预算。其余 59 次无法将剩余时间唯一分摊给代码执行与不可见的 VM 暂停。未见在 BEAM 调入时段内重叠的 Linux 调度切出，跨时钟偏移前后差不超过 5 ns。唯一超过 500 µs 的步骤是 a 第 429 拍第 135 个结构 {1204, 0}，单步 559 µs，其中第 2.7 至 546.8 µs 在 Magic.Structure.load_ratio/1 处调出，调出累计 544.11 µs，期间 Linux 线程未切出。正式结果没有减去该时间。不能承诺普通 BEAM / WSL 的硬实时上限，也不能把剩余 59 次一概归给 OS。

本机跟踪归档 `raw.tar.gz` 保留各阶段事件、时钟与 OS 切换。可将其解压到空目录 R，执行 `elixir decode_port.exs R/accept/*/`、`python3 analyze.py R/accept accept`、`python3 aggregate.py accept`（路径相对 `.demo/observe/magic2/`）。辅助程序 `switch.c`、`watch.py` 用于收集 Linux 切换，正式测试只依赖 OTP 追踪，原有无跟踪默认入口保留。UDP 基线 106，过程快照 104–109，结束 106；专用 PG 已停止，未遗留测试 VM 或观测进程。

<details>
<summary>最终全部 68 次超时明细（µs，按档和墙钟耗时排序）</summary>

原始数据见 `accept/over-100us.csv` 及各档 `*-all.csv`。每行步内 GC 和已观测 Linux 调出均为 0。调出指 BEAM 调出，余量含代码执行和不可观测暂停。函数列为调出时的运行位置，不能直接当作对应函数的 CPU 耗时。

|档|拍|结构 id|当拍次序|墙钟|调出|余量|证据|调出位置|
|---|---:|---|---:|---:|---:|---:|---|---|
|a|429|{1204, 0}|135|559|544.11|14.89|调出可解释超额|`2.7..546.8:Magic.Structure.load_ratio`|
|a|562|{1931, 0}|90|269|0.0|269.0|仍未定因|—|
|a|468|{131, 0}|60|259|0.0|259.0|仍未定因|—|
|a|354|{1021, 0}|77|233|0.0|233.0|仍未定因|—|
|a|288|{138, 0}|63|225|0.0|225.0|仍未定因|—|
|a|562|{51, 0}|23|223|0.0|223.0|仍未定因|—|
|a|579|{2206, 0}|170|160|0.0|160.0|仍未定因|—|
|a|389|{1547, 0}|240|151|0.0|151.0|仍未定因|—|
|a|121|{321, 0}|125|142|0.0|142.0|仍未定因|—|
|a|171|{364, 0}|140|141|1.17|139.83|仍未定因|`1.9..3.0:Map.get`|
|a|288|{134, 0}|61|131|0.0|131.0|仍未定因|—|
|a|345|{25, 0}|11|120|13.97|106.03|仍未定因|`71.4..85.3:Map.get`|
|a|192|{4, 0}|1|119|0.0|119.0|仍未定因|—|
|a|473|{4, 0}|1|119|19.71|99.29|调出可解释超额|`24.1..43.8:maps.find`|
|a|576|{4, 0}|1|119|0.0|119.0|仍未定因|—|
|a|212|{643, 0}|235|117|0.0|117.0|仍未定因|—|
|a|249|{17, 0}|7|117|0.0|117.0|仍未定因|—|
|a|149|{526, 0}|195|116|6.47|109.53|仍未定因|`94.8..101.3:Enum.reduce`|
|a|234|{14, 0}|6|113|0.0|113.0|仍未定因|—|
|a|439|{1118, 0}|107|112|0.0|112.0|仍未定因|—|
|a|184|{90, 0}|41|110|100.34|9.66|调出可解释超额|`1.9..102.3:World.Structures.select_neighbors`|
|a|271|{451, 0}|87|109|0.0|109.0|仍未定因|—|
|a|132|{4, 0}|1|108|0.0|108.0|仍未定因|—|
|a|350|{136, 0}|62|105|0.1|104.9|仍未定因|`0.0..0.1:World.Structures.-tick/4-fun-3-`|
|a|582|{2143, 0}|150|104|3.0|101.0|仍未定因|`98.9..101.9:World.MagicAdmission.asleep?`|
|a|594|{2522, 0}|253|101|0.0|101.0|仍未定因|—|
|b|461|{1045, 0}|95|193|0.0|193.0|仍未定因|—|
|b|587|{2036, 0}|211|184|2.75|181.25|仍未定因|`1.1..3.8:gb_trees.delete_1`|
|b|371|{1336, 0}|200|160|151.41|8.59|调出可解释超额|`2.7..154.1:erlang.++`|
|b|361|{17, 0}|7|156|114.68|41.32|调出可解释超额|`4.1..118.7:Integer.floor_div`|
|b|569|{1966, 0}|188|155|0.0|155.0|仍未定因|—|
|b|447|{4, 0}|1|151|0.0|151.0|仍未定因|—|
|b|332|{1284, 0}|187|146|112.43|33.57|调出可解释超额|`4.4..116.8:gb_trees.insert_1`|
|b|348|{4, 0}|1|144|0.0|144.0|仍未定因|—|
|b|291|{436, 0}|66|143|0.0|143.0|仍未定因|—|
|b|246|{973, 0}|208|136|0.0|136.0|仍未定因|—|
|b|202|{268, 0}|107|130|0.0|130.0|仍未定因|—|
|b|505|{34, 0}|15|129|0.0|129.0|仍未定因|—|
|b|332|{1207, 0}|155|128|0.0|128.0|仍未定因|—|
|b|444|{1166, 0}|139|123|5.42|117.58|仍未定因|`102.5..107.9:Enum.-map/2-lists^map/1-1-`|
|b|332|{1221, 0}|161|120|0.0|120.0|仍未定因|—|
|b|187|{140, 0}|64|119|0.0|119.0|仍未定因|—|
|b|557|{4, 0}|1|119|3.86|115.14|仍未定因|`12.2..16.1:MmoContracts.Voxel.Payload.value`|
|b|385|{957, 0}|86|117|0.0|117.0|仍未定因|—|
|b|420|{994, 0}|95|113|0.0|113.0|仍未定因|—|
|b|492|{1724, 0}|205|113|0.0|113.0|仍未定因|—|
|b|348|{10, 0}|4|112|27.42|84.58|调出可解释超额|`41.8..69.3:Enum.-reduce/3-lists^foldl/2-0-`|
|b|516|{12, 0}|5|112|0.0|112.0|仍未定因|—|
|b|241|{129, 0}|59|111|0.0|111.0|仍未定因|—|
|b|600|{1763, 0}|119|111|0.0|111.0|仍未定因|—|
|b|184|{146, 0}|65|110|4.54|105.46|仍未定因|`5.6..10.2:Enum.-reduce/3-lists^foldl/2-0-`|
|b|332|{1226, 0}|163|110|0.0|110.0|仍未定因|—|
|b|525|{4, 0}|1|110|0.0|110.0|仍未定因|—|
|b|528|{1729, 0}|139|106|0.0|106.0|仍未定因|—|
|b|265|{1116, 0}|219|105|0.0|105.0|仍未定因|—|
|b|452|{964, 0}|87|105|0.0|105.0|仍未定因|—|
|b|318|{947, 0}|83|103|0.0|103.0|仍未定因|—|
|b|332|{1308, 0}|196|102|84.87|17.13|调出可解释超额|`4.0..88.9:Magic.Structure.steady_load`|
|b|122|{123, 0}|56|101|0.0|101.0|仍未定因|—|
|b|269|{134, 0}|61|101|0.0|101.0|仍未定因|—|
|b|327|{903, 0}|71|101|0.0|101.0|仍未定因|—|
|L8-2|355|{69, 0}|19|160|13.31|146.69|仍未定因|`7.3..20.6:maps.merge`|
|L8-2|214|{4, 0}|1|120|6.41|113.59|仍未定因|`103.3..109.7:erlang.++`|
|L8-2|355|{6, 0}|2|115|48.67|66.33|调出可解释超额|`64.9..113.6:Magic.Structure.wire_temperature`|
|L8-2|218|{4, 0}|1|113|1.34|111.66|仍未定因|`37.6..38.9:Enum.-map/2-lists^map/1-1-`|
|L8-2|321|{818, 0}|53|108|0.0|108.0|仍未定因|—|
|L8-2|272|{1106, 0}|193|106|0.0|106.0|仍未定因|—|
|L8-2|183|{242, 0}|85|102|1.11|100.89|仍未定因|`1.9..3.0:Enum.-reduce/3-lists^foldl/2-0-`|

</details>

## 用户批准的收口门禁（2026-12-13）

用户批准把单步门槛修订为**每档完整窗口内所有结构单步的 p99.9 ≤ 100 µs**。普通 BEAM 和 WSL 不承诺硬实时调度；保留每个墙钟异常样本、最大值与超过 100 µs 的次数，只改变单步判定。此前 0/3 均是原门禁的实际结论，不重判旧窗口。其余硬门槛、原百分位算法、负载、预热、持久化与广播不变。

测试侧采用 [OTP Trace Sessions](https://www.erlang.org/docs/29/apps/kernel/trace.html) 的隔离会话，仅跟踪本档 World 对 step_times/2 的本地调用，每拍一次。按已完成拍的结构日志拍号读取同一批起止时间，排除预热后逐拍对照 structures，窗口样本总数也必须与日志之和相同。默认不开 running、GC、逐函数追踪或文件端口。深度诊断仍可独立开启。新单步分布用 [PostgreSQL percentile_disc](https://www.postgresql.org/docs/current/functions-aggregate.html) 同义的离散最近秩，即 n 个升序样本从 1 起取 ceil(n × p)，以整数运算避免小数边界偏差。验证矩阵为无数据库的 1000 样本单测（1 / 2 个超时、逐拍缺样反例）、编译、魔法回归和无诊断环境变量的默认三档。只有新窗口实际 3/3 才按原退出条件关闭例外。

### 正式收口实测（3/3 passed）

本次基于 `77ed148f`，只改测试和文档。WSL Linux 原生，i7-13700F、24 调度器、OTP 29、Elixir 1.20.5，独占本机 PostgreSQL 14.24（127.0.0.1:58151）。沿用同一预热、手动热拍、正常补施、两个订阅、正式数据库写入、分页与计量。每档预热 120 拍，正式命令未设置 LOAD_OUT、LOAD_STEP_TRACE_DIR 或任何时长覆盖，原生时钟间隔 500 ms。测试 VM 串行执行 L8-2、a、b，单轮限时 1100 s。2026-12-13 13:14:32 至 13:27:49（本机时间），seed 923760，ExUnit 用时 789.3 s，输出 `Result: 3 passed`。

|档|完成拍 / 窗口|结构 / 醒着热节点 / 规则 p50|单步数|单步 p50 / p95 / p99 / p99.9 / max（µs）|超 100 µs 次数|逐拍最坏 p50 / p95 / max（µs）|
|---|---:|---:|---:|---:|---:|---:|
|a|480/480 · 240 s|256 / 16 / 64|123724|4 / 8 / 20 / **59** / 573|29|48 / 117 / 573|
|b|480/480 · 240 s|224 / 16 / 64|107520|5 / 9 / 26 / **69** / 662|31|50 / 108 / 662|
|L8-2|240/240 · 120 s|224 / 16 / 64|53760|5 / 9 / 24 / **60** / 138|7|49 / 91 / 138|

|档|平均 µs|分区合计 p50 / p95 / max µs|结构整拍 p50 / p95 / max µs|热事务 p95 B|World 回调 p95 µs|每 50 ms 子步最大|积压变化|判定|
|---|---:|---:|---:|---:|---:|---:|---:|---|
|a|4.92|1160 / 1688 / 2990|3529 / 5717 / 6410|13809|18009|1.0000000000000018|0|通过|
|b|5.48|1130 / 1652 / 2584|3620 / 5724 / 6946|12036|17439|1.0000000000000007|0|通过|
|L8-2|5.57|1147 / 1642 / 2175|3690 / 5758 / 6568|9617|15668|1.4444444444444446|0|通过|

每档每拍采集数与结构日志相等，总数也与对应窗口的 structures 之和一致。三档共 285004 次，超过 100 µs 的 67 次（0.02351%）全部保留。L8-2 的 82 g、41 J/K 反例在窗口中有 30 拍端口温度至少 1500 K。新门禁满足用户批准的尾分布目标，仍存在超过 100 µs 的单次停顿。下游看单步分布用 JSON 的 `structure_step_us`，旧的 `world_tick_us.structure_step_max` 仍是每拍最大值的分布。

### 复现、验证及合拢

在 WSL 的 `apps/voxel_region` 运行，工具链 PATH 与前述基线一致，MMO_DB_HOST、MMO_DB_PORT、MMO_DB_USER 指向独立测试集群，不设置 MMO_TEST_DB_NAME。原始证据保存在本工作树 `.demo/observe/magic3/`。

- `mix test --no-start test/magic_step_trace_test.exs` 改前 0/1、改后 1 passed（red、green）。同一窗口两拍共 1000 个样本，1 个与 2 个 200 µs 分别得到 p99.9 = 100 和 200，只有前者通过；末拍少 1 个样本显式失败。
- 单独在冻结的第 118 拍同时启用默认和深度跟踪，两个通道的 222 次单步严格相同（compat.exs、compat.log、compat/）。正式三档没有开启此诊断。
- `MIX_ENV=test mix compile --warnings-as-errors` 退出码 0，零警告（compile）。`mix test --no-start test/magic_*_test.exs` 串行复测 196 passed、3 excluded，48.1 s（regression，seed 407198，排除项另跑）。首次回归与独立诊断 VM 启动重叠，既有 `magic_world_test.exs:299` 未读到脚下热源（magic，195/196）；未确认其原因。`mix test --no-start test/magic_world_test.exs:299 --seed 809498` 独立重跑 1 passed、14 excluded（isolated）。未改该用例。测试文件仍有原有的 unused require Logger 警告。
- `mix test --no-start --only load test/magic_load_test.exs` 完整通过，见 `accept/run.log` 和 `accept/{tier_a,tier_b,l8_2}.json`。主机 UDP 基线 107，运行中 107 / 112，结束 107。测试库已销毁，临时 PG 集群已停并清理，无遗留观测进程。
- 已按退出条件从 `docs/00-current-truth/impl/known_gaps.md` 移除魔法 v2 P1 性能例外。等待 `dyzdyz010/magic-p2c-server` 合入 `master` 后再统一合拢。依次保留 `f832753d` 的增量存储、`77ed148f` 的步进与本次测试门禁。合并时核对新增结构字段的完整记录和后像、拍首位置与接触权限、step_times/2 的拍号和起止参数、voxel_structure_tick 的计数字段，按合并后的目录与负载重跑同一组命令。本次未操作 master 或其他工作树。

## P2-C、P2-D 合并验收计划

在 46f4ccbc 上按双亲历史合入 89310dbf（分叉点 2fb40cc7）。复用 [P2 端口和规则决策](2026-12-06-magic-p2-ports-and-rules-decision.md) §6–7 及本稿的持久化、步进与测试口径。仅服务端，不改目录、字节、门槛和客户端。保留一步一账、拍首先扣供能与冻结光样本、折叠阀及同序日志。新字段变化的结构须保留完整后像，不按字段名猜测可省项。

最小交接测试使用 MagicWorld 独立日志，真实 World、热内核、时钟和角色替身；先吸收并产生签名，再造持续供能灯与守门核。核对遮挡、透光的两拍实际日志、完整检查点、页切点接后缀和 World 重启。验证链身份、签名、光感、展开计时、余额与整数账一致；复用原有断链、三核、旧记录、损坏拒绝与冻结样本。按三个应用编译、跨应用合同、魔法、日志页热及动量定向回归，最后在最新发布目录复跑原负载命令。

### 双亲合拢与语义核查

本次在 `dyzdyz010/magic-concurrency-opt` 执行 `git merge --no-commit dyzdyz010/magic-p2c-server`，第一父提交 `46f4ccbc`，第二父提交 `89310dbf`，保留 P2-C `7967db06` 和 P2-D 的历史。冲突仅在 `magic/structure.ex` 与 `world/structures.ex`。

- `Magic.Structure.step/4` 先扣干预预付，再按整数到达能量、热通量、已吸收量、当前容量和阀门决定实收。光耗取 emission_w，保留泄漏先于发光的支付顺序。运行态用响应后负载和有效发光功率，终止态沿用终止前读数。状态列表保持 folded、overline、feeding、vent_damaged 的原序，只有实收正值才报 feeding。
- `World.Structures` 先按时间淘汰签名，同一位置快照供邻居、光源、传输路径和扰乱场共用。折叠核仍计算邻居、光感、规则、欠账和释放剂量，折叠及过渡时关闭对外端口，按拍末状态判平静。Supply.prepare 可能改变吸收体、签名和链，步进读取准备后的条目，按 id 顺序维护触发预算和三核准入。实付余额随热事务提交，拒收余量按原链退热一次。供能读数、光感与折叠变化和拒绝事件并入同一拍末日志序列；即时接触仍在接触提交时输出。
- 前缀是完整记录。结构新增字段和 feeds 出现任何变化时，短记录重构后无法与新条目严格全等，故落完整记录；其余常变热字段仍走原短后像。sampled_signatures 和热账保留原 thermal 整值替换，余额走同一事务的 caster_energy。恢复时校验链、折叠标志、核数、读数与签名。没有更改 World.Log、页格式、步进计时位置和验收阈值。协议与目录按传入分支保留，负载测试只更新了原文中已过期的目录说明。

```mermaid
flowchart LR
    I[拍首 XYZ 和邻居排序] --> L[LightSample 冻结读数]
    L --> S[Supply 扣款和截流]
    S --> T[按 id 读准备后的条目并步进]
    T --> A[结算实收、退热与响应]
    A --> J[供能余额、结构增量和热账同笔追加]
    P[完整页或旧检查点] --> R[按 seq 重放]
    J --> R
    R --> V[校验结构、链、签名与折叠状态]
```

### 合拢验证

- P2-C 的密钥盾测试原先假设末帧为全表，合并初跑 30/31（`p2-first`）；改为检查出生增量的完整私密记录，仍验证广播中没有密钥。新增组合用例先通过正式吸收取得签名，结清火球终止和下一拍的释放剂量后再建灯与守门核。原夹具在火球附近提前建灯，日志证实下一拍的剂量摧毁了灯（`release`），没有修改物理结果。隔墙移除后同一条热事务含持续供能灯短后像、守门核展开完整记录。经 PG 行编解码对照完整热状态，将相同后缀分别接到已发布页和旧检查点，实际重启 World 两次，逐字段比较结构、链、光感、签名、余额及整数账。再推进一拍，累计供能从 1000000 到 1500000 mJ，展开计时减一。角色替身保持同一有效会话，不推断真实角色进程退出后旧链仍可扣费。
- 四个同时折叠的日志反例实测顺序 11、5、7、9，拒绝日志提前（`order`）。修复后按 5、7、9、11 输出，P2-C/D 定向 `mix test --no-start test/magic_p2{c,d}*_test.exs` 32 passed（`p2-after`）。
- WSL Linux，OTP 29、Elixir 1.20.5。Scene 的移动内核构建脚本会生成相邻客户端头文件，所以把当前合并源码与 Hello 65 对应的 Voxim `4ca7824d` 移动内核及空间常量导出到临时构建目录，单独编译 Scene；未改任何其他工作树。独占 PG 14.24 使用 127.0.0.1:58153，测试 VM 独立建库和销毁。证据根为本工作树 `.demo/observe/magic4/`。

|应用|命令|结果|
|---|---|---|
|mmo_contracts、scene_server、voxel_region 各自目录|`MIX_ENV=test mix compile --warnings-as-errors`|三项通过，门禁零告警（gate-*）。初次准备依赖有既有第三方与 Rust slope 告警。|
|mmo_contracts|`mix test --no-start test/mmo_contracts/magic_wire_test.exs`|22 passed（contracts）|
|scene_server|`mix test --no-start test/scene_server/movement/cast_action_test.exs`|16 passed（scene-final）|
|voxel_region|`mix test --no-start test/magic_*_test.exs`|228 passed，3 个 load 另跑（magic）|
|voxel_region|`mix test --no-start test/overlay_log*_test.exs test/page_*_test.exs test/thermal*_test.exs test/momentum_slice*_test.exs`|186 passed，8 excluded（related）|

测试文件既有的类型反例、未用 Logger 和浮点模式等告警仍可见。只验证服务端，未做 UE 输入、渲染或网络联调。

### 合拢后正式三档（3/3 passed）

`cd apps/voxel_region && mix test --no-start --only load test/magic_load_test.exs`。WSL Linux，i7-13700F，24 调度器，OTP 29、Elixir 1.20.5。无 LOAD_* 变量，无深度跟踪，保持两个订阅、真实写库与自动页切点。单 VM，预热各 60 s，按 b、L8-2、a 串行，整轮超时 1100 s。2026-12-13 本机 13:54:01 至 14:07:15，seed 117411，ExUnit 788.4 s，`Result: 3 passed`。原始证据为 `.demo/observe/magic4/accept/run.log` 和同目录三份 JSON。b、L8-2 实际加载摘要与仓库发布文件 SHA256 同为 `d39a545d70621e3d6940e31c7f3e2d1f35e5d5ac410506362b4a7817f3eb104e`。a 仍从该目录生成 B=512 的 probe，摘要 `1abe37a0…`。三个场景的组成、窗口、积压、内核子步和耗时门槛全部通过。

|档|拍数 / 正式窗口|结构 / 醒着节点 / 规则 p50|单步数|单步 p50 / p95 / p99 / p99.9 / max（µs）|超过 100 µs|每拍最大值 p50 / p95 / max（µs）|
|---|---:|---:|---:|---:|---:|---:|
|a|480/480 · 240 s|256 / 16 / 64|123724|4 / 9 / 22 / **64** / 499|23|56 / 97 / 499|
|b|480/480 · 240 s|224 / 16 / 64|107520|5 / 10 / 26 / **70** / 250|39|57 / 124 / 250|
|L8-2|240/240 · 120 s|224 / 16 / 64|53760|5 / 11 / 30 / **74** / 2384|26|58 / 116 / 2384|

**合并前 → 合并后**，以 46f4ccbc 收口窗口和本窗口作对照。时间均为 µs。

|档|单步平均 ≤30|单步 p99.9 ≤100|分区最大 ≤26000|持久化 p95 B ≤16384|回调 p95 ≤500000|子步最大 ≤2|积压变化|判定|
|---|---:|---:|---:|---:|---:|---:|---:|---|
|a|4.92 → 5.48|59 → 64|2990 → 2637|13809 → 13815|18009 → 19289|1.0000000000000018 → 同值|0 → 0|通过|
|b|5.48 → 6.01|69 → 70|2584 → 2510|12036 → 12034|17439 → 17294|1.0000000000000007 → 同值|0 → 0|通过|
|L8-2|5.57 → 6.38|60 → 74|2175 → 7497|9617 → 9620|15668 → 15751|1.4444444444444446 → 同值|0 → 0|通过|

共 1200 拍、285004 步，超过 100 µs 的 88 次（0.03088%）全部计入。含拍首和全部同序日志的结构整拍 p50 / p95 / max 分别为 a 3771 / 6261 / 8476、b 3789 / 6030 / 8470、L8-2 3885 / 6218 / 11552 µs。L8-2 高温反例实测 30 拍。单步平均增加 0.53–0.81 µs，L8-2 分区峰值增加 5322 µs，均在门槛内。两次独立运行不能证明零耗时变化或单独归因于 P2-C/D；标准负载仍是热节点、定时火种和灯，新增端口组合由定向用例覆盖，未测全部结构同时供能、采光或触发展开的极限负载。原性能例外保持关闭。

主机 UDP 端点基线 108，验收前 107，运行期间 109 和 106，结束 106。未创建 Gate / QUIC 服务。临时 PG、测试 VM、导出的移动内核与隔离构建目录均已清理。未推送或合入 master。

## 合并主干与统一目录

目标为在 5f1337f6 所在隔离分支保留双亲历史合入 0cb03a58。实际 merge-base 为 afc81198，2fb40cc7 对应两边已经共有的电磁结算内容，可作为逐文件校对参照。保留主干机制、载具、物理与 [连施合同](2026-12-13-bounded-volley.md)，以及前述 P2 端口、日志增量和负载门禁；不切换主工作树，不改客户端。

目录沿用两个父版本的 v6、IR v2、三类下标和 SHA256 文件命名。以 P2-D 的符号、信号、旋钮和预设顺序为前缀，追加主干新符号与预设。保留 P2-C 所需的双能量槽、P2-D 允许关闭的 glow.power 调节范围，保持出生槽不变。先以两个原始文件按稳定身份核对新目录并集，再检查现有报价、回放、动量、机构和 Scene 接口；保留两方历史 JSON。重点验证重力结算和供能账不会丢失或重复，连施子体读取修改后的权威状态。最后在 WSL 独占临时库跑三档原命令，默认预热及窗口，原门槛全保留。

### 合并接缝与验收前剖析

- 实际十个冲突文件包括契约测试、魔法目录、报价、纯结构、施法、投射物、结构编排与三份测试。对 Player、Observation、Thermal、MagicAdmission、HeatCommit 和结构 World 测试的自动合并逐项复核。主干的机构、吊灯和载具保留原 owner。离线 CouplingProgram 固定在 596cab4c 上解释 65、66，线上 65 仅表示 anchor.volley。连施仍按每个子体独立授权、扣款和发布；人物射线用新接口的 cid 模式，接收器用 :receiver。
- 投射物按首个真实命中裁剪吸收路径，保留主干连续接触与位姿结算。存活者只算一次结构步进；有质量飞行体的终止或分裂按主干规则用结清重力的候选重新求值。预付链、退热、机械功预留、触发预算与日志只消费最终结果一次，远程动作落库后才执行延迟冲击任务。热账新增重力功仍用原顺序整数归约，供能与重力共同计入守恒。折叠标志、光感及缺席接触压力分别保留。短后像完整性保护未动。
- 初次扩大测试覆盖主干新增的动量、机构与载具，73/75。旋转门用例仍调用已更名的射线入口，已改为同一 cid 语义；未单独配置魔法目录的工坊世界在即时接触时把 nil 传给响应内核，改为统一使用既有 catalog_for。两条反例均由红转绿。第一次正式负载 L8-2 p99.9 为 108 µs，超出 100 µs；同期回调 p95 为 72421 µs、追加 p95 为 52691 µs。窗口间波动不能直接归于某个函数。保留失败窗口，另取该档冻结拍核实实际成本。检查发现热路径对同一状态计算三次修复单价、两次修复上限，空供能亦执行容量计算，空响应分配临时列表。依据前文 OTP 分配准则复用同一拍的纯值结果，保持冷分支原顺序和完整墙钟。用冻结输入严格比对结果和事件，再重跑回归与完整窗口。

### 统一 v6 发布物

`apps/voxel_region/priv/magic/000dd48c1c0bd6001d4fe0d93803020783c2e3422b9f8045d988716d200b44d2.json`

- SHA256 为 `000dd48c1c0bd6001d4fe0d93803020783c2e3422b9f8045d988716d200b44d2`，保留全部前导零。Catalog.published_digest/0 与 published_path/0 使用该发布物。分支历史目录均按原路径原字节保留。客户端同步由主控安排。
- 逐字段比较两份父目录。顶层仅 symbols、reserved_symbols、signals、knobs、presets 及 limits 有差异。以 d39a545d 为前缀，保留 17/20/21/22/28/32 已发布定义；追加 7903d8e8 的 65 anchor.volley 及 fire_rain、steam_mist、sky_lightning。已发布 35、预留 13、封存 18，共 66 项，0..65 无重复无空洞。全部符号参数槽和预设程序字节不变。共享的前 25 个预设没有重复，P2-C/D 的 7 个和主干的 3 个均保留，共 35 个。16 个信号与 12 个旋钮的 code 分别连续覆盖 0..15 和 0..11。glow.power 沿用 P2-D 的调节下界 0，出生槽未变；n_energy 沿用 P2-C 的 2，其余限制相同。
- 新增父目录对照用例，检查旧摘要、符号、封存、信号、旋钮和预设字节。另用 `MIX_ENV=test mix run --no-start` 遍历 priv/magic，逐个 Catalog.load、核对文件名并用各自目录 Program.diagnose_ir。12 个文件、合计 278 个预设实例全部成功（history）。

### 性能修正与最终验收

初跑 seed 39053，790.7 s，结果 1/3。a、b、L8-2 的 p99.9 分别为 122、84、108 µs，只有该项失败（accept 目录）。独立诊断用默认预热后的短窗口截取 L8-2 第 118 拍；短窗没有覆盖高温反例，不作为正式验收。复用同拍修复单价和修复上限、保留原浮点顺序线性计算邻居项，无供能和无触发时跳过无效更新。223 个结构的冻结拍用原始时间读数在前后各回放 140 次，热状态与 extra 确定性 ETF、无耗时字段的事件文本 cmp 一致。整段 reductions 中位 225817 → 209697，分区总步进中位 1316 → 1007 µs，结构整拍中位 2660 → 2035 µs，纯步进每拍归属堆字 120515 → 116278（pre、post）。实际窗口还受宿主负载与磁盘影响，不将全部变化归因于代码。

本轮证据目录为 `.demo/observe/magic5/`，最终日志在 `validated/`。WSL Linux 原生，OTP 29、Elixir 1.20.5、i7-13700F，24 调度器，独占 PostgreSQL 14.24，127.0.0.1:58155。按合入主干的 CI 固定版本 610f5fb7 导出 Voxim 移动内核和空间常量，Scene 使用隔离目录构建，避免向邻接客户端生成头文件。常规体素回归在分配的工作树内执行。最终压测使用 WSL 本地隔离构建副本，按暂存树导出核对四应用、配置与构建文件，895 个文件逐字节相同。测试未启动 Gate/QUIC，独占测试库随 VM 销毁，临时 PG、构建副本与本轮探针已清理。主机 UDP 端点基线 99，期间采样 100–115，结束 110。

|目录|命令|结果|
|---|---|---|
|mmo_contracts、scene_server、voxel_region 各自目录|`MIX_ENV=test mix compile --warnings-as-errors`|各自通过，门禁 0 警告（gate-*）|
|mmo_contracts|`mix test --no-start test/mmo_contracts/magic_wire_test.exs`|22 passed|
|scene_server|`mix test --no-start test/scene_server/movement/cast_action_test.exs`|16 passed|
|voxel_region|`mix test --no-start test/magic_*_test.exs`|267 passed，3 个 load 另跑|
|voxel_region|`mix test --no-start test/overlay_log*_test.exs test/page_*_test.exs test/thermal*_test.exs test/momentum_slice*_test.exs test/prefab_mechanism_test.exs test/coupled_mechanism_test.exs`|192 passed，8 excluded|
|voxel_region|`mix test --no-start test/electromagnetism_test.exs test/momentum_magic_wiring_batch1*_test.exs test/vehicle_*_test.exs test/mechanism_auto_trim_test.exs test/workshop_mechanism_test.exs test/world_mechanisms_test.exs test/coupled_assembly_test.exs`|81 passed|
|voxel_region|`mix test --no-start --only load test/magic_load_test.exs`|**3/3 passed**，787.0 s|

测试文件的既有类型反例、浮点模式、未用 Logger、可选 eprof 和第三方依赖准备告警独立于三应用编译门禁。最终负载 seed 99615，2026-12-13 本机 21:02:18 至 21:15:26，L8-2、b、a 串行，整轮超时 1100 s，无 LOAD_* 覆盖或额外诊断，保持 60 s 预热、两路订阅及真实写库。b 与 L8-2 的实际目录摘要与新发布物完全相同，a 按既有 B=512 规则在新目录上派生探针（摘要 2feebe24…）。原始日志及三份 JSON 位于 `validated/accept/`，已按日志中的实际输出路径和对应判定逐项核对。

|档|完成拍 / 窗口|结构 / 热节点 / 规则 p50|步数|单步平均 µs|p50 / p95 / p99 / p99.9 / max µs|大于 100 µs 次数|
|---|---:|---:|---:|---:|---:|---:|
|a|480/480 · 240 s|256 / 16 / 64|123724|5.76|4 / 11 / 32 / **82** / 4099|56|
|b|480/480 · 240 s|224 / 16 / 64|107520|5.58|5 / 9 / 25 / **67** / 272|35|
|L8-2|240/240 · 120 s|224 / 16 / 64|53760|6.16|5 / 11 / 33 / **83** / 338|25|

|档|分区合计 p50 / p95 / max µs|结构整拍 p50 / p95 / max µs|热事务 p95 B|World 回调 p95 µs|子步/50 ms 最大|积压变化|判定|
|---|---:|---:|---:|---:|---:|---:|---|
|a|1221 / 2491 / 7834|3839 / 6906 / 22595|13825|22622|1.0000000000000018|0|通过|
|b|1143 / 1676 / 2132|3690 / 5837 / 7895|12042|18434|1.0000000000000007|0|通过|
|L8-2|1242 / 1867 / 2685|3922 / 6009 / 7644|9628|17929|1.4444444444444446|0|通过|

完整覆盖 1200 拍、285004 步，116 步超过 100 µs（0.04070%），L8-2 有 30 拍高温反例。仍按批准的 p99.9 门槛判断，绝对最大值包含调度尾部，不能据此声称硬实时。原性能例外保持关闭。标准负载没有替代 UE 演示、多人联网或以所有新预设同时满载为目标的性能测试。

<details>
<summary>相对 0cb03a58 的 49 个文件（A 新增，M 修改）</summary>

两路历史比基于 2fb40cc7 估计的范围更宽。包括原分支已有的页、快照、热 NIF、运行配置及启动权限差异，无 city_plan 或 liquids 文件。主控快进前仍需在主工作区按实时脏文件集合复核。可由 `git diff --name-status 0cb03a58 <合并提交>` 重建。

```text
M	Dockerfile
M	apps/mmo_contracts/lib/mmo_contracts/voxel/payload.ex
M	apps/scene_server/lib/scene_server/movement/player.ex
M	apps/scene_server/test/scene_server/movement/cast_action_test.exs
M	apps/voxel_region/lib/voxel_region/magic/catalog.ex
M	apps/voxel_region/lib/voxel_region/magic/cost.ex
M	apps/voxel_region/lib/voxel_region/magic/program.ex
M	apps/voxel_region/lib/voxel_region/magic/structure.ex
M	apps/voxel_region/lib/voxel_region/world.ex
M	apps/voxel_region/lib/voxel_region/world/README.md
M	apps/voxel_region/lib/voxel_region/world/casting.ex
M	apps/voxel_region/lib/voxel_region/world/edits.ex
M	apps/voxel_region/lib/voxel_region/world/heat_commit.ex
A	apps/voxel_region/lib/voxel_region/world/light_sample.ex
M	apps/voxel_region/lib/voxel_region/world/log.ex
M	apps/voxel_region/lib/voxel_region/world/magic_admission.ex
M	apps/voxel_region/lib/voxel_region/world/observation.ex
M	apps/voxel_region/lib/voxel_region/world/page_load.ex
M	apps/voxel_region/lib/voxel_region/world/pages.ex
M	apps/voxel_region/lib/voxel_region/world/projectiles.ex
M	apps/voxel_region/lib/voxel_region/world/structures.ex
A	apps/voxel_region/lib/voxel_region/world/supply.ex
M	apps/voxel_region/lib/voxel_region/world/thermal.ex
M	apps/voxel_region/lib/voxel_region/world/window_snapshot.ex
M	apps/voxel_region/native/voxim_thermal/src/lib.rs
A	apps/voxel_region/priv/magic/000dd48c1c0bd6001d4fe0d93803020783c2e3422b9f8045d988716d200b44d2.json
A	apps/voxel_region/priv/magic/d39a545d70621e3d6940e31c7f3e2d1f35e5d5ac410506362b4a7817f3eb104e.json
A	apps/voxel_region/priv/magic/f0a65c1d0a722842ed2f4cc387122ed213e3edbc9a637c2b806b344129b8e8e9.json
M	apps/voxel_region/test/electromagnetism_test.exs
M	apps/voxel_region/test/magic_load_test.exs
M	apps/voxel_region/test/magic_p2b_test.exs
A	apps/voxel_region/test/magic_p2c_test.exs
A	apps/voxel_region/test/magic_p2c_world_test.exs
A	apps/voxel_region/test/magic_p2d_test.exs
A	apps/voxel_region/test/magic_p2d_world_test.exs
A	apps/voxel_region/test/magic_step_trace_test.exs
M	apps/voxel_region/test/magic_structure_neighbors_test.exs
M	apps/voxel_region/test/magic_structure_world_test.exs
M	apps/voxel_region/test/magic_v3_ports_test.exs
M	apps/voxel_region/test/momentum_magic_wiring_batch1a_test.exs
A	apps/voxel_region/test/support/magic_step_trace.exs
A	apps/voxel_region/test/support/magic_world.exs
M	apps/voxel_region/test/support/world_fixtures.exs
M	apps/voxel_region/test/test_helper.exs
M	config/runtime.exs
M	docs/00-current-truth/impl/known_gaps.md
M	docs/10-active/magic/2026-12-06-magic-p2-ports-and-rules-decision.md
A	docs/10-active/magic/2026-12-13-magic-high-concurrency-opt-decision.md
M	rel/overlays/bin/server
```

</details>
