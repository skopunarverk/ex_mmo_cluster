# 高速移动物体与 InfoWave 远程显现 · 统一架构统筹设计

> **日期**：2026-12-23
> **分类**：跨子系统全局架构统筹决策稿（`ex_mmo_cluster` + 同级 `../Voxim`）
> **状态**：**全部 6 个垂直切片（切片 1、2、3A、3B、4、5、6）均已通过双仓独立 `xhigh` 深度审校签收（`ACCEPT`）并干净提交**。
> **基线**：`ex_mmo_cluster`（`HEAD 3ae19223` + 在途 Hello 75 InfoWave 首片）、`../Voxim`（`46cf8999`）、`../TheWorldBook`（`8624302`）。
> **上游依据**：
> - `TheWorldBook` 卷一第 4 章（`../TheWorldBook/src/Volume1_WorldBasics/chapters/Chapter4_ObservableLaws/chapter4.typ`）
> - 单包 InfoWave 首片决策稿（[`docs/10-active/magic/2026-12-23-infowave-single-packet-design.md`](../magic/2026-12-23-infowave-single-packet-design.md)）
> - 跨工具工程铁律（[`AGENTS.md`](../../../AGENTS.md)）与系统正交指导思想（[`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)）
> - 两仓共用测试规范（[`../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)）

---

## 0. 已拍板状态与并发协作边界

| 决策项 | 当前状态 | 结论摘要 |
| --- | --- | --- |
| **D1. InfoWave 快速度与解码时长公式** | **授权独立定夺（后期可微调）** | 采用单一快速度 `speed_mps = 600`（移入目录 `infowave` 段，移除 `move.transmit` 极限 65.5 m/s 的 `lin16` 速度槽，离线迁移旧抄本）+ 无自由系数原创公式 `T_dec = T_0 / (q · Coh · √h)`，实算闭环见 §3.2–3.3 |
| **D2. 30 m 与 100–300 m 两步开放节奏** | **已拍板** | 第一步先在现行 30 m 本地取点闭环内交付快传/分摊扣费/中途挖锚/互扰；第二步新增客户端向服务端询问“准星远方第一块砖是谁”的只读可靠查询协议，再统一开放 100–300 m 并将空气衰减从 `0.008` 调为 `0.006` |
| **D3. 载人载具 30–60 m/s 与人船同步** | **已拍板** | 本期载人高速载具严格锚定 **30–60 m/s**（100–300+ m/s 粗 LOD 碰撞后置，本期严禁预建框架）；先通过单通道可靠 `kind 41` 携带乘员甲板局部姿态根治人船撕裂 |
| **D4. 统筹设计稿落盘** | **已拍板** | 本文即跨子系统统一决策基准，后续 6 个垂直切片各自在实施前核对最小反例并推进 |
| **D5. 并发会话避让与接力排期** | **按现场核查制定** | 旁边主工作树正处于 **InfoWave Hello 75 首片最终 `xhigh` 复审收口**（54 个 `mmo_contracts` / `voxel_region` 未提交改动），且 `Voxim` 侧正进行**远程魔法客户端落点视觉设计**；由于 `voxel_region/spatial.ex` 与 `voxim_movement_nif/Cargo.toml` 硬编码兄弟目录相对路径 `../Voxim`，普通隔离 child worktree 无法编译；建议待首片 Hello 75 干净提交进 `master` 后，直接于干净主工作树无缝接力（切片 1 → 切片 2 → 切片 3 衔接客户端视觉 → 切片 4 → 切片 5 → 切片 6） |

---

## 1. 统筹总纲：共享三原语，保留三正交物种

核心原则：**共享「空间遍历、时间坐标、提交顺序」三个底层原语，三类高速交互各自保留独立的物理规律与唯一 Owner**——绝不为不同玩法另起平行引擎，也绝不把物理规律不同的对象硬塞进一个“万能高速实体基类”。

```mermaid
flowchart TB
  U["Voxim 客户端（意图 / 确认态呈现）"] --> G["GateServer（QUIC 解码 / 鉴权 / 唯一后继移交）"]
  G --> R["WorldServer（Session 全局独占 / Movement 路由）"]
  R --> S["SceneServer.Movement（60 Hz 姿态 / 载具 / 轨迹历史 / AOI）"]
  R --> V["VoxelRegion.World（唯一体素 / 材料 / 魔法结构提交点）"]

  S -->|"只读连续轨迹段（Movement.Projectile）"| V
  V -->|"Canonical 快照 / 事务 FIFO / marker"| S

  V --> A["物种 A：沿线 1D 积分与快传输<br/>（可见检测 LOS / 高速 InfoWave / 未来实体光热）"]
  V --> B["物种 B：自由物理弹道与天降巨物<br/>（子弹 / 电磁炮 / 追踪弹 / 流星陨石）"]
  S --> C["物种 C：可控连续高速体<br/>（角色 / 30-60 m/s 载具与乘员）"]

  A --> D["唯一共享空间原语：<br/>3D 坐标下的 1D 射线走廊页遍历 → PageLoad → 微格区间"]
  B --> D

  A --> I["同一 sid 生命周期：<br/>快传 → 衰减耦合慢展开（:decoding）→ 运行 / 终止"]
  I -->|"统一 50 ms 阶段推进，显现后交 500 ms 热拍"| V
  B -->|"相对运动 TOI / 聚合单笔破坏"| V
  C -->|"消费已安装碰撞版本 / 单 cut 整船移交"| S
```

