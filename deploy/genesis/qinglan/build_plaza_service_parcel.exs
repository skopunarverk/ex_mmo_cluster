# 城镇广场物理服务设施地块生成器（Hello 68 · 日式西幻风格）
#
# 用法（WSL Linux，项目根目录）：
#   MIX_ENV=dev mix run --no-start deploy/genesis/qinglan/build_plaza_service_parcel.exs
#
# 产出：
#   deploy/genesis/qinglan/parcels/qinglan_plaza_service_facilities.vxparcel
#
# 风格与布局（参考 KonoSuba / JRPG 西幻城镇广场，面朝 -Z 直面出生点玩家 (20, 513, 32)）：
#   - 广场台地：暖灰欧式方石与石砌路缘（x ∈ [14, 24), z ∈ [30, 39), 顶面 y = 513.0 m）
#   - 冒险者公会委托板（左前，锚点 {152, 4104, 280}）：
#     · 粗橡木斜撑框架 + 陡坡人字尖顶红瓦檐 + 错落羊皮纸悬赏单 + 鎏金公会徽记 + 侧挂铜架提灯 + 橡木酒桶
#     · 服务锚点核心微格：{164, 4116, 288} -> (20.5, 514.5, 36.0)
#   - 露天市集条纹棚摊（右前，锚点 {120, 4104, 272}）：
#     · 欧式半木 X 型交叉护板柜台 + 红白条纹斜坡帆布棚与波浪垂边 + 药水瓶/铜秤/木箱 + 侧挑木招牌
#     · 服务锚点核心微格：{132, 4112, 278} -> (16.5, 514.0, 34.75)

alias VoxelRegion.{ParcelCodec, Prefab, World}

