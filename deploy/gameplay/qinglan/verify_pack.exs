# 在 apps/voxel_region 执行 mix run --no-start ../../deploy/gameplay/qinglan/verify_pack.exs
# 单独生成作业炉追加 --build-furnace。全包重建 --build 使用同级 Voxim 的冻结发布目录。
alias VoxelRegion.Prefab
alias VoxelRegion.Prefab.{Catalog, DiskCodec}
dir = Path.join(__DIR__, "prefabs")
path = Path.join(__DIR__, "properties.json")
manifest = Path.join(dir, "manifest.json")
hex = fn bytes -> Base.encode16(bytes, case: :lower) end
sha = fn bytes -> hex.(:crypto.hash(:sha256, bytes)) end

furnace = "stone_smelting_furnace.vxpd"

forge_file = "stone_hearth_forge.vxpd"
sluice_file = "ore_wash_sluice.vxpd"
roots = [
  {forge_file, "石砌熔炼锻炉", 24, 1, 0},
  {sluice_file, "简易洗矿溜槽", 49, 1, 0},
  {furnace, "石砌熔炼锻炉（作业版）", 24, 1, 0},
  {"dag_sub_chamfer_pillar.vxpd", "奇观构件·精琢倒角石木立柱", 49, 1, 0},
  {"dag_sub_fluted_marble_pillar.vxpd", "奇观构件·鎏金凹槽石雕立柱", 47, 1, 0},
  {"dag_sub_gothic_arch_span.vxpd", "奇观构件·哥特木石尖拱跨梁", 47, 1, 0},
  {"dag_sub_walkable_stair.vxpd", "奇观构件·八阶礼仪缓坡石阶", 47, 1, 0},
  {"dag_sub_stained_lancet_bay.vxpd", "奇观构件·彩绘花窗尖拱墙段", 50, 1, 0},
  {"dag_guild_arcade_kiosk.vxpd", "行会拱廊陈列亭", 48, 3, 6},
  {"dag_mod_grand_stairway.vxpd", "奇观模块·四级礼仪大阶梯组", 46, 2, 4},
  {"dag_mod_cloister_wing.vxpd", "奇观模块·哥特彩窗回廊翼楼", 47, 4, 4},
  {"dag_mod_spire_tower.vxpd", "奇观模块·飞扶壁彩窗钟楼高塔", 48, 3, 4},
  {"dag_wonder_celestial_sanctum.vxpd", "星穹回廊大圣堂奇观", 51, 8, 8},
  {"dag_guild_scholar_desk_set.vxpd", "行会学者雕花书案与星晶沙漏组", 49, 2, 1},
  {"dag_royal_griffin_statue.vxpd", "皇家狮鹫纹章守卫整像", :children_only, 3, 2},
  {"dag_astral_belfry_shrine.vxpd", "星盘玫瑰钟亭整座圣殿", :children_only, 9, 26}
]

