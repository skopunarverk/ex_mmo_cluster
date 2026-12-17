# 玩法闭环统筹决策与分阶段实施计划（2026-12-14）

> **分类**：跨仓库全局系统统筹决策稿（`ex_mmo_cluster` + 同级 `../Voxim`）。
> **状态**：前次单客户端冒烟仅覆盖物品查询、石镐和无锤拒绝等局部流程。下文原有进度是历史记录，不能据此认定全链验收。当前握手为 Hello 68，保留 43–50 帧布局，法术抄本上架与购买已接入服务端，P1 双端验收待完成。
> **遵循基准**：
> - [`AGENTS.md`](../../../AGENTS.md)（系统正交、唯一事实源、信任边界一次校验、自然数据流、最小充分测试、中文注释）
> - [`../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)（测试设计与验收唯一正文）
> - [`../Voxim/Docs/Items.md`](../../../../Voxim/Docs/Items.md)（物品、混合矿、设施核心与锻造闭环）
> - [`../Voxim/Docs/Magic.md`](../../../../Voxim/Docs/Magic.md)（魔法正典与一本账守恒）
> - [`../economy/2026-11-26-circulation-and-economy-design.md`](../economy/2026-11-26-circulation-and-economy-design.md)（复式记账、面对面交易、区域订单簿市集与合约）

---

## 1. 目标与核心判断

打通「**1. 寻找材料 → 2. 挖掘材料 → 3. 熔炼高级材料 → 4. 魔法设计 → 5. 蓝图设计 → 6. 制作物件 → 7. 商业交易**」七环节全链路，并解决新玩家前 30 分钟上手门槛过高的结构性问题。

### 已拍板的三大跨环节口径
1. **推进顺序**：严格按 **P1（新手上手与实操断点修复） → P2（第 6 环：物品制作、设施核心与装备闭环） → P3（第 7 环：全标的商业交易、蓝图/法术变现与 NPC 经济） → P4（探矿感知、挖掘手感、图鉴二期与工坊升级）** 逐片推进，每片双端编译通过 + 最小充分测试全绿后再入下一片。
2. **魔法与物件/交易边界**：恪守 `Magic.md §1 #5`（不引入 Noita 式抽卡/一次性消耗法器破坏守恒），采用**法术抄本/配方授权交易**（买卖设计好的 IR v2 法术配方进买方法术书 + 嵌入 Prefab 建筑/机关的带法术蓝图），同时在物品层提供纯物理/工程工具与武器。
3. **蓝图商业化模式**：补齐 `.vxdraft` 本地草稿续编，在蓝图发布时支持**作者自选免费公开 / 收费授权（版税或买断授权）**，并复用 `CityConstruction` 底座支持玩家分批填料施工。

```mermaid
flowchart LR
  P1["P1 上手与体验闭环<br/>0余额配方/精确°C/作业点火<br/>图鉴深度与封腔/首日引导卡"]
  P2["P2 物件制作与设施核心<br/>Items目录/分页库存/锻台溜槽<br/>工具分层/探矿锤/铜剑/装备校验"]
  P3["P3 全标的商业与创作变现<br/>{:item}解封/蓝图草稿与授权<br/>法术抄本交易/NPC接市集"]
  P4["P4 探矿感知与手感升级<br/>探矿脉冲/地图矿带/挖掘裂纹<br/>图鉴二期/工坊可视化预览"]

  P1 --> P2 --> P3 --> P4
```

---

## 2. 分阶段实施矩阵与测试契约（遵循 `Voxim/Docs/Testing.md`）

### P1：前 30 分钟上手与致命断点修复（零线协议破坏）
- **契约与修改边界**：
  1. **解除背包 0 余额合成死锁**（`VoxelInventoryPanel.{h,cpp}`）：背包页签在渲染已有材料的同时，对目录中拥有 `RecipeInputs` 且当前余额为 0 的可合成材料提供可见条目（带「未持有 · 可合成」或灰显数量 `0` 标识），允许选中查看材料需求、右键「合成」与「查看图鉴」，彻底消除“0 个开关/灰砖永远看不见无法合成”的死锁。
  2. **炉窑精确工艺温度与过热/达温提示**（`VoxelPlayerReadout.{h,cpp}`、`VoxelDamageInteraction.cpp`、`VoximHudWidget.cpp`）：
     - 保留触感标签（冰冷/凉/温/烫/灼热），同时对达到工艺级高温（`>= 70°C`）或处于受热/燃烧/可转化态的目标，在玩家层直接给出**整数 `°C` 工艺读数**（如 `灼热 · 1,085 °C`、`过热预警`），符合 `Units-and-Dimensions.md`（不暴露底层 Kelvin）。
  3. **消除搭炉↔点火切姿态割裂**（`VoxelNearbyInteraction.cpp`、`VoxelInteractionComponent.{h,cpp}`）：
     - 在附近交互列表 `[F]` 中，当玩家靠近未燃可燃块（如煤矿石/原木，≤3m）或燃烧中方块时，直接提供**「点燃」/「灭火」**动作入口（底层严格复用既有工具 `9`/`10` 权威意图 `0x7D`，零新协议、零特权），让作业姿态搭炉后无需来回按 `G` 切战斗姿态即可点/灭火。
  4. **图鉴深度/岩省/建炉原理补全与 89/90 穿帮纠偏**（`Docs/UI/author_codex.py` + `VoximCodexReadout.cpp` / `VoximCodexGraph.cpp`）：
     - 补齐 `WorldGen` 真实深度带（煤 ≤24m、铜精矿 25–44m、原生铜 45–52m、铁矿 53–80m、金矿 81–88m、荧光石 89–96m）与气候/岩省分布；
     - 在冶炼转化卡的工艺说明中明确提示**“露天最高约 950°C，需用耐高温石材围成封闭炉膛并留 ≥1m 炉口锁热达温”**；
     - 修正 `#89/#90` 混合矿的副产物说明（`#6 砾石`）与当前获取状态说明，消除与 WorldGen 的矛盾。
  5. **新手引导与默认可见指引**（`VoximPlayerController.cpp`、`VoximHudWidget.{h,cpp}`、纯派生 `FVoximStarterGuide`）：
     - 首次启动（无已保存关闭偏好）默认开启 `bGuide = true`（玩家随时可按 `H` 关闭）；
     - 新增纯函数派生的**「新手 6 步玩法指南」**状态机（`VoximStarterGuide.{h,cpp}`）：纯由客户端已确认权威库存、钱包、已知法术/拼装件和交互状态派生，零额外状态持久化、零协议变更：
       1. 按 `G` 切作业姿态，左键采掘煤矿石与矿石；
       2. 按 `K` 打开万物图鉴查矿脉深度与冶炼条件；
       3. 用石材砌封闭炉膛、放煤与矿，按 `F` 点火炼出首块铜（或高温产物）；
       4. 按 `C` 在背包合成开关/建材，或按 `P` 体验拼装件编辑；
       5. 按 `T` 打开法术库装配预设法术并试施放；
       6. 按 `M` 定位青岚市集，走近按 `F` 出售矿料赚取首笔维尔币。
     - 提供可折叠展示与 CLI `Voxel.Guide.Status` / `Voxel.Guide.Toggle` 观测入口。
- **最小充分测试（Layer 2.1）**：
  - `Voxim.GameplayLoop.P1.*`：覆盖 ① 温度读数在低温/工艺高温/过热边界的整数 `°C` 输出；② 附近交互对可燃未燃块与燃烧块生成 `Ignite`/`Extinguish` 条目及遮挡/距离裁剪；③ 新手 6 步指南的纯状态派生推进（逐步完成与全部完成）；④ 背包 0 余额可合成项可见性判定；⑤ 图鉴深度与封腔提示文本回归。

### P2：第 6 环节「制作物件、设施核心与装备闭环」（按 `Items.md` 落地）
- **契约与修改边界**：
  - **服务端（`mmo_contracts` + `voxel_region` + `scene_server` + `gate_server`）**：
    - 属性目录扩展 `items` 设计行（`item_id`, `display_name`, `holdable_id`, `slots[]`, `fixed[]`, `station`, `craft_s`, `category`）与 `station_core` 标记（`forge_core` 锻台核心、`sluice_core` 溜槽核心）；
    - 新增首批 5 个闭环物品设计：`stone_pick`（石镐）、`copper_pick`（铜镐）、`prospecting_hammer`（地质探矿锤）、`copper_sword`（铜刃长剑）、`thermal_focus_kit`（便携火种/测温器）；
    - 新增 `VoxelRegion.World.Items` 分页物品库存与 `Production.craft_item/5`（校验锻台核心格真实确认温度 `Circuit.temperature/3 >= min_kelvin`、核心距离与存在性、原子扣料加件、持久化至 OverlayLog/分页存储）；
    - 溜槽核心邻水检测加速混合矿分选（`×0.5` 读条）；
    - `SceneServer.Movement.Player` 接入权威装备槽（`equip_item`）与持有校验（战斗工具需已装备、进阶采矿工具按材质槽派生挖掘威力）。
  - **协议**：顺延 Hello 版本（`66 → 67`），追加物品库存下行帧、设施制作意图与装备意图（绝不修改 G0 31 冻结字节与既有帧）。
  - **客户端（`Voxim`）**：解码物品目录与库存、附近交互 `[F]` 接入「锻台 · 制作（当前 °C / 需 °C）」与「溜槽 · 分选（有水加速）」、背包新增「物品」页（查看属性、装备/卸下）与锻台制作面板。
- **最小充分测试（Layer 2.1 + 2.2）**：
  - 服务端：物品目录校验、冷锻台拒单、加热达温锻台扣料产剑/产镐原子守恒、溜槽无水/有水时长对比、分页持久化与冷重启恢复、装备持有校验与威力派生、新 wire golden。
  - 客户端：物品编解码 golden、附近列表锻台温度读数与溜槽水态显示、背包物品页与制作面板单测。

### P3：第 7 环节「全标的商业交易、蓝图/法术变现与 NPC 经济」
- **契约与修改边界**：
  - **物品进入全套经济**：解封 `MmoContracts.Economy.validate_asset({:item, ...})`、`VoxelRegion.World.Economy.settle_trade` 支持物品堆叠借贷，一次打通面对面交易（E2）、区域订单簿市集（E3）、多物料打包合约（E4b）与待领交付箱。
  - **蓝图草稿续编与商业授权**：
    - 客户端落地 `.vxdraft` 本地草稿保存与载入续编（保留完整对象/分组层级树）；
    - 服务端 `World.Prefabs` 扩展发布可见性与授权模式（`public_free` / `licensed_royalty`：作者定单次摆放维尔版税或授权价，购买/摆放时经 `WorldServer.Economy` 自动向原作者结算净额与税费）；
    - 复用 `World.CityConstruction` 原语支持普通玩家投放「待施工蓝图虚影」并分批供料完工。
  - **法术配方商业化**：
    - 在 `MmoContracts.Economy` 与 `DataService.CharacterSpells` 接入 `{:spell_recipe, spell_digest}` / 法术抄本授权交易：玩家可将自有合法 IR v2 法术打包为可交易授权，经面对面/市集/合约售出，买方领取后自动写入其云端法术书（带原作者署名）。
  - **NPC 经济活水与 E4 体验收口**：
    - 为 `NpcServer` 接入 `WorldServer.Market` / `WorldServer.Contracts` 轻量经济技能（青岚居民按库存盈缺在市集挂出真实采买/出售单，盘活低并发时段盘口）；
    - 补齐客户端公会/声望查看页与私密合约按在线/已知角色名选取。

### P4：探矿感知、挖掘手感、图鉴二期与工坊升级
- **契约与修改边界**：
  - **探矿工具与地图矿带**：使用 P2 制作的「地质探矿锤」敲击岩层时，服务端对半径内（如 24m）执行确定性矿脉响应查询，返回方向/距离档位与主矿种回执，并在客户端小/大地图自动落下可管理的矿脉勘探标记；
  - **挖掘反馈与工具分层**：在材质属性目录引入合理的采掘硬度分层（土/木/岩/深层矿），石镐→铜镐显著提速并解锁深层富矿/荧光石高效采集；客户端补齐方块受击破损阶段视觉与碎屑反馈；
  - **图鉴二期与法术工坊升级**：开放 `codex://tool`、`codex://prefab`、`codex://spell`、`codex://biome` 索引；隐藏法术工坊底层原始编码（如 `q_floor_raw`），加入参数超限自动修复建议按钮。

---

## 3. 执行进度日志与实证记录

### 2026-12-14 交付与验证记录

#### 1. P1（新手前 30 分钟上手与体验断点修复）— **已实现并通过 UE 自动化测试**
- **客户端（`../Voxim`）**：
  - 新增纯派生 6 步新手引导 [`Source/Voxim/UI/VoximStarterGuide.h`](../../../../Voxim/Source/Voxim/UI/VoximStarterGuide.h) / [`.cpp`](../../../../Voxim/Source/Voxim/UI/VoximStarterGuide.cpp) 与 `Voxel.Guide status|toggle` CLI；HUD 默认开启 `bGuide = true`（`H` 随时开关），并渲染折叠引导卡（`VoximPlayerController.{h,cpp}`、`UI/VoximHudWidget.{h,cpp}`）。
  - 修复背包 0 余额合成死锁（`VoxelRender/VoxelInventoryPanel.cpp`、`VoxelPlayerReadout.{h,cpp}`）：已确认余额时展示余额为 0 的可合成配方、原料需求与右键「合成/图鉴」入口。
  - 新增工艺级温度整数 `°C` 读数与过热预警（`VoxelPlayerReadout::ProcessTemperatureText`），保留原 `TouchTemperature` 契约不破坏既有测试。
  - 附近交互 `[F]` 接入 `Ignite`/`Extinguish`（`VoxelNearbyRow.h`、`VoxelNearbyInteraction.cpp`、`VoxelInteractionComponent.h`、`Targeting/VoximTargetHud.cpp`），作业姿态搭炉后可直接点/灭火而无需切换战斗姿态 `G`。
  - 图鉴补充 WorldGen 矿脉深度提示、高温冶炼（`>= 1273.15 K`）封腔原理提示，并修正 `#89/#90` 副产物为砾石（`Codex/VoximCodexGraph.cpp`）。

#### 2. P2 / P3 / P4 核心能力 — **服务端底座与客户端核心模块已实现并通过双端单测/集成测试**
- **服务端（`ex_mmo_cluster`）**：
  - 物品契约与目录：[`apps/mmo_contracts/lib/mmo_contracts/items.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/items.ex)（首批 6 项设计：`1 石镐`、`2 铜镐`、`3 铜探矿锤`、`4 铜刃长剑`、`5 法术抄本卷轴`、`6 蓝图授权契据`；槽位校验、材料物性派生、锻台核心材料 `[24, 40]`）。
  - 解封全标的交易资产校验：[`apps/mmo_contracts/lib/mmo_contracts/economy.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/economy.ex) 开放 `{:item, item_id, slots, count}`；[`apps/voxel_region/lib/voxel_region/world/economy.ex`](../../../apps/voxel_region/lib/voxel_region/world/economy.ex) 扩展 `settle_trade` 原子划转物品与材料（含幂等重放与超卖拒绝）。
  - 物品制作、热锻台、溜槽邻水、探矿与蓝图商业授权：[`apps/voxel_region/lib/voxel_region/world/items.ex`](../../../apps/voxel_region/lib/voxel_region/world/items.ex)，并接入 `World`、`OverlayLog`、`World.Log`、`World.Pages`、`World.CoarseRebuild`、`World.Closure`、`Access`（支持日志重放与冷重启持久恢复）；`World.Tools.apply_attack` 接入持有镐类挖掘威力加成；`World.Production.sort_windup` 接入溜槽邻水（材料 `21`）`×0.5` 分选加速；`World` 在 `:voxel_prefab_place_v1` 执行蓝图授权门禁。
  - 创作变现复式记账编排：[`apps/world_server/lib/world_server/creative_trade.ex`](../../../apps/world_server/lib/world_server/creative_trade.ex)（`buy_prefab_license/3` 经双分录账本向原作者结算净额与税费并授予 `World.grant_prefab_license/3`；`trade_spell_recipe/5` 经复式记账购买法术抄本并写入买方 `DataService.CharacterSpells`）。
  - NPC 自治参与市集：[`apps/npc_server/lib/npc_server/skills/market_trade.ex`](../../../apps/npc_server/lib/npc_server/skills/market_trade.ex)（`plan_orders/3` + `execute_order/4` 对接 `WorldServer.Market.execute/2`）。
  - 顺带修复既有编译隐患：[`apps/world_server/lib/world_server/genesis/manifest.ex`](../../../apps/world_server/lib/world_server/genesis/manifest.ex) 第 507 行 guard 内调用自定义函数问题。
- **客户端（`../Voxim`）**：
  - 锻台核心 HUD 温度与锻造就绪读数（`VoxelPlayerReadout::ForgeAnvilReadout` + `UI/VoximHudWidget.cpp`，以 `727 °C` 标定铜/电阻合金锻台冷热态）。
  - `.vxdraft` 蓝图本地草稿保存/载入续编（`Voxel/Prefab/VoxelPrefabDraft.{h,cpp}`、`VoxelRender/VoxelPrefabEditorInteraction.cpp`，完整保留体素与 `FVoxelDraftLayers` 对象/分组树，提供 `Voxel.PrefabEditor.SaveDraft` / `Voxel.PrefabEditor.LoadDraft` CLI 与 `prefab.draft_io` 遥测）。
  - 法术工坊底层原始编码去术语化（`VoxelRender/VoxelSpellEditor.cpp`，清理 `cpl.mass_coupling` / `param.q_floor_raw` / `param.q_milli_raw` 底层偏置编码文案）。

#### 3. 实跑验证证据（2026-12-14）
- **服务端（WSL Linux，OTP 29.1.2 / Elixir 1.20.5）**：
  - `MIX_ENV=test mix compile --warnings-as-errors`：**0 警告通过**。
  - `apps/mmo_contracts`：`economy_math_test.exs` + `items_test.exs` → **5/5 通过**。
  - `apps/voxel_region`：`world_economy_test.exs` + `world_items_and_licenses_test.exs`（使用真实 Playable 目录 `d895178a…json` + 真实热环境 + 文件日志冷重启）+ `access_test.exs` → **14/14 通过**。
  - `apps/world_server`：`creative_trade_test.exs` → **2/2 通过**。
  - `apps/npc_server`：`market_trade_skill_test.exs` → **1/1 通过**。
- **客户端（Windows，UE 5.8 + Rust 1.98.0）**：
  - `python Docs/R5/tools/build.py`：**Result: Succeeded**。
  - `python Docs/R5/tools/run_tests.py filter=Voxim.GameplayLoop.+Voxim.Inventory.+Voxim.Interaction.Nearby+Voxim.Codex.+Voxim.Display.+Voxim.Magic.SpellEditor.SymbolPlainLabelsAndHover` → **43/43 通过（`failed=0, missing=0, unexpected=0, rc=0`）**，日志 `D:\hemifuture\Voxim\Saved\Logs\Automation_20261214_044509_b0.log`。

#### 4. 2026-12-14 第二增量：Hello 67 线协议与双端联机 UI/地图/CLI 全量打通 — **已实现并过测**
- **服务端 Hello 67 线协议与派发（`ex_mmo_cluster`）**：
  - 升版 `@protocol_version 66 → 67`（冻结 G0 31 字节与帧 `1..42` 零改动），在 [`apps/mmo_contracts/lib/mmo_contracts/session/types.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/session/types.ex) 与 [`codec.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/session/codec.ex) 追加控制流 `43..50`：`ItemQuery` / `ItemInventoryState` / `ItemCraftAction` / `ItemActionResult` / `ProspectAction` / `ProspectResult` / `CreativeLicenseAction` / `CreativeLicenseResult`，并在 [`items.ex`](../../../apps/mmo_contracts/lib/mmo_contracts/items.ex) 提供规范槽位线编解码 `encode_slots/1`、`decode_slots/1`。
  - 在 [`apps/gate_server/lib/gate_server/session/quic_connection.ex`](../../../apps/gate_server/lib/gate_server/session/quic_connection.ex) 与 [`dispatch.ex`](../../../apps/gate_server/lib/gate_server/session/dispatch.ex) 接入全部 4 条串行权威派发入口（`SceneServer.Movement.Player.tool_context/2` 权威眼位、冷锻台精确温差拒绝文案、制作/交易成功后自动推最新物品与材料余额、购买蓝图授权/法术抄本后推最新钱包）。
- **客户端 Hello 67 编解码、UI、地图与 CLI（`../Voxim`）**：
  - [`Source/Voxim/Net/MmoSessionCodec.h`](../../../../Voxim/Source/Voxim/Net/MmoSessionCodec.h) / [`.cpp`](../../../../Voxim/Source/Voxim/Net/MmoSessionCodec.cpp) 与 [`Voxel/Net/VoxelGateConnection.cpp`](../../../../Voxim/Source/Voxim/Voxel/Net/VoxelGateConnection.cpp) 升版 Hello 67 并逐字节对齐 `43..50`。
  - [`Source/Voxim/Movement/VoxelM1Client.h`](../../../../Voxim/Source/Voxim/Movement/VoxelM1Client.h) / [`.cpp`](../../../../Voxim/Source/Voxim/Movement/VoxelM1Client.cpp) 与 [`VoxelRender/VoxelWorldActor.cpp`](../../../../Voxim/Source/Voxim/VoxelRender/VoxelWorldActor.cpp) 接入物品查询/制作、探矿与去重矿脉标记（`ProspectPins`，上限 32）、蓝图授权设价/购买/查询、法术抄本交易及全部回调。
  - [`Source/Voxim/VoxelRender/VoxelNearbyRow.h`](../../../../Voxim/Source/Voxim/VoxelRender/VoxelNearbyRow.h)、[`VoxelNearbyInteraction.cpp`](../../../../Voxim/Source/Voxim/VoxelRender/VoxelNearbyInteraction.cpp)、[`Targeting/VoximTargetHud.cpp`](../../../../Voxim/Source/Voxim/Targeting/VoximTargetHud.cpp) 接入附近 `[F]` 热锻台交互（`ForgeReady` 达温自动入列一键锻造，`ForgeCold` 瞄准提示待加热至 727°C）。
  - [`Source/Voxim/Map/VoximWorldMapWidget.cpp`](../../../../Voxim/Source/Voxim/Map/VoximWorldMapWidget.cpp) 在主世界画布与左侧导航栏渲染探矿锤发现的矿脉勘探标记（材料名、高程 `Y`、方位）。
  - [`Source/Voxim/VoxelRender/VoxelInventoryPanel.cpp`](../../../../Voxim/Source/Voxim/VoxelRender/VoxelInventoryPanel.cpp) 打开时自动查询权威物品并在状态栏展示已持有物件摘要；[`VoxelProductionInteraction.cpp`](../../../../Voxim/Source/Voxim/VoxelRender/VoxelProductionInteraction.cpp) 注册 `Voxel.Items.List` / `Voxel.Items.Craft` / `Voxel.Prospect` / `Voxel.Prospect.ClearPins` / `Voxel.License.Set|Buy|Status` / `Voxel.Spell.Trade` 全套 CLI。
- **第二增量实跑验证证据**：
  - **WSL Linux 服务端**：`MIX_ENV=test mix compile --warnings-as-errors` **0 警告通过**；`mmo_contracts` 全量 **332/332**（含新增 `gameplay_loop_wire_test.exs`）+ `gate_server` **4/4**（含新增 `gameplay_loop_dispatch_test.exs`）+ `voxel_region` **14/14** + `world_server` **2/2** + `npc_server` **1/1** = **353/353 全通过**。
  - **Windows UE 5.8 客户端**：`build.py` **Result: Succeeded**；`run_tests.py`（`Voxim.GameplayLoop.` + `Voxim.M1.Codec` + `Hello50SpellBookCodec` + `Weather.Wire` + `Dialogue.Wire` + `Economy` + `Map` + `Inventory` + `Interaction.Nearby` + `Codex` + `Display` + `SpellEditor`）= **91/91 全通过（`failed=0, missing=0, unexpected=0, rc=0`）**，日志 `D:\hemifuture\Voxim\Saved\Logs\Automation_20261214_052348_b0.log`。

#### 5. 2026-12-14 第三增量：背包物件工坊条、图鉴二期与 Layer 3 实机 QUIC 联机验收 — **已实跑通过**
- **客户端 UI 与图鉴深化（`../Voxim`）**：
  - [`Source/Voxim/VoxelRender/VoxelInventoryPanel.h`](../../../../Voxim/Source/Voxim/VoxelRender/VoxelInventoryPanel.h) / [`.cpp`](../../../../Voxim/Source/Voxim/VoxelRender/VoxelInventoryPanel.cpp)：在不修改 `WBP_Inventory.uasset` 且零破坏既有材质分页测试的前提下，新增动态「物件工坊条」（`制作石镐` / `探矿锤勘探` / `刷新物件` 真实可点按钮），直连 Hello 67 上行入口。
  - [`Source/Voxim/Codex/VoximCodexGraph.h`](../../../../Voxim/Source/Voxim/Codex/VoximCodexGraph.h) / [`.cpp`](../../../../Voxim/Source/Voxim/Codex/VoximCodexGraph.cpp)：新增 `BuildGameplayCraftGuides()` 6 项工艺/武器/探矿/商业化参考条目，并为石头(`11`)、煤(`15`)、铜精矿(`16`)、铜(`24`)、电阻合金(`40`) 补充跨环节联动说明（未改动既有未提交的 `VoximCodexWidget.cpp` / `WBP_Codex.uasset`）。
  - 重新编译 UE 5.8 客户端并通过全套 **91/91** 自动化测试（`Automation_20261214_074330_b0.log`）。
- **Layer 3 实机双端 QUIC 联机冒烟（WSL Linux 隔离服务端 + Windows UE 5.8 `-game` 客户端）**：
  - 服务端在 WSL 启动独立 Postgres 14 + `MIX_ENV=prod` 完整节点（`AUTH_PORT=28100`，`VOXIM_QUIC_PORT=28103`，`protocol_version=67`，`kernel_id=83c2b3f8…`，`profile_id=160b0185…`），完成全部 30+ 项 Ecto 迁移、`Scene` 27 region 基准驻留与 QUIC 监听。
  - Windows 真实 `UnrealEditor.exe -game`（`L_Qinglan`，960×720 窗口）连入本机 QUIC `127.0.0.1:28103` 完成 Hello 67 握手与入场（`M1 session epoch=1797264299439561`），实测全链路：
    1. `Voxel.Items.List`（kind 43→44，63 ms）：确认初始物品库存 `stacks=0`；
    2. `Voxel.Items.Craft 1 head=11`（kind 45→46+44，132 ms）：权威扣料产件，收到 `ok=1, reason="ok"` 与自动推送 `已持有物件：石镐×1`；
    3. 二次 `Voxel.Items.List`（11 ms）：一致读回 `已持有物件：石镐×1`；
    4. `Voxel.Prospect`（kind 47→48，44 ms）：未持探矿锤显式拒绝 `reason="prospecting_tool_required"`；
    5. `Voxel.Guide status`：实时返回 6 步新手指南当前进度与下一步提示；
    6. `Voxim.R7.B3.ReplayInputs` 报 `Result={Success}`。
  - 观察产物落盘于 `.demo/observe/2026-12-14-hello67-live-smoke/`（`client.log`、`server.log`、`inputs.json`），测后已完整清理临时 WSL 服务端与 Postgres 进程。

#### 6. 明确留待后续独立迭代的进阶项（诚实边界）
1. **双客户端面对面物品交易 + 蓝图购票实机同屏录制**与**专属美术资产弹窗**（如独立 UMG 蓝图授权购票弹窗、挖掘裂纹贴花、WorldGen 新世界种子 `#89/#90` 矿带替换）。
2. **线上公网发布切换**：如需推向生产青岚服，须按 `Voxim/Docs/Playtest/` 发布流程同步打包客户端与构建服务端镜像并执行零玩家门禁热切（本轮未做任何 `git commit`/`git push` 或生产部署）。

## Batch 1 服务端复核（2026-12-14）

- 依据 [AWS Saga 编排](https://docs.aws.amazon.com/prescriptive-guidance/latest/cloud-design-patterns/saga-orchestration.html) 和本仓经济设计 §4，PG 与 World 使用已有托管、持久收据和 Reconciler。购买身份绑定 Scene、角色、请求、定义、作者和确认价。World 在同一提交中核价、授予和写收据。明确拒绝须先排除同单并发提交，未知结果保留预留等待裁决。以结算日志的 settlement_id、stage、world_seq 和 Gate 的 request_id、reason 关联。
- 依据 [Elixir Base.decode16/2](https://hexdocs.pm/elixir/Base.html#decode16/2)，Gate 限定小写和长度。World 内部只消费原始摘要。放置与替换按根定义及目录子件闭包授权。探矿在入口刷新角色并冻结宏格，按同一中心与目录半径声明 XYZ 读取范围，读取失败必须可见。
- 在 WSL 对当前工作树执行各应用的 mix test --no-start。契约层用手算字节和非法组合，集成层用独立目录、发布 VXPD、锻造与文件日志，核对真实 Dispatch、World、余额、收据重放与改价拒绝。NPC 用明确报价及位置验证送单。具体用例和结果见本轮记录。客户端点击、双人复制和长稳不在本批服务端验证范围。

### 本批实跑记录

WSL Linux，OTP 29.1.2，Elixir 1.20.5，基于 `71dc1f90` 的未提交工作树。Gate 和 WorldServer 通过 `MmoTest.Database.start!()` 使用本机隔离 PostgreSQL 14，每个测试 VM 独立建库和清理。按下表在根目录或对应 `apps/<应用>` 执行。日志位于 `.demo/observe/batch1-90bdb2ed/`，首轮反例保留在 `red-*.log`。

| 范围 | 命令 | 结果 |
| --- | --- | --- |
| 根 | `MIX_ENV=test mix compile --warnings-as-errors` | 通过，零警告 |
| mmo_contracts | `mix test --no-start` | 346 通过 |
| gate_server | `mix test --no-start test/gate_server/session/gameplay_loop_dispatch_test.exs test/gate_server/session/vehicle_dispatch_test.exs test/gate_server/trade_dispatch_test.exs` | 6 通过 |
| voxel_region | `mix test --no-start test/world_economy_test.exs test/world_items_and_licenses_test.exs test/access_test.exs` | 15 通过 |
| world_server | `mix test --no-start test/world_server/creative_trade_test.exs` | 2 通过 |
| npc_server | `mix test --no-start test/npc_server/market_trade_skill_test.exs` | 1 通过 |
| world_server 共享结算器回归 | `mix test --no-start test/world_server/economy_settlement_test.exs` | 4 通过，覆盖材料交易重放和两类中断恢复 |

- 客户端并行调整购买模式后又单跑 `mix test --no-start test/mmo_contracts/gameplay_loop_wire_test.exs`，6 通过，不重复计数。与客户端源码手算购买帧逐字节相同，127 字节见 `golden-49.log`。另保留 `ab` 重复 32 次的 49、50 金样。
- `world_server-final.log` 记录授权提交、改价退款和 Reconciler 按已提交收据补放款。World 测试覆盖未授权放置、替换、收费子件、授权后放置、切点重启后跨负坐标冷页取矿及基底读取错误。测试矿格经作者编辑建立，只验证材料、位置与距离。NPC 测试替代市集执行端，只验证规划与上下文传递。

## Batch 2 目录接纳与验证

依据 Voxim/Docs/Items.md §2、Session.Codec 的 ItemStackEntry 限制和 Prefab.Catalog.read 的 SHA-256 身份契约，Damage.load 一次编译物品并保留原文，HTTP 下发同一发布版本。旧目录无 items 时为空。物性倍率是游戏平衡参数，按石材基准 (2650 kg/m³, 1600 K) 归一化后取密度比四次方根乘耐热比平方根，减弱高密度材料的优势。缺密度取 1。系统目录只将 manifest.json 指定的文件投影为发布者 0，其余定义只参与闭包，玩家发布序独立保留。

在 WSL 的 MIX_ENV=test 下用 mix test --no-start 跑 items_test 的正反例，临时独立作者目录与文件日志启动真实 World 验证动态制作、探矿、交易、重启和系统根授权，再用 voxel_prefabs_controller_test 的路由和独立测试库比对字节与摘要。回归 Hello 冻结测试及 Gate、WorldServer 相关调用方。日志位于 .demo/observe/batch2-86932028，基线 71dc1f90，范围不含 UE。

### Batch 2 服务端验证记录

WSL Linux，OTP 29.1.2，Elixir 1.20.5，MIX_ENV=test，MMO_DB_PORT=55432，未提交工作树。先在根执行 `mix compile --warnings-as-errors`，再按应用独立 VM 执行下列测试。日志根为 `.demo/observe/batch2-86932028/`。

| 范围 | 命令（在相应 apps 子目录运行） | 实跑结果 |
| --- | --- | --- |
| 根编译 | `mix compile --warnings-as-errors` | 零警告，compile3.log |
| mmo_contracts | `mix test --no-start` | 根回归中选中该应用 test 目录，350 通过，regression.log |
| mmo_contracts 最终编译器拆分后 | `mix test --no-start --no-compile test/mmo_contracts/{items,economy_math}_test.exs` | 7 通过，mmo_contracts.log |
| voxel_region | `mix test --no-start --no-compile test/{world_items_and_licenses,prefab_runtime_publish,prefab_author_import,prefab_definition,prefab_residency,prefab_prepare_lifecycle,closure_entries}_test.exs` | 43 通过，benchmark 排除 1，voxel_region.log |
| voxel_region 补充收费子件组合后 | `mix test --no-start --no-compile test/world_items_and_licenses_test.exs` | 8 通过，world-final.log |
| world_server | `mix test --no-start test/world_server/creative_trade_test.exs` | 根回归中 2 通过，regression.log |
| gate_server | `mix test --no-start --no-compile test/gate_server/{session/gameplay_loop_dispatch,trade_dispatch}_test.exs` | 5 通过，gate_server.log |
| auth_server | `mix test --no-start --no-compile test/auth_server_web/controllers/voxel_prefabs_controller_test.exs` | 5 通过，auth_server.log |

根回归实际命令为 `mix test --no-start apps/mmo_contracts/test apps/voxel_region/test/{world_items_and_licenses,prefab_runtime_publish,prefab_author_import,prefab_definition,prefab_residency,prefab_prepare_lifecycle,access,closure_entries}_test.exs apps/gate_server/test/gate_server/{session/gameplay_loop_dispatch,trade_dispatch}_test.exs apps/world_server/test/world_server/creative_trade_test.exs apps/auth_server/test/auth_server_web/controllers/voxel_prefabs_controller_test.exs`。初次反例见 red.log，第一次集成发现 World 读消息未登记与测试期待的开发关闭状态不符，已按 PlaytestAccess 的 404 修正。并行 Services 接口未齐导致 compile2.log 失败，后续严格编译通过。根回归中 WorldServer 结束后测试库已清理，AuthServer 共用 VM 启动失败，停止该次合跑并分应用独立建库复验。额外 access_test.exs 的登记差集为并行 :protection_holder，导致当时 voxel_region 52/53、另排除 1 项，未修改该并行功能。并行登记补齐后在 apps/voxel_region 运行 `mix test --no-start test/access_test.exs`，10 通过，见 access-final.log。未跑 UE、压测或生产发布。

发布时把 items 写入属性目录，将系统根按顺序写入作者目录 manifest.json 数组（每行 file、name），玩家发布目录单独存放。示范文件 properties.json 在日志根，由现有 d895178a 样本追加 default_raw_items/0 生成，Damage.load 验证原样本不含物品、新样本含六件物品，Hello 68 与摘要见 sample.log。HTTP 访问 /game/properties、/playtest/properties、/ingame/voxel/properties 均采用 POST，x-property-catalog-sha256 针对响应原文。已有库存无法按新设计解释时拒绝换版。

### Batch 2 客户端验证记录（Voxim，Windows UE 5.8）

在 `D:\hemifuture\Voxim` 完成在线属性目录 HTTP 拉取、统一按内容 SHA-256 ID 寻址的拼装仓库（系统件 `publisher == 0` 与玩家件统一投影，无下标拼接与联机本地兜底），以及数据驱动的原生 Slate 制作/锻造面板 `UVoximCraftPanel`（接入热锻台 `[F]` 与 `Voxel.Items.Panel`）。保留并行 Hello 68 与全部受保护文件。

- **构建**：`$env:RUSTUP_TOOLCHAIN = "1.98.0-x86_64-pc-windows-msvc"; python Docs/R5/tools/build.py` 成功（`Saved/Logs/Batch2Build4.log`）。
- **自动化测试**：`python Docs/R5/tools/run_tests.py`（18 个测试过滤组，含 `Voxim.GameplayLoop.`、`Voxim.R7.Properties.`、`Voxim.R7.Prefab.`、`Voxim.M1.Prediction.PropertyCatalogMismatch`、`Voxim.Interaction.Nearby`、`Voxim.Inventory.`、`Voxim.Codex.`、`Voxim.Display.`、`Voxim.Magic.SpellEditor.` 等）**171/171 项通过**（`failed=0, missing=0, unexpected=0, excluded=0`，完整交付日志见 `D:\hemifuture\Voxim\Saved\Automation\Batch2Client.md` 与 `Saved/Automation/Batch2Tests4.txt`）。

### Batch 2 真实双端联机实跑与视觉验收（2026-12-15，WSL 实服 + UE 5.8 视口）

运行脚本 `run_batch2_live_verify.py`（隔离 WSL PG 14 端口 28222 + HTTP 28200 + QUIC 28203，Hello 68，加载 Batch 2 6 物品 `.demo/observe/batch2-86932028/properties.json` 与含 `manifest.json` 的作者蓝图目录，产物归档于 `.demo/observe/2026-12-15-batch2-live/`）：

1. **HTTP 属性目录与系统蓝图实测**：
   - `POST /ingame/voxel/properties` 返回 `49,402 B` 原始字节，`x-property-catalog-sha256` 与本地文件逐字节一致（`c63fca90da35815d4e26168cbbd7da331100c189c650a342131714bfc311cf20`）；
   - `POST /ingame/voxel/prefabs` 仅投影 `manifest.json` 指定的 2 个系统根（`石砌熔炼锻炉`、`简易洗矿溜槽`，`publisher = 0`），同目录其余 `.vxpd` 依赖未泄露。
2. **真实 PG + World 双角色付费蓝图购买与系统防认领**：
   - 卖方尝试重发系统蓝图字节显式拒绝 `{:error, :system_prefab_immutable}`；
   - 卖方发布自定义蓝图 `商铺测试蓝图`（`070a20b2...`）并设价 `400` 维尔 → 买方购买前 `authorize_prefab_use` 拒绝 `{:error, :prefab_license_required}` → 买方经 `WorldServer.CreativeTrade.buy_prefab_license`（`expected_price: 400`）完成 PG 预留/World 提交/终结（`world_seq: 2`，税 `10`，卖方净入 `390`，买方余额 `500 → 100`）→ 购买后 `authorize_prefab_use` 返回 `:ok`。
3. **UE 5.8 实机（1280×720 视口）在线消费与画面核验**：
   - 日志实证：`properties sha256=c63fca90da35815d4e26168cbbd7da331100c189c650a342131714bfc311cf20 items=6`、`D3 prefab_list request=2 count=3`；
   - 在线完成石镐制作、烧热铜锻台（`(20,513,34)`）锻造探矿锤（`已持有物件：Stone镐×1 · Copper探矿锤×1`）与探矿命中（`material_id: 15`，`(21,513,32)`，距离 `1.00 m`）；
   - 3 张 DWM 1280×720 实机截图均已读图确认非黑且信息完整：
     - `.demo/observe/2026-12-15-batch2-live/01_craft_panel_live.png`：`UVoximCraftPanel` 双栏动态展示 6 条目录配方、按 `material.rock` 展开的选材列表与持有/需求量、已持有物件与启用态 `探矿` 按钮；
     - `.demo/observe/2026-12-15-batch2-live/02_inventory_prefabs_unified.png`：背包「拼装件」页统一显示 `石砌熔炼锻炉 · 系统`、`简易洗矿溜槽 · 系统`、`商铺测试蓝图 · 玩家 <cid>` 及扣款后 `100 维尔` 余额；
     - `.demo/observe/2026-12-15-batch2-live/03_hud_after_close.png`：关面板后 60 FPS 主视角与灼热铜锻台 `[F] Copper锻台 · 制作与锻造 · 已有配方达温` 附近交互行。

### 体验打磨复验与后续留项（按 `Testing.md` 如实区分）

1. **已修复并实机复拍验证（2026-12-15）**：
   - 新增 `CraftItemName` / `CraftSlotLabel` 并修正附近锻台展示与制作面板底栏布局，UE 5.8 增量编译 + 36/36 回归测试全绿（`Saved/Automation/Batch2Polish2.txt`）；
   - 新版实机截图已读图核验：
     - `.demo/observe/2026-12-15-batch2-live/01_craft_panel_polished.png`：已持有物件显示 `石头镐×1 · 铜探矿锤×1`，槽标题显示 `器头 · 持有 / 需求`，`制作 ×1` 与 `请选材：器头` 固定在右侧底栏一屏可见；
     - `.demo/observe/2026-12-15-batch2-live/02_hud_copper_forge_polished.png`：附近热锻台显示 `[F] 铜锻台 · 制作与锻造 · 已有配方达温`。
2. **后续规模化 P2 留项**：`pages.ex` 中 `item_balances`、`prefab_licenses`、`equipped_items` 目前仍在 `@globals` 域（尚未迁至按角色/作品分页存储）；`craft_item` 的 `craft_s` 服务端读条动作键、法术抄本正式卖方上架协议（`action=4`）与清岚生产资产发布按 P1 推进。

## P0 制作物件 → 装备生效 → 面对面成品交易闭环（2026-12-15）

### 设计与协议增量（兼容 Hello 68，不触碰 51–60 与 E4 契约）

- **`TradeAsset` tagged union**：保留 `kind=1`（材料，`13 B` 逐字节不变，E4 契约 31/32 严格只认 `kind=1`）；新增 `kind=2`（制作物件，附加 `slots_text: utf8`），用于 P2P 面对面交易（20/21 帧）。
- **新增正交控制帧 `61` `ItemEquipAction` 与 `62` `ItemEquipState`**：支持 `equip(1) / unequip(2) / query(3)`，跨端手算金样逐字节一致（61=`ff0001013d...626c6164653d3234`，62=`ff0001013e...4046800000000000`）。
- **权威状态与系统正交**：
  - `VoxelRegion.World` 唯一持有 `equipped_items`；`OverlayLog.rows/1` 持久化装备与清槽记录；`World.Economy.apply_transfers` 在成品转空至 0 时同事务原子写入 `equipped_items: %{cid => nil}`，杜绝后续获赠/重制时幽灵复装。
  - `World.Tools` 采掘功率（含相变态 `phase_solid`）与 `World` 战斗 g5/g6 准入同次读取并冻结装备倍率，删除独立远程查询与竞态窗口。
  - `SceneServer.Trade` 为每笔交易生成唯一 `uid` 结算键，支持纯物件、纯币与混合报价原子结算，结算后经单次 `World.item_snapshot/2` 合并刷新双端库存与装备状态。
  - 客户端 `UVoxelInteractionComponent::ActiveHoldableId()` 统一驱动世界持物网格、发射点、动作姿态与工具取消；`UVoximCraftPanel` 仅对 `tool/weapon` 展示装备/卸下（`utility` 探矿锤仅显示探矿）；`UVoximTradePanel` 支持随身行囊「物件」与「材料」点击/拖拽上架及 `Voxel.Trade.Offer <currency> item:<id>:<count>[:slots]`。

### 龙猫模式深度审查（`gpt-6.3-astra --effort xhigh`）与整改验收

1. **服务端严格编译与测试（WSL Linux，OTP 29.1.2，Elixir 1.20.5，独立 PG 14）**：
   - `mmo_contracts` / `voxel_region` / `scene_server` / `gate_server` 全部 `mix compile --warnings-as-errors` 零警告；
   - 指定回归 **93/93 项通过**（`mmo_contracts` 16、`voxel_region` 53 [含真实 PG 切点+尾日志重启恢复装备与清槽、相变镐、同笔清槽反幽灵复装、积压分类]、`scene_server` 17 [含非零 `impulse_ns` 放大与重建结算键防撞]、`gate_server` 7）。
2. **客户端构建与自动化测试（Windows UE 5.8，Rust 1.98.0）**：
   - `python Docs/R5/tools/build.py` 成功；
   - `python Docs/R5/tools/run_tests.py filter=Voxim.GameplayLoop+Voxim.M1.Codec+Voxim.Economy+Voxim.Interaction.Holdable parallel=0 tag=p0-fix out=Saved/Automation/p0-fix.txt` **53/53 项通过**（`rc=0`，零漏项）。
3. **真实双端联机实跑与视觉验收（2026-12-15，隔离 WSL PG 28322 + HTTP 28300 + QUIC 28303 + 双 UE 5.8 客户端）**：
   - 产物归档于 `.demo/observe/2026-12-15-p0-live/`（`summary.json`、`server.log`、`alice.log`、`bob.log` 及 3 张 1280×720 DWM 截图）；
   - Alice 实机连服完成石镐、铜探矿锤、铜刃长剑制作与装备 → 与 Bob 面对面交易（Trade 1：铜刃长剑 ×1 ↔ 250 维尔，QUIC 实时原子结算，`a_bal=250, b_bal=250`，Alice 立即收到被动 `item_id: 0` 清槽）→ Bob 实机装备铜刃长剑后再通过 Trade 2 赠回 Alice（原子结算后 `a_eq_after_gift=nil`、`b_eq_after_gift=nil`，实证反幽灵复装；真实 PG `OverlayLog.Db.load/1` 实证 `pg_equip_txns=5`、`pg_clear_txns=2`）；
   - 3 张 1280×720 实机截图均已读图确认非黑且信息准确：
     - `.demo/observe/2026-12-15-p0-live/01_craft_panel_owned_items.png`：已持有物件展示 `石头镐×1 [装备]`、`铜探矿锤×1 [探矿]`、`铜刃长剑×1`；
     - `.demo/observe/2026-12-15-p0-live/02_craft_panel_sword_equipped.png`：已装备状态 `已装备 铜刃长剑×1 · 威力 64.72` 与左上 HUD 提示 `已装备：铜刃长剑`；
     - `.demo/observe/2026-12-15-p0-live/03_trade_panel_sword_for_vael.png`：面对面交易桌实景（Alice 提供 `[物件] 铜刃长剑 ×1`，Bob `已锁定` `250 维尔`，右侧行囊物件与材料余量同步，底部摘要 `确认后：给出 铜刃长剑 ×1 · 获得 250 维尔`）。
4. **补齐覆盖实跑记录（2026-12-15，原未覆盖项全部落地验证）**：
   - **制作提示本地化与 Slate 拖拽缺陷修复（客户端 `Voxim`）**：统一 `CraftItemName` 材料长名优先本地化，修复 `制作成功：Copper刃长剑 ×1` → `制作成功：铜刃长剑 ×1`；编写真实 WBP `UVoximTradePanel` 点击拆量 + `UVoximTradeDragDropOp` 双向拖拽测试时同步发现并修复了拖拽预览抢占原格父控件的真缺陷（改用独立同资产预览控件）。UE 5.8 重编成功，回归 **53/53 项通过**（`Saved/Automation/p0-cov.txt`）。
   - **真实桌面鼠标拖拽与点击双端实连 QUIC 验收**：产物归档于 `.demo/observe/2026-12-15-p0-mouse-live/`（`mouse_summary.json`、`alice.log`、`bob.log` 及 3 张 1280×720 DWM 截图）。Alice 端**零** `Voxel.Trade.Offer/Lock/Confirm` CLI 命令，全程经真实 Win32 鼠标输入完成：**从右侧行囊拖入 `铜刃长剑` 至「我方提供」(`self_assets=1`) → 拖回行囊撤下(`self_assets=0`) → 左键点击行囊唤起分拆条 → 点击「放入我方提供」(`self_assets=1`) → 点击「锁定报价」(`state=3`) → 点击「确认成交」(`state=4`)**，经真实 QUIC 原子交割（`a_bal=250, b_bal=250, a_eq=nil`，铜刃长剑移交 Bob）。3 张实机截图均已读图核验：
     - `.demo/observe/2026-12-15-p0-mouse-live/01_craft_toast_localized.png`：左上 HUD 与面板底栏均显示 `制作成功：铜刃长剑 ×1`；
     - `.demo/observe/2026-12-15-p0-mouse-live/02_mouse_drag_in_sword.png`：鼠标真拖入 `[物件] 铜刃长剑 ×1` 至我方提供且右侧原格完好保留；
     - `.demo/observe/2026-12-15-p0-mouse-live/03_mouse_click_picker.png`：拖回后点选行囊 `铜刃长剑` 唤起底部数量分拆条与「放入我方提供」按钮。
   - **服务端高并发压测与强杀冷重启恢复（WSL 实服 + 真实 PG 14）**：产物归档于 `.demo/observe/2026-12-15-p0-stress/stress_summary.json`。40 角色 / 20 并发交易对 × 5 轮（**100 笔真实原子成品交易**，税率 1%）+ **10 笔并发幂等重放** + **794 次并发装备/卸下/快照混沌抢占**在 **1,287 ms** 内完成（**77.7 笔/秒**，p50 `154.41 ms`，p95 `282.79 ms`，max `309.04 ms`）；严格校验 **100/100 成交、10/10 幂等无重扣、维尔零误差守恒**（`400,000 = 399,800 + 200 sink`，`DataService.Economy.audit_zero_sum().ok == true`，`orphan_escrows = 0`，`pending_reservations = 0`）、**成品守恒**（20 剑 + 20 镐）、**零幽灵装备**，且 `Process.exit(world_pid, :kill)` 强杀 `VoxelRegion.World` 后经 Supervisor 从真实 PG 14 `OverlayLog`（336 条事务）冷重启恢复 40 角色库存与装备 **0 偏差**。
   - **明确范围边界**：`voxim-8e` 修订第 4a 步全服强制“未持武禁止基础攻击”属交互线独立任务（与既有未持武 PvE/战斗测试套件直接耦合，按 `Voxim/Docs/Items.md §6` 留待对应阶段切换）。



### 2026-12-15 P1 服务端决策与验收范围

- Hello 68/69 保持帧 49/50，新增上架与查询动作，购买只接受卖方当前报价。依照 [PG14 显式锁](https://www.postgresql.org/docs/14/explicit-locking.html) 事务咨询锁串行同购买号，再按角色升序锁两本书，最后沿用账本锁序。收据冻结成交名以支持副本改名或删除后的重放。程序或摘要变化由书写入事务撤销上架。
- Player 复用动作槽与 [Process.send_after](https://hexdocs.pm/elixir/Process.html#send_after/4)，控制流制作与体素意图序号独立。World 在开始和提交分别读权威材料与站点，读条只消费开始时长。0x7F 后缀 01 显式指定溜槽，闭包覆盖核心与六邻。
- 在 WSL 各 app 跑 mix test，协议手算金样，独占 PG14 测收据、余额和副本，World 文件夹具测站点失效与跨页，Player 和 Gate 分别验证移动中断与异步回执。清岚目录用 `deploy/gameplay/qinglan/verify_pack.exs` 读取发布字节（`properties.json` SHA-256 `775485c5200ffbd8a55b8ec999436ace1533fd7e1b691e08419055dedc3dcd63`，整包摘要 `513e41c09d2bcb9e2cc373adbcb82db5abb8f6f9ae9e4b85b6b02c780b38db28`）。服务端构建日志在 `.demo/observe/p1-7f9521/`，客户端构建与回归日志在 `Voxim/Saved/Automation/p1-client-report.md` 与 `Voxim/Saved/Automation/p1-fix.txt`。

### 2026-12-15 P1 深度审查整改与真实双端联机实跑验收

1. **深度审查发现并修复的 3 项问题（含回归验证）**：
   - **B1 阻断（`apps/gate_server/lib/gate_server/session/dispatch.ex`）**：`spell_action` 原 `purchase_id` 缺少 `session_epoch` 与 `scene_epoch`，客户端重连后序号归 `1` 会触发永久 `:purchase_id_conflict`。已修正为 `"spell:#{identity.scene_id}:#{state.cid}:#{identity.session_epoch}:#{identity.scene_epoch}:#{r.request_id}"`，并在 `gameplay_loop_dispatch_test.exs` 补齐同 `request_id` 跨 epoch 购买回归。
   - **H1（`apps/data_service/lib/data_service/character_spells.ex`）**：`buy_listed_spell` 统一透传 `opts[:repo]`，避免自定义 Repo 时硬编码全局 `Repo`。
   - **H2（`Voxim/Source/Voxim/VoxelRender/VoxelNearbyInteraction.cpp`）**：`Scene.bHasMixedOre` 与 `UseSluice` 对齐 `MaterialUnitsPerMicro`（4096）阈值，消除残余不足 1 微格时误显可分选提示。
   - 复验结果：WSL `data_service`、`gate_server` 零警告编译，`data_service` 5/5、`world_server` 2/2、`gate_server` 7/7 通过（含 P1 初始全套 85/85）；Windows UE 5.8 增量编译 `VoximEditor` 成功，`Voxim.GameplayLoop+Voxim.M1.Codec+Voxim.Economy+Voxim.Interaction.Holdable` **53/53 项通过**（`rc=0`，`Saved/Automation/p1-fix.txt`）。
2. **真实双端联机实跑与视觉验收（隔离 WSL PG 28323 + HTTP 28310 + QUIC 28313 + 双 UE 5.8 客户端）**：
   - 产物归档于 `.demo/observe/2026-12-15-p1-live/`（`p1_summary.json`、`server.log`、`alice.log`、`bob.log` 与 2 张 1280×720 DWM 截图）。
   - **P1-C 清岚正式资产包实测**：隔离服务端直接从 `deploy/gameplay/qinglan/` 启动，`POST /ingame/voxel/properties` 返回 SHA-256 `775485c5200ffbd8...` 逐字节一致，`POST /ingame/voxel/prefabs` 返回 2 件系统蓝图（648 B）。
   - **P1-A 法术抄本真实 QUIC 上架 → 询价 → 原子购买**：Alice 上架 `青岚火球` 400 维尔（`action=5 ok=1`）→ Bob 询价（`action=6 ok=1, price=400`）→ Bob 原子购买（`action=4 ok=1`）；PG 账本实测 `a_bal=390, b_bal=100, sink_bal=10, audit_ok=true`（2.5% 税零和守恒），Bob 法术书实得 `青岚火球抄本`；修改 Alice 原法术后 `listed_after_edit=false`（防掉包自动下架生效）。
   - **P1-B 制作读条与有水溜槽加速分选实测**：石镐 `craft_s=2.0s` 实测 `2.14s` 完成并入库（`item_id=1`）；有水洗矿溜槽（`(20,513,34)` + 邻格水 `(21,513,34)`）通过 `0x7F action=6` `0x01` 后缀实测 **`1.62s`** 完成（非徒手 `3.0s`），贫铜矿精确扣减 1 微格（`4096`），产出铜精矿 `205` + 砾石 `3891`。
   - 2 张 1280×720 实机截图均已读图确认非黑且界面准确：
     - `.demo/observe/2026-12-15-p1-live/01_craft_windup_live.png`：`UVoximCraftPanel` 读条中呈禁用态 `制作中…`，底栏与左上 HUD 同步显示 `正在制作：石头镐（约 2.0s，移动将打断）…`；
     - `.demo/observe/2026-12-15-p1-live/02_sluice_sort_wet_live.png`：清岚实景中显示 `[F] 洗矿溜槽 · 分选 · 有水，加速 ↑ 2.6 m`、`p1_bob_char · 交易 · 发起面对面交易` 及左上分选回执 `敲开 1 份贫铜矿：得到铜精矿 <1 份、砾石 <1 份`。

## P2 角色物件库存、装备与蓝图授权从 `@globals` 迁移至实体分页表（2026-12-15）

### 问题与取舍（证据优先 / 系统正交）

- **现状瓶颈**：`item_balances`、`equipped_items`、`prefab_licenses` 此前挂在 `VoxelRegion.World.Pages.@globals`，每次 30 s 切点（`PageCut`）都会将全服所有角色物品与蓝图授权整体重编码进单行 `voxel_world_globals`（与 `m2a-page-store.md §5.2` 标明的残余上界一致），随角色与作品增长产生写放大，并可能撞击 `page_write_budget`。
- **正交设计决策**：
  1. **不混入空间表 `voxel_page_segment`**：`voxel_page_segment` 严格归空间体素页所有（参与 `read_pages`、`Residency.retire` 与 S6 冷页归档删除）；将非空间角色/作品状态混入会导致冷页归档误删离线角色库存。
  2. **新增独立 MVCC 实体分页表 `voxel_world_state`**（迁移 `20261215000004_create_voxel_world_state.exs`，主键 `(content_version, domain, entity_key, cut_seq)`，`payload` 设为 `STORAGE EXTERNAL`，沿用 `PageCodec.encode_term/1` `VXP3` Zstd 编码）：
     - `domain = 1`（`:character_items`，`entity_key = <<cid::64-big>>`）：同角色高内聚封装 `%{balances: %{{item_id, slots} => pos_integer()}, equipped: {item_id, slots} | nil}`；
     - `domain = 2`（`:prefab_license`，`entity_key = prefab_id` 32 B）：单作品授权记录或删除墓碑 `nil`。
  3. **复用唯一写回与发布事务**：`Pages` 新增 `{:world_state, :character_items, cid}` 与 `{:world_state, :prefab_license, prefab_id}` 脏单元（不钉住任何空间页、不生成活动段）；`PageCut` 信用窗口按脏单元增量写出，`PageStore.publish/5` 同事务推进 `voxel_safe_prefix`，`clear_unpublished/3` 与 `collect/4` 沿用同一 MVCC 规则清理未发布残留与被取代旧版本，`OverlayLog.File` 保持等价语义。
  4. **零停机前向兼容迁移**：恢复（`PageStore.load_head/3` / `load/2`）在同一只读 `REPEATABLE READ` 快照下读取可见 `voxel_world_state` 行并装入；若旧库 `voxel_world_globals` 仍携带旧三键，启动一次导入并自动标脏全部旧实体单元，下一次切点完整迁入 `voxel_world_state` 且新全局行彻底剥离三键。
  5. **抽取复杂度 O(单角色堆叠数)**：`state.pages.char_item_stacks` 维护派生按角色堆叠键索引，`Pages.extract/2` 不扫描全服 `item_balances`。
  6. **防误回滚与统一 64 位角色边界**：页全局格式升级至 `@page_format 4`（前向兼容读 `2/3/4`，写 `4`），阻断旧二进制回滚后静默读空库存；所有角色实体写入与恢复边界统一复用 `MmoContracts.Economy.is_character_id/1`（`1..0xFFFF_FFFF_FFFF_FFFF`），杜绝 64 位截断撞键；旧库无后缀热迁移与悬空装备清理由 `World.init/1` 统一在目录校验后合并为一笔可重放维护提交（遵循 `m2a-page-store.md §4.3`），离线 `World.rebuild_coarse/1` 保持只读不误卸装备。
- **验证与龙猫模式深度审查闭环（2026-12-15，WSL Linux + OTP 29 + Elixir 1.20.5 + 独占 PG 14.25）**：
  - 经两轮 `gpt-6.3-astra --effort xhigh` 只读深度审查，定位并全部闭合 **B1**（无后缀旧库在脏单元硬限下首写死锁）、**H1**（悬空装备未落日志重制后复活）、**H2**（离线粗层重建缺目录误卸合法装备）、**H3**（超宽 CID 在交易/供料/制作/蓝图发布/旧档恢复处 64 位截断撞键）、**H4**（实体行 0 余额与坏授权 map 信任边界校验）与 **M2**（`@page_format 4` 防回滚）及 6 处精简删减。
  - **实跑结果**（完整日志见 `.demo/observe/p2-world-state/report.md`）：
    - `mmo_contracts` / `data_service` / `voxel_region` 全部 `mix compile --warnings-as-errors` 零警告；
    - 深度审查复验全套 **82/82** 通过（`mmo_contracts` 交易/线协议 8/8、`world_state_paging_test.exs` 24/24 [含 PG 14 + File 双后端剥离、零写放大、墓碑防复活、跨 `content_version` 隔离、旧 `globals` 无损热迁移、B1 硬限自动迁移、H1 不复活、H2 离线重建保装备、切点冻结并发、S6 冷页归档隔离、20 角色 + 10 蓝图 + 后缀冷重启]、分页矩阵/装备/积压/粗层/S6/预算 35/35 [原失败种子 466749 复验 35/35]、访问与闭包 15/15）；
    - H3 终轮边界闭合复验 **74/74** 通过（真实 PG 14 三文件集成 59/59 + 访问与闭包 15/15，默认排除 1 项 benchmark；独占 PG 14 实例已停服删目录）；
    - 注：并行会话在 `world/liquids.ex` 的未提交改动与 `storage_s1_compact_codec_test.exs:272` 的系统/玩家蓝图共用目录冲突均属 P2 范围外既有现场，已原样保留未改动。