### 三类正交物种边界表

| 物种与唯一 Owner | 涵盖对象 | 空间遍历与碰撞事实 | 同步通道与反制窗口 |
| --- | --- | --- | --- |
| **A. 沿线 1D 查询与快传输**<br/>Owner：`VoxelRegion.World`（InfoWave 归 `Structures`，`Projectiles` 50 ms 调度） | 瞄准首面、LOS 遮挡、高速 InfoWave、未来实体光/热射线 | 无宽度微格 DDA 产出有序距离区间；**首面/遮挡只回答观测**，InfoWave 沿线积分介质衰减与场，实体光热按自身材料耦合（不混用灵炁 $\alpha$） | 查询无实体；InfoWave 沿用现有 163 B / 22 B 结构记录（bit 6/7）；反制 = **先期遮蔽视野 + 途中静态阵/厚墙衰减 + 落点魔法阵展开期走位/挖锚/高代价扰乱** |
| **B. 自由物理弹道与巨物**<br/>Owner：`VoxelRegion.World`（效果接纳归目标身体 Owner） | 手边形成的慢速 `〈投〉`、法杖光弹、电磁炮、天降神雷、追踪弹、**流星/陨石** | 中心线 DDA（点弹）或明示半径/代理球扫体；静态体素、接触层、活动机构、**载具船体代理**与 Scene 已提交的**连续轨迹段**统一比较最早 TOI | 参数化轨迹 + 命中/爆发/体素事务（陨石坑走**单笔聚合原子事务**）；反制 = 飞行中躲避/格挡/拦截，落地沉积不倒放 |
| **C. 可控连续高速体**<br/>Owner：`SceneServer.Movement`（跨区切主归 `WorldServer.Session`） | 角色、NPC、**载具与乘员**（本期目标 **30–60 m/s**；100–300+ m/s 明确后置） | 按完整 XYZ 碰撞窗口消费不可变版本；船体代理球随姿态平移/旋转扫掠，乘员从同一刚体步导出，缺覆盖显式减速/停驶 | 成员生命周期与船帧走可靠控制（**同船帧携带乘员甲板局部姿态**，消除人船通道撕裂）；跨 Scene 由整船单 cut 原子切换 |

> **分类只按物理阶段，不按美术名称**：手边先成型再抛出的火球/冰刃属 B；电磁炮电枢与陨石属 B；远程投送后在远处首次成型的法术属 A；纯升变发出的普通激光/热辐射走物理辐射传播，不可被反魔法驱散回收。

---

## 2. 唯一共享空间原语：1D 射线走廊页遍历

将 `apps/voxel_region/lib/voxel_region/damage.ex` 既有的微格 DDA 步进内核按格宽参数化，作为**页级（64 m L0）遍历器**，产出有序 `(page_xyz, t_enter, t_exit)`（始终是完整 3D 坐标键与预算，仅按 1D 射线走廊枚举，300 m 轴向从原来的 1000 个立方盒页骤降至 **5 个 L0 页**，1000 m 也仅 ~16–18 页）。

一次性替换 4 处旧路径（建新 → 切换 → 删旧）：
1. **`Closure` / `sight_snapshot`**：改为多射线走廊并集，一次 World `seq` 返回，保持 `attachments: :not_sampled` 声明。
2. **`Casting` 报价 / 起手 / 出手**：保留脚下、手边、`sense_keys` 真球域，将方向瞄准段切换为走廊装页。
3. **`Projectiles` 追踪 LOS**：提取同一目标位置与距离计算，**删除 `within_los_paging?` 256 m 硬编码**，彻底消除冷页遮挡不一致。
4. **`InfoWave` 与未来实体光热**：读集精确 L0 走廊（不盲扩祖页/邻环），写集仍由 `Closure` 按真实写入影响格补齐。

**可见检测与边界**：
- 保持本地形成 `6 m`、普通瞄准 `30 m`、作业编辑 `8 m` 不变；百米远距仅给显式 `〈传〉` 增设专属选点上限，**绝不全局拉大 `limits.range_m`**。
- 当前 `MmoContracts.Weather` 的 `fog` 为无量纲量，本期仅做几何微格（及不透明附件）LOS；待天气 owner 提供标定消光系数 $\sigma$ 后，再沿同一页段累积光学厚度 $\tau = \sum \sigma_i \Delta s_i$ 截断可见性（不从客户端雾效反推，也不扣 InfoWave 能量）。
- 多分片一致切点未就绪前，远距单点锁定只放行单 WorldShard 内目标，越片显式拒绝。

---

## 3. InfoWave 统一方案：快传输 + 衰减耦合慢展开 + 实时可干涉解码

### 3.1 源码与正典审计约束
1. **正典双账不可删**：`chapter4.typ:347-351` 明定途中保留维持（时间项）+ 传播（路程项）两类独立泄漏；且 `repair_cap` ($R$) 量纲为相干单位/秒、装载下降反而降低扰乱率 $D$，无法仅从正典唯一反解出 $T_{\text{dec}}$，以下公式明确登记为**原创游戏决策**。
2. **保留 50 ms `Projectiles` 统一调度**：不迁入 500 ms 热拍（避免 0.25 s 解码掉入两次采样缝隙），直接扩展现行 50 ms `step_decode_interval` 路径。

