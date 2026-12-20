# 预制件多级 DAG 与 Fine64 跨尺度正交统一设计决策稿

- **状态**：已完成并经独立与对抗审查闭环（2026-12-20）
- **子系统**：`mmo_contracts`（`Voxel.Fine`）+ `voxel_region`（`Prefab` / `World.Prefabs` / `World.Fine` / `World.Parcel`）+ `Voxim`（`VoxelPrefabDefinition` / `VoxelPrefabDraft` / `VoxelResidentWorld` / `VoxelFinePresentation`）
- **线协议影响**：**保持 `Hello 72` 与 `VXPD v3/v4/v10/v11` 不变；`VXRF/15` 利用既有每实例 `inst_flags` 的条件位 `bit 1 (0x02)` 仅在 `parent_id != {0, 0}` 时附带 16B 父祖先与槽位（独立精细根线上字节 100% 零变更）**

---

## 1. 背景与目标

在完成从小物件（`< 1 m`）到 `22 × 23 × 30 m` 大型奇观的全尺度双人实机联测后，暴露出当前 Prefab 体系与 Fine64（`1/64 m`）之间的四处结构性割裂：

1. **跨尺度组合断层**：`VXPD v3/v4/v10` 组合 DAG 禁止在 `children` 中引用 `VXPD v11` 精细叶，导致 `2 m` 雕像、`3×4×3 m` 26 叶钟亭无法封装为单一复合蓝图，也无法挂入大型建筑/奇观组件树。
2. **官方 Fine64 目录违反唯一事实源（SSOT）**：新增官方 `v11` 资产需同时手改 Elixir `@official_ids`、`manifest.json`、离线烘焙 UE `SM_/DA_*.uasset` 并写入 `L_Qinglan.umap`，且 `World` 在 `/ingame/voxel/prefabs` 中过滤了官方 `v11` 定义。
3. **`Solid` Fine64 粗粒度宏格排他锁**：碰撞与目标寻址底层已是 `1/8 m` 槽位（`0..511`），但准入仍按整颗 `1 m³` 宏格互斥，导致实心精细小物件无法摆放在 `1/8 m` 微格桌面上，相邻拼装件也必须严格卡 `1 m` 整数宏格缝。
4. **在线复合 DAG 拍平微格上限过窄**：工作台草稿验证按整棵树拍平总微格 `<= 32,768` 卡死，限制了 `nodes <= 128` 多级构件实例化复用。

本切片在不改动线协议、不引入第二真值的前提下一次性消除上述四处割裂。

---

## 2. 正交架构决策与不变量

```mermaid
flowchart LR
  M["manifest.json (唯一系统目录 SSOT)"] --> S["Server Prefab.Catalog & Prefab.Fine"]
  S -->|"/ingame/voxel/prefabs (含系统 v11 与复合 v3)"| C["Client PrefabCatalog"]
  DAG["复合 DAG (v3/v4/v10)"] -->|children 可含 v11 叶| W["World 原子事务 {birth_seq, occ}"]
  W -->|VXR5 (Refined.ancestors 含 Fine 叶)| R["Client ResidentWorld (同宏格 1/8m 砖共处)"]
  R -->|有预烤 FineModel| N["(Chunk, Def) 真 Nanite ISM"]
  R -->|无预烤 .uasset| D["共享 64³ 动态精细网格缓存 (64MiB 子池治理)"]
```

### 2.1 决策 1：组合 DAG 接纳 `VXPD v11` 精细子节点
- **编译边界（`VoxelRegion.Prefab`）**：
  - 移除 `references/3` 对 `depth > 0` 的 `fine` 子节点拦截；`v11` 仍保持叶节点契约（自身 `children == []`，不含动态机构与动作绑定）。
  - `expand_definition/7` 将 `fine` 子节点一并编入 preorder `nodes`（携带 `fine` 摘要），`compiled_summary/1` 将 `fine` 子节点的 `1/8 m` 砖包络计入 `bounds`（支持根节点自身 `cells == []` 的纯 Fine 复合蓝图）。
  - 同一定义内部几何校验：`Solid` 精细子节点的 `1/8 m` 活砖不得与普通宏格、普通微格或其他 `Solid` 精细子节点重叠，且其所在宏格不得挂载附件；多个 `Decor` 精细子节点之间微格不得重叠。
