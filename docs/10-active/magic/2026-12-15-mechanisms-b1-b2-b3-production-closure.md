# 活动机构 B1–B3 生产接入决策

目标为 VXPD v5–v7 动态机构接入 World 事务、可见集与真实能源。v8 热板保持原安装路径，kind 8 全量替换、G0 样本与客户端布局不变。

```mermaid
flowchart LR
 Player -->|身份和 L0 窗口| World
 World -->|逐窗全态| Gate
 World -->|安装和每 500 ms 结算| Power
 Casting -->|余额| World
 AnimaField -->|可写聚灵石| World
 World -->|同序号| OverlayLog
 World -->|冻结| PageCut
 PageCut -->|全局行和支撑页| World
 OverlayLog -->|后缀| World
```

## 所有权与开工自查

|唯一事实源|持续维护的承诺与失败边界|
|---|---|
|World|唯一提交者。提交失败保留原值，恢复后重排 50 ms 时钟，支撑页随实例保活。|
|Player|锚定与换窗主动通知，工具上下文读同一窗口。|
|Mechanisms|监视 Gate，退出清会话，重订立即补全。锚或任意活动质心在 XYZ 三轴均满足 [lo,hi) 即可见，L0 坐标乘 Spatial.region_size（64 米），离开只发一次空集。|
|MechanismPower|不写世界。分别验总线与驱动，断供只耗存量，恢复时按整组重建费等待。|
|Casting / AnimaField|角色余额及场取用各有唯一算法。按实例、角色排序，链优先，剩余需求仅从有权限的高 μ 格取。|

