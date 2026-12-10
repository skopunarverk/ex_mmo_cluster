# 运动专项设计稿：水陆通用单次蹬墙跳 + 摸沿翻越（Hello 62）

> 状态：**已实现并完成如园实机验收（2026-12-07），于 2026-12-09 合流至主线（因主线已由 Galaxia 浮空岛占用 Hello 62、世界地图占用 Hello 63，合流版本顺延为 Hello 64，并与 Sparse128/VXSC 共享运动核合流重编）**  
> 分支：`feat/wall-kick-and-mantle` → 已合入 `master` / `main`  
> 基线：`Voxim 215cff36`、`ex_mmo_cluster 09767c24`（Hello 61 + 方案 A 水中踩水上岸 `kernel e55905ee`）  
> 关联规范：[系统正交设计纲领](../../30-reference/overview/2026-06-27-架构设计指导思想-系统正交.md)、[测试设计与验收规则](../../../../Voxim/Docs/Testing.md)

---

## 1. 目标与已拍板口径

在不破坏建筑纵深与体素搭建价值的前提下，为角色提供**水陆统一、正交、双端逐位一致**的轻量垂直越障能力：

1. **高度定位（克制写实档）**：
   - `<= 1.0 m`：贴地 `step_up` 直接迈上；
   - `2.0 m`：干地普通一跳（最高 `+2.41 m`）直接落顶；
   - **一跳 + 摸沿翻越（Mantle）**：最高稳翻 **`3.0–3.5 m`** 矮墙，以及水中浮到水面直接翻上 **`+2.0 m` 驳岸**（彻底解决如园西院池死角）；
   - **一跳 + 单次蹬墙跳（Wall Kick）+ 摸沿翻越**：最高稳翻 **`4.0–4.5 m`** 高院墙 / 低檐 / 护园河 `+3~+4 m` 挡岸；
   - **`>= 5.0 m` 城墙 / 高崖 / 二层楼**：数学上严格达不到顶沿，蹬墙一次摸不到沿即自然坠落。
2. **操作入口（零新键位，消除客户端物理猜测）**：
   - 沿用 `WASD + 空格`；
   - 线协议 `InputFrame.action_flags` 扩展 `bit 2 = ACTION_JUMP_HOLD (4)`（`@valid_action_mask = 7`）：
     - `bit 0 = ACTION_JUMP (1)`：空格离散按下沿（触发地面起跳、单次贴墙蹬跳、水中起步）；
     - `bit 1 = ACTION_BRACE (2)`：蓄势缓冲按住态（不变）；
     - `bit 2 = ACTION_JUMP_HOLD (4)`：空格按住持续态（触发水中踩水上浮、贴墙摸沿翻越）。
   - 客户端 `VoximM1Character` 不再读 `PresentedWaterImmersion` 决定是否连发 `bit 0`，回归忠实上报按键状态（`bit 0` 按下沿、`bit 2` 按住态），所有水体/翻越/蹬墙语义唯一归属共享运动核（SSOT）。
3. **窄栏杆过滤**：
   - 翻越探测要求深入墙顶内部至少 `radius + 0.12 m = 0.47 m` 处存在可行走支撑平面（`walkable`）且具有完整 `1.8 m` 胶囊站立净空，天然拦住 `0.25 m` 石栏杆、桥栏与尖石。

---

## 2. 状态流转与物理模型

