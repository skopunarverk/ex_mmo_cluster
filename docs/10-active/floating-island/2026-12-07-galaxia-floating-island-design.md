---
status: active
subsystem: floating-island
created: 2026-12-07
owner: ex_mmo_cluster + Voxim
---

# 大规模定时移动浮空岛（Galaxia 公会本部）架构设计与实施路线

> **分类**：全局系统功能（跨服务端多体素域基础设施、权威调度、航道清障、混合领地权限与客户端双域 LOD 合成）。
>
> **状态**：`active`（2026-12-07 拍板并建双仓工作区 `feat/floating-island`；**F1–F6 核心能力与实机验证均已落地**：5 km 方案 A 浮空群岛 @ 3008 m、跨世界实时计距信标、岛内混合领地权限/认领政策、服务端接缝碰撞合并、客户端双域 LOD 合成渲染与双域重力物理着地已实测通过；残余生产接线项见 §5 末注）。

---

## 1. 产品目标与已拍板口径

为世界上最大公会 **Galaxia** 的本部建立一套可长期演化的浮空岛运行时能力，用户已拍板核心约束如下：

1. **体量与空间尺度（方案 A 浮空群岛）**：整体领地外接直径 **5 km**（`5000 m`，半径 `2500 m`），默认悬停高度 **3008 m**（约 3 km，严格 `16 m` 对齐，高悬云海之上）。形态采用**中央多岬主岛 + 9 座卫星浮岛 + 16 座成簇岩礁**，云峡疏密随板块分布变化。
2. **离散对齐移动**：
   - 不需要连续物理飞行或旋转；与昼夜时钟（`MmoContracts.WorldTime`）同源定时离散移动（例如每游戏日移动若干格，或沿路径点序列周期步进）。
   - **锚点严格对齐整数格网**：默认强制对齐到 `16 m`（`1 chunk`）整数倍（可配置为 `16 m` 或 `64 m` 区域倍数，不允许亚格或旋转）。
3. **直达大桥、断桥与航道清障规则**：
   - 大陆玩家可在主世界修建直达浮空岛的高空大桥，上桥过程中应从远景到近景（L5 → L0）**平滑逐步看到岛上真实内容**，并在桥头平滑踏上浮空岛。
   - **岛移走后，原大陆一侧的桥保留为断桥**（不随岛删除，下次岛巡航回到同一路径点时严丝合缝重新对接）。
   - **岛移向新路径点时，与新位置岛体包络重叠的主世界障碍直接拆除**（保障新落位空间洁净、杜绝两域实体重叠穿模）。
4. **岛内混合领地模式**：
   - 兼顾 **主城**（系统保留 `:reserved` 或 Galaxia 公会组织权限 `{:guild, org_id}`）与 **玩家领域**（公会成员/玩家个人领地认领）。

---

## 2. 证据优先决策：为什么采用「独立体素域 + 对齐锚点」

### 2.1 体量约束（排除“主世界内搬运体素”）

- 直径 `5000 m` 投影面积约 `19.6 km²`；若岛体平均厚度 `200–400 m`，宏格体量达 **40 亿–80 亿格**，覆盖 **2 万–4 万个 `64³ m` L0 region**。
- 若直接将浮空岛存为单一主世界 overlay 并在定时移动时擦除重写：单次移位将引发几十亿格写入、全部建筑/Prefab/附件/属性行重定位与全图 L1–L5 粗层雪崩重建，工程不可行。

### 2.2 工业界既有实践依据（`AGENTS.md` §2.2「证据优先决策」）

| 参考实践 | 核心思想 | 与本项目约束的对应与取舍 |
| --- | --- | --- |
| **Valkyrien Skies**（Minecraft Shipyard / Local Frame） | 将可移动体素结构隔离在独立的局部坐标系（Shipyard）中，块更新、光照、实体都在局部静态网格运行，通过局部↔世界变换矩阵映射外部可见与碰撞。 | **采纳“独立静态局部域 + 坐标变换”**；**舍弃任意旋转与 6-DoF 连续刚体**，因为用户只需要定时离散平移且网格对齐，从而消除非轴对齐碰撞与旋转网格开销。 |
| **Space Engineers / VRage Multi-Grid** | 每个独立结构是顶层 Grid 实体，拥有独立稀疏体素存储与局部写权威，渲染通过单份变换偏移提交 GPU。 | **采纳独立权威域（多 `VoxelRegion.World` 实例）与 GPU/ISM 整域偏移**；岛内编辑、热、液体、保护区完全复用既有 `VoxelRegion.World` 零特判。 |
| **Unreal Engine 5 LWC (`double` / `FDFVector`)** | CPU 使用 64 位双精度坐标，渲染按相机/相对原点提交以避免远距浮点抖动。 | **采纳**：Voxim 已经按 `FInt64Vector` / `double` 处理 canonical 坐标，外部域只需以相对观察点 $P_{\text{island}} = P_{\text{main}} - A$ 驱动现有 `FVoxelLodWorld` 并给呈现实例加整数偏移 $+A$，即可复用全部 L0–L5 管线与 Nanite ISM。 |

### 2.3 核心架构总览

```mermaid
flowchart TB
  Clock["MmoContracts.WorldTime<br/>全服唯一昼夜钟 SSOT"] --> Schedule["MmoContracts.FloatingIsland<br/>纯路径点/对齐锚点/包络与清障契约"]
  Schedule --> Coord["WorldServer.FloatingIsland<br/>定时移位协调者 & 航道清障编排"]

  subgraph MainDomain["主世界域 (world_id = 0)"]
    MW["VoxelRegion.World (main)"]
    MS["Scene(s) (main)"]
  end

  subgraph IslandDomain["Galaxia 浮空岛域 (world_id = 1)"]
    IW["VoxelRegion.World (galaxia)<br/>5 km 浮空岛 baseline + overlay + 混合保护区"]
    IS["Scene(s) (galaxia)"]
  end

  Coord -- "1. 到达换泊时刻：向主世界提交新包络清障事务" --> MW
  Coord -- "2. 广播新锚点 A(step) & 清障完成 seq" --> MS
  Coord -- "2. 广播新锚点 A(step)" --> IS
  MS <-- "桥头 3D 接缝：碰撞 chunk 注入 + 跨世界移交" --> IS

  subgraph Client["Voxim 客户端"]
    CW0["FVoxelLodWorld (active)<br/>P_active → L0..L5 + 碰撞 + 交互"]
    CW1["FVoxelLodWorld (external)<br/>P_ext = P_active ∓ A → L0..L5 只读渲染 (+A 偏移)"]
  end
```

---

## 3. 系统正交自查清单（开工前必过）