fines = [
  {"fine64_decor.vxpd", "青石拱门", Prefab.Fine.id(), %{11 => 2124}, 14, 1},
  {"fine64_solid.vxpd", "精雕石砌壁垛", Prefab.Fine.solid_id(), %{11 => 86016}, 168, 0},
  {"fine64_solid_alt.vxpd", "阶梯石墩", Prefab.Fine.solid_alt_id(), %{11 => 45056}, 88, 0},
  {"fine64_belfry_corner_y0.vxpd", "星盘钟亭·螺旋柱基座", Prefab.Fine.belfry_id("fine64_belfry_corner_y0.vxpd"), %{10 => 3063, 12 => 16322, 18 => 789, 46 => 16688, 47 => 17761, 48 => 4056}, 200, 0},
  {"fine64_belfry_corner_y1.vxpd", "星盘钟亭·螺旋柱与街灯", Prefab.Fine.belfry_id("fine64_belfry_corner_y1.vxpd"), %{10 => 3101, 12 => 6968, 18 => 1301, 46 => 8736, 47 => 13725, 48 => 3766, 49 => 176, 91 => 1521}, 177, 0},
  {"fine64_belfry_corner_y2.vxpd", "星盘钟亭·玫瑰拱肩挑檐", Prefab.Fine.belfry_id("fine64_belfry_corner_y2.vxpd"), %{10 => 8972, 12 => 252, 18 => 658, 46 => 21552, 47 => 13609, 48 => 4630, 49 => 5770, 91 => 832}, 193, 0},
  {"fine64_belfry_arch_y2.vxpd", "星盘钟亭·尖券三叶拱冠", Prefab.Fine.belfry_id("fine64_belfry_arch_y2.vxpd"), %{10 => 8904, 18 => 440, 46 => 3860, 47 => 15244, 48 => 4310, 49 => 7586}, 168, 0},
  {"fine64_belfry_astral_y2.vxpd", "星盘钟亭·悬吊浑天星盘钟", Prefab.Fine.belfry_id("fine64_belfry_astral_y2.vxpd"), %{10 => 635, 18 => 2453, 48 => 2383, 91 => 1092}, 147, 0},
  {"fine64_belfry_corner_y3.vxpd", "星盘钟亭·哥特角尖塔", Prefab.Fine.belfry_id("fine64_belfry_corner_y3.vxpd"), %{18 => 132, 47 => 2936, 48 => 2508, 49 => 836}, 39, 0},
  {"fine64_belfry_dome_y3.vxpd", "星盘钟亭·鱼鳞肋拱花窗", Prefab.Fine.belfry_id("fine64_belfry_dome_y3.vxpd"), %{10 => 916, 18 => 176, 47 => 3684, 48 => 6888, 49 => 2892}, 96, 0},
  {"fine64_belfry_spire_y3.vxpd", "星盘钟亭·采光亭星月尖塔", Prefab.Fine.belfry_id("fine64_belfry_spire_y3.vxpd"), %{10 => 306, 18 => 1618, 47 => 11062, 48 => 9639, 49 => 2592}, 179, 0},
  {"fine64_alchemist_lectern.vxpd", "炼金星象典籍台", Prefab.Fine.belfry_id("fine64_alchemist_lectern.vxpd"), %{18 => 735, 47 => 871, 48 => 882, 49 => 3020, 91 => 300}, 82, 1},
  {"fine64_equatorial_sundial.vxpd", "赤道日晷罗盘石座", Prefab.Fine.belfry_id("fine64_equatorial_sundial.vxpd"), %{10 => 3904, 12 => 1196, 18 => 1056, 47 => 8472, 48 => 10142, 91 => 88}, 138, 0},
  {"fine64_griffin_pedestal.vxpd", "狮鹫纹章守卫雕像·基座", Prefab.Fine.belfry_id("fine64_griffin_pedestal.vxpd"), %{10 => 7638, 12 => 27350, 18 => 976, 46 => 16656, 47 => 31992, 48 => 17854, 91 => 60}, 302, 0},
  {"fine64_griffin_statue.vxpd", "狮鹫纹章守卫雕像·展翼身", Prefab.Fine.belfry_id("fine64_griffin_statue.vxpd"), %{10 => 6498, 12 => 2920, 18 => 2930, 47 => 19548, 48 => 1034, 91 => 114}, 206, 0},
  {"fine64_guild_astrolabe_chalice.vxpd", "行会浑天星晶沙漏爵", Prefab.Fine.belfry_id("fine64_guild_astrolabe_chalice.vxpd"), %{18 => 1825, 47 => 824, 48 => 1020, 91 => 1720}, 50, 0}
]
ore_sense = VoxelRegion.World.Items.starter_prospect_tool()
push = %{
  "action" => "damage.impact.push",
  "aim_max_deg" => 60,
  "area_offset_m" => 1.1,
  "area_radius_m" => 0.95,
  "body_impact" => %{"contact_kind" => "blunt", "energy_j" => 380.0, "impulse_ns" => 165.0},
  "display_name" => "空手推击",
  "id" => "damage.impact.push",
  "interval_seconds" => 0.45,
  "power" => 30,
  "range_macro" => 2.2,
  "target_mode" => "object",
  "tool_id" => 26
}
push_tag = Map.take(push, ["id", "display_name"])

# 清岚五档采掘硬度与血量表（严格复用既有 max(0, power - defense) * multiplier 权威公式，不改冻结基础目录与线协议）。
mining_tiers = %{
  # 软土/表层覆盖（徒手 2 击 / 1.0 s，铜镐 1 击）
  1 => {50, 2}, 2 => {50, 2}, 3 => {50, 2}, 4 => {50, 2}, 5 => {50, 2}, 6 => {50, 2}, 7 => {50, 2}, 8 => {50, 2},
  # 木质（徒手 3 击）
  19 => {70, 2}, 49 => {70, 2},
  # 常见岩层与煤矿（徒手 5 击，石镐 4 击，铜镐 2 击）
  9 => {100, 10}, 10 => {100, 10}, 11 => {100, 10}, 12 => {100, 10}, 14 => {100, 10}, 15 => {100, 10},
  # 坚岩与初阶铜矿（徒手 9 击，石镐 6 击，铜镐 2 击）
  13 => {120, 16}, 16 => {120, 16}, 89 => {120, 16},
  # 深层铁矿与富铜（徒手 27 击，石镐 14 击，铜镐 3 击）
  17 => {160, 24}, 90 => {160, 24},
  # 深层珍稀与锻造金属（徒手 0 伤 :ineffective_tool，石镐可慢凿，铜镐 5 击）
  18 => {200, 32}, 23 => {200, 32}, 24 => {200, 32}, 40 => {200, 32}
}