```mermaid
stateDiagram-v2
    [*] --> Grounded: 初始/着陆 (wall_kick_used=0)
    Grounded --> Airborne: bit0 起跳 / 离地
    Airborne --> Grounded: 落地 supported (wall_kick_used=0)
    Airborne --> WaterTread: 浸水 α>0.05 且 bit0|bit2
    WaterTread --> Airborne: 离水 α<=0.05

    Airborne --> MantleRise: 贴墙朝墙 + (bit0|bit2) + 顶沿可达(0.35..1.40m) + 宽平顶净空
    WaterTread --> MantleRise: 贴岸朝岸 + (bit0|bit2) + 顶沿可达(0.35..1.40m) + 宽平顶净空
    Airborne --> WallKick: 贴非冰墙朝墙 + bit0按下沿 + wall_kick_used==0 + vy∈[-6.0, 4.1)
    WaterTread --> WallKick: 贴非冰挡墙朝墙 + bit0按下沿 + wall_kick_used==0 + vy∈[-6.0, 4.1)
    WallKick --> Airborne: 设 wall_kick_used=1, vy=4.6*sqrt(fm)

    MantleRise --> MantleStep: 竖直扫掠到达 target.y
    MantleRise --> Airborne: 遇阻/外部大冲量/input_limit<1.0 打断
    MantleStep --> Grounded: 水平扫掠到达 target.xz 且脚下有支撑
    MantleStep --> Airborne: 途中遇阻/落脚块被挖空/大冲量打断
```

### 2.1 精确物理参数（SSOT：`Plugins/VoximMovement/Native/src/movement.rs`）

| 常量 | 数值 | 物理意义与边界验证 |
|---|---:|---|
| `WALL_PROBE_DIST` | `0.22 m` | 贴墙探测前扫距离 |
| `WALL_NORMAL_MAX_ABS_Y` | `0.35` | 视为近竖直墙面的最大法线 Y 分量（约 `>= 70°`） |
| `WALL_INPUT_MIN_DOT` | `0.50` | 输入方向指向墙内（`-wall_normal`）的最小余弦（`<= 60°` 夹角） |
| `WALL_KICK_SPEED` | `4.6 m/s` | 单次贴墙蹬跳目标向上速度（乘 `movement_factor.sqrt()`；顶点起蹬额外抬升 `+1.08 m`） |
| `WALL_KICK_MIN_VY` | `-6.0 m/s` | 高速坠落（`< -6.0 m/s`）禁止蹭墙抵消摔伤 |
| `WALL_KICK_PUSH_OFF` | `0.40 m/s` | 极小离墙速度，防贴面擦卡同时不把角色弹离墙面 |
| `MANTLE_MIN_HEIGHT` | `0.35 m` | 低于该高差交由正常走跳越过，不触发翻越 |
| `MANTLE_MAX_REACH` | `1.40 m` | 脚底到棱边顶面最大可达高差（低于胶囊全高 `1.80 m`） |
| `MANTLE_STEP_IN_MARGIN` | `0.12 m` | 深入棱边内部 `radius + 0.12 = 0.47 m`，天然过滤 `0.25 m` 石栏杆 |
| `MANTLE_RISE_SPEED` | `4.2 m/s` | 翻越阶段 1 竖直撑升速度（乘 `movement_factor.max(0.4)`） |
| `MANTLE_STEP_TICKS` | `5` (`0.083 s`) | 翻越阶段 2 水平跨入步数（配合阶段 1 同步贴墙收拢，压缩岸顶横移距离并消除滑步） |
| `MANTLE_EXIT_SPEED` | `3.2 m/s` | 翻越完成拍若玩家持续按前，衔接的自然起步速度（松手则归零稳停墙顶不冲过头） |
| `MANTLE_MAX_TICKS` | `30` (`0.50 s`) | 任意单阶段最大步数上限（信任边界校验上界） |
| `MANTLE_ABORT_IMPULSE_NS` | `150.0 N·s` | 翻越中受到超过该阈值的外部冲量时强制打断转下落 |

**数学上限校验**：
- 干地一跳脚底最高：`2.41 m`
- 叠加单次蹬墙（`4.6 m/s`）：`2.41 + 1.08 = 3.49 m`
- 再叠加摸沿（`1.40 m`）：绝对上界 **`4.89 m < 5.0 m`**
- 结果：`4.0 m` 院墙稳翻、`5.0 m` 城墙数学上严格拦住；西院池 `+2.0 m` 驳岸在水面直接翻上；护园河 `+3.0–3.5 m` 挡岸经「水面跃出 → 蹬墙 1 次 → 摸沿」翻上；冰墙（`SURFACE_CLASS_ICE`）拒绝蹬墙。

