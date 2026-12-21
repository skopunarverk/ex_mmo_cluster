#!/usr/bin/env bash
# 本机 WSL2 侧 WireGuard + nftables 转发脚本。
# 将云端薄入口经 wg0 (10.99.0.2) 送达的游戏 QUIC (20003/udp) 与 HTTPS 后端 (24640/tcp)
# 以纯内核 DNAT 转发至宿主机物理网卡上暴露的 Docker 容器端口。
set -euo pipefail

WG_LOCAL_IP="${WG_LOCAL_IP:-10.99.0.2}"
LOCAL_LAN_IP="${LOCAL_LAN_IP:?请设置本机宿主机物理网卡 IP（如 10.0.0.29）}"
QUIC_PORT="${QUIC_PORT:-20003}"
HTTP_IN_PORT="${HTTP_IN_PORT:-24640}"
HTTP_BRIDGE_PORT="${HTTP_BRIDGE_PORT:-24641}"

# 确保 WireGuard 隧道在线
if ! ip link show wg0 >/dev/null 2>&1; then
  wg-quick up wg0
fi

sysctl -w net.ipv4.ip_forward=1 >/dev/null
nft delete table ip voxim_local_wg 2>/dev/null || true
nft -f - <<NFT
table ip voxim_local_wg {
  chain prerouting {
    type nat hook prerouting priority dstnat - 5; policy accept;
    # 云端经 wg0 转入的游戏 QUIC 与 HTTPS 后端（转发至 http_bridge）
    iifname "wg0" ip daddr ${WG_LOCAL_IP} udp dport ${QUIC_PORT} dnat to ${LOCAL_LAN_IP}:${QUIC_PORT}
    iifname "wg0" ip daddr ${WG_LOCAL_IP} tcp dport ${HTTP_IN_PORT} dnat to ${LOCAL_LAN_IP}:${HTTP_BRIDGE_PORT}
  }
  chain postrouting {
    type nat hook postrouting priority srcnat - 5; policy accept;
    ip daddr ${LOCAL_LAN_IP} udp dport ${QUIC_PORT} masquerade
    ip daddr ${LOCAL_LAN_IP} tcp dport ${HTTP_BRIDGE_PORT} masquerade
  }
}
NFT
echo "LOCAL_WG_BRIDGE_READY (${WG_LOCAL_IP} -> ${LOCAL_LAN_IP})"
nft list table ip voxim_local_wg