- **世界事务边界（`World.Prefabs` / `World.Fine` / `World.Payloads`）**：
  - `place_aligned_tree` 在同一笔事务中为普通节点与 Fine 子节点分配连续 `{birth_seq, index}` 身份（保留 `parent_id` 与 `component_slot`），统一调用 `Fine.admit`、`Fine.put_indexed` 并合并 `fine_keys` 与 `fine_solid_cells`。
  - `clear_subtree`、`subtree_cells` 与 `prefab_payment` 统一覆盖子树内的 Fine 实例：放置按 `Fine.quantities/2` 扣料，移除/替换按 `Fine.live_quantities/3` 精确退料，非本人放置的子树含玩家态拆改时维持 `:forbidden` 校验；`Fine.replace/5` 继承原实例的 `parent_id` 与 `component_slot`。
  - **祖先存活自维护与地块闭环**：`Payloads.live_instance_ids/1`、区域导出 `Payloads.with_existing_details/2` 及 `WindowSnapshot` 均将存活 Fine 实例纳入 `Refined.ancestors/2` 输入；当多级纯 Fine 复合蓝图的最后一片 `Solid` 子叶被凿毁或中间子容器被 `0x7B` 拆除时，在删除死节点前自动触碰存活直接父节点，由 `dead_instances/1` 向上剪除整条空壳祖先链。`World.Parcel` 支持复合 Fine64 地块导出、VXPL 编解码与目标盒清理后 `Fine.admit` 重映射安装。
- **客户端预览、工作台、计价与选框**：
  - `FVoxelPrefabPlacement`、`FVoxelPrefabDraft` 与 `UVoxelPrefabDefinitionAsset::Publish` 统一区分阻挡微格（`OrdinaryMicro + SolidFineMicro`）与装饰微格（`DecorMicro`）、附件支撑（仅 `Macro + OrdinaryMicro` 且全邻格宏格不触碰 `SolidFineMicro`）及精确 `FineCounts` 账单；工作台允许直接插入官方 `v11` 子件，`[U] Explode` 对原子 `v11` 叶保持引用不静默丢弃。
  - `FVoxelResidentWorld::PrefabSubtreeFootprint` 纳入子树内全部驻留 Fine 子实例的活砖包络，支持 `[E] 父级 / [Z] 子级` 跨尺度选框并监听 `FineRevision` 刷新。

### 2.2 决策 2：单一目录事实源（SSOT）与客户端零离线烘焙直跑
- **服务端唯一清单派生**：`VoxelRegion.Prefab.Fine` 直接在编译期解析 `deploy/gameplay/qinglan/prefabs/manifest.json`，自动提取其中全部 `VXPD v11` 文件生成 `@official_ids` 与 `@source_digest`，并对清单及各 `.vxpd` 声明 `@external_resource` 自维护重编译一致性。
- **系统目录完整下发**：`World` `:published_prefab_metadata` 返回完整 `state.system_prefab_roots ++ state.published`（不再剔除官方 `v11`）；客户端 `DecodePublishedPrefabs` 接纳 `Publisher == 0` 的系统 `v11` 叶（仍严格拒绝 `Publisher != 0` 的非系统 `v11`），保证客户端 `PrefabCatalog` 始终拥有完整依赖闭包与原始 `FineBytes`。
- **客户端双轨完好态呈现（Shipping 安全，无 `#if WITH_EDITOR` 依赖）**：
  - 若关卡 `PrefabPalette` 已绑定预烤 Nanite `UStaticMesh`，继续走 `(3D chunk, 定义)` 共享 Nanite ISM 快路径（`candidate = "model"`）。
  - 若定义未绑定预烤 `UStaticMesh`（仅在 `manifest.json` 注册了 `.vxpd`），`FVoxelFinePresentation` 按 `DefinitionKey` 合并在途后台任务并构建一次完好 `1/64 m` 网格存入 `IntactMeshCache`（各实例零深拷贝共享 `TSharedPtr<const FFineDamagedMeshData>`，材质优先取全局配置资产 `UVoxelGameplayConfigAsset::FineSurfaceMaterial`），`candidate = "model"`；HTTP 晚于 QUIC 到达时仅按 `UnavailableProxyCount` 精确升级，`64 MiB` 子池驱逐后在余量恢复或观察者走近时自动重升格。

