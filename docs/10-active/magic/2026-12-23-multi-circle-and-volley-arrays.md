# 多阵魔法阵语义与发射阵列三元正交 · 双仓设计决策稿

> **分类**：跨仓库全局系统设计决策稿（`ex_mmo_cluster` + 同级 `../Voxim`）。
> **状态**：**设计已定、经独立源码级审查收口，正在分切片全量落地（2026-12-23）**。
> **遵循原则**：`AGENTS.md`（极简哲学、正交、SSOT、显式失败、自然数据流、西幻精密奥术天体仪几何风格）、`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`、`../Voxim/Docs/Testing.md`。
> **关联文档**：
> - 客户端魔法阵规范：[`../Voxim/Docs/Magic/SpellCircle-Design.md`](../../../../Voxim/Docs/Magic/SpellCircle-Design.md)
> - 有界连施基础：[`2026-12-13-bounded-volley.md`](2026-12-13-bounded-volley.md)
> - 显式单包 InfoWave：[`2026-12-23-infowave-single-packet-design.md`](2026-12-23-infowave-single-packet-design.md)

---

## 1. 目标与核心正交边界

现有单阵六维（外圈 `Rim`、阵眼 `Core`、对称阶 `SymmetryN`、色谱 `Aspect`/`SpectralShift`/`EnergyDensity`、ARCANUM 电路、走笔 `Calligraphy`）已完整编码**“法术是什么（What）”**。
本次扩展建立第七维**「空间阵群拓扑（Formation）」**与**「发射阵列三元正交」**，唯一正交职责是编码**“法术在三维世界中的空间通道、热力学因果、连施空间分布或协作拓扑（How in 3D Space & Causality）”**：

1. **一物理事实 ↔ 一阵层角色**：每个额外出现的阵环都必须直接来自公开 IR v2 程序或服务端权威状态，零预设特判、本人与旁观者完全同源一致。
2. **克制留白，不透支天花板**：日常小法术（约 26/45 现有预设）坚定保持纯净单阵（Tier A0）；单人战术多阵严格封顶为正交 4 类原型（Tier A1–A4）；5 层以上天穹渐扩星塔与多点测地供能网严格留给未来多人协作 / 外部蓄能阵列 / 超 `5 MJ` 魔法（Tier B）。
3. **零协议破坏、零既有存档破坏**：不修改现有 `anchor.volley (65)` 的参数槽、不修改 G0 31 份冻结样本、不修改 `PropertyBatch` 二进制帧布局（复用 `PropertyBatch.volleys` 与 `casts` 现有字段承载三元连施）。

---

## 2. 服务端扩展：发射阵列三元正交（零破坏目录 v7 增量）

保留既有 `anchor.volley (65)` 逐字节不变，追加两个同构形成锚符号，恰好按三维发射空间切分为**面 / 束 / 点**三元正交：

| 符号 ID（下标） | 几何模式 | 空间拓扑与战术职责 | 参数槽（字节序） | 目标与约束 |
|---|---|---|---|---|
| `anchor.volley` (`65`, 已有) | `SkyDisc`（面） | 目标上方**水平圆盘** → 向下覆盖**一片面**（`fire_rain`、`sky_lightning`） | `count(1..16)`, `interval_cs(25..500)`, `height_mm(500..6000)`, `radius_mm(0..2000)` | 瞄准方块；全圆盘 ≤ `local_domain_m (6 m)`；投射方向 `{0, -1, 0}` |
| `anchor.halo` (`69`, 新增) | `BackHalo`（束） | 施法者背后 `1.05 m` **竖直共面平铺**（双圈中空拱弧）→ 向前倾泻**一束排炮/追踪弹幕** | `count(2..16)`, `interval_cs(15..500)`, `radius_mm(1000..2400)` | 无需瞄准方块（带 `move.track` 时锁角色，否则沿准星）；`requires_all: ["motion:throw"]`；`numeric_checks: ["domain"]`；投射方向为锁定 `request.direction`；每发起点到眼点须无墙遮挡 |
| `anchor.sphere` (`70`, 新增) | `TargetSphere`（点） | 目标四周**上半球壳测地分布** → 全部法线**指向球心围杀一点**，天生破单面护盾 `contact_shield` | `count(2..16)`, `interval_cs(15..500)`, `height_mm(500..2500)`, `radius_mm(1000..2500)` | 瞄准方块；`requires_all: ["motion:throw"]`；`excludes: ["motion:track"]`（消除角色/体素目标冲突）；`numeric_checks: ["domain"]`（`dist(eye, center) + radius ≤ 6 m`）；每发方向精确指向球心 `normalize(center - origin_i)` |

