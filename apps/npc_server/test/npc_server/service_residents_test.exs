defmodule NpcServer.ServiceResidentsTest do
  @moduledoc "按启动注册表的真实解析契约检查创世服务居民，不连接外部模型或启动 Scene。"
  use ExUnit.Case, async: true

  test "青岚两场景的服务执事均可独立解析大脑配置" do
    path = Path.expand("../../../../deploy/genesis/qinglan/genesis.json", __DIR__)
    {:ok, manifest} = WorldServer.Genesis.Manifest.load_file(path)
    residents = Enum.filter(manifest.residents, &(&1.services != []))
    assert length(residents) == 3

    for r <- residents do
      assert {module, profile} = NpcServer.Registry.brain(r.brain, r.params)
      assert is_atom(module) and is_map(profile)
    end
  end
end
