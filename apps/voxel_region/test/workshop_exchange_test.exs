Code.require_file("../bench/workshop_exchange.exs", __DIR__)

defmodule VoxelRegion.WorkshopExchangeTest do
  @moduledoc """
  只测试。真实新目录模拟 UE 以 rename 提交一份请求，服务端仅调用测试传入的纯处理函数。
  观察就绪标志、响应文件、处理次数与服务退出。无需 World、UE、网络或数据库。
  """
  use ExUnit.Case, async: true

  @moduletag :t0
  alias VoxelRegion.WorkshopExchange

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "workshop_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, run: Path.join(root, "Run_1-A")}
  end

  defp start(ctx, handler, opts) do
    opts = Keyword.merge([poll_ms: 3, timeout_ms: 3000], opts)
    task = Task.async(fn -> WorkshopExchange.serve(ctx.root, "Run_1-A", handler, opts) end)
    assert %{"run_id" => "Run_1-A", "ready" => true} = read(ctx.run, "ready.json")
    task
  end

  defp write(run, file, bytes) do
    tmp = Path.join(run, "ue.tmp")
    File.write!(tmp, bytes)
    File.rename!(tmp, Path.join(run, file))
  end

  defp read(run, file, revision \\ nil) do
    path = Path.join(run, file)
    deadline = System.monotonic_time(:millisecond) + 2000
    wait(path, revision, deadline)
  end

  defp wait(path, revision, deadline) do
    assert System.monotonic_time(:millisecond) <= deadline, "未收到 #{path} 版本 #{inspect(revision)}"

    case File.read(path) do
      {:ok, bytes} ->
        case Jason.decode!(bytes) do
          %{"revision" => ^revision} = data ->
            data

          data when is_nil(revision) ->
            data

          _ ->
            Process.sleep(3)
            wait(path, revision, deadline)
        end

      {:error, :enoent} ->
        Process.sleep(3)
        wait(path, revision, deadline)
    end
  end

  test "真实文件完成一次并保留响应，旧目录不能复跑", ctx do
    handler = fn %{"name" => name} -> {:ok, %{title: name}} end
    task = start(ctx, handler, max_requests: 1)
    write(ctx.run, "request.json", Jason.encode!(%{revision: 7, name: "木料"}))
    assert {:ok, %{reason: :limit, processed: 1, last_revision: 7}} = Task.await(task)
    assert read(ctx.run, "response.json") == %{"revision" => 7, "ok" => true, "title" => "木料"}
    assert Enum.sort(File.ls!(ctx.run)) == ["request.json", "response.json"]
    assert {:error, :run_exists} = WorkshopExchange.serve(ctx.root, "Run_1-A", handler)
  end

  test "递增版本只交付一次，旧文件句柄保留上一回复，停止信号等当前请求完成", ctx do
    owner = self()

    handler = fn %{"revision" => n} ->
      send(owner, {:handled, n, self()})

      if n == 9 do
        receive do
          :finish -> :ok
        end
      end

      {:ok, %{"revision" => 0, ok: false, answer: 2 * n}}
    end

    task = start(ctx, handler, max_requests: 4)
    write(ctx.run, "request.json", ~s({"revision":3}))
    assert_receive {:handled, 3, _}, 1000
    old = read(ctx.run, "response.json", 3)
    assert old == %{"ok" => true, "revision" => 3, "answer" => 6}

    for n <- [3, 2] do
      write(ctx.run, "request.json", Jason.encode!(%{revision: n}))
      refute_receive {:handled, _, _}, 50
    end

    File.open!(Path.join(ctx.run, "response.json"), [:read, :binary], fn file ->
      write(ctx.run, "request.json", ~s({"revision":9}))
      assert_receive {:handled, 9, active}, 1000
      assert read(ctx.run, "response.json") == old
      write(ctx.run, "stop.json", "{}")
      send(active, :finish)
      assert {:ok, %{reason: :stop, processed: 2, last_revision: 9}} = Task.await(task)
      assert read(ctx.run, "response.json") == %{"ok" => true, "revision" => 9, "answer" => 18}
      assert Jason.decode!(IO.binread(file, :eof)) == old
    end)

    assert Enum.sort(File.ls!(ctx.run)) == ["request.json", "response.json", "stop.json"]
  end

  test "错误只传简短代码，异常与不可编码结果不阻止后续请求", ctx do
    handler = fn %{"revision" => n} ->
      case n do
        1 -> {:error, :no_power}
        2 -> {:error, {:capacity, %{detail: "内部材料记录"}}}
        3 -> {:error, %{detail: "内部材料记录"}}
        4 -> raise "内部错误"
        5 -> {:ok, %{bad: self()}}
        6 -> {:ok, %{data: String.duplicate("a", 8 * 1024 * 1024)}}
        7 -> {:ok, %{}}
      end
    end

    task = start(ctx, handler, max_requests: 7)

    for {reason, n} <-
          Enum.with_index(
            ~w(no_power capacity rejected handler_failed invalid_response response_too_large),
            1
          ) do
      write(ctx.run, "request.json", Jason.encode!(%{revision: n}))

      assert read(ctx.run, "response.json", n) == %{
               "ok" => false,
               "revision" => n,
               "error" => reason
             }
    end

    write(ctx.run, "request.json", ~s({"revision":7}))
    assert {:ok, %{processed: 7, reason: :limit}} = Task.await(task)
    assert read(ctx.run, "response.json") == %{"ok" => true, "revision" => 7}
  end

  test "请求恰到上限可以读取，超限保留最后有效回复", ctx do
    task = start(ctx, fn _ -> {:ok, %{}} end, max_requests: 2)
    write(ctx.run, "request.json", String.pad_trailing(~s({"revision":1}), 256 * 1024))
    assert %{"ok" => true} = read(ctx.run, "response.json", 1)
    write(ctx.run, "request.json", String.pad_trailing(~s({"revision":2}), 256 * 1024 + 1))
    assert {:error, :request_too_large} = Task.await(task)
    assert read(ctx.run, "response.json") == %{"ok" => true, "revision" => 1}
    refute File.exists?(Path.join(ctx.run, "ready.json"))
  end

  test "畸形文件或非正整数版本无法触发处理", ctx do
    owner = self()

    for {data, i} <-
          Enum.with_index([
            "{",
            "{}",
            ~s({"revision":0}),
            ~s({"revision":-1}),
            ~s({"revision":1.5})
          ]) do
      root = Path.join(ctx.root, Integer.to_string(i))
      input = %{root: root, run: Path.join(root, "Run_1-A")}
      task = start(input, fn _ -> send(owner, :unexpected) end, max_requests: 1)
      write(input.run, "request.json", data)
      reason = if i == 0, do: :invalid_json, else: :invalid_revision
      assert {:error, ^reason} = Task.await(task)
      assert File.ls!(input.run) == ["request.json"]
    end

    refute_received :unexpected
  end

  test "轮次名称、预算与符号链接边界", ctx do
    handler = fn _ -> {:ok, %{}} end

    for name <- ["", ".", "..", "../escape", "x/y", "x\\y", "x\n", String.duplicate("a", 65)] do
      assert {:error, :invalid_run_id} =
               WorkshopExchange.serve(ctx.root, name, handler, timeout_ms: 1)
    end

    for opts <- [
          [timeout_ms: 0],
          [timeout_ms: 600_001],
          [max_requests: 0],
          [poll_ms: -1],
          [retries: 3]
        ] do
      assert {:error, :invalid_options} = WorkshopExchange.serve(ctx.root, "bad", handler, opts)
    end

    assert File.ls!(ctx.root) == []
    other = Path.join(ctx.root, "other.json")
    File.write!(other, ~s({"revision":2}))
    task = start(ctx, handler, max_requests: 1)
    File.ln_s!(other, Path.join(ctx.run, "request.json"))
    assert {:error, :unsafe_path} = Task.await(task)
    assert File.ls!(ctx.run) == ["request.json"]
  end

  test "空闲到期和处理卡住时都撤回就绪，限时任务随服务结束", ctx do
    name = String.duplicate("X", 64)

    assert {:ok, %{reason: :timeout, processed: 0, last_revision: 0}} =
             WorkshopExchange.serve(ctx.root, name, fn _ -> :unexpected end, timeout_ms: 20)

    assert File.ls!(Path.join(ctx.root, name)) == []
    owner = self()

    handler = fn _ ->
      send(owner, {:active, self()})

      receive do
        :never -> :unexpected
      end
    end

    task = start(ctx, handler, timeout_ms: 400, max_requests: 1)
    write(ctx.run, "request.json", ~s({"revision":1}))
    assert_receive {:active, pid}, 1000
    assert {:ok, %{reason: :timeout, processed: 1, last_revision: 1}} = Task.await(task)
    refute Process.alive?(pid)

    assert read(ctx.run, "response.json") == %{
             "ok" => false,
             "revision" => 1,
             "error" => "timeout"
           }

    refute File.exists?(Path.join(ctx.run, "ready.json"))
  end
end
