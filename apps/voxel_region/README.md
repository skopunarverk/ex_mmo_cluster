# voxel_region：体素世界的唯一真值

本应用拥有 Voxim 体素世界的权威状态：地形、细化格、附件、预制件实例、有限液体、温度与损伤等属性，以及受保护区域。
世界的真值 = **基底**（按世界生成规则在线生成或离线烘焙的 region 载荷）⊕ **overlay 日志**（之后每一笔已提交的修改）。
所有修改都经同一个进程 `VoxelRegion.World` 提交；其他进程拿到的都是它派生出来的只读视图。

本文件只描述**当前结构**。演进过程与执行记录见 [变更与执行记录](../../docs/10-active/voxel-authority/voxel-region-change-notes.md)
和各专项的 execution-plan。

## 怎么读这个应用

1. 本文件：应用由哪些部分组成、各自负责什么。
2. [World 子系统](lib/voxel_region/world/README.md)：一个请求在 World 里怎么走、各子模块管什么、必须守住的不变量。
3. `VoxelRegion.Access`（`lib/voxel_region/access.ex`）：谁能改世界，一张表列全。

## 进程与启动

```mermaid
flowchart LR
  subgraph authority[权威节点]
    App[Application.start] -->|同步等待| Bake[Bake：col_bounds.vxb + L3–L5 .vxshard 基底]
    App --> World[VoxelRegion.World]
    App --> WSup[WeatherSupervisor / rest_for_one]
    WSup --> PG[":pg :voxim_weather_pg"]
    WSup --> Weather[VoxelRegion.Weather]
    Weather -->|原子写| ETS[":voxim_weather_state ETS"]
    World -->|冻结窗口和有序增量| Feed[CanonicalFeed]
    World --- DB[(PostgreSQL：overlay 日志与页表)]
  end
  subgraph scene[Scene 节点]
    Stream[CollisionStream：每个角色一条]
    PG2[":pg :voxim_weather_pg"]
  end
  Feed --> Stream
  PG <-->|分布式同步| PG2
```

- 配置了 `:root` 的节点是**权威节点**：先跑完 `Bake`（基底未齐全前应用不完成启动，依赖它的 Gate 不开始监听），
  再启动 `World`。
- Scene 通过 `World.canonical_snapshot_and_subscribe/5` 接收指定 XYZ 盒的冻结快照及后续事务。换窗可能单独交付属性，流的游标和事务序号分别计数。退订可等待 `World.unsubscribe_canonical/4` 的回执。区域字节走 `World.serve/2`。
- `2e7a68ed` 已退役独立区域副本及其私有保留定时器。`World.canonical_deltas_after/2` 和 `World.entries_after/2` 分别以 `:before_world_prefix`、`:cursor_expired` 拒绝早于已发布前缀的游标。发布期间新接纳的提交仍在后缀内。

## 模块地图

| 分组 | 模块 | 负责 |
|---|---|---|
| 权威 | `World` 与 `world/` 下的子模块 | 唯一写者：接请求、装页、裁决、提交、模拟推进。详见 [World 子系统](lib/voxel_region/world/README.md) |
| 授权 | `Access`、`Protection` | `Access` 定义谁能做哪类动作、能改哪些格；`Protection` 只回答“这格归谁” |
| 基底来源 | `GeneratedStore`、`SekaiStore`、`SekaiAtlas`、`SekaiNative`、`ColumnBoundsIndex`、`BaselineShard`、`BaselineCacheLru`、`FileStore`、`Native`、`Bake`、`AssetPack` | 读取离线烘焙的 L3–L5 线性分片（`.vxshard`）与 `col_bounds.vxb` 紧凑列边界索引，L0–L2 按需在线生成并落有界磁盘 LRU；支持 Sekai `.vxatlas` 宏观图集（有界内存 LRU）+ 局部合成；`Bake` 是启动就绪门 |
| 持久化 | `OverlayLog`、`LogProjection`、`ParcelCodec`、`PageArchive` | 事务日志的追加、回放与空间投影；静态城市/POI 地块 `.vxparcel` 紧凑编码与 PG 冷页 `.vxarchive` 两阶段归档/回迁 |
| 派生视图 | `CollisionStream`、`CollisionSource`、`CanonicalFeed`、`PropertyObservation` | 给 Scene 与客户端的只读投影；不持有世界真值 |
| 几何与内容 | `Prefab`、`Attachments`、`RefinedSlots`、`Structure`、`Reducer`、`EpochChunk`、`Blueprint`、`EditBounds` | 预制件、附件、细化格与粗层规约等纯计算 |
| 物理 | `Thermal*`、`Liquid`、`Phase`、`Combustion`、`Transform`、`Circuit`、`DCNetwork`、`Climate`、`BodyContact`、`Damage`、`ParameterEvolution` | 热、液体、相变、燃烧、电路与损伤规则；纯函数或可丢弃的派生缓存，结果由 World 提交 |
| 坐标 | `Spatial` | 宏格 / 微格 / region 尺寸、最大层级与 `region_of/1` 的唯一定义 |
| 天气 | `Weather` | 全服权威天气进程（由 `:rest_for_one` `WeatherSupervisor` 与 `:pg` 同子树监管，与 `World` 解耦）：基于 `MmoContracts.ServerTime` 推帧，经 `:pg.monitor` 向全部在线与新入 Scene 有序推送，同步原子写入应用级只读 ETS `:voxim_weather_state` 供 `sample_at/3` 无锁查询；支持不冻结未覆写字段的局部 GM 覆写（`set_override/3`、`clear_override/2`）与 `status/1` 观测 |

