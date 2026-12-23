# 显式单包 InfoWave 远程显现与施法取点统一 · 决策稿

> **分类**：跨仓库全局系统设计决策稿（`ex_mmo_cluster` + 同级 `../Voxim`）。
> **状态**：**双仓实现与三轮独立 `xhigh` 复审已通过（ACCEPT，2026-12-23）**。经主控统筹与 Codex `gpt-6.3-astra`（`high` 实现 / `xhigh` 独立审查）完成服务端、Voxim 客户端与目录 v6（`b5e443d0017cc20216fc5b585e8ae32c69389f24a946f804ce27707f52bded05`）收口，严格遵守 `AGENTS.md`（极简哲学、禁止过度防御、正交、SSOT）与 `../Voxim/Docs/Testing.md`。
> **上游依据**：
> - TheWorldBook 卷一正典：`WB-PROP-magic-substrate-v5`、`WB-PROP-infowave-capacity-v4`、`WB-PROP-magic-nonmechanical-penetration-bounds-v4`（[`chapter4.typ`](../../../../TheWorldBook/src/Volume1_WorldBasics/chapters/Chapter4_ObservableLaws/chapter4.typ) `== 远程投送的容量`）
> - 字形组合游戏设计：[`2026-11-19-glyph-composition-game-design.md`](../../../../TheWorldBook/docs/2026-11-19-glyph-composition-game-design.md) §2.3、§3.3 T6、§5.1、§12.2 P3、§13
> - 现行运行时边界：[`docs/00-current-truth/design/server/voxim-runtime.md`](../../00-current-truth/design/server/voxim-runtime.md)

---

## 1. 问题与目标

1. **痛点**：现行魔法仅开放本地形成（`local_domain_m = 6 m`），凡需贴面或空域定位的法术均被 T6 限制在 6 m 内（`anchor.volley` 火雨因含上空圆盘，平地水平仅 ~3.85 m）；同时客户端手动选点复用了作业编辑距离 `EditReachMeters = 8.0 m`（`VoxelInteractionComponent.cpp`、`VoxelGameplayConfigAsset.h`），与服务端 `range_m = 30 m` 割裂。
2. **目标**：
   - **不拍脑袋放宽 `local_domain_m`**（保持 6 m 近身免传输直连域，避免破坏本地/远程物理因果与攻防窗口）；
   - **Step 1**：解耦 Voxim 客户端施法手动取点射线（脱离 8 m 编辑距离，对齐目录 `range_m = 30 m`）与预览反馈；
   - **Step 2**：在现行 `range_m = 30 m` 取点闭环内，落地 P3 最小正典单元——**显式单包 InfoWave 远程第一显现（`〈握〉〈指〉〈传〉`）**，使射程完全由玩家显式装载的储能、路径物理损耗与解码耗散自然推导。
3. **显式排除（禁止过度防御与过早扩张）**：
   - 不自动往 `energy.load` 替玩家追加路径余量（守 IR 唯一事实源与 `Cost`/`Structure` 一本账）；
   - 不拼装无正典背书的天气/灵炁场多因子公式或全材质手写衰减表（只区分空气 / 液体 / 实心三档介质，并直接复用 `Structure.environment` 现有温度、邻近结构、嵌入固体与扰乱场）；
   - 不拉远 `energy.draw`、`act.adjust`、`feed.chain`，不拆 `anchor.volley` 圆盘语义，不扩 `AOI`，不提前写百米 DDA 装页；
   - 暂不开放波包流 `feed.stream`、备选锚 `anchor.alt`、动态实体追踪锚与反射 `int.reflect`。

---

## 2. 决策项与正典/原创标注

