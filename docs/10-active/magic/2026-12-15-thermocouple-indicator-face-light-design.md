# 正交热电偶传感、彩色术式指示面灯与准星热半弧移除（Hello 69）

> 状态：Active（设计与实施单一真相源）
> 日期：2026-12-15
> 范围：`ex_mmo_cluster`（`mmo_contracts`、`voxel_region`、`gate_server`、`world_server`）与 `Voxim`（UE 5.8 客户端）

---

## 1. 背景与正交问题界定

### 1.1 现状缺陷（为什么移除全局准星半弧）

在当前客户端实现中，`UVoximHudWidget::NativePaint`（`VoximHudWidget.cpp`）与 `UVoxelInteractionComponent::TickReactionPreview`（`VoxelDamageInteraction.cpp`）会对准星命中的任何携带 `TransformMaterialId != 0` 的体素在屏幕中央角色头顶上方绘制一段 38 px 半径的热转化半弧（`HeatFraction = Clamp(Kelvin / TransformKelvin, 0, 1)`）与供料路径线。

该设计违背系统正交原则：
1. **将特定加工语义耦合进全局通用准星 HUD**：玩家只是看向公告栏上的冷态装饰大理石（`293 K`），头顶就会冒出约一半填充的橙色半弧。
2. **绕过世界内物理与魔法因果**：精确温度区间判定（例如“是否已进入炼铜炉温区间”）应是玩家借助物理传感材料与魔法规则主动搭建的世界内仪表，而不是屏幕中心自动泄露材料转化百分比的全局 HUD。

### 1.2 正交替代方案

遵循工业过程控制中 **IEC 61131-3 / ISA-18.2 传感（Sensor）— 比较逻辑（Comparator）— 光字牌报警/指示（Annunciator）三层解耦** 的成熟工程实践，并复用本仓既有的 `World.Thermal` + `Magic.Structure` + `VXPD` 契约，将能力拆分为四个正交原语：

```mermaid
flowchart LR
  H[热力学宿主格<br/>World.Thermal 真实导热] -->|temperature_k 每 500ms| S[可读信号 env.temperature<br/>单位 0.1 K, code=16]
  S -->|cond.read: gt/lt/eq/rise/fall| R[玩家自定义术式规则<br/>Structure.evaluate_rules]
  R -->|resp.adjust: glow.color| K[可调旋钮 glow.color<br/>RGB444 0..4095, code=12]
  K -->|PropertyBatch Hello 69<br/>structures + structure_states| U[UE 5.8 贴面指示面片<br/>VoxelStructureDisplay]
```

四个原语彼此独立、可自由组合：
- **原语 1：被动温度读数信号 `env.temperature`**（目录 v6 `signals` code `16`）——任意结构均可读取宿主/所在格权威温度，**不要求 `cpl.thermal`**，因此测温本身不向炉体注热或吸热。
- **原语 2：发光色相旋钮 `glow.color`**（目录 v6 `knobs` code `12`）——任意带 `cpl.glow` 的结构（无论自由施法还是预制件贴面）均可通过规则或施法者远程调节改变权威颜色；`0` 保持默认暖光，兼容全部既有灯具。
- **原语 3：固定件贴面指示术式挂载（VXPD v9 `kind = 3`）**——允许全固定件预制件在暴露面（`face 1..6`）挂载带 `cpl.glow` 与规则的指示结构，经 `World.Structures` 托管、持久化与随宿主破坏自动散解。
- **原语 4：热电偶预制件蓝图（Thermocouple）**——高导热铜探针（`material 24`）+ 热电石基座（`material 43`）+ 正面贴面指示灯，玩家按需写入任意温度窗口规则（如炼铜区间 `< 1358 K` 红灯、`1358..1500 K` 绿灯、`> 1500 K` 琥珀灯）。

---

## 2. 开工前系统正交自查清单

按 `docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md` 逐项核验：

| 检查项 | 结论 |
|---|---|
| 1. 单一真值归属 | 宿主温度归 `World.Thermal`；结构能量/规则/当前颜色归 `Magic.Structure`（由 `World.Structures` 步进与持久化）；客户端 `FVoxelStructureMirror` 仅只读呈现。 |
| 2. 跨模块边界窄且无隐式假设 | `World.Thermal` → `Structure.step/4` 已有 `temperature_k` 入口；`MmoContracts.Voxel.Codec` 显式编码 `glow_color`（u16）与 `mount_face`（u8）；UE 只消费确认态。 |
| 3. 持续自维护的时间性不变量 | 宿主格被挖除或替换时由既有 `World.Structures.detach_mounts/3` 在同一事务散解指示结构；能量耗尽由 `Structure.step/4` 正常终止；冷重启由 `persisted_thermal/1` 与 `restore/1` 完整恢复 `glow_color` 与 `mount_face`。 |
| 4. 不破坏既有能力与冻结契约 | 历史目录文件与 `CouplingProgram.@authored_digests` 全数保留；VXPD v5–v8 二进制格式不变；G0 31 份冻结样本零改动；旧发光结构默认 `glow_color = 0`（暖光）与 `mount_face = 0`（非贴面）。 |
| 5. 可观测面先行 | 服务端结构状态与热提交日志保留可查字段；客户端新增 `structure.indicator` 结构化事件记录 `id / mount_face / glow_color / glow_w`，支持 CLI 与自动化不依赖截图判定红/绿切换。 |

---

## 3. 权威契约规范

### 3.1 魔法目录 v6 新增项（新内容寻址发布文件）

保留 `apps/voxel_region/priv/magic/` 全部历史目录文件，并发布新目录 `<new_sha256>.json`（同步拷入 `Voxim/Content/Voxel/Magic/Published/<new_sha256>.json`），更新 `Catalog.@published_digest` 并将新摘要加入 `CouplingProgram.@authored_digests`：

1. **新增信号 `env.temperature`**（`signals`）：
   - `code`: `16`
   - `id`: `"env.temperature"`
   - `class`: `"lin16"`，`min`: `0`，`max`: `65535`，`unit`: `"dK"`（0.1 K，量程 `0.0 K .. 6553.5 K`，与线上 `temperature_dk` 单位一致）
   - `ops`: `["gt", "lt", "eq", "rise", "fall"]`
   - `provider_tags`: `[]`（无须挂载热耦合即可被动测温）
   - `reading_source`: `"external"`，`units`: `1`，`precision`: `0.1`，独立 `pose`
   - 运行期：`Structure.step/4` 将 `inputs.temperature_k` 量化为 `env_temperature_dk = min(65_535, max(0, round(temperature_k * 10)))` 传入 `evaluate_rules/4`。

