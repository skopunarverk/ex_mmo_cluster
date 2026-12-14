defmodule DataService.OrdersAndAlliancesTest do
  @moduledoc """
  只测试（Sov-2 DB-backed）：
  - 玩家联盟（`orgs.kind = "alliance"`）：建盟、指定执政公会、公会入盟/效忠/自由中立切换与成员主链同步、联盟敌我解析；
  - 公共行会（`orgs.kind = "order"`，首推冒险者公会）：非排他兼任（不影响政治主链与 `MmoContracts.Relation`）、
    复用 `DataService.Reputation` 职阶晋升、声望跌破敌对自动吊销（`suspended`）与恢复复权。
  """
  use ExUnit.Case, async: false

  alias DataService.{Orders, Orgs, Repo, Reputation}
  alias DataService.Schema.{Character, Org, OrgMembership, OrgRole, OrgStanding, OrderMembership}
  alias MmoContracts.Relation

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
    :ok
  end

  defp insert_char(id) do
    %Character{}
    |> Character.changeset(%{
      id: id,
      account: id,
      name: "sov2-#{id}",
      base_attrs: %{},
      battle_attrs: %{}
    })
    |> Repo.insert!()
  end

  test "玩家联盟三层解耦：多公会入盟共享顶层主权，成员主链与敌我解析自动一致" do
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    {:ok, guild_a} = Orgs.ensure_guild("星火公会", nil)
    {:ok, guild_b} = Orgs.ensure_guild("白帆公会", qinglan.id)
    insert_char(1)
    insert_char(2)
    {:ok, _} = Orgs.join(1, guild_a.id, role: "leader")
    {:ok, _} = Orgs.join(2, guild_b.id, role: "leader")

    # 1. 星火公会牵头成立玩家联盟「苍穹联盟」，成员 1 的顶层主权立即同步为联盟
    {:ok, alliance} = Orgs.create_alliance("苍穹联盟", guild_a.id)
    assert alliance.kind == "alliance"
    assert alliance.executor_guild_id == guild_a.id
    assert Repo.get!(Character, 1).nation_id == alliance.id

    # 2. 白帆公会脱离青岚国、加入苍穹联盟：成员 2 的顶层主权自动切换为苍穹联盟
    {:ok, _} = Orgs.set_guild_sovereign(guild_b.id, alliance.id)
    assert Repo.get!(Character, 2).nation_id == alliance.id

    # 3. 同联盟不同公会成员在 MmoContracts.Relation 下自动互认自己人
    p1 = Orgs.profile(Repo.get!(Character, 1))
    p2 = Orgs.profile(Repo.get!(Character, 2))
    assert {:own, "同属苍穹联盟"} = Relation.resolve(1, p1, 2, p2)

    # 4. 联盟切换执政公会给白帆公会；若目标公会不属于本联盟则显式拒绝
    {:ok, updated_alliance} = Orgs.set_alliance_executor(alliance.id, guild_b.id)
    assert updated_alliance.executor_guild_id == guild_b.id

    {:ok, outsider_guild} = Orgs.ensure_guild("散人公会", nil)

    assert {:error, :guild_not_in_alliance} =
             Orgs.set_alliance_executor(alliance.id, outsider_guild.id)

    # 5. 公会退盟变为自由中立：成员顶层主权同步清空
    {:ok, _} = Orgs.set_guild_sovereign(guild_a.id, nil)
    assert Repo.get!(Character, 1).nation_id == nil
  end

  test "冒险者公会非排他兼任、不污染敌我链，复用声望账本晋升职阶并随敌对自动吊销与复权" do
    {:ok, qinglan} = Orgs.ensure_nation("青岚国")
    {:ok, beiyuan} = Orgs.ensure_nation("北原国")
    {:ok, anvil} = Orgs.ensure_guild("铁砧公会", qinglan.id)
    {:ok, frost} = Orgs.ensure_guild("霜狼公会", beiyuan.id)
    {:ok, _} = Orgs.put_standing(qinglan.id, beiyuan.id, :hostile, true, "国战")

    {:ok, adv_guild} = Orders.ensure_adventurer_guild()
    {:ok, craft_order} = Orders.ensure_order("工匠学会")
    assert adv_guild.kind == "order"

    insert_char(10)
    insert_char(20)
    {:ok, _} = Orgs.join(10, anvil.id)
    {:ok, _} = Orgs.join(20, frost.id)

    # 1. 同时加入青岚玩家公会、冒险者公会与工匠学会（多行会兼任），政治主链与国战敌我关系零干扰
    {:ok, m1} = Orders.register(10, adv_guild.id)
    {:ok, _m2} = Orders.register(10, craft_order.id)
    {:ok, _m3} = Orders.register(20, adv_guild.id)
    assert m1.rank == 1
    assert m1.status == "active"
    assert length(Orders.list_memberships(10)) == 2

    p10 = Orgs.profile(Repo.get!(Character, 10))
    p20 = Orgs.profile(Repo.get!(Character, 20))
    assert p10.guild.id == anvil.id
    assert p10.nation.id == qinglan.id
    assert {:hostile, _} = Relation.resolve(10, p10, 20, p20)

    # 2. 声望不足时晋升被拒；经 Reputation 累满 200 分后成功升至 2 阶（铁阶）
    assert {:error, :insufficient_reputation} = Orders.promote(10, adv_guild.id)

    {:ok, _} =
      Orders.record_reputation("adv:quest:10:1", 10, adv_guild.id, 250, "commission_completed")

    assert Reputation.score(10, adv_guild.id) == 250
    {:ok, promoted} = Orders.promote(10, adv_guild.id)
    assert promoted.rank == 2
    assert promoted.rank_key == :iron

    # 3. inspect_member CLI 诊断一并展示政治主链与行会列表
    inspected = Orgs.inspect_member(10)
    assert inspected.guild.id == anvil.id
    assert Enum.any?(inspected.orders, &(&1.order_id == adv_guild.id and &1.rank == 2))

    # 4. 违反公会戒律致声望跌破敌对（<= -2000）→ 自动吊销徽章 suspended 且禁止晋升；赎罪恢复后自动复权 active
    {:ok, suspended_res} =
      Orders.record_reputation("adv:crime:10:1", 10, adv_guild.id, -2_300, "enclave_violation")

    assert suspended_res.status == "suspended"
    assert {:error, :order_membership_suspended} = Orders.promote(10, adv_guild.id)

    {:ok, restored_res} =
      Orders.record_reputation("adv:atone:10:1", 10, adv_guild.id, 600, "atonement_commission")

    assert restored_res.status == "active"
  end
end