### 2.3 决策 3：`Solid` Fine64 下沉为 `1/8 m` 砖级排他
- `World.Fine` 派生索引将宏格单归属 `solid_owners[macro]` 替换为微格归属 `solid_micros[micro => id]`，`solid_by_cell[macro]` 合并同宏格内多实例的不重叠 `%{slot => {mat, id}}` 槽位，`solid_reserved?(state, macro)` 保持 `O(1)`（`Map.has_key?(idx.solid_by_cell, macro)`，供整宏格填块、花草支撑与热视线步进查询“该宏格内是否存在任一 Solid 精细砖”）。
- 准入规则统一为：`Solid` 精细活砖不得与整宏格实体、有限液体、附件所在宏格重叠，也不得与普通 `refined` 微格或其他 `Solid` 精细活砖在**同一 `1/8 m` `micro` 槽位**重叠；不相交的 `1/8 m` 槽位允许在同一 `1 m³` 宏格内合法共处。
- 消除双端全部“宏格有 `refined` 即跳过 `FineSolid`”的互斥分支：
  - 服务端：`Canonical.fetch_target_at`、`Canonical.damage_rows_in`、`Payloads.collision_reader`、`DamageDistribution`（爆炸与工具球）、`DebrisPruner.inspect_micro`、`Prefabs.place_aligned_tree`（普通微格写入只校验目标 `slot` 未被 `Fine.solid_at` 占用，普通整宏格写入仍校验 `!Fine.solid_reserved?`）。
  - 客户端：`FVoxelTile::MicroMaterialAt`、`FVoxelTile::MicroOwnerAt`、`CaptureChunkOccupancy`（`128³` 碰撞）、`SweepVoxelBoxTime`、`FVoxelDamageStore::Resolve` 与 `UVoxelInteractionComponent`（按命中 `Micro` 是否属于 `FineSolidOwners` 判定 `bLocalDamage`，防止同宏格内 `g=2` 小组件与 `g=1` 精细件串扰）。

### 2.4 决策 4：在线复合 DAG 实例化微格预算放宽
- 单节点直接微格数维持 `<= 32,768`（防单包膨胀），`runtime_summary` 复合树累计展开微格上限放宽至 `262,144`（匹配 `nodes <= 128` 多级复用），`Prefab.overlaps/2` 使用单遍扫描判重避免大树重复哈希表构建。

---

## 3. 测试矩阵（遵守 `../Voxim/Docs/Testing.md`）

| 层级 | 验证目标与最小反例（改前红 → 改后绿） | 入口文件 |
| :--- | :--- | :--- |
| 服务端 2.1/2.2 | ① 复合 DAG 引用 `Solid/Decor` `v11` 子节点编译、冲突拒绝、单笔放置/整树拆除/整树替换材料守恒、单子叶 `0x7C` 热替换保留 `parent_id/slot`、3 层纯 Fine 复合树 `tool_intent` 凿毁末叶及移除中间容器后自动退场、`VXR5` 导出祖先闭合、`Parcel` 导出+VXPL+覆盖安装；② 同 `1 m³` 宏格内「`1/8 m` 微格台面 + `Solid` 精细摆件」及「双 `Solid` 精细件」砖级共处、砖级碰撞合并、砖级重叠 `:occupied`、局部凿击互不误伤；③ 单节点 `> 32,768` 拒绝、复合展开 `> 32,768` 通过、`> 262,144` 拒绝。 | `apps/voxel_region/test/prefab_dag_fine_unification_test.exs` + `apps/mmo_contracts/test/mmo_contracts/fine_wire_test.exs` |
| 客户端 2.1/2.2 | ① `DecodePublishedPrefabs` 接纳系统 `v11` 及引用 `v11` 的复合 `v3` DAG，拒绝 `Publisher != 0` 的 `v11`；② 空 `PrefabPalette` + 迟到 HTTP 升级下零预烤 `v11` 动态 `1/64 m` 异步构网并可见，`64 MiB` 驱逐后余量恢复自动重升格；③ 同宏格 `Refined + FineSolid` 的 `MicroMaterialAt`、`128³` 碰撞、`Edge` 对角附件拦截、复合父级 `PrefabSubtreeFootprint` 选框及 `FVoxelPrefabDraft` 工作台插入/`Explode` 保护。 | `Source/VoximTestOnly/Tests/VoxelFinePresentationTests.cpp` |
| 双端实机 2.3 | 将双叶皇家狮鹫雕像与 26 叶星盘钟亭封装为单根复合 `.vxpd` 蓝图，并新增一件**零离线烤 `.uasset`** 的 `1/64 m` 桌面精细摆件（`fine64_guild_astrolabe_chalice.vxpd`）与 `1/8 m` 雕花橡木书案同处一颗 `1 m³` 宏格，实机联调截图核验。 | `.demo/observe/prefab-dag-fine-unification-20261219/` + `../Voxim/Captures/prefab-unification-20261219/` |
| 独立与对抗审查 | 两个 `Gemini Neon (XHigh)` 子代理独立代码/测试审查与红队对抗架构审查，修复全部发现并回归全绿。 | 会话审查闭环 |
