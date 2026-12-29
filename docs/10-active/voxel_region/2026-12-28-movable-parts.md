# 可动部件 M1（全局系统功能）
依据 Voxim Docs/Prefab/Movable-Parts-Design.md。隔离基线 Hello 78 升 79，合并时重新对齐。VXPD 13、0x8B、域 3 类型 9 由 mmo_contracts 编解码。
沿用现行 Prefab.point/compose 与 Refined.footprint 区分顶点和格，采用 Structures 的 SolidCollider 枢轴约定及 CollisionUpdates 时间窗。World 单写者复用 Prefabs 提交、Log 增量、Pages 恢复与 Observation 差分，Access 按当前地权裁决。依据 OTP erlang:send_after 单次相对计时语义，World 自维护到期和重启收口，订阅跟随会话窗口，静态不轮询。物理破坏仍由 Tools 负责。
验证在 WSL MIX_ENV=test 用 mix test 跑 movable_parts 测试。纯层手算六轴、非法字节和权限，集成用独立 World 放置后检查开关序号、碰撞增删、缺口与属性、阻挡反转和日志冷启。跨应用检查 Gate 回执和 Scene 真实运动核。UE 双端、音画和编辑器属于 M2/M3。

## 审查入口与取舍

在 `C:\Users\DYZ\orca\workspaces\ex_mmo_cluster\movable-parts-server` 的 `dyzdyz010/movable-parts-server` 分支开发，基线 `862ac2fd`。仅本工作树有未提交改动。