**`air_wall_kick_used` 重置规则**：
- 着陆（`grounded == 1`）清零；
- 落回深水且非上升态（`end_alpha >= 0.50 && post.y <= 0.0`）清零，保证掉回水池后可重新尝试上岸，同时杜绝在水面上升期连刷二次蹬墙。

---

## 3. 共享状态、C ABI、NIF 与线协议（Hello 61 → 62）

为保持 `@state` 唯一事实源（SSOT）与双端预测/回放逐位一致（`0.000000000 m` 误差）：

1. **`State`（Rust C ABI / NIF `StateTuple` / Elixir `Session.State` / UE `FMmoState`）**：
   - 保留既有：`position: [f64; 3]`、`velocity: [f64; 3]`、`grounded: u32/u8`（线协议另含 `yaw: u16`）；
   - 新增字段：
     - `wall_kick_used: u8`（`0 | 1`）
     - `mantle_phase: u8`（`0 = None | 1 = Rise | 2 = Step`）
     - `mantle_ticks_left: u8`（`0` when `phase == 0`, `1..=30` when `phase in 1..=2`）
     - `mantle_target: [f64; 3]`（`[0.0, 0.0, 0.0]` when `phase == 0`，翻越锁定落脚胶囊中心）
   - 线协议 `@state` 由 **51 B → 78 B**（`+27 B`）；`OwnerAck` 由 `107 B → 134 B`；`SnapshotRecord` 由 `92 B → 119 B`。
   - 信任边界解码校验（Elixir & UE C++ 对齐）：
     - `grounded <= 1`、`wall_kick_used <= 1`、`mantle_phase <= 2`；
     - `mantle_phase == 0` 时要求 `mantle_ticks_left == 0` 且 `mantle_target == {0.0, 0.0, 0.0}`；
     - `mantle_phase in 1..=2` 时要求 `mantle_ticks_left in 1..=30` 且 `mantle_target` 各分量有限。
2. **协议版本与输入掩码**：
   - `@protocol_version`: `61 → 62`（Elixir `Session.Codec` & UE `FMmoHello::ProtocolVersion`）；
   - `@valid_action_mask`: `3 → 7`（新增 `ACTION_JUMP_HOLD = 4`，`8..255` 仍严格拒收）；
   - `Movement.Codec.constrain/2`：当 `input_limit < 1.0` 时同时屏蔽 `ACTION_JUMP | ACTION_JUMP_HOLD`（保留 `ACTION_BRACE`）。
3. **客户端表现层（第一期程序化闭环）**：
   - `VoximM1Character` 与 `VoximRemoteCharacter` 在 `State.MantlePhase != 0` 时驱动平滑程序化撑身前倾/抬升（`MantlePhase == 1` 走 `MOVE_Falling` 保持空中屈膝攀爬姿，`MantlePhase == 2` 切 `MOVE_Walking` 立即衔接迈步腿部动画消除滑步），蹬墙跳上升沿触发轻微向上相机律动（`~3 cm`），不新增半成品骨骼资产；未来引入正式攀爬蒙太奇直接挂接同一 `MantlePhase` 即可。

---

## 4. 最小充分测试与验收矩阵

