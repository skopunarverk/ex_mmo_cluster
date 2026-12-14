# 低温结构与局部凝结雾

全局系统功能。只投影观察者看到的水汽凝结雾，不创建水汽库存、不改气候场或液相质量、不重复收取潜热。没有新遮挡、伤害或窒息判定。既有热端口负责制冷功、传热及回温。

## 依据与选择

- [美国国家气象局的成雾条件](https://www.weather.gov/lmk/fog_tutorial)说明湿空气冷却至饱和可形成雾。[Alduchov 与 Eskridge 水面 Magnus 近似](https://www.silabs.com/documents/public/application-notes/AN607.pdf#page=26)沿用身体蒸发公式。以当前权威天气的相对湿度和气温算水汽分压。只有冷端低于露点才有额外光学贡献。取相对环境饱和压的超额比例，水面近似限于 −40 到 60 °C，不外推为冰相物理。极冷结构按下限取值。
- 空间美术标定复用 MmoContracts.Weather.smoothstep/3。完整 XYZ 中，最大半尺寸每米给 12 米影响半径，上限 12 米。温压差与距离权重相乘，多源取最强，局部与背景雾取较强者。该半径和归一化是玩法尺度，不能解释为雾滴物理扩散距离。1 m、5 kg、245 K 的表面球与其他满足条件的冷结构走同一路径，不读预设名。
- [天气与世界钟](../cross-cutting/2026-11-26-server-authoritative-weather-and-clock-design.md)单独拥有天气。World 随已有的身体接触采样，在热结构遍历中收集非飞行、启用热端口、已确认的表面冷结构。Scene 的 Player 在观察点采样天气并仅在最终发帧时合成局部雾，保留干净的背景帧。继续使用 UE 的 WeatherFrame.fog 通道，表现范围是该观察者的视野，不能在远处看见独立雾团。

```mermaid
flowchart LR
  Body[Player 每秒报告胶囊] --> World[World 已提交的冷端]
  World -->|邻近温度和距离权重| Player[本玩家]
  Weather[空间气温与湿度] --> Player
  Player -->|原有可靠 WeatherFrame| UE[现有 UDW 雾]
```

只接纳当前请求的响应。离开、回温、消散时退回自然天气。前一次采样无回执时，下次身体报告释放局部贡献，不另起定时器。全程不写宏观快照或地图天气。Player.observe 的 local_fog 为局部增量强度，客户端沿用已有天气读数。

## 验证计划

在独立 WSL Linux 副本以 mix test --no-start 运行相关文件内新增用例。World 使用已有冷阱集成夹具，以非预设名的自组冷球检查真实施放、近处命中、同 XZ 高处和消散后清空。Scene 以天气样本和 Player 消息边界验证湿度门槛、恢复自然雾和陈旧回执。检查原天气同步的无雾路径。无 UE 或线上服务，不据此声称真实双客户端验收。

## 2026-12-13 结果

- WSL Linux，Elixir 1.20.5 / OTP 29.1.2。独立目录 `/home/dyz/mist-jeYQnfYG` 使用任务开工时 apps 副本，增量同步本片文件和 World 接触入口，保持当时 596cab4c 目录。自组程序使用预设相同关键参数，额外的 1 秒消散只用于检查撤回。
- `cd apps/voxel_region && mix test --no-start test/magic_p2a_world_test.exs:264` 从缺失采样响应到 1 通过，日志 `red-world.log`、`final-world.log`。
- `cd apps/scene_server && mix test --no-start test/scene_server/movement/weather_sync_test.exs` 共 5 通过。扩大至同文件已有场景，是因为登录、移动平滑、移交、天气重启的发帧出口共同经过投影。额外失败来自独立 Scene 仅有配置 ETS，无法像天气主进程那样直读宏观帧，遂改为复用玩家已有的宏观快照、天气时钟和配置。证据 `red-scene.log`、`remote-red.log`、`final-scene.log`。
- 两段接口分开验证，未在本片启动正式 UE 或联网服务。进入/离开按身体报告更新，变化在下次有效采样可见，非逐渲染帧刷新。

提交前在隔离的暂存源码上复现了天气夹具退出竞争（seed 416613），原测试进程退出和 on_exit 同时停止监督树。按 Elixir 1.20.5 ExUnit.Callbacks 的 start_supervised! 生命周期契约，将天气监督树交给测试监督进程，在 Scene 退出后统一回收，保留 :rest_for_one 顺序。