### 3.2 速度与解码时长原创公式（零自由系数）
- **统一快速度**：目录 `infowave.speed_mps = 600`（30 m = 50 ms，100 m = 167 ms，300 m = 500 ms）；移除 `move.transmit` 极限仅 65.535 m/s 的 `lin16 speed_mmps` 槽，仅保留 `compactness`（`standard` / `compact`）。
- **唯一冻结初值**：仅在发射构造时于 `body.infowave` 冻结一个不可变 `launch_load_mj` ($L_0 = E_{\text{op},0} + |E_{\text{th},0}|$)，绝不维护第二份余额。
- **抵达时冻结一次微秒总数 $N$ 与总构型协调费 $K$**：
  $$q = \frac{L_{\text{arr}}}{L_0}, \qquad h = \min\!\left(1, \frac{R}{D}\right), \qquad P_{\text{adj,max}} = \frac{a}{T_0^2}(q \cdot \text{Coh})^2 h$$
  $$T_{\text{dec}} = \frac{T_0}{q \cdot \text{Coh} \cdot \sqrt{h}}, \qquad N = \lceil T_{\text{dec}} \cdot 10^6 \rceil, \qquad K = \text{round}\!\left(1000 \cdot \left(\frac{a}{T_{\text{dec}}} + b T_{\text{dec}}\right)\right)$$
  - $T_0$ 复用目录 `decode_duration_s`（`0.25 s` / `0.55 s`），零自由系数；
  - 每拍区间 $[i, j]$ 分摊构型费 $\Delta K = \text{round}(K j / N) - \text{round}(K i / N)$，避免浮点漂移；
  - **自然数据流，不做热路径预先拒绝**：照实逐拍扣费，余额或相干首次触底即原地崩解泄放，最大物理射程自然涌现。

### 3.3 数值验算（`remote_lamp` @ `600 m/s`，`standard`，无额外扰乱）

| 空气衰减 $\alpha$ | 距离 | 抵达可用余能 | 计划展开 $T_{\text{dec}}$ | 构型协调总费 $K$ | 逐拍结果与余额 |
| --- | ---: | ---: | ---: | ---: | --- |
| `0.008 /m`（现行） | 20 m | 85.20 kJ | **0.293 s** | 2.92 kJ | 成功（余 82.10 kJ） |
| `0.008 /m`（现行） | 30 m | 78.65 kJ | **0.318 s** | 3.12 kJ | 成功（余 75.34 kJ） |
| `0.008 /m`（现行） | 100 m | 44.89 kJ | **0.557 s** | 5.14 kJ | 成功（余 39.44 kJ） |
| `0.008 /m`（现行） | 300 m | 9.01 kJ | 2.775 s | 24.69 kJ | **约 0.85 s 自然耗尽未显现**（极限 229.25 m） |
| `0.006 /m`（百米档候选用值） | 30 m | 83.51 kJ | **0.299 s** | 2.97 kJ | 成功（余 80.36 kJ） |
| `0.006 /m`（百米档候选用值） | 100 m | 54.84 kJ | **0.456 s** | 4.28 kJ | 成功（余 50.30 kJ） |
| `0.006 /m`（百米档候选用值） | 300 m | 16.45 kJ | **1.519 s** | 13.59 kJ | **成功（余 2.04 kJ，极限 305.6 m）** |

### 3.4 可实时干涉的解码结构与平衡护栏
1. **同一 `sid` 结构本体**：保留 `body.caster` 归属与配额，不另造魔法阵 Entity、阵血条或独立反制冷却引擎。
2. **每拍连续裁决**：每拍均调用 `authorize_wave_landing` 复核锚格身份（含 `incarnation` 防挖掉重放）与保护区权限，中途挖掉锚砖下一拍即无害溃散；被强扰压垮则在合法落点就地泄放残余热/辐射（硬拆高能阵要吃余波）。
3. **互扰补齐**：解码期邻居泄漏贡献恢复全额 `running_loss_w`（不再误乘紧凑系数）；高速过境波包按同时间段轨迹与空间桶求交计入互扰，自然抬高叠多阵齐射成本。
4. **三层玩家体验零后端冗余**：
   - 大众层：直接用官方预设（`SkillBarSlot kind 2`）或通过抄本交易（`CreativeLicenseAction` → `DataService.CharacterSpells.buy_listed_spell`）买成品；
   - 进阶层：编辑器内用「快展 / 紧凑」直观选择既有 `compactness` 并展示预计展开时长提示，后端零新增 `style` 字段；
   - 极客层：工坊编辑同一套 Catalog / IR 全参数，共走唯一报价/准入/结算链。

---

## 4. 高速物理体与载具统一收敛

### 4.1 弹道与动态目标：同时间线相对运动扫掠（物种 B）
- `Player`、`Mob`、`Vehicles` 在真实步进后各自维护短只读轨迹段（`[u0, u1)`、起末位置与代理体积、生命/实体代际），经 `Scene` 公共查询与 `WorldServer.Movement.Projectile` 路由；时间统一按 `M/clock.ex` + `MmoContracts.ServerTime` 映射（严禁混用裸 tick 或客户端报时回滚）。
- 宽相与窄相同步升级为在 `[max(u0, t0), min(u1, t1)]` 上对弹体与目标同时插值，做相对位移 $(p_0 - c_0) \to (p_1 - c_1)$ 扫掠求最早 TOI $\lambda$，将 `impact_time_us` 与 `sampled_us` 分离，同时接入**载具船体代理球**与 World 内的**预制活动机构 / 魔法铰链滑轨**（按实物阻挡与地形同级）。
- 点弹保留微格 DDA；球形有体积弹丸沿扩展走廊枚举微格，解球心到格盒最近距离平方 $\le r^2$ 的精确首触时刻（扩大 AABB 仅作宽相）。

