# `VoxelRegion.CityPlan` — 城市总规单点确定性编译器与出口 A 作者落地

> 设计真相源：[`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md`](../../../../docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md)（v3 共识版）。

## 职责边界

- `VoxelRegion.CityPlan.Compiler`：纯确定性编译器（零进程、零 IO），输入已校验的 `MmoContracts.CityPlan`、冻结有界 L0 场地切点（由 `World.parcel_export/2` 派生）与 `World.prefab_catalog/1` 定义闭包，复用 `VoxelRegion.Prefab` 既有几何展开与对齐规则，输出确定性 `edits`、`prefabs`、土方挖填账本与冲突诊断。
- `VoxelRegion.CityPlan.BulkFill`：纯确定性一次性批量填装辅助（P3）——按 `district.zone -> prefab_id` 显式映射为未绑定白模生成普通 `placements[]`，复用 `Prefab.macro_footprint/3` 与 `Prefab.footprint/3` 自动以最低点坐落白模底面，绝不覆盖既有手工选型、不引入运行时规则引擎。
- `VoxelRegion.CityPlan.Author`：出口 A（作者/创作者造城与维护安装）唯一编排入口：
  - 支持将活世界有界场址经 `World.parcel_export/2 → World.parcel_install/4` 复制到隔离作者 World，保证编译与执行同基面；
  - 在隔离作者 World 上经既有 `World.apply_edits/2` 与 `World.place_prefab/4` 落地；
  - 经 `World.parcel_export/2 → ParcelCodec ("VXPL") → World.parcel_install/4`（独立修订 `key`）打包安装回目标世界（另提供 `export_plan_to_vxpl_file/3` 输出 `.vxpl` 文件与耗时/包体积基线），并在实体安装完成后显式执行 `World.author_regions/2` 与 `World.beacon_install/3`。
- `VoxelRegion.CityPlan.Cli`：Linux 作者离线 CLI 入口（`validate` / `bulk-fill` / `compile` / `export-vxpl` / `export-override`），供运维脚本与 Voxim 沙盘统一调用同一编译内核，零双实现漂移。
- `VoxelRegion.CityPlan.Sandbox`：编辑器地块工作副本（WYSIWYG SSOT）。启动隔离的真实 `VoxelRegion.World`（含真实照明、电路、热、液体、结构等涌现系统并注册到 `VoxelRegion.WorldRegistry`），先复制活世界有界地块作为基准，后续每次规划变更通过增量 diff 刷入并返回 `dirty_regions`；支持 `refresh_from_live/1` 将活世界外部变更增量同步回沙盒（按内容指纹去重），支持 `publish_to_live/3` 通过既有 `VXPL` 一键发布回活世界。
- `VoxelRegion.CityPlan.Units`（P4 出口 B）：将 `Compiler` 输出确定性切分为角色可执行的最小原子施工单元（受单次作业上限约束的 `:edits` 块级整地/铺装单元与 1 栋 = 1 单元的 `:prefab` 落位单元），供 `WorldServer.CityProject` 冻结为批准修订表，并由 `VoxelRegion.World.CityConstruction` 在既有角色权限、射程、材料账本边界内结算且同笔写入 `material_supplies[{0, {:city_unit, {project_id, plan_rev, unit_id}}}]` 持久完工回执。

```mermaid
flowchart LR
  Plan["MmoContracts.CityPlan (v1)"] --> Compiler["CityPlan.Compiler (纯确定性)"]
  AuthorWorld["隔离作者 World 冻结切点"] -->|parcel_export + catalog| Compiler
  Compiler -->|"edits + prefabs"| Author["CityPlan.Author"]
  Author -->|"apply_edits / place_prefab"| AuthorWorld
  AuthorWorld -->|"parcel_export -> ParcelCodec (VXPL)"| VXPL[".vxparcel"]
  VXPL -->|"World.parcel_install/4 (独立 key)"| TargetWorld["目标 World"]
  Author -.->|"实体安装后显式挂接"| TargetWorld
  TargetWorld -->|"open / refresh (parcel_export)"| Sandbox["CityPlan.Sandbox (隔离真实 World + 涌现)"]
  Plan -->|"apply_plan 增量 diff"| Sandbox
  Sandbox -->|"regions?world_id=cityplan_sb_*"| Client["Voxim 规划器所见即所得视口"]
  Sandbox -->|"publish_to_live (VXPL)"| TargetWorld
```
