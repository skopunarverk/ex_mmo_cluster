defmodule SceneServer.Movement.SharedChunkCacheTest do
  @moduledoc """
  权威层单测（水平扩展 D2 / Slice 2）：
  验证真实 `SceneServer.Native.VoximMovement` NIF 跨玩家弱引用几何缓存：
  16 个独立 `WorldResource` 并发加载同一批块时，仅编译 1 次、其余 15 次全命中共享缓存；
  且全部 `WorldResource` 回收（或移除块）后，`live_entries` 下降至释放前水平。
  """
  use ExUnit.Case, async: false

  alias SceneServer.Native.VoximMovement

  test "16 个独立碰撞世界并发加载同块时命中共享几何缓存并零重复编译" do
    # 构造唯一内容的 16³ 块，避免与同 VM 历史测试冲突。
    salt = rem(System.unique_integer([:positive]), 100) + 1

    cells =
      for z <- 0..15, y <- 0..15, x <- 0..15, into: <<>> do
        cond do
          y == 0 -> <<1>>
          y == 1 and rem(x * 7 + z * 13 + salt, 5) == 0 -> <<1>>
          true -> <<0>>
        end
      end

    {hits0, misses0, live0} = VoximMovement.chunk_cache_stats()

    parent = self()

    {holder, ref} =
      spawn_monitor(fn ->
        worlds =
          1..16
          |> Task.async_stream(
            fn i ->
              w = VoximMovement.new_world()

              # 同一内容块放在不同坐标亦共享编译几何（16 个世界 × 2 块 = 32 次加载 → 仅 1 次 miss + 31 次 hit）。
              VoximMovement.set_chunks(w, [
                {:set, {0, 0, 0}, 16, 1.0, {0.0, 0.0, 0.0}, cells},
                {:set, {i, 0, 0}, 16, 1.0, {i * 16.0, 0.0, 0.0}, cells}
              ])
            end,
            max_concurrency: 16,
            ordered: false
          )
          |> Enum.map(fn {:ok, w} -> w end)

        send(parent, {:loaded, VoximMovement.chunk_cache_stats()})

        receive do
          :release -> :ok
        end

        _ = worlds
      end)

    assert_receive {:loaded, {hits1, misses1, live1}}, 5_000
    assert misses1 - misses0 == 1
    assert hits1 - hits0 == 31
    assert live1 == live0 + 1

    # 持有进程退出后，BEAM 异步回收其全部 WorldResource，弱引用几何缓存自动归零至初始水位。
    send(holder, :release)
    assert_receive {:DOWN, ^ref, :process, ^holder, :normal}, 5_000
    assert await_live_count(live0, System.monotonic_time(:millisecond) + 1_000) == live0
  end

  defp await_live_count(expected, deadline) do
    {_, _, live} = VoximMovement.chunk_cache_stats()

    if live == expected or System.monotonic_time(:millisecond) >= deadline do
      live
    else
      Process.sleep(10)
      await_live_count(expected, deadline)
    end
  end
end
