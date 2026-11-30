#!/usr/bin/env bash
# 该脚本使用 nftables 实现端口转发功能，支持 TCP 和 UDP 协议
# Author: https://hx.dxclouds.com

# 遇到错误立即退出，未定义变量报错，并让 ERR trap 在函数中生效
set -Eeuo pipefail

# 交互式读取转发参数
read -rp "请输入本机转发端口 (FORWARD_PORT): " FORWARD_PORT
read -rp "请输入目标 IP (TARGET_IP): " TARGET_IP
read -rp "请输入目标端口 (TARGET_PORT): " TARGET_PORT
read -rp "请输入接收转发流量的网卡 (INGRESS_INTERFACE): " INGRESS_INTERFACE
read -rp "请输入允许访问的源 IPv4 地址或 CIDR (SOURCE_CIDR): " SOURCE_CIDR

# 配置文件路径
NFT_CONF="/etc/nftables.d/strongzhan-vpn-port-forward.nft"
NFT_SERVICE="/etc/systemd/system/strongzhan-vpn-port-forward.service"
NFT_SERVICE_NAME="strongzhan-vpn-port-forward.service"
SYSCTL_CONF="/etc/sysctl.d/99-nft-forward.conf"
TABLE_NAME="strongzhan_vpn_port_forward"

NFT_BIN=""
NFT_CANDIDATE=""
NFT_SERVICE_CANDIDATE=""
NFT_TABLE_BACKUP=""
NFT_CONF_BACKUP=""
NFT_SERVICE_BACKUP=""
NFT_ROLLBACK_BATCH=""
SYSCTL_CONF_BACKUP=""
ORIGINAL_IP_FORWARD=""
TABLE_EXISTED=false
NFT_CONF_EXISTED=false
NFT_SERVICE_EXISTED=false
NFT_SERVICE_WAS_ENABLED=false
SYSCTL_CONF_EXISTED=false
SYSCTL_STATE_SAVED=false
SYSTEMD_AVAILABLE=false
ROLLBACK_NEEDED=false

cleanup() {
  rm -f -- "${NFT_CANDIDATE}" "${NFT_SERVICE_CANDIDATE}" \
    "${NFT_TABLE_BACKUP}" "${NFT_CONF_BACKUP}" \
    "${NFT_SERVICE_BACKUP}" "${NFT_ROLLBACK_BATCH}" \
    "${SYSCTL_CONF_BACKUP}"
}

rollback() {
  local exit_status=$?

  trap - ERR
  set +e

  if [[ "${ROLLBACK_NEEDED}" == true ]]; then
    echo "配置失败，正在恢复原有端口转发表和配置文件。" >&2

    : > "${NFT_ROLLBACK_BATCH}"
    if "${NFT_BIN}" list table ip "${TABLE_NAME}" >/dev/null 2>&1; then
      printf 'delete table ip %s\n' "${TABLE_NAME}" >> "${NFT_ROLLBACK_BATCH}"
    fi
    if [[ "${TABLE_EXISTED}" == true ]]; then
      cat "${NFT_TABLE_BACKUP}" >> "${NFT_ROLLBACK_BATCH}"
    fi
    if [[ -s "${NFT_ROLLBACK_BATCH}" ]]; then
      "${NFT_BIN}" -f "${NFT_ROLLBACK_BATCH}" >/dev/null 2>&1
    fi

    if [[ "${NFT_CONF_EXISTED}" == true ]]; then
      cp -a -- "${NFT_CONF_BACKUP}" "${NFT_CONF}"
    else
      rm -f -- "${NFT_CONF}"
    fi

    if [[ "${SYSCTL_STATE_SAVED}" == true ]]; then
      if [[ "${SYSCTL_CONF_EXISTED}" == true ]]; then
        cp -a -- "${SYSCTL_CONF_BACKUP}" "${SYSCTL_CONF}"
      else
        rm -f -- "${SYSCTL_CONF}"
      fi
      sysctl -w "net.ipv4.ip_forward=${ORIGINAL_IP_FORWARD}" >/dev/null 2>&1
    fi

    if [[ "${SYSTEMD_AVAILABLE}" == true ]]; then
      if [[ "${NFT_SERVICE_EXISTED}" == true ]]; then
        cp -a -- "${NFT_SERVICE_BACKUP}" "${NFT_SERVICE}"
      else
        rm -f -- "${NFT_SERVICE}"
      fi
      systemctl daemon-reload >/dev/null 2>&1
      if [[ "${NFT_SERVICE_WAS_ENABLED}" == true ]]; then
        systemctl enable "${NFT_SERVICE_NAME}" >/dev/null 2>&1
      else
        systemctl disable "${NFT_SERVICE_NAME}" >/dev/null 2>&1
      fi
    fi
  fi

  cleanup
  exit "${exit_status}"
}

