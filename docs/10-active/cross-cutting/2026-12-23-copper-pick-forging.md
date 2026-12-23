---
status: active
---

# 铜精锻镐 · 临时工件、热锻与达温提醒

2026-12-23。全局玩法设计，分片实现。两端入口沿用青岚的 F 锻台、制作面板与已有制作意图。本稿覆盖方案 B，实施状态见末节。关联 [物品模型](../../../../Voxim/Docs/Items.md)、[采掘分层](2026-12-18-mining-feel-and-tool-tiers-plan.md)、[现行边界](../../00-current-truth/design/server/voxim-runtime.md)、[正交原则](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)及[测试规范](../../../../Voxim/Docs/Testing.md)。

## 1. 玩家要做的决定

玩家决定用什么炉、何时上坯、做多少件。角色自动执行连续锻打。无需搬坯、反复点火或逐锤点击。首种产品用已发布的 copper_pick 和铜镐头，其他材料、其他物品仍按各自的设计。第一批只改制造过程，保留现有标准成品、用途和堆叠身份。轻快与重击形制属于后续物品规格议题，本次不借热量增加采矿伤害，不做耐久、冷锻硬化、通用工艺编辑器。

1. 靠近并选择指定锻台。面板分开显示确认台温、目标、趋势和预计时间。温度未确认显示待确认，禁止把缺值当作环境温度。可选择先蓄热，温度提醒不预扣、不占台、不占动作槽，关闭面板与离开期间不伪造远端温度。
2. 上坯时选定角色、核心格完整 XYZ 与本次核心身份、镐头材料和本件设计。一台同时接纳一个工件。冷台返回现有原因，忙时可换台，不排隐形队。
3. 上坯后显示铜坯温度、有效锻打进度。达温自动锻打，失温暂歇，进度保留在本次动作内。温度下降时提示检查供热。角色取消、移动中断、死亡、断连或换场按原制作中断，不扣材料、不发成品，已经发生的传热不会倒流。本轮沿用“完成才扣料”，工件是作业中的热负载，无独立可交易物品或免费热源。
4. 成功后由原资产事务扣一份料、加一把镐。失败给出明确原因。批量逐件等待确认，已成件不回滚，取消只停止未成件。无需重复输入参数。离线生产、无人代工不在本轮。

## 2. 实验依据与约束

[对照记录](../../../.demo/observe/forge-b/README.md)与 [回放](../../../.demo/observe/forge-b/replay.html) 是本机实验产物，非运行时依赖。以青岚原炉 1 m³ 煤、1 m³ 铜精矿、20°C 和另备铜坯复现。每个工件用 0.03125 m³ 铜，宽面传热。模拟秒从起燃开始。

|工况|首次上坯|首次可锻|首件完成|结论|
|---|---:|---:|---:|---|
|冷台带坯|2|727|731|工件持续散热会拖慢升温|
|刚到 1000 K|375.5|693.5|697.5|空台达温不保证上坯即锻|
|每件等到 1050 K|464.5|467|471|827 秒完成十件，首件后平均间隔 39.6 秒|
|851 秒取铜后上坯|851|852.5|856.5|前三件后第四件未在观察窗内达温|
|同上但换窄面|851|未达|未完成|259 秒内峰值约 702°C|

1000 K 源自当前配方，1050 K 是试验中额外蓄热 50 K 的选择，不能写成全局最佳温度或隐藏加成。炉内成品是否取走会改变传热，不承诺任意炉型的产能或到温时间。真实样炉核心上方有实体，采用现有固定热端口的等效接触，不声称顶面可摆放实物。没有独立工件碰撞、遮挡和温差场。

## 3. 物理与结算

沿用仓内权威实现 [热域](../../../apps/voxel_region/lib/voxel_region/thermal_domain.ex)、[结构热接触](../../../apps/voxel_region/lib/voxel_region/magic/semblance.ex)、[热提交](../../../apps/voxel_region/lib/voxel_region/world/heat_commit.ex) 与 [损伤目标身份](../../../apps/voxel_region/lib/voxel_region/damage.ex)。几何决定传热，不按建筑名称判定。World 持有单件状态，热求解器只返回本步结果。

