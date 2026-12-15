# 人物装备与属性 · Hello 68

按 Voxim/Docs/Items.md §2、§6，八个独立槽引用规范堆叠，不扣背包，不设耐久或实例。无客户端资产、技能授权或能量账改版。

|证据与适用条件|决策与取舍|
|---|---|
|[Epic Lyra 库存与装备](https://dev.epicgames.com/documentation/en-us/unreal-engine/lyra-inventory-and-equipment-in-unreal-engine) 分离持有与装备生命周期|库存与装备均由 World 事务所有。角色只消费当前物性。|
|Voxim/Docs/UI/Units-and-Dimensions.md、Items.craft_requirements、Body.Thermo|4096 量子一微格，512 微格一立方米。密度乘原料体积计 kg，显式成品质量适用加工损耗。干衣热阻 (1+Σclo)×0.155，舒适下限 20−8×(1+Σclo)，保暖分 round(10Σclo) 封顶 65535。|
|发布目录 d895178a 的 Wood、Copper 与 Items.derive_stats|无布料标签，以木纤维衬里示范。护甲沿用物品材料倍率；隔热倍率按耐热 K/1600 除以 (1+导热率/500)，上限 1。仅属玩法标定。|
|本次规格、Body.mechanical_impact、Session.Wire|头、胸+半盾+四分之一手、腿+半鞋分别按 100/(100+A) 缩放能量。面板 A 按 1:2:1 加权平均，免伤 100A/(100+A)%。速度 max(0.75,1−0.005×max(0,kg−25))。相干度加成封顶 1。非浸没接触的热端导热系数最多降低 85%。|

```mermaid
flowchart LR
  W[World.Items 堆叠引用] --> E[MmoContracts.Equipment 纯推导]
  W --> L[OverlayLog / Pages]
  E --> G[GateServer Hello 68]
  G --> P[Scene Player 热阻、冲击、移动与相干度]
  G --> C[53 权威面板]
  C -->|51 查询 / 52 操作| G
  G --> W
```

## 正交自查

1. World 在归零事务中撤销引用，读取过滤失效设计。日志与页恢复引用，Ready 重派生，跨 Scene 随 seal_body 携带修饰。
2. 仅依赖目录、库存与提交成功契约。目录不可用、槽不匹配、余额不足、落盘失败可诊断，失败不发布新修饰。
3. Gate 串行路由与发布，物理和展示共享一次推导。客户端不能提交数值。
4. 固定环境或冲击只改变装备，对照身体真实结果，排除排序与会话残留。

## 最小测试矩阵与记录

WSL 新副本 MIX_ENV=test mix compile --warnings-as-errors，按 app 用 mix test --no-start。契约全量覆盖共享版本、八槽、质量、曲线、帧拒绝。World 新临时目录、供料与作者加热，锻造、装备、转出最后一件、卸下及文件重启。Scene 用 Player 回调与真实 Body 做差分。Gate 用真实 World、测试 Sink 观察请求号、拒绝与刷新。无真实 QUIC、UE 或压测。日志在 WSL ~/eq68。基线 309154aa，red.log 已复现目录只有六件且缺帧。

### 字节与生命周期

大端信封为 FF、版本 u16=1、域 u8=1、kind u8、正文长度 u32。identity 依次为 session_epoch、scene_id、scene_epoch 三个 u64。字符串使用 UTF-8 字节串，长度及槽条数沿用 44 的 u16。手写样例正文为 32、45、213 字节，分别见 equipment_wire_test.exs。旧 1..50 布局和 G0 资源未改。

- 51 为 identity + request_id u64。52 再追加 action/slot 两个 u8、item_id u16、slots_text。编号 1..8 为主手、副手、头、胸、手、腿、足、饰品。动作 1 装备、2 卸下、3 清空。
- 53 在请求头后追加 ok u8、reason、升序槽列表。每槽为编号、物品 ID、槽串、名称、手持 ID、类别及质量、威力、护甲、保暖、隔热五个 f64。汇总先写攻击、采掘、总甲、免伤、头胸腿护甲、总 clo 八个 f64，再写保暖 u16、舒适下限、隔热百分比、总重、速度、相干度五个 f64，最后写能量加成 u64。
- 登入与移交 Ready 用 request_id=0 注册 Gate 监视，安装修饰成功后发送完整 53，含空装。交易最终余额为零时与引用撤销共同提交，目录更换时重新接纳并通知，在线 Gate 进入同一 FIFO 查询最新状态，离线移除监视。可用 World.equipment_state/2、Player.observe/1 的 equipment_mods 和 mmo_edit_completed 日志交叉检查。主手镐优先，其他情况保留背包最强镐。每段 World 的 body_exchange_j 与 Player 交换账一致，Player 不再截断 q_j 或 tissue_j。能量上限加成只作为面板输出。

### 首轮 WSL 记录（联合审查前）

在 Linux 工作副本 ~/eq68（OTP 29.1.2、Elixir 1.20.5，依赖锁与基线相同，旁置 Voxim 的 d895178a 发布目录）执行以下命令。测试源与工作树按文件内容核对一致。red.log 与 integration-red.log 保存实现前失败。共享版本要求全量运行契约，夹具抽取与跨 Scene 改动要求复跑原物品、冻伤和 Gate 派发测试。

```bash
export MIX_ENV=test
mix compile --warnings-as-errors
(cd apps/mmo_contracts && mix test --no-start)
(cd apps/voxel_region && mix test --no-start test/world_{equipment,items_and_licenses}_test.exs)
(cd apps/scene_server && mix test --no-start test/scene_server/movement/{equipment_physics,frost_movement}_test.exs)
(cd apps/gate_server && mix test --no-start test/gate_server/session/equipment_dispatch_test.exs)
```

根编译退出 0 且无警告，依次通过 349、9、6、1 项，共 365 项，日志 compileF.log 与各 app-F.log。另以独占 PostgreSQL 14 运行 Gate 的 equipment_dispatch 和 gameplay_loop_dispatch 共 4 项通过（其中 1 项与上述重复），库已关停。未跑真实 UE、QUIC 及跨节点联调。示范目录由 Items.default_raw_items/0 提供，测试在发布材料副本加载它，未改 Voxim 已发布 JSON 或其摘要。

基线构建修复见 build.log、baseline.log、base3.log。依据 2026-12-14 主权设计的 1024 格上限恢复投影裁剪常量，接通已有 Protection.enclave_truce?，补齐 WorldGenesis 已调用的拓扑 ID 查询、分区整批写入与清空接口。沿用 DataService 事务、WorldServer ETS 投影，独立数据库探针 baseline_test.exs 验证创建、在线读回和移除共 1 项通过（base-pg.log）。该设计也提过 Hello 68，当前基线无主权帧，合并其他协议分支前须协调版本和 kind。

## 联合审查修订

对照本分支直接后继 d7f1676d、Items.md §6、BodyContactWorldTest 的解析解以及现行 Thermal.body_terms 与 Player.seal_body 实现。沿用 d7f1676d 的 TradeAsset、Scene.Trade 和命中倍率，弃用其单槽 61/62。仅交易 20/21 的 kind=2 在 u8 kind、u32 id、u64 amount 后追加槽串，合约仍为定长材料。默认目录仅在发布数据缺少 items 键时启用，显式空表关闭。导热衰减改在热内核接触边组装，Player 只接收已结算的热，不新增能量账。

|边界|反例与判定|
|---|---|
|契约|混合交易金样、合约隔离、非法范围与超大作者值在入口拒绝，八槽 53 编解码共用线域|
|World|未声明物品的发布目录可制造，显式目录优先；持有、归零与恢复清理在真值边界完成，主手镐优先，背包回退同步显示|
|Scene|普通射线和范围段命中共用冻结倍率，真实热接触多拍核对 World 与身体账，非浸没只削减热端输入|
|Gate|Ready 先安装修饰再激活并发空快照，过期目标显式拒绝；订阅失效刷新 44/53，双边交易在独占数据库验证|

### 联合审查决策明细

- 分支基线 309154aa 是 d7f1676d 的直接父提交。成品只在交易 20/21 追加字节，排序键为 kind、id、规范槽串。Scene 协商冻结规范堆叠，结算后按参与角色刷新 44。未导入 61/62 及旧单槽存储。合约继续只接纳材料。
- 缺少 items 键的完整发布目录从 Items.default_catalog/0 取得 13 行。历史目录可能尚无剑动作或缺少锻台材料，按材料标签、固定原料、工位和持物表启用已有依赖的默认行，日志 item_default_dependencies_missing 列出缺项。显式空数组仍为空，显式不合法配置拒绝加载。7–13 的固定耗材计入质量。作者数值上限 10⁶，单件隔热最多 0.95，持物 ID 最多 64 UTF-8 字节，53 可表示域同时用于装备提交前和双向线校验。
- 玩家使用已绑定的武器工具时，World 先校验持有及匹配的已装主手，再用派生威力除以基准威力冻结倍率。射线和范围段据此放大能量和冲量。NPC、无武器绑定的工具沿用基础值。面板 mining_power 表示可用物品镐威力，主手镐优先，未装备镐取背包最强镐，无镐为零且地形操作仍按既有裸工具基础值。石镐 36、铜镐 79.11，防御 8 的石块分别扣 28、71.11。
- World 的变更、库存结算、制作及目录换版在提交后通知订阅者。冷启裁剪写清理日志，旧目录恢复也不重新装回。Gate 先对 Ready 指定的 Player 和身份安装修饰，再激活或提交移交；封存、身份过期或已退出的目标不能覆盖新角色。转场中的失效由目标 Ready 取最新值。在线失效同时刷新 44 和 53。
- 依据既有 ThermalDomain 外部节点导热模型，热步组装阶段比较鞋底格或结构端口温度与组织块温度；仅热端且非浸没的外部接触边乘 contact_heat_factor，内部组织边保持原值。此设计按热段起点判断方向。单个求解器同时产出组织末温、q_j、tissue_j，身体推进用七层及局部组织的热容乘温差和核对 stored_j。
- 重新核查主权文件，基线缺少 WorldGenesis 已引用的接口，原始失败保存在 base3.log。保留首轮为根编译补齐的入口，不改现有主权操作语义，本轮无主权文件新增改动。

### 联合审查复跑入口

WSL ~/eq68，使用本轮独占 PostgreSQL 14、本地回环端口及测试 VM 独立临时库。review-red.log 与 heat-red.log 记录改前失败。根目录及各应用的命令如下。

```bash
export MIX_ENV=test
mix compile --warnings-as-errors
(cd apps/mmo_contracts; mix test --no-start) >final-contract.log 2>&1
(cd apps/voxel_region; mix test --no-start test/{world_equipment,world_items_and_licenses,area_tool_world,damage_world,body_contact_world,body_contact,access,closure_entries,catalog_holdables,inventory_catalog,catalog_body_axes,overlay_log_prefix,persist_backlog,world_economy}_test.exs) >final-world.log 2>&1
(cd apps/scene_server; mix test --no-start test/scene_server/trade_test.exs test/scene_server/body/{contact,mechanical_impact}_test.exs test/scene_server/movement/{equipment_physics,frost_movement,fall_contact,tool_action,tool_action_impulse_receipt,p0_body_lifecycle,cast_action}_test.exs) >final-scene.log 2>&1
(cd apps/gate_server; mix test --no-start test/gate_server/session/{equipment_dispatch,gameplay_loop_dispatch,quic_connection_bounds}_test.exs test/gate_server/trade_dispatch_test.exs) >final-gate.log 2>&1
(cd apps/gate_server; mix test --no-start --only m4a_transfer test/gate_server/quic_connection_test.exs) >final-transfer.log 2>&1
```

### 联合审查验收结果

2026-12-15 在 309154aa 隔离工作树执行，WSL 用 rsync 校验所有变更的 apps 文件与工作树字节相同。根编译 final-build.log 及复核 final-recheck.log 均退出 0，无编译警告。契约全量 351、World 155、Scene 67、Gate 12、移交回调 11，共 596 项通过，零失败。移交文件中另有 90 项不在所选标签范围，未计入通过数。测试预期的断连、失效和权限拒绝会输出运行时日志，移交替身未启动遥测 Repo。临时数据库已停止。本轮未启动真实 UE、QUIC 或多节点。未改 G0、发布 JSON 或冻结清单，未推送。
