# `VoxelRegion.CityPlan` — 城市总规单点确定性编译器与出口 A 作者落地

> 设计真相源：[`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md`](../../../../docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md)（v3 共识版）。

## 职责边界

- `VoxelRegion.CityPlan.Compiler`：纯确定性编译器（零进程、零 IO），输入已校验的 `MmoContracts.CityPlan`、冻结有界 L0 场地切点（由 `World.parcel_export/2` 派生）与 `World.prefab_catalog/1` 定义闭包，复用 `VoxelRegion.Prefab` 既有几何展开与对齐规则，输出确定性 `edits`、`prefabs`、土方挖填账本与冲突诊断。
- `VoxelRegion.CityPlan.Author`：出口 A（作者/创作者造城与维护安装）唯一编排入口：
  - 支持将活世界有界场址经 `World.parcel_export/2 → World.parcel_install/4` 复制到隔离作者 World，保证编译与执行同基面；
  - 在隔离作者 World 上经既有 `World.apply_edits/2` 与 `World.place_prefab/4` 落地；
  - 经 `World.parcel_export/2 → ParcelCodec ("VXPL") → World.parcel_install/4`（独立修订 `key`）打包安装回目标世界，并在实体安装完成后显式执行 `World.author_regions/2` 与 `World.beacon_install/3`。
- `VoxelRegion.CityPlan.Cli`：Linux 作者离线 CLI 入口（供运维脚本与后续 Voxim 沙盘统一调用同一编译内核，零双实现漂移）。

```mermaid
flowchart LR
  Plan["MmoContracts.CityPlan (v1)"] --> Compiler["CityPlan.Compiler (纯确定性)"]
  AuthorWorld["隔离作者 World 冻结切点"] -->|parcel_export + catalog| Compiler
  Compiler -->|"edits + prefabs"| Author["CityPlan.Author"]
  Author -->|"apply_edits / place_prefab"| AuthorWorld
  AuthorWorld -->|"parcel_export -> ParcelCodec (VXPL)"| VXPL[".vxparcel"]
  VXPL -->|"World.parcel_install/4 (独立 key)"| TargetWorld["目标 World"]
  Author -.->|"实体安装后显式挂接"| TargetWorld
```
