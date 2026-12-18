---
status: active
subsystem: cross-cutting
created: 2026-12-17
owner: ex_mmo_cluster + Voxim
---

# 模块化可插拔多世界与高自由度沙盒架构设计（`WorldProfile` + `WorldInstance`）

> **分类**：全局系统功能（跨 `mmo_contracts` / `voxel_region` / `scene_server` / `world_server` / `gate_server` / `Voxim` 客户端的多世界契约、模块插拔、参数调优与实例隔离）。
>
> **状态**：`active`（2026-12-17 草案拍板；S0–S3 已在独立分支 `dyzdyz010/modular-sandbox-world-profile` 落地并通过双端实机与独立审计整改；S4–S5 待后续切片推进）。

---

## 1. 背景与产品目标

当前服务端已经具备多 `VoxelRegion.World` 并存的初步能力：
- [`VoxelRegion.WorldRegistry`](../../../apps/voxel_region/lib/voxel_region/world_registry.ex) 通过 `Registry` + `DynamicSupervisor` 支持按 `world_id` 动态启停独立体素世界；
- [`WorldServer.FloatingIsland.Boot`](../../../apps/world_server/lib/world_server/floating_island/boot.ex) 已落地长期独立世界（`"galaxia"`）；
- [`VoxelRegion.CityPlan.Sandbox`](../../../apps/voxel_region/lib/voxel_region/city_plan/sandbox.ex) 已验证按需拉起隔离临时世界、零污染活世界数据库与空闲超时自动销毁；
- [`VoxelRegion.World.Catalogs`](../../../apps/voxel_region/lib/voxel_region/world/catalogs.ex) 与 [`VoxelRegion.ParameterEvolution`](../../../apps/voxel_region/lib/voxel_region/parameter_evolution.ex) 已支持按世界注入目录并在线热调材料/热/液体/工具参数。

但目前多世界能力仍绑定于**单一主世界（MMO 社会规则）+ 特化挂件（浮空岛 / 城规预览）**。若要让创作者像沙盒平台（如 S&Box / GMod / 物理造物房）一样自由创建、配置并拉人游玩独立世界，必须解决三个根本矛盾：

1. **MMO 束缚 vs 沙盒自由度**：主权领地、公会战、城市审批、订单簿市集、货币账本、防刷料、拟真饥饿伤病等 MMO 社会规则属于“主世界官方玩法”，**不是所有世界的必需品**，必须能按世界彻底剥离。
2. **模块隐式耦合 vs 显式可插拔**：现有系统存在部分模块无条件常驻（如 `Scene` 必启 `Mobs`、`Player` 必跑完整 `Body` 并直连 PG）、配置隐式回退 `Application.get_env`、跨世界切换特判浮空岛等问题。
3. **高自由度 vs 集群安全边界**：允许创作者自由调整物理、重力、材料参数、无限供料、机关/载具与一键炸图重置的前提，是**账本硬隔离、算力/内存配额与单世界故障隔离**（单世界玩崩只重启该实例，绝不波及主世界或其他房间）。

**最终架构定位**：
> **主世界（`"main"`）不再是硬编码的唯一形态，而是运行在同一套多世界底座上的“官方第一方旗舰配置（`:mmo` Profile）”；任意沙盒世界只是挂载不同模块开关、规则与参数的平等 `WorldInstance`。**

---

## 2. 证据优先决策（工业界既有实践对照）

对照 `AGENTS.md` §2.2「证据优先决策」，本设计参考以下成熟工业体系并按本项目单写者权威体素约束做取舍：