|量|来源与演进|
|---|---|
|几何|铜坯为等效矩形热节点，宽面 0.5 m × 0.5 m，厚度由槽体积除以面积得到。1 m 核心半程 0.5 m。只采用宽面，不增加摆放选项。|
|容量与导热|按目录与空间单位将槽用量转为 V，C = V × 单位热容。G = A / (坯半厚 / 坯导热率 + 核心半厚 / 核心导热率)。当前 C 为 1078.125 J/K，铜核 G 约 1777.78 W/K。分别读取两种材料。|
|初温与热账|从背包入场的坯以当地环境温度开始。外露面按正式环境对流和辐射。临时节点与原节点同一步双向传热，禁止另扣一次。转入工件的净热按实际 CΔT 记账，离场热量不随成品进包。|
|锻打|沿用目录 min_kelvin 作为铜坯工作温度和空台最低准入，craft_s 为所需累计有效秒。现行自然提交为半秒，步首和步末均达标的完整区间才累计，内部求解分段不能多计。离台仅在成功热提交后触发。|
|身份|一个角色动作键绑定同一台的同一代，拆除或同格重建立即失效，不切换邻台。动作取消和迟到回执只作用于原键。无工件时不产生任何新增唤醒。|

能量核对采用世界显热变化 + 工件显热净变化（含已离场） = 供热 + 环境净交换 − 原有移出 − 反应吸热。检验放在测试。燃烧热已含在供热里，还原耗煤只记燃料账。

## 4. 分层与生命周期

```mermaid
sequenceDiagram
  participant U as Voxim
  participant P as Scene Player
  participant W as VoxelRegion.World
  participant H as ThermalDomain
  participant A as 现有资产提交
  U->>P: 经 Gate 发送指定台单件制作
  P->>W: 按现有通道预检选材、距离、余额与空台温度
  W-->>P: 普通读条或热锻
  P->>W: 绑定本次热锻动作
  loop 有临时工件
    W->>H: 将工件与铜核接触边追加到同一热步
    H-->>W: 双方温度及环境交换
    W-->>P: 已提交进展或达成
  end
  P->>W: 使用当前动作提交一件
  W->>A: 既有权威资产路径
  A-->>U: 制作结果与库存刷新
```

- Scene 拥有角色动作互斥、中断与最终提交发起。热锻等待 World 达成，不再同时使用墙钟定时器。原有非热锻路径保留读条。单次操作没有后台重试。
- World 拥有锻台占用、临时热状态、对应页的驻留和有效进度。在现有热步组装时追加节点。热事务失败不能给出成功或者推进进度。角色退出、动作取消和宿主失效都解除接触。世界重启后丢弃未结作业，不能从客户端或本地倒计时恢复。正式资产提交保留本地日志及 PG 的既有边界，不让热内核直接改库存。一次提交只消费一次有效完成结果。
- 资产事实沿用 [Items](../../../apps/voxel_region/lib/voxel_region/world/items.ex) 和 [CharacterBridge](../../../apps/voxel_region/lib/voxel_region/character_bridge.ex)。计时期间没有材料锁定，其他途径花掉材料，提交时余额不足明确失败。已支付的加热成本留在世界。多人争用不复制工件。
- 正交自查：温度持续性由热域调度、种子、驻留和热提交保证，工件不依赖客户端轮询。动作时序归 Scene，断线由 owner 解除。台温上升和坯温上升没有必然因果，断火、装料、换坯、工件散热都可能改变斜率。估时永不授权生产。

## 5. 观测、协议与 UI

