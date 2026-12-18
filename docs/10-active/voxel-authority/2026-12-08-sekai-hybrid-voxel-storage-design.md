---
status: active
---

# 路线 3：Sekai 宏观蓝图接入与分层体素存储架构规格（决策稿，2026-12-08）

> **分类**：全局系统功能（体素世界基线来源、静态覆盖地块、远景粗层编码、PG 动态持久化与客户端缓存）。
> **状态**：**路线 3（混合路线）已获用户确认（2026-12-08）；已完成真实 16 km 语料无侵入离线压缩与解码基准实测，形成本规格稿待分阶段切片实施。**
> **关联真相源**：
> - 系统正交与自维护不变量纲领：[`docs/30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md`](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)
> - 共同测试设计规则：[`Voxim/Docs/Testing.md`](../../../../Voxim/Docs/Testing.md)
> - 现行 Region 载荷与日志设计：[`2026-09-02-voxim-region-payload-and-overlay-log-design.md`](../voxel-far-field/2026-09-02-voxim-region-payload-and-overlay-log-design.md)
> - 现行分页与内存驻留：[`2026-10-24-world-region-paging/`](2026-10-24-world-region-paging/) · [`2026-12-03-world-memory-residency-and-expansion.md`](2026-12-03-world-memory-residency-and-expansion.md)
> - 上游世界生成源：同级仓库 `../sekai` 与 `../sekai-cities-roads`（`AtlasTerrainSnapshot`、`SettlementRouteSnapshot`、`CityPlan`）

---

## 1. 背景、约束与真实语料实测基线

### 1.1 问题背景
当前 `VoxelRegion.GeneratedStore` + `VoxelRegion.Bake` 使用临时纯噪声 WorldGen（`worldgen_density_v3@1`）并在开服前全量预烘 `L1..L5` 为独立 `.vxr` 文件。后续临时 WorldGen 将替换为 **Sekai 产出的世界地图**，同时世界边长将从 16 km 扩展至 32 / 64 / 128 / 256 km。若沿用现行落盘方式：

- **16 km 实测**（`.demo/observe/s0-q5-prepare-20261028/deploy-1x/world/4ecf1f7864707144/baseline`）：`L1–L5` 共 **90,310 个 `.vxr` 文件、3.05 GB**（`L1` 占 52.1% 空间与 84.0% 文件数，`L2` 占 34.3% 空间，`L1+L2` 合计占 **86.4%** 空间与 **97.4%** 文件数）；672 份真实 `.vxpd` 预制体未压缩占 **40.68 MB**。
- **按 $E^2$ 外推**：64 km 仅 `L1–L5` 即达 **~49 GB / 144 万文件**（含全探 L0 达 ~62 GB）；256 km 将达 **~1 TB / 5,500 万文件**，硬盘体积、文件系统 inode、启动核对与客户端远景包均不可接受。

### 1.2 真实语料离线无侵入实测结果（2026-12-08）

为避免凭空拍脑袋设计格式（遵循 `AGENTS.md §2.2「证据优先决策」`），在不动生产代码的前提下，直接对上述 16 km 真实青岚世界语料运行了离线压缩与无损往返验证基准（全部无损编码均通过逐格 / 逐面回环断言）。

#### 实验 A：静态 `L0` 存储（32 个真实混合 `L0` region，均含 36.2/64 均匀 `16³` 砖块、27.8/64 混合砖块）

| 编码方案 | 单区均体积 | 占现行比例 | 压缩倍率 | 备注 |
|---|---:|---:|---:|---|
| 现行 `VXR4`（`66³` + `zlib-6`） | **6.68 KB** | 100.0% | 1.00× | 含 9.7% 的 1-cell 冗余环 |
| `VXR4` 仅换 `Zstd-3` | 7.28 KB | 109.0% | 0.92× | 未拆砖块时低级 Zstd 反略大 |
| `VXR4` 仅换 `Zstd-15` | 4.73 KB | 70.8% | 1.41× | — |
| **`64³` 核心 → `16³` 稀疏砖块 + 局部调色板 + Y-major + `Zstd-3`** | **2.97 KB** | **44.4%** | **2.25×** | **100% 无损**，适合热读写 |
| **`64³` 核心 → `16³` 稀疏砖块 + 局部调色板 + Y-major + `Zstd-15`** | **2.11 KB** | **31.5%** | **3.17×** | **100% 无损，推荐作为静态覆盖区存储格式** |
| 上述砖块 + `Zstd-3` 预训练字典（64 KB） | 3.24 KB | 48.5% | 2.06× | **证伪**：比无字典 `Zstd-3` 大 +4.8%，**不采纳** |

#### 实验 B：粗层 `L1..L5` `SkinField` 消融与解码速度（每级 16 个近原点连续混合 region）

| 级别 | 现行 `VXR4-zlib` | Z15 分段构成<br>`Cells / CSR+Face / Idx / Maps` | 无损 Compact CSR<br>(No-D4, `Zstd-15`) | 无损 + D4 对称<br>(`Zstd-15`) | 远景 2 色量化<br>(`Zstd-15` 16区组) | **`MapExtent=2`**<br>(`2×2`, No-D4, Z15) | **`MapExtent=1`**<br>(`FaceOnly`, Z15) |
|---|---:|---:|---:|---:|---:|---:|---:|
| **L1** | 37.9 KB | `4.1 / 13.4 / 10.4 / 0.4 KB` | **30.9 KB (81%)** | 34.2 KB (90%) | 32.7 KB (86%) | 30.9 KB (81%) | 15.0 KB (40%) |
| **L2** | 76.8 KB | `3.3 / 12.1 / 34.4 / 16.3 KB` | 70.7 KB (92%) | 66.0 KB (86%) | 54.5 KB (71%) | **34.3 KB (45%)** | 13.4 KB (17%) |
| **L3** | 172.0 KB | `4.7 / 22.5 / 62.0 / 64.5 KB` | 152.9 KB (89%) | 149.5 KB (87%) | 104.3 KB (61%) | **72.3 KB (42%)** | **23.5 KB (14%)** |
| **L4** | 299.2 KB | `5.8 / 34.0 / 91.6 / 140.6 KB` | 263.2 KB (88%) | 261.2 KB (87%) | 170.4 KB (57%) | **119.7 KB (40%)** | **34.7 KB (12%)** |
| **L5** | 295.7 KB | `4.5 / 31.0 / 79.6 / 155.3 KB` | 249.5 KB (84%) | 255.8 KB (87%) | 158.3 KB (54%) | **106.5 KB (36%)** | **30.2 KB (10%)** |

- **解码吞吐实测**（纯压缩器层）：`L1` zlib `1.11 ms/reg` vs `Zstd-3` **`0.35 ms/reg`（快 3.2×）**；`L4` zlib `4.39 ms/reg` vs `Zstd-3` **`1.48 ms/reg`（快 3.0×）**。切换 `FaceOnly` / `2×2` 后整区解码将再加速 3×–5×。
- **两个被实测证伪的直觉假设（明确不采纳）**：
  1. **D4 8 对称贴图归约不划算**：`L1` 贴图池本身仅 0.4 KB，每面加 3–4 bit 随机旋转码反而净增体积（34.2 KB > 30.9 KB）；`L3–L5` 因多层地貌融合，80%–92% 的 `4×4` 贴图含 3–5+ 色，D4 仅去重 13%–27%，节省的贴图池几乎被高熵对称码抵消。
  2. **对已位打包 `L0` 砖块加 Zstd 字典不划算**：高熵位图缺少重复结构头，加 64 KB 字典反增 4.8%。