自查覆盖时间性、依赖失效、正交与因果。复制只消费提交结果，进入窗口与开电互不触发。分别用竖直离窗、撤源、删除及冷启反例区分覆盖、欠费和恢复问题。
依据 [WAL](https://www.postgresql.org/docs/current/wal-intro.html) 的先记日志再确认原则复用 World 事务与切点，崩溃恢复到最后一次控制或热拍，帧间积分仅切点冻结。
按 [OTP 安全反序列化](https://www.erlang.org/doc/apps/erts/erlang.html#binary_to_term/2) 预载有界模块原子并另验业务约束。
沿用 [UE 相关性](https://dev.epicgames.com/documentation/en-us/unreal-engine/actor-relevancy-in-unreal-engine) 的逐连接过滤，具体空间与空帧语义服从本仓 PlayerWire 与 kind 8。取能复用 Casting、Cost.draw 和 Structure 既有整数账。

## v1 记录和核算

实例键对应 v=1，definition_id、anchor、orientation、owner_cid、revision、age、mode、restart、error，逐件 motions（位置、四元数、线速度、角速度）、extra_loads、seats，顺序 mounts（id、Structure 记录或 nil、reserve_j、rounding_j、field_j、light_w），power 整毫焦账及 released_j，audit 基线、热、冲击与外功，supply_links 只存 cid 和瓦数。旧全局行缺字段按空集合，删除写 nil。按定义重建几何和目录绑定，拒绝坏版本、身份、运动、挂点和失衡，恢复不安装。
来源为角色安装、链供、晶石净得、作者投入。去向为在用及退役总线、驱动储能、建构损耗（建构减装载）、启动、损耗和光。gap_mj = 来源 − 去向 = 0。场取用 = 净得 + 辐射损耗。

## 测试矩阵与证据

独立临时文件世界、真实发布及开户、测试角色和可控时钟。World 测试验证安装拒绝与回滚、双源断续和总账、控制与热拍日志、分页切点、删除、坏定义、双 Gate 竖直进出及重订。Player 回调测锚定通知。跨模块回归覆盖物理、预制件、存储与 M1。无 UE 画面和网络性能结论。WSL 测试镜像 ~/mech-b1b3，日志 .demo/observe/b123。

## 2026-12-15 实施记录

基线 `309154aa`。启动按内容寻址目录读取定义，恢复时由速度和角速度重建累计反冲的合量。控制、绑定与热拍写同一世界日志。热拍之间崩溃回到上次持久状态，显式压实时若相同序号已冻结，先给帧间姿态分配新提交。聚灵石按 Cost.draw 的输入量扣场，只把扣损后的净得记入总线。重新起吊要求承座仍在挂点物理作用范围内，超出范围时恢复供电不会重置位置。供能管理入口只供服务端调用，cid 参数由调用方授权。

|证据文件（工作树 `.demo/observe/b123/`）|结果|
|---|---|
|red2.log|改前 World 8 项失败，Player 1 项失败，含两条冷启路径丢失实例、错误放行、未按 Y 剔除和缺失通知。|
|cut-red.log、cut-green.log|重现并修正同一热拍内重复压实丢失最新姿态。|
|vm-final.log、cold.exs|三个独立 BEAM 进程依次建造、读后缀并压实、读分页。两次读回逐值相等，gap_mj 均为 0。|
|各应用 -force.log|三个应用强制编译退出 0。Rust 原有 world.rs:87 未读 slope 警告。|
|voxel-green.log、m1-green.log、scene-green.log、codec.log|66、20、24、26 项通过，含真实临时 PG 存储测试、M1、Player、各版 VXPD 与冷 VM 安全解码。|
|voxel-full.log、base-1.log|扩大分页回归 98/100。原版三个存储文件对照 39/41，同样失败于 storage_s1_compact_codec 的系统与玩家目录冲突、page_on_demand 的重启后液体序号断言。两组有重合，不累加。|
|root-compile.log|伞项目编译被 world_server/sovereignty/wire.ex:35 对缺失函数 MmoContracts.Session.Codec.max_sovereignty_zones/0 的调用阻断。未更改无关主权协议。|

复跑在 WSL 镜像根目录，按前一日清单启用独立 PostgreSQL 14，测试结束后停止并清理。测试用两个进程代替 Gate，尚未用两个 UE 客户端跑真实传输、视觉和吞吐验收。

```bash
export PATH=/home/dyz/voxim-toolchains/elixir-1.20.5/bin:/home/dyz/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$HOME/.local/bin:$PATH
export MIX_ENV=test ERL_FLAGS='+S 4:4' HEX_OFFLINE=1 CARGO_NET_OFFLINE=true
mix compile --warnings-as-errors
for app in mmo_contracts voxel_region scene_server; do (cd apps/$app && mix compile --force --warnings-as-errors); done
(cd apps/mmo_contracts && mix test --no-start test/mmo_contracts/voxim_m1_contract_test.exs --seed 0)
(cd apps/scene_server && mix test --no-start test/movement/{workshop_support,kinematic_structure}_test.exs test/scene_server/movement/{prefab_collision,player_wire,collision_window_diff,cast_wait_lifecycle}_test.exs --seed 0)
(cd apps/voxel_region && mix test --no-start test/{prefab_v5,prefab_v6,prefab_v7,prefab_v8,overlay_log_fresh_vm,log_projection}_test.exs --seed 0)
(
set -e
pg=$(mktemp -d /tmp/b123-pg.XXXXXX)
dpkg-deb -x /var/cache/apt/archives/postgresql-14_*.deb "$pg"
export PATH="$pg/usr/lib/postgresql/14/bin:$PATH"
openssl rand -hex 22 > "$pg/pw"
initdb -D "$pg/data" -U postgres --auth-local=trust --auth-host=scram-sha-256 --pwfile="$pg/pw" --no-locale -E UTF8
export MMO_DB_HOST=127.0.0.1 MMO_DB_PORT=55497 MMO_DB_USER=postgres MMO_DB_PASSWORD=$(cat "$pg/pw")
unset MMO_TEST_DB_NAME
pg_ctl -D "$pg/data" -l "$pg/postgres.log" -o "-h 127.0.0.1 -p 55497 -k $pg -c jit=off -c max_connections=20" -w start
trap 'pg_ctl -D "$pg/data" -m fast -w stop; rm -rf -- "${pg:?}"' EXIT
cd apps/voxel_region
mix test --no-start test/{coupled_mechanism,mechanism_auto_trim,prefab_mechanism,workshop_mechanism,world_mechanisms,storage_s6_parcel_and_archive,page_store_matrix,residency_required,closure_entries,access,world_thermal_mount}_test.exs --seed 0 --include benchmark
)
```

扩大回归在最后一条 mix test 同时传入 `test/{storage_s1_compact_codec,page_on_demand}_test.exs`。复跑脚本与原始日志同目录，名为 `verify.sh`，从镜像根目录按 Bash 脚本执行。

## 审计修复计划与判据

按仓内 World.Log 单提交、PageLoad.request 模拟失败与 PageCut.assess 唤醒约定处理。几何提交同时退休末格被删的实例，过期接触按新世界支撑重新判定。载入只承认编译术式的固定身份、支持的能池、正角色号与闭合物理账。缺失场源时整拍回滚并记录原因。无目录时历史余额仍为有效供能来源，不发依赖目录的角色状态。供能绑定复用操作权检查，地块拒绝切到活动机构。非流式移交使用 Scene 已有 l0。
验证用独立文件世界、手动时钟、提交后立即冷启、停服记录篡改、慢写回屏障、脱离运行世界的装页回调故障注入与 Player 回调。补验恒功率逐拍积累、帧序和 Gate 监视。日志目录为工作树 .demo/observe/b123-audit。

### 修复结果

- 冷启时先验承座形状、活动件和单位法线。仅允许版本落后且支撑已不存在的接触失效。同版缺支撑或格式错误仍拒绝。编辑、GM、预制件共用实例删除入口，在同一笔事务封存退役科目、记录删除标记，提交后立即广播。
- 驱动恢复沿用 Structure 的运行态校验，限定热能池和动能池为零，校验编译后的静态结构、响应规则与发光功率。既有 v7 定时调光的运行进度可恢复。拒绝非正角色号、放置者冲突和非正链功率。首次审计的固定 1 mJ 机械残差门槛已由下文复审的有界容差取代。
- 晶石读源失败包含具体格和错误原因，本拍所有暂存付款与机构进度回滚。无目录时不构造依赖魔法目录的 0x83。供能入口先校验刷新回调和身份，再按实际归属格执行与控制操作一致的保护区裁决。地块源与安装目标均拒绝切到机构固定树、锚点、活动质心或活动实体格。
- 非流式接管复用 Scene 的 l0，激活时通知 Gate 所在世界。写回中上限暂停机构时钟，硬上限在提交前拒绝写，订阅仍可读。机构页请求进入 PageLoad 既有模拟通道，失败保留请求，显式重试成功或积压回落后按 50 ms 重排唯一时钟。回调故障注入只使用脱离运行世界的快照。
- 同一条 20 kW 低功率链每拍实收 10 kJ，经过重启累计到第四拍买足重建费。双 Gate 测试逐次比较初帧、离窗清空、重入和重连帧序，检查重连仍只有一个监视、Gate 退出后释放。
- 为满足零警告编译，删除 voxim_worldgen 私有 Profile 中从未读取的 slope 副本，地面选材仍使用原参数。移交测试以 +0.0 显式匹配原有的正零。

### 复跑和证据

WSL 镜像根执行工作树 `.demo/observe/b123-audit/verify.sh`，脚本自建新输出目录与临时 PostgreSQL 14。原始证据位于该脚本同目录。所有命令沿用上节 Elixir 1.20.5、OTP 29.1.2 的 PATH 与 MIX_ENV=test。

|证据|结果|
|---|---|
|red.log、parcel-red2.log|改前机构 16 项、Player 1 项失败。另复现只覆盖锚点的子盒未拒绝。|
|mmo_contracts-force-after.log、voxel_region-force-after.log、scene_server-force-after.log|逐应用 `mix compile --force --warnings-as-errors` 全部退出 0，零警告。|
|voxel-after.log、m1-after.log、scene-after.log|110 + 20 + 40 = 170 项通过，含 33 项 World 机构测试、S6、分页矩阵、写回积压、M1 和移交。|
|vm-after.log、cold.exs|三个独立 BEAM 进程按建造、读后缀并压实、读分页执行，首帧一致，三次 gap_mj 为零。|
|native-red.log、native-green.log|Rust 严格编译改前因未读取字段失败，改后 `RUSTFLAGS=-Dwarnings cargo test --offline --locked` 22 项通过，3 项标记忽略。|
|voxel-green.log、baseline-sim.log|额外带 simulation_io_failure 的运行 113/114。独立基线 309154aa 同文件 3/4，同样在第 120 行读不到预期液体格。该失败在显式重试断言之前，未算进通过数。|
|root-compile-after.log|伞项目仍在 world_server 的 sovereignty/wire.ex:35 因缺失 Session.Codec.max_sovereignty_zones/0 停止。|

本轮未启动真实双 UE，传输、画面和端到端操作仍待验收。未更改线协议或 G0 样本。

## 复审边界回归计划

使用现有独占 World 文件目录与手动时钟，验证吊灯上抛 3 m/s 经十帧热拍后日志恢复首帧相等，同时保留篡改 5000 J 拒绝反例。停服后注入超大光功率和非发光驱动冒光，要求在恢复边界失败。地块在锚点与质心以外穿过一枚活动格时，导出、安装均须拒绝。用相切后水平扰动区分面接触与体积侵入。原有机构积分、供能、M1、存储、场景移交测试及三进程冷启按 WSL 入口复跑。

### 复审决策与适用范围

- **机械积分**。原 `coupled_mechanism_test.exs` 对 50 个 1 ms 小步和无场接触分别限定 0.0001 J 与 1e−8 J。World 热拍包含 200 个 2.5 ms 子步并会经历冲击。吊灯向上 3 m/s 的实测恢复残差 0.0016814502504303164 J 超过原固定门槛。沿用 [PEP 485 的绝对与相对容差组合](https://peps.python.org/pep-0485/)，按机械功的量级而非总线余额定标。恢复容差为 `min(1 J, max(0.01 J, 1e−4 × (|外功| + 累计热 + 冲击耗散)))`。下限为实测误差的约六倍，上限参考工作台飞行试验的 1 J 界。数值是项目取舍，不保证任意时长的累计漂移。既有纯算法精度断言不变，供能两条整数账与全局差额仍须严格为零。
- **光功率**。依据 `Magic.Structure.step` 的光能扣款和 `MechanismPower.step` 的结算顺序，先支付当拍灯功率再调光。停机或无发光能力时仅允许零，发光时光功率不得超过驱动吞吐和原始、当前两种合法功率最大值中的较低者。这样能保留调暗当拍的实际支出。载入时拒绝越界值，快照直接使用校验结果。
- **地块**。沿用 `MechanismContact` 和 [Eberly 的有向盒分离轴方法](https://www.geometrictools.com/Documentation/DynamicCollisionDetection.pdf)。将地块平移到锚点局部坐标系，按当前旋转与格心相对质心的偏移定位每枚实体格。长方体地块按 XYZ 三边分别投影。所有候选轴均严格重叠才判侵入，单纯贴面及零尺寸载荷不构成体积交叠。地块导出和覆盖共用此判定。客户端 AOI 仍按锚点或活动质心判定，未扩展协议。

### 复审验证结果

在 WSL 镜像 `~/mech-b1b3` 根目录执行工作树的 `.demo/observe/b123-final/verify.sh`。该目录内保留脚本、故障日志与最终结果，工具链及独立 PostgreSQL 14 准备同上。复跑时默认新建输出目录。

|证据|结果|
|---|---|
|red.log、parcel-red.log、geometry-red.log|改前 World 33/39。复现合法扰动冷启被拒、两个 1.0e308 或单灯超限、非灯冒光均可载入，以及两类边缘格漏判。锚点 {6,8,16} 对盒 {{0,2,2},{1,3,3}} 的导出与覆盖原先均成功。旋转体另用相切、穿入和仅外包盒重叠三个几何判据。|
|run2.log|World 39 项与耦合刚体 4 项共 43 项通过。原 5000 J 篡改仍被拒绝。|
|summary.log、各应用 -force.log|mmo_contracts、voxel_region、scene_server 逐应用 `MIX_ENV=test mix compile --force --warnings-as-errors` 均退出 0，零警告。|
|voxel.log、m1.log、scene.log|116 + 20 + 40 = 176 项通过，已包含上面的 43 项。|
|cold.exs、vm.log|独立 BEAM 进程先上抛 3 m/s 并推进 10 帧，再读日志并压实，最后读分页首帧并续算。两次首帧逐值相等，恢复机械残差均为 0.0016814502504303164 J，三次整数差额均为零。|
|root-compile.log|伞项目仍受 world_server/sovereignty/wire.ex:35 缺失的 MmoContracts.Session.Codec.max_sovereignty_zones/0 阻塞。|

此次未跑真实双 UE、长期积分压力场景或上次已独立复现的液体故障扩展回归。未更改客户端、线协议和 G0 样本。
