defmodule WorldServer.OrdersAndEnclaveTest do
  @moduledoc """
  只测试（Sov-2 集成）：
  - `WorldServer.Orgs.create_alliance/3` / `set_guild_sovereign/3` 在线热推送联盟归属至全部受影响公会成员；
  - `WorldServer.Orders.settle_commission/4` 联动复式账本零和发赏金 + 队内共享声望 + 幂等防重放；
  - `VoxelRegion.Protection.enclave_truce?/3` 保证交战两国玩家在冒险者公会中立分会飞地内停火。
  """
  use ExUnit.Case, async: false

  alias DataService.{Economy, Orders, Orgs, Repo, Reputation}
  alias DataService.Schema.{Character, Org, OrgMembership, OrgRole, OrgStanding, OrderMembership}
  alias VoxelRegion.Protection
  alias WorldServer.Orders, as: WorldOrders
  alias WorldServer.Orgs, as: WorldOrgs

  defmodule PlayerProfileStub do
    @moduledoc false
    use GenServer

    def start_link(cid, profile),
      do: GenServer.start_link(__MODULE__, %{cid: cid, profile: profile})

    def profile(pid), do: GenServer.call(pid, :profile)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:refresh_org_profile, profile}, _, state),
      do: {:reply, :ok, %{state | profile: profile}}

    def handle_call(:profile, _, state), do: {:reply, state.profile, state}
  end

  setup_all do
    MmoTest.Database.start!()
    :ok
  end

  setup do
    Repo.delete_all(OrderMembership)
    Repo.delete_all(OrgMembership)
    Repo.delete_all(OrgRole)
    Repo.update_all(Character, set: [guild_id: nil, nation_id: nil])
    Repo.delete_all(OrgStanding)
    Repo.update_all(Org, set: [executor_guild_id: nil, nation_id: nil])
    Repo.delete_all(Org)
    Repo.delete_all(Character)
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM reputation_entries", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM character_reputations", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM economy_entries", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM economy_transactions", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM economy_accounts", [])
    :ok
  end

  defp insert_char(id) do
    %Character{}
    |> Character.changeset(%{
      id: id,
      account: id,
      name: "w-sov2-#{id}",
      base_attrs: %{},
      battle_attrs: %{}
    })
    |> Repo.insert!()
  end

  test "联盟建立与公会入盟实时刷新在线成员档案" do
    {:ok, guild_a} = Orgs.ensure_guild("北辰公会", nil)
    insert_char(301)
    {:ok, _} = Orgs.join(301, guild_a.id, role: "leader")
    {:ok, pid} = PlayerProfileStub.start_link(301, Orgs.profile(Repo.get!(Character, 301)))
    assert PlayerProfileStub.profile(pid).nation == nil

    sync_opts = [lookup_players_fn: fn ids -> {:ok, Map.take(%{301 => %{player: pid}}, ids)} end]
    {:ok, alliance, %{synced: [301]}} = WorldOrgs.create_alliance("北辰联盟", guild_a.id, sync_opts)

    refreshed = PlayerProfileStub.profile(pid)
    assert refreshed.nation.id == alliance.id
    assert refreshed.nation.name == "北辰联盟"
  end

  test "冒险者委托结算：复式账本零和发放赏金与抽佣、小队共享声望、幂等重放零双发，且中立分会飞地强制停火" do
    {:ok, adv} = Orders.ensure_adventurer_guild()
    insert_char(401)
    insert_char(402)
    {:ok, _} = Orders.register(401, adv.id)
    {:ok, _} = Orders.register(402, adv.id)

    # 给冒险者公会金库注入初始悬赏池（复式记账零和）
    {:ok, _} =
      Economy.grant("adv:seed:pool", {:org, adv.id}, 10_000, %{reason: "adventurer_pool_seed"})

    {:ok, res} =
      WorldOrders.settle_commission(
        "comm:qinglan:wolf-01",
        adv.id,
        %{
          completer_cid: 401,
          party_cids: [401, 402],
          reward_currency: 1_000,
          reputation_gain: 220,
          fee_bps: 500
        }
      )

    # 抽 5% (50) 留作黑洞/服务费回收，实发 950 给交付者，复式账本严格零和
    assert res.payout == 950
    assert res.service_fee == 50
    assert Economy.balance({:character, 401}) == 950
    assert Economy.balance({:org, adv.id}) == 9_000
    assert %{ok: true, total_balance: 0, sink_collected: 50} = Economy.audit_zero_sum()

    # 小队成员 401 与 402 均获得声望并可晋升至铁阶
    assert Reputation.score(401, adv.id) == 220
    assert Reputation.score(402, adv.id) == 220

    # 幂等重放不二次发钱也不二次加声望
    {:ok, _replay} =
      WorldOrders.settle_commission(
        "comm:qinglan:wolf-01",
        adv.id,
        %{
          completer_cid: 401,
          party_cids: [401, 402],
          reward_currency: 1_000,
          reputation_gain: 220,
          fee_bps: 500
        }
      )

    assert Economy.balance({:character, 401}) == 950
    assert Reputation.score(401, adv.id) == 220

    # 中立分会飞地停火契约：交战两国角色只要任一方身处 {:order, adv.id} 分会内即触发停火
    p =
      Protection.apply(Protection.new(), %{
        {1, 1} => %{
          holder: {:order, adv.id},
          min: {0, 0},
          max: {20, 20},
          created_seq: 1,
          created_by: nil
        }
      })

    assert Protection.order_enclave?(p, {10, 0, 10})
    refute Protection.order_enclave?(p, {50, 0, 50})
    assert Protection.enclave_truce?(p, {10, 0, 10}, {50, 0, 50})
    assert Protection.enclave_truce?(p, {50, 0, 50}, {10, 0, 10})
    refute Protection.enclave_truce?(p, {50, 0, 50}, {55, 0, 55})
  end
end