### 4.2 弹体跨分片自动续飞与有界流星陨石
- **跨片续飞（补齐 `World.Halo` 契约）**：在首次跨片边界切段 → 先判前段 → 源冻结 `sid` 与尾段、以 `{src_shard, sid, cut}` 为幂等身份向目标 `prepare`（检冷页/配额/冲突）→ 源单次提交移出 → 目标幂等移入唤醒；准备失败回源域外终止，提交后超时只查决定，绝不双边散解。首片仅放行单点体或唯一写主弹道。
- **流星 / 陨石复用物种 B**：发射时用弦段预测轨道并交 `PageLoad` 准备作用域提前预热冷页（不提前冻结命中，途中新筑墙/入船仍可改变落点）；飞行期只维护单个宏观代理；撞击时归并生成确定顺序的唯一 XYZ 写集，走 `World.Edits.apply_batch` / `commit_geometry` **单笔原子提交**（飞行终态与砸坑同 `seq` 可见，超预算在生成前拒绝规格，无半坑）。

### 4.3 `CollisionUpdates` 同拍批安装与速度前瞻换窗
- **解除 60 笔/s 消费瓶颈**：tick 开始冻结当前 FIFO 已有前缀，线性安装至首个未就绪 `stream_window` marker（保留每笔独立 `seq`/`revision` 与 `CollisionApplied`，不合并伪事务、不加双 ACK）；**同步修复 `record_tick:318`**，使同拍多笔非空变更各自记录对应不可变 native world 句柄，并将 `Player.private_ticks` 改为线性构建。
- **速度前瞻换窗（面向 30–60 m/s）**：逐轴取最早耗尽合法余量，结合实测尾延迟 $L$、船体/乘员包络、一步查询半径与可用减速距离，提早请求**相邻一窗**（必须与当前完整查询体积存在合法重叠，不满足则由运动 owner 在旧域内限速/制动，绝不越界当空气）。**100–300+ m/s 载人飞行器明确后置**，未获单槽实测瓶颈证据前严禁预建多级粗 LOD 碰撞或并发订阅树。

### 4.4 载具 3D 碰撞、单通道人船同步、连续跨区死锁根治与整船移交
1. **载具 3D 碰撞**：修正 `Scene.tick` 顺序（先更新 `updates` 再 `step_vehicles`）；为每艘船由 `Scene` 持有独立生命周期的 `CollisionStream + CollisionUpdates`；编译期校准 `collision_spheres` 保守包络，对本拍 canonical 几何做平移+旋转扫掠（含侧壁/洞顶），删线上虚拟正弦地形。
2. **人船同步单通道收敛**：保留可靠船帧 `kind 41`，把 `rider_cids` 升级为带甲板局部姿态的乘员记录；附着期客户端角色渲染由两份同 tick 船帧插值导出，离船按生效 tick 切换回角色流（不做可靠+DATAGRAM 双通道并行船姿流）。
3. **Gate 连续跨区死锁根治**：仅在 `QuicConnection` 的 `pending_transfer`（处于 `:committing` 且发送者严格等于 `pending.fresh / pending.player`）增加**唯一后继槽**；`commit` 完成、切身份并按 FIFO 排完已接收帧后，在**同一 Gate 回合**消费该后继槽启动下一次 `seal`。
4. **整船+乘员单 cut 原子跨 Scene**：由船体越界发起，冻结上下船与抢席，将全员推进至同一服务器 `cut`，预留目标本地 `vehicle_id` 与席位/窗口 → `WorldServer.Session` 单次状态替换决定全组归属 → 目标统一激活、旧源按移交语义清理。未就绪前禁止载人越界，绝不退化成逐人拆散移交。

---

## 5. 「禁止过度防御」奥卡姆剃刀审查表（明确砍掉 19 项）

