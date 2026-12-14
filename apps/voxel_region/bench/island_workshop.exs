# 只测试。文件交换限定在本次 UE 工作台目录，完全隔离正式魔法目录和两个在线世界。
Code.require_file("workshop_exchange.exs", __DIR__)
Code.require_file("workshop_flight.exs", __DIR__)

alias VoxelRegion.{Damage, WorkshopExchange, WorkshopFlight}
alias VoxelRegion.Magic.CouplingProgram

run_id =
  case System.argv() do
    [id] -> id
    ["--", id] -> id
    _ -> raise ArgumentError, "需要一个未使用的运行名"
  end

# 与青岚已发布物性目录比对，不允许缺失时另造密度。
root = Path.expand("../../../../Voxim", __DIR__)
digest = "d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199"

properties =
  Damage.load(Path.join(root, "Content/Voxel/Properties/Playable/Published/#{digest}.json"))

unless Base.encode16(properties.digest, case: :lower) == digest,
  do: raise(ArgumentError, "工作台物性目录与已发布摘要不符")

catalog = CouplingProgram.catalog()

IO.puts(
  Jason.encode!(%{
    event: "workshop_start",
    run_id: run_id,
    properties: digest,
    experimental_magic: Base.encode16(catalog.digest, case: :lower)
  })
)

handler = fn request ->
  result = WorkshopFlight.run(request, properties, catalog)

  summary =
    case result do
      {:ok, data} -> data |> Map.delete(:frames) |> Map.put(:frames, length(data.frames))
      {:error, reason} -> %{error: inspect(reason, limit: 4, printable_limit: 150)}
    end

  IO.puts(
    Jason.encode!(Map.merge(summary, %{event: "workshop_result", revision: request["revision"]}))
  )

  result
end

case WorkshopExchange.serve(Path.join(root, "Saved/IslandWorkshop"), run_id, handler) do
  {:ok, summary} -> IO.puts(Jason.encode!(Map.put(summary, :event, "workshop_stop")))
  {:error, reason} -> raise "工作台退出，原因 #{inspect(reason)}"
end