2. **新增旋钮 `glow.color`**（`knobs`）：
   - `code`: `12`
   - `id`: `"glow.color"`
   - `class`: `"dec"`，`value_type`: `"numeric"`，`min`: `0`，`max`: `4095`，`unit`: `"rgb12"`
   - `provider_tags`: `["coupling:glow"]`
   - `callable_by`: `["rule", "caster_adjust"]`
   - `cooldown_cs`: `50`（0.5 s = 1 个热拍，确保跨温区快速翻灯且无冷却冲突）
   - `adjust_dissipation_j`: `50`（严格走 `Structure` 整数能量账，不引入免费能量）
   - `units`: `0.5`，`precision`: `0`，独立 `pose`
   - **RGB444 编码约定**：
     - `0`（`0x000`）：默认暖白/琥珀光（`#FFB357`），兼容全部未调色发光结构。
     - `1..4095`（`0x001..0xFFF`）：12 位 RGB444，精确落入 IR v2 `dec`（`e = 0, m = 1..4095`），无截断。各通道按 `c * 0x11` 展开为 8 位 sRGB（例如：`0xF22` = 警报红 `#FF2222`、`0x2E4` = 达标绿 `#22EE44`、`0xFA1` = 过热琥珀 `#FFAA11`、`0x28F` = 低温青蓝 `#2288FF`）。
   - 持久化与增量同步：`Structure` 结构体新增 `glow_color: 0..4095`（默认 `0`），随 `to_record/1` / `from_record/2` 持久化（缺省读作 `0`）；`Structure.wire/1` 与 `refresh_wire/3` 输出 `glow_color`；`World.Structures` 的分箱比较将 `glow_color` 变化视为立即触发 `structure_states` 增量推送的条件。

### 3.2 VXPD v9：固定件贴面指示灯挂载

在 `VoxelRegion.Prefab.MechanismCodec` 保留 v5–v8 逐字节不变的基础上，扩展 **VXPD v9**：
- **触发版本**：当任一挂点为 `{:indicator, w, j}` 时编码为版本 `9`。
- **结构约束**：
  - 部件数 `1..8`，**全部部件为 `:fixed`**（与 v8 一致，无活动刚体）。
  - 挂点数 `1..4`，每条挂点 `kind = 3`、`auto = 0`、`face in 1..6` 且必须是暴露面 `exposed?(table, key, face)`；同一 `{cell, face}` 不得重复挂载。
  - 每条挂点携带冻结目录摘要与原始 IR（与 v7/v8 同一 `<<len::little-16, digest::binary-32, ir::binary-size(len)>>` 编码）。
- **准入校验（`CouplingProgram.authored_indicator/4`）**：
  - 单组结构程序，`form_anchor` 为 `anchor.surface` 或 `anchor.hand`，`ref_anchors: []`，`motion: []`。
  - `shape` 为无质量 `form.semblance`（`sphere` 或 `plate`，`mass_g == nil`）。
  - `quality` 只接纳单个 `cpl.glow`（`power_w == w`），`energy` 只接纳单个 `energy.load`（`energy_mj == j * 1000`）。拒绝其他耦合和组内供能链。
  - 允许目录内 `0..4` 条合法规则。主响应和备用响应均只允许 `resp.adjust` 调节 `glow.color` 或 `glow.power`，禁止释放和分裂。所有目标功率均须在 `quote.phi_cap_w` 内。
  - 必须通过完整 `Cost.quote_structure` 与施法者能力校验，不绕过能量与吞吐上限。
- **World 安装与生命周期（`World.Mechanisms` + `World.Structures` + `World.Casting`）**：
  - `Mechanisms.validate/2` 校验所有固定挂点目录与术式报价；`Mechanisms.stage/6` 校验施法者存在并暂存挂点列表；`Mechanisms.install_mounts/3`（兼容原 `install_heat/3`）在预制件格写入后为每条挂点分配结构 id `{state.seq, idx}`，按预制件旋转 `o` 计算世界面编号 `world_face`（`1..6` 对应 `-X/+X/-Y/+Y/-Z/+Z`）及该面中心点 `point`、面边长（微格 `0.125 m` / 宏格 `1.0 m`），交 `World.Casting.install_mounted/6`（与原热板同一结算与能量扣费链路）落入 `thermal.structures`。
  - 结构物理体记录 `mount_face: 1..6` 与 `mount_size_m`（用于客户端准确缩放贴面面片，与 `shape` / `size` 一致）；宿主格被破坏时由 `World.Structures.detach_mounts/3` 自动散解，余能按正常释放分账。

### 3.3 线协议升级：Hello 68 → Hello 69（不触碰 G0 冻结样本）

升级 `MmoContracts.Session.Codec.protocol_version/0` 与 `Voxim` 客户端 `MmoSessionProtocolVersion` 为 **`69`**（保留既有控制流 1..55 与 31 份 G0 样本，同版本增加[服务目录与委托板](../cross-cutting/2026-12-14-unified-service-endpoints-design.md)控制帧 56..61）：

1. **`PropertyBatch.structures` 结构记录（160 B → 163 B，大端）**：
   - 偏移 `0..159` 保持与 Hello 46/59/65 逐字节一致。
   - 追加偏移 `160`: `glow_color: u16`（允许 `0..4095`，越界解码拒绝）。
   - 追加偏移 `162`: `mount_face: u8`（允许 `0..6`：`0` = 非贴面，`1=-X, 2=+X, 3=-Y, 4=+Y, 5=-Z, 6=+Z`；越界或 `mount_face in 1..6` 而 `anchor_type != 1` 时解码拒绝）。
   - 删除记录（`live = 0`）：id 12 B + `live=0` 1 B + `150 B` 全 0（共 163 B）。
2. **`PropertyBatch.structure_states` 状态增量（20 B → 22 B，大端）**：
   - 偏移 `0..19` 保持不变。
   - 追加偏移 `20`: `glow_color: u16`（允许 `0..4095`，越界解码拒绝）。

### 3.4 客户端呈现与 HUD 清理（`Voxim`）

1. **移除非正交全局准星热半弧**：
   - `VoximHudWidget.cpp`：`NativePaint` 移除 38 px 准星热半弧与供料路径线绘制。
   - `VoxelDamageInteraction.cpp`：默认建造准星不再对所有带 `TransformMaterialId` 的冷方块自动轮询并填充全局 `ReactionPoints` / `HeatFraction` / `ReactionText` 覆盖层（避免指向冷大理石公告栏时出现多余热转化提示）。保留既有的定性触感温度读数（`TouchTemperature`：“冰冷/凉/温/烫/灼热”）。
2. **贴面彩色自发光指示面片（`VoxelStructureDisplay.cpp`）**：
   - 对 `MountFace in 1..6` 的结构：
     - 跳过通用 `SemblanceSpheres` / `SemblanceBoxes` 球体绘制与过曝白炽 `PointLightComponent`。
     - 按 `MountFace`（canonical `1=-X, 2=+X, 3=-Y, 4=+Y, 5=-Z, 6=+Z` → UE 轴 `X→X, Y→Z, Z→Y`）构造贴合预制件暴露面的薄型自发光面片（厚 `0.008 m`，中心沿外法线抬离面心 `0.005 m`，背面距宿主面 `0.001 m` 以避免 Z-fighting，宽/高由 `Size1M` / `HalfExtentsM` 给出，例如微格面 `0.108 m × 0.108 m` 留细边框）。
     - 颜色严格消费权威 `GlowColor`（RGB444 → Linear RGB；`0` 回退暖光 `#FFB357`）：`GlowW > 0` 时以清晰饱和自发光强度渲染（红/绿/琥珀在日夜下均清晰可辨且不过曝成白）；`GlowW == 0` 时以暗灰熄灭态渲染。
     - 同步记录 `VOXEL_EVENT("structure.indicator", "\"id\":[%llu,%u],\"phase\":\"%s\",\"mount_face\":%u,\"glow_color\":%u,\"glow_w\":%.3f", ...)`。
   - 对 `MountFace == 0` 且 `GlowColor != 0` 的自由发光结构：将其点光颜色（及表面自发光）同步着色为 `GlowColor`，实现自由施法与预制件指示灯的完全正交统一。

