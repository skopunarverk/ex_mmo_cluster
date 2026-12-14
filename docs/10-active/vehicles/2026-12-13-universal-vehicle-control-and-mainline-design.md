# 从玩家装配到多人驾驶

2026-12-13 · M-V1 至 M-V2 主线接入切片 · `feat/airship-prototype`。本稿接续[本地网格方案 A](2026-12-12-local-grid-vehicle-design.md)，取代其第 6 节的接入顺序。当前可执行范围是 Linux 服务端的 [Vehicle 公共入口](../../../apps/voxel_region/lib/voxel_region/vehicle.ex)、只读 World 宏格快照和回环 HTTP probe/compatibility。Hello 65、Gate、生产 World、固定航线、客户端与发布目录保持原状。

## 决策依据与边界

|查证材料|适用条件、采用与舍弃|
|---|---|
|Keen 开源版 [MyShipController](https://github.com/KeenSoftwareHouse/SpaceEngineers/blob/master/Sources/Sandbox.Game/Game/Entities/Blocks/MyShipController.cs) 把工具栏与操控块共同初始化、保存|采用实体舵位拥有操作面。键位只作提示，不以用户键盘布局命名网络动作，不移植工具栏存档。|
|[Valkyrien Skies 2 坐标 API](https://github.com/ValkyrienSkies/Valkyrien-Skies-2/blob/1.20.1/main/common/src/main/kotlin/org/valkyrienskies/mod/api/ValkyrienSkies.kt) 提供船体到世界的变换|同一刚体上的乘员与控件在同一本地系判距，免受世界平移、转向影响。跨体或跳船由运动层合成世界位置与速度，禁止拿世界坐标对本地格判距。|
|[PX4 Control Allocation](https://docs.px4.io/main/en/concept/control_allocation) 将力矩、推力请求与几何相关的执行器分配分开|取稀疏映射与几何可控性判断。现有双支路只需差动符号，不引入自动驾驶、通用矩阵求逆或推力保证。|
|[PhysX 质量分布](https://nvidia-omniverse.github.io/PhysX/ovphysx/latest/simulation_setup/rigid_bodies.html#implicit-mass-from-density-and-volume) 与 [MuJoCo 计算模型](https://mujoco.readthedocs.io/en/stable/computation/index.html) 的质心参考系|按[主线玩家装配决策](../../../../ex_mmo_cluster/docs/10-active/magic/2026-12-13-player-assemblies.md)复用密度、体积、质心和完整惯量，不采用缺密度默认值或第二套刚体内核。|

四轴、交互半径、A4 与闸刀保持是本阶段给定的玩法约束。沿用已有局部网格、能量账、演示物性和差动模型，无新增原创物理定律。操控授权只改变设定，不能创造燃料、电流、灵炁、支撑或瞬时刹停。

## 三层契约

```mermaid
flowchart LR
  subgraph physical[一 实体与乘员]
    H[驾驶席 helm]
    D[甲板 direct_control]
  end
  subgraph compile[二 构造边界]
    G[Grid.compile 已接纳格和挂点] --> P[ControlProfile]
  end
  subgraph auth[三 每船串行裁决]
    R[ControlRouter] --> V[通道值和席位]
    R --> E[最近命令与拒绝]
  end
  H -->|四轴或席位动作| R
  D -->|指定控件及值| R
  P --> R
  S[Simulator 乘员模式与本地位置] --> R
  V --> I[ControlInput 投影]
  I --> F[Propulsion 和 Repulsor]
  F --> S
  L[旧 JSON 或展示脚本] -->|兼容输入| R
```

### 一、玩家如何操作

有舵格才有独占驾驶席，站位为 `helm_pos`，申请半径 2.5 m。前后推进 surge、偏航 yaw、升力或风门设定 heave、按住切断或制动请求 cut 是意图。玩家仍需点火、接通开关 41 或启用质量耦合。离席者可以在炉旁调风门，队友同时在另一舷拨闸。面板与开关使用船体 XYZ 米制坐标，+X 船头、+Y 向上、+Z 右舷，开关取整数格各轴加 0.5。直接操作半径 2.6 m，含边界。炉组取燃料格心均值，旋翼和质量耦合共用舵旁控制台。建议键重复时按所选控件区分，绝不把一个 F 解释为所有设备同时通电。

### 二、一次编译

`Grid.compile/1` 把已编译的静态几何交给 `ControlCompiler` 生成 `Spec.control_profile`。站记录 id、双语 label、kind、pos、interact_radius_m 和 axes。通道记录 id、双语 label、domain、type、min/max、default、pos、access、interact_radius_m、key_hint。布尔通道用 false/true 表示端点。分配行由 axis、target_channel、gain、mode 构成。硬件缺失就没有相应通道或分配，电池与聚灵石提供供能条件，本身不新增拨杆。当前只有一个 helm、各一把左右闸刀的身份，重复相同角色返回 `duplicate_control_role`，不平均舵位或覆盖开关坐标。

|硬件|通道与分配|权限|
|---|---|---|
|燃料格|burner_ignite F，heave → burner_open R/T|helm_or_direct|
|旋翼|rotor_power F，heave → rotor_collective R/T|helm_or_direct|
|排斥柱|repulsor_enable F，heave → repulsor_gain R/T，repulsor_q_scale N（−1 到 1，默认 1），repulsor_radius_m（4 到 45，默认 26），repulsor_damping B（默认开）|helm_or_direct|
|左右闸刀|port_switch G、starboard_switch H 独立发现|helm_or_direct|
|推进器|surge → throttle W/S（−0.5 到 1），两侧力臂异号才有 yaw → yaw_input A/D（−1 到 1）|helm_only|
|常备|cut → emergency_cut V，deck_surface_ice I|切断允许近身，甲板试验开关仅舵位|

其余开关默认关，开度 0 到 1 默认 0。双支路局部偏航按既有 `−r_z F_x` 约定，负 z 侧加、正 z 侧减，左右挂点反装时以分配增益翻转方向。限幅、供电、力矩只在原动力层求解。heave 是绝对设定，多组各收一行，不代替点火。例：在四柱浮舟甲板加一格煤炉，电池、聚灵石、左右开关和双推仍在，自动多出点火和风门，heave 同时给风门、耦合增益。未登记车型也可编译。M-V1 证明组合控制面，旧物理只按已有动力系统消费一对 burner_lit/open，不声称混合动力同时出力。旧 JSON 和脚本按原语义映射该对字段，允许历史 q 上限 1.6，通用写入严格限 1。

### 三、仲裁、租约与失效

```mermaid
stateDiagram-v2
  [*] --> 空席
  空席 --> 持有 : 近席申请成功或乘员进入驾驶态
  持有 --> 持有 : 持有人驾驶或乘员近身操作
  持有 --> 持有 : 他人抢席遭拒
  持有 --> 空席 : 释放或步行或跳船或失重离席或乘员移除
  空席 --> 空席 : 甲板操作或无权驾驶遭拒
```

- 每船 DemoServer 串行处理。只承认其自身乘员快照，未知或离船为 `not_onboard`。申请先识别席位，再查占用与距离。非本人不能释放或驾驶。每拍运动后同步，主动释放同步切回步行，接管同步进入驾驶。失重漂浮者不能握舵。HTTP 无持久会话，短连接关闭不等于玩家离线。正式接入后由会话 owner 在超时、断线及移交失效时移除乘员，路由同拍撤销租约。
- `helm_only` 只认持有人，`direct_only` 永远判距，`helm_or_direct` 允许持有人远控或同船近身。合法命令依次生效，同通道后到者覆盖。无效值、未知通道、距离超限、占席分别报告 `invalid_value`、`unknown_channel`、`out_of_range`、`station_occupied`。多轴整笔接受或拒绝。拒绝只更新审计，不改设定或切出展示。
- 松手发中位或 false。离席复位手握推进、偏航和瞬时切断。闸刀、点火、风门、升力设定、吸斥、半径、阻尼均保留。A4 逐角负势冻结额归 Repulsor，只有物理结算能改变，不因换人清账。cut 投影到旧 emergency_vent，保留各演示动力的既有效果，含履带车坡道演示，不保证每种设备都有制动器。
- 从 `GET /airship/spec` 读取 control_profile，从 `GET /airship/state` 读取 channel_values、station_locks、last_control_event，以及已有电流、推力、实际 q 与 attraction_reserve_j。POST /airship/control 接受 claim_station、release_station、helm_intent、set_channel。失败仍返回 200 与 ok=false、actor_id、action、reason 并记录告警。旧控制仅供本机兼容，actor_id 无鉴权，不作正式授权依据。
- 通用意图允许局部更新，未给轴保持原值。显式给出旧 JSON 半径时保留 10 米下限，通用输入和物理归一化支持 4 米。手动跳船消耗脉冲后维持 free_world，显式请求 piloting 才重新登船。展示脚本是整船兼容输入，步行期间也可逐拍操纵。通用命令成功后切到手动。

## 合流与门禁

遵循[主线运行时边界](../../../../ex_mmo_cluster/docs/00-current-truth/design/server/voxim-runtime.md)。下列阶段各自验收，禁止以本地桥代替生产接线。

1. **M-V1 控制契约与组装编译**。四蓝图和未登记混合体、非对置推进、租约交接、真实动力与 HTTP 回读通过。只覆盖当前功能格词汇和一席双支路。
2. **M-V2 世界与物性**。经 World 正式接纳的装配定义复用 World.Prefabs 对齐、放置树、支付和目录身份。definition_cells 的宏格代表点仅作边界，不计成微格体积。使用 VoxelMaterialCatalog 经主线物性入口提供的密度，以实际宏微体积和箱体积分、平行轴定理合成含惯性积的张量，装拆换材后一起重编译。未知密度、断连、空挂点拒绝。按权威 XYZ 页闭包取碰撞与外部质量，缺页等待加载，替换 substrate_at。按同一世界惯性系给 Magic.MassCoupling.sample/3 传入挂点、含角速度的速度、不重复质量微元和质心参考点。使用已抵消内力的 loads，配对反作用、热、势能、逐单元解除额只结算一次，由 World 提交能量与材料。门禁为解析盒、偏载、真实碰撞、断供和无自举，混合执行器分别结算。
3. **M-V3 权威实体与 QUIC**。另立协议决策并冻结黄金字节。Gate 绑定会话身份与 epoch，只解码和转发，WorldServer.Movement 路由。SceneServer.Movement 维护实体位姿、附着、碰撞历史、席位和 AOI，World 保有装配与能源提交。验证过期输入、断线超时、跨 Scene 交接、离船合速度、旧席失效、AOI 进出与复制。不得向玩家开放固定航线清障权限。
4. **M-V4 唯一生产根**。仅在 voxim_server 与 Voxim 正式入口联合接线，经 Ready、CLI 和真实双客户端验收。A 驾驶、B 步行拨闸、越权拒绝、A 离线后 B 接管，按同一实体、动作身份与版本核对两端遥测、画面、拒绝提示及能量账。回环桥不进入生产根。

## 测试矩阵与阶段日志

遵循 [Testing.md](../../../../Voxim/Docs/Testing.md)。2026-12-13 先冻结上述观测面。每例用 Grid 和 Simulator.new 新建独立样本，纯路由测试以局部乘员位置构造距离边界。用已知格心、通道集合与异号条件验证编译。以真实 Propulsion 电流及 Repulsor 负势验证开关与离席，拒绝用反例检查无部分写入。集成只起 ExUnit 监督的本地 TCP 临时端口，正常 HTTP 操作，按状态条件等待并限时关闭。无数据库、World、UE 或 QUIC。

在 WSL 使用任务指定工具链和缓存执行 `mix test apps/voxel_region/test/vehicle_airship_test.exs apps/voxel_region/test/vehicle_control_router_test.exs --no-start`，前者覆盖共享 ControlInput、乘员与展示兼容。命令、版本、原始输出及 JSON 见 `.demo/observe/universal-control-stage1/report.md`。

2026-12-13 M-V1 在 `4eeddba6` 基线上实跑。改前无 control_profile，接桥前 HTTP 缺少同一字段，重名控件反例原先错误通过编译。修正后 15 项原有测试与 8 项新测试全部通过，无编译警告。已覆盖反装转向、混装多行分配、接管后下一拍、近身开关与真实负势保持。

### M-V2 主线接入切片 · 2026-12-13

在合并基线 `f1bd63d6` 上先验证服务端纯运行时。依据同版 [Assembly](../../../apps/voxel_region/lib/voxel_region/assembly.ex) 的体积积分约定，装配直接继承质量、质心与惯量，局部演示格才按 1 m 箱体独立求矩。宏格承载功能，点载与微格只参与装配质量属性。按 [World.material_snapshot](../../../apps/voxel_region/lib/voxel_region/world.ex) 的格占用和序号取一次不可变快照，宏格按满格计，不推测细化槽或部分液位。参考 [中心差分](https://numpy.org/doc/stable/reference/generated/numpy.gradient.html)，以米制高程邻点投影到前、右轴，碰撞仍取本列顶面。沿用 [RigidMotion.point](../../../apps/voxel_region/lib/voxel_region/rigid_motion.ex) 的刚体挂点速度、[MassCoupling](../../../apps/voxel_region/lib/voxel_region/magic/mass_coupling.ex) 的世界系载荷、[FieldEnergy](../../../apps/voxel_region/lib/voxel_region/magic/field_energy.ex) 的势权重上界和原逐角毫焦账。静态地层承受反作用，本切片不写回世界。

验收由 `vehicle_world_bridge_test.exs` 逐例构造独立网格、真实预制件和 Damage 目录。仅快照用例启动受监督 World（空基底替身、隔离临时目录、公共编辑入口）。用 Vehicle 命令、步进与快照核对空挂点、重复控制、张量、缺密度、石阶坡向和接地、交接与驱动、石水悬高差、空谷下落、负势冻结与两笔毫焦等式。共享静态契约与耦合边界还需回归原两组载具、Assembly、CoupledAssembly 和 Magic.MassCoupling。WSL 命令与完整结果见 `.demo/observe/mv2-mainline-bridge/report.md`。

```mermaid
flowchart LR
  A[Assembly + 宏格角色] --> G[Grid + ControlCompiler]
  G --> V[Vehicle]
  C[多乘员命令] --> R[ControlRouter] --> V
  W[World.material_snapshot] --> B[WorldBridge]
  B -->|列顶与坡度| S[Simulator]
  B -->|球内质量| M[Magic.MassCoupling]
  M --> P[Repulsor 毫焦账]
  V --> S
  P --> S
  S -->|乘员同步| R
  S --> T[Vehicle.snapshot]
```

**标定与实跑。** 真实宏格满增益按 0.24 J/kg 请求，半径 10 m 的一米厚水层可托起内置浮舟。沿用主线配对阻尼，按 [Box2D 阻尼说明](https://box2d.org/documentation/md_simulation.html) 对固定步长下强阻尼的约束，将阻尼映射为每秒至多 0.12，且总加权阻尼系数不超过整船质量的每秒 6 倍（60 Hz 平动项单步至多 10%）。这些数值只标定本次载具。质量权重由主线单位强度势取得，同半径直接复用上拍末势与实际强度的比值。旧固定阻尼在四层石地第 30 拍将横向速度放大至 21.96 m/s，修正后为 0.15 m/s。解除担保按快照总质量与球包围盒最大质量的较小值预限强度，实际按各角解除额向上取整。大快照可能保守限幅。

M-V2 **服务端接入切片已完成**。WSL 指定六组 58 项通过，含新增 7 项、原载具 23 项，零编译警告。接管后履带车实际登阶，浮舟第 600 拍距石层 4.38 m、距水层 2.79 m，吸引过程逐拍毫焦差为零。当前碰撞取所在列顶，完整惯量随 Spec 提供，姿态仍沿用既有载具积分器。上方路线中的在线装配支付、动态页更新、混合执行器和 World 能源写回仍待接入。M-V3 的会话身份、跨 Scene 权威及 QUIC 复制、M-V4 的生产根与双客户端验收均未开展。

### M-V3 服务端会话、车辆与复制 · 2026-12-13

**实施前决策与验收范围（基线 2137cbfb）**。依据 [QUIC RFC 9000 §2.2](https://www.rfc-editor.org/rfc/rfc9000#section-2.2) 的流内有序字节语义，复用现有控制流长度帧，Enter、State、Leave 从同一 Scene 顺序发送。动作结果经 Gate 独立返回，客户端用 identity 与 request_id 关联，不能假设它先于复制。依据 [OTP GenServer](https://hexdocs.pm/elixir/GenServer.html) 与现有 Trade 的串行裁决，复用 WorldServer 已路由的 scene_ref 和完整 epoch，不增设车辆进程或第二个时钟。Scene 持有车辆与乘员索引，按公共 60 Hz 步进，动作即时复制，静默期每三拍复制。按现有三维 AOI 进入 30 m、退出 34 m，乘员始终看见本船。离场、停机、移交摘除统一撤销席位，物理账归原 Vehicle。离船速度复用 RigidMotion.point 的三轴刚体点速度。

|可靠控制流 kind|方向|Hello 66 新增契约|
|---|---|---|
|38 VehicleAction|上行|identity、请求号、船号、动作、目标、四个 f64 与存在位。操作者只取 Scene 成员 cid|
|39 VehicleActionResult|下行|identity、请求号、船号、动作、成功位与原因|
|40 VehicleEnter|下行|船号、蓝图、名称、类型、拍号、位姿速度、舵手、接地、最多 2048 格|
|41 VehicleState|下行|动态位姿、开关、转速、电流、势与冻结额、地层、最多 32 名乘员|
|42 VehicleLeave|下行|船号与 0 删除、1 转移、2 离开视野|

测试先用独立大端定值与非法帧冻结协议，再以受监督 Scene、Player 和现行碰撞核经 join、Ready、动作与 leave 验证两个真实角色的复制、抢席拒绝、断线接管、负势保持与跨 Scene 快照。时钟、身体存储与基底快照使用隔离夹具。Gate 以 QUIC 回调和串行 worker 验证身份与回执，替换套接字发送，核对 vehicle.action_result 的请求号、动作、船号与原因。通过 Scene.observe_vehicles/1 读回权威状态。共享 Wire 改动回归全套 contracts 与 Gate 会话分发，乘员改动回归三组载具测试。WSL 命令、完整输出及 UE 字节表见 .demo/observe/mv3-server-quic/report.md。M-V4 仍需版本匹配的真实双客户端与生产根验收。

**M-V3 服务端切片已完成。** 实现在 [Session 值](../../../apps/mmo_contracts/lib/mmo_contracts/session/types.ex)、[Codec](../../../apps/mmo_contracts/lib/mmo_contracts/session/codec.ex)、[Vehicles](../../../apps/scene_server/lib/scene_server/vehicles.ex) 和 [Scene](../../../apps/scene_server/lib/scene_server/movement/scene.ex)。观察日志实际事件名为 `quic_vehicle.action_result`。车辆从编号 1 起分配，角色 ID 不上行动作帧，船内使用 `cid:<十进制>`。真人登船先检查 12 m 三维距离。青岚艇第二人落在中央通道左缘，沿用真实交互半径。Player 对同拍甲板位姿照常推进输入序号和碰撞版本，离船首拍接收刚体点速度。逐人的转区摘除释放租约，整船导出则同时移出乘员、席位和能量账。导入保留编号，拒绝船号或乘员冲突。

```mermaid
sequenceDiagram
  participant U as 已鉴权连接
  participant G as Gate 串行 worker
  participant S as Movement.Scene
  participant V as Vehicles / Vehicle
  participant P as Player
  U->>G: 38，匹配 identity 且未移交
  G->>S: vehicle_action，已路由 scene_ref
  S->>V: 以成员 cid 与权威位置裁决
  V-->>S: 新运行态或拒绝审计
  S-->>U: 40 / 41 / 42 按观察者复制
  S-->>G: 船号或拒绝原因
  G-->>U: 39，按 request_id 对应
  S->>V: 公共时间线每拍推进
  S->>P: 同拍乘员位姿先于 timeline
  P-->>S: 权威观察与 Ready 状态
```

WSL 最终三次命令均退出 0，无警告。contracts 314 项（含原 G0/M1）、载具 30 项、Scene 载具 6 项、Gate 43 项、Scene 对话夹具与 AOI / Player / 几何恢复回归 31 项，共 424 项。Gate 使用真实编解码、worker 和 Scene，替换网络发送，核对请求 7、船 1、角色 10 的结构化回执。数据库用 WSL 临时 PostgreSQL，测试结束已关闭。早期失败和完整最终日志保留在上述观察目录。

**验收边界。** M-V3 是服务端接口与集成测试。场景未传入 world_bridge 时按出生点高度使用现有地表模型，未做在线地形更新或 World 能量写回。整船 API 尚需上层协调目标成员到达、导入冲突回撤和自动跨区，不提供跨进程分布式事务。真实 QUIC 登录、UE 5.8 编解码及双方画面、甲板自由行走输入、线上容量与权限策略、生产根双端接管仍需后续联合验证。未修改客户端，旧 Hello 65 客户端会被拒绝。