| # | 明确砍掉的设计 | 删后仍成立的依据 |
| --- | --- | --- |
| 1 | 统一高速实体基类 / 独立高速服务 | 三类只共用空间遍历、时间与提交序；独立服务撕裂写权与扣账 |
| 2 | 独立魔法阵 Entity / 阵 HP / 反制冷却引擎 | 同一 `sid`、`caster`、相干与现行扰乱已完整决定成败 |
| 3 | 每枚波包独立起进程或 50 ms 定时器 | 复用唯一 `Projectiles` 调度，按真实微秒差结算 |
| 4 | 额外飞行速度税 / 距离固定读条表 / 暗补 `energy.load` | 真实 `ds`/`dt`、既有 $\alpha$、显式装载与抵达单次计算已足够 |
| 5 | 把 `repair_cap` 当瓦数 / 越线瞬杀 / 热路径重复求可行根 | 量纲错误且抹去短时强投；真实存活只由余额与欠账裁决 |
| 6 | 全图两两法阵检测 / 同阵营免疫互扰 | 已有空间桶、前 16 与正典不分敌我原则 |
| 7 | 无限远客户端猜坐标 / 缺页当空气 / 失败退回旧快照 | 缺身份或版本必须显式拒绝，走正式首面查询与原页闸 |
| 8 | LOS、InfoWave、实体光强行共用同一穿透/遮挡布尔 | 只共享微格区间遍历；感官、灵炁衰减与物理吸收各自正交 |
| 9 | 为百米取点全局放大 `limits.range_m` 或拉大整个 AOI | 仅给 `〈传〉` 开放专属选点能力 + 只读首面查询 |
| 10 | 客户端报时命中回滚 / 外推死亡目标 / 重建位置真值库 | 运动 Owner 已有实步，只暴露短期只读轨迹段，缺口显式停裁 |
| 11 | 每枚弹单独同步 RPC / 双向同步等待 Scene 或 World | 沿用批采样任务与单向路由，杜绝双向死锁 |
| 12 | 同 tick 多笔事务合并为伪事务 / 新批号双 ACK | 保持每笔独立 `seq`/`revision` 与 `CollisionApplied`，`TimelineFence` 足够 |
| 13 | 陨石碎格刚体引擎 / 循环逐格挖坑 | 单一宏观代理 + 命中单笔有界聚合原子写集 |
| 14 | 船上每人各跑一套船体碰撞与乘员纠偏器 | 一份船体步进、一次席位变换、同拍投影 |
| 15 | 可靠流与 DATAGRAM 并行发全量船姿再择优 | 同可靠船帧内嵌乘员相对姿态，根治撕裂且零通道冗余 |
| 16 | Gate 周期重发移交 / 延长超时 / 允许旧 Owner 重发 | 仅 `:committing` 保留新 Owner 唯一后继槽 |
| 17 | 提前为 300 m/s 飞行器建多级动态粗碰撞 LOD 与并发预取树 | 先把 30–60 m/s 跑稳并获实测证据，拒绝为假想需求造框架 |
| 18 | 把所有跨进程交互泛化为通用两阶段分布式事务（XA） | 只给真实双主风险（弹体跨片/整船跨区）保留唯一决定点 |
| 19 | 风格后端分支 / 市场模板专用物理例外 / 玩家等级特判 | 底层唯一 `Catalog + IR` SSOT，三层体验只在编辑器/目录/抄本层展示 |

---

## 6. 协议与目录最小变更盘点

| 模块 | 复用（零改线） | 最小变更（双端版本同步 + golden） |
| --- | --- | --- |
| **InfoWave 状态同步** | **完全复用 Hello 75**（163 B / 22 B 结构记录与 `0x40`/`0x80` 状态位） | 无 |
| **目录与 IR** | `0x82`/`0x83` 与 IR v2 外框不变 | 发布新不可变目录版本：`infowave.speed_mps = 600`、移除 `move.transmit` `lin16 speed_mmps` 槽（保留 `compactness`），离线迁移旧抄本/预设并拒旧 digest；百米切片时切 `air_atten_per_m = 0.006` 并增 `〈传〉` 专属选点上限 |
| **百米远距选点** | 30 m 以内保持本地确认目标解析 | 开放百米前新增**只读可靠首面查询/回复**（带 `request_id`、方向、用途，回命中身份/面点或明确拒绝），复用 `0x82` 发施法 |
| **弹道 / 碰撞 / 移交** | `CollisionApplied`、`TimelineFence`、`Transfer`、`Ready` 与 G0 31 份冻结样本不动 | 纯服务端内部契约，零改线 |
| **载具与乘员** | 保持可靠控制流 `kind 41` 通道 | `kind 41` 将纯 `rider_cids` 升级为带甲板局部姿态的乘员记录，随该切片升协议版本 |

---

## 7. 六片垂直切片路线图与并发接力顺序

```mermaid
flowchart LR
  P0["前置合流<br/>旁边会话提交 InfoWave Hello 75 首片<br/>+ 吸收客户端落点视觉设计结论"] --> S1["切片 1<br/>Gate 连续跨区死锁修复"]
  P0 --> S2["切片 2<br/>1D 射线走廊装页<br/>+ 删 256m 追踪割裂"]
  S2 --> S3["切片 3<br/>InfoWave 快传 + 慢展开<br/>+ 连续分摊/挖锚/互扰"]
  S2 --> S4["切片 4<br/>同时间线相对扫掠<br/>+ CollisionUpdates 同拍批安装"]
  S4 --> S5["切片 5<br/>跨片自动续飞（Halo）<br/>+ 流星陨石预热与单笔砸坑"]
  S1 --> S6["切片 6<br/>载人 30-60 m/s 闭环<br/>（3D 船碰 / 前瞻窗 / 整船移交 / kind 41）"]
  S2 --> S6
  S4 --> S6
```

