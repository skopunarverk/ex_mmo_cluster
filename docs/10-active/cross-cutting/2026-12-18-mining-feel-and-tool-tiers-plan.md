# 挖掘手感与工具分层闭环决策稿（2026-12-18）

> **状态**：已完成（2026-12-18，含独立审查整改与冷缓存实机复验）  
> **分类**：全局系统功能（玩法闭环 P4 · 挖掘手感与采掘硬度分层）  
> **上游真相源**：`AGENTS.md` §2 铁律 1/4/7/9、`../Voxim/Docs/Items.md`、`../Voxim/Docs/VFX/Orthogonal-Effects.md`、`../Voxim/Docs/Testing.md`

---

## 1. 目标与边界

紧接「地脉透视」落地后的真实采矿链路，在不修改线协议（保持既有线协议、零新控制帧、不动 G0 冻结样本）的前提下，一次性补齐两个体验断点：

1. **服务端与清岚发布目录：修复乘数哨兵漏洞 + 落盘五档采掘硬度分层**
   - **修复 `heat_resistance_kelvin = 1_000_000` 乘数失控漏洞**：玄武岩（`13`）与屋面（`48`）带有不可熔哨兵值 `1_000_000 K`，此前 `MmoContracts.Items.material_multiplier/1` 与客户端 `VoximCraftPanel.cpp` 未设物理上限，导致玄武岩镐威力飙升至 `920.5`（11 倍于铜精锻镐）。双端统一封顶于 `2500.0 K`（石镐 `36.0`、玄武岩镐 `46.0`、铜精锻镐 `79.1`、电阻合金镐 `80.0`）。
   - **五档采掘硬度与血量分层**（严格复用既有唯一权威公式 `damage = max(0, power - defense) * multiplier` 与 `:ineffective_tool`，不新增协议或特权字段，不改冻结 Playable 基础样本 `d895178a…json`）：
     - **软土/表层**（`1..8`：草/雪/沙/土/砾石/黏土）：`hp=50, def=2`（徒手 2 击 / 1.0 s，铜镐 1 击）
     - **木质**（`19, 49`：原木/深色木板）：`hp=70, def=2`（徒手 3 击 / 1.5 s）
     - **常见岩层与煤矿**（`9..12, 14, 15`：砂岩/石灰/石头/花岗/大理/煤）：`hp=100, def=10`（徒手 5 击，石镐 4 击，铜镐 2 击）
     - **坚岩与初阶铜矿**（`13, 16, 89`：玄武岩/铜精矿/贫铜矿）：`hp=120, def=16`（徒手 9 击，石镐 6 击，铜镐 2 击）
     - **深层铁矿与富铜**（`17, 90`：铁矿石/富铜矿）：`hp=160, def=24`（徒手 27 击，石镐 14 击，铜镐 3 击）
     - **深层珍稀与锻造金属**（`18, 23, 24, 40`：金矿/荧光石/铜/电阻合金）：`hp=200, def=32`（徒手 `0` 伤拒单 `:ineffective_tool` 催生换镐，石镐可慢凿，铜镐 5 击 / 2.5 s）
     - 锚心石 `88` 保持 `multiplier = 0`（不可破坏）不变。