# 清岚高密度矿脉物理标定（让含金矿岩密度 6800 kg/m³ 与普通岩石 ≤2900 / 铜矿 4200 / 铁矿 5200 形成真实物理梯度，
# 使〈探〉物理场法术按 density > 5800 可自然筛出深层金矿与锻造金属，而无需按材料 ID 写死列表）。
density_overrides = %{
  18 => 6800
}

electrical_overrides = %{
  42 => VoxelRegion.Circuit.weak_battery(),
  43 => %{"seebeck_v_per_k" => 0.01}
}

if System.argv() == ["--build"] do
  digest = "d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199"

  root = System.get_env("VOXIM_ROOT") || Path.expand("../../../../Voxim", __DIR__)
  raw = File.read!(Path.join(root, "Content/Voxel/Properties/Playable/Published/#{digest}.json"))

  ^digest = sha.(raw)

  data =
    Jason.decode!(raw)
    |> Map.update!("materials", fn mats ->
      Enum.map(mats, fn mat ->
        mat =
          case Map.get(mining_tiers, mat["material_id"]) do
            {hp, defn} -> Map.merge(mat, %{"max_hp_per_macro" => hp, "defense" => defn})
            nil -> mat
          end

        mat = Map.merge(mat, Map.get(electrical_overrides, mat["material_id"], %{}))

        case Map.get(density_overrides, mat["material_id"]) do
          nil -> mat
          rho -> Map.put(mat, "density_kg_m3", rho)
        end
      end)
    end)
    |> Map.put("items", MmoContracts.Items.default_raw_items())
    |> Map.update!("tags", fn tags ->
      # 基础标签按 ID 排列，保留清岚追加的地脉透视在末尾。
      Enum.sort_by([push_tag | tags], & &1["id"]) ++ [Map.take(ore_sense, ["id", "display_name"])]
    end)
    |> Map.update!("tools", fn tools ->
      Enum.map(tools, fn
        %{"tool_id" => 24, "action" => "ore.sort"} = tool ->
          Map.put(tool, "sluice_core_materials", [49])

        tool ->
          tool
      end) ++ [ore_sense, push]
    end)

  File.write!(path, Jason.encode!(data))

  # Y 向上，锻台正面留空，溜槽底板的上表面可接触水。
  forge =
    for(x <- -1..1, z <- -1..1, do: {{x, 0, z}, 11}) ++
      for(x <- -1..1, y <- 1..2, do: {{x, y, 1}, 11}) ++
      [{{-1, 1, 0}, 11}, {{1, 1, 0}, 11}, {{0, 1, 0}, 24}, {{0, 3, 1}, 11}]

  sluice =
    for(z <- -2..2, do: {{0, 0, z}, 49}) ++
      for(x <- [-1, 1], z <- -2..2, do: {{x, 1, z}, 19}) ++
      for x <- [-1, 1], z <- [-2, 2], do: {{x, 0, z}, 11}

  for {file, macros} <- [{forge_file, forge}, {sluice_file, sluice}] do
    bytes = Prefab.encode(%{cells: [], macro_cells: macros, children: []})
    File.write!(Path.join(dir, file), DiskCodec.encode!(bytes))
  end
end