| 层次 | 入口 | 证伪覆盖点 |
|---|---|---|
| 1. Rust 运动核（改前红、改后绿） | `Plugins/VoximMovement/Native/tests/wall_kick_and_mantle.rs` + 既有全量 `cargo test --locked`（default & `--no-default-features`） | ① 水中 `+2.0 m` 驳岸按住 `W + ACTION_JUMP_HOLD` 一步摸沿翻上岸；② 陆地 `3.0 m` 墙一跳+摸沿翻上；③ `4.0 m` 院墙一跳摸不到 → 蹬墙 1 次 → 摸沿翻上；④ `5.0 m` 城墙跳+蹬 1 次仍严格上不去并坠落；⑤ 同一离地周期禁止第 2 次蹬墙；⑥ 冰墙（`SURFACE_CLASS_ICE`）拒绝蹬墙；⑦ `0.25 m` 窄栏杆与上方有低顶盖（`< 1.8 m` 净空）拒绝翻越；⑧ 翻越途中落脚块被挖空 / 前方被堵 / 大冲量 `> 150 N·s` 安全打断并下落；⑨ 高速坠落（`< -6 m/s`）禁止蹭墙或抓沿免摔；⑩ `input_limit < 1.0` 禁止蹬墙与翻越 |
| 2. 协议 Hello 62 双向黄金对拍 | `apps/mmo_contracts/test/mmo_contracts/voxim_m1_contract_test.exs` + `Docs/M1/fixtures/movement-wire-v62/` + UE `Voxim.M1.Codec.*` | Hello 61 拒收、Hello 62 接受、`@valid_action_mask = 7`（`0..7` 接受、`8..255` 拒收）、`@state` 78 B / `OwnerAck` 134 B / `SnapshotRecord` 119 B 合法与非法组合（如 `phase=0` 但 `ticks!=0` 拒收）、Elixir ↔ UE 黄金字节 0 差异 |
| 3. 服务端 NIF + `Player` 集成 | `apps/scene_server/test/movement/wall_kick_and_mantle_test.exs` + `surface_response_test.exs` | 真实 NIF + `Player` 端到端：`4.0 m` 墙一跳+蹬墙+翻越、`5.0 m` 墙拦截、西院池 `+2.0 m` 岸翻上、翻越中途方块挖空打断、`OwnerAck` 与 `Snapshot` 正确携带翻越状态 |
| 4. UE 客户端构建与 Automation | `VoximEditor` 编译 + Editor/Game Win64 DLL + `Voxim.M1.Prediction+Voxim.M1.Native+Voxim.M1.Codec` | `FMmoPrediction` 含 `wall_kick_used` / `mantle_*` 的 `ConfirmAck` 与 `ReplayAfter` 100% 位精确对齐、`bJumpHeld` 按住态上报 |
| 5. 如园真实生产快照实测 | 临时隔离快照 DB + 真实 `VoxelRegion.World` + 新版 `VoximMovement` NIF + UE 5.8 正式客户端直连录屏 | 如园 W-02 西院池 `+2.0 m` 驳岸（北叶 8/8、南叶 7/8）、W-04 南小池（8/8）、W-01 镜香池（7/8 且南侧 `0.25 m` 石栏正确拒爬）、护园河北岸（2.40 s 翻上）全部达标；UE 实机录屏完成西院池落水翻岸与南大墙单次蹬墙跳+翻墙顶，全程 `0` 次预测纠偏 |

---

## 5. 验收结果摘要（2026-12-07）

- **Rust 共享运动核**（`kernel_id = 25aa3ca82248082a1c161645237d8e99c1e5ee8ef0cb6fee18ae1d7e80d63f86`）：`cargo test --locked` **84/84**、`--no-default-features` **82/82** 全绿（含 13 项 `wall_kick_and_mantle.rs` 专项测试，覆盖贴墙收拢、防挑檐误钻与出段速度衔接）。
- **协议与服务端**（Hello 62）：`apps/mmo_contracts` **288/288** 全绿（38/38 双向黄金字节 0 差异）；`apps/scene_server` 移动套件及 `wall_kick_and_mantle_test.exs` + `surface_response_test.exs` 全绿；`mix format --check-formatted` 通过。
- **UE 客户端**：`VoximEditor Win64 Development` 0 错误编译，Win64 Editor/Game DLL 与 `kernel-manifest.{bin,sha256}` / `session.json` 同步；`Voxim.M1.Prediction+Native+Codec+ClientEntry+Remote` 全绿。
