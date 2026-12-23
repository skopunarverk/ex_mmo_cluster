defmodule VoxelRegion.MagicP2CTest do
  @moduledoc "只测试：冻结 P2-C 目录增量、入口与纯值步进。"
  use ExUnit.Case, async: true
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}
  @old "596cab4c4a7e174bb35c71e3f8e2dc612ca0283e11ef1ac1b81353c95aeaeb06"
  @site %{ambient_k: 300.0, formation_distance_m: 1.5, emissivity: 0.9, exchange_w_per_m2_k: 10.0}
  setup_all do
    %{c: Catalog.load(Catalog.published_path())}
  end

  test "发布清单连续且除〈遇〉前提外保留原 28 个定义和 25 个预设字节", %{c: c} do
    old = Catalog.load(Application.app_dir(:voxel_region, "priv/magic/#{@old}.json"))
    assert {map_size(c.symbols), map_size(c.reserved), map_size(c.retired)} == {41, 10, 18}
    assert Map.take(c.symbols, Map.keys(old.symbols)) == VoxelRegion.TestSupport.MagicCatalog.expected_symbols(old)
    assert length(old.presets) == 25
    assert Enum.all?([20, 21, 22, 28], &Map.has_key?(c.symbols, &1))

    assert c.signals[12].id == "receive.input_power" and
             c.signals[13].id == "anima.absorbed_power"

    assert Enum.map(7..9, &c.knobs[&1].id) ==
             ~w(receive.enabled anima.enabled anima.activity_power)

    data = Jason.decode!(File.read!(Catalog.published_path()))
    poses = for k <- ~w(symbols signals knobs), s <- data[k], do: s["pose"]

    for p <-
          Enum.map([20, 21, 22, 28], fn i -> Enum.find(data["symbols"], &(&1["index"] == i)) end) ++
            Enum.slice(data["signals"], 12, 2) ++ Enum.slice(data["knobs"], 7, 3) do
      assert length(p["pose"]) == 6 and
               Enum.all?(p["pose"], &(abs(&1) <= 175 and rem(&1, 5) == 0))

      assert Enum.count(poses, &(&1 == p["pose"])) == 1
    end

    assert Enum.take(c.presets, 25) == old.presets

    assert Enum.map(Enum.slice(c.presets, 25, 4), & &1.id) ==
             ~w(sustained_lamp keyed_shield anima_absorb_shield chain_overcharge)

    for p <- c.presets do
      assert {:ok, prog} = Program.diagnose_ir(p.program, c)
      q = Cost.quote_structure(prog, c, @site)
      assert q.rejects == [], "#{p.id} #{inspect(q.rejects)}"
    end
  end

  defp program(c, name) when is_binary(name) do
    raw = Enum.find_value(c.presets, &(&1.id == name && &1.program)) || name
    assert {:ok, prog} = Program.diagnose_ir(raw, c)
    prog
  end

  defp born(c, name) do
    p = program(c, name)
    Structure.new({7, 0}, hd(p.groups), Cost.quote_structure(p, c, @site), 0)
  end

  defp inputs(power),
    do: %{
      net_heat_j: 0.0,
      feed_w: power,
      temperature_k: 300.0,
      cell_heat_capacity_j_per_k: 1.0e6,
      embedded: false,
      neighbors: [],
      fields: [],
      release_doses: [],
      contact: false
    }

  defp knob(id, value),
    do: %Program.Glyph{
      index: 64,
      id: "resp.adjust",
      params: %{"knob_id" => id, "value_raw" => value}
    }

  test "E1 条件入口只匹配给定槽值，非法等级和重复封口拒绝", %{c: c} do
    raw = Jason.decode!(File.read!(Catalog.published_path()))

    change = fn mapping ->
      update_in(raw["symbols"], fn syms ->
        Enum.map(syms, fn
          %{"index" => 21} = sym ->
            sym |> Map.delete("entry") |> Map.put("entry_by_param", mapping)

          other ->
            other
        end)
      end)
    end

    data = change.(%{"throughput_grade" => %{"2" => "charge"}})
    alt = Catalog.decode(Jason.encode!(data))
    assert Cost.quote_structure(program(alt, "sustained_lamp"), alt, @site).entries_charge == 0
    bytes = program(c, "sustained_lamp").bytes
    higher = :binary.replace(bytes, <<21::16, 1>>, <<21::16, 2>>)
    q = Cost.quote_structure(program(alt, higher), alt, @site)
    base = Cost.quote_structure(program(alt, bytes), alt, @site)

    assert q.entries_charge == 1 and q.units == base.units + 1 and
             q.phi_cap_w == base.phi_cap_w * 1.75

    assert_raise ArgumentError, fn ->
      Catalog.decode(Jason.encode!(change.(%{"throughput_grade" => %{"4" => "charge"}})))
    end

    bad =
      update_in(raw["symbols"], fn [s | tail] ->
        [Map.put(s, "seals", ["charge", "charge"]) | tail]
      end)

    assert_raise ArgumentError, fn -> Catalog.decode(Jason.encode!(bad)) end
  end

  test "E1 按槽封口，非法入口与无接收口的内链被拒", %{c: c} do
    assert Cost.quote_structure(program(c, "sustained_lamp"), c, @site).entries_charge == 1
    assert Cost.quote_structure(program(c, "keyed_shield"), c, @site).entries_charge == 0

    assert {:error, _} =
             Program.diagnose_ir(
               Base.decode16!("0201010007000100020000960000000000000002001B17D0001C03E8060000"),
               c
             )

    raw = Jason.decode!(File.read!(Catalog.published_path()))

    for {field, value} <- [
          {"entry", "bad"},
          {"entry_by_param", %{"bad" => %{}}},
          {"seals", ["bad"]},
          {"seals_by_param", %{"level" => %{"2" => "charge"}}}
        ] do
      bad =
        update_in(raw["symbols"], fn syms ->
          Enum.map(syms, fn sym ->
            if sym["index"] == 22, do: Map.put(sym, field, value), else: sym
          end)
        end)

      assert_raise ArgumentError, fn -> Catalog.decode(Jason.encode!(bad)) end
    end
  end

  test "单拍吞吐与容量上限，超额全回流，关闭冷却四拍且耗散 500 J", %{c: c} do
    s = born(c, "sustained_lamp")
    {_, out} = Structure.step(%{s | phi_cap_w: 100}, inputs(300), 1, c)
    assert out.metrics.input_power_w == 100
    assert {:caster_heat, 100_000} in out.requests
    {_, out} = Structure.step(%{s | e_op_mj: s.e_cap_mj - 1}, inputs(300), 1, c)
    assert out.ledger.out.feed_rejected_mj == 149_999
    {off, _} = Structure.respond(s, knob("receive.enabled", 0), c)
    assert off.e_op_mj == s.e_op_mj - 500_000
    assert off.pending_leak_mj == 500_000
    {still, _} = Structure.respond(off, knob("receive.enabled", 1), c)
    assert still == off
    {s, out} = Structure.step(off, inputs(300), 1, c)
    assert out.metrics.input_power_w == 0
    assert {:caster_heat, 150_000} in out.requests
    s = Enum.reduce(2..4, s, fn i, s -> elem(Structure.step(s, inputs(0), i, c), 0) end)
    assert {%{receive_enabled: true}, _} = Structure.respond(s, knob("receive.enabled", 1), c)
  end

  test "吸收按来源累计，容量与同拍吞吐共享，密钥不进公开投影", %{c: c} do
    s = born(c, "anima_absorb_shield")
    {s, 999_999, []} = Structure.absorb(s, 2, 1, 999_999, 0)
    {s, 1, []} = Structure.absorb(s, 2, 3, 1, 0)
    {s, 1, [{:signature_sampled, 2, 1}]} = Structure.absorb(s, 2, 1, 1, 0)
    assert {_, 2, []} = Structure.absorb(%{s | e_op_mj: s.e_cap_mj - 2}, 2, 1, 10, 0)
    assert {_, 0, []} = Structure.absorb(%{s | phi_cap_w: 2000}, 2, 1, 10, 0)
    {_, out} = Structure.step(s, inputs(0), 1, c)
    assert out.metrics.absorbed_power_w == 2000
    {off, _} = Structure.respond(s, knob("anima.enabled", 0), c)
    assert {^off, 0, []} = Structure.absorb(off, 2, 1, 99, 0)
    secret = born(c, "keyed_shield")
    assert {:secret, token} = secret.receive_policy
    assert {:ok, ^secret} = Structure.from_record(Structure.to_record(secret), c)

    assert :binary.match(
             :erlang.term_to_binary(Structure.wire({secret, %{x0: 0.1, x_star: 1.0}})),
             token
           ) == :nomatch

    assert Structure.admits?(secret, 1, %{cid: 1}, false, token)
    refute Structure.admits?(secret, 1, %{cid: 2}, true, nil)
    party = %{secret | receive_policy: :party, caster_party_id: 11}
    assert Structure.admits?(party, 1, %{cid: 2, party_id: 11}, false, nil)
    refute Structure.admits?(party, 1, %{cid: 3}, true, nil)
    open = born(c, "sustained_lamp")
    refute Structure.admits?(open, 1, %{cid: 2}, false, nil)
    assert Structure.admits?(open, 1, %{cid: 2}, true, nil)
  end

  test "吸收读数驱动同拍闭阀，满载后按实际欠账崩解", %{c: c} do
    bytes = program(c, "anima_absorb_shield").bytes
    prefix = binary_part(bytes, 0, byte_size(bytes) - 1)
    rule = <<1, 0, 1, 63::16, 13, 1, 1000::16, 255, 1, 64::16, 8, 0::16, 0>>
    s = born(c, <<prefix::binary, rule::binary>>)
    {s, _, _} = Structure.absorb(s, 2, 1, 1_000_000, 0)
    {_, out} = Structure.step(s, inputs(0), 1, c)
    assert [%{responses: [%{params: %{"knob_id" => "anima.enabled"}}]}] = out.triggered
    s = born(c, "anima_absorb_shield")

    final =
      Enum.reduce_while(1..60, s, fn i, s ->
        {s, accepted, _} = Structure.absorb(s, 2, 1, 100_000_000, 0)
        assert accepted <= 100_000_000 and Structure.load_ratio(s) <= 1
        {s, _} = Structure.step(s, inputs(0), i, c)
        if s.status == :running, do: {:cont, s}, else: {:halt, s}
      end)

    assert final.status == {:terminated, :collapsed}
  end

  test "持续扰乱首拍与 54 的剂量和实付相同，旋钮生效", %{c: c} do
    pulse = program(c, "dispel_pulse")
    bytes = :binary.replace(pulse.bytes, <<54::16>>, <<20::16, 1>>)
    old = born(c, pulse.bytes)
    s = born(c, bytes)
    assert Structure.disruption_field(s, 1.5, 1, c) == Structure.disruption_field(old, 1.5, 1, c)
    {_, out} = Structure.step(s, inputs(0), 1, c)
    assert out.ledger.out.activity_mj == 50_000_000
    {off, _} = Structure.respond(s, knob("anima.enabled", 0), c)
    assert Structure.disruption_field(off, 0, 1, c) == nil
    {low, _} = Structure.respond(s, knob("anima.activity_power", 1000), c)
    assert Structure.disruption_field(low, 1.5, 1, c).env == 0.25
  end
end
