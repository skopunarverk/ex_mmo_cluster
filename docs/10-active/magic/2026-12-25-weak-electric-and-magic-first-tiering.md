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

- `Circuit.weak_battery/0` 给生产包覆写和热机提供同一套材料 42 参数。历史强源仍只用于独立夹具。重建时发现旧脚本以三元组匹配五元组，遗漏普通根，且未涵盖作者后来发布的四项。按文件名匹配作者清单，校验全部 16 个普通根与 16 个精细叶，三项新组合根检查闭包和直接子节点数量，纯组合根另检查无本地格。重建前后预制件和清单无差异，生产材料只改 42 三项与 43 一项。
- 旋翼满总距请求 450 kW，双侧各 30 kW，浮舟侧推各 92 kW。截击机、四旋翼、浮舟分别装 14、12、12 格聚灵石。每拍先用 AnimaField 闭式回补，再从扣除冻结额的余额中支付涵道和侧推，供能不足时同比降额，浮舟随后结算质量耦合。整船初值加累计回补等于余额、推进、维持、参数功和释放损耗之和。功率是魔导输入，推力与转速仍为游戏近似。
- 热气囊和履带分别由 6 格、4 格串联弱电辅助，满载单侧电机阻抗为 3 Ω、2 Ω。履带每侧蒸汽轴功至多 3.2 kW，发电至多 3 kW 且受热机余量和电池空位限制。燃料账另列轴功，电池支出等于电机功和电损之和。3.2 m/s 低速挡只限制履带增加的纵向速度。曾对整车截速，Scene 外力撞墙反例只走 0.053 m，修正后保留 0.4 m 首触距离。
- `MmoContracts.Vehicle` 仅扩展内部频道域、功率和账本。材料 51 的控阵沿用左右功能编号、G/H、驾驶席与甲板权限。ControlRouter 的字段映射无需改变。Scene 仍按四类编码，截击机通过原 spec_id 单独选择并复用四旋翼编号 1。未改 Session 编解码器、Scene 生产代码或冻结材料断言。
- 改前 `red.log` 为 75/84，通过反例观察到 27、4 m、四旋翼 12 格电池及热机超限。九项失败中一项为测试自身漏计与附件相连的三格宏格，已按合计 4 修正。另有履带工况需显式点火，整合后由副手接管并点火登阶。`scene-red.log` 为 10/11，浮舟仍有 40 MJ 电池。`pack-red.log` 拒绝旧材料 42。
- 审查修正后 `voxel.log` 113 项、`scene.log` 11 项、`contracts.log` 423 项通过。第 13 个单元拒绝且序列、余额和占用不变。冻结强源下 B 在首块薄石板阻停，新增动能 1,406,250 mJ，总消耗 2,556,818 mJ。C 实际施法约 245 m/s，击穿两层完整石墙，穿甲功 43,200,000 mJ。G0 比对 `check.log` 33 项全同。未作 UE 客户端、线上集群、长稳或性能验收，B 的冻结强源只用于验证极限，生产弱电负例见下。

## 576731b3 审查修正及最新证据

审查前的材料对比只看了材料行，漏掉标签和工具。修正前 `.demo/observe/weak-review/red.log` 有 6 项失败（46/52 通过），重现工具 26 缺失、混装电池从 500 kJ 清零、300 拍回补为零、欠储未拒绝、单炮少一毫焦仍发射、双炮第二发只扣 727271 mJ。完整结构对比在 tags 数量 37 对 36 时失败，见 compare-red.log。