if System.argv() in [["--build"], ["--build-furnace"]] do
  # 日式西幻 / 欧式奇幻石砌微格熔炼锻炉（宏格热核主体 + 薄壳 1/8 m 微格立面 + 4 条 VXPD v10 绑定）：
  # - 宏格承重与热核（23 宏格）：中心煤膛 (0,1,0) + 上腔矿室 (0,2,0) 由五面三合土 81 锁热，右侧 (1,1,0) 为唯一外露铜锻台
  #   （三面灰砖 55 保温、顶面三合土 81、正面敞开石拱工位）；实心基座与四隅石柱直接用宏格，减少冗余热节点与建造消耗。
  # - 薄壳微格外观：阶梯花岗岩地台与灰坑小龛、深凹石拱与耐热暗铁观火栅（RoofTile 48 耐热百万 K，12/64 透空兼顾
  #   真实见火、防洒料与 ~2000 K 煤温平衡）、左侧锻铁壁灯（2×2×2 荧光石）与铆钉铁箍、右侧锻台石拱与阶梯斜扶壁、
  #   悬挑石牛腿壁炉台、铁箍坩埚门浮雕、八层收分烟罩、隅石烟囱、四面哥特拱窗排烟塔与深灰板岩尖顶铜刹。
  coal = [{0, 1, 0}]
  ore = [{0, 2, 0}]

  shell = [
    # Y = 0 承重基座与双前柱脚（后底敞开加快煤底与煤背停火散热）
    {{-1, 0, -1}, 46},
    {{1, 0, -1}, 46},
    {{-1, 0, 0}, 46},
    {{0, 0, 0}, 46},
    {{1, 0, 0}, 55},
    {{2, 0, 0}, 46},
    # Y = 1 左砌石柱、煤膛两侧（左灰褐砌石 46、右外露铜锻台 24）、右灰砖保温护壁与后壁
    {{-1, 1, -1}, 46},
    {{-1, 1, 0}, 46},
    {{1, 1, 0}, 24},
    {{2, 1, 0}, 55},
    {{0, 1, 1}, 46},
    {{1, 1, 1}, 55},
    # Y = 2 四实心转角砌石柱 + 矿室四面三合土绝热内衬
    {{-1, 2, -1}, 46},
    {{1, 2, -1}, 46},
    {{-1, 2, 1}, 46},
    {{1, 2, 1}, 46},
    {{0, 2, -1}, 81},
    {{-1, 2, 0}, 81},
    {{1, 2, 0}, 81},
    {{0, 2, 1}, 81},
    # Y = 3 矿室顶盖三合土绝热内衬
    {{0, 3, 0}, 81}
  ]

  reserved_macros = MapSet.new(Enum.map(shell, &elem(&1, 0)) ++ coal ++ ore)

  put_box = fn acc, xs, ys, zs, mat ->
    for x <- xs, y <- ys, z <- zs, reduce: acc do
      m -> Map.put(m, {x, y, z}, mat)
    end
  end

  del_box = fn acc, xs, ys, zs ->
    for x <- xs, y <- ys, z <- zs, reduce: acc do
      m -> Map.delete(m, {x, y, z})
    end
  end

  # 材质常量（全部位于正式青岚白名单 VOXIM_PRODUCTION_MATERIALS）
  masonry = 46
  dressed = 47
  iron = 48
  brick = 55
  copper = 24
  glow = 23

  micro = %{}

  # 1. Y = 0 阶梯石砌基座（深灰板岩踢脚 + 灰褐砌石台基）、前炉台挑檐与中央灰坑拱龛（薄壳轻热容）
  micro =
    micro
    # 中央 (0,0,-1) 灰坑壁龛：深灰板岩底阶、砌石台基、左右雕石墩、顶面炉台石板与暗铁薄背板
    |> put_box.(0..7, 0..0, -9..-6, iron)
    |> put_box.(0..7, 1..1, -9..-6, masonry)
    |> put_box.(0..0, 2..6, -8..-6, dressed)
    |> put_box.(7..7, 2..6, -8..-6, dressed)
    |> put_box.(1..6, 2..5, -5..-5, iron)
    |> put_box.(0..7, 6..7, -9..-5, dressed)
    |> put_box.(1..6, 5..5, -8..-7, dressed)
    # 左右前侧底圈阶梯台基（底层深灰板岩 48 压脚，上层灰褐砌石 46 过渡）
    |> put_box.(-9..-1, 0..0, -10..-9, iron)
    |> put_box.(0..7, 0..0, -10..-10, iron)
    |> put_box.(8..16, 0..0, -10..-9, iron)
    |> put_box.(16..24, 0..0, -1..-1, iron)
    |> put_box.(-9..-9, 0..0, -8..7, iron)
    |> put_box.(24..24, 0..0, 0..7, iron)
    |> put_box.(-9..-1, 1..1, -10..-9, masonry)
    |> put_box.(0..7, 1..1, -10..-10, masonry)
    |> put_box.(8..16, 1..1, -10..-9, masonry)
    |> put_box.(16..24, 1..1, -1..-1, masonry)
    |> put_box.(-9..-9, 1..1, -8..7, masonry)
    |> put_box.(24..24, 1..1, 0..7, masonry)
    # 后外角双细长雕石落柱（位于外角 z 14..15，距煤背与左墙留空，零热学影响且 360° 稳固落地）
    |> put_box.(-8..-7, 0..0, 14..15, iron)
    |> put_box.(-8..-7, 1..15, 14..15, dressed)
    |> put_box.(-8..-7, 14..15, 10..13, dressed)
    |> put_box.(14..15, 0..0, 14..15, iron)
    |> put_box.(14..15, 1..7, 14..15, dressed)
    # 炉台腰线挑檐（y = 7，绕炉前侧）
    |> put_box.(-9..-1, 7..7, -9..-9, dressed)
    |> put_box.(8..16, 7..7, -9..-9, dressed)
    |> put_box.(-9..-9, 7..7, -8..7, dressed)
    |> put_box.(24..24, 7..7, 0..7, dressed)
    |> put_box.(16..23, 7..7, -1..-1, dressed)
    |> put_box.(16..23, 7..7, 8..8, dressed)

  # 2. 正面深凹石拱与耐热暗铁观火门（宏格 (0,1,-1)，x 0..7, y 8..15, z -8..-1）
  # z = -1 为 1 微格薄暗铁膛板（RoofTile 48 耐热百万 K，轻热容），中央开 2×2 醒目火心观火口（4/64 透空）
  micro =
    micro
    |> put_box.(0..7, 8..15, -1..-1, iron)
    |> del_box.(3..4, 10..11, -1..-1)
    # 外层深凹半圆雕石拱券（z -8..-6，薄拱深腔强立体感）
    |> then(fn m ->
      for x <- 0..7, y <- 8..15, z <- -8..-6, reduce: m do
        acc ->
          dx = x - 3.5
          dy = y - 10.5
          r2 = dx * dx + dy * dy
          in_opening = x in 1..6 and y >= 9 and (y <= 10 or r2 < 7.5)

          cond do
            in_opening ->
              acc

            y == 8 ->
              Map.put(acc, {x, y, z}, iron)

            (x in [0, 7] and y <= 12) or (y >= 11 and r2 <= 14.5) ->
              Map.put(acc, {x, y, z}, dressed)

            true ->
              Map.put(acc, {x, y, z}, masonry)
          end
      end
    end)
    # 拱腔四边内衬暗铁连接框（z -5..-2，闭合缝隙且外框清晰衬托中央 2×2 火心）
    |> put_box.(0..7, 8..8, -5..-2, iron)
    |> put_box.(0..0, 9..15, -5..-2, iron)
    |> put_box.(7..7, 9..15, -5..-2, iron)
    |> put_box.(1..6, 15..15, -5..-2, iron)
    # 观火口两侧立铁柱装饰（z = -2，强化欧式铁匠炉门层次）
    |> put_box.(2..2, 9..12, -2..-2, iron)
    |> put_box.(5..5, 9..12, -2..-2, iron)
    |> put_box.(2..5, 12..12, -2..-2, iron)
    # 凸出雕石拱心石（z = -9）与暗铁拱脚饰钉
    |> put_box.(3..4, 14..15, -9..-9, dressed)
    |> put_box.(0..0, 11..11, -9..-9, iron)
    |> put_box.(7..7, 11..11, -9..-9, iron)

  # 3. 左侧砌石柱外饰：隅石壁柱、锻铁箍带与铆钉、悬挑锻铁荧光石壁灯（挂于凉区 (-1,1,-2)）
  micro =
    micro
    # 左角交替隅石装饰（1 微格薄贴）
    |> put_box.(-9..-9, 8..9, -8..-7, dressed)
    |> put_box.(-9..-9, 12..13, -8..-7, dressed)
    |> put_box.(-8..-7, 8..9, -9..-9, dressed)
    |> put_box.(-8..-7, 12..13, -9..-9, dressed)
    # 水平锻铁箍带与双铜铆钉
    |> put_box.(-9..-1, 11..11, -9..-9, iron)
    |> put_box.(-9..-9, 11..11, -8..7, iron)
    |> put_box.(-6..-6, 11..11, -9..-9, copper)
    |> put_box.(-2..-2, 11..11, -9..-9, copper)
    # 悬挑锻铁笼壁灯（2×2×2 = 8 枚荧光石灯芯，挂于左柱前上方）
    |> put_box.(-5..-4, 15..15, -11..-9, iron)
    |> put_box.(-5..-4, 14..14, -11..-11, iron)
    |> put_box.(-6..-3, 13..13, -12..-9, iron)
    |> put_box.(-6..-3, 10..10, -12..-9, iron)
    |> put_box.(-6..-6, 11..12, -12..-12, iron)
    |> put_box.(-3..-3, 11..12, -12..-12, iron)
    |> put_box.(-6..-6, 11..12, -9..-9, iron)
    |> put_box.(-3..-3, 11..12, -9..-9, iron)
    |> put_box.(-5..-4, 11..12, -11..-10, glow)

  # 4. 右侧外露铜锻台拱门工位（宏格 (1,1,-1) 中央留 5×4 精致锻造口，保温提速且清晰直视并操作铜锻台 (1,1,0)）与右斜扶壁
  micro =
    micro
    # 锻台拱门石框与加厚锻台铁护台（保留中央 x 9..13, y 10..13 宽 62.5 cm × 高 50 cm 敞开见铜）
    |> put_box.(8..8, 8..15, -8..-6, dressed)
    |> put_box.(14..15, 8..15, -8..-6, dressed)
    |> put_box.(8..15, 14..15, -8..-6, dressed)
    |> put_box.(9..9, 13..13, -8..-6, dressed)
    |> put_box.(13..13, 13..13, -8..-6, dressed)
    |> put_box.(15..15, 8..15, -5..-3, masonry)
    # 锻台前沿双层锻铁护台（y 8..9，既像真实铁匠砧座护沿又减少无谓辐射泄热）
    |> put_box.(8..14, 8..9, -8..-6, iron)
    # 右扶壁 (2,1,0) 轻量化转角隅石、铁箍与顶部阶梯斜坡石帽（y 16..20）
    |> put_box.(22..23, 8..15, -1..-1, dressed)
    |> put_box.(16..23, 11..11, -1..-1, iron)
    |> put_box.(24..24, 11..11, 0..7, iron)
    |> put_box.(16..23, 11..11, 8..8, iron)
    |> put_box.(16..24, 16..16, -1..8, dressed)
    |> put_box.(16..21, 17..17, 0..7, dressed)
    |> put_box.(16..19, 18..18, 0..7, masonry)
    |> put_box.(16..17, 19..19, 0..7, dressed)
    # 背面悬挑石牛腿（承托上层后角，同时保持 (0,1,1) 与 (-1,1,0) 后侧大面积通风快冷）
    |> put_box.(-8..-5, 14..15, 8..13, dressed)
    |> put_box.(-8..-6, 12..13, 8..10, dressed)
    |> put_box.(14..15, 8..15, 16..16, dressed)
    |> put_box.(0..15, 11..11, 16..16, iron)

  # 5. 上腔熔炼窑体、悬挑石牛腿壁炉台与锻铁坩埚门浮雕（Y = 2，薄壳完全遮盖三合土 81）
  micro =
    micro
    # 四枚雕石牛腿（corbels）与正面悬挑石壁炉台（z -11..-9）
    |> put_box.(-7..-6, 16..16, -10..-9, dressed)
    |> put_box.(-1..0, 16..16, -10..-9, dressed)
    |> put_box.(7..8, 16..16, -10..-9, dressed)
    |> put_box.(13..14, 16..16, -10..-9, dressed)
    |> put_box.(-9..16, 17..17, -11..-9, dressed)
    # 正面薄石砖包覆（1 微格厚，完全遮盖 {0,2,-1}=81 并统一立面质感）
    |> put_box.(-8..15, 18..22, -9..-9, masonry)
    |> put_box.(-6..-2, 18..22, -9..-9, brick)
    |> put_box.(9..13, 18..22, -9..-9, brick)
    |> put_box.(-8..-7, 18..22, -9..-9, dressed)
    |> put_box.(14..15, 18..22, -9..-9, dressed)
    # 中央锻铁坩埚投矿门浮雕 + 铜把手与铆钉
    |> put_box.(1..6, 18..22, -10..-10, iron)
    |> put_box.(2..5, 19..21, -10..-10, brick)
    |> put_box.(1..6, 20..20, -10..-10, iron)
    |> put_box.(3..4, 20..20, -11..-11, copper)
    |> put_box.(2..5, 22..22, -10..-10, dressed)
    # 左右背面 1 微格薄壁包覆（完全遮盖三合土 81）+ 檐口与水平铁箍
    |> put_box.(-9..16, 23..23, -10..-9, dressed)
    |> put_box.(-9..16, 23..23, 16..16, dressed)
    |> put_box.(-9..-9, 16..23, -8..15, masonry)
    |> put_box.(-9..-9, 17..17, -8..15, dressed)
    |> put_box.(-9..-9, 23..23, -8..15, dressed)
    |> put_box.(-9..-9, 20..20, -8..15, iron)
    |> put_box.(16..16, 16..23, -8..15, masonry)
    |> put_box.(16..16, 17..17, -8..15, dressed)
    |> put_box.(16..16, 23..23, -8..15, dressed)
    |> put_box.(16..16, 20..20, -8..15, iron)
    |> put_box.(-8..15, 16..22, 16..16, masonry)
    |> put_box.(-8..15, 17..17, 16..16, dressed)
    |> put_box.(-8..15, 20..20, 16..16, iron)

  # 6. 八层平滑收分薄壳烟罩（Y = 3，y ∈ 24..31，1 微格薄壁环绕中心宏格 (0,3,0)=81）
  micro =
    for y <- 24..31, reduce: micro do
      acc ->
        dy = y - 24
        lo = -8 + round(dy * 0.9)
        hi = 15 - round(dy * 0.9)

        for x <- lo..hi, z <- lo..hi,
            x == lo or x == hi or z == lo or z == hi,
            reduce: acc do
          m ->
            at_corner = (x <= lo + 1 or x >= hi - 1) and (z <= lo + 1 or z >= hi - 1)

            mat =
              cond do
                y == 24 -> dressed
                y == 28 and at_corner -> copper
                y == 28 -> iron
                at_corner -> dressed
                rem(y, 2) == 0 -> masonry
                true -> brick
              end

            Map.put(m, {x, y, z}, mat)
        end
    end

  # 7. 隅石烟囱柱（Y = 4，y ∈ 32..39，外径 10×10 微格薄壁空心烟道）
  micro =
    for y <- 32..39,
        x <- -1..8,
        z <- -1..8,
        x == -1 or x == 8 or z == -1 or z == 8,
        reduce: micro do
      acc ->
        at_corner = (x <= 0 or x >= 7) and (z <= 0 or z >= 7)

        mat =
          cond do
            y in 38..39 -> dressed
            y == 35 -> iron
            at_corner and rem(div(y - 32, 2), 2) == 0 -> dressed
            at_corner -> masonry
            true -> brick
          end

        Map.put(acc, {x, y, z}, mat)
    end
    # 烟囱颈部外挑雕石檐口（y 38..39）
    |> put_box.(-2..9, 38..39, -2..-2, dressed)
    |> put_box.(-2..9, 38..39, 9..9, dressed)
    |> put_box.(-2..-2, 38..39, -1..8, dressed)
    |> put_box.(9..9, 38..39, -1..8, dressed)

  # 8. 四面哥特拱窗排烟塔 + 深灰板岩四坡尖顶帽 + 铜刹尖（Y = 5，y ∈ 40..51）
  micro =
    micro
    # 四角雕石柱（y 40..44，四面中央留 4×4 敞开排烟拱窗）
    |> put_box.(-1..1, 40..44, -1..1, dressed)
    |> put_box.(6..8, 40..44, -1..1, dressed)
    |> put_box.(-1..1, 40..44, 6..8, dressed)
    |> put_box.(6..8, 40..44, 6..8, dressed)
    # 拱窗过梁与拱肩（y 43..44）
    |> put_box.(-1..8, 44..44, -1..0, dressed)
    |> put_box.(-1..8, 44..44, 7..8, dressed)
    |> put_box.(-1..0, 44..44, -1..8, dressed)
    |> put_box.(7..8, 44..44, -1..8, dressed)
    |> put_box.(2..2, 43..43, -1..-1, dressed)
    |> put_box.(5..5, 43..43, -1..-1, dressed)
    |> put_box.(2..2, 43..43, 8..8, dressed)
    |> put_box.(5..5, 43..43, 8..8, dressed)
    |> put_box.(-1..-1, 43..43, 2..2, dressed)
    |> put_box.(-1..-1, 43..43, 5..5, dressed)
    |> put_box.(8..8, 43..43, 2..2, dressed)
    |> put_box.(8..8, 43..43, 5..5, dressed)
    # 深灰板岩四坡雨帽（y 45..48，底部空心罩盖）
    |> put_box.(-2..9, 45..45, -2..9, iron)
    |> del_box.(1..6, 45..45, 1..6)
    |> put_box.(0..7, 46..46, 0..7, iron)
    |> del_box.(2..5, 46..46, 2..5)
    |> put_box.(1..6, 47..47, 1..6, iron)
    |> put_box.(2..5, 48..48, 2..5, iron)
    # 铜角饰与对称铜尖顶刹（y 49..50）
    |> put_box.(-2..-2, 45..45, -2..-2, copper)
    |> put_box.(9..9, 45..45, -2..-2, copper)
    |> put_box.(-2..-2, 45..45, 9..9, copper)
    |> put_box.(9..9, 45..45, 9..9, copper)
    |> put_box.(3..4, 49..50, 3..4, copper)

  # 清除任何落入宏格核心或空腔的微格（严格零 macro_micro 重叠）
  cells =
    for {{x, y, z}, mat} <- micro,
        not MapSet.member?(
          reserved_macros,
          {Integer.floor_div(x, 8), Integer.floor_div(y, 8), Integer.floor_div(z, 8)}
        ),
        do: {{x, y, z}, mat}

  actions = [
    %{action: :fill, filter: :fuel, label: "加燃料", triggers: [{0, 1, -1}], cells: coal},
    %{action: :fill, filter: :smeltable, label: "投矿料", triggers: [{0, 2, -2}], cells: ore},
    %{action: :ignite, filter: :fuel, label: "炉火", triggers: [{0, 1, -1}], cells: coal},
    %{action: :take, filter: :smelt_product, label: "取成品", triggers: [{0, 2, -2}], cells: ore}
  ]

  bytes = Prefab.encode(%{cells: cells, macro_cells: shell, children: [], action_bindings: actions})
  File.write!(Path.join(dir, furnace), DiskCodec.encode!(bytes))
