# 玩家装配体、材料与质量耦合

2026-12-13。分类为服务端通用计算与隔离试验。主线基线 `3baba745`。保持 Galaxia 的服务端固定航线、既有目录字节、线上协议和分发入口。本轮从已提交的质量耦合、竖直导轨计算继续，验证玩家自己选择材料、布置承载与供能后得到的运动。

## 数据流与归属

```mermaid
flowchart LR
    A[已编译预制件] --> B[体积与质量分布]
    C[已接纳物性目录] --> B
    D[玩家的术式与挂点] --> E[载体连接与能源交接]
    B --> E
    E --> F[质量耦合采样]
    F --> G[合力和关于质心的力矩]
    G --> H[姿态与运动]
    H --> I[只读呈现与复验]
```

- 预制件提供宏格、微格和材质，物性目录提供密度。编译时检查正密度、几何有效性与实体连接。未知密度显式报错，重建或换材须重新求质量特性。载体质量与法术自身的惯性质量、向外的吸斥强度各自独立。
- 参考 [PhysX 刚体质量属性](https://nvidia-omniverse.github.io/PhysX/ovphysx/latest/simulation_setup/rigid_bodies.html) 由形状和密度算质量、质心和惯量。轴对齐实心体素可按箱体解析积分并用平行轴定理合成，保留惯性积。世界坐标 Y 向上，长度米、时间秒、惯量 kg·m²。优先复用主线 Prefab 的几何与 Damage 的目录，避免重写协议与物性表。
- 质量耦合沿用 [世界书 v3](../../../../TheWorldBook/docs/worldbuilding/decisions/2026-12-13-magic-antigravity-v3.md)，服务端 `Magic.MassCoupling` 拥有成对作用。载荷取实际安装位置与外部质量。实际供能与支撑分开，按局部余量处理断供。外部作用需要对应的反作用，坐标只作参照。
- 运动与刚体质心系计算参考 [MuJoCo 计算模型](https://mujoco.readthedocs.io/en/stable/computation/index.html)。仅在接触、能量、约束和代表性输入各自得到验证后才能说明适用范围。飞空艇的独立工作区另有未提交试验，保留其所有者和入口。
- 实验术式与现有正式目录隔离。保留编号 26 的惯性语义，正式玩家命令只传设计意图，设备能力、实际材料、费用、响应和飞行真值由服务端导出。Galaxia 的运营清障权限不授予玩家。

## 验证矩阵

| 层 | 独立判据 | 失败反例 |
|---|---|---|
| 几何和材料 | 手算盒、偏心组合、宏微体积、对称张量、真实发布目录与预制件 | 缺密度、断连、重复质量 |
| 装配和功率 | 实际挂点、付费启动、有限输入与储备、切断和重新建立 | 空挂点、余额不足、额定过载、重复入账 |
| 运动 | 木石替换、对称与偏载、扰动、撤场、着陆及反作用 | 自举、越界、非有限结果、无能源继续施力 |
| 完整交互 | 玩家亲自组合输入，服务端权威验证，可复跑并观察结果 | 越权、混用测试与生产状态、影响原有调度 |

遵守两仓测试约定。通过正式 Mix 构建图运行最小 ExUnit 红绿测试，命令、证据和当前限制随进度补入。涉及实际连接时另定连接数、时长、停止条件、端点趋势和清理方案。未验证部分保持待验。

## 进展

- 2026-12-13 已复核前两阶段 51 项，开始材料与实体装配。
- 2026-12-13 计算与独立工作台收口。材料和六自由度刚体为 `2daf14bf`，试验 IR、场能与带载计算为 `3c3d2a09`。两仓独立测试入口通过，正式地图、协议与线上目录沿用既有路径。工作台仅计算新的独立试件，不写入玩家在线库存或地形。

## 具体边界

1. `Assembly.build/2` 读正式预制件编译结果，按实心宏格和微格的体积、密度加权。混合尺度只沿有面积的邻面检查连通。面线附件缺少统一实体截面约定，明确拒绝。连通性与接头材料强度分开，后者仍未建模。附加点载荷参与重心、惯量与场采样，不能作为挂点。
2. `RigidMotion` 用体坐标角动量的隐式中点与 Cayley 更新姿态，世界力矩在自由转动前后各给一半冲量。参考 [Austin 等的刚体积分](https://www.sciencedirect.com/science/article/abs/pii/S0021999183711289) 与 [van Zon 等的转动分裂](https://arxiv.org/pdf/cond-mat/0612404#page=2)。`CoupledAssembly` 预测半步位姿后重采样，外力与力矩在单步内近似固定。数值积分只供短时试验，保留能量残差。无外矩与变载荷分别验证。
3. `CouplingProgram` 读取并核对已发布目录 `596cab4c…`，只在内存派生符号 65、66。试验 IR 独立表达吸斥、阻尼和有限半径，旧 26 仍为预留。使用真实 Program、Cost、Structure 进行表面锚与能量装载校验。价格沿用有限参数的试验标定，站点取 3 m、293.15 K。正式目录无法解码试验指令。
4. 每挂点只建一份驱动。先按实际可用毫焦余额全额支付构建报价，再由驱动运转余额承担建场，不对施法者重复扣款。固定质量集合下按 |q|Σm 约束可达势差，并对吸引预留解除额度。各自维护、各自终止，运动前按现有热拍给付，拒收部分按原契约留在源侧耗散。计入载体内势和外势，内部成对作用不参与整船净推力。末态判退及有限时运动不代表长期稳定。
5. 工作台采用已发布的物性表 `d895178a…`，局部为 16×16×16 个米格，每格至多一个挂点，总上限按目录。输入为木材、石材、云杉、白桦、挂点参数及可选乘员顶面。每个挂点装载 300 kJ，建场和实际接纳另受吞吐约束。初始预算为该目录的施法者容量。每拍每挂点尝试推送 500 W，最多 24 拍，每拍 50 个机械子步。试验台在 X、Z 格号都为偶数的位置放置一个石材立方米的等效点质量，Y = −0.8 m。与地面首次接触取旋转后各格最低点，并在最后一步内二分。零时触地仅收建构费用。限于固定支点和有限时间，任意地图、局部破坏、连续环境供能、跨端实时控制均未由此证明。
6. 服务端文件处理器只打开独占的新运行目录，最长 600 s、1,200 份请求。UE 写请求，WSL 服务端校验、编译、结算并原子回复，双方按修订号配对。启动和退出详见 [Voxim 工作台](../../../../Voxim/Docs/Gameplay/IslandWorkshop.md)。禁止把实验文件通道用作线上账号或世界真值。

## 验证结果

在 Linux 的 `ex_mmo_cluster` 根目录复跑，环境取仓库 `.tool-versions`。本次本地证据位于 `.demo/observe/floating-workflow-20261213-0431/` 的 13 至 16 号日志。

```sh
(cd apps/voxel_region && mix test --no-start test/vertical_motion_test.exs test/magic_mass_coupling_trial_test.exs test/magic_mass_coupling_test.exs test/magic_momentum_test.exs test/magic_structure_test.exs test/workshop_design_test.exs test/workshop_exchange_test.exs test/workshop_flight_test.exs test/magic_coupling_program_test.exs test/magic_field_energy_test.exs test/coupled_assembly_test.exs test/assembly_test.exs test/rigid_motion_test.exs test/magic_ir_test.exs test/magic_signature_test.exs test/magic_cost_test.exs test/floating_island_f2_f3_test.exs test/floating_island_f4_f6_test.exs --seed 0 --trace)
(cd apps/mmo_contracts && mix test --no-start test/mmo_contracts/floating_island_test.exs test/mmo_contracts/floating_island_wire_test.exs --seed 0 --trace)
(cd apps/world_server && mix test --no-start test/world_server/floating_island_test.exs test/world_server/floating_island_phase_ab_test.exs --seed 0 --trace)
(cd apps/scene_server && mix test --no-start test/movement/workshop_support_test.exs test/movement/kinematic_structure_test.exs --seed 0 --trace)
```

- 四组依次为 148、15、7、7，共 177 项通过。包括固定航线调度、清障失败停留原泊位、程序拒绝、负势留存、账目、材料与惯量、偏载、关断、着陆及真实角色运动内核。
- 共享角色运动内核检验取无旋转盒体。木台上升 300 步连续支撑角色，撤场后 14 步触地，移除平台后角色落到下方地面。水平样本中角色和平台同移约 0.754 m。工作台的 75 kg 载荷是预先参与配平的质点，M1 角色是独立配置的 74.4 kg 接触验证，功回执不反馈给预先计算的轨迹。
- UE 构建后的实测 `workshop_72d285bf787940` 从空白逐格搭台。六次修订包括空载、载人、断连、换石、云杉小岛和撤场，服务端均完成对应裁决。24,775 kg 试件静持终点较起点高 0.226942 m，5 s 撤场试件在 5.216 s 触地。没有把这一测试环境的泊位、质量或能力写回世界书。
