# 混合边缘部署（云端薄入口 + WireGuard + 本机算力）

本目录沉淀青岚生产环境的**云边混合部署**模板与运维手册：由公网云服务器承担固定公网 IP、TLS 终结、静态下载分发与内核 UDP 转发，真实游戏服务端（Elixir/OTP 多 WorldShard 集群、PostgreSQL、Hindsight）运行在本机高配 Linux/WSL2 Docker 宿主机上，两端通过内核 WireGuard 隧道互联。

## 1. 网络与流量拓扑

```mermaid
flowchart LR
  Player["玩家客户端 (Hello 73)"]
  subgraph Cloud["公网云服务器（薄入口）"]
    Nginx["Nginx :443 TLS<br/>/qinglan/update/ & /download/ 本地静态"]
    CloudNft["nftables (ip voxim_wg_prod)<br/>20003/udp DNAT & 24655/tcp"]
    CloudWG["WireGuard wg0<br/>10.99.0.1/24 (51820/udp, MTU 1380)"]
    CloudLLM["云端本地 LLM 网关<br/>127.0.0.1:24655"]
  end
  subgraph Local["本机算力节点 (WSL2 + Docker)"]
    LocalWG["WSL2 WireGuard wg0<br/>10.99.0.2/24"]
    LocalNft["WSL2 nftables (ip voxim_local_wg)<br/>20003/udp & 24640->24641/tcp"]
    LLMProxy["WSL2 voxim-llm-proxy.py<br/>0.0.0.0:24655 -> 10.99.0.1:24655"]
    Bridge["http_bridge (nginx)<br/>network_mode: service:app<br/>:24641 -> 127.0.0.1:24640"]
    App["voxim-server (8C / 16G)<br/>zone_west (local) + zone_east (peer 4:4)<br/>QUIC :20003 / HTTP 127.0.0.1:24640"]
    DB["Postgres 16 (db)"]
    HS["Hindsight (2C / 4G)"]
  end

  Player -->|"HTTPS :443"| Nginx
  Player -->|"QUIC 20003/udp"| CloudNft
  Nginx -->|"/account/* /game/* -> 10.99.0.2:24640"| CloudWG
  CloudNft -->|"DNAT -> 10.99.0.2:20003"| CloudWG
  CloudWG <-->|"UDP 51820 加密隧道"| LocalWG
  LocalWG --> LocalNft
  LocalNft -->|"20003/udp"| App
  LocalNft -->|"24641/tcp"| Bridge -->|"127.0.0.1:24640 (保留 X-Real-IP)"| App
  App --> DB
  App --> HS
  App -.->|"host.docker.internal:24655"| LLMProxy -.-> LocalWG -.-> CloudWG -.-> CloudNft -.-> CloudLLM
  HS -.->|"host.docker.internal:24655"| LLMProxy
```

### 关键设计说明
- **零代码改动满足 `ClientIP` 回环校验**：`AuthServerWeb.Plugs.ClientIP` 仅信任来自回环 `127.0.0.1` 的 `X-Real-IP`。`http_bridge` 容器通过 `network_mode: "service:app"` 与 `app` 共享网络命名空间，将 `:24641` 反代至 `127.0.0.1:24640`，既避免暴露 `:24640` 又保留真实玩家 IP 限流分桶。
- **纯内核 UDP 路径**：云端与 WSL2 两侧均采用内核 `WireGuard` + `nftables` DNAT/masquerade，绕开用户态代理拷贝；双跳公网实测 `TimeProbe` RTT 中位数约 `27 ms`（`p95 <= 36 ms`，0% 丢包）。
- **Windows 宿主机 TUN 代理排除（必配）**：若 Windows 宿主机开启 Mihomo / Clash TUN 虚拟网卡，必须在 `tun.route-exclude-address` 中排除**云服务器公网 IP `/32`** 与 **`10.99.0.0/24`**，否则 `wg0` 流量会绕行代理导致延迟暴增与高抖动。
- **静态分发留在云端**：Nginx 的 `/qinglan/update/`（启动器增量块）与 `/qinglan/download/`（完整安装包）直接由云端本地磁盘提供，避免大文件下载挤占家宽上行。

## 2. 目录文件清单

| 文件 | 作用 |
| --- | --- |
| `docker-compose.local.yml.example` | 本机生产编排模板（`db` + `hindsight` + 多 WorldShard `app` + `http_bridge`） |
| `http_bridge.conf` | `http_bridge` Nginx 配置（`:24641 -> 127.0.0.1:24640`，透传 `X-Real-IP`） |
| `wsl2/voxim-local-wg-bridge.sh` | WSL2 内核 WireGuard 拉起 + `nftables` DNAT 转发脚本 |
| `wsl2/voxim-llm-proxy.py` | WSL2 到云端 LLM 网关的轻量化 TCP 透传代理（`:24655`） |
| `cloud/voxim-edge-nft.sh` | 云端薄入口 `nftables` 转发规则脚本（可固化为 systemd 服务） |

