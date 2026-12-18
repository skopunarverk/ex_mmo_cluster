# 挖掘手感与工具分层闭环决策稿（2026-12-18）

> **状态**：实施中（2026-12-18）  
> **分类**：全局系统功能（玩法闭环 P4 · 挖掘手感与采掘硬度分层）  
> **上游真相源**：`AGENTS.md` §2 铁律 1/4/7/9、`../Voxim/Docs/Items.md`、`../Voxim/Docs/VFX/Orthogonal-Effects.md`、`../Voxim/Docs/Testing.md`

---

## 1. 目标与边界

紧接「地脉透视」落地后的真实采矿链路，在不修改线协议（保持 Hello 70、零新控制帧、不动 G0 冻结样本）的前提下，一次性补齐两个体验断点：

1. **服务端与清岚发布目录：修复乘数哨兵漏洞 + 落盘五档采掘硬度分层**
   - **修复 `heat_resistance_kelvin = 1_000_000` 乘数失控漏洞**：玄武岩（`13`）与屋面（`48`）带有不可熔哨兵值 `1_000_000 K`，此前 `MmoContracts.Items.material_multiplier/1` 与客户端 `VoximCraftPanel.cpp` 未设物理上限，导致玄武岩镐威力飙升至 `920.5`（11 倍于铜精锻镐）。双端统一封顶于 `2500.0 K`（石镐 `36.0`、玄武岩镐 `46.0`、铜精锻镐 `79.1`、电阻合金镐 `80.0`）。
   - **五档采掘硬度与血量分层**（严格复用既有唯一权威公式 `damage = max(0, power - defense) * multiplier` 与 `:ineffective_tool`，不新增协议或特权字段，不改冻结 Playable 基础样本 `d895178a…json`）：
     - **软土/表层**（`1..8`：草/雪/沙/土/砾石/黏土）：`hp=50, def=2`（徒手 2 击 / 1.0 s，铜镐 1 击）
     - **木质**（`19, 49`：原木/深色木板）：`hp=70, def=2`（徒手 2 击）
     - **常见岩层与煤矿**（`9..12, 14, 15`：砂岩/石灰/石头/花岗/大理/煤）：`hp=100, def=10`（徒手 5 击，石镐 4 击，铜镐 2 击）
     - **坚岩与初阶铜矿**（`13, 16, 89`：玄武岩/铜精矿/贫铜矿）：`hp=120, def=16`（徒手 9 击，石镐 6 击，铜镐 2 击）
     - **深层铁矿与富铜**（`17, 90`：铁矿石/富铜矿）：`hp=160, def=24`（徒手 27 击，石镐 14 击，铜镐 3 击）
     - **深层珍稀与锻造金属**（`18, 23, 24, 40`：金矿/荧光石/铜/电阻合金）：`hp=200, def=32`（徒手 `0` 伤拒单 `:ineffective_tool` 催生换镐，石镐可慢凿，铜镐 5 击 / 2.5 s）
     - 锚心石 `88` 保持 `multiplier = 0`（不可破坏）不变。

2. **客户端：硬度不足读数 + 方块 5 阶段破损裂纹 Overlay + 真实贴图体素碎屑**
   - **硬度不足可读提示**：双端共享同一采掘威力推导公式（`DeriveItemMiningPower`）；瞄准可采掘方块且当前有效镐威力 `<= Material.Defense` 时，`TargetCard` 直接标明 `硬度不足 · 需石镐` / `硬度不足 · 需精锻镐`；收到服务端 `ineffective_tool` 拒绝时提示 `工具硬度不足：需要更高阶矿镐`。
   - **方块 5 阶段破损裂纹 Overlay（`FVoxelDamageCrackDisplay` + `M_VoxelDamageCrack.uasset`）**：
     - 纯派生自权威 `Client->Damage()`（`FVoxelDamageStore` 中确认 `0 < Hp < MaxHp` 且仍驻留的宏格/微格），单一个无碰撞 `UInstancedStaticMeshComponent`（`1.006 m` 略外扩防 Z-fighting）。
     - `M_VoxelDamageCrack.uasset`（`BLEND_Masked`、`MSM_Unlit`、像素级锐利锯齿体素裂纹，零模糊 Alpha），由 `PerInstanceCustomData(0)` 驱动 **1..5 阶段渐进扩裂**；方块挖破、替换、移出驻留或断线立即清零；本人与远端玩家敲击统一可见。
   - **受击碎屑与挖破飞散体素块（`FVoxelMiningDebrisDisplay` + `M_VoxelMiningDebris.uasset`）**：
     - 挂载在 `AVoxelWorldActor::ApplyLogTransaction` 紧邻 `Audio->PlayTransaction` 的唯一权威操作入口，仅消费权威 `Op.Kind == 0`（Hit 敲击，7 粒 0.08–0.13 m 碎屑）与 `Op.Kind == 1`（Dig 挖破，18 粒 0.12–0.21 m 爆散碎块），绝不乐观预测。
     - 单一个池化 `UInstancedStaticMeshComponent`（硬上限 `256` 实例，零逐次 Actor 分配），材质 `M_VoxelMiningDebris.uasset`（`BLEND_Opaque`、`DefaultLit`）直接按 `PerInstanceCustomData(0) * 3 + 1` 采样现有 276 层 `T_VoxelSurfaceArray`，每粒翻滚碎屑均自带真实方块材质贴图与光照，并遵循 `Orthogonal-Effects.md §2.2` 的 **`0 → targetSize → 0` 缩放包络**（零 Alpha 淡隐）。

---

## 2. 验证矩阵（遵循 `Voxim/Docs/Testing.md`）

- **服务端（WSL Linux，OTP 29 / Elixir 1.20.5）**：
  - `mmo_contracts`：`items_test.exs` 覆盖玄武岩 `1_000_000 K` 乘数封顶反例（从 920.5 收敛至 46.0）与铜镐/石镐顺序单调。
  - `voxel_region`：`verify_pack.exs` 重建并验证清岚 `properties.json` 全部五档硬度参数、徒手敲金矿返回 `:ineffective_tool`、石镐可敲动、铜镐 5 击破金矿与 3 击破铁矿、锚心石保持不可破坏；回归 `world_items_and_licenses_test.exs` 与 `scene_server` `beacon_travel_test.exs`。
- **客户端（Windows UE 5.8 + Rust 1.98.0）**：
  - 无头作者化脚本 `Docs/VFX/author_mining_feel_assets.py` 生成并校验 `M_VoxelDamageCrack.uasset`、`M_VoxelMiningDebris.uasset` 与 `DA_VoxelGameplayConfig.uasset` 接线。
  - Automation 回归：新增 `Voxim.GameplayLoop.MiningFeelAndTiers` 覆盖玄武岩乘数封顶、硬度不足提示、`FVoxelDamageCrackDisplay` 5 阶段量化与退休清零、`FVoxelMiningDebrisDisplay` Hit/Dig 生成、缩放包络、256 池上限与断线清空；连同全套 `Voxim.GameplayLoop+Voxim.M1.Codec+Voxim.Inventory+Voxim.Map+Voxim.Interaction.Holdable+Voxim.Targeting+Voxim.Equipment` 全绿。
  - **D3D12 实机录屏**：青岚雪地实拍 ① 徒手敲金矿弹出“硬度不足”拒绝与 `TargetCard` 提示；② 连续敲击石头/铜矿呈现 1→5 阶段锐利体素裂纹 + 真实贴图翻滚碎屑 + 挖破瞬间碎块爆散。