- `MmoContracts.MovableParts` 拥有关节与 39 字节可靠上行。动作 0/1/2 开关、开、关，3 设置锁档。动作回执沿用 0x68。下行 `Voxel.MovablePartSync` 与 `Voxel.Codec` 共用 Session.Wire 的 24 字节身份。旧二进制与 manifest 未动。
- `Prefab`、`Prefab.Joints`、`Catalog`、`DiskCodec` 和 `World.Definitions` 负责发布与磁盘往返。v13 与 v10 共用 bindings 前缀和压缩尾段长度。目录只留关节与引用位姿，普通叶开合时经 Definitions 取该组去重定义的原文，比较当前材质与定义索引，通过同一连接序号重新裁决。直接替换活动槽的叶会破坏已验证关节，须换父定义。
- `Access` 裁决操作与管理。当前 principal 携带角色、公会和权限；order 地权有组织默认档，实际 order 成员身份与职位仍待上游提供。只按父实例存活固定格确定地权。野外放置人可以管理门禁，但没有任何跨地界写权。已授权动作以系统身份落格，建造与破坏保留原裁决。
- `World.MovableParts`、`MovableGeometry`、`Prefabs`、`Payloads`、`Fine`、`Production` 复用真实提交与返料。World.Clock 封装 [OTP 单次计时器](https://www.erlang.org/doc/apps/erts/erlang.html#send_after/3)，按最近到期组投递一次，过渡完成和拆除后取消。不同持续时长的同组成员按各自时窗运动，末扇到达才整组提交。日志记每键增量，Pages 全局切点与检查点记纯值，在途参与树存活判定。落格的 property_states 由 Log.remember_entry 调 Thermal.touch。
- `Observation` 合并临时碰撞，`MovableSync` 投影门禁，Player 根据窗口和在线公会变更刷新。Gate 的 QUIC 接纳和 Dispatch 经 Scene.Intent 转入 World。静止默认公开无管理权不发明细，公开但有管理权或已打开的扇仍需要 flags。入场或切窗 full_replace=1 可为空。phase 0 表示仅锁行，线内没有 phase 0 过渡记录。
- M2 以 parent_id 和 child_slot 为键，用 phase 1 的 start_seq 接手，反向 phase 1 覆盖之前轨迹，phase 2 等 end_seq 水位释放。mask 1 为 64 字节存活砖位图，mask 2 为下文定义的稀疏差异。旋转中心是枢轴，右手轴为世界方向。开启/关闭方向由角速度符号体现。

## 验证与复跑

使用任务指定的 WSL Linux 工具链与 MIX_BUILD_PATH。依赖缺失时仅链接获准 deps。邻接 Voxim 未提交的 Rust 新接口多出 energy_budget_mj，原始编译报 E0063。测试用下述临时 Cargo 路径覆盖，仅取已提交的匹配运动核，未编辑 NIF。PostgreSQL 14 使用独占临时集群，端口由 MMO_DB_PORT 指定，数据库由仓库测试辅助程序管理。验证后移除路径覆盖和依赖链接，停止临时数据库。

```bash
export PATH=/home/dyz/voxim-toolchains/elixir-1.20.5/bin:/home/dyz/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$HOME/.local/bin:$PATH
export MIX_ENV=test ERL_FLAGS='+S 4:4' HEX_OFFLINE=1 CARGO_NET_OFFLINE=true MIX_BUILD_PATH=/tmp/voxim-movable-parts-m1-build
test -e deps || ln -s /mnt/d/hemifuture/ex_mmo_cluster/deps deps
mkdir -p /tmp/mp-kernel apps/scene_server/.cargo
git -C ../Voxim archive 80917243870ae60e84174269e36c8fa0bd0b2592 Plugins/VoximMovement/Native | tar -x -C /tmp/mp-kernel
echo 'paths = ["/tmp/mp-kernel/Plugins/VoximMovement/Native"]' > apps/scene_server/.cargo/config.toml
export MMO_DB_PORT=56439 PGDATA=/tmp/mp-pg-942d PATH=$HOME/.cache/ayane/pglib/usr/lib/postgresql/14/bin:$PATH
test -f "$PGDATA/PG_VERSION" || initdb -U postgres --no-locale -E UTF8 -A trust
pg_ctl -l /tmp/mppg-log -o "-h 127.0.0.1 -p $MMO_DB_PORT -k /tmp" start
for app in mmo_contracts voxel_region scene_server gate_server; do (cd apps/$app && mix compile --force --warnings-as-errors); done
(cd apps/voxel_region && mix test --no-start --include benchmark --include slow test/overlay_log*test.exs test/r5_recovery_pg_test.exs test/*movable*test.exs test/*parcel*test.exs test/{simulation_io_failure,residency_required,activity_residency_dependencies,window_snapshot,admission_world,ownership_unit_stitching,access,closure_entries,world_mechanisms,fine_prefab_world,unified_damage_and_b1}_test.exs test/prefab*test.exs)
(cd apps/mmo_contracts && mix test --no-start test/movable_parts_test.exs test/mmo_contracts/voxim_m1_contract_test.exs $(find test -name '*wire*test.exs'))
(cd apps/scene_server && mix test --no-start test/movement/kinematic_structure_test.exs test/scene_server/movement/{transfer_tail,collision_window_diff,voxim_player,voxim_scene,voxim_collision_transfer,player_wire}_test.exs)
(cd apps/gate_server && mix test --no-start test/gate_server/{blueprint_dispatch,session_codec_owner}_test.exs)
pg_ctl stop
```

初始反例日志在 WSL `/tmp/mpred`、`/tmp/vred`、`/tmp/wred`，分别 2、3、4 项失败。新增测试使用隔离文件世界和手动时钟。带火用例的独立属性目录把 11 号材料设为木材参数，降低工具力度以保留非零伤害。Gate 使用已鉴权状态、连接与角色替身。Scene 在真实 Player 回调中复跑权威碰撞，测试夹具提供站位与输入。未做线上 QUIC、真实双 UE、跨分片、共享角色账户双端堵塞返料或长时燃尽验收。

## 初版结果（审查前）

四个应用强制编译退出码均为 0，无编译警告。日志在 WSL `/tmp/finalMP-{mmo_contracts,voxel_region,scene_server,gate_server}`。测试共 419 项通过，0 失败、0 排除，覆盖新增的 23 项。原有 `prefab_macro_world_test.exs` 687、691、698 行在测试编译时有 10 条类型警告。Gate 的 --no-start 夹具未启动遥测数据库，first_edit 记录告警。

|应用|通过|WSL 日志|
|---|---:|---|
|mmo_contracts|206|`/tmp/finalMP-m`|
|voxel_region|203|`/tmp/finalMP-v`|
|scene_server|6|`/tmp/finalMP-s`|
|gate_server|4|`/tmp/finalMP-g`|

审查时特别关注跨区域窗口、同组异时长、反向过渡再受阻时的整组返料和 shared 角色账本。当前实现按整组退回或解体；现有 0x8B 没有更细的部分成功回执。宏格缺损和变材的扩展见下文。合并时同步核对 Hello、VoximMovement 版本和本分支未涉及的 v12 扩展。

## 复审修复与 M2 冻结契约

隔离分支 Hello 79。对照 `apps/mmo_contracts/test/movable_parts_test.exs` 的手写黄金向量，客户端须独立手写期望值。所有计数都表示记录数，禁止填充、截断、尾随字节。客户端收到身份不匹配的数据应丢弃，收到非法内容应显式报错。

### 定义与可靠上行

VXPD v13 采用小端。ASCII VXPD 后接 u32 版本 13，随后五个数组，各自是 u32 计数和连续记录。依次为微格 14 B、直接子引用 49 B、附件 21 B、宏格 14 B、材质绑定 4 B。无绑定也要写零计数。关节数 u8 为 1..16，严格按槽号升序。各关节依次写 u32 slot，u8 kind、trigger、group，u16 duration_ms，三个 i32。kind 0 时三数为父局部枢轴顶点，紧随 u8 轴号，0..5 对应 +X、−X、+Y、−Y、+Z、−Z。kind 1 时三数为单轴平移量，无轴号。最后为 u8 字节数和 0..24 字节无控制字符 UTF-8 名称。持续 250..2000 ms，trigger 0 手动、1 信号。非零组内 trigger 相同。

可靠 voxel 上行共 39 B，均为大端。偏移 0 为 8B，1 为 u64 request_id，9 为 u32 client_intent_seq，13 为 u64 logical_scene_id，21 为 u64 parent_birth_seq，29 为 u32 parent_occ，33 为 u32 child_slot，37 为 u8 action，38 为 u8 param。前三种动作 param 必须为零。锁档 0 公开，1 组织成员，2 组织权限，3 锁定。

### 可靠下行

大端 envelope 为 `FF 00 01 03 09` 加 u32 正文长度。正文前 33 B 为 session_epoch、scene_id、scene_epoch、frame 四个 u64 和 0/1 的 u8 full_replace。其后是 u16 锁行数、锁行、u16 过渡行数、过渡行。两计数各自最大 65535。

- 锁行 19 B。u64 parent_birth_seq，u32 parent_occ，u32 child_slot，u8 present，u8 lock_mode，u8 flags。present 为零时删除该行。flags 的位 0、1、2 分别表示能操作、能管理、已开启。仅锁行更新称 phase 0，线上没有 phase 0 过渡行。
- 过渡行先写 u8 phase，随后 u64 parent_birth_seq、u32 parent_occ、u32 child_slot、u64 leaf_birth_seq、u32 leaf_occ。该公共前缀共 29 B。
- phase 1 接 32 B definition_id、u64 start_seq、三个 i64 起点微格顶点坐标、u8 orientation、u8 motion_kind、u64 t0_us、u64 t1_us。motion_kind 1 接 3 个 f64 世界速度，2 接 7 个 f64，分别为枢轴米坐标、单位轴、角速度。轴长平方与 1 的差不超过 1e-6，非有限数拒收。接着是 u8 mask_kind 和载荷。
- mask 0 无载荷，复用定义。mask 1 为 64 B Fine64 live_mask，原字节不换序，最低位对应局部原点。mask 2 先读 u16。若是 1..32768，继续读取该数量的 u16 微格缺口索引。若为 0xFFFF，继续读取 u32 count 和 count 个 **u32 index + u16 material**。扩展 count 为 1..1081344。material 0 表示缺口，其余为当前真实材料。索引从零开始，严格升序，先按 VXPD 微格表顺序，再按宏格表顺序，首个宏格索引等于定义微格数。短式索引小于 32768，扩展索引小于 1081344。载入具体定义后再检查短式小于实际微格数，扩展式小于实际两表总数。未列项保持定义原值。纯微格缺损用短式，含宏格缺损或任意变材用扩展式。
- phase 2 只有 u64 end_seq。大于零时等对应落格 Patch 提交。**零表示该窗口没有待提交的落格 Patch，立即释放动件**，包含解体、拆框和只见源端的订阅。已有在途同槽再收到 phase 1 即直接切换到返程轨迹，空事务也有 0x79 序号。进入窗口时的 full_replace 可带已在途轨迹，用窗口水位判定，不要求重复等待旧 Patch。实际 Player 在 canonical 时间线内使用冻结的窗口投影。全量在 `snapshot.movable_view`，增量在 `delta.transaction.movable_sync`，键均为 `{parent_id, child_slot}`。由 World 公共纯函数结合当前角色身份和组织权限求值，锁策略不进入线消息。不携带 PID，不改 CanonicalDelta 字段和 0x79 字节。依次交付 0x79、类型 9、属性与碰撞。只读探针无 Scene 时间线时直接观察同一投影。


### 独立字节样本（十六进制）

前两行可独立解析，下行三行均含 9 B envelope。各样本独立，使用固定定义标识占位，无须相互引用。

VXPD 13（115 B）

```text
565850440D000000010000000000000000000000000000000B0001000000010000000000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000101000000000001F4010000000000000000000000000000
```

0x8B（39 B）

```text
8B0000000000000001000000020000000000000003000000000000000400000000000000010303
```

phase 0（65 B）

```text
FF00010309000000380000000000000001000000000000000200000000000000030000000000000004000001000000000000000400000000000000010103030000
```

phase 1（194 B）

```text
FF00010309000000B900000000000000010000000000000002000000000000000300000000000000040000000001010000000000000004000000000000000100000000000000040000000100000000000000000000000000000000000000000000000000000000000000010000000000000005FFFFFFFFFFFFFFFF0000000000000000000000000000000000010000000000000001000000000007A12140000000000000000000000000000000000000000000000002FFFF00000001000000020013
```

phase 2（83 B）

```text
FF000103090000004A0000000000000001000000000000000200000000000000030000000000000004000000000102000000000000000400000000000000010000000000000004000000010000000000000006
```

### 修复与最小反例

下表为本轮 19 个新增测试。冷启、并发与装页沿用现有 World 数据流。依据仓库 `PageLoad.request/2` 的失败保留与 `retry_simulation_io` 恢复契约、`Admission.next_step/2` 的热步优先规则，以及 `DataService.CharacterAssets.commit_terrain/5` 在检查版本冲突时先回滚整个交易的约定，返料仅对明确的 stale_character_material 重取一次快照。仍失败时保留冻结包并进入可观测模拟失败状态，修复依赖后显式重试。未确认成功前不发收口帧。

|审查项|生产位置与改动|新增测试|
|---|---|---|
|P0.1|WindowSnapshot.freeze_view 与 Observation.contact_solids 合并后按 seq、n 排序|运动中入窗和切窗的碰撞快照按身份严格排序|
|P0.2|Residency、MovableParts.dependencies / recover、Payloads.live_instance_ids，先整体加载再按序收口|两组跨远页过渡钉住两端，切点冷启不依赖组序|
|P0.3|PageLoad.gate、World.redo 与 MovableParts.wake，失败等待显式恢复|到期装页失败进入模拟恢复路径，唤醒后重新投递；持久化暂时失败保留冻结包，公共模拟恢复后落格一次|
|P0.4|MovableParts.authorized 与 Prefabs.prefab_intent_cells，源和目的地同主或野外，冻结拒绝，实际落格复核|异主目标拒绝开合，途中认领后拆框不越权并反弹|
|P0.5|MovableParts.start 与 MovableGeometry.insert，有限量源端或目的地拒绝，不搬移相态库存|携有限量的宏格禁止摘出，数量留在原位|
|P0.6|MovableGeometry.refund / attached?，微格按 g1 燃料，支撑格有附件拒绝开合|整件微格返料只按逐格燃料折算；依赖门扇支撑的面附件阻止摘出|
|P0.7|MovableParts.settle、CharacterBridge.run 和 PageLoad.pause_simulation，冲突不退出 World|返料提交版本冲突后重取快照，只结算一次|
|P0.8|MovableGeometry.freeze / overrides、World 定义准备与 MovablePartSync，保留真实材料与缺口|宏格叶缺口沿定义索引下发且不补回；独立候选冻结与落回保留同格变材；转材、缺损只在微格后接宏格的统一序列标差异|
|P0.9|MovableSync.diff、Observation、CanonicalDelta 和 Player.emit_transactions 交付同笔消息|原位目标均被堵后无落格 Patch 立即释放；Player 在同一时间线事务交付 0x79 与可动起帧和落格收口|
|P1.1|World 把到期归入已确认物理输入，先完成热步并 flush|正在写回热步时到期必须入物理队列，不能抢先落格|
|P1.2|Prefabs.replaceable 供运维与玩家共用|活动叶不能经运维替换绕过已发布关节|
|P1.3|MovableSync 比较实例、归属和保护变更，按当前框架计算提示位|地权更替更新管理位，拆除发送锁行墓碑|
|P1.4|MovablePartSync 严格检查数量、有限轴向与掩码|计数、旋轴、稀疏索引边界|
|P2.1、P2.2|Voxel.Codec.is_opcode 与独立线样本|独立黄金字节覆盖 VXPD 13、可靠操作与三阶段下行|

反例证据见 WSL `/tmp/audit-mred`、`/tmp/audit-vred2` 和 `/tmp/audit-sred`。PG 版本冲突用文件日志提交边界单次返回同名错误，未模拟真实并发 PG 锁竞争。到期装页失败与热步排队在隔离状态副本上做回调证伪，公开 retry 用真实文件日志写失败后恢复。转材测试对独立候选执行真实槽写入和冻结投影，不在在线世界改温度或材料。物理碰撞沿原 Rust 运动核，不改 NIF。

### 复审验证记录

完整命令见上方「验证与复跑」。本轮保留原 419 项，增加 19 项新反例，以及模拟 I/O、驻留闭包、活动依赖、切窗、接纳顺序和地权六个相关文件的 54 项回归。扩大范围用于发现模拟挂闸破坏、跨页退休、窗口输入缺失与地权越界。

- 首轮 `/tmp/reviewMP-v` 中授权边界回归指出 `Protection.permitted?` 必须集中到 Access。在该轮未结束时重编导致同一构建目录出现另 29 项模块不可用错误。修正后重新跑完整 World 套件，`/tmp/r2MP-v` 273 项通过。
- `/tmp/r2MP-m` 显示新增顶层字段破坏 CanonicalDelta 字段集。最终方案沿用已有窗口事务投影，原有不可变契约测试和 G0 保持不动。最终验证严格串行执行，测试期间不并行重编。

### 第一轮修复验收

WSL 依次在四应用执行 `mix compile --force --warnings-as-errors`，均退出 0，无编译警告。原始构建日志为 `/tmp/r3MP-{mmo_contracts,voxel_region,scene_server,gate_server}`。按上方命令重跑，共 **492 项通过、0 失败、0 跳过、0 排除**。

|应用|通过数|日志|
|---|---:|---|
|voxel_region|273|/tmp/r3MP-v|
|mmo_contracts|208|/tmp/r3MP-m|
|scene_server|7|/tmp/r3MP-s|
|gate_server|4|/tmp/r3MP-g|

测试编译仍有原来 prefab_macro_world_test.exs 的 10 条类型警告，Gate 夹具仍有 2 条 first_edit 遥测告警。git diff --check 通过。本次 PostgreSQL 已停止，临时 Cargo paths 覆盖和依赖链接已清理。未提交，等待复审。

## 第二轮复审修复

保持 Hello 79 和此前冻结的 115、39、65、194、83 B 样本。按第二轮清单的九个编号、十个问题补 12 项测试。采用已有的 `PropertyObservation.solid_in_window?/2` 和 `solid_swept_aabb/1` 保守扫掠判定、Session.Wire 的碰撞速度上界、CanonicalFeed 的快照与增量 FIFO、Prefabs 的相态库存转移，以及 Parcel 的整树身份重映射。清单与原稿冲突时采用复审要求，空锚点不具备地权。

|问题|修复位置及判定|新增回归|
|---|---|---|
|1|Access.movable_holder、authorize_movable_cells 和 MovableParts.meta 只看真实固定格。野外放置人只能管理门禁，门扇不能借空锚点或放置人身份跨进保护区。|空锚点不能借用邻地权属|
|2|MovableSync.freeze 中运动叶使用和 Observation 相同的扫掠盒，静态叶按实占格。|第三窗只与旋转扫掠相交时碰撞和动画都存在|
|3a|Player 刷新组织档案时只重新投影已安装的窗口。首窗到达前仅更新身份资料。|首个流窗之前刷新公会资料不读取空窗口历史|
|3b、5a|非流式 Scene 的 anchor 和流式 CollisionStream 通过 WindowSnapshot、Observation、Player.bootstrap 和 emit_transactions 共用全量与增量。固定窗不需伪造 authority_ref。测试先冻结运动快照，再使 World 落格，最后才把冻结快照交给 Player。|固定窗从同一冻结切点获得全量，在途后续按时间线交付|
|4|MovablePartSync 拒绝截断锁字段，收发共用 Session.Wire.valid_linear_vel? 与 valid_omega?，速度模长不超过 60 m/s，角速度绝对值不超过 20 rad/s。|锁字段不可截断，速度和角速度与碰撞契约同界|
|5b|CanonicalFeed.collision_key 在区域世代外包含冻结的碰撞体表，仅共享等价碰撞结果。每次组装仍取自己切点的门禁视图。|反弹空事务不能复用原轨迹合窗键|
|6|World.init 按 Observation.contact_solids 初始化发布表。MovableParts.recover 记录本次启动时的日志水位，重试时对旧组立即执行冷启收口。|冷启写失败后重试撤掉已发布的在途碰撞|
|7|MovableGeometry.insert 只把 Fine 的 occupied 映射为阻挡，读取错误经 settle 和 PageLoad.pause_simulation 保留待重试的原包。|Fine 目标读取失败不得判作碰撞|
|8|Prefabs.phase_micro_refunds 统一计算焓与整件或局部完整度，MovableParts.retired 只在永久移除时结转；Tools.removal_cost 和 account_removal 统一热、电和燃料移除账，冻结不记损失。|相态微格在途拆框归还焓和完整度；两端受阻解体也结转相态微格焓和完整度；在途冻结不记移除，真正拆除只记一次储能|
|9|Parcel.export / install 和 MovableParts.parcel_parts 校验完整绑定、分组、位姿，重映射两端 ID，门态与锁策略进入原 VXPL 元数据及 CAS 指纹。整树或扫掠相交的在途组拒绝导出和覆盖。|Parcel 拒绝在途导出和覆盖，静止开态与锁随新身份迁移|

固定窗口沿既有 Scene 的 canonical 订阅下发，流式窗口由 CollisionStream 订阅。两者在窗口事务内携带相同的只读视图，Player 只维护已收到的投影和按身份递增的帧号。全量跟在相应 bootstrap 或 window 后面。组织刷新只更新提示，实际操作仍在 World 重新授权。独立探针入口仅用于只读测试观察，没有正式 Player 调用。

与既有 Parcel 约定一致，安装后放置人归作者，旧地块管理身份不迁移，管理权按新固定格重新派生；迁入野外的锁定作者门没有普通玩家管理员。当前策略版本只接受现役锁档、空白名单和缺省权限。旧无关节地块的 CAS 指纹保持不变。相态测试用真实供料和 World 入口。Fine 读取故障与电量测试分别用只读状态副本和独立候选值，不回填运行中的权威状态。冷启故障使用文件追加失败和公开重试。初始失败日志在 WSL `/tmp/b-{m,s,v}red`、`/tmp/b-red2`、`/tmp/b-ared`。早期夹具供料与站位错误修正后重新证伪。扩跑 Parcel 编解码、固定窗与流式切窗、移动角色、场景、移交和 Player 线消息，以覆盖新接缝。

### 第二轮最终验收

WSL 串行执行上方「验证与复跑」中的四应用强编译和测试。四次强制编译退出码均为 0，零编译警告。日志为 `/tmp/bfinal-{mmo_contracts,voxel_region,scene_server,gate_server}`。**566 项通过，0 失败、0 跳过、0 排除**。涵盖原 492 项、12 个本轮反例、13 项 Parcel 测试和 49 项额外 Scene 回归。

|应用|通过数|WSL 日志|
|---|---:|---|
|voxel_region|295|/tmp/bfinal-v|
|mmo_contracts|209|/tmp/bfinal-m|
|scene_server|58|/tmp/bfinal-s|
|gate_server|4|/tmp/bfinal-g|

既有 prefab_macro_world_test.exs 的 10 条测试类型警告以及 Gate 夹具的 2 条 first_edit 遥测告警仍在。此次未运行 UE 联机表现或真实 PG 并发争用测试。构建仍使用前述已提交的匹配运动核，未编辑 Rust NIF。临时 deps 链接和 Cargo 配置已移除，临时 PostgreSQL 已停止。未提交。

## 第三轮复审修复

本轮仅调整服务端持久化、落格拒绝语义和固定窗口移交，不改变 Hello 79、VXPD 13、0x8B 或类型 9 的五组样本。验证命令已更新至上方「验证与复跑」。

### PostgreSQL 行与切点

`VoxelRegion.OverlayLog.rows/1` 继续使用 kind 3 元数据行，白名单同时保留 `movable_parts` 全表和 `movable_parts_delta` 按键增量，nil 表示删除。Db 的 checkpoint、append、replay、load 和 load_head 都沿用同一个 rows / transactions 契约。冷解码沿用 `:erlang.binary_to_term(bytes, [:safe])`，预加载写入方列表增加 MovableParts 契约和 SolidCollider。已被旧版丢弃的历史字段无法凭空复原。

`world_movable_parts_test.exs` 增加两项真实 PostgreSQL 14.24 测试。仓库 MmoTest.Database 管理 VM 独占数据库，分别使用专用内容版本与本例 Source 的内容版本。

- **PG 行级元数据和冷 VM 保留关节全表、冻结包及删除墓碑**。使用 Db.checkpoint、Db.append、Db.replay 对照完整事务，直接读回 PG kind 3 行。
- **PG 已发布切点后的改锁与运动 WAL 在冷启动时一次收口**。实际放置，显式 compact，改锁和开门，停止 World，检查 Db.load_head 的前缀及两笔后缀，启动新 World 检查原叶身份、目标占据、锁档、收口序号与空碰撞表。

两项都把实际 PG 返回的 ETF 交给只加载 ebin 路径的全新 Elixir VM，先安全解码，再比较确定性序列化结果。压缩 ETF 的原始字节可能因 VM 的 map 遍历顺序不同而变化，不能作为值等价判据。冷 VM 测的是安全解码，World 冷启测试在同一测试 VM 销毁旧进程后重读真实数据库。初始失败证据为 WSL `/tmp/c-vred`，独立冷解码复跑为 `/tmp/c-pg`。

### Fine 业务阻挡

`World.MovableParts` 的两处落格分支共用 `@landing_blocks`。沿用 Fine.admit 的业务错误，目标已满、地形占用、空间界限或地权拒绝只触发本组反向或解体。Fine 读取错误仍由 MovableGeometry.insert 原样传回，保留既有模拟 I/O 暂停与显式重试语义。起步时即达配额会直接拒绝，未开启的动作不产生返程。

`movable_attributes_test.exs` 新增 **Fine 目标块在途中从 255 增至 256 件，弹回且不暂停 World**。真实 Solid 叶从一块移向相邻块，作者入口在目标块放 255 个 Decor，起步后再放第 256 个。判定反向事务序号、原位恢复、模拟 I/O 空闲，以及再次开启时明确的 density_exceeded。修改前的 `/tmp/c-vred` 记录了错误的 required_pages=0 全局暂停。

### 固定窗补尾与首拍

MovableSync.publish 按去重后的 L0 盒冻结当笔稀疏差异。Observation 在实时 delta 和保留历史上使用同一投影，历史只保存发生变化的盒及行，不保存 PID。Scene.prepare_transfer 在既有固定窗一致性与前缀检查后，经 World.window_tail 选取目标盒，按原顺序交给 Player 的 CollisionUpdates。移交首拍晚于激活时，Player 以当时已排队的事务序号作为刷新水位，等补尾实际交付后再发送全量。不会用旧视图覆盖客户端刚接到的锁或开合状态。

`transfer_tail_test.exs` 新增 **固定窗封口后的改锁、起步和落定补尾按同一窗口交付** 和 **目标首拍前激活不重发旧门态，首拍消费尾段后再发全量**。用真实 World、相邻两座固定窗 Scene、Player 和运动 NIF，角色移动越界并 seal 后提交三笔事务。两种激活顺序均检查新会话收到改锁、起步、落定、开态全量的严格顺序，同时检查不相交窗口无法获取对应的关节行。初始失败见 `/tmp/c-sred` 与 `/tmp/c-early`，专项复跑见 `/tmp/c-sboth`。时钟、底图和角色存档是测试夹具，不含真实客户端或 QUIC。

### 第三轮终审验证

按上方命令串行运行四个应用的 `mix compile --force --warnings-as-errors`，各退出码均为 0，编译警告数均为 0。WSL 日志为 `/tmp/cfinal-{mmo_contracts,voxel_region,scene_server,gate_server}`。完整选定套件共 **586 项通过、0 失败、0 跳过、0 排除**。原有 566 项之外，新增五项证伪测试，并扩跑十五项既有 OverlayLog、PG 恢复和移交测试，包含慢速 PG 发布锁与前缀回收用例。

|应用|通过数|日志|
|---|---:|---|
|voxel_region|307|/tmp/cfinal-v|
|mmo_contracts|209|/tmp/cfinal-m|
|scene_server|66|/tmp/cfinal-s|
|gate_server|4|/tmp/cfinal-g|

测试文件原有 12 条警告，含 prefab_macro_world_test.exs 的 10 条类型警告和 r5_recovery_pg_test.exs 的 2 条未使用别名。Gate 的 --no-start 夹具仍有 2 条 first_edit 遥测告警。PG 14.24 运行于本轮专用本地端口 56439，验收后 pg_ctl status 已确认停止。临时 deps 符号链接与 Cargo 路径覆盖已删除，未更改运动核、线协议或冻结样本，未提交。

## 终审修复 · 固定窗补尾碰撞一致性

`Observation.publish_canonical` 在同一提交中用原有 `project_solid_ops/3` 分别计算各个不同 L0 盒内的操作。撤除和跨界移出依赖提交前的姿态，必须在旧姿态仍可用时判定。实时路径和补尾共享该盒的操作、施法者映射和 chunk。仅有地形变更时，通过同一函数从已冻结的 chunk 坐标筛选，避免为每笔地形改动保留重复的窗口表。`Scene.prepare_transfer` 继续使用原有 `World.window_tail/2`，投影后去掉内部窗口表。无关窗口仍推进事务号，碰撞 revision 不增加。无协议、持久化或 Rust 改动。

新增 `transfer_tail_test.exs` 的“窗外滑门补尾起步、实时落定，移交与正常时间线的碰撞表和修订一致”。真实 World、两座固定窗 Scene、Player 和 NIF 配合独立远窗观察者。远窗验证起步的非空 chunk 和 2 m/s 的 set 确实进入全局历史，落定产生同身份 remove。目标窗在补尾后切回实时，最终与正常路径核对事务号、碰撞表、施法者、revision 和 kinematic_dv_bound。初始测试误以为落定必为相邻事务；500 ms 时热步也可提交，现按真实 remove 序号验收。WSL `/tmp/dred2` 复现修复前残留的 {6, 0}。补齐 momentum_slice3c / 4b 纯测试夹具的空关节表，并验证静态护盾的窗口施法者与撤除投影。

本轮仅重跑相关回归。环境与依赖准备沿用上文，原端口 56439 已占用，未操作占用进程，改用 56449 启动独占临时 PostgreSQL。串行命令如下。

```bash
export MMO_DB_PORT=56449
set -e
for app in mmo_contracts voxel_region scene_server gate_server; do (cd apps/$app && mix compile --force --warnings-as-errors) >/tmp/dfinal-$app 2>&1; echo $app $?; done
(cd apps/voxel_region && mix test --no-start test/{collision_compact,momentum_slice3c,momentum_slice4b,window_snapshot,world,world_movable_parts}_test.exs) >/tmp/dfinal-v 2>&1
(cd apps/scene_server && mix test --no-start test/movement/kinematic_structure_test.exs test/scene_server/movement/{transfer_tail,collision_window_diff,voxim_collision_transfer}_test.exs) >/tmp/dfinal-s 2>&1
grep 'Result:' /tmp/dfinal-*
```

验收结果为四个应用强编译全部退出 0、零编译警告。World 100 项、Scene 27 项，共 **127 项通过，0 失败、0 排除**。四个编译日志为 WSL `/tmp/dfinal-{mmo_contracts,voxel_region,scene_server,gate_server}`，测试日志为 `/tmp/dfinal-v` 和 `/tmp/dfinal-s`。既有 world_test.exs 的夹具仍有四条未使用变量警告。未重跑其余无关套件。本次临时 PostgreSQL 已停止，deps 链接和 Cargo 覆盖已清理。未提交。

## 合并 origin/master (`117d3971`) 与本地 CI 门禁报告

**本地 CI 默认范围通过。** 所有可跑的额外组也已执行。十个应用的 ExUnit 用例去重后 4895 项通过，8 项失败，20 项因缺少外部服务或 UE 样本未运行。8 项失败均在 CI 默认范围之外，其中 5 项在原始主线上复现，3 项负载性能未达标。测试对应追加本节前的 Git tree `232ec1fe`，文件摘要见 `verified-files.sha256`。

### 基线、冲突与兼容性

- 原 HEAD `862ac2fd` 是 `117d39713a2ed6220433ab4eba105574e5fa06ae` 的祖先，相差 17 个提交。先用 `git commit-tree` 保存 48 个 M1 文件的本地快照 `f0672606`，再快进分支并用 `git cherry-pick --no-commit` 三方合并。10 个文件两侧都有修改，9 个自动合并。唯一冲突在 `OverlayLog.@metadata_modules`，冷 VM 安全解码前同时加载主线的 `MmoContracts.Services`、原装备契约和 M1 的 `MovableParts`、`Voxel.SolidCollider`。合并后、格式化前的 48 个文件逐项增删行数与快照一致。
- 主线 Hello 78，本次 79。VXPD v13、可靠上行 0x8B、域 3 类型 9 保持冻结。`apps/mmo_contracts/test/movable_parts_test.exs` 与合并前的 Git blob 均为 `087a427afa1f585222abf07b0422b3ae0f164094`，五组向量（定义、上行、锁行、起步、落定）未改字节。G0 样本和 manifest 无改动。
- 按 `.github/actions/voxim-fixtures/action.yml` 从本地 Git 对象导出 `eac2106f1d68e0156b2b049b2a6c540395224ec5` 指定的六个目录，用 `.github/prepare-test-fixtures.py` 在隔离副本生成证书和测试清单。其 `Plugins/VoximMovement/Native` 与旧验证提交 `80917243` 同为 tree `fc293185`。从空构建目录直接编译 NIF 成功，无 Cargo 覆盖、Rust 签名或 CI 配置变更。此结论只覆盖固定版本。旧记录中的本地运动核 `energy_budget_mj` 差异不在该版本内。未来升级 pin 需重新核对导出接口。尚未验证 UE 客户端 Hello 79 联调、远程检出密钥或 GitHub 托管环境。

### 回归与处置

- `separate_npc_server.log` 的两个 P-3 断言检出了未登记的 `movable_part_intent`。核对 `NpcServer.Actions`，现有 prefab 操作只有放置、拆除和替换。按 [能力覆盖决策 P-3](../cross-cutting/2026-12-01-npc-productization-and-capability-ssot-decision.md) 登记尚未向 NPC 开放的子槽操作及理由。未跳过用例，常驻反例保留。`green_coverage.log` 6 项通过。
- `first_scene_server.log` 的 5 项施法测试缺少 Player 的 `movable_refresh_after` 初值，另 7 项时间线测试遗漏新下行。测试夹具补齐初值，在四个加入路径显式要求同身份的第 1 帧空全量处于 bootstrap 和首围栏之间。保留围栏与后续消息的顺序断言。`green_cast.log` 25 项、`green_timeline.log` 8 项通过。
- `first_world_server.log` 复现 `session_test.exs:190` 的即时查询返回 nil。主线 `claim_done` 先回复成功再写在线表，单人移交也存在同一窗口。[GenServer.reply/2](https://hexdocs.pm/elixir/GenServer.html#reply/2) 可唤醒调用方，直接读表不会经过 Session 邮箱。由 Session 先完成 [ETS 发布](https://www.erlang.org/doc/apps/stdlib/ets.html#insert/2) 或断线摘除，再回复成功。未在读取端等待或重试。`green_session.log` 原 6 项通过。
- `green_world_server.log` 的额外慢层移交用例将新身份的 `MovablePartSync` 当成未知消息。移交断言要求补尾第 2 笔日志与碰撞发布后出现且只出现一次新身份第 2 帧空全量，原有日志、碰撞和围栏次序继续验证。`final_world_server.log` 含慢层共 132 项通过。
- `first_voxel_region.log` 中的 D2-A 冲击波测试经热提交调用日志编码，手写最小世界缺少 `movable_parts`。按同组夹具补上空表，保持生产路径的强制字段读取。`full_momentum.log` 4 项通过。

### 环境与门禁

WSL Ubuntu-22.04，OTP 29.1.2、Elixir 1.20.5、Rust 1.100.1，按本任务指定使用 PostgreSQL 14.24（Actions 服务为 16）。独占 `127.0.0.1:56492`，体素全量复验另用 `56493`，主线火灾对照使用 `56494`，每个套件分别设置 `MMO_TEST_DB_NAME` 和 `TMPDIR`。证据根目录为 WSL `/home/dyz/m1-ci-941a/logs/`。使用锁定依赖的隔离副本，`mix deps.get` 和 `mix deps.compile` 成功，`mix.lock` 无变化。Hex 对 12 个既有锁定依赖提示安全公告，详见 `deps-get.log`。依赖构建和测试源码的既有告警、并行准备时的模块重定义提示与正式应用严格编译分开统计。

- `python3 .github/test_test_scope.py` 通过 11 项，`SCOPE_BASE=000000` 选择全部 11 项作业（`scope-unit.log`、`jobs`）。CI 范围另加 `character_server` 和 `world_genesis` 的完整应用测试。
- 早期尝试复制旧构建目录时，失效的 snabbkaffe 头文件链接导致 quicer 准备失败。改用全新构建。首轮并行启动导致 NPC 建库与体素慢测在共享编译目录中读到临时缺失的模块（`first_npc_server.log.db`、`first_slow.log`），改用隔离的构建目录后完成。没有修改依赖或放宽检查。
- 根格式规则未包含无 `.formatter.exs` 的 voxel_region。显式检查初始 47 个文件发现 25 个不符，执行 `mix format` 后验证忽略位置元数据的 AST 完全相同（`fmt-files-initial.log`、`formatted`）。最终 53 个变更的 Elixir 文件和根仓 `mix format --check-formatted` 均退出 0（`format-53.log`、`format-entire.log`、`gates`）。
- 根仓以及 mmo_contracts、voxel_region、scene_server、gate_server、world_server 各自的 `MIX_ENV=test mix compile --force --warnings-as-errors` 全部退出 0，零告警（`final-root.log`、`final-<app>.log`）。工作流指定六应用 `mix compile --warnings-as-errors --no-optional-deps` 全部通过（`ci-*.log`）。

### 测试计数

按每个用例的最终结果去重统计。默认组与单独补跑的组有互斥筛选，后者日志中的 excluded 包含已在前一组执行的用例。定向复验不累加到全量。

|应用|工作流默认通过|另跑结果|日志|
|---|---:|---|---|
|mmo_contracts|429|含五组冻结样本及投射物线协议|`first_mmo_contracts.log`|
|gate_server|222|含真实 QUIC 和旧 Hello 拒绝|`green_gate_server.log`|
|npc_server|1056|规模与浸泡 2 项通过，18 项外部模型用例未跑|`green_npc_server.log`、`first_npc_extra.log`|
|scene_server|719|慢层 2 项通过，含连施和移交回归|`green_scene_server.log`、`first_scene_slow.log`|
|world_server|131|同次含慢层共 132 项，含投射物、主权回归|`final_world_server.log`|
|auth_server|68|启动完整应用|`green_auth_server.log`|
|data_service|109|含真实数据库|`first_data_service.log`|
|voxel_region|2083|慢层与实时 15/16，基准与模拟 31/35，负载见下文，2 项 UE oracle 缺外部样本|`full_voxel_region.log`、`separate_slow.log`、`first_bench.log`|
|character_server|—|4 项通过|`first_character_server.log`|
|world_genesis|—|23 项通过|`first_world_genesis.log`|

- 默认八应用合计 **4817 项**。另两应用 27 项。可动件与 `overlay_log` 54 项以及 R5 恢复 2 项另有 `green_movable.log` 和 `green_pg_movables.log`，包含真实数据库的行级元数据、冻结包、WAL 冷启、发布锁阻塞及恢复。NPC 额外用例以 `NPC_SOAK_S=300 NPC_SOAK_SAMPLE_S=60` 运行，覆盖五分钟观察窗口。隔离环境无 `NPC_LLM_*` 和 `TYPESAFE_*` 外部服务配置。
- Rust 默认 48 项通过（worldgen 22、thermal 26），3 项原生忽略。补跑 worldgen 的 `published_patch_cold_snow_gradient_and_finite_heat` 通过，分别使用 `E1_MANIFEST`、`deploy/gameplay/qinglan/properties.json` 和 pin 的 `thermal-environment.json`。另 2 项需要 UE 导出。日志为 `voxim_worldgen.log`、`voxim_thermal.log`、`climate.log`。
- 非 CI 默认用例的 5 处失败已在完全不含 M1 的 `117d3971` 独立复现。分页 `paging_equiv_capture_test.exs` 的 313、214、122 行分别缺审计完成事件、驻留页数 54 而期望 0、初始液体活跃数为 0。热电 `furnace_generator_world_test.exs:909` 的蓄能断言失败。森林火灾 `thermal_fire_benchmark_test.exs:571` 的周期检查点不足。基线日志为 `base_regression.log` 和 `compare_fire.log`，对照用例执行 `mix test --no-start --include bench --include slow --trace test/paging_equiv_capture_test.exs test/furnace_generator_world_test.exs:909` 及 `mix test --no-start --include benchmark --trace test/thermal_fire_benchmark_test.exs`。未改动上述无关子系统或基准判定。

### 魔法负载专项

首次 `--only load` 与其他套件并行，档 b 的 p99.9 为 291 µs。后续 L8-2 出现 `caster_key_conflict` 和能量不足，热节点中位数仅 1 个。夹具清除世界行后仍复用起始 cid 100001。档 a 未在本地 20 分钟总时限内结束。保留 `first_load.log`，不计作最终样本。

依照[性能决策](../magic/2026-12-13-magic-high-concurrency-opt-decision.md)的默认时长，每档单独测试库和 VM，本任务内串行，24 调度器、预热 60 秒，无深度跟踪。按 b、L8-2、a 依次运行 `ERL_FLAGS='+S 24:24' mix test --no-start --include load test/magic_load_test.exs:<行号>`，行号依次为 1153、1161、1145。机器还有其他任务，未独占主机。三档组成均达标，仅结构单步 p99.9 超过 100 µs，不能据此归因于 M1。日志与同名目录中的 JSON 保留全部判定。

|档|完成拍数|结构单步数|p99.9|日志|
|---|---:|---:|---:|---|
|b|480/480|107520|114 µs|`isolated_tier_b.log`|
|L8-2|240/240|53760|107 µs|`isolated_l8_2.log`|
|a|480/480|123724|150 µs|`isolated_tier_a.log`|

### 复现入口

从本次暂存的源码树导出独立 Linux 目录 `server`，在 `server/.ci-voxim` 导出上述 pin 的六个路径，令同级 `Voxim` 指向该隔离副本。进入 `server` 后使用上述版本工具链和空的测试目录。每个作业独占测试数据库，复跑用新的目录、库名和可用端口。以下示例串行执行，避免构建目录竞争。

```bash
set -e
export MIX_ENV=test ERL_FLAGS='+S 6:6' ELIXIR_ERL_OPTIONS='+fnu'
export GITHUB_WORKSPACE=$PWD RUNNER_TEMP=$(mktemp -d)
export GITHUB_ENV=$RUNNER_TEMP/fixture.env GITHUB_OUTPUT=$RUNNER_TEMP/jobs
python3 .github/test_test_scope.py
SCOPE_BASE=000000 python3 .github/test-scope.py
python3 .github/prepare-test-fixtures.py
set -a
source "$GITHUB_ENV"
set +a
export MMO_DB_PORT=56492 PGDATA=$RUNNER_TEMP/pg
initdb -U postgres --no-locale -E UTF8 -A trust
trap 'pg_ctl stop -m fast -w' EXIT
pg_ctl -l "$RUNNER_TEMP/pg.log" -o "-h 127.0.0.1 -p $MMO_DB_PORT -k $RUNNER_TEMP" -w start
mix deps.get
mix deps.compile
mix format --check-formatted
mix format --check-formatted $(cat /home/dyz/m1-ci-941a/logs/changed.txt)
mix compile --force --warnings-as-errors
for app in mmo_contracts gate_server npc_server world_server auth_server data_service; do
  (cd "apps/$app" && mix compile --warnings-as-errors --no-optional-deps)
done
for app in mmo_contracts voxel_region scene_server gate_server world_server; do
  (cd "apps/$app" && mix compile --force --warnings-as-errors)
done
for crate in voxim_worldgen voxim_thermal; do
  (cd "apps/voxel_region/native/$crate" && cargo test)
done
for app in mmo_contracts gate_server npc_server scene_server world_server auth_server data_service character_server world_genesis voxel_region; do
  export MMO_TEST_DB_NAME=mmo_ci_${BASHPID}_$app TMPDIR=$(mktemp -d "$RUNNER_TEMP/$app.XXXXXX")
  export IS_CACHE=$TMPDIR
  case "$app" in
    gate_server|npc_server|auth_server|data_service)
      mix ecto.create -r DataService.Repo
      mix ecto.migrate -r DataService.Repo ;;
  esac
  (cd "apps/$app"
   case "$app" in
     world_server) elixir --sname world_ci -S mix test --no-start --include slow ;;
     auth_server) mix test ;;
     npc_server|voxel_region) mix test --no-start --slowest 20 ;;
     world_genesis) mix test --no-start --include slow ;;
     *) mix test --no-start ;;
   esac)
done
```

额外分组在对应 app 内运行，每次使用新库和临时目录。Scene 用 `mix test --no-start --only slow`，NPC 用 `NPC_SOAK_S=300 NPC_SOAK_SAMPLE_S=60 mix test --no-start --only npc_scale --only npc_soak`。体素应用分别用 `mix test --no-start --only slow --only realtime --trace`、`mix test --no-start --only bench --only benchmark --only sim --trace`。真实 PG 定向用 `mix test --no-start --trace test/overlay_log*test.exs test/*movable*test.exs` 和 `mix test --no-start --trace --include slow test/r5_recovery_pg_test.exs`。

### 清理与交付状态

Gate 两轮均串行，单轮限时 9 分钟，测试内最多 3 条同时握手，退出后回收 VM。Windows UDP 端点初始 110，结束 111，Gate 两轮采样范围 108–116。WSL 初始 8，Gate 采样峰值 34，结束时的其他进程未干预。快照见 `udp*`。三个隔离集群的 `pg_ctl status` 均返回 3（无进程），日志为 `pg-status`、`pgvoxel-status`、`pgbase-status`。临时库、证书、构建、依赖副本和隔离的 Voxim 链接均已清理。工作树没有临时 deps 链接或 Cargo 配置。

`git diff --check` 和 `git diff --cached --check` 均通过。分支 HEAD 在 `117d3971`，保留 54 个待审暂存文件，未暂存改动、未跟踪文件与冲突均为零。按审查前不做正式提交的要求，`git status` 仍显示暂存区。未推送。
