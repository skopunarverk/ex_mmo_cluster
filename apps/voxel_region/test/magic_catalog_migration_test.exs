defmodule VoxelRegion.MagicCatalogMigrationTest do
  @moduledoc "只测试离线 v6 抄本转换。两份不可变发布物提供输入和期望字节，不启动 World。"
  use ExUnit.Case, async: true
  alias VoxelRegion.Magic.{Catalog, CatalogMigration}
  alias VoxelRegion.TestSupport.MagicCatalog

  setup_all do
    old = MagicCatalog.old_wave_digest()
    path = Application.app_dir(:voxel_region, "priv/magic/#{old}.json")
    presets = Jason.decode!(File.read!(path))["presets"]
    programs = Map.new(presets, &{&1["id"], Base.decode16!(&1["program_hex"], case: :lower)})

    %{
      old: Base.decode16!(old, case: :lower),
      programs: programs,
      current: Catalog.load(Catalog.published_path())
    }
  end

  test "39 份普通预设只改摘要，6 份远传只移除默认速度", c do
    for p <- Enum.take(c.current.presets, 45) do
      bytes = Map.fetch!(c.programs, p.id)

      action =
        if String.starts_with?(p.id, "remote_"), do: :strip_default_speed, else: :retag_digest

      assert CatalogMigration.migrate_v6_to_v7(%{catalog_digest: c.old, program: bytes}) ==
               {:ok, %{action: action, catalog_digest: c.current.digest, program: p.program}}
    end
  end

  test "自定义 25 m/s 只给候选，保留紧凑度，隐含和非法速度拒绝", c do
    change = fn speed ->
      :binary.replace(
        c.programs["remote_lamp"],
        <<31::16, 40_000::16, 1>>,
        <<31::16, speed::16, 2>>
      )
    end

    migrate = fn bytes ->
      CatalogMigration.migrate_v6_to_v7(%{catalog_digest: c.old, program: bytes})
    end

    lamp = Enum.find(c.current.presets, &(&1.id == "remote_lamp"))
    compact = :binary.replace(lamp.program, <<31::16, 1>>, <<31::16, 2>>)

    assert migrate.(change.(25_000)) ==
             {:review_required,
              %{
                reason: :custom_transmit_speed,
                old_speed_mmps: 25_000,
                candidate_program: compact,
                catalog_digest: c.current.digest
              }}

    assert {:reject, _} = migrate.(change.(9999))
    assert {:reject, _} = migrate.(lamp.program)
    assert {:reject, _} = migrate.(<<2, 1>>)
    assert {:reject, _} = migrate.(:binary.replace(change.(40_000), <<1, 11::16>>, <<0>>))
  end

  test "已迁移无需重复转换，未知目录不猜测", c do
    assert :unchanged =
             CatalogMigration.migrate_v6_to_v7(%{
               catalog_digest: c.current.digest,
               program: hd(c.current.presets).program
             })

    assert {:reject, :unknown_digest} =
             CatalogMigration.migrate_v6_to_v7(%{
               catalog_digest: <<0::256>>,
               program: c.programs["lamp"]
             })
  end
end