### 3.5 热电偶标准蓝图助手

提供服务端纯函数构造入口 `VoxelRegion.Magic.Thermocouple`（支持任意温度上下限与自定义 RGB444 颜色）：
- 预设案例 **炼铜炉温热电偶**（`copper_smelt_probe/1`）：
  - 物理材质：高导热铜探针（`material 24`）+ 热电石主体（`material 43`），贴装在炉壁外侧（探针接触热炉壁、外露端面安装指示面片）。
  - 规则组（全部经真实目录 v6 IR 编码）：
    - 规则 0：`env.temperature < 13580 dK`（`< 1358 K`）→ `glow.color = 0xF22`（红灯：未达炼铜温度）
    - 规则 1：`env.temperature > 13579 dK` 且 `env.temperature < 15001 dK`（`1358..1500 K`）→ `glow.color = 0x2E4`（绿灯：已入炼铜温区）
    - 规则 2：`env.temperature > 15000 dK`（`> 1500 K`）→ `glow.color = 0xFA1`（琥珀灯：超温警示）

---

## 4. 测试矩阵与验收计划（遵守 `../Voxim/Docs/Testing.md`）

1. **服务端与共享契约（WSL Linux，改前红 → 改后绿）**：
   - `mmo_contracts`：Hello 69 `structures`（163 B）与 `structure_states`（22 B）手写黄金字节、非法 `glow_color > 4095` / `mount_face > 6` / 非格面锚带 `mount_face` 拒绝、31 份 G0 冻结样本全绿。
   - `voxel_region`（目录与规则）：`env.temperature` 读数与 `glow.color` 旋钮编解码、能量账守恒（含 50 J 调色耗散）、多规则温区切换（冷 293 K 红 → 1400 K 绿 → 1600 K 琥珀 → 回落 1200 K 红）。
   - `voxel_region`（VXPD v9 与真实 `World` 集成）：热电偶预制件编解码与越界拒绝、全旋转朝向 `0..23` 世界面映射、`World` 内放置热电偶紧贴热源砖块后经真实 `World.Thermal` 导热自动由红翻绿、检查点/热恢复保留 `glow_color` 与 `mount_face`、挖除宿主格自动散解。
2. **客户端 `Voxim`（Win64 Development + UE Automation）**：
   - `VoxelStructure` Hello 69 163 B / 22 B 独立手写黄金与越界拒绝测试。
   - `VoxelStructureDisplay` 贴面指示面片：6 方向朝向/位置不穿透、红/绿/熄灭颜色切换、自由彩色发光结构着色。
   - HUD 与显示层测试：冷态带转化材质的方块不再触发屏幕半弧与 `ReactionPoints` 覆盖层，原有定性触感温度分层测试全绿。
3. **龙猫模式 `xhigh` 跨仓深度复审**：
   - 全链路代码、目录摘要、能量守恒、持久化恢复、G0 样本与测试证据只读审查，直至签署 `PASS`。
4. **Layer 3 实机联调与实拍验收**：
   - 隔离 WSL 服务端 + Windows UE 5.8（`-game` 1280×720）实拍：
     1. 玩家看向青岚广场公告栏冷大理石：**头顶无半圆弧**；
     2. 炉壁旁热电偶探针低温态：**面片清晰亮红灯**；
     3. 加热炉壁进入炼铜温区后经真实导热：**同一热电偶面片自动切换为清晰绿灯**。
   - 全程校验结构化日志与肉眼审查每张 PNG，结束后清理临时进程与库。

## 服务端实施记录（2026-12-15）

- 发布目录为 `apps/voxel_region/priv/magic/c93b455e88d5006496a49fb21f7da1c0b8ed8006e17a4b348d819bdf3280954b.json`。保留已有全部摘要，只有调色允许最低冷却 50 cs。规则从结构运转储能支出 50 J，施法者远程调整在建构报价中支出同一笔耗散，结构不重复付费。
- `VoxelRegion.Magic.Thermocouple.copper_smelt_probe(catalog)` 返回 `{:ok, definition}`，按 `Prefab.encode/1 → World.publish_prefab/3 → World.prefab_intent/4` 放置。局部原点为铜探针，−X 邻接被测炉壁，+X 为热电石，+Z 为指示面。默认 108 mm、10 W、20 kJ，在标准报价环境下预计运行约 9.3 s。自定义参数见 `Thermocouple.indicator_ir/2`。持续观测须按结构现有能量与相干约束选型。
- 依据既有 `World.Thermal.settle_run` 在 `Structures.tick` 前写回热域的顺序、`World.Canonical.target_at/2` 与 `Damage.key/1` 的身份约定，测点从宿主宏格 g=0 或微格 g=1 读取。构件 g=2 只持有共享 HP。休眠仅筛选换热节点，规则仍在每个热拍步进。沿用规则预算、读数丢失和冷却机制。
- 真实热拍反例显示，把铜探针温度同时用作指示面外侧的环境扰动，会让灯在测量高温时提前失相散解。现将宿主读数传入 `temperature_k`，外侧紧邻格温度传入 `local_temperature_k` 供扰动计算。正负面各自取外侧格，普通结构测点与自身位置一致。传感本身无热端口，不向被测节点写热。由 `voxel_structure_state` 的 `temperature_k / glow_color / glow_w` 和结构状态增量观测。
- 使用现有 `WorldThermalMountTest` 文件世界、手动热拍、玩家与地形源替身，按公开入口激活、供料、施放、加热、重启、拆卸与采掘。微格相邻铜热源实测 1366.56 K 绿、1531.64 K 琥珀、冷却至 807.04 K 红，整数账闭合。宏格测温、同格四面拆除、24 种旋转独立验证。命令、手写黄金与导出蓝图见 `.demo/observe/hello69-thermocouple/`。客户端与实机验收另计。

### 复审一验证范围

WSL 下以真实 IR 解码、报价和持久化加载验证挂点白名单、温区端点、缺样与非法端口。用独立的 World 回调输入区分同宿主各面外侧微格和共享 HP 行，验证事件温度及旧结构分裂。文件世界经正常发布与放置入口，已有四盏灯时让第 3 个新挂点超出每人六结构的配额，检查整单扣费、库存、实例和结构回滚。测试命令与前后结果存于 `.demo/observe/hello69-thermocouple/review1/`。

- 以 `Magic.Program` 的 IR v2 端口槽解析和 `Catalog` 的数值域、算子与枚举为准。恢复结构时按同一目录检查信号、阈值及主备响应，拒绝编号与名称不符、越界或无法精确编码的调节值。挂点准入统一在 `CouplingProgram.authored_indicator/4`，World 继续负责实际报价、配额与整笔提交。
- 依据 `World.Canonical.target_at/2` 和 `Damage.key/1` 的坐标与身份约定，先确定外侧采样微格再查同拍缓存，普通结构同样用 g=1 细格温度。落地、人物命中和结构受击与热拍共用测点和 dK 量化。无温度样本时沿用压力缺样规则，保留原边沿。
- 旧版可分裂父体的碎片强制清空宿主与面边长，面号归零，冷恢复继续保持自由体身份。v8 热板按原有接触宿主结算，不携带 v9 面灯字段。面灯线坐标保持权威面心，5 mm 偏移只在客户端呈现时应用。

