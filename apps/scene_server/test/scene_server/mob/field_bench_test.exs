defmodule SceneServer.Mob.FieldBench do
  use ExUnit.Case, async: false
  alias SceneServer.Mob.Field
  @warmup 50
  @samples 200

  # 复用项目默认排除的专项组，显式 --include bench 可单跑。
  @tag :slow
  @tag :bench
  test "千只野怪稳态步进，混合分布与密集交战" do
    IO.puts(
      "OTP #{System.otp_release()} Elixir #{System.version()} #{:erlang.system_info(:system_architecture)} 平地 Path 纯内存微测、不含 World/AOI/QUIC"
    )

    p = %{key: {1, 1, 1}, pos: {0, 0, 0}, hostile?: true, casting?: false, noise_level: 1}

    env = %{
      air_k: 293.15,
      wind_mps: 1,
      visibility: 1,
      heat_sources: [],
      occluded_fn: fn _, _ -> false end,
      grid_fn: fn {_, y, _} -> if y < 0, do: :solid, else: :open end,
      max_nodes: 512,
      revision: 1
    }

    for {active, ambient} <- [{16, 64}, {100, 0}] do
      field =
        Enum.reduce(1..1000, Field.new(), fn id, f ->
          pos =
            cond do
              id <= active -> {-4 - rem(id, 10), 0, div(id - 1, 10)}
              id <= active + ambient -> {50, 0, rem(id, 10)}
              true -> {id * 2 + 100, 0, 0}
            end

          {:ok, spawned, ^id} =
            Field.spawn(f, :wolf, pos,
              protected_fn: fn _ -> false end,
              yaw: 0,
              now_ms: 0,
              pack_id: :pack
            )

          spawned
        end)

      step = fn i, f ->
        {next, _} = Field.step(f, [p], env, i * 100, 0.1)
        next
      end

      warm = Enum.reduce(1..@warmup, field, step)
      assert Field.observe(warm).state_counts.combat == active

      {elapsed, {samples, final}} =
        :timer.tc(fn ->
          Enum.map_reduce(1..@samples, warm, fn i, f ->
            :timer.tc(fn -> step.(i + @warmup, f) end)
          end)
        end)

      view = Field.observe(final)
      assert view.tick_count == @warmup + @samples
      assert view.state_counts.combat == active
      assert Map.get(view.lod_counts, :ambient, 0) == ambient
      sorted = Enum.sort(samples)
      percentile = fn p -> Enum.at(sorted, ceil(length(samples) * p) - 1) end
      bytes = :erts_debug.size(final) * :erlang.system_info(:wordsize)

      IO.puts(
        "LOD=#{inspect(view.lod_counts)} 预热=#{@warmup}步 稳态=#{@warmup + 1}..#{view.tick_count} dt=100ms n=#{length(samples)} wall_us=#{elapsed} p50_us=#{percentile.(0.50)} p95_us=#{percentile.(0.95)} field_bytes=#{bytes}"
      )
    end
  end
end
