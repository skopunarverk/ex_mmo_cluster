# 局部通路与反应物输运

2026-12-13，游戏服务端设计与验证记录。基线为 2398fd93 及当前并行开发的工作树。对应世界书讨论 WB-PROP-furnace-atmosphere-v3，世界推论仍为 Proposal。

## 约束与可观察行为

玩家可以在体素中隔开热源、供料和受料。沿用挖放、点火、材料温度与成品。World 在热提交后按材料声明判断变化，一份库存只能支付一次。新路径不引入实时气体场、指定炉型、配方名称或 UID 白名单。旧的面接触规则优先。验证从测试世界的材料快照、温度、未燃余量、热账与转化日志复核输入、输出与失败。

## 依据与分工

采用 [SciPy 的无对角连通定义](https://docs.scipy.org/doc/scipy/reference/generated/scipy.ndimage.generate_binary_structure.html) 与 [带代价上限的最短路径](https://networkx.org/documentation/stable/reference/algorithms/generated/networkx.algorithms.shortest_paths.weighted.single_source_dijkstra.html)，用有序前沿管理局部候选。借用 [OR-Tools 供需与有限容量](https://developers.google.com/optimization/flow/mincostflow) 区分来源、需求和代价。每个受料格整体成交，沿用世界已有稳定顺序，不求解全局最优。

原创决策包括短距预算、按受料格大小要求通道、开敞损耗和先接触后输运的优先级。它们用于让布局影响消耗和可达性，不作为物理常数或现实化学说明。保留原氧充足假设。风险包括窄孔放大、同源多扣、跨界、冷料抢用和读未加载页。

```mermaid
flowchart LR
  A[材料与热状态] --> B[生成供需]
  G[当前占用与分区] --> P[通路查询]
  B --> P
  P --> D[有界分配]
  D --> W[World 原转化事务]
```

## 测试契约

先跑无改动反例，再验证同样门槛下通口与封堵、转弯与角接、部分占用、原位改孔、跨分区、供给耗尽、两个目标争用、替换材料及配比。保持贴面转化和无供料需求的热转化。日志与测试分别核对初始量、消耗与最终剩余，失败不预扣，不把消耗再释放为燃烧热。限定 WSL Linux 本机真实 World 与现有测试入口，联机与客户端声明按实际运行证据分别记录。

## 在体素中试做

把受料和供料放在同一高度，中间留一格空位。给空位铺底、加顶，让前后两侧敞开。点燃供料，另给受料足够的热。堵住中间格，受料即使达温也会等待。维持温度与供给，挖开堵块，下一次热结算会重新判断。换成带弯的孔道也能工作。

| 玩家改变的条件 | 本版结果 |
| --- | --- |
| 受料贴着可用的匹配供料 | 沿用原先的直接扣量，可用未燃材料，按基础量的 100% 支付 |
| 隔一格，孔道上、下有实心挡块 | 支付基础量的 105% |
| 隔一格，四侧敞开 | 支付基础量的 115% |
| 绕墙走三格，每格最多两个邻接空格 | 支付基础量的 115% |
| 贴面可用量不足，远处有余量 | 贴面优先，整笔等待。本版不混用两种供料方式 |
| 供料贴着另一块需要它的冷料 | 留给贴面受料，远处暂时不能借用 |

加热和交付分别结算。炉片仍给宿主供热，材料自身要达到目录温度。通路只处理消耗品，没有积存气体、吹风、空气升温或隔墙送热。数字是首轮平衡参数，损耗指相对基础需求额外扣除的数量。

## 实现边界

1. `VoxelRegion.Passage` 接受坐标查询，沿六个面找路，只保留每个端口成本最低的一条路。每个空格的成本为 `1 + max(0, 邻接空格数 - 2)`，当前反应适配器的总预算为 4。每个坐标在一次查询中至多采样一次，不跨步缓存路线。
2. `World.PassageGeometry` 按受料格距查真实占用，宏格端点须满量且未细分，宏格通道要求整格空。微格可借用实占的宏格供料面。线面附件不承担密封作用。未知页、缺基底、异地块持有者或异气候分区均不参与通路，旁边的未知格也不能充当围墙。
3. `VoxelRegion.Transfer` 只接收有序的来源、余额、单位成本和总需求。它能合并多处库存，每处按自己的费率扣量，失败时不出具部分清单。`Transform` 将材料的体积配比折成燃料余额，贴面与隔空共用分配算法。
4. `World.ReactionSupply` 从 `transform_reductant_material_id` 和 `transform_reductant_units_per_unit` 读需求。隔空供给限于已燃且有余额的匹配来源，单位成本为 `1 + 0.05 × 通路成本`。没有该组声明的温度转化跳过供料。其他物质系统可复用通路和分配，需自行定义可用来源、计量与提交方式。
5. `World.HeatCommit` 按既有节点键序，用同一份几何和逐次递减的库存评估整批需求。产物、归属、供料末态和热账在原事务内提交。日志 `voxel_transform` 中 `paid_j` 和 `passage_loss_j` 是本笔实付及其中的附加扣量，累计实付计入 `transform_reductant_fuel_j`。无新存档格式或客户端协议。

## 2026-12-13 验证记录

在 WSL Ubuntu-22.04 的 `apps/voxel_region` 运行。使用手动热步、独占测试世界和真实 World 事务。旧实现的隔格反例在受料达温、供料已燃后仍保持材料 16，预期 24，见 `.demo/observe/transport-world-red-1797231525/mix.log`。

```sh
export MIX_ENV=test HEX_OFFLINE=1 CARGO_NET_OFFLINE=true ERL_FLAGS=+S4:4
timeout -k 8s 150s mix test --no-start --max-cases 1 --seed 0 --trace \
  test/transfer_test.exs test/transport_world_test.exs test/passage_geometry_test.exs test/passage_test.exs \
  test/transform_world_test.exs test/thermistor_ceramic_world_test.exs test/protection_world_test.exs:522 \
  test/thermal_residency_and_compaction_test.exs test/world_thermal_mount_test.exs test/refined_compact_test.exs \
  test/activity_residency_dependencies_test.exs test/sand_glass_world_test.exs
```

74 项通过，按行号只选保护区的两项冶炼对照，同文件另 18 项未选。新增文件通过 `mix format --check-formatted`。完整输出在本机服务端仓库 `.demo/observe/local-transport-v3/verified.log`。

- 已发布目录 `d895178a` 的大理石与温敏陶瓷使用原参数。玩家工具 9 点燃来源，有限实验热源给大理石 27 MJ，隔一格转化。实付 210 MJ，含 10 MJ 通道附加消耗。日志为 `transport_world catalog=d895178a input=14 product=45 supply=15 tool=9 paid_j=2.1e8 seq=8`。
- 测试目录把第二组材料指定为沙、木材和砂岩，配比 0.75。隔同一格实付 9.45 MJ，交换来源时两组都不成交。该规则仅用于验证可替换性，发布目录的沙仍按原规则只需加热即可制玻璃。
- 正常采挖开孔、绕墙三格、双源补差、同源争用、贴面预留、微格预制件的归属和 1/512 计量均通过。回归覆盖挂点传热、装页、微格占用、热转化与保护区。
- 未启动 UE 客户端或联机服务，未部署。实验热源用于分离温度与供料验证，尚未测定具体玩家炉型仅凭炉片或燃烧能否维持所需温度。暂未新增玩家可见的通路或缺料提示。

## 2026-12-13 增量 · 准星只读预览

目标是让玩家在反应发生前看见升温进度与供料瓶颈。复用正式工具射线和当前材料的供料判定，在目标仍冷时也能预览。单次查询按此刻可用数量试算一个受料格，不预约、不改余额、不生成事务。通路只显示首路，合供时附加消耗按整笔计算。玩家层定性，精确值进入 observe。

依据 [UE 网络概览](https://dev.epicgames.com/documentation/en-us/unreal-engine/networking-overview-for-unreal-engine) 采用服务端裁决、客户端呈现，按 [RFC 6709](https://www.rfc-editor.org/rfc/rfc6709.html) 的协议扩展原则使用显式选择和定长带标志回复，沿用本项目 0x7D 工具查询与 0x7E 属性后缀。参考 [WCAG 颜色使用](https://www.w3.org/WAI/WCAG22/Understanding/use-of-color.html) 用文字、形状和路径共同表达状态。当前工作树双端配套使用，旧查询与常规复制字节不变。

约定仅普通体素的查询 action=0 可在 0x7D 尾部附一个字节 1 请求预览。服务端对可转化命中在 0x7E flags 位 5 置 1，最后追加 17 字节。按序为状态 u8、实测或环境温度 K f64、整笔额外消耗基点 u16、首路步数 u8、五个方向 u8。不足五步尾部补 0。方向 1 到 6 依次为 +X、−X、+Y、−Y、+Z、−Z，从受料起步，末步进入来源，按受料格距计算。状态 0 到 9 依次为仅加热、贴面、通路、需点燃、贴面预留、通路量不足、无可用通路、未知、截面不足、贴面量不足。非通路成功的额外消耗填 0。查询结果只给请求者，不入复制属性表或存档。

验证覆盖冷料、通路、遮挡、余量、重复只读、微格起点、原字节与新字节、准星身份更换和过期清理，单独记录客户端画面与运行范围。

### 查询边界与验证

查询的供料顺序与正常结算一致。保留温度条件，提前说明供料可能性，按当前热身份读取温度，未建热行时用所在地环境值。供料点必须按实占面采样，终点可能是宏格内的一个位置，方向步距始终随受料。精确路径只随查询回复返回，不进入常规属性批，旧请求原样处理。重复指向同一个格时每半秒至多发一次请求。预览在目标变化、原身份过期或失去有效响应后收起。

本次在 Linux 下跑过工具查询与协议测试。服务端 `test/transport_world_test.exs` 共 21 项通过，覆盖状态 0–9、贴面优先、同源争用、合供加权、微格身份、遮挡、取料与重复只读，详见 `.demo/observe/reaction-preview/world-conditions.log`。mmo_contracts 相关 18 项通过，详见 `.demo/observe/preview-codec-compile.log`。UE 自动化 `Voxim.Display.ReactionFocus` 和 `Voxim.R7.B1.DamageWire` 实际执行两项通过。

首轮配套客户端试跑 `mech_91de76fc9f76`。相同受料端点火前状态 3、两步，点火后状态 2、两步、500 bp。隔墙端状态 6，无路径。移开目标后收到清除事件。实拍发现附近交互卡遮挡来源，后续调整交互卡与温度弧位置，另在隔墙样本上一次性安装有限实验热源以便看清温度变化。

2026-12-14 复拍 `mech_064a289f7b0c` 通过。材料目录 `d895178a`、魔法目录 `8d1d4310`。隔墙大理石以实验参数 1 MW、总量 180 MJ 供热，实测 1409.29 K，越过 1373.15 K 时仍为状态 6。空一格的大理石点火前为 293.15 K，点火后实测约 293.4 K，状态 2，预估附加消耗 5%。这是两个彼此独立的受料端，当前回放只检查试算与显示。服务器在场景结束后停止，客户端正常退出，清理记录无遗留进程和端口。工作区内运行命令及截图见 Voxim 的 `Docs/Gameplay/README.md`。
