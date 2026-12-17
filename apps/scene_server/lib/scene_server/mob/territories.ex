defmodule SceneServer.Mob.Territories do
  @moduledoc "启动与在线登记共用的领地包入口。按场分组，同场内领地编号唯一。"
  alias SceneServer.Mob.{Loot, Spawner, Species}

  @keys ~w(scene_id id species_id anchor radius_m max_alive respawn_delay_ms pack_id active_hours loot_table)
  @pack_keys ~w(schema territories species loot_tables)

  @doc "读取完整 v1 领地包，任何一条无效都拒绝整包。"
  def load_file!(path) do
    case path |> File.read!() |> Jason.decode() do
      {:ok, %{"schema" => "voxim-mob-territories-v1", "territories" => rows} = pack}
      when is_list(rows) ->
        if Map.keys(pack) -- @pack_keys != [], do: raise(ArgumentError, "领地包存在未知字段 #{path}")

        catalog =
          case Species.parse_catalog(Map.get(pack, "species", %{})) do
            {:ok, catalog} -> catalog
            {:error, reason} -> raise ArgumentError, "无效物种 #{inspect(reason)}"
          end

        tables =
          case Loot.parse_tables(Map.get(pack, "loot_tables", %{}), catalog) do
            {:ok, tables} -> tables
            {:error, reason} -> raise ArgumentError, "无效掉落表 #{inspect(reason)}"
          end

        scenes =
          rows
          |> Enum.map(&parse!(&1, catalog))
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
          |> Map.new(fn {scene, specs} ->
            if Enum.uniq_by(specs, & &1.id) != specs,
              do: raise(ArgumentError, "重复领地 scene_id=#{scene}")

            {scene, specs}
          end)

        scenes =
          if Map.has_key?(pack, "species"),
            do: Map.put(scenes, :species_catalog, catalog),
            else: scenes

        if Map.has_key?(pack, "loot_tables"),
          do: Map.put(scenes, :loot_tables, tables),
          else: scenes

      _ ->
        raise ArgumentError, "领地包格式或版本无效 #{path}"
    end
  end

  @doc "返回按场分组的领地，不含包级配置。"
  def scenes(pack), do: Map.drop(pack, [:species_catalog, :loot_tables])

  @doc "返回指定 Scene 的已接纳领地，未配置时为空。"
  def for_scene(pack, scene_id), do: Map.get(pack, scene_id, [])

  @doc "返回包内物种目录，旧包使用内置目录。"
  def species_catalog(pack), do: Map.get(pack, :species_catalog, Species.all())

  @doc "取包内已接纳的物种掉落覆盖表。"
  def loot_tables(pack), do: Map.get(pack, :loot_tables, %{})

  defp parse!(
         %{
           "scene_id" => scene,
           "id" => id,
           "species_id" => species,
           "anchor" => [x, y, z],
           "radius_m" => radius,
           "max_alive" => alive,
           "respawn_delay_ms" => delay,
           "pack_id" => pack
         } = row,
         catalog
       )
       when scene in 1..0x7FFFFFFF and is_binary(id) and is_binary(pack) do
    with [] <- Map.keys(row) -- @keys,
         true <- Map.get(row, "loot_table", %{}) != nil,
         true <- String.trim(id) != "" and String.trim(pack) != "",
         {:ok, spec} <-
           Spawner.territory(
             %{
               id: id,
               species_id: species,
               anchor: {x, y, z},
               radius_m: radius,
               max_alive: alive,
               respawn_delay_ms: delay,
               pack_id: pack,
               active_hours: hours(row),
               loot_table: row["loot_table"]
             },
             catalog
           ) do
      {scene, spec}
    else
      reason -> raise ArgumentError, "无效领地 scene_id=#{scene} id=#{id} reason=#{inspect(reason)}"
    end
  end

  defp parse!(row, _), do: raise(ArgumentError, "无效领地 #{inspect(row)}")

  defp hours(%{"active_hours" => [a, b]}), do: {a, b}

  defp hours(%{"active_hours" => value}),
    do: raise(ArgumentError, "无效 active_hours #{inspect(value)}")

  defp hours(_), do: nil
end