### 2.1 双端确定性几何分布公式（SSOT，服务端投放与客户端阵面共式）

- **`BackHalo`（`anchor.halo`）双圈共面分布**：
  - 阵面中心：`center = chest + (-horiz_fwd) * 1.05 + up * 0.28`（Y-up canonical 下 `up = {0, 1, 0}`，`chest = {ex, ey - 0.12, ez}` 近似胸背高；由服务端 `Volley.lock_halo` 冻结写入 `effect.center` 并随 `volleys.sky` 广播）。
  - 竖直平面基向量：`forward = normalize(aim_dir)`、`right = normalize(cross(forward, up))`（若平行则取 `{1,0,0}`）、`plane_up = normalize(cross(right, forward))`。
  - 第 `i ∈ [0 .. count-1]` 个发射口：内圈容纳 `inner = min(count, 6)` 个，外圈容纳 `outer = count - inner` 个；
    - 内圈（`i < inner`）：半径 `r_y = radius * 0.58`, `r_z = radius * 0.54`，角度 `deg` 均匀分布于 `[-112°, +112°]`（`inner == 1` 取 `0°`）；
    - 外圈（`i >= inner`）：半径 `r_y = radius * 1.00`, `r_z = radius * 0.86`，角度 `deg` 均匀分布于 `[-102°, +102°]`；
    - 坐标：`origin_i = center + right * (sin(a) * r_y) + plane_up * (cos(a) * r_z)`。
    - 全数严格落于施法者背后竖直平面、避开人物躯干中空走廊且高于地面，最远距离 `≤ 2.65 m ≪ 6 m`。
- **`TargetSphere`（`anchor.sphere`）上半球测地分布**：
  - 球心：`center = {tx + 0.5, ty + 1.0 + height_mm / 1000, tz + 0.5}`。
  - 第 `i ∈ [0 .. count-1]` 个球壳发射口（Fibonacci 上半球黄金螺旋，仰角严格 `∈ [18°, 84°]` 保证高于地面）：
    - `t = (i + 0.5) / count`
    - `sin_el = 0.309 + (0.994 - 0.309) * (1.0 - t)`（从顶极 84° 螺旋展开至低纬 18°）
    - `cos_el = sqrt(max(0.0, 1.0 - sin_el^2))`
    - `az = π * (3 - √5) * i`
    - `dir_out = {cos_el * cos(az), sin_el, cos_el * sin(az)}`
    - `origin_i = center + dir_out * radius`，投射方向 `direction_i = -dir_out`（严格指向球心！）。
- **`PropertyBatch.volleys` 零改线协议复用**：
  - `SkyDisc` (`anchor.volley`)：`target` = 目标地面顶心，`sky` = 高空盘心，`radius_m` = 散布半径。
  - `BackHalo` (`anchor.halo`)：`target` = 锁定瞄准参考点（`center + aim * 6.0`），`sky` = 背后竖直阵面中心，`radius_m` = 翼展半径。
  - `TargetSphere` (`anchor.sphere`)：`target` = 目标地面顶心，`sky` = 球心，`radius_m` = 球壳半径。
- **新增精选目录预设（原有 45 个预设逐字节零改动）**：
  - `halo_barrage`（「星穹排炮」）：`anchor.halo(count=8, interval_cs=35, radius_mm=2100)` + `form.semblance(sphere, r=120mm, massless)` + `cpl.thermal(1300K)` + `cpl.glow(600W)` + `energy.load(45kJ)` + `act.throw(20m/s)` + `cond.contact → resp.release`。
  - `sphere_convergence`（「天罗地网」）：`anchor.sphere(count=8, interval_cs=22, height_mm=1200, radius_mm=2000)` + `form.semblance(sphere, r=120mm, massless)` + `cpl.thermal(1400K)` + `cpl.glow(800W)` + `energy.load(50kJ)` + `act.throw(14m/s)` + `cond.contact → resp.release`。

---

## 3. 客户端多阵体系（Slice 0 – Slice 3）

