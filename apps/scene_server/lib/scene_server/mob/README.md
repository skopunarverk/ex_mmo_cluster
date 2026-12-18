# SceneServer.Mob · Slice 2B

[设计、依据与测试矩阵](../../../../../docs/10-active/mob/2026-12-14-mob-system-design.md)。纯值用例验证内核和真实 Path。每例新建身体或空场，经公开入口生成、受击、嘲讽和推进。环境夹具提供气温、风速、能见度、热源、保护区、遮挡与只读网格。真实 Scene 和 AOI 的验证见下方集成测试。

- Species 提供内置基线并接纳场内物种目录。Body 负责生命代次、回执、能量和剂量。检验跨 65 次命中重投、同刻分包等价、跨代拒绝和两条死亡路径。
- Threat 按生命身份一起维护警戒分数和最后感知位置。受击记录来源，静音时位置不变，离场或衰减到零时整项删除。覆盖严格距离门槛、换代、治疗分摊、嘲讽与一跳呼救。
- Field 管 XYZ 网格、非休眠集合、交战索引、事件和单步积分。同一帧按野怪和玩家身份共享距离与遮挡结果。用跨格高度、休眠后首步与远程事件验证唤醒。
- Tactics 先判定硬状态，保留未结束前摇的令牌和槽位，再按目标轮转并给合法动作评分。观察首帧、换目标、火堆连续轨迹、失伴和回巢免疫。侧槽受阻时尝试近战边界的可达点。连续阻断达到物种时限时，追逐转为回巢，回巢则解除免疫并发出 `{:mob_evade_aborted, id, reason}`。Geometry 提供距离与位移。

WSL Linux，OTP 29 / Elixir 1.20.5，在本工作树 apps/scene_server 下运行。结果写标准输出。微基准同时标记 `:slow` 和 `:bench`，沿用项目默认排除规则。第三条单独测千只在平地 Path 上的纯内存推进，排除预热，耗时不作 CI 门禁。

```bash
mix format --check-formatted lib/scene_server/mob/*.ex lib/scene_server/movement/scene.ex test/scene_server/mob/*.exs
mix test --no-start test/scene_server/mob/
mix test --no-start --include bench test/scene_server/mob/field_bench_test.exs
```

## 调用与可观测性

- `Field.new/0` 创建单场。`Field.spawn/4` 要求 `protected_fn`、`yaw`、`now_ms`，可选 `pack_id`。只读玩家投影为 `%{key: {id,epoch,life_generation}, pos: {x,y,z}, casting?: boolean, hostile?: boolean, noise_level: number}`。
- `Field.step/5` 接收场、存活玩家列表、环境、场景毫秒、步长秒。环境必须有 `air_k`、`wind_mps`、`visibility`、`heat_sources`（每项含 pos、temp_k、radius_m）、`occluded_fn.(from_pos,to_pos)`、`grid_fn`、`revision` 和正整数 `max_nodes`。遮挡回调返回布尔值或不可用原因。网格回调按单格查询，也可按起终格提供完整查询快照。只有 Navigation 负责可达性。
- `Field.apply_effect/4` 的作用含 effect_id、life_generation、kind。冲击必须提供正 impact_j、contact_kind（blunt 或 sharp）和 part（head、torso 或 legs）。热量作用提供 heat_j。环境来源不带角色标签，角色来源须同时传 source_key、source_pos。成功返回 `{:ok, field, receipt}`，重复返回 `{:duplicate, field, receipt}`。回巢期间同生命的重投仍返回原回执，只有新作用返回 `{:error, :evading}`。离散死亡读 `receipt.events`，步进死亡读 `{field, events}`，接纳失败读 `{:error, reason}`。
- `Field.taunt/6` 接收场、野怪 ID、目标身份、目标位置、锁定毫秒、当前毫秒。成功返回 `{:ok, field, events}`。换目标时与步进共用 `{:mob_target_changed, id, from, to, reason}`，同时撤销旧动作、评分、槽位、令牌和追逐计时。`Field.apply_heal_event/6` 接收场、治疗者身份、患者身份、正治疗量、治疗者位置、当前毫秒，成功返回新场。
- `Field.observe/1` 按需汇总全场。`Field.observe_mob/2` 返回 `{:ok, view}` 或 `{:error, :not_found}`。查看位置、生命、状态、动作、警戒、目标、威胁前三、评分、槽位、令牌、接触时间、不可达毫秒和回巢原因。运行时入口见下文。

