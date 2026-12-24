defmodule VoxelRegion.MagicP2DTest do
  @moduledoc "只测试，冻结目录增量与光感、折叠核的纯值契约。"
  use ExUnit.Case, async: true
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}
  @old "f0a65c1d0a722842ed2f4cc387122ed213e3edbc9a637c2b806b344129b8e8e9"
  @site %{ambient_k: 300.0, formation_distance_m: 1.5, emissivity: 0.9, exchange_w_per_m2_k: 10.0}

  setup_all do
    %{c: Catalog.load(Catalog.published_path())}
  end

  defp program(c, name) do
    assert p = Enum.find(c.presets, &(&1.id == name))
    assert {:ok, prog} = Program.diagnose_ir(p.program, c)
    prog
  end

  defp guardian(c) do
    p = program(c, "folded_guardian")
    q = Cost.quote_structure(p, c, @site)
    {Structure.new({1, 0}, hd(p.groups), q, 0), q}
  end

  defp step(s, c, bp, power \\ 0) do
    Structure.step(
      s,
      %{
        net_heat_j: 0,
        feed_w: power,
        temperature_k: 300,
        cell_heat_capacity_j_per_k: 1000,
        embedded: false,
        neighbors: [],
        fields: [],
        release_doses: [],
        contact: false,
        illuminance_bp: bp
      },
      s.last_tick + 1,
      c
    )
  end

  defp adjust(s, c, k, v) do
    {s, o} =
      Structure.respond(
        s,
        %Program.Glyph{index: 64, id: "resp.adjust", params: %{"knob_id" => k, "value_raw" => v}},
        c
      )

    l = o.ledger
    assert l.stored_before_mj == l.stored_after_mj + Enum.sum(Map.values(l.out))
    {s, l.out}
  end

  test "统一 v6 保留两个发布目录的符号、槽位、端口和预设字节", %{c: c} do
    parents = ~w(
      7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8
      d39a545d70621e3d6940e31c7f3e2d1f35e5d5ac410506362b4a7817f3eb104e
    )

    assert length(c.presets) == 49
    assert c.limits.counts.n_energy == 2
    assert c.limits.counts.n_motion == 2
    assert c.knobs["glow.power"].min == 0
    presets = Map.new(c.presets, &{&1.id, &1.program})

    for digest <- parents do
      old = Catalog.load(Application.app_dir(:voxel_region, "priv/magic/#{digest}.json"))
      assert Base.encode16(old.digest, case: :lower) == digest

      assert Map.take(c.symbols, Map.keys(old.symbols)) ===
               VoxelRegion.TestSupport.MagicCatalog.expected_symbols(old)

      assert c.retired === old.retired
      assert Map.take(c.signals, Map.keys(old.signals)) === old.signals

      for {key, knob} <- old.knobs do
        # P2-D 允许熄灯，只扩展调节下界，未改变发光符号的参数槽。
        expected = if knob.id == "glow.power", do: %{knob | min: 0}, else: knob
        assert Map.fetch!(c.knobs, key) === expected
      end

      for preset <- old.presets, do: assert(Map.fetch!(presets, preset.id) === preset.program)
    end
  end

  test "连续发布，保留原符号和旧预设原始字节，追加光感、折叠与连施构型", %{c: c} do
    old = Catalog.load(Application.app_dir(:voxel_region, "priv/magic/#{@old}.json"))
    assert {map_size(c.symbols), map_size(c.reserved), map_size(c.retired)} == {43, 10, 18}

    assert Enum.sort(Map.keys(c.symbols) ++ Map.keys(c.reserved) ++ Map.keys(c.retired)) ==
             Enum.to_list(0..70)

    assert Map.take(c.symbols, Map.keys(old.symbols)) ==
             VoxelRegion.TestSupport.MagicCatalog.expected_symbols(old)

    assert Enum.take(c.presets, 29) == old.presets
    raw = Jason.decode!(File.read!(Catalog.published_path()))
    poses = for k <- ~w(symbols signals knobs), item <- raw[k], do: item["pose"]

    new_ports =
      Enum.filter(raw["symbols"], &(&1["index"] in [17, 32])) ++
        Enum.take(raw["signals"], -3) ++ Enum.take(raw["knobs"], -3)

    for item <- new_ports do
      pose = item["pose"]
      assert length(pose) == 6 and Enum.all?(pose, &(abs(&1) <= 175 and rem(&1, 5) == 0))
      assert Enum.count(poses, &(&1 == pose)) == 1
    end

    assert Enum.map(Enum.slice(c.presets, 29, 6), & &1.id) ==
             ~w(daylight_lantern door_alarm folded_guardian fire_rain steam_mist sky_lightning)

    assert c.signals[14].id == "appearance.illuminance" and
             c.signals[15].enum == %{0 => "unfolded", 1 => "folded"}

    assert c.knobs[10].id == "appearance.enabled" and
             c.knobs[11].enum == %{0 => "unfold", 1 => "fold"}

    for p <- Enum.drop(c.presets, 29) do
      q = Cost.quote_structure(program(c, p.id), c, @site)
      assert q.rejects == [], inspect(q.rejects)
    end

    raw = program(c, "folded_guardian").bytes

    # n_motion 上限为 2，3 个运动符号仍被拒绝
    assert {:error, _} =
             Program.diagnose_ir(
               :binary.replace(
                 raw,
                 <<1, 32::16, 1, 100::16>>,
                 <<3, 30::16, 1000::16, 32::16, 1, 100::16, 33::16, 120::16>>
               ),
               c
             )
  end

  test "出生热量也受四分之一容量限制，运行底费减至十分之一", %{c: c} do
    {s, q} = guardian(c)
    assert Structure.capacity_mj(s) == div(q.e_cap_mj, 4)
    assert :folded in Structure.wire({s, q}).status
    w = Structure.running_loss_w(s, 0, c)
    assert w > 0
    assert_in_delta w * 10, Structure.running_loss_w(%{s | fold_state: :unfolded}, 0, c), 1.0e-8
    p = program(c, "folded_guardian")
    [g] = p.groups
    [e] = g.energy
    e = put_in(e.params["energy_mj"], div(q.e_cap_mj, 4) - s.e_th_mj + 1)
    bad = Cost.quote_structure(%{p | groups: [%{g | energy: [e]}]}, c, @site)
    assert Enum.any?(bad.rejects, &(&1.check == :capacity))
  end

  test "关闭貌后不再因光触发，调整付费并冷却", %{c: c} do
    {s, _} = guardian(c)
    {dark, _} = step(s, c, 0)
    {off, _} = adjust(dark, c, "appearance.enabled", 0)
    assert dark.e_op_mj - off.e_op_mj == 500_000
    assert off.knob_cooldowns["appearance.enabled"] == dark.last_tick + 4
    assert {^off, _} = adjust(off, c, "appearance.enabled", 1)
    {next, out} = step(off, c, 10000)
    assert out.triggered == [] and next.illuminance_bp == nil
    assert {:ok, ^next} = Structure.from_record(Structure.to_record(next), c)
  end

  test "展开两拍后恢复，回折卸热和超额运转能并清除记忆", %{c: c} do
    {s, q} = guardian(c)
    {opening, _} = adjust(s, c, "fold.state", 0)
    assert s.e_op_mj - opening.e_op_mj == 500_000
    assert opening.knob_cooldowns["fold.state"] == 4
    assert opening.unfold_remaining_ticks == 2
    {mid, _} = step(opening, c, 0)
    assert mid.fold_state == :unfolding
    {open, out} = step(mid, c, 0)
    assert open.fold_state == :unfolded
    refute :folded in Structure.wire({open, out}).status
    cap = div(q.e_cap_mj, 4)
    full = %{open | memos: %{0 => 1}, e_op_mj: cap + 500_013, last_tick: 4}
    {core, o} = adjust(full, c, "fold.state", 1)
    assert core.memos == %{} and core.e_op_mj == cap and core.e_th_mj == 0
    assert o.release_heat_mj + o.release_radiation_mj == 13
    assert o.release_thermal_mj == s.e_th_mj and s.e_th_mj > 0
  end

  test "感光部位按目录计价，非法范围、坏记录和非法配额被拒", %{c: c} do
    raw = program(c, "door_alarm").bytes
    config = <<17::16, 5000::16, 10000::16, 1>>
    change = fn a, o, n -> :binary.replace(raw, config, <<17::16, a::16, o::16, n>>) end

    for bytes <- [change.(10001, 0, 1), change.(0, 10001, 1), change.(0, 0, 0), change.(0, 0, 5)] do
      assert {:error, {:out_of_range, _, _, _}} = Program.diagnose_ir(bytes, c)
    end

    {:ok, multi} = Program.diagnose_ir(change.(0, 0, 4), c)
    q = Cost.quote_structure(multi, c, @site)
    base = Cost.quote_structure(program(c, "door_alarm"), c, @site)
    assert q.units == base.units + 3
    assert_in_delta q.precision, base.precision + 0.3, 1.0e-8

    {s, _} = guardian(c)
    record = Structure.to_record(s)

    assert {:error, {:invalid_structure_record, :fold}} =
             Structure.from_record(%{record | unfold_remaining_ticks: 1}, c)

    assert {:error, {:invalid_structure_record, :appearance}} =
             Structure.from_record(%{record | illuminance_bp: 10001}, c)

    json = Jason.decode!(File.read!(Catalog.published_path()))

    assert_raise ArgumentError, fn ->
      Catalog.decode(Jason.encode!(put_in(json, ["quotas", "folded_per_caster"], 4)))
    end

    legacy = update_in(json, ["quotas"], &Map.delete(&1, "folded_per_caster"))
    assert Catalog.decode(Jason.encode!(legacy)).quotas.folded_per_caster == 3
  end

  test "旧供能记录仍可读，折叠时灯与接收停用，展开后恢复", %{c: c} do
    p = program(c, "sustained_lamp")
    g = hd(p.groups)
    lamp = Structure.new({1, 0}, g, Cost.quote_structure(p, c, @site), 0)
    record = Structure.to_record(lamp)
    refute Map.has_key?(record, :fold_state)
    assert {:ok, ^lamp} = Structure.from_record(record, c)
    {core, _} = adjust(%{lamp | fold: 101}, c, "fold.state", 1)
    assert Structure.emission_w(core) == 0
    {core, out} = step(core, c, 0, 1000)
    assert out.ledger.out.feed_rejected_mj == 500_000
    assert out.ledger.out.light_mj == 0
    {opening, _} = adjust(%{core | last_tick: 4}, c, "fold.state", 0)
    assert opening.unfold_remaining_ticks == 3
    open = Enum.reduce(1..3, opening, fn _, s -> elem(step(s, c, 0), 0) end)
    assert Structure.emission_w(open) == 100
    {_, out} = step(open, c, 0, 1000)
    assert out.ledger.out.feed_rejected_mj == 0
    assert out.ledger.out.light_mj == 50_000
  end
end
