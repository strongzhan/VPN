#!/bin/bash
# Hysteria2 Installation Script
# Author: https://hx.dxclouds.com

GREEN="\033[32m"
RED="\033[31m"
YELLOW="\033[33m"
CYAN="\033[36m"
RESET="\033[0m"

SERVER_ADDRESS=""
SERVER_ENDPOINT=""
CERT_PIN_SHA256=""

if [[ $EUID -ne 0 ]]; then
    clear
    echo -e "${RED}Error: This script must be run as root!${RESET}" 1>&2
    exit 1
fi

# 检测操作系统类型
detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        DETECTED_OS=$NAME
        OS_VERSION=$VERSION_ID
    elif type lsb_release >/dev/null 2>&1; then
        DETECTED_OS=$(lsb_release -si)
        OS_VERSION=$(lsb_release -sr)
    elif [ -f /etc/lsb-release ]; then
        . /etc/lsb-release
        DETECTED_OS=$DISTRIB_ID
        OS_VERSION=$DISTRIB_RELEASE
    elif [ -f /etc/debian_version ]; then
        DETECTED_OS=Debian
        OS_VERSION=$(cat /etc/debian_version)
    elif [ -f /etc/SuSe-release ]; then
        DETECTED_OS=openSUSE
    elif [ -f /etc/redhat-release ]; then
        DETECTED_OS=$(cat /etc/redhat-release | awk '{print $1}')
    else
        DETECTED_OS=$(uname -s)
        OS_VERSION=$(uname -r)
    fi
}

# 安装必要的包
install_packages() {
    detect_os
    
    echo "检测到操作系统: $DETECTED_OS $OS_VERSION"
    
    if command -v apt-get &> /dev/null; then
        echo "使用 APT 包管理器..."
        apt-get update -y
        apt-get install -y curl wget openssl gawk ca-certificates
    elif command -v yum &> /dev/null; then
        echo "使用 YUM 包管理器..."
        yum update -y
        yum install -y epel-release
        yum install -y curl wget openssl gawk ca-certificates
    elif command -v dnf &> /dev/null; then
        echo "使用 DNF 包管理器..."
        dnf update -y
        dnf install -y curl wget openssl gawk ca-certificates
    elif command -v zypper &> /dev/null; then
        echo "使用 Zypper 包管理器..."
        zypper refresh
        zypper install -y curl wget openssl gawk ca-certificates
    elif command -v pacman &> /dev/null; then
        echo "使用 Pacman 包管理器..."
        pacman -Syu --noconfirm
        pacman -S --noconfirm curl wget openssl gawk ca-certificates
    else
        echo "错误: 未找到支持的包管理器!"
        echo "请手动安装以下依赖: curl wget openssl gawk ca-certificates"
        exit 1
    fi
}

# 检查并启用 systemd 服务
check_systemd() {
    if ! command -v systemctl &> /dev/null; then
        echo "警告: systemctl 未找到，可能不支持 systemd"
        echo "请手动管理 hysteria 服务"
        return 1
    fi
    return 0
}

# 生成随机密码
generate_password() {
    if [ -f /proc/sys/kernel/random/uuid ]; then
        HYSTERIA_PASSWORD=$(cat /proc/sys/kernel/random/uuid)
    else
        HYSTERIA_PASSWORD=$(openssl rand -hex 16)
    fi
}

# 获取端口
get_port() {
    read -t 15 -p "回车或等待15秒为随机端口，或者自定义端口请输入(1-65535): " SERVER_PORT
    if [ -z "$SERVER_PORT" ]; then
        if command -v shuf &> /dev/null; then
            SERVER_PORT=$(shuf -i 2000-65000 -n 1)
        else
            SERVER_PORT=$((RANDOM % 63000 + 2000))
        fi
    fi
    
    if ! [[ "$SERVER_PORT" =~ ^[0-9]+$ ]] || [ "$SERVER_PORT" -lt 1 ] || [ "$SERVER_PORT" -gt 65535 ]; then
        echo "错误: 端口必须是 1-65535 之间的数字"
        exit 1
    fi
}

