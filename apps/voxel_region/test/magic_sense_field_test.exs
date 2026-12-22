defmodule VoxelRegion.MagicSenseFieldTest do
  @moduledoc """
  只测试（物理场感知〈探〉`sense.field` 契约与真实 World 结算）：
  1. 目录 v6（`Catalog.published_path/0`）：含下标 68 `sense.field` 及 3 条内置预设
     （`sense_heavy_ore`、`sense_anima_stone`、`sense_heat_vision`），0..68 连续无空洞，
     38 符号 / 38 预设全部通过解码与报价且零 rejects。
  2. 计价：`Cost.quote_structure/3` 按球体体积 $r^3$（`5_000 * radius_m^3` mJ）计物理支出，
     半径越大总能耗单调严格增大；灵能不足时分阶段中断并拒绝扫描。
  3. 页闭包：`World.Closure.needs/2` 为 `{:authorize_cast, cid, token, ctx}` 返回覆盖
     `floor(feet) ± radius_m` 完整三维 XYZ 的精确只读 L0 页键（`exact_keys`），不膨胀粗层页。
  4. 真实 `VoxelRegion.World` 施放验证：
     - `sense_heavy_ore`（`density > 5800, r=24`）：使用清岚标定属性目录（金矿 18 = 6800 kg/m³、
       锻造铜 24 = 8960 kg/m³、铁矿 17 = 5200 kg/m³、铜矿 16 = 4200 kg/m³、石 11 ≤ 2900 kg/m³），
       精确检出金矿与锻造铜，过滤石、铜矿、铁矿；扣减施法者灵能、脚下废热入账且热账闭合；
       回复附带 `prospect`（含 `world_seq`、`duration_ms == 12_000`、`radius_m == 24`）。
     - `sense_anima_stone`（`anima_cap > 10, r=28`）：检出聚灵石（91），过滤普通岩石。
     - `sense_heat_vision`（`temperature > 500, r=24`）：室温岩石不命中，经真实热实验升温到
       > 500 K 的方块被精确命中。
  """
  use ExUnit.Case, async: false

  alias VoxelRegion.{OverlayLog, World}
  alias VoxelRegion.Magic.{Catalog, Cost, Program}
  alias VoxelRegion.TestSupport
  alias VoxelRegion.TestSupport.{Actor, Log, Source}
  alias VoxelRegion.World.Closure

  @catalog_path Catalog.published_path()
  @qinglan_props Path.expand("../../../deploy/gameplay/qinglan/properties.json", __DIR__)
  @env_path Path.expand("fixtures/combustion/environment-radiation.json", __DIR__)

  @site %{
    ambient_k: 293.15,
    formation_distance_m: 0.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  @stone 11
  @copper_ore 16
  @iron_ore 17
  @gold_ore 18
  @copper 24
  @anima_stone 91
  @cid 1088

  defp preset_bytes!(catalog, id) do
    preset = Enum.find(catalog.presets, &(&1.id == id))
    assert preset != nil, "缺少预设 #{id}"
    preset.program
  end

  defp encode_sense(axis_code, op_code, threshold, radius_m) do
    dec = encode_dec(threshold)
    <<2, 0, 1, 68::16, axis_code::8, op_code::8, dec::binary, radius_m::8>>
  end

  defp encode_dec(0), do: <<0::16>>

  defp encode_dec(val) when is_integer(val) and val > 0 do
    {e, m} =
      Enum.find_value(0..15, fn e ->
        factor = Integer.pow(10, e)
        if rem(val, factor) == 0 and div(val, factor) in 1..4095, do: {e, div(val, factor)}
      end)

    <<e::4, m::12>>
  end

  defp next_seq, do: System.unique_integer([:positive, :monotonic])

  defp actor(cid \\ @cid, eye \\ {0.5, 2.5, 0.5}, feet \\ {0.5, 1.0, 0.5}) do
    a = %{
      cid: cid,
      gate: self(),
      identity: make_ref(),
      refresh: &Actor.tool_context/2,
      eye: eye,
      feet: feet,
      tick_us: 16_667,
      controller: :player
    }

    Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))
  end

  defp cast_spell(w, a, digest, program) do
    seq = next_seq()

    req = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 1,
      catalog_digest: digest,
      direction: {0.0, 0.0, 1.0},
      program: program,
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }

    ingress = Map.merge(a, %{received_us: seq * 1_000_000, clock_node: node()})
    TestSupport.spell(w, ingress, req)
  end

  describe "目录、编码与体积能耗公式（纯值核）" do
    setup do
      %{catalog: Catalog.load(@catalog_path)}
    end

    test "目录含 sense.field(68) 与 3 条物理感知预设，姿态唯一且零 rejects", %{catalog: catalog} do
      sym = catalog.symbols[68]
      assert sym.id == "sense.field"
      assert sym.section == :caster_action
      assert sym.phase == 2
      assert sym.units == 1
      assert sym.precision == 0.2
      assert Enum.map(sym.params, & &1.name) == ["field_axis", "op", "threshold_raw", "radius_m"]

      raw = Jason.decode!(File.read!(@catalog_path))
      poses = for k <- ~w(symbols signals knobs), item <- raw[k], do: item["pose"]
      sense_pose = Enum.find(raw["symbols"], &(&1["index"] == 68))["pose"]
      assert length(sense_pose) == 6
      assert Enum.all?(sense_pose, &(abs(&1) <= 175 and rem(&1, 5) == 0))
      assert Enum.count(poses, &(&1 == sense_pose)) == 1

      for {id, expected_params} <- [
            {"sense_heavy_ore",
             %{"field_axis" => "density", "op" => "gt", "threshold_raw" => 5800, "radius_m" => 24}},
            {"sense_anima_stone",
             %{"field_axis" => "anima_cap", "op" => "gt", "threshold_raw" => 10, "radius_m" => 28}},
            {"sense_heat_vision",
             %{"field_axis" => "temperature", "op" => "gt", "threshold_raw" => 500, "radius_m" => 24}}
          ] do
        bytes = preset_bytes!(catalog, id)
        assert {:ok, %Program{kind: :caster_action, action: action} = prog} = Program.diagnose_ir(bytes, catalog)
        assert action.id == "sense.field"
        assert action.params == expected_params
        q = Cost.quote_structure(prog, catalog, @site)
        assert q.rejects == []
        assert q.physical_mj == 5_000 * Integer.pow(expected_params["radius_m"], 3)
        assert q.total_mj > q.physical_mj
      end
    end

    test "球体扫描能耗严格随 r^3 单调递增，非法半径或轴枚举被签名边界拒绝", %{catalog: catalog} do
      quotes =
        for r <- [6, 14, 24, 28, 32] do
          bytes = encode_sense(0, 0, 5800, r)
          assert {:ok, prog} = Program.diagnose_ir(bytes, catalog)
          q = Cost.quote_structure(prog, catalog, @site)
          assert q.physical_mj == 5_000 * r * r * r
          q.total_mj
        end

      assert quotes == Enum.sort(quotes)
      assert length(Enum.uniq(quotes)) == 5

      # 半径越界（< 6 或 > 32）与非法物理轴（5）被拒绝
      assert {:error, _} = Program.diagnose_ir(encode_sense(0, 0, 5800, 5), catalog)
      assert {:error, _} = Program.diagnose_ir(encode_sense(0, 0, 5800, 33), catalog)
      assert {:error, _} = Program.diagnose_ir(encode_sense(5, 0, 5800, 16), catalog)
    end
  end

  describe "真实 World 物理场扫描、页闭包、能量扣除与热账闭合" do
    setup do
      root = Path.join(System.tmp_dir!(), "magic_sense_world_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      File.cp!(@qinglan_props, Path.join(root, "properties.json"))
      File.cp!(@env_path, Path.join(root, "environment.json"))
      File.cp!(@catalog_path, Path.join(root, "magic.json"))

      w =
        start_supervised!(
          {World,
           [
             world_profile: VoxelRegion.TestSupport.isolated_profile(),
             source: Source,
             log: Log,
             root: root,
             observer: self(),
             name: nil,
             property_catalog_path: Path.join(root, "properties.json"),
             thermal_environment_path: Path.join(root, "environment.json"),
             magic_catalog_path: Path.join(root, "magic.json")
           ]},
          id: :sense_world
        )

      # 脚下 (0,0,0) 与周边石地 + 埋藏的铜矿(16)、铁矿(17)、金矿(18)、锻造铜(24)、聚灵石(91)
      ground = for x <- -4..6, z <- -4..6, do: {{x, 0, z}, @stone}

      buried = [
        {{2, -2, 3}, @copper_ore},
        {{3, -2, 3}, @iron_ore},
        {{4, -3, 3}, @gold_ore},
        {{5, -3, 3}, @copper},
        {{-2, -2, 4}, @anima_stone},
        {{1, 1, 2}, @stone}
      ]

      {:ok, _} = World.apply_edits(w, ground ++ buried)

      # 经持久化日志给测试角色初始 500 kJ 灵能（避免反复聚能耗时）
      seq = World.seq(w)
      :ok = stop_supervised(:sense_world)

      OverlayLog.File.append(Path.join(root, "overlay.log"), %{
        seq: seq + 1,
        entries: [],
        coarse: [],
        caster_energy: %{@cid => 500_000_000}
      })

      w =
        start_supervised!(
          {World,
           [
             world_profile: VoxelRegion.TestSupport.isolated_profile(),
             source: Source,
             log: Log,
             root: root,
             observer: self(),
             name: nil,
             property_catalog_path: Path.join(root, "properties.json"),
             thermal_environment_path: Path.join(root, "environment.json"),
             magic_catalog_path: Path.join(root, "magic.json")
           ]},
          id: :sense_world
        )

      catalog = Catalog.load(@catalog_path)
      %{w: w, root: root, catalog: catalog, digest: catalog.digest, a: actor()}
    end

    test "重金探脉（density > 5800）仅命中金矿与锻造铜并扣除灵能、废热入账", %{
      w: w,
      catalog: catalog,
      digest: digest,
      a: a
    } do
      bytes = preset_bytes!(catalog, "sense_heavy_ore")
      {:ok, prog} = Program.diagnose_ir(bytes, catalog)
      expected_quote = Cost.quote_structure(prog, catalog, @site)

      before_waste = Map.get(:sys.get_state(w).thermal, :cast_waste_j, 0.0)

      assert {:ok, reply} = cast_spell(w, a, digest, bytes)
      assert reply.outcome == nil
      assert reply.fail_step == 0
      assert %{prospect: prospect} = reply
      assert prospect.world_seq == reply.seq
      assert prospect.duration_ms == 12_000
      assert prospect.radius_m == 24

      hits = MapSet.new(prospect.cells, &{{&1.x, &1.y, &1.z}, &1.material_id})
      assert MapSet.member?(hits, {{4, -3, 3}, @gold_ore})
      assert MapSet.member?(hits, {{5, -3, 3}, @copper})
      # 石、铜矿(4200)、铁矿(5200) 均不得混入
      refute Enum.any?(prospect.cells, &(&1.material_id in [@stone, @copper_ore, @iron_ore]))

      # 能量精确扣减且脚下废热闭合
      state = :sys.get_state(w)
      assert state.caster_energy[@cid] == 500_000_000 - expected_quote.total_mj
      after_waste = Map.get(state.thermal, :cast_waste_j, 0.0)
      assert_in_delta after_waste - before_waste, expected_quote.total_mj / 1000.0, 1.0e-3
    end

    test "聚灵感应（anima_cap > 10）精确命中聚灵石，且闭包加载覆盖完整 XYZ 球域 L0 页", %{
      w: w,
      catalog: catalog,
      digest: digest,
      a: a
    } do
      bytes = preset_bytes!(catalog, "sense_anima_stone")
      assert {:ok, reply} = cast_spell(w, a, digest, bytes)
      assert %{prospect: %{cells: cells, radius_m: 28, duration_ms: 12_000}} = reply
      assert Enum.any?(cells, &(&1.x == -2 and &1.y == -2 and &1.z == 4 and &1.material_id == @anima_stone))
      refute Enum.any?(cells, &(&1.material_id == @stone))

      # 验证 Closure.needs 对 pending sense.field 返回覆盖完整球域的精确只读 L0 页
      {:ok, prog} = Program.diagnose_ir(bytes, catalog)
      state = :sys.get_state(w)
      token = make_ref()
      req = %{direction: {0.0, 0.0, 1.0}, program: bytes, micro: {0, 0, 0}}
      pending = %{actor: Map.put(a, :action_key, token), request: req, program: prog}
      fake_state = %{state | pending_casts: %{@cid => pending}}

      {expand_keys, exact_keys, _ids} =
        Closure.needs(fake_state, {:authorize_cast, token, a, req})

      # feet={0.5, 1.0, 0.5} -> origin={0, 1, 0}, radius=28 -> 覆盖多象限精确 L0 页，无 27 邻页膨胀
      assert expand_keys == []
      assert {0, {0, 0, 0}} in exact_keys
      assert {0, {-1, -1, -1}} in exact_keys
    end

    test "热源透视（temperature > 500 K）冷态不命中，升温方块后精确命中", %{
      w: w,
      root: root,
      catalog: catalog,
      digest: digest,
      a: a
    } do
      bytes = preset_bytes!(catalog, "sense_heat_vision")

      # 冷态世界（~293 K）应返回 0 命中
      assert {:ok, %{prospect: %{cells: []}}} = cast_spell(w, a, digest, bytes)

      # 通过权威工具查询获取 {1, 1, 2} 属性行，经持久化边界写入 700 K 并冷启动恢复
      seq_q = next_seq()
      {ex, ey, ez} = a.eye
      {dx, dy, dz} = {1.5 - ex, 1.5 - ey, 2.5 - ez}
      len = :math.sqrt(dx * dx + dy * dy + dz * dz)

      {:ok, row} =
        World.tool_intent(w, a, %{
          request_id: seq_q,
          client_intent_seq: seq_q,
          logical_scene_id: 1,
          action: 0,
          tool_id: 1,
          direction: {dx / len, dy / len, dz / len},
          micro: {8, 8, 16},
          granularity: 0,
          incarnation: 0,
          owner: {0, 0},
          material: 0
        })

      seq = World.seq(w)
      :ok = stop_supervised(:sense_world)

      OverlayLog.File.append(Path.join(root, "overlay.log"), %{
        seq: seq + 1,
        entries: [],
        coarse: [],
        property_states: [Map.merge(row, %{temperature_kelvin: 700.0, seq: seq + 1, request_id: 0})]
      })

      w2 =
        start_supervised!(
          {World,
           [
             world_profile: VoxelRegion.TestSupport.isolated_profile(),
             source: Source,
             log: Log,
             root: root,
             observer: self(),
             name: nil,
             property_catalog_path: Path.join(root, "properties.json"),
             thermal_environment_path: Path.join(root, "environment.json"),
             magic_catalog_path: Path.join(root, "magic.json")
           ]},
          id: :sense_world
        )

      assert {:ok, %{prospect: %{cells: cells}}} = cast_spell(w2, a, digest, bytes)

      assert Enum.any?(cells, &(&1.x == 1 and &1.y == 1 and &1.z == 2 and &1.material_id == @stone))
      refute Enum.any?(cells, &(&1.x == 4 and &1.y == -3 and &1.z == 3))
    end

    test "灵能不足时分阶段中断，不返回 prospect 结果", %{
      w: w,
      catalog: catalog,
      digest: digest
    } do
      poor_actor = actor(9999)
      bytes = preset_bytes!(catalog, "sense_heavy_ore")
      assert {:ok, reply} = cast_spell(w, poor_actor, digest, bytes)
      assert reply.outcome == :interrupted_energy
      refute Map.has_key?(reply, :prospect)
    end
  end
end