| 切片 | 状态 | 唯一改动范围 | 改前必红最小反例 → 改后必绿判据 | 本片明确不做 |
| --- | --- | --- | --- | --- |
| **切片 1** | **已验收（`xhigh ACCEPT`）** | `QuicConnection` `:committing` 唯一后继槽（3 文件） | `async_transfer_ingress_test` 19/19 + `multi_scene_cluster_test` 4/4（10 批 × 6 帧合法编解码 + 单 `receive` 竞态）+ Gate 无 DB 回归 97/97 全绿，`--warnings-as-errors` 零警告 | 不改协议、不改物理、不加超时重试 |
| **切片 2** | **已验收（`xhigh ACCEPT`）** | `Damage` 页/微格统一 DDA + 精确终点闭端、`Closure`、`Projectiles`、`Structures`、`Semblance`（10 文件） | 300 m 视线 1000 页→5 页、>256 m 追踪冷热态同判、冻结面复验 LOS、跨页解码多格热分摊（1.30 MJ 齐平）、混向过棱附件页、28,672 对闭端样本与 54,500 个页投影 0 误差、312/312 全绿 | 不改液面语义、不开放跨片远距锁、不改作业距离 |
| **切片 3A** | **已验收（双仓 `xhigh ACCEPT`）** | 目录 v7 `879e4f6d`（`speed_mps = 600`、去速度槽）、`Structure` 衰减耦合时长与区间分摊、多格主权、首次越线终止、同批飞行/解码/转运行尾段互扰、冷启旧包散解、抄本拒旧摘要与 v6→v7 离线迁移、Voxim 目录/工坊同步 | 服务端 536 项核心 + 19 项独立复审 + 36 排列全绿，独立终审 132/132 `ACCEPT`；Voxim Win64 Editor/Game 双目标构建成功，UE Automation 90/90 全绿，双端 v7 JSON `61,130 B` 逐字节一致（保持 Hello 76 与 30 m / `0.008`） | 不改线协议、不做百米远距首面查询、不做反射/备锚/波包流 |
| **切片 3B** | **已验收（双仓 `xhigh ACCEPT`）** | Hello 76→77 控制流只读首面查询 `72/73`、目录 `f49caac7`（`air_atten_per_m = 0.006`、`infowave.max_range_m = 300.0`）、仅 `move.transmit` 开放 300 m 与单分片 `outside_shard` 守卫、World 入口单位归一与异步 I/O 失败分流、Voxim 远距取点与工坊计时器收口 | 服务端独立复审 1,115/1,115 全绿（含 21 项对抗探针 + 真实 Player 异步故障复验，300 m `remote_lamp` 600 m/s 飞 `0.499 s` + `1.514 s` 展开转 `:running`，0 mJ 账差，单次施法 `diagnose_ir` 1 次，G0 31+2 未变）；Voxim Win64 双目标构建成功，单批 UE Automation 238/238 全绿，双端 `f49caac7`（`61,156 B`）与 3 组黄金字节（66/157/164 B）逐字节一致 | 不改 6 m 本地形成与 8 m 作业距离、不开放跨分片远距锁定 |
| **切片 4** | **已验收（`xhigh ACCEPT`）** | `CollisionUpdates` 同拍 FIFO 多事务与逐版本句柄、`Player.private_ticks` 线性构建、`Player`/`Mob`/`Vehicles` 统一 `K→K+1` 步首相位短轨迹、`Semblance` 相对扫掠与真球擦壁、机构暂停恢复静止段、移动吸收双轨迹切点、穿甲减速候选与船体阻挡 | 独立三轮只读终审 `ACCEPT`：无 PG 正式回归 1,289/1,289 + 全部 29+4 项对抗探针全绿，横移首触 25 ms、船球 20 ms、滑轨 22.5 ms、活动格 23.4375 ms，5,000 组球盒对照 0 差异（最大误差 `1.89e-15`），同拍多版本 NIF 回读独立，`mmo_contracts`/G0/`Voxim` 零修改 | 不改客户端命中权、不做任意旋转精确刚体、不改传输通道 |
| **切片 5** | **已验收（`xhigh ACCEPT`）** | `World.Halo` 跨片续飞幂等预备检查点/单次提交/本地出生身份/邻片批读与同拍厚弹首触、`World.Meteor` 边界校验/轨道预热/整球授权单笔同 `seq` 砸坑 | 独立三轮只读终审 `ACCEPT`：指定套件 171/171 + 全部 23 项对抗探针全绿，P0 目标重启闭账 14.03 MJ / 轨道炮本地同号不覆盖 256 MJ、六种冷热拆拍组合均 `x=511 live 2`、四弹双邻片每片仅 1 次批读、保护空地与细分 VXPD 零半坑、`mmo_contracts`/G0/`Voxim` 零修改 | 不跨片开坑、不做碎块刚体引擎、不混用点弹与厚弹跨片语义 |
| **切片 6** | **已验收（双仓 `xhigh ACCEPT`）** | Hello 77→78 可靠 `41 VehicleState` 同帧乘员 `riders`、30–60 m/s 载具 3D 球组 canonical 扫掠（含切向二扫 `travel` 约束与 `Scene.tick` 顺序修正）、速度前瞻单窗预取与未就绪制动、整船单 `cut` 原子跨区（含全组取消/断线/目标流故障恢复与异步提交）、Voxim 单通道连续追帧与 `T+1` 离船门槛 | 独立二轮只读终审 `ACCEPT`：服务端 528/528 + 9 项对抗探针全绿（洞顶 `TOI=0.556`、侧墙 `TOI=0.530`、双人第 25 拍单 cut、空船第 33 拍、三人双等待撤销）；Voxim Win64 Editor/Game 双目标通过，UE Automation 153/153 零排除全绿，双端 `yaw/pitch/roll` 手性一致（误差 `2e-13 cm`），181/261 B 黄金帧与 G0 31+2 零偏差 | 严禁未实测开放 100–300+ m/s；不建多窗并发或粗 LOD 框架 |

### 关键可观测面（先定义后动手）
- InfoWave：沿用 `voxel_infowave_{launch,decode_start,decoded,end,read}`，增计划/实付区间、总价 $K$、介质、场时窗与终止原因，联合 `Thermal.accounting` 整数守恒与 `Projectiles.progress` 核验。
- 高速移动/载具/移交：沿用 `transfer_cut`、`transfer_commit`、`collision_window_request`、`collision_window`、`queue_oldest_age_us`，补来源/目标 `cut`、`N/R`、TOI、最小 `travel` 余量与船/乘员 tick 对齐诊断。

