# 方案 B · 弱电为辅，魔法为主

## 目标和量级

清岚原单格蓄能石 24 V、20 S/m、10 MJ，容量超过施法者 5 MJ 上限。匹配负载可达 2.88 kW，载具另将内阻压到 1 mΩ。热电石 0.05 V/K、默认连通上限 27 和两路线共用高速档进一步放大倒挂。按用户指定的游戏标定收紧。

|项目|工坊弱电|魔法|
|---|---|---|
|单格能量|42 为 0.5 MJ，不能自然回补|91 稳态 1 MJ，按 AnimaField 回补|
|功率|6 V、4 S/m、0.25 Ω，单格负载至多 36 W。43 降至 0.01 V/K，同温差同阻抗下功率为原 1/25|涵道升力与矢量推进按实际灵炁预算支付|
|规模|默认每连通分量 12 个人工单元|术式预算与船载阵列各自负责|
|轨道炮|B 最高 75 m/s、55%、2.5 m|C 最高 300 m/s、85%，保留既有术式轨长输入|
|动力|热气囊、蒸汽履带辅以双支路弱电|截击机、四旋翼、质量排斥浮舟纯灵炁|

直流内阻按一米立方体和[最大功率传输定理](https://rfic.eecs.berkeley.edu/courses/ee42_100/pdf/lect6_ann.pdf#page=27)核对负载上界 V²/(4R)，不把源功率当负载。沿用[悬停动量理论](https://thesis.library.caltech.edu/14485/4/Veismann_Marcel_2022.pdf#page=21)按总盘面积、密度和实付轴功率求升力，地效仍用原游戏近似。沿用仓内 DCNetwork、AnimaField.value、Repulsor 的确定性结算，档位数值属于玩法约束。

## 开工前正交自查

1. Propulsion 按拍记整数 mJ。每运动拍只回补一次，推进不得动用负势解除储备，Repulsor 继续逐角锁定。热机每 30 拍结算。无新增连接、订阅或续租。
2. Grid 编译 Spec，ControlCompiler 保留左右位置和频道 ID，ControlRouter 负责权限与操控。Scene 只接收权威状态。目录加载失败显式报错，不向电池借能。
3. World 只在新增连接时按 CircuitAdmission 裁决。Electromagnetism 共用加速公式，由入口选择档位。冻结材料、G0 的 31 个样本及两份 manifest 不变，Hello 78 的 kind 38..42、spec_id、@kinds 与编码布局不变。
4. 由实际材料、支路电流、储能变化、轨长和出膛速度定位原因，排除客户端显示和协议编号。隔离物理反例与玩家接纳上限。

## 测试矩阵与执行计划

以 862ac2fd 为改前基线。在 WSL 使用 mix test --warnings-as-errors，证据放在 .demo/observe/weak/。纯函数先用过长高流导轨、满电双支路与全新蓝图证伪；独立 World 经 prefab 与 production_intent 测第 12 格通过、第 13 格拒绝且不扣料，冻结强源仅用来检验极限与冷恢复。真实 World 施法检查两层石墙。Simulator 逐拍观察高度、偏航、余额和账本，WorldBridge 以新地形检查登阶，Demo HTTP 和 Scene 动作检查乘员权限、复制与转移，mmo_contracts 验证编解码。清岚从冻结基础重建再独立校验。以上不覆盖 UE 画面、线上联调或性能。

## 实现和验证记录

- `Circuit.weak_battery/0` 给生产包覆写和热机提供同一套材料 42 参数。历史强源仍只用于独立夹具。重建时发现旧脚本以三元组匹配五元组，遗漏普通根，且未涵盖作者后来发布的四项。修复根匹配并直接使用现有 manifest 校验全目录，保留原有逐项检查。重建前后预制件和清单无差异，生产材料只改 42 三项与 43 一项。
- 旋翼满总距请求 450 kW，双侧各 30 kW，浮舟侧推各 92 kW。截击机、四旋翼、浮舟分别装 14、12、12 格聚灵石。每拍先用 AnimaField 闭式回补，再从扣除冻结额的余额中支付涵道和侧推，供能不足时同比降额，浮舟随后结算质量耦合。整船初值加累计回补等于余额、推进、维持、参数功和释放损耗之和。功率是魔导输入，推力与转速仍为游戏近似。
- 热气囊和履带分别由 6 格、4 格串联弱电辅助，满载单侧电机阻抗为 3 Ω、2 Ω。履带每侧蒸汽轴功至多 3.2 kW，发电至多 3 kW 且受热机余量和电池空位限制。燃料账另列轴功，电池支出等于电机功和电损之和。3.2 m/s 低速挡只限制履带增加的纵向速度。曾对整车截速，Scene 外力撞墙反例只走 0.053 m，修正后保留 0.4 m 首触距离。
- `MmoContracts.Vehicle` 仅扩展内部频道域、功率和账本。材料 51 的控阵沿用左右功能编号、G/H、驾驶席与甲板权限。ControlRouter 的字段映射无需改变。Scene 仍按四类编码，截击机通过原 spec_id 单独选择并复用四旋翼编号 1。未改 Session 编解码器、Scene 生产代码或冻结材料断言。
- 改前 `red.log` 为 75/84，通过反例观察到 27、4 m、四旋翼 12 格电池及热机超限。九项失败中一项为测试自身漏计与附件相连的三格宏格，已按合计 4 修正。另有履带工况需显式点火，整合后由副手接管并点火登阶。`scene-red.log` 为 10/11，浮舟仍有 40 MJ 电池。`pack-red.log` 拒绝旧材料 42。
- 改后 `voxel.log` 85 项、`scene.log` 11 项、`contracts.log` 423 项通过。第 13 个单元拒绝且序列、余额和占用不变。冻结强源下 B 在首块薄石板阻停，新增动能 1,406,250 mJ，总消耗 2,556,818 mJ。C 实际施法约 245 m/s，击穿两层完整石墙，穿甲功 43,200,000 mJ。G0 比对 `check.log` 33 项全同。未作 UE 客户端、线上集群、长稳或性能验收，B 的极限反例不表示正常弱电回路能达到发射门槛。

## 复跑

在隔离 worktree 根目录的 WSL Bash 中执行。日志目录为本次本地证据，复跑使用新目录。若尚未准备依赖，先在 apps/scene_server 执行 MIX_ENV=test mix deps.get。

```bash
set -euo pipefail
export PATH=$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$PATH
export VOXIM_ROOT=/mnt/d/hemifuture/Voxim MIX_ENV=test
export VOXIM_M1_ROOT=$VOXIM_ROOT/Docs/M1 VOXIM_CURRENT_WIRE=$VOXIM_ROOT/Docs/M1/fixtures/current-wire
log=$PWD/.demo/observe/weak-$(date +%s)
mkdir -p "$log"
sha256sum "$VOXIM_CURRENT_WIRE"/{*.bin,manifest*.json} >"$log/g0.sha256"
(cd apps/mmo_contracts && mix test --warnings-as-errors) 2>&1 | tee "$log/contracts.log"
sha256sum -c "$log/g0.sha256" | tee "$log/check.log"
(cd apps/voxel_region && mix test --no-start --warnings-as-errors test/{circuit_admission,circuit_admission_world,circuit,energy_material,electromagnetism,vehicle_airship,vehicle_control_router,vehicle_world_bridge}_test.exs) 2>&1 | tee "$log/voxel.log"
(cd apps/scene_server && mix test --no-start --warnings-as-errors $(find test -name '*vehicle*test.exs')) 2>&1 | tee "$log/scene.log"
cd apps/voxel_region
pack=../../deploy/gameplay/qinglan/verify_pack.exs
mix compile --warnings-as-errors
mix run --no-start --no-compile "$pack" --build | tee "$log/rebuilt.log"
mix run --no-start --no-compile "$pack" | tee "$log/pack-final.log"
mix run --no-start --no-compile -e '
alias VoxelRegion.Vehicle.{Grid, Simulator}
alias MmoContracts.Vehicle.ControlInput
for id <- [:airship, :ground_vehicle, :quad_rotor, :interceptor, :mass_repulsor] do
  {:ok, s} = Grid.by_id(id)
  c = %ControlInput{burner_lit: true, burner_open: 1.0, throttle: 1.0, switch_closed: true}
  st = Simulator.step_many(Simulator.new(s), 480, c, %{}).state
  e = st.envelope
  l = st.ledger
  balance = round((e.anima_capacity_j - e.anima_remaining_j) * 1000) + l.anima_recovered_mj - l.anima_propulsion_mj - l.anima_maintenance_mj - l.repulsor_parameter_work_mj - l.repulsor_release_loss_mj
  IO.inspect({s.id, elem(st.vel, 0), e.electric_power_w, e.anima_propulsion_w, balance})
end' | tee "$log/speeds.log"
```

## 实测快照

WSL Elixir 1.20.5 / OTP 29.1.2。以默认双乘员、无风、满开度直行 480 拍取第 8 秒快照，使用内置演示地形，非巡航极速标定。五款灵炁账差均为 0 mJ。

|型号|前进速度 m/s|电机负载 W|灵炁推进输入 kW|
|---|---:|---:|---:|
|热气囊艇|0.30|211.05|0|
|履带车|3.18|139.09|0|
|四旋翼艇|26.00|0|510|
|截击机|26.00|0|510|
|浮舟|22.00|0|184|

清岚重建和独立校验得到相同包 SHA-256 `29993c9891e2089b992ea81147a0afa43a49fa778660ea35d46a5dc2f248f4e1`。Mix 的 run 不接受 --warnings-as-errors，最终先以该选项编译，再执行两次 --no-compile，见 compile-final.log、rebuilt.log 和 pack-final.log。
