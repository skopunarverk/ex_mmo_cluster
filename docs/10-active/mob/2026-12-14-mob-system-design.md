# 野怪系统设计决策稿（2026-12-14）

[工程约束](../../../AGENTS.md) · [测试规则](../../../../Voxim/Docs/Testing.md) · [源码、调用与复跑](../../../apps/scene_server/lib/scene_server/mob/README.md)

## 1. 产品边界

| 决策 | 本片含义 |
|---|---|
| D1 传统风格化低模 SkeletalMesh（1b） | 未来由客户端按 species_id 映射骨骼网格和动画。此处包含权威数据、动作选择与受击结算。 |
| D2 生态与 MMO 并存 | 荒原鹿受惊逃离，荆棘野猪近战冲锋，灰狼群体协作、失伴溃逃，遗迹秘术师拉开距离、识别施法并打断。 |
| **D3 建筑保护** | **2026-12-14 用户确认：不给玩家太大压力，默认零拆家 + 软反逃课**。无破坏方块的动作。近战不可达超时回巢，远程仅在无遮挡且射程内压制。 |
| D4 单 Scene 千只以上 | 纯值场、三维空间索引和三档调度。规模目标仍需真实 Scene 验收。 |

Slice 0 只有可独立测试的纯计算。野怪由场持有，不启动住民 NpcServer 进程，不写永久角色记录。Slice 1 已接唯一 Scene 组合根、World 保护区和宏格寻路、工具受击、AOI 与复制，见 §6。Slice 2A 处理主动出招与坐标锚点，见 §8。Slice 2B 接入投射物、天气、手动热源列表、领地与死亡退休，见 §9。Voxim 骨骼动画及双端验收、捕食、掉落留待后续。燃烧体素自动推送、连续胶囊碰撞、持久化与网络验收仍在范围外。

## 2. 所有权与帧内顺序

```mermaid
flowchart LR
  A["Scene 时间、存活身份、环境投影"] --> B["Field 依 FIFO 消费一跳呼救"]
  B --> C["XYZ 邻格 ∪ 非休眠集合"]
  C --> D["Body 积分与死亡清理"]
  D --> E["Threat 感知、衰减、逐候选选敌"]
  E --> F["冻结目标、群落损失与可战集合"]
  F --> J["撤销或释放到期前摇、结束到期后摇"]
  J --> G["Tactics 每目标六个近战槽、两张共享令牌"]
  G --> H["仅合法候选评分，检查实际位移方向"]
  H --> I["Field 更新空间与交战索引，返回事件"]
  I --> K["Runtime 异步复核 → Player.receive_effect → 命中回执刷新接触"]
  E -.自主首战，下一步消费.-> B
```

- `Species.all/0` 是静态目录。`Species.ids/0` 从目录推导。`Species.fetch/1` 拒绝未知物种，已接纳的内部身份用 `Species.fetch!/1`。物种的 attacks 只列攻击招式。逃跑、停留和接近由战术层单独产生。
- `Field.spawn/4` 同时登记活体网格和群落。按玩家 XYZ 三轴各自的 `floor((坐标 ± 半径)/32)` 枚举邻格，精确球距过滤。非休眠集合 active_ids 包含 ambient，受击、援助和嘲讽立即唤醒。有仇恨、警戒、作战、逃离、回巢或表皮仍在积伤时保持活跃。角色离场按存活投影清退。无人区休眠不定时扫描。群落随生成、死亡和退休维护存活、死亡数，独居者无群落。
- `Field.step/5` 每步只使用传入的正 dt_s。now_ms 仅作到期和历史时刻判断，跳过的休眠和低频时间不补算感知、热量、运动或不可达计时。远处交战目标按身份查询。常态工作量随邻格内对象、非休眠对象、局部观察对、待处理呼救与交战组变化。密集同格多次呼救仍需逐次查邻居。仅显式 `Field.observe/1` 遍历全场。
- `Threat.sense/7` 用视锥、遮挡、能见度、噪声积累警戒。Field 为本帧每对野怪与玩家计算一次距离，只在物种视距和最大攻击距离的较大值内查询一次遮挡，感知和战术共享结果。警戒项按身份记录分数和最后感知坐标，受击直接记录来源。静默时只衰减分数，离场或衰减至零时删除整项。警戒逃跑和查探选分数最高者，平分取较大身份。角色身份是 `{entity_id, entity_epoch, life_generation}`。`Threat.tick/5` 对失效身份立即清退，嘲讽锁定优先。其余在冷却后，以当前目标分数为基准，按**每个候选自身距离**严格筛选，再取最高分，平分取较大身份。当前目标失效时直接重选。
- 首次受击、自主感知进战和首次嘲讽以 direct 入队，同物种或同群、未在交战或回巢者可接援。assisted 进入不转发。步间受击在下一次步首先消费，步内自然首战同样排入下一步，按野怪 ID 确定同帧顺序。`Field.apply_heal_event/6` 仅通过威胁表反向索引向患者交战者分摊实际治疗，不修复野怪。`Field.taunt/6` 成功返回 `{:ok, field, events}`。嘲讽、自然换目标和回巢清目标走同一出口，立即撤销旧追逐计时、动作、评分、槽位与令牌。
- `Tactics.classify/4` 判定硬状态。`Tactics.assign_slots_and_tokens/4` 按完整目标身份分组，先扣现有前摇占用，攻击从目标上次获证者的下一位开始，纯走位者按场步序轮用剩余侧槽，近战取最近空槽。无配额、后摇或冷却中不得发起对应攻击。只有评分胜出的攻击才占证。攻击动作不隐含位移。受击与主动命中回执刷新 last_combat_contact_ms。
- 确认无路或火区阻断时停止推进并朝向目标观察，按 `{target_key, elapsed_ms}` 累计连续受阻时间。槽位受阻且尚未进入近战距离时，尝试目标连线上近战范围边界点。该点仍受阻或热区阻断追逐时，沿用同一目标计时。远程有视线且在射程内可原地施法。每次实际位移还须由环境明确许可该方向。畏热区为线性衰减达到物种阈值的球面加裕度，区内后撤，区外若目标连线穿过危险球就停留。地形绕行走 Path 的三维格路径和净空拉直。追逐期读取失败、限额或节流只暂停本步，不累计阻断时间。回巢期间冻结身体，拒绝新作用与嘲讽并忽略呼救，归位恢复空闲。回程被地形、火源阻断或导航暂不可判时，按 `{:home, elapsed_ms}` 累计连续受阻时间，成功推进清零。达到物种 `unreachable_timeout_ms` 时在原地回到空闲、结束免疫并发出中止事件。

## 3. 身体与事件

