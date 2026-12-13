# 方案 A 飞空艇实机演示启动脚本（WSL Linux 运行）
# 用法：mix run --no-start scripts/run_airship_demo.exs
port =
  case System.get_env("AIRSHIP_DEMO_PORT") do
    nil -> 18_190
    s -> String.to_integer(s)
  end

auto_demo = System.get_env("AIRSHIP_AUTO_DEMO", "1") != "0"

{:ok, _pid} =
  VoxelRegion.Vehicle.DemoServer.start_link(
    port: port,
    auto_demo: auto_demo,
    origin: {0.0, 2.0, 0.0},
    ground_y_m: 2.0,
    wind_speed_mps: 3.4,
    wind_dir_deg: 55.0,
    wind_gust_mps: 1.5
  )

IO.puts("AIRSHIP_DEMO_READY http://127.0.0.1:#{port}")
Process.sleep(:infinity)
