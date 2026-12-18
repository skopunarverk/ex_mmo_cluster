defmodule SceneServer.Mob.Spawner do
  @moduledoc "领地按场时间限流，按全服游戏钟判活动时段。活体数由 Field 出生与死亡维护。"
  alias SceneServer.Mob.{Field, Loot, Species}
  @attempts 4

  defmodule Territory do
    @moduledoc "由 Spawner.territory/2 接纳的领地，声明包和在线登记共用。"
    @enforce_keys [:id, :species_id, :anchor, :radius_m, :max_alive, :respawn_delay_ms, :pack_id]
    defstruct @enforce_keys ++ [:active_hours, :loot_table]
  end

  @doc "校验并构造领地，供文件解析与在线登记使用。"
  def territory(spec, catalog \\ Species.all())

  def territory(
        %{
          id: id,
          species_id: species,
          anchor: {x, y, z},
          radius_m: r,
          max_alive: n,
          respawn_delay_ms: delay,
          pack_id: _
        } = spec,
        catalog
      )
      when not is_nil(id) and is_number(x) and is_number(y) and is_number(z) and is_number(r) and
             r >= 0 and is_integer(n) and n > 0 and is_integer(delay) and delay >= 0 do
    with {:ok, %{id: species_id}} <- Species.fetch(catalog, species),
         true <- valid_hours?(spec[:active_hours]),
         {:ok, loot} <-
           if(is_nil(spec[:loot_table]), do: {:ok, nil}, else: Loot.parse_table(spec.loot_table)) do
      {:ok, struct(Territory, Map.merge(spec, %{species_id: species_id, loot_table: loot}))}
    else
      false -> {:error, :invalid_active_hours}
      error -> error
    end
  end

  def territory(_, _), do: {:error, :invalid_territory}

  @doc "安装或更新领地，不重置已有冷却。"
  def put(f, %Territory{} = spec) do
    with {:ok, _} <- Species.fetch(f.species_catalog, spec.species_id), do: install(f, spec)
  end

  def put(f, raw) do
    with {:ok, spec} <- territory(raw, f.species_catalog), do: install(f, spec)
  end

  defp install(f, %Territory{id: id} = spec) do
    entry = Map.get(f.territories, id, %{spec: spec, due_ms: 0, round: 0})
    {:ok, put_in(f.territories[id], %{entry | spec: spec})}
  end

  @doc "停止补刷，不清除仍在场内的成员。"
  def remove(f, id) do
    case Map.pop(f.territories, id) do
      {nil, _} -> {:error, :not_found}
      {_, rest} -> {:ok, %{f | territories: rest}}
    end
  end

  defp valid_hours?(nil), do: true
  defp valid_hours?({a, b}), do: a in 0..23 and b in 0..24 and a != b
  defp valid_hours?(_), do: false
  defp active?(nil, _), do: true
  defp active?({a, b}, h) when a < b, do: a <= h and h < b
  defp active?({a, b}, h), do: h >= a or h < b

  @doc "成员死亡时从当前场时间重新计冷却。"
  def lost(f, id, now) do
    case f.territories[id] do
      nil -> f
      entry -> put_in(f.territories[id].due_ms, now + entry.spec.respawn_delay_ms)
    end
  end

  @doc """
  每领地每步至多新增一只，地形或保护查询失败立即结束该轮。
  正式 Runtime 提供地形回调。仅无地形纯场测试可省略或显式传 nil，直接使用夹具脚高。
  """
  def step(f, now, us, protected, generation, ground_fn \\ nil) do
    hour = div(MmoContracts.WorldTime.at_configured(us).minute_of_day, 60)

    {f, events} =
      Enum.reduce(Enum.sort(f.territories), {f, []}, fn {id, entry}, {f, events} ->
        s = entry.spec

        if now >= entry.due_ms and Map.get(f.population, id, 0) < s.max_alive and
             active?(s.active_hours, hour) do
          f =
            put_in(f.territories[id], %{
              entry
              | due_ms: now + s.respawn_delay_ms,
                round: entry.round + 1
            })

          opts = [
            protected_fn: protected,
            life_generation: generation,
            now_ms: now,
            pack_id: s.pack_id,
            territory_id: id,
            yaw: rem(:erlang.phash2({id, entry.round}), 628) / 100.0
          ]

          case attempt(f, s, entry.round, opts, ground_fn) do
            {:ok, next, mob} -> {next, [{:mob_spawn, mob} | events]}
            {_, reason} -> {f, [{:mob_spawn_skipped, id, reason} | events]}
          end
        else
          {f, events}
        end
      end)

    {f, Enum.reverse(events)}
  end

  defp attempt(f, s, round, opts, ground_fn) do
    {x, y, z} = s.anchor
    species = Species.fetch!(f.species_catalog, s.species_id)
    count = if s.radius_m == 0, do: 1, else: @attempts

    Enum.reduce_while(1..count, nil, fn i, _ ->
      # 固定种子按轮次和序号取圆盘点，重放不依赖进程随机状态。
      seed = :rand.seed_s(:exsss, {:erlang.phash2(s.id), round, i})
      {u, seed} = :rand.uniform_s(seed)
      {v, _} = :rand.uniform_s(seed)
      r = s.radius_m * :math.sqrt(u)
      theta = 2 * :math.pi() * v
      pos = {x + r * :math.cos(theta), y, z + r * :math.sin(theta)}

      ground = if ground_fn, do: ground_fn.(pos, species), else: {:ok, pos}
      result = with {:ok, foot} <- ground, do: Field.spawn(f, s.species_id, foot, opts)

      case result do
        {:error, reason} = err when reason in [:protected_area, :no_ground] -> {:cont, err}
        result -> {:halt, result}
      end
    end)
  end
end
