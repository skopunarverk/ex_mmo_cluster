# 初始系统探矿魔法（地脉透视 3D Z-穿透 Overlay）决策稿

> **状态**：实施中（2026-12-16）  
> **分类**：全局系统功能（玩法闭环 · 初始起步探矿魔法）  
> **上游真相源**：`AGENTS.md` §2 铁律 1/3/7/9/11、`docs/00-current-truth/design/server/voxim-runtime.md`、`../Voxim/Docs/Testing.md`

---

## 1. 目标与边界

将探矿从“背包里检测探矿锤 `prospect_radius_m` → 2D 小地图标点与屏幕贴边箭头”切换为**玩家直接施放系统内置初始探矿魔法（「地脉透视」），由服务端权威返回球内基础矿块实际坐标，客户端以穿透 Z 排序的最上层 3D Overlay 直接高亮地下矿块真实位置**。

- **刻意定位为初始起步系统内置魔法（无视涌现）**：
  - 零前置工具门槛（开局即可施放，不要求先锻造探矿锤）；
  - **仅显示初始常用的 4 种基础矿材**，给后续高阶自定义法术或涌现物探保留清晰成长空间：
    - `15` 煤矿石（CoalOre）
    - `16` 铜精矿（CopperOre）
    - `17` 铁矿石（IronOre）
    - `89` 贫铜矿（Low-grade Copper Ore）
  - 不显示金矿（`18`）或其他高阶/稀有材料。
- **一步到位「建新 → 切换 → 删旧」（铁律 9）**：
  - 替换 `48 ProspectResult` 为多格显像载荷（Hello `69 → 70`，不动 G0 31 份冻结样本）；
  - 删除旧探矿锤 `prospect_radius_m` 硬门槛、背包 `使用探矿` 菜单、小地图/大地图 `ProspectPins`、以及 `UVoximTargetHud` 探矿贴边箭头与 2D 矿标。

---

## 2. 线协议变更（Hello 69 → 70，SSOT：`apps/mmo_contracts`）

- `47 Session.ProspectAction`：保持 `{identity, request_id, origin_x, origin_y, origin_z}`（客户端仅作意图参数，服务端始终以权威脚点为准）。
- `48 Session.ProspectResult`：
  - `identity: :identity`
  - `request_id: :u64`
  - `ok: :u8`（`0 | 1`）
  - `reason: :utf8`（1..128 字节，遵循现有线文本规则，拒绝无效 UTF-8、U+FFFE 和 U+FFFF，成功 `"ok"`，拒绝如 `"prospect_cooldown"` / `"property_catalog_unavailable"`）
  - `world_seq: :u64`（扫描所在的 World 权威事务序号，成功含空扫描均取 `state.seq`，拒绝固定为 0）
  - `duration_ms: :u32`（`0..60_000`，默认 `10_000`；`ok == 0` 或 `cells == []` 时 `duration_ms == 0` 且 `radius_m == 0`；`ok == 1` 且 `cells != []` 时 `duration_ms in 1..60_000`、`radius_m in 1..64`！）
  - `radius_m: :u16`（`0..64`，默认 `14`）
  - `cells: {:array, :u16, [x: :i32, y: :i32, z: :i32, material_id: :u16]}`（上限 `128` 格，按距中心平方距离升序且无重复坐标）

---

## 3. 服务端契约（`VoxelRegion.World` + `GateServer`）

- **扫描闭包**：复用 `World.Closure` 按 `14 m` 半径装载三维 XYZ 缺失页（绝不把缺失页当空气）。
- **初始白名单（SSOT）**：`@starter_prospect_materials MapSet.new([15, 16, 17, 89])`（煤矿石、铜精矿、铁矿石、贫铜矿）。
- **冷却防刷**：每角色内存瞬态冷却 `5_000 ms`（基于 `System.monotonic_time(:millisecond)` 或可控时钟参数，不持久化），冷却中返回 `{:error, :prospect_cooldown}` → `ok: 0, reason: "prospect_cooldown"`。
- **单播隐私**：仅回复给施法者本人（走既有 `48 ProspectResult` 回复通道），不广播给其他玩家。

---

## 4. 客户端契约（`Voxim`）

1. **触发入口**：
   - 在 `properties.json` `tools` 新增系统内置法术工具（`tool_id: 25`, `id: "magic.ore_sense"`, `action: "magic.ore_sense"`, `display_name: "地脉透视"`, `interval_seconds: 5.0`），并加入 `TemporarySkillToolIds` / 默认技能栏（同时保留 `Voxel.Prospect` / `Voxel.OreSense` CLI 入口）。
   - `UVoxelInteractionComponent::CastSkill` 遇到 `action == "magic.ore_sense"` 直接提交 `ProspectAtPlayer()`（并进入 5s 技能冷却）。
2. **3D Z-穿透最上层 Overlay（`FVoxelOreRevealDisplay`）**：
   - 单个 `UInstancedStaticMeshComponent`（挂在 `AVoxelWorldActor` / 交互显示层），网格用引擎内置 `1m` 单位立方体并缩放至 **`0.96 m`**（保留 4 cm 格缝，防止相邻矿块糊成一片）。
   - 专用材质 `Content/Voxel/Magic/M_OreRevealOverlay.uasset`（通过 `Docs/VFX/author_ore_reveal_overlay.py` 作者化生成，挂入 `DA_VoxelGameplayConfig.uasset` 的 `OreRevealOverlayMaterial`）：
     - `BlendMode = BLEND_Translucent`、`ShadingModel = MSM_Unlit`、**`bDisableDepthTest = true`**；
     - 读取 `PerInstanceCustomData(0..3)` = `(R, G, B, Alpha)`，叠加菲涅尔棱边高亮（中心微透 + 边缘明亮）；
     - 矿种配色：`15` 煤（暖琥珀橙）、`16/89` 铜（青翠碧绿）、`17` 铁（冰钢银蓝）。
   - **动态生命周期**：
     - 收到 `48` 成功且 `Cells` 非空时，按距施法点距离做 `0.55 s` 径向扫波显影；
     - 持续 `DurationMs`，末 `1.5 s` 平滑淡出后自动清空；
     - 显像期间实时对照确认体素态：某格已被挖掉或变更材质时，该格实例立即移除；
     - 断线 / 切世界 / 再次施法覆盖旧显像。