2. **客户端：硬度不足读数 + 方块 5 阶段破损裂纹 Overlay + 真实贴图体素碎屑**
   - **硬度不足可读提示**：双端共享同一材料乘数公式（`MaterialStrengthMultiplier`）与权威采掘威力（`EffectiveMiningPower`）；`MiningHardnessReadout` 动态扫描目录中全部 `category == "tool"` 设计的实际可达威力区间（零硬编码 ID/魔数），当准星方块可采掘且当前有效威力 `<= Material.Defense` 时在 `TargetCard` 展示 `硬度不足 · 需石镐或精锻镐` / `硬度不足 · 需金属精锻镐` / `硬度不足 · 当前目录无可采掘矿镐`；收到服务端 `:ineffective_tool` 拒收时按发包记录的 `LastAttackMaterial` 提示 `无法采掘：<硬度提示>`。
   - **方块 5 阶段破损裂纹 Overlay（`FVoxelDamageCrackDisplay` + `M_VoxelDamageCrack.uasset`）**：
     - 纯派生自权威 `Client->Damage()`（`FVoxelDamageStore` 中确认 `0 < Hp < MaxHp` 且仍驻留的宏格/微格），单一个无碰撞 `UInstancedStaticMeshComponent`（宏格 `1.006 m` / 微格 `1/8 + 0.004 m` 防 Z-fighting）。
     - `M_VoxelDamageCrack.uasset`（`BLEND_Masked`、`MSM_DEFAULT_LIT` 极暗无高光、`32×32` 细锯齿折线体素裂纹，零模糊 Alpha），由 `PerInstanceCustomData(0)` 驱动 **1..5 阶段渐进扩裂**；建连即预热着色器与 D3D12 ISM PSO，未就绪时不叠加默认棋盘格，方块挖破、替换、移出驻留、切场或断线立即清零。
   - **受击碎屑与挖破飞散体素块（`FVoxelMiningDebrisDisplay` + `M_VoxelMiningDebris.uasset`）**：
     - 挂载在 `AVoxelWorldActor::ApplyLogTransaction` 紧邻 `Audio->PlayTransaction` 的唯一权威操作入口，仅消费权威 `Op.Kind == 0`（宏格 7 粒 `0.10–0.15 m` 外表面壳层飞溅碎屑；微格 4 粒 `0.024–0.038 m`）与 `Op.Kind == 1`（宏格 18 粒 `0.13–0.21 m` 爆散碎块；微格 8 粒 `0.032–0.052 m`），绝不乐观预测。
     - 单一个池化 `UInstancedStaticMeshComponent`（硬上限 `256` 实例，保序紧凑回收确保满池严格淘汰最老碎屑），材质 `M_VoxelMiningDebris.uasset`（`BLEND_Opaque`、`MSM_DEFAULT_LIT`）直接按 `PerInstanceCustomData(0) * 3 + 1` 采样现有 276 层 `T_VoxelSurfaceArray`，并遵循 `Orthogonal-Effects.md §2.2` 的 **`0 → targetSize → 0` 缩放包络**（零 Alpha 淡隐）。

---

## 2. 验证矩阵（遵循 `Voxim/Docs/Testing.md`）

- **服务端（WSL Linux，OTP 29 / Elixir 1.20.5）**：
  - `mmo_contracts`：`items_test.exs` 覆盖玄武岩 `1_000_000 K` 乘数封顶反例（从 920.5 收敛至 46.0）与铜镐/石镐顺序单调。
  - `voxel_region`：`verify_pack.exs` 重建并验证清岚 `properties.json` 全部五档硬度参数、徒手敲金矿返回 `:ineffective_tool`、石镐可敲动、铜镐 5 击破金矿与 3 击破铁矿、锚心石保持不可破坏；回归 `world_items_and_licenses_test.exs` 与 `scene_server` `beacon_travel_test.exs`。
- **客户端（Windows UE 5.8 + Rust 1.98.0）**：
  - 无头作者化脚本 `Docs/VFX/author_mining_feel_assets.py` 生成并校验 `M_VoxelDamageCrack.uasset`、`M_VoxelMiningDebris.uasset` 与 `DA_VoxelGameplayConfig.uasset` 接线。
  - Automation 回归：`Voxim.GameplayLoop.MiningFeelAndTiers` 覆盖玄武岩乘数封顶、动态工具目录硬度提示（含玄武岩镐区间与超上限材料）、`FVoxelDamageCrackDisplay` 实例生命周期（异步 `Catalog` 晚到补绘、宏/微格缩放与自定义数据、方块替换/挖破退休清零、切场 `Reset(nullptr)`）、`FVoxelMiningDebrisDisplay` 宏/微格 Hit/Dig 生成、缩放包络、FIFO 满池淘汰最老碎屑与断线清空；连同全套 `Voxim.GameplayLoop+Voxim.M1.Codec+Voxim.Inventory+Voxim.Map+Voxim.Interaction.Holdable+Voxim.Targeting+Voxim.Equipment` 全绿。
  - **D3D12 实机录屏**：青岚雪地冷缓存实拍 ① 徒手敲金矿弹出 `无法采掘：硬度不足 · 需石镐或精锻镐` 与 `TargetCard` 提示；② 第 1 击即零灰棋盘格闪烁，连续 5 击石头呈现 1→5 阶段暗色裂纹 + 真实石材贴图碎屑 + 18 块爆散；③ 装备铜精锻镐后 5 击破金矿与金矿斑碎块爆散。
