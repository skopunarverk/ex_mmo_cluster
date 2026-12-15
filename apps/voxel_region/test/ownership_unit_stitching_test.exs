defmodule VoxelRegion.OwnershipUnitStitchingTest do
  @moduledoc """
  全服统一 32 m 归属单位拼接集成测试：
  - 验证个人/公会按 32 m 标准单位拼接 L 形/T 形非方形大地块；
  - 验证相邻同持有者单位格在 `Protection.same_holder?/3` 下零内部物理接缝；
  - 验证按单格释放重塑形状、冻结宽限单位拒绝普通释放、非 32 m 对齐矩形拒绝 `:unaligned_ownership_unit`。
  """
  use ExUnit.Case, async: false

  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.{Protection, World}

  defmodule EmptySource do
    @moduledoc false
    def open(opts), do: {:ok, %{root: Keyword.fetch!(opts, :root)}}
    def content_version(_), do: 99
    def world_dir(s), do: s.root
    def generated(_), do: 0
    def ensure(_, _, _), do: :ok

    def read(_, level, region) do
      p = %Payload{level: level, region: region, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)}
      bytes = Payload.encode(p, %{}, 0, 99)
      {:ok, h} = Codec.decode_payload_header(bytes)
      {:ok, bytes, h}
    end
  end

  setup do
    tmp_root = Path.join(System.tmp_dir!(), "voxim_unit32_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(tmp_root) end)

    {:ok, world} =
      World.start_link(
        name: nil,
        source: EmptySource,
        log: VoxelRegion.OverlayLog.File,
        root: tmp_root
      )

    %{world: world}
  end

  test "L 形个人拼接地块与 T 形公会拼接地块：跨单位物理无缝互通、单格释放与冻结防护", %{
    world: world
  } do
    player = %{cid: 101}
    guild_officer = %{cid: 201, guild_id: 11, guild_permissions: [:claim_guild_plot, :build_on_guild_plot]}

    # 1. 个人一次认领 3 个 32 m 单位拼成 L 形：{(0,0), (1,0), (0,1)}，缺口 (1,1) 仍为野外
    assert {:ok, _} = World.claim_units(world, player, :character, [{0, 0}, {1, 0}, {0, 1}])

    p = :sys.get_state(world).protection
    assert Protection.holder(p, {15, 0, 15}) == {:character, 101}
    assert Protection.holder(p, {40, 0, 15}) == {:character, 101}
    assert Protection.holder(p, {15, 0, 40}) == {:character, 101}
    assert Protection.holder(p, {40, 0, 40}) == nil

    # 跨单位边界 (31,0,10) ↔ (32,0,10) 属同一持有者，物理上完全无缝连通；(31,0,40) ↔ (32,0,40) 外轮廓严格隔离
    assert Protection.same_holder?(p, {31, 0, 10}, {32, 0, 10})
    refute Protection.same_holder?(p, {31, 0, 40}, {32, 0, 40})

    # 2. 公会认领非 32 m 对齐矩形必须被拒绝；对齐的 T 形单位集合正常落盘
    assert {:error, :unaligned_ownership_unit} =
             World.claim_guild_region(world, guild_officer, {100, 0}, {120, 20})

    assert {:ok, _} =
             World.claim_units(world, guild_officer, :guild, [{3, 0}, {4, 0}, {5, 0}, {4, 1}])

    # 3. 个人按单格释放 (1,0) 重塑地块形状；冻结 (0,1) 后禁止普通释放
    assert {:ok, _} = World.release_units(world, player, :character, [{1, 0}])
    p2 = :sys.get_state(world).protection
    assert Protection.holder(p2, {40, 0, 15}) == nil
    assert Protection.holder(p2, {15, 0, 15}) == {:character, 101}

    {:ok, _} = World.freeze_protection_regions(world, [{{0, 32}, {31, 63}}], reason: :sovereignty_lost)

    assert {:error, :protected_region_frozen} =
             World.release_units(world, player, :character, [{0, 1}])
  end
end