### 3.1 Slice 0：真相源纠偏（纯逻辑，零渲染依赖）
在 `EvaluateSpellCircleSpec`（`VoxelSpellCircle.cpp`）对齐服务端 `Cost` 与 `Electromagnetism` 真值：
1. `energy.draw` / `energy.gather` 的吸取目标量不计入 `EstimatedCostKj`（归位 `N = 3`）；
2. 补齐 `cpl.conduct + act.throw + mass > 0` 的电磁加速估算（与 `Electromagnetism.accelerate` 同式：`L'_eff = 5e-3 H/m, η = 0.85, v_max = 300 m/s`），输出真实 `LaunchSpeedMps`、`RailLengthM` 并将加速电能纳入能耗估算；
3. 计算与 `cost.ex` 同源的建构复杂度比 `ComplexityRatio = (S * P) / ResolutionOmega`（含 `from_scratch` 性质类增量）及脚下估算废热 `CastWasteKj` / 制冷排热 `ColdRejectKj`；
4. 修复 `move.transmit` 摆放：`anchor.hand + move.transmit` 归为定向传输模式（消费锁定 `Cast.SitePos` 朝向目标，不再误落 `HandHorizontal`）；新增 `EVoxelCirclePlacement::BackHalo` 与 `EVoxelCirclePlacement::TargetSphere`。

### 3.2 Slice 1：纯几何与同源全语义 SDF 辅助环材质与时间函数
- **新建 `M_SpellCircleAuxRing` / `MI_SpellCircleAuxRing`**（`/Game/Voxel/Magic/`，接入 `DA_VoxelGameplayConfig.SpellCircleAuxMaterial`）：
  - `MSM_Unlit`、`BLEND_Additive`（叠加混合天生满足交换律，彻底消灭 D3D12 多环交叉/叠层排序翻面 Sort Popping）、`TwoSided = true`、**0 底纱**（绝不遮挡第三人称准星）、**0 假符文**、**0 装饰连线**。
  - 统一接入 `MaterialExpressionEyeAdaptationInverse` 逆曝光补偿，保障昼夜一致锐利。
  - 支持 5 种严格具象物理语义的 `AuxMode`：
    - `0`：`Armillary`（浑天星仪纯几何极细镂空双刻度环 + 4 基点游标，0 纹理）
    - `1`：`PolygonalBore`（洛伦兹磁轨 / InfoWave 渐缩多边形孔径 + 外角长戟针，内径 ≥ 0.78R 零遮挡，0 纹理）
    - `2`：`GroundWaste`（施法者脚下废热/排热接地基阵 + 散热齿 + 径向排热脉冲，0 纹理）
    - `3`：`SubEmitter`（欧氏相切星盘单发聚焦门 Execution Aperture `#i`：中心放大裁切真实 `CircleTex` 纯弹体阵眼，剥离主阵总控电路；中圈按空间位阶与阵列角色以 100% 圆周对称欧氏相切多芒星区分 `SkyVolley` 内切六/八芒星、`BackHalo` 内拱开普勒双层八芒重星 vs 外翼四阶相切方菱、`TargetSphere` 天顶 48 齿黄道分度冠印 vs 侧翼 `{8/3}` 锐角八芒星；外圈采用双细丝精密分度表圈 + `M` 颗星宿轨道环，仅点亮第 `i` 口专属双环菱钻；单发一口型子阵按世界规律「待命 → 下一发预热收束 → 激发耀斑 → 射完即星屑升华消散」）
    - `4`：`DecodeEmergence`（InfoWave 落点极速纯解析 SDF 解码涌现双星环，0 纹理）
- **无状态闭式解析角与丝滑停走积分**（`VoxelSpellCircle.h` 纯数学，双端同相位、零相位倒跳）：
  - `EvaluateCircleClosedAngleRad(TauS, WindupS, ReleaseLeadS, Omega0, SymmetryN)`：前摇匀速、锁定 `0.3s` 内三次 Hermite 匀减速刹停并精确吸附最近对称角 `k * 2π / N`。
  - `EvaluateVolleyStopGoPhase(TimeS, CycleS, HoldFraction, PhaseOffsetS)`：$C^1$ 连续停走积分相位，确保高空火雨射口巡航 → 平滑驻停发弹 → 平滑恢复巡航，零瞬移。

