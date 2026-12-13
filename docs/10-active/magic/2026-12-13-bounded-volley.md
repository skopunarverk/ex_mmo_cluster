# 连续生成子法术 · 正式系统增量

2026-12-13。用户要求通用连施、迷雾、神雷。原型只提供体验目标。服务端权限、持久化、飞行与预算仍由原有 owner 裁决。

## 约束和依据

- [正典 T7](../../../../TheWorldBook/docs/2026-11-19-glyph-composition-game-design.md) 限制结构产生结构。这里以施法者锁定目标后的有限重复构造实现。额外形成锚 anchor.volley（65）替代手边 / 格面锚，复用同组投掷、形态、耦合与响应，只在 World 首次施法成功时登记余次，子体不携带生成权限，无递归。每一个子体仍有自己的事务序号、飞行、热账、身份和配额。无新线格式，目录 v6 / IR v2，结构线上按目标定位类 anchor_type 1。
- 继承 [切片 5、7](2026-11-26-p1-closure-slices4-8.md) 的单次发射、地形预测和额度。[Elixir Process.send_after](https://hexdocs.pm/elixir/Process.html#send_after/4) 的 PID 定时消息与 [System.monotonic_time](https://hexdocs.pm/elixir/System.html#monotonic_time/1) 适合本地有限任务。使用 World.Clock，单角色单序列、每次只约下一发，过载不追发。间隔是最短间隔，失去会话、死亡、离场、World 退出、缺页失败、余额或额度不足则停止。未发生的构造不扣费，重启不恢复未发意图。
- 准星锁定服务端确认的目标格顶部，Y 向上。检查目标及整个生成圆盘均在 6 m 域内，发射点按序号在盘内分布，沿 -Y 投射走原有重力、撞击和结构结算。拒绝不合法形成位置，不越过施法到生成位置的遮挡。保留每人 3 飞行 / 6 结构。单次报价含构造与物理支出，向玩家显示全序列预计总价，逐发扣费逐发推余额，子体不重复开关读条。
- count 1–16、interval_cs 25–500、height_mm 500–6000、radius_mm 0–2000。参数为本次游戏平衡范围，复用已发布量化类型。火雨为多次热投射、神雷为上空电磁投射，均无按名称的运行分支。水汽迷雾为天气湿度与低温的局部光学表现，另见同目录专题。

```mermaid
flowchart LR
 A[目录程序与目标] --> B[施法校验与读条]
 B --> C[首发构造并扣费]
 C --> D{尚有余次}
 D -->|是| E[单个定时消息与读页闸]
 E --> F[复查权限、配额、资金并提交同一构造]
 F --> D
 D -->|否| G[结束]
```

## 验证计划

WSL Linux 原生进程，现有 World 测试夹具，先红后绿。目录旧字节、边界参数、非火球的两次发射、扣费和失效消息、额度终止、冷凝随湿度进出、神雷落地。观察 caster_state、canonical_delta、voxel_volley 日志。UE 工坊加载、准星和打包资产用现有工具验收。真实联调只允许限量会话，运行前记录 UDP 基线并跟踪清理。

## 实施与观测

- 正式目录摘要 `8e259686dc6dfc30d33fcac2a30762a84a10a081e1c8c97dd5d108aeed5b63fb`。保留既有 25 个预设、28 个符号，增加一个形成锚、三个配方。锚要求投掷，首颗居中，后续点借用 [Vogel 1979 圆盘分布](https://www.sciencedirect.com/science/article/abs/pii/0025556479900804) 的平方根半径与黄金角，以序号直接求位置，无随机共享状态。位置以目标宏格顶面为基准，目标消失也不改落点。费用按首发时相同环境的单体报价逐个扣，0x83 计划总价与本次实际扣费分别显示。先前发出的结构独立演化。失败通过 `voxel_volley_end` 或 `voxel_cast_rejected` 记录，断线、中止不追扣。
- [水汽迷雾](2026-12-13-local-condensation.md)使用环境水汽的光学凝结。最大影响半径 12 m，实际强度取决于冷端、距离及空气湿度。不会产生可在远处看见的独立雾体。[天降神雷](2026-12-13-sky-lightning.md)通过向下生成导电体触发电磁及热响应。独立 World 集成测试确认热电石升温、开路电动势大于零，开路电流仍为零。无自然天气招雷或自动追踪。
- WSL 使用 Erlang 29.1.2、Elixir 1.20.5，独立工作副本 `~/magic-volley-20261213`。服务端最小红样本为 `unknown_index 65`。下列命令分别通过 12、5、5 项。新增消息触达公共读页登记和目录，故覆盖登记、旧预设和隔离实验目录。第一次扩查暴露既有 `city_unit_receipts` 元组数误记为 2，按 World 实际消息校正为 3，仅修正登记元数据。旧版固定目录的断言仍按其原有 0..64。记录在 `.demo/observe/volley-20261213/`。

```sh
(cd apps/voxel_region && mix test --no-start test/magic_structure_world_test.exs:455:481:508:522 test/magic_sky_lightning_test.exs test/access_test.exs:17 test/magic_p2a_world_test.exs:264 test/magic_p2a_test.exs:72 test/magic_p2b_test.exs:64 test/magic_v3_ports_test.exs:94 test/momentum_slice4b_test.exs:178 test/electromagnetism_test.exs:642)
(cd apps/voxel_region && mix test --no-start test/magic_v3_ports_test.exs:129 test/closure_entries_test.exs test/magic_coupling_program_test.exs:15)
(cd apps/scene_server && mix test --no-start test/scene_server/movement/weather_sync_test.exs)
```

### 青岚实跑，2026-12-13

[Voxim 工坊验证](../../../../Voxim/Docs/Magic.md)覆盖资产与自定义组合。VoximEditor Win64 Development 编译与两项 UE Automation 通过。原生 WSL 版本 `~/magic-live-volley-20261213/release`，两台 UE 实例均为 `/Game/Playtest/Maps/L_Qinglan`，Hello 65，独立数据库、独立服务端世界。控制命令在 Voxim 工作区执行 `python Saved/Tests/magic-live-volley-20261213/run.py --launch --name take01`，复跑需换未使用编号并重新确认资源预算、当前版本和基线。主客端各一次连接，客户端组上限 230 秒，WSL 单元上限 345 秒。Windows 监控 401 条，按同一 psutil 口径开始 131、峰值 153、结束 136，两个 UE 各至多 2 个 UDP 端点。客户端已退出，单元已停止，四个 WSL 端口均无残留。

A 经 T 面板搜索、右键装栏、G 切姿态，用数字键依次实放。两端 ReplayInputs 均成功。A、B 共同收到 18 个唯一出生和对应的 18 个终止，出生序号、施法者、位置、速度、耦合一致。首次脚本误把结构 16 的第 19 笔落地更新当成第 17 颗火球。校正为结构出生事务号与下行序号相同后，用原始日志离线复判，同时验证缺失、空记录、重复出生均被拒绝。产物在 Voxim `Saved/Tests/magic-live-volley-20261213/take01/`，包括 `regrade.json`、`a.log`、`b.log`、`server.log` 及 UDP 快照，未重新连接。

| 技能 | 实测证据 |
|---|---|
| 水汽迷雾 | 事务 4。服务端本地雾贡献从 0 升至 0.6634 后退回 0，背景为 0。双端收到了冷源，未人工验收雾的镜头观感 |
| 天降火雨 | 事务 8 至 71 共 16 颗，实际总扣 3,152,698.544 J 等于报价。15 颗接触消散，1 颗在干扰中丢失触发读数，落地后耗尽释放 |
| 天降神雷 | 事务 77，导电体竖直下落并在事务 78 接触终止，客户端记录 electromagnetic.arc、electromagnetic.beam。真实回路断言另由 World 测试覆盖 |

本次未执行分发、远程发布及打包画面和声音验收。

## 2026-12-13 · 火雨轨迹可读性调参

**依据与边界**。原青岚 `demo01/a.log` 出现连续约 0.30 秒飞行和 0.50 秒间隔。按 [Semblance 权威抛体模型](../../../apps/voxel_region/lib/voxel_region/magic/semblance.ex) 及 [OpenStax 恒定加速度运动](https://openstax.org/books/university-physics-volume-1/pages/3-4-motion-with-constant-acceleration) 手算，平地上从 4.5 m 处以 1.5 m/s 向下投出，位移达到 4.5 m 的时刻约 0.817 秒，后续一颗已经出现，预计同时两颗。在不改 16 次、每 0.50 秒一次和每人 3 个在飞名额的前提下，把分布半径设为 1.4 m，让相邻飞行体更容易区分。以整个圆盘核对 6 m 域，站得太远仍会拒绝；瞄点上方有遮挡不保证完整飞行。初速度下降会改变动能、报价及接触时刻。只变更目录中 fire_rain 的高度、散布和速度，沿用原有热、材质和消散规则。其他预设、上方连施、公式和网络字段保持原样。

**验证计划**。在 WSL 独立副本中先用原目录复现新参数断言失败，再用新目录验证。经正式 World 在平地检查飞行时长、第二颗发出时前一颗仍在飞、总价与逐颗费用、满额停止；逐字节核对其余 27 个预设及非预设字段不变。UE 资产同步、屏幕观感和真实联机由主会话单独核验。

**服务端结果**。正式摘要更新为 `7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8`。生成时校验原摘要与文件一致，按既有程序三处槽位修改数值，核对其余 27 个预设及其他字段完全不变。在 WSL `~/magic-volley-20261213/apps/voxel_region` 执行 `mix test --no-start test/magic_structure_world_test.exs:481 test/magic_v3_ports_test.exs:129`，旧目录命中参数和高度两处失败，新目录 2/2 通过。World 夹具在首发后推进 0.50 秒，第二发到达确认两颗同时飞行；随后冻结时钟将飞行名额占满，第四发拒绝且未多扣。293.15 K、目标距离 5.4 m、发射率 0.9、对流换热系数 10 的报价零拒绝，单颗 197,025.730 J，整轮从 3,152,698.544 J 变为 3,152,411.680 J。平地飞行 0.81705 秒。日志在 `.demo/observe/volley-20261213/rain-{red,green,final,quote}.log`。本项不覆盖 UE 资产、渲染和实机延迟。
