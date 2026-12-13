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

## 2. 业界依据与原创决策报备（`AGENTS.md` §2.2 #8）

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
