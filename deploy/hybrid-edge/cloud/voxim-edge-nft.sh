#!/usr/bin/env bash
# 云端薄入口侧 nftables 转发脚本（建议配置为 systemd oneshot 随 wg-quick@wg0 开机自启）。
# 1) 公网网卡 20003/udp -> 经 wg0 转发至本机算力节点 10.99.0.2:20003
# 2) 来自 wg0 的 LLM 网关请求 10.99.0.1:24655/tcp -> 转发至云端本地 127.0.0.1:24655
set -euo pipefail

EDGE_IFACE="${EDGE_IFACE:-eth0}"
WG_CLOUD_IP="${WG_CLOUD_IP:-10.99.0.1}"
WG_LOCAL_IP="${WG_LOCAL_IP:-10.99.0.2}"
QUIC_PORT="${QUIC_PORT:-20003}"
LLM_PORT="${LLM_PORT:-24655}"

sysctl -w net.ipv4.ip_forward=1 >/dev/null
sysctl -w "net.ipv4.conf.wg0.route_localnet=1" >/dev/null

nft -f - <<NFT
add table ip voxim_wg_prod
flush table ip voxim_wg_prod
table ip voxim_wg_prod {
  chain prerouting {
    type nat hook prerouting priority dstnat - 5; policy accept;
    iifname "${EDGE_IFACE}" udp dport ${QUIC_PORT} dnat to ${WG_LOCAL_IP}:${QUIC_PORT}
    iifname "wg0" ip daddr ${WG_CLOUD_IP} tcp dport ${LLM_PORT} dnat to 127.0.0.1:${LLM_PORT}
  }
  chain postrouting {
    type nat hook postrouting priority srcnat - 5; policy accept;
    oifname "wg0" ip daddr ${WG_LOCAL_IP} udp dport ${QUIC_PORT} masquerade
    oifname "lo" ip daddr 127.0.0.1 tcp dport ${LLM_PORT} masquerade
  }
}
NFT

# 只在 Docker 的用户链补齐本业务双向转发，保留已有规则和默认策略。
ensure_forward() {
  if iptables -w 5 -C DOCKER-USER "$@"; then
    return 0
  else
    local status=$?
    [[ $status == 1 ]] || return "$status"
  fi
  iptables -w 5 -I DOCKER-USER 1 "$@"
}

chains=$(iptables -w 5 -S)
if grep -qx -- '-N DOCKER-USER' <<<"$chains"; then
  ensure_forward -i "${EDGE_IFACE}" -o wg0 -d "${WG_LOCAL_IP}" -p udp --dport "${QUIC_PORT}" -j ACCEPT
  ensure_forward -i wg0 -o "${EDGE_IFACE}" -s "${WG_LOCAL_IP}" -p udp --sport "${QUIC_PORT}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables -w 5 -S DOCKER-USER
fi
echo "CLOUD_EDGE_NFT_READY (${EDGE_IFACE}:${QUIC_PORT}/udp -> ${WG_LOCAL_IP}:${QUIC_PORT})"
nft list table ip voxim_wg_prod