| 决策项 | 定案 | 归属与依据 |
|---|---|---|
| **本地 vs 远程边界** | `local_domain_m` 固定 `6 m`（不随 $\Omega_{\text{eff}}$ 浮动）；本地直接形成继续走 `〈附〉`（≤6 m），远程第一显现显式写 `〈握〉〈指〉〈传〉`，靠目录默认远程预设减负 | 正典 `infowave-capacity-v4` I2；字形稿 §3.3 T6、§13 #4 |
| **取点与障碍策略** | 首面通视取静态体素格面锚（沿用 30 m 射线）；波包在途按**非机械穿行**结算路径损耗与 `env_embedded` 扰乱，不机械撞停（厚墙自然抽干余能/相干） | 正典 `nonmechanical-penetration-bounds-v4`（`chapter4.typ:563-567`） |
| **途中双账与防免单** | 波包由 `World.Projectiles` 每 50 ms 推进，**按真实飞行时间 `dt` 与真实路程 `ds` 连续积分**两类独立损耗：① 维持（紧凑运行损耗 + 修复/扰乱欠账）② 传播（介质指数衰减），均闭账进热/辐射；传输与解码期在 500 ms 热拍中跳过常规步进防双扣 | 正典 I1（两类损耗分别记账）；消除 500 ms 拍导致短程免单（原创工程收口） |
| **到达、失锚与解码** | 失锚（锚格已变/消失）继续沿原向飞行衰减至终止；锚格完好先判 `Access.authorize_cells`（保护区/城区阻断），通过后进入解码期 `T_decode`（广播 `:decoding` 前兆辉光），期满付解码构型调整耗散并由同一结构继承余能/欠账转为运行态 | 正典 I2、I5、Derived 6；解码公式沿用 `chapter4.typ:616-620` $E_{\text{dec}} = \eta d_{\text{dec}}^2 / T_{\text{dec}} + b T_{\text{dec}}$ |
| **游戏自定常数** | 速度 `10–60 m/s`；紧凑度 `standard(1)` / `compact(2)`；`air_atten_per_m = 0.008`、`liquid_atten_per_m = 0.15`、`solid_atten_per_m = 1.8`；`compact_run_factor = [0.5, 0.2]`；`decode_duration_s = [0.25, 0.55]`；`decode_rad = [2.0, 4.0]` | **游戏自定（世界书 Unknown U1/U3）**，不回写正典，入目录 v6 `infowave` 段统一配置 |

---

## 3. 目录、协议与运行时契约

### 3.1 魔法目录 v6 新增内容
基于现行 `5d170f2b6bb43c36d1f7514fc39cef419943e91551b3e446dd2fe0b1a8797605.json` 生成最终不可变发布物 `b5e443d0017cc20216fc5b585e8ae32c69389f24a946f804ce27707f52bded05.json`（61,286 字节；41 符号、45 预设；保持原有 39 个预设逐字节兼容，仅追加与升级）：
- `limits.counts.n_ref`: `0` → `1`；
- 新增顶层段 `infowave`：含 `air_atten_per_m`、`liquid_atten_per_m`、`solid_atten_per_m`、`compact_run_factor`（2 元组）、`decode_duration_s`（2 元组）、`decode_rad`（2 元组）；
- 开放预留符号：
  - `anchor.target`（index `11`，`section: "anchor.ref"`，`units: 1`，`precision: 0`，无参数，`provides: ["anchor:ref#target"]`，`requires_all: ["anchor:form#hand", "motion:transmit"]`，`max_per_group: 1`）；
  - `move.transmit`（index `31`，`section: "motion"`，`units: 1`，`precision: 0`，参数 `speed_mmps: lin16 [10000, 60000]` + `compactness: enum8 {1: standard, 2: compact}`，`provides: ["motion:transmit"]`，`requires_all: ["anchor:form#hand", "anchor:ref#target"]`，`excludes: ["motion:throw", "capability:fold", "motion:track", "coupling:contact"]`，`max_per_group: 1`）；
- 新增 6 个常用远程预设（显式 `〈握〉〈指〉〈传〉`，玩家从预设/技能栏立即可用）：
  - `remote_lamp`（远距微光灯）
  - `remote_scorch`（远距灼点）
  - `remote_explosion`（远距爆裂，装载 1150 kJ，显现后 100 cs 触发）
  - `remote_cold_trap`（远距冷阱）
  - `remote_viscous_field`（远距黏滞场）
  - `remote_dispel`（远距驱散脉冲）

### 3.2 线协议（Hello 74 → Hello 75）
- `MmoContracts.Session.Codec.@protocol_version` 与 Voxim `FMmoHello::ProtocolVersion` 同步升级为 **`75`**。
- `MmoContracts.Voxel.Codec.@structure_status` 与 Voxim `VoxelStructureStatus` 开放保留位 6–7：
  - bit 6（`0x40`）：`:transmitting` / `Transmitting`（InfoWave 传输波包飞行中）
  - bit 7（`0x80`）：`:decoding` / `Decoding`（到达锚点解码中，呈现前兆辉光）
