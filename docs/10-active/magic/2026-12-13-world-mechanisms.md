# World 多部件机构 · Phase A

基线 09e16e1b。只接入服务端。沿用[工作台](2026-12-13-prefab-mechanism.md)质量、驱动、接触及双账本，独立于生产魔法目录。设计时求解，World 以实际物性重新接纳、持有活动件。定义内容寻址、固定实体、动件库存、会话订阅各自只有一个 owner。

## 决策与证伪

* 设计端以中心差分取广义力负雅可比，用对称消元正主元检验稳定性，依据 [LAPACK DPOTRF](https://netlib.org/lapack/explore-html/d2/d09/group__potrf_ga84e90859b02139934b166e579dd211d4.html)。单点吊挂绕竖轴的势严格不变，只验其余五轴。单柱须拒绝。容量、留存和首拍通过真实驱动核验。
* [Box2D 的固定步长与阻尼](https://box2d.org/documentation/md_simulation.html)用于选择子步和环境耗散模型。仍用三维刚体中点积分。径向阻尼对纯横向小扰动的一阶功率为零，环境阻力须记热与反冲。
* 按 [OTP 位语法](https://www.erlang.org/doc/system/bit_syntax.html)显式声明端序和长度。旧字节冻结。新客户端主动订阅，按[快照插值](https://gafferongames.com/post/snapshot_interpolation/)所需保留连续位姿和帧序。复用已有可靠流和身份门。
* 算法层从已发布物性、工作台 JSON 启动独立试件。核对力矩、横摆、超载、断供、重建、残差、非法分区和协议金样。集成层用新的临时目录、测试地形源与角色上下文、真实 World 发布和放拆，核对实际扣料、静态格、交互回执与推送。使用 WSL Mix 正式构建图。UE、实网双端、跨重启运动连续性留待后续。

## 运行路径与边界

```mermaid
flowchart LR
  A[设计意图] --> T[MechanismAutoTrim.solve]
  T --> V[VXPD v5]
  E[高级参数] --> V
  V --> P[World 发布与放置]
  P --> F[固定格及原子扣料]
  P --> M[World.Mechanisms]
  G[Gate] --> I[Movement.Intent]
  I --> M
  M --> C[CoupledMechanism]
  C --> M
  M --> S[Outbound.reliable]
  S --> G
```

* `MechanismAutoTrim.solve(parts, intents, CouplingProgram.catalog())` 接受 PrefabMechanism.build 的结果。每条意图含 part、cell、kind，可选 id、radius_m、energy_j、glow_w。返回 `{:ok, summary}` 或 `{:error, reason}`。高级模式将 solved_mounts 原样或编辑后送 `analyze/3`。设计查询在 Elixir 内完成。发布带自动标识的定义时以真实物性重验，纯手调允许实验性不稳定结构但仍校验 IR 与建场。没有新增 HTTP 服务。
* 默认方案为单个动件、同号举力点等强。最近异体样本距离 d，半径按 suspend 2.6d、levitate 1.1d、damp 3.2d 取最近厘米，或显式指定。以 q=±1 采样举力 F，q 的绝对值取 round(1000mg/F)/1000。默认 b 分别取约 2√(g/d)m/M、100、35，前者取百分位并限 100。按量化后的真实驱动核对力与矩残差小于 0.001mg 和 0.0001mg·m。xyz 平移及绕 xyz 转动中心差分步长 1e−5，取对称部，LDLᵀ 主元须超过 1e−7。单点吊挂显式报告 free_yaw。单柱 12 石格加 2 石格头返回 laterally_unstable。供电平均取第 17–24 热拍，包含维护和光。初始储能需通过真实报价、吞吐、最低储能和 |q|Σm 容量判定。
* 实例根 {birth_seq,0}。完整几何用于预算、初始净空与身体准入。只有固定格进入 canonical。动件材料按实际实例差额在同笔事务扣还，单个微格为物性目录的一份单位，宏格为 512 份。显式拆除结清在用驱动，退出复制集合。World 放置要求至少一个固定格用于 canonical 身份。引擎支持多动件，自动配平限单动件。
* World.Clock 每 50 ms 一帧，20 个 2.5 ms 子步，500 ms 驱动拍，有限本地总线初始值取目录施法者容量 5,000,000 J。初始建构从该总线扣除，未对接角色钱包。无穷平面仅用于离线工作台。实服按动件初始格所在宏格柱向下至 16 m 取实际宏、微实体盒，变更后重取，撤去地板时可落到下一层。该局部范围外、运动件互撞、长期状态持久化和跨重启动件回收不在本次验证内。冷启能读取发布字节，运动与能量仅存于当前 World 进程。
* 应用点载荷位于质心并随动，带入带走的动量、重力势与动能计外部交换，驱动单独预付新增净场能，减载释放就地结清。环境线性阻力按每步 exp(−0.8dt) 衰减线、角动量，损失转热并给环境等反冲。工作台可显式传 drag_per_s，缺省 0。侧摆靠这一项和径向耗散共同收敛。未引入位置或转角锁。
* 调试入口为 `World.mechanism_snapshot(world)` 和 `World.mechanism_intent(world,actor,request)`。角色会话刷新、保护区、射程、同序重放、部件身份与冲量约束在 World 检查。日志含 character_intent、mechanism_removed、mechanism_restart_failed、mechanism_fault。订阅按连接监视，登出释放，跨 identity 重订阅。全量可靠帧适用于本阶段小规模机构，未做大世界 AOI、负载或延迟验收。

## VXPD v5 逐字节

所有偏移从 0 开始，无填充。定义使用小端整数。SHA-256 对完整原字节计算。v5 直接以 VXPD 原字节落盘。无 mechanism 或值为 nil 保持原 v3 或带绑定的 v4 编码。v5 复用 v4 字段次序并允许零绑定。首版机构只接纳独立根，不带子件、面线附件，也不能嵌入其他定义。

| 偏移 | 格式与内容 |
| --- | --- |
| 0、4、8 | ASCII VXPD、u32=5、u32 微格数 N |
| 12 | N ×14 B，每格 +0/+4/+8 为 i32 x/y/z，+12 为 u16 材料 |
| A=12+14N | +0 u32 子件数 0，+4 u32 附件数 0，+8 u32 宏格数 M |
| A+12 | M ×14 B 宏格，同格格式。两表各按有符号 xyz 字典序排列 |
| B=A+12+14M | +0 u32 绑定数 K，+4 开始 K ×4 B，每对 +0 u16 材料，+2 u16 呈现，按材料升序 |
| B+4+4K | u8 部件数 P，紧随 P 个变长部件，再 u8 挂点数 U，再 U 个变长挂点，恰好 EOF |

N+M 为 1–128，P 为 1–8，U 为 0–6。两个 ID 命名空间分别唯一。部件及挂点均保留声明顺序。每条记录起始 +0 为 u8 长度 L，+1 为 L 字节 UTF-8 ID（1–32，无终止符）。下表的 T 为本条 +1+L。

| 记录 | 偏移与类型 |
| --- | --- |
| 部件 | T+0 u8 角色 0 固定、1 动态。T+1 u8 格数 C，T+2 开始 C 个 u8 索引，升序，零基索引到微格表接宏格表。每件非空面连通，全体互斥完备，至少一个动件 |
| 挂点 | T+0 u8 part_index，T+1 u8 格种 0 宏、1 微，T+2/+6/+10 i32 xyz（格自身尺度），T+14 u8 类型 0 耦合、1 发光 |
| 挂点续 | T+15 u32 energy_j，T+19 i32 q_milli，T+23 u16 b_centi，T+25 u16 radius_cm，T+27 u32 glow_w，T+31 u8 auto_trimmed 0/1 |

格必须属于指定部件。同格每类至多一个。机械 q_milli ∈ [−32768000,32767999]、b_centi ≤10000、radius_cm ≥1、glow_w=0。发光 q、b、R 全零，glow_w 正。储能及光瓦数还需符合 12 位十进尾数和实际目录限额。字节金样见 prefab_v5_test.exs。

## VXPD v6 活动件发光面

2026-12-13 增量，基线 `0cb03a58`。让编辑器选中的发光面跟随所属动件保存、发布和重读。沿用 [OTP 位语法](https://www.erlang.org/doc/system/bit_syntax.html)按版本精确匹配定宽字段，沿用上述 v5 顺序、小端、数量和原字节落盘规则。至少一条挂点选面时才用 v6，每条挂点 T+31 的 auto 后紧接 T+32 的一个 u8。0 表示格心，1–6 依次为 −X、+X、−Y、+Y、−Z、+Z，均为定义局部轴。v6 全零、截断、尾随字节或越界值均拒绝。格心机构继续输出 v5，v1–v4 读写路径保持原样。

仅动件 Glow 可用非零面，固定件未同步独立光功率。每格每类仍只允许一个挂点。Prefab 在解码时按完整初始格表裁决面是否外露。沿用 Assembly 的跨尺度面邻判定，从微格沿面法向走一格，用 Prefab.macro_slot 归入宏格。反向检查宏格面时将法向取反，任一微格贴面即拒绝，跨件同样处理。格边或格角相触不挡面。UE 根据定义中的面号与既有姿态绘制光点，服务端受力位置、能耗、运行时快照和放拆流程保持原状。

验证使用下文 WSL 工具链，在 `apps/voxel_region` 运行 `mix test --no-start test/prefab_v5_test.exs test/prefab_v6_test.exs test/world_mechanisms_test.exs test/storage_s1_compact_codec_test.exs:171 test/mechanism_auto_trim_test.exs:71 --seed 0 --trace`。纯协议用手写字节和混合尺度小样核对版本、方向、错误与旧金样。真实 World 用每次新建的临时目录、既有测试地形和角色，验证发布、拒绝、按 ID 取回和从发布目录读回。用独立小端打包核对原路灯 722 B，灯格 (2,14,2) 选 +Y 后 728 B，SHA-256 `cdf344fd89f809aae0c83d007324eb10cd3eafb2aeb84d4f6f1d5275232fdaa3`。此组不启动网络、数据库或 UE。

初始红测见 `.demo/observe/vxpd-red-86xbFf/mix.log`，旧实现错误接纳被挡的 +X 面并返回 v5 身份。最终 `.demo/observe/vxpd-final-twim3l/mix.log` 中选定 15 项全部通过，另有 8 项未选择。按行选择的两项分别覆盖 v1–v4 落盘与 v5 旧工作台分区。World 发布的 +Y 路灯摘要与上文一致，原路灯及吊灯 v5 摘要保持不变。

## VXPD v7 玩家术式面灯

2026-12-13 增量，基线 `0cb03a58` 加工作树 v6。玩家编写的发光术式随活动件面挂点保存、发布、放置，在机构现有的 500 ms 热拍上按实际支出发光。旧定义、物理耦合、总线及快照格式保持原状。

* 沿用 [OTP 位语法](https://www.erlang.org/doc/system/bit_syntax.html)的显式长度、端序与剩余二进制匹配。v7 每个挂点在 v6 的 face 后追加 u16 小端 IR 长度，零表示原生挂点，到此结束。非零时跟 32 B 原始目录摘要与 1–512 B 大端 IR v2，长度只含 IR。至少一条非零。完整字节参与 SHA-256 和原样落盘。仅接纳目录 `7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8`，冻结旧定义的解释。发布、放置时再与 World 实际加载的目录核对。
* 依据 [Program](../../../apps/voxel_region/lib/voxel_region/magic/program.ex) 的规范解码和签名、[Cost](../../../apps/voxel_region/lib/voxel_region/magic/cost.ex) 的有界报价、[Structure](../../../apps/voxel_region/lib/voxel_region/magic/structure.ex) 的先出光后求值及响应契约。原目录处理玩家字节，实验目录仍只编译原生挂点。按既有机构环境独立重报价、校验施法能力并按原组建构。源程序须为单组无引用〈握〉或〈附〉、无质量球形〈形〉、单〈辉〉、单〈蓄〉、无运动。允许一条从出生起的〈时〉触发〈调 glow.power〉，无其他读数、响应或备用。初始 W、J 须与原字段相符，初始及目标功率均不得超过吞吐。只接纳动件外露面。快照按件汇总光功率，有规则的灯须为本件唯一灯。
* 直接消费驱动的触发并执行 `Structure.respond`。调节耗散在驱动内转入待泄漏，按本拍 `light_mj` 报实际光功率，下一拍才以新功率出光。断电、拆除、重建及机械场结算沿用原路径。观测使用 `World.prefab_definition`、`World.mechanism_snapshot` 的定义 ID、光功率与储能，及 `MechanismPower.summary` 的两套余额残差。
* 证伪使用 WSL 离线 Mix，在 `apps/voxel_region` 运行 `mix test --no-start test/prefab_v7_test.exs test/world_mechanisms_test.exs test/prefab_v5_test.exs test/prefab_v6_test.exs --seed 0 --trace`。纯字节小样覆盖无效长度、伪摘要、签名、组合、额度、字段冲突与多灯。每次使用独立临时目录、正式物性与魔法目录、测试角色与手动时钟，经真实 World 发布、取回、放置并逐帧观测。独立小端打包的 +Y 原路灯灯格保留 auto，换为目录 lamp 100 W、50,000 J、半径 150 mm，预期 802 B，SHA-256 `5a4d20431530ce27d80357e389d22af238ca70fc11d7d8d67f5c0605c21b5d17`。追加出生 100 cs 调到 250 W 则为 816 B，SHA-256 `f2b1bf7e50190937dfa0a742f08d82af327cf2552789a6f59aab71d1aa14ff0d`。原始日志放在 `.demo/observe/` 的本次独立目录。此组不启动网络、数据库或 UE。

### v7 验证记录

WSL 工具链见下文。World 使用 `Catalog.published_path()`、正式物性 `d895178a…` 及热环境夹具 `test/fixtures/combustion/environment-radiation.json`。从未配置魔法的 World 发布 v7 得到 `:magic_unavailable`。当前 World 目录与有效源摘要不一致时，`MechanismPower.bind_sources/2` 返回 `:stale_magic_catalog`。伪造的目录、长度、面号、额定参数、签名与不支持的组合在定义边界返回 `:invalid_definition`。

两组 +Y 灯的发布身份均与独立打包值一致。定时灯的 IR 为 `020101000700010002000096000000000000010010006401001b21f40001000100230064ff0100400000fa00`。通过角色材料与放置意图，灯头初始读到 50,000 J，逐 10 帧观察得到 100、100、250、250 W，隔离归零，恢复后从出生重新计时得到 100、100、250 W。另一件 275 mm、123 W、3,000 J 的〈附〉灯于 51 cs 到期，三拍依次支付 123、123、250 W，共 248,000 mJ。逐拍及散解后的驱动账、总线账残差均为零。

每次在 `apps/voxel_region` 用独立目录记录 `mix.log`。最初未带热环境，World 初始化拒绝，见 `.demo/observe/vxpd7-red-Wwdshp/`。补全测试环境后，旧编码器丢掉术式、错误接纳伪造摘要，见 `.demo/observe/vxpd7-red-dAcfqO/`。首轮实现 11/12，见 `.demo/observe/vxpd7-first-iAtdX9/`。其中错误的超容样例已改为 50 mm 球分别认可 3,000 J、拒绝 50,000 J 的对照。最终命令如下，选定 23 项通过，另有 12 项未选。日志见 `.demo/observe/vxpd7-check-0Wlze2/mix.log`。额外三项按行覆盖共用的旧版落盘、双驱动独立供电、生产与实验编号隔离。此处仅报告离线服务端验证。

```bash
mix test --no-start test/prefab_v7_test.exs test/world_mechanisms_test.exs test/prefab_v5_test.exs test/prefab_v6_test.exs test/storage_s1_compact_codec_test.exs:171 test/coupled_mechanism_test.exs:84 test/magic_coupling_program_test.exs:16 --seed 0 --trace
```

## VXPD v8 固定部件的热术

2026-12-13 增量，基线 `0cb03a58` 加工作树 v6、v7。玩家在固定部件外露面挂一份本版生产目录的热术，付费安装在炉体旁。只支持全固定、单热挂点的独立根。承载格、炉体、与其相邻的普通材料沿用世界体素的温度、相变和导热。旧活动机构继续由原有的 50 ms 机构时钟推进。

* 依据 Modelica 标准库的[集中热容](https://doc.modelica.org/Modelica%204.0.0/Resources/helpWSM/Modelica/Modelica.Thermal.HeatTransfer.Components.HeatCapacitor.html)和[热导](https://doc.modelica.org/Modelica%204.0.0/Resources/helpWSM/Modelica/Modelica.Thermal.HeatTransfer.Components.ThermalConductor.html)分工。单个球形热端口在一次求解中有统一温度和有限热容，接触热导由有效面积与两侧半程热阻决定。复用 [Semblance](../../../apps/voxel_region/lib/voxel_region/magic/semblance.ex)、[World.Thermal](../../../apps/voxel_region/lib/voxel_region/world/thermal.ex) 的节点、限流和辐射，把挂点收窄到真实承载格。相邻格经材料内核交换，保留现有保护分区边界。
* 沿用 [OTP 位语法](https://www.erlang.org/doc/system/bit_syntax.html)和 v7 字段长度、目录摘要、IR v2、完整匹配与落盘规则。v8 区分全固定热板，接受一组无动作、无规则的〈握〉或〈附〉、有质量球形〈形〉、〈热〉和〈蓄〉。发布检查目录及设计报价，放置按角色能力、实际环境、材料和权限结算。〈蓄〉支付维持，初始显热由建构报价另计。角色已有施法者账支付全部费用，取消、拆下、再次安装均不凭空回充。
* 结构与根实例共享出生事务和索引 0。固定格继续归预制件，热端口由 [World.Structures](../../../apps/voxel_region/lib/voxel_region/world/structures.ex) 持有，随热提交推进并持久化。放拆观察沿用结构出生、结束和施法者余额消息，日志 `voxel_prefab_thermal` 记事务号、角色、实付、余额和建构能量。热结构正常耗尽后仅留下材料。宿主消失时结清余量，防止同坐标换件后继承旧热源。
* 验证在 WSL 的 `apps/voxel_region` 前台运行 `mix test --no-start test/prefab_v8_test.exs test/world_thermal_mount_test.exs --seed 0 --trace`，工具链见下文。协议按冻结字节与错误输入验证。World 每次使用新目录、文件日志、测试地形、角色及时钟，加载正式物性、魔法和热环境夹具。经正式开户、有限材料、发布和放拆入口，按 `World.simulation_snapshot` 观察同材质有无热术、宿主与相邻格、结构毫焦闭合、拆卸与恢复。保存选定输入和原始日志到 `.demo/observe/`。本组不启动网络、UE 或数据库。

### v8 字节与现场结算

* 版本号 u32 改为 8。尾段延用 v7 的所有偏移。部件 1–8 个，全为固定。恰有一个挂点，类型 T+14 为 2，T+15 是〈蓄〉的整焦耳数，T+19 至 T+31 全零，T+32 为外露面 1–6，T+33 的 u16 IR 长度非零。跟随 32 B 目录摘要和原始 IR。单石样本材料 11、微格 (0,0,0)、部件 `part1`、挂点 `mount1`、15,000 J。灼点 IR 为 `0201010008ff000100020000fa00000000029401000f3a980101001b15dc0000`。
* 期间并发合入 `2398fd93` 更新了生产目录。v7 与 v8 分别按蓝图中冻结的 `7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8` 或 `000dd48c1c0bd6001d4fe0d93803020783c2e3422b9f8045d988716d200b44d2` 解析，一份定义只用一个摘要。World 发布及安装须精确匹配本世界激活的目录。当前正式目录为后者，单石 159 B 的 +Y 和 −Z 标识分别为 `b8a3f7f6e8e7c66b0fc4f4f863a6ed6e658bb69cad7affc1497270c2b29f11ca` 和 `989f00c740d4b47cd24c1210f63704b051241f69347d4c9bbcca744252189c10`。
* 角色通过现有登录流程开户。放置走预制件意图，按建造者眼部至贴面球心的距离、实际气温和热环境重报价，检查分辨能力、余额、热节点配额、脚下未细分的可写热格及球形热端口覆盖区权限。实际付费、建构废热、材料和结构经同一笔日志提交，成功后发余额更新。程序的 15 kJ 是运转储备，另付初始热份额和建构损耗。测试中没有外部供能。拆除使余能按无落点散解计入环境，已传入邻体的热仍继续演化。
* 调试读数用 `World.simulation_snapshot(world, [cid], box)`，其中 `structures[{birth, 0}]` 为热端口，`property_states` 按 owner、micro 及粒度 1 读承载微格，粒度 0 读宏格，`thermal_accounting` 为整个世界的累计热账。单角色余额可读 `World.caster_state(world, cid)`。普通编辑、热毁或替换在 `Tools.damage_geometry` 按受影响格核对宿主身份，随原事务删除失效挂点。失去供能自然耗尽则只清结构，保留原格。

### v8 离线验证

均在 WSL `apps/voxel_region` 执行，日志目录为仓库根的 `.demo/observe/`。仅协议与 World 集成。目录切换之前 `vxpd8-codec-FDMTIU/mix.log` 记录旧版不认识 v8，`plate-red-OX33hc/mix.log` 两例均在发布时返回 `:no_dynamic_part`。切换后 `vxpd8-codec-B9hv03/mix.log`、`plate-first-sXJVMZ/mix.log` 暴露原目录与当前摘要不符。验证改用按蓝图摘要选冻结目录，旧 v7 路灯用原目录重放。

```bash
mix test --no-start test/prefab_v8_test.exs test/prefab_v7_test.exs test/prefab_v6_test.exs test/prefab_v5_test.exs test/magic_coupling_program_test.exs test/storage_s1_compact_codec_test.exs:171 --seed 0 --trace
```

上组 `vxpd8-codec-mMakGC/mix.log` 选定 26 项通过，4 项未选。含两版目录对 0 W 调光语义的差异与落盘兼容性。

World 早期 `plate-current-v9lAMX/mix.log` 在异步装页结束前读到了上次提交。改为等权威 `canonical_delta` 后，`plate-sync-lHV9Ka/mix.log` 记录同轴隔空石格首拍已有 293.153598 K，说明固定要求对照为环境温度不成立。`plate-recovery-l0lnsh/mix.log` 单独复核错轴对照，`plate-checks-iNu2iI/mix.log` 同时放回原位明处对照。最终比较真实温差。

场景使用正式物性 `d895178a…`、当前魔法目录 `000dd48c…` 和 `test/fixtures/combustion/environment-radiation.json`。四个样本都是 11 号石材，每格边长 0.125 m，脚下废热落在独立石块。第 1 热拍后关停 World 并从原日志恢复，余额、热存量与端口读回一致。到第 6 拍共 3 秒模拟时间，各温度为下表中的单次读数。

| 微格位置 | 样本 | 温度 K |
| --- | --- | ---: |
| (12,8,20) | +Y 灼点承载格 | 945.010751 |
| (13,8,20) | 相邻普通石格 | 425.981961 |
| (28,8,20) | 同轴隔空普通石格 | 293.689925 |
| (28,8,22) | 错轴普通石格 | 293.150779 |

放置实付 421,664,404 mJ，其中结构初始 413,244,000 mJ，建构废热 8,420,404 mJ。第 6 拍 `structure_heat_in_mj` 为 −174,582,481 mJ，结构存量 237,098,377 mJ，余项按辐射、泄漏和释放实账核对，整数残差为 0。负净热包含结构与环境的交换，不能把全额视为炉材所得。拆除后同位置放普通石，下一拍结构净热累计不变。另一个转向的独立样本第 62 热拍耗尽，下一拍原宿主仍在且没有自行重新建构。

放置和拆除触达预制件事务、施法结算与装页闭包。用既有动态灯及原生施法样本复核出生扣费和热端口限流，再单独核对实际放拆事件以及同材质宏格原位替换。

```bash
mix test --no-start test/world_thermal_mount_test.exs test/world_mechanisms_test.exs test/prefab_v8_test.exs test/magic_structure_world_test.exs:528:768 test/closure_entries_test.exs --seed 0 --trace
mix test --no-start test/world_thermal_mount_test.exs --seed 0 --trace
```

首条 `plate-regression-fusNa0/mix.log` 选定 23 项通过，42 项未选。补上事务事件与宏格替换用例后第二条 `plate-event-6goiST/mix.log` 5 项全通过。核对角色、事务及结构的出生 live 1 与移除 live 3，宏格原位替换同笔发旧结构结束与新结构出生，重新付款。未开户、材料不足、占用冲突、覆盖他人保护区、无角色运维安装均拒绝。重复成功意图只取回原结果。

## 网络逐字节

Hello **65** 保持原值。可靠 voxel 流 purpose 2，每帧外有大端 u32 长度（不含自身）。下列偏移从长度之后开始，全部大端，浮点为 IEEE 754 binary64。旧 PropertyBatch、G0、R7 不追加任何字段。旧客户端无需订阅。发布与放拆复用 0x71、0x7A、0x7B、0x7C。

### 上行 0x88

| 偏移 | 字段 |
| --- | --- |
| 0、1、9、13 | u8 0x88，u64 request_id，u32 client_intent_seq，u64 logical_scene_id |
| 21、29、33、34 | u64 birth_seq，u32 occurrence，u8 part_index（0–7），u8 action |
| 35 | action=0 订阅、4 退订，无尾，实例及部件均填 0，总长 35 |
| 35、43、51、59、67、75 | action=1 kick，f64 ×6 世界 dv.xyz m/s、dw.xyz rad/s，长度 83。增量模长 ≤3、6，结果模长 ≤8、12 |
| 35 | action=2 set_load，f64 kg 0–100000，长度 43。零卸载，另受场能容量限制 |
| 35 | action=3 set_power，u8 0 cut、1 restore、2 isolate，长度 36。指定有效动态件，操作整实例 |

每连接机构序列递增。相同上一请求返回原回执。cut 禁进能并允许局部储备继续工作，isolate 立即撤场，restore 在下一个供能拍按当前位置付费重建。接受控制不保证能量足够或几何仍在捕获范围。旧 0x68 回执的 +1/+9/+13 回显上行，+21 u8 0 接纳或 2 拒绝，+22 u64 接纳时当前机构帧号、拒绝时 0，+30 u16 权威格数 0，+32 u16 原因长度，+34 UTF-8 原因，成功为 ok。订阅首帧和回执分别经 World、编辑 worker 发送，不依赖到达先后。

### 下行 M1 domain 3 kind 8

| 偏移 | 类型与内容 |
| --- | --- |
| 0、1、3、4、5 | u8 255、u16 1、u8 3、u8 8、u32 body_size（整帧减 9） |
| 9、17、25 | u64 session_epoch、scene_id、scene_epoch |
| 33、41、43 | u64 frame，u16 实例数，随后按根 ID 排序的实例记录。全量替换，空表即清空 |
| 实例 I+0、8、12 | u64 birth_seq，u32 occurrence，32 B 原始 definition_id |
| I+44、52、60 | i64 ×3 anchor_micro.xyz |
| I+68、69、70、78 | u8 orientation 0–23，u8 power_enabled 0/1，f64 bank_j，u8 动件数 D。I+79 开始 D ×91 B |
| 动件 R+0、1、9、17 | u8 part_index（对应 VXPD 部件表，非动件序号），f64 ×3 世界质心 xyz 米 |
| R+25、33、41、49 | f64 ×4 单位四元数 w,a,b,c，相对于按 orientation 放置后的初始几何，世界轴旋转 |
| R+57、65、66、74 | f64 clearance_m（无局部支撑为 −1），u8 seated 0/1，f64 light_w，u8 active_units |
| R+75、83 | f64 energy_j（该动件存活驱动 e_op 之和），f64 extra_load_kg |

世界 Y 向上。客户端以 definition_id 取原定义，初始格心 p=(xyz+0.5)×格边长，按材料密度 × 体积加权得本件初始质心 C。格心与格心挂点的光点渲染位置都是 `pose.xyz + rotate(pose.wabc, orientation × (p−C))`。锚点已含于 pose.xyz。固定发射器的储能和数量归固定件，不计入动件数值。订阅在放拆和每次 50 ms 帧后得到整表，客户端可按相邻帧插值。金样见 mechanism_wire_test.exs。

## 两个可复现设计

微格边长 0.125 m，局部整数坐标为最小角。物性取 Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json。材料 11 为 2650 kg/m³，19 为 750 kg/m³。实验符号 65、66 和既有 16 仅经 CouplingProgram.catalog() 的 596cab4c 基线派生。以下 v5 均按 JSON 数组顺序，所有挂点 auto_trimmed=1，无呈现绑定。两个独立小端摘要已通过 World.publish_prefab 返回值逐一核验。

### 魔法吊灯

[workshop_chandelier.json](../../../apps/voxel_region/bench/workshop_chandelier.json)，227 B VXPD，SHA-256 `4274dbcac92aeecb53970330c32112f9feafa3b3024ff3263627b10ceb30e269`。

* ceiling 固定石格 (2,12,2)。body 为 6 木格，(2,10,2) 灯杆加 (2,9,2) 及其 ±X、±Z 四邻。质量 8.7890625 kg，质心 (0.3125,1.2083333333333333,0.3125) m。stem 在灯杆格，q=−8.260 J/kg、b=21.27/s、R=0.65 m、8000 J。light 在十字中心，100 W、3000 J。建构 34894804 mJ，稳态供能估值 2724.25 W，吸引解除留存 115.349609375 J。
* 初始中心间距 0.25 m，工作台净空 1.125 m。单支点竖直拉力 4|q|Mr(1−r²/R²)/R²，峰值 8|q|M/(3√3R)=101.26298110810671 N，静态总断载 10.322424170041458 kg，余量 1.533361670041458 kg。R/√3 是拉力峰，越过后能否逃逸仍取决于总载荷、速度及耗散。没有在峰值位置强制切断。刚度主元依次为 344.877630、225.128453、344.877630、8.981188、8.981188。倾斜 0.1 rad 实测反向矩，偏航刚度为零。
* 以 1.25 ms 机械步和 0.8/s 环境阻力，稳定 2 s 后加 +X 0.18 m/s。0.5 s 时偏移 +0.015671759 m、速度 −0.096833272 m/s、四元数 z=0.02652324。15 s 时横差 −0.0000175401 m、全程无碰撞。加 0.6 kg 后 5 s 质心降至 1.179409594 m，卸载复原。加 10 kg 或向下 3 m/s 均落座，质心高 1/12 m。断电后首 0.5 s 驱动尚在，11.5 s 检查已落座、光灭、留存清零，净释放 19.487496177573764 J。范围内撤场重建回稳。落到范围外再重建可发光，仍在地板上。
* 两个整数残差 bank_residual_mj、drive_residual_mj 在全部用例均为 0。下列浮点残差为各段累计最大绝对值。

| 吊灯场景 | 能量 J | 线冲量 N·s | 角冲量 N·m·s |
| --- | ---: | ---: | ---: |
| 工作台 24 拍 | 5.32907e−14 | 2.32468e−11 | 1.22749e−12 |
| 横摆 15 s | 7.99459e−7 | 3.63128e−10 | 7.22302e−11 |
| 加重 | 8.82261e−7 | 6.00702e−11 | 1.98887e−11 |
| 过载 | 2.08213e−4 | 1.81046e−11 | 1.31034e−11 |
| 下拉 | 1.46458e−3 | 1.92983e−11 | 1.10535e−13 |
| 断电及范围外重建 | 2.73559e−13 | 1.48361e−10 | 1.22749e−12 |

### 悬浮路灯

[workshop_streetlamp.json](../../../apps/voxel_region/bench/workshop_streetlamp.json) 保持原文件。722 B VXPD，SHA-256 `bf54e7ca87880fc16a7eab9fbfe5f7f653583d4e2112566d18fa240695cb7117`。

* base 为 25 石格，(2,y,2) y=0..12，加 (x,12,z) x=0..4、z∈{0,4} 和 (2,12,1)、(2,12,3)。head 为 (2,14,2) 加 ±X、±Z 四邻，5 木格，7.32421875 kg，质心 (0.3125,1.8125,0.3125) m。lift0..3 按 (x,z)=(0,0),(0,4),(4,0),(4,4) 在 base 的 y=12，q=6.306、b=100、R=0.41、8000 J。brake 在 (2,12,2)，q=0、b=35、R=0.80、8000 J。light 在 head 中心，100 W、3000 J。
* 净空 0.125 m，建构 132594314 mJ，稳态估值 10184.75 W。沿原几何下移到首次接触的 128 等分首峰估计 122.43894932748871 N，等效总载 12.481034589958075 kg、余量 5.156815839958075 kg。该数是原质量分布的等效竖向承载估值，新增点本身也可能入场，实际落座由积分判定。六主元为 529.833325、1020.177591、529.833325、2.573392、11.449539、2.573392。工作台 24 拍两个 mJ 残差均 0，能量、线冲量、角冲量残差为 1.70530e−13 J、8.26965e−13 N·s、2.00512e−13 N·m·s。既有六轴回稳、断供再起、50 kg 落座回归通过。

## 验证记录

WSL Ubuntu-22.04，Elixir 1.20.5，OTP 29.1.2。初始 09e16e1b，期间另一个任务提交 86223091，本任务未暂存、未提交。原工作树比对仅 access.ex、world.ex、world/closure.ex、world/prefabs.ex 四个预先脏文件有必要增量。保留原有变更。未修改正式目录与 JSON、Galaxia、信标、分发配置。

首次红测 0/2。联调中发现 Access 缺少登记、无耗散落座时重复子步、系统 5432 未开放、额外 benchmark 使用过期的完整目录假设。已补登记、限制冲击细分到有阻尼功率的新接触、以临时 PostgreSQL 14 私有测试库运行、基准测试切换正式 World.compile_prefab 子闭包入口并保留全部断言。原有 prefab_macro_world_test.exs 686/690/697 的编译器分支警告仍在。最后五组 287 + 166 + 7 + 14 + 4 = **478 通过、0 失败**。只覆盖选定回归。Gate 实测经 Dispatch → Intent → World 的订阅及错误回执，真实网络、客户端渲染及双端同步待 Phase B。原始日志和具体选择清单位于本机 `.demo/observe/world-mech-6c0428/` 的 *-final.log、*.list。测试库已停止。

### 复跑命令

在 WSL 的仓库根执行。下方复用本机 apt 缓存临时解包 PostgreSQL，不依赖常驻服务。每次新建临时目录。与本次 run.sh 相同的文件集合先去重再跑。

```bash
cd /mnt/d/hemifuture/ex_mmo_cluster
export PATH=$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$HOME/.local/bin:$PATH
export ERL_FLAGS='+S 4:4' MIX_ENV=test HEX_OFFLINE=1 CARGO_NET_OFFLINE=true
set -eu
run_suite() {
  printf '%s\n' "$@" | sort -u > "$O/${PWD##*/}.list"
  mix test --no-start $(cat "$O/${PWD##*/}.list") --seed 0 --trace --include benchmark
}
export O=$(mktemp -d "$PWD/.demo/observe/world-mech.XXXXXX")
(
  pg=$(mktemp -d /tmp/world-mech-pg.XXXXXX)
  dpkg-deb -x /var/cache/apt/archives/postgresql-14_*.deb "$pg"
  export PATH="$pg/usr/lib/postgresql/14/bin:$PATH"
  openssl rand -hex 22 > "$pg/pw"
  initdb -D "$pg/data" -U postgres --auth-local=trust --auth-host=scram-sha-256 --pwfile="$pg/pw" --no-locale -E UTF8
  export MMO_DB_HOST=127.0.0.1 MMO_DB_PORT=55483 MMO_DB_USER=postgres MMO_DB_PASSWORD=$(cat "$pg/pw")
  unset MMO_TEST_DB_NAME
  pg_ctl -D "$pg/data" -l "$pg/postgres.log" -o "-h 127.0.0.1 -p 55483 -k $pg -c jit=off -c max_connections=20" -w start
  trap 'pg_ctl -D "$pg/data" -m fast -w stop' EXIT
  cd apps/voxel_region
  run_suite test/{prefab*,workshop*,*mechanism*,*assembly,magic_mass_coupling*,magic_coupling_program,magic_field_energy,magic_momentum,magic_structure,magic_ir,magic_signature,magic_cost,vertical_motion,rigid_motion,floating_island*,access,closure_entries,storage_s1_compact_codec,residency_required,activity_residency_dependencies}_test.exs test/voxel_region/{prefab_draft,body_admission_world}_test.exs
) > "$O/voxel-final.log" 2>&1
(cd apps/mmo_contracts && run_suite test/mmo_contracts/*wire_test.exs test/mmo_contracts/{codec_ownership,voxim_m1_contract,r7_prefab,floating_island}_test.exs test/projectile_wire_test.exs) > "$O/mmo_contracts-final.log" 2>&1
(cd apps/world_server && run_suite test/world_server/floating_island*_test.exs) > "$O/world_server-final.log" 2>&1
(cd apps/scene_server && run_suite test/movement/{workshop_support,kinematic_structure}_test.exs test/scene_server/movement/{prefab_collision,player_wire}_test.exs) > "$O/scene_server-final.log" 2>&1
(cd apps/gate_server && run_suite test/gate_server/{voxim_prefab_publish_dispatch,session_codec_owner}_test.exs) > "$O/gate_server-final.log" 2>&1
grep -H '^Result:' "$O"/*-final.log
```

## 本次文件清单

```text
M apps/gate_server/lib/gate_server/session/dispatch.ex
M apps/gate_server/lib/gate_server/session/quic_connection.ex
M apps/gate_server/test/gate_server/voxim_prefab_publish_dispatch_test.exs
M apps/mmo_contracts/lib/mmo_contracts/voxel/codec.ex
A apps/mmo_contracts/lib/mmo_contracts/voxel/mechanism_snapshot.ex
A apps/mmo_contracts/test/mmo_contracts/mechanism_wire_test.exs
M apps/scene_server/lib/scene_server/movement/intent.ex
A apps/voxel_region/bench/workshop_chandelier.json
M apps/voxel_region/bench/workshop_mechanism.exs
M apps/voxel_region/lib/voxel_region/access.ex
M apps/voxel_region/lib/voxel_region/assembly.ex
M apps/voxel_region/lib/voxel_region/coupled_mechanism.ex
A apps/voxel_region/lib/voxel_region/mechanism_auto_trim.ex
M apps/voxel_region/lib/voxel_region/mechanism_contact.ex
M apps/voxel_region/lib/voxel_region/mechanism_power.ex
M apps/voxel_region/lib/voxel_region/prefab.ex
M apps/voxel_region/lib/voxel_region/prefab/disk_codec.ex
A apps/voxel_region/lib/voxel_region/prefab/mechanism_codec.ex
M apps/voxel_region/lib/voxel_region/world.ex
M apps/voxel_region/lib/voxel_region/world/closure.ex
M apps/voxel_region/lib/voxel_region/world/definitions.ex
A apps/voxel_region/lib/voxel_region/world/mechanisms.ex
M apps/voxel_region/lib/voxel_region/world/prefabs.ex
M apps/voxel_region/lib/voxel_region/world/residency.ex
A apps/voxel_region/test/mechanism_auto_trim_test.exs
M apps/voxel_region/test/prefab_runtime_publish_test.exs
A apps/voxel_region/test/prefab_v5_test.exs
A apps/voxel_region/test/world_mechanisms_test.exs
A docs/10-active/magic/2026-12-13-world-mechanisms.md
```