遵循 [Combat-Action-Design §1.1](../../../../Voxim/Docs/Combat-Action-Design.md#L32-L78)。冲击必需 effect_id、life_generation、kind=:impact、正 impact_j、contact_kind（blunt 或 sharp）和 part（head、torso 或 legs）。按 §6 的锐钝和物种部位系数折算焦耳后除以韧性，动量只随工具输入传递。离散热量允许正负焦耳，表皮以能量为唯一状态，`Body.skin_k/2` 推导温度。每笔作用不累积持续剂量。`Body.step_thermo/4` 只在真实参与的当步积分一次，空闲且未交战时随时间自然恢复。无即时抹伤或促愈作用。

`Body.apply_effect/4` 核对生命代次，同代重投优先返回原回执，仅对新作用检查死亡和执行 Field 提供的回巢、身份及 Harm 接纳函数。独立身体调用使用 `Body.apply_effect/3`。同一生命的 effect_id 在 Map 中保留原回执，空间与接纳数线性相关。重投不重复扣伤、加仇恨或呼救。死亡终止该代，Body 拒绝新作用、保留本代回执到该个体退休，Runtime 由原记录重建公开回执。身体以 `Body.lethal_level/2`、`Body.life/2`、`Body.movement_factor/2` 推导生命和移动能力。离散和连续作用共用身体终止判定与场内死亡清理，状态及动作置 dead，清空仇恨、槽位、令牌、追逐计时并退出空间、活跃和交战索引。保留终态供 `Field.observe_mob/2` 查询。

| 入口 | 对外事件 |
|---|---|
| `Field.apply_effect/4` | 成功回执 events 中一次性给出 `{:mob_died, id, generation, :impact}`。无新事件时为空列表。 |
| `Field.step/5` | `{:mob_died, id, generation, :thermal}`、`{:mob_evade_aborted, id, reason}`（`reason` 为 `:unreachable`、`:fire_boundary` 或导航返回的不可用原因）、`{:mob_state_changed, id, old_state, new_state, reason}`、`{:call_for_help_accepted, caller_id, receiver_id, key}`。 |
| `Field.taunt/6`、`Field.step/5` | `{:mob_target_changed, id, old_key, new_key, reason}`，原因分别为 `:taunt`、`:threat`（当步选敌或失联）或 `:evade`（回巢清除）。 |

## 4. 依据与取舍

参数唯一取值见[物种目录](../../../apps/scene_server/lib/scene_server/mob/species.ex)和各模块。引用只支撑相应机制，不能证明游戏平衡。下表标明沿用的项目契约与仍需标定的取值。

| 组别 | 依据、适用范围与取舍 |
|---|---|
| 物种几何、质量、跨步、移速 | 鹿、猪、狼、秘术师各组均为**原创取值（待实玩标定）**。几何与质量为作者数据，本片不据此声称已接碰撞或动量。 |
| 物种核心温度、皮肤与核心热容、导热、隔热、面积、代谢、韧性 | [玩家热网络](../../../apps/scene_server/lib/scene_server/body/thermo.ex)提供热容、热阻和能量平衡先例。缩为核心与表皮两节点以降低单体状态成本。各物种参数、初始温差 3 K、代谢和蒸发响应、320 K 以上每 K 18 W 的外热近似均为**原创取值（待实玩标定）**。 |
| 烧冻伤及生命 | 直接读 [SceneServer.Body.params/0](../../../apps/scene_server/lib/scene_server/body.ex) 的对流、辐射、烧冻伤温度、倍增温差和范数指数，复用其 severity/2 冻伤分级与 combined_level/2。玩家烧伤率为私有函数，按同一参考温度和指数上限 64 对齐。野怪用表皮近似接触组织，烧伤致命剂量 8 s、核心温差带 −9/−2/+3/+6 K、终止水平 0.02、重伤减速与自然修复速率为**原创取值（待实玩标定）**。 |
| 感官与习性 | 视距、半角、听距、视觉 28 加距离项 92、听觉 65、每秒衰减 14、警戒 40/进战 100、习性智力、协助距离、怕热阈值、0.5 m 裕度、胆怯与失伴阈值为**原创取值（待实玩标定）**。 |
| 威胁与滞回 | [TrinityCore ThreatManager](https://github.com/TrinityCore/TrinityCore/blob/master/src/server/game/Combat/ThreatManager.cpp#L571-L599) 明确考虑远程未过 130% 时其他近战仍可过 110%。此处以小表逐项筛选代替堆，严格大于。近战距离加 0.8 m、1.5 s 冷却、自主 10、援助 8、冲击系数 100、温差绝对值系数 2.5、治疗一半均摊、嘲讽最高分乘 1.1 加 1、失联 2 s 后按 8 s 半衰、超过 12 s 移除为**原创取值（待实玩标定）**。 |
| 战术与群体 | [Game AI Pro 第 9 章 An Introduction to Utility Theory](https://www.gameaipro.com/)支持按情境给可行动作评分。招式组合、射程与偏好距离、冲锋扑击 3.5–10.5 m、施法/打断分数、拉扯曲线、惯性 15%、回巢距离与宽限、不可达时限、逃跑加速 1.25、六槽半径 2 m 与共享两令牌均为**原创取值（待实玩标定）**。前摇跨步占用目标配额，见 §8。 |
| 网格、LOD 与步长 | [本仓 AOI](../../../apps/scene_server/lib/scene_server/movement/aoi.ex) 已用 XYZ 32 m 分格。[固定步进](https://gafferongames.com/post/fix_your_timestep/)说明数值积分依赖受控步长，此处由 Scene 提供 dt，不把观察空窗视为连续输入。active 进入 36 m、离开超过 40 m，建议每 100 ms；ambient 进入 72 m、离开超过 76 m，间隔 500 ms；dormant 靠邻近或事件唤醒。距离与频率均为**原创取值（待实玩标定）**。 |

## 5. 测试矩阵与进度

每例从新场或新身体开始。算法测试手算伤势、分包等价、生命代次、警戒与 100/115/125 选敌；纯模块联合测试通过生成、作用、嘲讽与连续推进检验 XYZ 边界、9.8 s 唤醒、远距事件、共享令牌、换目标、高台、鹿逃跑、篝火轨迹、群体失伴、回巢免疫、FIFO 一跳和双路径死亡。环境纯回调只替代只读场景投影。微基准单独构造 1,000 只狼、1 名玩家，50 步预热后采集第 51–250 步，按末态共享堆词数折算场字节，不含 VM 总内存。无墙钟阈值。

2026-12-14 基于工作树 71dc1f90 与未提交野怪文件。首轮旧实现反例 0/16，包含跨 Y 休眠、首帧三张令牌、野猪移动到高台、离散热量提前增加剂量。命令和夹具见相邻 README，输出至 WSL 标准输出。

首轮复跑环境为 WSL Linux x86_64，Intel Core i7-13700F，OTP 29，Elixir 1.20.5。格式检查通过。确定性测试 21 项通过，排除 1 项微基准；单跑微基准 1 项通过。首轮末次测试均无编译警告。此前并行开发期间曾在范围外的 mmo_contracts 与 voxel_region 出现 Items 参数数量不匹配警告，未改动这两处。

| 活跃 / 低频 / 休眠 | 200 步墙钟总计 | p50 / p95 | 末态 Field 字节 |
|---|---:|---:|---:|
| 16 / 64 / 920 | 27,031 µs | 117 / 217 µs | 387,608 |
| 100 / 0 / 900 | 93,669 µs | 430 / 756 µs | 418,512 |

仅为纯内存微测，不含 World、Path、AOI 或 QUIC。共享工作站的调度负载会影响分位数。
## 6. 二审修复与回归结果

- 从合法出生和受击开始，分别封路、在巢点放置火源，按 100 ms 步长验证持续受阻可见退出免疫。窄道中单独阻断槽位和近身点，检查可行替代方向和连续阻断超时。参考 [Nav2 SimpleProgressChecker](https://github.com/ros-navigation/navigation2/blob/main/nav2_controller/plugins/simple_progress_checker.cpp) 的有限进展时限。这里已知每步方向是否获准，以 Scene 的 dt 和物种时限计时，无需另设采样窗口。
- 按 [UE AI Perception 的刺激来源与位置](https://dev.epicgames.com/documentation/en-us/unreal-engine/ai-perception-in-unreal-engine) 将最后感知位置绑定到个体。验证远距受击过期、两侧警戒只剩单侧和遮挡查询次数。
- 依 [AWS 幂等请求的等价回执](https://aws.amazon.com/builders-library/making-retries-safe-with-idempotent-APIs/) 先辨识同生命重投，再拒绝回巢新作用。通过回执、目标事件和动作视图核对重投、嘲讽与清目标。沿用上节纯值夹具和 README 命令。

二审先运行 `mix test --no-start test/scene_server/mob/field_scale_test.exs --seed 0`，原实现 13/20 通过，新增 7 项均失败。修复后按 README 复跑，格式检查通过，28 项确定性测试通过，默认排除 1 项微基准，单跑基准 1 项通过，无编译警告。野猪在第 45 个受阻步原地解除免疫，狼在侧槽与近身点都受阻的第 55 步放弃追逐。远距受击者失联和双侧噪声案例均未丢失仍有效的警戒位置。两种密度沿用上节窗口与口径。

| 活跃 / 低频 / 休眠 | 200 步墙钟总计 | p50 / p95 | 末态 Field 字节 |
|---|---:|---:|---:|
| 16 / 64 / 920 | 32,943 µs | 128 / 288 µs | 387,016 |
| 100 / 0 / 900 | 96,152 µs | 419 / 886 µs | 418,896 |

## 7. 终审收口（无槽轮休阻断计时）

- 终审复现 7 狼轮转占用 6 个封闭侧槽时，无槽轮空会清空同目标阻断计时导致永不脱战。改为 `Tactics` 保留同目标计时、`Field` 仅在实际推进或有效出手时清零（无槽轮休只暂停累计），换目标仍立即清零。
- 补入 7 狼轮转反例后 WSL 复跑：格式检查通过，**29 项确定性测试通过**（默认排除 1 项微基准），单跑微基准 1 项通过，无编译警告。
  - 16 / 64 / 920：200 步墙钟 27,570 µs，`p50 = 112 µs / p95 = 207 µs`，末态 `Field` 387,016 B；
  - 100 / 0 / 900：200 步墙钟 87,494 µs，`p50 = 402 µs / p95 = 700 µs`，末态 `Field` 418,896 B（纯内存微测，不含 World/Path/AOI/QUIC）。

## 6. Slice 1 接线决策与验证计划

Scene 每六个公共 tick 发一次缓存角色投影，按 tick 换算场内毫秒，每步推进 100 ms。沿用 [OTP GenServer.cast](https://hexdocs.pm/elixir/GenServer.html#cast/2) 与本仓 Replication 分离发送者和运算进程。Runtime 与 Scene 互相监视，独占 Field，CLI 与工具在调用进程等待结果。Replication 只合入靶标和导出白名单。身份用 u64 最高位隔离 PostgreSQL 正 bigint，随后 31 位 Scene 和 32 位场内顺序号，超界显式拒绝。每个 Runtime 初始化时生成非零随机 u64 作为 runtime_epoch，直接用于野怪 entity_epoch、身份和首个 life_generation。Slice 2A C+ 已替换随 BEAM 重启重置的 System.unique_integer，见 §8.3。

| 决策 | 依据与取舍 |
|---|---|
| 冲击 | 沿用 [玩家 Body](../../../apps/scene_server/lib/scene_server/body.ex) mechanical_sharp_factor 与 mechanical_e50_j。原创简化为锐钝系数乘躯干与命中部位 E50 之比，再按物种韧性归一；只有直立秘术师应用该比值。鹿、猪、狼按整体承受，保留 ToolHit 的原部位回执。动量随输入传入，本片无野怪击退积分。 |
| 路径 | 沿用 [Path.find 与 smooth](../../../apps/scene_server/lib/scene_server/movement/path.ex) 及 [NPC 占用取样](../../../apps/npc_server/lib/npc_server/body.ex) 的宏格净空规则。[Detour 路径走廊](https://github.com/recastnavigation/recastnavigation/blob/main/DetourCrowd/Source/DetourPathCorridor.cpp) 提供复用与失效先例。本片复用剩余路点，按碰撞版本失效，独立限制每次发现节点数。 |
| 验证 | 在 WSL 运行 mob 目录与 movement 的 tool_action、voxim_scene、voxim_replication、voxim_aoi。小网格手算绕行、台阶、预算与缓存。每例独占时钟与 Scene，自正式 join、Ready、spawn、tick 开始，观察本地及邻区生命周期、工具回执、回巢免疫和死亡。World 与 BodyStore 使用替身。命令见相邻 README，证据为当前工作树 Mix 标准输出。不验 PG、QUIC、UE 或容量。 |

### 6.1 落地与实跑（2026-12-14）

- 高位实体只进入 Replication.targets。Session.State.grounded 为 1，yaw 用 `round(rad × 65536 / 2π) mod 65536`，Slice 1 位置曾取脚点，Slice 2A 已统一为胶囊中心，速度按本步位移除以 dt。profile 在 Relation.blank 上填物种名。邻区只收白名单字段，不转发远端帧。不改 kind 以外的协议含义，species_id 留待 Slice 2。
- Slice 1 时 WorldServer.Movement.Projectile 仍依赖 PID。保留 Scene.tool_candidates/1，Scene.combat_targets/1 按实体编号给出 PID 与野怪句柄。ToolAction 使用带球心、半径和可选探测对象的 /3、/4，在调用侧一次取回球内野怪上下文。当前投射物接线见 §9。g=5 使用物种半高抬升后的胶囊中心，g=6 交 World.tool_intent，目标提交复核当前 Harm 区域。新作用拒绝死体和回巢，已提交的 action_key 始终读原回执。
- 原创预算待实测标定。每次搜索上限 512 个节点，目标、移动和备选近身点各自节流 500 ms。取样为起终格外接盒水平各扩 3 格、下扩 2 格上扩 3 格，上限 32768 格。仅在该盒内解释 no_path，超限与节流单独可见。视线从脚点上移 0.5 m 取样。真实拓扑的 Replica 经 authority_ref 取 World。环境常量及可观测字段见 [CLI 说明](../../../apps/scene_server/lib/scene_server/mob/README.md)。当时死亡记录与回执保留至 Scene 退出，§9 已改为定时退休。
- WSL Linux、Elixir 1.20.5、OTP 29，工作树基于 f3f28684。格式检查通过，野怪 37 项通过，默认排除的纯内存微基准另跑 1 项通过。16 活跃与 100 活跃两组 p95 分别为 413 和 929 微秒。工具与 Scene 36 项通过，复制与 AOI 22 项通过，最终无编译警告。原工具夹具补上 Player 已读取的 profile，移除重复 scene 键。AOI 首轮在用例结束后 :sys.resume 遇到 shutdown，保留原用例，后两轮各 22 项通过。未复现该清理竞态不代表修复。
- 初始红测验证 Navigation.next/6 与 Scene.spawn_mob/3 尚不存在，狼受锐击和钝击同伤。接线后覆盖宏格绕行和跨层顺序、未知格与搜索限额、保护区、同伴呼救移动、本地与邻区 Enter/Leave、本地 Snapshot、角色 PID 兼容、工具去重与伤害、越界与旧生命拒绝、回巢及致死重投。具体命令与替身范围见上方 CLI 说明。未验真实 World 野怪负载、跨节点复制、UE、QUIC 或多端实玩。

### 6.2 深审修复与验证

在原 WSL 环境用新建的场和角色验证四个反例。World 读取返回错误、超时或退出时，观察不可用原因与在线状态。单独结束 Runtime 验证投影撤回、玩家仍在线。记忆目标移至 2500 m 时统计射线并观察 12 秒清退。平地 15 m 限额或缺页连续 60 步检查战斗和阻断计时，同格移动检查精确落点。移交后以实体纪元 9、会话纪元 28 投递，检查呼救、回执和重投。补充单槽背压、范围候选、生成保护、非法作用、探测与四类线消息往返。沿用 §6 的替身边界和命令，本轮格式检查覆盖野怪、Scene、Replication、ToolAction 和相关测试。Player 的既有无关格式差异不在本次范围，actor_context 只补 entity_epoch。

| 接缝 | 依据、策略与边界 |
|---|---|
| 故障隔离 | [GenServer.start](https://hexdocs.pm/elixir/GenServer.html#start/3) 和 [Process.monitor](https://hexdocs.pm/elixir/Process.html#monitor/1) 支持独立退出与 DOWN 通知。Scene 退出时终止 Runtime，异常退出由反向监视收口。Runtime 退出时 Scene 清空 targets 并立即发布，保留角色在线。不会重建空场冒充恢复。 |
| 只读界限 | [Task.yield 与 shutdown](https://hexdocs.pm/elixir/Task.html#yield/2) 支持超时回收。保护区读 World.protection_holder/2，只允许返回空持有者的格。视线、材料和持有者查询一次最多一个任务，每次上限 500 ms（原创预算，非整步时限）。错误、退出和超时返回不可用并记录 mob_world_unavailable，不猜可见或可通行。 |
| 限距与时钟 | 视距和攻击距离由 Species 给出，超出两者后任何视线结果均不能改变视觉与出招结论，记忆只需身份、距离和失联时间。沿用 [Threat.tick](../../../apps/scene_server/lib/scene_server/mob/threat.ex) 的 12 秒超时。Scene 只允许一帧在途，待处理槽总是保存最新快照。Runtime 确认消费后才发下一帧。跳拍数从公共 tick 差推导，固定 dt，不补跑。 |
| 路点与阻断 | 只接受 Navigation.next 的三态，网格读取失败、搜索和取样上限、节流各有原因。同格目标横移时复用尚未走完的格路径并重新拉直，脚高取站立格。换敌撤销旧路径与追逐时钟。死亡清空路径。原侧槽轮换样例按 500 ms 采样使每次轮换都有搜索机会，仍仅累计 100 ms 的确定阻断。新增目标切换节流期明确停步、到期再移动的断言。 |
| 命中与身份 | [World 工具目录](../../../apps/voxel_region/lib/voxel_region/damage.ex) 保证判定球偏移加半径不超过射程。按眼点、射程加最大物种体高取 XYZ 网格活体，避免丢掉仅顶部相交的胶囊。精确几何仍归 ToolHit 和 World。Threat 键取 Player.actor_context.entity_epoch，回执来源会话取冻结的动作键。 |

### 6.3 深审实跑（2026-12-14）

WSL Linux、OTP 29、Elixir 1.20.5，工作树基于 f3f28684。改前 7 个新增反例全部失败。最终按 [README](../../../apps/scene_server/lib/scene_server/mob/README.md) 的范围执行格式检查通过，野怪 48 项通过，默认排除的微基准另跑 1 项通过，工具、Scene、AOI 联合 48 项通过，无编译警告。四种消息经现有 Codec 往返。暂停期间 10 个节拍只执行 2 步，dropped_ticks 为 8。限额与缺页 60 步后均保留目标、阻断时间为零，2500 米目标 12 秒仍有衰减分数，12.1 秒移除，射线计数为零。移交测试用移交后的身份样本驱动 Runtime，未运行真实跨节点移交。

千只纯值基准现在包含平地 Path，16 和 100 活跃两组 p95 分别为 343 和 1371 微秒。口径已变，不能直接比较原未含寻路的数字。没有验证大量慢 World 查询下的整步耗时、PG、QUIC、UE 或真实容量。原始输出位于本机 WSL `/tmp/mob-close-uuzjjR/terminal.log`，同目录 `red.log` 保留改前失败。

### 6.4 二审收口与实跑

沿用 §6.2 的隔离环境。真实 Scene 中暂停野怪进程，令工具受击请求超时，恢复后用观察屏障检查生命与同键再次提交。纯值场让狼离巢 20 米后玩家离场，改为两格高闭墙或材料读取失败，检查第 55 个无进展步的免疫解除事件与随后致命受击。用同格横移和垂直偏移分别比较 Navigation 缓存与冷算路点。命令沿用野怪 README，限于服务端模块。

- **写请求截止时间**。按 [GenServer.call/3](https://hexdocs.pm/elixir/GenServer.html#call/3) 的超时语义，调用者停止等待后，已入队的消息仍可能被处理。Runtime.receive_effect 默认 5000 ms，接纳前检查同一截止时间，到期返回 `{:error, :request_expired}`，不触碰 Body、威胁或回执。调用端等待超时为 `{:error, :timeout}`，目标退出为 `{:error, :invalid_state}`。同 VM 用单调毫秒，Gate 跨 VM 投递用 [ServerTime](../../../apps/mmo_contracts/lib/mmo_contracts/server_time.ex) 的单调锚点，避免比较两个 VM 的单调钟原点。期限约束尚未接纳的排队写，不回滚已提交但回包迟到的结果。没有重试。
- **免疫活性**。沿用 §5 的有限进展时限和 Tactics.blocked，按实际执行步长计时。追逐期暂不可判仍不累计。回巢期每个无法推进的导航结果都消耗同一无进展窗口，实际位移清零。超时解除免疫并在事件中保留最后一次原因。World 错误的嵌套详情在 JSON 日志中单独转为可读文本。
- **同格几何**。复用 [Path.smooth/7](../../../apps/scene_server/lib/scene_server/movement/path.ex) 的同层扫掠与跨层规则。按 XYZ 目标格和碰撞版本保留格序列及派生路点，不保留网格快照。精确水平目标改变时，若当前脚格仍在格序列中，重读网格并对剩余格路径重新拉直；已偏离该序列则按原节流间隔重算。目标 Y 只决定站立层。精确目标未变时继续消费既有路点。原测试 z=2.9 加半径超出已知格，改用冷算确认先走 z=1.5，另用 z=2.4 验证同格移动无需重新搜索节点。

WSL Linux、Elixir 1.20.5、OTP 29，工作树基于 24439772。新增反例改前 39/43 通过，四项失败。真实超时后生命误降到 90，狼离巢 21.08 米后无进展计时仍为零，换目标后错误直达 z=0.98 或悬空到 y=1.8。修复后 50 ms 超时返回 timeout，恢复后生命仍为 100，同键新请求可结算至 90。闭墙耗尽 512 节点与缺页两种情况均在第 55 步退出免疫，随后可击杀。贴墙调整与冷算同取首点 (3.5,1,0.5)，垂直调整同取 y=1。格式检查通过，野怪 52 项通过（默认排除 1 项微基准），工具、Scene、AOI 48 项通过，无编译警告。完整终端记录在本机 WSL `/tmp/mob-release-wuf2tZ/terminal.log`。未跑跨 VM 授时偏差、QUIC、UE 或容量测试。

## 8. Slice 2A 主动战斗与锚点

按 [Epic Gameplay Ability](https://dev.epicgames.com/documentation/en-us/unreal-engine/using-gameplay-abilities-in-unreal-engine) 的激活、取消、提交冷却与结束边界组织动作。项目沿用 Scene 单调毫秒，跳拍仅检查截止时间，不补发招式。参考 [OTP 进程监视](https://www.erlang.org/doc/system/ref_man_processes.html#monitors)，每次释放只派生一次短命受监视投递，异常退出可诊断。沿用 Player 的去重、CombatAccess、Harm、身体和 apply_tick，避免 Runtime 等待冲量回执。

```mermaid
stateDiagram-v2
  idle --> windup: 可用招式胜出并取得令牌
  windup --> idle: 取消并释放
  windup --> recovery: 出手并写冷却、释放
  recovery --> idle: 后摇到期
```

参数均为原创待实玩标定，部署值以 Species 为准。距离为脚点间 XYZ，角度为水平半角，突进原型（含冲锋及扑击）要求距离严格大于物种 melee_range_m 且不超过该招 range_m。鹿无攻击。单次外伤增量严格超过阈值才打断。

| 物种与招式 | 前摇/后摇/冷却 ms | J | N·s | 接触 | m | 度 | 硬直阈值 |
|---|---|---:|---:|---|---:|---:|---:|
| 狼 melee_attack | 300/400/1000 | 350 | 0 | sharp | 2.3 | 55 | 0.20 |
| 狼 pounce | 500/700/3200 | 550 | 48 | sharp | 10.5 | 25 | 0.20 |
| 猪 melee_attack | 400/500/1200 | 500 | 25 | blunt | 2.2 | 60 | 0.30 |
| 猪 charge | 600/900/4000 | 1100 | 160 | blunt | 10.5 | 20 | 0.30 |
| 秘术师 melee_attack | 300/400/1000 | 380 | 0 | blunt | 2 | 55 | 0.15 |
| 秘术师 ranged_cast | 700/500/2000 | 600 | 0 | blunt | 18 | 15 | 0.15 |
| 秘术师 interrupt_cast | 200/400/3000 | 400 | 20 | blunt | 18 | 20 | 0.15 |

验证沿用 README 命令及夹具。空场三狼按时间检查令牌、撤销、冷却和锁向。独占 Scene 时钟与真实 Player 核对命中、遮挡、权限拒绝、冲量待应用时 Runtime 可读、AOI 双消息中心与脚点。通过 observe_mob 的动作槽、序号、冷却、接触时间及 mob_attack_* 日志关联。Scene 缓存仅有 pending_spell_requests 数量，不代表前摇，不新增轮询。interrupt_cast 只验证感知输入驱动选招，不承诺中断玩家法术。未覆盖客户端及真实 World。

### 8.1 所有权和接纳边界

- Field 先处理死亡、换目标、目标失联和硬状态，前摇取消发 `{:mob_attack_cancelled, id, seq, reason}`。死亡、单击硬直和嘲讽在接纳时即处理，逃跑、回巢和失联在同一步的释放前处理。视线不可用时取消，普通遮挡由出手复核判断。释放发 `{:mob_attack_release, id, seq, spec, key, origin, yaw}`，冷却和后摇从实际释放步起算，落空与权限拒绝也消耗冷却。没有每怪定时器。
- Scene 已用缓存玩家中心减 profile.half_height 得到脚点，仅追加同一观察的 player_pid。Field 导航、射程与遮挡输入均为脚点。Field.center/2 将怪物脚点加物种半高，供 hit_context、工具范围精筛、actor.position 和 AOI 共用。工具网格先按最大半高扩大召回，避免跨格漏选。玩家最新中心只在释放复核时另行转脚点。
- Delivery 按本步身份绑定 PID，读取 Player.hit_context，核对存活、ID 和生命代次，再检查距离、水平夹角和限距视线。作用键 `{:mob_attack, scene_id, runtime_epoch, mob_id, action_seq}`。actor 携带 cid、identity.session_epoch、life_generation、entity_epoch、中心、脚点及 kind/controller 为 beast。Player 只为该键取第五项作为回执序号，仍经 CombatAccess 和 Harm。冲量与工具共用 Movement.Impulse，Player 到 apply_tick 才回复。只有仍在同一目标战斗中的存活野怪才按释放时刻推进接触时间，见 §8.3。
- 首轮狼 90 J 锐击、猪 210 J 钝击均收到回执但生命为 100。按 [Body.mechanical_wound](../../../apps/scene_server/lib/scene_server/body.ex) 的躯干 E50 4000 J、锐击系数 1.5、Hill 指数 1.5、深度下限 0.02 重新选择表中能量，不改玩家曲线。

### 8.2 实跑记录（2026-12-14）

WSL Linux x86_64，i7-13700F，Elixir 1.20.5，OTP 29，基于 25e5f276 工作树。按 [README](../../../apps/scene_server/lib/scene_server/mob/README.md) 在 apps/scene_server 复跑。原始日志位于 WSL `/tmp/mob2a-blbJzC/`。改前 `red.log` 为 32/43 通过，包含前摇、占证、伤害和锚点反例。`turn.log` 复现秘术师后撤时只有一只狼出手，`sleep.log` 复现失联后休眠遗留后摇。最终格式检查通过，野怪 62 项通过，默认排除 1 项微基准，另跑通过。工具、Scene 和 AOI 联合回归 48 项通过，零编译警告、零失败。日志中两条 canonical_incomplete 为 voxim_scene_test.exs 的初始源不完整和 World 丢失反例所触发。服务端夹具中狼在 2.25 m 命中，野猪冲锋排队期间可读到 Runtime 已到第 72 拍、玩家仍满血，冲量应用后生命下降。真实输入侧移、出射程、掩体投影和关闭战斗均不扣血。狼脚点 Y=1 m 时入场与快照 Y=1.5 m，与工具上下文一致。

按原有纯内存平地 Path 微基准，千狼一玩家，预热 50 步，采集 51–250 步，场步 100 ms。表中依次为 p50 / p95 / 200 步墙钟微秒和末态共享堆字节。改前 `baseline.log`，初版 `final.log`，优化后 `verified.log`。初版两组 p95 为 284、1245 微秒，促使检查热点。对未到期且层级不变的 ambient 省去相同索引写入，已锁敌且不需警戒点的个体跳过警戒排名，已有距离的邻格不再补算记忆项，评分用 [Enum.reduce/3](https://hexdocs.pm/elixir/Enum.html#reduce/3) 同步选优并保留评分表，沿用原平分规则。

| 活跃 / 环境 | 改前 | 优化后 |
|---|---|---|
| 16 / 64 | 154 / 262 / 34573 / 434416 | 122 / 256 / 29459 / 435992 |
| 100 / 0 | 649 / 1105 / 142762 / 612616 | 514 / 1096 / 119729 / 617592 |

最终样本的中位数和 p95 未见退化。末态内存增加 1576 / 4976 字节。单窗口会受调度和 GC 影响，不能据此断言性能提升或推断真实千怪容量。微基准不含异步投递、World、AOI 或网络，集成测试未运行 PG、QUIC、UE 或双客户端。

### 8.3 Slice 2A C+ 审查修复

- [GenServer.call/3](https://hexdocs.pm/elixir/GenServer.html#call/3) 超时仅表示调用方停止等待。入队未接纳的作用用双方约定的单调截止期拒绝，已接纳冲量按 apply_tick 完成。按 [OTP 监视标签](https://www.erlang.org/doc/apps/erts/erlang.html#monitor/3) 区分回执和异常退出，[Task.Supervisor](https://hexdocs.pm/elixir/Task.Supervisor.html) 随 Runtime 回收子任务。序号按怪递增，场内索引必须包含 mob_id。同目标仍交战时才使用释放时间推进接触记录。
- [OTP crypto.strong_rand_bytes/1](https://www.erlang.org/doc/apps/crypto/crypto.html#strong_rand_bytes/1) 替代 VM 局部序号，在现有非零 u64 内产生独立随机代次。跨重启碰撞概率极低，有限位宽不承诺数学绝对唯一。令牌沿用按目标排队，每次真实发证才推进游标，避免周期共振。遮挡查询可能等待 World，提交前用新玩家快照重判距离和锁定角。
- 用原纯场和真实 Scene、Player、内存 BodyStore 测试。15 狼 180 步均应完成攻击。暂停玩家、保留已排队冲量、冲量等待中击杀或换敌、阻塞遮挡后移动、销毁 Runtime、独立 VM 取代次和真实 Snapshot 恢复检验接纳、回执、身份与生命周期。复跑命令见相邻 README。主权仍由 CombatLegality 统一裁决，现行 :city 非玩家攻击者均按 :npc_enforcement 放行，城区野怪禁伤区分待后续 mmo_contracts 切片收口。

| 审查项 | 实现与回归判定 |
|---|---|
| P0 接纳截止期 | Delivery 向 Player 原消息入口显式调用 GenServer.call。双方本地按单调毫秒、跨 VM 按 ServerTime 毫秒。已有回执和在途冲量优先处理，新作用在权限裁决后、任何提交前检查截止时间。挂起 50 ms 超时后恢复，未接纳作用不排队、不扣血、不生成回执，已接纳冲量仍可在 apply_tick 结算。等待超时记 timeout_unknown，旧 owner 的 `{:retry, :target_unavailable}` 和 `{:error, :retry}` 均记 deferred_transfer，目标退出记 target_unavailable，均不作为业务拒绝或自动重试。 |
| P0 迟到回执 | 任务以 `{mob_id, action_seq}` 关联，避免不同怪首击序号均为 1 时覆盖。首次回执或带动作标签的 DOWN 通过 Map.pop 消费，清理监视。仅存活且仍在同目标 combat 时更新 上次接触时间（空值按 0）和 release_ms 的较大值。死体、换敌仅记 stale_contact，较老的同目标命中不会回拨时间。场退出由专属任务监督者关闭等待中的投递，已接纳的玩家作用仍归 Player。 |
| P0 冷启动 | 两次独立 elixir 进程加载现有测试构建，原首个代次均为 1，修复后不同。另用相同 Scene ID、首怪 ID、序号 1 重建 Runtime，玩家经离场、重连及内存 BodyStore 中真实 Snapshot 字节恢复，旧回执保留且第二次命中再扣血。 |
| P1 公平 | 前摇优先保留，合格者按 ID 从上次获证者之后轮转，获证后才写 token_cursors。最后一只交战者移除时一并删除。15 狼 180 步改前缺失 3、6、9、12、15，修复后全部完成攻击。首次改动使远距离无攻击资格时七狼仅五只按期脱战，故将纯走位者的侧槽轮转与攻击游标分离。 |
| P1 几何 | 先限距和锁角再查遮挡，遮挡返回后重取玩家快照，同一几何函数重判生命、距离与水平角。阻塞回调期间真实输入移出射程，最终 out_of_range 且生命 100。只查询一次视线，未承诺地形和玩家跨 owner 原子采样。Movement 说明与 ToolAction 注释统一为胶囊中心。 |

### 8.4 C+ 验证证据（2026-12-14）

WSL Linux，OTP 29，Elixir 1.20.5，25e5f276 上的现有工作树。完整终端输出为 WSL `/tmp/mob2ac-6V8AM3/terminal.log`。同目录 `red.log` 为第一轮 47/56 通过（其中两项新投递入口尚未实现），`red-deadline.log` 为投递入口就绪而 Player 尚未修复时的独立反例，暂停后实际多排入 1 个冲量。`alg.log` 保留走位回归，`before.status` 与 `after.status` 各 137 行，`status.diff` 为空。既有并行修改保留，本轮未写其他 app。

在 `apps/scene_server` 运行以下命令。格式通过。野怪 seed 652154，74 项通过，默认排除 1 项微基准，本轮未跑性能。工具、Scene 与 AOI seed 99728，48 项通过。无编译警告、无用例失败。两条 error 级 canonical_incomplete 对应已有 World 丢失和初始数据不完整反例。未运行真实网络移交、跨节点时钟偏差、PG、UE 或 QUIC。移交语义通过真实 Player 在途同键的 retry 回包覆盖。

```bash
export PATH=/home/dyz/toolchains/elixir-1.20.5/bin:/home/dyz/toolchains/otp-29/bin:/usr/bin:/bin
cd /mnt/d/hemifuture/ex_mmo_cluster/apps/scene_server
mix format --check-formatted lib/scene_server/mob/*.ex lib/scene_server/movement/{scene,tool_action}.ex test/scene_server/mob/*.exs
mix test --no-start test/scene_server/mob/
mix test --no-start test/scene_server/movement/tool_action_test.exs test/scene_server/movement/voxim_scene_test.exs test/scene_server/movement/voxim_aoi_test.exs
```

## 9. Slice 2B · 投射物、天气、领地与退休

依据 [TrinityCore Creature.cpp](https://github.com/TrinityCore/TrinityCore/blob/master/src/server/game/Entities/Creature/Creature.cpp) 分离尸体清理与再生期限，沿用 Scene 单调毫秒与 10 Hz 更新。Field 在死亡出口登记时间并按先后出队，连同 Body 回执、群落损失回收。默认 corpse_retain_ms = 15_000 为**原创取值**，在观察和重投窗口与内存间折中，单生命仍按成功作用数保存回执。编号到 u32 上限显式失败。领地以 ID 计活体，移除停止补刷，已有个体照常生存。活动时间为 WorldTime.at_configured 的左闭右开小时区间，允许跨午夜。每步每领地最多一只，死亡和尝试后按规格冷却。以锚点高度在水平圆盘内确定性轮换候选，每轮最多 4 点为**原创取值**，限制保护查询数，未获许可不能刷。作者负责可站立范围。

[OTP gen_server.call](https://www.erlang.org/doc/apps/stdlib/gen_server.html#call/3) 的超时与进程退出在调用侧隔离。沿用 [World 冻结交付](../../../apps/voxel_region/lib/voxel_region/world/structures.ex) 保留的目标身份与编号回路由，按 [Projectiles.receipt](../../../apps/voxel_region/lib/voxel_region/world/projectiles.ex) 的 q_j 和 mechanical 同键原子接纳。爆发采用 World 分配的 energy_j 结算钝伤，无完整玩家身份不造仇恨。沿用 [Weather.sample_at](../../../apps/voxel_region/lib/voxel_region/weather.ex) 在参与步进的脚点读本地 ETS，雾的归一化补数作为视距比例为原创映射。天气不可用显式观测，未配置保留静态环境。局部热源沿用已有热区与畏热算法。

```mermaid
flowchart LR
 Scene --> Runtime
 Runtime --> Spawner --> Field
 Weather --> Runtime --> Field
 Projectile -->|采样与交付| Scene
 Field -->|死亡入队，到期退休| Field
```

测试矩阵（WSL、当前工作树，命令在目录 README）：
- 纯场从空场生成，固定昼夜和场时间，检查保护、配额、冷却、200 次退休的编号、索引和旧键。
- 独占 Scene、只读世界与身体存储替身、真实 Weather 表，改变雾和极寒，观察警戒、冻伤与速度，现场增删 650 K 热源。
- 真实 Scene、Player、Runtime 与 Projectile，经扫掠和冻结回执检查热伤、威胁键、世界源、爆发、重投、禁伤及玩家通知。未启动完整 World 事务、PG、QUIC 或 UE。

### 9.1 实现边界与复现

- 保留 `Scene.tool_candidates/1` 及回调的排序 PID 结果。投射物和爆发共用 Scene 成员快照，按 Scene 的成员 epoch、Player 的当前身份和生命匹配施法者，严禁拿 session_epoch 替换。每轮每场一次 Runtime 批量读取非休眠集合，等待上限取一帧 100 ms（**原创预算**）。缺样隔离与暂停条件见 §10。冻结交付保留 identity 内的场号、本地号、runtime_epoch 和实体号，提交仍校验生命与 Harm。只有玩家端收 ProjectileHit。爆发按实际分配能量记外伤，本切片没有增加野怪击飞运动。
- 胶囊中心、质量和组织热容直接复用 Species。火球先改变表皮焦耳，热步才积分烧伤。持续受冻时暂停冻伤自愈，离开冻伤温区才按原速率恢复。实测改前持续受冻时每秒 8 K·s 的修复会抵消轻度受冻剂量。验证用秘术师在 −100 °C、80 m/s 的作者极值下参与 15,000 次 0.1 秒步进；不推断全部物种在常规暴雪中都会冻伤。
- 生产拓扑的 [peer](../../../apps/world_server/lib/world_server/topology.ex) 只收到宏观帧和空间配置。本机有 Weather 发布者时走 sample_at，peer 明确采用 [Player 的时钟映射](../../../apps/scene_server/lib/scene_server/movement/player.ex) 和 Weather.evaluate_snapshot_at。缺少配置或样本时记录 mob_weather_unavailable，按 §10 维持生命与动作时限。测试在同一节点以独立 ETS 表与真实 :pg 模拟 peer 数据边界。
- 保护区每个候选都走 Field.spawn。用 [OTP rand](https://www.erlang.org/doc/apps/stdlib/rand.html) 的显式状态按领地、轮次、尝试序号产生均匀圆盘点，XYZ 脚点中的 Y 沿用锚点。冷却按尝试或死亡起算，更新规格保留已排定的期限。倒地窗内可读原回执，窗满后同编号返回 not_found。回收验证限于 Field 的结构与计数，无堆内存或整服负载结论。

### 9.2 验证记录（2026-12-14）

WSL Linux、OTP 29、Elixir 1.20.5，工作树基于 25e5f276。执行 [README](../../../apps/scene_server/lib/scene_server/mob/README.md) 中的野怪、工具与 Scene/AOI、World 投射物测试和两项格式检查。最终日志目录为 WSL `/tmp/mob2b-1FLXv2/final/`，前序反例在上一级。

| 日志 | 结果 |
|---|---|
| scene_fmt、world_fmt | 两组格式检查均退出 0 |
| scene_mob | 79 项通过，默认排除 1 项慢基准 |
| scene_adj | 48 项通过，世界源丢失及初始不完整的两个负例各记录一次 canonical_incomplete |
| world_mob | 8 项通过，覆盖 Runtime 暂停、退出与 Scene 缺席 |

编译无警告，测试无失败。改前雾中玩家仍增加警戒，接入后验证了散雾恢复。peer 初次取样不可用，改为消费订阅帧后通过。测试开发中曾将单调微秒误作服务器时间，导致扫掠过长并停止该测试进程，已统一使用 ServerTime.server_us。爆发验算改用目标实际能量分配。接缝回归发现工具回调读取了不属于 PID 契约的 epoch，已恢复纯 PID 回调。已有 50 ms 冲量等待用例曾有一次未观察到入队，未修改时限或断言，单例和最终回归通过，尚未确认该次时序原因。

## 10. Slice 2B C+ · 缺样隔离与活性

- [OTP GenServer 调用](https://www.erlang.org/doc/apps/stdlib/gen_server.html#call/3) 的退出在调用边界归为不可用，日志带 scene_id 和原因。每轮飞行统一取一次各场候选，按 [Box2D 碰撞广相](https://box2d.org/documentation/md_collision.html) 的包围盒筛选思想，在现有 Semblance 三维弦段上按半径扩盒。路由可声明覆盖该场可命中体积的 XYZ 米制 bounds。缺样且不能证明不相交时返回原 age_s，命中为空。生产 Topology 当前未发布该元数据，不能用驻留或旅行范围代替，缺样时保守暂停该轮所有飞行。冻结交付独立于飞行采样，沿用 [Projectiles](../../../apps/voxel_region/lib/voxel_region/world/projectiles.ex) 的重投标记、q_j 及 mechanical 真实字段。
- 天气表失效按 [OTP ETS](https://www.erlang.org/doc/apps/stdlib/ets.html) 读取边界处理，模式与健康分离。天气不明停算新视觉和环境换热，仍由 Threat、Attack、Tactics 推进生命身份、动作与回巢受阻时限。热源在替换时接纳并建立 XYZ 邻近索引，避免每步全量校验。
- 测试从合法生成、受击、离场与独占时钟开始。挂起 Runtime、终止候选 Scene、移除独占 ETS 表，观察首轮阻挡、健康区独立命中、同生命移交、冻结重投、过期未扣伤、幽灵键与回巢超时。纯场走已公开的场步与效果，冲量以真实下发事件确认接纳。命令沿用 README，补齐 World 三个文件的格式检查。

### 10.1 接纳与故障边界

- Scene 的 PID 工具契约保留。每轮只为飞行体生成各区候选状态，成员 epoch 与非休眠集合由 Scene 和 Runtime 分别提供。某区 Runtime 的 100 ms 批量查询超时或 Scene 退出，记录 `projectile_scene_unavailable`。爆发返回完整健康区候选，飞行按上述缺样边界暂停，恢复后从上次已结算年龄重新扫掠。测试路由 bounds 是覆盖可命中体积的闭盒 `{{xmin,ymin,zmin},{xmax,ymax,zmax}}`。
- 同 cid 和同 life_generation 的存活玩家移交时，取当前最高 session_epoch 的身份通知。仇恨沿用发射时的 entity_epoch；未冻结则使用同生命当前成员的真实 entity_epoch。世界源与无完整身份的来源不产生玩家仇恨。实际冻结输入为 `Projectiles.receipt/1` 的 q_j，仅在 Runtime 转成 Body 的 heat_j。
- 采样与交付使用独立预算。接纳后回复超过 100 ms 的反例见 stale 日志，故野怪交付等待取一次现有 World 读取预算 500 ms（原创取值，待实测）。排队过期不会补扣，接纳后回复超时可按同键重读。普通飞行体的超时、过期、owner 不可用返回 `{:retry, :target_unavailable}`，业务拒绝保留错误原因。爆发的单次结算见 §11。调用方只返回标记，World 原有冻结交付流程决定何时再投。玩家分支仍无首次接纳截止期。野怪按分配能量折算外伤，击飞速度留待与 VoxelRegion.World 协同实现。
- weather_mode 取 static、ets 或 subscription。weather_health 取 ok 或 unavailable，weather_error 记录原因。ETS 删除或读取竞态报告 ets_missing。缺样下不能估算依赖空气温度的局部温升，保留组织内部传热与烧冻伤积分。回巢缺少可用天气时按 Tactics.blocked 计时，达到物种时限发 `{:mob_evade_aborted, id, :weather_unavailable}`。热源列表接纳时建三维中心索引，格宽按最大影响半径、畏热边距和已有非休眠邻域计算，邻格按实际距离过滤并保留输入顺序。
- 本轮使用同节点进程、真实 ETS 与独立时钟，移交测试以旧发射身份和真实当前会话验证归因。真实跨节点、PostgreSQL、UE、长稳负载和内存尚未验收。

### 10.2 C+ 验证记录（2026-12-14）

WSL Linux、OTP 29、Elixir 1.20.5，基于 25e5f276 工作树。按目录 README 运行两组格式检查和三组指定测试。完整输出在 `/tmp/mob2bc-9792/verified/`，工作区对照为上一级 before 与本目录 status。

| 输出 | 结果 |
|---|---|
| scene_fmt、world_fmt | 均退出 0 |
| scene_mob | seed 703567，82 项通过，默认排除 1 项慢基准 |
| scene_adj | seed 899696，48 项通过，缺少初始源、运行中丢失世界源两个负例按预期记录 canonical_incomplete |
| world_mob | seed 407704，12 项通过，含 noproc 结构化告警断言 |

改前 redscene 有 4 项失败，redworld 有 5 项失败。现场验证了挂起前区时三发均不穿透，同轮独立弹道命中后方玩家，Scene 被杀也不退出整轮。连续缺天气下第 55 步按时解除回巢免疫，玩家离场当步清退旧键。冲量用例先等待真实 Movement.Impulse 再断言等待超时、重投与结算。首轮冷启动反例暴露初始化无条件读服务器时钟，已将取时留在真实场步。最终 142 项通过，无编译警告或测试失败。未触碰其他 app 的并行改动。

## 11. Slice 2B 二审 · 投递与观测故障边界

依据 [OTP GenServer.call](https://www.erlang.org/doc/apps/stdlib/gen_server.html#call/3) 区分服务端业务回复与调用退出。Player 的通用包装将退出合并成 invalid_state，投射物在 Scene 采样边界直接读取既有 hit_context 请求，预算沿用 100 ms。明确未就绪、正常退场可跳过，超时或异常退出产生区域缺样。Scene 确认 Runtime DOWN 并撤销投影后，空集合恢复为确定事实。玩家冻结交付的 owner 查询同样隔离调用退出。

[普通飞行体](../../../apps/voxel_region/lib/voxel_region/world/projectiles.ex) 的冻结重投与 [爆发结果](../../../apps/voxel_region/lib/voxel_region/world.ex) 的一次性退款使用不同契约。以真实 Runtime 挂起、恢复和同键重投检查超期请求未提交。以测试 Scene/Player 控制查询退出和未就绪，检查混合轮次、前后区扫掠。真实 Scene 退场后检查无界路由两轮。天气用独占 ETS 表验证 ambient 采样间隙，纯场用存活玩家投影与遮挡故障验证离场首步清理。沿用 §10 验证命令，未启动完整 World 账本。

### 11.1 接线与验证边界

- 冻结玩家交付经 safe_scene_call 保护 character_owner 查询。混合轮次中路由进程退出只使该笔交付返回 retry。Scene 读取玩家候选时区别明确的 invalid_state、正常离场和未知状态。超时、异常退出进入带 player_unavailable 原因的区域缺样。Scene 仍持有失联 Runtime 句柄时保守暂停，处理 DOWN 后清空投影、继续读取本区玩家。
- 野怪的普通弹丸暂不可用返回 `{:retry, :target_unavailable}`，键为 `{:burst_shockwave, _, _, _}` 的单次交付暂不可用返回 `{:error, :target_unavailable}`。Field 先纯计算，Runtime 在写入提交点检查 500 ms 截止期，过期候选丢弃。按 [OTP handle_continue](https://www.erlang.org/doc/apps/stdlib/gen_server.html#Module:handle_continue/2) 在回复后、下一条请求前写日志和发布死亡投影。已验证排队超期未扣伤，未实跑 World 能量账本。跨节点已提交但回复在传输中丢失，单凭调用超时仍不能证明未提交，本切片没有跨节点原子结算保证。
- 天气可用性取决于实际脚点采样。空步保留故障，同拍任一失败优先，至少一个成功且无失败才报告恢复。可见度读取失败时暂停新增感知，Threat.tick 继续依赖完整存活投影和同拍距离推进。旧目标清空、动作取消和索引删除复用 set_threat 与 save。
- 反例日志在 WSL `/tmp/mob2b-end818/`。改前 redworld 为 9/14，前区玩家挂起或异常退出导致穿透、owner 查询被杀导致整轮退出、Runtime 退场后停飞、爆发误报 retry。redscene 为 64/66，空步误报天气恢复，叠加遮挡失败时旧目标未清。修复后实测无盒界路由连续两轮命中后区玩家，空 ETS 表连续六步保持不可用，恢复真实天气后到下一采样步才转为健康。遮挡失败叠加天气缺样时，从第一步起连续 60 步旧键均为空。

### 11.2 二审最终实跑

WSL Linux、OTP 29、Elixir 1.20.5，工作树基于 3bb85f08。按 [目录 README](../../../apps/scene_server/lib/scene_server/mob/README.md) 运行两组格式检查及三组指定测试，五条命令均退出 0。完整标准输出及工作区快照在 `/tmp/mob2b-end818/verified/`。

| 日志 | Seed | 结果 |
|---|---:|---|
| scene_fmt、world_fmt | — | 两组 check-formatted 均通过 |
| scene_mob | 308311 | 84 项通过，默认排除 1 项慢基准，14.5 s |
| scene_adj | 853817 | 48 项通过，46.3 s |
| world_mob | 63728 | 15 项通过，5.0 s |

共 147 项通过，零编译警告，零测试失败。接缝组中原有的初始源缺失和运行中失联负例各产生一次预期的 canonical_incomplete 错误日志。共享工作树另有并行改动，未将其纳入本切片。

## 12. Slice 2C 客户端呈现与全链放行总账（2026-12-14）

### 12.1 UE 5.8 客户端呈现（`D:/hemifuture/Voxim`）
- **新增 / 修改文件**：`Source/Voxim/VoxelRender/VoximMobPresentation.{h,cpp}`、`VoximRemoteCharacter.{h,cpp}`、`VoxelWorldActor.{h,cpp}`、`Targeting/VoximTargetingComponent.cpp`、`Targeting/VoximTargetHud.cpp`、`Source/VoximTestOnly/Tests/{VoximMobPresentationTests,VoximNameplateTests}.cpp`、`Docs/R5/tools/test-scopes.json`。
- **关键契约**：
  - 1b 骨骼路线，在不改 Hello 68 线协议前提下按 `Kind == 2` + 物种名查静态尺寸与缩放表（鹿 `0.45/0.75 m`、野猪 `0.55/0.55 m`、灰狼 `0.42/0.50 m`、秘术师 `0.40/0.90 m`，严格与 `Species` 一致），未知野怪名显式告警并跳过创建 Actor（不虚构默认尺寸，不预建空软加载分支）。
  - 拾取射线、视线遮挡与涉水涟漪统一读取目标 Actor 实际缩放胶囊半高与半径（SSOT），不再套用玩家 `0.90/0.35 m`。
  - 名牌相对 Z 按蓝图原头顶净空（`120 - 88 = 32 cm`）动态对齐（如灰狼名牌相对 Z 为 `82 cm`）；`Kind == 2` 禁止人类聊天/思考气泡；目标行与名牌适配野兽文案。
- **验证证据**：UE 5.8 `VoximEditor` 编译 0 error（`Saved/Logs/Mob2C-f0ed9ca9bda9-UBT.txt`）；local Automation 29/29 通过（`Saved/Logs/Automation_20261214_211131_b0.log`）；龙猫 `xhigh` 代码终审通过并放行集成（零 P0/P1）。

### 12.2 服务端与客户端全链放行状态与后续待办
- **已终审放行**：
  - 服务端 Slice 0 → 1 → 2A → 2B 全链路：`xhigh` 终审 **A− 放行**，WSL 确定性测试 147 项全绿、千狼平地 Path 纯内存微测（16 活跃 `p50=183µs / p95=465µs`，100 活跃 `p50=559µs / p95=1,333µs`）；
  - 客户端 Slice 2C：`xhigh` 代码终审放行，UE 5.8 编译 0 error，Automation 29/29 通过。
- **已登记后续待办（不与当前并行 Hello 68 主线冲突）**：
  1. **协议冻结升级**：待并行主线合入后，补齐 `mmo_contracts/session/types.ex` 的 `kind=2` 类型注解，新增独立 `species_id` 与动作阶段（`windup / release / recovery`）线字段，并在 `CombatLegality` 中区分城区野怪与卫兵规则。
  2. **真实野怪骨骼与动画资产导入**（源文件清单见 [`../Voxim/ContentSource/Mobs/README.md`](../../../../Voxim/ContentSource/Mobs/README.md)）：
     - `:arcanist`（遗迹秘术师）：工程已有 `Content/ParagonGideon/Characters/Heroes/Gideon/Skins/Inquisitor/Meshes/Gideon_Inquisitor.uasset` + `Gideon_AnimBlueprint.uasset`；
     - `:wolf`（荒野灰狼）：已下载校验 CC0 `ContentSource/Mobs/Quaternius/Wolf.glb`（51 骨，12 组动画）；
     - `:deer`（荒原鹿）：已下载校验 CC0 `ContentSource/Mobs/Quaternius/Deer.glb`（46 骨，13 组动画）与 `Stag.glb`（38 骨，13 组动画）；
     - `:boar`（荆棘野猪）：已由 `gpt-6.3-astra` 通过 Blender 5.3.1 脚本程序化构建并完成视觉与 GLB/FBX 校验（[build_thorny_boar.py](../../../../Voxim/ContentSource/Mobs/Blender/build_thorny_boar.py)、[ThornyBoar.glb](../../../../Voxim/ContentSource/Mobs/Blender/ThornyBoar.glb)、[ThornyBoar.fbx](../../../../Voxim/ContentSource/Mobs/Blender/ThornyBoar.fbx)、[preview_sheet.png](../../../../Voxim/ContentSource/Mobs/Blender/preview_sheet.png)：2,476 三角面、26 骨、7 组 30fps 动画，宽 `0.67 m` / 含刺高 `1.08 m` / 鼻至尾根 `1.49 m`，风格与 Wolf/Deer 一致）；
     - 扩展小怪储备：已下载校验 CC0 `Bull.glb`、`Fox.glb`、`Spider.glb`、`Rat.glb`、`Snake.glb`、`Wasp.glb`；
     - 下一步经 UE 5.8 Python 管线批量导入为正式 `USkeletalMesh` + `UAnimSequence` + `UAnimBlueprint` 并挂入 `VoximMobPresentation`。
  3. **实机与长稳验收**：真实 QUIC/UE 真机渲染双端联机、跨节点移交与时钟偏差、PostgreSQL 冷恢复、World 爆发退款账本实跑、以及真实千怪长稳容量压测。

## 13. 青岚主世界领地接入

依据 Elixir 1.20.5 官方源码 `lib/elixir/lib/config.ex` 的 runtime.exs 说明，Mix 与 release 在应用启动前读取配置，适合一次解析静态领地包并把按场分组的结果传给本地与 peer Scene。依据 OTP 29 `kernel/src/erpc.erl` 的 call/5 超时及异常契约，沿用 CombatAccess 的 canonical 节点读法，查询失败停止本轮。脚点只认 Movement.Path.position/3 的 standable，单列未确认的格不可站。冷却、轮次、存活数仍由 Spawner 和 Field 持有。

验收使用 WSL 的 `apps/scene_server` 下 `mix test --no-start test/scene_server/mob/`。真实包对照 genesis 城区矩形，临时文件反证坏配置，空 Field 检查找地、换点和故障停止。每例新建 Scene，World 替身提供高低地表，主权替身区分城区，按场钟推进并读玩家 EntityEnter、Scene.observe_mobs 与 mob_spawn_skipped。日志写入 `/tmp/mob-mainworld/`。不据此声称实服地图、双端 UE 或跨节点部署已验收。

```mermaid
flowchart LR
  A[领地 JSON] --> B[Territories]
  B --> C[单场或 Topology 按场分发]
  B --> D[线上登记脚本]
  C --> E[Scene 与 Mob.Runtime]
  D --> E
  E --> F[Spawner 候选点]
  F --> G[Navigation 单列与 Path 站立判定]
  G --> H[Field 检查保护地与主权城区]
  H --> I[Replication 发布活跃个体]
```

2026-12-14 在工作树基线 `640cbf34` 上运行。首次红测 30/39，五个新用例失败，另四个工具用例的 World 替身未跟进倍率契约。将替身调整为中性倍率 1.0 后保留原断言。正式命令及记录如下，路径均在 WSL。

```bash
export PATH=/home/dyz/toolchains/elixir-1.20.5/bin:/home/dyz/toolchains/otp-29/bin:/usr/bin:/bin
(cd apps/scene_server && mix test --no-start test/scene_server/mob/ test/scene_server/movement/tool_action_test.exs test/scene_server/movement/scene_test.exs test/scene_server/movement/aoi_test.exs test/scene_server/movement/replication_test.exs) > /tmp/mob-mainworld/scene.log 2>&1
(cd apps/world_server && mix test --no-start test/world_server/movement/projectile_mob_test.exs test/world_server/topology_test.exs) > /tmp/mob-mainworld/world.log 2>&1
mix format --check-formatted apps/scene_server/lib/scene_server/mob/{navigation,spawner,territories,runtime}.ex apps/scene_server/lib/scene_server/movement/scene.ex apps/world_server/lib/world_server/topology.ex config/runtime.exs deploy/mobs/qinglan/register.exs apps/scene_server/test/scene_server/mob/{territories,scene_integration}_test.exs
```

Scene 104 通过，默认排除 1 项，seed 795388。World 8 通过，seed 36106。额外的 `probe.exs` 在隔离 VM 用 Config.Reader 验证单场和拓扑均取到五项，未设与空白为零，同场重跑两次登记脚本仍为五项。另用 `authority.exs` 经本地 erpc 调真实 Sovereignty.inspect_zone/3，替身进程分别返回城区、高安区和故障，只有高安区接纳。未向线上服发 RPC。

两组回归无编译警告。全文件格式检查在 `config/runtime.exs:93` 报出并行改动 `on_voxels_committed_fn` 需换行，按任务范围保留原有改动。其余九个文件格式通过，见 `format-final.log` 与 `format-isolated.log`。

### 13.1 主权开关与读取时限复审

单场和拓扑组合根明确启用主权，运行时即使主权进程与监督者同时消失也必须拒绝生成。复用一次权威解析完成地块与城区检查，沿用 Elixir 1.20.5 `lib/elixir/lib/task.ex` 的 yield/2 与 shutdown/2，整次保护读取到 500 ms 即回收任务。测试经 Scene 观察缺服务时的拒绝与跳过日志，另用真实 Replica 配合 World 替身，在地块检查返回前挂起副本，验证不再二次等待，并对已挂起的副本验证预算与显式超时。只暂停用例独占进程，结束时恢复并停止。输出在 `/tmp/mob-mainworld/review/`。

- 单场、Topology 本地及 peer Scene 都显式传 `sovereignty_enabled: true`，独立无主权夹具传 false。禁止按进程注册名推测开关。主权故障返回 `sovereignty_error`，保护读取整体到期返回 `{:world_error, :timeout}`。地形单列读取仍有独立预算。成功与跳过事件均保留字符串领地编号原值。核对调用方，只有纯场 `spawner_and_retirement_test.exs` 省略地形回调。
- 在 apps/scene_server 运行 `mix test --no-start test/scene_server/mob/scene_integration_test.exs --only mob_protection`。红测 seed 786540，出现 5,000,753 μs 等待和缺服务误刷一只。修复后 seed 73596 两项通过。测试给调度与日志另留 150 ms，生产限时不变。
- 复跑 §13 两组回归，Scene 106 通过、1 默认排除，seed 327955。World 8 通过，seed 831826。无编译警告。九个文件通过原格式命令，另以 `sed '93{/:on_voxels_committed_fn/d;}' config/runtime.exs | mix format --check-formatted --stdin-filename config/runtime.exs -` 仅排除并行改动，检查通过。
- 运行 `elixir -pa '_build/test/lib/*/ebin' /tmp/mob-mainworld/review/authority.exs`。首次 `authority-recheck.log` 记录 `:undef`，当时共享构建目录有 World 模块更新，因果未确认。诊断运行及原脚本冷启动复跑均通过，见 `probe-zone.log` 和 `authority-cold.log`。在同一 Runtime 上停止本地主权替身后继续拒绝城区刷怪。未启动远端节点或线上服。

### 13.2 死亡动画的复制窗口

玩家击杀时，同一实体和生命代次先收到 `body_status = 2` 的静止快照，再由 AOI 在窗口到期后发 EntityLeave。沿用 Movement.Codec 的 SnapshotRecord 和 SceneServer.Body.status_code/1。Field 已在死亡时移出活体索引并以 `died_at_ms` 记账。按 OTP 29 `stdlib/src/queue.erl` 的只读遍历接口从已有 corpses 队列取候选，只在生成复制投影时判断窗口，无额外定时器或尸体集合。默认发布 5 秒，若已有保留期更短则以保留期为上限。显式值必须在 0 到保留毫秒数之间且为整数。

在真实 Scene、Player、Replication 与邻区中，使用现有地形和工具替身，经玩家工具击杀，观察死亡当拍快照、战斗候选清空和 300 ms 边界的退场。另查默认配置与非法配置。WSL 输出写入 `/tmp/mob-mainworld/death/`。此处只验收服务端复制和协议往返，不覆盖 UE 实际播片。

- Scene 透传 `corpse_publish_ms`，`Scene.observe_mobs/1` 可查生效值。死亡只读投影沿用原 ID、实体代次、兴趣代次与生命代次，速度强制归零。满足 `now - died_at_ms < corpse_publish_ms` 才参与复制。窗口为零时不发布尸体。Field 的活体集合、命中查询、投射物、回执与退休逻辑均未改动。
- 在 apps/scene_server 运行 `mix test --no-start test/scene_server/mob/scene_integration_test.exs --only corpse`。红测 seed 942593，两项失败，未收到死亡帧且无配置读回。修后 seed 160537，两项通过。本地和邻区收到了第 36 拍的死亡状态，第 48 拍仍可见，满 300 ms 的第 54 拍停止发布，下一公共帧内退场，Field 仍可观察死亡记录。
- 按 §13 命令复跑，Scene 107 通过、1 默认排除，seed 912943。World 8 通过，seed 955647。均无编译警告。`mix format --check-formatted apps/scene_server/lib/scene_server/movement/scene.ex apps/scene_server/lib/scene_server/mob/runtime.ex apps/scene_server/test/scene_server/mob/scene_integration_test.exs` 通过。对应输出为 `red.log`、`green.log`、`scene.log`、`world.log` 与 `format.log`。

### 13.3 UE 5.8 材质升级、资产导入与双端 `xhigh` 终审总账（2026-12-14）

- **服务端 `xhigh` 终审**：**A− 放行（零 P0/P1）**。8 个核心模块源码与测试 BEAM MD5 一致，Scene 107 + World 8 共 115 项通过；独立复测慢 Replica/主权超时收敛于 ~500.6 ms、停主权/缺监督者均拒刷城区、工具击杀与热死亡双路径均正确发布只读死亡帧并按窗口退场。
- **客户端 UE 5.8 材质与正式资产接入（`D:/hemifuture/Voxim`）**：
  - 导入脚本 `Docs/Materials/tools/mob_assets_import.py` 一键构建并保存 50 个 `Classification = Global system` 资产：风格化 PBR 主材质 `Content/Voxim/Mobs/Materials/M_VoximMob_Base.uasset`（哑光皮毛/轮廓 Fresnel Rim/硬质獠牙高光/湿润鼻尖/狼与野猪微发光金瞳）与 24 份 `MI_Mob_*` 材质实例，三类四足骨骼网格与全套动作序列（`SK_Mob_ThornyBoar`、`SK_Mob_Wolf`、`SK_Mob_Deer`），以及 `遗迹秘术师` 复用的 `Gideon_Inquisitor` + 4 条原生全量动画与 1 条去叠加受击序列 `Content/Voxim/Mobs/Arcanist/HitReact_Front.uasset`（零 `XRBase` 插件依赖，未改 `Voxim.uproject` / `DefaultGame.ini` / Paragon 源资产）。
  - `VoximMobPresentation.{h,cpp}` + `VoximRemoteCharacter.{h,cpp}`：四大物种统一采用 `SingleNode UAnimSequence` 驱动（`Idle` / `Walk` / `Run/Gallop` / `HitReact` / `Death`），修复跨代（`LifeGeneration` 跳变）受击截止时间清理；`AVoximRemoteCharacter` CDO 直接从 `FVoximMobPresentation::AllAssetPaths()` 持有 24 条软引用，使青岚地图 `L_Qinglan` 的 Windows CookList 从 `0/24` 升至 **`24/24`**（含 47 个 Mobs 包与仅 168/1961 个 Paragon 必需包）。
  - 验证证据：UE 5.8 编译 0 error，Automation **31/31 通过**（详见 `D:/hemifuture/Voxim/Saved/Logs/MobAssets.txt`），D3D12 四物种同屏实拍图 `D:/hemifuture/Voxim/ContentSource/Mobs/ue5_mob_showcase.png` 已目检验收；**客户端 `xhigh` 终审放行（零 P0/P1）**。
- **登记的非阻塞后续项**：
  - P2：`VoxelWorldActor.cpp:2170–2177` 的 Alt 点选在 5 秒尸体可见窗口内会先命中尸体再被过滤，可能短暂遮挡后方活体；可在下轮联调中排除已死远端体。
  - 待真机验收：完整 Windows 打包 Cook、真机 QUIC/UE 主世界联机同屏实跑、跨节点 peer 拓扑与 PostgreSQL 冷恢复压测。

## 14. 击杀归属与权威掉落（2026-12-14）

- Field 在伤害首次接纳后按角色累计实际外伤增量及正热量 / 100000，成功回巢清空。沿用开关，关闭时保持原死亡事件序列，开启时只在有贡献者时追加资格。Runtime 使用既有非零随机 epoch 和生命编号生成键，领地覆盖物种。无新协议。
- 采用 [OTP rand 显式状态](https://www.erlang.org/doc/apps/stdlib/rand.html) 保证同表同键可重放。[Task.Supervisor](https://hexdocs.pm/elixir/Task.Supervisor.html) 隔离写入，按 [erpc](https://www.erlang.org/doc/apps/kernel/erpc.html) 超时语义，超时不能证明未入账。World.material_supply/4 按角色与来源去重，DataService.Economy.grant/4 按流水键去重，分账独立，失败记录原键与各侧结果供人工核对，无自动重试。
- WSL 在 apps/scene_server 执行 `mix test --no-start test/scene_server/mob/{loot,territories,scene_integration}_test.exs`。纯场验证多玩家、归巢、热死亡与重放，真实青岚包对照材料白名单。每例新建 Scene，用工具击杀和内存账本检查同键、登记重跑、部分失败及超时后 Scene.observe_mobs 回执。按 §13 扩至玩家工具、复制、投射物与拓扑接缝，证据在 /tmp/mob-loot/。不据此验收实际 PG、跨节点或 UE 联机。

### 14.1 配置、观测与验证

青岚刷新与掉落统一在 [territories.json](../../../deploy/mobs/qinglan/territories.json) 编辑。四物种的金额、材料单位与非必掉概率为首版可调配置，未做经济平衡验收。旧包缺少顶层表时在线登记不改物种表，启动使用内置表。空集合恢复默认，领地空表禁用该领地掉落。运行命令及回执说明见 [Mob README](../../../apps/scene_server/lib/scene_server/mob/README.md)。

```mermaid
flowchart LR
  A[玩家作用] --> B[Field 首次接纳并累计贡献]
  B --> C[离散或热死亡]
  C --> D{有玩家贡献}
  D -->|有| E[Runtime 按领地或物种抽取]
  D -->|无| F[只记录死亡]
  E --> G[异步写入 World 材料账和 Economy 流水]
  G --> H[最近 32 条回执与结构化日志]
```

WSL 工作树基线 640cbf34，工具链及两组回归命令同 §13。初次红测 `red.log` seed 895354 为 44/53，6 项配置与归属缺口，另 3 项集成夹具使用了不可监视的 World 引用，改回合法 PID 后以 ETS 隔离替身账本。`green1.log` seed 491617 为 53/53。补测真实领地刷新的狼由玩家加热致死并采用领地表。再以 `heal-red.log` seed 493195 复现个体在巢点自然痊愈后仍给旧伤者发奖，改为脱战痊愈时也清空贡献，持续烧伤不提前清除。

最终证据在 WSL `/tmp/mob-loot/`。Scene 119 通过、1 默认排除，seed 734078。World 8 通过，seed 691342。两组均无编译警告。格式仅排除并行改动的 runtime.exs 第 93 行。另以 Config.Reader 检查单场、拓扑启用同一五领地四物种表，真实 WorldServer.Movement.route 本地重跑登记两次，1 项通过，seed 89914。

```bash
export PATH=/home/dyz/toolchains/elixir-1.20.5/bin:/home/dyz/toolchains/otp-29/bin:/usr/bin:/bin
(cd apps/scene_server && mix test --no-start test/scene_server/mob/ test/scene_server/movement/{tool_action,scene,aoi,replication}_test.exs) > /tmp/mob-loot/scene-final.log 2>&1
(cd apps/world_server && mix test --no-start test/world_server/movement/projectile_mob_test.exs test/world_server/topology_test.exs) > /tmp/mob-loot/world-final.log 2>&1
(mix format --check-formatted apps/scene_server/lib/scene_server/mob/{loot,territories,field,runtime,spawner}.ex apps/scene_server/lib/scene_server/movement/scene.ex apps/world_server/lib/world_server/topology.ex deploy/mobs/qinglan/register.exs apps/scene_server/test/scene_server/mob/{loot,territories,scene_integration}_test.exs && sed '93{/:on_voxels_committed_fn/d;}' config/runtime.exs | mix format --check-formatted --stdin-filename config/runtime.exs -) > /tmp/mob-loot/format-final.log 2>&1
MIX_ENV=test mix run --no-start --no-compile /tmp/mob-loot/probe.exs > /tmp/mob-loot/probe.log 2>&1
```

入账替身复现原生幂等契约。未验证真实 PostgreSQL 与材料账持久化、跨节点 peer、QUIC 和 UE 玩家链路。两个账本无跨库事务，任务中断与超时须审计原键，最近回执不提供崩溃恢复。

### 14.2 掉落归属复审

以独立空场复现野猪短追后离巢点 0.54 m 痊愈、随后环境灼烧，以及灰狼同伤拆成 47 + 243 + 10 J 对单次 300 J。前者不产生资格，后者应由尾刀 9 号获得。新建 Scene，NPC 和玩家分别以 ToolAction 击杀，核对伤害、角色、两本替身账与最近回执。复用 §14.1 的 WSL 工具链和接缝回归，证据在 `/tmp/mob-loot/review/`。

- 按 [OTP 数值类型](https://www.erlang.org/doc/system/data_types.html) 和现有 World 投射物整数毫焦口径，将 Body 接纳的外伤增量乘物种韧性还原等效毫焦，正热量也取整到毫焦。按 `外伤毫焦 × 100000000 + 热毫焦 × 韧性毫焦` 累加，避免浮点数破坏平局，保留热量 100000 J 折一单位外伤的权重。单次取整分辨率为 1 mJ，亚毫焦分包不承诺无损。
- 仅显式玩家控制者累计，NPC 仍以完整实体身份建立仇恨。ToolAction 复用 Player 的入场快照，World 直击与爆发交付从结构的 controller 取值，不依赖施法者仍在线。缺失控制者的历史冻结交付不产生玩家贡献。短追后无仇恨、空闲、无持续烧冻伤且真实生命水平已满时清空贡献，不比较坐标。

- `Loot.parse_tables/1` 对原子键直接使用物种编号，只有外部名称查编译期索引。已接纳的 Loot 值原样传递。
- 红测 `red.log` seed 24975，三个反例全红，分别出现旧伤者 8 号、同伤误判给 8 号与 NPC 30 号入账。修正后 `green.log` seed 919727 三项全绿。WSL 在 apps/scene_server 执行 `mix test --no-start test/scene_server/mob/{loot,scene_integration}_test.exs --only loot_review`。
- 由于 World 冻结命中和冲击波交付原先均未携带控制者，增加两个 VoxelRegion 接缝断言，避免只在 Scene 拦截而丢失玩家归属。直击红测见 `voxel-red.log` seed 705628。冲击波首次因夹具缺失 `service_anchors` 未抵达断言，按当前 World 初态补空集合后 `burst-red.log` seed 269339 证实控制者缺失。使用 `cd apps/voxel_region && mix test --no-start test/magic_structure_world_test.exs:1062 test/momentum_magic_wiring_batch1c_test.exs:279` 运行。

§14.1 两组命令复跑，日志根目录改为 `/tmp/mob-loot/review/`。Scene 122 项通过、1 项默认排除（seed 348907，`scene.log`），World 8 项通过（seed 53359，`world.log`）。额外 VoxelRegion 2 项通过（seed 982250，按行选取，其余 48 项未运行，`voxel-final.log`）。无编译警告。账本为契约替身，未实跑 PG、跨节点与 UE。

原 §14.1 格式检查通过，仅排除 `config/runtime.exs` 第 93 行（`format.log`）。额外执行 `mix format --check-formatted apps/voxel_region/lib/voxel_region/{world,world/structures}.ex apps/voxel_region/test/{magic_structure_world,momentum_magic_wiring_batch1c}_test.exs`，四文件均有既存格式差异，整文件检查未通过。保留修改前快照 `before/`，修改前后检查见 `format-voxel-before.log`、`format-voxel-final.log`，规范化绝对目录与行号后 `format-voxel.diff` 为空。未重排并行改动。`git diff --check` 通过。

### 14.3 双端配置化与掉落闭环 `xhigh` 终审总账（2026-12-14）

- **服务端 `xhigh` 终审**：**A− 放行（零 P0 / 零 P1）**。16 文件 SHA-256 与 12 生产模块内存编译 MD5 全吻合；Scene 122 + World 8 + VoxelRegion 投射物 2 共 **132 项通过**、零警告；独立复验短追 0.54 m 痊愈后环境致死零奖、`47+243+10` vs `300` 尾刀平局归 9 号、NPC 工具致死有仇恨无奖、直击与爆发控制者透传仅玩家入账。
- **客户端配置化升级与尸体点选 P2 收口（`D:/hemifuture/Voxim`）**：
  - 新增单一声明式配置 `ContentSource/Mobs/mob_assets.json` 与 `Source/Voxim/VoxelRender/VoximMobCatalog.h`；`Docs/Materials/tools/mob_assets_import.py` 由 JSON 驱动自动生成 `Content/Voxim/Mobs/DA_VoximMobCatalog.uasset`（51 个资产全部标注 `Global system`），消除 C++ 物种硬编码。
  - `VoxelWorldActor.cpp:2187`（`PickAttentionTarget`）在求交前跳过已死亡野怪尸体（`TargetKind == 2 && TargetBodyStatus != 0`），保留倒地玩家可点选与等距小 ID 规则。
  - **客户端 `xhigh` 终审**：**放行（零 P0 / 零 P1）**。独立解码 `DA_VoximMobCatalog` 四行×13 字段与 24 份 `MI_Mob_*` 共 168 项参数与上轮逐值一致，Automation **32/32 通过**，青岚 `L_Qinglan` Windows CookList **`24/24` + `DA_VoximMobCatalog`**（Paragon 仍严格仅收录 `168/1961`）。
  - 登记非阻塞 P2：`AVoximRemoteCharacter` 当前由原生 CDO 固定引用 `DA_VoximMobCatalog`，蓝图子类单独覆盖 `MobCatalog` 时 `FVoximMobPresentation::Find` 不会生效。

## 15. 组队分层掉落（2026-12-15）

沿用 §14 的贡献归属、双账本及失败语义。Field 死亡时冻结坐标与贡献者，Runtime 冻结击杀时最近一拍的 Scene 在线玩家脚点（扣除已撤销成员），与异步返回的击杀者 Party 快照确定名单。最高贡献者必入，队员须在 40 m 内或有贡献。Party 不可用记录 mob_loot_party_unavailable，仅结算击杀者。常规铜币守恒平分，材料个人抽取。稀有物单人直入，多人逐项投票。范围限服务端 Scene API，未新增客户端协议、持久化或重发。

```mermaid
flowchart LR
  Field -->|死亡| Runtime
  Scene -->|10 Hz 场时间与在线玩家| Runtime
  Runtime -->|按角色号查询| Lookup[受监视的查询任务]
  Lookup -->|party_of| Party
  Party -->|队籍| Lookup
  Lookup -->|任务引用与结果或退出通知| Runtime
  Runtime -->|100 ms 查询期限| Runtime
  Runtime -->|个人份额| Delivery
  Runtime -->|多人稀有物| LootRoll
  LootRoll -->|全票或到期| Runtime
  Runtime -->|胜者| Delivery
```

依据本机 OTP 29 stdlib/src/rand.erl 的 seed_s 与 uniform_s 显式状态示例，以固定 exsss 和角色键重放，避免共享进程随机状态。Runtime 直接监视队籍任务并限制查询至 100 ms，查询期间继续推进场步，见 §15.2。投票和截止由同一 Runtime 串行处理，默认 60 秒，未投自动 greed，满 256 条显式记录失败。保留最近 32 条结果，结算与入账回执分开。

验证计划在 WSL 的 apps/scene_server 执行 `mix test --no-start test/scene_server/mob/{loot,loot_roll,territories,scene_integration}_test.exs`。纯测校验配置、守恒、选项及固定同点样本。集成以真实 Scene/Player 加入和工具击杀，替代 Party、World 和经济账本，按角色与来源键核对常规、稀有、超时与故障。再按任务回归 Scene 和 World 两应用并检查格式，证据在 /tmp/mob-party-loot/。

### 15.1 验证记录

WSL Linux，Elixir 1.20.5、OTP 29。基线提交与本轮工作树文件散列见 `/tmp/mob-party-loot/identity.log`。先跑纯测与配置，红测 9 项失败（`red.log`），Scene 接缝反例见 `red-scene.log`、`partial.log`。新玩家激活后推进至下一次野怪采样，避免用上一拍的名单判断本拍入场。在线玩家由真实 Scene 加入，远处玩家实测脚点 X 为 86 m，另测该角色有正热量贡献时获得投票权。覆盖同点破平、全票提前结算、自动贪婪和 256 项同拍到期。

- 目标四文件加 `--warnings-as-errors` 通过 70 项（`focused3.log`）。在 apps/world_server 执行 `mix test --no-start --warnings-as-errors test/world_server/movement/{projectile_mob,projectile_wiring,projectile_scene_down}_test.exs` 通过 15 项（`world-mob.log`）。上述测试未跑客户端、真实组队联网或稀有物生产账本。
- 两应用分别执行 `mix test --no-start --include slow --warnings-as-errors`，使用独立临时 PostgreSQL。全量门禁未通过。Scene 首跑 28 项失败，按仓库 CI 夹具路径补齐 IS 和 E1 后，仪表和碰撞时间线 12 项通过。剩余 15 项施法夹具缺 profile，一项预制体错误码不符。World 首跑 23 项失败、1 项跳过，命名节点补跑 2 项通过，提供 Sekai 样本补跑跳过项仍失败。合计剩余 17 项依赖不可用的 WorldServer.Genesis 旧模块，另有 4 项枢纽服务错误、1 项投射物采样元组不匹配。全量仍有旧接口和浮点模式等警告。原始记录见 `scene_server.log`、`world_server.log`、`scene-fixtures.log`、`world-peer.log`、`sekai.log`。
- 本轮 9 个 Elixir 文件 `mix format --check-formatted` 通过（`format-own.log`）。根级同命令记录于 `format-root.log`，除 config/runtime.exs 第 93 行仍报告 39 个范围外文件，未改写。

#### 两项 P1 审校复验

本轮验证两项边界。三个热死亡在同一拍触发，阻塞队籍读取时以 Scene.projectile_targets/1 的公开 100 ms 预算、场步水位、丢拍数、三条带独立生命键的告警与归属者回执为判据。离场反例在 Scene.leave/2 返回后不再推进时钟，核对下一击的个人入账和既有 Roll 名单。沿用真实 Scene、Player、工具与热作用，场内单测替代队籍和账本，跨应用另行挂起真实 WorldServer.Party。目标命令同上，证据在 /tmp/mob-party-loot/review/。

初版（任务生命周期已由 §15.2 替换）依据 Elixir 1.20.5 的 lib/elixir/lib/task/supervisor.ex（start_child 的独立生命周期）及 task.ex（async_nolink、yield、shutdown 限时组合），将有界等待移入受监督任务。Runtime 只处理冻结击杀事实和返回结果，Roll 期限以击杀场时间为准。依据 gen_server.ex 的 cast 发送语义与 Scene 既有迁移桥的同发送者顺序，Scene 从成员表删除时同时撤销待发快照与 Runtime 的在场资格，不追溯修改已冻结的击杀。

- 红测用 `mix test --no-start test/scene_server/mob/scene_integration_test.exs --only loot_p1`。改前投射物采样返回 `{:unavailable, :timeout}`，角色 21 在离场后仍获 21 铜币、3 单位常规材料且进入新 Roll（`red.log`）。改后两项通过（`green.log`）。
- 无队籍源时仍直接结算。其余在击杀时冻结生命键、个体、物种、配置、归属者、脚点、贡献者、在线玩家与场时间。初版由交付任务回传冻结事实和查询结果，现由 Runtime 按任务引用取回冻结事实。超时按原生命键显式告警，若队籍结果到达时已过 Roll 截止拍，当场结算。Scene 正常离场、Player DOWN 和移交迁出共同撤销后续资格，也从尚未发送的场步中移除旧 PID。旧 Roll 保留原名单。
- 在 apps/world_server 另跑 `MIX_ENV=test mix run --no-start /tmp/mob-party-loot/review/party_probe.exs`。探针挂起独立的真实 WorldServer.Party，用替代铜币账本核对三笔同拍热死亡。第 42 拍及投射物采样单次合计 11,291 μs，dropped_ticks 为 0，三条不同生命键分别记录超时，角色 20 收到三笔各 42 铜币（`party-probe.log`）。单次记录只证明该反例，未做吞吐量验收。
- 按 §15.1 的四文件与三文件命令分别加 `--warnings-as-errors`，Scene 72 项与 World 投射物 15 项通过，零编译警告。根目录对上述 9 个 Elixir 文件运行 `mix format --check-formatted` 通过。本轮日志与版本散列在 `/tmp/mob-party-loot/review/{scene.log,world.log,format-check.log,identity.log}`。本轮验证覆盖离场；移交和 DOWN 经代码路径核对，未另做跨场实跑。未重跑已判定范围外的全量失败。

### 15.2 队籍任务生命周期（2026-12-15）

审校发现 §15.1 的交付包装任务若被杀，内部查询可失去调用者，并丢失整笔击杀。依据本机 Elixir 1.20.5 的 lib/elixir/lib/task/supervisor.ex 中 async_nolink 的 GenServer 示例、task.ex 的 shutdown_receive 与 process.ex 的 cancel_timer，Runtime 直接监视单个查询。冻结事实只留在 Runtime，以任务 ref 索引。查询结果、DOWN、100 ms 超时由同一进程串行取走记录，仅首个事件可结算。结果撤监视，退出记失败，超时强制回收任务。已投递的迟到事件无记录可取，不触发重发。定时器只用于限制外部读取，Roll 仍由场步驱动。

测试沿用真实 Scene、Player 和击杀入口，替代阻塞的 Party 与两本账。使用 Task 文档的调用者链识别 Runtime 直接发起的查询任务，独立终止该任务。核对查询进程退出、仅一条带击杀键的告警、归属者的材料与铜币各一笔，并覆盖原超时窗口。以四个掉落目标文件覆盖正常和超时路径，以三个 World 投射物接缝文件检查 Runtime 的消息处理没有干扰既有交付和采样。证据目录为 `/tmp/mob-party-loot/review2/`。

- 在 apps/scene_server 执行 `mix test --no-start --warnings-as-errors test/scene_server/mob/scene_integration_test.exs --only loot_lookup_down`。改前终止包装任务后，实际查询在 1 秒内仍未退出（red.log）。改后直接收到查询被杀的退出通知，日志只出现一次对应生命键的 `mob_loot_party_unavailable`，角色 20 的 3 单位材料与 42 铜币各调用一次，原查询超时窗口内无重发（green.log）。
- 复跑 §15.1 指定四文件和三个 World 投射物文件，均带 `--no-start --warnings-as-errors`，Scene 73 项、World 15 项通过（scene.log、world.log）。根目录针对上述 9 个 Elixir 文件执行 `mix format --check-formatted` 通过（format-check.log），版本与散列见 identity.log。
- 两组日志均有范围外依赖 `apps/voxel_region/lib/voxel_region/sekai_bridges.ex:226` 的类型警告，`ParcelCodec.write_file/2` 的返回值与 `:ok` 模式不匹配。本轮未改该模块，未重跑 UE 或全量回归。

### 15.3 两层组队掉落与 UE 5.8 死亡离散体素消散 `xhigh` 终审总账（2026-12-15）

- **服务端 `xhigh` 终审**：**A− 放行（零 P0 / 零 P1）**。10 文件 SHA-256 与 8 模块源码/BEAM MD5 一致；Scene 73 + World 15 共 **88 项通过**，9 文件格式检查通过；独立复验真实 `Party.source()` 挂起三怪同拍死亡加投射物采样 5.9 ms 零掉拍、离场/移交/DOWN 撤销后续资格且旧 Roll 可投、强杀队籍查询任务 155 µs 内完成单次入账与单条告警、超时与迟到成功竞态仅结算一次且零孤儿任务残留。
- **客户端 UE 5.8 死亡离散体素点消散特效（`D:/hemifuture/Voxim`）**：
  - 配置化：在 `ContentSource/Mobs/mob_assets.json` 与 `UVoximMobCatalog`（`DA_VoximMobCatalog.uasset`）新增物种主色/余烬微光色/体素尺寸/粒子数/时长/延迟比例，以及全局 `M_VoximMob_DissolveVoxel`、`SM_Mob_DissolveVoxel`（10 cm 纯立方体）；`AVoximMobDissolveFx` 以单 `UInstancedStaticMeshComponent`（4 通道自定义数据）仅采样倒地蒙皮骨，实现自下而上离散微体素凝结亮闪、浮升旋转、缩放归零与独立自毁；失败初始化显式报错自毁且不隐藏宿主、不逐帧重试，单层点云安全防除零。
  - 实拍与验证：UE 5.8 D3D12 四物种消散实拍图 `D:/hemifuture/Voxim/ContentSource/Mobs/ue5_mob_dissolve_preview.png` 已目检验收；**客户端 `xhigh` 终审放行（零 P0 / 零 P1）**，实载 `UnrealEditor-Voxim-7286.dll` 通过专项 Automation **34/34**，编后青岚 `L_Qinglan` Windows CookList 保持 **24/24** 与 Mobs **50 包**（Paragon 仍 `168/1961`）。
  - 登记非阻塞 P2：`VoximMobPresentationTests.cpp:349` 在正式死亡资产丢失时直接读长度，建议先断言非空；真实联网 5 秒尸体窗口、PostgreSQL 持久账本、跨节点 peer 与完整分发打包待开服实测。

## 16. 青岚全栈实机联机验收与地表锚点标定（2026-12-15）

在独立隔离环境（PG 16.15 独立库 `voxim_mob_accept_20261215`、单 BEAM 全栈集群 `HTTP 29640 / QUIC 29643`、真实青岚 baseline、真实 `WorldServer.Party` 与 `WorldServer.Sovereignty`、以及真实 Windows UE 5.8 `L_Qinglan` D3D12 QUIC 客户端）完成全链路实机验收，完整报告、原始日志、PG 账本 CSV 与三张 DWM 实景截图保存在 `.demo/observe/2026-12-15-mob-live-acceptance/`：

- **实机验证通过项**：
  1. **真实 PG 钱包 + 真实 World Overlay 组队分层掉落**：4 人实队（A/B 在场 4–4.6 m、AFK 119 m 外、NPC 队友 4.6 m 内）击杀野怪，A/B 真实 PG 钱包铜币均分增至 21/20 铜且各自独立个人拾取入账真实 `VoxelRegion.World.material_balances`；AFK 与 NPC 全部五次增量严格为 `0`。
  2. **第二层稀有物 FF14 进化版 Roll 点**：秘术师稀有萤石 `23 × 12288` 实测两例——① A 投 `:need`（49 点）对 B `:greed` 于 12 tick 内提前结算并真实入账 A；② 双方未投票满 3600 tick / 60 s 触发自动贪婪（B 53 点胜 A 35 点）真实入账 B。
  3. **城区防刷与 5 秒尸体窗口**：青岚主城区 `(20, 514, 32)` 实测被真实 `Sovereignty` 拒绝为 `{:error, :protected_area}`；五次击杀观察者均先收到 `body_status = 2` 死亡静止帧并在死亡后第 `301 tick`（≈5.017 s）自然 `EntityLeave`。
  4. **UE 5.8 真机 QUIC 实景三连拍（均已目检）**：
     - `01_live_qinglan_4mobs.png`：真实青岚体素草地阳光下，四大野怪（秘术师、荆棘野猪、荒野灰狼、荒原鹿）真实骨骼、风格化 PBR 材质、地面阴影与名牌同框；
     - `02_live_mob_death_anim.png`：真实联网 `ToolAction` 击杀野猪后约 0.54 s 播放屈腿倒地 `Death` 动画；
     - `03_live_mob_dissolve_live.png`：死亡后约 1.42 s 野猪网格与名牌隐藏、原地爆散成片金色微发光离散 3D 体素方块。
- **实机暴露并处理的真实问题**：
  1. **青岚两处野外领地锚点高程偏差（已当场标定修复）**：实测青岚真实地形下 `qinglan_west_deer_meadow` `(-168, _, 24)` 地表高程为 **`482 m`**（原锚点 `516` 低于默认 ±16 m 窗口）、`north_ruins_arcanist_camp` `(416, _, 48)` 地表高程为 **`553 m`**（原锚点 `516` 高于默认窗口），导致两营地首轮未自动刷怪（另三营地 14 只全部正常贴地刷新）。已按 `anchor.json` 实测值将 `deploy/mobs/qinglan/territories.json` 两处锚点更新为 `482.0` 与 `553.0`，并在 `.demo/observe/2026-12-15-mob-live-recording/` 复跑全栈实测确认 **5/5 领地全自动刷满 23/23 只（西鹿 6 / 北鹿 5 / 南猪 4 / 东狼 5 / 北原秘术师 3，全部 23 处脚点可站立）**，同步交付 15 秒实机录屏 `qinglan_mobs_live.{mp4,gif}`（完整记录野猪金色体素消散与秘术师紫红奥术体素消散）。
  2. **非野怪范围的冷重启发现（已登记供 `voxel_region` / `world_genesis` 跟进）**：`server2.log` 复现旧库冷重启时 `VoxelRegion.OverlayLog.term/1`（`:erlang.binary_to_term(..., [:safe])`）在 `World.init` 早于 `world_genesis` 加载原子前解码 `protection` 中的 `:reserved` / `:order` 报错，属于既有创世保护区冷启顺序问题，与野怪系统无关，本次按范围未越界修改。

## 17. v1 领地包物种目录

目标是同一包声明物种、掉落与领地，按场隔离，不修改协议或青岽物种。依据 [Elixir String 的原子生命周期说明](https://hexdocs.pm/elixir/String.html#to_atom/1) 和 [Map.merge/2 的右侧覆盖语义](https://hexdocs.pm/elixir/Map.html#merge/2)，仅固定词表映射原子。新 ID 保留字符串，原型只读输入基线，字段浅覆盖，attacks 整表替换，避免顺序依赖。Species 在 JSON 边界一次构造，Runtime 串行接纳完整目录，Field 持有该场不可变值。拒绝删除场内个体（含尚未退休的尸体）或领地引用，拒绝时原场不变。前摇中的招式若被移除必须撤销。

验证矩阵（WSL，apps/scene_server 下 mix test --no-start test/scene_server/mob/，日志 /tmp/mob-species-config/）：
- 独立解析、错误归属与原子数，跨垂直网格的巨熊中心查询，在线覆盖和拒删。
- 临时 JSON 经真实 Scene、Player、ToolAction 和登记脚本，检查贴地、kind 2、中文名、中心、死亡发布与同生命掉落。地形读、工具目录与账本沿用测试替身，不证明真实 PG 或 UE 表现。复用青岚包回归。

### 17.1 实跑记录（2026-12-15）

- WSL Elixir 1.20.5 / OTP 29，基线提交与本轮文件散列见 `/tmp/mob-species-config/{version,files.sha256}`。改前 `red.log` 5 项失败，`red-scene.log` 旧包解析拒绝新顶层字段。首次巨熊测试漏传 scene_epoch，补齐 Runtime 夹具后另用 `red-runtime.log` 验证在线接口会误收未解析的字段 map。现仅接纳 ID 一致的 Species 结构体目录。
- 在 apps/scene_server 执行 `mix test --no-start --warnings-as-errors --include slow test/scene_server/mob/ test/scene_server/movement/{tool_action,voxim_scene,voxim_aoi}_test.exs`，180 项通过（scene.log）。跨模块扩大到工具、AOI、拓扑和投射物以验证胶囊、复制及场配置交接。在 apps/world_server 执行 `mix test --no-start --warnings-as-errors test/world_server/topology_test.exs test/world_server/movement/{projectile_mob,projectile_scene_down,projectile_wiring}_test.exs`，16 项通过（world.log）。
- 提取 Territories.scenes/1 后单独复跑 `mix test --no-start --warnings-as-errors test/scene_server/mob/scene_integration_test.exs --only spider` 通过（registration.log）。根目录执行 `MIX_ENV=test mix run --no-start --no-compile /tmp/mob-species-config/roots.exs` 以 Config.Reader 读取生产配置，单场与拓扑各自有包、无包均匹配（roots.log）。这只验证选项，未启动真实部署。两应用 `MIX_ENV=test mix compile --warnings-as-errors` 成功。运行 `bash /tmp/mob-species-config/check.sh` 检查 12 个 Elixir 文件及单独对照 config/runtime.exs，差异仅在范围外的第 93 行。
- 两应用全量未通过。根目录 `bash /tmp/mob-species-config/full.sh` 依次运行临时 PostgreSQL、Scene 与命名 World VM 的 `mix test --no-start --warnings-as-errors --include slow`，已关闭临时库。Scene 初跑 560/578，包含 15 项施法夹具缺 profile、1 项预制体错误码不符，以及 2 项运行中读入新登记脚本却仍加载旧 Territories 的失败。最终版本在 apps/scene_server 以同种子运行 `mix test --no-start --warnings-as-errors --include slow --seed 91816 test/scene_server/mob/`，含上述两项共 130/130 通过（mob-final.log）。
- World 99/121，22 项失败涉及 16 项旧 Genesis 接口、4 项枢纽服务、1 项交易余额、1 项投射物采样元组。另 1 项缺显式 SEKAI_HIERARCHY 样本跳过。全量日志 scene-full.log、world-full.log 保留其他测试的浮点模式、未定义接口和测试文件筛选警告。未改范围外代码。
- 范围查询入口为 Runtime.hit_contexts_in_range/3，实际球检由 Field.in_range/3 完成。巨熊跨格用例覆盖中心召回。范围外的 Movement.ToolAction 仍按内置最大身高外扩工具初筛，超高个体仅胶囊端部与工具相交的边界未验证。

### 17.2 审校修正（2026-12-15）

- 参考 [UE UCapsuleComponent](https://dev.epicgames.com/documentation/en-us/unreal-engine/API/Runtime/Engine/UCapsuleComponent) 的含端盖半高定义和本仓 ToolHit.sweep/5 的球与胶囊相交约定，合并原型后要求半高不小于半径。网格索引是脚点，按场内最大半高向下偏移查询盒中心并外扩相同距离，覆盖最低脚点至最高脚点，再按真实胶囊精筛。工具只传目录射程，g5 射线和 g6 判定区仍负责最终选中。
- 名称按 [String.valid?/1](https://hexdocs.pm/elixir/String.html#valid?/1) 检查 UTF-8 和非空，物种配置限 255 字节，比 EntityEnter 的 u16 长度上限更严格。内置物种字符串与原子共享查询。零听距、零视距分别关闭对应贡献，受击仇恨仍独立维护。
- 验证采用临时目录和既有 Scene 测试夹具，覆盖 6 m 跨格顶部射线、28 m 近身范围、零感官受击后的真实场步、胶囊边界和多字节名称。日志目录为 WSL `/tmp/mob-species-config/review/`。

本轮实现与验收（命令均在 WSL，`d=/tmp/mob-species-config/review`）：

- 在 apps/scene_server 运行 `mix test --no-start --only review test/scene_server/mob/{species_catalog,scene_integration}_test.exs`。改前 8 项均失败（red-all.log），含两次 ArithmeticError、g5 无目标、g6 无回执。改后加 `--warnings-as-errors`，同组 8 项通过（green.log）。听觉仅对距离严格小于听距的候选计算，视觉仅在有效视距大于零时计算。
- Field.in_range/3 以零位移 ToolHit.sweep/5 复用初始重叠判定，和 Runtime 命中上下文共享 Field.profile/1。§17.1 所述工具外扩限制已移除。蜘蛛示例更新为半径 0.32 m、高 0.70 m，中心位于脚点上方 0.35 m。
- 根目录 `bash "$d/regress.sh"` 在 apps/scene_server 执行 `mix test --no-start --warnings-as-errors --include slow test/scene_server/mob/ test/scene_server/movement/{tool_action,tool_action_impulse_receipt,voxim_scene,voxim_aoi}_test.exs`，188 项通过（scene.log），在 apps/world_server 复跑 §17.1 拓扑和投射物 16 项通过（world.log）。因复用扫掠几何，单独跑 `mix test --no-start --no-compile test/scene_server/movement/tool_hit_test.exs`，3 项通过，保留原测试 0.0 匹配警告（tool-hit.log）。
- 两应用 `MIX_ENV=test mix compile --warnings-as-errors` 通过。根目录 `bash "$d/check.sh"` 检查 14 个 Elixir 文件，配置差异仅第 93 行（config.diff）。`MIX_ENV=test mix run --no-start --no-compile "$d/roots.exs"` 验证 README 新示例及缺省目录在单场和拓扑配置的四种组合（roots.log）。未修改客户端或协议，未运行 UE、线上场或真实经济入账场景。
- World 全应用仍未通过。根目录 `bash "$d/world-full.sh"` 启动隔离 PostgreSQL 和命名 VM，执行 `mix test --no-start --warnings-as-errors --include slow`，100/121 通过，21 项失败（16 项旧 Genesis 接口、4 项枢纽经济服务、1 项 P0BodyWorldTest 投射物采样元组），另 1 项缺 SEKAI_HIERARCHY 跳过。详见 world-full.log，临时数据库已停止。未重跑范围外的 Scene 其他模块。

### 17.3 物种 JSON 配置化 `xhigh` 终审放行（2026-12-15）

- **服务端 `xhigh` 终审**：**A− 放行（零 P0 / 零 P1）**。16 份文件 SHA-256 与 11 个模块源码内存编译 MD5 全吻合；红测 0/8 转绿 8/8、Scene **188 项** + World **16 项**零编译警告通过、14 文件格式通过。独立复验 750 个新 ID 零 atom 增长、零感官受击存活无除零、9.49 m 向上射线命中 6 m 高目标与 28 m 高目标 g6 命中、合法胶囊与 255 字节 `EntityEnter` 往返、65536 字节与扁胶囊拒收。至此，**服务端与客户端均已实现 100% 声明式 JSON 配置化新增物种（零代码改动）**。

## 18. 七级分类与正交特质（2026-12-15）

- 目标为青岚新增两种幻想生物。前六级和特质由 Taxonomy 持有，种由 Species 的 id 标识。参考 [Type Object](https://gameprogrammingpatterns.com/type-object.html) 共享只读类型数据，限定为加载期展开，不增加实例状态、进程、缓存、逐帧查表或协议。现有 Runtime 负责目录替换与生存期，观察读取同一目录。
- 按 [Map.merge/2](https://hexdocs.pm/elixir/Map.html#merge/2) 右值优先与 [Enum.reduce_while/3](https://hexdocs.pm/elixir/Enum.html#reduce_while/3) 顺序短路。原型和分类互斥，分类按固定级序、特质按列表顺序，最后显式字段覆盖。未知、重复或不完整输入由加载边界拒绝，调用方不恢复。捕食只查目，不改变战斗。
- 验证矩阵为纯值合成、非法输入与原子计数、旧四种确定性外部项摘要、生产包城区与材料、真实 Scene 贴地和 ToolAction 击杀至尸体退场及队伍分配。每例重建场，沿用平地、工具、队籍与账本替身，映射领地到夹具并固定稀有掉落。共享目录跨场景、拓扑与投射物，复跑 §17.2 两组接缝防止装载或命中变化。WSL 日志写入 /tmp/mob-taxonomy/，不推断线上地形或客户端表现。

### 18.1 实现与验收

- 内置四种在编译时展开并保留种级差异，去掉新增元数据后，OTP 29 的确定性外部项 SHA-256 与改前一致（base.log）。青岚包原五处领地及四张掉落表与基线一致，新增苍蓝史莱姆、绯翼幼龙和对应领地。未指定的传热参数、招式时序等采用词典初值，后续平衡调整不改变合成顺序。
- WSL 使用 Elixir 1.20.5 / OTP 29。首轮完成后 WSL 临时目录被清空。下列复验证据位于 `/tmp/mob-taxonomy/`，持久副本在 `/home/dyz/mob-taxonomy-6d9f8c27695f/`，version 记录基线，files.sha256 记录实测文件。apps/scene_server 中执行 `mix test --no-start --only taxonomy test/scene_server/mob/{taxonomy,territories,species_catalog,scene_integration}_test.exs`，改前 0/9，首轮实现 9/9。收紧非法输入断言、简化场景夹具后，以最终测试在隔离目录重放基线（red-replay.sh，离线重编 NIF 时追加 Cargo 路径），仍为 0/9（red.log），正式工作树 9/9（green.log）。
- 根目录 `bash /tmp/mob-taxonomy/regress.sh` 在两应用执行 `MIX_ENV=test mix compile --warnings-as-errors`，均通过。七个改动的 Elixir 文件通过 `mix format --check-formatted`。apps/scene_server 下 `mix test --no-start --warnings-as-errors --include slow test/scene_server/mob/ test/scene_server/movement/{tool_action,tool_action_impulse_receipt,voxim_scene,voxim_aoi}_test.exs` 通过 195 项（scene.log）。apps/world_server 下 `mix test --no-start --warnings-as-errors test/world_server/topology_test.exs test/world_server/movement/{projectile_mob,projectile_scene_down,projectile_wiring}_test.exs` 通过 16 项（world.log）。
- 根目录 `MIX_ENV=test mix run --no-start --no-compile /tmp/mob-taxonomy/verify.exs` 核对图鉴示例、逐项替换分类及六种生物叠加八特质的两种顺序（verify.log）。生产包核对完整圆盘避开主城区、材料白名单和 55% 稀有概率。真实 Scene 夹具将领地投到测试平地、稀有概率固定为 1，验证击杀、五秒发布窗和 16,384 单位投票分配。未验证生产地形实际落点、经济持久化、UE 表现或全应用测试。

#### 静息热平衡审校

参考 [EnergyPlus 双节点模型](https://bigladdersoftware.com/epx/docs/26-2/engineering-reference/occupant-thermal-comfort.html) 的核心与表皮分别收支平衡原则，使用现有 Mob.Body 积分和 SceneServer.Body.params/0 的组织阈值。只校准词典，保留现有 Body、Field 的剂量、休眠与贡献清除规则。先测六纲及青岚六种在 293.15 K 下的空场休眠与持续换热，另用真实 Scene 复现幼龙脱战后两名玩家的掉落归属。沿用平地、遮挡和账本替身。证据写入 WSL /home/dyz/mob-taxonomy-review/。

- `Mob.Body.new/2` 初始皮温为目标核温减 3 K。正常皮温区间为 [272.60, 317.15) K，满生命还要求核温相对目标的偏差在 [−2, 3] K 内。原真龙纲起始皮温 322 K，首拍烧伤，导致 Field 持续活跃，且脱战后不满足完全痊愈条件。晶石构装纲在静风下持续换热 48 小时后核温低于目标 3.75 K，生命降到 75。
- 真龙纲目标核温从 325 调至 315 K，晶石构装纲从 300 调至 295 K。保留六纲原代谢、导热、绝热及其余四纲目标，保留幼龙高热容、免疫畏火和火生特质。静风 48 小时后幼龙皮温约 312.94 K，核温偏差 +2.16 K，晶石构装皮温约 294.27 K，核温偏差 −0.48 K。史莱姆初始皮温 292 K，苍蓝史莱姆末态约 295.93 K。
- 令 `l=/home/dyz/mob-taxonomy-review`。在 apps/scene_server 运行 `mix test --no-start --warnings-as-errors --only thermal_review test/scene_server/mob/{taxonomy,scene_integration}_test.exs`，改前 0/3（red-clean.log），改后 3/3（green.log，含额外两份测试文件的标签筛选）。Field 从活跃开始，观察者离开后空场推进 200 步，六纲与六种均休眠。Scene 中 8 号打出 100 J 后离场，掩体后留一名观察者维持 60 秒积分，痊愈后观察者离开，幼龙休眠。9 号再打出 10 J 后用场内热源致死，掉落从错误归属 8 号变为仅归属 9 号。
- 在根目录运行 `MIX_ENV=test mix run --no-start --no-compile "$l/rest.exs"`，两档风速 0 和 1 m/s，关闭自然修复，步长 10 秒，记录初始和最终皮温、核温偏差、生命、烧伤与冻伤（before.log、after.log）。另用 `MIX_ENV=test mix run --no-start --no-compile "$l/rest-10hz.exs"` 复算静风下每样本 1,728,000 步（rest-10hz.log），均满生命、零剂量、未暴露。持续积分由 Body 验证，休眠期间场不再积分。未覆盖任意作者自定义覆盖、极端气候、生产持久化或客户端。
- 根目录执行 `bash "$l/regress.sh"`，复用上文完整目标范围，Scene 198 项、World 16 项均通过，七文件格式检查和两应用测试环境零警告编译通过。结果见 status.log、scene.log、world.log、format.log 及两个编译日志，实测源码与青岚包指纹见 files.sha256。

### 18.2 幻想生物七级分类与苍蓝史莱姆 / 绯翼幼龙双端 `xhigh` 终审放行（2026-12-15）

- **服务端 `xhigh` 终审**：**A− 放行（零 P0 / 零 P1）**。8 份文件散列、10 个模块 BEAM MD5、7 文件格式及 Scene **198 项** + World **16 项**零编译警告记录全吻合；独立逐步复算 6 纲与青岚 6 物种 293.15 K 静风 48 小时合计 **20,736,000 步**均满血零烧冻伤、正常休眠；幼龙旧伤错奖与晶石构装失温均已关闭。
- **客户端 `xhigh` 终审**：**放行（零 P0 / 零 P1）**。**零业务 C++ 改动**，仅通过 `ContentSource/Mobs/mob_assets.json` 与导入脚本接入 `苍蓝史莱姆`（`0.42/0.84 m`，含半透明果冻主材质 `M_VoximMob_Gel` 透出内部发光魔核与气泡）与 `绯翼幼龙`（`0.72/1.85 m`），新增 45 份 `Global system` 资产与 27 份 MI（222 项参数核实）；Automation **34/34 通过**，青岚 Windows CookList 自动收录 **36/36** 运行时资产、`M_VoximMob_Gel`、双骨架与全部新 MI（Paragon 严控 `168/1961`）；UE 5.8 D3D12 六物种全家福（`ue5_fantasy_6mobs_showcase.png`）与双消散图（`ue5_fantasy_dissolve_preview.png`）已目检验收。

## 19. 可配置技能与观察者动作同步（2026-12-15）

- Species 接纳整表，技能 ID 只在五个内置名上使用既有原子。按 [Elixir String.to_atom](https://hexdocs.pm/elixir/String.html#to_atom/1) 的原子不可回收约束，自定义键始终保留二进制。技能原型管选招，动画键只管表现，热量通过 Player 的 q_j 与 mechanical 同次裁决。
- Attack 拥有技能时序，每次攻击的前摇序号为 2n−1，释放或取消为 2n。Runtime 发布表现事件，ReplicationWorker 在其有序队列中按本地 AOI 的实体 ID 和 epoch 过滤。依据 [OTP 信号顺序](https://www.erlang.org/doc/system/ref_man_processes.html#signals) 与 [RFC 9000 §2](https://www.rfc-editor.org/rfc/rfc9000.html#section-2)，三阶段与 EntityEnter、EntityLeave 同走可靠 control 流（purpose 1），离场或断开后不补播。客户端按身份与生命代次隔离，动作不裁决伤害。
- Domain 2 Kind 6，大端，identity=(1,2,3)，server_tick=42，entity_id=99，entity_epoch=7，life_generation=1，cue_seq=1，action_id=attack_breath，phase=1，duration_ms=900。完整 M1 帧（不含流封装）如下。

```text
FF0001020600000052000000000000000100000000000000020000000000000003000000000000002A0000000000000063000000000000000700000000000000010000000000000001000D61747461636B5F627265617468010384
```

验证计划：WSL 纯协议固定帧及越界拒收、目录与战术纯测试、真实 Scene/Player 手动时钟和可靠出站收件箱验证近远观察者、热伤与取消。沿用平地和视线替身。因涉及伤害与复制接缝，复跑野怪、移动工具和 World 投射物回归。日志放在 /home/dyz/mob-skills-cue/，不含 UE 播放及真实 QUIC 连接验收。

### 19.1 服务端验证

- 前摇按 windup_ms 发 phase 1，释放按 recovery_ms 发 phase 2，取消发 phase 3 和零时长。撤销回执沿用原战斗事件，由 Attack 用提交前的槽位派生提示，因此热更删除技能也能沿用原键。热技能如有冲量，按锁定水平朝向提交向量。绯翼幼龙的吐息冲量为零。
- 目录测试覆盖 0、2、3、4 招和额外 500 个自定义名（原子数不变）。原四物种摘要只排除新字段，比对原摘要值。继承狼的 25 m 远程招式在 24 m 锁敌时曾误选追逐，现按最长招式扩大遮挡查询上限。施法打断用纯场输入验证，当前 Scene 玩家投影尚无 casting?。
- WSL 从仓库根运行 `bash /home/dyz/mob-skills-cue/regress.sh rerun-01`，后续使用新目录名。另在 apps/mmo_contracts 运行 `env -u M1_CAPTURE_TARGET mix test --no-start --warnings-as-errors test/mmo_contracts/voxim_m1_contract_test.exs`。证据位于 /home/dyz/mob-skills-cue/，红测见 red-wire.log、red-scene.log、red-range.log，末轮见 final/ 下日志、head 和 files.sha256。
- 协议 6 项、M1 20 项、Scene 214 项（含额外复制回归）、World 16 项通过。真实 Scene 中，玩家 20 收到幼龙 900 ms 前摇及 650 ms 释放提示，组织温度上升且生命下降，86 m 处的玩家 22 未收提示。狼受 200 J 硬直、5000 J 死亡均发取消。Gate 测试环境零警告编译通过。协议与 Scene 文件格式通过，Gate 整文件格式仅报并行工作第 412 行缺空格，按授权保留该行。

#### 技能表审查与修复

本轮先从协议、目录与纯场复现 NUL、极大数值、同名热更、技能移除和短射程停步，再从真实 Scene 的玩家 BodyState 判定烧伤。使用独占平地快照、World 读取替身、Scene 手动时钟及 Player 自有身体时钟。当前 ActionCue **仅向本区本地 AOI 观察者分发**，不跨邻区转送。

- 数值遵循 [OTP 浮点表示](https://www.erlang.org/doc/system/data_types.html#floating-point-numbers)。有限输入的平方或累加仍可能溢出。目录接纳时按本轮限额约束机械能、冲量、热量为 0..10⁷ J、0..10⁶ N·s、0..10⁸ J，射程为 (0, 200] m，前摇、后摇、冷却为 0..60,000 ms。目录和 Movement 解码各在本边界验证 UTF-8，共用 ActionCue 的长度及 NUL 限制。不改变既有帧布局。
- 进入前摇时保留不可变规格，释放不再查表。同名热更从下一次出招生效，删招仍触发取消。换表时按现有技能键[过滤](https://hexdocs.pm/elixir/Map.html#filter/2)冷却。验证旧攻击按 350 J、无热、400 ms 后摇和 1,000 ms 冷却完成，下一次使用新动画。另用 128 次换表逐次出手，冷却键始终只含当前招式，最终空表无残留。
- 参照 [NavigationAgent3D 到达距离与过冲](https://docs.godotengine.org/en/stable/classes/class_navigationagent3d.html#class-navigationagent3d-property-target-desired-distance)，侧槽及受阻停步点按近战射程限制，远程偏好距离按最远远程招式限制，后撤阈值与评分使用同一步长。狼 1.5 m、秘术师 3、5、8 m 均从 10 m 锁敌，在 100 步内进入有效射程释放。5 m 反例单独复现了刚进射程又退出的问题。
- 真实 Scene 通过平地快照 property_context 开启 293.15 K 气候，Player 自有 1 Hz 时钟完成积分。绯翼幼龙吐息前无烧伤，命中后生命下降、组织升温，受击上下文与可靠 BodyState 都出现 trauma.thermal.burn。该夹具不包含真实 World 接触换热、UE 播放或 QUIC 传输。
- WSL 在仓库根令 `L=/home/dyz/mob-skills-cue/review`，运行 `bash "$L/regress.sh" rerun-01`，另在 apps/scene_server 运行 `MIX_ENV=test mix run --no-start --no-compile "$L/rotate.exs"`。红测记录见 red-wire.log、red-scene.log、boundary.log，气候用例改前为未启用积分的场景。末轮 final/ 协议 26、Scene 222（含本次 8 项）、World 16 均在 warnings-as-errors 下通过，轮换记录见 rotation.log。Gate 编译和本轮改动文件格式通过，Gate 整文件仍仅第 412 行格式不符。工作树清单见 final/files.sha256。
- 另在仓库根执行 `bash "$L/all.sh" full-02` 可复跑三个应用全部测试目录，含 slow，单应用四路 ExUnit，限时 480 秒。原始结果见 full/，mmo_contracts 370 通过，Scene 580/608，World 98/121，另跳过 1 项未提供 SEKAI_HIERARCHY 的跨仓样本。独占 PostgreSQL 已停止。复跑 `bash "$L/instrumentation.sh" instrument-02`、`bash "$L/timeline.sh" timeline-02`、`bash "$L/peers.sh" peers-02` 补齐 IS/E1 夹具和本机主机名对应的回环地址。instrumentation/test.log 4 项、peers.log 2 项通过，timeline.log 8 项断言通过但 canonical_deltas_after/2 警告导致命令非零退出。
- 全目录仍未通过。Scene 的 15 项 CastAction 夹具缺 profile，1 项 Intent 预制件错误码不符。World 的 16 项测试仍引用不可用的 WorldServer.Genesis 系列模块，4 项经济测试收到 service_unavailable，1 项 p0_body_world_test.exs 仍按五元组匹配实际六元组 sample。另有测试文件筛选、浮点零匹配及旧接口编译警告。上述文件不在本次改动范围内。

#### 动作与实体生命周期同流（2026-12-15）

依据 [RFC 9000 §2.2](https://www.rfc-editor.org/rfc/rfc9000.html#section-2.2)，QUIC 只保证同一流内字节有序。ActionCue 与 EntityEnter、EntityLeave 由同一观察者 worker 串行投递到可靠 control 流。验收复用真实 Replication、AOI、Outbound 和 Scene，按收件先后核对同一 tick 内的重入，并在 Gate 的体素流忙时截取控制流发送字节，比对 §19 黄金帧。无需创建 QUIC 连接。

- Gate 在通用 Session 编码分支之前识别 purpose 1 的 Movement.ActionCue，按原 Domain 2、Kind 6 编码。purpose 2 不再承载动作，SpeedScale、Impulse 与体素消息的路由不变。控制流无需等体素流的大帧发完，连接级流控与总排队配额仍共享。
- 反例记录位于 WSL `/home/dyz/mob-skills-cue/review-control/`。改前 red-scene.log 显示进入、动作、离开、重入的 purpose 依次为 1、2、1、1，red-gate-send.log 显示控制流误入 Session 编码器。改后同一模拟拍 42 的四条消息按此顺序全部进入 purpose 1，重入时可见代次由 1 升至 2，离场后到重入前的动作不下发。Gate 回调在 purpose 2 忙、控制流已打开时，提交 4 字节大端长度和 91 字节黄金帧，体素队列为空。使用传输发送替身，未测真实网络时延。
- 在仓库根运行 `bash /home/dyz/mob-skills-cue/review-control/regress.sh rerun-01`，原始记录见同目录 final/。全量协议 370、Scene 专项 223、World 专项 16、Gate 队列与编码 6 项在 warnings-as-errors 下全部通过，Gate 编译通过。Worker 与本轮测试文件格式通过，Gate 整文件格式仍仅报未修改的第 412 行。gate.diff 记录本次唯一分支移动。
