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
