defmodule VoxelRegion.PrefabV8Test do
  # 只测试。手排单微格固定热板，验证生产目录、报价与落盘身份，不启动 World。
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.{MechanismPower, Prefab}
  alias VoxelRegion.Prefab.DiskCodec
  alias VoxelRegion.Magic.Program

  @digest Base.decode16!("7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8",
            case: :lower
          )
  @scorch Base.decode16!("0201010008ff000100020000fa00000000029401000f3a980101001b15dc0000",
            case: :lower
          )
  @id Base.decode16!("7c37021cbbd638ab60cde70d1ffbacba1822714887c3e5ee2de86134e8fe4045",
        case: :lower
      )
  @head <<"VXPD", 8::little-32, 1::little-32, 0::96, 11::little-16, 0::128, 1, 5, "part1", 0, 1,
          0, 1>>
  @mount <<6, "mount1", 0, 1, 0::96, 2, 15_000::little-32, 0::96, 0, 4>>
  @gold @head <> @mount <> <<32::little-16>> <> @digest <> @scorch

  test "单石 +Y 热板保留生产灼点、储能与总报价，按原字节寻址和落盘" do
    assert {:ok, @id, geometry} = Prefab.compile(@gold, %{})
    d = geometry.definition
    assert [%{id: "part1", role: :fixed}] = d.mechanism.parts

    assert [
             %{
               program: {:thermal, 15_000},
               cell: {:micro, {0, 0, 0}},
               face: 4,
               auto_trimmed: false,
               source: %{
                 digest: @digest,
                 bytes: @scorch,
                 program: %Program{bytes: @scorch, groups: [group]},
                 group: group,
                 quote: %{total_mj: 421_664_404, e_th0_mj: 398_244_000}
               }
             }
           ] = d.mechanism.mounts

    assert Prefab.encode(d) == @gold
    assert {:ok, @gold} = DiskCodec.encode(@gold)
  end

  @volley_digest Base.decode16!("000dd48c1c0bd6001d4fe0d93803020783c2e3422b9f8045d988716d200b44d2",
                case: :lower
              )

  test "三份生产目录保留各自热板身份，发布只接受当前激活的摘要" do
    current = VoxelRegion.Magic.Catalog.load(VoxelRegion.Magic.Catalog.published_path())
    assert {:ok, old} = Prefab.decode(@gold)

    assert {:error, :stale_magic_catalog} =
             MechanismPower.bind_sources(old.mechanism.mounts, current)

    for {face, sha} <- [
          {4, "b8a3f7f6e8e7c66b0fc4f4f863a6ed6e658bb69cad7affc1497270c2b29f11ca"},
          {5, "989f00c740d4b47cd24c1210f63704b051241f69347d4c9bbcca744252189c10"}
        ] do
      bytes = @gold |> replace(92, <<face>>) |> replace(95, @volley_digest)
      id = Base.decode16!(sha, case: :lower)
      assert {:ok, ^id, %{mechanism: mech} = defn} = Prefab.runtime_input(bytes)
      assert Prefab.encode(defn) == bytes
      assert {:error, :stale_magic_catalog} = MechanismPower.bind_sources(mech.mounts, current)

      active = replace(bytes, 95, current.digest)
      assert {:ok, active_id, %{mechanism: active_mech} = definition} = Prefab.runtime_input(active)
      assert active_id == :crypto.hash(:sha256, active)
      assert Prefab.encode(definition) == active
      assert {:ok, [mount]} = MechanismPower.bind_sources(active_mech.mounts, current)
      assert mount.source.bytes == @scorch
      assert mount.source.quote.e_th0_mj == 398_244_000
      assert mount.source.quote.total_mj == 421_664_404
    end
  end

  test "手锚热术按量化的环境温度计价，零显热、冷源和超容均拒绝" do
    <<2, 1, 1, 8::16, 255, tail::binary>> = @scorch
    hand = <<2, 1, 1, 7::16, tail::binary>>
    # 293.15 K 量化为 2932 dK。660 g、500 J/(kg·K) 的热容升温 0.1 K 需要 33 J。
    warm = replace(hand, 21, <<2933::16>>)
    assert {:ok, d} = Prefab.decode(frame(warm))
    assert [%{source: %{bytes: ^warm, quote: %{e_th0_mj: 33_000}}}] = d.mechanism.mounts

    for ir <- [
          replace(hand, 21, <<2932::16>>),
          replace(hand, 21, <<2900::16>>),
          replace(@scorch, 11, <<50::16>>)
        ] do
      assert {:error, :invalid_definition} = Prefab.decode(frame(ir))
    end
  end

  test "拒绝无质量、引用、多组、混合性质、运动或响应" do
    <<_::24, group::binary>> = @scorch
    <<shape::binary-size(19), 1, heat::binary-size(5), load::binary-size(5), 0, 0>> = @scorch
    dual = shape <> <<2>> <> heat <> <<16::16, 100::16>> <> load <> <<0, 0>>
    single = shape <> <<1>> <> heat <> load

    for ir <- [
          replace(@scorch, 17, <<0::16>>),
          replace(@scorch, 5, <<0>>),
          <<2, 1, 2, group::binary, group::binary>>,
          dual,
          single <> <<1, 30::16, 12_000::16, 0>>,
          single <> <<0, 1, 0, 1, 35::16, 100::16, 255, 1, 44::16, 0>>
        ] do
      assert {:error, :invalid_definition} = Prefab.decode(frame(ir))
    end
  end

  test "拒绝冒用版本、动件、伪造字段、零面、缺失或截断的术式和错误目录" do
    # 挂点 T 在偏移 60，T+14 开始为种类、储能、q、b、半径、光功率、自动配平、面。
    for {offset, value} <- [
          {4, 7}, {49, 1}, {74, 1}, {75, 1}, {79, 1}, {83, 1}, {85, 1}, {87, 1},
          {91, 1}, {92, 0}, {92, 7}, {93, 31}, {95, 0}
        ] do
      assert {:error, :invalid_definition} = Prefab.decode(replace(@gold, offset, <<value>>))
    end

    for bytes <- [
          replace(@head, 52, <<0>>),
          @head <> @mount <> <<0::16>>,
          binary_part(@gold, 0, 158),
          @gold <> <<0>>
        ] do
      assert {:error, :invalid_definition} = Prefab.decode(bytes)
    end
  end

  test "可多固定件，挂点面须外露且整板仅允许一个热术" do
    a = {:micro, {0, 0, 0}}
    b = {:micro, {0, 1, 0}}
    source = %{digest: @digest, bytes: @scorch}
    lower = %{id: "L", part: "A", cell: a, face: 3, program: {:thermal, 15_000}, source: source}
    upper = %{lower | id: "U", part: "B", cell: b, face: 4}
    parts = [%{id: "A", role: :fixed, cells: [a]}, %{id: "B", role: :fixed, cells: [b]}]

    board = fn mounts ->
      Prefab.encode(%{
        cells: [{{0, 0, 0}, 11}, {{0, 1, 0}, 11}],
        children: [],
        mechanism: %{parts: parts, mounts: mounts}
      })
    end

    assert {:ok, _} = Prefab.decode(board.([lower]))
    assert {:error, :invalid_definition} = Prefab.decode(board.([%{lower | face: 4}]))
    assert {:error, :invalid_definition} = Prefab.decode(board.([lower, upper]))
    assert {:error, :invalid_definition} = Prefab.decode(board.([]))
  end

  defp frame(ir), do: @head <> @mount <> <<byte_size(ir)::little-16>> <> @digest <> ir

  defp replace(data, offset, bytes) do
    count = byte_size(bytes)
    <<prefix::binary-size(^offset), _::binary-size(^count), tail::binary>> = data
    prefix <> bytes <> tail
  end
end
