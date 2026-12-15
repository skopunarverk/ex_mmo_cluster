---
status: active
subsystem: cross-cutting
created: 2026-12-10
updated: 2026-12-10
owner: ex_mmo_cluster + Voxim + sekai-cities-roads
doc_type: architecture-design
version: v3
---

# 城市级规划系统（City Planner）跨三仓架构设计稿（v3 · 评审共识版）

> **分类**：全局系统功能（跨 `sekai-cities-roads`、`ex_mmo_cluster`、`Voxim` 三仓的城市级规划契约、单点确定性编译器、Voxim 内置 3D 沙盘交互，以及出口 A / 出口 B 双路径）。
>
> **状态**：**v3 已达成架构评审共识（2026-12-10）；P0 切片与服务端单点编译器/出口 A 闭环（P2 服务端半部）均已实现并验证通过**（见 §10 进度日志）。下一步：Voxim 客户端 P1/P2 沙盘接入、P3 与 P4。
>
> **用户已拍板的 4 项顶层方向（2026-12-10）**：
> 1. **双出口先 A 后 B 都要做**：统一底层规划契约与编译语义，先交付**出口 A（作者/创作者造城与维护安装）**，再交付**出口 B（游戏内玩家/公会/NPC 协作建城）**。
> 2. **先做在 Voxim 内部，后期再考虑分离**：在 Voxim 内提供直连真实地形 LOD 的 3D 规划沙盘，同时严格隔离纯规划数据结构与 UE 呈现层。
> 3. **与 `sekai-cities-roads` 深度双向协同**：对接 `LocalCityPlan`（R14, v9）并建立定向回写闭环。
> 4. **严格正交边界**：城市层只表达参数化整地、路网与线性设施、功能区划与地块、白模占位与 Prefab 引用（含地基策略），绝不塞入逐格体素编辑。
>
> **关联真相源**：
> - 系统正交纲领：[`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
> - 共同测试设计规则：[`../../../../Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)
> - Prefab 编辑器规格：[`../../../../Voxim/Docs/Prefab/Editor-UX.md`](../../../../Voxim/Docs/Prefab/Editor-UX.md)
> - 路线 3 存储与 Sekai 接入：[`../voxel-authority/2026-12-08-sekai-hybrid-voxel-storage-design.md`](../voxel-authority/2026-12-08-sekai-hybrid-voxel-storage-design.md)
> - Galaxia 浮空岛设计：[`../floating-island/2026-12-07-galaxia-floating-island-design.md`](../floating-island/2026-12-07-galaxia-floating-island-design.md)
> - 组队与创世拓荒 NPC：[`2026-12-05-party-system-and-genesis-pioneers-design.md`](2026-12-05-party-system-and-genesis-pioneers-design.md)
> - Sekai M6 局部城图规格：[`../../../../sekai-cities-roads/docs/superpowers/specs/2026-12-05-m6-local-city-plan-design.md`](../../../../sekai-cities-roads/docs/superpowers/specs/2026-12-05-m6-local-city-plan-design.md)

---

## 1. 背景与现状边界

### 1.1 四级建造尺度中的缺口

