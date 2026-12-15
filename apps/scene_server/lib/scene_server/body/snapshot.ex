defmodule SceneServer.Body.Snapshot do
  @moduledoc "全局系统功能：完整身体的版本化存档；不保存会话位置、碰撞或派生生命值。"
  alias SceneServer.Body
  @effects [:active_buffs, :consumable_cooldowns]
  @fields [:body, :body_heat, :body_exchange_j, :life_generation, :food_cursors]

  @doc "从身体 owner 提取不可变存档数据。"
  def take(state), do: Map.take(state, @fields ++ [:effect_receipts] ++ @effects)

  @doc "身体、作用回执与消费游标同笔编码，避免重启后重复吸收食物或重复结算同一作用。"
  def encode(state) do
    version =
      cond do
        Map.has_key?(state, :active_buffs) -> 4
        Map.has_key?(state, :effect_receipts) -> 3
        true -> 1
      end

    :erlang.term_to_binary({:body, version, take(state)})
  end

  @doc "持久化加载边界：只接受已知版本；损坏存档不得冒充新角色。版本 2 的投射物收据按原 key 并入作用回执。"
  def decode!(bytes) do
    true = Code.ensure_loaded?(MmoContracts.Consumables)
    bytes |> :erlang.binary_to_term([:safe]) |> unpack!()
  end

  defp unpack!(term) do
    case term do
      {:body, 4,
       %{active_buffs: buffs, consumable_cooldowns: cooldowns, effect_receipts: receipts} = saved}
      when is_map(buffs) and is_map(cooldowns) and is_map(receipts) ->
        MmoContracts.Consumables.validate_saved!(buffs, cooldowns)

        saved
        |> Map.drop(@effects)
        |> with_receipts(:effect_receipts, receipts)
        |> Map.merge(Map.take(saved, @effects))

      {:body, 3, %{effect_receipts: receipts} = saved} when is_map(receipts) ->
        with_receipts(saved, :effect_receipts, receipts)

      {:body, 2, %{projectile_hits: hits} = saved} when is_map(hits) ->
        with_receipts(saved, :projectile_hits, hits)

      {:body, 1,
       %{
         body: %Body{},
         body_heat: heat,
         body_exchange_j: exchange,
         life_generation: life,
         food_cursors: cursors
       } = saved}
      when is_map(heat) and is_number(exchange) and is_integer(life) and is_map(cursors) and
             map_size(saved) == length(@fields) ->
        saved

      _ ->
        raise ArgumentError, "invalid body snapshot"
    end
  end

  defp with_receipts(saved, field, receipts) do
    base =
      unpack!({:body, 1, Map.delete(saved, field)})

    Map.put(base, :effect_receipts, receipts)
  end
end