## 3. 首次初始化步骤

### 3.1 云端薄入口
1. 配置内核 WireGuard `/etc/wireguard/wg0.conf`（`Address = 10.99.0.1/24`，`ListenPort = 51820`，`MTU = 1380`，`Peer` 指向本机公钥 `AllowedIPs = 10.99.0.2/32`），启用 `systemctl enable --now wg-quick@wg0`。
2. 确认云端防火墙/安全组放行 `443/tcp`、`20003/udp`、`51820/udp`。
3. 停用云端原有业务容器（保留数据卷用于应急回滚）并暂停 `qinglan-memory-guard` 定时任务。
4. 将云端 Nginx 业务 API `proxy_pass` 改为 `http://10.99.0.2:24640;`（保留 `/qinglan/update/` 与 `/qinglan/download/` 本地静态配置），`nginx -t && systemctl reload nginx`。
5. 安装并持久化云端转发规则：
   ```bash
   sudo install -m 0755 cloud/voxim-edge-nft.sh /usr/local/sbin/voxim-edge-nft.sh
   sudo tee /etc/systemd/system/voxim-edge-nft.service >/dev/null <<'UNIT'
   [Unit]
   Description=Voxim Cloud Edge nftables Forwarder
   After=network-online.target docker.service wg-quick@wg0.service
   Wants=network-online.target wg-quick@wg0.service
   PartOf=wg-quick@wg0.service

   [Service]
   Type=oneshot
   RemainAfterExit=yes
   Environment=EDGE_IFACE=eth0
   ExecStart=/usr/local/sbin/voxim-edge-nft.sh

   [Install]
   WantedBy=multi-user.target
   UNIT
   sudo systemctl daemon-reload
   sudo systemctl enable --now voxim-edge-nft.service
   ```

   依据 [nft 原子替换](https://wiki.nftables.org/wiki-nftables/index.php/Atomic_rule_replacement) 和 [Docker 转发规则](https://docs.docker.com/engine/network/firewall-iptables/)，一次提交业务 NAT 表，只向已有 DOCKER-USER 链补精确规则。连续重启入口两次比对链输出，历史宽规则保留并记录到 journal，单独评估清理。Docker 重建链后重启入口重新核对。

### 3.2 本机 WSL2（Ubuntu-22.04，开启 systemd 与 mirrored 网络）
1. 配置 `/etc/wireguard/wg0.conf`（`Address = 10.99.0.2/24`，`MTU = 1380`，`Endpoint = <CLOUD_PUBLIC_IP>:51820`，`AllowedIPs = 10.99.0.1/32`，`PersistentKeepalive = 25`）。
2. 安装桥接脚本与 LLM 代理为 systemd 常驻服务：
   ```bash
   sudo install -m 0755 wsl2/voxim-local-wg-bridge.sh /usr/local/sbin/voxim-local-wg-bridge.sh
   sudo install -m 0755 wsl2/voxim-llm-proxy.py /usr/local/sbin/voxim-llm-proxy.py
   ```
   创建 `/etc/systemd/system/voxim-local-wg-bridge.service`（`Type=oneshot`，`RemainAfterExit=yes`，`Environment=LOCAL_LAN_IP=<本机物理网卡IP>`，`ExecStart=/usr/local/sbin/voxim-local-wg-bridge.sh`）和 `voxim-llm-proxy.service`（`ExecStart=/usr/bin/python3 /usr/local/sbin/voxim-llm-proxy.py`，`Restart=always`），执行 `systemctl daemon-reload && systemctl enable --now voxim-local-wg-bridge.service voxim-llm-proxy.service`。
3. **WSL2 永久防空闲休眠（必配，否则无终端打开约 8 秒后 `Ubuntu-22.04` 自动 `Stopped` 导致 `wg0` 与 `:24655` 断联）**：
   - 按 [WSL 全局配置](https://learn.microsoft.com/windows/wsl/wsl-config) 编辑 `%USERPROFILE%\.wslconfig`，下次计划重启 WSL 后核验。代理按 [asyncio streams](https://docs.python.org/3.10/library/asyncio-stream.html) 转发 EOF，回环测试应能在客户端半关闭后读完响应。上游建连限时 10 秒，异常只记类型。
     ```ini
     [wsl2]
     networkingMode=mirrored
     dnsTunneling=true
     firewall=true
     autoProxy=true
     vmIdleTimeout=-1

     [experimental]
     autoMemoryReclaim=gradual
     ```
   - 在 Windows 用户开机启动目录 `%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\voxim-wsl-keepalive.vbs` 放置后台保活句柄（`CreateObject("WScript.Shell").Run "wsl.exe -d Ubuntu-22.04 -u root -- sleep infinity", 0, False`），确保 `wslservice.exe` 始终持有 `Ubuntu-22.04` 活跃会话。

### 3.3 本机生产容器栈
1. 在外置生产目录（如 `D:\voxim_qinglan_prod\`）拷贝 `docker-compose.local.yml.example` 为 `docker-compose.yml`、拷贝 `http_bridge.conf`，准备 `.env`（`VOXIM_HOST_IP`、`VOXIM_VERSION`、`MMO_DB_*`）与 `data/` 目录（**严禁将 `.env` 与私钥提交入库**）。
2. 首次或升级协议/分片前，务必先用最新 `pg_dump` 在隔离库与隔离端口做一次完整预演，确认零报错与零 `clear_unpublished`。

青岚 r8 的 FlashRank 每批 32 条，LOW、MID 和默认候选上限均为 30，保持每条 192 tokens。交互人物和地点仍用 MID 检索，主题与后台自动召回用 LOW，单批重排。节点总并发 2，后台写入与召回合计最多占 1 槽，交互优先且整批截止仍为 2000 ms；单批重排尾延下 `NPC_HINDSIGHT_TIMEOUT_COOLDOWN_MS` 收紧为 `500` ms，避免多 NPC 突发时旧 5 秒冷却锁死双槽。用 `NpcServer.MindCore.MemoryLimiter.observe()` 分车道查看在途和等待数。变更候选上限时应在相同库和问句下复核事实重合率及双路耗时。

## 4. 多 WorldShard 版本切流与回滚 SOP

### 切流顺序（以 `X = 512 m / rx = 8` 双分片 + Hello 73 升级为例）
1. **预传客户端增量块**（不激活 `public` 频道，对现网零影响）：
   `python Launcher/deploy/upload.py upload --repo <repo> --execute-after-go`
2. **停服与静默备库**：
   ```bash
   docker compose stop http_bridge app
   docker exec voxim_qinglan_local-db-1 pg_dump -U voxim -d voxim_qinglan_playtest -Fc > backups/pg-pre-upgrade.dump
   ```
3. **更新镜像与 catalog 挂载**（`VOXIM_TOPOLOGY` / `VOXIM_M1_CONFIG` / `VOXIM_KERNEL_MANIFEST`），执行**一次性幂等数据库迁移与分片拆分**（必须在拉起分片 `app` 前执行）：
   ```bash
   docker compose run --rm --no-deps --entrypoint /app/bin/voxim_server app eval '
     DataService.Release.migrate();
     {:ok, _} = Application.ensure_all_started(:data_service);
     IO.inspect(CharacterServer.Migration.backfill_from_voxel_tables(0x4ecf1f7864707144), label: :char_backfill);
     IO.inspect(VoxelRegion.ShardMigration.split_default_shard_from_topology!(0x4ecf1f7864707144, "/demo-sharded/topology.json"), label: :shard_split)
   '
   ```
4. **同时重建 `app` 与 `http_bridge`**（因 `http_bridge` 使用 `network_mode: "service:app"`，重建 `app` 后必须一并重建 `http_bridge`）：
   ```bash
   docker compose up -d --force-recreate app http_bridge
   ```
5. **验收日志与数据完整性**：确认日志出现 `voxim_topology_ready`、`voxim_quic_listener port=20003`、`floating_island_boot`，且 `clear_unpublished` 为 `0`、`voxel_page_segment` 行数与切前一致。
6. **激活启动器频道并更新完整 ZIP**：
   `VOXIM_LAUNCHER_PUBLIC_KEY=<ed25519_pub> python Launcher/deploy/upload.py activate --repo <repo> --execute-after-go`

### 快速回滚（< 60 秒）
1. 停本机 `app` 与 `http_bridge`，恢复切流前的 `docker-compose.yml` 备份。
2. 用切流前 `pg-pre-upgrade.dump` 覆盖恢复数据库（`pg_restore --clean --if-exists --no-owner --no-privileges`）。
3. `docker compose up -d --force-recreate app http_bridge`；若涉及客户端协议升级，同步将旧版 `channels/public.json` 与 `.sig` 备份恢复并重新 `activate`。
4. 如需整机回切云端，在云端还原原 Nginx 配置、删除 `nft table ip voxim_wg_prod` 并拉起云端原业务容器即可。