end

props = VoxelRegion.Damage.load(path)
^ore_sense = props.tools[25]
^push = props.tools[26]
raw = Jason.decode!(props.raw_bytes)
true = push_tag in raw["tags"]
for {mid, expected} <- electrical_overrides do
  ^expected = Map.take(props.materials[mid], Map.keys(expected))
end

true = raw["items"] == MmoContracts.Items.default_raw_items()
%{"action" => "ore.sort", "sluice_core_materials" => [49]} = props.tools[24]
# 校验五档硬度与徒手→石镐→铜镐阶梯单调生效（金矿徒手 0 伤、石镐可敲、铜镐 5 击破）
for {mid, {hp, defn}} <- mining_tiers do
  %{"max_hp_per_macro" => ^hp, "defense" => ^defn} = props.materials[mid]
end

bare_pick = props.tools[1]
{:ok, stone_design} = MmoContracts.Items.design(props.items, 1)
{:ok, copper_design} = MmoContracts.Items.design(props.items, 2)
stone_pick = Map.put(bare_pick, "power", MmoContracts.Items.derive_stats(props.items, stone_design, [{"head", 11}]).power)
copper_pick = Map.put(bare_pick, "power", MmoContracts.Items.derive_stats(props.items, copper_design, [{"head", 24}]).power)
true = VoxelRegion.Damage.amount(props.materials[18], bare_pick, 0) == 0.0
true = VoxelRegion.Damage.amount(props.materials[18], stone_pick, 0) > 0.0
true = ceil(props.materials[18]["max_hp_per_macro"] / VoxelRegion.Damage.amount(props.materials[18], copper_pick, 0)) == 5
true = ceil(props.materials[17]["max_hp_per_macro"] / VoxelRegion.Damage.amount(props.materials[17], copper_pick, 0)) == 3
true = VoxelRegion.Damage.amount(props.materials[88], copper_pick, 0) == 0.0
# 校验密度梯度：岩石 ≤2900 < 铜矿 4200 < 铁矿 5200 < 金矿 6800 < 锻造铜 8960
true = props.materials[11]["density_kg_m3"] <= 2900
true = props.materials[16]["density_kg_m3"] == 4200
true = props.materials[17]["density_kg_m3"] == 5200
true = props.materials[18]["density_kg_m3"] == 6800
true = props.materials[24]["density_kg_m3"] > 6800
{:ok, catalog, system, published} = Catalog.open_with_roots(dir, nil)
# 清单由作者维护，包含独立发布的精细叶与组合根，重建材料不重写清单。
expected_files = Enum.sort(Enum.map(roots ++ fines, &elem(&1, 0)))
by_file = Map.new(published, fn root -> {Path.basename(Map.fetch!(catalog, root.id).source), root} end)
^expected_files = Enum.sort(Map.keys(by_file))
true = map_size(catalog) == length(expected_files)
true = length(published) == length(expected_files)
for {file, fine_name, expected_id, expected_counts, expected_bricks, expected_flags} <- fines do
  %{publisher: 0, id: ^expected_id, name: ^fine_name} = Map.fetch!(by_file, file)
  fine = Map.fetch!(catalog, expected_id)
  %{flags: ^expected_flags, counts: ^expected_counts, representatives: reps} = fine.summary.fine
  ^expected_bricks = length(reps)
  {:ok, fine_bytes} = Catalog.read(fine)
  {:ok, leaf} = Prefab.decode(fine_bytes)
  ^fine_bytes = Prefab.encode(leaf)
  {:ok, qs} = VoxelRegion.World.Fine.quantities(fine.summary.fine, VoxelRegion.Damage.material_units(props))
  total_n = Enum.sum(Map.values(expected_counts))
  total_q = Enum.sum(Map.values(qs))
  IO.puts("VXPD #{file} #{hex.(expected_id)} flags=#{expected_flags} n_fine=#{total_n} q=#{total_q}")
