defmodule VoxelRegion.PrefabV7Test do
  use ExUnit.Case, async: true
  @moduletag :t0
  alias VoxelRegion.{CoupledMechanism, Damage, MechanismPower, Prefab, PrefabMechanism}
  alias VoxelRegion.Magic.{Catalog, Cost, CouplingProgram, Program}

  @digest Base.decode16!("7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8",
            case: :lower
          )
  @head <<"VXPD", 7::little-32, 1::little-32, 0::96, 19::little-16, 0::128, 1, 1, "D", 1, 1, 0,
          1>>
  @glow <<1, "L", 0, 1, 0::96, 1, 3000::little-32, 0::64, 123::little-32, 0>>
  @anchor <<2, 1, 1, 8::16, 255, 0, 1, 2::16, 0>>
  @shape <<275::16, 0::48>>
  @quality <<1, 16::16, 123::16>>
  @energy <<1, 27::16, 3000::16>>
  @base @anchor <> @shape <> @quality <> @energy
  @steady @base <> <<0, 0>>
  @rule <<0, 1, 35::16, 51::16, 255, 1, 64::16, 0, 250::16, 0>>
  @timed @base <> <<0, 1>> <> @rule

  defp source(ir, digest \\ @digest), do: <<byte_size(ir)::little-16, digest::binary, ir::binary>>
  defp gold(ir), do: @head <> @glow <> <<4>> <> source(ir)

  test "附锚、非预设半径与功率逐字节保留，按原报价建构，跨拍调光和散解账闭合" do
    bytes = gold(@timed)
    assert {:ok, d} = Prefab.decode(bytes)
    assert Prefab.encode(d) == bytes
    assert {:ok, _, geometry} = Prefab.compile(bytes, %{})

    props =
      Damage.load(
        hd(
          Path.wildcard(
            "../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json"
          )
        )
      )

    assert {:ok, parts} = PrefabMechanism.build(geometry, props, d.mechanism.parts)
    # 此金样属于原始 7903 目录，当前发布目录滚动后仍按冻结的生产字节检查。
    magic = Catalog.load(Path.join(Path.dirname(Catalog.published_path()), Base.encode16(@digest, case: :lower) <> ".json"))

    assert {:error, :stale_magic_catalog} =
             MechanismPower.bind_sources(
               d.mechanism.mounts,
               Catalog.load(CouplingProgram.base_path())
             )

    assert {:ok, mounts} = MechanismPower.bind_sources(d.mechanism.mounts, magic)

    assert {:ok, sim} =
             CoupledMechanism.start(parts, mounts, [], CouplingProgram.catalog(), 500_000_000)

    assert [lamp] = sim.mounts
    assert lamp.drive.e_op_mj == 3_000_000
    assert_in_delta lamp.drive.volume_m3, 4 * :math.pi() * 0.275 ** 3 / 3, 1.0e-9
    assert {:ok, ir} = Program.decode_ir(@timed, magic)

    site = %{
      ambient_k: 293.15,
      formation_distance_m: 3.0,
      emissivity: 0.9,
      exchange_w_per_m2_k: 10.0
    }

    assert sim.power.construction_mj == Cost.quote_structure(ir, magic, site).total_mj

    sim =
      Enum.reduce([123.0, 123.0, 250.0], sim, fn w, s ->
        assert {:ok, next} = CoupledMechanism.tick(s, feed_w: 100_000)
        assert [%{light_w: ^w}] = next.mounts
        assert %{bank_residual_mj: 0, drive_residual_mj: 0} = MechanismPower.summary(next)
        next
      end)

    assert {:ok, stopped} = CoupledMechanism.tick(sim, isolate: ["L"])

    assert %{bank_residual_mj: 0, drive_residual_mj: 0, stored_mj: 0, light_mj: 248_000} =
             MechanismPower.summary(stopped)
  end

  test "同一调到 0 W 的响应只在新目录可用，原始面灯保留旧目录下限" do
    off = @base <> <<0, 1, 0, 1, 35::16, 51::16, 255, 1, 64::16, 0, 0::16, 0>>
    assert {:error, :invalid_definition} = Prefab.decode(gold(off))
    magic = Catalog.load(Catalog.published_path())
    bytes = @head <> @glow <> <<4>> <> source(off, magic.digest)
    assert {:ok, d} = Prefab.decode(bytes)
    assert {:ok, [_]} = MechanismPower.bind_sources(d.mechanism.mounts, magic)
    assert Prefab.encode(d) == bytes
  end

  test "缺省后缀、原始摘要、长度、面与挂点种类不可混用" do
    tag = @head <> @glow <> <<4>>

    mechanical =
      <<1, "L", 0, 1, 0::96, 0, 8000::little-32, -8260::signed-little-32, 2127::little-16,
        65::little-16, 0::32, 1, 0>>

    for data <- [
          tag <> <<0::16>>,
          tag <> source(@steady, <<0::256>>),
          tag <> <<513::little-16, @digest::binary, 0::4104>>,
          tag <> <<30::little-16, @digest::binary>>,
          gold(@steady) <> <<0>>,
          @head <> @glow <> <<0>> <> source(@steady),
          @head <> mechanical <> source(@steady)
        ] do
      assert {:error, :invalid_definition} = Prefab.decode(data)
    end
  end

  test "半径下限仍按真实体积报价，50 mm 球可载 3000 J、不可载 50000 J" do
    small = @anchor <> <<50::16, 0::48>> <> @quality
    assert {:ok, _} = Prefab.decode(gold(small <> @energy <> <<0, 0>>))
    glow = <<1, "L", 0, 1, 0::96, 1, 50_000::little-32, 0::64, 123::little-32, 0, 4>>
    over = small <> <<1, 27::16, 0x21F4::16, 0, 0>>
    assert {:error, :invalid_definition} = Prefab.decode(@head <> glow <> source(over))
  end

  test "拒绝字段伪造、无效槽、错误签名、其他响应、目标超吞吐与试验 IR" do
    {:ok, experimental} = CouplingProgram.compile(CouplingProgram.catalog(), radius_m: 0.4)

    for ir <- [
          experimental,
          @anchor <> @shape <> <<1, 16::16, 100::16>> <> @energy <> <<0, 0>>,
          @anchor <> @shape <> @quality <> <<1, 27::16, 3001::16, 0, 0>>,
          @anchor <> <<250::16, 0::32, 100::16>> <> @quality <> @energy <> <<0, 0>>,
          @anchor <> <<49::16, 0::48>> <> @quality <> @energy <> <<0, 0>>,
          @base <> <<0, 1, 0, 1, 35::16, 51::16, 0, 1, 64::16, 0, 250::16, 0>>,
          @base <> <<0, 1, 0, 1, 35::16, 51::16, 255, 1, 44::16, 0>>,
          @base <> <<0, 1, 0, 1, 35::16, 51::16, 255, 1, 64::16, 0, 0x27D0::16, 0>>
        ] do
      assert {:error, :invalid_definition} = Prefab.decode(gold(ir))
    end
  end

  test "同件多灯可恒亮，只要有定时灯就不能混挂" do
    a = {:micro, {0, 0, 0}}
    b = {:micro, {1, 0, 0}}
    native = %{id: "A", part: "D", program: {:glow, 123, 3000}, cell: a}

    authored =
      %{native | id: "B", cell: b}
      |> Map.merge(%{face: 4, source: %{digest: @digest, bytes: @steady}})

    d = %{
      cells: [{{0, 0, 0}, 19}, {{1, 0, 0}, 19}],
      children: [],
      mechanism: %{
        parts: [%{id: "D", role: :dynamic, cells: [a, b]}],
        mounts: [native, authored]
      }
    }

    assert {:ok, _} = Prefab.decode(Prefab.encode(d))
    other = %{authored | id: "A", cell: a}
    paired = put_in(d, [:mechanism, :mounts], [other, authored])
    assert {:ok, _} = Prefab.decode(Prefab.encode(paired))
    current = Catalog.load(Catalog.published_path())
    mixed = put_in(paired, [:mechanism, :mounts, Access.at(0), :source, :digest], current.digest)
    assert {:error, :invalid_definition} = Prefab.decode(Prefab.encode(mixed))
    timed = put_in(d, [:mechanism, :mounts, Access.at(1), :source, :bytes], @timed)
    assert {:error, :invalid_definition} = Prefab.decode(Prefab.encode(timed))
  end
end