- **163 B 结构记录、22 B 状态增量、0x82/0x83 帧字节布局全部不变**；G0 的 31 份冻结样本完全不改写。

### 3.3 状态流转与能量守恒闭环

```mermaid
stateDiagram-v2
    [*] --> Transmitting: 建构完成(〈握〉〈指〉〈传〉)<br/>手边出生，入飞行配额
    Transmitting --> ExhaustedOrCollapsed: 途中 E_op<E_min / C<C_min<br/>或飞出可读页，就地泄放
    Transmitting --> Drifting: 抵达前锚格已变(失锚)<br/>保持原向继续衰减
    Drifting --> ExhaustedOrCollapsed: 衰减至终止或飞出可读页
    Transmitting --> RejectedAtDest: 抵达锚点但保护区/城区阻断<br/>就地泄放不生效
    Transmitting --> Decoding: 锚格完好且有权<br/>切位7解码，发前兆辉光
    Decoding --> ExhaustedOrCollapsed: 解码耗散后余能不足或越线<br/>在目标处泄放
    Decoding --> Running: 付解码耗散，清位7<br/>同一结构继承余能与欠账生效
```

- **能量账闭合**：新增独立热账科目 `infowave_prop_radiation_j`（途中传播衰减）与 `infowave_decode_radiation_j` / `infowave_decode_heat_j`（解码调整耗散，沿用 `leak_heat_fraction` 拆分，无权或非热节点全进辐射账），纳入 `Thermal.accounting` 守恒恒等式，确保任意时刻残差为 0 mJ。
- **冷启恢复**：与飞行投射物一致，冷启时处于 `:transmitting` / `:decoding` 的结构就地散解并记账闭环，不跨停机续飞。

---

## 4. 可观测面（结构化日志与客户端读数）

- `voxel_infowave_launch sid cid origin anchor_cell anchor_site speed_mps compactness e_op_mj`
- `voxel_infowave_decode_start sid cid anchor_cell distance_m flight_s prop_loss_mj maint_loss_mj e_op_left_mj coherence decode_s flash_w`
- `voxel_infowave_decoded sid cid anchor_cell decode_cost_mj e_op_left_mj coherence`
- `voxel_infowave_end sid cid phase=transmit|decode reason=exhausted|collapsed|dispelled|lost_anchor|protected_region|out_of_domain pos`
- 客户端 `FVoxelStructure` 公开 `Transmitting()` / `Decoding()` 状态位，呈现层分别渲染紧凑飞行波包与落点解码前兆辉光。

---

## 5. 测试矩阵（严格先红后绿）

| 编号 | 层次 | 验证目标与最小反例 | 执行命令 |
|---|---|---|---|
| **M-1** | 协议（`mmo_contracts`） | Hello 75 版本校验；结构 `status` 位 6/7（`transmitting`/`decoding`）编码与解码往返；旧 Hello 74 拒绝 | WSL: `(cd apps/mmo_contracts && mix test test/mmo_contracts/magic_wire_test.exs)` |
| **V-1** | 目录与纯值（`voxel_region`） | 新目录 v6 解码、`anchor.target`+`move.transmit` 签名正反例（缺 `〈握〉`、缺 `〈指〉`、混 `〈投〉` 必拒）、`Cost` 报价不改 `energy.load` 且不触发 6 m T6；`Structure.step_transmit` 与 `decode_cost` 手算守恒、短程 0.1 s 不免单、紧凑 vs 标准取舍 | WSL: `(cd apps/voxel_region && mix test --no-start test/magic_ir_test.exs test/magic_signature_test.exs test/magic_cost_test.exs test/magic_infowave_test.exs)` |
| **V-2** | World 集成（`voxel_region`） | ① 20 m 外施放远距微光灯：手边出生 `:transmitting` → 沿途扣费 → 抵达切 `:decoding` 闪光 → 解码完成在锚格面点亮且总能量账闭合；② 装能不足半途崩解；③ 穿实心石墙高衰减耗死、薄空气可过；④ 途中锚格被挖走失锚继续衰减；⑤ 他人保护区目标抵达时拒解码泄放不落热；⑥ `MagicAdmission` 计入飞行配额；⑦ 冷启恢复处于传输/解码态就地散解闭账；⑧ `PropertyObservation` 远端窗口能收到解码前兆与生效结构 | WSL: `(cd apps/voxel_region && mix test --no-start test/magic_infowave_world_test.exs test/magic_admission_world_test.exs test/magic_v3_ports_test.exs)` |
| **C-1** | Voxim 客户端（UE Automation） | ① Step 1：手动施法取点在 8–30 m 脱离 `EditReachMeters` 成功解析确认目标，而作业态仍保持 8 m；② Step 2：Hello 75 与 `VoxelStructure` 位 6/7 编解码样本一致；新目录导入 `DA_MagicCatalogV5` 与 `SpellProgramTargetV2` 对 `anchor.target` 返回 `Target::Voxel`；远程预设解码与签名全通过 | Win64: `python Docs/R5/tools/build.py` + `python Docs/R5/tools/run_tests.py filter=...` |