end
true = system == MapSet.new(published, & &1.id)

for {file, name, core, expected_closure, expected_children} <- roots do
  %{id: id, name: ^name, publisher: 0} = Map.fetch!(by_file, file)
  descriptor = Map.fetch!(catalog, id)
  {:ok, closure_ids} = Catalog.closure(catalog, [id])
  ^expected_closure = length(closure_ids)
  true = id in closure_ids
  {:ok, bytes} = Catalog.read(descriptor)
  {:ok, %{children: children, cells: micros, macro_cells: macros}} = Prefab.decode(bytes)
  ^expected_children = length(children)
  case core do
    :children_only -> [] = macros ++ micros
    material -> true = Enum.any?(macros ++ micros, fn {_, m} -> m == material end)
  end
  IO.puts("VXPD #{file} #{hex.(id)} closure=#{expected_closure} children=#{expected_children}")
end

# 包摘要为按相对路径升序排列的 sha256sum 清单（含末尾 LF）的 SHA-256。
files = [path, manifest | Path.wildcard(Path.join(dir, "*.vxpd"))]
true = length(files) == length(expected_files) + 2

sums =
  for file <- Enum.sort(files), into: "" do
    "#{sha.(File.read!(file))}  #{Path.relative_to(file, __DIR__)}\n"
  end

IO.write(sums)
IO.puts("pack SHA-256 #{sha.(sums)}")
