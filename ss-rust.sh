#!/bin/bash
# Shadowsocks Rust Installation Script
# Author: https://hx.dxclouds.com

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
PLAIN='\033[0m'

# 固定经过审核的版本，并通过 GitHub API 获取该固定资产的 SHA-256 摘要。
SHADOWSOCKS_VERSION="v1.23.5"
SHADOWSOCKS_RELEASE_API="https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/tags/${SHADOWSOCKS_VERSION}"
SHADOWSOCKS_USER="shadowsocks"
SHADOWSOCKS_GROUP="shadowsocks"

# Root权限检查
check_root() {
    if [[ $EUID -ne 0 ]]; then
        echo -e "${RED}错误: 此脚本必须以root用户身份运行!${PLAIN}" 1>&2
        exit 1
    fi
}

# 生成随机密码和端口
generate_credentials() {
    # 使用更可靠的方式生成UUID
    if [[ -f /proc/sys/kernel/random/uuid ]]; then
        SS_PASSWORD=$(cat /proc/sys/kernel/random/uuid)
    else
        SS_PASSWORD=$(uuidgen 2>/dev/null || date +%s%N | md5sum | cut -d ' ' -f1)
    fi

    echo -e "${YELLOW}请输入端口号 [1-65535]${PLAIN}"
    echo -e "${YELLOW}默认: 随机端口 (15秒后自动选择随机端口)${PLAIN}"
    read -t 15 -p "> " SS_PORT
    if [[ -z "$SS_PORT" ]]; then
        SS_PORT=$(shuf -i 10000-65000 -n 1)
    elif ! [[ "$SS_PORT" =~ ^[0-9]+$ ]] || [[ "$SS_PORT" -lt 1 ]] || [[ "$SS_PORT" -gt 65535 ]]; then
        echo -e "${YELLOW}输入的端口无效，使用随机端口${PLAIN}"
        SS_PORT=$(shuf -i 10000-65000 -n 1)
    fi
}

# 获取服务器IP地址
get_server_ip() {
    echo -e "${CYAN}正在获取服务器IP地址...${PLAIN}"
    
    # 尝试多个IP获取方法以增强可靠性
    IP=""
    
    # 方法1: 使用Cloudflare
    if [[ -z "$IP" ]]; then
        IP=$(curl -s -4 --max-time 10 http://www.cloudflare.com/cdn-cgi/trace | grep "ip" | awk -F "[=]" '{print $2}' | tr -d '\n')
    fi
    
    # 方法2: 如果IPv4获取失败，尝试IPv6
    if [[ -z "$IP" ]]; then
        IP=$(curl -s -6 --max-time 10 http://www.cloudflare.com/cdn-cgi/trace | grep "ip" | awk -F "[=]" '{print $2}' | tr -d '\n')
    fi
    
    # 方法3: 备用方法
    if [[ -z "$IP" ]]; then
        IP=$(curl -s -4 --max-time 10 https://api.ipify.org || curl -s -4 --max-time 10 https://ipinfo.io/ip)
    fi

    # 最后检查是否成功获取IP
    if [[ -z "$IP" ]]; then
        echo -e "${RED}无法获取服务器IP地址，请手动检查网络连接${PLAIN}"
        IP="<未知IP地址>"
    fi
}

# 安装依赖包
install_dependencies() {
    echo -e "${CYAN}安装必要的依赖包...${PLAIN}"
    
    # 检测包管理器
    if command -v apt-get &>/dev/null; then
        apt-get update -q
        apt-get install -y -q gzip wget curl unzip xz-utils jq
    elif command -v dnf &>/dev/null; then
        dnf -q update -y
        dnf -q install -y gzip wget curl unzip xz jq
    elif command -v yum &>/dev/null; then
        yum -q update -y
        yum -q install -y epel-release
        yum -q install -y gzip wget curl unzip xz jq
    else
        echo -e "${RED}不支持的Linux发行版，请手动安装依赖：gzip wget curl unzip xz-utils/xz jq${PLAIN}"
        exit 1
    fi
    
    echo -e "${GREEN}依赖包安装完成${PLAIN}"
}

# 确定系统架构
detect_architecture() {
    echo -e "${CYAN}检测系统架构...${PLAIN}"
    
    ARCH=""
    UNAME=$(uname -m)
    
    case "$UNAME" in
        i386|i686)
            ARCH="i686"
            ;;
        x86_64|amd64)
            ARCH="x86_64"
            ;;
        armv7l|armv7)
            ARCH="arm"
            ;;
        armv8|aarch64)
            ARCH="aarch64"
            ;;
        *)
            echo -e "${RED}不支持的架构: $UNAME${PLAIN}"
            exit 1
            ;;
    esac
    
    echo -e "${GREEN}系统架构: $ARCH${PLAIN}"
}