### 复审二验证范围

VXPD v9 是 Hello 69 新引入的格式，尚未发布到任何线上世界，无历史违规 v9 蓝图存量。`Prefab.Catalog` 遇违规 v9 定义显式拒绝启动符合预期。

在持久化加载边界以合法挂灯快照的单项变异验证主备响应、结构能力标签和吞吐约束；在 World 纯回调构造同序号的父体与兄弟，核对分裂后兄弟身份、碎片新编号、记录与整数储能。WSL 验证命令与改前、改后证据见 `.demo/observe/hello69-thermocouple/review2/`。

- `CouplingProgram` 统一检查发布时与冷恢复时的调光响应和峰值功率。恢复非零面号时，`World.Structures` 核对面灯物理体，按恢复后的结构能力拒绝额外耦合。普通结构和挂灯均按现行目录的 `provider_tags` 复核每条信号及主备旋钮，关闭能力的开关不等于移除能力。
- 分裂的毫焦份额归 `Magic.Structure` 计算。只有 `World.Structures` 能确定现存兄弟身份，因此按原配额遍历同时取父体和同序号活跃结构的最大下标，从下一号开始分配可用的 u32 编号。未获准的份额按已有超配额路径散解，禁止覆盖父体终态或兄弟记录。

---

## 5. Layer 3 实机联调与视觉验收记录（2026-12-15）

- **跨仓 `xhigh` 终审结论**：**`PASS`**（服务端根编译零警告、体素回归 `414/414`、合同 `367/367`、G0 冻结样本 `31/31` 无改动、Gate `8/8` + 真实 QUIC `2/2`、WorldServer `5/5`；客户端 Win64 Development 构建成功、NullRHI `146/146`、D3D12 `-game` `1/1`）。
- **实机联调环境**：隔离 WSL 服务端（`proto=69`，新目录 `c93b455e88d5006496a49fb21f7da1c0b8ed8006e17a4b348d819bdf3280954b.json`，临时库 `hello69_thermocouple_live`，端口 `28330/28333`）+ Windows UE 5.8 `-game`（1280×720 D3D12），实拍产物位于 `.demo/observe/2026-12-15-hello69-thermocouple-live/`：
  1. `01_no_hud_arc_plaza.png`：准星直指青岚广场冒险者委托板冷态大理石（右下卡显示“大理石 · 凉”），角色头顶**彻底无非正交热半弧**。
  2. `02_thermocouple_cold_red.png`：在线发布并放置 VXPD v9 铜探针（`24`）+ 热电石（`43`）热电偶，客户端在线蓝图列表成功接纳 v9（`D3 prefab_list count=1`），低温态收到 `structure.indicator id=[17,0] mount_face=5 glow_color=3874 (0xF22) glow_w=10.0`，铜块正面面片清晰亮**红灯**，贴面平整无悬空、无 Z-fighting。
  3. `03_thermocouple_smelt_green.png`：向铜探针注入真实 `World.Thermal` 有限热源进入炼铜温区（`1358..1500 K`），铜块呈现真实高温橙红黑体发光，同时收到 `structure.indicator id=[17,0] glow_color=740 (0x2E4)`，同一贴面指示面片自动切换为清晰**绿灯**。
  4. `04_thermocouple_overheat_amber.png`：继续注入超温脉冲超过 `1500 K`，铜块白炽发光，同时收到 `structure.indicator id=[17,0] glow_color=4001 (0xFA1)`，同一贴面指示面片自动切换为清晰**琥珀黄警示灯**。
- **环境清理**：实拍完毕后已停止临时服务端节点与 UE 进程、删除临时数据库 `hello69_thermocouple_live` 与 `/tmp/hello69_thermocouple_*`，端口 `28330/28333` 已释放。

### 玩家制作链路验收计划