### 3.3 Slice 2：Tier A 战术多阵与三元发射阵集成
由纯函数 `EvaluateSpellCircleFormation` 统一推导每个合法辅助图层（全部采用悬空独立立体阵盘，零多余连接棍线）：
- **A0（纯净单阵）**：不命中以下三维物理机制的日常法术保持纯单阵；
- **A1a（洛伦兹磁轨炮膛）**：`LaunchSpeedMps ≥ 80 m/s` → 沿发射轴（`ForwardVertical` 水平向前 / `SkyVolley` 高空垂直向下）展开 3 道渐缩多边形孔径（8→6→3 边）；
- **A1b（InfoWave 准直压缩环）**：`bIsTransmit` → 沿发射轴展开 2–3 道准直孔径，`Release` 锁定阶段向轴心收束塌缩；
- **A2（热力学接地基阵）**：`CastWasteKj ≥ 200 kJ || ColdRejectKj ≥ 80 kJ || WindupS ≥ 2.5 s` → 施法者脚下展开贴地排热基阵；制冷法术（`ColdRejectKj ≥ 80 kJ`）自动呈现**远端冰青 ↔ 脚下暗炽赤铜排热**双色对映；
- **A3（天顶火雨丝滑射口）**：`SkyVolley` 且 `VolleyCount > 1` → 高空主大阵下方 4 个 $C^1$ 连续停走同源子射口；
- **A4（浑天星仪正交陀螺笼）**：`ComplexityRatio ≥ 0.70 || bHas3DMechanism || EstimatedCostKj ≥ 1500 kJ` → 绕主阵球心加设 2 道正多面体二面角（`54.7° / -70.5°`）浑天仪倾斜刻度环，前摇差速进动、锁定 `0.3s` 瞬间折叠共面卡扣闭合（Gimbal Snap），并复用延迟贴花在地面投射淡色外廓；
- **`BackHalo`（背后竖直平铺阵）**：脚下母阵 + 背后 `x = -1.05 m` 竖直共面 `count` 个独立悬空同源 `SubEmitter` 子阵（双圈中空走廊），连施期间按权威 `Emitted` 脉冲发光；
- **`TargetSphere`（目标球壳内向阵）**：身前导引星盘 + 地面贴花预告 + 围绕球心 `count` 个上半球测地同源 `SubEmitter` 子阵（法线全指球心）+ 连施逐口脉冲；
- **临界震颤与混战 LOD**：`ComplexityRatio ≥ 0.85` 在充能末段施加 1–2 cm 高频精密微颤；距离 `> 15 m` 或同屏活跃施法 `≥ 7` 自动折叠次要辅助环，`> 35 m` 或 `≥ 15` 收敛为干净单阵。

### 3.4 Slice 3：InfoWave 落点纯 SDF 解码涌现环
在 `VoxelStructureDisplay.cpp` 中，对处于 `S.Decoding()` 态的结构，基于 163 B 确认态真值（`HalfExtentsM`、`CouplingMask`、`GlowW`、`Rest`）附加两道正交 `M_SpellCircleAuxRing(DecodeEmergence)` 解码涌现环，零协议改动、本人与远端旁观者完全同源。

---

## 4. 测试矩阵（严格先红后绿）

| 层次 | 最小反例与验证重点 | 运行命令 |
|---|---|---|
| **服务端目录与纯值（`voxel_region`）** | ① 旧目录缺 `anchor.halo (69)` / `anchor.sphere (70)` 必拒；② 新目录加载、0..70 连续不变量、旧 45 预设逐字节不变、`anchor.sphere` 排斥 `move.track`、`anchor.halo` 兼容 `move.track`；③ `Volley` 双圈共面坐标、球壳仰角 ≥ 18° 且方向精确指向球心、6 m 域检查 | WSL: `(cd apps/voxel_region && mix test --no-start test/magic_ir_test.exs test/magic_signature_test.exs test/magic_volley_arrays_test.exs test/magic_structure_world_test.exs)` |
| **服务端 World 集成（`voxel_region`）** | ① `halo_barrage` 无需方块目标直接向准星连发，逐发扣费、遮挡拒发、满配额/移动终止；② `sphere_convergence` 在 3.5 m 外成功展开半径 2 m 球壳并从不同方位向球心发射（命中球心方向验证），超 6 m 域必拒；③ `PropertyBatch.volleys` 增量编解码往返一致 | 同上（World 集成用例） |
| **客户端算法与渲染（UE Automation）** | ① 全量目录预设测试：`draw_1mj/2mj` 降回 `N=3`、`railgun_coin` 识别 `LaunchSpeedMps ≥ 200 m/s` 命中 A1a、`remote_*` 不落 `HandHorizontal`、`explosion`/`sky_pillar` 命中 A2+A4、`cold_trap` 命中 A2 冷排热、`halo_barrage` 命中 `BackHalo`、`sphere_convergence` 命中 `TargetSphere`；② 闭式急刹角 $\theta(\tau)$ 连续无跳变且终点精确对齐 `2π/N`；③ $C^1$ 停走相位连续单调零瞬移；④ `FVoxelSpellCircleDisplay` 生成对应辅助组件与 LOD 收敛；⑤ `VoxelStructureDisplay` 解码涌现环生命周期清理 | Win64: `python Docs/R5/tools/build.py` + `python Docs/R5/tools/run_tests.py filter=Voxim.Magic+Voxim.Presentation` |
| **UE 5.8 视觉真机实拍** | 使用 `AVoxelSpellCirclePreviewActor` 离线 4K 带 Bloom + ACES + EyeAdaptation 实拍 `fireball`、`railgun_coin`、`cold_trap`、`explosion`、`fire_rain`、`halo_barrage`、`sphere_convergence`，人工肉眼核验清晰度与零糊屏 | UE 离线 Python 实拍 + 读图肉眼核对 |

