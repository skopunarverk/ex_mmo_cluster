# bin/voxim_server rpc 'Code.eval_string(File.read!("/srv/voxim/mobs/register.exs"), territories_file: "/srv/voxim/mobs/territories.json")'
# 整包先解析，登记失败立即停止。按场与领地编号重跑，保留存活数、轮次与冷却。
alias SceneServer.Mob.Territories
alias SceneServer.Movement.Scene

pack = Territories.load_file!(territories_file)
route_fn = binding()[:route_fn] || (&WorldServer.Movement.route/1)

for {scene_id, specs} <- Territories.scenes(pack) do
  {:ok, route} = route_fn.(scene_id)

  if Map.has_key?(pack, :species_catalog) do
    :ok = Scene.put_mob_species(route.scene_ref, Territories.species_catalog(pack))
  end

  if Map.has_key?(pack, :loot_tables) do
    :ok = Scene.put_mob_loot_tables(route.scene_ref, Territories.loot_tables(pack))
  end

  for spec <- specs do
    :ok = Scene.put_mob_territory(route.scene_ref, spec)

    IO.puts(
      Jason.encode!(%{
        event: :mob_territory_registered,
        scene_id: scene_id,
        territory_id: spec.id
      })
    )
  end

  Scene.observe_mobs(route.scene_ref)
end
