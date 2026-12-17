defmodule SceneServer.Mob.LootRollTest do
  use ExUnit.Case, async: true
  alias SceneServer.Mob.LootRoll
  @moduletag :t0

  defp open(cids) do
    item = %{
      roll_id: "r",
      mob_id: 1,
      species_id: :arcanist,
      material_id: 23,
      units: 12288,
      rarity: :rare,
      eligible_cids: cids,
      created_at_ms: 100
    }

    {:ok, state} = LootRoll.open(%{}, item, 60_000)
    state
  end

  test "投票资格与幂等，全票立即结算，只有需求者掷骰" do
    s = open([1, 2, 3])
    assert {:error, :invalid_choice} = LootRoll.vote(s, "r", 1, :other)
    assert {:error, :not_found} = LootRoll.vote(s, "gone", 1, :need)
    assert {:error, :not_eligible} = LootRoll.vote(s, "r", 4, :need)
    assert {:ok, s, :voted} = LootRoll.vote(s, "r", 1, :greed)
    assert {:ok, ^s, :already_voted} = LootRoll.vote(s, "r", 1, :greed)
    assert {:error, :already_voted} = LootRoll.vote(s, "r", 1, :need)
    {:ok, s, _} = LootRoll.vote(s, "r", 2, :pass)

    assert {:settled, next, %{winner_cid: 3, outcome: :won, rolls: rolls}} =
             LootRoll.vote(s, "r", 3, :need)

    assert next == %{}
    assert rolls[3] == %{choice: :need, auto: false, roll: 80}
    assert rolls[1].roll == nil and rolls[2].roll == nil
  end

  test "满 256 项拒绝新会话，同拍到期一次清空" do
    item = open([1, 2])["r"]

    full =
      Enum.reduce(1..256, %{}, fn i, acc ->
        {:ok, next} = LootRoll.open(acc, %{item | roll_id: "r#{i}"}, 300)
        next
      end)

    assert {:error, :roll_limit} = LootRoll.open(full, item, 300)
    assert {empty, results} = LootRoll.tick(full, 400)
    assert empty == %{}
    assert length(results) == 256
  end

  test "全员放弃无胜者" do
    {:ok, s, _} = LootRoll.vote(open([1, 2]), "r", 1, :pass)

    assert {:settled, _, %{outcome: :all_passed, winner_cid: nil}} =
             LootRoll.vote(s, "r", 2, :pass)
  end

  test "到期自动贪婪，同点 79 按破平键由 13 胜出，可重放" do
    {:ok, s, _} = LootRoll.vote(open([6, 13]), "r", 6, :greed)
    assert {^s, []} = LootRoll.tick(s, 60_099)
    assert {next, [%{winner_cid: 13, rolls: rolls}]} = result = LootRoll.tick(s, 60_100)
    assert rolls[13] == %{choice: :greed, auto: true, roll: 79}
    assert rolls[6] == %{choice: :greed, auto: false, roll: 79}
    assert LootRoll.tick(s, 60_100) == result
    assert LootRoll.tick(next, 60_101) == {%{}, []}
  end
end