### 2026-12-26 连施期施法域

首发后 Player 按确认眼点持续检查 World 锁定的目标宏格中心和阵列包络，复用 Volley 的 T6 几何与目录半径。前摇仍按 0.25 m 和 `allow_move` 判定。天顶圆盘取最远盘沿，球壳和光轮取中心距加半径。前两者还必须包含目标宏格中心，光轮无目标格。恰好达到上限可继续，越界立即通知 World 以 `:moved` 结束余发。

World 在每发的页闭包计算前按会话和动作键读取一次确认姿态，复核施法域并用同一姿态检查通路和脚下，锁定阵列和单发报价不变。沿用 Supply 的限时读取方式与 [OTP gen_server 请求及有界应答](https://www.erlang.org/doc/apps/stdlib/gen_server.html#receive_response/2)，避免每个移动拍上报姿态。读取超时或失效停止余发，冷页重放复用本发输入。普通施法可与已有连施并行，原有替换、离场、死亡、准入与支付规则不变。

WSL 下两应用分别执行 `mix test --no-start`。cast_action_test 用真实首发通知驱动 Player 回调，观察三阵域内走位、越界消息和前摇取消。magic_structure_world_test 与 magic_volley_arrays_test 由独立 World、角色替身和可控时钟核对逐发结构、遮挡、停止日志和余额。日志在 WSL 独立副本 ~/volley-domain-0c111，未覆盖 UE 操作。

### 2026-12-27 连施余发裁决与死亡顺序

- 成本层统一裁决本地半径与供能链长的较小值。World 在首发锁定有效域、生命代次、动作键、报价和阵列，Player 持续检查包络，越界和死亡即时撤销。掉落页独立排队，迟到的旧生命消息不能撤销新阵。
- 依照 [GenServer.handle_info/2](https://hexdocs.pm/elixir/GenServer.html#c:handle_info/2) 和 [OTP 定时器取消语义](https://www.erlang.org/doc/apps/erts/erlang.html#cancel_timer/1)，World 发出姿态请求即归还邮箱，沿用 World.Clock 的 500 ms 截止。仅当前 token 在等待阶段接收一次结果或超时，已投递的旧消息失效。通过后冻结姿态，冷页重放使用本发眼点、锁定生成点、向心方向与报价。岛服确认无脚点才清除落脚信息，读取失败终止余发，保留原因。
- WSL 以 6631c947 和 CI 固定 Voxim 夹具为基线。两应用分别运行 `mix test --no-start`，日志在 ~/v91994-logs。真实 Player 回调覆盖旧键、岛服退出及页错，独立 World 以角色替身、可控时钟与冻结页验证短链边界、拒发日志、余额、撤阵增量、慢回复时另一角色查询低于 50 ms、超时及复活乱序。精确快照键与锻造正例验证空和非空工件。范围不含 UE。

### 2026-12-27 移交、断线与分片边界复核

- 同片移交复用碰撞流时，Player 随 cut 传递岛依赖。参照 [OTP GenServer.call 退出语义](https://www.erlang.org/doc/apps/stdlib/gen_server.html#call/3)，订阅或路由失败保留不可用状态，着地施法显式拒绝。未启用和正常离岛沿用原语义。
- Player 进入战斗留场清阵并按 PID、动作键、生命代次撤销 World 余发。World 的 token 在冷页重放时仍须有效。根据 [OTP 信号顺序](https://www.erlang.org/doc/system/ref_man_processes.html#signals)，不同发送者之间没有顺序保证，迟到登记也要撤销，慢回包测试用受控放行及清阵通知。
- 沿用 Damage 的 DDA、ShardBounds 半开片界及飞行交接规则。形成段无远端授权时拒绝，预测只读首个出口前的本片页。首发和余发使用锁定子阵的实际方向。光轮仅相对眼点定位，负 Y 与正 Y 使用同一 T6 包络。
- WSL 下在对应应用执行 `mix test --no-start test/scene_server/movement/revive_relocation_test.exs` 和 `mix test --no-start test/magic_volley_arrays_test.exs`。真实 Scene 在主世界空域上以岛服替身提供碰撞与禁写脚点，移交后检查真实 World 的结构和余额。另用权威替身核对留场和迟到登记消息。另跑 `mix test --no-start test/scene_server/movement/caster_energy_pg_test.exs`，以真实 Player 和文件 World 冻结第二孔弹道页，核对撤阵、结构、余额与重接。独立 World 配角色替身另验迟到旧键和 token。另以同一世界只读副本对照片外墙和双轴穿页。仅验证服务端。

### 2026-12-27 首发提交与片界反例

- 依 [OTP 消息顺序](https://www.erlang.org/doc/system/ref_man_processes.html#signals)，World 与重挂入口之间不能假定先后。Player 在留场时按在途动作键及已登记键撤余发，重挂后仍检查断线代次。World 在首次登记前按 [OTP receive](https://www.erlang.org/doc/system/expressions.html#receive) 零等待取已到达的 PID、动作键、生命精确撤销，仅首发扫描一次邮箱。之后到达的撤销仍由常规入口处理，保留已提交首发。以真实 Player、文件 World 和手动时钟在首发写入后暂停，分别先同身份重挂和换 epoch，检查无旧阵、无续费、能再施。
- 沿用 [PBRT 的射线与包围盒区间](https://www.pbr-book.org/4ed/Shapes/Basic_Shape_Interface) 和本项目半开片界。形成段检查两端归属，合法零时出口仍交接。锁面前只读瞄准与局部页，锁面后用实际偏移球心或朝向半尺寸推导走廊。文件 World 对照手点两侧、首孔零点与微扰、冷页与热页的附面预测。
- WSL 各应用执行 `mix test --no-start test/scene_server/movement/caster_energy_pg_test.exs` 和 `mix test --no-start test/magic_volley_arrays_test.exs`。因涉及共享动作和弹道读集再跑两应用全量。日志在 ~/v91994-r3-logs，仅覆盖服务端。

### 2026-12-27 附面中心、远传手点与 E3 复核

- 沿用上节射线区间与半开片界。附面结构按法线偏移后的中心判归属，远传复用眼与手点归属，不改介质衰减。独立文件 World 配角色替身，以单微格构件取面、准备并授权，片外须拒绝且无扣费、结构和飞行驻留，片内对照须成功。
- 按上节 OTP 信号顺序保证，候选查询和增量转发来自不同进程。测试在查询入口读文件日志，按事务号与结构身份核对爆发广播，另验拒写、次数与守恒。WSL 在 voxel_region 执行 `mix test --no-start test/magic_infowave_world_test.exs --seed 160489`，两应用全量核对共享施法与驻留链路，日志在 ~/v91994-r4-logs，仅覆盖服务端。

### 2026-12-27 前摇中断落热的片界复核

- 按 [Sharding 范围分区](https://learn.microsoft.com/en-us/azure/architecture/patterns/sharding) 和现有 ShardBounds 契约，World 在读取形成格前判定归属。片外没有可用的本片热沉，沿 W7 全额记辐射，保留 W1 扣费与出手复核。无需跨片取数或新建热源。
- 独立文件 World 用单微格取面，测试进程代 Player 在准备后发末步取消或余额不足检查（仅测试目录降低开户容量）。按 OTP 同发送者消息顺序，在准备与结算回复间检查 Source 读页，核对结构、热源和整数毫焦账。片内细分格也全额辐射，整格分账沿用 magic_world_test。WSL 在 voxel_region 执行 `mix test --no-start test/magic_infowave_world_test.exs --only interrupt_boundary`，两应用全量复验共享施法契约，日志在 ~/v91994-r5-logs。未覆盖真实 Player 计时或客户端。