---

## 6. 进度与残余风险

- [x] 2026-12-23：完成主控与 Astra（`xhigh`）独立评审收口，确立本决策稿。
- [x] 2026-12-23：完成服务端实现、目录 v6 冻结（`b5e443d0017cc20216fc5b585e8ae32c69389f24a946f804ce27707f52bded05`）与三轮审计收口；WSL 全量回归 **842 通过、0 失败、0 跳过**（Gate 另排除 108 项，含真实 QUIC 拒绝 Hello 74），G0 31 份冻结样本及清单零改动，报告见 `.demo/observe/iw_fix_srv_r3/report.md`。
- [x] 2026-12-23：完成 Voxim 客户端实现（Step 1 取点解耦 + Step 2 Hello 75 / 目录同步 / 波包与解码前兆呈现 / 挂点白名单与引信因果门控）与 Win64 Development 双目标干净重编（Editor 83/83、Game 55/55）；UE Automation **221/221 通过**（0 失败、0 未跑）、Python `test_runtime_catalog.py` **10/10 通过**，报告见 `../Voxim/Saved/Tests/iw75_fix_r3/report.md`。
- [x] 2026-12-23：Astra（`xhigh`）独立只读复审最终签收 **ACCEPT**（零新增 P0/P1）；双仓分别提交 `ex_mmo_cluster@1bf81757` 与 `Voxim@b0e85a67`。
- [x] 2026-12-23：完成全量跨 app 服务端、真实 PostgreSQL、生产主权与双客户端实机联调收口（证据位于 `.demo/observe/iw_live_verify/` 与 `../Voxim/Saved/Tests/iw75_prefab_h_fix/`）：
  - **跨 app 与全量 QUIC 传输**：WSL 下 `data_service` **7/7**、`world_server` **10/10**、`scene_server` **30/30**、`gate_server --include quic_transport` **124/124** 全通过。
  - **真实 PostgreSQL + 生产 `WorldServer.Sovereignty` + `WorldServer.Orders.bootstrap_enclave` 联调**：真实 PG `character_spells` 与 `CouplingProgram` v6（`b5e443d0...`）读写验证通过；主权城区（City Zone）拦截无爆发、0 mJ 账差，战区（Warzone）`remote_explosion` 显现后第二拍 `live 6` 爆发 2.96 GJ / 2500 K 且 0 mJ 账差（含 `:structure_mech_work_mj = 444,272,034 mJ`），中立飞地（Neutral Enclave）拦截无爆发、0 mJ 账差。
  - **本机 WSL Hello 75 原生服务端 + 双真实 D3D12 RHI + 真实 WASAPI 音频 UE 5.8 客户端实跑**：双端 `replay: success`、0 崩溃 / 0 ensure、`server_logger_drop_or_sync = 0`；Step 1 作业态 `G` 保持 ≤ 8 m（22.5 m 墙不锁、5 m 柱命中）与战斗态 22.5 m 跨 L0 页 `x=64` 锁定及侧墙贴合预览目视确认；Step 2 `remote_lamp`、`remote_viscous_field`、`remote_explosion` 均以 40 m/s 飞行 0.54–0.55 s、解码 0.25 s 闪光并跨页显现复制，爆裂触发 1.75 GJ / 1514.8 K 火球与墙体裂纹，双端均记录到真实 WASAPI MetaSound 音频（含 `fire.blast.implosion`、`fire.blast`、`form.semblance`、`rate.viscous`、`structure.end.exhausted`）；实机工坊（`T`）经 QUIC 将 `灯 改`（30 B）与 `灼点 改`（32 B）落盘至真实 PG `character_spells`（摘要 `b5e443d0...`）。
  - **实机抓出并修复的客户端交互缺陷**：真机验证预制件编辑器（`P → I → V → H` 与 Win32 `keybd_event('H')`）时发现 `AVoximPlayerController::InputKey` 因 `HasModalInput()` 包含 `bEditingPrefab` 而误将 `EKeys::H` 吞进 `TogglePinInspect()`；已以龙猫模式（`gpt-6.3-astra` `high`）修复 [VoximPlayerController.cpp](../../../Voxim/Source/Voxim/VoximPlayerController.cpp) 并补充红转绿控制器回归测试（双目标重编、UE 170/170 通过，提交 `Voxim@a47a29b6`），复跑真机后实拍确认 `「灯 改」 · 100 W · 50000 J`、`「灼点 改」 · 热端初温 1226.8 °C · 660 g` 与 Win32 `keybd_event('H')` 切换 `已返回普通选面`。