- **L1 微观体素层（`0.125 m – 1 m`）**：世界内工具、附件、电路、热/液涌现（已有）。
- **L2 单体建筑层（`1 m – 828 m`）**：Prefab 编辑器（`WBP_PrefabEditor` / `VXPD`），单定义运行时上限由 [`VoxelRegion.Prefab.limits/0`](../../../apps/voxel_region/lib/voxel_region/prefab.ex#L4-L12) 规定（作者目录不受运行时上限限制）（已有）。
- **L3 城市与聚落规划层（`100 m – 5 km`）**：**当前缺失层**。
- **L4 宏观地理层（`16 km – 256 km`）**：`sekai-cities-roads`（`LocalCityPlan` R14）与 `SekaiAtlas` / `SekaiStore`（已有）。

### 1.2 现有造城脚本的真实经验与局限

仓库中已存在两套针对具体展示城的一次性 Python 生成脚本：
- `Voxim/Docs/Prefab/tools/ortutol_city/generate_ortutol.py`（自造 `VCTY` 45 B/条实例格式，安装脚本 `install_ortutol_qinglan.exs` 最终仍调用既有作者入口 `apply_edits` 与 `place_prefab`）；
- `Voxim/Docs/Prefab/tools/galaxia_capital/generate_galaxia_capital.py`（硬编码 `PLATEAU_Y = 20`、`ACROPOLIS_Y = 30`、`CITADEL_Y = 34` 与手性翻转 `sekai_to_galaxia`）。

它们证明了“多级台地 + 道路铺装 + 无冲突 Prefab 群落 + 服务端作者落地”的工程可行性，也暴露了缺口：缺乏统一的跨仓规划格式、可交互 3D 沙盘、以及面向线上玩法的权威施工通道。

---

## 2. 证据优先决策与外部依据（`AGENTS.md §2.2「证据优先决策」`）

| 决策项 | 本设计方案 | 权威依据 / 业界先例 | 与本项目约束的对应与取舍 |
| --- | --- | --- | --- |
| 城市骨架与拓扑来源 | 定向导入 `sekai-cities-roads` 的 `LocalCityPlan`（共享顶点街区 + 门/桥/路拓扑） | Parish & Müller (*SIGGRAPH 2001*); Vanegas et al. (*CGF 2012*); Watabou *TownGeneratorOS*; 本仓 `sekai-cities-roads` R1–R14 | 复用已验证的水文/坡度/文化因果与 M5 实名；只导入域内有效语义，不做无意义的制图冗余字段搬运。 |
| 声明式总规与单点编译 | `CityPlan` 纯 JSON 文档不存体素；**服务端/Linux 侧唯一确定性编译器**负责精确展开、校验与落地 | Pixar *OpenUSD* 非破坏性分层组合; Esri *CityEngine* 分层规划; `AGENTS.md §1`（服务端仅 Linux）与 `§2.2` DRY/SSOT | 彻底消除 C++ 与 Elixir 双实现漂移；Voxim 客户端只负责轻量交互草稿编辑与渲染服务端返回的编译结果/诊断。 |
| 坐标配准（含手性反射） | 显式正交 `2×2` 带符号置换基矩阵（每行每列恰一个 `±1`）+ 来源窗口与目标 Frame，导入时一次配准 | [`VoximMapMath.h`](../../../../Voxim/Source/Voxim/Map/VoximMapMath.h#L1-L2)（`+X` 东、`+Z` 南）与 `generate_galaxia_capital.py` 实测（南向翻转反射） | 单轴 `north_axis` 旋转无法表达手性反射，仅限行列式会混入剪切；带符号置换矩阵数学完备且仅 4 个整数，导入后全稿统一处于目标 Frame 避免二次变换。 |
| 在线施工权威收敛 | `CityProject` 持有已批准修订与编译单元；角色只提交施工键，服务端查规范操作与分期资格后由 `VoxelRegion.World` 单次结算并同笔落完工回执 | *Factorio* Blueprint Ghost; 本仓 `World` 幂等回执模式（`material_supplies` / `food_receipts`）与 `Access.ex` 主体边界 | 防止普通放置附键冒充完工；施工资格与完工事实各只留一个权威入口，零客户端自报完成，零租约替代提交事实，零二次全量扫描。 |

---

## 3. 总体架构与正交边界

### 3.1 跨三仓数据流

```mermaid
flowchart LR
  subgraph Sekai["sekai-cities-roads (宏观真值 T + M6 城图)"]
    M6["LocalCityPlan (R14, v9)"]
    Override["Sekai 局部聚落覆盖 (城门/路口/实名)"]
  end

  subgraph Voxim["Voxim 客户端 (内置 3D 规划沙盘)"]
    Draft["CityPlan v1 轻量 JSON 草稿 + 叠览"]
    PE["Prefab 编辑器 (只读参考笼 + 0x71 ack 回填)"]
    Ghost["出口 B: 近场分期虚影呈现"]
    Draft <-->|"双击精修 / 异步 ack 回填"| PE
  end

  subgraph Server["ex_mmo_cluster (Linux 唯一编译器与权威世界)"]
    Compiler["单点确定性编译器 (复用 World / Prefab 几何 owner)"]
    World["VoxelRegion.World (体素 / 实例 / 余额 / Protection 唯一真值)"]
    ParcelOut["出口 A: 隔离作者 World 冻结切点 -> 编译执行 -> VXPL -> World.parcel_install/4"]
    ProjectOut["出口 B: CityProject 持有已批准单元与分期资格 / 消费 World 完工回执"]
    Compiler -->|"出口 A (同隔离作者 World 基面)"| ParcelOut
    ParcelOut --> World
    Compiler -->|"出口 B (批准修订 + 编译单元)"| ProjectOut
    World -->|"同笔持久化完工回执"| ProjectOut
  end

  M6 -->|"一次配准导入 (GeoAnchor)"| Draft
  Draft -->|"局部覆盖回写 (逆变换, 单命令)"| Override
  Draft -->|"提交编译 / 预览 / 发布"| Compiler
  Compiler -->|"返回诊断 + 预览结果"| Draft
  World -->|"只读地形 / 保护区 / 作品库"| Draft
  ProjectOut -->|"窗口内未完成虚影"| Ghost
  Ghost -->|"玩家 / NPC 提交施工键 -> CityProject 查规范操作"| ProjectOut
  ProjectOut -->|"规范角色施工意图"| World
```

### 3.2 唯一事实源（SSOT）与内核边界

1. **体素、实例、材料余额与保护区**：唯一归属 `VoxelRegion.World`（货币账本归 `DataService.Economy`，Prefab 内容目录归 `VoxelRegion.Prefab`）。
2. **精确编译唯一 Owner**：归属服务端 Linux 侧（`apps/voxel_region`），直接复用既有 `VoxelRegion.Prefab` 与 `VoxelRegion.World` 的对齐、占用、支撑与边界规则；输入为**同一冻结基面**的有界 L0 场地切点（出口 A 即隔离作者 World 的冻结切点，出口 B 即权威 World 的当前切点，带 `seq`）与 Prefab 定义闭包。
   - **Voxim 端边界**：只维护轻量 `CityPlan` 草稿编辑状态、在真实 `FVoxelLodWorld` 上做 3D 几何叠览（多边形/样条/白模/坡度），以及展示服务端编译器返回的精确结果与诊断；**绝不在 C++ 复制第二套体素/冲突编译器**。
   - **可分离预留**：`CityPlan` 读写与交互状态封装在独立模块 `Source/Voxim/CityPlan/`，与 UE 视口组件解耦，后期可按需抽离。
3. **三维 XYZ 契约**：规划层的地块/区划可以是 2D XZ 地图数据，但所有编译输出、占用键与依赖范围严格遵守完整 3D XYZ 契约（`AGENTS.md §2 #11`）。

---

## 4. Sekai ↔ Voxim 双向协同契约

### 4.1 精确地理锚定（`GeoAnchor`）

彻底取代含混的 `north_axis` 与 `hex64`，用最小且数学完备的字段定义跨仓坐标配准与反变换：

```text
GeoAnchor {
  # 来源身份（严格区分 Sekai 256-bit 指纹与 Voxim 64-bit content_version）
  sekai_world_fingerprint_hex: string(64) | null,  # [u8; 32] 小写 hex
  sekai_settlement_id: uint32 | null,
  sekai_generator_version: uint32 | null,          # 当前为 9
  source_window_m: [width_m, height_m],            # Sekai 局部切平面窗口（左上原点，+x 东，+y 南）

  # 目标世界身份与运行期坐标 Frame（不硬编码 0/1 槽位）
  target_world_key: string,                        # 如 "qinglan_main" / "galaxia_island"
  target_frame: "world" | "island_local",          # 浮空岛使用局部静态坐标系，运行期由 IslandAnchor 映射
  voxim_content_version_hex: string(16),           # u64 小写 hex

  # 显式正交 2x2 带符号置换基矩阵（按目标轴行存储，每行每列恰一个 ±1，其余为 0；严禁剪切，允许手性反射 det = ±1）
  # 将局部中心偏移 (dx_e, dy_s) 映射到目标 Frame 宏格 XZ 偏移:
  #   wx = origin_macro[0] + basis[0][0]*dx_e + basis[0][1]*dy_s
  #   wz = origin_macro[2] + basis[1][0]*dx_e + basis[1][1]*dy_s
  origin_macro: [x, y, z],                         # 来源窗口中心在目标 Frame 内的宏格坐标
  basis_2x2: [[east_x, south_x], [east_z, south_z]],
  elevation_datum: "world_surface" | "fixed_y",    # 标高基准模式
  elevation_offset_m: int32                        # 标高偏移（整米）
}
```

- **导入一次配准、禁止二次变换**：从 Sekai 导入时按 `GeoAnchor` 将全部点、标高、朝向与多边形绕序（`det == -1` 翻转绕序与镜像朝向）**一次性变换到声明的 `target_frame`**；落盘在 `CityPlan` 中的所有点、标高、方向和 `anchor_micro` **全部已处于 `target_frame`**。`GeoAnchor` 仅保留作溯源与 `CityLocalOverride` 反变换回写之用；编译期不再二次应用 `GeoAnchor`，仅在栅格化边界对未量化参数做一次量化（浮空岛 `island_local` 与主世界视觉对齐继续走运行期既有 `IslandAnchor`）。

### 4.2 Sekai `LocalCityPlan` → `CityPlan` 定向导入（不搬运制图冗余）

直接从 [`city_plan.rs`](../../../../sekai-cities-roads/src/world/human/city_plan.rs) 定向导入工程有效语义，保留源 `LocalCityPlan` 引用而不复制其纯制图辅助数据（如 `grad_x/y`、`urban_dist_m`、`tensor_samples`）：

- **拓扑保留**：保留城门位于道路穿墙处的绑定关系、独立桥梁段与河道/桥头的衔接、以及 `CityDistrict` 的多 polygon 成员结构；
- **语义对齐**：
  - `boundary` → 城市名、文化原型、入境官道方位与 M5 实名；
  - `roads` / `bridges` / `wall_chains` / `gates` / `piers` → Layer C 显式拓扑路网与线性设施（道路附带显式体素宽度与铺装材质参数，由作者调整而非写死魔法宽度）；
  - `districts` / `landmarks` / `parks` / `farms` → Layer D 实名坊区、地标地块与绿地/农田；
  - `buildings` → Layer E 初始白模占位（`MassingBox`），后续由作者手选或替换具体 `VXPD`。

### 4.3 双向回写拆分：局部覆盖 vs 离线图集发布

遵循 `sekai-cities-roads` 单层真值 T 约束（M6 规格 §1.1）与 `SekaiAtlas` / `SekaiStore` / `PageStore` 的真实版本契约（修改 `.vxatlas` 会改变 `content_version` 并切换 PG 页命名空间；且 [`synth.rs`](../../../apps/voxel_region/native/voxim_sekai_synth/src/synth.rs#L369-L372) 中 `FLAG_FLATTEN` 仅衰减微起伏与植被，不改高程与水位通道）：

1. **轻量日常双向闭环（Sekai 局部聚落覆盖）**：
   - Voxim 导出轻量 `CityLocalOverride`（按 `sekai_world_fingerprint_hex + settlement_id + source_version` 定位），承载修改后的**城门位置、入境道路接点、城墙外廓与坊区/地标实名**，通过单条命令确认回写 Sekai 局部覆盖层，**不碰全球真值 T 与线上 `content_version`**。
2. **离线重导 `.vxatlas`（仅在刻意发布新世界版本时，独立于局部覆盖）**：
   - 仅当新建世界或计划换代 `content_version` 时，由显式离线图集发布流程（届时定位并统一可交付的 `export_vxatlas` 版本，不阻塞 P0 局部回写闭环）消费覆盖掩码，按需写入 `FLAG_FLATTEN` 或显式高程/水位修正，绝不在线上活世界静默漂移图集。
3. **线上玩家新建城邦（出口 B）**：
   - 完工后先作为世界大地图（`WBP_WorldMap`）的实名注记与地标呈现，不反向篡改离线 Sekai 全球图集。

---

## 5. 「城市总规（`CityPlan` v1）」极简五层模型

**首版格式铁律**：仅采用**单一普通版本化 JSON（`schema_version: 1`）**，不提前叠加自定义二进制封装；砍掉 `utility_trunks`、内置 A\* 自动寻路、独立 `StyleKit` 规则引擎与热风险预测叠层（全部待出现真实调用方后再按需正交外挂）。

1. **Header**：`schema_version: 1`、`plan_id`、`display_name`、`geo_anchor: GeoAnchor`、`bounds_macro_xyz`（有界 3D 盒）、`phases[]`（分期列表）。
2. **Layer A · 场地引用（运行期只读，不落盘地形）**：读取目标世界当前冻结的有界 L0（编译期）或驻留 LOD（沙盘叠览）地表高程、水体与已有 `Protection`。
3. **Layer B · 参数化土方（`earthworks[]`）**：有序列表，每条携带 `id`、`phase_id`：
   - `TerracePad`：`polygon_xz`、`target_y`、`surface_material`、`fill_material`、`edge_mode`（`retaining_wall` / `natural_slope(max_deg)` / `buttress`）；
   - `ChannelBasin`：`polyline_or_polygon_xz`、`width_m`、`bed_y`、`water_y`、`bank_material`。
4. **Layer C · 拓扑网络与线性设施（`networks`）**：
   - `nodes[]`：`{ id, pos_xz, y_override?, kind: junction | gate | bridgehead | plaza_entry }`（唯一拓扑连接点）；
   - `road_edges[]`：`{ id, from_node_id, to_node_id, control_points[], kind (含 major_arterial | citadel_approach | secondary_inner | secondary_suburb | bridge), width_m, paving_material, stair_slope_deg, bridge_prefab_id?, phase_id }`——**桥梁作为连接两个 `bridgehead` 节点的独立道路边**显式表达；
   - `linear_chains[]`：`{ id, kind: wall | quay | pier | props_line, points[], closed, segment_prefab_id, corner_prefab_id, tower_prefab_id?, spacing_m, gate_openings: [{ node_id, segment_index, width_m, gate_prefab_id? }], phase_id }`——**城门洞口直接引用 `nodes[].id`**，与穿墙道路共享同一 `gate` 节点，编译期零空间最近邻猜测。
5. **Layer D · 功能区划与地块（`districts[]` & `lots[]`）**：
   - `districts[]`：`id`、`name_zh`、`zone`（对齐 `CityBuildingZone`）、`polygons_xz[]`、`is_inner`；
   - `lots[]`：`id`、`district_id`、`footprint_xz`、`front_dir`、`max_height_m`、`phase_id`。
   - **与 `Protection` 正交解耦**：[`Protection`](../../../apps/voxel_region/lib/voxel_region/protection.ex#L3-L9) 是互斥全 Y 矩形且跨不同持有者会隔绝热/电/液体；因此**坊区与地块只表达规划语义，禁止自动把 `lease_plot` 投影为 `Protection` 或认领白名单**。需要行政保护区或信标时，在独立管理清单中显式声明，落地后走既有 `World.author_regions` 与 `World.beacon_install`。
6. **Layer E · 白模与建筑落位（`massings[]` & `placements[]`）**：
   - `massings[]`：`id`、`lot_id?`、`bounds_macro_xyz`、`orientation_4`、`label_zh`、`phase_id`；
   - `placements[]`：`id`、`lot_id?`、`prefab_id`（SHA-256）、**最终规范 `anchor_micro`**、`orientation_24`、`plinth_policy`（`none` / `auto_plinth(material, max_depth_m)` / `cut_to_anchor`）、`required: bool`、`phase_id`。
   - **批量辅助原则**：后续若提供按风格批量填地块的辅助按钮，只作为一次性编辑器命令生成普通的 `placements[]`，不引入运行时隐藏规则引擎，作者对每栋落位保留直接控制权。

---

## 6. 唯一确定性编译器与双出口落地

### 6.1 唯一确定性编译语义（Linux 服务端）

输入：已处于目标 Frame 的 `CityPlan` JSON + **同一基面**的有界 L0 冻结切点（含 `seq`）+ `Prefab` 定义闭包。

1. **校验与单次量化**：直接校验 `CityPlan` 在声明 `target_frame` 内的参数合法性、`nodes[].id` 拓扑引用完整性、`prefab_id` 存在性、宏格对齐与 3D 包围盒边界，仅在栅格化边界对未量化参数做一次量化（不再二次应用 `GeoAnchor`）。
2. **整地与线性设施展开**：按顺序求值 Layer B 土方与 Layer C 路基/铺装，生成目标地表与挡土墙；展开城墙/城门/桥/码头等线性模块为规范 `micro` 锚点与 `orientation_24`。
3. **单次真实几何裁决（含支承与净空）**：直接复用 `VoxelRegion.Prefab` 既有展开与占用规则计算实际 macro/micro/attachment 足迹，把每个落位的 `plinth_policy`（支承）与道路/门洞净空作为显式几何贡献统一裁决：
   - `required: true`（地标、城墙、城门、桥梁、手工落位）发生冲突 → **显式报错并定位冲突坐标与对象 ID 返回作者**，绝不静默丢弃；
   - `required: false`（可选散布树木/路灯等）发生冲突 → 允许跳过并记入诊断摘要。
4. **首版全量有界编译**：先对有界小场址做按需完整编译，**不提前承诺“全城毫秒级增量 region 重编”**；后续按真实耗时证据再基于 XYZ 读写依赖做增量优化。

### 6.2 出口 A：作者 / 创作者造城（先交付，严守现行 `VXPL` 契约）

对齐 [`ParcelCodec`](../../../apps/voxel_region/lib/voxel_region/parcel_codec.ex#L24-L49) 与 [`World.Parcel`](../../../apps/voxel_region/lib/voxel_region/world/parcel.ex#L90-L143) 的真实语义（`VXPL` 编码完整半开 XYZ 盒内全部格数据，`16³` 是压缩分砖粒度，实例等元数据以 ETF 随包携带；`World.parcel_install/4` 整体替换目标盒、拒绝保护区相交与跨盒实例树，并严格按 `key` 幂等返回旧回执）：

1. **首版正式落地链路（编译与执行共用同一隔离作者 World 基面）**：
   - 首版直接以**隔离作者 `VoxelRegion.World` 的冻结切点**作为编译与执行的唯一共同基面（若场址来自活世界，先用既有完整 `World.parcel_export/2 → World.parcel_install/4` 把该有界场址复制到隔离作者 World，再在作者 World 取样编译与执行，确保地形、净空与已有实例 100% 一致）；
   - 在该隔离作者 World 上经既有受控维护入口（`apply_edits` 写整地与铺装、`place_prefab` 落实例树）执行编译产物；
   - 导出分发或安装回目标世界时，对**可控尺寸的完整半开盒**经 `World.parcel_export/2 → ParcelCodec ("VXPL") → World.parcel_install/4` 整体替换安装；
   - **明确硬规则**：
     - 每次修订发布必须使用**独立安装 `key`**（避免命中旧回执）；
     - 明确标注**目标盒整体替换**语义，**安装顺序为“先装实体，再经 `World.author_regions` / `World.beacon_install` 显式挂管理保护区与信标”**；
     - 不默认把 `5 km × 5 km × 64 m`（16 亿格）整城塞进单个 `VXPL` 盒，也不按 64 m region 任意切开 Prefab 实例树；大型城邦先走可控小场址闭环，超大城按不切树的有界片区或直接受控维护入口分批安装。
2. **静态只读 `OverrideParcel` 后置边界**：
   - 现行 [`SekaiStore.read/3`](../../../apps/voxel_region/lib/voxel_region/sekai_store.ex#L153-L176) 尚未实现 `parcels/manifest.json` 静态叠加层；因此出口 A 首版**不承诺**静态基底覆盖，等 `SekaiStore`（source owner）补齐正式的 `L0 + col_bounds + 粗层` 组合契约后再接入。

### 6.3 出口 B：游戏内玩家 / 公会 / NPC 线上建城（后交付，极简首条闭环）

对齐 [`Access.ex`](../../../apps/voxel_region/lib/voxel_region/access.ex#L80-L105) 与 `0x7A` 现行边界（`apply_edits` / `place_prefab` 是作者/运维权限，普通角色建造必须经 `:character_intent` 与真实材料结算）：

1. **首版最小可施工单元（Minimal Buildable Unit）**：
   - 把线上可执行的城市施工明确收敛为角色可真实操作的原子单元：单栋已发布 Prefab 落位单元，以及受单次作业上限约束的块级整地/铺装单元；全部经**角色建造入口 + 真实库存扣料 + 既有权限（`Protection` 真实授权 holder）**结算。
2. **唯一施工资格与现实提交边界（防冒充完工、消除崩溃撕裂与二次扫描）**：
   - `WorldServer.CityProject` 持久化并唯一拥有**已批准的计划修订（`plan_rev`）、对应编译好的规范施工单元表（每个 `unit_id` 的精确操作内容与所属 `phase`）以及当前激活分期 `active_phase`**；
   - 角色（玩家或 NPC）只提交施工键 `{project_id, plan_rev, unit_id}`（不向普通任意放置附键，杜绝无关施工冒充完工）；
   - 服务端由 `CityProject` 按该施工键查出唯一的规范施工操作并核验分期资格，随后转入 **`VoxelRegion.World` 既有角色提交边界**按真实材料与权限一次性结算，并在**同一笔提交事务中持久化 `{project_id, plan_rev, unit_id}` 完工回执**（随日志与检查点落盘，可重放幂等）；
   - `CityProject` 的完成进度纯粹从 `World` 持久化完工回执派生；
   - **彻底删去**：客户端自报完工、普通放置附带未绑定施工键、用工单租约超时代替提交事实、以及项目层对世界做第二遍全量占用校验。
3. **首条可玩闭环收窄（反过度设计）**：
   - **P4 首版**：玩家经近场虚影一键对齐触发角色施工 + 现有 `NpcServer` 既有的 `Skills.Build` 消费同一施工单元清单与 World 持久回执；
   - **后续按需正交扩展**（不在 P4 首版硬塞）：工单租约、`WorldServer.Economy` 施工发包契约、以及 `Skills.HouseDesign` 自动填白模——待出现独立玩法需求时各自落在对应 owner 边界。

---

## 7. Voxim 内置 3D 沙盘交互与 Prefab 编辑器闭环

- **三视角**：自由鸟瞰（基于既有 `FVoxelLodWorld` 驻留地形）+ 正交顶视 + `1.7 m` 行人视廊检查。
- **四组精简工具**：整地（台地/水渠）、路网与城墙折线、坊区与地块、白模与 Prefab 手选落位（+ 分期标记）。
- **三组核心叠览**：坡度可建性（`> 20.5°` 标红）、Sekai 原始城图/坊名与既有 `Protection` 边界、服务端编译器返回的冲突/土方诊断。
- **Prefab 编辑器异步回填闭环**：
  - 双击白模或地块进入 `BP_PrefabWorkbench`，仅传入只读地块引用与展示参考笼（尺寸框、限高、临街朝向，不进草稿与 `VXPD`）；
  - 保持既有 `Enter → 0x71` 异步发布链路不变：客户端记住发送 `0x71` 时的 `(client_intent_seq, submitted_content_id, target_lot_or_massing_id)`，收到成功回执后自动把该地块白模替换为该 `content_id`（按实际包围盒与临街入口定位规范 `anchor_micro`），发布被拒则保留原白模；
  - 离线作者路径通过同一定义输出入口接入作者目录闭包。

---

## 8. 分阶段可运行切片与最小充分测试矩阵（遵循 `Voxim/Docs/Testing.md`）

| 切片 | 核心交付 | 涉及仓库 | 最小充分验证（改前红 / 改后绿） |
| --- | --- | --- | --- |
| **P0 · 契约、坐标配准与 Sekai 桥接** | 冻结 `CityPlan` v1 JSON Schema（含 `nodes[].id` 桥/门显式拓扑）与 `GeoAnchor`（带符号置换基、导入一次配准）；`sekai-cities-roads` 新增 `LocalCityPlan → CityPlan` 定向导出与 `CityLocalOverride` 单命令导入（不依赖离线 `export_vxatlas` 发布） | `sekai-cities-roads` + `ex_mmo_cluster` | ① **非对称带标高窗口手算测试**：验证东南点、`det = -1` 反射绕序、朝向角与宏格/微格精确值及反变换往返一致，剪切矩阵显式拒绝；② Seed 42 真实聚落定向导出通过校验，保留独立桥边与墙链 `gate_openings -> nodes[].id` 绑定；③ 修改城门/坊名走 `CityLocalOverride` 生效且不改动全球真值指纹。 |
| **P1 · Voxim 3D 沙盘只读叠览** | 客户端 `CityPlan` JSON 读写、鸟瞰/顶视/1.7 m 视廊相机、真实 `FVoxelLodWorld` 上叠加渲染道路/城墙/地块/白模/实名与坡度叠层 | `Voxim` | ① 无头单测覆盖 `target_frame` 展示投影与坡度读数手算反例；② Real-RHI 实跑：在真实世界地形上加载 P0 导出城图，检查俯视/视廊截图与零 `LogVoxim Error`。 |
| **P2 · 沙盘交互编辑 + 单点编译 + 出口 A 小场址闭环** | 沙盘四组编辑工具 + Prefab 编辑器参考笼与 `0x71` ack 回填；Linux 服务端单点编译器（以隔离作者 World 冻结切点为唯一基面，Voxim 离线调用同一 Linux 作者 CLI 入口）；隔离作者 World 执行 → `World.parcel_export/2` → `VXPL` → `World.parcel_install/4`（独立 key）+ 显式 `author_regions` / `beacon_install` | `Voxim` + `ex_mmo_cluster` | ① **编译器纯单测**：仅证明同输入确定性逐字节相等、`required` 冲突报错反例、`auto_plinth` 斜坡手算、门/桥节点连接与输入校验；② **World 安装集成测试**：覆盖活世界场址复制到作者 World、重复 key 幂等与独立修订 key 整盒替换；③ **可见性实证**：一条带门洞/斜桥的真实短场景直接比对 L0 与 L2/L3 `Reducer` 表面结果（不凭宽度假设）；④ 端到端小场址实跑：沙盘编一台地 + 道路 + 双击建房回填 → 经 Linux 作者 CLI 编译发布安装入隔离真实 World → CLI 核对回执、冷重启逐格与实例树匹配 + 步行视廊截图复核。 |
| **P3 · 批量填装辅助与退役临时脚本** | 一次性批量填装辅助命令（仅产出普通 `placements[]`）+ 用正式 `CityPlan` 出口 A 复现标杆城并退役一次性 `VCTY` 脚本；按实测性能基线再决定是否引入基于 XYZ 依赖的局部增量重编 | `Voxim` + `ex_mmo_cluster` | ① 标杆城完整编译零 3D 冲突断言与实测编译耗时基线；② 安装包体积与冷重启回归。 |
| **P4 · 出口 B 线上首条可玩闭环** | 定义角色可执行最小施工单元；`WorldServer.CityProject` 持有已批准修订与编译单元表；角色提交施工键 → 服务端查规范操作与分期资格 → `World` 结算并同笔持久化 `{project_id, plan_rev, unit_id}` 完工回执；客户端近场分期虚影 + 玩家与 `NpcServer` `Skills.Build` 共用同一施工入口 | `ex_mmo_cluster` + `Voxim` | ① 权威守恒测试：未批准单元/未解锁分期/冒充放置均拒绝、未扣料不得产出完工回执、断线/崩溃重放回执幂等不重复推进、他人占用格显式拒绝；② 真实双客户端 + 1 名 `Skills.Build` NPC 协同完成“小台地 + 1 段路 + 2 栋建筑”两期蓝图，核对库存守恒与冷重启恢复。 |

---

## 9. 明确不做（反过度设计红线）

- 不在城市层引入逐格体素画笔或任意角度非正交体素旋转。
- 不在客户端 C++ 复制第二套体素/冲突编译器。
- 不在首版引入自定义二进制 `CityPlan` 格式、`utility_trunks`、自动 A\* 寻路、运行时 `StyleKit` 规则引擎或热风险预测叠层。
- 不把规划地块自动投影为隔绝热/电/液的 `Protection`，不在项目层重复校验世界占用或用租约替代 `World` 持久回执。
- 不做 Google Docs 式多人实时同编规划草稿（规划按版本提交，多人实时协作发生在出口 B 的并行施工阶段）。

---

## 10. 进度日志

### 2026-12-10 · 切片 P0 落地与跨双仓验证通过（已实现、已实跑、P0 已验收）

- **`ex_mmo_cluster`（Elixir `apps/mmo_contracts`）**：
  - 新增 [`MmoContracts.CityPlan.GeoAnchor`](../../../apps/mmo_contracts/lib/mmo_contracts/city_plan/geo_anchor.ex)：按目标轴行存储的 `2×2` 带符号置换基矩阵校验（允许 `det = ±1` 手性反射，显式拒绝剪切与缩放）、64-hex Sekai 指纹与 16-hex Voxim CV 分离、`forward/inverse` 点/高程/朝向/多边形绕序与 `floor` 宏微格单次量化；
  - 新增 [`MmoContracts.CityPlan`](../../../apps/mmo_contracts/lib/mmo_contracts/city_plan.ex)：冻结 `CityPlan` v1 JSON 单次信任边界校验（显式校验 `nodes[].id`、`bridge` 边连接 `bridgehead`、墙链 `gate_openings[].node_id` 连接 `gate`、3D `bounds_macro_xyz` 与全量 `phase_id`）；
  - 新增 [`MmoContracts.CityPlan.LocalOverride`](../../../apps/mmo_contracts/lib/mmo_contracts/city_plan/local_override.ex)：`CityLocalOverride` v1 校验与通过 `GeoAnchor` 反变换生成未量化 Sekai 回写补丁；
  - 新增手算单测 [`city_plan_test.exs`](../../../apps/mmo_contracts/test/mmo_contracts/city_plan_test.exs)（改前红 0/6 → 改后绿 6/6）；
  - **WSL Linux（OTP 29.1.2 / Elixir 1.20.5）验证**：`mix compile --warnings-as-errors` 零警告、`mix format --check-formatted` 通过、`apps/mmo_contracts` 全量 `mix test --no-start` **310/310 通过**。
- **`sekai-cities-roads`（Rust）**：
  - 新增 [`src/world/human/city_plan_bridge.rs`](../../../../sekai-cities-roads/src/world/human/city_plan_bridge.rs)（零新增 Cargo 依赖，纯 Rust 且兼容 WASM）：同源 `CityPlanGeoAnchor`、`CityPlanV1`、`CityLocalOverrideV1`、`export_local_city_plan_to_v1`（保留独立桥边、墙链门洞节点绑定与多 polygon 坊区，一次配准至 `target_frame`）及 `apply_local_override`（仅作用于局部城图副本，零触碰全球真值层 T 指纹）；
  - 新增单命令 CLI [`src/bin/city_plan_bridge.rs`](../../../../sekai-cities-roads/src/bin/city_plan_bridge.rs)（`export` / `apply-override`）；
  - 新增跨仓同源测试 [`tests/p0_city_plan_bridge.rs`](../../../../sekai-cities-roads/tests/p0_city_plan_bridge.rs)；
  - **验证**：`cargo test --test p0_city_plan_bridge --release` **2/2 通过**（2.55 s）、`cargo clippy --bin city_plan_bridge --test p0_city_plan_bridge -- -D warnings` 零警告、`cargo check --target wasm32-unknown-unknown --all-features --lib` 零警告、`rustfmt --check` 通过。
- **跨双仓真实双向往返实跑（Seed 42 真实首都「奥尔图托尔」，`det = -1` 南向反射）**：
  1. Rust `city_plan_bridge export --seed 42 --flip-south --frame island_local --world-key galaxia_island` 导出 `settlement=5`（`nodes=12, roads=8, bridges=1, walls/piers=10, gate_openings=3, districts=13, massings=2198`）；
  2. WSL Elixir `MmoContracts.CityPlan.from_json/1` 零错解析并无损 JSON 往返，随后在反射目标帧将 0 号城门平移 `(+2.5, -1.25)`、改城名/门名/坊名并由 `LocalOverride.from_plan_changes/2` 反变换产出 `CityLocalOverride` JSON（Sekai 增量精确为 `(+2.5, +1.25)`）；
  3. Rust `city_plan_bridge apply-override` 单命令应用回写并确认 `global_fp_unchanged=true`；
  4. WSL Elixir 复读回写后导出的 `CityPlan` JSON，验证城名 `青岚奥尔图托尔`、门名 `青岚御门`、坊名 `青岚御匠坊` 与 0 号门精确位移 `(+2.5, +1.25)` 全部吻合。
- **尚未开始**：P1（Voxim 内置 3D 规划沙盘只读叠览）、P2 客户端交互编辑、P3、P4。

### 2026-12-10 · 服务端单点编译器与出口 A 真实 World / VXPL 闭环落地（已实现、已实跑、已验收）

- **新增模块（`ex_mmo_cluster/apps/voxel_region/lib/voxel_region/city_plan/`）**：
  - [`compiler.ex`](../../../apps/voxel_region/lib/voxel_region/city_plan/compiler.ex)（`VoxelRegion.CityPlan.Compiler`）：纯确定性编译器，直接消费 `World.parcel_export/2` 冻结切点与 `World.prefab_geometry/2` 定义闭包，严格复用 `VoxelRegion.Prefab` 既有几何展开与 `Prefabs.prefab_alignment/2`；覆盖 `terrace_pad` / `channel_basin` 挖填方账本、普通道路与独立 `bridge` 边（桥面+桥墩+3 m 净空）、城墙 `gate_openings -> nodes[].id` 净空留门、`auto_plinth` / `cut_to_anchor` 地基及 `required` / `optional` 3D 冲突裁决；
  - [`author.ex`](../../../apps/voxel_region/lib/voxel_region/city_plan/author.ex)（`VoxelRegion.CityPlan.Author`）：出口 A 编排入口——支持活世界场址经 `World.parcel_export/2 → World.parcel_install/4` 复制到隔离作者 World（保证编译与执行同基面）、按需 `World.prefab_geometry/2` 加载引用几何、落地 `World.apply_edits/2` 与 `World.place_prefab/4`、编码 `"VXPL"` 并经 `World.parcel_install/4`（独立修订 key）安装回目标 World，实体落盘后再显式挂载 `World.author_regions/2` 与 `World.beacon_install/3`；
  - [`cli.ex`](../../../apps/voxel_region/lib/voxel_region/city_plan/cli.ex)（`VoxelRegion.CityPlan.Cli`）：Linux 离线作者 CLI（`validate` / `compile`），供运维与后续 Voxim 沙盘共用同一编译内核；
  - [`README.md`](../../../apps/voxel_region/lib/voxel_region/city_plan/README.md)：子目录职责与数据流图。
- **验证（WSL Linux · OTP 29.1.2 / Elixir 1.20.5，改前红 0/4 → 改后绿）**：
  - `mix compile --warnings-as-errors` 零警告、`mix format --check-formatted` 通过；
  - [`city_plan_compiler_test.exs`](../../../apps/voxel_region/test/city_plan_compiler_test.exs)（3/3）+ [`city_plan_export_a_world_test.exs`](../../../apps/voxel_region/test/city_plan_export_a_world_test.exs)（1/1）+ 既有 `parcel_world_test.exs` / `storage_s6_parcel_and_archive_test.exs`（10/10）共 **14/14 通过**；
  - 真实双 World 端到端闭环实证：活世界斜坡复制到隔离作者 World → 台地 + 城墙门洞 + 斜桥 + 带 `auto_plinth` 的 2×2×2 VXPD 木屋编译落地 → `VXPL` 打包与 `World.parcel_install/4`（同 key 幂等 + 新修订 key 整盒替换 + 后置 `World.author_regions/2`）→ 目标 World 冷重启后逐格与实例树完全恢复 → 经 `VoxelRegion.Reducer.reduce_cell/2` 实测 L0 → L1 → L2 → L3 真实粗层规约结果。
- **尚未开始**：Voxim 客户端 P2 沙盘交互编辑与 Prefab 编辑器参考笼联动、P3 批量填装与临时脚本退役、P4 出口 B 线上施工闭环。

### 2026-12-10 · 切片 P1 Voxim 3D 规划沙盘只读叠览落地与 Real-RHI 视觉验收通过（已实现、已实跑、已视觉验收）

- **独立工作树**：`D:\hemifuture\Voxim-city-planner`（分支 `feat/city-planner-p1`，与 `D:\hemifuture\Voxim` 主工作树完全隔离）。
- **新增与修改模块**：
  - `Source/Voxim/CityPlan/VoximCityPlanData.{h,cpp}`：纯 C++ 域模型、`FCityPlanGeoAnchor`（与 `MmoContracts.CityPlan.GeoAnchor` 逐项对齐）、`ParseCityPlanJson` 单次信任边界校验及 `ComputeSlopeGrid`（`20.5°` 可建坡度分析）；
  - `Source/Voxim/CityPlan/VoximCityPlanSandboxActor.{h,cpp}`：按需生成的 3D 沙盘叠加 Actor——从 `AVoxelWorldActor::LodWorld()` 采样真实起伏体素地形高度，分层渲染分区色白模（含两级退台地标与贴地基座）、贴地路网与独立跨谷桥/桥墩、自动留门洞城墙与鎏金门楼、坊区边界、节点柱与法线贴地坡度热图，支持鸟瞰 / 真 Orthographic 上北正交俯视 / 1.7 m 步行视廊三态相机及 `Voxel.CityPlan.*` 控制台命令；
  - `Source/Voxim/VoxelRender/VoxelWorldActor.h`：新增只读 1 行 `LodWorld()` 访问器；
  - `Source/VoximTestOnly/VoxelRender/VoxelPrefabApiServer.cpp`：新增测试期 `/cityplan/{load,clear,camera,layers,state}` HTTP 入口；
  - `Source/VoximTestOnly/Tests/VoximCityPlanTests.cpp` + `Docs/R5/tools/test-scopes.json`：3 项无头自动化单测（`Voxim.CityPlan.GeoAnchor` / `JsonAndTopology` / `SlopeHeatmap`）。
- **验证证据**：
  - **构建与单测**：`build.ps1`（Rust 1.98.0 + UE 5.8）零警告通过；`python Docs/R5/tools/run_tests.py filter=Voxim.CityPlan.` **3/3 通过**（0 failed / 0 missing / 0 unexpected，rc=0）。
  - **Real-RHI 真实地形实跑与逐图视觉验收**：连接本地 WSL 真实地形服务端启动 `/Game/Playtest/Maps/L_Qinglan`（1440×900，零 `LogVoxim: Error`），加载 Sekai Seed 42 真实首都「奥尔图托尔」`CityPlan` v1（`massings=2198, roads=324, bridges=22, walls=357, gates=3, districts=970, nodes=12, slope_valid=4028 [可建 1786 / 超坡 2242], terrain_hits=3623, y=[460.0, 582.0]`），实拍并人工查图通过全部 4 张验收图（`D:\hemifuture\Voxim-city-planner\Captures\CityPlan\P1\01..04_*.png`）。
- **尚未开始**：P2 沙盘交互编辑 + Prefab 参考笼回填 + 客户端离线调用 Linux 作者 CLI 闭环、P3 批量填装与临时脚本退役、P4 出口 B 线上协同施工。

### 2026-12-10 · 切片 P2（阶段一）原生规划台 HUD + 半透蓝图叠层 + 出口 A 真实落盘 Before ↔ After 视觉闭环（已实现、已实跑、已视觉验收）

- **客户端新增与升级（`D:\hemifuture\Voxim-city-planner`，分支 `feat/city-planner-p1`）**：
  - `Source/Voxim/CityPlan/VoximCityPlanWidget.{h,cpp}`：纯 C++ Slate/UMG「素石 · 玉衡」原生城市规划台 HUD（顶栏总规名/高程/三态相机切换/出口 A 状态胶囊、左栏 6 类规划工具、右栏图层开关+实时场址统计与可建率+选中体块 `VXPD` 检视器、底栏横幅与指北标），复用正式中文体 `F_HudTitle` / `F_HudBody`；
  - `Source/Voxim/CityPlan/VoximCityPlanSandboxActor.{h,cpp}`：升级为 `/Game/Voxel/Materials/M_ActionAreaPreview.M_ActionAreaPreview` 半透全息建筑蓝图 + 12 棱鎏金线框 + 选中体块高亮框 + 台地边框/河渠水体，并与 HUD 双向同步；
  - `Source/VoximTestOnly/VoxelRender/VoxelPrefabApiServer.cpp`：新增 `POST /cityplan/ui` 与 `/capture` 的 `show_ui` 选项，支持自动化验收含 UI 的完整规划工作台。
- **真实端到端「清溪古镇」出口 A 落盘闭环（隔离环境，零污染主干与原库）**：
  - 在绿林山谷场址（`X ∈ [-64..64], Y ∈ [404..472], Z ∈ [-640..-512]`）构造 `qingxi_town.cityplan.json`（3 级台地 + 10 m 水渠 + 十字干道与独立跨渠石桥 + 双门洞围合城墙 + 4 坊区 + 19 白模 + 25 处真实 Ortutol `VXPD` 建筑/园林树阵）；
  - 经服务端真实 `VoxelRegion.CityPlan.Author` 编译产出 `qingxi_town.vxpl`（473,794 B，零冲突、`skipped_optional=[]`）；
  - 经 `World.parcel_install(VoxelRegion.World, "qingxi_town_rev1", parcel, {0, 0, 0})` 落盘至隔离活世界（回执 `seq=2347, cells=1,114,112, instances=214, attachments=34, liquid_cells=36`），并经冷重启隔离服验证持久化与零热追赶积压；
  - **Real-RHI 逐图视觉验收（5/5 通过，零 `LogVoxim: Error` / `Warning`）**：
    - Before（规划蓝图 + 规划台 UI）：`01_before_planner_birdseye_ui.png`、`02_before_planner_ortho_ui.png`（原自然山谷 `y=[419,458]`，坡度可建率 `8.7%`）；
    - After（同一机位关闭蓝图叠层）：`03_after_built_town_birdseye_ui.png`、`04_after_built_town_birdseye_clean.png`、`05_after_built_town_street_170cm.png`（实建落盘后 `y=[421,462]`，坡度可建率跃升至 `27.0%`，三级石台地、广场喷泉、清溪镇主堂、商肆工坊、六座角楼/卫楼与东郊风车与规划蓝图逐建筑严格吻合）。
- **尚未开始**：客户端视口内鼠标交互式拖放编辑（台地/道路/城墙/白模落位与撤销）、Prefab 编辑器参考笼与 `0x71` 发布回执回填、客户端内嵌触发 Linux 作者 CLI、P3 批量填装与脚本退役、P4 出口 B 线上协同施工。

### 2026-12-10 · 切片 P2（阶段二 · 第一步）城市天际线式视口交互编辑、吸附条、撤销重做与规范 JSON 落盘（已实现、已实跑、已跨仓复核与视觉验收）

- **参考成熟城市建造 UX 依据**：采用 *Cities: Skylines II*（Paradox 官方文档/Wiki）验证的「上帝相机 + 吸附条（节点磁吸 > 90° 正交锁 > 宏格吸附 + 坡度/等高线开关）+ 幽灵预览 + 连续折线绘路 + 右键吸取台地高程 + `B` 推土机拆除 + `Ctrl+Z/Y` 撤销栈」范式，同时结合 Voxim 正交体素与服务端权威铁律主动砍掉自由贝塞尔曲线与客户端直接篡改真实地形。
- **核心改动（`D:\hemifuture\Voxim-city-planner`，分支 `feat/city-planner-p1`）**：
  - `Source/Voxim/CityPlan/VoximCityPlanData.{h,cpp}`：新增 `SerializeCityPlanJson` / `SaveCityPlanToFile`（保留 `plinth_policy` 与全量 v1 字段）、`SnapCursorXZ`（节点磁吸 > 90° 正交 > 宏格）、`ComputeRoadAlignedOrientation4`（临街自动朝向）、`HitTestPlanXZ`、`FCityPlanEditHistory`（64 层不可变快照撤销/重做栈）及 7 个纯编辑函数（白模增/移/旋 90°、道路跨渠自动成桥与 `bridgehead`、城墙穿路自动开城门洞与 `gate`、矩形护坡台地、推土机拆除与孤立节点清理）；
  - `Source/Voxim/CityPlan/VoximCityPlanSandboxActor.{h,cpp}`：通过 `AVoximPlayerController::AcquireInputLock("CityPlan")` 正交接管输入，实现天际线式 `WASD`/`Q`/`E`/右中键轨道旋转/滚轮缩放、`Tab` 切三态视角、鼠标地面体素射线拾取、半透翠绿/朱红实时幽灵预览、连续折线绘路绘墙、右键吸取高程、`R` 旋转 90°、`PgUp/Dn` 调目标高程、`Ctrl+Z/Y/S` 及全套编辑提交；
  - `Source/Voxim/CityPlan/VoximCityPlanWidget.{h,cpp}`：顶栏新增 `撤销/重做/保存草稿` 按钮，左栏新增 `B · 推土机拆除`，底栏新增可点击天际线式吸附条（`[G] 网格`、`[O] 90°正交`、`[N] 节点磁吸`、`[H] 坡度热图`、目标高程与朝向读数）及 `IsCursorOverInteractivePanel()` 防鼠标穿透；
  - `Source/Voxim/VoximPlayerController.cpp`：新增 8 行 `CityPlan->HandleInputKey` 正交输入转发，并在 `PlayerTick` 自动恢复 UI 判据中排除 `!HasInputLock("CityPlan")`（修复光标开启后常规 HUD/加载层误复现）；
  - `Source/VoximTestOnly/VoxelRender/VoxelPrefabApiServer.cpp`：新增 `POST /cityplan/edit` 自动化验收入口；
  - `Source/VoximTestOnly/Tests/VoximCityPlanTests.cpp`：新增 `Voxim.CityPlan.SnapAndHitTest` 与 `Voxim.CityPlan.InteractiveEditAndRoundTrip`。
- **验证证据**：
  - **构建与单测**：`build.ps1` 零警告通过；`python Docs/R5/tools/run_tests.py filter=Voxim.CityPlan.` **5/5 通过**（`failed=0, missing=0, unexpected=0, rc=0`）。
  - **Real-RHI 实跑与跨仓真值校验**：隔离活世界上完成幽灵预览、新增 `东苑藏书阁` 并旋转 90°、新增跨渠桥梁（自动 `bridge + bridgehead`）、新增外城墙（自动开城门）、新增台地、Undo/Redo 与落盘 `qingxi_town_edited.cityplan.json`，落盘文件直接通过 WSL Elixir `MmoContracts.CityPlan.from_json/1` 严格校验（`ELIXIR_CONTRACT_OK plan=qingxi_town_p2_demo massings=20 roads=5 walls=2 earthworks=5`）；两张实拍图（`Captures/CityPlan/P2_Stage2/01..02_*.png`）人工查图通过，`CityPlanP2Stage2.log` 零 `LogVoxim: Error`。
- **尚未开始**：P2 阶段二第二步（双击白模带参考笼进入 `WBP_PrefabEditor` 与 `0x71` 发布回执自动回填 + 规划台内嵌调用 Linux 作者 CLI 一键校验/编译）、P3 批量填装与临时脚本退役、P4 出口 B 线上协同施工。

### 2026-12-10 · 切片 P2（阶段二 · 第二步）编辑器静止昼夜预览 + Prefab 参考笼 / `0x71` 回执自动回填 + 一键 Linux 作者 CLI 闭环（已实现、已实跑、P2 完整收口）

- **核心改动（`D:\hemifuture\Voxim-city-planner`，分支 `feat/city-planner-p1`）**：
  - **编辑器本地静止昼夜预览**：复用 `UVoximEnvironmentSubsystem::SetPreviewWeather` / `ClearPreviewWeather`，进入规划台默认锁定 `10:30` 晴日静止光照（不自动推进、继承当前季节权重、退出规划台自动恢复服务端实时昼夜与天气）；顶栏提供 `−1h` / `10:30 日·静` / `+1h` 按钮及 `T`（晨/日/暮/夜循环）与 `,`/`.` 快捷键；
  - **白模 ↔ `WBP_PrefabEditor` 参考笼与 `0x71` 自动回填**：
    - `VoximCityPlanData.{h,cpp}` 新增纯编辑函数 `EditBindPrefabToMassing`（更新或新建地块 `Placement`，计算精确 `AnchorMicro`、继承朝向与 `auto_plinth`，可撤销）；
    - `VoxelInteractionComponent.h` / `VoxelPrefabEditorInteraction.cpp` 新增零耦合广播委托 `OnPrefabPublishResult`、`OnPrefabEditorActiveChanged` 及只读参考笼 `SetExternalReferenceCage`（不修改草稿体素）；
    - `VoximCityPlanSandboxActor` + `VoximCityPlanWidget` 接入 `[在 Prefab 编辑器细修（带参考笼 · Enter）]` 上下钻与 `0x71` 发布回执自动回填（拒绝时保留原白模）；
  - **规划台一键异步调用 Linux 作者 CLI**：顶栏新增 `[校验编译]` 按钮，自动保存当前草稿并在后台线程池调用 WSL `VoxelRegion.CityPlan.Cli`（`validate` / `compile`），将结构化结果实时回显到状态横幅；
  - **自动化单测与 HTTP 验收入口**：`VoximCityPlanTests.cpp` 新增 `Voxim.CityPlan.PrefabBackfill`；`VoxelPrefabApiServer.cpp` 新增 `/cityplan/time`、`/cityplan/prefab_backfill`、`/cityplan/cli_check`。
- **验证证据**：
  - **构建与单测**：`build.ps1` 零警告通过；`python Docs/R5/tools/run_tests.py filter=Voxim.CityPlan.` **6/6 全部通过**（`failed=0, missing=0, unexpected=0, rc=0`）。
  - **Real-RHI 实跑与逐图视觉验收**：
    - 锁定 `10:30 日·静` 等待 3 秒验证时刻绝对静止（`preview_time_of_day = 1050.0`），拍摄 `01_frozen_daylight_1030_ui.png`（明亮晴日无偏暗）；
    - 新增 `东苑藏书阁` → 回填 `VXPD`（`pl_prefab_1`，`placements: 25 -> 26`）→ 客户端异步调用 WSL `VoxelRegion.CityPlan.Cli` 返回 `作者 CLI 契约校验通过 · 白模 20 · 道路 4 · 城墙 1` → 同机位一键切至 `17:15 暮·静` 拍摄 `02_frozen_sunset_1715_backfill_cli.png`；
    - `CityPlanP2Step2.log` 零 `LogVoxim: Error` / `Warning`，隔离服正常关闭。
- **尚未开始**：P3 批量填装与临时脚本退役、P4 出口 B 线上 `CityProject` 权威工单与玩家/NPC 协同施工闭环。

### 2026-12-11 · 切片 P3 一次性批量填装辅助 + 完整作者 CLI 工具链 + 标杆城编译耗时基线（已实现、已实跑、P3 收口）

- **新增与升级模块（`ex_mmo_cluster/apps/voxel_region/lib/voxel_region/city_plan/`）**：
  - [`bulk_fill.ex`](../../../apps/voxel_region/lib/voxel_region/city_plan/bulk_fill.ex)（`VoxelRegion.CityPlan.BulkFill`）：纯确定性一次性批量填装辅助——按 `district.zone -> prefab_id` 显式映射为未绑定白模生成普通 `placements[]`（`:erlang.phash2({plan_id, massing.id}, len)` 稳定选型），严格复用 `Prefab.macro_footprint/3` 与 `Prefab.footprint/3` 以最低点坐落 `massing.bounds_macro_xyz` 底面；保留全部已有手工 `placements[]`，遇规则内未知定义显式返回 `{:error, {:unknown_prefab_in_rules, hex}}`，零运行时规则引擎；
  - [`author.ex`](../../../apps/voxel_region/lib/voxel_region/city_plan/author.ex)：新增 `export_plan_to_vxpl_file/3` 直接产出标准 `.vxpl` 文件并返回 `edits_count`、`prefabs_count`、`vxpl_bytes`、`apply_ms`、`export_ms`、`total_ms` 基线指标；
  - [`cli.ex`](../../../apps/voxel_region/lib/voxel_region/city_plan/cli.ex)：统一 Linux 作者 CLI 扩展 `bulk-fill`、`export-vxpl` 与 `export-override`（与既有 `validate`、`compile` 合并为完整作者工作流），并在 `compile` 输出 `compile_ms` / `total_ms` 实测耗时；
  - [`README.md`](../../../apps/voxel_region/lib/voxel_region/city_plan/README.md)：同步子目录模块职责文档；
  - [`city_plan_bulk_fill_test.exs`](../../../apps/voxel_region/test/city_plan_bulk_fill_test.exs)：新增单测覆盖确定性、手工保留、底面坐落、编译器零冲突、未知定义显式拒绝与 CLI `bulk-fill` / `compile` / `export-override` 端到端链路。
- **验证证据与性能基线（WSL Linux · OTP 29.1.2 / Elixir 1.20.5）**：
  - `mix compile --warnings-as-errors` 零警告、`mix format --check-formatted` 通过；
  - `city_plan_compiler_test.exs` + `city_plan_bulk_fill_test.exs` + `city_plan_export_a_world_test.exs` **6/6 全部通过**（9.3 s）；
  - **标杆城「清溪古镇」实测基线**（`128 × 68 × 128 m` 有界场址、25 栋真实 Ortutol `VXPD` 建筑、`46,013` 格土方/路墙编辑、零 3D 冲突、`skipped_optional: []`）：
    - **`compile_ms = 341 ms`**（纯编译仅 0.34 s，含加载完整 Ortutol 目录 `total_ms = 4,647 ms`）；
    - **`vxpl_bytes = 473,794 B`**（P2 真实 World `parcel_install/4` + 冷重启回归已证伪）；
    - **证据驱动取舍（§8 P3）**：完整小城单次编译实测仅 341 ms，远低于作者交互阈值，当前不提前引入基于 XYZ 读写依赖的增量重编缓存复杂度。
- **尚未开始**：P4 出口 B 线上 `WorldServer.CityProject` 权威批准修订/施工单元表、`VoxelRegion.World` 角色结算与同笔持久化完工回执、玩家与 `NpcServer` 共用同一施工入口闭环。

### 2026-12-11 · 切片 P4 出口 B 线上协同建城权威闭环落地（已实现、已实跑、服务端 P4 闭环收口）

- **新增与修改模块（`ex_mmo_cluster`）**：
  - [`units.ex`](../../../apps/voxel_region/lib/voxel_region/city_plan/units.ex)（`VoxelRegion.CityPlan.Units`）：纯确定性最小可施工单元切分器，把 `Compiler.compile/3` 产物切分为受单次作业上限约束的 `:edits` 块级整地/铺装单元（默认 `<= 64` 宏格）与 1 栋 = 1 单元的 `:prefab` 已发布建筑落位单元；
  - [`city_construction.ex`](../../../apps/voxel_region/lib/voxel_region/world/city_construction.ex)（`VoxelRegion.World.CityConstruction`）+ [`world.ex`](../../../apps/voxel_region/lib/voxel_region/world.ex) + [`prefabs.ex`](../../../apps/voxel_region/lib/voxel_region/world/prefabs.ex) + [`access.ex`](../../../apps/voxel_region/lib/voxel_region/access.ex) + [`closure.ex`](../../../apps/voxel_region/lib/voxel_region/world/closure.ex)：
    - 新增 `World.city_unit_intent/4`（`:character_intent`）与 `World.city_unit_receipts/3`（`:read`）并完整登记于 `Access` 与 `Closure`；
    - 复用既有角色权限（`Access.authorize_cells`）、工具射程（`Prefabs.prefab_reach`）、细化/实例/他人占用格检查（`:occupied` / `:occupied_by_other`）与真实库存扣款（`Prefabs.prefab_payment` / `Production.settle_material`）；
    - 将 `{0, {:city_unit, {project_id, plan_rev, unit_id}}} => receipt` 原子写入 `state.material_supplies`（与体素变更/扣款同一笔 World 日志与 PageStore 全局行事务落盘），重放命中直接返回原回执、零二次扣料；
  - [`city_project.ex`](../../../apps/world_server/lib/world_server/city_project.ex)（`WorldServer.CityProject`，已接入 [`WorldServer.Application`](../../../apps/world_server/lib/world_server/application.ex) 监督树）：唯一持有已批准计划修订（`plan_rev`）与冻结规范施工单元表；角色仅提交施工键 `{project_id, plan_rev, unit_id}`，防无关放置冒充完工；进度与分期解锁纯粹从 `World.city_unit_receipts/3` 派生，零影子状态；
  - [`city_build.ex`](../../../apps/npc_server/lib/npc_server/skills/city_build.ex)（`NpcServer.Skills.CityBuild`）：实现 `NpcServer.Skill` 行为并直接复用 `WorldServer.CityProject.execute_unit/4`，与玩家共用同一施工键与权威结算路径（超射程自动复用 `Blueprint.stands/2` + `Travel.walk/2`）；
  - 同步更新 [`apps/voxel_region/lib/voxel_region/city_plan/README.md`](../../../apps/voxel_region/lib/voxel_region/city_plan/README.md) 与 [`apps/world_server/README.md`](../../../apps/world_server/README.md)。
- **验证证据（WSL Linux · OTP 29.1.2 / Elixir 1.20.5）**：
  - 全仓 `mix compile --warnings-as-errors` 零警告、`mix format` 通过；
  - [`city_plan_test.exs`](../../../apps/mmo_contracts/test/mmo_contracts/city_plan_test.exs)（6/6）+ [`access_test.exs`](../../../apps/voxel_region/test/access_test.exs) & `city_plan_*_test.exs`（15/15，确认 `Access` / `Closure` 完整性与 `npc_server` 零调用运维写 API 白名单）+ [`city_project_export_b_test.exs`](../../../apps/npc_server/test/city_project_export_b_test.exs)（2/2）**全部通过**；
  - 权威守恒与冷重启实证：覆盖 6 类显式拒绝（未批准/版本错/未知单元/未解锁分期/超射程/材料不足/他人占用格/保护区）、玩家 A + 玩家 B + NPC 工匠协同完成两期蓝图（期 1 整地铺路挖填守恒自动解锁期 2 双栋 VXPD 建筑）、重放幂等零二次扣料、以及 `VoxelRegion.World` + `CityProject` 冷重启后纯从 World 持久回执 100% 恢复。
- **残余边界（按 §6.3 后续按需接入，未在首版硬塞）**：
  - 线上客户端近场分期虚影协议（将客户端按键对齐触发转发至 `WorldServer.CityProject.execute_unit/4`）以及可选的工单发包/经济托管（`WorldServer.Economy`）待线上多人联机玩法联调时正交挂载。

---

## 11. 2026-12-11 交接快照与下步计划

- **当前状态**：P0–P4 核心主线全部实现并本地提交（未推送）：
  - `ex_mmo_cluster`（`master` `42bb5c4c`）：契约、单点编译器、出口 A `VXPL`、P3 批量填装与 CLI、P4 出口 B 权威闭环（WSL 全仓零警告编译，23/23 联合测试全绿）；
  - `Voxim-city-planner`（`feat/city-planner-p1` `54d90369`）：3D 规划沙盘、CS2 交互编辑、静止预览昼夜、Prefab 参考笼回填、一键异步调用 WSL 作者 CLI（6/6 无头单测 + Real-RHI 零报错，主工作树 `../Voxim` 保持洁净）；
  - `sekai-cities-roads`（`research/cities-and-roads` `a180704`）：`LocalCityPlan <-> CityPlan` 双向桥接与 `LocalOverride` CLI。
- **下一步优先级（新会话接力顺序）**：
  1. 消化用户对 `Voxim-city-planner` 3D 规划台的实际试用反馈；
  2. 补齐出口 B 线上联机最后一公里：`WorldServer.CityProject` 批准修订 PG 持久化 + `mmo_contracts`/`gate_server` 薄施工键 opcode + Voxim 客户端近场分期虚影按键触发施工 + 真实双客户端与 `NpcServer.Skills.CityBuild` 联机实跑验收；
  3. 复审将 `Voxim-city-planner` 合回主仓 `../Voxim`、退役历史一次性 `VCTY` 脚本并在用户批准后推送。
- 详细接力索引与试用操作说明同步维护于 [`_session-handoff.md`](./_session-handoff.md)。

---

### 2026-12-11 · 城市规划台 QoL 品质提升（UI 响应指示度 + 地形周边过渡算法 + 丝滑相机 + Prefab 作品库直摆，已实现、已实跑单测）

- **证据优先调研结论（`AGENTS.md §2.2「证据优先决策」`）**：
  - **抬升/整平地块时周边地形是否需要自动过渡？需要，且须按城市语义分三态正交策略**（调研对照 *Cities: Skylines I/II* 地形整平与路网放坡、*Timberborn* 体素阶梯挡土台、*Anno 1800* 建筑自动石质基座与土木工程 Cut-and-Fill 休止角放坡算法）：
    1. `retaining_wall`（垂直挡土墙）：高密度城区/内堡/广场默认，严格零外溢、不侵占相邻地块（保持既有手算契约）；
    2. `natural_slope`（自然休止角放坡）：城郊/园林/自然台地默认，按全仓 `20.5°`（`tan(20.5°) ≈ 0.374`，水平外扩封顶 `24 m`）对多边形外侧自动执行填方护坡与挖方削坡，确保角色无需楼梯可直接步行上下，彻底消除 90° 裸切悬崖；
    3. `buttress`（扶壁护坡）：山城高差台地（高差 `≥ 2 m`），沿边界按 `4 m` 韵律外伸一至二阶石质扶壁（高差 `≥ 5 m` 自动生成二阶低墩）。
  - **相机人体工学依据**（对照 *Cities: Skylines II* 社区停顿感复盘、*Anno 1800* 与 *Blender* 视口标准）：采用帧率无关指数阻尼平滑（`k = 15`）、中键抓地平移（Pan-to-Grab）+ 右键轨道旋转、向光标平滑缩放（Zoom-to-Cursor）、焦点高度自动跟贴地形且机位强制高于地表 `≥ 4 m` 防穿模、`Birdseye ↔ OrthoTop` 保留当前焦点、`F` 聚焦选中与 `Home` 重置上北全景。
- **双仓核心改动**：
  - **`ex_mmo_cluster`**：[`apps/voxel_region/lib/voxel_region/city_plan/compiler.ex`](../../../apps/voxel_region/lib/voxel_region/city_plan/compiler.ex) 补齐 `apply_terrace_pad/2` 的 `natural_slope`（填/挖双侧 `≤ 20.5°` 放坡）与 `buttress`（周期二阶石扶壁）确定性编译；[`city_plan_compiler_test.exs`](../../../apps/voxel_region/test/city_plan_compiler_test.exs) 新增手算单测（先红后绿）。
  - **`Voxim-city-planner`（分支 `feat/city-planner-p1`）**：
    - `VoximCityPlanData.{h,cpp}`：新增 `EstimateTerraceTransitionRadiusM`、`DoesSegmentCrossChannel`、`CountWallRoadCrossings`、`CheckFootprintPlacement`（平地 / 需自动石基座 / 重叠冲突三态实时评估）、`EditUpdateTerrace`、`EditAddChannelSegment`、`EditAddDistrictRect`、`EditAddPrefabPlacement`（一步直摆真实 VXPD）、`EditResizeMassing`、`EditDuplicateMassing`，以及 `HitTestPlanXZ` / `EditDeleteEntity` 对 `channel` 与 `district` 的完整支持；
    - `VoximCityPlanSandboxActor.{h,cpp}`：落地指数阻尼相机、中键抓地平移、滚轮向光标缩放、地形贴地防穿模、`F`/`Home`/`F1`/`M`/`L`/`Ctrl+D` 快捷操作，修复靠近道路时按 `R` 旋转被自动临街静默覆盖的问题（改为叠加 90° 偏置），新增 `GhostWarning` / `HoverOutline` / `BoundMassingOutline` 三维可视化（自然放坡外扩坡脚圈、斜坡自动石基座预览、已绑 VXPD 翠玉轮廓与未绑白模区分），并接入 `UVoxelInteractionComponent` 已加载作品库 + 本图已有 VXPD 供一键直摆；
    - `VoximCityPlanWidget.{h,cpp}`：全部按钮升级为带实时悬停亮边/背景提亮/按压反馈与中文 Tooltip 的响应式控件，新增视口顶部非阻塞实时光标遥测条（坐标/坡度/吸附/预演结果）、底部按工具切换的动态上下文子选项条（含台地/河渠、三种边坡模式、匹配地形均高、路宽/等级、7 类坊区、体量预设与 VXPD 作品库选择器）、右侧检视器快捷编辑按钮、语义着色状态横幅、未保存 `*` 与撤销深度读数、顶栏 `[× 退出]` 与 `F1` 快捷键速查卡；
    - `VoximCityPlanTests.cpp`：新增 `Voxim.CityPlan.EarthworkAndPrefabQoL` 无头单测。
- **实跑验证证据**：
  - **WSL Linux 服务端**：`MIX_ENV=test mix compile --warnings-as-errors` 零警告、`mix format --check-formatted` 通过，`city_plan_{compiler,bulk_fill,export_a_world}_test` **7/7 全部通过**；
  - **Windows UE 5.8 客户端（`Voxim-city-planner`）**：`VoximEditor Win64 Development` 编译成功（城市规划模块零警告）；`python Docs/R5/tools/run_tests.py filter=Voxim.CityPlan.` **7/7 全部通过**（`completed=7 failed=0 missing=0 unexpected=0 rc=0`，日志 `Saved/Logs/Automation_20261210_222503_b0.log`）。
  - **边界说明**：本轮验证为算法单测 + 服务端集成测试 + UE 编译与无头自动化单测，尚未执行 Real-RHI 实机视口人工录屏/截图验收（留待用户直接打开 `Voxim-city-planner` 实操体验）。

---

### 2026-12-11 · 架构升级：双端物理分层清场 + 编辑器地块副本 SSOT（WYSIWYG 沙盒与真实涌现）

- **问题根因与用户拍板方向**：
  1. 早期规划台直接在未修改的活世界森林上叠画客户端近似蓝图，既导致编辑期「树干/树冠与路墙交错」，又被迫在客户端复制近似高程/城墙逻辑，违背单点编译器 SSOT；
  2. 用户拍板：**将待建设地块从活世界复制一份为编辑器工作副本（Sandbox Working Copy SSOT），支持随时「刷新外部变化」同步活世界最新 `seq`，编辑器视口直接渲染真实副本（含真实电路/照明/热/液涌现），彻底实现所见即所得（WYSIWYG）**。
- **架构与正交边界（零篡改活世界、零双编译器漂移）**：

```mermaid
flowchart LR
  Live["活世界权威 VoxelRegion.World<br/>(只读外部真值)"]
  Base["BaseSiteSnapshot<br/>parcel_export(box) @ source_seq"]
  Plan["声明式 CityPlan v1"]
  Sandbox["VoxelRegion.CityPlan.Sandbox<br/>隔离真实 World (WorldRegistry world_id)<br/>保留完整电路/照明/热/液涌现 + 增量 Diff 提交"]
  Client["Voxim AVoxelWorldActor<br/>挂载 CityPlanSandboxWorld (?world_id=...)<br/>按 dirty_regions 局部重载"]

  Live -->|"open / refresh"| Base
  Base --> Sandbox
  Plan -->|"apply_plan (仅提交差异格与差异 Prefab)"| Sandbox
  Sandbox -->|"既有 /ingame/voxel/regions?world_id=..."| Client
  Sandbox -->|"publish (VXPL -> parcel_install/4)"| Live
```

- **核心设计要点**：
  1. **物理分层（已完成）**：`MmoContracts.VoxelMaterialCatalog.natural_vegetation?/1` 与客户端 `MaterialIsNaturalVegetation` 作为 SSOT 跳过野生树干/树叶/花草；编译器实现裸地/植被分离、断干树冠半径 `3 m` 联动清叶、3 m 砌石/条石垛口城墙（中轴断面统一顶高、实心扎根基脚、跨渠水门拱洞）。
  2. **服务端 `VoxelRegion.CityPlan.Sandbox`（本轮落地）**：
     - 独立 GenServer + `DynamicSupervisor`（带空闲超时自动回收与 `terminate/2` 资源清理，满足自维护活性），下挂一个在 `VoxelRegion.WorldRegistry` 注册的真实隔离 `VoxelRegion.World`（复用主世界只读 `baseline` 与目录，隔离临时文件日志，绝不写活世界数据库，**完整运行真实电路/照明/热/液涌现**）；
     - 持有 `BaseSiteSnapshot (source_seq)` + `last_edits_map` + `last_prefabs_by_id`；每次 `apply_plan/2` 只向沙盒 `World` 提交最小增量 Diff（删规划自动从 `BaseSiteSnapshot` 无损复原树木地形），并返回 `dirty_regions` 与编译诊断；
     - `refresh_from_live/1` 重新从活世界 `parcel_export` 拉取最新 `source_seq` 基线并无损重演当前 `CityPlan`，若外部新增改动与 `required` 规划冲突则显式返回定位错误。
  3. **HTTP 契约（`AuthServerWeb.CityPlanSandboxController`）**：
     - `POST /ingame/city_plan/sandbox/open`
     - `POST /ingame/city_plan/sandbox/:id/apply`
     - `POST /ingame/city_plan/sandbox/:id/refresh`
     - `POST /ingame/city_plan/sandbox/:id/publish`
     - `DELETE /ingame/city_plan/sandbox/:id`
     - 体素与 Prefab 拉取 100% 复用既有 `POST /ingame/voxel/regions?world_id=<sandbox_world_id>` 与 `/ingame/voxel/prefabs?world_id=<sandbox_world_id>`，零新增二进制协议。
  4. **客户端 `Voxim-city-planner` WYSIWYG 接入**：
     - `AVoxelWorldActor` 新增 `AttachCityPlanSandboxWorld` / `ReloadCityPlanSandboxRegions` / `DetachCityPlanSandboxWorld`（与浮空岛同源多域呈现，挂载期隐藏主世界呈现层、退出即恢复，零 Z-fighting、零污染主世界）；
     - `FVoxelLodWorld::ReloadRegions` 支持按服务端返回的 `dirty_regions` 精确驱逐并重拉脏 region（无磁盘缓存，即时更新真实体素与建筑）；
     - `AVoximCityPlanSandboxActor` + `UVoximCityPlanWidget` 新增沙盒自动同步、`刷新外部地块` 按钮与基线 `seq` 状态显示。