首片使用已有确认温度和 ItemCraftAction 单件入口。已有 [ItemCraftAction](../../../apps/mmo_contracts/lib/mmo_contracts/session/types.ex) 只有设计、槽位和锻台坐标，不借槽位文本携带批次和温度。已有客户端只能显示实际收过的台温。无工件投影时制作中仅提示等待服务端结果，不伪造完成时间。CLI 复用现有制作入口，记录动作身份、台坐标、台温、坯温、有效秒数、结束原因和提交结果。

B2 通过 mmo_contracts 可靠控制流单播已确认台温、坯温、工作门槛和累计与所需工时。阶段由这些量推导，结束原因由原制作回执给出。客户端按当前会话清理，不向其他玩家广播工艺。当前只提醒正在制作的角色，远端通知仍需明确订阅与解除。B3 的数量和上坯温度是连续加工偏好，每件仍走同一授权，服务端只认本次真实台温。

估时采用[一阶系统的局部指数响应](https://apmonitor.com/pdc/index.php/Main/FirstOrderSystems)，只用于短时热条件近似平稳的阶段。实验用最近两段等长增温的比估计衰减；比值接近 1 时用线性极限。比较 2.5 s、5 s 两个窗口，预测到达时刻近期稳定才显示约数，超出两分钟只显示趋势。每秒按新样本修正，降温、换站、目标改变或确认中断撤掉旧数值。没有新确认不得把旧读数推进成到温。锻台预热、工件达温、剩余有效锻打为三个目标。示例“锻台蓄热 · 747°C / 777°C · 约 1 分钟”“温度回落 · 检查供热”“铜坯升温 · 尚不能锻打”。按 [Voxim UI 规范](../../../../Voxim/Docs/UI/Design-System.md) 复用既有面板与确认语义。

## 6. 交付切片与最小反例

|阶段|交付与判据|
|---|---|
|B1 单件|铜精锻镐工件、正式热域接触、有效时间与动作中断，沿用完成扣料。Voxim 先做已有台温的趋势与短期预估。反例为锻台热而铜坯冷，墙钟到 4 秒仍不可领镐；冷热间隔不可重复计时，取下后不再换热。|
|B2 工件同步|可靠进度契约、客户端工件提示、到温提醒和可查询 CLI，配套双端编码负例与旧会话迟到回执。|
|B3 连续加工|上坯温度和数量，单个操作者逐件确认，首件后缺料或中断停止，出件数与扣料一致。提前上坯和先蓄热作对照，非全局阈值。|

按 [测试规范](../../../../Voxim/Docs/Testing.md) 先红后绿。纯状态用最小确定输入；热交换、装页、取消与扣料边界用独占 World、正式目录和有限供料；Scene 检查动作槽与异步结果；UI Automation 检查升温转降、未知和切台。最后经正式组合根走 F、真实制作、移动打断、库存与日志对照。长时热演化只在模拟时钟验证，截图或单层通过不等于联调验收。

## 7. 进度

### 2026-12-23 · B1、B2 已完成，下一步 B3

当前两端使用 Hello 76，配套 Voxim 提交为 `c646c366`。单件铜镐已从锻台选材走通冷坯吸热、有效锻打、首次达温提醒、服务端结算和库存刷新。未打包或部署。

|范围|已验证|边界|
|---|---|---|
|B1 单件热锻|青岚样炉十次独立请求，首件在第 471 模拟秒完成，第十件在第 827 秒完成，用料与库存相符|1050 K 是夹具选取的上坯温度，未实现自动排产|
|B2 工件同步|协议 417 项、Scene 21 项、World 3 项、Gate 9 项和客户端 19 项定向测试通过。单客户端实机收到 11 条确认进度、一次到温提醒，交付一把铜镐|实机通过 F 开面板、共用 CLI 发起制作。鼠标点击、失温复热与长时估时尚未完成联网验收|
|B3 连续加工|尚未实施|从上坯温度和件数选择开始，复用单件动作和回执。等待蓄热不占台，前一件结算确认后再发起下一件，缺料、取消和失去原台时停止|

以下实验、日志和截图路径指向联调机的本地产物，复跑方式见各节。

### B2 施工决策 · 工件同步与到温提醒

本片扩展两端可靠 control，沿用 [Session.Wire](../../../apps/mmo_contracts/lib/mmo_contracts/session/wire.ex) 的大端字段、[Player](../../../apps/scene_server/lib/scene_server/movement/player.ex) 的 reliable 单播和 Voxim 的 M1 身份分派。和装备状态相同，按当前会话交付。Hello 75 同步升为 76，原有帧布局和冻结样本不动。新下行 kind 71 为 Session.ForgeProgress。

|顺序|字段|规则|
|---|---|---|
|1|identity、request_id u64、item_id u16|当前角色会话、单件请求及物品。请求号、物品号非零|
|2|station_x、station_y、station_z 各 i32|制作请求的完整核心格坐标|
|3|station_kelvin、blank_kelvin、min_kelvin 各 f64|同次热提交的台温、坯温和工作门槛，有限正数|
|4|work_ms、required_ms 各 u32，world_seq u64|累计有效工时不超过总工时，总工时及事务号非零|

World 只在热事务成功后向对应 Player 发当前样本。Player 只转发动作键仍匹配的热锻，把当前身份、请求号和物品附在原生数值上。坯温低于门槛时为升温或暂歇，达到门槛时累计有效工时，工时已满显示等待结算。阶段从已有量派生，失败和最终库存仍只走 ItemActionResult，不再发第二份结束事件。提醒仅在本件首次确认达温时触发一次。客户端按现有会话身份、当前请求和台位关联；旧请求、旧事务、结束后或断线后的更新不得恢复加工。面板和 CLI 读取当前动作上同一份确认快照，不轮询网络、不累计本地锤数、不写新存档。

最小验证覆盖大端定长正负坐标样本、截断及矛盾工时、旧 Hello、原地拆换、其他角色及迟到键、最终进度先于完成回执、失温暂停、提醒只发生一次、结束清理和命令行查询。只发给操作者，不增加远端订阅。B3 的温度选择和自动排产另行实施。

- 已完成隔离实验与离线回放。实验的内存编译替换、Agent、整炉扫描与测试时钟不进入生产。
- B1 已接入 World、Scene 与 Voxim 制作面板。铜头精锻镐使用有效热工时，热提交内只推进温度，成功提交后才能给原角色动作放行。World 监控角色生命周期；角色中断按动作键退台，旧回执无效。共享角色资产由原 PG 原子制作结算，隔离角色由 World 文件事务结算。另有合金镐等既有配方继续使用目录时长。
- 服务端可用 `World.simulation_snapshot(world, [cid], tile_box).forge_workpieces` 查指定角色与区域的台位、工件温度、目标与有效毫秒。`thermal_accounting.forge_exchange_j` 是整个 World 的累计工件净吸热。
- B2 已接入 Hello 76、制作面板、HUD 和只读命令 `Voxel.Items.Forge`。B3 仍是设计。未发布。

### B2 证据和复跑

- 服务端权威入口见 [Forge.committed](../../../apps/voxel_region/lib/voxel_region/world/forge.ex)。与模拟观察共用读数，按已提交热拍读取锻台当前温度。[PlayerWire](../../../apps/scene_server/lib/scene_server/movement/player_wire.ex) 按当前动作填身份和请求号，经现有 Gate 可靠出口发 95 B 帧。客户端先经 M1 身份分派，再用当前制作请求、物品、台坐标和事务序号接纳。两端制作请求号从 1 起，0 保留给空闲槽。版本以 Session.Codec 为准，旧版握手拒绝，发布必须两端同步。
- 从 F 打开的制作面板发起铜头精锻镐。用 `Voxel.Items.Forge` 查询确认的台坐标、温度、已完成和总毫秒。未收到首拍时不显示已开始锻打；达到门槛只提醒一次。暂歇保留有效进度，回温无需再次发起，工时满额只显示等待结算。最终成功以 `gameplay.item_craft_res` 和库存为准。客户端本机日志 `gameplay.forge_progress` 中的 `announced` 标识这次提醒。结束、断开或切场清理工件。
- 改前缺少读数、无法解码、旧动作无分派，证据在 `.demo/observe/forge-b2/scene-progress-red.log` 和 Voxim `Saved/Tests/forge-B2/red2.txt`。改后 WSL 独占测试库，契约 417 项，Scene 21 项，World 3 项，Gate 9 项通过。跨层范围覆盖协议兼容、制作通道、实热提交与角色投影、单次交付与隔离授权。对应日志为同目录的 `contracts-all-final.log`、`scene-progress-1.log`、`world-stage.log`、`gate.log`。

```bash
(cd apps/mmo_contracts && mix test --no-start --seed 0)
(cd apps/voxel_region && mix test --no-start test/world_copper_pick_forge_test.exs --seed 0)
(cd apps/scene_server && mix test --no-start test/scene_server/movement/beacon_travel_test.exs --seed 0)
(cd apps/gate_server && mix test --no-start test/gate_server/session/{gameplay_loop_dispatch,world_profile_dispatch}_test.exs --seed 0)
```

Voxim 的 Win64 Development 构建记录和 19 项实际用例表见 `Saved/Tests/forge-B2/green1-build.log`、`green1.txt`。范围包括 Hello 76、旧握手拒绝、工件字节、制作、进度、迟到帧、失温与再次达温。复跑命令在 Voxim 根目录执行。

```powershell
$env:RUSTUP_TOOLCHAIN = '1.98.0'
& 'C:/Program Files/Epic Games/UE_5.8/Engine/Build/BatchFiles/Build.bat' VoximEditor Win64 Development -Project=D:/hemifuture/Voxim/Voxim.uproject -WaitMutex -FromMsBuild -NoUBA -MaxParallelActions=4
$cases = (Get-Content Saved/Tests/forge-B2/green1.txt | Where-Object {$_ -match '^Voxim\.'} | ForEach-Object {($_ -split ' ')[0]}) -join '+'
python Docs/R5/tools/run_tests.py filter=$cases tag=forgeb2recheck out=Saved/Tests/forge-B2/recheck.txt
```

### B2 单客户端实机记录

本机 `.demo/observe/forge-b2/live4/`，服务端基于 32984433、Voxim 基于 a47a29b6，加本轮工作树。WSL 原生开发服、临时 PostgreSQL、Windows UE 5.8 Win64 Development 的 `-game -RenderOffscreen` 客户端和真实本机 QUIC。使用 L_GameplayDemo 测试关卡、青岚属性目录、独立生成世界、合法作者台位与有限供料和有限热源。只测试，未接触公网服务器。

1. 通过 `Voxim.R7.B3.ReplayInputs` 回放瞄准、选中 (20,571,34) 的铜台并按 F 开面板，用 `Voxel.Items.Craft 2 head=24 20 571 34` 走共用制作入口。未覆盖鼠标点击制作按钮。
2. `request_id=2` 收到 11 次提交（58–68）。首拍台温 837°C，坯温 490°C，有效工时 0。第 60 拍首次达温，只有该拍触发提示。其后每次增加 500 ms，累计 4000 ms 后收到独立成功回执。库存 0 → 1，铜 131072 → 65536，木材 65536 → 32768，结束后命令不再读到工件。
3. 已目检 1600×900 的 [加热](../../../../Voxim/Captures/Forge-B2/live4/progress.png)、[锻打](../../../../Voxim/Captures/Forge-B2/live4/hammer.png) 和 [完成](../../../../Voxim/Captures/Forge-B2/live4/complete.png)。面板可区分已热的台和未达温的坯，显示有效工时与到温提醒，交付后材料、持有量更新。失温再热、旧会话及切场由自动化覆盖，未在此场景实跑。此次升温很快，未实测长时倒计时精度。
4. 本机复判 `python .demo/observe/forge-b2/verify_live.py live4`。复跑用 `python .demo/observe/forge-b2/live.py live5` 选择新编号，需本机已有的匹配 dev 构建、UE 和测试基础数据。一次只启一服一客户端，无自动重连。控制器日志、按进程采集的 UDP 数据和 WSL 端口快照见 `live4-run.log`、`live4-udp.jsonl`、`live4/udp-{start,close}.log`，进程均已退出。live1、live2 的加载阶段错过输入起点，改用 WSL 原生盘加载匹配的 BEAM 与 NIF 后入场成功。live3 的温度首样本为空，修正了实验脚本判断。原始失败记录保留。

### B1 证据和复跑

服务端在 WSL 运行，日志位于本机 `.demo/observe/forge-impl/`。测试库使用独占 PostgreSQL，按仓库默认每个 VM 临时建库清库。勿指定共享 MMO_TEST_DB_NAME。

```bash
cd apps/voxel_region
mix test --no-start --seed 0 test/{world_copper_pick_forge,world_equipment,world_items_and_licenses,access,closure_entries,thermal_activity_world,world_thermal_mount,thermal_edit_world,thermal_residency_and_compaction,thermal_radiation_world,thermal_batch,thermal_domain_equivalence,activity_residency_dependencies,residency_required,momentum_magic_wiring_batch1c,admission_world,combustion_world}_test.exs test/unified_damage_and_b1_test.exs:872
MIX_ENV=test mix run --no-start -r test/test_helper.exs ../../.demo/observe/forge-impl/qinglan.exs
cd ../scene_server
mix test --no-start test/scene_server/movement/beacon_travel_test.exs --seed 0
```

- `world-red.log` 记录旧路径只回 4 秒，`direct-red-pg.log` 记录旧即时入口能绕过工件发镐。`flow-4.log` 选中通过 121 项，另 8 项排除。扩大范围因热节点与身体、结构、热域驻留和文件恢复共享提交路径，另核对消息登记、PG 及本地扣料、取消、重放、过早交付及宿主重建。补齐测试状态中的空工件集合，未给正式路径增加缺字段兜底。
- `scene-real-red.log` 发现同步工具刷新不适用于已持动作槽的角色快照。现改用 Player 在各动作阶段给出的确认姿态。`scene-real-3.log` 21 项通过，覆盖真实 Player 与真实 World 的制作消息交接，碰撞源为替身。
- `qinglan.exs` 是本机只测试夹具，使用原样炉、有限材料、角色替身与模拟时钟，逐件发起十个独立制作请求。第一次把异步请求排队的半秒算作上坯，见 `qinglan-1.log`。在推进替身时钟前按同一调用者的消息顺序确认当拍后，`qinglan-2.log` 记录 471 秒首件、827 秒第十件，库存 10 把、铜与木材余额归零，工件累计吸热约 7.74 MJ。由夹具决定 1050 K 上坯，不能当作自动排产已交付。

在 Voxim 根目录执行：

```powershell
python Docs/R5/tools/build.py
python Docs/R5/tools/run_tests.py filter=Voxim.GameplayLoop.P1.CraftChannel+Voxim.GameplayLoop.P1.ForgeTrend+Voxim.GameplayLoop.Hello67.ForgeNearbyRow+Voxim.GameplayLoop.Batch2.CraftCatalog+Voxim.GameplayLoop.P2.ForgeAnvilReadout out=Saved/Tests/forge-B1/recheck.txt
```

客户端改前铜坯本地定时反例见 `Saved/Logs/Automation_20261222_202103_forgered_b0.log`。Win64 Development 构建及 5 项 Automation 通过，见 `Saved/Tests/forge-B1/green-build.log`、`green.txt` 和 `green-test.log`。检查长读条、合金镐、失去确认、换台、切配方、升温与降温，未覆盖真实网络抖动。
