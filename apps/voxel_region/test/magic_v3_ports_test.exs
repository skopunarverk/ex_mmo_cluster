defmodule VoxelRegion.MagicV3PortsTest do
  @moduledoc """
  只测试：魔法 v3 目录 v7、统一端口（`cond.read` / `resp.adjust`）、速率耦合（`cpl.rate`）纯值内核与展示预设。

  - 契约：`docs/10-active/magic/2026-11-28-magic-v3-p2-decision.md`（Catalog v6、18 个 retired 下标拒绝、
    v5 向后兼容、Signal/Knob 解码与签名、端口与速率计价、Structure 冷却/耗散/整数 mJ 闭合/wire 即时反映）。
  - 夹具：正式发布的目录 v7（`Catalog.published_path/0`）与目录 v5（`0387b4aa….json`）；程序字节经真实
    `Program.diagnose_ir/2` 解码，不绕过信任边界。
  """
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}

  @v5_digest "0387b4aa1d25436f6bd76e1c4080f8e09b8afac83303bf2aba8b0aae03c105a3"
  @v5_path Application.app_dir(:voxel_region, "priv/magic/#{@v5_digest}.json")
  @v6_path Catalog.published_path()
  @v6_digest Catalog.published_digest()
  @retired_indices Enum.to_list(37..42) ++ Enum.to_list(46..52) ++ Enum.to_list(55..59)
  @site %{
    ambient_k: 293.15,
    formation_distance_m: 3.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  setup_all do
    v5 = Catalog.load(@v5_path)
    v6 = Catalog.load(@v6_path)
    v6_data = Jason.decode!(File.read!(@v6_path))
    %{v5: v5, v6: v6, v6_data: v6_data}
  end

  test "自身促愈预设仅允许本人锚和生物代谢耦合", c do
    assert %{name: "伤口促愈", program: bytes} = Enum.find(c.v6.presets, &(&1.id == "self_wound_repair"))
    assert {:ok, %{groups: [group]} = program} = Program.diagnose_ir(bytes, c.v6)
    assert group.form_anchor.id == "anchor.body"
    assert [%{id: "cpl.rate", params: %{"block" => "bio_metabolism", "rate_k_bp" => 25_000}}] = group.quality
    quote = Cost.quote_structure(program, c.v6, %{@site | formation_distance_m: 0.0})
    assert quote.rejects == []
    assert quote.life_s > 50 and quote.life_s < 70, "预计促愈寿命为 #{quote.life_s} s"

    assert <<2, 1, 1, 10::16, rest::binary>> = bytes
    assert {:error, {:signature, [%{symbol: "cpl.rate", check: :requires_by_param}]}} =
             Program.diagnose_ir(<<2, 1, 1, 7::16, rest::binary>>, c.v6)

    earthly = :binary.replace(bytes, <<62::16, 3, 25_000::16>>, <<62::16, 0, 25_000::16>>)
    assert {:error, {:signature, violations}} = Program.diagnose_ir(earthly, c.v6)
    assert Enum.any?(violations, &(&1.symbol == "anchor.body" and &1.check == :requires_all))

    slowed = :binary.replace(bytes, <<62::16, 3, 25_000::16>>, <<62::16, 3, 2_500::16>>)
    assert {:error, {:dependent_range, _, "rate_k_bp", 2_500}} = Program.diagnose_ir(slowed, c.v6)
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

  defp base_inputs(overrides \\ []) do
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

  test "目录 v7 加载、digest 校验、0..68 连续无空洞，且 v5 目录保持向后兼容", c do
    assert c.v5.version == 5
    assert Base.encode16(c.v5.digest, case: :lower) == @v5_digest
    assert c.v5.retired == %{}

    assert c.v6.version == 7
    assert Base.encode16(c.v6.digest, case: :lower) == @v6_digest
    assert map_size(c.v6.symbols) == 41
    assert map_size(c.v6.reserved) == 10
    assert map_size(c.v6.retired) == 18
    assert length(@retired_indices) == 18
    assert c.v6.limits.counts.n_rule == 4
    assert c.v6.limits.counts.n_motion == 2
    assert c.v6.symbols[33].id == "move.track"
    assert c.v6.symbols[33].requires_all == ["motion:throw"]
    assert c.v6.symbols[33].provides == ["motion:track"]

    # homing_bolt 预设合法、无数值拒绝且可完整建构。
    assert %{name: "追踪光弹", program: homing_bytes} =
             Enum.find(c.v6.presets, &(&1.id == "homing_bolt"))

    assert {:ok, homing_prog} = Program.diagnose_ir(homing_bytes, c.v6)
    homing_quote = Cost.quote_structure(homing_prog, c.v6, %{@site | formation_distance_m: 0.0})
    assert homing_quote.rejects == []
    assert Cost.staged_failure(homing_quote, 5_000_000_000, c.v6.caster.resolution_omega) == nil

    # 已发布、预留与封存共同覆盖 0..68，无空洞。
    all_indices =
      (Map.keys(c.v6.symbols) ++ Map.keys(c.v6.reserved) ++ Map.keys(c.v6.retired))
      |> Enum.sort()

    assert all_indices == Enum.to_list(0..68)

    # signals 与 knobs 均同时支持 code 与 id 查找。
    assert c.v6.signals[0].id == "load.ratio"
    assert c.v6.signals["thermal.contact"].reading_source == :external
    assert c.v6.knobs[0].id == "glow.power"
    assert c.v6.knobs["rate.k"].min == 2000 and c.v6.knobs["rate.k"].max == 40_000
    assert c.v6.rate_modulation.max_cells == 27

    # 全部 10 个 P1 预设字节在 v6 中逐位不变。
    v5_presets = Map.new(c.v5.presets, &{&1.id, &1.program})
    v6_presets = Map.new(c.v6.presets, &{&1.id, &1.program})
    for {id, bytes} <- v5_presets, do: assert(v6_presets[id] == bytes, id)
    assert Map.has_key?(v6_presets, "explosion")
    assert Map.has_key?(v6_presets, "sky_pillar")
  end

  test "上方连施保留原有预设字节，受次数、间隔与投掷约束", %{v6: catalog} do
    old_digest = "596cab4c4a7e174bb35c71e3f8e2dc612ca0283e11ef1ac1b81353c95aeaeb06"
    previous = Catalog.load(Application.app_dir(:voxel_region, "priv/magic/#{old_digest}.json"))
    assert Enum.take(catalog.presets, 25) == previous.presets

    preset = fn id -> Enum.find(catalog.presets, &(&1.id == id)).program end
    <<2, 1, 1, 65::16, 16, 50::16, 4500::16, 1400::16, tail::binary>> = preset.("fire_rain")
    wrap = fn n, interval, body ->
      <<2, 1, 1, 65::16, n, interval::16, 4500::16, 1400::16, body::binary>>
    end

    assert {:error, {:out_of_range, _, "count", 17}} =
             Program.diagnose_ir(wrap.(17, 50, tail), catalog)

    assert {:error, {:out_of_range, _, "interval_cs", 24}} =
             Program.diagnose_ir(wrap.(1, 24, tail), catalog)

    <<2, 1, 1, 7::16, lamp::binary>> = preset.("lamp")
    assert {:error, {:signature, [%{symbol: "anchor.volley", check: :requires_all}]}} =
             Program.diagnose_ir(wrap.(1, 25, lamp), catalog)
  end

  test "18 个 retired 下标不进入 symbols，解码器一律按 {:unknown_index, offset, index} 拒绝", c do
    for idx <- @retired_indices do
      refute Map.has_key?(c.v6.symbols, idx)
      # 把 retired 下标放在规则读数位（偏移 29）测试拒绝。
      lamp = Enum.find(c.v6.presets, &(&1.id == "lamp")).program
      bytes = binary_part(lamp, 0, byte_size(lamp) - 1) <> <<1, 0, 1, idx::16, 0, 0>>
      assert {:error, {:unknown_index, 32, ^idx}} = Program.diagnose_ir(bytes, c.v6)
    end
  end

  test "目录 v7 schema 校验：拒绝下标空洞、封存与预留冲突、旋钮冷却不足 200 cs", c do
    gap = update_in(c.v6_data, ["retired_symbols"], &tl/1)
    assert_raise ArgumentError, ~r/reserved_symbols/, fn -> Catalog.decode(Jason.encode!(gap)) end

    short_cd =
      update_in(c.v6_data, ["knobs"], fn knobs ->
        Enum.map(knobs, &if(&1["id"] == "glow.power", do: %{&1 | "cooldown_cs" => 100}, else: &1))
      end)

    assert_raise ArgumentError, ~r/cooldown_cs/, fn -> Catalog.decode(Jason.encode!(short_cd)) end
  end

  test "cpl.rate 解码、唯一块签名检查与对称对数计价（units = 2 + floor(|log2(k)|), precision = 0.5）", c do
    build_rate = fn quality_bytes ->
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 200::16, 0::16, 0::16, 0::16>> <>
        quality_bytes <> <<1, 27::16, dec(50_000)::binary, 0, 0>>
    end

    # 合法不同块（thermal_transport + combustion_chem）通过，相同块重复被 :unique_by 拒绝。
    two_blocks = build_rate.(<<2, 62::16, 0, 10_000::16, 62::16, 1, 40_000::16>>)
    assert {:ok, _} = Program.diagnose_ir(two_blocks, c.v6)

    dup_block = build_rate.(<<2, 62::16, 1, 20_000::16, 62::16, 1, 40_000::16>>)
    assert {:error, {:signature, [%{check: :unique_by, symbol: "cpl.rate"}]}} = Program.diagnose_ir(dup_block, c.v6)

    # 越界倍率（1999 / 40001）被解码器拒绝。
    assert {:error, {:out_of_range, _, "rate_k_bp", 1999}} =
             Program.diagnose_ir(build_rate.(<<1, 62::16, 1, 1999::16>>), c.v6)

    assert {:error, {:out_of_range, _, "rate_k_bp", 40_001}} =
             Program.diagnose_ir(build_rate.(<<1, 62::16, 1, 40_001::16>>), c.v6)

    # 计价核对：form(1) + cpl.rate(2 + floor(|log2(k)|))；precision = 1 + 0.5 = 1.5。
    for {bp, expected_rate_units} <- [{10_000, 2}, {20_000, 3}, {40_000, 4}, {5_000, 3}, {2_500, 4}, {2_000, 4}] do
      {:ok, prog} = Program.diagnose_ir(build_rate.(<<1, 62::16, 1, bp::16>>), c.v6)
      q = Cost.quote_structure(prog, c.v6, @site)
      assert q.units == 1 + expected_rate_units, "bp=#{bp}"
      assert q.precision == 1.5
    end
  end

  test "cond.read 与 resp.adjust：端口参数校验、provider_tags / callable_by 签名与 entries_spoof 计价", c do
    # 基础结构：hand + sphere(200mm, 500g) + cpl.glow(100W) + energy.load(50kJ)
    base =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 200::16, 0::16, 0::16, dec(500)::binary,
        1, 16::16, dec(100)::binary, 1, 27::16, dec(50_000)::binary, 0>>

    # 合法：cond.read(load.ratio=0, gt=1, 5000, 0xFF) -> resp.adjust(glow.power=0, 500W)
    good = base <> <<1, 0, 1, 63::16, 0, 1, 5000::16, 0xFF, 1, 64::16, 0, dec(500)::binary, 0>>
    assert {:ok, prog} = Program.diagnose_ir(good, c.v6)
    q = Cost.quote_structure(prog, c.v6, @site)
    assert q.entries_spoof == 0

    # 未知信号码 / 非法算子 / 阈值越界 / 非计时信号写 from_rule
    bad_sig = base <> <<1, 0, 1, 63::16, 99, 1, 5000::16, 0xFF, 1, 44::16, 0>>
    assert {:error, {:unknown_signal, _, 99}} = Program.diagnose_ir(bad_sig, c.v6)

    bad_op = base <> <<1, 0, 1, 63::16, 0, 0, 5000::16, 0xFF, 1, 44::16, 0>>
    assert {:error, {:invalid_signal_op, _, "load.ratio", "trigger"}} = Program.diagnose_ir(bad_op, c.v6)

    bad_thr = base <> <<1, 0, 1, 63::16, 0, 1, 10_001::16, 0xFF, 1, 44::16, 0>>
    assert {:error, {:out_of_range, _, "threshold_raw", 10_001}} = Program.diagnose_ir(bad_thr, c.v6)

    bad_ref = base <> <<1, 0, 1, 63::16, 0, 1, 5000::16, 0, 1, 44::16, 0>>
    assert {:error, {:ref_disabled, _, "from_rule", 0}} = Program.diagnose_ir(bad_ref, c.v6)

    # 缺 provider_tags：未写 cpl.thermal 时读 thermal.contact(2) 或调 thermal.enabled(2) 报 :requires_all
    missing_sig_tag = base <> <<1, 0, 1, 63::16, 2, 0, 0::16, 0xFF, 1, 44::16, 0>>

    assert {:error, {:signature, [%{symbol: "cond.read", check: :requires_all, detail: ["coupling:thermal"]}]}} =
             Program.diagnose_ir(missing_sig_tag, c.v6)

    missing_knob_tag = base <> <<1, 0, 1, 63::16, 0, 1, 5000::16, 0xFF, 1, 64::16, 2, dec(0)::binary, 0>>

    assert {:error, {:signature, [%{symbol: "resp.adjust", check: :requires_all, detail: ["coupling:thermal"]}]}} =
             Program.diagnose_ir(missing_knob_tag, c.v6)

    # bool 旋钮越界（thermal.enabled = 2）与未知旋钮码
    bad_knob_val = base <> <<1, 0, 1, 63::16, 0, 1, 5000::16, 0xFF, 1, 64::16, 2, dec(2)::binary, 0>>
    assert {:error, {:out_of_range, _, "value_raw", 2}} = Program.diagnose_ir(bad_knob_val, c.v6)

    bad_knob_code = base <> <<1, 0, 1, 63::16, 0, 1, 5000::16, 0xFF, 1, 64::16, 77, dec(1)::binary, 0>>
    assert {:error, {:unknown_knob, _, 77}} = Program.diagnose_ir(bad_knob_code, c.v6)

    # callable_by 不含 "rule" 时被签名层拒绝
    caster_only =
      update_in(c.v6_data, ["knobs"], fn knobs ->
        Enum.map(knobs, &if(&1["id"] == "glow.power", do: %{&1 | "callable_by" => ["caster_adjust"]}, else: &1))
      end)
      |> Map.put("presets", [])
      |> Jason.encode!()
      |> Catalog.decode()

    assert {:error, {:signature, [%{symbol: "resp.adjust", check: :callable_by, detail: ["rule"]}]}} =
             Program.diagnose_ir(good, caster_only)

    # 外部读数 thermal.contact 计入 entries_spoof = 1
    with_thermal =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 250::16, 0::16, 0::16, dec(500)::binary,
        1, 15::16, 20_000::16, 1, 1, 27::16, dec(20_000)::binary, 0,
        1, 0, 1, 63::16, 2, 0, 0::16, 0xFF, 1, 44::16, 0>>

    assert {:ok, thermal_prog} = Program.diagnose_ir(with_thermal, c.v6)
    assert Cost.quote_structure(thermal_prog, c.v6, @site).entries_spoof == 1
  end

  test "Structure 纯值运行期：resp.adjust 非终止、500 J 耗散严格守恒、2 s 防振荡冷却与持久化往返", c do
    # 规则 0：load.ratio > 1 bp -> resp.adjust(glow.power, 5000 W)
    bytes =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 300::16, 0::16, 0::16, 0::16,
        2, 16::16, dec(100)::binary, 62::16, 1, 20_000::16,
        1, 27::16, dec(100_000)::binary, 0,
        1, 0, 1, 63::16, 0, 1, 1::16, 0xFF, 1, 64::16, 0, dec(5_000)::binary, 0>>

    {:ok, %Program{groups: [group]} = prog} = Program.diagnose_ir(bytes, c.v6)
    q = Cost.quote_structure(prog, c.v6, @site)
    s0 = Structure.new({10, 0}, group, q, 0)
    assert s0.rate_mods == %{combustion_chem: 20_000}

    {s1, out1} = Structure.step(s0, base_inputs(), 1, c.v6)
    assert_closed(out1)
    assert [%{responses: [adjust_glyph]}] = out1.triggered

    # 第 1 拍触发 resp.adjust：非终止、扣 500 J 进 pending_leak、glow_w 变 5000 W、设冷却到 tick 1 + 4 = 5。
    {s1_adj, adj_out} = Structure.respond(s1, adjust_glyph, c.v6)
    assert_closed(adj_out)
    assert s1_adj.status == :running
    assert s1_adj.glow_w == 5_000
    assert s1.e_op_mj - s1_adj.e_op_mj == 500_000
    assert s1_adj.pending_leak_mj - s1.pending_leak_mj == 500_000
    assert s1_adj.knob_cooldowns["glow.power"] == 5

    # wire 同拍立即反映新 glow_w（5000 W）。
    assert Structure.wire({s1_adj, out1}).glow_w == 5_000.0

    # 冷却期内（tick 1..4）再次调 resp.adjust：零耗散、零修改。
    re_glyph = %{adjust_glyph | params: Map.put(adjust_glyph.params, "value_raw", 200)}
    {s1_cd, cd_out} = Structure.respond(s1_adj, re_glyph, c.v6)
    assert_closed(cd_out)
    assert s1_cd == s1_adj

    # 推进到 tick 5（冷却期满）：再次调用成功生效。
    s5 =
      Enum.reduce(2..5, s1_adj, fn tick, acc ->
        {next, step_out} = Structure.step(acc, base_inputs(), tick, c.v6)
        assert_closed(step_out)
        next
      end)

    {s5_adj, adj_out5} = Structure.respond(s5, re_glyph, c.v6)
    assert_closed(adj_out5)
    assert s5_adj.glow_w == 200
    assert s5_adj.knob_cooldowns["glow.power"] == 9

    # v6 记录持久化往返 + 旧版 22 键 v5 记录向后兼容恢复。
    rec = Structure.to_record(s5_adj)
    assert {:ok, ^s5_adj} = Structure.from_record(rec, c.v6)

    v5_lamp_bytes = Enum.find(c.v5.presets, &(&1.id == "lamp")).program
    {:ok, %Program{groups: [lamp_grp]} = lamp_prog} = Program.decode_ir(v5_lamp_bytes, c.v5)
    lamp_s = Structure.new({1, 0}, lamp_grp, Cost.quote_structure(lamp_prog, c.v5, @site), 0)
    legacy_rec =
      Structure.to_record(lamp_s)
      |> Map.drop([
        :rate_mods,
        :knob_cooldowns,
        :thermal_enabled,
        :contact_layer,
        :failed_segments,
        :hinge,
        :cold_port,
        :vent,
        :harvest_enabled,
        :memos,
        :glow_capable
      ])
    assert {:ok, ^lamp_s} = Structure.from_record(legacy_rec, c.v5)
  end

  test "展示预设 explosion（爆裂）与 sky_pillar（天火柱）：零 rejects、复杂度 ≤ 16、造价 ≤ 4.8 MJ，且天火柱纯值模拟闭环", c do
    for id <- ~w(explosion sky_pillar) do
      preset = Enum.find(c.v6.presets, &(&1.id == id))
      assert preset != nil
      {:ok, prog} = Program.diagnose_ir(preset.program, c.v6)
      q = Cost.quote_structure(prog, c.v6, @site)
      assert q.rejects == [], "#{id}: #{inspect(q.rejects)}"
      assert q.units * q.precision <= 16.0, "#{id} complexity=#{q.units * q.precision}"
      assert q.total_mj <= 4_800_000_000, "#{id} total_mj=#{q.total_mj}"
      assert q.x0 <= 1.0, "#{id} x0=#{q.x0}"
    end

    # 天火柱纯值模拟：第 3 拍（1.5 s）亮斑 40 kW -> 400 kW，随后自然燃尽以 :exhausted 消散（无末尾引爆）。
    sky = Enum.find(c.v6.presets, &(&1.id == "sky_pillar"))
    {:ok, %Program{groups: [group]} = prog} = Program.diagnose_ir(sky.program, c.v6)
    q = Cost.quote_structure(prog, c.v6, @site)
    s = Structure.new({20, 0}, group, q, 0)
    assert s.glow_w == 40_000
    assert s.rate_mods == %{combustion_chem: 40_000}

    {s, triggered_at_3} =
      Enum.reduce(1..3, {s, nil}, fn tick, {acc, _} ->
        {stepped, out} = Structure.step(acc, base_inputs(), tick, c.v6)
        assert_closed(out)

        case out.triggered do
          [] ->
            {stepped, nil}

          [%{responses: [resp]}] ->
            {after_resp, r_out} = Structure.respond(stepped, resp, c.v6)
            assert_closed(r_out)
            {after_resp, {tick, Structure.wire({after_resp, out})}}
        end
      end)

    assert {3, wire3} = triggered_at_3
    assert s.status == :running
    assert s.glow_w == 400_000
    assert wire3.glow_w == 400_000.0

    {final, ended_tick} =
      Enum.reduce_while(4..12, {s, nil}, fn tick, {acc, _} ->
        {stepped, out} = Structure.step(acc, base_inputs(), tick, c.v6)
        assert_closed(out)
        assert out.triggered == []

        case stepped.status do
          {:terminated, _} -> {:halt, {stepped, tick}}
          _ -> {:cont, {stepped, nil}}
        end
      end)

    assert ended_tick in 6..10
    assert final.status == {:terminated, :exhausted}
  end

  test "施法者远程调色只付一次 50 J，复用同一冷却与增量刷新", %{v6: c} do
    %{program: bytes} = Enum.find(c.presets, &(&1.id == "lamp"))
    {:ok, %{groups: [group]} = program} = Program.diagnose_ir(bytes, c)
    quote = Cost.quote_structure(program, c, @site)
    lamp = Structure.new({42, 0}, group, quote, 0)
    wire = Structure.wire({lamp, quote})
    {:ok, adj} = Program.diagnose_ir(<<2, 0, 1, 1::16, 0, 12, 0xFA1::16>>, c)
    assert Cost.quote_structure(adj, c, @site).physical_mj == 50_000
    assert {:ok, next, out} = Structure.caster_adjust(lamp, adj.action, c)
    assert_closed(out)
    assert next.e_op_mj == lamp.e_op_mj
    assert Structure.refresh_wire(next, wire, c).glow_color == 0xFA1
    assert {:error, :knob_cooldown} = Structure.caster_adjust(next, adj.action, c)
  end

  test "独立测温与调色覆盖闭区间、每拍冷却、50 J 全额扣费与旧记录迁移", %{v6: c} do
    alias VoxelRegion.Magic.Thermocouple

    assert {:ok, bytes} =
             Thermocouple.indicator_ir(c,
               min_k: 290.1,
               max_k: 320.2,
               below_rgb12: 0,
               in_range_rgb12: 0xFFF,
               above_rgb12: 0x28F
             )

    assert {:ok, %{groups: [group]} = prog} = Program.diagnose_ir(bytes, c)
    s = Structure.new({1, 0}, group, Cost.quote_structure(prog, c, @site), 0)
    assert s.c_th_j_per_k == nil
    assert {:ok, ^s} = Structure.from_record(Map.delete(Structure.to_record(s), :glow_color), c)

    assert {:error, {:invalid_structure_record, :glow_color}} =
             Structure.from_record(Map.put(Structure.to_record(s), :glow_color, 4096), c)

    Enum.reduce([{290.05, 0xFFF}, {320.25, 0x28F}, {320.2, 0xFFF}, {290.0, 0}], s, fn {k, color},
                                                                                      prev ->
      tick = prev.last_tick + 1
      {stepped, out} = Structure.step(prev, base_inputs(temperature_k: k), tick, c)
      assert_closed(out)
      assert [%{responses: [glyph]}] = out.triggered
      {next, receipt} = Structure.respond(stepped, glyph, c)
      assert_closed(receipt)
      assert next.glow_color == color
      assert Structure.wire({next, out}).glow_color == color
      assert stepped.e_op_mj - next.e_op_mj == 50_000
      assert next.pending_leak_mj - stepped.pending_leak_mj == 50_000
      assert {^next, _} = Structure.respond(next, glyph, c)
      assert {:ok, ^next} = Structure.from_record(Structure.to_record(next), c)
      next
    end)
  end

  defp sensor(c, opts) do
    {:ok, ir} = VoxelRegion.Magic.Thermocouple.indicator_ir(c, opts)
    {:ok, %{groups: [group]} = prog} = Program.diagnose_ir(ir, c)
    Structure.new({42, 0}, group, Cost.quote_structure(prog, c, @site), 0)
  end

  test "全量程、量程端点和单点闭区间均只有一个目标色", %{v6: c} do
    for {a, b, k, color} <- [
          {0, 6553.5, 0, 0x2E4},
          {0, 6553.5, 6553.5, 0x2E4},
          {0, 0, 0, 0x2E4},
          {0, 0, 0.1, 0xFA1},
          {6553.5, 6553.5, 6553.4, 0xF22},
          {6553.5, 6553.5, 6553.5, 0x2E4},
          {300, 300, 300, 0x2E4}
        ] do
      s = sensor(c, min_k: a, max_k: b)
      {_, out} = Structure.step(s, base_inputs(temperature_k: k, local_temperature_k: 293.15), 1, c)
      assert [%{responses: [%{params: %{"value_raw" => ^color}}]}] = out.triggered
    end
  end

  test "事件缺温绝不伪造低温或消费比较边沿，真实零度仍可触发", %{v6: c} do
    s = sensor(c, [])
    assert {^s, []} = Structure.evaluate_rules(s, %{contact: true}, 1, c)
    {hot, [_]} = Structure.evaluate_rules(s, %{contact: false, env_temperature_dk: 16000}, 1, c)
    assert {^hot, []} = Structure.evaluate_rules(hot, %{contact: true}, 2, c)

    assert {_, [%{rule: 0}]} =
             Structure.evaluate_rules(hot, %{contact: true, env_temperature_dk: 0}, 2, c)
  end

  test "加载时拒绝未知信号、禁用算子、越界读数与主备响应的非法旋钮", %{v6: c} do
    rec = Structure.to_record(sensor(c, []))
    [rule | rest] = rec.rules
    [r] = rule.readings
    [g] = rule.responses

    bad_readings =
      for bad <- [
            %{r | signal: "env.missing"},
            %{r | op: :trigger},
            %{r | threshold: 65536},
            %{r | signal: "fold.state", op: :eq, threshold: 2}
          ],
          do: %{rule | readings: [bad]}

    bad_responses =
      for patch <- [
            %{"knob_id" => "missing"},
            %{"knob" => 0},
            %{"value_raw" => 4096},
            %{"value_raw" => -1},
            %{"value_raw" => 1.5},
            %{"knob_id" => "glow.power", "knob" => 0, "value_raw" => 4097}
          ],
          backup <- [true, false] do
        bad = %{g | params: Map.merge(g.params, patch)}

        if backup,
          do: %{rule | backup: :unmet, backup_response: bad},
          else: %{rule | responses: [bad]}
      end

    for invalid <- bad_readings ++ bad_responses do
      assert {:error, {:invalid_structure_record, :rules}} =
               Structure.from_record(%{rec | rules: [invalid | rest]}, c)
    end
  end

  test "恢复时拒绝目录合法但纯灯不具备的干预旋钮与热读数", %{v6: c} do
    record = Structure.to_record(sensor(c, []))
    [rule | rest] = record.rules
    [g] = rule.responses
    [r] = rule.readings
    # 旋钮 9 的槽和数值均合法，灯没有 cpl.anima 的干预活动。
    adjust = %{g | params: %{"knob" => 9, "knob_id" => "anima.activity_power", "value_raw" => 1000}}
    assert %Program.Glyph{} = Program.restore_response(adjust, c)
    for invalid <- [
          %{rule | responses: [adjust]},
          %{rule | backup: :unmet, backup_response: adjust},
          %{rule | readings: [%{r | signal: "thermal.heat_in", threshold: 1}]},
          %{rule | readings: [%{r | signal: "anima.absorbed_power", threshold: 1}]}
        ] do
      assert {:error, {:invalid_structure_record, :rules}} =
               Structure.from_record(%{record | rules: [invalid | rest]}, c)
    end
  end
end