| 参考实践 | 核心做法 | 与本项目约束的对应与取舍 |
| --- | --- | --- |
| **Minecraft Dimensions + GameRules + Datapacks** | 将世界物理/玩法规则收口为声明式 `GameRules`（可热改）与维度/数据包配置（加载期生效），创造/生存模式统一复用同一体素内核。 | **采纳“启动期冻结模块 + 运行期热调规则/参数”两段式模型**；舍弃弱一致性区块脚本，保持 `VoxelRegion.World` 单写者事务原子性。 |
| **Space Engineers World Settings + SessionComponents** | 每个世界存档携带显式 `WorldSettings`（开关破坏、氧气/环境、背包倍率、区块预算）并按需加载 `SessionComponent`。 | **采纳显式 `WorldProfile` + 零隐式全局回退**；在 Elixir/OTP 中通过 `WorldInstance` 动态监督树直接实现进程级按需启停与故障隔离。 |
| **Source 2 / S&Box（ConVars + 房间制实例）** | 房间独立运行；双端共享移动物理参数由服务端下发同步给客户端预测器，规则修改按实例隔离。 | **直接复用现有 [`MmoContracts.Session.Profile`](../../../apps/mmo_contracts/lib/mmo_contracts/session/types.ex#L25-L50)**（`SessionStart` 已携带 19 个移动物理 `f64` 与 `fixed_hz`），避免发明第二套移动参数线协议。 |
| **Roblox Place / Server Instance 隔离** | 每个世界实例拥有独立内存与生命周期、无人自动回收；平台资产与单局临时状态分账管理。 | **采纳 `account_isolation`（`:shared_mmo` vs `:isolated`）与 `idle_ttl_s` 自动回收**；绝不允许沙盒创意态向主世界 PostgreSQL 经济/身体账本回写。 |

---

## 3. 系统正交自查清单（开工前必过）

对照 [`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)：

1. **对外承诺的不变量与时间性维护**：
   - **配置唯一事实源（SSOT）**：每个在线世界实例由一份不可变身份化的 `MmoContracts.WorldProfile` 驱动（带单调 `profile_revision`），`World`、`Scene`、`Gate` 与客户端均消费同一份已校验结构，禁止任何子系统私自回退 `Application.get_env` 猜默认值。
   - **账户与账本硬隔离不变量**：当 `isolation.account_isolation == :isolated` 时，该世界内产生的物品、材料、货币、交易与身体状态**永远不写入**主世界 `DataService.{Economy, Market, BodyStore}`，退出即恢复主世界角色真值。
   - **时间性活性自维护**：`WorldServer.WorldInstance` 监督每个动态世界（`World + Scene`），通过 `Process.monitor` 维护成员表与空闲计时器；无人在线且超过 `quota.idle_ttl_s` 自动优雅落盘/清理并从 `WorldRegistry` 摘除，不留僵尸世界或孤儿临时目录；玩家断线或 `WorldInstance` 崩溃时，`WorldServer.Session` 监视器自动回收占用。
2. **跨系统依赖（显式契约 vs 隐式假设）**：
   - **模块依赖显式化**：现行代码中 `magic` 依赖 `thermal`（[`world.ex:1556`](../../../apps/voxel_region/lib/voxel_region/world.ex#L1556)），`circuit` 寄生在 `thermal` 求解器中。该依赖关系必须在 `WorldProfile.validate/1` 信任边界一次性显式校验并返回 `{:error, {:missing_dependency, module, required}}`，内部热路径零重复兜底。
   - **客户端渲染后端正交**：`WorldProfile` 只描述世界规则、物理参数与可见开关，不包含任何 UE 渲染后端细节（桌面 Nanite/Lumen 或未来 VR 轻渲染后端均可连接同一 `world_id`）。
3. **正交性核查**：
   - 改主世界公会战/市集/主权逻辑，不得破坏 `:sandbox` 世界；
   - 在 `:sandbox` 世界调整重力、移速、材料参数、关闭热模拟或炸图一键重置，不得影响主世界或任何其他在线 `WorldInstance`；
   - **避免重型动态插件框架**：`VoxelRegion.World` 保持单写者原子提交，模块插拔通过“能力门禁 + 条件调度 + 可选子进程”实现，不拆分破坏事务原子性。

---

## 4. 总体架构与三层正交模型

```mermaid
flowchart TB
  Profile["MmoContracts.WorldProfile<br/>唯一事实源（SSOT）+ validate/1 边界校验"]

  subgraph ControlPlane["WorldServer 控制面"]
    Mgr["WorldServer.WorldManager<br/>动态实例注册、模板实例化、空闲回收"]
    Sess["WorldServer.Session<br/>角色占用与跨 world_id 切换编排"]
  end

  Profile --> Mgr

  subgraph MainInst["WorldInstance: main (profile = :mmo)"]
    MW["VoxelRegion.World<br/>全物理 + 持久 PG + 主权/经济"]
    MS["Scene(s) + Replica<br/>Mobs / Trade / Full Body / Weather"]
  end

  subgraph SandboxInst["WorldInstance: sandbox_xxx (profile = :sandbox)"]
    SW["VoxelRegion.World<br/>按需开启热/水/电/载具/魔法<br/>独立临时/快照日志 + 预算限流"]
    SS["单 Scene（零 MMO 包袱）<br/>自定义 Session.Profile 移动物理<br/>Body=disabled/simple_hp + 无 Mobs"]
  end

  Mgr --> MainInst
  Mgr --> SandboxInst
  Gate["GateServer QUIC<br/>通用 world_id 路由与切世界握手"] <--> Sess
  Gate <--> MainInst
  Gate <--> SandboxInst
  Client["Voxim 客户端（桌面 / 未来 VR 后端）<br/>按 world_id 重置 Mirror + 吃 Session.Profile"] <-->|QUIC| Gate
```

### 现有系统的三层划分

1. **第一层 · 最小世界内核（所有世界共有）**：QUIC 会话、`WorldRegistry`、体素存储/快照/增量、基础移动/碰撞/AOI、基础 Prefab/蓝图摆放。
2. **第二层 · 可插拔物理与造物原语（按 `WorldProfile.modules` 自由开关）**：热/燃烧/相变、流体/散体、电路/电磁、世界机构、局部网格载具、魔法程序、天气、生物 AI、身体模拟等级。
3. **第三层 · 主世界 MMO 社会规则（仅 `:mmo` 挂载，`:sandbox` 默认剥离）**：主权领地、公会战、城市许可与地块保护、货币账本、订单簿市集、面对面交易、委托板、执法、浮空岛换泊。

---

## 5. 核心契约设计：`MmoContracts.WorldProfile`

所有配置集中在 `apps/mmo_contracts/lib/mmo_contracts/world_profile.ex`，由**启动期冻结段**与**运行期热可调段**组成。

### 5.1 启动期冻结段（建房/启动时确定，运行中不热拔插）

在运行期不热拔插子进程与存储后端，能消除 80% 的状态机复杂度：

| 字段组 | 字段 | 取值与语义 |
| --- | --- | --- |
| **身份** | `world_id` | 唯一二进制标识（如 `"main"`、`"galaxia"`、`"sbx_<id>"`） |
| | `kind` | `:mmo \| :sandbox \| :floating_island`（决定默认预设模板） |
| | `template` | `{:generated, opts} \| {:snapshot, path} \| {:slice_from, src_world_id, box} \| {:flat, opts}` |
| **模块插拔 (`modules`)** | `thermal` | `boolean()`（`false` 时 `state.thermal = nil`，跳过全部热/辐射/燃烧调度） |
| | `liquid` | `boolean()`（`false` 时 `liquid_bounds = nil`，跳过流体/散体步进） |
| | `circuit` | `boolean()`（当前依赖 `thermal: true`，待后续解耦后可独立开启） |
| | `magic` | `boolean()`（当前依赖 `thermal: true`，`false` 时 `state.magic = nil`） |
| | `mechanisms` | `boolean()`（世界机构与预制体机构） |
| | `vehicles` | `boolean()`（局部网格载具装配与驾驶） |
| | `weather` | `boolean()`（`false` 时 `Scene` 不订阅全局天气 `:pg`） |
| | `mobs` | `boolean()`（`false` 时 **`Scene` 不启动 `Mobs` 子进程**，零常驻开销） |
| | `body_mode` | `:full_sim`（主世界拟真体温/伤病/进食）\| `:simple_hp`（纯血条/复活）\| `:invulnerable`（无敌创意态） |
| | `sovereignty` | `boolean()`（领地主权、地块保护、公会战） |
| | `economy` | `boolean()`（货币账本、市集、面对面交易、委托板） |
| **隔离与持久 (`isolation`)** | `storage_mode` | `:persistent`（正常持久化）\| `:snapshot_reset`（基于不可变基线快照运行，支持一键回档）\| `:ephemeral`（纯临时日志，销毁即清空） |
| | `account_isolation` | `:shared_mmo`（绑定主世界角色 PG 账本）\| `:isolated`（沙盒内独立临时背包/身体/余额，不落主库） |
| **资源配额 (`quota`)** | `max_players` | 单世界人数上限 |
| | `max_resident_regions` | 单世界最大驻留 L0 页数上限（超限拒绝继续扩域或加速淘汰） |
| | `sim_budget_ms_per_tick` | 热/液/电/机构单步计算时间预算（超预算本世界独立限流，绝不拖垮 BEAM 节点） |
| | `idle_ttl_s` | 无人在线后自动回收秒数（主世界为 `:infinity`，沙盒默认如 `300`） |

### 5.2 运行期热可调段（通过权威通道实时生效，带单调 `profile_revision`）

创作者在沙盒内可边调边玩，无需重启世界：

1. **玩法与权限规则（`rules`）**：
   - `supply_mode`: `:inventory`（消耗库存材料与施法能量）\| `:creative_unlimited`（无限供料、免扣材料、免能量消耗）
   - `inventory_entry_policy`: `:empty`（默认，空背包入场）\| 后续开放 `:readonly_mirror`（只读拷贝主世界背包镜像，退出丢弃）与 `:template_kit`（创作者预设开局物品套件）；S1–S3 仅实现 `:empty` + `:creative_unlimited`，由创作者配置位预留给后期开放
   - `terrain_edit`: `:all` \| `:owner_only` \| `:allowlist` \| `:disabled`（彻底锁定地形，适合跑酷/竞速/纯对抗图）
   - `pvp`: `:disabled` \| `:enabled` \| `:sovereignty`
   - `friendly_fire`: `boolean()`
   - `respawn_policy`: `{:spawn_point, vec3f} \| {:delay_s, number()} \| :instant`
   - `world_time_mode`: `:follow_cluster \| {:fixed_minute, 0..1439} \| {:rate, float()}`（锁定白天/夜晚或调节昼夜流速）
2. **双端确定性移动物理参数（`movement_profile`）**：
   - **零重复造轮子**：直接复用 [`MmoContracts.Session.Profile`](../../../apps/mmo_contracts/lib/mmo_contracts/session/types.ex#L25-L50) 的完整 19 个标量字段（`gravity`、`speed`、`jump_speed`、`air_control`、`acceleration`、`braking`、`friction`、`mass_kg`、`max_speed_mps` 等）。
   - 入房时通过既有 `SessionStart.profile` 下发；若允许运行期热改（如创作者一键切“月球低重力”），通过新增轻量控制帧下发新 `Session.Profile` + 生效 `apply_tick`，客户端预测器在同 tick 无缝切参数，避免拉扯。
3. **服务端物理与数值参数（`sim_params`）**：
   - 数值倍率：`damage_scale`、`structure_hp_scale`、`tool_cooldown_scale`、`liquid_step_scale`、`thermal_ambient_k`、`thermal_emissivity`；
   - 材料目录覆写：直接复用现有 [`VoxelRegion.ParameterEvolution`](../../../apps/voxel_region/lib/voxel_region/parameter_evolution.ex) + `publish_property_catalog` 管线，支持创作者自定义/热调材料导热、燃点、爆炸/燃烧功率、导电率、散体休止角等。

### 5.3 显式边界校验（`WorldProfile.validate/1`）

遵循“信任边界校验一次，内部零兜底”原则：
- **依赖图校验**：
  - `modules.magic == true` 且 `modules.thermal == false` → 显式拒绝 `{:error, {:missing_dependency, :magic, :thermal}}`；
  - `modules.circuit == true` 且 `modules.thermal == false` → 当前显式拒绝 `{:error, {:missing_dependency, :circuit, :thermal}}`（直至后续将电路求解器从 `Thermal` 抽离）；
- **安全红线校验**：
  - `rules.supply_mode == :creative_unlimited` 且 `isolation.account_isolation == :shared_mmo` → **强制拒绝** `{:error, :creative_requires_isolated_account}`（架构级杜绝创意模式向主世界刷资产）；
  - `isolation.storage_mode == :ephemeral` 且 `isolation.account_isolation == :shared_mmo` → 拒绝，防止持久角色数据与临时世界状态撕裂；
- **参数范围校验**：重力、移速、倍率、配额均为有限正数/合法区间，防止 `NaN`/`0`/`Infinity` 穿透至 Rust NIF。

---

## 6. 现有代码改造边界（逐 App 精确落点）

为遵循极简哲学，不推翻现有运行路径，仅做精准解耦：

1. **`apps/mmo_contracts`**：
   - 新增 `MmoContracts.WorldProfile`（结构体、预设构造器 `mmo_default/0` & `sandbox_default/1`、`validate/1`）；
   - 线协议（计划升至下一 Hello 版本）：新增通用跨世界切换控制帧（`WorldSwitchRequest` / `WorldSwitchPrepare`）与热调 `WorldRulesUpdate` 帧（冻结的 31 份 G0 fixture 与既有帧布局零破坏）。
2. **`apps/voxel_region`**：
   - 清理 [`World.Catalogs`](../../../apps/voxel_region/lib/voxel_region/world/catalogs.ex) 对非主世界的隐式 `Application.get_env` 回退：由 `WorldProfile` 显式决定是否加载 `property` / `magic` / `thermal` / `prefab` 目录；
   - 在 `VoxelRegion.World` 入口统一接入 `WorldProfile` 门禁：
     - `modules.economy == false` 时拒绝交易/经济结算调用（`{:error, :module_disabled}`）；
     - `modules.sovereignty == false` 时跳过领地/地块保护校验，交由 `rules.terrain_edit` 裁决；
     - `rules.supply_mode == :creative_unlimited` 时允许免扣库存放置方块/Prefab/供料/施法（仅在 `account_isolation == :isolated` 生效）；
   - 泛化 [`CityPlan.Sandbox`](../../../apps/voxel_region/lib/voxel_region/city_plan/sandbox.ex) 的快照与重置原语为通用 `World.Snapshot`（保存基线快照 + 一键重置回档）。
3. **`apps/scene_server`**：
   - [`Scene`](../../../apps/scene_server/lib/scene_server/movement/scene.ex)：`modules.mobs == false` 时跳过 `Mobs.start/1`（`mob_runtime: nil`），`modules.vehicles == false` / `modules.economy == false` 时显式拒接对应动作；
   - [`Player`](../../../apps/scene_server/lib/scene_server/movement/player.ex)：支持 `body_mode`（`:invulnerable` 跳过体温/饥饿/死亡与 `BodyStore` 落盘；`:simple_hp` 仅维护生命值与复活，不跑复杂生理与食物游标）；`account_isolation == :isolated` 时绑定内存态临时 `EphemeralBodyStore`，不碰 PostgreSQL；
   - 复用 `Scene.config!` 中的 `Session.Profile` 装载逻辑，允许从 `WorldProfile.movement_profile` 直接构造并同步给客户端。
4. **`apps/world_server`**：
   - 新增 [`WorldServer.WorldManager`](../../../apps/world_server/lib/world_server/world_manager.ex)（`DynamicSupervisor` + `:protected` ETS 动态路由表 `:world_server_dynamic_routes`）：按 `WorldProfile` 原子拉起并管理一对 `{VoxelRegion.World, SceneServer.Movement.Scene}`（`restart: :temporary`），自维护成员驱逐、空闲超时回收与基于 `VoxelRegion.World.{export_file_snapshot/2, restore_file_snapshot/2}` 的原子快照/重置；
   - **过渡双轨与退出条件（铁律 9）**：权威路由读取收敛于 [`WorldServer.Movement.route/1`](../../../apps/world_server/lib/world_server/movement.ex)——主世界暂保留 `:movement_routes` 静态 env 轨，动态沙盒走 `:world_server_dynamic_routes` ETS 轨；原因是不阻塞主世界多 Scene 静态拓扑联调；**退出条件**：S4 将主世界 `"main"` 接入 `WorldManager` 统一登记后删除静态 `:movement_routes` 兼容分支。
5. **`apps/gate_server`、`apps/auth_server` 与 `Voxim` 客户端**：
   - [`GateServer.Session.Dispatch`](../../../apps/gate_server/lib/gate_server/session/dispatch.ex) 与 [`QuicConnection`](../../../apps/gate_server/lib/gate_server/session/quic_connection.ex)：按路由绑定的 `WorldProfile` 与 `edit_bounds` 统一实施隔离门控与转发，剥离隔离沙盒组织档案并保留角色显示名；
   - [`AuthServerWeb.WorldInstanceController`](../../../apps/auth_server/lib/auth_server_web/controllers/world_instance_controller.ex)：提供 `/ingame/worlds` 开发运维控制面（受 `dev_auto_login` 门禁保护）；[`IngameController`](../../../apps/auth_server/lib/auth_server_web/controllers/ingame_controller.ex) 生产入口仅放行主世界与 `:shared_mmo` 域（含 `:floating_island`）；
   - `Voxim` 客户端：支持启动参数 `-MmoWorldId=`/`-MmoSceneId=`（非法 `world_id` 显式中止不静默回退主世界）及运行期通用 `SwitchWorld(world_id, scene_id)`，完整清理旧世界状态、按 `host_port + world_id` 隔离本地缓存，并直接消费服务端 `SessionStart.Profile` 动态物理参数。

---

## 7. 创作者自由度分级演进（避免一次性过度设计）

- **阶段 A（本设计主线，零新脚本 VM）**：模板开局 + 模块插拔 + 重力/移速/物理/材料热调参 + 无限创意造物 + 载具/电路/机构/魔法自由组合 + 快照保存与一键回档。
- **阶段 B（后续轻量玩法原语）**：在世界内提供声明式触发器原语（区域触发盒、出生点/分队、计时器、计分板、事件驱动刷出 Prefab/载具、胜负与自动重开），零代码即可创作竞速、跑酷、拆楼对抗、机关解谜等完整玩法。
- **阶段 C（远期正交扩展，不阻塞当前主线）**：
  - 按 `world_id` 挂载隔离脚本沙盒（WASM / Luau），通过窄 API 订阅世界事件，超时/异常仅熔断单个 `WorldInstance`；
  - 客户端按需新增 VR 轻渲染后端（Forward 管线）与手部本地物理预测层，与服务端 `WorldProfile` 彻底正交，支持桌面与 VR 同房联机。

---

## 8. 实施切片与验证策略

严格遵守 [`Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)（先写最小反例、同事实只在权威层测一次）与可观测面先行原则：

| 切片 | 目标范围 | 关键交付与最小充分验收 | 当前状态 |
| --- | --- | --- | :---: |
| **S0 · 契约与校验** | `mmo_contracts` | `WorldProfile` 结构、`mmo_default`/`sandbox_default`、`flat_l0_box/2`、`validate/1`（含模块依赖、红线与未实现 `terrain_edit` 显式拒绝）。 | **已完成** |
| **S1 · 模块解耦与按需关闭** | `voxel_region` + `scene_server` | `Catalogs` 不回退全局 env；`ProfileGate` 覆盖 `economy/sovereignty/magic/mechanisms/circuit/terrain_edit/creative_unlimited`；`Scene` 支持 `mobs: false`、`quota.max_players`；`Player` 支持 `invulnerable`/`simple_hp` + `EphemeralStore` 零 PG 写入。 | **已完成** |
| **S2 · `WorldInstance` 生命周期** | `world_server` + `voxel_region` | `FlatStore` 欧式广场 L0–L5 精确归约；`WorldManager` 动态启停、先摘路由再驱逐、`:infinity` 巡检保护、快照导出与原子重置。 | **已完成** |
| **S3 · 通用跨世界切换与控制面（双端）** | `gate_server` + `auth_server` + `Voxim` | 动态 `edit_bounds`、`Dispatch` 隔离门控、`/ingame/worlds` 控制面；UE5.8 客户端动态 `Session.Profile`、`SwitchWorld`、256 m 广场实机渲染与控制面闭环验收。 | **已完成** |
| **S4 · 运行期热调参与配额护栏** | 全链路 | 落地运行期热改规则/参数与广播；消费当前契约中预留给 S4 的字段（`sim_params`、`sim_budget_ms_per_tick`、`pvp`/`friendly_fire`/`respawn_policy`/`world_time_mode`）；将主世界迁入 `WorldManager` 拆除静态路由双轨。 | **待排期** |

### 可观测面（与实现同步）
- **结构化日志事件**：`world_instance_started`、`world_instance_stopped`（含 reason：`:requested | :idle_ttl_expired | reset | {:crash, role, reason}`）、`world_instance_snapshot_saved`、`world_instance_reset`、`world_manager_unavailable`、`world_manager_timeout`。
- **只读 CLI / HTTP 查询**：`WorldServer.WorldManager.observe/0`（全部运行中动态实例摘要）、`WorldServer.WorldManager.observe_world/2`（单实例 `scene_id` / `scene_epoch` / `seq` / `resident_pages` / `online_players` / `idle_ms` / `snapshot_saved?`）以及开发控制面 `GET/POST/DELETE /ingame/worlds`。

---

## 9. 已拍板决策记录（2026-12-17 确认）

1. **S2 首个沙盒默认起手模板**：优先落地**有限边界平地广场模板**（`{:flat, size_m: 256}`，轻量零生成耗时，方便直接测试建造、电路机关与载具）；`{:slice_from, src_world_id, box}` 保留在模板契约中，后续复用 `CityPlan.Sandbox` 切块能力扩展。
2. **S1 首批模块开关与电路拆分时机**：S1 先落地 `thermal / liquid / magic / mobs / weather / sovereignty / economy / body_mode / supply_mode`；当前保留 `circuit -> thermal` 与 `magic -> thermal` 依赖并在 `WorldProfile.validate/1` 显式校验，“纯电路从热求解器拆离”留作后续独立专项。
3. **移动物理参数（`Session.Profile`）生效时机**：S3 先通过既有 `SessionStart.profile` 实现“入房时按世界配置生效”（零新增客户端预测切换复杂度）；房间内运行期中途热改重力/移速放到 S4。
4. **`:isolated` 沙盒入场背包与供料策略**：远期作为创作世界时的可配置项（`rules.inventory_entry_policy` + `rules.supply_mode`）；**当前 S1–S3 先按“空背包 + 无限供料（`:empty` + `:creative_unlimited`）”实现**，不为镜像拷贝或预设套件提前写空壳代码。