trap cleanup EXIT
trap rollback ERR

# 检查是否以 root 权限运行
if [[ "${EUID}" -ne 0 ]]; then
  echo "请以 root 权限运行此脚本。"
  exit 1
fi

# 自动安装 nftables，支持主流 Linux 发行版
install_nftables() {
  echo "未找到 nft 命令，正在尝试自动安装 nftables..."

  if command -v apt-get >/dev/null 2>&1; then
    # Debian / Ubuntu
    apt-get update -qq && apt-get install -y nftables
  elif command -v dnf >/dev/null 2>&1; then
    # Fedora / RHEL 8+ / AlmaLinux / Rocky Linux
    dnf install -y nftables
  elif command -v yum >/dev/null 2>&1; then
    # CentOS 7 / 旧版 RHEL
    yum install -y nftables
  elif command -v zypper >/dev/null 2>&1; then
    # openSUSE / SLES
    zypper install -y nftables
  elif command -v pacman >/dev/null 2>&1; then
    # Arch Linux / Manjaro
    pacman -Sy --noconfirm nftables
  elif command -v apk >/dev/null 2>&1; then
    # Alpine Linux
    apk add --no-cache nftables
  elif command -v emerge >/dev/null 2>&1; then
    # Gentoo
    emerge --ask=n net-firewall/nftables
  else
    echo "无法识别的包管理器，请手动安装 nftables 后重试。"
    exit 1
  fi

  # 安装后再次确认
  if ! command -v nft >/dev/null 2>&1; then
    echo "nftables 安装失败，请手动排查。"
    exit 1
  fi

  echo "nftables 安装成功。"
}

# 检查 nft 命令是否存在，不存在则自动安装
if ! command -v nft >/dev/null 2>&1; then
  install_nftables
fi

NFT_BIN="$(command -v nft)"

# 校验端口必须为纯数字
if ! [[ "${FORWARD_PORT}" =~ ^[0-9]+$ && "${TARGET_PORT}" =~ ^[0-9]+$ ]]; then
  echo "端口必须为数字。"
  exit 1
fi

# 校验端口范围 1-65535
if (( FORWARD_PORT < 1 || FORWARD_PORT > 65535 || TARGET_PORT < 1 || TARGET_PORT > 65535 )); then
  echo "端口值必须在 1-65535 范围内。"
  exit 1
fi