以发布目录和服务端 `CouplingProgram.checked`、`Cost.placements` 为准。离线工坊只预检固定报价环境，余额、位置、安装和运行仍由 World 裁决。法术书保存原始 IR，草稿在每次编辑后维护面身份、固定分区与外露约束，发布使用现有编码器。无额外订阅或缓存生命周期。按 [CSS Color 4 三位色值](https://www.w3.org/TR/css-color-4/#hex-notation) 显示 #RGB，零值沿用暖光。裸数字保留十进制。

UE Automation 用新建工坊与独立草稿，经参数编辑、法术安装、移动、卸载与 Agent 操作验证规则、预算拒绝、读回和 v9 黄金字节。WSL 用现有文件世界的公开发布与放置测试核对权威端。离线测试不证明在线操作或画面。证据保存于 Voxim 的 `Saved/Tests/indicator-author/`。

### 玩家制作实施记录

- 颜色输入与温度显示遵循[工坊操作步骤](../../../../Voxim/Docs/Magic.md)。手边或表面生成的无质量发光球可同时用于活动件与固定件。只有零规则或单条出生计时调功率的球可装活动件。固定件按格尺度、局部 XYZ 和面号占位。按程序来源读取白名单内的完整发布目录，保留 v7、v8 原始字节，不另造精简目录。校验失败不写草稿。法术书按稳定编号复核，服务端仍按当前世界目录决定能否发布和安装。
- 依据 `Cost.geometry/1`、`placements/2`、`construction`、`runtime` 和 `staged_failure/3`。四份冻结目录的可挂载子集只有一种性质类，单元和精度非负，累计消耗单调。板取三轴半尺寸算体积和面积。每个读数 1 单元，其中环境温度增加 0.1 精度。每个调光或调色响应 0.5 单元，备用额外计 1。按照段内最近姿态计建构损耗，检查满额施法者 5000 kJ 和分辨 16。首拍算初始发光功率，吞吐覆盖主备调光峰值。此预检仅对应 293.15 K、3 m 的冻结挂点准入环境。
- 客户端日志 `spell.saved` 可查保存的 IR，`D3 indicator` 可查操作、格和面，`D3 publish_intent` 带 VXPD 版本与定义摘要。实际发布回执、世界放置与 `structure.indicator` 确认态仍走原路径。服务端无代码变动。

### 玩家制作验收记录（2026-12-15）

本机工作树基于 Voxim `6d7d15e9` 和服务端 `9b56b67f`，含同期未提交改动。Hello 69 与 v6 目录 `c93b455e…0954b` 不变。因涉及共享的挂点解析、定义编码、工作台和结构呈现，回归包含旧版黄金、预制件层级、放置和确认显示。

| 阶段 | 证据和结果 |
|---|---|
| 改前 | `red1` 选中 3、失败 3，`redUI` 选中 1、失败 1。红色显示为 3874，非法 4096 未拒绝，工坊无法写入两条调色规则，板形与温区 IR 安装失败，Agent 批次仅卸载成功。 |
| 增补反例 | `split` 选中 3、失败 1。相邻格分离后旧部件不连通，后续删除断言也受影响。改为按变换后的格键重建固定连通分区。 |
| 最终 Win64 | `green-build.log` 构建成功。测试摘要 `green` 与 `Saved/Logs/Automation_20261215_182958_b0.log` 选中 153、完成 153，失败、缺项、额外项、跳过和环境排除均为 0。 |
| WSL | `mix.log` 21 项通过。真实文件世界中同一灯在 1366.56 K 变绿、1531.64 K 变琥珀、807.04 K 变红。 |
| 工坊字节跨端 | `world.log` 记录仅供 1 微格时整格放置被拒。按整格 512 × 4096 供料后，`world-final.log` 1 项通过。工坊生成 325 B、摘要 `1d54b133b519bb69f7c4db0fa7254e518ac6b9a54baa61ecf7c0170af6fb1722`。World 发布读回逐字节一致。放置后结构 {4, 0} 和 {4, 1} 首拍面号为 4、6，颜色均为 3874。 |

测试输出位于 `D:/hemifuture/Voxim/Saved/Tests/indicator-author/`。首次构建因系统默认 Rust 1.100.1 与 M0 的 1.98.0 要求不符而中止，后续只在构建进程指定版本。PowerShell 复现命令如下。

```powershell
Set-Location D:/hemifuture/Voxim
$env:RUSTUP_TOOLCHAIN='1.98.0'
& 'C:/Program Files/Epic Games/UE_5.8/Engine/Build/BatchFiles/Build.bat' VoximEditor Win64 Development -Project=D:/hemifuture/Voxim/Voxim.uproject -NoUBA -WaitMutex -NoLiveCoding
python Docs/R5/tools/run_tests.py filter=Voxim.Magic.+Voxim.Mechanism.+Voxim.Prefab.+Voxim.Voxel.StructureIndicator.+Voxim.Demo.ConfirmedDisplay+Voxim.Weather.ConfirmedCondensation+Voxim.R7.Prefab.+Voxim.R7.Hierarchy.+Voxim.R7.B4.Prefab+Voxim.R7.Structure. out=Saved/Tests/indicator-author/recheck
Set-Location D:/hemifuture/ex_mmo_cluster
wsl.exe -e bash -lc 'export PATH=$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$PATH; cd apps/voxel_region && mix test --no-start test/prefab_v9_test.exs test/magic_coupling_program_test.exs test/world_thermal_mount_test.exs'
wsl.exe -e bash ../Voxim/Saved/Tests/indicator-author/world-final.sh
```

最后一条是本机验证产物，默认读上述最终 Automation 日志的 `indicator_vxpd`，复测新日志时替换脚本中 `UE_LOG` 文件名。测试在独占工坊和文件世界中使用真实 UMG 参数编辑、法术书本地写盘、草稿射线拾取及 H/V 操作处理器、Agent 操作、编解码与 World 发布放置入口。法术书同步使用回执帧，World 使用测试角色、地形源与手动时钟。本轮未实跑联网客户端的按键、云端保存和发布传输、双端同步或新画面。原有 `.vxdraft` 第 1 版仍拒绝保存机构，使用法术书和正式预制件发布保存成果。

本次改动仅在本记录和以下 Voxim 文件，服务端代码未改。

- `Docs/Magic.md`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabDefinition.h`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabDefinition.cpp`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabSpell.h`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabSpell.cpp`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabDraft.h`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabDraft.cpp`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabDraftOps.cpp`
- `Source/Voxim/Voxel/Prefab/VoxelMechanismAutoTrim.cpp`
- `Source/Voxim/VoxelRender/VoxelPrefabEditorInteraction.cpp`
- `Source/Voxim/VoxelRender/VoxelSpellEditor.cpp`
- `Source/VoximTestOnly/Tests/VoxelMagicTests.cpp`
- `Source/VoximTestOnly/Tests/VoxelMechanismWorldTests.cpp`
- `Source/VoximTestOnly/Tests/VoxelPrefabDraftTests.cpp`
- `Source/VoximTestOnly/Tests/VoxelPrefabDraftOpsTests.cpp`

### 玩家制作复审三测试计划

以 `Magic.Program.port_params`、`Magic.Catalog`、UE 5.8 的 `FScopeLock`、`USlider` 和会话结束回调为依据。断线时清空本会话待发布项，未派发不得留下序号。固定空坯按当前格分区，移装选择不得跨草稿版本复用。目录只缓存验真成功的只读结果。测试用独立副本注入目录读取失败，不改发布物。UE 真实控件、草稿与 Agent 负例覆盖非法引用、面、失效选中、分区和滑条，断线用未结回执夹具，Schema 以 Draft 2020-12 验证。取工坊保存的三规则源程序与导出定义，在独占 WSL 文件世界经正常发布、放置与有限相邻热源验证三色及温区。当前测试不代替联网按键链路。输出位于 Voxim `Saved/Tests/indicator-review/`。

### 玩家制作复审三结果（2026-12-15）

本轮范围为 Voxim `6d7d15e9`、ex_mmo_cluster `9b56b67f` 上的本机工作树，包含原有同期改动。Hello 69、目录 `c93b455e…0954b` 与 v9 编码均未变动。结果目录为 `D:/hemifuture/Voxim/Saved/Tests/indicator-review/`，Automation 原始日志在 `D:/hemifuture/Voxim/Saved/Logs/`。

| 风险 | 改前证据 | 修复与改后判定 |
|---|---|---|
| 断线发布 | `red-ui` 注入一笔未结请求，Disconnect 后仍未结清。该断言失败时停止，避免刻意崩溃编辑器。 | `PublishPrefabDraft` 在访问世界和发送前检查 Gate 及 InScene，无连接、无草稿、无效定义和发送失败均给出反馈、诊断和序号 0 的失败事件。断线与 EndPlay 先移出请求再逐项通知，服务端结果未知须查仓库。日志可查 `publish_unconfirmed client_seq=17` 和 `publish_not_sent reason=disconnected`，pending 清零。 |
| 非计时读数 | `red` 把 ProbeV9 偏移 200 从 FF 改到 00，原客户端接受。 | 按 `Magic.Catalog` 缺省 false 解读布尔 timer，在 cond.read 解码时对齐 `Magic.Program.port_params`。客户端拒绝，WSL 对玩家手锚 IR 等价位置用 diagnose_ir 得到 ref_disabled，authored_indicator 返回 invalid_program。 |
| 首装分区 | `red` 的空坯分离和九孤格反例均失败。 | 普通草稿和无挂点全固定坯首次安装均按当前格重建分区。两部件可编码，第九部件拒绝、不计编辑步。 |
| 卸灯范围和接口 | `red` 显式零面误卸。原 Schema 的有效安装、两种卸载、移装均被拒。 | clear_indicator 仅省略 face 时按格卸，显式值须 1–6。GET /prefab/state 与安装、移动、卸载写入说明和 Schema。真实操作测试、Schema 9 项判定及两项 MCP 桥接测试通过。 |
| 温区精度 | `red-ui` 原位滑条把两对阈值分别写为 1085 和 1227 °C。 | 初始建行与刷新共用 SyncSlider。仅温度读数阈值以整数 dK 驱动滑条，输入框为 °C。真实控件依次提交 1084.85、1084.75、1226.95、1226.85，原位回写后解码为 13580、13579、15001、15000 dK，三条规则的比较、颜色和中间双条件逐项匹配。 |
| 选中编号复用 | `red-ui` 撤销后 Shift 仍移动了旧选中项。 | 选面与移装共用草稿版本约束，撤销、重做或外部修改后必须重新选中。断言移装未改变版本。 |
| 首读失败 | `red` 在保留原首次读取语义的独立缓存实例中，补齐临时目录文件仍读不到。 | 每个冻结摘要独立持锁，读取、解码、摘要核对成功才缓存，后续只读。测试使用独占副本，不改发布目录。 |

**端到端字节与热拍。** `Automation_20261215_190421_b0.log` 中 `spell.saved` 为 85 B 手锚三规则程序。工作台用铜微格与热电石微格，在铜格 +Y、+Z 两面安装，生成 386 B VXPD，SHA-256 为 `097fe1135b6a59015f8ab51bd4887faad1a436ca6fecdd3161ce7b90ef44d1f0`。WSL `world.sh` 从日志提取原字节，经真实 Prefab 与 World 发布读回一致，使用有限供料放置，按出生交易 5 的两个结构核对面号 4、6、颜色增量与能量闭账。热源只作用于相邻铜格，使用与 `world_thermal_mount_test.exs` 相同的两段有限热源。首拍两灯均为红色 3874，第 6 拍宿主 1366.563 K 同时变为绿色 740，第 8 拍 1531.638 K 同时变为琥珀色 4001。见 `world.log`，1/1 通过。

**范围与限制。** UE Win64 Development 构建成功。`green2` 154/154、`cloud` 2/2，均无失败、缺项、意外项、跳过或环境排除。共享解码器影响旧术式、结构呈现和挂点，断线影响交互生命周期，因此保留原回归并加云端编解码和技能栏。首轮红例 5/5 失败，修正条件行跟随规范排序后单独复测 1/1 失败。首次修复构建中参数遮蔽控件成员报 C4458，已改名重编。初版跨端探针对外层错误期待过细，已按公开契约分层检查，原始失败见 `world-preflight.log`。

WSL `mix.log` 36 项通过，独占 PostgreSQL 的 `gate-db.log` 12 项通过并已停库。真实 QUIC 仅跑 1 个单连接用例，1 项通过、同文件另 101 项未选。并发 1、尝试 1、测试上限 45 秒，退出关闭监听及连接。Windows UDP 基线 103，结束 101，WSL 共 4 → 峰值 29 → 4，端口 39691 已释放，见 `udp-win.log`、`udp-wsl.log` 和 `quic.log`。该项使用 Auth/Scene 替身，仅证明握手和可靠体素流。Gate 法术书用真实数据库、控制帧与 World 校验替身。UE 工作台采用真实控件与拾取处理器、本地保存和法术书同步帧，文件世界使用手动时钟及角色、地形源替身。没有实跑同一联网 UE 客户端的真实按键、云端保存、发布和放置，也没有新画面或并发压测。

**复现命令。** 先在 Voxim 构建运行，跨端脚本参数改为本次 UE 主回归日志文件名。测试脚本为本机验证产物，保存在上述结果目录。QUIC 单项仅在端口空闲时运行，按 AGENTS.md 同步采集本机 UDP 基线与占用。

```powershell
Set-Location D:/hemifuture/Voxim
$env:RUSTUP_TOOLCHAIN='1.98.0'
& 'C:/Program Files/Epic Games/UE_5.8/Engine/Build/BatchFiles/Build.bat' VoximEditor Win64 Development -Project=D:/hemifuture/Voxim/Voxim.uproject -NoUBA -WaitMutex -NoLiveCoding
python Docs/R5/tools/run_tests.py filter=Voxim.Magic.+Voxim.Mechanism.+Voxim.Prefab.+Voxim.Voxel.StructureIndicator.+Voxim.Demo.ConfirmedDisplay+Voxim.Weather.ConfirmedCondensation+Voxim.R7.Prefab.+Voxim.R7.Hierarchy.+Voxim.R7.B4.Prefab+Voxim.R7.Structure. out=Saved/Tests/indicator-review/recheck
python Docs/R5/tools/run_tests.py filter=Voxim.Net.Hello50SpellBookCodec+Voxim.Interaction.CloudSkillBarOps out=Saved/Tests/indicator-review/recheck-cloud
python -B Saved/Tests/indicator-review/schema.py
Set-Location D:/hemifuture/ex_mmo_cluster
python -B -m unittest tools.voxim_author_mcp.test_voxim_author_mcp.Bridge.test_prefab tools.voxim_author_mcp.test_voxim_author_mcp.Bridge.test_prefab_batch_preflight -v
wsl.exe -e bash -lc 'export PATH=$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$PATH; cd apps/voxel_region && mix test --no-start test/prefab_v9_test.exs test/magic_coupling_program_test.exs test/magic_v3_ports_test.exs test/world_thermal_mount_test.exs'
wsl.exe -e bash ../Voxim/Saved/Tests/indicator-review/world.sh Automation_20261215_190421_b0.log
wsl.exe -e bash ../Voxim/Saved/Tests/indicator-review/gate-db.sh
wsl.exe -e bash ../Voxim/Saved/Tests/indicator-review/quic.sh
```

本轮修改包括本记录、`docs/30-reference/authoring/schemas/prefab-ops-v1.schema.json` 和以下 Voxim 文件，服务端运行时代码无改动。

- `Source/Voxim/VoxelRender/VoxelPrefabEditorInteraction.cpp`
- `Source/Voxim/VoxelRender/VoxelInteractionComponent.cpp`
- `Source/Voxim/VoxelRender/VoxelInteractionComponent.h`
- `Source/Voxim/VoxelRender/VoxelSpellEditor.cpp`
- `Source/Voxim/VoxelRender/VoxelSpellEditor.h`
- `Source/Voxim/Voxel/Magic/VoxelSpellProgramV2.cpp`
- `Source/Voxim/Voxel/Magic/VoxelSpellProgramV2.h`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabDraft.cpp`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabDraftOps.cpp`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabSpell.cpp`
- `Source/Voxim/Voxel/Prefab/VoxelPrefabSpell.h`
- `Source/VoximTestOnly/Tests/VoxelMechanismWorldTests.cpp`
- `Source/VoximTestOnly/Tests/VoxelPrefabDraftOpsTests.cpp`
- `Source/VoximTestOnly/Tests/VoxelPrefabDraftTests.cpp`
- `Docs/Prefab/Agent-API.md`
- `Docs/Magic.md`

### 玩家制作复审四测试计划

本轮以 UE 5.8 UMG 的文本提交与滑条回调、现有 `FVoxelM1Client::SendSpellBookAction` 和会话结束回调为准。工坊编辑中的原文由输入框持有，状态推送只更新派生信息。法术书请求号属于单个会话，未确认结果不得写入成功态。用独立 UMG 工坊、无网络的生产 M1 回放客户端和临时本地法术书，检查未提交的颜色、非计时起算提示、保存未派发、注入在途保存后的断线和重用请求号。现有工作台断线反例追加重复断线。按 UE Automation 结果和事件日志判定，不推断真实联网或画面。证据位于 Voxim `Saved/Tests/indicator-session/`。

### 玩家制作复审四结果（2026-12-15）

以 Voxim `6d7d15e9` 与 ex_mmo_cluster `9b56b67f` 的本机工作树为准，两仓含同期未提交改动。依据 `UVoxelSpellSlotRow::Committed/SliderChanged`、`FVoxelM1Client::SendSpellBookAction`、会话开始时的 `NextSpellBookRequest = 1` 及 `AVoxelWorldActor::DisconnectGate/OnEndSession` 的实际顺序处理输入与请求生命周期。目录、协议和服务端代码未变。

| 本轮反例 | 改前红 | 改后判定 |
|---|---|---|
| 报价或状态刷新 | 正在输入的 `#F2` 被覆盖成 `#F22` | 只刷新派生信息。真实输入行保留 `#F2`，提交 `#2e4` 显示 `#2E4`，拖到 3874 显示 `#F22`。 |
| 在途保存跨会话 | 断线时保存按钮仍禁用，重用编号 1 的回执修改旧草稿 | 会话结束清除编辑器的报价和待决编号，保存未确认时保留草稿、取消装配及返回动作，恢复保存按钮并记录 `spell.save_unconfirmed`。新 M1 客户端的同号回执不再绑定旧草稿。 |
| 发送失败 | 带无连接客户端的工坊误走本地写盘，清掉未保存状态 | 新建和更新共用 `RequestSaveSpell`。返回结果区分本地成功、已派发及失败，只有非零请求进入等待。无网络客户端绑定的离线工坊写盘成功后才提交本地变更。M1 未就绪返回零时，新建不落盘、更新不改已确认条目。 |
| 非计时信号 | 第二条规则的温度读数显示“可填 1” | 按同一目录的 `bTimer` 提示不支持前序引用，应填“无”。 |
| 主动断开与结束回调重复通知 | 第二次 Disconnect 清空发布未确认提示 | 每次绑定客户端时开启新的清理周期。重复断开保留第一次提示，只结清序号 17 一次。 |

复现目录为 `D:/hemifuture/Voxim/Saved/Tests/indicator-session/`。改前 `red` 选中 2 项、失败 2 项，原始日志 `Saved/Logs/Automation_20261215_192309_b0.log`。改后 `green` 首次完整回归 229/229。增强换客户端与更新失败的断言后，最终 Win64 Development 构建见 `final-build.log`，结果见 `final` 及 `Saved/Logs/Automation_20261215_192908_b0.log`。最终选中并完成 229 项，失败、缺项、意外项、跳过和环境排除均为 0。因清理入口共享，范围覆盖指示灯、法术工坊、法术书、预制件、交互、库存及玩法回归。

```powershell
Set-Location D:/hemifuture/Voxim
$env:RUSTUP_TOOLCHAIN='1.98.0'
& 'C:/Program Files/Epic Games/UE_5.8/Engine/Build/BatchFiles/Build.bat' VoximEditor Win64 Development -Project=D:/hemifuture/Voxim/Voxim.uproject -NoUBA -WaitMutex -NoLiveCoding
python Docs/R5/tools/run_tests.py filter=Voxim.Magic.SpellEditor.SessionBoundary+Voxim.Prefab.Gizmo.DragPresentation out=Saved/Tests/indicator-session/recheck-focus
python Docs/R5/tools/run_tests.py filter=Voxim.Magic.+Voxim.Mechanism.+Voxim.Prefab.+Voxim.Voxel.StructureIndicator.+Voxim.Demo.ConfirmedDisplay+Voxim.Weather.ConfirmedCondensation+Voxim.R7.Prefab.+Voxim.R7.Hierarchy.+Voxim.R7.B4.Prefab+Voxim.R7.Structure.+Voxim.Net.Hello50SpellBookCodec+Voxim.Interaction.+Voxim.Inventory.+Voxim.Gameplay.Inventory+Voxim.GameplayLoop.P1.+Voxim.Demo.InteractionCommands out=Saved/Tests/indicator-session/recheck
```

本轮验证使用正式 UMG 控件、`Refresh(false)`、离线回放的真实 M1 客户端及未结请求夹具。可直接验证未就绪时的零返回值和跨会话编号重用。未在真实联网会话强制制造中途传输失败，未重跑云端联调或画面验收。改动仅涉及本记录和以下 Voxim 文件。

- `Source/Voxim/VoxelRender/VoxelSpellEditor.cpp`
- `Source/Voxim/VoxelRender/VoxelSpellEditor.h`
- `Source/Voxim/VoxelRender/VoxelSpellInteraction.cpp`
- `Source/Voxim/VoxelRender/VoxelInteractionComponent.cpp`
- `Source/Voxim/VoxelRender/VoxelInteractionComponent.h`
- `Source/VoximTestOnly/Tests/VoxelMagicTests.cpp`
- `Source/VoximTestOnly/Tests/VoxelPrefabDraftTests.cpp`

### 玩家制作复审五测试计划

针对新建草稿失联恢复、迟到回执归属和本地文件替换，复用正式 UMG 工坊与法术库。在请求派发后的记录入口注入编号，断线并按角色重开，通过原暂存横幅恢复。暂存 A 后编辑同字节 B，再交付 A 回执，核对 B 身份和内容。Win64 用独占文件的硬链接观察旧内容并以禁止删除的句柄制造替换失败，检查原书和内存不变。依据 UE 5.8 `FileHelper.cpp`、`FileManagerGeneric.cpp` 与 `WindowsPlatformFile.cpp`，SaveArrayToFile 显式检查写入和关闭，通用 Move 覆盖前删除旧目标，不能用作原子替换。结果存放于 Voxim `Saved/Tests/indicator-drafts/`。测试不覆盖真实联网、进程重启恢复或断电持久性。

### 玩家制作复审五结果（2026-12-15）

工作树基于 Voxim `6d7d15e9` 和 ex_mmo_cluster `9b56b67f`，保留两仓原有未提交改动。未改服务端、协议、目录与界面资产。测试目录为 `D:/hemifuture/Voxim/Saved/Tests/indicator-drafts/`，Automation 原始日志在 `Saved/Logs/`。

| 风险 | 改前反例 | 处理与判定 |
|---|---|---|
| 新稿未确认时断线 | 原角色重开没有恢复入口 | 工坊打开时记住当前法术书所属角色，避免依赖断线时已清空的连接或角色字段。断线时将当前未确认新稿的最新编辑送到既有暂存横幅。每个角色在同一编辑器生命周期内保留一份，换角色后不展示其他角色的稿，返回原角色可恢复名称、程序和新建状态并继续编辑。 |
| A 回执迟到 | 暂存新建 A 后编辑同名、同字节的 B，A 的成功回执覆盖 B 的身份且跳回技能库。提交后只改名也会被误清稿。 | 新建与载入各取得独立草稿标识，暂存恢复继承原标识。提交时冻结标识、编辑目标、输入名和程序。只有当前工坊仍匹配提交版时才绑定回执编号、清除编辑标志或按请求返回。B 保留编号 77，A 的 88 不会串入。修改名称后的版本保留为草稿。 |
| 本地写盘 | 对独占旧书创建硬链接，直接覆盖后旧链接内容也被改写 | 本地保存和迁移共用同目录临时写入。UE 关闭文件并检查错误后用 [Windows MoveFileExW](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-movefileexw) 的 MOVEFILE_REPLACE_EXISTING 或 [POSIX rename](https://pubs.opengroup.org/onlinepubs/9799919799/functions/rename.html) 替换。失败记录 `spell.book_write_failed` 的阶段、路径和系统错误码，清理临时文件，不提交新内存状态。Win64 验证成功替换仍可读旧链接原文，锁住目标时原书和内存不变且没有遗留临时文件。 |

`red-build.log` 构建成功。`red` 与 `Automation_20261215_194023_b0.log` 选中 3 项，2 项失败，原有 SessionBoundary 通过。SaveIdentity 同时复现两项 P1，AtomicBook 复现 P2。`green-build.log` 显示 Win64 Development 构建成功。`green` 与 `Automation_20261215_194349_b0.log` 选中并完成 231 项，逐名核对上一轮 229 项均通过，新增 SaveIdentity 和 AtomicBook 通过。失败、缺项、意外项、跳过及环境排除均为 0。锁定目标的反例记录 `stage=replace error=5`，临时文件与测试法术书均已清理。因保存涉及角色切换、技能库、历史转写及预制件法术导入，沿用上轮完整范围，加两项新反例。

```powershell
Set-Location D:/hemifuture/Voxim
$env:RUSTUP_TOOLCHAIN='1.98.0'
& 'C:/Program Files/Epic Games/UE_5.8/Engine/Build/BatchFiles/Build.bat' VoximEditor Win64 Development -Project=D:/hemifuture/Voxim/Voxim.uproject -NoUBA -WaitMutex -NoLiveCoding
python Docs/R5/tools/run_tests.py filter=Voxim.Magic.SpellEditor.SessionBoundary+Voxim.Magic.SpellEditor.SaveIdentity+Voxim.Magic.SpellEditor.AtomicBook out=Saved/Tests/indicator-drafts/recheck-focus
python Docs/R5/tools/run_tests.py filter=Voxim.Magic.+Voxim.Mechanism.+Voxim.Prefab.+Voxim.Voxel.StructureIndicator.+Voxim.Demo.ConfirmedDisplay+Voxim.Weather.ConfirmedCondensation+Voxim.R7.Prefab.+Voxim.R7.Hierarchy.+Voxim.R7.B4.Prefab+Voxim.R7.Structure.+Voxim.Net.Hello50SpellBookCodec+Voxim.Interaction.+Voxim.Inventory.+Voxim.Gameplay.Inventory+Voxim.GameplayLoop.P1.+Voxim.Demo.InteractionCommands out=Saved/Tests/indicator-drafts/recheck
```

本轮使用真实 UMG 控件与正式的派发后记录、断线、重开、暂存和回执处理入口，角色号与请求号由离线夹具提供。未实跑真实联网掉线或跨进程草稿恢复，未在非 Windows 平台执行文件替换，未测试断电。未确认表示服务端可能已提交，重连后应先核对法术书。

本轮仅修改本记录和下列 Voxim 文件。

- `Source/Voxim/VoxelRender/VoxelSpellEditor.cpp`
- `Source/Voxim/VoxelRender/VoxelSpellEditor.h`
- `Source/Voxim/VoxelRender/VoxelSpellInteraction.cpp`
- `Source/Voxim/VoxelRender/VoxelInteractionComponent.h`
- `Source/VoximTestOnly/Tests/VoxelMagicTests.cpp`

### 玩家制作复审六测试计划

UE 5.8 `Containers/UnrealString.h.inl` 的字符串相等运算默认使用 IgnoreCase。工坊按原始大小写区分编辑版本。依据 `CharacterSpells` 创建时的重名拒绝规则，成功回执要同时检查同角色的暂存版本。复用 SaveIdentity 的正式控件与派发后回执夹具，验证仅改变大小写、暂存后收到成功回执以及修改后暂存。完整回归沿用复审五的运行器范围，结果位于 Voxim `Saved/Tests/indicator-receipts/`，不启动网络服务。

### 玩家制作复审六结果（2026-12-15）

Voxim `6d7d15e9` 和 ex_mmo_cluster `9b56b67f` 本机工作树。本轮只改 Voxim 的 `Source/Voxim/VoxelRender/VoxelSpellEditor.cpp`、`Source/VoximTestOnly/Tests/VoxelMagicTests.cpp` 和本记录。未改服务端、目录、协议或资产。

- 当前稿和暂存稿共用 `MatchesSave`，逐项比较草稿标识、目标法术编号、大小写敏感名称与完整 IR。当前目录中 IR 结构的相等运算逐字段比较所有符号、参数及有序规则。技能库缓存的变更检测和回执清理也显式使用 `ESearchCase::CaseSensitive`，与服务端 `CharacterSpells.name_taken?` 按角色及原名判断一致。
- 仅成功回执检查当前会话角色的暂存槽，匹配提交版本才移除。技能库在原有刷新路径更新横幅。未改动的 A 不再恢复为编号 0 的新稿，改名、改程序或另一份同名同程序的新稿均保留。会话结束仍按复审四、五的规则失效请求并保留未确认稿。

证据目录为 `D:/hemifuture/Voxim/Saved/Tests/indicator-receipts/`，原始日志位于 `Saved/Logs/`。改前 `red` 与 `Automation_20261215_195137_b0.log` 中 SaveIdentity 失败，复现 Lamp → lamp 误清当前稿、同版暂存未结清、大小写变化未进入缓存及旧名称回执后缓存不符。改后 `green-build.log` 记录 Win64 Development 构建成功。首次 `green` 选中并完成 230 项，逐名对照发现过滤条件遗漏 Voxim.Gameplay.Inventory，已在同一构建上重新跑完整清单。`final` 和 `Automation_20261215_195426_b0.log` 记录 231 项全部通过，与复审五的 231 项逐名一致，失败、跳过、缺项、意外项及环境排除均为 0。

```powershell
Set-Location D:/hemifuture/Voxim
$env:RUSTUP_TOOLCHAIN='1.98.0'
& 'C:/Program Files/Epic Games/UE_5.8/Engine/Build/BatchFiles/Build.bat' VoximEditor Win64 Development -Project=D:/hemifuture/Voxim/Voxim.uproject -NoUBA -WaitMutex -NoLiveCoding
python Docs/R5/tools/run_tests.py filter=Voxim.Magic.SpellEditor.SaveIdentity out=Saved/Tests/indicator-receipts/recheck-focus
python Docs/R5/tools/run_tests.py filter=Voxim.Magic.+Voxim.Mechanism.+Voxim.Prefab.+Voxim.Voxel.StructureIndicator.+Voxim.Demo.ConfirmedDisplay+Voxim.Weather.ConfirmedCondensation+Voxim.R7.Prefab.+Voxim.R7.Hierarchy.+Voxim.R7.B4.Prefab+Voxim.R7.Structure.+Voxim.Net.Hello50SpellBookCodec+Voxim.Interaction.+Voxim.Inventory.+Voxim.Gameplay.Inventory+Voxim.GameplayLoop.P1.+Voxim.Demo.InteractionCommands out=Saved/Tests/indicator-receipts/recheck
```

回归使用真实 UMG 工坊和暂存入口，派发编号与回执由离线夹具提供，未发起在线云端保存或验证真实网络延迟。

### 玩家制作链路合入复验（2026-12-16）

以服务端 `35bd7b55` 为基线，保留 Hello 69 服务目录和委托板控制帧 56..61。指示灯的安装、按面或按格卸载和移动共用 `prefab-ops-v1.schema.json`。Draft 2020-12 元模式校验及八个正反例通过。按复审记录中的 unittest 命令运行 `Bridge.test_prefab` 和 `Bridge.test_prefab_batch_preflight`，两项均通过，覆盖 HTTP 请求和发包前校验。

在 WSL 的 `apps/voxel_region` 运行 `mix test --no-start test/momentum_slice3b_test.exs`，原接触与速率耦合样本缺失 `glow_color`，在结构编码处失败。为未调色、未贴面的样本补齐 `glow_color: 0` 和 `mount_face: 0` 后 11 项通过。运行时和冻结样本未改动。
