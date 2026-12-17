defmodule VoxelRegion.PrefabV9Test do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.Magic.{CouplingProgram, Thermocouple}
  alias VoxelRegion.Prefab

  test "固定热电偶带可发布的温区三规则和贴面灯" do
    catalog = CouplingProgram.catalog()
    assert {:ok, d} = Thermocouple.definition(catalog, [])
    assert <<"VXPD", 9::little-32, _::binary>> = bytes = Prefab.encode(d)
    assert {:ok, decoded} = Prefab.decode(bytes)
    assert [%{source: %{group: %{rules: [_, _, _]}}}] = decoded.mechanism.mounts
    assert Prefab.encode(decoded) == bytes
  end

  test "拒绝动件、跨种类混装、内部面、重复面和不完整来源" do
    c = CouplingProgram.catalog()
    {:ok, d} = Thermocouple.definition(c)
    [m] = d.mechanism.mounts
    [p] = d.mechanism.parts
    encode = fn mounts -> Prefab.encode(put_in(d.mechanism.mounts, mounts)) end

    assert_raise ArgumentError, fn ->
      Prefab.encode(put_in(d.mechanism.parts, [%{p | role: :dynamic}]))
    end

    for program <- [{:thermal, 1000}, {:coupling, []}, {:glow, 10, 20_000}] do
      assert_raise ArgumentError, fn -> encode.([m, %{m | id: "other", program: program}]) end
    end

    assert_raise ArgumentError, fn -> encode.([Map.delete(m, :source)]) end

    for mounts <- [
          [%{m | face: 2}],
          [%{m | face: 0}],
          [Map.put(m, :auto_trimmed, true)],
          [m, %{m | id: "other"}],
          [%{m | program: {:indicator, 11, 20_000}}],
          [put_in(m.source.digest, <<0::256>>)],
          Enum.map([1, 3, 4, 5, 6], &%{m | face: &1, id: "face#{&1}"})
        ] do
      assert {:error, :invalid_definition} = Prefab.decode(encode.(mounts))
    end

    bytes = encode.([m])

    assert {:error, :invalid_definition} =
             Prefab.decode(binary_part(bytes, 0, byte_size(bytes) - 1))

    assert {:ok, ^bytes} = Prefab.DiskCodec.encode(bytes)
  end

  test "手锚、无质量板、零规则可挂载；装载不一致、过吞吐的主备调光均拒绝" do
    c = CouplingProgram.catalog()

    # 50 mm 半边长、100 mm 半厚，装载 20 kJ。功率目标 100 kW 高于该板的面积吞吐。
    prefix =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 2, 50::16, 50::16, 100::16, 0::16, 1, 16::16, 10::16, 1,
        27::16, 1::4, 2000::12, 0>>

    no_rules = prefix <> <<0>>
    assert {:ok, _} = CouplingProgram.authored_indicator(c, no_rules, 10, 20_000)

    assert {:error, :unsupported_program} =
             CouplingProgram.authored_indicator(c, no_rules, 10, 19_000)

    high = <<64::16, 0, 2::4, 1000::12>>
    timer = <<1, 0, 1, 35::16, 100::16, 255, 1>>

    for responses <- [high <> <<0>>, <<64::16, 12, 1::16, 1>> <> high] do
      assert {:error, :throughput} =
               CouplingProgram.authored_indicator(c, prefix <> timer <> responses, 10, 20_000)
    end
  end

  test "可独立解码的分裂、释放、接触层与组内供能均不得借道指示挂点" do
    c = CouplingProgram.catalog()
    head = <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 0, 150::16, 0::48>>
    glow = <<16::16, 10::16>>
    load = <<27::16, 1::4, 2000::12>>
    plain = head <> <<1>> <> glow <> <<1>> <> load <> <<0>>
    timer = <<1, 0, 1, 35::16, 100::16, 255, 1>>

    for ir <- [
          plain <> timer <> <<45::16, 2, 30, 0>>,
          plain <> timer <> <<44::16, 0>>,
          plain <> timer <> <<64::16, 12, 1::16, 1, 45::16, 2, 30>>,
          head <> <<2>> <> glow <> <<19::16, 1000::16, 10::16, 1, 1>> <> load <> <<0, 0>>,
          head <> <<2>> <> glow <> <<21::16, 1, 2>> <> load <> <<28::16, 10::16, 3, 0, 0>>
        ] do
      assert {:ok, _} = VoxelRegion.Magic.Program.diagnose_ir(ir, c)
      assert {:error, :unsupported_program} = CouplingProgram.authored_indicator(c, ir, 10, 20_000)
    end
  end
end