1. 清岚从工具 26 派生推击标签，默认校验工具全行与标签。以 862ac2fd 为基准，递归比较对象键、数组顺序、类型和数值，唯一变化为 42 的 24 → 6 V/m、20 → 4 S/m、10 MJ → 0.5 MJ，以及 43 的 0.05 → 0.01 V/K。37 个标签、17 个工具、17 个物品和 92 行材料均保留，见 compare.log。重建与独立校验输出逐字节一致。
2. 混装电池原额传递，不给魔导推进借电。Repulsor 保留未兑现的亚毫焦回补参与下一拍 AnimaField.value，只将整数部分写入账本，欠储显式拒绝。双机覆盖停转、无石、低余额按比例降额。12 格阵列轻推消耗 15000 mJ 后，空转 300 拍回补 124 mJ，8100 拍内吸附回满，逐拍账差均为零，见 compat.log。
3. 按 [Elixir round/1](https://hexdocs.pm/elixir/Kernel.html#round/1) 的正数半数进位规则，整数动能 K、预算 B、效率百分数 p 满足 200K < (2B+1)p 时才可支付。各源整毫焦向下取整，按累计份额作差分摊，亚毫焦留在原电池。727.272 J 不发射，727.273 J 刚好以 40 m/s 发射。两炮共用 3284.090 J 时仅第一炮发射，再多 1 mJ 才允许第二炮。生产材料的十微格 U 形闭路通过 Circuit.plan 求解，测试将低功率过滤阈值设为零，电枢仍只有约 0.375 A，远低于 100 A，detect_launches 返回空。该负例只覆盖所述拓扑。
4. 本轮新证据在 `.demo/observe/weak-review/`。VoxelRegion 九文件 113 项、Scene 全部载具 11 项、mmo_contracts 全部 423 项，合计 547 项通过。area.log 单跑空手工具所在文件 20 项通过，已计入上述 113 项。check.log 核对 31 个 G0 二进制文件和两份 manifest，全部一致。未改历史材料夹具或线协议。

## 兼容与残余风险

- **旧世界不能在线热切**。材料 42 的持久储能轴改变，已对父版和新包实跑 `ParameterEvolution.compatible?/2` 得到 false。World 按既有契约返回 `:property_version_in_use`。仅用于新世界或带显式迁移的切换，本轮未实施旧世界迁移。
- **UE 消费端尚待配套**。只读核查 Voxim 的 `Source/Voxim/VoxelRender/VoxelVehicleReplica.cpp:273-281` 仍以 `lift_current_a` 驱动升力桨。纯魔导艇此值为零，可能出现已飞行但桨静止。测试用 `Source/VoximTestOnly/VoxelRender/VoxelAirshipDemoActor.cpp:636-655` 未计入 `steam_work_mj` 与 `anima_propulsion_mj`，客户端演示账可能出现差额。保持 Hello 78 冻结，本轮未修改 UE，也未实跑客户端。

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
(cd apps/voxel_region && mix test --no-start --warnings-as-errors test/{area_tool_world,circuit_admission,circuit_admission_world,circuit,energy_material,electromagnetism,vehicle_airship,vehicle_control_router,vehicle_world_bridge}_test.exs) 2>&1 | tee "$log/voxel.log"
(cd apps/scene_server && mix test --no-start --warnings-as-errors $(find test -name '*vehicle*test.exs')) 2>&1 | tee "$log/scene.log"
cd apps/voxel_region
mix test --no-start --no-compile --warnings-as-errors test/area_tool_world_test.exs | tee "$log/area.log"
pack=../../deploy/gameplay/qinglan/verify_pack.exs
mix compile --warnings-as-errors
mix run --no-start --no-compile "$pack" --build | tee "$log/build.log"
mix run --no-start --no-compile "$pack" | tee "$log/pack.log"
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

### 目录比对与兼容性探针

本机隔离 worktree 的 Git 元数据指向 Windows 盘符。在仓库根目录用 PowerShell 导出父版本，只读原始内容。下例使用本轮证据目录，复跑可替换为新的同名输入目录。

```powershell
New-Item -ItemType Directory -Force .demo/observe/weak-review
$parent = git show 862ac2fd:deploy/gameplay/qinglan/properties.json
[IO.File]::WriteAllText("$PWD/.demo/observe/weak-review/parent.json", $parent)
```

回到根目录，用上述 WSL 环境执行。

```bash
python3 - <<'PY'
import json
from pathlib import Path
base=json.loads(Path(".demo/observe/weak-review/parent.json").read_text())
new=json.loads(Path("deploy/gameplay/qinglan/properties.json").read_text())
expected={42:{"battery_volts_per_m":6,"electrical_conductivity":4,"battery_energy_per_macro_j":500000},43:{"seebeck_v_per_k":0.01}}
for mat in base["materials"]:
    mid=mat["material_id"]
    for k,v in expected.get(mid,{}).items():
        assert mat[k]!=v
        print(mid,k,mat[k],v)
        mat[k]=v
def check(a,b,path):
    assert type(a)==type(b),path
    if isinstance(a,dict):
        assert a.keys()==b.keys(),path
        for key in a: check(a[key],b[key],path+[key])
    elif isinstance(a,list):
        assert len(a)==len(b),(path,len(a),len(b))
        for i in range(len(a)): check(a[i],b[i],path+[i])
    else: assert a==b,(path,a,b)
check(base,new,[])
print("Full structural equality after the four edits",len(new["tags"]),len(new["tools"]),len(new["items"]),len(new["materials"]))
PY
cd apps/voxel_region
mix run --no-start --no-compile -e '
alias VoxelRegion.{Damage, ParameterEvolution}
alias VoxelRegion.Vehicle.{Grid,Simulator}
alias MmoContracts.Vehicle.ControlInput
old = Damage.load("../../.demo/observe/weak-review/parent.json")
current = Damage.load("../../deploy/gameplay/qinglan/properties.json")
false = ParameterEvolution.compatible?(old,current)
IO.puts("compatible? false")
{:ok, spec} = Grid.quad_rotor_skiff()
sim = Simulator.step(Simulator.new(spec), %ControlInput{switch_closed: true, throttle: 0.015})
Enum.reduce(1..8100, sim, fn i, s ->
  next = Simulator.step(s, %ControlInput{})
  bank = next.state.repulsor
  l = next.state.ledger
  0 = bank.capacity_mj + l.anima_recovered_mj - bank.balance_mj - l.anima_propulsion_mj
  if i in [300, 8100], do: IO.inspect({i, l.anima_recovered_mj, bank.balance_mj})
  next
end)'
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

清岚重建和独立校验得到相同包 SHA-256 `931b517ba9e231e1d9a9f0053197e83d3d5d580c9ce5da5e21886b2fe9063f83`。Mix 的 run 不接受 --warnings-as-errors，最终先以该选项编译，再执行两次 --no-compile，见 compile.log、build.log 和 pack.log。
