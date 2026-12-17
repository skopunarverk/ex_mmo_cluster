defmodule SceneServer.Mob.Loot do
  @moduledoc "已接纳的野怪掉落表。抽取只依赖表和生命键，不读写进程随机状态。"
  alias SceneServer.Mob.Species
  defstruct currency: nil, materials: []

  @doc "未覆盖的物种使用内置表。"
  def defaults do
    %{
      deer: table(1, 4, 19, 0.8, 59, 0.25),
      boar: table(2, 6, 15, 0.7, 16, 0.3),
      wolf: table(3, 8, 17, 0.6, 89, 0.35),
      arcanist: table(8, 16, 91, 1.0, 23, 0.4, :rare, 12_288)
    }
  end

  defp table(lo, hi, a, p, b, q, rarity \\ :common, units \\ 1) do
    %__MODULE__{
      currency: %{min: lo, max: hi, chance: 1.0},
      materials: [
        %{material_id: a, rarity: :common, min_units: 1, max_units: 2, chance: p},
        %{material_id: b, rarity: rarity, min_units: units, max_units: units, chance: q}
      ]
    }
  end

  @doc "按当前物种目录接纳掉落表，统一内置物种的字符串和原子键。"
  def parse_tables(tables, catalog \\ Species.all())

  def parse_tables(tables, catalog) when is_map(tables) do
    Enum.reduce_while(tables, {:ok, %{}}, fn {name, raw}, {:ok, acc} ->
      with {:ok, %{id: species}} <- Species.fetch(catalog, name),
           false <- Map.has_key?(acc, species),
           {:ok, table} <- parse_table(raw) do
        {:cont, {:ok, Map.put(acc, species, table)}}
      else
        {:error, :unknown_species} -> {:halt, {:error, {:invalid_species, name}}}
        true -> {:halt, {:error, {:invalid_species, name}}}
        {:error, reason} -> {:halt, {:error, {name, reason}}}
      end
    end)
  end

  def parse_tables(_, _), do: {:error, :invalid_loot_tables}

  @doc "解析 JSON 或内部配置。已接纳的结构体在启动和在线登记时直接透传。"
  def parse_table(%__MODULE__{} = table), do: {:ok, table}

  def parse_table(raw) do
    with {:ok, table} <- keys(raw, [:currency, :materials]),
         {:ok, coin} <- currency(table[:currency]),
         {:ok, items} <- materials(Map.get(table, :materials, [])) do
      {:ok, %__MODULE__{currency: coin, materials: items}}
    end
  end

  defp keys(map, allowed) when is_map(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      atom = Enum.find(allowed, fn k -> key in [k, Atom.to_string(k)] end)

      if atom && not Map.has_key?(acc, atom),
        do: {:cont, {:ok, Map.put(acc, atom, value)}},
        else: {:halt, {:error, {:invalid_loot_key, key}}}
    end)
  end

  defp keys(_, _), do: {:error, :invalid_loot_entry}

  defguardp valid_range(lo, hi, p)
            when is_integer(lo) and is_integer(hi) and hi > 0 and lo <= hi and is_number(p) and
                   p > 0 and p <= 1

  defp currency(nil), do: {:ok, nil}

  defp currency(raw) do
    case keys(raw, [:min, :max, :chance]) do
      {:ok, %{min: lo, max: hi, chance: p} = row} when lo >= 0 and valid_range(lo, hi, p) ->
        {:ok, %{row | chance: p * 1.0}}

      _ ->
        {:error, :invalid_currency}
    end
  end

  defp materials(rows) when is_list(rows) do
    rows
    |> Enum.reduce_while([], fn raw, acc ->
      case keys(raw, [:material_id, :min_units, :max_units, :chance, :rarity]) do
        {:ok, %{material_id: id, min_units: lo, max_units: hi, chance: p} = row}
        when is_integer(id) and id > 0 and lo > 0 and valid_range(lo, hi, p) ->
          case Map.get(row, :rarity, "common") do
            value when value in ["common", "rare"] ->
              rarity = if value == "rare", do: :rare, else: :common
              {:cont, [Map.merge(row, %{rarity: rarity, chance: p * 1.0}) | acc]}

            _ ->
              {:halt, :error}
          end

        _ ->
          {:halt, :error}
      end
    end)
    |> case do
      :error ->
        {:error, :invalid_material}

      items ->
        if Enum.uniq_by(items, & &1.material_id) == items,
          do: {:ok, Enum.reverse(items)},
          else: {:error, :duplicate_material}
    end
  end

  defp materials(_), do: {:error, :invalid_materials}

  @doc "材料来源和铜币流水共用同一场、运行代次、个体和生命代次。"
  def loot_key(scene, epoch, id, life), do: "mob_loot:#{scene}:#{epoch}:#{id}:#{life}"

  @doc "合并同键下两层掉落。"
  def roll(table, key) do
    rare = Map.new(roll_rare_items(table, key), &{&1.material_id, &1.units})

    %{
      currency: roll_currency(table, key),
      materials: Map.merge(roll_common_materials(table, key), rare)
    }
  end

  @doc "每次击杀只抽一次铜币总额。"
  def roll_currency(%{currency: nil}, _), do: 0
  def roll_currency(%{currency: c}, key), do: draw(c.min, c.max, c.chance, key)

  @doc "按角色键抽常规材料。"
  def roll_common_materials(table, key) do
    Map.new(items(table, key, :common), &{&1.material_id, &1.units})
  end

  @doc "按配置顺序返回命中的稀有物。"
  def roll_rare_items(table, key), do: items(table, key, :rare)

  defp items(table, key, tier) do
    for %{rarity: ^tier} = row <- table.materials,
        n = draw(row.min_units, row.max_units, row.chance, {key, row.material_id}),
        n > 0,
        do: %{material_id: row.material_id, units: n, rarity: tier}
  end

  @doc "均分给非空名单，按击杀键选择升序名单中分配余数的起点。"
  def split_currency(total, cids, key) do
    sorted = Enum.sort(cids)
    count = length(sorted)
    offset = :erlang.phash2(key, count)
    base = div(total, count)
    extra = rem(total, count)

    sorted
    |> Enum.with_index()
    |> Map.new(fn {cid, i} ->
      {cid, if(Integer.mod(i - offset, count) < extra, do: base + 1, else: base)}
    end)
  end

  defp draw(lo, hi, p, key) do
    seed = :rand.seed_s(:exsss, :erlang.phash2(key))
    {u, seed} = :rand.uniform_s(seed)

    if u < p do
      {i, _} = :rand.uniform_s(hi - lo + 1, seed)
      lo + i - 1
    else
      0
    end
  end
end