- **已知残余边界与非本片事项**：
  - RHI 目视观察：解码前兆暖光闪光（`0.16 m` / `0xFC6` / `flash_w`）、显现光球、1.75 GJ 爆炸火球与裂纹均清晰可辨；在途冷色传输核（`0.08 m` / `0x6DF` / `Flux 48` / 无点光）按设计保持极低视觉噪声，在 10–22 m 第三人称正对施法视角下较为克制，若后续希望强化飞行轨迹辨识度可单独微调半径或加轻拖尾。
  - 登录初期预存顺序观察（非本片改动）：`GateServer.Session.Dispatch` 在 `session_start` 之前先发 `request_id=0` 同步，本机客户端需首次进入工坊/请求列表才刷新云端 9 格技能栏，留作既有流程记录。
  - 30 m 以上取点、AOI 远景层、天气/导灵中继与远距刚性接触护盾留待后续独立切片。

### Hello 75 服务端复核

按正典第 4 章 180、388、563–567 行及本项目 Harm、Supply.projectile、Damage.trace_intervals 契约，World 同时拥有抵达和显现提交。两次按当前锚、完整三维占用与主权裁决，解码失锚只辐射。沿射线按真实场时窗和吸收交点结算，空间读数取批首快照，接收余额按序提交。沿用现有投影删除记录撤销旧窗口镜像。
验收用目录纯值反例、独立 World 手动时钟与有限开户、源读失败回调替身，核对状态增量、爆发和整数账。共享协议和目录另跑 contracts、独占 PG 与单连接 Gate。命令及原始结果见 .demo/observe/iw_fix_srv，不覆盖 UE。

### 二轮反例与验证范围

World 在每次推进解码前按当前锚和地权裁决，拒绝和冷启均无爆发与释放队列。Structure 按上文解码式只收一次维护，逐段另收相干修复。热提交按同一发出者已付场尾续接，未采样段和将来段保留到消费水位。投射物复用批首几何及接收资格，吞吐仍由 Supply 在交点顺序扣款。按 [PBRT §6.2](https://pbr-book.org/4ed/Shapes/Spheres) 的两根求弦段与球的交集，再按出生时间、Harm 半开盒或 World 主权宏格裁剪。静态球心沿用批首读数，不推演盾的连续运动。

从发布预设建立独立 World，以手动时钟、现有主权后端替身及真实 Projectiles.accept 复现失权加干预、跨拍场尾、盾显现顺序和交点授权。观察事务、场时窗、截流量及整数账。构型费以纯值测整段与分段。WSL 在 apps/voxel_region 运行 mix test --no-start test/magic_infowave{,_world}_test.exs，证据见 .demo/observe/iw_fix_srv_r2。本轮不含 UE。

### 三轮混合批次回归

沿用二轮批首契约。Projectiles.accept 冻结普通投射物与波包共用的候选，Supply 按 [Elixir Map.fetch/2](https://hexdocs.pm/elixir/1.20.5/Map.html#fetch/2) 读取结算时的结构，已删除或冻结交付的候选收款为零。独立 World 以手动时钟施法，在回调副本核对同批火球撞墙后的波包推进，以及解码盾与炽热投掷互换顺序均无截流。复跑命令同二轮，证据见 .demo/observe/iw_fix_srv_r3，仅服务端。
