defmodule WorldServer.OrgsSyncTest do
  @moduledoc """
  只测试（Sov-1 集成）：`WorldServer.Orgs` 职位变更实时推送在线 `Player` 档案，
  并在无需重登的情况下立即改变 `VoxelRegion.Access` 对 `{:guild, id}` 地块的写权裁决。
  """
  use ExUnit.Case, async: false

  alias DataService.{Orgs, Repo}
  alias DataService.Schema.{Character, Org, OrgMembership, OrgRole, OrgStanding}
  alias VoxelRegion.{Access, Protection}
  alias WorldServer.Orgs, as: WorldOrgs

  defmodule OnlinePlayerStub do
    @moduledoc false
    use GenServer

    def start_link(cid, profile),
      do: GenServer.start_link(__MODULE__, %{cid: cid, profile: profile})

    def actor(pid), do: GenServer.call(pid, :actor)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:refresh_org_profile, profile}, _, state) when is_map(profile) do
      {:reply, :ok, %{state | profile: profile}}
    end

    def handle_call(:actor, _, state) do
      actor = %{
        cid: state.cid,
        guild_id: get_in(state.profile || %{}, [:guild, :id]),
        guild_permissions: Map.get(state.profile || %{}, :guild_permissions, [])
      }

      {:reply, actor, state}
    end
  end

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Repo.delete_all(OrgMembership)
    Repo.delete_all(OrgRole)
    Repo.update_all(Character, set: [guild_id: nil, nation_id: nil])
    Repo.delete_all(OrgStanding)
    Repo.delete_all(Org)
    Repo.delete_all(Character)
    :ok
  end

  defp insert_char(id) do
    %Character{}
    |> Character.changeset(%{
      id: id,
      account: id,
      name: "sov1-#{id}",
      base_attrs: %{},
      battle_attrs: %{}
    })
    |> Repo.insert!()
  end

  test "同公会成员无建地权时被拒，在线授予 builder 或回收职位权限后无需重登立即生效" do
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    {:ok, anvil} = Orgs.ensure_guild("铁砧公会", qinglan.id)
    insert_char(101)
    insert_char(102)

    {:ok, p101} = OnlinePlayerStub.start_link(101, Orgs.profile(Repo.get!(Character, 101)))
    {:ok, p102} = OnlinePlayerStub.start_link(102, Orgs.profile(Repo.get!(Character, 102)))

    owners = %{101 => %{player: p101}, 102 => %{player: p102}}
    sync_opts = [lookup_players_fn: fn ids -> {:ok, Map.take(owners, ids)} end]

    guild_plot =
      Protection.apply(Protection.new(), %{
        {1, 1} => %{
          holder: {:guild, anvil.id},
          min: {0, 0},
          max: {31, 31},
          created_seq: 1,
          created_by: nil
        }
      })

    # 1. 默认入会为 member：无 build_on_guild_plot，在线写公会地块被拒
    {:ok, _c, %{synced: [101]}} = WorldOrgs.join(101, anvil.id, sync_opts)
    actor101 = OnlinePlayerStub.actor(p101)
    assert actor101.guild_id == anvil.id
    assert actor101.guild_permissions == []

    assert {:error, :protected_region} =
             Access.authorize_cells(
               Access.character_principal(actor101),
               guild_plot,
               [{10, 0, 10}],
               :character_intent
             )

    # 2. 在线授予 builder 职位：无需重登，立即获得公会地块写权
    {:ok, _assigned, %{synced: [101]}} =
      WorldOrgs.assign_role(anvil.id, 101, "builder", sync_opts)

    actor101_after = OnlinePlayerStub.actor(p101)
    assert actor101_after.guild_permissions == [:build_on_guild_plot]

    assert :ok =
             Access.authorize_cells(
               Access.character_principal(actor101_after),
               guild_plot,
               [{10, 0, 10}],
               :character_intent
             )

    # 3. 自定义职位批量改权：收回 build_on_guild_plot 后，持该职位的在线成员即时失权
    {:ok, custom} = Orgs.create_role(anvil.id, "临时工匠", [:build_on_guild_plot])
    {:ok, _c2, %{synced: [102]}} = WorldOrgs.join(102, anvil.id, [{:role, custom.id} | sync_opts])

    assert :ok =
             Access.authorize_cells(
               Access.character_principal(OnlinePlayerStub.actor(p102)),
               guild_plot,
               [{10, 0, 10}],
               :character_intent
             )

    {:ok, _role, %{synced: [102]}} = WorldOrgs.update_role_permissions(custom.id, [], sync_opts)

    assert {:error, :protected_region} =
             Access.authorize_cells(
               Access.character_principal(OnlinePlayerStub.actor(p102)),
               guild_plot,
               [{10, 0, 10}],
               :character_intent
             )
  end
end