defmodule FantasyPlazaServiceBuilder do
  # 材质 ID（全部取自已发布属性目录，确保测试与生产零未知材质）
  @sandstone 9
  @stone 11
  @marble 14
  @wood 19
  @glowstone 23
  @copper 24
  @birch_wood 25
  @spruce_wood 27
  @glass 44
  @masonry 46
  @dressed_stone 47
  @roof_tile 48
  @timber_boards 49
  @stained_glass 50
  @gilded_stone 51
  @terracotta_tile 52
  @crimson 76

  # 在局部微格映射上填充闭区间立方体 [x0..x1] × [y0..y1] × [z0..z1]
  def fill(cells, x0..x1//_, y0..y1//_, z0..z1//_, mat) do
    for x <- x0..x1, y <- y0..y1, z <- z0..z1, reduce: cells do
      acc -> Map.put(acc, {x, y, z}, mat)
    end
  end

  # 构建日式西幻「冒险者公会委托板」（局部微格 x ∈ 0..23, y ∈ 0..30, z ∈ 0..15，正面朝 -Z）
  def build_guild_board_prefab do
    %{}
    # 1. 欧式条石低矮基座（不夸张高台，贴地稳重）
    |> fill(2..21, 0..0, 5..12, @masonry)
    |> fill(3..20, 1..1, 6..11, @dressed_stone)
    # 2. 粗壮深橡木双立柱（2×2）+ 铜质箍脚 + 45° 木质斜撑
    |> fill(3..4, 2..3, 8..9, @copper)
    |> fill(19..20, 2..3, 8..9, @copper)
    |> fill(3..4, 4..21, 8..9, @spruce_wood)
    |> fill(19..20, 4..21, 8..9, @spruce_wood)
    # 底部前后斜撑与顶部梁下斜撑
    |> fill(3..4, 2..4, 7..7, @wood)
    |> fill(3..4, 2..4, 10..10, @wood)
    |> fill(19..20, 2..4, 7..7, @wood)
    |> fill(19..20, 2..4, 10..10, @wood)
    |> fill(5..5, 19..20, 8..9, @spruce_wood)
    |> fill(6..6, 20..20, 8..9, @spruce_wood)
    |> fill(18..18, 19..20, 8..9, @spruce_wood)
    |> fill(17..17, 20..20, 8..9, @spruce_wood)
    # 3. 暖橡木大尺寸公告背板与粗木框（正中央 {12, 12, 8} 即服务锚点核心）
    |> fill(5..18, 6..18, 8..9, @timber_boards)
    |> fill(5..18, 5..5, 7..9, @spruce_wood)
    |> fill(5..18, 19..19, 7..9, @spruce_wood)
    |> fill(5..5, 5..19, 7..9, @spruce_wood)
    |> fill(18..18, 5..19, 7..9, @spruce_wood)
    # 4. 正面（-Z，z = 7）错落张贴大小不一的羊皮纸悬赏委托单（仿阿克塞尔公会布告栏）
    # 上排左：高难白纸悬赏单
    |> fill(6..9, 13..17, 7..7, @marble)
    |> fill(7..8, 17..17, 7..7, @crimson)
    # 上排中：大型黄金紧急讨伐令（略偏高突出）
    |> fill(10..13, 12..18, 7..7, @sandstone)
    |> fill(11..12, 17..17, 7..7, @gilded_stone)
    |> fill(11..11, 14..15, 7..7, @crimson)
    # 上排右：标准羊皮纸委托
    |> fill(15..17, 14..17, 7..7, @marble)
    |> fill(16..16, 17..17, 7..7, @copper)
    # 下排左：小幅采集委托
    |> fill(6..8, 7..11, 7..7, @sandstone)
    |> fill(7..7, 11..11, 7..7, @copper)
    # 下排中：错位中号白纸委托
    |> fill(10..12, 7..10, 7..7, @marble)
    |> fill(11..11, 10..10, 7..7, @crimson)
    # 下排右：长条护送赏格
    |> fill(14..17, 7..12, 7..7, @birch_wood)
    |> fill(15..16, 12..12, 7..7, @crimson)
    # 5. 陡坡欧式人字尖顶（A-Frame Gable Roof，绝无中式翘檐！两侧直坡斜下）
    # 屋檐主梁
    |> fill(2..21, 21..21, 5..12, @spruce_wood)
    # 人字坡屋面（逐层收尖至屋脊 y = 28，使用暖红陶瓦 + 边缘深木封檐板）
    |> fill(1..22, 22..22, 3..14, @terracotta_tile)
    |> fill(1..22, 23..23, 4..13, @terracotta_tile)
    |> fill(1..22, 24..24, 5..12, @terracotta_tile)
    |> fill(1..22, 25..25, 6..11, @terracotta_tile)
    |> fill(1..22, 26..26, 7..10, @terracotta_tile)
    |> fill(1..22, 27..27, 8..9, @spruce_wood)
    # 正面中央欧式三角山墙匾额（白木底 + 鎏金公会菱形盾徽）
    |> fill(8..15, 20..22, 5..5, @birch_wood)
    |> fill(9..14, 23..23, 5..5, @birch_wood)
    |> fill(10..13, 24..24, 5..5, @birch_wood)
    |> fill(11..12, 25..25, 5..5, @birch_wood)
    |> fill(8..8, 20..22, 4..5, @spruce_wood)
    |> fill(15..15, 20..22, 4..5, @spruce_wood)
    |> fill(11..12, 21..23, 4..4, @gilded_stone)
    |> fill(10..13, 22..22, 4..4, @gilded_stone)
    |> fill(11..12, 22..22, 4..4, @crimson)
    # 6. 右侧锻铜挑臂 + 悬挂式奇幻街灯（暖光不抢戏，轮廓清秀）
    |> fill(21..23, 19..19, 8..8, @copper)
    |> fill(22..22, 18..18, 8..8, @copper)
    |> fill(22..22, 16..17, 7..8, @glowstone)
    |> fill(22..22, 15..15, 7..8, @copper)
    # 7. 左侧底座旁奇幻橡木酒桶/补给桶（增加 JRPG 城镇生活感）
    |> fill(0..2, 1..5, 7..9, @wood)
    |> fill(0..2, 2..2, 7..9, @copper)
    |> fill(0..2, 4..4, 7..9, @copper)
  end

  # 构建日式西幻「红白条纹棚露天市集摊」（局部微格 x ∈ 0..23, y ∈ 0..27, z ∈ 0..19，正面朝 -Z）
  def build_market_counter_prefab do
    base =
      %{}
      # 1. 暖木板柜台主体 + 深橡木边框与 X 型斜撑护板（面向 -Z 广场，后方留空供商贩站立）
      |> fill(2..21, 0..7, 6..8, @timber_boards)
      |> fill(2..3, 0..7, 6..16, @timber_boards)
      |> fill(20..21, 0..7, 6..16, @timber_boards)
      # 正面底部深木踢脚与框线
      |> fill(2..21, 0..0, 5..8, @spruce_wood)
      |> fill(2..21, 7..7, 5..8, @spruce_wood)
      |> fill(2..3, 0..7, 5..6, @spruce_wood)
      |> fill(11..12, 0..7, 5..6, @spruce_wood)
      |> fill(20..21, 0..7, 5..6, @spruce_wood)
      # 柜台前板 X 交叉木条装饰（左半格 & 右半格）
      |> fill(4..5, 1..2, 5..5, @spruce_wood)
      |> fill(6..7, 3..4, 5..5, @spruce_wood)
      |> fill(8..9, 5..6, 5..5, @spruce_wood)
      |> fill(8..9, 1..2, 5..5, @spruce_wood)
      |> fill(4..5, 5..6, 5..5, @spruce_wood)
      |> fill(14..15, 1..2, 5..5, @spruce_wood)
      |> fill(16..17, 3..4, 5..5, @spruce_wood)
      |> fill(18..19, 5..6, 5..5, @spruce_wood)
      |> fill(18..19, 1..2, 5..5, @spruce_wood)
      |> fill(14..15, 5..6, 5..5, @spruce_wood)
      # 2. 厚实橡木宽柜台台面（y = 8，正中央 {12, 8, 6} 即服务锚点核心）
      |> fill(1..22, 8..8, 4..8, @wood)
      |> fill(2..4, 8..8, 6..16, @wood)
      |> fill(19..21, 8..8, 6..16, @wood)
      # 3. 奇幻商货陈列（铜秤、鎏金金币盘、药水玻璃瓶与发光魔石、货箱）
      # 左：黄铜天平与金币堆
      |> fill(3..6, 9..9, 5..7, @copper)
      |> fill(4..4, 10..11, 6..6, @copper)
      |> fill(3..5, 11..11, 6..6, @gilded_stone)
      # 中右：奇幻魔药瓶与灵能水晶瓶
      |> fill(14..14, 9..11, 5..6, @stained_glass)
      |> fill(14..14, 12..12, 5..6, @wood)
      |> fill(16..16, 9..10, 5..6, @glass)
      |> fill(16..16, 11..11, 5..6, @crimson)
      |> fill(18..19, 9..10, 5..6, @glowstone)
      |> fill(18..19, 9..9, 7..7, @wood)
      # 摊位旁地面补给木箱
      |> fill(20..22, 0..4, 10..13, @wood)
      |> fill(20..22, 0..0, 10..13, @spruce_wood)
      |> fill(20..22, 4..4, 10..13, @spruce_wood)
      # 4. 四角深橡木立柱（后高前低，支撑经典单坡斜帆布棚）
      |> fill(2..3, 9..19, 5..6, @spruce_wood)
      |> fill(20..21, 9..19, 5..6, @spruce_wood)
      |> fill(2..3, 0..24, 16..17, @spruce_wood)
      |> fill(20..21, 0..24, 16..17, @spruce_wood)
      # 横梁与顶桁
      |> fill(2..21, 19..19, 5..6, @spruce_wood)
      |> fill(2..21, 24..24, 16..17, @spruce_wood)
      # 5. 右前柱挑出铁艺悬吊木招牌（金币商徽）+ 小暖灯
      |> fill(22..23, 17..17, 5..5, @copper)
      |> fill(22..23, 14..16, 5..5, @timber_boards)
      |> fill(22..23, 15..15, 4..4, @gilded_stone)
      |> fill(4..4, 18..18, 4..4, @copper)
      |> fill(4..4, 16..17, 4..4, @glowstone)

    # 6. 经典 JRPG 红白相间条纹斜坡遮阳棚（由后方 z=18, y=25 平缓斜向前方 z=3, y=20）
    awning =
      for x <- 1..22, z <- 3..18, reduce: base do
        acc ->
          # 按 z 从前(3)到后(18)线性抬升坡度（每 3 微格抬升 1 微格）
          y = 20 + div(z - 3, 3)
          # 每 3 微格宽交替红白帆布条纹
          stripe_mat = if rem(div(x - 1, 3), 2) == 0, do: @crimson, else: @marble
          acc = Map.put(acc, {x, y, z}, stripe_mat)
          # 前缘 z=3 加波浪垂边（红白交错垂帘）
          if z == 3 do
            acc
            |> Map.put({x, y - 1, z}, stripe_mat)
            |> then(fn m ->
              if rem(x, 2) == 0, do: Map.put(m, {x, y - 2, z}, stripe_mat), else: m
            end)
          else
            acc
          end
      end

    # 顶部木脊压条
    fill(awning, 1..22, 26..26, 17..18, @roof_tile)
  end

  # 构建日式西幻暖灰方石城镇广场台地（宏格盒 x ∈ [14, 24), y ∈ [509, 520), z ∈ [30, 39)）
  def build_plaza_deck_cells(box) do
    {{x0, y0, z0}, {x1, y1, z1}} = box

    for x <- x0..(x1 - 1), y <- y0..(y1 - 1), z <- z0..(z1 - 1), into: %{} do
      mat =
        cond do
          # y = 513..519 清空地表积雪
          y >= 513 ->
            0

          # y = 512 欧式城镇方石拼花广场（外圈切石路缘，内里石砖与石块错拼）
          y == 512 ->
            cond do
              x == x0 or x == x1 - 1 or z == z0 or z == z1 - 1 -> @dressed_stone
              rem(x + z, 2) == 0 -> @masonry
              true -> @dressed_stone
            end

          # y = 511 石砌护坡基础，完全落地不悬空
          y == 511 ->
            @masonry

          # y = 509..510 岩石承台底座
          true ->
            @stone
        end

      skins = {1, {{mat, nil}, {mat, nil}, {mat, nil}, {mat, nil}, {mat, nil}, {mat, nil}}}
      {{x, y, z}, {mat, skins}}
    end
  end
end

{:ok, _} = Application.ensure_all_started(:jason)
{:ok, _} = Application.ensure_all_started(:rustler)
:ok = VoxelRegion.GeneratedStore.ensure_tables()

manifest_path =
  "/mnt/d/hemifuture/ex_mmo_cluster/.demo/observe/2026-12-14-hello68-live-shoot/worldgen-manifest.json"

tmp_root = "/tmp/hello68_parcel_builder_#{System.unique_integer([:positive])}"
prefab_dir = Path.join(tmp_root, "prefabs")
File.mkdir_p!(prefab_dir)

guild_bytes =
  Prefab.encode(%{cells: FantasyPlazaServiceBuilder.build_guild_board_prefab(), children: []})

market_bytes =
  Prefab.encode(%{cells: FantasyPlazaServiceBuilder.build_market_counter_prefab(), children: []})

guild_id = :crypto.hash(:sha256, guild_bytes)
market_id = :crypto.hash(:sha256, market_bytes)

File.write!(Path.join(prefab_dir, "fantasy_guild_board.vxpd"), guild_bytes)
File.write!(Path.join(prefab_dir, "fantasy_market_stall.vxpd"), market_bytes)

IO.puts(
  "[builder] encoded JRPG fantasy prefabs: guild_board=#{byte_size(guild_bytes)}B id=#{Base.encode16(guild_id, case: :lower) |> String.slice(0, 12)}, market_stall=#{byte_size(market_bytes)}B id=#{Base.encode16(market_id, case: :lower) |> String.slice(0, 12)}"
)

opts = [
  source: VoxelRegion.GeneratedStore,
  root: "/tmp/hello68_fantasy_bake",
  manifest_path: manifest_path,
  bake_min_level: 5
]

{:ok, store} = VoxelRegion.GeneratedStore.open(opts)
{:ok, _store, _stats} = VoxelRegion.Bake.run(store)

world_root = Path.join(tmp_root, "world")
File.mkdir_p!(world_root)
baked_world_dir = store.world_dir
target_world_dir = Path.join(world_root, Path.basename(baked_world_dir))
File.mkdir_p!(target_world_dir)
:ok = File.ln_s!(Path.join(baked_world_dir, "baseline"), Path.join(target_world_dir, "baseline"))

{:ok, w} =
  World.start_link(
    name: :fantasy_plaza_builder_world,
    source: VoxelRegion.GeneratedStore,
    root: world_root,
    manifest_path: manifest_path,
    bake_min_level: 5,
    property_catalog_path: "/home/dyz/qinglan-ortutol-rehearsal/properties.json",
    prefab_catalog_path: prefab_dir,
    voxel_edit_guard_fn: nil,
    on_voxels_committed_fn: nil
  )

box = {{14, 509, 30}, {24, 520, 39}}

# 1. 铺设欧式方石广场台地
{:ok, base_export} = World.parcel_export(w, box)
deck = %{base_export | cells: FantasyPlazaServiceBuilder.build_plaza_deck_cells(box)}
{:ok, deck_receipt} = World.parcel_install(w, "deck_stage", deck, {0, 0, 0})
IO.puts("[builder] plaza deck installed: #{inspect(deck_receipt)}")

# 2. 放置两座正面朝向 -Z（直面出生点玩家 (20, 513, 32)）的日式西幻设施
guild_anchor = {19 * 8, 513 * 8, 35 * 8}
market_anchor = {15 * 8, 513 * 8, 34 * 8}

guild_inst = World.place_prefab(w, guild_id, guild_anchor, 0)
IO.puts("[builder] placed 日式西幻冒险者委托板 at #{inspect(guild_anchor)}: #{inspect(guild_inst)}")
true = match?({:ok, _}, guild_inst) or match?({:ok, _, _}, guild_inst)

market_inst = World.place_prefab(w, market_id, market_anchor, 0)
IO.puts("[builder] placed 日式西幻条纹棚市集摊 at #{inspect(market_anchor)}: #{inspect(market_inst)}")
true = match?({:ok, _}, market_inst) or match?({:ok, _, _}, market_inst)

# 3. 校验两个物理服务锚点核心微格均命中实心体素
guild_core = {19 * 8 + 12, 513 * 8 + 12, 35 * 8 + 8}
market_core = {15 * 8 + 12, 513 * 8 + 8, 34 * 8 + 6}

{:ok, r1} =
  World.service_anchor_install(w, "verify_guild", %{
    id: "qinglan_guild_board",
    scene_id: 1,
    service_kind: :adventurer_guild,
    target_id: "冒险者公会",
    label: "冒险者委托板",
    core: guild_core,
    reach_m: 6.0
  })

{:ok, r2} =
  World.service_anchor_install(w, "verify_market", %{
    id: "qinglan_market_counter",
    scene_id: 1,
    service_kind: :market,
    target_id: "qinglan_market",
    label: "青岚市集",
    core: market_core,
    reach_m: 6.0
  })

IO.puts("[builder] verified guild core #{inspect(guild_core)} => #{inspect(r1)}")
IO.puts("[builder] verified market core #{inspect(market_core)} => #{inspect(r2)}")

# 4. 导出并往返校验 .vxparcel
{:ok, exported} = World.parcel_export(w, box)
out_path = Path.expand("deploy/genesis/qinglan/parcels/qinglan_plaza_service_facilities.vxparcel")
{:ok, bytes_written} = ParcelCodec.write_file(out_path, exported)

{:ok, decoded} = ParcelCodec.read_file(out_path)
true = decoded.box == box
true = map_size(decoded.instances) == 2
true = map_size(decoded.definitions) == 2

IO.puts(
  "[builder] SUCCESS wrote #{out_path} (#{bytes_written} bytes, instances=#{map_size(decoded.instances)}, refined_cells=#{map_size(decoded.refined)})"
)

GenServer.stop(w)
File.rm_rf!(tmp_root)
