---
status: active
subsystem: vehicles
created: 2026-12-12
owner: ex_mmo_cluster + Voxim
---

# 本地网格载具（飞空艇 / 魔导飞行器 / 陆地载具）正交架构设计与首款飞空艇原型

> **分类**：全局系统功能架构草案 + 方案 A 隔离原型（`feat/airship-prototype` 分支 / 独立 worktree，不改动 Hello 65 线协议）。
> **测试规范**：严格遵守 [`Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md) 与 `AGENTS.md` §2.1–2.2、§3.1。

---

## 1. 目标与核心原则

支持完全由本仓实时涌现数据（燃烧、热力学、直流电路、天气风场、灵炁场）驱动的自供电/自供能交通工具与飞行器（飞空艇、魔法能源推进飞行器、自驱陆地载具），同时保证：

1. **独立本地静态网格（Local Subgrid）**：载具拥有自己的轴对齐整数格网 `(lx, ly, lz)`（`1 m` 宏格与现有材料目录），内部热、燃、电路、魔法结构与损坏结算全部在静止本地坐标系执行，**绝不搬运主世界体素**。
2. **连续空间位姿（Continuous Transform）**：载具在主世界拥有 60 Hz 连续位置与有界立体姿态（`XYZ + Yaw` 自由，`Pitch / Roll` 由真实推力、转向向心力、阵风与重心偏移驱动并带回复力矩及 `±25°` 硬上限），客户端仅更新根组件 Transform，画面完全连续且无体素跳格。
3. **2 Hz 涌现动力 ↔ 60 Hz 连续运动正交解耦**：
   - 涌现层以与主世界一致的 `500 ms`（2 Hz）拍推进，复用现有 `VoxelRegion.Combustion`、`VoxelRegion.DCNetwork`、`VoxelRegion.Weather`，每拍发布不可变 `PowerEnvelope`；
   - 运动层以 `60 Hz` 消费驾驶员 `ControlInput` 与最新 `PowerEnvelope`，积分连续位姿并回传本窗口实际做功 `work_done_mj`，由涌现层完成整数 `mJ` 能量闭账。

---

## 2. 业界依据与原创决策报备（`AGENTS.md` §2.2「证据优先决策」）

| 依据来源 | 核心机制 | 本项目对应与取舍 |
|---|---|---|
| **Valkyrien Skies**（Shipyard Local Frame） | 将可移动体素隔离在静止局部坐标系，外部只做局部↔世界变换。 | **采纳**本地静止网格 + 连续 Transform；**舍弃**自由 360° 倒扣刚体，采用 4-DOF + 有界 Pitch/Roll 保证甲板可站立与操控稳定。 |
| **Space Engineers / VRage Multi-Grid** | 每艘船为独立网格实体，变更时重算总质量/质心/惯量，渲染只提交整体偏移。 | **采纳**信任边界一次编译（`Vehicle.Grid.compile/1`），运行时仅在本地格受损/编辑时重算。 |
| **热力学集总参数模型（Incropera & DeWitt, *Fundamentals of Heat and Mass Transfer*）** | 将密闭气体腔近似为单一集总热容节点，由热源输入与对流散热决定平均温度 $T_{\text{bag}}$。 | **采纳**用于飞空艇气囊温度与阿基米德热浮力计算，避免引入昂贵的 3D 气体网格/CFD。 |
| **Physics Substepping / Double-Buffered Force Envelope** | 高频运动积分消费低频物理子系统产出的不可变外力包。 | **采纳**为 2 Hz 涌现动力与 60 Hz 连续运动之间的唯一稳定契约。 |

**原创决策（已于 2026-12-12 向用户报备）**：
- 将本仓 2 Hz 标量涌现系统（燃烧、直流网络、气候风场）通过不可变 `PowerEnvelope` + 500 ms 整数 `mJ` 做功回写闭账耦合至 60 Hz 4-DOF 有界姿态运动体；
- 为使体素尺度气囊（~200 m³）在合理木石结构重量下具备可玩升力，引入显式标定常数「灵热浮囊有效介质倍率 `K_buoy`」（类比 `VoxelRegion.Electromagnetism` 的 `L'_eff` 与 `material-parameters.md` 的游戏有效物性）。

---

## 3. 四层正交模块划分

```mermaid
flowchart LR
  C["MmoContracts.Vehicle<br/>Spec / PowerEnvelope / ControlInput / State"]
  G["VoxelRegion.Vehicle.Grid<br/>本地体素网格构造与一次编译"]
  P["VoxelRegion.Vehicle.Propulsion<br/>2 Hz 纯涌现物理（Combustion + DCNetwork + Weather + mJ 闭账）"]
  S["VoxelRegion.Vehicle.Simulator<br/>60 Hz 连续 4-DOF+Pitch/Roll 积分与碰撞代理"]
  D["VoxelRegion.Vehicle.DemoServer<br/>方案 A 本地只读/操控 HTTP 桥（零侵入 Hello 65）"]
  UE["Voxim AVoxelAirshipDemoActor<br/>独立本地体素 Mesh 渲染 + 实时连续姿态 + HUD"]

  G --> C
  P --> C
  S --> C
  D --> G
  D --> P
  D --> S
  D <-->|JSON / HTTP 127.0.0.1:18190| UE
```

### 不变量
1. **单向数据流**：`Grid` 只在构造/编辑时编译不可变 `Spec`；`Propulsion` 只产出 `PowerEnvelope`；`Simulator` 不修改燃料/电路拓扑，只按 `PowerEnvelope` 积分并回传 `work_done_mj`。
2. **整数 mJ 守恒**：每 500 ms 涌现拍严格满足：
   - 燃烧热账：`fuel_spent_mj == bag_heat_gain_mj + cooling_loss_mj + furnace_loss_mj`（含精确舍入项单列）；
   - 电气动力账：`battery_spent_mj == propulsion_work_mj + electrical_loss_mj`。
3. **显式零电流门禁**：车载 `开关 41` 断开或油门为 0 时，`DCNetwork.solve/1` 经 Tarjan 桥剪枝返回严格 `0.0 A`，推进力严格 `0.0 N`。

---

## 4. 首发样机：「青岚试验飞空艇」（`qinglan_airship_v1`）

使用 `voxim_materials.json` 既有真实材料构建本地网格（`+X` 船头、`+Y` 向上、`+Z` 右舷）：
- **木质吊舱**：`timber_boards (49)` 船底甲板、`natural_oiled_wood (85)` 龙骨、`red_lacquer_wood (76)` 雕栏船舷、`gilded_stone (51)` 船艏饰、`glass (44)` 驾驶窗、`glowstone (23)` 左右航行灯；
- **煤炉与浮力源**：`stone (11)` 炉膛包裹 `coal_ore (15)`（`800 MJ`、`400 kW`），向顶部由 `lined_canopy_cloth (75)` + `silk_gauze (74)` 围合的空心气囊（内部封闭空腔由 3D 泛洪编译算出精确容积 `V_bag`）供热；
- **直流电驱链路**：6 格串联 `energy_stone (42)`（`6 × 24 V = 144 V`，`6 × 10 MJ = 60 MJ`，内阻 `0.30 Ω`）→ `switch (41)` → `copper (24)` 铜母线 → 船尾推进器负载，经 `VoxelRegion.DCNetwork.solve/1` 实时求解电流与功率。

---

## 5. 测试与验收计划（遵守 `Voxim/Docs/Testing.md`）

1. **算法与契约测试（2.1）**：`apps/voxel_region/test/vehicle_airship_test.exs`
   - 本地网格编译：验证总质量、质心、封闭气囊空腔体积与派生碰撞代理球；
   - 直流电路与开关：验证开关断开严格 `0 A / 0 N`，闭合按 `DCNetwork` 求解电流并扣减蓄能石余额；
   - 整数 `mJ` 能量闭账：燃烧热账与电气动力账逐拍闭合；
   - 完整飞行周期：冷态停地 → 点火升温离地 → 合闸加速转向（验证 `pitch != 0`、`roll != 0`、`yaw` 连续变化与风偏）→ 熄火散热平稳降落。
2. **真实客户端原型展示（方案 A）**：
   - WSL Linux 启动 `VoxelRegion.Vehicle.DemoServer`（真实 2 Hz 涌现 + 60 Hz 连续积分）；
   - Windows 启动 UE5.8 `Voxim-airship` 加载 `AVoxelAirshipDemoActor`，实机渲染本地体素网格飞空艇的连续起飞、爬升、压坡度转向、炉火明暗、螺旋桨转速与实时遥测 HUD，并采集静态 PNG 截图与动态 GIF 验证画面。

---

## 6. 后续正式联机切片路线（方案 A 验收后）

- **V1**：升级线协议（Hello 66）下发 `VehicleSpecRef` / `VehicleTransform`；
- **V2**：接入 `SceneServer.Movement` 60 Hz 权威与 `CollisionStream` 代理球扫掠；
- **V3**：玩家甲板本地坐标附着 + 跨 Scene 原子移交；
- **V4**：接入目录 v6 `SignalDef` / `KnobDef` 魔法飞控与陆地载具虚拟悬架。

## 7. 2026-12-13 方案 A 四旋翼与质量排斥浮舟

- 范围只含本地载具演示桥。目录第二项改为星穹涵道四旋翼艇，旧标识仍可查询，第四项为灵穹质量排斥浮舟。Hello 65、World、Gate 与 UE 不在本次服务端验证内。
- [Caltech, Veismann 2022 第 2 章](https://thesis.library.caltech.edu/14485/4/Veismann_Marcel_2022.pdf#page=21) 的理想悬停致动盘满足 `P=T^(3/2)/sqrt(2ρA)`。四个同载、不交叠涵道共享第三支路，按舱内径求总面积，电功率乘 0.78 得轴功率。仿真沿用任务给定密度和地效曲线，不模拟尾流干涉。普通电池串内阻 0.6 Ω 时即使忽略线路损耗，288 V 最多输出 34.56 kW，无法托起本艇。故旋翼艇采用低内阻高倍率电池和并联铜线，保留 12 格串联电压、容量与真实网络损耗。
- 世界书决策 `WB-PROP-antigravity-v3` A1–A5、D1，卷一第一章 mass-coupling 与第四章 mass-support、maintenance-cost 提供缓变边界。每角在平厚半空间上取样。对势能括号求导为 `-1+3u²-3u⁴+u⁶=-(1-u²)³`，再乘 `1/L` 即得负托力。水上单元若高 6.7 m，则同强度岩层高度由密度比的立方根确定为约 15 m。四根角柱的单元中心高 3.5 m，故船底分别约 3.2 和 11.5 m。边缘插值为演示取样，外部地层视作固定，范围外作用为零。本切片不声称验证传播瞬态、真实地形积分或世界书未定的容量和损耗实值。
- Simulator 在 60 Hz 采样角点位姿，质量耦合模块拥有势能、参数功、就地额度与维持账。位移改变势能单独记机械交换，阻尼热只记一次。背景按已发布魔法目录与 AnimaField 闭式回补。侧推只经 DCNetwork。控制台和 UE 同用 /airship/spec、/airship/state 与 /airship/control。
- 用 WSL Linux 在本分支运行 `MIX_ENV=test MIX_BUILD_ROOT=/home/dyz/.cache/airship_build MIX_DEPS_PATH=/mnt/d/hemifuture/ex_mmo_cluster/deps mix test apps/voxel_region/test/vehicle_airship_test.exs --no-start`。各例独立从 Grid 和 Simulator.new 建船。用解析解、差分、跨区轨迹、急坠乘员状态、稀缺供能与毫焦账检验上述契约，桥接测试独占临时 TCP 端口。证据为 ExUnit 输出，客户端视觉另验。

### 电艇标定与接口

热机仍以 2 Hz 刷新。两款电艇随 60 Hz 固定运动拍求解电流，按下 [V] 当拍切除桨盘升力或浮舟吸斥和阻尼，每拍电量以实际步长结算。电艇采用每格 1 mΩ 内阻与 4 mΩ 总铜线电阻。旋翼艇满开等效负载 0.155 Ω，电导按目标转速开度的三次方缩放。四个直径 3 m 的涵道合计 9π m²。沿用上引轴向动量关系，在固定轴功率下对悬停点线性化，来流阻力系数取 `T/(3v_i) = sqrt(2ρAT)/3`，停桨时为零。该项归空气阻力，不改变静推力公式。

浮舟 110 格，空载 1,068.5 kg，两人登船后 1,213.5 kg。每角 `q = 0.00517 × burner_open × repulsor_q_scale`，`b = 0.52` 或零。有限范围内采用任务给定的竖向阻尼近似，四角高度与速度独立取样，俯仰、横滚来自相对载重质心的力矩。演示用维持预算按请求强度的绝对倍率每倍 2.4 kW、开启阻尼 0.6 kW 和工作期间每秒 0.3% 在场势能绝对值计。聚灵石 μ=500，按目录背景每格静息 1 MJ。参数释放的能量就地耗散，未设回充通路。调参前用岩层零高度峰值预核可负担强度，负势每角向上取整至 mJ 冻结解除额度。总余额包含冻结额。毫焦账遵循以下等式。

- 初始量 + 背景回补 = 当前量 + 维持费 + 带符号参数功 + 调参释放损耗。
- 带符号参数功 = 当前势能 + 累积位移功。地层切换造成的势能变化也在位移项内。阻尼热来自机械能，不再扣灵炁。

| 演示 HTTP | 新增字段 |
|---|---|
| GET /airship/spec | `rotors`、`repulsor_units` 以 `{id,pos:[x,y,z]}` 输出本地米制格心，另有 `rotor_swept_area_m2`、`anima_cell_count` |
| POST /airship/control 与 GET /airship/state | `repulsor_q_scale`、`repulsor_radius_m`、`repulsor_damping_on` 为控制设定值 |
| GET /airship/state | `air_density_kg_m3`、`ground_effect_factor`、`rotor_swept_area_m2`、`repulsor_q`（有效值）、`substrate_kind`、`substrate_density_kg_m3`、`repulsor_potential_j`、`attraction_reserve_j`、`damping_heat_w`、`anima_remaining_mj_total`、`anima_capacity_mj_total`、`anima_maintenance_kw` |
| GET /airship/state 内 ledger_mj | `anima_recovered_mj`、`anima_maintenance_mj`、`repulsor_parameter_work_mj`、`repulsor_motion_work_mj`、`repulsor_release_loss_mj`、`damping_heat_mj` |

演示时 POST `{"action":"select_vehicle","vehicle_id":"mass_repulsor_barge_v1"}` 或选择 `quad_rotor_skiff_v1`。浮舟按 36 秒循环，地层标签按 X 分区，密度与地面高度在边界两侧各 2.5 m 平滑插值。峡谷内 `altitude_agl_m` 相对局部谷底，观察下沉应看世界坐标 `pos[1]`。航迹用驾驶输入控制，侧风仍能引起漂移。
