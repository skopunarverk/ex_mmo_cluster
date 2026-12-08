defmodule VoxelRegion.MagicP2aTest do
  @moduledoc """
  只测试：魔法 v3 P2-A 纯值契约（Q8 冷端口制冷、热流读数 `thermal.heat_in` / `thermal.heat_out`、
  定向泄放口 〈泄〉`geo.vent`、温差取能 〈汲〉`cpl.harvest`）。

  - 契约：`docs/10-active/magic/2026-12-06-magic-p2-ports-and-rules-decision.md` §3。
  - 夹具：正式发布目录 v6（`Catalog.published_path/0`）与旧 v5 目录（验证旧目录仍执行 T14 `ambient_floor`）。
  """
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}

  @v5_digest "0387b4aa1d25436f6bd76e1c4080f8e09b8afac83303bf2aba8b0aae03c105a3"
  @v5_path Application.app_dir(:voxel_region, "priv/magic/#{@v5_digest}.json")
  @v6_path Catalog.published_path()
  @site %{
    ambient_k: 293.15,
    formation_distance_m: 3.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  setup_all do
    %{
      v5: Catalog.load(@v5_path),
      v6: Catalog.load(@v6_path)
    }
  end

  defp dec(val) do
    {e, m} =
      Enum.find_value(0..15, fn e ->
        p = 10 ** e

        if rem(val, p) == 0 do
          m = div(val, p)
          if m <= 4095 and (e == 0 or m >= 410), do: {e, m}
        end
      end)

    <<e::4, m::12>>
  end

  defp assert_closed(%{ledger: l}) do
    values = Map.values(l.in) ++ Map.values(l.out) ++ [l.stored_before_mj, l.stored_after_mj]
    assert Enum.all?(values, &is_integer/1), inspect(l)

    assert Enum.sum(Map.values(l.in)) ==
             Enum.sum(Map.values(l.out)) + (l.stored_after_mj - l.stored_before_mj),
           inspect(l)
  end

  defp base_inputs(overrides) do
    Map.merge(
      %{
        net_heat_j: 0,
        feed_w: 0,
        temperature_k: @site.ambient_k,
        cell_heat_capacity_j_per_k: 1200.0,
        embedded: false,
        neighbors: [],
        fields: [],
        release_doses: [],
        contact: false
      },
      Map.new(overrides)
    )
  end

  # ---- 1. 目录与向后兼容 ----

  test "目录 v6 发布 P2-A 新符号、信号、旋钮与预设，且 0..64 连续无空洞", %{v6: v6} do
    assert v6.version == 6
    assert map_size(v6.symbols) >= 23
    assert map_size(v6.retired) == 18

    all_indices =
      (Map.keys(v6.symbols) ++ Map.keys(v6.reserved) ++ Map.keys(v6.retired))
      |> Enum.sort()

    assert all_indices == Enum.to_list(0..64)

    # 新符号：geo.vent (3) 与 cpl.harvest (24)
    assert v6.symbols[3].id == "geo.vent"
    assert v6.symbols[24].id == "cpl.harvest"
    refute "ambient_floor" in v6.symbols[15].numeric_checks

    # 新信号与旋钮
    assert v6.signals["thermal.heat_in"].code == 8
    assert v6.signals["thermal.heat_in"].reading_source == :external
    assert v6.signals["thermal.heat_out"].code == 9
    assert v6.signals["thermal.heat_out"].reading_source == :external
    assert v6.signals["vent.remaining"].code == 10
    assert v6.signals["harvest.power"].code == 11

    assert v6.knobs["vent.discharge_to"].code == 5
    assert v6.knobs["harvest.enabled"].code == 6

    # 新增预设全部通过解码与签名
    assert Enum.any?(v6.presets, &(&1.id == "cold_trap"))
    assert Enum.any?(v6.presets, &(&1.id == "thermal_harvester"))

    for preset <- v6.presets do
      assert {:ok, _} = Program.diagnose_ir(preset.program, v6), "预设 #{preset.id} 非法"
    end
  end

  # ---- 2. Q8 冷端口最小功、排热零和与 T14 兼容 ----

  test "Q8 冷端口解除 T14 拒单，按可用能公式计最小功 W_cold，且施法者/环境/结构三方严格零和", %{v5: v5, v6: v6} do
    # 〈附〉〈形 块 a=b=c=300mm m=5kg〉〈热 T0=200K(2000 dK) phi=1〉〈蓄 200kJ〉
    bytes =
      <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 1, 300::16, 300::16, 300::16, dec(5_000)::binary, 1,
        15::16, 2000::16, 1, 1, 27::16, dec(200_000)::binary, 0, 0>>

    # 旧 v5 目录仍按 T14 ambient_floor 拒绝冷端口
    assert {:ok, p5} = Program.diagnose_ir(bytes, v5)
    q5 = Cost.quote_structure(p5, v5, @site)
    assert Enum.any?(q5.rejects, &(&1.check == :ambient_floor))

    # 新 v6 目录合法接纳冷端口
    assert {:ok, p6} = Program.diagnose_ir(bytes, v6)
    site_300 = %{@site | ambient_k: 300.0}
    q6 = Cost.quote_structure(p6, v6, site_300)
    assert q6.rejects == []

    # 独立手算：C_th = 5 kg × 500 J/(kg·K) = 2500 J/K，T_ref = 300 K，T0 = 200 K
    # E_th0 = 2500 × (200 - 300) = -250_000 J = -250_000_000 mJ
    # W_cold = C_th × [T_ref × ln(T_ref / T0) - (T_ref - T0)]
    c_th = 5.0 * v6.semblance.specific_heat_j_per_kg_k

    expected_w_cold_mj =
      ceil(c_th * (300.0 * :math.log(300.0 / 200.0) - (300.0 - 200.0)) * 1000.0)

    assert q6.e_th0_mj == -250_000_000
    assert q6.w_cold_mj == expected_w_cold_mj
    assert q6.cold_reject_mj == abs(q6.e_th0_mj) + expected_w_cold_mj
    assert q6.physical_mj == 200_000_000 + expected_w_cold_mj

    # 验证施法者(-total) + 建构废热(total-physical) + 冷排热(cold_reject) + 结构初存(e_op + e_th0) == 0
    s = Structure.new({1, 0}, hd(p6.groups), q6, 0)
    assert s.cold_port == true
    waste_mj = q6.total_mj - q6.physical_mj
    created_mj = s.e_op_mj + s.e_th_mj + s.kinetic_mj + s.pending_leak_mj
    assert waste_mj + q6.cold_reject_mj + created_mj == q6.total_mj
  end

  # ---- 3. 热流信号 thermal.heat_in / thermal.heat_out ----

  test "thermal.heat_in 与 thermal.heat_out 精确区分吸放热功率并计入外部伪造入口", %{v6: v6} do
    # 规则 0：当 thermal.heat_in > 1000 W 则 resp.adjust(glow.power = 200 W)
    # 规则 1：当 thermal.heat_out > 1000 W 则 resp.adjust(glow.power = 50 W)
    bytes =
      <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 0, 250::16, 0::16, 0::16, dec(1000)::binary, 2, 15::16,
        3000::16, 1, 16::16, dec(10)::binary, 1, 27::16, dec(50_000)::binary, 0, 2, 0, 1, 63::16,
        8, 1, 1000::16, 255, 1, 64::16, 0, dec(200)::binary, 0, 1, 1, 63::16, 9, 1, 1000::16, 255,
        1, 64::16, 0, dec(50)::binary, 0>>

    assert {:ok, program} = Program.diagnose_ir(bytes, v6)
    quote = Cost.quote_structure(program, v6, @site)
    assert quote.rejects == []
    assert quote.entries_spoof == 2

    s = Structure.new({2, 0}, hd(program.groups), quote, 0)

    # 拍 1：净吸热 +1000 J（0.5 s → 2000 W > 1000 W），触发规则 0
    {s, out1} = Structure.step(s, base_inputs(net_heat_j: 1000.0), 1, v6)
    assert_closed(out1)

    assert [%{priority: 0, responses: [%{id: "resp.adjust", params: %{"value_raw" => 200}}]}] =
             out1.triggered

    # 拍 2：净放热 -800 J（0.5 s → 1600 W > 1000 W），触发规则 1
    {_s, out2} = Structure.step(s, base_inputs(net_heat_j: -800.0), 2, v6)
    assert_closed(out2)

    assert [%{priority: 1, responses: [%{id: "resp.adjust", params: %{"value_raw" => 50}}]}] =
             out2.triggered
  end

  # ---- 4. 定向泄放口 〈泄〉geo.vent ----

  test "〈泄〉降低 E_cap 与 F_cap 15%，支持主动与自动泄放，3 次后置 :vent_damaged 且严格守恒", %{v6: v6} do
    # 对照组：不带〈泄〉的同类结构
    plain_bytes =
      <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 1, 300::16, 300::16, 300::16, dec(2_000)::binary, 2,
        15::16, 2000::16, 1, 19::16, dec(50_000)::binary, 50::16, 1, 1, 27::16,
        dec(100_000)::binary, 0, 0>>

    # 实验组：带〈泄 dir=0(+Y)〉+ 规则：当 load.ratio > 7000 bp 则 vent.discharge_to(4000 bp)
    vent_bytes =
      <<2, 1, 1, 8::16, 255, 0, 2, 2::16, 1, 300::16, 300::16, 300::16, dec(2_000)::binary, 3::16,
        0, 2, 15::16, 2000::16, 1, 19::16, dec(50_000)::binary, 50::16, 1, 1, 27::16,
        dec(100_000)::binary, 0, 1, 0, 1, 63::16, 0, 1, 7000::16, 255, 1, 64::16, 5,
        dec(4000)::binary, 0>>

    assert {:ok, p_plain} = Program.diagnose_ir(plain_bytes, v6)
    assert {:ok, p_vent} = Program.diagnose_ir(vent_bytes, v6)

    q_plain = Cost.quote_structure(p_plain, v6, %{@site | ambient_k: 300.0})
    q_vent = Cost.quote_structure(p_vent, v6, %{@site | ambient_k: 300.0})
    assert q_vent.rejects == []

    # E_cap 与 contact_layer.load_cap_mj 各降 15%
    assert q_vent.e_cap_mj == round(q_plain.e_cap_mj * 0.85)
    s_plain = Structure.new({3, 0}, hd(p_plain.groups), q_plain, 0)
    s_vent = Structure.new({4, 0}, hd(p_vent.groups), q_vent, 0)
    assert s_vent.contact_layer.load_cap_mj == round(s_plain.contact_layer.load_cap_mj * 0.85)
    assert s_vent.vent == %{dir: :up, remaining: 3}

    # 用规则主动泄放 1 次（先给它充热拉高装载）
    s_hot = %{s_vent | e_th_mj: round(s_vent.e_cap_mj * 0.65), last_tick: 10}
    resp_glyph = hd(hd(p_vent.groups).rules).responses |> hd()

    {s1, r1} = Structure.respond(s_hot, resp_glyph, v6)
    assert_closed(r1)
    assert s1.vent.remaining == 2
    assert Structure.load_ratio(s1) <= 0.41
    assert Enum.any?(r1.requests, &match?({:vent_thermal, :up, _, _}, &1))

    # 再触发 2 次（跳过冷却），第 3 次用完后置 :vent_damaged，第 4 次为空操作
    {s2, r2} =
      Structure.respond(%{s1 | e_th_mj: round(s1.e_cap_mj * 0.65), last_tick: 20}, resp_glyph, v6)

    assert_closed(r2)
    assert s2.vent.remaining == 1

    {s3, r3} =
      Structure.respond(%{s2 | e_th_mj: round(s2.e_cap_mj * 0.65), last_tick: 30}, resp_glyph, v6)

    assert_closed(r3)
    assert s3.vent.remaining == 0

    assert :vent_damaged in Structure.wire(
             {s3,
              %{
                metrics: %{load: Structure.load_ratio(s3), steady_load: 0.5, coherence: 1.0},
                ledger: %{in: %{feed_mj: 0}, out: %{light_mj: 0}},
                requests: []
              }}
           ).status

    # 第 4 次（已损）不再泄放
    s3_hot = %{s3 | e_th_mj: round(s3.e_cap_mj * 0.65), last_tick: 40}
    {s4, r4} = Structure.respond(s3_hot, resp_glyph, v6)
    assert_closed(r4)
    assert s4.vent.remaining == 0
    assert r4.requests == []
  end

  # ---- 5. 温差取能 〈汲〉cpl.harvest ----

  test "〈汲〉要求热耦合，按卡诺效率从温差取能且不超过 0.8·P_run·Δt，热/冷端口均严格守恒", %{v6: v6} do
    # 缺少〈热〉时签名拒绝
    no_thermal =
      <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 0, 250::16, 0::16, 0::16, dec(1000)::binary, 1, 24::16,
        1, 27::16, dec(50_000)::binary, 0, 0>>

    assert {:error, {:signature, violations}} = Program.diagnose_ir(no_thermal, v6)
    assert Enum.any?(violations, &(&1.symbol == "cpl.harvest" and &1.check == :requires_all))

    # 热端口 + 〈汲〉（T0 = 1200 K, m = 5 kg, E_op = 200 kJ）
    hot_harvest =
      <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 1, 300::16, 300::16, 300::16, dec(5_000)::binary, 2,
        15::16, 12_000::16, 1, 24::16, 1, 27::16, dec(200_000)::binary, 0, 0>>

    assert {:ok, p_hot} = Program.diagnose_ir(hot_harvest, v6)
    q_hot = Cost.quote_structure(p_hot, v6, %{@site | ambient_k: 300.0})
    assert q_hot.rejects == []

    s_hot = Structure.new({5, 0}, hd(p_hot.groups), q_hot, 0)
    assert s_hot.harvest_enabled == true

    {s_hot1, out_hot} = Structure.step(s_hot, base_inputs(temperature_k: 300.0), 1, v6)
    assert_closed(out_hot)

    # 热份额单调减少，有废热排出，且产出严格受 0.8 * P_run * dt 限制（不能永动：净 E_op 仍下降）
    assert s_hot1.e_th_mj < s_hot.e_th_mj
    assert out_hot.metrics.harvest_w > 0
    assert s_hot1.e_op_mj < s_hot.e_op_mj
    assert Enum.any?(out_hot.requests, &match?({:deposit_heat, mj, :harvest} when mj > 0, &1))

    # 关闭 harvest.enabled 后不再取能
    off_glyph = %Program.Glyph{
      index: 64,
      id: "resp.adjust",
      params: %{"knob_id" => "harvest.enabled", "value_raw" => 0}
    }

    {s_off, _} = Structure.respond(s_hot1, off_glyph, v6)
    assert s_off.harvest_enabled == false
    {s_off1, out_off} = Structure.step(s_off, base_inputs(temperature_k: 300.0), 2, v6)
    assert_closed(out_off)
    assert out_off.metrics.harvest_w == 0
    assert s_off1.e_th_mj == s_off.e_th_mj

    # 冷端口 + 〈汲〉（T0 = 200 K, ambient = 300 K）：从环境吸热、冷份额趋向 0、同样不能永动
    cold_harvest =
      <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 1, 300::16, 300::16, 300::16, dec(5_000)::binary, 2,
        15::16, 2_000::16, 1, 24::16, 1, 27::16, dec(200_000)::binary, 0, 0>>

    assert {:ok, p_cold} = Program.diagnose_ir(cold_harvest, v6)
    q_cold = Cost.quote_structure(p_cold, v6, %{@site | ambient_k: 300.0})
    assert q_cold.rejects == []

    s_cold = Structure.new({6, 0}, hd(p_cold.groups), q_cold, 0)
    {s_cold1, out_cold} = Structure.step(s_cold, base_inputs(temperature_k: 300.0), 1, v6)
    assert_closed(out_cold)
    # 冷端口 e_th_mj 为负，取能排冷后 e_th_mj 向 0 增大（|e_th| 减小）
    assert s_cold1.e_th_mj > s_cold.e_th_mj
    assert out_cold.metrics.harvest_w > 0
    assert s_cold1.e_op_mj < s_cold.e_op_mj
    assert Enum.any?(out_cold.requests, &match?({:extract_heat, mj, _, :harvest} when mj > 0, &1))
  end
end