## 载具运行时

[VoxelRegion.Vehicle](lib/voxel_region/vehicle.ex) 是服务端调用入口。用 `catalog/0` 和 `spec/1` 选择内置载具，也可用 `compile_grid/1` 编译本地网格，或用 `from_assembly/2` 给主线装配的实体宏格指定角色。调用者串行保存 `new/2`、`command/2` 和 `step/2` 返回的状态，拒绝时保留错误元组里的回执。用 `snapshot/1` 查看乘员、席位、控制设定、位姿、实际动力与毫焦账。

[能源分层](../../docs/10-active/magic/2026-12-25-weak-electric-and-magic-first-tiering.md)下，飞空艇靠热浮力、履带车靠蒸汽轴功，直流支路只做低速辅助。截击机、涵道艇与浮舟共用聚灵石回补与推进结算，浮舟另锁定负势解除额度。左右频道 `port_switch` / `starboard_switch` 对应热机的电闸或魔导艇的控阵，沿用舵位和近身权限。查看 `anima_propulsion_w`、`anima_remaining_j`、`ledger_mj.anima_propulsion_mj` 和 `ledger_mj.steam_work_mj` 可区分推进来源。

传入 `world_bridge:` 可启用真实宏格地表和质量耦合。[WorldBridge](lib/voxel_region/vehicle/world_bridge.ex) 接收完整宏格映射或从 World 只读一次半开 XYZ 盒。调用方应覆盖运动路径与作用半径，空列按深谷处理。未传入桥时沿用演示地形。Scene 通过载具入口驱动与复制，桥本身不写回世界，见[分阶段设计与验证](../../docs/10-active/vehicles/2026-12-13-universal-vehicle-control-and-mainline-design.md)。

## 质量耦合与径向阻尼的离线计算

`Magic.MassCoupling.sample/3` 按 [WB-PROP-antigravity-v3](../../../TheWorldBook/docs/worldbuilding/decisions/2026-12-13-magic-antigravity-v3.md) 和[卷一第四章](../../../TheWorldBook/src/Volume1_WorldBasics/chapters/Chapter4_ObservableLaws/chapter4.typ) 求单元与一组普通质量微元的缓变响应。输入为同一时刻、同一坐标系的点位置与点速度，调用方提供刚体归属、互不重复的质量采样和力矩参考点。单元安装处承受的力含同体作用，刚体合力与力矩只计外部作用。势能、最低解除留存和耗散功率按单元分别结算，多单元组合时先逐个算留存再求和。