对照 [`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)：

1. **对外承诺的不变量与时间性维护**：
   - **锚点唯一性与对齐不变量**：任意时刻 `t_us`，所有节点对同一浮空岛配置算出的目标步骤 `step` 与锚点 `anchor`（16 m 对齐）完全一致；权威生效锚点 `active_step` 只有在**主世界航道清障事务持久化提交成功后**才推进，绝不出现“岛已经挪到新位置但旧障碍还没拆、两域体素重叠”的半态。
   - **时间性活性**：由 `WorldServer.FloatingIsland` 自己维护定时器与重启冷恢复对齐（对比 `WorldTime` 目标步与持久化已清障步 `applied_step`），不依赖外部一次性触发；客户端登录/重连时随会话快照一次下发当前权威锚点与下一次移动时刻，移动切换时走可靠广播。
2. **跨系统依赖（显式契约 vs 隐式假设）**：
   - 主世界与浮空岛两个 `VoxelRegion.World` **互不持有对方引用，不做跨 World 分布式事务**。
   - 清障由编排者 `WorldServer.FloatingIsland` 以 `:operator` 主体向主世界提交幂等清障批（带唯一 `clearance_key = {island_id, step}` 防重）；失败显式停留在旧 `active_step` 并打结构化错误日志，**禁止静默跳过清障直接切锚点**。
   - 客户端双域视图彼此只共享只读不可变 `anchor` 偏移，外部域绝不反向写入权威世界，也不参与另一域的编辑意图裁决。
3. **正交性核查**：
   - 浮空岛拥有独立 `VoxelRegion.World` 后，其 2D XZ `Protection` 与 `Climate` 天然与主世界正下方地面彻底正交，无需把全服 `Protection` 强行改复杂成 3D 八叉树索引即可零冲突共存。
   - 岛内仅需按 `protection.ex` 既有预留（`holder` 类型开放）增加 `{:guild, org_id}` 写权限模型与分区准入，不破坏既有单人认领和 `:reserved`。
4. **单域交互边界**：
   - 玩家在主世界桥上只与主世界体素交互；踏过桥头切入浮空岛域后只与浮空岛体素交互。视觉上两域全级 LOD 平滑可见，接缝处只读注入边界碰撞 chunk，保持写路径绝对单域。

---

## 4. 关键机制细则

### 4.1 定时路径点与对齐契约（Slice F1 落地）

- **时间源**：严格复用 `MmoContracts.WorldTime.at(t_us, clock_params)` 的昼夜日 `day` 与 `minute_of_day`（不另建日历）。
- **调度模式**（同一纯数据结构 `MmoContracts.FloatingIsland.Route` 表达，两种常见设定自然统一）：
  - **循环/往返路径点序列（`waypoints`）**：显式列出若干 `16 m` 对齐的 `{x, y, z}` 锚点，按 `interval_days`（如每 1 游戏日）与 `move_minute_of_day`（如每日 06:00，即 `360`）推进到下一路径点；支持 `:loop`（首尾循环）与 `:ping_pong`（折返往复）模式。
  - **定步巡航生成辅助**：若策划希望“每天沿路径挪几格（如 16 m / 64 m）”，可在构造路径点时用线性插值展开为对齐路径点序列，运行时只消费唯一一种 `waypoints` 契约（极简、零双轨）。
- **步号（`step`）定义**：
  - 给定配置 `start_day`、`move_minute_of_day`、`interval_days`：
    - 当 `day < start_day`（或 `day == start_day and minute_of_day < move_minute_of_day`）时 `step = 0`（停在 0 号起始点）；
    - 否则每经过 `interval_days` 个昼夜日，`step` 单调加 1。
  - 每个 `step` 唯一映射到 `waypoint_index` 与 `anchor = {ax, ay, az}`（要求 `rem(ax, alignment) == 0`、`rem(ay, alignment) == 0`、`rem(az, alignment) == 0`，默认 `alignment = 16`）。

### 4.2 岛体包络、断桥保留与航道障碍拆除

- 浮空岛在局部坐标系内拥有不可变的几何包络 `envelope = %{bounds: {{lx0, ly0, lz0}, {lx1, ly1, lz1}}, radius_m: r, shape: :cylinder | :box}`（默认直径 5 km → `radius_m = 2500`，局部半开盒包围整个倒锥底部到最高安全净空）。
- **离开旧锚点 $A_{\text{old}}$**：**不对主世界做任何删除**，原有直达大桥留在主世界原地成为断桥；当未来 `anchor` 再次回到 $A_{\text{old}}$ 时，断桥与岛体重新对齐。
- **落位新锚点 $A_{\text{new}}$**：
  - 障碍清障空间 = 新包络在主世界坐标系的投影 `clearance_box(envelope, A_new)`（可带外扩安全余量 `margin_m`）；
  - **关键优化**：主世界高空 `Y ≈ 800–1300 m` 绝大多数区域是纯空气，**绝不能逐格扫描几十亿空气格**！清障只扫描主世界与 `clearance_box` 相交的**非空 overlay 宏格、细化槽（refined）、Prefab 实例根树、附件与有限液/散体**，只把实际存在的障碍物置空（空气 `0`）并清理受影响实例树与附件；
  - 航道包络内如触及主世界某玩家的保护区：因为高空航道清障以 `:operator` 权威执行，允许直接清除处于新包络三维空间内的主世界障碍体素（只清包络内 3D 空间，不销毁下方地面的保护区记录与地面建筑！）。

### 4.3 岛内混合领地（主城 + 玩家领域）

- `VoxelRegion.Protection` 保持现有纯值结构与 256 m 桶索引，扩展点：
  1. 新增组织持有者 `{:guild, org_id}`（与既有 `{:character, cid}`、`:reserved` 并列）；
  2. `Access.authorize_cells/4` 增加可选角色组织上下文（如 `actor.guild_id` / 权限角色），使属于该公会的授权成员可修改 `{:guild, org_id}` 区域（或按配置：主城核心区用 `:reserved` 全员只读、公会公共区用 `{:guild, org_id}` 限公会授权成员编辑、外围玩家区开放个人 `{:character, cid}` 认领）；
  3. 岛内可划定“允许个人认领的合法区域/禁止在主城附近认领”，由既有的 `Claims` 规则门控，不污染主世界规则。

### 4.4 客户端直达大桥的渐进视觉与接缝体验（Slice F5–F6）

- 客户端同时持有两个 `FVoxelLodWorld`（主活跃域 + 外部可见域）：
  - 玩家在主世界桥上（位置 $P_{\text{main}}$）：外部域（浮空岛）以 $P_{\text{island}} = P_{\text{main}} - A$ 运行 `UpdateView`（L5 → L0 随爬桥距离自动渐进细化），渲染 ISM 统一施加世界平移 $+A$；
  - 玩家踏上浮空岛后（位置 $P_{\text{island}}$）：主世界成为外部域，以 $P_{\text{main}} = P_{\text{island}} + A$ 运行 `UpdateView` 并施加平移 $-A$（或始终保持渲染原点在主世界坐标、仅对浮空岛加 $+A$，避免切域瞬间整屏坐标跳变）。
- **接缝碰撞桥接**：当角色进入距浮空岛包络 `<= 64 m` 的接驳带时，服务端与客户端在移动碰撞层按对齐偏移 `±A` 将对面域的边界只读 chunk 碰撞体并入碰撞 world，直到角色跨过切域面完成跨 World Scene 移交。

---

## 5. 分阶段垂直切片路线（F1–F6）

| 切片 | 范围与可验证交付物 | 依赖 | 状态 |
| --- | --- | --- | --- |
| **F1** | 纯空间与路径点调度契约 `MmoContracts.FloatingIsland`（16 m 对齐、复用 `WorldTime`、循环/折返步进、双域坐标换算、3D 包络与清障空间计算）+ `VoxelRegion.Protection` 组织持有者 `{:guild, org_id}` 与 `Access` 授权扩展 + 完整算法/单元与权限测试 | 无 | **已完成** |
| **F2** | 服务端多 `VoxelRegion.World` 实例注册与路由（`VoxelRegion.WorldRegistry` + `WorldSupervisor` + `IngameController` 可选 `world_id` 寻址）+ 独立 5 km 浮空岛地形生成基底 Rust NIF `voxim_floating_island`（中央主城高台 / 外围领地丘陵 / 倒锥钟乳岩底 / 岛外 O(1) 纯空气剪枝 / L0–L5 递归表皮归约，零改动主世界 `voxim_worldgen`）+ `VoxelRegion.FloatingIslandStore` | F1 | **已完成** |
| **F3** | `WorldServer.FloatingIsland` 定时换泊协调器（复用 `WorldTime`、先清障后切锚点、失败停留旧位、订阅活性监视）+ `VoxelRegion.World.AirwayClearance` 主世界三维稀疏航道障碍拆除提交（只扫稀疏非空 overlay/refined/实例树/附件/液体，零扫空气，幂等回执，保留旧断桥与地面保护区） | F1, F2 | **已完成** |
| **F4** | 跨 World 传送信标（`WorldServer.FloatingIsland.beacon_directory/2`、`prepare_cross_world_beacon/3`、`commit_cross_world_beacon/3` 按实时锚点动态计距与读条、锚毁拒绝 `:beacon_lost`）+ 岛缘坠落/桥头滞回切域契约（`FloatingIsland.domain_transition/6`、`WorldServer.FloatingIsland.evaluate_transition/5`）+ 岛内主城 `:reserved` / 公会 `{:guild, org_id}` / `claim_policy`（禁认领主城半径 + 公会成员准入） | F2, F3 | **已完成** |
| **F5** | 客户端双域 `FVoxelLodWorld` 合成渲染（`AVoxelWorldActor` 外部域按相对观察点驱动 L0–L5 渐进细化 + `FloatingIslandRoot` 整数偏移、`-MmoFloatingIsland`、`Voxel.R5.IslandAnchor`）+ 3 km 高空 `LoadRadiusY` 与主世界 L5 宽视野（~14 km 大陆无洞俯瞰）+ `Ready` 队列闭合门控 | F3 | **已完成**（静态/动态锚点命令已落地；QUIC 实时推送锚点帧待接主链路） |
| **F6** | 服务端接缝只读碰撞 chunk 精确 16 m 偏移并集合并（`VoxelRegion.FloatingIslandSeam` + `FloatingIsland.seam_collision_query/5`）+ 客户端双域物理碰撞（`FloatingIslandCollision` 挂接 `Movable` `FloatingIslandRoot`、组件命名隔离、双域共同就绪才解冻防穿岛、双域 `AutoStep`、`Voxel.R5.Stand` 3 km 悬崖实机重力着地验证 `Grounded=1, IslandColBoxes=89`） | F4, F5 | **已完成（核心层与单机实机验收）**；待接生产多 World Scene 实时会话移交与双客户端联调 |

> **残余生产接线项（刻意与核心算法/渲染/物理拆开，不冒充已接公网生产链）**：
> 1. **QUIC 线协议锚点广播帧**：客户端已暴露 `SetFloatingIslandAnchor` / `Voxel.R5.IslandAnchor`，服务端 `WorldServer.FloatingIsland` 已维护订阅广播；后续在 Gate/Session 协议中冻结锚点下发帧即可把定时换泊自动推到在线客户端。
> 2. **跨 World Scene 在线会话移交**：`WorldServer.FloatingIsland.evaluate_transition/5` 与 `VoxelRegion.FloatingIslandSeam` 已就绪，待接入 `SceneServer.Movement` 跨 World 玩家会话切换与双客户端联调。

---

## 6. 测试矩阵（遵循 `Voxim/Docs/Testing.md`）

### F1 测试说明（当前切片）

- **契约与不变量**：
  1. `MmoContracts.FloatingIsland` 路径配置一次校验：非空路径点、全部路径点按 `alignment`（默认 16 m）三轴整除对齐、合法 `interval_days >= 1`、`move_minute_of_day in 0..1439`、合法 `mode in [:loop, :ping_pong]`、合法 3D 包络；非法配置在边界显式返回 `{:error, reason}`。
  2. 确定性定时步进：基于 `MmoContracts.WorldTime.at/2` 手算样例，验证起始日前停留在 step 0、跨过 `move_minute_of_day` 瞬间步进、`:loop` 与 `:ping_pong` 周期行为、`next_move_at_us/3` 与 `step_at/3` 严格自洽（下一时刻恰好步进 +1，早 1 微秒仍为当前步）。
  3. 双域坐标互换可逆性：宏格、chunk、region 及浮点坐标在 `local_to_main` ↔ `main_to_local` 往返严格恒等（含负坐标）。
  4. 3D 包络与清障判定：圆柱/盒形包络内障碍命中检测、离散移动后“旧锚点桥不在新清障区内（断桥保留）”与“新锚点航道内高塔/桥梁命中清障区（障碍拆除）”。
  5. `VoxelRegion.Protection` + `VoxelRegion.Access`：支持 `{:guild, org_id}` 持有者；所属公会成员凭公会身份获准编辑、非公会成员被拒 `:protected_region`；`:reserved` 保持全员角色不可写；既有 `{:character, cid}` 与野外逻辑零回归。
- **层次与依赖**：2.1 纯算法单测（不启 DB/World/网络）+ `VoxelRegion.Access` / `Protection` 现有回归测试。
- **不覆盖范围**：F1 不涉及多 World 进程启动、PostgreSQL 持久化、Rust worldgen kernel、QUIC 协议或 UE 客户端渲染（分别在 F2–F6 覆盖）。
- **执行命令（WSL Linux）**：
  - `cd apps/mmo_contracts && mix test test/mmo_contracts/floating_island_test.exs --warnings-as-errors`（11 passed）
  - `cd apps/voxel_region && mix test --no-start test/floating_island_f2_f3_test.exs test/floating_island_f4_f6_test.exs test/access_test.exs test/beacon_world_test.exs`（25 passed）
  - `cd apps/world_server && mix test --no-start test/world_server/floating_island_test.exs --warnings-as-errors`（3 passed）
  - Rust NIF：`cd apps/voxel_region/native/voxim_floating_island && cargo test`（9 passed）
- **客户端实机验证（UE 5.8 `VoximEditor`，`L_VoxelR6Demo`）**：
  - `Scripts/check_runtime_catalog.py`：`levels=76 parameters=24 collections=checked errors=0`
  - `Voxel.R5.Stand 0 3004 -1112 -22 -105`：角色冻结等待主世界与浮空岛双域碰撞 chunk 均就绪后释放重力，稳落于 3 km 悬崖草地（`Viewer=(1,3002,-1110)`、`Grounded=1`、`IslandColBoxes=89`、`MainInst=426640`、`IslandInst=247841`、`Ready=1`），截图见 `Captures/FloatingIsland/f6_grounded_on_3km_cliff.png`。

---

## 7. 地形精修与 Sekai 首都「帕尔明」+ 星环大教堂还原（已合入主线并实机验收）

### 7.1 浮空岛地形精修（`apps/voxel_region/native/voxim_floating_island/src/island.rs`）

- **悬崖与底部山脊重塑**：将柱状直崖与高频噪声替换为平滑渐变倒锥龙骨（主岛 `(1 - rho^1.55)^1.25`、卫星岛 `(1 - rho^1.50)^1.32`）叠加低中频斜向冲沟，消除崖壁垂直棋盘锯齿；
- **分层岩层地质**：自顶向下由 `Limestone(10)` 洁白崖冠、薄层暖色 `Sandstone(9)` 岩带、`Stone(11)`、`Granite(12)` 到深色 `Basalt(13)` 山根自然过渡，岩层波幅严格收敛于 `±8 m` 以保持 `uniform_rock_band` 与 `classify_region` 的 O(1) 剪枝精确性；
- **首都高原与教堂高台**：主岛中央形成平缓首都高原（`r <= 437 m, Y = 20 m`）与抬升 4 m 的「大教堂圣坛高台」（`r <= 92 m, Y = 24 m`），四向仪式大道平滑过渡，外围自然草坪在 `Grass(1) / Moss(3) / DryGrass(2)` 间柔和晕染；
- **单测验证**：Rust `cargo test` 9/9 通过，Elixir `floating_island_f2_f3_test.exs` 4/4 通过。

### 7.2 Sekai 首都还原与中央星环大教堂（`../Voxim/Docs/Prefab/tools/galaxia_capital/`）

- **真实 Sekai 数据源**：从 `sekai-cities-roads` Seed 42 `Standard` 级别首都 **帕尔明（Palmin，米辛政权，方格礼制城）** 导出完整城市拓扑（`sekai_capital.json`），包含 12 个命名坊区、弧形外城墙与 28 座棱堡塔楼、4 座双塔城门 + 南礼仪门、王城内堡与 9 座内堡塔楼、7 座公园、206 棵林木及约 1,450 栋欧式建筑；
- **中央 136 m 哥特式「星环大教堂」**（`cathedral.py`，中心 `(0, 24, 0)`，尖塔顶达局部 `Y = 160 m` / 世界 `3168 m`）：
  - 针对 Voxim `skin::reduce` 的 `2×2×2` 多数表决 LOD 归约特性，采用 **2–3 m 实体石砌壁体、3 m 实心铜/石板屋面与金脊装饰、2 m 双层飞扶壁、3 m 实体双钟楼（`Y = 128 m`）及实芯八角交叉采光塔与 136 m 铜金尖塔**，确保 L0–L5 全距离远景饱满无抽稀；
  - 包含三重尖券正门、13 m 南立面与 12 m 翼廊发光玫瑰窗、半圆形后殿、可步入拱顶圣坛与高祭坛，以及 4 组微体素 `.vxpd` 细部（高耸小尖塔、广场石灯柱、水晶喷泉、玫瑰窗星徽）；
- **生成与灌注产物**：`Content/TestOnly/CapitalCity/GalaxiaPalmin/`（`city.vxcity` 1.95 MB / 465,404 稀疏宏格 / 1,793 点位、68 组 `.vxpd`、清单 `manifest.json`），配套增量/全量灌注与双域预览服务 `seed_and_serve_galaxia.exs`。
- **客户端防护修复**（`Source/Voxim/VoxelRender/VoxelWorldActor.cpp`）：为缺少透明/树叶资产的测试地图补充 `CreateFloatingIslandComponent` 空网格回退至 `SurfaceMesh + FloatingIslandSurfaceMaterial`，并为无 `PropertyCatalog` 关卡补充默认 `512 units/macro` 液体满容配置。

### 7.3 UE 5.8 四视角实机验收（`L_VoxelR6Demo`，`galaxia@0,3008,0`，`seq=2071`）

1. `galaxia_cap_1_cathedral_hero.png`（`Voxel.R5.View -72 3084 -152 4 65`，`IslandInst=1,310,860`，`Ready=1`）：教堂 3/4 主视角，双钟楼、铜金三尖塔、玫瑰窗、三重尖券门、飞扶壁与黑白棋盘大理石高台饱满锐利；
2. `galaxia_cap_2_aerial_capital.png`（`Voxel.R5.View -260 3260 -360 -28 54`，`IslandInst=1,002,009`，`Ready=1`）：首都俯瞰全景，L2/L3 远景下大教堂轮廓坚挺完整，帕尔明弧形城墙、12 坊区、王城内堡、礼仪大道与卫星浮空岛及 3 km 云海层次清晰；
3. `galaxia_cap_3_cathedral_plaza_stand.png`（`Voxel.R5.Stand 0 3036 -86 30 90`，`LocalViewer=(-1,25,-89)`，`Grounded=1`，`IslandColBoxes=72`，`IslandInst=1,485,638`，`Ready=1`）：真实物理重力稳落于教堂圣坛大理石广场并仰望大教堂正立面与微体素玫瑰星徽；
4. `galaxia_cap_4_refined_cliff_vista.png`（`Voxel.R5.View -1650 3050 -1450 -10 38`，`Ready=1`）：精修后的白石灰岩崖冠、分层暖色岩带、平滑倒锥山根、绿意卫星群岛与脚下云海大陆。

### 7.4 V2 立体山城地形、方格街道规划与城外生态升级（已实机验收）

针对 V1 存在的「城内草皮空洞缺街道层级、地形偏平、城外材质单调」三项短板，完成全链路 V2 升级：

- **立体山城三级台地 + 环抱高山群峰（`island.rs`）**：
  - 城内形成三级显著高差：外城基准 `Y = 20 m` → 中央大教堂双层石砌扶壁圣台 `Y = 30 m`（`+10 m`，四向双段大理石阶梯与翠绿花台裙带，尖塔顶达局部 `Y = 166 m` / 世界 `3174 m`）→ 西北/北侧「王城内堡」独立岩石高丘 `Y = 34 m`（`+14 m` 悬崖石堡 + 皇家大阶梯坡道）；
  - 主岛北/东北/西北/东侧环抱隆起 `Y = 65..125 m` 雪冠高山岩脊与柔化阶地悬崖，大幅下调露岩坡度阈值（`max_diff >= 3..6` 依次裸露青苔岩/碎石/暖砂岩/石灰岩/花岗岩，峰顶 `Y >= 92 m` 覆雪），外圈卫星浮岛同样升级为非对称山峰地形；
  - Rust `cargo test` 9/9 通过（新增王城高丘 `Y=34m` 与北侧主峰 `Y>=75m` 断言），Elixir `floating_island_f2_f3_test.exs` 4/4 通过。
- **帕尔明「方格礼制城」街道网、石城铺装与城外生态（`generate_galaxia_capital.py`、`island_height.py`）**：
  - 城墙内 100% 铺装分区石材地坪（内环暖白石灰岩、东坊暖砂岩/鹅卵石、西坊青灰地砖），彻底消除建筑间草皮空洞；
  - 补齐 8–17 m 全 LOD 锐利三级街网（南北/东西十字仪典御道、内外双环大道、52 m 模数正交方格次街与宽化 Sekai 城门干道）、五大主题石砖广场（含御前大集市与南门迎宾广场）、七座石沿翠绿公园，以及沿街围合落位的欧式街区建筑群；
  - 基于与 Rust 逐位一致的 `island_height.py`，在城外铺设 5 条蜿蜒石砌官道与悬崖哨塔、4 片有机曲边金色麦田与风车庄园、及 1,744 棵高山松/云杉/橡/白桦/秋枫林木（总计 `1,100,096` 宏体素、`1,019` 成功 Prefab、`seq=1043`）；
  - 客户端 `VoximEditor` 增量编入 `InitializeFloatingIsland` 默认液体满容修复，实机近景含井水 Prefab 零崩溃。
- **UE 5.8 V2 四视角实机证据**（`L_VoxelR6Demo`，`galaxia@0,3008,0`，`seq=1043`，`Ready=1`）：
  - `galaxia_v2_1_aerial_capital.png`（`Voxel.R5.View -280 3280 -380 -28 53`，`IslandInst=759,563`）
  - `galaxia_v2_2_cathedral_and_street.png`（`Voxel.R5.View -78 3095 -168 3 64`，`IslandInst=955,587`）
  - `galaxia_v2_3_street_level_stand.png`（`Voxel.R5.Stand 0 3032 -208 18 90`，`LocalViewer=(-1,21,-211)`，`Grounded=1`，`IslandColBoxes=1,020`，`IslandInst=952,725`）
  - `galaxia_v2_4_mountains_and_citadel.png`（`Voxel.R5.View 380 3220 -240 -20 132`，`IslandInst=851,565`）
- **2026-12-08 Phase A + B + C 全栈接入与正式 `L_Qinglan` 真实 QUIC Hello 62 端到端实机闭环验收完成**：
  - **Phase A（正式主线协议与碰撞/视觉/信标无缝合流）**：
    - 协议步进至 **Hello 62**，在 Domain 1（`:control`）新增 `Session.FloatingIslandState`（kind `37`，67 B 大端布局：`identity + island_id + active_step + anchor_{x,y,z} + next_move_at_us + flags`，信任边界校验 16 m 锚点对齐、1..64 B UTF-8 与 `flags ∈ 0..1`）；
    - 服务端新增 `WorldServer.FloatingIsland.Boot`（由 `VOXIM_FLOATING_ISLAND_ROOT` 显式开关引导，缺省零侵入）、`SceneServer.Movement.FloatingIslandBridge`（无循环依赖 `world_server`）、`VoxelRegion.CollisionStream` 双域碰撞自动叠加（同步合并 16 m Rapier chunks 与 64 m 重标 L0 区域载荷，跨分辨率宏/微格无损融合；`restamp_payload/4` 对 VXR4 零解压、对 VXR5–VXRD 按精确微格偏移 `{dx*512, dy*512, dz*512}` 平移实例并剥离视觉专用 canopy）；
    - `GateServer.Session.Dispatch` 接入 `WorldServer.FloatingIsland.merged_wire_beacon_directory/2`，主世界与浮空岛信标经 `0x87` 统一按 `"galaxia:<id>"` + 实时 `world_core_m` 推送；
    - 客户端 `VoxelM1Client` 与 `VoxelWorldActor` 接入 `FMmoFloatingIslandState`，**不传 `-MmoFloatingIsland`** 即可自动初始化并平滑平移 `FloatingIslandRoot`，同时对岛包络内主渲染树剥离可视化以避免 z-fighting（保留全量 `FMmoCollisionHistory` 碰撞预测）。
  - **Phase B（定时换泊、航道清障、历史断桥与岛上玩家随岛共移）**：
    - `WorldServer.FloatingIsland.force_step/2` 复用完整 `AirwayClearance -> anchor advance -> subscriber broadcast` 管线；自动化集成测试 `apps/world_server/test/world_server/floating_island_phase_ab_test.exs` 与真实 `L_Qinglan` QUIC 实机双验证：换泊拆除新航道高塔、保留旧锚点直达大桥为断桥、岛上站立玩家实时随岛平移（实机 `Step 132 -> 133`：`[18.5, 3011.91, -1210.5] -> [1618.5, 3011.91, -1210.5]`，`grounded=1`，0 漂移不断线）。
  - **Phase C（863 m 六跨云端石拱天桥、卫星岛门户港与三座真实传送信标仪典台）**：
    - `Docs/Prefab/tools/galaxia_capital/skybridge.py` 构筑 144,396 宏格实体结构：南御门大道延伸段、南悬崖云端天桥北港广场 `(0, 14, -1000)`、863 m 六跨石拱高架桥与 5 座悬空石灯塔墩、南门户卫星岛登岛港 `(74, -38, -1860)`，以及 3 座真实 `MAT_ANCHOR_STONE (88)` 跨世界传送信标仪典台（`palmin_cathedral`、`palmin_south_gate`、`skybridge_gate`，已写入 `/tmp/galaxia-capital-v3/galaxia` `seq=1049`）。
  - **正式 `L_Qinglan` 实机视觉与协议证据**（`.demo/observe/galaxia-e2e/`）：
    - `galaxia_v3_1_qinglan_boulevard_foliage.png`（帕尔明南星环大道：真实 `LeavesMeshes` 阳光风摆林荫树、石砌街区与 136 m 中央大教堂正面）；
    - `galaxia_v3_2_cathedral_beacon_altar.png`（大教堂圣台：`TransparentSurfaceMesh` 彩绘玫瑰窗 + `palmin_cathedral` 发光信标祭坛 + 远景雪山）；
    - `galaxia_v3_3_cloud_skybridge_vista.png`（南悬崖天桥北港南望 863 m 六跨云端石拱桥与云海卫星群岛）；
    - `galaxia_v3_4_qinglan_skybridge_lookback.png`（云端天桥第 2 跨高空实站回望白大理石鎏金铜冠浮空拱门与主岛崖壁）。
- **青岚生产上线收口（2026-12-08）**：
  - **双 Scene peer 跨节点寻址**：`WorldServer.FloatingIsland.Boot` 启用 `register_global: true` 并向集群暴露可跨节点投递的 `main_world`/`island_world` PID；`SceneServer.Movement.FloatingIslandBridge.attach/1` 改用本节点 + `:global` 双级发现且安全规避远端 PID `Process.alive?/1`；`SceneServer.Movement.Player.finish_init/2` 在跨 Scene 移交导入分支重新绑定 `floating_island` 与 `CollisionStream`；`CollisionStream` 在 `node(island_world)` 上执行岛侧快照读取。
  - **Option A 公共免调谐登岛信标**：新增 `VOXIM_FLOATING_ISLAND_PUBLIC_BEACONS`（默认 `"skybridge_gate"`），在 `VOXIM_BEACONS_ALL_ATTUNED` 关闭的青岚生产环境下，所有玩家打开信标列表即可见 `galaxia:skybridge_gate`（`attuned: true`）并直飞云海天桥门港；`palmin_cathedral` 与 `palmin_south_gate` 仍保持到场调谐。
  - **数据包压实与青岚内存摸底**：`compact_galaxia_bundle.exs` 清理 256 个历史页版本并裁剪冗余 613 MB `overlay.log`，总目录由 **655.86 MB → 68.45 MB**（`pages.etf` 42.34 MB），冷启 `1.1 s`（`resident=0`）；装入大教堂最密 3×3×3 碰撞窗（27 个 L0 region）增量 **~950 MiB RSS**（`VmRSS=1193.8 MiB`, `VmHWM=1271.5 MiB`），配 `VOXIM_FLOATING_ISLAND_RESIDENCY_IDLE_S=180` 自动回收，适配青岚 `4600m` 容器与 `qinglan-memory-guard.py`。
  - **部署模板与备份**：`deploy/.env.example`、`deploy/README.md` 与 `deploy/upgrade.sh`（自动备份 `floating-islands` 目录）已补齐。

## 2026-12-14 · 群岛轮廓与岩根重塑

- 目标是保留首都三级台地、官道、信标和桥面坐标，消除十字山口与等距岛环。局部 XZ 按 2500 m 设计半径同比缩放，八字段配置、列折叠、材质与 NIF 契约保持不变。旧版形态与截图仅作历史记录。
- 依据 [FastNoiseLite 的独立多频坐标扭曲](https://github.com/Auburn/FastNoiseLite/blob/master/Cpp/FastNoiseLite.h#L325-L340) 与 [GPU Gems 3 §1 的密度场塑形](https://developer.nvidia.com/gpugems/gpugems3/part-i-geometry/chapter-1-generating-complex-procedural-terrains-using-gpu)，用现有确定性 value noise 位移局部坐标，再用隐式场组合海岬与裂谷。这里每列只有一个连续岩体，采用二维场加独立上下表面，避免三维体密度扫描，不能表达垂直重叠的孤岛或洞穴。
- 验证范围为默认种子下的 Rust 纯计算、真实 Store/NIF 与离线作者工具。先用方位半径差、南御道与双港全覆盖、斜桥净空反证旧地形，再核对地理包络和已有小配置剪枝等价测试。以 Rust 列采样对照 Windows 标量与向量化高度，检查 4K 源图、剖面和侧影。证据在 `.demo/observe/galaxia-shape-v2/`，不涵盖 UE 重导、服务器重灌或游戏内渲染。

### 地形契约与复测

- `island.rs` 先在默认尺度做两频位移，用倾斜椭圆并集伸出东西海岬，沿三道峡湾切入，岸边再叠 51 m 短波。东北、西北两片山体沿四条斜向官道局部降坡，南御道缓降至北港。主龙骨向北倾斜，西岬与东北各有次脊。岛礁按各自长轴、短轴、弯度和剖面生成，尖礁取折线棱面。16 是独立配置的礁体数，岸线噪声也会离出小块碎石。
- 主岛的蓝图外接半径为 1800 m。每块离岛只在长半轴的 1.25 倍内求值，中心距加该半径均小于 2436 m，连同蓝图一起按领地半径缩放，故对任意种子都在现有剪枝外接圆内。实测默认配置最远格水平半径 2334.14 m，北侧采样窗最高 Y=152 m，中心岩底 Y=-528 m，最深处 Y=-600 m。南御道轴线至 Z=-1059 m 收崖，北港 Y=14 m，南港中心 (74, -1878) 周围 36 m 顶面 Y=-38 m。桥轴 Z=-1800..-1120 m 左右各 48 m 全空。
- WSL 在 `apps/voxel_region/native/voxim_floating_island` 执行 `cargo test`，14 项通过，包含旧形态下失败的方位差与桥头测试、小配置剪枝等价、卫星岛长宽与包络测试。`cargo build --release` 成功。随后在 `apps/voxel_region` 执行 `mix test --no-start test/floating_island_f2_f3_test.exs test/floating_island_f4_f6_test.exs`，7 项通过。中途并行修改曾阻断编译，基于 `6f34e021` 加本次内核的隔离副本和最终工作区都已复测通过。两份 NIF 内核身份一致，SHA-256 为 `09381dc618e480b9e5a656c2d42809b669094e14bfe1a687f052d42cbce7bdc5`。
- 只读取证在 WSL 临时 crate 副本附加 `probe.rs` 测试，`cargo test observe_shape -- --nocapture` 导出默认领地闭区间的 25,010,001 列到 `shape.bin`。使用相同测试构建在 i7-13700F 上对比 `6f34e021`，各预热一次后取三次中位数。L4 `column_bounds` 的 [0,0]、[1,-2] 分别由 422、174 ms 变为 303、106 ms，L2 `generate_body` 的 [2,0,2] 由 177 变为 137 ms。仅代表这些离线样本，不代表整服性能。
- Windows 从服务端仓根运行 `python .demo/observe/galaxia-shape-v2/verify.py`，主岛 19,886 点和地图 6,250,000 个整数采样点均与 Rust 零偏差，25 个离岛中心也一致。五条官道覆盖的 24,258 个地面格全部落地，沿线相邻采样高差最大 1 m。实际桥体 845 排均未被地形穿出，三座信标已核对。运行同目录 `capital.py` 在临时目录生成 1,055 个实例，含 5 座岗哨和 12 个农庄设施，均已核对地面覆盖。城建和桥梁脚本无需调整。
- Windows 执行 `python ../Voxim/Docs/Map/tools/bake_galaxia_map.py` 重烘 `../Voxim/ContentSource/Map/T_Map_Galaxia.png`（4096×4096 RGBA）。已查看证据目录的 `top_map_preview.png`、`cross_sections_3d.png`、`oblique_3d.png`，旧同心圆与十字山口消失，双港落地，中跨可见连续云隙，岩底可见偏心主脊与分叉。三维图取自 Rust 列投影。上线前需重导 UE 贴图、按新基底重新生成并灌装匹配的 Galaxia 首都包，另行验收真实服务器与客户端。

### 2026-12-14 · 新基底重新灌注与实机验收

- 准备环境为 WSL Linux（OTP 29.1.2、Elixir 1.20.5）和 Windows UE 5.8。服务端主工作区 `mix compile` 成功，实载 NIF 内核身份仍为上节的 `09381dc6…bdc5`，Galaxia `content_version=eebc7d940f0e84c6`。本轮日志、验证脚本与截图统一在 `.demo/observe/galaxia-shape-v2/live/`（下称 `live/`）。两仓起点为 `5705f034`、`0c9c9ea6` 加本地改动，输入与客户端 DLL 的 SHA-256 见 `versions.log`。
- 地图作者化仅调用 `import_map_assets.py` 的 `import_textures()`，将目标列表限定为 `T_Map_Galaxia`。在第二个 UE 进程读回 4096×4096、`Distribution-only`、sRGB、`TC_EDITOR_ICON`、`TMGS_SIMPLE_AVERAGE`、`TEXTUREGROUP_UI`、`TF_TRILINEAR`、上限 4096、LOD bias 0，`DA_QinglanMapAtlas` 的浮空岛层 `galaxia` 指向该纹理。两次启动在 Python 执行前均有 `LogAutomationTest: Error: Condition failed`，脚本均退出 0。仅核验指定资产与引用，详见 `ue_map_import.log`、`ue_map_verify.log`。
- 初次全量灌注遇到 `:occupied` 后中止，独立展开 VCTY/VXPD 复现 37 个冲突实例（`bundle_rejected.log`、`audit-red.log`）。原因是作者工具先为预制件预挖，后续城墙、地坪和御道又覆盖了部分占位。按 [World.Prefabs 的空格接纳条件](../../../apps/voxel_region/lib/voxel_region/world/prefabs.ex) 和 Voxim `Docs/Prefab/tools/ortutol_city/test_city_bundle.py` 的最终包碰撞检验，改在全部地形和铺装结束、写出 spans 前按已接纳的实际宏格与微格占位统一预挖。保留 1,055 个实例与 73 个定义，未放宽服务端接纳条件。
- 重生的 `city.vxcity` 含 651,738 段、1,219,749 宏格，离线解包冲突清零。Rust 列高对照覆盖 1,639 棵宏体素林木、114,376 个农田格、24,185 个实铺官道格、12 处农庄设施与 5 座岗哨。Phase C 仅御道延伸段与岗哨基础相交的 49 格交给预制件（X=-3..3、Y=16、Z=-863..-857），桥体、双港和三处信标台保持原值。重复生成二进制相同，详见 `audit-green.log`、`final-check.log`。全量生成包含 `build_phase_c_cells()`，灌注脚本通过 `beacon_install` 注册信标，未执行旧档增量补丁。
- 灌注与压实使用 `seed_and_serve_galaxia.exs --seed-only` 及 `compact_galaxia_bundle.exs`，输入是正式 Playable 发布 `d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199`。25 批、592 个区域、1,055/1,055 实例、零失败，三笔信标事务提交于 1651–1653。压实前后 615.62 → 28.66 MiB，热窗验证补生成少量基底后归档文件合计 30,071,973 B（28.68 MiB），其中 `pages.etf` 21,157,844 B（20.18 MiB），无 `overlay.log`。切点 1653，压实阶段回收旧页版本数为 0。归档 `.demo/observe/galaxia-shape-v2/galaxia-bundle.tar.gz` 为 26,529,655 B，SHA-256 为 `48e507e9e318bbb4454c02bf5ededad434313ff9735cc75fe643f5810630a0e7`。
- `bundle_build.log` 记录压实进程及独立 `--verify-only` 两次 `ALL_CHECKS_PASSED`。独立进程冷启 9,731 ms，resident=0，VmRSS/VmHWM 为 209.6/219.0 MiB；大教堂 3×3×3 窗（27 个 L0 region、1,728 chunks）10,624 ms，seq=1653，VmRSS/VmHWM 为 1,107.2/1,178.1 MiB，RSS 增量 897.6 MiB，BEAM 613.0 MiB。仅作单次内存观察。Option A 对角色 999 返回 `skybridge_gate=true`、`palmin_cathedral=false`、`palmin_south_gate=false`。附加量子检查初次误将 VXP3 globals 当旧 ETF 行解码，改用 `VoxelRegion.World.Pages.decode/1` 读回 `material_units_per_micro=4096`，未改写任何页。

#### UE 5.8 双域实机取景（Test-only）

- 从归档解出独立的预览副本，WSL 的 `127.0.0.1:28490` 提供主世界 `b7c9dd0bb9e99712` 和 Galaxia，锚点 (0,3008,0)。客户端以真实 HTTP 区域加载和双域碰撞运行。固定机位用 `Voxim.R7.B3.ReplayInputs` 驱动，`Voxel.R5.View/Stand` 在就绪连续 30 帧后经 `FScreenshotRequest` 捕获真实游戏帧，飞行视角隐藏角色骨骼网格。未测试生产登录、QUIC、玩家移动、传送操作或分发包。
- 原始记录 `cold-main/` 保留主世界首次现烘导致 4 次 HTTP 120 s 超时、300 s 未就绪的失败。使用 `warm.exs` 按取景窗口向同一服务端串行读取 681 个三维 L4/L5 区域后另开客户端缓存。原关卡的 20000 自动登录失败，独立的 28490 区域流可用。`client.log` 中远景已就绪，但随后在广场收到有数量的格时触发 `VoxelLiquid.h:40` 容量断言。原 `L_VoxelR6Demo` 无属性目录，按 `VoxelWorldActor.cpp` 默认每微格 1 单位。依据 `Docs/Prefab/tools/ortutol_city/author_demo_level_mcp.py` 的关卡复制方法，用 `probe2.py` 将临时副本的交互组件绑定同一发布的 `DA_MaterialCoverageV1` 并清空未使用的登录地址。首次复制后立即重载触发 UE 旧世界回收错误，改为直接保存副本（`probe.log`、`probe2.log`）。原关卡未改，不能用于新包的近场验收。

四组记录分别见 `shots.log`（原关卡，回放中途断言）、`details-shots.log`（Playable 副本）、`wide-shots.log`、`bridge-shots.log`（同一副本的取景参数实验）。后两组临时把 L1/L2 加载半径设为 (4,3,4)、L3 设为 (3,3,3)，其余保持；仅证明细节带内的几何和接缝，不代表默认远景质量。下列 PNG 位于 `live/`，逐张目检，均为 1920×1080、双域 Pending=0/0、Ready=1，无黑帧。命令前缀为 `Voxel.R5.`，实例按 Main / Island 排列，最后两项读数为 Grounded / IslandColBoxes。

| PNG | 命令 | 实例 | 着地 / 盒 | 目检与限制 |
|---|---|---:|---:|---|
| live_1_aerial_archipelago.png | `View -810 4060 -1540 -34 62` | 363047 / 249478 | 0 / 0 | 多岬、切入的湾口、雪岭和散布的离岛清晰，城心塔尖在该距离不可辨 |
| city_detail.png | `View -412 3588 -698 -32 60` | 363047 / 380728 | 0 / 0 | 可辨街网与台地，远塔仍有简化 |
| live_2_coast_and_underside_roots.png | `View -1490 2808 1140 2 -37` | 362940 / 380097 | 0 / 0 | 崖冠、蓝灰与红褐岩带、偏心分叉岩底清晰，崖顶局部偏亮 |
| south_roots.png | `View -300 2828 -1680 -2 80` | 364307 / 362366 | 0 / 0 | 从桥下可见多根岩脊与悬礁 |
| live_3_skybridge_and_south_port.png | `View -570 3121 -1510 -12 7` | 364307 / 460034 | 0 / 0 | 两港之间桥面连续，云隙开阔，远景拱肋简化明显 |
| live_4_grounded_stand_vista.png | `Stand 0 3046 -86 28 90` | 369904 / 1021013 | 1 / 102 | 落至 LocalViewer=(-1,31,-89)，正对教堂玫瑰窗，脚部在画外 |
| cathedral_aerial.png | `View -255 3282 -358 -26 54` | 369904 / 916594 | 0 / 0 | 三塔、棋盘圣台、街区与雪峰同框 |
| arch_detail.png | `View -112 2980 -1570 1 38` | 367099 / 372983 | 0 / 0 | 近拱、灯墩可辨，远门楣局部呈悬浮状 |
| port_detail.png | `View -82 3004 -1760 -10 -33` | 367099 / 422789 | 0 / 0 | 南港门塔接入卫星岛，桥头无可见断口 |
| bridge_axis.png | `View -42 3076 -1045 -12 -79` | 367099 / 455037 | 0 / 0 | 实际画面为城向御道，远塔局部悬浮，不能作桥轴验收 |
| root_silhouette.png | `View -1990 2840 -1730 0 42` | 369513 / 272843 | 0 / 0 | 侧影高低不一，深根错落，未见圆盘底部 |
| bridge_wide.png | `View -452 3020 -1423 -4 -1` | 367099 / 777076 | 0 / 0 | 拱肋可见，前景尖礁遮住北段 |
| north_port.png | `View -92 3070 -1200 -14 55` | 367099 / 928357 | 0 / 0 | 北港接南崖与御道，可见首跨与桥台 |
| city_panorama.png | `View -385 3500 -574 -30 56`，FOV 112 | 367099 / 1258317 | 0 / 0 | 教堂、城墙、麦田、北侧雪岭与卫星岛同框 |
| plaza_feet.png | `Stand 0 3044 -95 3 90` | 367099 / 1809663 | 1 / 102 | LocalViewer=(-1,31,-98)，角色脚底与平台贴合 |
| six_spans_east.png | `View 496 3052 -1440 -7 -177`，FOV 100 | 363490 / 722366 | 0 / 0 | 六跨、五座中间灯墩和两端入口同框，云下可见主世界远景边缘 |
| six_spans_west.png | `View -480 3120 -1548 -13 12`，FOV 100 | 378092 / 792708 | 0 / 0 | 西侧反看桥面、南门户岛与主岛，桥头衔接连续，未见桥面穿山 |

结论是新包、资产引用、双域取景及 Playable 量子下的广场站立已验证。默认远景存在细长结构丢失或看似悬空的现象，不能把扩大细节范围的取景当作该问题已修复。未拍摄可选的青岚地图界面。临时关卡已移出项目，留在证据目录。UE 退出、WSL 预览 PID 51438 收到 SIGTERM 后消失，28490 不再监听。预览阶段 Windows UDP 采样 104–114，结束 107，见 `udp.jsonl`。

#### 复现入口

以下从服务端仓根执行。复跑需用空证据目录及独立临时根，保留原始记录；脚本中的 `live/` 和 `/tmp/galaxia-shape-v2-*` 路径对应本轮。UE 命令的 `$ue` 为不含扩展名的 `C:/Program Files/Epic Games/UE_5.8/Engine/Binaries/Win64/UnrealEditor`，`$v` 为 `D:/hemifuture/Voxim`，`$o` 为上述 live 绝对路径。

1. Windows PowerShell 执行 `& "$o/asset.ps1" $ue $v $o`，随后 `python "$v/Docs/Prefab/tools/galaxia_capital/generate_galaxia_capital.py" --plan-png "$o/plan.png"`。从 WSL 运行 `bash .demo/observe/galaxia-shape-v2/live/shape.sh` 生成对照列，Windows 运行 `python "$o/audit.py"` 和 `python "$o/check_final.py"`。
2. WSL 执行 `o=.demo/observe/galaxia-shape-v2/live`、`source "$o/env.sh"`、`mix compile`、`bash "$o/build.sh" >"$o/bundle_build.log" 2>&1`。归档解包校验可独立运行 `mix run --no-start /mnt/d/hemifuture/Voxim/Docs/Prefab/tools/galaxia_capital/compact_galaxia_bundle.exs --verify-only /tmp/galaxia-shape-v2-bundle/galaxia`。
3. WSL 以 `timeout -k 20s 1500s bash "$o/serve.sh" >"$o/server.log" 2>&1` 启动预览；另一 WSL 终端设置同一 o 与 env，确认 `/health` 后用 `mix run --no-start --no-compile "$o/warm.exs" "$o/cold-main/views.json"` 预热。Windows 使用 `& "$ue-Cmd.exe" "$v/Voxim.uproject" "-ExecutePythonScript=$o/probe2.py" -NoP4 -NoAutoSave -Unattended -NoLiveCoding -nosplash` 创建临时 Playable 副本；执行 `python "$o/details.py" run "$o/details-input.json"`。要重现补充机位，以相同 UE 命令执行 `wide.py` 后分别运行 `python "$o/wide-shots.py" run "$o/wide-input.json"`、`python "$o/bridge.py" run "$o/bridge-input.json"`。结束时 `bash "$o/stop.sh"` 并移出本次创建的 `Content/TestOnly/L_GalaxiaShapeV2Probe.umap`。原始远景的 `live.py` 仅供查看参数，原关卡在近场会触发上述断言。
