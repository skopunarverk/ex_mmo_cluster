# 单预制件多部件工作台

2026-12-13，服务端离线试验，基线 2c3a7841。Voxim 显示、线上协议、固定航线、信标、持久化、动态件互碰与长期热环境留在本轮之外。

## 目标与取舍

沿用[单体阶段](../../20-archive/magic/2026-12-13-player-assemblies.md)的米制刚体中点推进、试验 IR 与场能预算。由 Assembly 唯一解释编译后的材料和连通性，分区层核对精确覆盖，固定件和地基保留反作用，动件各自积分。按世界原点采样成对力矩，再移到各质心。驱动分开报价和结算，按序使用有限总线。挂点参数与物理量独立于渲染。

接触依据 [Gottschalk 等 OBBTree §3](https://www.cs.cornell.edu/courses/cs667/2005sp/readings/gottschalk96.pdf)，对旋转格与固定格做三加三加九轴投影，支撑面用旋转格沿 Y 的投影。小件直接枚举候选盒，省去树。沿用原工作台步内二分定位。限于小步低速，落座按完全非弹性粗糙承座试算，冲击损耗、反冲与持续支持分开记账。需以偏转格、越过基座、坐稳和再起飞辨别几何接触与坐标钳制。

## 验收与进度

WSL Ubuntu-22.04，正式 Mix 图，离线 --no-start，每次从发布目录与请求新建不可变快照。单测核对 14 格断连、精确分区反例、盒体质量和惯量、同体无举力、支点反力矩、双动件与守恒。集成用单柱漂移对照四角支撑，分别量化偏转回稳、加重、超载、断供与撤场、留存、重启。文件入口按修订号检查初始位姿、光、余能、落座和末态，保留原四组回归。命令与结果见下文。

## 多部件文件契约

由 `bench/island_workshop.exs` 经 WorkshopFlight 和 WorkshopDesign 按 `mode` 分派，文件握手复用 WorkshopExchange。旧请求保持原路径。可直接提交[完整路灯 JSON](../../../apps/voxel_region/bench/workshop_streetlamp.json)。每次提交重算独立试件，用正整数 revision 配对，同一运行目录递增，同目录临时文件关闭后改名。请求上限 256 KiB，响应 8 MiB。

### 请求

| 字段 | 类型、取值与含义 |
| --- | --- |
| revision、mode、scale | 正整数、固定字符串 `mechanism`、`micro` 或 `macro`。微格边长 0.125 m，宏格 1 m。一个请求使用一个尺度，底层 PrefabMechanism 支持混合。 |
| parts | 1–8 项。每项必填 `id`、`role`、`cells`，可选 `loads`。部件 id 和驱动 id 各自在本类唯一，均为 1–32 字节字符串。role 为 `fixed` 或 `dynamic`，至少一个活动件。 |
| cells | 非空数组，每格 `[x,y,z,material]`。坐标每轴整数 0–127，定义格的最小角，材料 11、19、25、27。共至多 128 格，每格唯一，同一件内须面连通。 |
| loads | 默认 []。每个动态件至多 8 项 `[x,y,z,kg]`，前三项为全预制件局部米坐标，绝对值 ≤128。质量正且 ≤100000 kg。无实体截面。 |
| mounts | 必填数组，0–6 个。每项必填 `id`、`part`、`cell:[x,y,z]`、`energy_j`，再选一项 `coupling:[q_j_kg,b_per_s,radius_m]` 或 `glow_w`。part 为部件 id，cell 必须是该件实心格。每格每类限一个，同格两类要写两项。 |
| coupling | q 从 −32768 到 32767.999，分度 0.001。b 从 0 到 100，分度 0.01。半径 0.01–655.35 m，分度 0.01。拟态半径 250 mm。 |
| energy_j、glow_w | 储能 J、光功率 W，正整数且可编码为 1–4095 乘 10 的 0–15 次方。还受目录参数范围、报价、容量、首拍、吞吐和可用余额约束。 |
| ticks、feed_w、events | 可选。ticks 整数 1–60，默认 24。feed_w 非负整数总瓦数，默认 1000000，按施法者上限截取。events 默认 []。 |
| events[] | 必填 `tick`，1 至 ticks 的整数，每拍至多一项，作用在 (tick−1)×500 ms。可选 `feed_w` 和 `broken` 持续生效直到覆盖。broken 是全部断路驱动 id 数组，[] 修复通路。可选 `isolate` 和 `restart` 为仅当拍生效的驱动 id 数组。可选 `kick:[part,[vx,vy,vz],[wx,wy,wz]]` 对动态件施加世界系速度增量，各分量绝对值分别 ≤5 m/s、≤10 rad/s。 |

断供和重启示例可替换样件的 events 并设置 ticks 为 40。

```json
[
  {"tick":3,"feed_w":0},
  {"tick":22,"feed_w":1000000,"restart":["lift0","lift1","lift2","lift3","brake","light"]}
]
```

先施加扰动，再按挂点顺序重建已终止驱动，最后逐个隔离或补能并扣运行费用。已运行驱动重复启动不重复收费。断路或隔离中的驱动不能重建。初始建构使用独立准备拍，后续重建占同拍总线，超额整次拒绝。供电按各驱动初始装载缺额向上取整瓦，限于余额、总线及各自吞吐。光功率来自当拍实际发光毫焦除以 500，终止拍可能仍有光。建场按全部可达质量上界检查，吸引保留 |q|Σm，与实际负势及尾差一起就地结清。

### 响应

- 失败为 `{"ok":false,"revision":17,"error":"disconnected"}` 形式，error 取错误标签，如 invalid_cell、invalid_event、empty_mount、duplicate_mount、throughput、field_capacity、insufficient_energy。拒绝时无部分轨迹。
- 成功顶层有 `ok:true`、`revision`、`mode:"mechanism"`、`scale`、`prefab_id`（几何和材料的编译标识，64 位小写十六进制，载荷、分区和挂点不进入标识）、`status`（所有动件接触停驻为 seated，其余 free，free 不证明稳定）、`parts`、`drives`、`frames` 及下列数值。
- parts[] 按请求顺序返回 `id,role,cells,mass_kg,center_m`，cells 格式同输入，质心为含载荷的初始米坐标三元数组。drives[] 按请求顺序返回 `id,part,cell,kind,quote_mj,e_min_mj,phi_cap_w,e_op_mj,reserve_j`，kind 为 coupling 或 glow，报价为单次，余额与留存为末态。
- frames[] 从 time_ms=0 开始，每 25 ms 一帧，数量 20×ticks+1。每帧含 `time_ms,energy_j,light_w,active_units,lights,parts`。lights 是发光驱动 id 到实际瓦数的对象。帧内 parts[] 仅含动态件，按 id 关联，字段 `id,pose,clearance_m,seated,energy_j,light_w,active_units`。pose 为 `[x,y,z,w,a,b,c]`，前三项为当前质心米坐标，后四项为从本体到世界的单位四元数。任意格心或光源位置等于当前质心加旋转后的（初始格心减 center_m）。固定件用原格心。Y 向上，右手系，沿用旧客户端转换。clearance_m 为到下方支撑的竖直间距。
- 顶层与帧内 `energy_j,light_w,active_units` 分别为所有挂点运转余额、实际光功率和运行数量，含固定件。帧内单件同名值只计该件。零时尚未付光费，光功率为零。
- 顶层整数毫焦满足 `initial_mj = bank_mj + construction_mj + feed_mj` 及 `loaded_mj + feed_mj = startup_mj + stored_mj + loss_mj + light_mj`。两式左减右为 `bank_residual_mj,drive_residual_mj`。报价已含装载 loaded_mj，建场 startup_mj 从装载内付。stored_mj 含待沉积泄漏，loss_mj 含结构泄漏、退场和拒收等非光输出。UE 用 int64 存毫焦。
- 顶层 `heat_j,impact_j,released_j,impulse_work_j,field_j` 依次为累计阻尼热、冲击损耗、终止场净释放、外部扰动功、末态场能。机械能含动能、重力势和场能。全程取 `机械能变化 + 热 + 冲击 + 释放 − 后续建场 − 扰动功` 的最大绝对值 max_abs_residual_j。max_impulse_error_ns 和 max_angular_error_nms 分别为各动件动量与各反冲量之和的最大模、关于世界原点角动量与各角冲量之和的最大模。包括重力、固定件、静止支点、接触及扰动源。CoupledMechanism 的 reactions 为场与重力瞬时反作用，impulses 为累计反冲及角冲量。

## 几何与稳定域

固定 25 格石材柱架，柱在 (2,y,2) 从 0 到 12。y=12 平面上 x=2 连接 z=0 和 4 的两条横梁，角点 (0/4,12,0/4) 各一具 q=6.306 J/kg、b=100/s、R=0.41 m、8000 J 驱动。中央 (2,12,2) 另有 q=0、b=35/s、R=0.8 m、8000 J 纯阻尼。灯头在 (2,14,2) 及四个水平面邻格，木材 19，每格 750/512 kg，合计 7.32421875 kg。中央发光 100 W、3000 J。底座只提供固定质量和安装点。

以微格边长作长度单位，在设计姿态每角只覆盖相邻两臂，8 对的距离均为 3 格，高差 2 格。各臂的两条作用线在水平面上相对于径向和横向分量绝对值为 1、2。总举力为 8×4qm×0.25×(1−0.375²/R²)/R²，约等于 5mg。整体换同密度材料时重力和固定挂点推力一起按质量缩放，单靠均匀换材不改变平衡。高位载荷放在 (0.3125,1.9375,0.3125) m，初始在四角作用半径外，改变了重量与推力的比例，须以格面净空比较高度。

令 T=(0.41/0.125)²−9=1.7584。对每对的势 qm(1−r²/R²)² 在设计姿态求二阶导，提出共同正系数，平移以格、角度以弧度计。八对平均后竖直项 8−T，偏航项 8−2T。横移和绕另一水平轴的倾转构成两块对称矩阵，主对角为 5−T 和 4−T，非对角为 ±2。行列式 (5−T)(4−T)−4>0，故局部六维刚度正定。径向速度平方和约束各模态，每个横移与倾转块在去掉共同正因子后对角 2.5、2，非对角 ±1，亦正定。中央纯阻尼增加耗散。q 的千分位量化导致平衡点偏移约 1.17 微米。有限邻域回稳与持续供电有关，大幅越界和高速穿越不在保证内。

反例为 14 微格石柱分为 y=0..11 和 14..15。y=11 的固定驱动 q=7.580、b=100、R=0.49 m、8000 J，仅覆盖底格。以 0.02 m/s 横向初速起步，1 s 时 X 从 0.0625 到 0.3888007703797003 m，偏移 0.3263007703797003 m，超过无横力漂移 0.02 m。单柱斥力的水平分量会放大偏移。

推进每拍 400 个 1.25 ms 中点子步，冲击跨步再细分至 1 微秒以内，触面时刻二分 32 次。离散碰撞针对低速活动件与固定格及地面。停驻采用粗糙承座假设，接触吸收平动与转动，反向法向合力可使其脱离。未模拟有限摩擦锥、材料破坏、动件互撞与高速连续扫掠。固定质量样本和点载荷均无碰撞截面。

## 实测与账本

文件运行 mechanism_b88fafb599de41。几何 4f903861d443211fa8e3fe108998bbfbe5e33abaaf00d56dd9dbe62619bb1f3d。各场景的 bank_residual_mj、drive_residual_mj 均为整数 0。线冲量、角冲量及焦耳三列均取全程最大绝对残差。

| 场景 | 阻尼热 J | 冲击 J | 释放 J | 能量 J | 线冲量 N·s | 角冲量 N·m·s |
| --- | --- | --- | --- | --- | --- | --- |
| 悬停 | 6.985481632095119e-10 | 0.0 | 0.0 | 1.7053025658242404e-13 | 8.269651751193995e-13 | 2.0051198037991932e-13 |
| 六轴扰动 | 0.04581722280350662 | 0.0 | 0.0 | 6.778091934778185e-06 | 6.175750841940868e-12 | 9.328185252669943e-10 |
| 加 1 kg | 0.04975451177683281 | 0.0 | 0.0 | 2.4830587790347636e-06 | 2.576582607719427e-11 | 4.603864714634187e-12 |
| 加 50 kg | 54.581399603492336 | 2.243854982301631 | 0.0 | 0.0008783745624896255 | 1.1368683772161603e-12 | 1.4760979419897323e-09 |
| 断供 | 8.159761486581857 | 0.8217719227232537 | 344.4239159196296 | 0.0001333921287027806 | 8.970602038971265e-13 | 2.583250814429778e-13 |
| 断供重建 | 12.647888360428503 | 0.8217719227232537 | 344.4239159196296 | 0.00019330405473283463 | 4.358903520660063e-12 | 2.9992973180507123e-12 |
| 断光路再撤场 | 6.985481632095119e-10 | 8.98140732185935 | 344.4239159196296 | 1.7053025658242404e-13 | 8.269651751193995e-13 | 2.0051198037991932e-13 |

| 场景 | bank_mj | construction_mj | startup_mj | feed_mj | light_mj | stored_mj | loss_mj |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 悬停 | 4749933686 | 132594314 | 344424 | 117472000 | 1200000 | 38350366 | 120577210 |
| 六轴扰动 | 4749933686 | 132594314 | 344424 | 117472000 | 1200000 | 38350366 | 120577210 |
| 加 1 kg | 4749933686 | 132594314 | 344424 | 117472000 | 1200000 | 38350366 | 120577210 |
| 加 50 kg | 4749933686 | 132594314 | 344424 | 117472000 | 1200000 | 38350366 | 120577210 |
| 断供 | 4861966686 | 132594314 | 344424 | 5439000 | 550000 | 0 | 47544576 |
| 断供重建 | 4637348872 | 265188628 | 702316 | 97462500 | 1500000 | 44495819 | 136764365 |
| 断光路再撤场 | 4814020186 | 132594314 | 344424 | 53385500 | 500000 | 0 | 95541076 |

各场景均使用 5,000,000,000 mJ 初始余额。默认 24 拍。六轴扰动第 2 拍给 [0.04,0.09,−0.03] m/s 和 [−0.2,0.3,−0.15] rad/s，外部输入 0.04582328705853017 J，12 s 时三轴位置距稳定值均小于 10⁻⁸ m。另测 X 角增量 +0.2，同样回稳，其中一个分量近单调衰减。悬停、加 1 kg、加 50 kg 的末帧净空分别为 0.12500117020161672、0.11455841912624681 和 1.67×10⁻¹⁶ m。

第 3 拍断供，3 s 仍悬浮，3.5 s 已落座且仍亮，6 s 已熄灯，10 s 全停。重建试件共 40 拍，按上例第 22 拍复电并重建，末态净空 0.1250011702016169 m、光功率 100 W。断光路试件共 14 拍，第 2 拍 broken=["light"]，第 13 拍 isolate 包含四角及中央阻尼。

## 复跑记录

WSL Ubuntu-22.04，Elixir 1.20.5，OTP 29.1.2。服务端输入与命令如下。14 微格复现先用 mix run --no-start 执行交接原例，再在 prefab_mechanism_test.exs 固化。

```sh
cd /mnt/d/hemifuture/ex_mmo_cluster
export PATH=$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$HOME/.local/bin:$PATH
export ERL_FLAGS='+S 4:4' MIX_ENV=test HEX_OFFLINE=1 CARGO_NET_OFFLINE=true
(cd apps/voxel_region && mix test --no-start test/vertical_motion_test.exs test/magic_mass_coupling_trial_test.exs test/magic_mass_coupling_test.exs test/magic_momentum_test.exs test/magic_structure_test.exs test/workshop_design_test.exs test/workshop_exchange_test.exs test/workshop_flight_test.exs test/magic_coupling_program_test.exs test/magic_field_energy_test.exs test/coupled_assembly_test.exs test/assembly_test.exs test/rigid_motion_test.exs test/magic_ir_test.exs test/magic_signature_test.exs test/magic_cost_test.exs test/floating_island_f2_f3_test.exs test/floating_island_f4_f6_test.exs test/prefab_mechanism_test.exs test/coupled_mechanism_test.exs test/workshop_mechanism_test.exs --seed 0 --trace)
(cd apps/mmo_contracts && mix test --no-start test/mmo_contracts/floating_island_test.exs test/mmo_contracts/floating_island_wire_test.exs --seed 0 --trace)
(cd apps/world_server && mix test --no-start test/world_server/floating_island_test.exs test/world_server/floating_island_phase_ab_test.exs --seed 0 --trace)
(cd apps/scene_server && mix test --no-start test/movement/workshop_support_test.exs test/movement/kinematic_structure_test.exs --seed 0 --trace)
(cd apps/voxel_region && mix run --no-start bench/island_workshop.exs -- "$RUN_ID")
```

最终四组 162、15、7、7 项通过，共 191 项，含 177 项既有用例和 14 项新增用例。日志位于 `.demo/observe/mechanism-20261213-wBWZWZ/` 的 0.log 至 3.log。server.log 为实际文件进程，verify.py 从 apps/voxel_region 运行，模拟文件客户端验证旧六次修订及七个新场景，处理数和末修订均为 13，stop 正常退出。旧请求分别得到 settled 6750 kg、settled 6825 kg、disconnected、grounded 8650 kg、settled 24775 kg、landed 24775 kg。未启动 UE，键盘输入、画面及交互命中留给客户端。并行工作树的 world/structures.ex 有浮点 0.0 模式匹配警告。

首次四组通过后，并行改动将 Catalog 的生产摘要改为 8e259686…，其中 anchor.volley 占用编号 65。直接派生出现重复编号，原 6 项初始化失败。证据位于 .demo/observe/mechanism-20261213-c48SbX/concurrent.log。CouplingProgram.base_path/0 现在明确指向已提交 596cab4c…，仅对这份基线在内存派生 65、66，直接复用 16。初次固定后旧测试仍将试验符号表与新生产符号表做精确相等比较，见 pinned.log。已按协调者要求改为对冻结基线检查仅增两项，同时用当前生产目录拒绝试验 IR 解码、编译和建构。未修改 catalog.ex 或任何目录 JSON。两种目录的 IR 不可混用。

## 本次文件清单

以下路径相对 ex_mmo_cluster，未提交。

- 修改 `apps/voxel_region/bench/workshop_design.exs`
- 修改 `apps/voxel_region/bench/workshop_flight.exs`
- 修改 `apps/voxel_region/lib/voxel_region/assembly.ex`
- 修改 `apps/voxel_region/lib/voxel_region/rigid_motion.ex`
- 修改 `apps/voxel_region/lib/voxel_region/magic/coupling_program.ex`
- 修改 `apps/voxel_region/test/magic_coupling_program_test.exs`
- 新增 `apps/voxel_region/bench/workshop_mechanism.exs`
- 新增 `apps/voxel_region/bench/workshop_streetlamp.json`
- 新增 `apps/voxel_region/lib/voxel_region/prefab_mechanism.ex`
- 新增 `apps/voxel_region/lib/voxel_region/coupled_mechanism.ex`
- 新增 `apps/voxel_region/lib/voxel_region/mechanism_contact.ex`
- 新增 `apps/voxel_region/lib/voxel_region/mechanism_power.ex`
- 新增 `apps/voxel_region/lib/voxel_region/mechanism_vector.ex`
- 新增 `apps/voxel_region/test/prefab_mechanism_test.exs`
- 新增 `apps/voxel_region/test/coupled_mechanism_test.exs`
- 新增 `apps/voxel_region/test/workshop_mechanism_test.exs`
- 新增 `docs/10-active/magic/2026-12-13-prefab-mechanism.md`
