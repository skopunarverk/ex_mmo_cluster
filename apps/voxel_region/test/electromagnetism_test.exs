defmodule VoxelRegion.ElectromagnetismTest do
  @moduledoc """
  只测试（电磁轨道炮双路线综合验收）：
  1. `VoxelRegion.Electromagnetism` 纯物理加速公式、速度/电池双上限截断与整数 mJ 守恒；
  2. `Circuit.plan/3` + `Electromagnetism.detect_launches/4` U 型回路涌现检测及多项负对照；
  3. 路线 B（体素工坊直流轨道炮）：真实 `VoxelRegion.World` 中蓄能石阵列 + 铜母线 + 开关 + 平行铜微格导轨 + 铜微格电枢，
     闭合开关 → 热提交涌现发射（电枢微格出膛删除、导轨保留、蓄能石扣能、生成 `caster: 0` 世界弹丸）→ 首层石板阻停，
     并验证飞行中冷重启安全散解、不占用玩家魔法配额；
  4. 路线 C（魔法 `cpl.conduct` 硬币超电磁炮）：正式发布目录 v7 开放 `cpl.conduct`（index 25）与第 25 号预设 `railgun_coin`（“超电磁炮”），
     经真实取能、报价、施放入口发射 ~245 m/s 超高速弹丸，连续击穿 2 层完整 1 m 满血石宏格墙并在第 3 层石墙终态爆发，全程整数 mJ 能量账精确闭合。
  """
  use ExUnit.Case, async: false
  @moduletag :t0

  alias MmoContracts.Voxel.Codec
  alias VoxelRegion.{Circuit, Damage, Electromagnetism, OverlayLog, Prefab, World}
  alias VoxelRegion.Magic.{Catalog, Cost, Program}
  alias VoxelRegion.World.Structures
  alias VoxelRegion.TestSupport.{Actor, Log, Source}

  @fixtures Path.expand("fixtures", __DIR__)
  @properties "b4d8bf35d98ca527df900e049878795ffc6428f51a71f7a14ca2b0a55158607f"
  @catalog_path Catalog.published_path()
  @stone 11
  @copper 24
  @switch 41
  @battery 42
  @cid 1001
  @box {{-2, -2, -2}, {2, 2, 2}}
  @sim_box {{-6, 0, -2}, {16, 8, 5}}

  defmodule FlightClock do
    @moduledoc "只测试：可控服务器时间线（µs）。"
    def now(agent), do: Agent.get(agent, & &1)
  end

  defmodule ManualClock do
    @moduledoc "只测试：手动时钟，热提交与投射物拍由测试显式触发。"
    @behaviour VoxelRegion.World.Clock
    @impl true
    def now(_), do: 0
    @impl true
    def schedule(_, _, _, _), do: make_ref()
    @impl true
    def cancel(_, _), do: false
  end

  # ---------------------------------------------------------------------------
  # 1. 纯物理模块与 U 型回路检测
  # ---------------------------------------------------------------------------

  describe "Electromagnetism.accelerate/5 纯物理与整数 mJ 守恒" do
    test "标准加速公式、电弧损耗拆分与整数守恒精确成立" do
      # E_want = 0.5 * 5e-3 * 4000^2 * 1.5 = 60,000 J = 60,000,000 mJ
      res = Electromagnetism.accelerate(2000, 10.0, 4000.0, 1.5, :infinity)
      assert res.added_kinetic_mj == 60_000_000
      assert res.total_cost_mj == round(60_000_000 / 0.85)
      assert res.arc_loss_mj == res.total_cost_mj - res.added_kinetic_mj
      assert res.total_cost_mj == res.added_kinetic_mj + res.arc_loss_mj
      expected_v = :math.sqrt(10.0 * 10.0 + 2.0 * 60_000.0 / 2.0)
      assert_in_delta res.v_final_mps, expected_v, 1.0e-6
    end

    test "安全速度上限 300 m/s 截断且不破坏整数 mJ 守恒" do
      # 500 g 达 300 m/s 动能上限 = 0.5 * 0.5 * 300^2 = 22,500 J = 22,500,000 mJ
      res = Electromagnetism.accelerate(500, 0.0, 10_000.0, 4.0, :infinity)
      assert_in_delta res.v_final_mps, 300.0, 1.0e-6
      assert res.added_kinetic_mj == 22_500_000
      assert res.total_cost_mj == res.added_kinetic_mj + res.arc_loss_mj
      assert res.arc_loss_mj > 0
    end

    test "有限蓄能石余额截断且永不透支" do
      res = Electromagnetism.accelerate(500, 0.0, 5000.0, 2.0, 1000.0)
      assert res.total_cost_mj <= 1_000_000
      assert res.added_kinetic_mj <= 850_000
      assert res.total_cost_mj == res.added_kinetic_mj + res.arc_loss_mj
      assert res.v_final_mps > 50.0 and res.v_final_mps < 60.0
    end

    test "非法或零参数安全返回零且守恒" do
      for res <- [
            Electromagnetism.accelerate(0, 0.0, 1000.0, 1.0),
            Electromagnetism.accelerate(500, 0.0, 0.0, 1.0),
            Electromagnetism.accelerate(500, 0.0, 1000.0, 1.0, 0.0),
            Electromagnetism.accelerate(500, 300.0, 1000.0, 1.0)
          ] do
        assert res.added_kinetic_mj == 0
        assert res.total_cost_mj == 0
        assert res.arc_loss_mj == 0
      end
    end
  end

  describe "Electromagnetism.detect_launches/4 涌现判定与负对照" do
    defp circuit_catalog do
      %{
        materials: %{
          @copper => %{"electrical_conductivity" => 5.8e7, "thermal_conductivity" => 4000},
          @switch => %{
            "electrical_conductivity" => 5.8e7,
            "circuit_switch" => true,
            "thermal_conductivity" => 4000
          },
          @battery => %{
            "electrical_conductivity" => 20.0,
            "battery_volts_per_m" => 24.0,
            "battery_energy_per_macro_j" => 1.0e7,
            "thermal_conductivity" => 25
          }
        },
        attachments: %{"line_section_m2" => 3.814697265625e-06, "face_thickness_m" => 1 / 512}
      }
    end

    defp micro_target(coord, mat \\ @copper),
      do: %{micro: coord, granularity: 1, material: mat, owner: {1, 0}, incarnation: 1}

    defp u_loop_contacts(rail_micros, opts) do
      block_muzzle? = Keyword.get(opts, :block_muzzle, false)

      # 平行铜微格导轨沿 +X（x = 0..rail_micros），分别在 z = 0 与 z = 2，电枢在 {rail_micros, 0, 1}
      y = Keyword.get(opts, :y, 0)
      rail_neg = for x <- 0..rail_micros, do: micro_target({x, y, 0})
      rail_pos = for x <- 0..rail_micros, do: micro_target({x, y, 2})
      armature = micro_target({rail_micros, y, 1})

      # 仅为几何和定价构造电流。分层放置可让多门炮共享同一测试电源。
      arm_key = VoxelRegion.ThermalGeometry.key(armature)
      r_neg_keys = Enum.map(rail_neg, &{&1, VoxelRegion.ThermalGeometry.key(&1)})
      r_pos_keys = Enum.map(rail_pos, &{&1, VoxelRegion.ThermalGeometry.key(&1)})
      i_val = Keyword.get(opts, :current_a, 1200.0)
      bat_j = Keyword.get(opts, :battery_j, 5.0e6)

      # Rail- 电流沿 +X，经过电枢沿 +Z，沿 Rail+ 按 -X 返回
      neg_chain =
        r_neg_keys
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [{a, ak}, {b, bk}] ->
          %{a: a, b: b, a_key: ak, b_key: bk, axis: 0, side: 1, current_a: i_val}
        end)

      pos_chain =
        r_pos_keys
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [{a, ak}, {b, bk}] ->
          %{a: a, b: b, a_key: ak, b_key: bk, axis: 0, side: 1, current_a: -i_val}
        end)

      {rn_end, rn_end_k} = List.last(r_neg_keys)
      {rp_end, rp_end_k} = List.last(r_pos_keys)

      arm_edges = [
        %{
          a: rn_end,
          b: armature,
          a_key: rn_end_k,
          b_key: arm_key,
          axis: 2,
          side: 1,
          current_a: i_val
        },
        %{
          a: armature,
          b: rp_end,
          a_key: arm_key,
          b_key: rp_end_k,
          axis: 2,
          side: 1,
          current_a: i_val
        }
      ]

      blocker_edges =
        if block_muzzle? do
          blocker = micro_target({rail_micros + 1, y, 1})
          bk = VoxelRegion.ThermalGeometry.key(blocker)

          [
            %{
              a: armature,
              b: blocker,
              a_key: arm_key,
              b_key: bk,
              axis: 0,
              side: 1,
              current_a: 0.0
            }
          ]
        else
          []
        end

      bat_target = %{
        micro: {0, -8, 0},
        granularity: 0,
        material: @battery,
        owner: {0, 0},
        incarnation: 1
      }

      bat_key = VoxelRegion.ThermalGeometry.key(bat_target)
      all_edges = neg_chain ++ pos_chain ++ arm_edges ++ blocker_edges

      solid_networks =
        for e <- all_edges, k <- [e.a_key, e.b_key], into: %{bat_key => 0}, do: {k, 0}

      plan = %{
        solid_currents: all_edges,
        solid_networks: solid_networks,
        sources: %{
          bat_key => %{target: bat_target, stored_j: bat_j, emf_v: 96.0, current_a: i_val}
        }
      }

      {plan, armature}
    end

    test "40 m/s 门槛需要完整的 727273 mJ，少一毫焦不得发射" do
      {short, _} = u_loop_contacts(15, battery_j: 727.272)
      assert Electromagnetism.detect_launches(short, [], %{}, circuit_catalog()) == []
      {exact, _} = u_loop_contacts(15, battery_j: 727.273)

      assert [%{speed_mps: 40.0, kinetic_mj: 400_000, total_cost_mj: 727_273}] =
               Electromagnetism.detect_launches(exact, [], %{}, circuit_catalog())
    end

    test "两炮共用单源按整数毫焦逐次结算，第二炮不得透支" do
      {other, _} = u_loop_contacts(15, y: 2)

      for {energy, costs} <- [{3284.090, [2_556_818]}, {3284.091, [2_556_818, 727_273]}] do
        {one, _} = u_loop_contacts(15, battery_j: energy)

        plan = %{
          one
          | solid_currents: other.solid_currents ++ one.solid_currents,
            solid_networks: Map.merge(one.solid_networks, other.solid_networks)
        }

        launches = Electromagnetism.detect_launches(plan, [], %{}, circuit_catalog())
        assert Enum.map(launches, & &1.total_cost_mj) == costs

        for shot <- launches do
          assert shot.total_cost_mj == round(shot.kinetic_mj / 0.55)
          assert shot.total_cost_mj == shot.kinetic_mj + shot.arc_loss_mj
          assert [src] = shot.sources
          assert src.deducted_j == shot.total_cost_mj / 1000
        end
      end
    end

    test "多电池按毫焦分摊，不能动用各格的小数余量" do
      {plan, _} = u_loop_contacts(15, battery_j: 500.0005)
      [{_, source}] = Map.to_list(plan.sources)
      second = %{source.target | micro: {8, -8, 0}}
      key = VoxelRegion.ThermalGeometry.key(second)

      shared = %{
        plan
        | sources: Map.put(plan.sources, key, %{source | target: second, stored_j: 227.2735}),
          solid_networks: Map.put(plan.solid_networks, key, 0)
      }

      assert [%{sources: [a, b], total_cost_mj: 727_273}] =
               Electromagnetism.detect_launches(shared, [], %{}, circuit_catalog())

      assert [a.deducted_j, b.deducted_j] == [500.0, 227.273]
      assert_in_delta a.stored_j, 0.0005, 1.0e-10
      assert_in_delta b.stored_j, 0.0005, 1.0e-10
    end

    test "清岚弱电微格 U 形闭路即使不滤除低功率，也达不到发射电流" do
      cat = Damage.load(Path.expand("../../../deploy/gameplay/qinglan/properties.json", __DIR__))

      assert %{
               "battery_volts_per_m" => 6,
               "electrical_conductivity" => 4,
               "battery_energy_per_macro_j" => 500_000
             } = cat.materials[42]

      assert cat.materials[43]["seebeck_v_per_k"] == 0.01
      battery = micro_target({0, 1, 0}, @battery)
      arm = micro_target({3, 1, 0})

      loop =
        [battery] ++
          Enum.map(0..3, &micro_target({&1, 2, 0})) ++
          [arm] ++
          Enum.map(3..0//-1, &micro_target({&1, 0, 0})) ++ [battery]

      contacts = for [a, b] <- Enum.chunk_every(loop, 2, 1, :discard), do: {a, b, 1 / 64}
      damage = %{Damage.key(battery) => Map.put(battery, :stored_j, 500_000 / 512)}
      env = %{"ambient_kelvin" => 293.15, "circuit_min_power_w" => 0.0}
      plan = Circuit.plan(Circuit.prepare(%{}, damage, cat, 0.5, env), %{}, contacts)
      edge = Enum.find(plan.solid_currents, &(&1.b == arm))
      assert_in_delta abs(edge.current_a), 0.375, 0.0001
      assert abs(edge.current_a) < Electromagnetism.min_armature_current_a()
      assert Electromagnetism.detect_launches(plan, contacts, damage, cat) == []
    end

    test "标准 U 型轨道炮正例涌现发射，并满足全部速度/方向/整数能量不变量" do
      {plan, armature} = u_loop_contacts(31, current_a: 1200.0, battery_j: 5.0e6)
      [launch] = Electromagnetism.detect_launches(plan, [], %{}, circuit_catalog())
      assert launch.armature == armature
      assert launch.direction == {1.0, 0.0, 0.0}
      assert_in_delta launch.rail_length_m, 2.5, 1.0e-6
      assert_in_delta launch.current_a, 1200.0, 1.0e-6
      assert launch.speed_mps == 75.0
      assert launch.kinetic_mj == 1_406_250
      assert launch.total_cost_mj == round(1_406_250 / 0.55)
      assert launch.total_cost_mj == launch.kinetic_mj + launch.arc_loss_mj
      assert length(launch.sources) == 1
    end

    test "负对照：出膛口受阻、导轨不足 2 微格、电流不足 100 A、空电池均不发射" do
      cat = circuit_catalog()
      {blocked, _} = u_loop_contacts(15, block_muzzle: true)
      assert Electromagnetism.detect_launches(blocked, [], %{}, cat) == []

      {short_rails, _} = u_loop_contacts(1, current_a: 2000.0)
      assert Electromagnetism.detect_launches(short_rails, [], %{}, cat) == []

      {low_i, _} = u_loop_contacts(15, current_a: 80.0)
      assert Electromagnetism.detect_launches(low_i, [], %{}, cat) == []

      {empty_bat, _} = u_loop_contacts(31, current_a: 1200.0, battery_j: 0.0)
      assert Electromagnetism.detect_launches(empty_bat, [], %{}, cat) == []
    end
  end

  # ---------------------------------------------------------------------------
  # World 集成夹具辅助
  # ---------------------------------------------------------------------------

  defp vxpd(cells), do: Prefab.encode(%{cells: cells, children: []})

  defp next, do: System.unique_integer([:positive, :monotonic])

  defp setup_world(tag, opts) do
    root = Path.join(System.tmp_dir!(), "em_#{tag}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    prefabs = Path.join(root, "prefabs")
    File.mkdir_p!(prefabs)

    File.cp!(
      Path.join([@fixtures, "combustion", @properties <> ".json"]),
      Path.join(root, "properties.json")
    )

    File.cp!(
      Path.join([@fixtures, "combustion", "environment-radiation.json"]),
      Path.join(root, "environment.json")
    )

    File.cp!(@catalog_path, Path.join(root, "magic.json"))
    clock = start_supervised!({Agent, fn -> 1_000_000_000 end}, id: {tag, :clock})

    world_opts =
      [
        source: Source,
        log: Log,
        root: root,
        observer: self(),
        name: nil,
        clock: {ManualClock, nil},
        server_clock: {FlightClock, clock},
        property_catalog_path: Path.join(root, "properties.json"),
        thermal_environment_path: Path.join(root, "environment.json"),
        prefab_catalog_path: prefabs
      ] ++
        if(Keyword.get(opts, :with_magic, true),
          do: [magic_catalog_path: Path.join(root, "magic.json")],
          else: []
        )

    w = start_supervised!({World, world_opts}, id: {tag, :world})
    :ok = VoxelRegion.TestSupport.activate_simulation(w, @sim_box)

    %{
      tag: tag,
      root: root,
      prefabs: prefabs,
      clock: clock,
      world_opts: world_opts,
      w: w,
      digest: :crypto.hash(:sha256, File.read!(@catalog_path))
    }
  end

  defp restart_world(c) do
    :ok = stop_supervised({c.tag, :world})
    w = start_supervised!({World, c.world_opts}, id: {c.tag, :world})
    :ok = VoxelRegion.TestSupport.activate_simulation(w, @sim_box)
    %{c | w: w}
  end

  defp actor(extra) do
    a =
      %{
        cid: @cid,
        gate: self(),
        identity: make_ref(),
        refresh: &Actor.tool_context/2,
        eye: {0.5, 2.5, 0.5},
        feet: {0.5, 1.0, 0.5},
        tick_us: 16_667,
        controller: :player
      }
      |> Map.merge(extra)

    Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))
  end

  defp await(fun) do
    Enum.reduce_while(1..500, nil, fn _, _ ->
      if fun.() do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)
    |> then(&assert(&1 == :ok, "5 s 内未达成等待条件"))
  end

  defp thermal_commit(w) do
    send(w, :thermal_commit)
    await(fn -> VoxelRegion.TestSupport.simulation_settled?(w) end)
  end

  defp fly(c, seconds) do
    Agent.update(c.clock, &(&1 + round(seconds * 1_000_000)))
    send(c.w, :projectile_tick)
    await(fn -> VoxelRegion.TestSupport.projectiles_settled?(c.w) end)
  end

  defp observe(w), do: VoxelRegion.TestSupport.observe(w, [@cid], @box)
  defp world_state(w), do: :sys.get_state(w)

  defp macro_material(w, coord) do
    case VoxelRegion.World.Canonical.cell_value(world_state(w), 0, coord) do
      {:ok, {mat, _}, _} -> mat
      _ -> 0
    end
  end

  defp total_battery_j(damage, bat_coords) do
    micros = MapSet.new(bat_coords, fn {x, y, z} -> {x * 8, y * 8, z * 8} end)

    damage
    |> Map.values()
    |> Enum.filter(
      &(&1.granularity == 0 and &1.material == @battery and MapSet.member?(micros, &1.micro))
    )
    |> Enum.reduce(0.0, fn row, sum -> sum + Map.get(row, :stored_j, 0.0) end)
  end

  defp seed_batteries(c, battery_coords, joules) do
    prop_digest = :crypto.hash(:sha256, File.read!(Path.join(c.root, "properties.json")))

    rows =
      for {x, y, z} <- battery_coords do
        %{
          micro: {x * 8, y * 8, z * 8},
          granularity: 0,
          incarnation: 1,
          owner: {0, 0},
          material: @battery,
          hp: 100.0,
          max_hp: 100.0,
          flags: 0,
          stored_j: joules,
          digest: prop_digest,
          seq: World.seq(c.w) + 1,
          request_id: 0
        }
      end

    seq = World.seq(c.w)
    :ok = stop_supervised({c.tag, :world})

    OverlayLog.File.append(Path.join(c.root, "overlay.log"), %{
      seq: seq + 1,
      entries: [],
      coarse: [],
      property_states: rows
    })

    w = start_supervised!({World, c.world_opts}, id: {c.tag, :world})
    :ok = VoxelRegion.TestSupport.activate_simulation(w, @sim_box)
    %{c | w: w}
  end

  defp drain_deltas(acc \\ []) do
    receive do
      {:canonical_delta, %{transaction: txn}} -> drain_deltas([txn | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp assert_structure_ledger_closed(thermal) do
    created = Map.get(thermal, :structure_created_mj, 0)
    heat_in = Map.get(thermal, :structure_heat_in_mj, 0)
    gravity_in = Map.get(thermal, :structure_gravity_work_mj, 0)
    light = Map.get(thermal, :structure_light_mj, 0)
    rad = Map.get(thermal, :anima_radiated_mj, 0)
    leak = Map.get(thermal, :structure_leak_heat_mj, 0)
    released = Map.get(thermal, :structure_released_mj, 0)
    body = Map.get(thermal, :structure_body_mj, 0)
    mech = Map.get(thermal, :structure_mech_work_mj, 0)
    stored = Structures.stored_mj(Map.get(thermal, :structures, %{}))

    assert created + heat_in + gravity_in == light + rad + leak + released + body + mech + stored,
           "结构整数能量账未闭合: created=#{created} heat_in=#{heat_in} gravity_in=#{gravity_in} vs out=#{light + rad + leak + released + body + mech} + stored=#{stored}"
  end

  # ---------------------------------------------------------------------------
  # 2. 路线 B：体素工坊直流轨道炮端到端（蓄能石 + 开关 + 铜导轨 + 铜微格 → 出膛 → 首层阻停）
  # ---------------------------------------------------------------------------

  test "路线 B：工坊轨道炮闭合开关出膛、电枢删除、导轨完好、蓄能石扣能且无法贯穿多层石墙" do
    c = setup_world(:workshop_railgun, with_magic: false)
    on_exit(fn -> File.rm_rf!(c.root) end)

    # 1. 建造 4 列并联 × 4 串联蓄能石阵列（96 V，~1920 A）+ 铜母线 + 开关（0,2,2）+ 3 层目标墙
    ground = for x <- -4..14, z <- -1..3, do: {{x, 0, z}, @stone}
    bot_bus = for x <- -3..0, do: {{x, 1, 0}, @copper}
    batteries = for x <- -3..0, y <- 2..5, do: {{x, y, 0}, @battery}
    top_bus = for x <- -3..0, do: {{x, 6, 0}, @copper}

    switch_branch = [
      {{0, 6, 1}, @copper},
      {{0, 6, 2}, @copper},
      {{0, 5, 2}, @copper},
      {{0, 4, 2}, @copper},
      {{0, 3, 2}, @copper},
      {{0, 2, 2}, @switch},
      {{0, 1, 2}, @copper}
    ]

    # 阻停背板石墙在 (10, 1, 1)
    backstop_wall = [{{10, 1, 1}, @stone}, {{10, 2, 1}, @stone}]

    {:ok, _} =
      World.apply_edits(
        c.w,
        ground ++ bot_bus ++ batteries ++ top_bus ++ switch_branch ++ backstop_wall
      )

    # 2. 发布并放置两条 25 微格（3.125 m）平行铜导轨、1 个独立铜微格电枢、以及两道薄石板靶墙
    rail_neg_cells = for x <- 0..24, do: {{x, 0, 0}, @copper}

    # Rail+ 在 z_micro=10，后段跳线 z_micro=11..15 紧贴 (0,1,2) 的 z_micro=16 而不重叠
    rail_pos_cells =
      for(x <- 0..24, do: {{x, 0, 0}, @copper}) ++
        for(z <- 1..5, do: {{0, 0, z}, @copper})

    armature_bytes = vxpd([{{0, 0, 0}, @copper}])
    rail_neg_bytes = vxpd(rail_neg_cells)
    rail_pos_bytes = vxpd(rail_pos_cells)
    # 3x3 微格薄石板墙（9 微格，每面击碎需 ~1.95 kJ）
    slab_bytes = vxpd(for dy <- -1..1, dz <- -1..1, do: {{0, dy, dz}, @stone})

    File.write!(Path.join(c.prefabs, "armature.vxpd"), armature_bytes)
    File.write!(Path.join(c.prefabs, "rail_neg.vxpd"), rail_neg_bytes)
    File.write!(Path.join(c.prefabs, "rail_pos.vxpd"), rail_pos_bytes)
    File.write!(Path.join(c.prefabs, "slab.vxpd"), slab_bytes)
    assert :ok = World.publish_prefabs(c.w, c.prefabs)

    # Rail- 在 x_micro=7..31, y_micro=12, z_micro=8（与 (0,1,0) 的 z=7 接触）
    assert {:ok, _} =
             World.place_prefab(c.w, :crypto.hash(:sha256, rail_neg_bytes), {7, 12, 8}, 0)

    # Rail+ 在 x_micro=7..31, y_micro=12, z_micro=10（经 z=11..15 跳线与 (0,1,2) 的 z=16 接触）
    assert {:ok, _} =
             World.place_prefab(c.w, :crypto.hash(:sha256, rail_pos_bytes), {7, 12, 10}, 0)

    # 独立铜微格电枢在炮口 {31, 12, 9}
    assert {:ok, _} =
             World.place_prefab(c.w, :crypto.hash(:sha256, armature_bytes), {31, 12, 9}, 0)

    # 两道薄石板靶墙挡在炮口前方 x_micro = 48（x=6）与 x_micro = 64（x=8），中心对准 y_micro=12, z_micro=9
    assert {:ok, _} = World.place_prefab(c.w, :crypto.hash(:sha256, slab_bytes), {48, 12, 9}, 0)
    assert {:ok, _} = World.place_prefab(c.w, :crypto.hash(:sha256, slab_bytes), {64, 12, 9}, 0)

    # 3. 蓄能石持久化充能（每块 10 MJ）
    bat_coords = Enum.map(batteries, &elem(&1, 0))
    c = seed_batteries(c, bat_coords, 1.0e7)

    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, @box, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5_000

    # 4. 开关断开时热提交：电流为 0，绝不发射
    thermal_commit(c.w)
    before = world_state(c.w)
    assert Structures.all(before) == %{}
    assert Map.has_key?(before.refined, {3, 1, 1})

    # 5. 通过正式工具（tool 7）闭合位于 (0, 2, 2) 的开关
    a = actor(%{eye: {0.5, 2.5, 3.5}, feet: {0.5, 1.0, 3.5}})

    q_sw = %{
      request_id: next(),
      client_intent_seq: next(),
      logical_scene_id: 1,
      action: 0,
      tool_id: 7,
      direction: {0.0, 0.0, -1.0},
      micro: {4, 20, 20},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: @switch
    }

    assert {:ok, hit_sw} = World.tool_intent(c.w, a, q_sw)
    assert hit_sw.material == @switch
    seq_sw = next()

    assert {:ok, _} =
             World.tool_intent(
               c.w,
               Map.merge(a, %{received_us: seq_sw * 1_000_000, clock_node: node()}),
               q_sw
               |> Map.merge(
                 Map.take(hit_sw, [:micro, :granularity, :incarnation, :owner, :material])
               )
               |> Map.merge(%{action: 1, request_id: seq_sw, client_intent_seq: seq_sw})
             )

    drain_deltas()
    bat_before_j = total_battery_j(before.damage, bat_coords)

    # 6. 热提交：涌现检测到 U 型轨道炮发射！
    thermal_commit(c.w)
    launch_txns = drain_deltas()
    launched_state = world_state(c.w)

    # 6a. 世界发射体生成，caster == 0，controller == :world，proto_id == 24，包含 :conduct
    assert [{sid, entry}] = Map.to_list(launched_state.thermal.structures)
    assert entry.body.caster == 0
    assert entry.body.controller == :world
    assert entry.body.proto_id == @copper
    assert :conduct in entry.body.coupling
    assert entry.body.mass_g == 500
    {vx, vy, vz} = entry.body.velocity
    assert vx == 75.0 and abs(vy) < 1.0e-6 and abs(vz) < 1.0e-6
    assert entry.structure.kinetic_mj == 1_406_250

    # 6b. 炮口事务下发了 live 1 结构记录与机械撞击爆发，且可经 Hello 78 Codec 往返编码
    assert Enum.any?(launch_txns, fn txn ->
             match?(
               %{^sid => %{caster: 0, live: 1, proto_id: @copper}},
               Map.get(txn, :structures)
             ) and
               Enum.any?(Map.get(txn, :bursts, %{}), fn {{src, _}, _} ->
                 src == :mechanical_impact
               end)
           end)

    wire_rec = Structures.record(entry.body, entry.wire, 1)

    assert {:ok, %{^sid => decoded}} =
             Codec.decode_structures(Codec.encode_structures(%{sid => wire_rec}))

    assert decoded.caster == 0
    assert :conduct in decoded.coupling

    # 6c. 电枢微格 {31, 12, 9} 已从 canonical 删除，而左右导轨 {31, 12, 8} / {31, 12, 10} 仍保留
    cell_slots = VoxelRegion.RefinedSlots.to_map(Map.fetch!(launched_state.refined, {3, 1, 1}))
    {_, arm_slot} = VoxelRegion.Prefab.macro_slot({31, 12, 9})
    {_, neg_slot} = VoxelRegion.Prefab.macro_slot({31, 12, 8})
    {_, pos_slot} = VoxelRegion.Prefab.macro_slot({31, 12, 10})
    refute Map.has_key?(cell_slots, arm_slot)
    assert Map.has_key?(cell_slots, neg_slot)
    assert Map.has_key?(cell_slots, pos_slot)

    # 6d. 蓄能石已扣除焦耳热与轨道炮发射电能
    bat_after_j = total_battery_j(launched_state.damage, bat_coords)

    assert launched_state.thermal.circuit_em_launch_j == 2556.818
    assert launched_state.thermal.circuit_em_arc_j > 0.0
    assert bat_before_j - bat_after_j > launched_state.thermal.circuit_em_launch_j

    # 7. 推进投射物拍：在第一道薄石板靶墙阻停。
    drain_deltas()
    fly(c, 0.05)
    flight_txns = drain_deltas()
    after_hit = world_state(c.w)

    # 后续靶墙保持完好
    assert Map.has_key?(after_hit.refined, {6, 1, 1})
    assert Map.has_key?(after_hit.refined, {8, 1, 1})
    assert after_hit.thermal.structures == %{}

    # 未穿透时无穿甲功，且结构能量账严格整数闭合
    assert after_hit.thermal.structure_mech_work_mj == 0
    assert_structure_ledger_closed(after_hit.thermal)

    # 纯物理工坊轨道炮不凭空引爆大火球（struct_bursts 为空），仅下发首层撞击 mechanical_impact
    all_bursts = Enum.reduce(flight_txns, %{}, &Map.merge(&2, Map.get(&1, :bursts, %{})))
    mech_bursts = for {{:mechanical_impact, _}, b} <- all_bursts, do: b
    struct_bursts = for {{:structure, _}, b} <- all_bursts, do: b
    assert length(mech_bursts) == 1
    assert struct_bursts == []

    # 阻停终态线记录仍保留最初炮口 `origin`，确保客户端电离光柱覆盖完整弹道而非末段短距
    end_rec =
      flight_txns
      |> Enum.find_value(fn txn ->
        case Map.get(Map.get(txn, :structures, %{}), sid) do
          %{live: live} = r when live != 1 -> r
          _ -> nil
        end
      end)

    assert end_rec != nil
    assert end_rec.origin == entry.body.origin
    {ox, _, _} = end_rec.origin
    {rx, _, _} = end_rec.rest
    assert 1.5 < rx - ox and rx - ox < 2.5
  end

  test "路线 B 冷重启安全：飞行中的世界轨道炮弹丸在冷重启恢复时安全散解并保持整数账闭合" do
    c = setup_world(:workshop_restart, with_magic: false)
    on_exit(fn -> File.rm_rf!(c.root) end)

    ground = for x <- -4..14, z <- -1..3, do: {{x, 0, z}, @stone}
    bot_bus = for x <- -3..0, do: {{x, 1, 0}, @copper}
    batteries = for x <- -3..0, y <- 2..5, do: {{x, y, 0}, @battery}
    top_bus = for x <- -3..0, do: {{x, 6, 0}, @copper}

    switch_branch = [
      {{0, 6, 1}, @copper},
      {{0, 6, 2}, @copper},
      {{0, 5, 2}, @copper},
      {{0, 4, 2}, @copper},
      {{0, 3, 2}, @copper},
      {{0, 2, 2}, @copper},
      {{0, 1, 2}, @copper}
    ]

    {:ok, _} = World.apply_edits(c.w, ground ++ bot_bus ++ batteries ++ top_bus ++ switch_branch)

    rail_neg_bytes = vxpd(for x <- 0..24, do: {{x, 0, 0}, @copper})

    rail_pos_bytes =
      vxpd(for(x <- 0..24, do: {{x, 0, 0}, @copper}) ++ for(z <- 1..5, do: {{0, 0, z}, @copper}))

    armature_bytes = vxpd([{{0, 0, 0}, @copper}])

    File.write!(Path.join(c.prefabs, "rail_neg.vxpd"), rail_neg_bytes)
    File.write!(Path.join(c.prefabs, "rail_pos.vxpd"), rail_pos_bytes)
    File.write!(Path.join(c.prefabs, "armature.vxpd"), armature_bytes)
    assert :ok = World.publish_prefabs(c.w, c.prefabs)

    assert {:ok, _} =
             World.place_prefab(c.w, :crypto.hash(:sha256, rail_neg_bytes), {7, 12, 8}, 0)

    assert {:ok, _} =
             World.place_prefab(c.w, :crypto.hash(:sha256, rail_pos_bytes), {7, 12, 10}, 0)

    assert {:ok, _} =
             World.place_prefab(c.w, :crypto.hash(:sha256, armature_bytes), {31, 12, 9}, 0)

    c = seed_batteries(c, Enum.map(batteries, &elem(&1, 0)), 1.0e7)
    thermal_commit(c.w)
    assert map_size(world_state(c.w).thermal.structures) == 1
    assert observe(c.w).thermal.structures == 1

    # 冷重启：飞行中的世界轨道炮应安全通过 restore/1 校验并自动散解（W5-5），账目严格闭合
    c = restart_world(c)
    restored = world_state(c.w)
    assert restored.thermal.structures == %{}
    assert_structure_ledger_closed(restored.thermal)
  end

  # ---------------------------------------------------------------------------
  # 3. 路线 C：魔法 cpl.conduct 硬币超电磁炮（报价 → 施放 → 连续穿甲 2 层石墙 + 第 3 层爆发）
  # ---------------------------------------------------------------------------

  test "路线 C：发布目录开放 cpl.conduct 与 railgun_coin 预设，真实施放连续击穿 2 层满血石墙并在第 3 层终态爆发" do
    catalog = Catalog.load(@catalog_path)
    assert catalog.version == 7
    assert catalog.symbols[25].id == "cpl.conduct"
    assert catalog.symbols[25].property_class == "electromagnetic"
    assert length(catalog.presets) == 49
    assert Enum.count(catalog.presets, &(&1.id == "homing_bolt")) == 1
    preset = Enum.find(catalog.presets, &(&1.id == "railgun_coin"))
    assert preset != nil and preset.name == "超电磁炮"

    {:ok, prog} = Program.diagnose_ir(preset.program, catalog)

    site = %{
      ambient_k: 293.15,
      formation_distance_m: 0.0,
      emissivity: 0.9,
      exchange_w_per_m2_k: 10.0
    }

    pure_quote = Cost.quote_structure(prog, catalog, site)
    assert pure_quote.rejects == []
    assert Cost.staged_failure(pure_quote, 5_000_000_000, 16.0) == nil
    assert pure_quote.launch_speed_mps >= 245.0 and pure_quote.launch_speed_mps < 250.0
    assert pure_quote.kinetic_mj == 60_100_000
    assert pure_quote.total_mj < 5_000_000_000

    # 启动真实 World，布置地面、蓄能石与前方 3 道间隔 1 格的完整 1 m 满血石墙（x = 5, 7, 9）
    c = setup_world(:magic_railgun, with_magic: true)
    on_exit(fn -> File.rm_rf!(c.root) end)

    ground = for x <- -2..12, z <- -2..3, do: {{x, 0, z}, @stone}

    walls =
      for x <- [5, 7, 9], y <- [1, 2, 3], z <- 0..1, do: {{x, y, z}, @stone}

    {:ok, _} = World.apply_edits(c.w, ground ++ walls ++ [{{0, 1, 2}, @battery}])
    c = seed_batteries(c, [{0, 1, 2}], 1.0e7)

    a = actor(%{eye: {0.5, 2.5, 0.5}, feet: {0.5, 1.0, 0.5}})

    ref = make_ref()
    :ok = World.canonical_snapshot_and_subscribe(c.w, @box, self(), ref)
    assert_receive {:canonical_snapshot, ^ref, _}, 5_000

    # 1. 从蓄能石分两次正式取能共 2 MJ（单次上限 1 MJ，规范 dec：1000 * 10^3）
    draw_1mj = <<2, 0, 1, 0::16, 3::4, 1000::12>>
    bat_micro = {4, 12, 20}
    {ex, ey, ez} = a.eye

    {bx, by, bz} =
      {(elem(bat_micro, 0) + 0.5) / 8 - ex, (elem(bat_micro, 1) + 0.5) / 8 - ey,
       (elem(bat_micro, 2) + 0.5) / 8 - ez}

    blen = :math.sqrt(bx * bx + by * by + bz * bz)
    bat_dir = {bx / blen, by / blen, bz / blen}

    {:ok, bat_hit} =
      World.tool_intent(c.w, a, %{
        request_id: next(),
        client_intent_seq: next(),
        logical_scene_id: 1,
        action: 0,
        tool_id: 1,
        direction: bat_dir,
        micro: bat_micro,
        granularity: 0,
        incarnation: 0,
        owner: {0, 0},
        material: 0
      })

    for step <- 1..2 do
      seq_d = next()

      assert {:ok, %{outcome: nil}} =
               VoxelRegion.TestSupport.spell(
                 c.w,
                 Map.merge(a, %{received_us: (seq_d + step * 5) * 1_000_000, clock_node: node()}),
                 %{
                   request_id: seq_d,
                   client_intent_seq: seq_d,
                   logical_scene_id: 1,
                   action: 1,
                   catalog_digest: c.digest,
                   direction: bat_dir,
                   program: draw_1mj
                 }
                 |> Map.merge(
                   Map.take(bat_hit, [:micro, :granularity, :incarnation, :owner, :material])
                 )
               )
    end

    # 2. 对 railgun_coin 发起正式报价（action 0）
    aim_x = {1.0, 0.0, 0.0}
    q_seq = next()

    assert {:ok, %{outcome: nil, caster: quoted_caster}} =
             VoxelRegion.TestSupport.spell(
               c.w,
               Map.merge(a, %{received_us: q_seq * 1_000_000, clock_node: node()}),
               %{
                 request_id: q_seq,
                 client_intent_seq: q_seq,
                 logical_scene_id: 1,
                 action: 0,
                 catalog_digest: c.digest,
                 direction: aim_x,
                 program: preset.program,
                 micro: {0, 0, 0},
                 granularity: 0,
                 incarnation: 0,
                 owner: {0, 0},
                 material: 0
               }
             )

    assert quoted_caster.rejects == []
    assert quoted_caster.fail_step == 0
    assert_in_delta quoted_caster.quote_j, pure_quote.total_mj / 1000.0, 1.0

    # 3. 正式施放 railgun_coin（action 1），核对出膛速度与能量闭账
    drain_deltas()
    c_seq = next()
    cast_at = (c_seq + 10) * 1_000_000
    {:ok, %{energy_j: e_before}} = World.caster_state(c.w, @cid)
    waste_before_j = Map.get(world_state(c.w).thermal, :cast_waste_j, 0.0)

    assert {:ok, %{outcome: nil}} =
             VoxelRegion.TestSupport.spell(
               c.w,
               Map.merge(a, %{received_us: cast_at, clock_node: node()}),
               %{
                 request_id: c_seq,
                 client_intent_seq: c_seq,
                 logical_scene_id: 1,
                 action: 1,
                 catalog_digest: c.digest,
                 direction: aim_x,
                 program: preset.program,
                 micro: {0, 0, 0},
                 granularity: 0,
                 incarnation: 0,
                 owner: {0, 0},
                 material: 0
               }
             )

    {:ok, %{energy_j: e_after}} = World.caster_state(c.w, @cid)
    built = world_state(c.w)
    assert [{sid, entry}] = Map.to_list(built.thermal.structures)
    assert :conduct in entry.body.coupling
    {vx, _vy, _vz} = entry.body.velocity
    assert_in_delta vx, pure_quote.launch_speed_mps, 1.0e-3
    assert entry.structure.kinetic_mj == 60_100_000

    # 施放扣费 == 结构存量 + 本次施法废热增量（含电弧损耗）
    spent_j = e_before - e_after
    created_j = built.thermal.structure_created_mj / 1000.0
    waste_delta_j = Map.get(built.thermal, :cast_waste_j, 0.0) - waste_before_j
    assert_in_delta spent_j, created_j + waste_delta_j, 1.0e-6

    # 4. 推进一个 50 ms 投射物拍：~245 m/s 的超电磁炮连续击穿 x = 5、x = 7 两层完整石墙，并在 x = 9 阻停爆发！
    drain_deltas()
    fly(c, 0.05)
    flight_txns = drain_deltas()
    final = world_state(c.w)

    # 第 1 层 (5,2,0) 与第 2 层 (7,2,0) 石宏格已被击穿变为空气（0），第 3 层 (9,2,0) 阻停并受损
    assert macro_material(c.w, {5, 2, 0}) == 0
    assert macro_material(c.w, {7, 2, 0}) == 0
    assert macro_material(c.w, {9, 2, 0}) == @stone

    wall3_row =
      Enum.find(Map.values(final.damage), &(&1.granularity == 0 and &1.micro == {72, 16, 0}))

    assert wall3_row != nil and wall3_row.hp < wall3_row.max_hp

    # 投射物已于第 3 层阻停终结，纯动能超电磁炮不产生夸大的火球爆发（无 {:structure, sid} 大爆），
    # 只产出两层穿甲 + 末次撞击共 3 条 mechanical_impact
    assert final.thermal.structures == %{}
    all_bursts = Enum.reduce(flight_txns, %{}, &Map.merge(&2, Map.get(&1, :bursts, %{})))
    mech_bursts = for {{:mechanical_impact, _}, b} <- all_bursts, do: b
    assert length(mech_bursts) >= 3
    refute Map.has_key?(all_bursts, {:structure, sid})

    # 穿甲做功正好等于两层石墙击穿功（2 * 21.6 kJ = 43.2 kJ = 43,200,000 mJ），且结构总账严格整数闭合！
    assert final.thermal.structure_mech_work_mj == 43_200_000
    assert_structure_ledger_closed(final.thermal)
  end
end
