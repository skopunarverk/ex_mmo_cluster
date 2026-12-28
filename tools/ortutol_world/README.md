# 奥尔图托尔离线包与本地联调

启动脚本只供本地联调。共享账号、HTTP、Gate、World 和 Scene 走仓库根应用。运行环境为 WSL Linux、Elixir 1.20.5、OTP 29.1.2、Cargo、PostgreSQL 14、OpenSSL 和 curl。可用 PG_BIN 指向含 initdb 和 pg_ctl 的目录，客户端隔离副本默认位于 ../../Voxim/voxel-fullmap-fine32，另可设置 VOXIM_CLIENT_ROOT。

## 复现

在仓库根执行以下命令。已生成世界可直接执行最后一条。Python 3.10 使用本地独立包目录，预先准备项目 Mix 依赖。

```bash
export PATH="$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$PATH"
export MIX_ENV=test
d=.demo/observe/ortutol-fine32
mkdir -p "$d"
python3 -m pip install --target "$d/python" numpy==2.2.6 zstandard==0.23.0
mix compile --warnings-as-errors
bash tools/ortutol_world/build.sh
bash tools/ortutol_world/start_dual_world_server.sh --verify
```

本机也可执行 `bash .demo/observe/ortutol-fine32/start_dual_world_server.sh` 前台常驻。Ctrl+C 停服。临时账号 dual@example.test，密码 OrtutolDemo1。本地签名证书在当次运行目录 localhost.pem。轻量青岚取官方 demo-config.json 和同一套世界核参数，半径 64 m。若已有仅含不可变基底的 main-baseline 目录，脚本会复制它。正式联调可用 VOXIM_KERNEL_MANIFEST 指定配套客户端导出身份。每次使用独立临时 PostgreSQL 25481、HTTP 20080、QUIC 20083。脚本模拟邮件送达，其余走真实注册、登录、票据与角色账本。每次验证只创建一个 QUIC 客户端，连接超时 5 秒、协议阶段最多 45 秒，连接关闭后退出。临时 PG 不保留角色、编辑与登录态。

## 部署

- 设置 VOXIM_ORTUTOL_ROOT 为 world_data 目录，VOXIM_ORTUTOL_SCENE_ID 默认 100，VOXIM_ORTUTOL_FINE32_PATH 默认该目录下 fine32.vxf32。仍需现有主世界 VOXIM_M1_CONFIG、PG、账号和 Gate 配置。可写目录 VOXIM_WORLD_INSTANCES_DIR 独立于只读基底。线上期间包须保持不可变。旧基底不可混入新版目录，变更版本需安排重新部署。
- 作者输入只读。默认读取任务指定的 /mnt/d/hemifuture/Voxim/Content/TestOnly/CapitalCity/Ortutol 与 ../../Voxim/voxel-highdetail-showcase/Saved/Tests/VoxelHighDetailShowcase/orig_ultra/runs.bin，可用 --city 和 --runs 替换。直接复用客户端作者工具 vxpd.py 的定义哈希、嵌套展开与旋转约定。导入的是实体与微格占用，不生成可编辑原始建筑资产目录。细节归属按 16 m 块分组，不保留原预制件层级和独立面线附件。
- 全部基底在 `.demo/observe/ortutol-fine32/world_data/`。XYZ 半开范围为 [-192,832) × [-64,64) × [-256,768) 米。原城 640 × 480 m 覆盖 160 个三维 L0 区域。海港向负 Z 延伸，原城外按边缘高度平滑接入海床和草坡。L0–L5 按完整三维八元组复用 Reducer，VXR4 由 Payload.encode 生成并全量读回。初次空库启动由 World 读取并提交 initial.vxr 区域后像，L0 细化回包使用 VXR5，结构投影使用 VXR6。以后按日志与页前缀恢复。城市海水采用静态地形基底。
- VXF1 兼容 Voxim 的 FPack::Load，三轴 8 m 子块按坐标向下整除 2 对齐 16 m。verify_fine32.py 逐块检查 Zstd、尺寸、分组、唯一性、实体体素统计、摘要和尾部。test_roofs.py 核验四个坡向和三种瓦材的小样占用，不能替代 UE 实机阴影、摩尔纹与远近过渡验收。

详见[设计与验收记录](../../docs/10-active/cross-cutting/2026-12-28-ortutol-fine32-world-and-parallel-entry-design.md)。