3. **删旧清理**：
   - 清理旧背包 `物件` 页签的 `使用探矿` 菜单分支（保留 `装备/卸下` 与消耗品 `使用`）；
   - 清理小地图/大地图 `ProspectPins` 渲染与追踪条探矿分支、`UVoximTargetHud` 探矿贴边箭头与 2D 矿标。

---

## 5. 验证矩阵

- **服务端（WSL Elixir）**：
  - `mmo_contracts`：Hello 70 编解码往返、黄金字节样本、合法/非法边界（超 128 格、失败非零时长、0 格非零时长、重复坐标、零半径拒绝）。
  - `voxel_region`：零工具可施放、只返回 `[15, 16, 17, 89]`（过滤金矿 `18` 与围岩 `11`）、14 m 球域与按距排序上限 128 格、冷却拒绝与冷却后恢复、缺失页闭包装载。
  - `gate_server`：47 → 48 端到端路由与单播。
- **客户端（Windows UE 5.8）**：
  - `Voxim.GameplayLoop` / `Voxim.M1.Codec`：Hello 70 双端金样逐字节一致、48 帧解码与边界拒绝；
  - 技能栏触发 `magic.ore_sense` → 发送 47、冷却计数、收到 48 后构建 3D Overlay 实例与配色/扫波/淡出/挖掉即灭/断线清理；
  - 确认旧小地图/贴边探矿指引与背包探矿按钮已干净移除；
  - **实机录屏**：地下埋设煤矿 + 铜精矿 + 铁矿 + 金矿（对照组），施放「地脉透视」实拍穿透地表 3D 高亮（且金矿不显示），再挖掉其中一块验证挖掉即灭。

## 6. 服务端实现与取证

- 依据 Elixir 1.20.5 官方源码 [System.monotonic_time/1](https://hexdocs.pm/elixir/1.20.5/System.html#monotonic_time/1)（起点未指定），World 以同一 VM 内单调毫秒比较每角色期限，首次无期限，读失败不计冷却。重启不恢复。
- 依据 [Enum.sort/1](https://hexdocs.pm/elixir/1.20.5/Enum.html#sort/1) 与 [Kernel 元组比较规则](https://hexdocs.pm/elixir/1.20.5/Kernel.html#module-structural-comparison)，按等长元组「距离平方、XYZ、材质」排序再截断。每格只读一次，读取错误原样返回，避免把缺页解释为空。
- WSL 在各 app 目录执行测试。mmo_contracts 用 mix test 核验双方既定字节和拒绝路径。voxel_region 用 mix test --no-start test/world_items_and_licenses_test.exs test/access_test.exs test/closure_entries_test.exs 检查独立文件世界、授权、装页和 PG 恢复，冷却用独立回调时钟。gate_server 用 mix test --no-start test/gate_server/session/gameplay_loop_dispatch_test.exs 检查真实 World 与当前连接可靠回执，另以真实 QUIC 和鉴权、Scene 替身验证 Hello 69 拒绝及 Hello 70 入场。未覆盖 UE。日志保存于 WSL 的 ~/ore70-a663254393c0。

### 服务端验收记录

- 首轮（82 B 金样已由下文 90 B 金样取代）在 `c5dd7480` 工作树上通过三个应用的零警告强制编译，协议 378 项、World 33 项、Gate 派发 7 项、QUIC 2 项通过。完整命令、金样和日志位于本机 `.demo/observe/ore70-a663254393c0/report.md` 及同目录。
- 青岚原有 6 件物品与当前 17 件默认目录不符，按既有脚本从冻结源重建。工具 25 和动作标签由同一发布定义生成。通用工具射程明确排除地脉透视，防止放置或附件操作借用扫描半径。预制体和清单未变化。整包 SHA-256 为 `1de2049e82e196b350cb5647bf92232efeaba99152502011ccae46910003cf74`。

### H2、M1 整改

- 48 在同一次 World 扫描回调内取序号，Gate 原样单播。初始世界的序号可以是 0，命中与否由 cells 表示，成功与否以 ok 为准。
- 按 [Elixir 位串语义](https://hexdocs.pm/elixir/1.20.5/Kernel.SpecialForms.html#%3C%3C%3E%3E/1) 和本机 Elixir 1.20.5 验证，超宽整数直接写入将截断高位。沿用 Session.Wire 的 u64 守卫、Consumables.valid_text?/1 的客户端字符规则，48 编解码共用 accept_m1 校验业务域及其余位宽。其余帧保持原有行为。
- 用 90 B 手算样本验证字段顺序，合法帧按偏移改写构造非法输入，独立验证编码拒绝非法结构。World 空扫描和 Gate 命中均对照 World.seq/1，拒绝回执核对零序号。
- 整改后在 WSL 重编三个应用，零警告。协议 379 项、World 33 项、Gate 派发 7 项均通过，青岚包摘要不变。本轮未重跑真实 QUIC 和 UE。90 B 金样、命令和原始日志见本机 `.demo/observe/ore70-4fdf4daf731c/report.md` 及同目录。