# 验证IPv4地址
is_valid_ipv4() {
    local address="$1"
    local octet
    local -a octets

    [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS='.' read -r -a octets <<< "$address"
    for octet in "${octets[@]}"; do
        if [[ ${#octet} -gt 1 && "$octet" == 0* ]] || (( 10#$octet > 255 )); then
            return 1
        fi
    done
}

# 验证IPv6地址（不接受区域标识符或IPv4映射形式）
is_valid_ipv6() {
    local address="$1"
    local left right remainder group
    local group_count=0
    local -a groups

    [[ "$address" =~ ^[0-9a-fA-F:]+$ && "$address" == *:* ]] || return 1
    [[ "$address" != *:::* ]] || return 1

    if [[ "$address" == *::* ]]; then
        remainder="${address#*::}"
        [[ "$remainder" != *::* ]] || return 1
        left="${address%%::*}"
        right="$remainder"

        if [[ -n "$left" ]]; then
            IFS=':' read -r -a groups <<< "$left"
            for group in "${groups[@]}"; do
                [[ "$group" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                ((group_count++))
            done
        fi
        if [[ -n "$right" ]]; then
            IFS=':' read -r -a groups <<< "$right"
            for group in "${groups[@]}"; do
                [[ "$group" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
                ((group_count++))
            done
        fi
        (( group_count < 8 ))
        return
    fi

    [[ "$address" != :* && "$address" != *: ]] || return 1
    IFS=':' read -r -a groups <<< "$address"
    [[ ${#groups[@]} -eq 8 ]] || return 1
    for group in "${groups[@]}"; do
        [[ "$group" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
    done
}

is_valid_ip() {
    is_valid_ipv4 "$1" || is_valid_ipv6 "$1"
}

# 仅通过经过CA验证的HTTPS服务发现公网IP
get_server_ip() {
    local family source server_ip
    local -a sources
    local -a ipv4_sources=(
        "https://api.ipify.org"
        "https://ipinfo.io/ip"
        "https://checkip.amazonaws.com"
    )
    local -a ipv6_sources=(
        "https://api6.ipify.org"
        "https://ipinfo.io/ip"
        "https://icanhazip.com"
    )

    for family in -4 -6; do
        if [[ "$family" == "-4" ]]; then
            sources=("${ipv4_sources[@]}")
        else
            sources=("${ipv6_sources[@]}")
        fi
        for source in "${sources[@]}"; do
            if server_ip=$(curl -fsS "$family" --proto '=https' --tlsv1.2 \
                --connect-timeout 10 --max-time 15 "$source" 2>/dev/null); then
                server_ip="${server_ip%$'\r'}"
                if is_valid_ip "$server_ip"; then
                    echo "$server_ip"
                    return 0
                fi
            fi
        done
    done

    echo "错误: 无法通过HTTPS获取有效的服务器IP地址" >&2
    return 1
}

# 让操作者确认写入客户端配置的唯一服务器地址
configure_server_address() {
    local detected_address entered_address confirmation

    if ! detected_address=$(get_server_ip); then
        exit 1
    fi
    echo "检测到服务器公网IP: $detected_address"
    if ! read -r -p "按回车使用该地址，或输入正确的公网IP: " entered_address; then
        echo "错误: 必须由操作者确认服务器地址"
        exit 1
    fi

    SERVER_ADDRESS="${entered_address:-$detected_address}"
    if ! is_valid_ip "$SERVER_ADDRESS"; then
        echo "错误: 服务器地址必须是有效的IPv4或IPv6地址"
        exit 1
    fi

    if ! read -r -p "确认客户端连接到 ${SERVER_ADDRESS}? [y/N]: " confirmation; then
        echo "错误: 必须由操作者确认服务器地址"
        exit 1
    fi
    if [[ ! "$confirmation" =~ ^[Yy]$ ]]; then
        echo "已取消: 未确认服务器地址"
        exit 1
    fi

    if [[ "$SERVER_ADDRESS" == *:* ]]; then
        SERVER_ENDPOINT="[$SERVER_ADDRESS]"
    else
        SERVER_ENDPOINT="$SERVER_ADDRESS"
    fi
}

# 计算客户端用于验证服务器证书的SHA-256指纹
generate_certificate_pin() {
    local fingerprint

    if ! fingerprint=$(openssl x509 -in /etc/hysteria/server.crt \
        -noout -fingerprint -sha256); then
        echo "错误: 无法读取SSL证书指纹"
        exit 1
    fi
    CERT_PIN_SHA256="${fingerprint#*=}"
    if [[ ! "$CERT_PIN_SHA256" =~ ^([0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}$ ]]; then
        echo "错误: SSL证书指纹格式无效"
        exit 1
    fi
}

# 安装 Hysteria2
install_hysteria2() {
    echo "开始安装依赖包..."
    install_packages
    echo "获取并确认服务器地址..."
    configure_server_address
    echo "生成随机密码..."
    generate_password
    echo "获取端口配置..."
    get_port
    echo "下载并安装 Hysteria2..."
    if ! bash <(curl -fsSL https://get.hy2.sh/); then
        echo "错误: Hysteria2 安装失败"
        exit 1
    fi
    echo "创建配置目录..."
    mkdir -p /etc/hysteria/
    echo "生成SSL证书..."
    if ! openssl req -x509 -nodes -newkey ec:<(openssl ecparam -name prime256v1) \
        -keyout /etc/hysteria/server.key \
        -out /etc/hysteria/server.crt \
        -subj "/CN=bing.com" -days 36500; then
        echo "错误: SSL证书生成失败"
        exit 1
    fi
    generate_certificate_pin
    if id hysteria &> /dev/null; then
        chown hysteria:hysteria /etc/hysteria/server.key /etc/hysteria/server.crt
    fi
    chmod 600 /etc/hysteria/server.key
    chmod 644 /etc/hysteria/server.crt
    echo "创建 Hysteria2 配置文件..."
    cat > /etc/hysteria/config.yaml << EOF
listen: :$SERVER_PORT

tls:
  cert: /etc/hysteria/server.crt
  key: /etc/hysteria/server.key

auth:
  type: password
  password: $HYSTERIA_PASSWORD
  
masquerade:
  type: proxy
  proxy:
    url: https://bing.com
    rewriteHost: true

quic:
  initStreamReceiveWindow: 26843545 
  maxStreamReceiveWindow: 26843545 
  initConnReceiveWindow: 67108864 
  maxConnReceiveWindow: 67108864 
EOF
    echo "启动 Hysteria2 服务..."
    if check_systemd; then
        systemctl enable hysteria-server.service
        systemctl restart hysteria-server.service
        sleep 2
    else
        echo "请手动启动 Hysteria2 服务"
    fi
    cat > /etc/hysteria/hyclient.json << EOF
{
"server": "${SERVER_ENDPOINT}:${SERVER_PORT}",
"auth": "${HYSTERIA_PASSWORD}",
"tls": {
  "sni": "bing.com",
  "pinSHA256": "${CERT_PIN_SHA256}"
},
"quic": {
  "initStreamReceiveWindow": 26843545,
  "maxStreamReceiveWindow": 26843545,
  "initConnReceiveWindow": 67108864,
  "maxConnReceiveWindow": 67108864
}
}
EOF
    rm -f tcp-wss.sh hy2.sh
    clear
}

# 服务状态检查
check_service_status() {
    echo -e "${CYAN}===== 服务状态 =====${RESET}"
    if command -v systemctl &> /dev/null; then
        if systemctl is-active --quiet hysteria-server.service; then
            echo -e "${GREEN}✓ Hysteria2 服务运行正常${RESET}"
        else
            echo -e "${RED}✗ Hysteria2 服务未运行${RESET}"
        fi
    else
        if pgrep -f hysteria &> /dev/null; then
            echo -e "${GREEN}✓ Hysteria2 进程运行正常${RESET}"
        else
            echo -e "${RED}✗ Hysteria2 进程未运行${RESET}"
        fi
    fi
    echo -e "${CYAN}===================${RESET}"
}

# 输出客户端配置
show_client_config() {
    local connection_link="${HYSTERIA_PASSWORD}@${SERVER_ENDPOINT}:${SERVER_PORT}/?sni=bing.com&pinSHA256=${CERT_PIN_SHA256}#leibaoyun-hy2"

    echo
    echo -e "${GREEN}===== Hysteria2 安装完成 =====${RESET}"
    echo
    echo -e "${CYAN}=========== 配置参数 =============${RESET}"
    echo -e "服务器地址: ${YELLOW}${SERVER_ADDRESS}${RESET}"
    echo -e "端口: ${YELLOW}${SERVER_PORT}${RESET}"
    echo -e "密码: ${YELLOW}${HYSTERIA_PASSWORD}${RESET}"
    echo -e "SNI: ${YELLOW}bing.com${RESET}"
    echo -e "传输协议: ${YELLOW}QUIC over TLS${RESET}"
    echo -e "证书验证: ${YELLOW}SHA-256 指纹固定${RESET}"
    echo -e "证书指纹: ${YELLOW}${CERT_PIN_SHA256}${RESET}"
    echo -e "${CYAN}==================================${RESET}"
    echo
    echo -e "${CYAN}连接链接:${RESET}"
    echo -e "${GREEN}hysteria2://${connection_link}${RESET}"
    echo
    echo -e "客户端配置文件已保存到: ${YELLOW}/etc/hysteria/hyclient.json${RESET}"
    echo
    echo -e "${CYAN}注意事项:${RESET}"
    echo -e "1. 请确保防火墙允许端口 ${YELLOW}${SERVER_PORT}/UDP${RESET} 通过"
    echo "2. 如使用云服务器，请在安全组中开放对应端口"
    echo -e "3. 配置文件位置: ${YELLOW}/etc/hysteria/config.yaml${RESET}"
    echo -e "4. 服务管理命令:"
    echo -e "   启动: ${GREEN}systemctl start hysteria-server${RESET}"
    echo -e "   停止: ${GREEN}systemctl stop hysteria-server${RESET}"
    echo -e "   重启: ${GREEN}systemctl restart hysteria-server${RESET}"
    echo -e "   状态: ${GREEN}systemctl status hysteria-server${RESET}"
    echo
}

# 主函数
main() {
    echo "Hysteria2 一键安装脚本"
    echo "支持的系统: Ubuntu/Debian/CentOS/RHEL/AlmaLinux/Rocky Linux/openSUSE/Arch Linux"
    echo
    
    install_hysteria2
    show_client_config
    check_service_status
}

# 执行主函数
main