- **实测确认的真正杠杆**：`L2–L5` 的体积大头是 `FaceMapIndex + Maps`（在 `L4–L5` 占 **78%–80%**）。而 `FVoxelSkinField` 本身已原生支持 `MapExtent ∈ {1, 2, 4}`（[`skin.rs:252`](../../../apps/voxel_region/native/voxim_worldgen/src/skin.rs#L252)），仅通过**距离自适应 `MapExtent`**（`L1–L3` 用 `2×2`，`L4–L5+` 用 `1×1 FaceOnly`——仍完整保留每格 6 个独立面材质 ID），即可在**零新 Shader 契约变更**下将 `L2–L3` 压缩 **55%–58%**、`L4–L5` 压缩 **88%–90%**！

#### 实验 C：预制体定义 `.vxpd`（全部 672 份真实青岚 `.vxpd`）

| 编码方案 | 总体积（672 份） | 占现行比例 | 压缩倍率 |
|---|---:|---:|---:|
| 现行未压缩 `.vxpd`（`14 B/微格`） | **40.68 MB** | 100.0% | 1.0× |
| 原始 `.vxpd` + `Zstd-12` | 2.39 MB | 5.9% | 17.0× |
| **`VXPD v5`（局部包围盒相对坐标平面化 + 局部材质调色板）+ `Zstd-12`** | **0.33 MB** | **0.8%** | **123.9×（100% 无损验证通过）** |

---

## 2. 架构总览：三层正交真值叠加（路线 3）

### 2.1 分层数据流与唯一所有权

```mermaid
flowchart TB
  subgraph Immutable["只读世界基底（随 content_version 不可变）"]
    ATLAS["Layer 0：Sekai 宏观蓝图包 (.vxatlas)<br/>256×256 地理瓦片 + 河/湖/路矢量 + 聚落/建筑清单<br/>mmap/LRU 内存上限 ≤ 256 MiB"]
    SYNTH["确定性局部体素合成器 (Rust DirtyCpu NIF)<br/>SekaiSynth(atlas_slice, level, region) -> L0/L1/L2"]
    PARCEL["Layer 1：精修覆盖地块 (.vxparcel)<br/>主城/剧情精修区：16³ 稀疏砖块 (2.1 KB/区)<br/>+ Prefab 实例清单 + 压缩 .vxpd 库"]
    FARPACK["远景粗层打包分片 (L3–L5 Linear Shard)<br/>8×8 XZ 宏块 + Compact CSR + 距离自适应 MapExtent + Zstd"]
  end

  subgraph Cache["可丢弃本地有界磁盘缓存（非真值）"]
    LRU["服务端 L0–L2 有界磁盘 LRU 容器<br/>固定上限 4–16 GB，可随时清空重算"]
  end

  subgraph Dynamic["权威动态世界真值（PostgreSQL @page_format 3）"]
    PG["热工作集 PG：voxel_page_segment + voxel_overlay_log<br/>紧凑二进制（去 Map 反展开）+ Prefab 稀疏 Diff + SET STORAGE EXTERNAL"]
    COLD["冷区归档（对象存储 / Zstd-19 冷包）<br/>超过 T 天未访问且无活动模拟的冷页"]
  end

  subgraph Runtime["VoxelRegion.World 单写者运行时"]
    SUPER["确定性叠加合成：Dynamic PG ＞ Override Parcel ＞ Sekai Synth"]
    MEM["有界内存：World.Cache + DecodedCache + Residency (30s 退页)"]
  end

  subgraph Client["Voxim 客户端"]
    VXPACK["随包远景 .vxpack (L4/L5/L6 自适应)<br/>MapExtent=1 FaceOnly + Zstd"]
    CLICACHE["Saved/VoxelCache<br/>Slab/SQLite WAL 容器 + 后台增量 LRU (≤ 2 GiB)"]
  end

  ATLAS --> SYNTH --> LRU --> SUPER
  PARCEL --> SUPER
  FARPACK --> SUPER
  PG <--> COLD
  PG --> SUPER --> MEM
  MEM -->|HTTP / QUIC VXR-Zstd| Client
  FARPACK -.离线打包.-> VXPACK
```

### 2.2 严格叠加优先级与不变量（SSOT）

对任意空间坐标 `p`（宏格或微格），其最终权威真值由唯一确定性偏序定义：

$$\text{Truth}(p) = \text{DynamicPG}(p) \;\triangleright\; \text{OverrideParcel}(p) \;\triangleright\; \text{SekaiSynth}(p)$$

1. **Layer 0（`SekaiSynth`）**：读取 `p` 所在 `.vxatlas` 瓦片（及邻域光环），由确定性 Rust NIF 合成自然地形、水系河床、地层矿脉、道路表面与程序化野生植被种子。未修改、未覆盖的区域**零永久体素落盘**。
2. **Layer 1（`OverrideParcel`）**：若 `p` 落入已登记的精修覆盖地块（AABB 索引命中，重叠地块按 manifest 显式 `priority` 升序覆盖，拒绝同优先级重叠），以覆盖地块的静态 `16³` 砖块 + 预制体实例清单替代 Layer 0；覆盖地块边界采用 1-cell 显式声明的融合带或精确接缝，且离线打包时同步重算受影响的 `L3–L5` 粗层分片，保证远近景完全一致。
3. **Layer 2（`DynamicPG`）**：玩家在线编辑、战斗破坏、建造、热/液体/灵炁等一切运行时变更只落 PostgreSQL（及冷归档）。缺失行语义保持现行不变量 I4（无行 = 未偏离只读基底；清空恢复基线写显式空值）。
4. **`content_version` 唯一身份推导**：沿用 MD5-64 机制，升级为 `voxim-content-version-md5-64-v4`，输入为：
   - `synth_kernel_identity`（Rust NIF 算法指纹）
   - `atlas_manifest_sha256`（Sekai 蓝图包整体清单哈希）
   - `parcel_manifest_sha256`（精修覆盖地块列表与顺序哈希）
   - 任何一项变化必换 `content_version`，拒绝跨版本混用缓存或旧远景包。

---

## 3. 核心格式与存储引擎规格

### 3.1 Sekai 宏观蓝图瓦片容器（`.vxatlas`）

对接 `sekai` / `sekai-cities-roads` 既有产出契约，将行星/大陆投影为游戏坐标系（Y-up，单位米）下的**只读瓦片化底图包**，严禁整图常驻内存。

#### 目录与文件布局
```text
<world_root>/<content_version>/atlas/
  manifest.json              # 投影参数、world_half_extent_m、px_scale_m (16 或 32)、瓦片尺寸 256、各分片 sha256
  raster/t_<tx>_<tz>.vxa     # 256×256 像素地理瓦片（16 m/px 时单瓦片覆盖 4,096 m × 4,096 m）
  vectors/v_<bx>_<bz>.vxv    # 按 4,096 m 桶切分的河段/湖面多边形/道路样条/海岸线（预拓宽 256 m 检索卤环）
  placements/p_<bx>_<bz>.vxp # 城镇地块边界、CityPlan 骨架与预制体放置清单（不存野生森林逐树坐标）
  col_bounds.vxb             # 紧凑定长二进制列高度边界表（取代 O(E^2) 的 Elixir Map index.etf）
```

#### 单瓦片栅格通道（`.vxa`，`256×256` 像素，分平面差分 + `Zstd-15`）

| 通道 | 类型 | 语义（对应 Sekai 真值源） | 压缩预处理 |
|---|---|---|---|
| `bed_height_m` | `i16`（精度 0.25 m 存定点数 `i16 * 0.25` 或 `i16` 整米 + `u8` 细部） | 地形床面高程（`AtlasTerrainSnapshot`） | 2D Paeth/差分预测 + Zstd |
| `water_surface_m` | `i16`（特殊值 `-32768` = 无水） | 海面 / 湖面 / 河面权威水位 | 差分 + Zstd |
| `water_depth_dm` | `u16` | 水深（分米），区分陆架/深海/河床 | 差分 + Zstd |
| `biome_id` | `u8` | 生物群系与潜在植被带（Whittaker–Ricklefs + 柯本） | 原始平面 + Zstd |
| `strata_id` | `u8` | 表层地质/岩性/矿脉带先验（决定表土与基岩材质） | 原始平面 + Zstd |
| `climate_pack` | `u32`（4×`u8`） | 年均温、年降水、干燥度、坡度/粗糙度权重（驱动局部细节振幅与积雪线） | 分字节平面 + Zstd |
| `detail_flags` | `u8` | 位标志：海岸带、河口、农田、道路掩码、城墙内、精修覆盖区标记 | 原始平面 + Zstd |

- **内存硬上限**：Rust NIF 内部持有一个固定容量的瓦片缓存池（`ATLAS_TILE_CACHE_MB`，默认 **`128 MiB`**，上限 `256 MiB`），采用只读 `mmap` 或 `pread` + LRU 淘汰。无论世界 32 km 还是 256 km，蓝图内存恒定 $\le 256\text{ MiB}$。
- **列边界索引 `col_bounds.vxb`（消灭 `index.etf` 内存炸弹）**：
  - 现行 `baseline/index.etf` 为 Elixir Map（`%{{L, rx, rz} => {hmin, hmax, pmin, pmax}}`），256 km 时会膨胀至数百 MB 堆内存。
  - 新格式改为定长二进制网格文件（每列 **8 字节**：`hmin:i16, hmax:i16, pmin:i16, pmax:i16`），按 `(level, rz, rx)` 线性寻址。即使 256 km 全图 `L1`（$2048^2 = 419$ 万列）也仅占 **32 MB 连续只读二进制**（零 BEAM 堆对象，Rust NIF 直接 `O(1)` 切片寻址），`L3–L5` 更仅占 **2 MB**。

### 3.2 精修覆盖地块容器（`.vxparcel`）与 `.vxpd` v5

用于承载美术/策划手工精修的主城（如青岚主城、如园）、地下城、剧情地标。

1. **目录与叠加索引**：
   - `parcels/manifest.json` 声明每个地块的 `parcel_id`、世界空间 AABB（以 L0 region 对齐）、`priority`、文件哈希。
   - **正交铁律**：地块内**自然/雕刻地形**存 `16³` 稀疏砖块；**建筑、城墙模块、桥梁、树木、道具**严禁烧录进地形体素阵列，一律以 **Prefab 实例记录（85 B/条）** 存入地块实例段。
2. **地形段格式（已由实验 A 验证：`2.11 KB/region`，比现行小 3.17×）**：
   - 仅存 `64³` 核心（不存 1-cell ring）；
   - 按 `4³ = 64` 个 `16³` 砖块组织：`uniform_mask: u64` + 均匀砖块材质表 `u16[]` + 混合砖块局部调色板头 `(bpv ∈ {1,2,4,8}, k: u8, palette: u16[k])` + **Y-major（垂直列优先）**位打包数据 + 整区 `Zstd-15`；
   - 外层采用 `footer-table` 随机定位容器（同 `WorldPackShard`），按 `(rx, ry, rz)` `pread` 定位。
3. **预制体定义库 `.vxpd` v5（已由实验 C 验证：40.68 MB → 0.33 MB，小 123.9×）**：
   - 保持 `DefinitionId = SHA-256(VXPD_v5_bytes)` 内容寻址（旧 v1–v4 兼容解码保留，新发布与打包统一写 v5）；
   - v5 布局：魔数 `"VXPD"` + `ver=5` + 局部包围盒原点 `(min_x, min_y, min_z: i32×3)` + 坐标位宽 `coord_width ∈ {1, 2}` + 局部材质调色板 `u16[k]` + 平面化的相对坐标流 `(dx[], dy[], dz[])` + 材质索引流 `u8[]` + 既有子引用/附件/宏格/表现绑定段 + **`Zstd-12`** 外层压缩。

### 3.3 远景粗层与距离自适应 `MapExtent`（S2 实测精简落地）

#### 1. 为什么 S2 优先采用「距离自适应 `MapExtent` + 保持现行 VXR4–VXR13 + Zlib」而非强塞 `libzstd` 进 UE
在真实 16 km 语料上对比了「不变 VXR4 正文 + 距离自适应 `MapExtent`」分别用 `zlib-6` / `Zstd-3` / `Zstd-15` 的结果：
- `L2 (2×2)`：`zlib-6` 为 **37.5–40.5 KB（−54.1%）**，已优于 `Zstd-3`（41.8 KB）；
- `L3 (2×2)`：`zlib-6` 为 **72.5–80.3 KB（−55.4%）**，已优于 `Zstd-3`（82.7 KB）；
- `L4 (1×1)`：`zlib-6` 为 **43.9 KB（−86.4%）**，原始 map 池从 `523.1 KB → 0.0 KB`，解码从 `53.5 → 11.9 ms`（**快 4.5×**）；
- `L5 (1×1)`：`zlib-6` 为 **36.1 KB（−87.7%）**，原始 map 池从 `507.3 KB → 0.0 KB`，解码从 `45.9 → 10.4 ms`（**快 4.4×**）。

同时查证 UE 5.8 Core（`Compression.h`）仅内置 `NAME_Zlib / NAME_LZ4 / NAME_Gzip / NAME_Oodle`，**不内置 `libzstd`**。遵循极简与 KISS 原则，S2 切片**不向 UE C++ 引入第三方 `libzstd`、不改 VXR4–VXR13 冻结线协议与 Shader**，直接通过双端共享的 `MapExtent` 契约拿到 **−54%～−88% 体积削减 + 1.6×～4.5× 解码加速 + 远景 `FVoxelSkinAtlas` 零占用**。后续仅在 S3/S6 服务端内部离线分片包（`.vxpack`/`.vxparcel`）和 OTP 29 侧使用原生 `:zstd`（或客户端若未来需要更低带宽再评估 UE 原生 `Oodle`）。

#### 2. 距离自适应 `MapExtent` 契约（双端统一，零新 Shader 变更）

| LOD 级别 | 格尺 / 典型视距 | 原 `MapExtent` | **S2 默认 `MapExtent`** | 16 km 真实语料同坐标实测（前 → 后） | 原始 SkinMap 池（前 → 后） | 解码耗时（前 → 后） |
|---|---|---|---|---:|---:|---:|
| **L1** | 2 m / 64–192 m | `2×2` | **`2×2`**（不变） | 21.7 → **21.7 KB（0.0%）** | 0.8 → 0.8 KB | 8.53 → 5.52 ms |
| **L2** | 4 m / 192–450 m | `4×4` | **`2×2`** | 81.8 → **37.5 KB（−54.1%）** | 103.8 → **2.8 KB（37×↓）** | 13.27 → **8.46 ms** |
| **L3** | 8 m / 450–1000 m | `4×4` | **`2×2`** | 162.7 → **72.5 KB（−55.4%）** | 235.3 → **6.8 KB（34.6×↓）** | 25.89 → **13.78 ms** |
| **L4** | 16 m / 1–2 km | `4×4` | **`1×1`（FaceOnly）** | 322.2 → **43.9 KB（−86.4%）** | 523.1 → **0.0 KB（清零）** | 53.48 → **11.94 ms（4.5×↑）** |
| **L5+** | 32 m+ / 2–6 km+ | `4×4` | **`1×1`（FaceOnly）** | 294.2 → **36.1 KB（−87.7%）** | 507.3 → **0.0 KB（清零）** | 45.94 → **10.36 ms（4.4×↑）** |

> **向后兼容与视觉说明**：客户端解码器保留 `VoxelSkinMapMaxExtent = 4`，仍可无损解码旧 `4×4` 历史载荷；`L4/L5` 仍完整保留每格六面独立材质（草顶、土坡、岩壁分离），且因不再带贴图使 `VoxelSurfaceBuilder` greedy 合并率上升、远景实例数与图集压力同步下降。正式合入主干发版前仍保留在 `L_Qinglan` Real-RHI 视口做远景/高空/悬崖定机位视觉复核的门禁。

#### 3. 消灭百万小文件：服务端分层存储 + 客户端缓存容器
- **服务端 `L3..L5`（只读远景基线）**：按 **`8×8` XZ 宏块**打成 `Linear Shard Pack`（`WorldPackShard` 偏移表 + `pread`），64 km 全图 `L3–L5` 仅需 **~100 个打包文件**（原 144 万个零碎文件彻底消失）。
- **服务端 `L0..L2`（合成热缓存）**：`VoxelRegion.Bake` 不再全量预烘 `L1/L2`；改为本地有界磁盘 LRU 容器（`VOXEL_BASELINE_CACHE_GB`，默认 4–8 GB），按需合成后写入，超限时后台按 LRU 淘汰最冷块（支持主城/出生点/信标周边开机预热）。
- **客户端 `Saved/VoxelCache`**：替换现行 [`VoxelRegionFetcher.cpp:227-290`](../../../../Voxim/Source/Voxim/Voxel/Net/VoxelRegionFetcher.cpp#L227-L290) 的“一区一 `.bin` + 主线程启动同步 `FindFiles`”，改为 **单库 SQLite WAL（或定长 Slab 桶 + 轻量内存索引）**，并增加运行期后台增量 LRU 裁剪，严守 `RegionCacheBudgetMB`（2 GiB）上限。
- **客户端 `.vxpack` 打包接线与自适应 `Lasset`**：修复当前 `DefaultGame.ini` 未将 `Content/VoxelWorld/` 纳入打包的缺口；32 km 以下随包 `L4–L5`，64–128 km 随包 `L5–L6`（`L4` 走 CDN 静态缓存），256 km 随包 `L6–L7`。

### 3.4 动态世界 PG `@page_format 3` 与冷热分层

1. **清理 Format 2 历史兼容展开（[`pages.ex:787-804`](../../../apps/voxel_region/lib/voxel_region/world/pages.ex#L787-L804)）**：
   - 升至 `@page_format 3`：不再把 `RefinedSlots`、`EpochChunk` 和 `SkinField` 反展开成 Elixir Map 后再 `term_to_binary`；
   - `base`（segment 20）直接存紧凑 `VXR-Zstd` 字节（从 ~561 KB 降至 **~6–10 KB**）；
   - `refined`（segment 2）在 `16³` 子块内引入**局部 `owner_table` + `mat_table` 调色板编码**（单微槽从 `16 B` 降至 `3 B`，压缩 **5×+**)；下一步再演进为 **Prefab 实例引用 + 稀疏破损 Diff**（未破损预制体不落盘 `refined`，高密度城镇再省 **10×–50×**）。
2. **PostgreSQL 引擎与生命周期治理**：
   - 迁移执行 `ALTER TABLE voxel_page_segment / voxel_overlay_log / voxel_world_globals ALTER COLUMN payload SET STORAGE EXTERNAL`，停止 PG 对已压缩 `bytea` 做无用 pglz/lz4 探测；
   - `rebase_overlay`（[`log.ex:217`](../../../apps/voxel_region/lib/voxel_region/world/log.ex#L217)）改为按**稀疏增量字节 > 紧凑 `base` 字节**触发，取代固定 `4,096` 格阈值；
   - `voxel_identity_locator` 增加销毁后跨 `safe_prefix` 的后台清理；`epochs` 支持周期 `epoch_floor` 归档；魔法 v2 `thermal` 活跃结构按既有计划拆出增量流；
   - **冷页归档**：连续 $T$ 天（默认 30 天）未访问、非信标锚点且 `activity = false` 的冷页按 `4×4` 聚合以 `Zstd-19` 归档至对象存储（S3/MinIO），PG 仅留轻量索引行并定期 `pg_repack` 回收 TOAST 死元组。

---

## 4. 按实测数据修正后的 32–256 km 硬盘与内存预算

代入实验 A/B/C 的**真实测量压缩比**（尤其 `L4–L5 FaceOnly` 达 −89%、`L3 2×2` 达 −58%、`.vxpd` 达 123.9×），实际盘占用比此前理论估算更优：

| 世界尺度 | 服务端永久硬盘<br>（蓝图 + `L3–L5` 包 + 精修区 + 热 PG） | 其中 `L3–L5` 实测外推<br>（`L3:2×2, L4-5:1×1`） | 服务端热缓存盘<br>（`L0–L2` LRU 上限） | 客户端随包 `.vxpack`<br>（`L4–L5 FaceOnly`） | 服务端 RSS<br>（100 / 500 人） | 客户端 RAM |
|---|---:|---:|---:|---:|---:|---:|
| **16 km** | **~0.4 – 0.8 GB** | **~145 MB**（原 410 MB） | 2 GB | **~9 MB**（原 59 MB） | 2–3 / 4–6 GB | ~2.5–3.8 GB |
| **32 km** | **~0.9 – 1.7 GB** | **~580 MB**（原 1.64 GB） | 2–4 GB | **~35 MB**（原 237 MB） | 2–3.5 / 4–7 GB | ~2.5–3.8 GB |
| **64 km** | **~2.8 – 4.5 GB** | **~2.3 GB**（L3 占 2.1 + L4/5 占 0.2 GB） | 4–8 GB | **~140 MB**（原 950 MB） | 2–3.5 / 5–9 GB | ~2.5–3.8 GB |
| **128 km** | **~3.0 – 5.5 GB***<br>（含全图 L3 为 ~11 GB） | L4–L5 仅 **~0.85 GB**<br>（L3 移入冷/缓存） | 4–12 GB | L5–L6 **~55 MB**<br>（L4 走 CDN） | 2.5–4 / 5–10 GB | ~2.5–3.8 GB |
| **256 km** | **~8.5 – 14 GB***<br>（含全图 L3 为 ~42 GB） | L4–L5 仅 **~3.4 GB**<br>（L3 移入冷/缓存） | 8–16 GB | L5–L6 **~220 MB**<br>（或 L6+ ~55 MB） | 2.5–4 / 6–12 GB | ~2.5–3.8 GB |

> **关键发现**：采用 `L4–L5 FaceOnly (1×1)` 后，**哪怕 64 km 全世界的 `L4–L5` 客户端资产包也只有 ~140 MB**（原 950 MB），甚至无需急着上移 `Lasset` 就能轻松打进客户端安装包！

---

## 5. 分阶段可运行切片与最小充分测试矩阵（遵循 `Voxim/Docs/Testing.md`）

按“先低风险解耦、可独立交付、每切片自带证伪测试”原则拆为 6 个正交切片：

| 切片 | 核心交付 | 触及边界 | 最小充分验证（改前红 / 改后绿） |
|---|---|---|---|
| **S1：PG `@page_format 3` + `.vxpd` v5** | 去除 `pages.ex` Map 反展开、`base` 存紧凑载荷、`refined` 加子块局部 owner 调色板、`SET STORAGE EXTERNAL`、`.vxpd` v5 压缩 | 服务端持久化与预制体读写 | ① M2b 读写往返与如园 dump 迁移前后体素/属性/身份位一致断言；② `.vxpd` v1–v4 兼容读 + v5 往返逐格一致且压缩比 ≥ 10×；③ 单 `16³` refined 装页耗时回归。 |
| **S2：距离自适应 `MapExtent`（`L1–L3: 2×2, L4–L5: 1×1`）** | 服务端 Rust `skin.rs` + Elixir `reducer.ex` + 客户端 UE `VoxelSkin.h` / `VoxelLodReduce.cpp` 同步切换自适应 `MapExtent` 并支持 `1×1 FaceOnly` 全局众数归约；零线协议破坏、零 UE 第三方依赖；修复 `FloatingIslandNative` 共享 `skin.rs` 的 `@external_resource` 重建依赖 | `voxel_region`（`voxim_worldgen` + `voxim_floating_island` + `reducer`）+ `Voxim`（`VoxelSkin` + `VoxelLodReduce`） | ① Rust/Elixir/UE 三端 `L0→L5` 逐格归约一致与 `L4/L5 maps_bytes == 0` 断言；② 真实 16 km 语料同坐标前后体积与解码耗时实测；③ UE 无头自动化测试套件回归；④ Real-RHI 远景视觉复核（合入主干发版前门禁）。 |
| **S3：基线容器化 + `L1` 退出强制全图预烘 + `col_bounds.vxb`** | `L3–L5` 改 `8×8` Linear Shard Pack；`L0–L2` 走有界磁盘 LRU 容器；`index.etf` 改为紧凑二进制 `col_bounds.vxb` | `VoxelRegion.GeneratedStore` + `Bake` + `AssetPack` | ① 满预算淘汰后再次读取可确定性重算且 hash 不变；② 启动无需全图 `L1` 文件即过就绪门；③ `col_bounds.vxb` 与旧 `Native.column_bounds` 抽样全等且零 Elixir Map 膨胀。 |
| **S4：客户端 `Saved/VoxelCache` 容器化 + `.vxpack` 打包接线** | 客户端本地缓存改为 SQLite WAL / 定长 Slab + 后台增量 LRU；`DefaultGame.ini` 接入 `.vxpack` 分发 | `Voxim` `VoxelRegionFetcher` + 打包脚本 | ① 单局写入超预算后后台自动淘汰至预算内；② 重启冷/热加载 `unchanged` 命中与坏块拒绝重拉；③ 打包客户端真实冒烟验证 `.vxpack` 离线地平线与首载流量。 |
| **S5：Sekai `.vxatlas` 导出器 + `SekaiSynth` Rust NIF 接入** | Sekai 导出 `256×256` 瓦片 `.vxatlas`；服务端新增 `SekaiStore`（实现与 `GeneratedStore` 同一行为契约）+ `128 MiB` 瓦片 LRU 池 | `sekai` 导出模块 + `apps/voxel_region/native` | ① 同一 `(atlas, region)` 多次/跨线程/跨进程合成位一致；② 连续漫游跨数十瓦片时 NIF 瓦片缓存 RSS 严格 $\le$ 预算；③ 矢量河道/道路跨瓦片边界连续无接缝。 |
| **S6：精修覆盖地块 `.vxparcel` + Prefab 稀疏 Diff + PG 冷归档** | `.vxparcel` 砖块 + 实例清单叠加在 `SekaiSynth` 之上；未受损预制体不展开落盘 `refined`；超期冷页归档对象存储 | `VoxelRegion.World` + `DataService` | ① 三层优先级反例测试（PG > Parcel > Sekai，破坏恢复与重连后一致）；② 重叠同优先级 Parcel 启动显式拒绝；③ 冷页归档→PG 清理→玩家重返自动回捞完整闭环。 |

---

## 6. 进度日志

- **2026-12-08（架构定型与离线实测）**：完成服务端/客户端全链路盘点与用户架构定型（确认采用路线 3：Sekai 宏观蓝图局部合成 + 局部精修覆盖地块）；完成真实 16 km 青岚语料三项无侵入离线压缩与解码基准（实证 `L0` 稀疏砖块 3.17×、`L4–L5 FaceOnly` 8.6–9.8×、`Zstd-3` 解码快 3.0–3.2×、672 份 `.vxpd` 压缩 123.9×，并证伪 D4 对称与砖块字典两项负收益方案）；落盘本架构与格式规格稿。
- **2026-12-08（切片 S1 落地与 WSL Linux 验证）**：在独立工作树分支 `feat/voxel-storage-opt` 完成切片 S1 全部实现：
  - **PG `@page_format 3`（`VXP3` + OTP 29 原生 `:zstd`）**：新增 `VoxelRegion.World.PageCodec`，去除 `pages.ex` 对 `refined` / `epochs` / `base` 的旧 Map 反展开；`refined` 改按 `16³` 子块共享 `owner_table` + `mat_table` 紧凑编码、`epochs` 直接存 10 B/条有序记录、`base` 直接存 `Payload.encode_terrain_body/1` VXR4 地形正文，同时在 `install_globals/2` 与 `decode_unit/2` 前向兼容旧 `@page_format 2`（zlib ETF）库实现零停机平滑升级；新增 PG 迁移 `20261208000001_set_voxel_payload_storage_external.exs` 将三张体素大表 `payload` 设为 `SET STORAGE EXTERNAL`。
  - **`.vxpd` 透明落盘压缩（`VXPZ` v1）**：新增 `VoxelRegion.Prefab.DiskCodec`（包围盒相对坐标平面化 + 局部材质调色板 + `:zstd` level 12）并接入 `world/prefabs.ex`、`world/parcel.ex`、`prefab/catalog.ex`、`prefab.ex`，完全保持原 `VXPD` v1–v4 冻结字节与 `SHA-256` 身份、零线协议改动；在 672 份真实青岚 `.vxpd` 语料上实测 **`40.68 MB → 0.30 MB`（缩小 135.6×，全部逐字节往返一致）**。
  - **WSL Linux（OTP 29.1.2 / Elixir 1.20.5 + PostgreSQL 16）验证**：
    - `apps/mmo_contracts`、`apps/data_service`、`apps/voxel_region` 严格编译 `--warnings-as-errors` 全零警告通过；
    - `apps/voxel_region` 14 个存储/页/预制体/地块测试文件：**118 passed, 0 failed**（含新增 `storage_s1_compact_codec_test.exs`，并显式更新 5 处原 format-2 写入契约测试，同时保留旧 format-2 前向兼容读断言）；
    - `apps/mmo_contracts`（12/12）、`apps/gate_server` 预制体发布（1/1）、`apps/auth_server` 预制体 HTTP + PG 迁移（3/3）、`.github/test_test_scope.py`（11/11）全部通过。
- **2026-12-08（切片 S2 落地、双端验证与真实语料实测）**：在配对工作树分支 `feat/voxel-storage-opt` 完成服务端与客户端 S2 距离自适应 `MapExtent` 落地：
  - **KISS 工程收敛**：结合真实 16 km 语料消融实测与 UE 5.8 Core 查证（UE Core 仅内置 Zlib/LZ4/Gzip/Oodle、不含 `libzstd`），不变 VXR4+Zlib 配合自适应 `MapExtent` 已在所有层级优于 `Zstd-3`；因此 S2 零线协议改动、零 UE 第三方依赖，保留 `VoxelSkinMapMaxExtent = 4` 前向解码兼容。
  - **三端同步**：服务端 Rust [`skin.rs`](../../../apps/voxel_region/native/voxim_worldgen/src/skin.rs)（主世界与浮空岛共用，并补齐 [`floating_island_native.ex`](../../../apps/voxel_region/lib/voxel_region/floating_island_native.ex) 的 `@external_resource` 触发重建）、Elixir [`reducer.ex`](../../../apps/voxel_region/lib/voxel_region/reducer.ex)、客户端 UE [`VoxelSkin.h`](../../../../Voxim/Source/Voxim/Voxel/VoxelSkin.h) 与 [`VoxelLodReduce.cpp`](../../../../Voxim/Source/Voxim/Voxel/Lod/VoxelLodReduce.cpp) 统一为 `L1–L3: 2×2`、`L4–L5: 1×1 FaceOnly`，并修正 `extent == 1` 的全局众数归约路径。
  - **真实 16 km 语料同坐标前后实测**：
    - `L2`：`81.8 → 37.5 KB（−54.1%）`，原始 map 池 `103.8 → 2.8 KB（37×↓）`，解码 `13.27 → 8.46 ms`；
    - `L3`：`162.7 → 72.5 KB（−55.4%）`，原始 map 池 `235.3 → 6.8 KB（34.6×↓）`，解码 `25.89 → 13.78 ms`；
    - `L4`：`322.2 → 43.9 KB（−86.4%）`，原始 map 池 `523.1 → 0.0 KB`，解码 `53.48 → 11.94 ms（4.5×↑）`；
    - `L5`：`294.2 → 36.1 KB（−87.7%）`，原始 map 池 `507.3 → 0.0 KB`，解码 `45.94 → 10.36 ms（4.4×↑）`。
  - **双端自动化验证（全部通过）**：
    - 服务端 WSL Linux：`voxim_worldgen` `cargo test --lib`（8/8）、`voxim_floating_island` `cargo test --lib`（10/10）、`mix compile --warnings-as-errors`（两份 `.so` 均重建）、`voxel_region`（14 个测试文件覆盖 `reducer/reducer_v2/coarse_rebuild/floating_island/generated_store/skin_page/storage_s1/world/damage/canopy/decoded_cache/structure` 合计 **168/168**，并更新 `world_test.exs` L2 稀疏更优后的交付层级断言）、`mmo_contracts` 全量（299/299）、`mix format --check-formatted`、`.github/test_test_scope.py`（11/11）；
    - 客户端 Windows UE 5.8：`VoximEditor Win64 Development` 零错编过；无头 Automation `Voxim.SkinMap/Skin/Lod/LodSource/Net/WorldBake`（79/79）+ `Voxim.LodBoundary/LodHandoff/LodEdit/LodManifest/LodRuntime/WorldGen`（46/46）合计 **125/125 通过**。
  - **验收状态区分**：已实现、已完成双端无头验证与真实语料体积/解码实测；`L_Qinglan` Real-RHI 远景/高空/悬崖定机位视觉对比尚未执行（保留为合入主干前视觉门禁，不用 NullRHI 替代视觉验收）。
- **2026-12-08（切片 S3 落地、16 km 实测与全量校验）**：在工作树 `feat/voxel-storage-opt` 完成服务端基底容器化、列边界二进制索引与 `L0–L2` 退出强制全图预烘：
  - **核心实现**：
    - `VoxelRegion.ColumnBoundsIndex`（[`column_bounds_index.ex`](../../../apps/voxel_region/lib/voxel_region/column_bounds_index.ex)）：`"VXCB"` v1 紧凑二进制索引（`baseline/col_bounds.vxb`，每列 `16 B = 4 × i32-little-signed` 无损覆盖完整高度与 `u16` 省号），以 off-heap refc binary 承载、O(1) `binary_part` 查询、跨进程零拷贝投影；前向兼容旧 `index.etf` 读取；
    - `VoxelRegion.BaselineShard`（[`baseline_shard.ex`](../../../apps/voxel_region/lib/voxel_region/baseline_shard.ex)）：`L3–L5` 按 `8×8` XZ 线性分片打包为 `baseline/shards/L<n>/s_<sx>_<sz>.vxshard`（复用 `MmoContracts.WorldPackShard` `"VXFT"` footer-table + `pread` 随机读 + tmp/rename 原子合写），损坏 shard 显式返回 `:invalid_cache`；
    - `VoxelRegion.BaselineCacheLru`（[`baseline_cache_lru.ex`](../../../apps/voxel_region/lib/voxel_region/baseline_cache_lru.ex)）：ETS 驱动的有界磁盘 LRU（默认 `VOXEL_REGION_BASELINE_CACHE_MB=4096`，90% 迟滞水位，冷重启按 `mtime` 重建，永不淘汰刚发布条目），专管 `level < bake_min_level`（默认 `L0–L2`）的按需在线生成缓存；
    - `GeneratedStore` / `Bake` / `AssetPack` / `WindowSnapshot` / `config/runtime.exs` 接线：默认 `VOXEL_REGION_BAKE_MIN_LEVEL=3`，`Bake` 直接产出 `col_bounds.vxb` 与 `L3–L5` `.vxshard`（无中间松散 `.vxr`、无中间 Elixir Map）；修复 `WindowSnapshot.transport_fields/1` 对 `%ColumnBoundsIndex{}` 结构体的零拷贝透传；同步修复 `collision_source_test.exs` 原有 5 元组快照的已有红灯。
  - **真实 16 km 语料 S3 实测（`scratch/bench_s3_real_corpus.exs`）**：
    - `col_bounds.vxb` vs `index.etf`（21,824 列，0 误差）：磁盘 `571.2 KB → 341.1 KB（−40.3%）`，解码 `8.99 ms → < 0.01 ms`，BEAM 进程堆 **`2,211,360 B → 488 B`（缩小 4,531×，正文常驻 off-heap refc binary）**；
    - 强制基底文件数：**`90,311 → 25`（减少 3,612.4×）**——`L3` 1,913 regions → 16 个 `.vxshard`（均 `pread 407 µs`）、`L4` 328 regions → 4 个 `.vxshard`（`504 µs`）、`L5` 64 regions → 4 个 `.vxshard`（`300 µs`）+ 1 个 `col_bounds.vxb`；
    - S2 + S3 叠加 16 km 强制预烘基线：`3.05 GB / 90,311 文件` → **`~153 MiB / 25 文件`（体积缩小 ~20×、文件数缩小 3,612×）**。
  - **WSL Linux 验证（全部通过）**：
    - 全 umbrella `mix compile --warnings-as-errors` 零警告；
    - `voxel_region` 核心存储/烘焙/碰撞/投影/快照套件（6 个文件，含新增 `storage_s3_baseline_container_test.exs`）：**54/54 通过**；
    - `voxel_region` 驻留/热力学与 `world_server` 拓扑套件（5 个文件）：**24/24 通过**；
    - `mix format --check-formatted` 与 `.github/test_test_scope.py`（11/11）全部通过。
- **2026-12-08（切片 S4 客户端落地与 UE 5.8 验证）**：在客户端工作树 `Voxim` 分支 `feat/voxel-storage-opt` 完成运行期有界磁盘 LRU、原子写盘与 `.vxpack` 打包接线（提交 `edc3c981`）：
  - `FVoxelRegionFetcher`（[`VoxelRegionFetcher.h`](../../../../Voxim/Source/Voxim/Voxel/Net/VoxelRegionFetcher.h) / [`VoxelRegionFetcher.cpp`](../../../../Voxim/Source/Voxim/Voxel/Net/VoxelRegionFetcher.cpp)）：新增 O(1) 双向链表内存 LRU（`FCacheLru`），由启动 `TrimCache()` 初始化并跟踪 `L0..(ResidentLevel-1)` 磁盘副本；网络载荷落盘改原子 `temp + Move`，在 `DrainDecodes` / `DrainWrites` / `Pump` 中增量执行运行期预算淘汰（`MaxRuntimeEvictionsPerPump = 16`，`WaitAll` / `FlushWriteBacks` 确定性排干），缓存命中时 O(1) 提热，永不淘汰常驻层（`>= ResidentLevel`）、在飞 `Pending`/`Writer` 路径或刚写入文件；`AdoptContentVersion` 切换版本时同步重置并清理旧版目录；
  - `Config/DefaultGame.ini` 补齐 `+DirectoriesToAlwaysStageAsNonUFS=(Path="VoxelWorld")`，随包分发 `Content/VoxelWorld/<content_version>/L4-L5.vxpack`；
  - **Windows UE 5.8 验证**：`VoximEditor Win64 Development` 零错编过；无头 Automation `Voxim.Net.+Voxim.WorldBake.` **39/39 通过（0 失败 0 遗漏）**（含新增 `Voxim.Net.RuntimeCacheEnforcesBudgetWithLruAndProtectsHotAndResident`）；`python Scripts/check_runtime_catalog.py` 零错误（`levels=78 parameters=24`）。
- **2026-12-08（切片 S5 落地与 WSL Linux 验证）**：在工作树 `feat/voxel-storage-opt` 完成 Sekai `.vxatlas` 紧凑图集格式、`voxim_sekai_synth` 局部合成 NIF 与 `SekaiStore` 接入（提交 `fff4e780`）：
  - **核心实现**：
    - `VoxelRegion.SekaiAtlas`（[`sekai_atlas.ex`](../../../apps/voxel_region/lib/voxel_region/sekai_atlas.ex)）：`"VXAT"` v1 角点对齐（默认 `1024 m / 8 m → 129×129`、8 平面通道 10 B/采样点 + OTP 29 `:zstd` + 64 位 SHA-256 校验），按 `8×8` 瓦片组封装为 `shards/a_<sx>_<sz>.vxatlas`（复用 `WorldPackShard` + `pread`），运行期由 ETS 有界内存 LRU（默认 `VOXEL_REGION_SEKAI_ATLAS_RAM_MB=128` MiB，off-heap refc binary 零拷贝传入 Rust）托管热瓦片；
    - `voxim_sekai_synth` 独立 Rust crate（[`synth.rs`](../../../apps/voxel_region/native/voxim_sekai_synth/src/synth.rs) + [`sekai_native.ex`](../../../apps/voxel_region/lib/voxel_region/sekai_native.ex)）：复用 `skin.rs` / `noise.rs` / `tree_shapes.rs` 且绝不触碰原主世界 `voxim_worldgen` 内核身份；双线性无接缝插值高程/水面/林密/温湿度，支持有界微起伏（`FLAG_FLATTEN` 城路压平区零微起伏、零树木）、海/湖/坡度河与冰面合成、紧凑 20 B `Profile` + `CAVE`/`VEIN` 八叉树上界剪枝与保守列边界证明；
    - `VoxelRegion.SekaiStore`（[`sekai_store.ex`](../../../apps/voxel_region/lib/voxel_region/sekai_store.ex)）：实现完整 `World` `source` 契约，无缝复用 S3 的 `col_bounds.vxb`、`L3–L5` `.vxshard` 与 `L0–L2` 有界磁盘 LRU，并兼容 `AssetPack`。
  - **WSL Linux 验证（全部通过）**：
    - `voxim_sekai_synth` `cargo test --lib`：**10/10 通过**（0.05s）；
    - `voxel_region` `mix compile --warnings-as-errors` 零警告；`storage_s5_sekai_atlas_synth_test.exs`：**3/3 通过**（覆盖 `.vxat` 编解码与损坏拒绝、ETS 有界内存 LRU 淘汰与无损重载、负坐标跨瓦片零接缝/城路压平/冰湖/沙漠/S3 烘焙+磁盘 LRU 及真实 `VoxelRegion.World` 进程接入，且验证 `voxim_worldgen` 身份未受影响）；
    - `mix format --check-formatted` 与 `.github/test_test_scope.py`（11/11）全部通过。
- **2026-12-08（切片 S6 落地与 WSL Linux + PG 16 验证）**：在工作树 `feat/voxel-storage-opt` 完成静态城市/POI `.vxparcel` 紧凑编码与 PG 冷页两阶段归档：
  - `VoxelRegion.ParcelCodec`（[`parcel_codec.ex`](../../../apps/voxel_region/lib/voxel_region/parcel_codec.ex)）：`"VXPL"` v1 格式，宏格按 `16³` 分砖（整砖同材质仅 3 B，混合砖按局部调色板）、预制体定义复用 S1 `Prefab.DiskCodec`（`VXPZ`）并强校 `SHA-256`、微格细化层复用 S1 `PageCodec.encode_refined/2`、外层 `:zstd`（level 9）+ 64 位 SHA-256 校验；32×32×32 城市地块实测相对原始 ETF 压缩 **> 50×** 且完全无损；
  - `VoxelRegion.PageArchive`（[`page_archive.ex`](../../../apps/voxel_region/lib/voxel_region/page_archive.ex)）+ `DataService.Voxel.PageStore`（[`page_store.ex`](../../../apps/data_service/lib/data_service/voxel/page_store.ex)）：`"VXAR"` v1 两阶段冷页归档（`REPEATABLE READ` 抽样 → 原子落盘并回读验签 → 仅删 `cut_seq <= archive_prefix` 防误删并发新提交）与无损原子回迁；
  - **WSL Linux + PostgreSQL 16 验证（全部通过）**：
    - 全 umbrella `mix compile --warnings-as-errors` 零警告；
    - `storage_s6_parcel_and_archive_test.exs` + `parcel_world_test.exs`：**10/10 通过**（覆盖真实双 `World` 导出 → `.vxparcel` → 安装 → 冷重启、32×32×32 压缩比、真实 PG 16 冷页归档/并发写保护/回迁/损坏拒绝）；
    - `data_service/test/data_service/voxel/`：**5/5 通过**；`mix format --check-formatted` 与 `.github/test_test_scope.py`（11/11）全部通过。
- **2026-12-08（青岚 `L_Qinglan` S1–S4 隔离实跑与 S2 Real-RHI 视觉门禁通过）**：在独立端口（HTTP `24940` / QUIC `24943`）、独立 PG 库（`voxim_storage_s2_test`）与独立目录（`/tmp/storage-s2-qinglan`，不触碰任何既有内测库或进程）跑通 S1–S4 端到端闭环：
  - **部署注记（S2 版本隔离实证）**：原青岚 `worldgen-manifest.json` 钉住的旧 `content_version.identity`（`3b7fb6f35a422623`）被 `GeneratedStore.open/1` 显式拒绝启动，证实 S2 新内核绝不静默混用旧格式缓存；在隔离副本去掉旧 pin 后导出新版本 `4e3884197a1eb247`。
  - **S1–S4 实测指标（真实 16 km 青岚）**：
    - 服务端强制预烘基线（`VOXEL_REGION_BAKE_MIN_LEVEL=3`）：`col_bounds.vxb` **344 KB** + `shards/`（24 个 `L3–L5` `.vxshard`）**151 MB** = **151.3 MB / 25 文件**（对比优化前 `3.05 GB / 90,311 文件`，体积缩小 **20.7×**、文件数缩小 **3,612×**），重启就绪检查仅 **263 ms**；
    - 玩家登录加载全 `L0–L5` 后，服务端按需合成的 `L0/L1/L2` 磁盘缓存仅占 **`544 KB + 2.4 MB + 3.1 MB = 6.0 MB`**（全服务端总基线盘占用 **157.4 MB**）；
    - 客户端 S4 远景包：`L4.vxpack`（1,024 regions / **12.3 MB**）+ `L5.vxpack`（192 regions / **2.57 MB**）= **14.9 MB** 全本地命中，冷登录全 `L0–L5` 网络传输 **9.13 MB**，热登录复用 404 个本地缓存（`9.0 MB`，启动 `TrimCache` 耗时 **5.3 ms**）网络仅传 **0.12 MB**；
    - 全链零错误：`Actual Voxel/Net Error count: 0`、`errors=0 / missing=0 / rejected=0 / holes=0 / dup=0`，`L0–L5` 全部 100% resident & presentable，场景稳定呈现 **913,867** 个 Nanite 实例（`GT = 3.82 ms`）。
  - **Real-RHI 视觉读图验收（D3D12 SM6，`1440×900`，经 `-PrefabApiPort=24999` `/view` + `/capture` 无 UI 截帧并实际读图确认）**：
    - 抓拍并检查 3 组全景帧（存本地 gitignored `Voxim/Captures/StorageS2/`：`01_north_horizon_l0_l5.png`、`02_east_mountains_l1_l5.png`、`03_southwest_coast_ridge.png`），覆盖北向盆地远山、东向山脊墙与西南海岸地平线；
    - 实看结果：`L0` 近景雪阶、`L1–L3`（`2×2` skin）中景山坡/秋色林带与 `L4–L5`（`1×1 FaceOnly` skin）远山轮廓与海平线连续无破洞、无黑块、无 z-fighting 与远景穿帮；注记：按当前世界钟抓拍于冬季暮色（`month=12`），若合入前需补充正午强光对照，可在隔离服设 `VOXIM_TEST_WORLD_CLOCK_OFFSET_S` 复拍。
- **2026-12-08（真实 `sekai` → `.vxatlas` 导出器与 `SekaiStore` / `VoxelRegion.World` 端到端联调通过）**：
  - **正交职责分工（零重复容器代码、零新依赖）**：
    - 在隔离 `sekai` 工作树（分支 `feat/vxatlas-exporter`）新增零新 Cargo 依赖的 [`src/bin/export_vxatlas.rs`](../../../../sekai/src/bin/export_vxatlas.rs)，复用 `AtlasTerrainGenerator` 与 Snyder (1987) 球心投影 `gnomonic_inverse/forward` 将真实行星锚点周围陆地/海洋/湖泊/河道/Whittaker–Ricklefs 群落/气候/岩带导出为角点对齐原始平面瓦片（`tiles/t_<tx>_<tz>.vxatraw` + `export_meta.json`）；
    - 在 `ex_mmo_cluster` 新增 `VoxelRegion.SekaiAtlas.pack_raw_export/3` 与 CLI [`apps/voxel_region/bench/pack_sekai_atlas.exs`](../../../apps/voxel_region/bench/pack_sekai_atlas.exs)，由服务端作为唯一事实源完成 OTP 29 `:zstd` 压缩、SHA-256 校验与 `8×8` `.vxatlas` 分片打包。
  - **真实 16 km × 16 km Sekai Standard 大陆切片端到端实测（`seed=1337`，锚点 `(-37.876°, -69.636°)`，`h_scale=8, v_scale=0.25`）**：
    - `export_vxatlas`：`gen = 3.00 s`、`export = 0.79 s`，产出 `256` 块 `129×129` 瓦片（`4,260,096` 采样点，含 325 万陆地 / 101 万海洋 / 6,201 河道，高程 `-124.3 m ~ +786.4 m`）；
    - `SekaiAtlas.pack_raw_export/3`：**`40.63 MiB → 3.20 MiB`（`12.69×` 压缩，仅 4 个 `.vxatlas` 分片，耗时 `3.2–4.1 s`）**——按面积外推 `64 km` 仅 `~51 MiB`、`256 km` 仅 `~820 MiB`，比设计预算再低 3 倍；
    - `SekaiAtlas` 有界 ETS RAM LRU（4 MiB 严苛上限扫完全部 256 块瓦片）：`peak_ram = 3.97 MiB <= 4.0 MiB`（`live_tiles = 24, evictions = 232`）；
    - `SekaiStore` + 真实 `VoxelRegion.World` 进程：2 km 活跃窗 S3 烘焙 25.2 s；真实地表 `L0 {0, 4, 0}`（`12.2 KB`）冷合成 **`90.7 ms`**、LRU 热命中 **`2.05 ms`**（逐字节一致）；跨瓦片缝 `x = -1..1, z = 0` 查询 `%{-1 => {279, 1}, 0 => {279, 1}, 1 => {279, 1}}`，`|Δy| = 0 m` 严格零接缝。
  - **验证**：`sekai` `cargo test --bin export_vxatlas` **2/2 通过**（零警告）；`ex_mmo_cluster` `mix format --check-formatted`、`mix compile --warnings-as-errors`、`storage_s5_sekai_atlas_synth_test.exs` **4/4 通过**、`.github/test_test_scope.py` **11/11 通过**。
- **2026-12-08（真实 16 km Sekai 切片接入正式运行根并完成 Real-RHI UE 5.8 全地平线实景联调）**：
  - 在 `config/runtime.exs` 与 `VoxelRegion.Application` 接入正交环境变量 `VOXEL_REGION_SEKAI_ATLAS_DIR` / `VOXEL_REGION_SEKAI_EXTENT`，并在应用主进程预先调用 `SekaiAtlas.ensure_tables/0` 与 `SekaiStore.ensure_tables/0` 持有 ETS 缓存表（防短命 Bake 任务退出销表）。
  - 在隔离端口（`24950/24953`）以 `extent=8192` + `VOXEL_REGION_BAKE_MIN_LEVEL=4` 跑通完整 **16 km × 16 km** 真实 Sekai 世界，启动 Real-RHI UE 5.8（D3D12 SM6，`1440×900`，上午 10:30 晴天光照）抓拍并读图核验 4 组实景帧（存本地 gitignored `Voxim/Captures/SekaiPreview/`：`01_sekai16_river_forest_ne.png`、`02_sekai16_mountains_far_ne.png`、`03_sekai16_coast_ocean_sw.png`、`04_sekai16_panorama_west.png`）：
    - 画面表现：近中景真实 Sekai 温带混交林与野花草地、真实 Sekai 河道顺林坡流下、东北远景出现随直减率降温形成的雪顶山脉、西南远景延伸至碧蓝海洋海岸湾；
    - 运行指标：`L0–L5` 全部 100% resident & presentable（**823,001** Nanite 实例，`GT = 3.09 ms`，`Actual Voxel/Net Error count = 0`，无本地 `.vxpack` 下全量网传仅 **7.53 MB**）；
    - 整张 16 km 真实 Sekai 世界服务端总落盘仅 **18.6 MB**（`.vxatlas` 3.3 MB + `col_bounds.vxb` 344 KB + 全图 `L4–L5` `.vxshard` 6.6 MB + 在线按需 `L0–L3` 8.4 MB），相对旧方案 3.05 GB 缩小 **~168×**。
- **2026-12-08（Sekai v2 中尺度起伏 / 河谷曲流增强与 Real-RHI UE 5.8 复拍验收通过）**：针对 v1 实机图中高坡过缓与 Voronoi 直线河段偏直的反馈，按系统正交分工完成升级：
  - `voxim_sekai_synth`（[`synth.rs`](../../../apps/voxel_region/native/voxim_sekai_synth/src/synth.rs)）：新增 `FLAG_VALLEY = 1 << 5` 与水体/河谷双线性衰减 `valley_damp`；抽取单一事实源 `relief_amplitudes/3` 供 `column_height` 与 `column_bounds` 共用，在海岸以上平滑叠加两阶丘陵波（`220 m / 92 m`，`±12–30 m`）与 Musgrave (1989) 山脊锐化（`360 m / 145 m`，`±27 m`），城路压平区与河谷内零扰动且列边界 100% 保守；新增 `140 m` 林间草地空窗并把裸岩陡坡阈值从 `slope >= 5` 降至 `slope >= 4`。
  - `sekai` 导出器（[`export_vxatlas.rs`](../../../../sekai/src/bin/export_vxatlas.rs)）：依据 Leopold & Wolman (1960) 河谷曲流几何新增端点钉死（`sin(πt)` 包络零交汇断口）的 `meander_polyline`（河谷尺度波长 `420–1400 m`、振幅 `0.22×波长`）与 U 型河谷下切（`valley_half_width = 4.5×half_width`，写 `FLAG_VALLEY`）；以 `h_scale=6.0, v_scale=0.65` 重导 16 km 真实切片（高程 `-235.5 m ~ +1776.9 m`，`8,856` 曲流河道采样点，`.vxatlas = 4.53 MiB`）。
  - **Real-RHI UE 5.8 复拍读图验收（D3D12 SM6，`1440×900`，上午 10:30 晴天，严格 `3×3×3` `M1 ready sent=1`）**：
    - 抓拍并读图核验 4 组帧（存本地 gitignored `Voxim/Captures/SekaiPreviewV2/`：`01_sekai_v2_close_hills_glades.png`、`02_sekai_v2_meander_river_ne.png`、`03_sekai_v2_mountains_far_ne.png`、`04_sekai_v2_coast_ocean_sw.png`）；
    - 实看结果：近景 1 m L0 野花草阶直抵灰蓝裸岩陡壁，中景丘陵起伏、林间空地、山谷陡坡与雪顶远山（1.78 km）层次显著拉开，河谷呈自然 S 弯下切，西南远眺云层与碧海海岸清晰完整；
    - 运行指标：`M1 ready sent=1`、`LogVoxim: Error = 0`、`L0–L5` 全部 100% resident & presentable（**773,210** Nanite 实例，`GT = 3.45 ms`，`holes=0 / dup=0 / errors=0 / missing=0 / rejected=0`，冷网传 **8.55 MB**）；服务端总落盘 **21.1 MB**（`.vxatlas` 4.6 MB + `col_bounds.vxb` 344 KB + 全图 `L4–L5` shards 8.1 MB + 按需 `L0–L3` 8.1 MB）。
    - 已知局限（诚实记录）：高落差山地河道在立方体体素上仍呈离散水阶（平滑瀑布/急流属后续水体表现层范围）；16 km 预览切片外角可见世界边界（正式 64–256 km 切片边界远超 L5 的 6 km 视距）。
- **2026-12-09（三仓 Rebase 空岛最新主线 + 方案 B Galaxia S2 真实迁移与全量回归验收通过）**：
  - 三仓隔离工作树零冲突 rebase 至空岛合入后的最新主线（`ex_mmo_cluster` 丢弃过时格式提交 `7e1d3e19`，8 个实质提交与空岛 0 文件重叠；`Voxim` 与 `sekai` 0 文件重叠）。
  - **方案 B（空岛 Galaxia 共用 S2 `skin.rs` 并迁移存量包）实测验收**：
    - `voxim_floating_island` 随新 S2 `skin.rs` 升至 `cv=0455a2cbeb3edd1e`（原 `65070412a59906e7`）；更新 `Voxim` 的 `Docs/Prefab/tools/galaxia_capital/compact_galaxia_bundle.exs` 自动识别跨内核升级、跳过旧 `content_version` 基线文件、执行 `World.rebuild_coarse` 并压实回检；
    - 对真实 **68.45 MB** Galaxia 生产包（`/tmp/galaxia-qinglan-bundle/galaxia` → `/tmp/galaxia-qinglan-bundle-s2/galaxia`）实跑完成：`canonical_equal=true`（全部 **654 个 L0 region**、**9,846 个预制体实例**、**86,846 个附着物**、`3` 座信标及 Option A 免调谐 100% 无损保留，`seq 1049 → 1050`，`coarse_cells=404,450`）；
    - 磁盘体积实降：**`pages.etf` `42.34 MB → 20.44 MB`（−51.7%），整包 `68.45 MB → 29.96 MB`（−56.2%）**；
    - 独立进程 `--verify-only` 冷启校验通过：冷启 `VmRSS = 220.0 MiB / VmHWM = 233.8 MiB`，大教堂 27-region 碰撞窗 `beam_total_mb = 868.1 MB`、`VmRSS = 1335.0 MiB`、`VmHWM = 1526.0 MiB`（注意离线 `World.rebuild_coarse` 需在构建机执行，不在 8 GB 生产机运行）。
  - **全量回归门禁**：`ex_mmo_cluster` `mix compile --warnings-as-errors` 零警告、`voxim_worldgen` 8/8、`voxim_sekai_synth` 11/11、`voxel_region` S1–S6 + 浮空岛 11/11、`world_server` 浮空岛全绿、`scene_server` 传送 8/8、`.github/test_test_scope.py` 11/11；`Voxim` `Build.bat VoximEditor Win64 Development` 17/17 成功、`Voxim.Skin + Voxim.SkinMap` 20/20、`Voxim.Net` S4 LRU 2/2 全绿；`sekai` `cargo test --bin export_vxatlas` 3/3 全绿。
- **2026-12-14（Sekai → Voxim 全地形要素补齐：复用 Sekai LOD 微地形 + 平面水文精化 + `.vxat` v2 + 矢量/放置桶 + 3D 地下要素）**：
  - **LOD 与区域精化正交收敛（DRY / SSOT）**：将 Sekai 展示层已有的 [`AtlasMicroDetail`](../../../../sekai/src/world/natural/atlas_micro_detail.rs)（零偏置 Musgrave 锐脊微地形 + 连续湖岸掩码 + Daly 1994 / Roe 2005 地形降水与 ISA 直减率降温降尺度）抽至 `sekai::world::natural` 作为唯一事实源，同时服务 UI 展示与 [`export_vxatlas.rs`](../../../../sekai/src/bin/export_vxatlas.rs)；在其细化床面上补齐展示 LOD 不具备的确定性平面水文精化（上游→下游主干河严格单调不增水面曲线 + Barnes 2014 Priority-Flood & O'Callaghan–Mark 1984 D8 次级支流溪涧 `FLAG_CREEK`）。
  - **坐标系与桥接全补齐**：
    - 统一 `export_vxatlas.rs` 投影为 Voxim 规范 **`+X=东, +Z=南` + `--heading-deg`**（与 `site_climatology::SiteFootprint` / `GeoAnchor` 完全同源，修复原 `+Z=北` 南北镜像偏差，并将地理配准元数据持久化进 `manifest.json`）；
    - 升级 `.vxat` 至 **v2（12 B/采样点，完全前向兼容 v1 10 B/点）**：新增 `mineral_pack`（Sekai 9 类成矿环境场 + 矿床热点映射的矿种亲和 0..7 与品位 0..15）与 `subsurface_pack`（喀斯特孔隙度 0..15 + 次瓦片微起伏权重 0..15，避免与 `AtlasMicroDetail` 重复叠加 220m/360m 丘陵），扩充 6 类全岩性（9..14）、16 类生态群落（新增冰川/永冻、淡水湿地荷塘、内流盐碱滩、东方竹/松/桃/柳林、浅海大陆架、火山高地）及 `FLAG_ROAD` / `FLAG_CREEK`；
    - 接入 Sekai 人文地理（聚落台地 `FLAG_FLATTEN`、三级城际官道 `FLAG_FLATTEN | FLAG_ROAD`、港口与山口、M5 地名），导出并由 [`sekai_atlas.ex`](../../../apps/voxel_region/lib/voxel_region/sekai_atlas.ex) 以 `:zstd` + 64 位 SHA-256 打包为 `vectors/v_<bx>_<bz>.vxv` 与 `placements/p_<bx>_<bz>.vxp`（纳入图集 `fingerprint`，提供 `fetch_vectors_for_box/3` 与 `fetch_placements_for_box/3` 显式校验读接口）。
  - **`voxim_sekai_synth` 3D 与扩展材质补齐（[`synth.rs`](../../../apps/voxel_region/native/voxim_sekai_synth/src/synth.rs)）**：同时兼容 v1/v2 瓦片；移植受喀斯特孔隙度调制的地表自然洞口 `Entrance`（禁穿水面/城路/冰川）；按 `mineral_pack` 驱动贫/中/富铜矿（`89/16/90`）、煤/铁/金/灵炁石（`91`）/萤石及火山深层岩浆腔（`lava=22`）；支持官道鹅卵石/夯土路面（`79/81`）、8 树种（含柳/松/竹/桃）、湿地荷花/荷叶（`65/73`）与岩苔（`72`），并保持 `column_bounds` / `classify_region` / 八叉树剪枝严格保守。
  - **自动化与真实端到端验证（全部通过）**：
    - `sekai`：`cargo test --lib atlas_micro_detail`（3/3）+ `cargo test --bin export_vxatlas`（5/5，覆盖 `+X=东/+Z=南` 与 `heading` 对合、单调河面、D8 溪涧、扩展群落/岩性）；
    - WSL Linux（OTP 29 / Elixir 1.20.5）：`voxim_sekai_synth` `cargo test --lib`（**12/12**，零警告）、`voxel_region` `storage_s5_sekai_atlas_synth_test.exs`（**5/5**，含 v1 兼容与 v2 12 B/点 + 矢量/放置桶损坏拒绝 + 官道/冰川/矿脉合成）、`mix format --check-formatted` 通过；
    - 真实 8 km × 8 km Sekai Standard v2 切片端到端实测（`seed=1337, h_scale=16, v_scale=0.65, heading=15°`，锚点 `(-36.445°, -176.464°)`）：`export_vxatlas` 生成 `1952 ms` + 导出 `407 ms`；`SekaiAtlas.pack_raw_export` `12.19 MiB → 2.27 MiB`（`5.36×`），打包 `4` 个矢量/放置桶（`6` 条单调主干河、`78` 条精化 D8 支流溪涧、`12` 条城际官道、`1` 座实名聚落「伊斯哈斯」）；`SekaiStore` 烘焙与地表 L0 合成跨瓦片缝 `seam_y={9, 9, 9}` 零接缝，实测产出鹅卵石官道(`79`)与花岗岩基岩(`12`)。
  - **验证边界声明**：以上覆盖单元、模块集成与 WSL Linux 服务端真实端到端闭环；UE 5.8 客户端 Real-RHI 实景视觉验收尚未对新 v2 切片重拍。
- **2026-12-14（平面物理精化三道闭环补齐：2D 岸线连通复核 + Fastscape 隐式流功侵蚀 + 父格元零偏置校准）**：
  - 在 [`export_vxatlas.rs`](../../../../sekai/src/bin/export_vxatlas.rs) 平面采样之后、主干河与 D8 溪涧之前新增三道正交物理精化（新增 `--no-erosion` 开关，并在 `export_meta.json` 落盘 `physics_report` 守恒与单调审计报告）：
    1. **2D 岸线连通洪水复核（`repair_planar_water_connectivity`，NOAA 2017 / Sekai R3 同源原则）**：4-邻域 BFS 从域边界与核心海盆深水格复核海洋连通性，清除微地形切出的孤立负高程死海洼并连通自然海湾；对湖泊做 4-邻域连通片复核清除 1..3 格伪湖坑。
    2. **轻量局部水力侵蚀（`apply_stream_power_erosion`，Braun & Willett 2013 Fastscape 隐式 `n = 1` 流功方程 + Culling 1960 坡面扩散，按 Perron–Dietrich–Kirchner 2008 佩克莱数配比并在河道内衰减扩散）**：3 轮无条件稳定 O(N) 下切 + 温和坡面扩散，严守干地不破海岸、封闭低于海平面干洼地不触发下界冲突，随后主干河与 D8 溪涧直接落在侵蚀成型的冲沟底。
    3. **父格元零偏置校准与硬审计（`calibrate_parent_cell_bias` / `measure_parent_cell_bias` / `count_*_monotonic_violations`）**：按离海高度平滑权重（岸线 0 m 处权重为 0 严守海岸线不动）将每个 Sekai 父格元干地均高拉回宏观真值 `macro_bed_m`，并在导出末尾硬审计全图河道/溪涧单调性。
  - **实测与验证（全通过）**：
    - `sekai` `cargo test --bin export_vxatlas`：**13/13 通过（0.03s，零警告）**（含新增 3 项物理反例测试：2D 孤立海洼/湖坑清理与海湾连通、Fastscape 谷底下切+低于海平面封闭干洼地保护、父格元零偏置校准不移岸线）；
    - 真实 8 km × 8 km 海岸+山地切片实测（`seed=1337, lat=-37.876°, lon=-69.636°, h_scale=12, v_scale=0.65, heading=15°`）：`gen=2018 ms`、`export=944 ms`，清理 **`5,318` 处孤立海岸伪水洼**，Fastscape 平均下切 **`1.00 m`** / 最大 **`18.20 m`**，父格元干地平均高程偏差 **`39.61 m → 28.27 m`**，主干河/溪涧单调违例 **`0 / 0`**；
    - WSL Linux `pack_sekai_atlas.exs` 打包通过：`64` 瓦片 / `4` 分片 / `4` 矢量桶 = **`2.31 MiB`（`1103 ms`）**。