## Slice 2A · 主动战斗

- [招式参数表与依据](../../../../../docs/10-active/mob/2026-12-14-mob-system-design.md#8-slice-2a-主动战斗与锚点)中的七组数值均为原创待标定，运行时只读 `Species.attacks`。鹿不攻击。猪与狼各有近战和一次远距攻击，秘术师有近战、远程和打断。Scene 缓存只有待处理请求数，不能证明动作槽处于前摇，真实场暂不选择打断，纯场可传 `casting?: true`。
- 自定义近战按招式射程进入候选，突进需超出物种近战距离。远程物种按偏好距离站位，施法目标优先打断。史莱姆属使用 gel_bump、spring_pounce，幼龙属使用 claw_swipe、wing_pounce、fire_breath。吐息命中在一次 Player 受击中提交 45,000 J 组织热和 720 J 机械能，日志 `mob_attack_hit.heat_j` 与 `Player.hit_context/2` 的 tissue_k、body.life 可核对。
- [动作协议与黄金样本](../../../../../docs/10-active/mob/2026-12-14-mob-system-design.md#19-可配置技能与观察者动作同步2026-12-15)使用 Movement Kind 6。与 EntityEnter、EntityLeave 共用可靠 `:control` 流（purpose 1），按同一观察者的发送顺序投递。只有当前 AOI 可见同一实体代次的本地观察者接收动作。Gate 按 Movement 编码动作，体素流（purpose 2）不承载动作。action_id 是动画键。phase 1、2、3 的 duration_ms 分别为前摇、后摇、零。前摇和终态序号为 2n−1 和 2n，n 为 action_seq。
- `Attack` 用 Scene 毫秒维护 `idle → windup → recovery → idle`。锁定目标、整份招式规格、水平朝向与序号，共享两张令牌。同名热更从下一次前摇生效，删除技能立即取消其前摇并清除其冷却。近战侧槽和远程偏好距离受对应原型最大射程限制，后撤边界为接近留出一步空间。出手当步释放令牌、写单招冷却并开始后摇。死亡、单击外伤超过硬直阈值、失联、换敌、回巢、逃跑或视线读取不可用会撤销前摇。后摇结束前仍由场调度，不因失联休眠。观察 `view.attack_phase`、`view.action_seq`、`view.attack` 内锁定信息与截止时间、`view.cooldowns` 绝对截止毫秒、`has_attack_token?` 和 `last_combat_contact_ms`。
- 导航、感知与招式距离均用 XYZ 脚点。Scene 与 Delivery 各自从本次玩家快照减去玩家半高。怪物由 Field.center/2 加物种半高，供 AOI EntityEnter、Snapshot、工具上下文及 Harm 来源使用。例：狼脚点 Y=1 m，发布中心 Y=1.5 m。
- 出手按同拍完整身份取得玩家 PID。Runtime 监视短命 Delivery 进程，后者读取最新 hit_context，先判生命、距离与锁定角，再查遮挡，返回后重新按最新玩家生命和脚点复核距离与朝向，最后向 Player 的 receive_effect 入口投递一次。冲量等待 apply_tick 时场仍可推进。按 `runtime_epoch + mob_id + action_seq` 查 JSON 事件 `mob_attack_cancelled`、`mob_attack_release`、`mob_attack_hit`、`mob_attack_missed`、`mob_attack_rejected`。成功回执仅在存活、仍处于战斗且同目标时按 release_ms 取较新接触时间。过期命中标记 stale_contact。关闭战斗应看到 `combat_not_permitted`。
- 前摇占证优先，新的合格攻击从目标最后获证者的下一位开始。未发证不移动游标，最后一只交战者离开即清理。无攻击资格的移动者轮用剩余侧槽。Runtime 的 Task.Supervisor 管理在途投递，按 `{mob_id, action_seq}` 关联监视通知和回执，退出时关闭投递任务。
- 首次接纳按 `accept_deadline_ms` 检查，到期拒绝 `request_expired`。已排入冲量的作用可在调用超时或移交后完成。日志 `mob_attack_timeout_unknown`、`mob_attack_deferred_transfer`、`mob_attack_target_unavailable`、`mob_attack_delivery_exit` 分别表示等待超时、移交延后、进程不可用及任务退出，均不自动重试。当前城区非玩家攻击者统一走 `npc_enforcement`，野怪禁伤区分待 mmo_contracts 后续处理。
- 下方 IEx 在开启战斗的场内让狼距玩家脚点 2 m，嘲讽后观察前摇、玩家生命与接触时间。玩家在释放前走出 2.3 m 或绕到掩体后可验证落空。野猪距玩家 6 m 时可看冲锋及玩家 `movement_impulse` 的 queued/applied。模块测试覆盖真实移动输入、权威受击及复制消息，客户端表现尚未验收。

## Scene 运维

在 Linux IEx 中，`scene` 为已初始化的 Scene PID 或注册引用，`foot` 取实际可站立、未保护的 XYZ 米制脚点，`player` 为 `Scene.observe(scene).characters` 中的活跃玩家观察。嘲讽坐标 `target_foot` 也用脚点。

```elixir
alias SceneServer.Movement.Scene
{:ok, id} = Scene.spawn_mob(scene, :wolf, foot, yaw: 0.0)
Scene.observe_mobs(scene)
{:ok, view} = Scene.observe_mob(scene, id)
key = {player.entity_id, player.entity_epoch, player.life_generation}
Scene.taunt_mob(scene, id, key, target_foot, 2_000)
```

- Runtime 与 Scene 互相监视，退出时 Scene 立即撤销全部野怪，玩家保留在线，运维入口返回 `{:error, :invalid_state}`。只消费每六个公共 tick 一次的缓存投影，以场内毫秒推进 0.1 s。玩家投影当前仅含活跃存活玩家，感知按敌对、未施法、无额外噪声处理。未配置天气时采用 293.15 K、静风和全能见度，局部热源初始为空。生成保护区、视线和宏格读取走 World，Replica 经 authority_ref 指向 World。生成以 World.protection_holder/2 返回空持有者为准，运维负责选择合法脚点。每次只读限 500 ms，失败记录 mob_world_unavailable 并返回不可用。
- Navigation 复用 Path.find/7、smooth/7。查询按目标 XYZ 宏格和碰撞版本缓存，步高向下取整，净空向上取整。精确三维目标（追击玩家、回巢、查探）严格匹配目标层；待机漫游、逃跑、后撤与近战侧槽等水平合成目标使用 `match_y: false` 按物种步高与安全落差自动解析可达地表（目标相对的侧槽与近身点受物种步高带约束，跨楼层/≥2m 高差时直接沿三维 `:approach` 绕行楼梯/坡道）。突进位移 `Attack.resolve_lunge/6` 复用 `Path.step_to/5` 的同款步高与落地规则，对角跨格需满足 4 邻接正交桥接（禁止斜穿 L 型墙角），遇实心高墙触发撞墙截停，遇无地悬崖或未知格停在边缘；网格查询不可用时显式撤销本次突进。场内 `nav_status` 区分 `:ok`、`:no_path`、`{:unavailable, reason}`。原因有 search_limit、grid_limit、throttled 或 `{:world_error, reason}`，追逐期暂不可判时停步并暂停阻断计时，回巢免疫期则累计无进展时间，达到物种时限就解除免疫。测试可用 `mob_env` 注入只读 `grid_fn.(cell)`。目标同格横移时按剩余格路径重新做胶囊净空拉直，目标高度按站立格归一。未知格不通行。宏格路径不等同于连续碰撞物理。
- `entity_id` 最高位为 1，随后为 31 位 Scene 编号和 32 位本地编号。AOI 使用 Session.State、kind 2 和每次初始化独立生成的非零随机 u64 runtime_epoch。野怪没有玩家进程或观察者。工具 owner 用上述 entity_id，incarnation 用 view.life_generation。g=5 射线与 g=6 判定区均经 ToolAction，伤害由场内唯一 Body 提交。鹿、猪、狼只区分锐钝，部位原样回传。秘术师才应用部位系数。相同动作重投复用原回执，包括回巢和死亡之后。死亡清空路径，回执保留到该个体退休。Runtime.receive_effect 的排队写到期后拒绝提交，调用超时返回 `{:error, :timeout}`，目标失效返回 `{:error, :invalid_state}`。
- 每个场只有一个在途步和一个最新待处理步。观察 `server_tick`、`tick_count`、`dropped_ticks`、`nav_counts`、`state_counts` 和个体生命、决策、导航。JSON 日志按 scene_id、scene_epoch、server_tick、mob_id、entity_id 关联 mob_spawn、mob_state、mob_target_changed、mob_assist、mob_hit、mob_died 和 mob_evade_aborted。
- `scene_integration_test.exs` 使用真实 Scene、Player、Replication、AOI、ToolAction 和独占时钟。只读 World、工具目录和世界裁决、身体存储为替身。真实 World 范围裁决由原工具回归独立覆盖。仅验证服务端模块协作，未跑 PG、QUIC、UE、真实双客户端、跨节点部署或容量。

在上方 mob 测试命令之外，同目录运行以下接缝回归。结果见[设计稿 §6、§8](../../../../../docs/10-active/mob/2026-12-14-mob-system-design.md)。

```bash
mix format --check-formatted lib/scene_server/mob/*.ex lib/scene_server/movement/{replication,scene,tool_action}.ex test/scene_server/mob/*.exs test/scene_server/movement/tool_action_test.exs
mix test --no-start test/scene_server/movement/tool_action_test.exs test/scene_server/movement/voxim_scene_test.exs test/scene_server/movement/voxim_aoi_test.exs
```

Slice 2A 的 [实跑记录](../../../../../docs/10-active/mob/2026-12-14-mob-system-design.md#82-实跑记录2026-12-14)含改前反例与千只基准对照。WSL 日志在 `/tmp/mob2a-blbJzC/verified.log`，本轮服务端测试未运行 UE、QUIC、PG 或真实大规模场景。

## Slice 2B · 领地、环境与命中

主世界使用 [青岚包](../../../../../deploy/mobs/qinglan/territories.json)。将该目录挂载到 release 的 `/srv/voxim/mobs`，配置 `VOXIM_MOB_TERRITORIES_PATH=/srv/voxim/mobs/territories.json`。未设或空值时不自动登记。随 `VOXIM_M1_CONFIG` 启动时，Territories 一次读取 v1 JSON，Spawner 构造领地，单场或拓扑按 scene_id 分发给 Scene。包内同场 id 唯一，id 与 pack_id 为非空字符串，可选 active_hours 为两元素小时数组。

### 新增物种与覆盖参数

在同一个 v1 包的顶层添加可选 `species`。下面是最小示例，锚点须换成目标场合法的脚点。客户端在 `mob_assets.json` 中为相同 ID 和名称配置表现资产。

```json
{
  "schema": "voxim-mob-territories-v1",
  "species": {
    "wolf": {"mass_kg": 48},
    "cave_spider": {
      "extends": "wolf", "name": "洞穴毒蛛", "radius_m": 0.32,
      "height_m": 0.70, "move_speed_mps": 4,
      "attacks": {
        "venom_bite": {
          "pattern": "melee", "anim_key": "attack",
          "windup_ms": 120, "recovery_ms": 200, "cooldown_ms": 700,
          "energy_j": 280, "impulse_ns": 0, "contact_kind": "sharp",
          "range_m": 1.7, "aim_max_deg": 60
        }
      }
    }
  },
  "loot_tables": {"cave_spider": {"currency": {"min": 1, "max": 3, "chance": 1}}},
  "territories": [{
    "scene_id": 2, "id": "cave", "species_id": "cave_spider", "anchor": [5, 3, 2],
    "radius_m": 0, "max_alive": 1, "respawn_delay_ms": 45000, "pack_id": "spiders"
  }]
}
```

- 键匹配 `^[a-z][a-z0-9_]{0,31}$`。内置 `deer/boar/wolf/arcanist` 可直接改参数。自定义 ID 保留字符串，未指定 `extends` 或 `taxonomy` 时须填齐 [Species](species.ex) 除 id 外的全部必填字段，允许为空的字段也须显式写 null。原型只取基线中的内置物种，上例蜘蛛仍是 45 kg。装备、掉落和客户端资产不随原型继承。
- `name` 必须是有效 UTF-8，去掉首尾空白后非空，原始长度最多 255 字节。继承和覆盖后的垂直胶囊必须满足 `height_m >= 2 × radius_m`，高度包含上下端盖。听距或视距为零时对应感官无贡献，受击仍建立仇恨。
- 工具按目录射程查询。Field 从当前场的最大半高推导脚点搜索盒，再按球与胶囊是否相交筛选，包含相切。最终命中仍由 g5 射线或 g6 判定区裁决。
- `attacks` 整表替换，空对象表示不攻击。技能 ID 匹配 `^[a-z][a-z0-9_]{0,31}$`。自定义 ID 保留字符串，必须提供 `pattern`（`melee`、`gap_closer`、`ranged`、`interrupt`）。旧五个内置名保留原子及缺省原型，见 `Taxonomy.patterns/0`。`anim_key` 缺省取技能名，限 1..64 字节 UTF-8，不允许 NUL。`heat_j` 默认为零。机械能、冲量、热量下限为零，上限分别为 10⁷ J、10⁶ N·s、10⁸ J。射程大于零且不超过 200 m。前摇、后摇和冷却均限 0..60_000 ms。任一未知键、非法数值或未知物种引用均拒绝整包。可先调用 `SceneServer.Mob.Territories.load_file!(path)` 检查。
- 启动和在线登记按物种、掉落、领地的顺序处理。脚本仅操作包内领地涉及的场。未提供 species 时保留在线目录，提供时安装含四个内置物种的完整目录。删除仍被领地或存量个体引用的物种返回 `{:error, {:species_in_use, id}}`，须先移除领地并等个体退休。更新不重建身体，后续读取采用新参数，撤掉前摇中的招式会取消该次攻击。

### 分类与特质

青岚包的 `species.azure_slime` 和 `species.ember_drake` 是完整示例。加载时选择一种来源。

- `taxonomy` 按界、门、纲、目、科、属依次合成，种就是物种 ID。可写部分层级，缺少的必填字段由条目补齐。指定分类时不沿用同名内置原型。
- `extends` 继承内置参数及分类。与 `taxonomy` 同时出现会拒收。两者都省略时，内置 ID 从只读基线开始，新 ID 从空字段开始。
- `traits` 按声明顺序应用。数值乘法和下限只作用于已有的非空值，免疫畏火的 nil 保持不变。条目显式字段最后生效，包含整表替换的招式。未知层级、分类值、特质或重复特质均拒收整包。
- [Taxonomy](taxonomy.ex) 的 `catalog/0` 提供各级可选项及特质规则。内置种在编译期展开，配置种在加载时展开。场步直接使用 Species。捕食查询只依据目，食肉目或霸主龙目对食草目为真，不触发自动攻击。

在仓库根目录的 IEx 中可查看部署目录。运行中用 `SceneServer.Movement.Scene.observe_mob(scene, id)` 查询实例的 `species_id`、`taxonomy` 和 `traits`。

```elixir
alias SceneServer.Mob.{Species, Taxonomy, Territories}
catalog = Territories.load_file!("deploy/mobs/qinglan/territories.json") |> Territories.species_catalog()
drake = Species.fetch!(catalog, "ember_drake")
Taxonomy.ecologically_predatory?(drake, catalog.deer)
```

### 领地与掉落

同一 JSON 的 `anchor`、`radius_m`、`max_alive`、`respawn_delay_ms`、`active_hours` 控制分布和刷新。`loot_tables` 按物种覆盖 `Loot.defaults/0`，单条领地的 `loot_table` 优先，均整表替换。空表表示无掉落。货币用 `min/max`，材料用 `material_id/min_units/max_units`，数量按闭区间抽取，每项独立判定 `chance`（大于 0 且不超过 1）。材料须在部署的 `VOXIM_PRODUCTION_MATERIALS` 中。登记脚本对包中涉及的场同步掉落表，省略顶层表时保留在线配置，传空集合时恢复内置值。

生产单场和拓扑显式启用 `mob_loot_enabled`。独立 Scene 和纯 Field 默认关闭，直接使用 Field 或 Runtime 时以 `loot_enabled: true` 开启。仅服务端确认的玩家控制者参与归属。工具命中、投射物直击和爆发按实际接纳的等效外伤与正热量，以毫焦为单位按角色累计。NPC 命中仍可造成伤害并建立仇恨。归巢成功或脱战后原地痊愈时清空贡献，与坐标无关。最高贡献者确定分配队伍，同分优先最后造成伤害者，其余取最小角色号。环境独立致死不发奖。

材料项的 `rarity` 省略时为 `"common"`，另可选 `"rare"`。青岚秘术师保留常规 91，材料 23 以 40% 概率掉落 12,288 单位。绯翼幼龙的稀有萤石（23）以 55% 概率掉落 16,384 单位。击杀归属者必入名单；其余队员使用最近一拍本场在线玩家脚点，距击杀点 XYZ 不超过 40 m 或本场有正贡献即可。NPC 不参与。Scene 在离场、移交迁出和 Player DOWN 时撤销后续在场资格，已冻结的击杀和投票名单不变。Runtime 按任务引用保留冻结的击杀事实，直接监视单个 Party 查询任务。查询结果、任务退出和 100 ms 超时中只有最先到达者触发分配，超时会终止查询。失败记录 `mob_loot_party_unavailable` 并只结算归属者。铜币总额均分，余数从击杀键确定的起点按角色号循环分配。常规材料按角色独立抽取，个人双账本键为 `<生命键>:p:<cid>`。单人稀有物并入同笔材料。

多人稀有物按命中顺序从 0 编号，`<生命键>:r:<序号>` 兼作会话号和材料入账键。Runtime 在 10 Hz 场步推进纯值 LootRoll。从击杀时的场时间起算，默认 60 秒，测试可在 Scene 注入正整数 `roll_timeout_ms`。全票立即结算，到期未投自动贪婪，需求优先，只有最高非放弃档掷 1–99 点，全放弃无奖励。活动上限 256，溢出显式失败。结算保留最近 32 条，进程退出后会话与记录不恢复。

服务端 IEx 使用已路由的场引用和已鉴权角色号。下例选定观察到的某一条会话，投票可选 `:need`、`:greed`、`:pass`。同票重放在结算前返回 `{:ok, :already_voted}`，改票被拒，末票返回 `{:ok, :settled}`。

```elixir
alias SceneServer.Movement.Scene
%{active_rolls: rolls} = Scene.observe_loot_rolls(scene)
roll = Enum.find(rolls, &(cid in &1.eligible_cids))
Scene.cast_loot_roll(scene, cid, roll.roll_id, :need)
Scene.observe_loot_rolls(scene).recent_roll_results
```

按 `roll_id` 关联 `mob_loot_roll_opened`、`mob_loot_roll_settled`（含每人的 choice、auto、roll）和异步入账回执。胜者入账失败或容量不足查 `mob_loot_roll_failed`。本入口仅在服务端可用，未增加线协议。

`Scene.observe_mobs/1` 提供 `loot_enabled` 和最近 32 条 `recent_loots`，最新在前。按 `mob_loot_granted` 或 `mob_loot_failed` 查 `loot_key`、角色、物种、铜币、材料与失败侧。World 和 Economy 分别限时 5 秒，独立去重。超时结果未知，先核对两本账，补发沿用原键、原角色及原数量。回执仅驻内存，进程退出可能中断发放，无自动补发。

已有服可直接运行下列 release 命令。重跑保留同编号的轮次、冷却和存活数。登记失败前已写入的项仍在，删除领地条目不会撤回在线领地。只通过 RPC 登记的改动在重启后消失。

```bash
bin/voxim_server rpc 'Code.eval_string(File.read!("/srv/voxim/mobs/register.exs"), territories_file: "/srv/voxim/mobs/territories.json")'
bin/voxim_server rpc '{:ok, route} = WorldServer.Movement.route(1); IO.inspect(SceneServer.Movement.Scene.observe_mobs(route.scene_ref))'
```

青岚包在 Scene 1 登记七个领地，六种生物合计上限 30 只。每个候选点只读自身宏格列，在锚点上下 16 层按最近可站立脚高落地。液体、细化和未知格不作落脚依据。脚点经玩家地块与青岚主权城区检查后才生成。无地面或受保护可换点，读取失败中止本轮。查看 `mob_spawn` 的 species、pos、territory_id 以及 `mob_spawn_skipped` 的 reason。入场玩家靠近活跃野怪时收到 kind 2、中文物种名与胶囊中心。

单场和本地、远端拓扑均传入 `sovereignty_enabled: true`。保护读取在同一任务内解析一次权威 World，并检查地块与主权，合计等待上限 500 ms。主权进程缺失或查询异常时拒绝生成。独立测试没有主权服务时显式传 `sovereignty_enabled: false`，地块检查依然有效。仅纯场夹具可使用 `Spawner.step/5` 直接采用预设脚高。

以下 IEx 示例用 XYZ 锚点 `foot` 在线登记。热源列表只在当前 Runtime 生效。

```elixir
spec = %{id: :forest, species_id: :wolf, anchor: foot, radius_m: 4.0,
         max_alive: 3, respawn_delay_ms: 5_000, pack_id: :grey, active_hours: {18, 6}}
:ok = Scene.put_mob_territory(scene, spec)
:ok = Scene.put_mob_heat_sources(scene, [%{pos: foot, temp_k: 650.0, radius_m: 3.0}])
Scene.observe_mobs(scene)
:ok = Scene.put_mob_heat_sources(scene, [])
:ok = Scene.remove_mob_territory(scene, :forest)
```

- Spawner 只调度生成。可省略 active_hours 表示全天，起始小时包含、结束小时排除，允许跨午夜。pack_id 取 nil 表示独居。每个领地每步至多补一只，死亡或尝试后冷却。半径为零只试锚点，其他情况最多试四点。保护查询异常立即停止该轮并报告 mob_spawn_skipped。移除领地保留现存成员。
- Scene.observe_mobs 返回 territories、heat_sources 数量与 weather_mode、weather_health、weather_error。未配置为 static，本地 ets 用 Weather.sample_at/3，subscription 用 Scene 同步宏观帧及空间配置。参与步进的个体按脚点取值。缺样时报告 unavailable 与 mob_weather_unavailable，低频空步保留上次结果，有成功采样且同拍无失败才恢复。缺样停算环境换热和新视觉刺激，仍推进仇恨、动作、回巢超时和退休。遮挡读取失败也按同拍存活身份清退离场者。热源整表替换时校验并建立 XYZ 索引，不自动订阅燃烧体素。观察单体的 territory_id、skin_k、burn_dose、frost_dose、movement_factor、max_awareness 和 action。
- Projectile 每轮每场一次批量取非休眠活体，Runtime 和单个玩家的读取上限各为 100 ms。玩家主动回复未就绪或已正常退出时跳过，超时或异常退出按缺样处理。Scene 收到 Runtime 的 DOWN 并撤销投影后该区野怪集合为空，玩家继续参与。缺样记录 projectile_scene_unavailable，可能穿越缺样区的弹丸维持原年龄。未配置 bounds 时缺样影响本轮全部飞行，爆发只返回完整场候选。Runtime 接纳期限为 500 ms。普通飞行体暂不可用交 World 重投，野怪爆发未交付时返回明确拒绝，经现有 World 退款入口处理。爆发使用物种质量和 World 分配的机械能。投射物组织热与机械外伤共用一条回执，连续烧伤在后续场步积分。只有具备完整玩家生命身份的命中才产生受击仇恨。世界源和野怪没有 Gate 通知。
- 观察 mob_died 和 died_at_ms。死亡立即移出战斗与投射物候选。Scene.observe_mobs 返回 corpse_publish_ms，默认 5_000 ms，保留期更短时取保留期。可显式设置 0 到 corpse_retain_ms 之间的整数，0 表示立即停止发布。窗口内只发布原身份、死亡位置、零速度和 body_status 2 的复制投影。场时间达到窗口上限后，AOI 正常发送 EntityLeave。观察者提前离开视野仍按原有规则退场。
- Scene 启动选项 corpse_retain_ms 默认 15_000。到期首步发 mob_retired，清除个体、回执和群落损失，编号单调递增，旧编号返回 not_found。15 秒、四次候选、100 ms 采样预算和视距比例 1 − fog 均为原创取值，依据和验证边界见设计稿 §9。

运行上文野怪与接缝命令，另在 apps/world_server 下执行以下命令。测试使用真实 Scene、Player、Projectile、冻结收据构造和爆发能量分配，手工提供弹道与 World 选定的接触能量，未启动完整在线世界。

```bash
mix format --check-formatted lib/world_server/movement/projectile.ex test/world_server/movement/{projectile_mob_test,projectile_wiring_test,projectile_scene_down_test}.exs
mix test --no-start test/world_server/movement/projectile_mob_test.exs test/world_server/movement/projectile_scene_down_test.exs test/world_server/movement/projectile_wiring_test.exs
```