### 切片 4 服务端验证约定

依据 [OTP queue](https://www.erlang.org/doc/apps/stdlib/queue.html) 的持久 FIFO、[Box2D TOI](https://box2d.org/documentation/md_collision.html) 的双端扫掠与 [Eberly 球盒相交](https://www.geometrictools.com/Documentation/IntersectionMovingSphereBox.pdf) 的相对平移及面棱角分区。每笔非空变更随事件传递独立句柄，同拍历史按版本倒序，模拟读取末版。实步由运动 owner 在服务端微秒线上记录，重定位断开；同窗插值后只解相对直线，转动机构保留姿态代理近似。沿用批采样、World 落地和收据，分别观察接触与采样时间。

Test-only 在 WSL 以 `mix test --no-start --seed 0` 运行。Scene 假钟、Player 时间线回调与真实 NIF 核对同拍双事务、窗口截断和交接回读，实场验证船体与瞬移。固定目标替身经 Projectile.poll 验证 25 ms 横穿、迟到及船体优先。纯几何与结构预设验证球距、跨页和滑轨。命令、排除项与红绿日志在 `.demo/observe/slice4/`，不含 PG、UE 和压力验收。

- `CollisionUpdates` 在安装点把不可变 world 放入对应 delta 事件。保留锚点所在拍的所有版本，上一拍以前只需末版。Scene 入场 marker 截断发布，Player 在同一拍按序处理已就绪的窗口、属性及后续事务。
- Player 和船体保留最近 12 个 60 Hz 实步，野怪保留最近 3 个 100 ms 实步，均为新到旧的 `{u0_us, u1_us, pos0, pos1}`。按 `valid_from_us` 排除生效前时间，静止也要发布零位移实步。禁止用空历史回填刚出生或重定位前的旧弦。采样时刻独立。身份与许可沿用原采样和接纳边界。船体仅提供蓝图球组，命中按实体阻挡结算。
- 球弹用同一扩展走廊覆盖 L0 装页与微格求交，按投影穿越盒面的时刻切段，分区求点盒距离平方首根。滑轨在启停点切段，转铰按外缘每微格弧长细分并沿用旋转外包盒。预制件保留一个驱动结算周期的积分步与前一段，写回或装页暂停后在唤醒时记录已冻结的静止区间。在 2.5 ms 小步的局部系内扫掠实体格，固定件仍归 canonical。运动快照不落盘。

#### 切片 4 复审修正

依据 Voxim Movement/MmoPrediction.h 的 StepTimeUsForTick、MmoPrediction.cpp 的恢复和预测调用、VoxelM1Client.cpp 的步首说明，以及 Native/src/movement.rs 的 step_server，tick K 是物理步首，发布 [K,K+1] 整数边界。沿用上文 TOI 与扫掠依据。连续覆盖不足时区分等待与历史缺失，只消费共同前缀。使用真实门、登船切点、合成历史缺口、机构尾段及穿甲余程作红绿对照。证据见 `.demo/observe/slice4-fix/`。

- 登船首步由 Scene 传递登船切点的座位坐标，后继实步沿甲板连续推进。玩家和普通野怪仅以各自运动规则给出的位移上界证明未确认尾段暂不可达，不能证明时停在实步末端。过期或内部缺口按 `projectile_history_gap` 记录，不跨过缺口。上界的适用条件见 Voxim Native/src/movement.rs 的速度裁剪与位移约束用例、Mob.Field 的移动倍率。突进可跨高差，不采用普通移动界。
- 活动机构以 World 唯一调度钟对服务器微秒的固定偏移确定已完成步末。实体弹先取共同截止，再在该时间范围内装页、求交和结算。穿甲保留降速可达的合法候选。接触取当步速度，追踪取实际推进终点，g5 只提供编号与生命时要求唯一身份，禁止裸编号替换候选。
- 实占活动格在局部相对弦上复用真球盒根。启停、显现和相对位移也用于滑轨吸收体与盾。所有实体弹参与船体阻挡，无伤害来源时不查询人物伤害许可。InfoWave 保持独立传播。旧冻结记录缺接触时间时只在存储读取处按历史采样时间归一。

### 切片 5 服务端实施与验证约定

- 依据 [PBRT 区间裁剪](https://www.pbr-book.org/4ed/Shapes/Basic_Shape_Interface)，弦段按 ShardBounds 有限平面中最早出口切分。先裁决源片闭端，再按过缝方向确定入口格。单写主按中心归属，扫体只裁决本片实占，禁止多片联合写入。InfoWave 保持原路径。
- 依据 [Gray / Lamport 的事务提交模型](https://www.microsoft.com/en-us/research/publication/consensus-on-transaction-commit/) 与 [OTP 信号顺序](https://www.erlang.org/doc/system/ref_man_processes.html)，只在弹体移交中由源片决定一次，目标预留不能提前激活，已决定后只能查决定和幂等提交。沿用文件日志、World 单写者与冷启在飞结构终止语义，不承诺分区期间非阻塞或跨停机补飞。
- 陨石复用 World 物理弹、真球扫掠、只读预热与 Edits 批次。以命中球心为原点，格心在闭球内才参与，预算取逐轴最多 floor(2r)+1 个格心的包围盒与外扩半个格子体对角线的球体积两个上界的较小值，最多 512 格。系统自然灾害按 Access 野外重击权限，普通主体沿用其保护区策略。命中事务通过 entries_after、shard_info 和结构化日志观察。
- 真实模块反例使用隔离文件 World、可控服务器时钟、正常编辑与发射入口。压实重启后核对入口与坑区冷热结果、同序终态、缝前墙、拒收与消息重放、途中加墙及保护区零半坑。WSL 在 voxel_region 运行 mix test --no-start --seed 0，明确排除 PG 依赖。共享页闸、活性和结构结算变更联跑既有用例，命令与日志放 .demo/observe/slice5/。


#### 切片 5 复审修正与反例

- 复现路径为 WSL /tmp/s5r 三个探针，原始日志见 .demo/observe/slice5-fix/red.log。补入仓内的反例使用文件 World、正式发射和编辑入口。只在传输边界截留投递，覆盖预备后任一端重启、源超时、重放及身份碰撞，核对接纳一次、存量与能量。复跑既有十文件（排除 pg），验证闭包、授权、几何通知与热账不回归。
- 参照 [事务预备记录](https://www.postgresql.org/docs/current/two-phase.html) 与 [OTP 定时消息](https://www.erlang.org/doc/apps/erts/erlang.html#send_after/3)，预备完成先写独立的 OverlayLog 预备检查点再回复，预备不占用可见事务序号。提交事务的到达收据优先于残留预备记录；目标以本地提交序号出生。只在决定之前允许超时中止，目标等待期仅重复查决定。对端确认后的历史用单调水位压缩，保留有未决缺口的部分，禁止以时间清除重放依据。
- 球体用真实球盒首触筛选单格邻环，缺少证据时向唯一邻片请求实际冷/热占有，无法覆盖须明确拒绝。完整坑球授权含空气、细分占用和守卫，实际修改与通知只指向实心子集。验收覆盖跨缝擦墙、他人空地和单微格 VXPD。


#### 切片 5 第二轮复审

按 §5 第 11 项，投射物采样任务只合并邻片只读请求。沿用 [PBRT 裁剪](https://www.pbr-book.org/4ed/Shapes/Basic_Shape_Interface) 与现有球盒求交的时间顺序，每枚弹先保留单格邻环内的可查前缀和首个环外时刻，按目标进程合并去重 XYZ 宏格。邻片只回答逐格占有，源片按各弹原时刻与本地接触比较。同拍越缝也要读前缘。接收进程消息跟踪验证每批每邻片一次请求。真实文件 World 测半径 1 m、初速 160 m/s 在 31.25 ms 球心 x=511 撞东墙，比较 50 ms 与 33+17 ms、热页、压实冷启及已推送邻环。WSL 日志见 .demo/observe/slice5-border/。

### 切片 6A 服务端实施与验证约定

仅升级 Hello 78 控制帧 41。Scene 在公共 tick 安装版本后，固定域复用该版本，流送船独占 CollisionStream 与 FIFO，生命周期随船。按 PlayerWire 的 1/4 tile 安全边距、速度和制动距离选相邻窗。用同一版本的 online::World::compiled_chunk（Voxim Native/src/online.rs）与 Parry 0.30.2 query::cast_shapes（本机 Cargo 源码 shape_cast.rs，单位时段平移、接触法向、允许脱离初始接触）对球心弦段求 TOI，旋转用二阶导数界补弦差。复用 Simulator.rigid_frame 的三轴角速度。沿用 OTP GenServer 串行所有权及切片 1 Gate 准备/Ready 顺序，Session 收齐同一 cut 才一次发布全员，预留船不可见。观察 Scene.observe_vehicles、Session.lookup_owners、可靠 Enter/State/Leave 与 Player.simulation_tick。
在 WSL 独占 ExUnit 世界、时钟和身体存储，mix test --no-start --seed 0 对照协议黄金、速度窗与制动、实核前拍加顶/侧墙、双人延迟 Ready、目标编号冲突和已有 Gate 链。证据存 .demo/observe/slice6a，UE 与吞吐验收另行执行。

前瞻默认 1 s、船体制动 60 m/s²，按每轴单步位移加匀减速距离倒推合法余速。该时间为可调设计预算，用于 30 m/s 在静态滞回带之前触发，尚无公网尾延迟验收。Player 使用自身 air_braking 与共享运动核 online.rs 的 constrain_travel。Parry 直接依赖沿用 Rapier 已锁定版本 0.30.2，查询 online::World 的共享几何；[OTP ETS insert/2](https://www.erlang.org/doc/apps/stdlib/ets.html#insert/2) 的列表插入提供整批可见性。测试用例由真实 Scene、GeneratedStore 和身体存储替身驱动，人工延后第二个 Gate 的 Ready。未对跨节点宕机恢复作出保证。

#### 6A 复审修正

依据 OTP 29 stdlib 的 gen_server.erl（handle_continue 在下一次收件前执行）及 Session 既有 spawn_monitor / pending_commits，在决定前由 Session 按整组绑定全员，在决定后把两次 Scene 操作交给一名受监视的提交进程。撤销先关闭目标预备成员与窗口，再由源恢复身体接触和 CollisionStream.attach 的游标重放。沿用 Gate 已发 Transfer 后失败关闭语义，不回滚客户端身份。预留阶段有界，固定域先验包络，目标流故障撤销。沿用 Hull 的确认域和分段剩余步长约束二次查询。以真实双 Scene、独立 Gate 替身和身体存储代次冲突验证取消、断线、部分激活不可见，检查源拍号、目标人数、窗口与可靠帧。命令及反例见 .demo/observe/slice6a-fix。
