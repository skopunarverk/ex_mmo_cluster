defmodule VoxelRegion.AuthorCliTest do
  @moduledoc """
  离线公共入口集成测试。仅 VXPL 导出启动临时 World，核对平地与回读场址，不启动数据库或网络。
  魔法目录配置在串行用例结束后恢复，临时文件由各用例清理。
  在 WSL 根目录执行 mix test --no-start apps/voxel_region/test/author_cli_test.exs，
  核对返回值与拒绝原因。进程退出码、标准输出及跨应用预检另经脚本实跑。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.{AuthorCli, ParcelCodec}
  alias VoxelRegion.Magic.{Catalog, Cost, Program}
  @root Path.expand("../../..", __DIR__)

  test "材质身份、物性和作者筛选来自真实目录" do
    assert {:ok, %{materials: rows}} = AuthorCli.run(~w(materials list))

    assert Enum.map(rows, & &1.id) ==
             Enum.map(MmoContracts.VoxelMaterialCatalog.table(), & &1["id"])

    assert {:ok, %{material: stone}} = AuthorCli.run(~w(materials show 11))

    assert %{
             id: 11,
             name: "stone",
             display_name: "Stone",
             density_kg_m3: 2650,
             supports_attachments: true,
             prefab_macro: true,
             prefab_micro: true,
             prefab_attachment: true,
             properties: %{"defense" => 8}
           } = stone

    assert {:ok,
            %{materials: [%{name: "willow_leaves", prefab_macro: true, prefab_micro: false}]}} =
             AuthorCli.run(~w(materials list --filter Willow_Leaves --authorable-only))

    assert {:error, {:unknown_material, 99999}} = AuthorCli.run(~w(materials show 99999))
  end

  test "魔法目录完整、摘要匹配且可编码" do
    catalog = Catalog.load(Catalog.published_path())
    assert {:ok, result} = AuthorCli.run(~w(magic catalog))
    assert result.digest_hex == Catalog.published_digest()
    assert result.version == catalog.version

    assert Enum.map(result.symbols, & &1.id) ==
             Enum.map(Enum.sort(catalog.symbols), fn {_, s} -> s.id end)

    assert Enum.map(result.presets, & &1.id) == Enum.map(catalog.presets, & &1.id)
    assert {:ok, _} = Jason.encode(result)
  end

  @tag :tmp_dir
  test "部署目录优先于内置目录，显式路径优先，合法多组程序显式拒绝报价", %{tmp_dir: dir} do
    original = Application.fetch_env(:voxel_region, :magic_catalog_path)
    path = Path.join(dir, "multi.json")

    on_exit(fn ->
      case original do
        :error -> Application.delete_env(:voxel_region, :magic_catalog_path)
        {:ok, old} -> Application.put_env(:voxel_region, :magic_catalog_path, old)
      end

      File.rm!(path)
    end)

    data = Catalog.published_path() |> File.read!() |> Jason.decode!()
    bytes = data |> put_in(["limits", "counts", "n_grp"], 2) |> Jason.encode!()
    File.write!(path, bytes)
    Application.put_env(:voxel_region, :magic_catalog_path, path)
    assert {:ok, deployed} = AuthorCli.run(~w(magic catalog))
    assert deployed.digest_hex == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    assert {:ok, explicit} =
             AuthorCli.run(["magic", "catalog", "--catalog", Catalog.published_path()])

    assert explicit.digest_hex == Catalog.published_digest()
    assert deployed.digest_hex != explicit.digest_hex
    %{ir_hex: "020101" <> group} = Enum.find(deployed.presets, &(&1.id == "lamp"))

    assert {:error, :multi_group_quote_unsupported} =
             AuthorCli.run(["magic", "validate", "--hex", "020102" <> group <> group])
  end

  @tag :tmp_dir
  test "预设、字节和文件使用相同的结构报价，拒绝坏输入", %{tmp_dir: dir} do
    catalog = Catalog.load(Catalog.published_path())
    lamp = Enum.find(catalog.presets, &(&1.id == "lamp"))
    {:ok, program} = Program.decode_ir(lamp.program, catalog)

    assert {:ok, %{valid: true, quote: quote, site: site} = result} =
             AuthorCli.run(~w(magic validate --preset lamp))

    assert quote == Cost.quote_structure(program, catalog, site)
    assert {:ok, schema} = AuthorCli.run(~w(schema magic_program))

    assert Enum.map(Map.keys(quote), &Atom.to_string/1) --
             Map.keys(schema["$defs"]["quote"]["properties"]) == []

    assert quote.total_mj > 0 and quote.windup_s > 0 and quote.p_maint_w > 0
    assert {:ok, _} = Jason.encode(result)
    hex = Base.encode16(lamp.program)
    file = Path.join(dir, "ir.json")
    on_exit(fn -> File.rm!(file) end)
    File.write!(file, Jason.encode!(%{ir_hex: hex}))
    assert {:ok, ^result} = AuthorCli.run(["magic", "validate", "--file", file])
    assert {:ok, ^result} = AuthorCli.run(["magic", "validate", "--hex", hex])

    for args <- [
          ~w(--hex deadbeef),
          ~w(--hex 020001),
          ~w(--hex zz),
          ~w(--preset absent),
          ~w(--preset absent --preset lamp),
          ~w(--preset lamp --hex 00)
        ] do
      assert {:error, _} = AuthorCli.run(~w(magic validate) ++ args)
    end
  end

  @tag :tmp_dir
  test "离线河渠导出后，渠心格可读回水材质和正水量", %{tmp_dir: dir} do
    path = Path.join(dir, "canal.json")
    out = Path.join(dir, "canal.vxpl")
    on_exit(fn -> File.rm_rf!(dir) end)

    canal = %{
      id: "canal",
      kind: "channel_basin",
      phase_id: "p",
      points_xz: [[2.0, 5.0], [7.0, 5.0]],
      width_m: 2.0,
      bed_y: 1,
      water_y: 2,
      bank_material: 10
    }

    city = Map.merge(plan(), %{bounds_macro_xyz: [[0, 0, 0], [10, 6, 10]], earthworks: [canal]})
    File.write!(path, Jason.encode!(city))
    cmd = ["city-plan", "export-vxpl", path, "--flat-y", "3", "--out", out]
    assert {:ok, _} = AuthorCli.run(cmd)
    assert {:ok, parcel} = ParcelCodec.read_file(out)
    assert {21, _} = parcel.cells[{5, 2, 5}]
    assert Map.fetch!(parcel.liquid_units, {5, 2, 5}) > 0
  end

  @tag :tmp_dir
  test "城规选项按子命令拒绝错误，且不生成文件", %{tmp_dir: dir} do
    path = Path.join(dir, "plan.json")
    out = Path.join(dir, "unexpected")
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(path, Jason.encode!(plan()))

    for sub <- ["compile", "export-vxpl"],
        {args, reason} <- [
          {~w(--site-vxp missing.vxpl), {:unknown_option, "--site-vxp"}},
          {~w(--site-vxpl), {:missing_option_value, "--site-vxpl"}},
          {~w(--flat-y 0 --flat-y 1), {:duplicate_option, "--flat-y"}},
          {~w(--site-vxpl site --flat-y 0), :conflicting_site_options},
          {~w(--flat-mat 11 --site-vxpl site), :conflicting_site_options}
        ] do
      cmd = ["city-plan", sub, path] ++ args ++ ["--out", out]
      assert {:error, ^reason} = AuthorCli.run(cmd)
      refute File.exists?(out)
    end

    assert {:error, {:missing_option_value, "--out"}} =
             AuthorCli.run(["city-plan", "export-vxpl", path, "--out"])

    for cmd <- [["validate", path], ["bulk-fill", path], ["export-override", path, path]] do
      assert {:error, {:unknown_option, "--flat-y"}} =
               AuthorCli.run(["city-plan" | cmd] ++ ["--flat-y", "0", "--out", out])
    end

    refute File.exists?(out)
  end

  defp plan do
    %{
      schema_version: 1,
      plan_id: "test",
      display_name: "试验",
      phases: [%{id: "p", label: "一期", order: 1}],
      bounds_macro_xyz: [[0, 0, 0], [5, 5, 5]],
      geo_anchor: %{
        source_window_m: [5, 5],
        target_world_key: "test",
        target_frame: "world",
        voxim_content_version_hex: "4e3884197a1eb247",
        origin_macro: [0, 0, 0],
        basis_2x2: [[1, 0], [0, 1]],
        elevation_datum: "fixed_y",
        elevation_offset_m: 0
      }
    }
  end

  @tag :tmp_dir
  test "无常驻 World 时按完整平地和指定 VXPL 基面分别导出", %{tmp_dir: dir} do
    path = Path.join(dir, "plan.json")
    first = Path.join(dir, "flat.vxpl")
    second = Path.join(dir, "copy.vxpl")
    on_exit(fn -> for f <- [path, first, second], File.exists?(f), do: File.rm!(f) end)
    File.write!(path, Jason.encode!(plan()))
    cmd = ["city-plan", "export-vxpl", path, "--prefab-dir", dir]

    assert {:ok, %{vxpl_bytes: size}} =
             AuthorCli.run(cmd ++ ["--flat-y", "1", "--flat-mat", "10", "--out", first])

    assert size > 0
    assert {:ok, parcel} = ParcelCodec.read_file(first)
    assert map_size(parcel.cells) == 125
    assert parcel.cells[{1, 1, 1}] == {10, MmoContracts.Voxel.Skins.uniform(10)}
    assert {0, _} = parcel.cells[{1, 2, 1}]
    assert {:ok, _} = AuthorCli.run(cmd ++ ["--site-vxpl", first, "--out", second])
    assert {:ok, copy} = ParcelCodec.read_file(second)
    assert copy.cells == parcel.cells
  end

  @tag :tmp_dir
  test "最小城市总规与不支持的版本", %{tmp_dir: dir} do
    path = Path.join(dir, "plan.json")
    on_exit(fn -> File.rm!(path) end)
    plan = plan()
    File.write!(path, Jason.encode!(plan))
    assert {:ok, %{plan_id: "test"}} = AuthorCli.run(["city-plan", "validate", path])
    File.write!(path, Jason.encode!(%{plan | schema_version: 2}))
    assert {:error, :unsupported_schema_version} = AuthorCli.run(["city-plan", "validate", path])
  end

  test "四份规范可读取，创世字段覆盖 Qinglan，枚举跟随契约源文件" do
    schemas =
      for name <- ~w(city_plan genesis prefab_ops magic_program), into: %{} do
        assert {:ok, %{"$schema" => "https://json-schema.org/draft/2020-12/schema"} = schema} =
                 AuthorCli.run(["schema", name])

        {name, schema}
      end

    assert {:error, {:unknown_schema, "bad"}} = AuthorCli.run(~w(schema bad))

    manifest =
      Path.join(@root, "deploy/genesis/qinglan/genesis.json") |> File.read!() |> Jason.decode!()

    genesis = schemas["genesis"]
    assert genesis["required"] -- Map.keys(manifest) == []
    assert Map.keys(manifest) -- Map.keys(genesis["properties"]) == []
    assert manifest["schema_version"] == genesis["properties"]["schema_version"]["const"]

    assert genesis["$defs"]["zone"]["properties"]["security_tier"]["enum"] ==
             Enum.map(MmoContracts.Sovereignty.security_tiers(), &Atom.to_string/1)

    ops =
      for %{"properties" => %{"op" => op}} <- schemas["prefab_ops"]["$defs"]["operation"]["oneOf"],
          name <- op["enum"] || [op["const"]],
          into: MapSet.new(),
          do: name

    cpp_ops =
      for file <- ~w(Voxel/Prefab/VoxelPrefabDraftOps.cpp VoxelRender/VoxelPrefabEditorApi.cpp),
          source = File.read!(Path.expand("../Voxim/Source/Voxim/#{file}", @root)),
          [_, name] <- Regex.scan(~r/\bName\s*==\s*TEXT\("(\w+)"\)/, source),
          into: MapSet.new(),
          do: name

    assert ops == cpp_ops

    # 枚举是私有常量，只读其字面量，避免在测试中再维护一份名单。
    for {file, fields} <- [
          {"city_plan",
           [
             earthwork_kinds: "earthwork.kind",
             edge_modes: "earthwork.edge_mode",
             node_kinds: "node.kind",
             road_kinds: "road.kind",
             chain_kinds: "chain.kind",
             zones: "district.zone"
           ]},
          {"city_plan/geo_anchor",
           [frames: "anchor.target_frame", datums: "anchor.elevation_datum"]}
        ] do
      source = File.read!(Path.join(@root, "apps/mmo_contracts/lib/mmo_contracts/#{file}.ex"))

      for {key, path} <- fields do
        [_, literal] = Regex.run(~r/@valid_#{key}\s+(\[[^\]]+\])/, source)
        [type, field] = String.split(path, ".")

        assert schemas["city_plan"]["$defs"][type]["properties"][field]["enum"] ==
                 Jason.decode!(literal)
      end
    end
  end
end