# 下载并安装Shadowsocks Rust
install_shadowsocks() {
    echo -e "${CYAN}下载Shadowsocks Rust...${PLAIN}"

    local archive_name
    local download_url
    local release_metadata
    local expected_sha256
    local install_dir
    local archive_path

    archive_name="shadowsocks-${SHADOWSOCKS_VERSION}.${ARCH}-unknown-linux-gnu.tar.xz"
    download_url="https://github.com/shadowsocks/shadowsocks-rust/releases/download/${SHADOWSOCKS_VERSION}/${archive_name}"

    # 元数据和下载都必须使用经过证书验证的 HTTPS；摘要缺失时拒绝继续安装。
    if ! release_metadata=$(curl --disable --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' "$SHADOWSOCKS_RELEASE_API"); then
        echo -e "${RED}无法获取固定版本的校验信息，请检查网络连接或者GitHub API限制${PLAIN}"
        exit 1
    fi

    if ! expected_sha256=$(jq -er --arg version "$SHADOWSOCKS_VERSION" --arg asset "$archive_name" '
        select(.tag_name == $version and .draft == false and .prerelease == false)
        | [.assets[] | select(.name == $asset and (.digest | type == "string"))] as $matches
        | select(($matches | length) == 1)
        | $matches[0].digest
        | select(startswith("sha256:"))
        | ltrimstr("sha256:")
        | select(test("^[0-9a-fA-F]{64}$"))
        | ascii_downcase
    ' <<< "$release_metadata"); then
        echo -e "${RED}固定版本缺少有效且唯一的SHA-256校验信息，停止安装${PLAIN}"
        exit 1
    fi

    install_dir=$(mktemp -d /var/tmp/shadowsocks-install.XXXXXX)
    if [[ -z "$install_dir" || ! -d "$install_dir" ]]; then
        echo -e "${RED}无法创建安全的临时目录${PLAIN}"
        exit 1
    fi
    chmod 0700 "$install_dir"
    archive_path="$install_dir/$archive_name"

    echo -e "${GREEN}固定版本: $SHADOWSOCKS_VERSION${PLAIN}"
    echo -e "${CYAN}正在从 $download_url 下载...${PLAIN}"

    if ! curl --disable --fail --location --show-error --progress-bar \
        --proto '=https' --proto-redir '=https' \
        --output "$archive_path" "$download_url"; then
        echo -e "${RED}Shadowsocks Rust 下载失败！请检查网络连接${PLAIN}"
        rm -f -- "$archive_path"
        rmdir -- "$install_dir" 2>/dev/null
        exit 1
    fi

    if ! printf '%s  %s\n' "$expected_sha256" "$archive_path" | sha256sum --check --status; then
        echo -e "${RED}下载文件的SHA-256校验失败，停止安装${PLAIN}"
        rm -f -- "$archive_path"
        rmdir -- "$install_dir" 2>/dev/null
        exit 1
    fi

    # 仅在root拥有的私有目录中解压所需的服务端程序。
    echo -e "${CYAN}解压文件...${PLAIN}"
    if ! tar -xJf "$archive_path" -C "$install_dir" \
        --no-same-owner --no-same-permissions -- ssserver; then
        echo -e "${RED}解压失败！${PLAIN}"
        rm -f -- "$archive_path" "$install_dir/ssserver"
        rmdir -- "$install_dir" 2>/dev/null
        exit 1
    fi

    if [[ ! -f "$install_dir/ssserver" || -L "$install_dir/ssserver" ]]; then
        echo -e "${RED}压缩包中没有有效的ssserver程序！${PLAIN}"
        rm -f -- "$archive_path" "$install_dir/ssserver"
        rmdir -- "$install_dir" 2>/dev/null
        exit 1
    fi

    # 安装二进制文件
    if ! install -o root -g root -m 0755 \
        "$install_dir/ssserver" /usr/local/bin/ssserver; then
        echo -e "${RED}无法安装ssserver程序！${PLAIN}"
        rm -f -- "$archive_path" "$install_dir/ssserver"
        rmdir -- "$install_dir" 2>/dev/null
        exit 1
    fi

    rm -f -- "$archive_path" "$install_dir/ssserver"
    rmdir -- "$install_dir" 2>/dev/null

    echo -e "${GREEN}Shadowsocks Rust 安装完成！${PLAIN}"
}

# 创建无登录权限的专用服务账户
ensure_shadowsocks_user() {
    local nologin_shell
    local service_uid
    local service_gid
    local service_shell

    nologin_shell=$(command -v nologin || true)
    if [[ -z "$nologin_shell" ]]; then
        nologin_shell="/bin/false"
    fi

    if ! getent group "$SHADOWSOCKS_GROUP" >/dev/null; then
        if ! groupadd --system "$SHADOWSOCKS_GROUP"; then
            echo -e "${RED}无法创建Shadowsocks服务组${PLAIN}"
            exit 1
        fi
    fi

    if ! id -u "$SHADOWSOCKS_USER" >/dev/null 2>&1; then
        if ! useradd --system --gid "$SHADOWSOCKS_GROUP" \
            --home-dir /var/lib/shadowsocks --shell "$nologin_shell" \
            --comment "Shadowsocks server" "$SHADOWSOCKS_USER"; then
            echo -e "${RED}无法创建Shadowsocks服务账户${PLAIN}"
            exit 1
        fi
    fi

    service_uid=$(id -u "$SHADOWSOCKS_USER")
    service_gid=$(getent group "$SHADOWSOCKS_GROUP" | cut -d: -f3)
    service_shell=$(getent passwd "$SHADOWSOCKS_USER" | cut -d: -f7)

    if [[ "$service_uid" -eq 0 || "$service_gid" -eq 0 ]]; then
        echo -e "${RED}Shadowsocks服务账户不能使用root权限${PLAIN}"
        exit 1
    fi

    case "$service_shell" in
        */nologin|*/false)
            ;;
        *)
            echo -e "${RED}已有的Shadowsocks账户允许登录，请先修正该账户${PLAIN}"
            exit 1
            ;;
    esac

    if ! install -d -o "$SHADOWSOCKS_USER" -g "$SHADOWSOCKS_GROUP" \
        -m 0750 /var/lib/shadowsocks; then
        echo -e "${RED}无法创建Shadowsocks数据目录${PLAIN}"
        exit 1
    fi
}