# 校验 IPv4 地址，避免无效地址或 nftables 语句进入配置
is_ipv4() {
  local address="$1"
  local octet
  local -a octets

  IFS='.' read -r -a octets <<< "${address}"
  [[ "${#octets[@]}" -eq 4 ]] || return 1

  for octet in "${octets[@]}"; do
    [[ "${octet}" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    (( 10#${octet} <= 255 )) || return 1
  done
}

is_ipv4_or_cidr() {
  local value="$1"
  local address="${value%%/*}"
  local prefix

  is_ipv4 "${address}" || return 1
  if [[ "${value}" == */* ]]; then
    prefix="${value#*/}"
    [[ "${prefix}" =~ ^(0|[1-9]|[12][0-9]|3[0-2])$ ]] || return 1
  fi
}

if ! is_ipv4 "${TARGET_IP}"; then
  echo "目标 IP 必须是有效的 IPv4 地址。"
  exit 1
fi

if ! is_ipv4_or_cidr "${SOURCE_CIDR}"; then
  echo "允许的源地址必须是有效的 IPv4 地址或 CIDR。"
  exit 1
fi

if ! [[ "${INGRESS_INTERFACE}" =~ ^[[:alnum:]_.:-]{1,15}$ ]] || \
   [[ ! -e "/sys/class/net/${INGRESS_INTERFACE}" ]]; then
  echo "接收流量的网卡名称无效或网卡不存在。"
  exit 1
fi

# 生成只管理专用表的 nftables 配置，不修改系统或其他程序的规则
NFT_CANDIDATE="$(mktemp)"
NFT_TABLE_BACKUP="$(mktemp)"
NFT_CONF_BACKUP="$(mktemp)"
NFT_SERVICE_BACKUP="$(mktemp)"
NFT_ROLLBACK_BATCH="$(mktemp)"
SYSCTL_CONF_BACKUP="$(mktemp)"

cat > "${NFT_CANDIDATE}" <<EOF
add table ip ${TABLE_NAME}
add chain ip ${TABLE_NAME} prerouting { type nat hook prerouting priority dstnat; policy accept; }
add chain ip ${TABLE_NAME} postrouting { type nat hook postrouting priority srcnat; policy accept; }
flush chain ip ${TABLE_NAME} prerouting
flush chain ip ${TABLE_NAME} postrouting

add rule ip ${TABLE_NAME} prerouting iifname "${INGRESS_INTERFACE}" ip saddr ${SOURCE_CIDR} fib daddr type local tcp dport ${FORWARD_PORT} dnat to ${TARGET_IP}:${TARGET_PORT}
add rule ip ${TABLE_NAME} prerouting iifname "${INGRESS_INTERFACE}" ip saddr ${SOURCE_CIDR} fib daddr type local udp dport ${FORWARD_PORT} dnat to ${TARGET_IP}:${TARGET_PORT}
add rule ip ${TABLE_NAME} postrouting iifname "${INGRESS_INTERFACE}" ip saddr ${SOURCE_CIDR} ct status dnat ip daddr ${TARGET_IP} tcp dport ${TARGET_PORT} masquerade
add rule ip ${TABLE_NAME} postrouting iifname "${INGRESS_INTERFACE}" ip saddr ${SOURCE_CIDR} ct status dnat ip daddr ${TARGET_IP} udp dport ${TARGET_PORT} masquerade
EOF

# 先验证完整事务，再备份并替换专用表；失败时 ERR trap 自动恢复
"${NFT_BIN}" --check -f "${NFT_CANDIDATE}"

if "${NFT_BIN}" list table ip "${TABLE_NAME}" > "${NFT_TABLE_BACKUP}" 2>/dev/null; then
  TABLE_EXISTED=true
fi

install -d -m 0755 "$(dirname "${NFT_CONF}")"
if [[ -e "${NFT_CONF}" ]]; then
  cp -a -- "${NFT_CONF}" "${NFT_CONF_BACKUP}"
  NFT_CONF_EXISTED=true
fi

ORIGINAL_IP_FORWARD="$(sysctl -n net.ipv4.ip_forward)"
SYSCTL_STATE_SAVED=true
if [[ -e "${SYSCTL_CONF}" ]]; then
  cp -a -- "${SYSCTL_CONF}" "${SYSCTL_CONF_BACKUP}"
  SYSCTL_CONF_EXISTED=true
fi

if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  SYSTEMD_AVAILABLE=true
  NFT_SERVICE_CANDIDATE="$(mktemp)"
  cat > "${NFT_SERVICE_CANDIDATE}" <<EOF
[Unit]
Description=VPN scoped nftables port forwarding
After=nftables.service systemd-sysctl.service
Before=network-pre.target
Wants=network-pre.target

[Service]
Type=oneshot
ExecStart=${NFT_BIN} --check -f ${NFT_CONF}
ExecStart=${NFT_BIN} -f ${NFT_CONF}

[Install]
WantedBy=multi-user.target
EOF

  if [[ -e "${NFT_SERVICE}" ]]; then
    cp -a -- "${NFT_SERVICE}" "${NFT_SERVICE_BACKUP}"
    NFT_SERVICE_EXISTED=true
  fi
  if systemctl is-enabled --quiet "${NFT_SERVICE_NAME}"; then
    NFT_SERVICE_WAS_ENABLED=true
  fi
fi

ROLLBACK_NEEDED=true
install -m 0644 "${NFT_CANDIDATE}" "${NFT_CONF}"
"${NFT_BIN}" -f "${NFT_CONF}"

# 规则成功加载后再开启转发，避免在防火墙事务失败时留下路由状态
cat > "${SYSCTL_CONF}" <<EOF
net.ipv4.ip_forward=1
EOF
sysctl -w net.ipv4.ip_forward=1 >/dev/null

# 若系统使用 systemd，仅启用本脚本的专用服务，不重启全局 nftables 服务
if [[ "${SYSTEMD_AVAILABLE}" == true ]]; then
  install -m 0644 "${NFT_SERVICE_CANDIDATE}" "${NFT_SERVICE}"
  systemctl daemon-reload
  systemctl enable "${NFT_SERVICE_NAME}" >/dev/null
fi

ROLLBACK_NEEDED=false

# 输出最终配置信息
echo "nftables 端口转发配置成功。"
echo "本机转发端口 : ${FORWARD_PORT}"
echo "目标主机     : ${TARGET_IP}"
echo "目标端口     : ${TARGET_PORT}"
echo "接收网卡     : ${INGRESS_INTERFACE}"
echo "允许的源地址 : ${SOURCE_CIDR}"
echo "配置文件     : ${NFT_CONF}"
