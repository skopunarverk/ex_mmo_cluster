defmodule VoxelRegion.MagicCouplingProgramTest do
  @moduledoc """
  T0 隔离装配。用当前发布目录对比历史目录，手写一组 IR 字节核对正负号和 SI 单位。
  真实解码、报价与建构，不启动 World，不扣玩家余额。
  """
  use ExUnit.Case, async: true

  @moduletag :t0
  alias VoxelRegion.Magic.{Catalog, Cost, CouplingProgram, Program, Structure}

  setup_all do
    %{published: Catalog.load(Catalog.published_path()), catalog: CouplingProgram.catalog()}
  end

  test "发布目录依次新增机械响应、测温与调色，除〈遇〉前提外保留原定义与预设", %{published: published, catalog: c} do
    previous = "000dd48c1c0bd6001d4fe0d93803020783c2e3422b9f8045d988716d200b44d2"
    base = Catalog.load(Application.app_dir(:voxel_region, "priv/magic/#{previous}.json"))

    assert c == published
    previous_magic = "8d1d4310478f8aa8af0d92412a90285a903ba7438e4fc8be545ca9016cd9a5be"

    {:ok, mechanical} =
      CouplingProgram.authored_catalog(Base.decode16!(previous_magic, case: :lower))

    assert Map.drop(mechanical.symbols, [66, 67]) == base.symbols
    assert %{mechanical | symbols: base.symbols, digest: base.digest} == base
    assert Map.drop(c.signals, [16, "env.temperature"]) == mechanical.signals
    assert Map.drop(c.knobs, [12, "glow.color"]) == mechanical.knobs

    assert Map.drop(c.symbols, [11, 31, 33, 68, 69, 70]) ==
             VoxelRegion.TestSupport.MagicCatalog.expected_symbols(mechanical)

    assert Enum.take(c.presets, 35) == mechanical.presets

    assert %{
             c
             | version: mechanical.version,
               symbols: mechanical.symbols,
               reserved: mechanical.reserved,
               infowave: nil,
               limits: mechanical.limits,
               presets: mechanical.presets,
               signals: mechanical.signals,
               knobs: mechanical.knobs,
               digest: mechanical.digest
           } == mechanical

    assert c.reserved[26] == "cpl.mass"
    refute Map.has_key?(c.reserved, 33)
    assert c.symbols[33].id == "move.track"
    assert c.limits.counts.n_motion == 2
    assert c.symbols[65].id == "anchor.volley"
    assert c.symbols[66].id == "cpl.mass_coupling"
    assert c.symbols[67].id == "cpl.radial_damping"
    assert c.symbols[68].id == "sense.field"
    assert c.symbols[69].id == "anchor.halo"
    assert c.symbols[70].id == "anchor.sphere"
    assert length(c.presets) == 49
    for preset <- c.presets, do: assert({:ok, _} = Program.decode_ir(preset.program, c))
  end

  test "正式目录可直接解码和报价，旧目录拒绝两种机械响应", %{published: c} do
    base = Catalog.load(CouplingProgram.base_path())

    assert Base.encode16(base.digest, case: :lower) ==
             "596cab4c4a7e174bb35c71e3f8e2dc612ca0283e11ef1ac1b81353c95aeaeb06"

    site = %{
      ambient_k: 293.15,
      formation_distance_m: 3.0,
      emissivity: 0.9,
      exchange_w_per_m2_k: 10.0
    }

    for {params, index} <- [{[q_j_kg: 4], 66}, {[b_per_s: 9], 67}] do
      assert {:ok, bytes} = CouplingProgram.compile(c, [radius_m: 2] ++ params)
      assert {:ok, %{groups: [%{quality: [%{index: ^index}]}]} = ir} = Program.decode_ir(bytes, c)
      assert %{rejects: [], total_mj: cost} = Cost.quote_structure(ir, c, site)
      assert cost > 0
      assert {:error, {:unknown_index, _, ^index}} = Program.diagnose_ir(bytes, base)
      assert {:error, :invalid_program} = Program.decode_ir(bytes, base)
    end
  end

  test "负千分之一与独立阻尼共用作用半径，手写字节可直接建构", %{catalog: c} do
    # 表面锚，无惯性质量的 250 mm 球，作用半径 200.25 m。
    # q 的偏置整数部为 −1 + 32768，千分部为 999。储能 1000 × 10² J。
    golden =
      <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 0, 250::16, 0::48, 2, 66::16, 20_025::16, 32_767::16,
        999::16, 67::16, 20_025::16, 925::16, 1, 27::16, 2::4, 1000::12, 0, 0>>

    assert {:ok, ^golden} =
             CouplingProgram.compile(c, q_j_kg: -0.001, b_per_s: 9.25, radius_m: 200.25)

    assert {:ok, %{unit: unit, drive: %Structure{} = drive, quote: quote}} =
             CouplingProgram.build(c, golden, {7, 1})

    assert unit == %{q_j_kg: -0.001, b_per_s: 9.25, radius_m: 200.25}
    assert drive.id == {7, 1}
    assert drive.status == :running and drive.last_tick == 0
    assert drive.e_op_mj == 100_000_000
    assert drive.e_cap_mj == 1_047_197_551
    assert_in_delta drive.phi_cap_w, 50_000 * :math.pi(), 1.0e-8
    assert quote.rejects == []
    assert quote.physical_mj == drive.e_op_mj
    assert quote.total_mj > quote.physical_mj
    assert quote.total_mj <= c.caster.capacity_j * 1000
    assert drive.e_op_mj >= quote.first_tick_min_mj
  end

  test "独立吸斥、纯阻尼和全关对照按相同 SI 单位还原", %{catalog: c} do
    for {q, b} <- [{0, 0}, {0, 100}, {0.001, 0}, {-27.251, 0}, {3200.125, 0.01}] do
      assert {:ok, bytes} =
               CouplingProgram.compile(c,
                 q_j_kg: q,
                 b_per_s: b,
                 radius_m: 655.35,
                 energy_j: 500_000,
                 size_mm: 200
               )

      assert {:ok, %{unit: unit, drive: drive}} = CouplingProgram.build(c, bytes, {3, 0})
      assert unit == %{q_j_kg: q, b_per_s: b, radius_m: 655.35}
      assert drive.e_op_mj == 500_000_000
    end
  end

  test "拒绝不可表示的值、错误选项和超出首拍或施法者预算的组合", %{catalog: c} do
    for opts <- [
          [],
          [radius_m: 0],
          [radius_m: 655.36],
          [radius_m: 0.001],
          [radius_m: 2, b_per_s: -1],
          [radius_m: 2, b_per_s: 100.01],
          [radius_m: 2, q_j_kg: -32769],
          [radius_m: 2, q_j_kg: 1.0001],
          [radius_m: 2, energy_j: 10_001],
          [radius_m: 2, size_mm: 65_786],
          [radius_m: 2, q: 3]
        ] do
      assert {:error, _} = CouplingProgram.compile(c, opts)
    end

    assert {:error, {:quote_rejected, [%{check: :capacity}]}} =
             CouplingProgram.compile(c, radius_m: 2, q_j_kg: 1, size_mm: 50)

    assert {:error, {:quote_rejected, [%{check: :first_tick}]}} =
             CouplingProgram.compile(c, radius_m: 2, q_j_kg: 1, energy_j: 1)

    assert {:error, {:caster_limit, :energy}} =
             CouplingProgram.compile(c, radius_m: 2, q_j_kg: 1, size_mm: 500, energy_j: 5_000_000)
  end

  test "外来字节仍受挂点边界与报价约束", %{catalog: c} do
    assert {:ok, bytes} = CouplingProgram.compile(c, q_j_kg: 4, b_per_s: 2, radius_m: 2)
    <<prefix::binary-size(28), 67::16, 200::16, tail::binary>> = bytes
    wrong_radius = <<prefix::binary, 67::16, 300::16, tail::binary>>
    assert {:ok, _} = Program.decode_ir(wrong_radius, c)
    assert {:error, :radius_mismatch} = CouplingProgram.build(c, wrong_radius, {0, 0})

    <<header::binary-size(11), 250::16, rest::binary>> = bytes
    too_small = <<header::binary, 50::16, rest::binary>>

    assert {:error, {:quote_rejected, [%{check: :capacity}]}} =
             CouplingProgram.build(c, too_small, {0, 0})

    assert {:error, :invalid_program} = CouplingProgram.build(c, bytes <> <<0>>, {0, 0})
    lamp = Enum.find(c.presets, &(&1.id == "lamp"))
    assert {:error, :unsupported_program} = CouplingProgram.build(c, lamp.program, {1, 0})
  end

  test "目录本身阻止非法槽值和手持锚，直接提交 IR 也不能绕过", %{catalog: c} do
    assert {:ok, bytes} = CouplingProgram.compile(c, radius_m: 2, q_j_kg: 1, b_per_s: 9)
    <<2, 1, 1, 8::16, 0xFF, group::binary>> = bytes
    hand = <<2, 1, 1, 7::16, group::binary>>
    assert {:error, {:signature, _}} = Program.diagnose_ir(hand, c)

    for {offset, value, slot} <- [
          {22, 0, "radius_cm_raw"},
          {26, 1000, "q_milli_raw"},
          {32, 10_001, "b_centi_raw"}
        ] do
      <<head::binary-size(^offset), _::16, tail::binary>> = bytes
      invalid = <<head::binary, value::16, tail::binary>>
      assert {:error, {:out_of_range, ^offset, ^slot, ^value}} = Program.diagnose_ir(invalid, c)
    end
  end

  test "VXPD v7 辉光挂点接受现行 5d69 与完整历史 f49c，显式拒绝缺射程的过渡目录 879e 不抛异常", %{catalog: c} do
    # 构造一份合法 VXPD v7 辉光挂点定义，再分别替换来源摘要核对双入口行为。
    {:ok, glow_ir} = CouplingProgram.indicator_bytes(250, 100, 100_000, <<0>>)
    {:ok, source} = CouplingProgram.authored_glow(c, glow_ir, 100, 100_000)

    def_map = %{
      cells: [],
      children: [],
      macro_cells: [{{0, 0, 0}, 11}],
      mechanism: %{
        parts: [%{id: "hull", role: :dynamic, cells: [{:macro, {0, 0, 0}}]}],
        mounts: [
          %{
            id: "m1",
            part: "hull",
            cell: {:macro, {0, 0, 0}},
            face: 1,
            program: {:glow, 100, 100_000},
            source: source,
            auto_trimmed: false
          }
        ]
      }
    }

    vxpd_current = VoxelRegion.Prefab.encode(def_map)
    assert {:ok, _} = VoxelRegion.Prefab.decode(vxpd_current)

    prev_f49c = Base.decode16!("f49caac7adb263d0cdf90870707dcb8799b25b03ecc2e0cf439ea357f79ae5e4", case: :lower)
    assert {:ok, cat_f49c} = CouplingProgram.authored_catalog(prev_f49c)
    assert cat_f49c.digest == prev_f49c
    vxpd_f49c = :binary.replace(vxpd_current, c.digest, prev_f49c)
    assert {:ok, _} = VoxelRegion.Prefab.decode(vxpd_f49c)

    legacy_879e = Base.decode16!("879e4f6d036a5621c2e0f35138495a3dbed1295daf2557276ff589633aafa7c2", case: :lower)
    assert {:error, :unsupported_catalog} = CouplingProgram.authored_catalog(legacy_879e)
    vxpd_879e = :binary.replace(vxpd_current, c.digest, legacy_879e)
    assert {:error, :invalid_definition} = VoxelRegion.Prefab.decode(vxpd_879e)
  end
end