# 配置Shadowsocks
configure_shadowsocks() {
    echo -e "${CYAN}配置Shadowsocks...${PLAIN}"

    ensure_shadowsocks_user

    # 创建配置目录
    install -d -o root -g "$SHADOWSOCKS_GROUP" -m 0750 /etc/shadowsocks

    # 创建配置文件
    cat > /etc/shadowsocks/config.json << EOF
{
    "server":"::",
    "server_port":$SS_PORT,
    "password":"$SS_PASSWORD",
    "timeout":600,
    "mode":"tcp_and_udp",
    "method":"aes-128-gcm"
}
EOF
    chown root:"$SHADOWSOCKS_GROUP" /etc/shadowsocks/config.json
    chmod 0640 /etc/shadowsocks/config.json

    # 创建systemd服务文件
    if ! cat > /etc/systemd/system/shadowsocks.service << EOF
[Unit]
Description=Shadowsocks Rust Server
After=network.target

[Service]
User=$SHADOWSOCKS_USER
Group=$SHADOWSOCKS_GROUP
ExecStart=/usr/local/bin/ssserver -c /etc/shadowsocks/config.json
Restart=on-failure
RestartSec=3s
LimitNOFILE=65535
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
    then
        echo -e "${RED}无法写入Shadowsocks服务配置${PLAIN}"
        exit 1
    fi

    chmod 0644 /etc/systemd/system/shadowsocks.service

    # 重载、启用和启动服务
    systemctl daemon-reload
    systemctl enable shadowsocks.service
    systemctl restart shadowsocks.service
    
    # 清理临时文件
    rm -f tcp-wss.sh ss-rust.sh 2>/dev/null
    
    echo -e "${GREEN}Shadowsocks 配置完成！${PLAIN}"
}

# 生成客户端配置
generate_client_info() {
    echo -e "${CYAN}生成客户端配置信息...${PLAIN}"
    
    # 编码为SS URL
    SS_LINK=$(echo -n "aes-128-gcm:${SS_PASSWORD}@${IP}:${SS_PORT}" | base64 -w 0)
    
    # 检查服务状态
    SS_STATUS=$(systemctl is-active shadowsocks.service)
    if [[ "$SS_STATUS" == "active" ]]; then
        SERVICE_STATUS="${GREEN}运行中${PLAIN}"
    else
        SERVICE_STATUS="${RED}未运行${PLAIN}"
    fi
    
    # 显示配置信息
    clear
    echo -e "==========================================="
    echo -e "       ${GREEN}Shadowsocks 安装已经完成${PLAIN}"
    echo -e "==========================================="
    echo -e ""
    echo -e "${CYAN}Shadowsocks 配置参数:${PLAIN}"
    echo -e "-------------------------------------------"
    echo -e "${YELLOW}服务器地址:${PLAIN} ${IP}"
    echo -e "${YELLOW}端口:${PLAIN} ${SS_PORT}"
    echo -e "${YELLOW}密码:${PLAIN} ${SS_PASSWORD}"
    echo -e "${YELLOW}加密方式:${PLAIN} aes-128-gcm"
    echo -e "${YELLOW}传输协议:${PLAIN} tcp+udp"
    echo -e "-------------------------------------------"
    echo -e "${YELLOW}服务状态:${PLAIN} ${SERVICE_STATUS}"
    echo -e ""
    echo -e "${YELLOW}SS URL:${PLAIN}"
    echo -e ""
    echo -e "ss://${SS_LINK}"
    echo -e ""
    echo -e "${GREEN}可使用此URL在客户端快速导入配置${PLAIN}"
    echo -e "==========================================="
}

# 主函数
main() {
    check_root
    generate_credentials
    install_dependencies
    detect_architecture
    install_shadowsocks
    configure_shadowsocks
    get_server_ip
    generate_client_info
}

# 执行主函数
main