取径向相对速度的做法可对照 [LAMMPS 的成对阻尼](https://docs.lammps.org/pair_dpd.html)。这里只采用相对速度投影与成对反作用，权重、带符号的势和独立阻尼按世界书计算。重合且共速的微元按零阻尼处理。重合点有相对运动且阻尼开启时，当前作用律缺少径向定义，显式拒绝该采样。结果使用 SI 浮点量，适用范围为给定参数下的一次计算。时步积分、整数能量入账、储备可用性、地形选样与过载裁决留给调用系统。保留符号 `cpl.mass` 的拟态自身质量语义与此处对普通物质的吸斥分开。

从 `apps/voxel_region` 在 Linux 执行 `mix test --no-start test/magic_mass_coupling_test.exs --seed 0`。T0 纯函数用手算质量对、能量差、同体抵消、力矩及平坦半空间解析解验算。无需启动 World、数据库、网络或 UE，测试结果在 ExUnit 标准输出。本接口独立于线上目录和浮空岛调度。

在同一目录用 `MIX_ENV=test iex -S mix run --no-start` 可复核一次快照。下例的排斥力为 12 N，阻尼力为 −9 N，平台与地面分别受 +3 N 和 −3 N，瞬时生热 18 W。

```elixir
unit = %{body: :platform, position_m: {0, 1, 0}, velocity_m_s: {3, 2, 0},
         radius_m: 2, q_j_kg: 4, b_per_s: 2}
mass = %{body: :ground, position_m: {0, 0, 0}, velocity_m_s: {0, 0, 0}, mass_kg: 4}
VoxelRegion.Magic.MassCoupling.sample(unit, [mass], {0, 0, 0})
```

### 沿竖直导轨验证运动与能量收支

在 `apps/voxel_region` 运行 `MIX_ENV=test mix run --no-start bench/mass_coupling.exs`。该离线入口读取现有目录，用 `Magic.Structure` 结算供能和终止，`VerticalMotion` 只根据给定的力、势能与热功率推进运动。输出包含下方排斥、上方吸引及热过载三组 JSON 轨迹。[试验边界与复跑方法](../../docs/20-archive/magic/2026-12-13-mass-coupling-motion.md) 列出供能夹具、时间口径与能量验证。

### 实体装配与离线试飞

`Assembly` 从已编译预制件与部署物性目录求质量、质心和完整惯量。`RigidMotion` 推进质心与姿态。`Magic.CouplingProgram` 只在内存提供吸斥与阻尼的试验 IR。`CoupledAssembly` 连接材料挂点、独立驱动和刚体载荷，复用 `Magic.FieldEnergy` 的建场与供能入口。

使用 [Voxim 的独立 R0 工作台](../../../Voxim/Docs/Gameplay/IslandWorkshop.md) 在本机编辑并回放，或在本目录执行 `mix test --no-start test/coupled_assembly_test.exs test/workshop_flight_test.exs` 复核。试验独立于 Galaxia 调度与正式目录。物性来源、部署路径、失效条件和共用运动内核测试见[验证记录](../../docs/20-archive/magic/2026-12-13-player-assemblies.md)。

## 坐标与分页约定

- 一个**宏格**是 1 m³，坐标是整数 `{x, y, z}`（Y 向上）；一个宏格可细分成 `Spatial.micro_resolution/0`³ 个微格。
- 一个 **region（页）**是 `Spatial.region_size/0`³（64³）宏格的 core；载荷另带 1 格邻环。
- 层级 L0 逐宏格，Lk 每格覆盖 2^k 宏格，到 `Spatial.max_level/0`（L5）为止。L1 以上由 L0 逐级规约而来。

## 观察入口

- `VoxelRegion.World.stats/1`：缓存、页表、驻留、模拟进度的计数（不扫描数据）。
- `VoxelRegion.World.residency_status/1`：页驻留与退休状态、阻退原因、工作集窗口内待退休页数（`idle_pages`）、
  需求集合求值次数（`evaluations`）与最近一次求值耗时（`evaluate_us`）。
- 结构化日志 `voxel_page_retire pages=… resident=… idle=… published=…`：本轮退休页数与仍在工作集窗口内的无需求页数。
- `VoxelRegion.World.admission_status/1`、`simulation_windows/1`：请求接纳队列与模拟窗口。
- 结构化日志：`voxel_region transaction`（每笔提交）、`world_access_denied`（授权拒绝）、`voxel_page_retire_blocked`（退休被阻）。

## 授权：谁能改世界

“谁（主体）能做哪类动作、能改哪些格”只在 `VoxelRegion.Access` 定义，该模块文档里一张表列出全部规则。
World 在 `handle_call` 入口对每个请求调用 `Access.admit/1`：消息未登记或主体无权时直接拒绝，并打一行 `world_access_denied`。
原始格编辑（`apply_edit/4`、`apply_edits/3`）显式携带主体：玩家会话的 `{:character, cid}` 一律 `forbidden`；
创世 NPC 的 `{:genesis, cid}` 受保护区约束；运维默认 `:operator`，不受保护区约束。

新增 World 消息时，必须在 `Access` 的 `@messages` 里给它选一个动作类，否则 `test/access_test.exs` 变红。
设计见 [统一授权设计稿](../../docs/10-active/cross-cutting/2026-10-30-server-authorization-design.md)。

## 已知限制

- 正式世界（`GeneratedStore`）页退休不再由全局哨兵阻断：仅由真实活跃物理域（热域节点、通电/带源电路、进行中相变/燃烧/产物等）决定页驻留；纯自然基准页无玩家或物理活动覆盖时可正常退休。


## 回归验证

在 Linux 的本目录执行 `mix test --no-start --max-cases 1 --seed 892877`。使用独占的 PostgreSQL 测试库和 CI 锁定的 Voxim 样本。文件日志测试在世界参数中显式选用独立角色账，重启复用同一组参数。R5 测试仍以 PostgreSQL 保存空间日志和页表。注册表、动态监督树和读者随 [ExUnit 用例](https://hexdocs.pm/ex_unit/ExUnit.Callbacks.html#start_supervised!/2) 清理。

- `floating_island_f4_f6_test` 以协议 `Codec.restamp_payload/4` 的 VXRE、VXRF 边界拒绝跨域重标。`prefab_test` 通过 [Enum.uniq/1](https://hexdocs.pm/elixir/Enum.html#uniq/1) 保留首次出现顺序，根锚、Fine 锚和实际占用合并后每个宏格只校验一次。混合件按裁决范围拆卸，付费回收用真实角色放置。
- `protection_identity_test` 与 `climate_zone_world_test` 保留 1b2a10c8、d6695e86 的原始散列。d3452ed0 开始，旧目录补齐默认物品后用有效字节标识属性行。先校验源 SHA、有效字节和每行身份，再仅还原行的源摘要。原来的温度、燃料、液量和热账投影逐位比较。
- `world_test` 保留压实及重启前后的整包字节判定。L1 样本的两条路径曾把相同的 593854 字节正文压成 1322 和 2287 字节。[zlib 压缩参数](https://www.erlang.org/doc/apps/erts/zlib.html#deflateInit/6) 会影响输出。粗层统一用原生编码后比较预算，L0 与细节替换共用协议编码器，压缩流前缀只能为同一编码器提供预算下界。

### InfoWave 快传和慢展开（目录 v7）

按[统筹决策 §3](../../docs/10-active/cross-cutting/2026-12-23-unified-highspeed-and-infowave-design.md)与[第七维多阵与发射三元决策稿](../../docs/10-active/magic/2026-12-23-multi-circle-and-volley-arrays.md)发布目录 `f4f248beebf05f0d13f2cfa5557ac4b20a4c85c4445c437313a74360c60a4aa1`（43 符号 `0..70`、49 预设，含 `anchor.halo` / `anchor.sphere`），空气衰减 0.0035/m，旧 v6 与旧 v7（`f49caac7...` / `879e4f6d...` / `34c6d990...` / `5d69455f...`）离线迁移均指向该摘要。Hello 77 的 72/73 只查本片首面，只有合法 `move.transmit` 可用 500 m 取点，普通射程 30 m、形成域 6 m 和工具距离 8 m 不变。高温结构（`e_th_mj > 0`）按 `e_op_mj` 与 `e_th_mj` 占比同步承担传播衰减；远传自然终止热爆与常态热拍共用 `reserve_burst_mech` 机械功预留。World 在发射时记录初始装载，抵达时冻结计划，按当前锚和权限推进并沉积。累计应付额用 [Elixir 整数除法](https://hexdocs.pm/elixir/Kernel.html#div/2) 实现非负数四舍五入，区间差在任意分段下都闭合。沿用 [PBRT §11.4 的网格 DDA](https://pbr-book.org/4ed/Volume_Scattering/Media) 和 Damage 的有序微格区间，按段中点读邻域。普通过境影响由 World 交下一热拍消费，与有权干预场分账。

在本目录用 WSL 执行 `mix test --no-start test/magic_infowave{,_world}_test.exs test/magic_ir_test.exs --seed 0`。ExUnit 输出目录与纯值结算结果，独立 World 由测试时钟驱动，使用发布预设施法，核对阶段投影、挖锚终止、双向过境、区间实付与整数账。300 m 用例从冷文件页查询首面，复用其身份编码 0x82，按 50 ms 推进至点亮，检查账差。不涉及数据库或客户端。

### 冷启动元数据

[OTP 的 binary_to_term/2 安全选项](https://www.erlang.org/doc/apps/erts/erlang.html#binary_to_term/2)要求原子已存在。
日志和压实全局行共用 `OverlayLog.term/1`，由它预载持久字段与枚举的定义模块（服务锚点来自 `MmoContracts.Services`），
避免依赖应用启动顺序。未知原子仍拒绝解码。回归用例见 `test/overlay_log_cold_test.exs`。

### 并发冷生成

[OTP ETS 的 insert_new/2](https://www.erlang.org/doc/apps/stdlib/ets.html#insert_new/2) 只原子地争用同一个表键，
不覆盖锁外的文件查找。GeneratedStore 取得区域锁后重新读取已发布载荷，只有文件仍不存在才调用生成器。
复用已有载荷时沿用相同的身份校验与缓存访问记录，跨进程发布冲突仍按硬链接结果处理。

## 城市包

CityBundleStore 从版本目录按完整 XYZ 读取 VXR4，边界内缺失返回错误。首笔微格后像由 World 在空日志时提交，此后走已有页与日志恢复。VXF1 只用于客户端视觉。见[城市包作者入口](../../tools/ortutol_world/README.md)。
