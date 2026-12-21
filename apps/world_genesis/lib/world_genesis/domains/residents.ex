defmodule WorldGenesis.Domains.Residents do
  @moduledoc """
  创世正交域（Residents）：声明式常驻 NPC 居民（`npc_specs`、组织/行会归属、
  一次性运营资金与创世物资）、创世队伍（`parties`）与 NPC 服务绑定。
  """

  import WorldGenesis.ParseHelpers

  alias DataService.{CharacterStore, Economy, NpcSpecs, Orders, Orgs, Parties}
  alias WorldGenesis.Domains.Economy, as: EconomyDomain

  # ---- 解析 ----

  @doc "解析 `residents` 常驻居民清单段。"
  @spec parse_residents(term()) :: {:ok, [map()]} | {:error, term()}
  def parse_residents(raw), do: parse_list(raw, &parse_resident/1, :residents)

  @doc "解析 `parties` 创世队伍清单段。"
  @spec parse_parties(term()) :: {:ok, [map()]} | {:error, term()}
  def parse_parties(raw), do: parse_list(raw, &parse_party/1, :parties)

  # ---- 预检 ----

  @doc "校验常驻居民重名、组织/公共行会类型匹配及创世物资白名单。"
  @spec validate_residents([map()], map(), MapSet.t(), MapSet.t() | nil, [map()]) :: [map()]
  def validate_residents(residents, org_map, known_materials, prod_materials, issues) do
    {_, issues} =
      Enum.reduce(residents, {MapSet.new(), issues}, fn r, {seen_names, errs} ->
        path = "residents.#{r.name}"

        errs =
          if MapSet.member?(seen_names, r.name),
            do: [issue(:duplicate_resident_name, path, "重复常驻居民名：#{r.name}") | errs],
            else: errs

        errs =
          case r.org_name do
            nil ->
              errs

            name ->
              case Map.get(org_map, name) do
                %{kind: kind} when kind in [:nation, :guild] ->
                  errs

                %{kind: other} ->
                  [
                    issue(
                      :invalid_resident_org_kind,
                      path,
                      "居民 #{r.name} 的政治组织 #{name} 类型为 #{other}（公共行会请写入 order_names）"
                    )
                    | errs
                  ]

                nil ->
                  [issue(:unknown_org_reference, path, "居民 #{r.name} 引用了未声明的组织 #{name}") | errs]
              end
          end

        errs =
          Enum.reduce(r.order_names, errs, fn order_name, acc ->
            case Map.get(org_map, order_name) do
              %{kind: :order} ->
                acc

              %{kind: other} ->
                [
                  issue(
                    :invalid_order_org_kind,
                    path,
                    "居民 #{r.name} 引用的行会 #{order_name} 类型为 #{other}，必须为 order"
                  )
                  | acc
                ]

              nil ->
                [
                  issue(
                    :unknown_org_reference,
                    path,
                    "居民 #{r.name} 引用了未声明的公共行会 #{order_name}"
                  )
                  | acc
                ]
            end
          end)

        errs =
          case r.genesis_supply do
            %{materials: %{} = mats} ->
              Enum.reduce(Map.keys(mats), errs, fn aid, acc ->
                EconomyDomain.validate_material_id(aid, known_materials, prod_materials, path, acc)
              end)

            _ ->
              errs
          end

        {MapSet.put(seen_names, r.name), errs}
      end)

    issues
  end

  @doc "校验创世队伍 slug 唯一性。"
  @spec validate_parties([map()], [map()]) :: [map()]
  def validate_parties(parties, issues) do
    {_, issues} =
      Enum.reduce(parties, {MapSet.new(), issues}, fn p, {slugs, errs} ->
        if MapSet.member?(slugs, p.slug),
          do: {slugs, [issue(:duplicate_party_slug, "parties.#{p.slug}", "重复队伍 slug：#{p.slug}") | errs]},
          else: {MapSet.put(slugs, p.slug), errs}
      end)

    issues
  end

  # ---- 收敛 ----

  @doc "幂等收敛常驻 NPC（`characters`、`npc_specs`、组织/行会、一次性运营资金与创世物资）及服务绑定。"
  @spec converge_residents(String.t(), [map()], map(), MapSet.t() | nil, keyword()) :: map()
  def converge_residents(_world_pack, [], _org_ids, _prod_set, _opts) do
    put_npc_service_bindings([], %{})
    %{total: 0, funded: 0, supplied: 0, cids: %{}}
  end

  def converge_residents(world_pack, residents, org_ids, prod_set, opts) do
    world = Keyword.get(opts, :world) || Process.whereis(VoxelRegion.World)

    report =
      Enum.reduce(residents, %{total: 0, funded: 0, supplied: 0, cids: %{}}, fn r, acc ->
        {:ok, char} = CharacterStore.ensure_npc(r.name)

        if r.org_name do
          {:ok, _} = Orgs.join(char.id, Map.fetch!(org_ids, r.org_name))
        end

        Enum.each(r.order_names, fn order_name ->
          {:ok, _} = Orders.register(char.id, Map.fetch!(org_ids, order_name))
        end)

        :ok =
          NpcSpecs.upsert(char.id, %{
            scene_id: r.scene_id,
            spawn: r.spawn,
            brain: r.brain,
            params: r.params
          })

        funded_inc =
          if r.initial_currency > 0 do
            {:ok, _} =
              Economy.grant(
                "genesis:npc_wallet:#{world_pack}:#{r.name}",
                {:character, char.id},
                r.initial_currency,
                %{world_pack: world_pack, npc_name: r.name}
              )

            1
          else
            0
          end

        supplied_inc =
          case r.genesis_supply do
            %{supply_id: sid, materials: %{} = mats} when map_size(mats) > 0 ->
              {:ok, _} = CharacterServer.Assets.supply_materials(char.id, sid, mats)
              1

            %{supply_id: sid, units_per_material: units}
            when is_integer(units) and units > 0 ->
              mat_ids =
                cond do
                  prod_set != nil ->
                    MapSet.to_list(prod_set)

                  not is_nil(world) ->
                    VoxelRegion.World.material_balances(world, char.id) |> Enum.map(& &1.material)

                  true ->
                    []
                end

              if mat_ids != [] do
                grants = Map.new(mat_ids, &{&1, units})
                {:ok, _} = CharacterServer.Assets.supply_materials(char.id, sid, grants)
                1
              else
                0
              end

            _ ->
              0
          end

        %{
          total: acc.total + 1,
          funded: acc.funded + funded_inc,
          supplied: acc.supplied + supplied_inc,
          cids: Map.put(acc.cids, r.name, char.id)
        }
      end)

    put_npc_service_bindings(residents, report.cids)
    report
  end

  @doc """
  幂等收敛创世队伍：
  - 若 `WorldServer.Party` 已在运行（如线上热补跑 `Release.apply!`），直接通过其公共 API 同步更新内存与 PG；
  - 若尚未启动（如 Release 阶段 `world_genesis` 先于 `world_server` 启动），直接幂等落库 `DataService.Parties`，
    随后由 `WorldServer.Party` 启动时无损载入。
  """
  @spec converge_parties([map()], keyword()) :: map()
  def converge_parties([], _opts), do: %{configured: 0, ensured: 0}

  def converge_parties(parties, opts) do
    party_server = Keyword.get(opts, :party_server, WorldServer.Party)

    if alive_server?(party_server) do
      ensured =
        Enum.count(parties, fn p ->
          {:ok, leader} = CharacterStore.ensure_npc(p.leader_name)

          member_cids =
            Enum.map(p.member_names, fn name ->
              {:ok, c} = CharacterStore.ensure_npc(name)
              c.id
            end)

          case WorldServer.Party.ensure_party(
                 party_server,
                 p.slug,
                 p.name,
                 leader.id,
                 member_cids
               ) do
            {:ok, _} -> true
            _ -> false
          end
        end)

      %{configured: length(parties), ensured: ensured}
    else
      if Parties.available?() do
        existing_by_slug =
          Parties.list_all()
          |> Enum.reject(&is_nil(&1.slug))
          |> Map.new(&{&1.slug, &1})

        ensured =
          Enum.count(parties, fn p ->
            {:ok, leader} = CharacterStore.ensure_npc(p.leader_name)

            member_cids =
              Enum.map(p.member_names, fn name ->
                {:ok, c} = CharacterStore.ensure_npc(name)
                c.id
              end)

            ensure_party_in_db(existing_by_slug, p.slug, p.name, leader.id, member_cids)
          end)

        %{configured: length(parties), ensured: ensured, persisted_direct: true}
      else
        %{configured: length(parties), ensured: 0, skipped: :party_store_unavailable}
      end
    end
  end

  defp ensure_party_in_db(existing_by_slug, slug, name, leader_cid, member_cids) do
    party_id =
      case Map.get(existing_by_slug, slug) do
        %{id: id} ->
          id

        nil ->
          case Parties.create_party(leader_cid, name, slug) do
            {:ok, id} -> id
            _ -> nil
          end
      end

    if is_integer(party_id) do
      Enum.each(member_cids, fn cid ->
        if cid != leader_cid, do: :ok = Parties.add_member(party_id, cid, :member)
      end)

      true
    else
      false
    end
  end

  @doc "只读审计当前已落库的 `npc_specs` 数量。"
  @spec audit() :: %{npc_specs_count: non_neg_integer()}
  def audit, do: %{npc_specs_count: length(NpcSpecs.list())}

  # ---- 内部解析与可选服务绑定 ----

  defp put_npc_service_bindings(residents, cids) do
    bindings =
      for r <- residents,
          s <- Map.get(r, :services, []) do
        %{
          scene_id: r.scene_id,
          npc_cid: Map.fetch!(cids, r.name),
          npc_name: r.name,
          service_kind: s.service_kind,
          target_id: s.target_id,
          label: s.label,
          reach_m: s.reach_m
        }
      end

    if Code.ensure_loaded?(WorldServer.ServiceDirectory) and
         function_exported?(WorldServer.ServiceDirectory, :put_npc_bindings, 1) do
      apply(WorldServer.ServiceDirectory, :put_npc_bindings, [bindings])
    end

    :ok
  end

  defp parse_resident(raw) when is_map(raw) do
    name = fetch(raw, "name", :name, nil)
    scene_id = fetch(raw, "scene_id", :scene_id, nil)
    spawn = parse_vec3(fetch(raw, "spawn", :spawn, nil))
    brain = fetch(raw, "brain", :brain, "mind_core")
    params = fetch(raw, "params", :params, %{})
    org_name = fetch(raw, "org_name", :org_name, nil)
    order_names = fetch(raw, "order_names", :order_names, [])
    initial_currency = fetch(raw, "initial_currency", :initial_currency, 0)
    genesis_supply = fetch(raw, "genesis_supply", :genesis_supply, nil)

    cond do
      not non_empty_string?(name) ->
        {:error, {:invalid_resident, :name}}

      not (is_integer(scene_id) and scene_id > 0) ->
        {:error, {:invalid_resident, name, :scene_id}}

      spawn == :invalid ->
        {:error, {:invalid_resident, name, :spawn}}

      not non_empty_string?(brain) ->
        {:error, {:invalid_resident, name, :brain}}

      not is_map(params) ->
        {:error, {:invalid_resident, name, :params}}

      org_name != nil and not non_empty_string?(org_name) ->
        {:error, {:invalid_resident, name, :org_name}}

      not (is_list(order_names) and Enum.all?(order_names, &non_empty_string?/1)) ->
        {:error, {:invalid_resident, name, :order_names}}

      not (is_integer(initial_currency) and initial_currency >= 0) ->
        {:error, {:invalid_resident, name, :initial_currency}}

      true ->
        with {:ok, supply} <- parse_genesis_supply(genesis_supply, name),
             {:ok, services} <-
               parse_list(
                 fetch(raw, "services", :services, []),
                 &parse_npc_service/1,
                 {:resident_services, name}
               ) do
          {:ok,
           %{
             name: String.trim(name),
             scene_id: scene_id,
             spawn: spawn,
             brain: String.trim(brain),
             params: params,
             org_name: if(org_name, do: String.trim(org_name), else: nil),
             order_names: Enum.map(order_names, &String.trim/1),
             initial_currency: initial_currency,
             genesis_supply: supply,
             services: services
           }}
        end
    end
  end

  defp parse_resident(_), do: {:error, {:invalid_resident, :not_a_map}}

  defp parse_genesis_supply(nil, _name), do: {:ok, nil}

  defp parse_genesis_supply(raw, name) when is_map(raw) do
    supply_id = fetch(raw, "supply_id", :supply_id, nil)
    units = fetch(raw, "units_per_material", :units_per_material, nil)
    materials = fetch(raw, "materials", :materials, nil)

    cond do
      not non_empty_string?(supply_id) ->
        {:error, {:invalid_resident_supply, name, :supply_id}}

      materials != nil and is_map(materials) ->
        parsed =
          Enum.reduce_while(materials, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
            id =
              cond do
                is_integer(k) -> k
                is_binary(k) ->
                  case Integer.parse(String.trim(k)) do
                    {n, ""} -> n
                    _ -> -1
                  end
                true -> -1
              end

            if id > 0 and is_integer(v) and v > 0,
              do: {:cont, {:ok, Map.put(acc, id, v)}},
              else: {:halt, {:error, {:invalid_resident_supply, name, :materials}}}
          end)

        with {:ok, mat_map} <- parsed do
          {:ok, %{supply_id: String.trim(supply_id), materials: mat_map, units_per_material: nil}}
        end

      is_integer(units) and units > 0 ->
        {:ok, %{supply_id: String.trim(supply_id), materials: nil, units_per_material: units}}

      true ->
        {:error, {:invalid_resident_supply, name, :units_per_material}}
    end
  end

  defp parse_genesis_supply(_, name), do: {:error, {:invalid_resident_supply, name, :not_a_map}}

  defp parse_npc_service(raw) when is_map(raw) do
    if Code.ensure_loaded?(MmoContracts.Services) do
      kind = fetch(raw, "service_kind", :service_kind, nil)
      target_id = fetch(raw, "target_id", :target_id, nil)
      label = fetch(raw, "label", :label, nil)
      reach_m = fetch(raw, "reach_m", :reach_m, apply(MmoContracts.Services, :default_reach_m, []))

      with {:ok, parsed_kind} <- apply(MmoContracts.Services, :parse_service_kind, [kind]),
           true <- non_empty_string?(target_id) and byte_size(String.trim(target_id)) <= 64,
           true <- non_empty_string?(label) and byte_size(String.trim(label)) <= 64,
           true <- apply(MmoContracts.Services, :valid_reach?, [reach_m]) do
        {:ok,
         %{
           service_kind: parsed_kind,
           target_id: String.trim(target_id),
           label: String.trim(label),
           reach_m: reach_m * 1.0
         }}
      else
        _ -> {:error, :invalid_npc_service}
      end
    else
      {:error, :services_contract_unavailable}
    end
  end

  defp parse_npc_service(_), do: {:error, :invalid_npc_service}

  defp parse_party(raw) when is_map(raw) do
    slug = fetch(raw, "slug", :slug, nil)
    name = fetch(raw, "name", :name, nil)
    leader_name = fetch(raw, "leader_name", :leader_name, nil)
    member_names = fetch(raw, "member_names", :member_names, [])

    cond do
      not non_empty_string?(slug) ->
        {:error, {:invalid_party, :slug}}

      not non_empty_string?(name) ->
        {:error, {:invalid_party, :name}}

      not non_empty_string?(leader_name) ->
        {:error, {:invalid_party, :leader_name}}

      not (is_list(member_names) and Enum.all?(member_names, &non_empty_string?/1)) ->
        {:error, {:invalid_party, :member_names}}

      true ->
        {:ok,
         %{
           slug: String.trim(slug),
           name: String.trim(name),
           leader_name: String.trim(leader_name),
           member_names: Enum.map(member_names, &String.trim/1)
         }}
    end
  end

  defp parse_party(_), do: {:error, {:invalid_party, :not_a_map}}
end
