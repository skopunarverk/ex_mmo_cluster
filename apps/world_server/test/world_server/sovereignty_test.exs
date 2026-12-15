defmodule WorldServer.SovereigntyTest do
  @moduledoc """
  只测试（Sov-3 集成）：
  - `DataService.Sovereignty` + `WorldServer.Sovereignty` 的 32 m 行政分区持久化、O(1) 内存索引与冷重启恢复；
  - `world_id` 隔离（主世界 `"qinglan"` 与浮空岛 `"galaxia"` 同 XZ 坐标分区互不干扰）；
  - `VoxelRegion.World.Claims` 消费 `ZoneGrid` 建地政策（城区拒绝、郊野放行、公会持 `claim_guild_plot` 圈地落盘 `{:guild, id}`）。
  """
  use ExUnit.Case, async: false

  alias DataService.{Orgs, Repo}
  alias DataService.Sovereignty, as: SovereigntyStore
  alias DataService.Schema.{Character, Org, OrgMembership, OrgRole, OrgStanding}
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.{OverlayLog, Protection, World}
  alias WorldServer.Sovereignty, as: WorldSovereignty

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

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM sovereignty_zone_cells", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM sovereignty_zones", [])
    Repo.delete_all(OrgMembership)
    Repo.delete_all(OrgRole)
    Repo.update_all(Character, set: [guild_id: nil, nation_id: nil])
    Repo.delete_all(OrgStanding)
    Repo.update_all(Org, set: [executor_guild_id: nil, nation_id: nil])
    Repo.delete_all(Org)
    Repo.delete_all(Character)
    :ok
  end

  test "创世重放同步新增和移除的格，清空后在线和冷读一致" do
    srv = start_supervised!({WorldSovereignty, name: nil})
    attrs = %{world_id: "seed", zone_id: 1, name: "城", security_tier: :city}
    assert {:ok, 1} = WorldSovereignty.seed_zone_with_cells(srv, attrs, [{0, 0}])
    assert {:ok, 1} = WorldSovereignty.seed_zone_with_cells(srv, attrs, [{1, 0}])
    assert %{security_tier: :null_sec} = WorldSovereignty.inspect_zone(srv, "seed", {0, 0})
    assert %{security_tier: :city} = WorldSovereignty.inspect_zone(srv, "seed", {32, 0})
    assert {:ok, 0} = WorldSovereignty.replace_zone_cells(srv, "seed", 1, [])
    assert %{security_tier: :null_sec} = WorldSovereignty.inspect_zone(srv, "seed", {32, 0})
    assert SovereigntyStore.load_world("seed").cells == %{}
  end

  test "32 m 行政分区持久化、冷重启恢复、多世界同 XZ 坐标完全隔离与主权切换" do
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    {:ok, beiyuan} = Orgs.ensure_nation("北原国")

    {:ok, srv} =
      WorldSovereignty.start_link(
        name: nil,
        worlds: ["qinglan", "galaxia"]
      )

    # 在主世界 qinglan 定义城区 (0..63, 0..63) 与高安郊野 (64..127, 0..63)
    {:ok, _} =
      WorldSovereignty.define_zone(srv, %{
        world_id: "qinglan",
        zone_id: 1,
        name: "青岚主城",
        sovereign_id: qinglan.id,
        security_tier: :city,
        tax_bps: 300
      })

    {:ok, _} = WorldSovereignty.assign_zone_rect(srv, "qinglan", 1, {{0, 0}, {63, 63}})

    {:ok, _} =
      WorldSovereignty.define_zone(srv, %{
        world_id: "qinglan",
        zone_id: 2,
        name: "青岚东郊",
        sovereign_id: qinglan.id,
        security_tier: :high_sec,
        tax_bps: 100
      })

    {:ok, _} = WorldSovereignty.assign_zone_rect(srv, "qinglan", 2, {{64, 0}, {127, 63}})

    # 在浮空岛 galaxia 同一 XZ 坐标 (0..63, 0..63) 定义不同主权的零安区，验证严格隔离
    {:ok, _} =
      WorldSovereignty.define_zone(srv, %{
        world_id: "galaxia",
        zone_id: 1,
        name: "浮空外环",
        sovereign_id: beiyuan.id,
        security_tier: :null_sec,
        tax_bps: 0
      })

    {:ok, _} = WorldSovereignty.assign_zone_rect(srv, "galaxia", 1, {{0, 0}, {63, 63}})

    assert %{zone_id: 1, name: "青岚主城", security_tier: :city, sovereign_id: q_id} =
             WorldSovereignty.inspect_zone(srv, "qinglan", {10, 10})

    assert q_id == qinglan.id

    assert %{zone_id: 1, name: "浮空外环", security_tier: :null_sec, sovereign_id: b_id} =
             WorldSovereignty.inspect_zone(srv, "galaxia", {10, 10})

    assert b_id == beiyuan.id

    # 未划区坐标返回无主默认 null_sec
    assert %{zone_id: nil, sovereign_id: nil, security_tier: :null_sec} =
             WorldSovereignty.inspect_zone(srv, "qinglan", {500, 500})

    # 冷重启：停掉旧进程并启动新实例，从 PostgreSQL 100% 恢复分区网格
    GenServer.stop(srv)

    {:ok, srv2} =
      WorldSovereignty.start_link(
        name: nil,
        worlds: ["qinglan", "galaxia"]
      )

    assert %{zone_id: 1, name: "青岚主城", security_tier: :city} =
             WorldSovereignty.inspect_zone(srv2, "qinglan", {10, 10})

    assert %{zone_id: 2, name: "青岚东郊", security_tier: :high_sec} =
             WorldSovereignty.inspect_zone(srv2, "qinglan", {80, 10})

    assert %{zone_id: 1, name: "浮空外环", security_tier: :null_sec, sovereign_id: ^b_id} =
             WorldSovereignty.inspect_zone(srv2, "galaxia", {10, 10})

    # 边境/分区主权切换同步落库并刷新内存
    {:ok, _} =
      WorldSovereignty.transfer_zone(srv2, "qinglan", 2, beiyuan.id, "warzone_capture")

    assert %{sovereign_id: ^b_id} = WorldSovereignty.inspect_zone(srv2, "qinglan", {80, 10})
    assert %{zones: zones} = SovereigntyStore.load_world("qinglan")
    assert zones[2].sovereign_id == beiyuan.id

    GenServer.stop(srv2)
  end

  test "World.claim_guild_region 联动 ZoneGrid 建地政策：城区拒绝、无权成员拒绝、持 claim_guild_plot 郊野落盘 {:guild, id}" do
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    {:ok, anvil} = Orgs.ensure_guild("铁砧公会", qinglan.id)

    {:ok, srv} = WorldSovereignty.start_link(name: nil, worlds: ["qinglan"])

    {:ok, _} =
      WorldSovereignty.define_zone(srv, %{
        world_id: "qinglan",
        zone_id: 1,
        name: "青岚主城",
        sovereign_id: qinglan.id,
        security_tier: :city
      })

    {:ok, _} = WorldSovereignty.assign_zone_rect(srv, "qinglan", 1, {{0, 0}, {63, 63}})

    {:ok, _} =
      WorldSovereignty.define_zone(srv, %{
        world_id: "qinglan",
        zone_id: 2,
        name: "青岚东郊",
        sovereign_id: qinglan.id,
        security_tier: :high_sec
      })

    {:ok, _} = WorldSovereignty.assign_zone_rect(srv, "qinglan", 2, {{64, 0}, {127, 63}})

    # 启动隔离的真实 VoxelRegion.World，注入 ZoneGrid 建地政策回调（跨 app 正交边界）
    tmp_root = Path.join(System.tmp_dir!(), "sov3_world_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_root)

    {:ok, world} =
      World.start_link(
        source: EmptySource,
        log: OverlayLog.File,
        root: tmp_root,
        claim_policy: fn actor, min_xz, max_xz, holder_kind ->
          WorldSovereignty.authorize_claim(srv, "qinglan", actor, {min_xz, max_xz}, holder_kind)
        end
      )

    on_exit(fn ->
      if Process.alive?(world), do: GenServer.stop(world)
      if Process.alive?(srv), do: GenServer.stop(srv)
      File.rm_rf!(tmp_root)
    end)

    officer = %{
      cid: 10,
      guild_id: anvil.id,
      nation_id: qinglan.id,
      guild_permissions: [:claim_guild_plot, :build_on_guild_plot]
    }

    member = %{
      cid: 11,
      guild_id: anvil.id,
      nation_id: qinglan.id,
      guild_permissions: []
    }

    # 1. 城区禁止自由公会圈地（32 m 单位对齐）
    assert {:error, :claim_policy_denied} =
             World.claim_guild_region(world, officer, {0, 0}, {31, 31})

    # 2. 跨城区与郊野边界拒绝（2×1 个 32 m 单位跨越 zone 1 与 zone 2）
    assert {:error, :claim_crosses_sovereignty_boundary} =
             World.claim_guild_region(world, officer, {32, 0}, {95, 31}, align_to_units: false)

    # 3. 郊野无 claim_guild_plot 权限的普通成员被拒
    assert {:error, :guild_claim_permission_required} =
             World.claim_guild_region(world, member, {64, 0}, {95, 31})

    # 4. 郊野持 claim_guild_plot 权限的管理成功按 32 m 单位落盘 {:guild, anvil.id} 保护区
    assert {:ok, seq} = World.claim_guild_region(world, officer, {64, 0}, {95, 31})
    assert seq >= 1

    # 5. 重叠再次圈地被拒
    assert {:error, :region_overlap} =
             World.claim_guild_region(world, officer, {64, 0}, {127, 31})

    # 6. 验证保护区归属确为 {:guild, anvil.id}
    state = :sys.get_state(world)
    assert Protection.holder(state.protection, {75, 0, 10}) == {:guild, anvil.id}
  end
end
