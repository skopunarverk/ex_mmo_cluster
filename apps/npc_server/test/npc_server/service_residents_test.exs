defmodule NpcServer.ServiceResidentsTest do
  @moduledoc "按启动注册表的真实解析契约检查创世服务居民，不连接外部模型或启动 Scene。"
  use ExUnit.Case, async: true

  test "青岚两场景的服务执事均可独立解析大脑配置" do
    path = Path.expand("../../../../deploy/genesis/qinglan/genesis.json", __DIR__)
    %{"residents" => rows} = path |> File.read!() |> Jason.decode!()
    residents = for %{"services" => [_ | _]} = resident <- rows, do: resident
    assert length(residents) == 3
    assert MapSet.new(residents, &Map.fetch!(&1, "scene_id")) == MapSet.new([1, 2])

    for r <- residents do
      assert {module, profile} =
               NpcServer.Registry.brain(Map.fetch!(r, "brain"), Map.fetch!(r, "params"))

      assert is_atom(module) and is_map(profile)
    end
  end
end
