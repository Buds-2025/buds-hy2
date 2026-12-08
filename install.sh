#!/usr/bin/env bash
# ==============================================================================
# 项目名称: buds-hy2
# 官方仓库: https://github.com/Buds-2025/buds-hy2
# 功能说明: 适用于 Linux (Ubuntu/Debian/CentOS/Rocky/Alma/Fedora) 的通用 Hysteria 2 自动化部署与运维脚本
# ==============================================================================

set -eo pipefail

CONFIG_DIR="/etc/hysteria"
CONFIG_FILE="${CONFIG_DIR}/config.yaml"
CLIENT_CONFIG_FILE="${CONFIG_DIR}/client.yaml"
HOOK_DIR="/etc/letsencrypt/renewal-hooks/deploy"
HOOK_FILE="${HOOK_DIR}/hysteria-sync.sh"
OVERRIDE_DIR="/etc/systemd/system/hysteria-server.service.d"
OVERRIDE_FILE="${OVERRIDE_DIR}/override.conf"
SERVICE_FILE="/etc/systemd/system/hysteria-server.service"
SYSCTL_FILE="/etc/sysctl.d/99-hysteria-performance.conf"
SCRIPT_VERSION="1.9.0"
BUDS_CLI="/usr/local/bin/buds"
HY2_CLI="/usr/local/bin/hy2"

# 优雅终端色彩 · MiMo Code 极客调色盘
C_RESET="\033[0m"
C_BOLD="\033[1m"
C_DIM="\033[2m"
C_ORANGE="\033[38;5;208m"       # MiMo 标志性暖橙
C_ORANGE_BOLD="\033[1;38;5;208m"
C_AMBER="\033[38;5;215m"        # 柔和琥珀黄
C_SPARK="\033[38;5;222m"        # 星芒香槟金
C_WHITE="\033[38;5;254m"        # 珍珠白文本
C_GRAY_LIGHT="\033[38;5;250m"   # 亮灰文本
C_GRAY_MID="\033[38;5;244m"     # 哑光灰注释
C_GRAY_DARK="\033[38;5;238m"    # 极暗分界
C_GREEN="\033[38;5;114m"        # 薄荷绿
C_RED="\033[38;5;203m"          # 珊瑚红
C_CYAN="\033[38;5;153m"         # 冰青色
C_YELLOW="\033[38;5;221m"       # 浅金黄
C_BAR="${C_ORANGE_BOLD}▌${C_RESET}"
C_SUBBAR="${C_ORANGE}▎${C_RESET}"

info() { echo -e "  ${C_ORANGE_BOLD}❯${C_RESET} $*"; }
success() { echo -e "  ${C_GREEN}✔${C_RESET} $*"; }
warn() { echo -e "  ${C_AMBER}⚠${C_RESET} $*"; }
error() { echo -e "  ${C_RED}✖${C_RESET} $*"; }

check_root() {
    if [[ $(id -u) -ne 0 ]]; then
        error "请以 root 权限运行此脚本。"
        exit 1
    fi
}

detect_virtualization() {
    IS_CONTAINER=false
    IS_NAT=false
    VIRT_TYPE="native"

    if command -v systemd-detect-virt >/dev/null 2>&1; then
        VIRT_TYPE=$(systemd-detect-virt 2>/dev/null || echo "unknown")
    fi

    if [[ "$VIRT_TYPE" =~ ^(lxc|docker|podman|openvz|containerd|proot|systemd-nspawn)$ ]]; then
        IS_CONTAINER=true
    elif [[ -f /.dockerenv || -f /run/.containerenv ]]; then
        IS_CONTAINER=true
        VIRT_TYPE="container"
    elif [[ -f /proc/1/environ ]] && grep -qa -E "container=(lxc|docker|podman)" /proc/1/environ 2>/dev/null; then
        IS_CONTAINER=true
        VIRT_TYPE="lxc"
    elif [[ "$(hostname 2>/dev/null)" =~ ^lxd ]]; then
        IS_CONTAINER=true
        VIRT_TYPE="lxd"
    fi

    # 获取公网出口 IPv4
    PUBLIC_IP=$(curl -fsS4 --connect-timeout 2 --max-time 5 https://api.ipify.org 2>/dev/null || \
                curl -fsS4 --connect-timeout 2 --max-time 5 https://ip.sb 2>/dev/null || \
                curl -fsS4 --connect-timeout 2 --max-time 5 https://icanhazip.com 2>/dev/null || \
                curl -fsS4 --connect-timeout 2 --max-time 5 https://ifconfig.me 2>/dev/null || echo "")

    # 检测是否为 NAT 环境 (通过对比本机网络接口 IP 与公网出口 IP)
    if [[ -n "$PUBLIC_IP" ]]; then
        local local_ips
        local_ips=$(ip -o -4 addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 || \
                    ifconfig 2>/dev/null | grep -Eo 'inet (addr:)?([0-9]*\.){3}[0-9]*' | grep -Eo '([0-9]*\.){3}[0-9]*' || \
                    hostname -I 2>/dev/null || echo "")
        if ! echo "$local_ips" | grep -qw "$PUBLIC_IP"; then
            IS_NAT=true
        fi
    fi
}

has_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

has_openrc() {
    command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1 &&
        command -v openrc-run >/dev/null 2>&1 && [[ -f /run/openrc/softlevel ]]
}

detect_init_system() {
    if has_systemd; then
        INIT_SYSTEM="systemd"
    elif has_openrc; then
        INIT_SYSTEM="openrc"
    else
        INIT_SYSTEM="other"
    fi
}

generate_random_string() {
    local bytes=${1:-12} value
    value=$(openssl rand -hex "$bytes") && (( ${#value} == bytes * 2 )) &&
        [[ "$value" =~ ^[0-9a-fA-F]+$ ]] || return 1
    printf '%s' "$value"
}

check_port_available() {
    local first=$1 last=${2:-$1} sockets file low high
    if sockets=$(ss -H -uan 2>/dev/null) || sockets=$(netstat -anu 2>/dev/null); then
        awk -v first="$first" -v last="$last" '{
            count=split($4,parts,":"); port=parts[count]
            if (port ~ /^[0-9]+$/ && port+0 >= first && port+0 <= last) {found=port; exit}
        } END {if (found) {print "UDP " found " 已被占用。"; exit 1}}' <<< "$sockets"
        return
    fi
    [[ -r /proc/net/udp ]] || return 2
    low=$(printf 'x%04X' "$first"); high=$(printf 'x%04X' "$last")
    for file in /proc/net/udp /proc/net/udp6; do
        [[ -e "$file" ]] || continue
        [[ -r "$file" ]] || return 2
        awk -v low="$low" -v high="$high" 'NR>1 {
            split($2,a,":"); port="x" toupper(a[2]); if (port >= low && port <= high) {found=1; exit}
        } END {exit found ? 1 : 0}' "$file" || return $?
    done
}

generate_random_port() {
    local port attempts
    for ((attempts=0; attempts<100; attempts++)); do
        port=$((20000 + RANDOM % 30001))
        if check_port_available "$port" >/dev/null 2>&1; then
            printf '%s\n' "$port"
            return 0
        elif [[ $? != 1 ]]; then
            echo "无法读取本机 UDP 套接字，请检查 ss、netstat 或 /proc/net/udp。" >&2
            return 1
        fi
    done
    echo "连续抽查均未找到空闲端口，请检查本机 UDP 占用。" >&2
    return 1
}

install_dependencies() {
    info "检测并安装必要依赖组件..."
    if command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq || true
        apt-get install -y -qq curl openssl ca-certificates procps >/dev/null 2>&1 || true
        apt-get install -y -qq wget ufw iptables iproute2 dnsutils libcap2-bin >/dev/null 2>&1 || true
        apt-get install -y -qq python3 python3-yaml util-linux >/dev/null 2>&1 || true
        apt-get install -y -qq certbot >/dev/null 2>&1 || true
        if command -v nginx >/dev/null; then apt-get install -y -qq python3-certbot-nginx >/dev/null 2>&1 || true; fi
    elif command -v apk >/dev/null 2>&1; then
        apk update >/dev/null 2>&1 || true
        apk add --no-cache curl openssl ca-certificates procps >/dev/null 2>&1 || true
        apk add --no-cache python3 py3-yaml util-linux >/dev/null 2>&1 || true
        apk add --no-cache wget iptables iproute2 bind-tools libcap shadow tzdata >/dev/null 2>&1 || true
        apk add --no-cache certbot >/dev/null 2>&1 || true
        if command -v nginx >/dev/null; then apk add --no-cache certbot-nginx >/dev/null 2>&1 || true; fi
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        local manager
        manager=$(command -v dnf || command -v yum)
        "$manager" install -y -q curl openssl ca-certificates procps-ng >/dev/null 2>&1 || true
        "$manager" install -y -q wget iptables iproute bind-utils libcap >/dev/null 2>&1 || true
        "$manager" install -y -q python3 python3-pyyaml util-linux >/dev/null 2>&1 || true
        "$manager" install -y -q epel-release >/dev/null 2>&1 || true
        "$manager" install -y -q certbot >/dev/null 2>&1 || true
        if command -v nginx >/dev/null; then "$manager" install -y -q python3-certbot-nginx >/dev/null 2>&1 || true; fi
    elif command -v pacman >/dev/null 2>&1; then
        # 不刷新索引后仅升级部分软件，也不自动升级整机。
        pacman -S --needed --noconfirm curl openssl ca-certificates procps-ng >/dev/null 2>&1 || true
        pacman -S --needed --noconfirm wget iptables iproute2 bind libcap >/dev/null 2>&1 || true
        pacman -S --needed --noconfirm python python-yaml util-linux >/dev/null 2>&1 || true
        pacman -S --needed --noconfirm certbot >/dev/null 2>&1 || true
        if command -v nginx >/dev/null; then pacman -S --needed --noconfirm certbot-nginx >/dev/null 2>&1 || true; fi
    else
        warn "未识别到主流包管理器，检查现有系统工具。"
    fi

    local tool missing=()
    for tool in curl openssl pgrep pkill nohup mktemp; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    if (( ${#missing[@]} )); then
        error "缺少必需工具：${missing[*]}。请检查软件源和网络后重新安装。"
        return 1
    fi
    HAVE_CERTBOT=false
    if command -v certbot >/dev/null 2>&1; then
        HAVE_CERTBOT=true
    else
        warn "未安装 Certbot，仍可正常使用自签名证书。"
    fi
    success "必需工具检查通过。"
}

validate_domain() {
    info "正在校验域名解析..."
    local server_ip="${PUBLIC_IP}" resolved_ip=""
    if [[ -z "$server_ip" ]]; then
        server_ip=$(curl -fsS4 --connect-timeout 3 --max-time 6 https://api.ipify.org 2>/dev/null ||
                    curl -fsS4 --connect-timeout 3 --max-time 6 https://ip.sb 2>/dev/null || true)
    fi
    resolved_ip=$(resolve_domain_ipv4 "$DOMAIN" || true)
    if [[ -z "$resolved_ip" ]]; then
        warn "暂未查询到 ${DOMAIN} 的 IPv4 解析。继续安装，连接前请确认域名解析正确。"
    elif is_cloudflare_proxy_ip "$resolved_ip" && [[ "$server_ip" != "$resolved_ip" ]]; then
        warn "检测到 ${DOMAIN} 解析为 Cloudflare CDN 代理地址 (${resolved_ip})，即开启了小橙云 (Proxied)！"
        warn "Cloudflare 普通 HTTP 代理不承载任意 HY2 UDP 端口。请将该节点域名设为「仅 DNS / 灰色云朵」（同机网站主域名可继续保留小橙云）。"
        read -rp "是否仍然继续配置（稍后在 Cloudflare 改为仅 DNS）？(Y/n) [默认 y]: " force_continue
        if [[ ! "${force_continue:-y}" =~ ^[Yy]$ ]]; then
            error "已取消安装，请在 Cloudflare 关闭该节点子域名的小橙云后再运行。"
            return 1
        fi
    elif [[ -n "$server_ip" && "$server_ip" != "$resolved_ip" ]]; then
        warn "域名解析 IP (${resolved_ip}) 与公网出口 IP (${server_ip}) 不一致。"
        warn "连接前请确认域名指向正确的公网入口；自签名证书不能代替正确的 DNS 解析。"
        read -rp "是否仍然继续？(Y/n) [默认 y]: " force_continue
        if [[ ! "${force_continue:-y}" =~ ^[Yy]$ ]]; then
            error "已取消安装，请待 DNS 解析生效后再运行。"
            return 1
        fi
    else
        success "域名解析: ${DOMAIN} -> ${resolved_ip}。"
    fi
}

normalize_ports() {
    local input="$1" minimum="${2:-1}" first last
    if [[ "$input" =~ ^([0-9]{1,5})([:\-]([0-9]{1,5}))?$ ]]; then
        first=$((10#${BASH_REMATCH[1]}))
        last="$first"
        [[ -z "${BASH_REMATCH[3]}" ]] || last=$((10#${BASH_REMATCH[3]}))
        if (( first >= minimum && last <= 65535 && first <= last )); then
            if [[ -n "${BASH_REMATCH[3]}" ]]; then
                (( first < last )) || return 1
                echo "${first}-${last}"
            else
                echo "$first"
            fi
            return 0
        fi
    fi
    return 1
}

collect_parameters() {
    echo -e "\n  ${C_BAR}  ${C_WHITE}buds-hy2 · Hysteria 2 节点配置引导${C_RESET}\n"

    while true; do
        read -rp "$(echo -e "${C_BOLD}请输入已解析到本机 IP 的域名 (例如 your.domain.com): ${C_RESET}")" DOMAIN
        DOMAIN=$(echo "$DOMAIN" | tr -d '[:space:]')
        if [[ "$DOMAIN" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]; then
            break
        fi
        error "域名格式无效，请输入标准域名 (例如 your.domain.com)，不要包含协议或特殊字符！"
    done
    info "配置域名: ${C_CYAN}${DOMAIN}${C_RESET}"

    validate_domain

    info "网站共存预检：已有 TCP 80/443 网站可与同号 UDP 共存；若网站启用 HTTP/3 则会占用 UDP 443。"
    inspect_web_coexistence "     " || true
    info "Cloudflare 普通橙云不能转发任意 HY2 UDP 端口。节点域名应指向公网 UDP 入口。"
    DEFAULT_RANDOM_PORT=$(generate_random_port) || return 1
    echo -e "\n${C_BOLD}端口配置支持以下格式：${C_RESET}"
    echo -e "  - ${C_GRAY}直接回车${C_RESET} : 随机高位单端口 (如 ${C_CYAN}${DEFAULT_RANDOM_PORT}${C_RESET})"
    echo -e "  - ${C_GRAY}指定单端口${C_RESET}: 输入具体端口号 (如 ${C_CYAN}38443${C_RESET})"
    echo -e "  - ${C_GRAY}端口跳跃${C_RESET}  : 输入端口范围 (如 ${C_CYAN}28965:49652${C_RESET} 或 ${C_CYAN}28965-49652${C_RESET})"

    while true; do
        read -rp "$(echo -e "${C_BOLD}请输入监听端口 [默认: ${DEFAULT_RANDOM_PORT}]: ${C_RESET}")" INPUT_PORT
        INPUT_PORT="${INPUT_PORT:-$DEFAULT_RANDOM_PORT}"
        INPUT_PORT=$(echo "$INPUT_PORT" | tr -d '[:space:]')
        if ! INPUT_PORT=$(normalize_ports "$INPUT_PORT" 1024); then
            error "端口应为 1024~65535 的单端口或递增范围，请重新输入！"
            continue
        fi

        if [[ "$INPUT_PORT" =~ ^([0-9]+)[:\-]([0-9]+)$ ]]; then
            local hop_start="${BASH_REMATCH[1]}"
            local hop_end="${BASH_REMATCH[2]}"
            if check_port_available "$hop_start" "$hop_end"; then :
            elif [[ $? == 1 ]]; then
                warn "范围 ${hop_start}-${hop_end} 内有已占用的 UDP 端口，请换一个范围。"
                continue
            else
                error "无法读取本机 UDP 套接字。"
                return 1
            fi
            IS_PORT_HOPPING=true
            HOP_START="$hop_start"
            HOP_END="$hop_end"
            LISTEN_STR=":${HOP_START}-${HOP_END}"
            UFW_PORT_RULE="${HOP_START}:${HOP_END}/udp"
            BASE_PORT="$HOP_START"
            CLIENT_PORT_STR="${HOP_START}-${HOP_END}"
            info "已选择端口跳跃: ${C_CYAN}${HOP_START} 至 ${HOP_END}${C_RESET} (基准监听端口: ${BASE_PORT})"
            break
        else
            local single_port="$INPUT_PORT"
            if check_port_available "$single_port"; then :
            elif [[ $? == 1 ]]; then
                warn "UDP 端口 $single_port 已被占用，请输入其他端口。"
                continue
            else
                error "无法读取本机 UDP 套接字。"
                return 1
            fi
            IS_PORT_HOPPING=false
            SINGLE_PORT="$single_port"
            LISTEN_STR=":${SINGLE_PORT}"
            UFW_PORT_RULE="${SINGLE_PORT}/udp"
            BASE_PORT="$SINGLE_PORT"
            CLIENT_PORT_STR="${SINGLE_PORT}"
            info "已选择单端口: ${C_CYAN}${SINGLE_PORT}${C_RESET}"
            break
        fi
    done

    if [[ "$IS_NAT" == "true" || "$IS_CONTAINER" == "true" ]]; then
        local public_input public_default="$CLIENT_PORT_STR"
        while true; do
            read -rp "公网 UDP 连接端口/范围 [默认: ${public_default}，与监听相同直接回车]: " public_input
            public_input=$(echo "${public_input:-$public_default}" | tr -d '[:space:]')
            if CLIENT_PORT_STR=$(normalize_ports "$public_input"); then
                break
            fi
            error "公网端口应为 1~65535 的单端口或递增范围，请重新输入！"
        done
        info "请在服务商面板将公网 UDP ${CLIENT_PORT_STR} 映射到本机监听 ${LISTEN_STR#:}。"
    fi

    local auth_secret obfs_secret
    auth_secret=$(generate_random_string 12) && obfs_secret=$(generate_random_string 12) &&
        [[ "$auth_secret" =~ ^[A-Za-z0-9]{24}$ && "$obfs_secret" =~ ^[A-Za-z0-9]{24}$ ]] ||
        { error "无法生成节点密码，请检查 OpenSSL 的随机数生成器。"; return 1; }
    AUTH_PASSWORD="Hy2Pass_$auth_secret"
    OBFS_PASSWORD="Obfs_$obfs_secret"
}

is_nginx_running() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]] && systemctl is-active --quiet nginx 2>/dev/null; then
        return 0
    elif has_openrc && rc-service nginx status 2>/dev/null | grep -q "started"; then
        return 0
    elif command -v pidof >/dev/null 2>&1 && pidof nginx >/dev/null 2>&1; then
        return 0
    elif pgrep -f "nginx" >/dev/null 2>&1; then
        return 0
    elif ps aux 2>/dev/null | grep -E "nginx(:| )" | grep -v grep >/dev/null 2>&1; then
        return 0
    elif (command -v ss >/dev/null 2>&1 && ss -tlpn 2>/dev/null | grep -E ':(80|http)\b' | grep -q nginx) || \
         (command -v netstat >/dev/null 2>&1 && netstat -tlpn 2>/dev/null | grep -E ':(80|http)\b' | grep -q nginx); then
        return 0
    fi
    return 1
}

is_port_80_listening() {
    if command -v ss >/dev/null 2>&1 && ss -tlpn 2>/dev/null | grep -qE ':(80|http)\b'; then
        return 0
    elif command -v netstat >/dev/null 2>&1 && netstat -tlpn 2>/dev/null | grep -qE ':(80|http)\b'; then
        return 0
    elif command -v fuser >/dev/null 2>&1 && fuser 80/tcp >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

is_cert_self_signed() {
    if [[ -f "${CONFIG_DIR}/server.crt" ]]; then
        local issuer subject
        issuer=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer=[[:space:]]*//' || true)
        subject=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject=[[:space:]]*//' || true)
        if [[ -n "$issuer" && "$issuer" == "$subject" ]]; then
            return 0
        fi
    fi
    return 1
}

get_cert_pin() {
    local pin
    pin=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -noout -fingerprint -sha256 2>/dev/null |
        sed 's/^[^=]*=//' | tr -d ':\r\n' | tr 'A-F' 'a-f') || return 1
    [[ "$pin" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$pin"
}

generate_self_signed_cert() {
    local domain="$1"
    info "正在为域名 ${C_CYAN}${domain}${C_RESET} 生成高性能 ECC 自签名证书..."
    mkdir -p "$CONFIG_DIR"
    
    openssl ecparam -name prime256v1 -genkey -noout -out "${CONFIG_DIR}/server.key" 2>/dev/null || \
    openssl genrsa -out "${CONFIG_DIR}/server.key" 2048 2>/dev/null

    openssl req -new -x509 -days 36500 \
        -key "${CONFIG_DIR}/server.key" \
        -out "${CONFIG_DIR}/server.crt" \
        -subj "/CN=${domain}" \
        -addext "subjectAltName=DNS:${domain}" >/dev/null 2>&1 || \
    openssl req -new -x509 -days 36500 \
        -key "${CONFIG_DIR}/server.key" \
        -out "${CONFIG_DIR}/server.crt" \
        -subj "/CN=${domain}" >/dev/null 2>&1

    if id hysteria >/dev/null 2>&1; then
        chown root:hysteria "${CONFIG_DIR}/server.crt" "${CONFIG_DIR}/server.key" 2>/dev/null || true
    fi
    chmod 640 "${CONFIG_DIR}/server.crt" "${CONFIG_DIR}/server.key"
    success "自签名证书生成完毕 (ECC-P256 算法，有效期 100 年，客户端使用 SHA-256 指纹验证)。"
}

read_root_crontab() {
    local contents
    if contents=$(LC_ALL=C crontab -l 2>&1); then
        printf '%s\n' "$contents"
    elif [[ "$contents" == *"no crontab"* || "$contents" == *"No such file"* ]]; then
        return 0
    else
        echo "无法读取 root 定时任务，未覆盖已有任务。" >&2
        return 1
    fi
}

ensure_cron_running() {
    local daemon
    if has_systemd; then
        for daemon in cron crond; do
            if systemctl cat "$daemon.service" >/dev/null 2>&1 &&
               systemctl enable --now "$daemon.service" >/dev/null 2>&1; then
                return 0
            fi
        done
    elif has_openrc; then
        for daemon in crond cron; do
            if [[ -f "/etc/init.d/$daemon" ]] &&
               rc-update add "$daemon" default >/dev/null 2>&1 &&
               rc-service "$daemon" start >/dev/null 2>&1; then
                return 0
            fi
        done
    else
        if pgrep -x 'cron|crond' >/dev/null 2>&1; then return 0; fi
        if command -v crond >/dev/null 2>&1; then
            crond && pgrep -x crond >/dev/null 2>&1 && return 0
        elif command -v cron >/dev/null 2>&1; then
            cron && pgrep -x cron >/dev/null 2>&1 && return 0
        fi
    fi
    return 1
}

configure_renewal() {
    local timer cron_contents="" certbot_bin
    certbot_bin=$(command -v certbot) || return 1
    if has_systemd; then
        for timer in certbot.timer certbot-renew.timer snap.certbot.renew.timer; do
            if systemctl cat "$timer" >/dev/null 2>&1 &&
               systemctl enable --now "$timer" >/dev/null 2>&1; then
                success "已启用现有证书续签定时器：$timer。"
                return 0
            fi
        done
    fi
    if command -v crontab >/dev/null 2>&1; then
        cron_contents=$(read_root_crontab) || return 1
    fi
    if printf '%s\n' "$cron_contents" | grep -Eq '^[^#]*certbot[[:space:]]+renew' ||
       grep -ERq '^[^#]*certbot[[:space:]]+renew' /etc/crontab /etc/cron.d /etc/cron.daily /etc/periodic 2>/dev/null; then
        if ! ensure_cron_running; then
            error "已有续签任务，但无法启动 cron 服务，请检查当前容器或系统的服务管理。"
            return 1
        fi
        success "已使用现有 cron 续签任务。"
        return 0
    fi
    if has_systemd; then
        cat > /etc/systemd/system/buds-hy2-renew.service <<EOF
[Unit]
Description=Buds HY2 certificate renewal
[Service]
Type=oneshot
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=$certbot_bin renew --quiet --run-deploy-hooks
EOF
        cat > /etc/systemd/system/buds-hy2-renew.timer <<'TIMER_EOF'
[Unit]
Description=Buds HY2 certificate renewal timer
[Timer]
OnCalendar=*-*-* 03,15:00:00
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
TIMER_EOF
        systemctl daemon-reload
        systemctl enable --now buds-hy2-renew.timer
    else
        if ! command -v crontab >/dev/null 2>&1; then
            if command -v apt-get >/dev/null 2>&1; then
                apt-get install -y -qq cron >/dev/null 2>&1 || true
            elif command -v apk >/dev/null 2>&1; then
                apk add --no-cache dcron >/dev/null 2>&1 || true
            elif command -v dnf >/dev/null 2>&1; then
                dnf install -y -q cronie >/dev/null 2>&1 || true
            elif command -v yum >/dev/null 2>&1; then
                yum install -y -q cronie >/dev/null 2>&1 || true
            elif command -v pacman >/dev/null 2>&1; then
                pacman -S --needed --noconfirm cronie >/dev/null 2>&1 || true
            fi
        fi
        if ! command -v crontab >/dev/null 2>&1 || ! ensure_cron_running; then
            error "无法配置证书定期续签，请检查 cron 服务；可重新选择自签名模式。"
            return 1
        fi
        cron_contents=$(read_root_crontab) || return 1
        { printf '%s\n' "$cron_contents"
          printf '0 3,15 * * * PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin %s renew --quiet --run-deploy-hooks # buds-hy2-renew\n' "$certbot_bin"
        } | crontab -
    fi
    success "证书自动续签任务已启用。"
}

sync_node_certificate() (
    set -euo pipefail
    umask 077
    local domain=$1 dest=$2 cert_name=${3:-$1} lineage work cert_pub key_pub
    local -a ca_opts=()
    [[ "$cert_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && "$cert_name" != *..* ]] ||
        { echo "无效的 Certbot 证书名称：$cert_name" >&2; return 1; }
    lineage="/etc/letsencrypt/live/$cert_name"
    [[ -z "${RENEWED_LINEAGE:-}" || "${RENEWED_LINEAGE%/}" == "$lineage" ]] || return 0
    [[ -s "$lineage/fullchain.pem" && -s "$lineage/privkey.pem" ]] ||
        { echo "找不到 $lineage 对应的证书和私钥，请核对 Certbot 的证书名称。" >&2; return 1; }
    [[ -d "$dest" && ! -L "$dest" && ! -L "$dest/server.key" && ! -L "$dest/server.crt" ]] || return 1
    if cmp -s "$lineage/fullchain.pem" "$dest/server.crt" && cmp -s "$lineage/privkey.pem" "$dest/server.key"; then return 0; fi
    work=$(mktemp -d "$dest/.cert-sync.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    cp -L -- "$lineage/fullchain.pem" "$work/cert" && cp -L -- "$lineage/privkey.pem" "$work/key" || return 1
    [[ -n "${BUDS_SSL_CA_FILE:-}" && -f "${BUDS_SSL_CA_FILE}" ]] && ca_opts=(-CAfile "$BUDS_SSL_CA_FILE")
    cert_pub=$(openssl x509 -in "$work/cert" -noout -pubkey) &&
        key_pub=$(openssl pkey -in "$work/key" -passin pass: -pubout) &&
        [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]] &&
        openssl x509 -in "$work/cert" -noout -checkend 0 >/dev/null 2>&1 &&
        openssl verify ${ca_opts[@]+"${ca_opts[@]}"} -purpose sslserver -verify_hostname "$domain" -untrusted "$work/cert" "$work/cert" >/dev/null 2>&1 ||
        { echo "新证书无效、非受信任权威 CA 签发、已过期或与私钥不匹配。" >&2; return 1; }
    if id hysteria >/dev/null 2>&1; then chown root:hysteria "$work/cert" "$work/key" || return 1; fi
    chmod 640 "$work/cert" "$work/key" || return 1
    if [[ -f "$dest/server.key" ]]; then cp -p -- "$dest/server.key" "$work/previous" || return 1; fi
    mv -f -- "$work/key" "$dest/server.key" || return 1
    if ! mv -f -- "$work/cert" "$dest/server.crt"; then
        if [[ -f "$work/previous" ]]; then mv -f -- "$work/previous" "$dest/server.key" || { trap - EXIT; echo "原私钥保存在 $work/previous，请恢复后重试。" >&2; return 1; }
        else rm -f -- "$dest/server.key"; fi
        return 1
    fi
)

render_cert_hook() {
    printf '#!/usr/bin/env bash\n# buds-hy2 certificate deploy hook\n'
    declare -f sync_node_certificate
    if [[ -n "${2:-}" && "$2" != "$1" ]]; then
        printf 'sync_node_certificate %q %q %q\n' "$1" "$CONFIG_DIR" "$2"
    else
        printf 'sync_node_certificate %q %q\n' "$1" "$CONFIG_DIR"
    fi
}

cert_hook_kind() {
    local hook=$1 domain name body fn_hash
    [[ -f "$hook" && ! -L "$hook" ]] || return 1
    domain=$(sed -nE 's/^sync_node_certificate ([A-Za-z0-9.-]+) .*/\1/p' "$hook")
    if [[ "$domain" =~ ^[a-zA-Z0-9.-]+$ ]]; then
        name=$(awk 'END {if (NF >= 4) print $4}' "$hook" | tr -d "'\"" || true)
        if [[ -n "$name" && "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] && cmp -s "$hook" <(render_cert_hook "$domain" "$name"); then
            echo current; return 0
        fi
        if cmp -s "$hook" <(render_cert_hook "$domain"); then
            echo current; return 0
        fi
        fn_hash=$(sed '1,2d;$d' "$hook" | openssl dgst -sha256 2>/dev/null | awk '{print tolower($NF)}') || fn_hash=""
        if [[ "$fn_hash" == de1dad0895c9b6542b7919a9e6cb5a47f05a884b9453bad2364a8f8b244039f4 ||
              "$fn_hash" == d08bcfbe544fc9575fb9c133f79fab59192bfde0f5dc73e4d2db915dfad0c756 ]] &&
            cmp -s <(head -n 2 "$hook") <(printf '#!/usr/bin/env bash\n# buds-hy2 certificate deploy hook\n') &&
            { cmp -s <(tail -n 1 "$hook") <(printf 'sync_node_certificate %q %q\n' "$domain" "$CONFIG_DIR") ||
              { [[ -n "$name" && "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] &&
                cmp -s <(tail -n 1 "$hook") <(printf 'sync_node_certificate %q %q %q\n' "$domain" "$CONFIG_DIR" "$name"); }; }; then
            echo legacy; return 0
        fi
    fi
    body=$(tail -n +6 "$hook" | openssl dgst -sha256) || return 1
    domain=$(sed -n '3s/^DOMAIN=//p' "$hook")
    if [[ "${body##* }" != 0f192c00ba10902391387e2ca43bb2ac8cdc316a513b688d10019918566954d5 || ! "$domain" =~ ^[a-zA-Z0-9.-]+$ ]] ||
            ! cmp -s <(head -n 5 "$hook") <(printf '#!/usr/bin/env bash\nset -e\nDOMAIN=%q\nCONFIG_DIR=%q\nCONFIG_FILE=%q\n' "$domain" "$CONFIG_DIR" "$CONFIG_FILE"); then
        return 1
    fi
    echo legacy
}

get_cert_lineage() {
    local fallback=${1:-} hook=/etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh name=""
    if [[ -f "$hook" && ! -L "$hook" ]]; then
        name=$(awk 'END {if ($1 == "sync_node_certificate") print (NF >= 4 ? $4 : $2)}' "$hook" | tr -d "'\"" || true)
        [[ -n "$name" ]] || name=$(sed -n '3s/^DOMAIN=//p' "$hook" | tr -d "'\"" || true)
    fi
    [[ -n "$name" ]] || name=${fallback:-$(get_domain)}
    [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && "$name" != *..* ]] || return 1
    printf '%s\n' "$name"
}

write_cert_hook() (
    local target=$1 domain=$2 cert_name=${3:-$2} force=${4:-} stage
    [[ ! -L "$target" && ! -d "$target" ]] || return 1
    if [[ -e "$target" && "$force" != force ]] && ! cert_hook_kind "$target" >/dev/null; then
        echo "已保留已有续签钩子 $target，请核对其用途。" >&2; return 1
    fi
    stage=$(mktemp "${target}.XXXXXX") || return 1
    trap 'rm -f -- "$stage"' EXIT
    render_cert_hook "$domain" "$cert_name" > "$stage" && bash -n "$stage" && chmod 755 "$stage" && mv -f -- "$stage" "$target"
)

is_cloudflare_proxy_ip() {
    local ip=${1:-} a b c d num cidr bits base o1 o2 o3 o4 net mask
    if [[ "$ip" =~ ^(2606:4700:(0*:|[0-35-9a-f]|4[0-689a-f])|2400:cb00:|2803:f800:|2405:b500:|2405:8100:|2a06:98c0:|2c0f:f248:) ]]; then
        return 0
    fi
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
    c=$((10#${BASH_REMATCH[3]})); d=$((10#${BASH_REMATCH[4]}))
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
    num=$(( (a << 24) | (b << 16) | (c << 8) | d ))
    for cidr in 173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 \
        141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 \
        197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 \
        104.24.0.0/14 172.64.0.0/13 131.0.72.0/22; do
        bits=${cidr#*/}; base=${cidr%/*}
        IFS=. read -r o1 o2 o3 o4 <<< "$base"
        net=$(( (o1 << 24) | (o2 << 16) | (o3 << 8) | o4 ))
        mask=$(( -1 << (32 - bits) ))
        if (( ((num ^ net) & mask) == 0 )); then return 0; fi
    done
    return 1
}

resolve_domain_ipv4() {
    local target=$1 answer="" resolved=""
    [[ -n "$target" ]] || return 1
    if command -v getent >/dev/null 2>&1; then
        answer=$(getent ahostsv4 "$target" 2>/dev/null || true)
        resolved=$(printf '%s\n' "$answer" | awk 'NR==1 {print $1}')
    fi
    if [[ -z "$resolved" ]] && command -v dig >/dev/null 2>&1; then
        answer=$(dig +time=2 +tries=1 +short A "$target" 2>/dev/null || true)
        resolved=$(printf '%s\n' "$answer" | awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print; exit}')
    fi
    if [[ -z "$resolved" ]] && command -v host >/dev/null 2>&1; then
        answer=$(host -W 2 -t A "$target" 2>/dev/null || true)
        resolved=$(printf '%s\n' "$answer" | awk '/has address/ {print $4; exit}')
    fi
    if [[ -z "$resolved" ]] && command -v nslookup >/dev/null 2>&1; then
        answer=$(nslookup "$target" 2>/dev/null || true)
        resolved=$(printf '%s\n' "$answer" | awk '
            /^Name:[[:space:]]/ {found=1}
            found && /^Address([[:space:]][0-9]+)?:[[:space:]]/ {
                sub(/^Address([[:space:]][0-9]+)?:[[:space:]]*/, "")
                if ($1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $1; exit}
            }')
    fi
    [[ -n "$resolved" ]] || return 1
    printf '%s\n' "$resolved"
}

inspect_web_coexistence() {
    local indent=${1:-"  "} raw="" summary
    if command -v ss >/dev/null 2>&1; then
        raw=$(ss -H -lnutp 2>/dev/null || true)
    elif command -v netstat >/dev/null 2>&1; then
        raw=$(netstat -lnutp 2>/dev/null || true)
    fi
    [[ -n "$raw" ]] || return 0
    summary=$(awk -v indent="$indent" '
        {
            proto = tolower($1)
            if (proto ~ /^(tcp|udp)[46]?$/) {
                base_proto = substr(proto, 1, 3)
                loc = ($1 ~ /^(tcp|udp)[46]?$/ && $2 ~ /^(LISTEN|UNCONN|[0-9]+)$/) ? ($2 ~ /^[0-9]+$/ ? $4 : $5) : $4
            } else if ($1 ~ /^(LISTEN|UNCONN)$/) {
                base_proto = "udp"
                loc = $4
            } else {
                next
            }
            n = split(loc, parts, ":")
            port = parts[n]
            if (port != "80" && port != "443") next
            fam = (loc ~ /^\[/ || proto ~ /6$/) ? "IPv6" : "IPv4"
            owner = "未知进程"
            if (match($0, /\("[^"]+"/)) {
                owner = substr($0, RSTART + 2, RLENGTH - 3)
            } else if (match($0, /[0-9]+\/[A-Za-z0-9_.-]+/)) {
                owner = substr($0, RSTART, RLENGTH)
                sub(/^[0-9]+\//, "", owner)
            }
            key = toupper(base_proto) " " port " (" fam ", " owner ")"
            if (!seen[key]++) items[++count] = key
            if (base_proto == "tcp") has_web = 1
            if (base_proto == "udp" && port == "443" && owner != "hysteria") udp443_owner = owner
        }
        END {
            if (count > 0) {
                printf "%s同机 80/443 监听：", indent
                for (i = 1; i <= count; i++) printf "%s%s", (i > 1 ? "；" : ""), items[i]
                printf "\n"
            }
            if (has_web) {
                printf "%s共存保护：现有 TCP 网站与证书保持原状，TCP 80/443 与同号 UDP 互不冲突。\n", indent
            }
            if (udp443_owner != "") {
                printf "%s⚠ 冲突提示：UDP 443 已被 %s 占用（如 HTTP/3 QUIC），HY2 请选用其他空闲 UDP 端口。\n", indent, udp443_owner
            }
        }
    ' <<< "$raw")
    [[ -z "$summary" ]] || printf '%s\n' "$summary"
}

discover_matching_lineages() {
    local domain=$1 live_root="/etc/letsencrypt/live" dir name cert key cert_pub key_pub enddate sans
    local -a ca_opts=()
    [[ -d "$live_root" && ! -L "$live_root" ]] || return 0
    [[ -n "${BUDS_SSL_CA_FILE:-}" && -f "${BUDS_SSL_CA_FILE}" ]] && ca_opts=(-CAfile "$BUDS_SSL_CA_FILE")
    for dir in "$live_root"/*; do
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        name=$(basename "$dir")
        [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && "$name" != README && "$name" != *..* ]] || continue
        cert="$dir/fullchain.pem"
        key="$dir/privkey.pem"
        [[ -s "$cert" && -s "$key" ]] || continue
        cert_pub=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null) || continue
        key_pub=$(openssl pkey -in "$key" -passin pass: -pubout 2>/dev/null) || continue
        [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]] || continue
        openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 || continue
        openssl verify ${ca_opts[@]+"${ca_opts[@]}"} -purpose sslserver -verify_hostname "$domain" -untrusted "$cert" "$cert" >/dev/null 2>&1 || continue
        enddate=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || echo "未知")
        sans=$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null |
            tr ',' '\n' | sed -n 's/^[[:space:]]*DNS://p' | paste -sd ',' - || true)
        [[ -n "$sans" ]] || sans="$domain"
        printf '%s|%s|%s\n' "$name" "$enddate" "$sans"
    done
}

resolve_newest_matching_lineage() {
    local domain=$1 prefer_cert_file=${2:-} name best_name="" best_rank=-1 best_mtime=-1
    local cert mtime rank target_pub="" cert_pub=""
    if [[ -n "$prefer_cert_file" && -s "$prefer_cert_file" ]]; then
        target_pub=$(openssl x509 -in "$prefer_cert_file" -noout -pubkey 2>/dev/null || true)
    fi
    while IFS='|' read -r name _; do
        [[ -n "$name" ]] || continue
        cert="/etc/letsencrypt/live/$name/fullchain.pem"
        mtime=$(stat -Lc '%Y' -- "$cert" 2>/dev/null || echo 0)
        [[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
        rank=1
        if [[ "$name" == "$domain" || "$name" =~ ^"${domain}"-[0-9]+$ ]]; then
            rank=2
        fi
        if [[ -n "$target_pub" ]]; then
            cert_pub=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null || true)
            if [[ -n "$cert_pub" && "$cert_pub" == "$target_pub" ]]; then
                rank=3
            fi
        fi
        if (( rank > best_rank || (rank == best_rank && mtime >= best_mtime) )); then
            best_rank=$rank
            best_mtime=$mtime
            best_name=$name
        fi
    done < <(discover_matching_lineages "$domain")
    [[ -n "$best_name" ]] || return 1
    printf '%s\n' "$best_name"
}

find_nginx_webroot() {
    local target_domain=${1:-${DOMAIN:-}} root_dir="" file
    local -a confs=()
    for file in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf /etc/nginx/http.d/*.conf /etc/nginx/nginx.conf; do
        [[ -f "$file" ]] && confs+=("$file")
    done
    if (( ${#confs[@]} > 0 )); then
        root_dir=$(awk -v dom="$(printf '%s' "$target_domain" | tr 'A-Z' 'a-z')" '
            function unquote(val) {
                gsub(/^[[:space:]"'\'']+|[[:space:]"'\'']+$/, "", val)
                return val
            }
            function finalize_server(    chosen) {
                if (!in_srv) return
                chosen = (acme_root != "" ? acme_root : srv_root)
                if (chosen != "") {
                    if (first_srv_root == "") first_srv_root = chosen
                    if (is_default && default_srv_root == "") default_srv_root = chosen
                    if (dom != "") {
                        if (matched == 2 && exact_root == "") exact_root = chosen
                        else if (matched == 1 && wild_root == "") wild_root = chosen
                    }
                }
                in_srv = 0; srv_depth = 0; in_acme_loc = 0; acme_depth = 0
                matched = 0; is_default = 0; srv_root = ""; acme_root = ""
            }
            FNR == 1 {
                finalize_server()
                depth = 0; stmt = ""
            }
            {
                line = $0; sub(/#.*/, "", line)
                gsub(/[{};]/, " & ", line)
                ntok = split(line, toks, /[[:space:]]+/)
                for (t = 1; t <= ntok; t++) {
                    tok = toks[t]
                    if (tok == "") continue
                    if (tok == "{") {
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", stmt)
                        if (!in_srv && stmt == "server") {
                            in_srv = 1; srv_depth = depth + 1
                            matched = 0; is_default = 0; srv_root = ""; acme_root = ""
                        } else if (in_srv && depth == srv_depth && stmt ~ /^location([[:space:]]|$)/) {
                            loc = stmt
                            sub(/^location[[:space:]]+(([=~*]+|\^~)[[:space:]]+)?/, "", loc)
                            loc = unquote(loc)
                            if (loc ~ /^\/\.well-known(\/acme-challenge)?\/?$/) {
                                in_acme_loc = 1; acme_depth = depth + 1
                            }
                        }
                        depth++
                        stmt = ""
                    } else if (tok == "}") {
                        if (in_acme_loc && depth == acme_depth) { in_acme_loc = 0; acme_depth = 0 }
                        if (in_srv && depth == srv_depth) { finalize_server() }
                        if (depth > 0) depth--
                        stmt = ""
                    } else if (tok == ";") {
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", stmt)
                        if (in_srv && depth == srv_depth) {
                            if (stmt ~ /^listen[[:space:]]+/ && stmt ~ /(^|[[:space:]])default_server([[:space:]]|$)/) {
                                is_default = 1
                            } else if (dom != "" && stmt ~ /^server_name[[:space:]]+/) {
                                tmp = stmt; sub(/^server_name[[:space:]]+/, "", tmp)
                                n = split(tolower(tmp), names, /[[:space:]]+/)
                                for (i = 1; i <= n; i++) {
                                    pat = unquote(names[i])
                                    if (pat == dom) matched = 2
                                    else if (matched < 1 && substr(pat, 1, 2) == "*." && length(dom) > length(pat) - 1 &&
                                             substr(dom, length(dom) - length(pat) + 2) == substr(pat, 2)) matched = 1
                                    else if (matched < 1 && substr(pat, 1, 1) == "." && length(dom) > length(pat) &&
                                             substr(dom, length(dom) - length(pat) + 1) == pat) matched = 1
                                }
                            } else if (stmt ~ /^root[[:space:]]+/) {
                                tmp = stmt; sub(/^root[[:space:]]+/, "", tmp)
                                tmp = unquote(tmp)
                                if (tmp != "") srv_root = tmp
                            }
                        } else if (in_srv && in_acme_loc && depth == acme_depth && stmt ~ /^root[[:space:]]+/) {
                            tmp = stmt; sub(/^root[[:space:]]+/, "", tmp)
                            tmp = unquote(tmp)
                            if (tmp != "") acme_root = tmp
                        }
                        stmt = ""
                    } else {
                        stmt = (stmt == "" ? tok : stmt " " tok)
                    }
                }
            }
            END {
                finalize_server()
                if (exact_root != "") print exact_root
                else if (wild_root != "") print wild_root
                else if (default_srv_root != "") print default_srv_root
                else if (dom == "" && first_srv_root != "") print first_srv_root
            }
        ' "${confs[@]}" 2>/dev/null | head -1)
        if [[ -n "$root_dir" && -d "$root_dir" ]]; then
            echo "$root_dir"
            return 0
        fi
        if [[ -n "$target_domain" ]]; then
            echo ""
            return 0
        fi
    fi
    local candidate
    for candidate in "/var/lib/nginx/html" "/usr/share/nginx/html" "/var/www/localhost/htdocs" "/var/www/html" "/var/www"; do
        if [[ -d "$candidate" ]]; then
            echo "$candidate"
            return 0
        fi
    done
    echo ""
}

verify_webroot_challenge() (
    local domain=$1 webroot=$2 challenge_dir probe_name probe_val body code target reached=false
    [[ -n "$domain" && -d "$webroot" && ! -L "$webroot" ]] || return 1
    challenge_dir="$webroot/.well-known/acme-challenge"
    local created_wellknown=false created_challenge=false
    [[ -d "$webroot/.well-known" ]] || created_wellknown=true
    [[ -d "$challenge_dir" ]] || created_challenge=true
    mkdir -p -m 0755 -- "$challenge_dir" 2>/dev/null || return 1
    probe_name=".buds-check-$(openssl rand -hex 6 2>/dev/null || echo $$)"
    probe_val="buds-acme-$(openssl rand -hex 8 2>/dev/null || echo ok)"
    trap '
        rm -f -- "$challenge_dir/$probe_name" 2>/dev/null || true
        if [[ "$created_challenge" == true ]]; then rmdir -- "$challenge_dir" 2>/dev/null || true; fi
        if [[ "$created_wellknown" == true ]]; then rmdir -- "$webroot/.well-known" 2>/dev/null || true; fi
    ' EXIT
    printf '%s' "$probe_val" > "$challenge_dir/$probe_name" && chmod 0644 "$challenge_dir/$probe_name" || return 1
    local -a targets=("127.0.0.1" "[::1]")
    if command -v ss >/dev/null 2>&1; then
        local bind_ip
        while IFS= read -r bind_ip; do
            [[ -n "$bind_ip" ]] && targets+=("$bind_ip")
        done < <(ss -H -lnt 2>/dev/null | awk '$4 ~ /:[8][0]$/ {sub(/:80$/, "", $4); if ($4 != "0.0.0.0" && $4 != "*" && $4 != "[::]" && $4 != "127.0.0.1" && $4 != "[::1]") print $4}')
    fi
    for target in "${targets[@]}"; do
        if body=$(curl -q --noproxy '*' -sS --connect-timeout 2 --max-time 4 \
                -H "Host: $domain" -w $'\n%{http_code}' "http://${target}/.well-known/acme-challenge/$probe_name" 2>/dev/null); then
            reached=true
            code=${body##*$'\n'}
            body=${body%$'\n'*}
            if [[ "$code" == "200" && "$body" == "$probe_val" ]]; then
                return 0
            fi
        fi
    done
    # 若本机已有 HTTP 监听响应但返回内容/状态码不匹配，明确判定失败以阻止污染无关站点目录；
    # 仅在完全无本地 TCP 80 可连（如离线单测桩）时放行交由 Certbot 自行校验。
    [[ "$reached" == false ]]
)

ensure_certbot_dns_cloudflare() {
    if certbot plugins 2>/dev/null | grep -qi 'dns-cloudflare'; then return 0; fi
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3-certbot-dns-cloudflare >/dev/null 2>&1 || true
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache certbot-dns-cloudflare >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        "$(command -v dnf || command -v yum)" install -y -q python3-certbot-dns-cloudflare >/dev/null 2>&1 || true
    elif command -v pacman >/dev/null 2>&1; then
        pacman -S --needed --noconfirm certbot-dns-cloudflare >/dev/null 2>&1 || true
    fi
    certbot plugins 2>/dev/null | grep -qi 'dns-cloudflare'
}

issue_cloudflare_dns01_cert() (
    set -eo pipefail
    umask 077
    local domain=$1 cf_token="" secret_dir="/etc/letsencrypt/.secrets" cred_file stage_cred="" bak_cred="" had_cred=false out rc=0
    [[ "$domain" =~ ^[a-zA-Z0-9.-]+$ && "$domain" != *..* ]] || { echo "无效域名：$domain" >&2; return 1; }
    if ! ensure_certbot_dns_cloudflare; then
        echo "当前系统缺少 certbot-dns-cloudflare 插件。请安装 python3-certbot-dns-cloudflare 后重试，或选用其他证书方式。" >&2
        return 1
    fi
    echo "Cloudflare DNS-01 验证无需占用本机 80/443 端口，适合同机已有网站或反代环境。"
    echo "请在 Cloudflare「个人资料 -> API 令牌」创建仅包含目标域名区域「区域 -> DNS -> 编辑 (Zone:DNS:Edit)」权限的令牌。"
    if [[ -t 0 ]]; then
        read -rsp "粘贴 Cloudflare API 令牌（输入隐藏，回车取消）：" cf_token || return 1
        echo ""
    else
        read -r cf_token || true
    fi
    cf_token=$(printf '%s' "$cf_token" | tr -d '[:space:]')
    [[ -n "$cf_token" ]] || { echo "已取消录入 Cloudflare API 令牌。" >&2; return 1; }
    if [[ ! "$cf_token" =~ ^[A-Za-z0-9_-]{20,128}$ ]]; then
        echo "令牌格式无效（仅支持 20–128 位字母、数字、下划线或短横线，请勿填入 Global API Key 或多余空格）。" >&2
        return 1
    fi
    [[ ! -L "$secret_dir" ]] && mkdir -p -m 0700 -- "$secret_dir" || return 1
    chown root:root "$secret_dir" 2>/dev/null || true
    chmod 0700 "$secret_dir"
    cred_file="$secret_dir/buds-hy2-cloudflare-${domain}.ini"
    [[ ! -L "$cred_file" ]] || { echo "拒绝写入符号链接凭据文件：$cred_file" >&2; return 1; }
    trap 'rm -f -- "${stage_cred:-}" "${bak_cred:-}" 2>/dev/null || true' EXIT
    if [[ -f "$cred_file" ]]; then
        bak_cred=$(mktemp "$secret_dir/.buds-cf-bak.XXXXXX") || return 1
        chmod 0600 "$bak_cred"
        cp -p -- "$cred_file" "$bak_cred" || return 1
        had_cred=true
    fi
    stage_cred=$(mktemp "$secret_dir/.buds-cf.XXXXXX") || return 1
    chmod 0600 "$stage_cred"
    chown root:root "$stage_cred" 2>/dev/null || true
    printf 'dns_cloudflare_api_token = %s\n' "$cf_token" > "$stage_cred"
    mv -f -- "$stage_cred" "$cred_file"
    stage_cred=""
    out=$(certbot certonly --dns-cloudflare \
        --dns-cloudflare-credentials "$cred_file" \
        --dns-cloudflare-propagation-seconds "${BUDS_CF_PROPAGATION_SECONDS:-20}" \
        -d "$domain" \
        --agree-tos \
        --register-unsafely-without-email \
        --keep-until-expiring \
        --non-interactive 2>&1) || rc=$?
    out=${out//"$cf_token"/[REDACTED]}
    if (( rc != 0 )); then
        if [[ "$had_cred" == true && -n "$bak_cred" && -f "$bak_cred" ]]; then
            mv -f -- "$bak_cred" "$cred_file" 2>/dev/null || true
            bak_cred=""
        elif ! grep -RFqs -- "$cred_file" /etc/letsencrypt/renewal 2>/dev/null; then
            rm -f -- "$cred_file"
            rmdir -- "$secret_dir" 2>/dev/null || true
        fi
        echo "Cloudflare DNS-01 证书签发未通过（原证书保持不变）：" >&2
        printf '%s\n' "$out" | tail -n 12 >&2
        return "$rc"
    fi
    rm -f -- "${bak_cred:-}"
    bak_cred=""
)

setup_certificates() {
    info "配置 SSL 证书..."

    mkdir -p "$CONFIG_DIR" "$HOOK_DIR"

    local default_mode="1" selected_lineage=""
    if [[ "$IS_NAT" == "true" || "$IS_CONTAINER" == "true" || "$HAVE_CERTBOT" != "true" ]]; then
        default_mode="2"
        warn "检测到当前处于 NAT / 容器虚拟化环境或未预装 Certbot。"
        info "提示: 容器/NAT 环境通常未直接映射外部 80 端口，默认推荐使用【选项 2】极速自签名证书（或【选项 3】Cloudflare DNS-01）。"
    fi

    local -a existing_certs=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && existing_certs+=("$line")
    done < <(discover_matching_lineages "$DOMAIN" || true)
    if (( ${#existing_certs[@]} > 0 )); then
        info "检测到本机已有覆盖 ${DOMAIN} 的有效 CA 证书（无需重占 80 端口，网站私钥目录权限保持原状）："
        local idx
        for idx in "${!existing_certs[@]}"; do
            local c_name c_exp c_sans
            IFS='|' read -r c_name c_exp c_sans <<< "${existing_certs[idx]}"
            echo -e "     ${C_GREEN}$((idx + 1)).${C_RESET} 证书名: ${C_WHITE}${c_name}${C_RESET} · 到期: ${c_exp} · 覆盖: ${c_sans}"
        done
    fi

    echo -e "\n  ${C_SUBBAR}  ${C_WHITE}请选择 SSL 证书申请模式:${C_RESET}"
    echo -e "     ${C_ORANGE_BOLD}1.${C_RESET} ${C_WHITE}Let's Encrypt 官方权威证书${C_RESET} ${C_GRAY_MID}(优先复用本机匹配证书，或经 Nginx / Webroot / 空闲 80 端口零停机验证)${C_RESET}"
    echo -e "     ${C_ORANGE_BOLD}2.${C_RESET} ${C_WHITE}极速自签名 ECC 证书${C_RESET}        ${C_GRAY_MID}(无需 80 端口，SHA-256 指纹锁定，专为 NAT VPS / 容器 / 受限环境定制)${C_RESET}"
    echo -e "     ${C_ORANGE_BOLD}3.${C_RESET} ${C_WHITE}Cloudflare DNS-01 权威证书${C_RESET} ${C_GRAY_MID}(使用区域 DNS 编辑令牌 TXT 验证，免 80 端口，与现有网站零冲突)${C_RESET}"

    local CERT_MODE
    if [[ "$default_mode" == "2" ]]; then
        read -rp "$(echo -e "  ${C_ORANGE_BOLD}❯${C_RESET} ${C_WHITE}请选择证书模式 [默认: 2 (NAT容器推荐)]: ${C_RESET}")" CERT_MODE
        CERT_MODE="${CERT_MODE:-2}"
    else
        read -rp "$(echo -e "  ${C_ORANGE_BOLD}❯${C_RESET} ${C_WHITE}请选择证书模式 [默认: 1]: ${C_RESET}")" CERT_MODE
        CERT_MODE="${CERT_MODE:-1}"
    fi

    if [[ "$CERT_MODE" == "2" ]]; then
        generate_self_signed_cert "$DOMAIN"
        return 0
    fi

    if [[ "$CERT_MODE" == "1" ]] && (( ${#existing_certs[@]} > 0 )); then
        if (( ${#existing_certs[@]} == 1 )); then
            local reuse_ans="y"
            if [[ -t 0 ]]; then
                read -rp "是否直接复用本机已有匹配证书 ${existing_certs[0]%%|*}？(Y/n) [默认 y]: " reuse_ans || reuse_ans="y"
            fi
            if [[ "${reuse_ans:-y}" =~ ^[Yy]$ ]]; then
                selected_lineage="${existing_certs[0]%%|*}"
            fi
        elif [[ -t 0 ]]; then
            local pick_idx
            read -rp "检测到多张匹配证书，输入编号 1–${#existing_certs[@]} 复用（输入 0 重新申请）[默认 1]: " pick_idx || pick_idx="1"
            pick_idx="${pick_idx:-1}"
            if [[ "$pick_idx" =~ ^[1-9][0-9]*$ ]] && (( pick_idx <= ${#existing_certs[@]} )); then
                selected_lineage="${existing_certs[pick_idx-1]%%|*}"
            fi
        else
            selected_lineage="${existing_certs[0]%%|*}"
        fi
        if [[ -n "$selected_lineage" ]]; then
            sync_node_certificate "$DOMAIN" "$CONFIG_DIR" "$selected_lineage" || return 1
            write_cert_hook "$HOOK_FILE" "$DOMAIN" "$selected_lineage" || warn "已有定制续签钩子已保留，请确认其能同步 $selected_lineage。"
            if [[ "$HAVE_CERTBOT" == "true" ]]; then
                configure_renewal || warn "证书已复用，请手动确认本机续签定时任务。"
            fi
            success "已安全复用现有证书 (${selected_lineage})，网站证书与私钥目录权限未作任何改动。"
            return 0
        fi
    fi

    if [[ "$HAVE_CERTBOT" != "true" ]]; then
        warn "未检测到 certbot，无法申请 Let's Encrypt 证书。"
        if [[ -t 0 ]]; then
            local fb_ans
            read -rp "是否改用带 SHA-256 指纹锁定的自签名 ECC 证书继续部署？[Y/n]: " fb_ans || return 1
            [[ "${fb_ans:-y}" =~ ^[Yy]$ ]] || { error "已取消部署，请先安装 certbot 后重试。"; return 1; }
        fi
        info "切换为极速自签名 ECC 证书继续部署..."
        generate_self_signed_cert "$DOMAIN"
        return 0
    fi

    local cert_success=false
    selected_lineage=""

    if [[ "$CERT_MODE" == "3" ]]; then
        if issue_cloudflare_dns01_cert "$DOMAIN"; then
            cert_success=true
        fi
    else
        local has_nginx=false
        if is_nginx_running; then
            has_nginx=true
        fi

        if [[ "$has_nginx" == "true" ]] || ! is_port_80_listening; then
            if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
                add_ufw_rule 80/tcp
            fi
        fi

        # 方案 1: 若检测到 Nginx，优先尝试 --nginx 插件 (零停机)
        if [[ "$has_nginx" == "true" ]]; then
            info "检测到运行中的 Nginx，尝试使用 --nginx 插件进行零停机证书申领..."
            if certbot certonly --nginx \
                -d "$DOMAIN" \
                --agree-tos \
                --register-unsafely-without-email \
                --keep-until-expiring \
                --non-interactive 2>/dev/null; then
                cert_success=true
            fi

            # 方案 2: 若 --nginx 插件未成功，仅在 HTTP-01 挑战目录预检通过时执行 --webroot
            if [[ "$cert_success" != "true" ]]; then
                local webroot
                webroot=$(find_nginx_webroot "$DOMAIN")
                if [[ -n "$webroot" ]]; then
                    if verify_webroot_challenge "$DOMAIN" "$webroot"; then
                        info "尝试使用 Nginx 网站根目录 (${webroot}) 进行 --webroot 验证..."
                        if certbot certonly --webroot -w "$webroot" \
                            -d "$DOMAIN" \
                            --agree-tos \
                            --register-unsafely-without-email \
                            --keep-until-expiring \
                            --non-interactive 2>/dev/null; then
                            cert_success=true
                        fi
                    else
                        warn "多站点安全保护：本机 80 端口对 Host: ${DOMAIN} 返回的挑战内容与目录 ${webroot} 不一致，已跳过 --webroot 以免在无关站点目录创建文件（建议选用 Cloudflare DNS-01）。"
                    fi
                fi
            fi

        elif ! is_port_80_listening; then
            info "80 端口空闲，使用 --standalone 独立模式申请证书..."
            if certbot certonly --standalone \
                -d "$DOMAIN" \
                --agree-tos \
                --register-unsafely-without-email \
                --keep-until-expiring \
                --non-interactive; then
                cert_success=true
            fi
        else
            warn "80 端口已被其他服务占用，保留现有网站/服务不停止（未自动开放 80 防火墙规则）。"
        fi
    fi

    if [[ "$cert_success" == "true" ]]; then
        if ! selected_lineage=$(resolve_newest_matching_lineage "$DOMAIN"); then
            warn "签发的证书未通过系统权威根证书链或主机名校验（请检查是否误启用了 Let's Encrypt Staging 测试环境）。"
            cert_success=false
        fi
    fi

    if [[ "$cert_success" != "true" ]]; then
        warn "Let's Encrypt 证书验证未通过 (常见于 80 端口被占用/未映射、开启了 Cloudflare 橙云或令牌权限不足)。"
        if [[ -t 0 ]]; then
            local fallback_choice
            read -rp "是否明确改用带 SHA-256 指纹锁定的自签名 ECC 证书继续部署？(y/N) [输入 n 停止安装以便改选 Cloudflare DNS-01 或检查解析]: " fallback_choice || return 1
            if [[ ! "${fallback_choice:-n}" =~ ^[Yy]$ ]]; then
                error "已停止安装，现有证书与网站服务未受影响。"
                return 1
            fi
        fi
        info "切换为自签名 ECC 证书继续完成节点部署 (自动导出 SHA-256 证书指纹)..."
        generate_self_signed_cert "$DOMAIN"
        return 0
    fi

    mkdir -p "$CONFIG_DIR" "$HOOK_DIR"

    sync_node_certificate "$DOMAIN" "$CONFIG_DIR" "$selected_lineage" || return 1
    write_cert_hook "$HOOK_FILE" "$DOMAIN" "$selected_lineage" || return 1

    configure_renewal || warn "证书已部署，但自动续签定时任务配置失败，请稍后手动检查系统 cron 或 systemd timer。"

    success "SSL 证书部署完成，已挂载自动续期热同步钩子。"
}

validate_core_binary() {
    local magic
    magic=$(head -c 4 "$1" 2>/dev/null || true)
    [[ "$magic" == $'\x7fELF' ]] && "$1" version >/dev/null 2>&1
}

install_official_core() (
    # 子 Shell 将临时目录的退出清理限制在本次下载，不改变安装器的其他 trap。
    info "下载并校验官方 Hysteria 2 内核..."
    local arch binary_name headers release_url version base_url download_dir expected actual
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64) binary_name="hysteria-linux-amd64" ;;
        aarch64|arm64) binary_name="hysteria-linux-arm64" ;;
        armv7*|armhf|armv6*) binary_name="hysteria-linux-arm" ;;
        armv5*) binary_name="hysteria-linux-armv5" ;;
        i386|i686) binary_name="hysteria-linux-386" ;;
        s390x) binary_name="hysteria-linux-s390x" ;;
        mipsle) binary_name="hysteria-linux-mipsle" ;;
        riscv64) binary_name="hysteria-linux-riscv64" ;;
        loongarch64) binary_name="hysteria-linux-loong64" ;;
        *) error "不支持的 CPU 架构：$arch，停止安装。"; return 1 ;;
    esac
    mkdir -p /usr/local/bin
    local target_parent
    target_parent=$(cd /usr/local/bin && pwd -P)
    download_dir=$(mktemp -d "$target_parent/.buds-hy2-download.XXXXXXXX") || return 1
    [[ "$download_dir" == "$target_parent"/.buds-hy2-download.* && -d "$download_dir" ]] || return 1
    trap 'rm -rf -- "$download_dir"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    # 只解析官方 HTTPS 重定向的版本；摘要和内核随后使用同一个固定版本。
    if ! headers=$(curl -fsSI --connect-timeout 8 --max-time 20 --retry 1 \
        --proto '=https' https://github.com/HyNetworks/hysteria/releases/latest); then
        error "无法获取官方内核版本，请检查服务器网络。"
        return 1
    fi
    release_url=$(printf '%s\n' "$headers" | tr -d '\r' | awk 'tolower($1)=="location:" {print $2; exit}')
    version="${release_url#https://github.com/HyNetworks/hysteria/releases/tag/}"
    if [[ ! "$version" =~ ^app/v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        error "官方版本信息无效，未执行任何下载文件。"
        return 1
    fi
    base_url="https://github.com/HyNetworks/hysteria/releases/download/${version}"
    if ! curl -fsSL --connect-timeout 8 --max-time 30 --retry 1 \
        --proto '=https' --proto-redir '=https' "$base_url/hashes.txt" -o "$download_dir/hashes.txt"; then
        error "无法获取官方 SHA-256 摘要，停止安装。"
        return 1
    fi
    expected=$(awk -v name="$binary_name" '
        {file=$2; sub(/^\*/, "", file); sub(/^.*\//, "", file)}
        file==name {print tolower($1); exit}' "$download_dir/hashes.txt")
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
        error "官方摘要中未找到当前架构的内核，停止安装。"
        return 1
    fi
    if ! curl -fSL --connect-timeout 8 --max-time 120 --retry 2 \
        --proto '=https' --proto-redir '=https' "$base_url/$binary_name" -o "$download_dir/hysteria"; then
        error "官方内核下载失败，请检查服务器网络。"
        return 1
    fi
    actual=$(openssl dgst -sha256 "$download_dir/hysteria" | awk '{print tolower($NF)}')
    if [[ "$actual" != "$expected" ]]; then
        error "内核 SHA-256 校验失败，已拒绝执行和安装。"
        return 1
    fi
    chmod 755 "$download_dir/hysteria"
    if ! validate_core_binary "$download_dir/hysteria"; then
        error "已校验的内核无法在当前系统运行，原有二进制保持不变。"
        return 1
    fi
    mv -f "$download_dir/hysteria" /usr/local/bin/hysteria
    success "官方内核 ${version#app/} 安装完成，SHA-256 校验通过。"
)

service_group_exists() {
    if command -v getent >/dev/null 2>&1; then
        getent group hysteria >/dev/null 2>&1
    else
        grep -q '^hysteria:' /etc/group
    fi
}

ensure_service_account() {
    if ! service_group_exists; then
        if command -v groupadd >/dev/null 2>&1; then
            groupadd -r hysteria || return 1
        else
            addgroup -S hysteria || return 1
        fi
    fi
    if id hysteria >/dev/null 2>&1; then
        return 0
    fi
    if command -v useradd >/dev/null 2>&1; then
        useradd -r -M -g hysteria -s /sbin/nologin hysteria
    else
        adduser -S -D -H -G hysteria -s /sbin/nologin hysteria
    fi
}

generate_server_config() (
    umask 077
    info "写入服务端安全加固与极致性能配置..."
    cat <<EOF > "$CONFIG_FILE"
listen: ${LISTEN_STR}

tls:
  cert: ${CONFIG_DIR}/server.crt
  key: ${CONFIG_DIR}/server.key

auth:
  type: password
  password: "${AUTH_PASSWORD}"

obfs:
  type: salamander
  salamander:
    password: "${OBFS_PASSWORD}"

quic:
  initStreamReceiveWindow: 16777216
  maxStreamReceiveWindow: 16777216
  initConnReceiveWindow: 41943040
  maxConnReceiveWindow: 41943040

masquerade:
  type: proxy
  proxy:
    url: https://news.ycombinator.com/
    rewriteHost: true
EOF

    if ensure_service_account; then
        chown root:hysteria "$CONFIG_DIR" "$CONFIG_FILE" "$CONFIG_DIR/server.crt" "$CONFIG_DIR/server.key" || return 1
        chmod 750 "$CONFIG_DIR"
        chmod 640 "$CONFIG_FILE"
        success "服务端配置文件写入完毕 (权限 640，归属 root:hysteria)。"
    else
        chown root:root "$CONFIG_DIR" "$CONFIG_FILE" "$CONFIG_DIR/server.crt" "$CONFIG_DIR/server.key" || return 1
        chmod 700 "$CONFIG_DIR"
        chmod 600 "$CONFIG_FILE"
        success "服务端配置文件写入完毕 (权限 600，归属 root:root)。"
    fi
)

tune_kernel_network() (
    [[ "$IS_CONTAINER" != true && -w /proc/sys/net/core/rmem_max ]] || return 0
    local file="$SYSCTL_FILE" key current stage
    if [[ -e "$file" || -L "$file" ]]; then
        info "已有 $file，沿用本机调优配置。"
        return 0
    fi
    mkdir -p /etc/sysctl.d || return 1
    stage=$(mktemp "${file}.XXXXXX") || return 1
    trap 'rm -f -- "$stage"' EXIT
    echo '# buds-hy2 UDP socket buffers' > "$stage"
    for key in net.core.rmem_max net.core.wmem_max; do
        current=$(sysctl -n "$key") && [[ "$current" =~ ^[0-9]+$ ]] || continue
        if (( current < 67108864 )); then printf '%s=67108864\n' "$key" >> "$stage"; fi
    done
    grep -q '^net' "$stage" || return 0
    chmod 644 "$stage" && ln -- "$stage" "$file" || return 1
    if sysctl -p "$file" >/dev/null; then success "已提高 UDP 套接字缓冲区上限。"
    else warn "部分缓冲区上限未能应用，请核对 $file。"; fi
)

configure_service() {
    info "设置服务守护进程与高可用自愈..."
    
    local service_caps="CAP_NET_BIND_SERVICE"
    if [[ "$IS_PORT_HOPPING" == true ]]; then
        # Hysteria 原生端口范围通过 nftables/iptables 重定向，需要网络管理权限。
        service_caps+=" CAP_NET_ADMIN"
    fi

    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
        mkdir -p "$(dirname "$SERVICE_FILE")" "$OVERRIDE_DIR"
        local service_user="root"
        if id hysteria >/dev/null 2>&1 && service_group_exists; then
            service_user="hysteria"
        fi
        cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=Hysteria 2 Server Service
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/hysteria server --config ${CONFIG_FILE}
WorkingDirectory=${CONFIG_DIR}
User=${service_user}
Group=${service_user}
CapabilityBoundingSet=${service_caps}
AmbientCapabilities=${service_caps}
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
        cat <<EOF > "$OVERRIDE_FILE"
[Service]
Restart=on-failure
RestartSec=3s
LimitNOFILE=1048576
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EOF
        systemctl daemon-reload
        success "systemd 自动重启与并发限制配置生效 (崩溃 3 秒自愈 + 104 万描述符)。"
    elif [[ "$INIT_SYSTEM" == "openrc" ]]; then
        local openrc_user="root" openrc_group="root" openrc_caps="" supervise_help
        if id hysteria >/dev/null 2>&1 && service_group_exists; then
            openrc_user="hysteria"
            openrc_group="hysteria"
            if [[ "$IS_PORT_HOPPING" == true ]]; then
                supervise_help=$(RC_SVCNAME=hysteria-server supervise-daemon hysteria-server --help 2>&1 || true)
                if [[ "$supervise_help" == *--capabilities* ]]; then
                    openrc_caps="^cap_net_admin"
                else
                    warn "当前 OpenRC 无法为服务进程设置 CAP_NET_ADMIN，端口跳跃服务将以 root 运行。"
                    openrc_user="root"
                    openrc_group="root"
                fi
            fi
        fi
        {
            cat <<'INIT_EOF'
#!/sbin/openrc-run
supervisor="supervise-daemon"
name="hysteria-server"
description="Hysteria 2 Server Service"
command="/usr/local/bin/hysteria"
command_args="server -c /etc/hysteria/config.yaml"
command_background="yes"
output_log="/var/log/hysteria.log"
error_log="/var/log/hysteria.log"
respawn_delay=2
respawn_max=0

depend() {
    need net
    after firewall
}
INIT_EOF
            printf 'command_user="%s:%s"\n' "$openrc_user" "$openrc_group"
            if [[ -n "$openrc_caps" ]]; then
                printf 'capabilities="%s"\n' "$openrc_caps"
            fi
            cat <<INIT_EOF

start_pre() {
    checkpath -d -m 0750 /etc/hysteria
    if [ ! -f /etc/hysteria/config.yaml ]; then
        eerror "Config file /etc/hysteria/config.yaml not found!"
        return 1
    fi
    touch /var/log/hysteria.log
    chown ${openrc_user}:${openrc_group} /var/log/hysteria.log 2>/dev/null || true
    chmod 640 /var/log/hysteria.log
}
INIT_EOF
        } > /etc/init.d/hysteria-server
        chmod 755 /etc/init.d/hysteria-server
        rc-update add hysteria-server default >/dev/null 2>&1 || true
        success "OpenRC 守护服务已配置并设为开机自启 (崩溃自动重启)。"
    else
        # 容器 / 极简环境轻量服务管理包装器
        cat <<'RUNNER_EOF' > /usr/local/bin/hysteria-service
#!/usr/bin/env bash
pattern='/usr/local/bin/hysteria server -c /etc/hysteria/config[.]yaml'
running() { pgrep -fx "$pattern" >/dev/null 2>&1; }
start_server() {
    if running; then
        echo "hysteria-server 正在运行。"
        return 0
    fi
    nohup /usr/local/bin/hysteria server -c /etc/hysteria/config.yaml </dev/null >/var/log/hysteria.log 2>&1 8>&- 9>&- &
    sleep 1
    if running; then
        echo "hysteria-server 启动成功。"
    else
        echo "hysteria-server 启动失败，请检查配置及日志。" >&2
        tail -n 20 /var/log/hysteria.log >&2
        return 1
    fi
}
stop_server() {
    local attempt
    if running; then
        pkill -fx "$pattern" || return 1
        for attempt in 1 2 3 4 5; do
            running || break
            sleep 1
        done
        if running; then
            echo "hysteria-server 尚未停止。" >&2
            return 1
        fi
    fi
    echo "hysteria-server 已停止。"
}
case "$1" in
    start) start_server ;;
    stop) stop_server ;;
    restart) stop_server && start_server ;;
    status)
        if running; then
            echo "hysteria-server 正在运行。"
        else
            echo "hysteria-server 已停止。"
            exit 1
        fi
        ;;
    *) echo "用法: $0 {start|stop|restart|status}"; exit 1 ;;
esac
RUNNER_EOF
        chmod 755 /usr/local/bin/hysteria-service
        if [[ -f /etc/rc.local ]] && ! grep -q "hysteria-service" /etc/rc.local; then
            sed -i '/^exit 0/i /usr/local/bin/hysteria-service start' /etc/rc.local 2>/dev/null || true
        fi
        success "轻量进程服务管理器已配置 (/usr/local/bin/hysteria-service)。"
    fi

    if [[ "$INIT_SYSTEM" != "systemd" && -d /etc/logrotate.d ]]; then
        cat <<'LOGROTATE_EOF' > /etc/logrotate.d/hysteria
/var/log/hysteria.log {
    daily
    rotate 7
    compress
    missingok
    notifempty
    copytruncate
}
LOGROTATE_EOF
    fi
}

record_firewall_rule() {
    # 仅记录本次成功新增的规则：后端|区域/链|运行时/永久|端口协议。
    (umask 077; printf '%s|%s|%s|%s\n' "$@" >> "${CONFIG_DIR}/.firewall_rule")
    chmod 600 "${CONFIG_DIR}/.firewall_rule"
}

add_ufw_rule() {
    local rule="$1" rules family source
    if ! rules=$(LC_ALL=C ufw status 2>/dev/null); then
        warn "无法读取 UFW 规则，未自动修改 ${rule}。"
        return 0
    fi
    local families=(4)
    if grep -Eq "^[[:space:]]*IPV6=[\"']?yes" /etc/default/ufw 2>/dev/null; then
        families+=(6)
    fi
    for family in "${families[@]}"; do
        if echo "$rules" | awk -v rule="$rule" -v family="$family" '
            {is6=($0 ~ /\(v6\)/); gsub(/ \(v6\)/, "")}
            is6==(family==6) && $1==rule && $2=="ALLOW" &&
                ($3=="Anywhere" || ($3=="IN" && $4=="Anywhere")) {found=1}
            END {exit !found}'; then
            continue
        fi
        source=0.0.0.0/0
        [[ "$family" != 6 ]] || source=::/0
        if ufw allow in proto "${rule#*/}" from "$source" to any port "${rule%/*}" comment buds-hy2 >/dev/null 2>&1; then
            record_firewall_rule ufw "$family" runtime "$rule"
        else
            warn "UFW IPv${family} 放行 ${rule} 失败，请检查服务器或服务商端口规则。"
        fi
    done
}

configure_firewall() {
    info "配置防火墙端口规则: ${UFW_PORT_RULE}..."
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        add_ufw_rule "$UFW_PORT_RULE"
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        local zone rule mode result
        zone=$(firewall-cmd --get-default-zone) || return 1
        rule="${UFW_PORT_RULE//:/-}"
        for mode in runtime permanent; do
            local options=(--zone="$zone")
            [[ "$mode" != permanent ]] || options+=(--permanent)
            if firewall-cmd "${options[@]}" --query-port="$rule" >/dev/null 2>&1; then
                continue
            else
                result=$?
            fi
            if [[ "$result" == 1 ]] && firewall-cmd "${options[@]}" --add-port="$rule" >/dev/null 2>&1; then
                record_firewall_rule firewalld "$zone" "$mode" "$rule"
            else
                warn "firewalld ${mode} 放行 ${rule} 失败，请检查防火墙权限。"
            fi
        done
    elif command -v iptables >/dev/null 2>&1; then
        local port="${UFW_PORT_RULE%/*}" result
        if iptables -C INPUT -p udp --dport "$port" -j ACCEPT >/dev/null 2>&1 ||
           iptables -C INPUT -p udp --dport "$port" -m comment --comment buds-hy2 -j ACCEPT >/dev/null 2>&1; then
            return 0
        else
            result=$?
        fi
        if [[ "$result" == 1 ]] && iptables -I INPUT -p udp --dport "$port" -m comment --comment buds-hy2 -j ACCEPT >/dev/null 2>&1; then
            record_firewall_rule iptables INPUT runtime "$UFW_PORT_RULE"
            if [[ -x /etc/init.d/iptables ]]; then
                /etc/init.d/iptables save >/dev/null 2>&1 || true
                rc-update add iptables default >/dev/null 2>&1 || true
            fi
        else
            warn "当前环境无法自动放行 UDP ${UFW_PORT_RULE}，请在服务器或服务商面板检查。"
        fi
    else
        info "未检测到可管理的防火墙，请确保服务商已放行 UDP ${UFW_PORT_RULE}。"
    fi
}

start_service() {
    info "启动 Hysteria 2 服务..."
    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
        systemctl daemon-reload 2>/dev/null || true
        systemctl enable hysteria-server
        systemctl restart hysteria-server
        sleep 2

        if systemctl is-active --quiet hysteria-server; then
            success "Hysteria 2 服务已正常运行。"
        else
            error "服务未能正常启动，请查看日志："
            journalctl -u hysteria-server -n 20 --no-pager
            exit 1
        fi
    elif [[ "$INIT_SYSTEM" == "openrc" ]]; then
        rc-service hysteria-server restart
        sleep 2
        if rc-service hysteria-server status | grep -q "started"; then
            success "Hysteria 2 服务已正常运行 (OpenRC)。"
        else
            error "服务未能正常启动，请查看日志："
            tail -n 20 /var/log/hysteria.log 2>/dev/null || true
            exit 1
        fi
    elif [[ -x /usr/local/bin/hysteria-service ]]; then
        /usr/local/bin/hysteria-service restart
        sleep 2
        if pgrep -fx "/usr/local/bin/hysteria server (-c|--config) /etc/hysteria/config[.]yaml" >/dev/null 2>&1; then
            success "Hysteria 2 服务已正常运行。"
        else
            error "服务未能正常启动，请查看日志: cat /var/log/hysteria.log"
            exit 1
        fi
    else
        pkill -fx "/usr/local/bin/hysteria server (-c|--config) /etc/hysteria/config[.]yaml" >/dev/null 2>&1 || true
        nohup /usr/local/bin/hysteria server -c "$CONFIG_FILE" </dev/null >/var/log/hysteria.log 2>&1 8>&- 9>&- &
        sleep 2
        if pgrep -fx "/usr/local/bin/hysteria server (-c|--config) /etc/hysteria/config[.]yaml" >/dev/null 2>&1; then
            success "Hysteria 2 服务已正常运行。"
        else
            error "服务未能正常启动，请查看日志: cat /var/log/hysteria.log"
            exit 1
        fi
    fi
}

ensure_hy2_alias() {
    if [[ -L "$HY2_CLI" && $(readlink -- "$HY2_CLI") == "$BUDS_CLI" || "$HY2_CLI" -ef "$BUDS_CLI" ]]; then return 0; fi
    if [[ -e "$HY2_CLI" || -L "$HY2_CLI" ]]; then
        echo "$HY2_CLI 已被占用。可使用 buds hy2。" >&2
        return 1
    fi
    ln -s -- "$BUDS_CLI" "$HY2_CLI"
}

setup_cli() {
    local client_insecure="false" client_pin="" pin_line=""
    if is_cert_self_signed; then
        client_insecure="true"
        client_pin=$(get_cert_pin) || { error "无法计算证书指纹，停止导出。"; return 1; }
        pin_line="  pinSHA256: ${client_pin}"
    fi

    printf '%s\n' "$CLIENT_PORT_STR" > "${CONFIG_DIR}/.public_port"
    chmod 600 "${CONFIG_DIR}/.public_port"
    if [[ "${IS_NAT:-false}" == true || "${IS_CONTAINER:-false}" == true ]]; then
        touch "${CONFIG_DIR}/.nat-mode"
        chmod 600 "${CONFIG_DIR}/.nat-mode"
    fi

    (umask 077; cat <<EOF > "$CLIENT_CONFIG_FILE"
server: ${DOMAIN}:${CLIENT_PORT_STR}
auth: "${AUTH_PASSWORD}"
tls:
  sni: ${DOMAIN}
  insecure: ${client_insecure}
${pin_line}
obfs:
  type: salamander
  salamander:
    password: "${OBFS_PASSWORD}"
socks5:
  listen: 127.0.0.1:1080
# 带宽配置（Brutal 拥塞控制）：填入本地实际上下行速率；如在 TUN 模式遇 QoS 偶发断流，可注释此段以平滑走标准 BBR
bandwidth:
  up: 100 mbps
  down: 300 mbps
EOF
    ) || return 1
    chown root:root "$CLIENT_CONFIG_FILE" 2>/dev/null || true
    chmod 600 "$CLIENT_CONFIG_FILE"

    # 生成极客优雅的全局管理命令 /usr/local/bin/buds
    (
        local installed="$BUDS_CLI" stage
        stage=$(mktemp "${installed}.XXXXXX") || exit 1
        trap 'rm -f -- "$stage"' EXIT
        BUDS_CLI="$stage"
        write_buds_cli && bash -n "$stage" && chmod 755 "$stage" &&
            [[ ! -d "$installed" ]] && mv -f -- "$stage" "$installed"
    ) || return 1
    if ! ensure_hy2_alias; then success "管理命令已安装，请使用 buds hy2。"; return 0; fi
    success "已配置快捷管理命令：'buds hy2' 或 'hy2'。"
}

write_buds_cli() {
    cat <<'BUDS_CLI_EOF' > "$BUDS_CLI"
#!/usr/bin/env bash
set -e

CONFIG_DIR="/etc/hysteria"
CONFIG_FILE="${CONFIG_DIR}/config.yaml"
CLIENT_CONFIG_FILE="${CONFIG_DIR}/client.yaml"
SCRIPT_VERSION="1.9.0"
BUDS_CLI="/usr/local/bin/buds"
HY2_CLI="/usr/local/bin/hy2"
UPDATE_URL="https://raw.githubusercontent.com/Buds-2025/buds-hy2/main/buds"
PROCESS_PATTERN='/usr/local/bin/hysteria server (-c|--config) /etc/hysteria/config[.]yaml'

# 优雅终端色彩 · MiMo Code 极客调色盘
C_RESET="\033[0m"
C_BOLD="\033[1m"
C_DIM="\033[2m"
C_ORANGE="\033[38;5;208m"       # MiMo 标志性暖橙
C_ORANGE_BOLD="\033[1;38;5;208m"
C_AMBER="\033[38;5;215m"        # 柔和琥珀黄
C_SPARK="\033[38;5;222m"        # 星芒香槟金
C_WHITE="\033[38;5;254m"        # 珍珠白文本
C_GRAY_LIGHT="\033[38;5;250m"   # 亮灰文本
C_GRAY_MID="\033[38;5;244m"     # 哑光灰注释
C_GRAY_DARK="\033[38;5;238m"    # 极暗分界
C_GREEN="\033[38;5;114m"        # 薄荷绿 (运行中)
C_RED="\033[38;5;203m"          # 珊瑚红 (已停止)
C_CYAN="\033[38;5;153m"         # 冰青色 (端口/参数)
C_YELLOW="\033[38;5;221m"       # 浅金黄 (链接)
if [[ ! -t 1 || ${TERM:-dumb} == dumb || -n ${NO_COLOR:-} ]]; then
    C_RESET= C_BOLD= C_DIM= C_ORANGE= C_ORANGE_BOLD= C_AMBER= C_SPARK= C_WHITE=
    C_GRAY_LIGHT= C_GRAY_MID= C_GRAY_DARK= C_GREEN= C_RED= C_CYAN= C_YELLOW=
fi
C_BAR="${C_ORANGE_BOLD}▌${C_RESET}"
C_SUBBAR="${C_ORANGE}▎${C_RESET}"

if [[ "$1" == "hy2" ]]; then
    shift
fi

check_root() {
    if [[ $EUID -ne 0 ]]; then
        echo -e "\n  ${C_RED}✖ 请以 root 权限运行此命令 (例如: sudo buds hy2)${C_RESET}\n"
        exit 1
    fi
}

get_domain() {
    local domain=""
    if [[ -f "$CLIENT_CONFIG_FILE" ]]; then
        domain=$(awk -F': *' '/^[[:space:]]*sni:/ {gsub(/^["'\'' ]+|["'\'' \r]+$/, "", $2); print $2; exit}' "$CLIENT_CONFIG_FILE" 2>/dev/null)
    fi
    if [[ -z "$domain" ]]; then
        domain=$(sed -nE 's/^DOMAIN=([A-Za-z0-9.-]+)$/\1/p; s/^sync_node_certificate ([A-Za-z0-9.-]+) .*/\1/p' /etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh 2>/dev/null | head -1)
    fi
    if [[ -z "$domain" && -f "${CONFIG_DIR}/server.crt" ]]; then
        domain=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -noout -subject -nameopt RFC2253 2>/dev/null |
            sed -n 's/^subject=.*CN=\([^,]*\).*$/\1/p' || true)
    fi
    [[ -z "$domain" ]] && domain="your.domain.com"
    echo "$domain"
}

get_password() {
    local pwd=""
    if [[ -f "$CONFIG_FILE" ]]; then
        pwd=$(awk '
          /^[[:space:]]*auth:/ { in_auth=1; in_obfs=0 }
          /^[[:space:]]*obfs:/ { in_auth=0; in_obfs=1 }
          in_auth && /^[[:space:]]*password:/ {
            sub(/^[[:space:]]*password:[[:space:]]*/, "");
            gsub(/^["'\'' ]+|["'\'' \r]+$/, "");
            print;
            exit;
          }
        ' "$CONFIG_FILE" 2>/dev/null)
    fi
    if [[ -z "$pwd" && -f "$CLIENT_CONFIG_FILE" ]]; then
        pwd=$(awk '
          /^[[:space:]]*auth:/ {
            sub(/^[[:space:]]*auth:[[:space:]]*/, "");
            gsub(/^["'\'' ]+|["'\'' \r]+$/, "");
            print;
            exit;
          }
        ' "$CLIENT_CONFIG_FILE" 2>/dev/null)
    fi
    echo "$pwd"
}

get_obfs_pwd() {
    local obfs=""
    if [[ -f "$CONFIG_FILE" ]]; then
        obfs=$(awk '
          /^[[:space:]]*obfs:/ { in_obfs=1; in_auth=0 }
          /^[[:space:]]*auth:/ { in_obfs=0 }
          in_obfs && /^[[:space:]]*password:/ {
            sub(/^[[:space:]]*password:[[:space:]]*/, "");
            gsub(/^["'\'' ]+|["'\'' \r]+$/, "");
            print;
            exit;
          }
        ' "$CONFIG_FILE" 2>/dev/null)
    fi
    if [[ -z "$obfs" && -f "$CLIENT_CONFIG_FILE" ]]; then
        obfs=$(awk '
          /^[[:space:]]*obfs:/ { in_obfs=1 }
          in_obfs && /^[[:space:]]*password:/ {
            sub(/^[[:space:]]*password:[[:space:]]*/, "");
            gsub(/^["'\'' ]+|["'\'' \r]+$/, "");
            print;
            exit;
          }
        ' "$CLIENT_CONFIG_FILE" 2>/dev/null)
    fi
    echo "$obfs"
}

get_listen() {
    local listen=""
    if [[ -f "$CONFIG_FILE" ]]; then
        listen=$(sed -n 's/^[[:space:]]*listen:[[:space:]]*\(.*\)/\1/p' "$CONFIG_FILE" 2>/dev/null | tr -d ' "\047\r' | head -1)
        if [[ "$listen" == :* ]]; then
            listen="${listen#:}"
        elif [[ "$listen" =~ ^\[[^]]+\]:(.*)$ ]]; then
            listen="${BASH_REMATCH[1]}"
        elif [[ "$listen" =~ ^[^:]+:([0-9]+(-[0-9]+)?)$ ]]; then
            listen="${BASH_REMATCH[1]}"
        fi
    fi
    if [[ -z "$listen" && -f "$CLIENT_CONFIG_FILE" ]]; then
        listen=$(sed -n 's/^[[:space:]]*server:[[:space:]]*\(.*\)/\1/p' "$CLIENT_CONFIG_FILE" 2>/dev/null | tr -d ' "\047\r' | head -1)
        if [[ "$listen" =~ ^\[[^]]+\]:(.*)$ ]]; then
            listen="${BASH_REMATCH[1]}"
        else
            listen="${listen##*:}"
        fi
    fi
    echo "$listen"
}

get_listen_host() {
    local raw="" host=""
    if [[ -f "$CONFIG_FILE" ]]; then
        raw=$(sed -n 's/^[[:space:]]*listen:[[:space:]]*\(.*\)/\1/p' "$CONFIG_FILE" 2>/dev/null | tr -d ' "\047\r' | head -1)
        if [[ "$raw" =~ ^(\[[^]]+\]):[0-9]+(-[0-9]+)?$ ]]; then
            host="${BASH_REMATCH[1]}"
        elif [[ "$raw" =~ ^([^:\[]+):[0-9]+(-[0-9]+)?$ ]]; then
            host="${BASH_REMATCH[1]}"
        fi
    fi
    case "$host" in
        ""|"0.0.0.0"|"*"|"[::]"|"::") echo "" ;;
        *) echo "$host" ;;
    esac
}

legacy_client_ports() {
    # 旧导出可能把地址拆成两行，第二行保留了原公网映射。
    awk 'NR==1 && /^server: [^[:space:]:]+$/ {host=substr($0,9)}
         NR==2 {if (host!="" && index($0,host ":")==1) {
             port=substr($0,length(host)+2)
             if (port ~ /^[0-9]+(-[0-9]+)?$/) print port
         }; exit}' "$CLIENT_CONFIG_FILE"
}

get_public_ports() {
    local ports=""
    if [[ -f "$CLIENT_CONFIG_FILE" ]]; then
        ports=$(sed -n 's/^[[:space:]]*server:[[:space:]]*\(.*\)/\1/p' "$CLIENT_CONFIG_FILE" 2>/dev/null | tr -d ' "\047\r' | head -1)
        if [[ "$ports" =~ ^\[[^]]+\]:(.*)$ ]]; then
            ports="${BASH_REMATCH[1]}"
        elif [[ "$ports" == *:* ]]; then
            ports="${ports##*:}"
        else
            ports=$(legacy_client_ports)
        fi
    fi
    if [[ -z "$ports" && -f "${CONFIG_DIR}/.public_port" ]]; then
        ports=$(cat "${CONFIG_DIR}/.public_port")
    fi
    [[ -n "$ports" ]] || ports=$(get_listen)
    echo "$ports"
}

get_masquerade_url() {
    local url=""
    if [[ -f "$CONFIG_FILE" ]]; then
        url=$(awk '
          /^[[:space:]]*masquerade:/ { in_masq=1; next }
          in_masq && /^[^[:space:]#]/ { in_masq=0 }
          in_masq && /^[[:space:]]*url:[[:space:]]*/ {
            sub(/^[[:space:]]*url:[[:space:]]*/, "");
            gsub(/^["\047 ]+|["\047 \r]+$/, "");
            print;
            exit;
          }
        ' "$CONFIG_FILE" 2>/dev/null)
    fi
    [[ -n "$url" ]] || url="https://news.ycombinator.com/"
    echo "$url"
}

urlencode() {
    local s="$1" out="" i c hex
    local LC_ALL=C
    for ((i=0; i<${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            *) printf -v hex '%%%02X' "'$c"; out+="$hex" ;;
        esac
    done
    printf '%s' "$out"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'	'/\\t}"
    printf '%s' "$s"
}

has_systemd() {
    command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

has_openrc() {
    command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1 &&
        command -v openrc-run >/dev/null 2>&1 && [[ -f /run/openrc/softlevel ]]
}

is_cert_self_signed() {
    if [[ -f "${CONFIG_DIR}/server.crt" ]]; then
        local issuer subject
        issuer=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -noout -issuer -nameopt RFC2253 2>/dev/null | sed 's/^issuer=[[:space:]]*//' || true)
        subject=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -noout -subject -nameopt RFC2253 2>/dev/null | sed 's/^subject=[[:space:]]*//' || true)
        if [[ -n "$issuer" && "$issuer" == "$subject" ]]; then
            return 0
        fi
    fi
    return 1
}

get_cert_pin() {
    local pin
    pin=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -noout -fingerprint -sha256 2>/dev/null |
        sed 's/^[^=]*=//' | tr -d ':\r\n' | tr 'A-F' 'a-f') || return 1
    [[ "$pin" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s\n' "$pin"
}

get_spki_pin() (
    set -o pipefail
    [[ -f "${CONFIG_DIR}/server.crt" ]] || return 1
    local spki
    spki=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -pubkey -noout 2>/dev/null |
        openssl pkey -pubin -outform der 2>/dev/null |
        openssl dgst -sha256 -binary 2>/dev/null |
        openssl enc -base64 2>/dev/null | tr -d '\r\n') || return 1
    [[ -n "$spki" ]] || return 1
    printf '%s\n' "$spki"
)

status() {
    echo -e "\n  ${C_BAR}  ${C_WHITE}服务运行状态与 UDP 端口监听 · SERVICE STATUS${C_RESET}\n"
    local is_running=false domain resolved_ip server_ip
    if has_systemd; then
        systemctl status hysteria-server --no-pager || true
        systemctl is-active --quiet hysteria-server 2>/dev/null && is_running=true
    elif has_openrc; then
        rc-service hysteria-server status || true
        rc-service hysteria-server status 2>/dev/null | grep -q "started" && is_running=true
    elif [[ -x /usr/local/bin/hysteria-service ]]; then
        /usr/local/bin/hysteria-service status || true
        pgrep -fx "$PROCESS_PATTERN" >/dev/null 2>&1 && is_running=true
    else
        local pids
        pids=$(pgrep -fx "$PROCESS_PATTERN" 2>/dev/null || true)
        if [[ -n "$pids" ]]; then
            is_running=true
            echo -e "     ${C_GREEN}● 运行中 (Running)${C_RESET} - PID: ${C_CYAN}${pids}${C_RESET}"
            ps aux 2>/dev/null | grep -E "hysteria (server|-c)" | grep -v grep || true
        else
            echo -e "     ${C_RED}● 已停止 (Stopped)${C_RESET}"
        fi
    fi

    domain=$(get_domain)
    echo -e "\n  ${C_SUBBAR}  ${C_ORANGE_BOLD}入口解析与可达性预检 · INGRESS & DNS CHECK${C_RESET}"
    echo -e "     ${C_GRAY_MID}节点域名:${C_RESET} ${C_WHITE}${domain}${C_RESET} (本地监听 UDP ${C_CYAN}$(get_listen)${C_RESET} · 公网 UDP ${C_CYAN}$(get_public_ports)${C_RESET})"
    if [[ -n "$domain" && "$domain" != "your.domain.com" && "$domain" != *.invalid ]]; then
        resolved_ip=$(resolve_domain_ipv4 "$domain" || true)
        if [[ -z "$resolved_ip" ]]; then
            echo -e "     ${C_GRAY_MID}DNS 解析:${C_RESET} ${C_AMBER}暂未查到 IPv4 A 记录（请确认域名解析已生效）${C_RESET}"
        elif is_cloudflare_proxy_ip "$resolved_ip"; then
            echo -e "     ${C_GRAY_MID}DNS 解析:${C_RESET} ${C_RED}${resolved_ip} (检测到 Cloudflare 橙云代理！普通 HTTP 代理不转发任意 HY2 UDP 端口，请改为仅 DNS 灰云)${C_RESET}"
        else
            echo -e "     ${C_GRAY_MID}DNS 解析:${C_RESET} ${C_GREEN}${resolved_ip}${C_RESET} ${C_GRAY_MID}(外部握手可用 buds hy2 verify 实测)${C_RESET}"
        fi
    fi

    echo -e "\n  ${C_SUBBAR}  ${C_ORANGE_BOLD}证书信息与有效期 · CERTIFICATE INFO${C_RESET}"
    if [[ -f "${CONFIG_DIR}/server.crt" ]]; then
        local cert_subject cert_enddate lineage_name
        cert_subject=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -noout -subject 2>/dev/null | sed 's/subject=//' || echo "未知")
        cert_enddate=$(openssl x509 -in "${CONFIG_DIR}/server.crt" -noout -enddate 2>/dev/null | sed 's/notAfter=//' || echo "未知")
        if is_cert_self_signed; then
            echo -e "     ${C_GRAY_MID}证书类型:${C_RESET} ${C_CYAN}自签名 ECC 证书 (SHA-256 指纹固定)${C_RESET}"
        else
            lineage_name=$(get_cert_lineage 2>/dev/null || true)
            echo -e "     ${C_GRAY_MID}证书类型:${C_RESET} ${C_GREEN}CA 签发证书${C_RESET}${lineage_name:+ (续签证书名: ${lineage_name})}"
        fi
        echo -e "     ${C_GRAY_MID}证书主题:${C_RESET} ${cert_subject}"
        echo -e "     ${C_GRAY_MID}有效期限:${C_RESET} ${cert_enddate}"
    else
        echo -e "     ${C_GRAY_MID}未检测到活动证书文件${C_RESET}"
    fi

    echo -e "\n  ${C_SUBBAR}  ${C_ORANGE_BOLD}UDP 端口监听与同机服务共存 · LISTENERS & COEXISTENCE${C_RESET}"
    local udp_found=false
    if command -v ss >/dev/null 2>&1; then
        if ss -ulpn 2>/dev/null | grep -q hysteria; then
            ss -ulpn 2>/dev/null | grep hysteria
            udp_found=true
        fi
    elif command -v netstat >/dev/null 2>&1; then
        if netstat -ulpn 2>/dev/null | grep -q hysteria; then
            netstat -ulpn 2>/dev/null | grep hysteria
            udp_found=true
        fi
    fi
    if [[ "$udp_found" != "true" ]]; then
        echo -e "     ${C_GRAY_MID}暂无活动 UDP 监听 (若刚启动请稍候 1-2 秒刷新)${C_RESET}"
    fi
    inspect_web_coexistence "     " || true
    echo ""
}

log() {
    echo -e "\n  ${C_BAR}  ${C_ORANGE_BOLD}跟踪实时运行日志 · LIVE LOG${C_RESET} ${C_GRAY_MID}(按 Ctrl+C 可退出)...${C_RESET}\n"
    if command -v journalctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        journalctl -u hysteria-server -f -o cat
    elif [[ -f "/var/log/hysteria.log" ]]; then
        tail -f -n 50 /var/log/hysteria.log
    else
        echo -e "  ${C_GRAY_MID}未检测到活动日志 (journalctl 或 /var/log/hysteria.log)${C_RESET}\n"
    fi
}

restart() {
    if has_systemd; then
        if ! systemctl restart hysteria-server; then
            systemctl daemon-reload 2>/dev/null || true
            systemctl reset-failed hysteria-server 2>/dev/null || true
            systemctl restart hysteria-server || return 1
        fi
    elif has_openrc; then
        rc-service hysteria-server restart || return 1
    elif [[ -x /usr/local/bin/hysteria-service ]]; then
        /usr/local/bin/hysteria-service restart || return 1
    else
        stop || return 1
        start || return 1
    fi
    echo -e "\n  ${C_BAR}  ${C_GREEN}✔ Hysteria 2 服务已成功重启。${C_RESET}\n"
}

stop() {
    if has_systemd; then
        systemctl stop hysteria-server || return 1
    elif has_openrc; then
        rc-service hysteria-server stop || return 1
    elif [[ -x /usr/local/bin/hysteria-service ]]; then
        /usr/local/bin/hysteria-service stop || return 1
    else
        if pgrep -fx "$PROCESS_PATTERN" >/dev/null 2>&1; then
            pkill -fx "$PROCESS_PATTERN"
            sleep 1
            if pgrep -fx "$PROCESS_PATTERN" >/dev/null 2>&1; then
                echo "Hysteria 2 尚未停止，请检查进程。" >&2
                return 1
            fi
        fi
    fi
    echo -e "\n  ${C_BAR}  ${C_AMBER}✔ Hysteria 2 服务已停止。${C_RESET}\n"
}

start() {
    if has_systemd; then
        if ! systemctl start hysteria-server; then
            systemctl daemon-reload 2>/dev/null || true
            systemctl reset-failed hysteria-server 2>/dev/null || true
            systemctl start hysteria-server || return 1
        fi
    elif has_openrc; then
        rc-service hysteria-server start || return 1
    elif [[ -x /usr/local/bin/hysteria-service ]]; then
        /usr/local/bin/hysteria-service start || return 1
    else
        if ! pgrep -fx "$PROCESS_PATTERN" >/dev/null 2>&1; then
            nohup /usr/local/bin/hysteria server -c "${CONFIG_FILE}" </dev/null >/var/log/hysteria.log 2>&1 8>&- 9>&- &
            sleep 1
        fi
        if ! pgrep -fx "$PROCESS_PATTERN" >/dev/null 2>&1; then
            echo "Hysteria 2 启动失败，请检查 /var/log/hysteria.log。" >&2
            return 1
        fi
    fi
    echo -e "\n  ${C_BAR}  ${C_GREEN}✔ Hysteria 2 服务已启动。${C_RESET}\n"
}

link() {
    if [[ ! -f "$CONFIG_FILE" && ! -f "$CLIENT_CONFIG_FILE" ]]; then
        echo -e "\n  ${C_RED}✖ 未检测到 Hysteria 2 配置文件。${C_RESET}\n"
        return 1
    fi

    local domain password obfs_pwd listen public_ports base_port label
    domain=$(get_domain)
    password=$(get_password)
    obfs_pwd=$(get_obfs_pwd)
    listen=$(get_listen)
    public_ports=$(get_public_ports)
    base_port=$(echo "$public_ports" | grep -o '^[0-9]\+' || echo "443")
    [[ -n "$base_port" ]] || base_port=443
    label="$domain"
    [[ -z "${NODE_LABEL:-}" ]] || label="$domain-$NODE_LABEL"

    local enc_password enc_obfs_pwd
    enc_password=$(urlencode "$password")
    enc_obfs_pwd=$(urlencode "$obfs_pwd")
    local obfs_param=""
    if [[ -n "$obfs_pwd" ]]; then
        obfs_param="&obfs=salamander&obfs-password=${enc_obfs_pwd}"
    fi

    local pin_param=""
    local cert_badge="${C_GREEN}CA 权威证书 (标准安全校验)${C_RESET}"
    local pin=""
    if is_cert_self_signed; then
        pin=$(get_cert_pin) || { echo "无法计算证书指纹，停止导出。"; return 1; }
        pin_param="&pinSHA256=${pin}"
        cert_badge="${C_CYAN}自签名 ECC 证书 (SHA-256 指纹锁定 · 免 80 端口)${C_RESET}"
    fi

    echo -e "\n  ${C_BAR}  ${C_WHITE}节点连接凭据 · CONNECTION CREDENTIALS${C_RESET}"
    echo -e "     ${C_GRAY_MID}域名 (SNI)  :${C_RESET} ${C_WHITE}${domain}${C_RESET}"
    echo -e "     ${C_GRAY_MID}证书类型    :${C_RESET} ${cert_badge}"
    if is_cert_self_signed && [[ -n "$pin" ]]; then
        echo -e "     ${C_GRAY_MID}证书指纹    :${C_RESET} ${C_YELLOW}${pin}${C_RESET}"
    fi
    echo -e "     ${C_GRAY_MID}监听端口    :${C_RESET} ${C_CYAN}${listen}${C_RESET}"
    echo -e "     ${C_GRAY_MID}公网端口    :${C_RESET} ${C_CYAN}${public_ports}${C_RESET} ${C_GRAY_MID}(连接基准端口: ${base_port})${C_RESET}"
    echo -e "     ${C_GRAY_MID}认证密码    :${C_RESET} ${C_WHITE}${password}${C_RESET}"
    echo -e "     ${C_GRAY_MID}协议混淆    :${C_RESET} ${C_AMBER}salamander${C_RESET}"
    echo -e "     ${C_GRAY_MID}混淆密钥    :${C_RESET} ${C_WHITE}${obfs_pwd}${C_RESET}"
    local masq_url; masq_url=$(get_masquerade_url)
    echo -e "     ${C_GRAY_MID}伪装反代    :${C_RESET} ${C_GRAY_LIGHT}${masq_url}${C_RESET}\n"

    if [[ -n "$pin" || "$public_ports" == *-* ]]; then
        local native_tls="$pin_param"
        [[ -z "$pin" ]] || native_tls+="&insecure=1"
        printf '  Hysteria 2 原生链接（用作客户端的 server，自签名请用 2.6.4 或更新版本）\n'
        printf '     hysteria2://%s@%s:%s/?sni=%s%s%s#%s-Hy2\n\n' \
            "$enc_password" "$domain" "$public_ports" "$domain" "$native_tls" "$obfs_param" "$label"
    fi

    if [[ "$public_ports" == *-* ]]; then
        local link_hop="hysteria2://${enc_password}@${domain}:${base_port}?sni=${domain}${pin_param}${obfs_param}&mport=${public_ports}#${label}-Hy2"
        local link_single="hysteria2://${enc_password}@${domain}:${base_port}?sni=${domain}${pin_param}${obfs_param}#${label}-Hy2-Single"

        echo -e "  ${C_SUBBAR}  ${C_ORANGE_BOLD}第三方导入链接（需确认客户端支持 mport）${C_RESET}"
        echo -e "     ${C_YELLOW}${link_hop}${C_RESET}\n"

        echo -e "  ${C_SUBBAR}  ${C_ORANGE_BOLD}格式 2 · 基准单端口链接${C_RESET} ${C_GRAY_MID}(固定单端口 · 固定端口备用)${C_RESET}"
        echo -e "     ${C_YELLOW}${link_single}${C_RESET}\n"
    else
        local link_main="hysteria2://${enc_password}@${domain}:${base_port}?sni=${domain}${pin_param}${obfs_param}#${label}-Hy2"

        echo -e "  ${C_SUBBAR}  ${C_ORANGE_BOLD}节点连接链接${C_RESET}"
        echo -e "     ${C_YELLOW}${link_main}${C_RESET}\n"
    fi

    if [[ -n "$pin" ]]; then
        echo "     自签名节点仅用于能强制验证指纹的客户端。可用 buds hy2 client 获取对应配置。"
    fi
}

client() {
    if [[ ! -f "$CONFIG_FILE" && ! -f "$CLIENT_CONFIG_FILE" ]]; then
        echo -e "\n  ${C_RED}✖ 未检测到服务端配置文件 $CONFIG_FILE。${C_RESET}\n"
        return 1
    fi

    local client_insecure="false" client_pin="" pin_line=""
    if is_cert_self_signed; then
        client_insecure="true"
        client_pin=$(get_cert_pin) || { echo "无法计算证书指纹，停止导出。"; return 1; }
        pin_line="  pinSHA256: ${client_pin}"
    fi

    local domain password obfs_pwd public_ports base_port
    domain=$(get_domain)
    password=$(get_password)
    obfs_pwd=$(get_obfs_pwd)
    public_ports=$(get_public_ports)
    base_port=$(echo "$public_ports" | grep -o '^[0-9]\+' || echo "443")
    [[ -n "$base_port" ]] || base_port=443

    if [[ ! -f "$CLIENT_CONFIG_FILE" ]]; then
        (umask 077; cat <<CLIENT_YAML_EOF > "$CLIENT_CONFIG_FILE"
server: ${domain}:${public_ports}
auth: "${password}"
tls:
  sni: ${domain}
  insecure: ${client_insecure}
${pin_line}
obfs:
  type: salamander
  salamander:
    password: "${obfs_pwd}"
socks5:
  listen: 127.0.0.1:1080
# 带宽配置（Brutal 拥塞控制）：填入本地实际上下行速率；如在 TUN 模式遇 QoS 偶发断流，可注释此段以平滑走标准 BBR
bandwidth:
  up: 100 mbps
  down: 300 mbps
CLIENT_YAML_EOF
        ) || return 1
        chown root:root "$CLIENT_CONFIG_FILE" 2>/dev/null || true
        chmod 600 "$CLIENT_CONFIG_FILE"
    else
        local updated legacy_port
        legacy_port=$(legacy_client_ports)
        if [[ -n "$legacy_port" && ( -z "$password" || -z "$obfs_pwd" ) ]]; then
            echo "旧客户端配置缺少凭据，无法从服务端配置恢复，请检查 $CONFIG_FILE。" >&2
            return 1
        fi
        updated=$(mktemp "${CLIENT_CONFIG_FILE}.XXXXXX") || return 1
        if ! BUDS_EXPORT_AUTH="$(json_escape "$password")" BUDS_EXPORT_OBFS="$(json_escape "$obfs_pwd")" \
            awk -v insecure="$client_insecure" -v pin="$client_pin" -v domain="$domain" -v legacy="$legacy_port" '
            function security() {
                print "  insecure: " insecure
                if (pin!="") print "  pinSHA256: " pin
            }
            legacy && NR==1 {print $0 ":" legacy; next}
            legacy && (NR==2 || $0==domain) {next}
            legacy && /^auth:[[:space:]]*("")?[[:space:]]*$/ {print "auth: \"" ENVIRON["BUDS_EXPORT_AUTH"] "\""; next}
            legacy && /^[^[:space:]#]/ {in_obfs=($0 ~ /^obfs:/)}
            in_obfs && /^[[:space:]]+password:[[:space:]]*("")?[[:space:]]*$/ {
                sub(/password:.*/, ""); print $0 "password: \"" ENVIRON["BUDS_EXPORT_OBFS"] "\""; next
            }
            /^[^[:space:]#]/ && !/^(server|auth|tls|obfs|bandwidth):/ {custom=1}
            /^tls:[[:space:]]*$/ {found=1; in_tls=1; print; security(); next}
            /^[^[:space:]#]/ {in_tls=0}
            in_tls && /^[[:space:]]*(insecure|pinSHA256):/ {next}
            {print}
            END {
                if (!found) {print "tls:"; print "  sni: " domain; security()}
                if (!custom) {print "socks5:"; print "  listen: 127.0.0.1:1080"}
            }
        ' "$CLIENT_CONFIG_FILE" > "$updated"; then
            rm -f "$updated"
            return 1
        fi
        mv -f "$updated" "$CLIENT_CONFIG_FILE" || { rm -f "$updated"; return 1; }
    fi
    chown root:root "$CLIENT_CONFIG_FILE" 2>/dev/null || true
    chmod 600 "$CLIENT_CONFIG_FILE"

    echo -e "\n  ${C_BAR}  ${C_WHITE}配置 1 · Hysteria 2 原生客户端配置 (${CLIENT_CONFIG_FILE})${C_RESET}\n"
    cat "$CLIENT_CONFIG_FILE"
    echo ""

    echo -e "  ${C_BAR}  ${C_WHITE}配置 2 · sing-box 1.14+ 原生 Outbound JSON 片段${C_RESET} ${C_GRAY_MID}(适配 v2rayN 自定义配置 / sing-box)${C_RESET}\n"
    local spki_pin=""
    if [[ -n "$client_pin" ]]; then
        spki_pin=$(get_spki_pin 2>/dev/null || true)
    fi

    local j_domain j_password j_obfs
    j_domain=$(json_escape "$domain")
    j_password=$(json_escape "$password")
    j_obfs=$(json_escape "$obfs_pwd")
    if [[ -n "$client_pin" && -z "$spki_pin" ]]; then
        echo "  无法计算公钥指纹，已跳过 sing-box 配置。"
    else
        printf '{\n  "type": "hysteria2",\n  "tag": "hy2-out",\n  "server": "%s",\n' "$j_domain"
        if [[ "$public_ports" == *-* ]]; then
            printf '  "server_ports": ["%s"],\n  "hop_interval": "30s",\n' "${public_ports//-/:}"
        else
            printf '  "server_port": %s,\n' "$base_port"
        fi
        printf '  "password": "%s",\n' "$j_password"
        if [[ -n "$obfs_pwd" ]]; then
            printf '  "obfs": {"type": "salamander", "password": "%s"},\n' "$j_obfs"
        fi
        printf '  "tls": {\n    "enabled": true,\n    "server_name": "%s",\n    "insecure": false' "$j_domain"
        if [[ -n "$spki_pin" ]]; then
            printf ',\n    "certificate_public_key_sha256": ["%s"]' "$spki_pin"
        fi
        printf '\n  }\n}\n\n'
    fi

    echo -e "  ${C_BAR}  ${C_WHITE}配置 3 · Mihomo 节点配置片段${C_RESET}\n"
    echo -e "  ${C_YELLOW}- name: \"Hy2-${domain}${NODE_LABEL:+-$NODE_LABEL}\""
    echo -e "    type: hysteria2"
    echo -e "    server: ${domain}"
    echo -e "    port: ${base_port}"
    if [[ "$public_ports" == *-* ]]; then
        echo -e "    ports: ${public_ports}"
    fi
    printf '    password: "%s"\n' "$j_password"
    echo -e "    sni: ${domain}"
    echo -e "    skip-cert-verify: false"
    if is_cert_self_signed && [[ -n "$client_pin" ]]; then
        echo -e "    fingerprint: \"${client_pin}\""
    fi
    if [[ -n "$obfs_pwd" ]]; then
        echo -e "    obfs: salamander"
        printf '    obfs-password: "%s"\n' "$j_obfs"
    fi
    echo -e "${C_RESET}"
}

sync_node_certificate() (
    set -euo pipefail
    umask 077
    local domain=$1 dest=$2 cert_name=${3:-$1} lineage work cert_pub key_pub
    local -a ca_opts=()
    [[ "$cert_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && "$cert_name" != *..* ]] ||
        { echo "无效的 Certbot 证书名称：$cert_name" >&2; return 1; }
    lineage="/etc/letsencrypt/live/$cert_name"
    [[ -z "${RENEWED_LINEAGE:-}" || "${RENEWED_LINEAGE%/}" == "$lineage" ]] || return 0
    [[ -s "$lineage/fullchain.pem" && -s "$lineage/privkey.pem" ]] ||
        { echo "找不到 $lineage 对应的证书和私钥，请核对 Certbot 的证书名称。" >&2; return 1; }
    [[ -d "$dest" && ! -L "$dest" && ! -L "$dest/server.key" && ! -L "$dest/server.crt" ]] || return 1
    if cmp -s "$lineage/fullchain.pem" "$dest/server.crt" && cmp -s "$lineage/privkey.pem" "$dest/server.key"; then return 0; fi
    work=$(mktemp -d "$dest/.cert-sync.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    cp -L -- "$lineage/fullchain.pem" "$work/cert" && cp -L -- "$lineage/privkey.pem" "$work/key" || return 1
    [[ -n "${BUDS_SSL_CA_FILE:-}" && -f "${BUDS_SSL_CA_FILE}" ]] && ca_opts=(-CAfile "$BUDS_SSL_CA_FILE")
    cert_pub=$(openssl x509 -in "$work/cert" -noout -pubkey) &&
        key_pub=$(openssl pkey -in "$work/key" -passin pass: -pubout) &&
        [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]] &&
        openssl x509 -in "$work/cert" -noout -checkend 0 >/dev/null 2>&1 &&
        openssl verify ${ca_opts[@]+"${ca_opts[@]}"} -purpose sslserver -verify_hostname "$domain" -untrusted "$work/cert" "$work/cert" >/dev/null 2>&1 ||
        { echo "新证书无效、非受信任权威 CA 签发、已过期或与私钥不匹配。" >&2; return 1; }
    if id hysteria >/dev/null 2>&1; then chown root:hysteria "$work/cert" "$work/key" || return 1; fi
    chmod 640 "$work/cert" "$work/key" || return 1
    if [[ -f "$dest/server.key" ]]; then cp -p -- "$dest/server.key" "$work/previous" || return 1; fi
    mv -f -- "$work/key" "$dest/server.key" || return 1
    if ! mv -f -- "$work/cert" "$dest/server.crt"; then
        if [[ -f "$work/previous" ]]; then mv -f -- "$work/previous" "$dest/server.key" || { trap - EXIT; echo "原私钥保存在 $work/previous，请恢复后重试。" >&2; return 1; }
        else rm -f -- "$dest/server.key"; fi
        return 1
    fi
)

render_cert_hook() {
    printf '#!/usr/bin/env bash\n# buds-hy2 certificate deploy hook\n'
    declare -f sync_node_certificate
    if [[ -n "${2:-}" && "$2" != "$1" ]]; then
        printf 'sync_node_certificate %q %q %q\n' "$1" "$CONFIG_DIR" "$2"
    else
        printf 'sync_node_certificate %q %q\n' "$1" "$CONFIG_DIR"
    fi
}

cert_hook_kind() {
    local hook=$1 domain name body fn_hash
    [[ -f "$hook" && ! -L "$hook" ]] || return 1
    domain=$(sed -nE 's/^sync_node_certificate ([A-Za-z0-9.-]+) .*/\1/p' "$hook")
    if [[ "$domain" =~ ^[a-zA-Z0-9.-]+$ ]]; then
        name=$(awk 'END {if (NF >= 4) print $4}' "$hook" | tr -d "'\"" || true)
        if [[ -n "$name" && "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] && cmp -s "$hook" <(render_cert_hook "$domain" "$name"); then
            echo current; return 0
        fi
        if cmp -s "$hook" <(render_cert_hook "$domain"); then
            echo current; return 0
        fi
        fn_hash=$(sed '1,2d;$d' "$hook" | openssl dgst -sha256 2>/dev/null | awk '{print tolower($NF)}') || fn_hash=""
        if [[ "$fn_hash" == de1dad0895c9b6542b7919a9e6cb5a47f05a884b9453bad2364a8f8b244039f4 ||
              "$fn_hash" == d08bcfbe544fc9575fb9c133f79fab59192bfde0f5dc73e4d2db915dfad0c756 ]] &&
            cmp -s <(head -n 2 "$hook") <(printf '#!/usr/bin/env bash\n# buds-hy2 certificate deploy hook\n') &&
            { cmp -s <(tail -n 1 "$hook") <(printf 'sync_node_certificate %q %q\n' "$domain" "$CONFIG_DIR") ||
              { [[ -n "$name" && "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] &&
                cmp -s <(tail -n 1 "$hook") <(printf 'sync_node_certificate %q %q %q\n' "$domain" "$CONFIG_DIR" "$name"); }; }; then
            echo legacy; return 0
        fi
    fi
    body=$(tail -n +6 "$hook" | openssl dgst -sha256) || return 1
    domain=$(sed -n '3s/^DOMAIN=//p' "$hook")
    if [[ "${body##* }" != 0f192c00ba10902391387e2ca43bb2ac8cdc316a513b688d10019918566954d5 || ! "$domain" =~ ^[a-zA-Z0-9.-]+$ ]] ||
            ! cmp -s <(head -n 5 "$hook") <(printf '#!/usr/bin/env bash\nset -e\nDOMAIN=%q\nCONFIG_DIR=%q\nCONFIG_FILE=%q\n' "$domain" "$CONFIG_DIR" "$CONFIG_FILE"); then
        return 1
    fi
    echo legacy
}

get_cert_lineage() {
    local fallback=${1:-} hook=/etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh name=""
    if [[ -f "$hook" && ! -L "$hook" ]]; then
        name=$(awk 'END {if ($1 == "sync_node_certificate") print (NF >= 4 ? $4 : $2)}' "$hook" | tr -d "'\"" || true)
        [[ -n "$name" ]] || name=$(sed -n '3s/^DOMAIN=//p' "$hook" | tr -d "'\"" || true)
    fi
    [[ -n "$name" ]] || name=${fallback:-$(get_domain)}
    [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && "$name" != *..* ]] || return 1
    printf '%s\n' "$name"
}

write_cert_hook() (
    local target=$1 domain=$2 cert_name=${3:-$2} force=${4:-} stage
    [[ ! -L "$target" && ! -d "$target" ]] || return 1
    if [[ -e "$target" && "$force" != force ]] && ! cert_hook_kind "$target" >/dev/null; then
        echo "已保留已有续签钩子 $target，请核对其用途。" >&2; return 1
    fi
    stage=$(mktemp "${target}.XXXXXX") || return 1
    trap 'rm -f -- "$stage"' EXIT
    render_cert_hook "$domain" "$cert_name" > "$stage" && bash -n "$stage" && chmod 755 "$stage" && mv -f -- "$stage" "$target"
)

is_cloudflare_proxy_ip() {
    local ip=${1:-} a b c d num cidr bits base o1 o2 o3 o4 net mask
    if [[ "$ip" =~ ^(2606:4700:(0*:|[0-35-9a-f]|4[0-689a-f])|2400:cb00:|2803:f800:|2405:b500:|2405:8100:|2a06:98c0:|2c0f:f248:) ]]; then
        return 0
    fi
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
    c=$((10#${BASH_REMATCH[3]})); d=$((10#${BASH_REMATCH[4]}))
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
    num=$(( (a << 24) | (b << 16) | (c << 8) | d ))
    for cidr in 173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 \
        141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 \
        197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 \
        104.24.0.0/14 172.64.0.0/13 131.0.72.0/22; do
        bits=${cidr#*/}; base=${cidr%/*}
        IFS=. read -r o1 o2 o3 o4 <<< "$base"
        net=$(( (o1 << 24) | (o2 << 16) | (o3 << 8) | o4 ))
        mask=$(( -1 << (32 - bits) ))
        if (( ((num ^ net) & mask) == 0 )); then return 0; fi
    done
    return 1
}

resolve_domain_ipv4() {
    local target=$1 answer="" resolved=""
    [[ -n "$target" ]] || return 1
    if command -v getent >/dev/null 2>&1; then
        answer=$(getent ahostsv4 "$target" 2>/dev/null || true)
        resolved=$(printf '%s\n' "$answer" | awk 'NR==1 {print $1}')
    fi
    if [[ -z "$resolved" ]] && command -v dig >/dev/null 2>&1; then
        answer=$(dig +time=2 +tries=1 +short A "$target" 2>/dev/null || true)
        resolved=$(printf '%s\n' "$answer" | awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print; exit}')
    fi
    if [[ -z "$resolved" ]] && command -v host >/dev/null 2>&1; then
        answer=$(host -W 2 -t A "$target" 2>/dev/null || true)
        resolved=$(printf '%s\n' "$answer" | awk '/has address/ {print $4; exit}')
    fi
    if [[ -z "$resolved" ]] && command -v nslookup >/dev/null 2>&1; then
        answer=$(nslookup "$target" 2>/dev/null || true)
        resolved=$(printf '%s\n' "$answer" | awk '
            /^Name:[[:space:]]/ {found=1}
            found && /^Address([[:space:]][0-9]+)?:[[:space:]]/ {
                sub(/^Address([[:space:]][0-9]+)?:[[:space:]]*/, "")
                if ($1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $1; exit}
            }')
    fi
    [[ -n "$resolved" ]] || return 1
    printf '%s\n' "$resolved"
}

inspect_web_coexistence() {
    local indent=${1:-"  "} raw="" summary
    if command -v ss >/dev/null 2>&1; then
        raw=$(ss -H -lnutp 2>/dev/null || true)
    elif command -v netstat >/dev/null 2>&1; then
        raw=$(netstat -lnutp 2>/dev/null || true)
    fi
    [[ -n "$raw" ]] || return 0
    summary=$(awk -v indent="$indent" '
        {
            proto = tolower($1)
            if (proto ~ /^(tcp|udp)[46]?$/) {
                base_proto = substr(proto, 1, 3)
                loc = ($1 ~ /^(tcp|udp)[46]?$/ && $2 ~ /^(LISTEN|UNCONN|[0-9]+)$/) ? ($2 ~ /^[0-9]+$/ ? $4 : $5) : $4
            } else if ($1 ~ /^(LISTEN|UNCONN)$/) {
                base_proto = "udp"
                loc = $4
            } else {
                next
            }
            n = split(loc, parts, ":")
            port = parts[n]
            if (port != "80" && port != "443") next
            fam = (loc ~ /^\[/ || proto ~ /6$/) ? "IPv6" : "IPv4"
            owner = "未知进程"
            if (match($0, /\("[^"]+"/)) {
                owner = substr($0, RSTART + 2, RLENGTH - 3)
            } else if (match($0, /[0-9]+\/[A-Za-z0-9_.-]+/)) {
                owner = substr($0, RSTART, RLENGTH)
                sub(/^[0-9]+\//, "", owner)
            }
            key = toupper(base_proto) " " port " (" fam ", " owner ")"
            if (!seen[key]++) items[++count] = key
            if (base_proto == "tcp") has_web = 1
            if (base_proto == "udp" && port == "443" && owner != "hysteria") udp443_owner = owner
        }
        END {
            if (count > 0) {
                printf "%s同机 80/443 监听：", indent
                for (i = 1; i <= count; i++) printf "%s%s", (i > 1 ? "；" : ""), items[i]
                printf "\n"
            }
            if (has_web) {
                printf "%s共存保护：现有 TCP 网站与证书保持原状，TCP 80/443 与同号 UDP 互不冲突。\n", indent
            }
            if (udp443_owner != "") {
                printf "%s⚠ 冲突提示：UDP 443 已被 %s 占用（如 HTTP/3 QUIC），HY2 请选用其他空闲 UDP 端口。\n", indent, udp443_owner
            }
        }
    ' <<< "$raw")
    [[ -z "$summary" ]] || printf '%s\n' "$summary"
}

discover_matching_lineages() {
    local domain=$1 live_root="/etc/letsencrypt/live" dir name cert key cert_pub key_pub enddate sans
    local -a ca_opts=()
    [[ -d "$live_root" && ! -L "$live_root" ]] || return 0
    [[ -n "${BUDS_SSL_CA_FILE:-}" && -f "${BUDS_SSL_CA_FILE}" ]] && ca_opts=(-CAfile "$BUDS_SSL_CA_FILE")
    for dir in "$live_root"/*; do
        [[ -d "$dir" && ! -L "$dir" ]] || continue
        name=$(basename "$dir")
        [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && "$name" != README && "$name" != *..* ]] || continue
        cert="$dir/fullchain.pem"
        key="$dir/privkey.pem"
        [[ -s "$cert" && -s "$key" ]] || continue
        cert_pub=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null) || continue
        key_pub=$(openssl pkey -in "$key" -passin pass: -pubout 2>/dev/null) || continue
        [[ -n "$cert_pub" && "$cert_pub" == "$key_pub" ]] || continue
        openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 || continue
        openssl verify ${ca_opts[@]+"${ca_opts[@]}"} -purpose sslserver -verify_hostname "$domain" -untrusted "$cert" "$cert" >/dev/null 2>&1 || continue
        enddate=$(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || echo "未知")
        sans=$(openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null |
            tr ',' '\n' | sed -n 's/^[[:space:]]*DNS://p' | paste -sd ',' - || true)
        [[ -n "$sans" ]] || sans="$domain"
        printf '%s|%s|%s\n' "$name" "$enddate" "$sans"
    done
}

resolve_newest_matching_lineage() {
    local domain=$1 prefer_cert_file=${2:-} name best_name="" best_rank=-1 best_mtime=-1
    local cert mtime rank target_pub="" cert_pub=""
    if [[ -n "$prefer_cert_file" && -s "$prefer_cert_file" ]]; then
        target_pub=$(openssl x509 -in "$prefer_cert_file" -noout -pubkey 2>/dev/null || true)
    fi
    while IFS='|' read -r name _; do
        [[ -n "$name" ]] || continue
        cert="/etc/letsencrypt/live/$name/fullchain.pem"
        mtime=$(stat -Lc '%Y' -- "$cert" 2>/dev/null || echo 0)
        [[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
        rank=1
        if [[ "$name" == "$domain" || "$name" =~ ^"${domain}"-[0-9]+$ ]]; then
            rank=2
        fi
        if [[ -n "$target_pub" ]]; then
            cert_pub=$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null || true)
            if [[ -n "$cert_pub" && "$cert_pub" == "$target_pub" ]]; then
                rank=3
            fi
        fi
        if (( rank > best_rank || (rank == best_rank && mtime >= best_mtime) )); then
            best_rank=$rank
            best_mtime=$mtime
            best_name=$name
        fi
    done < <(discover_matching_lineages "$domain")
    [[ -n "$best_name" ]] || return 1
    printf '%s\n' "$best_name"
}

find_nginx_webroot() {
    local target_domain=${1:-${DOMAIN:-}} root_dir="" file
    local -a confs=()
    for file in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf /etc/nginx/http.d/*.conf /etc/nginx/nginx.conf; do
        [[ -f "$file" ]] && confs+=("$file")
    done
    if (( ${#confs[@]} > 0 )); then
        root_dir=$(awk -v dom="$(printf '%s' "$target_domain" | tr 'A-Z' 'a-z')" '
            function unquote(val) {
                gsub(/^[[:space:]"'\'']+|[[:space:]"'\'']+$/, "", val)
                return val
            }
            function finalize_server(    chosen) {
                if (!in_srv) return
                chosen = (acme_root != "" ? acme_root : srv_root)
                if (chosen != "") {
                    if (first_srv_root == "") first_srv_root = chosen
                    if (is_default && default_srv_root == "") default_srv_root = chosen
                    if (dom != "") {
                        if (matched == 2 && exact_root == "") exact_root = chosen
                        else if (matched == 1 && wild_root == "") wild_root = chosen
                    }
                }
                in_srv = 0; srv_depth = 0; in_acme_loc = 0; acme_depth = 0
                matched = 0; is_default = 0; srv_root = ""; acme_root = ""
            }
            FNR == 1 {
                finalize_server()
                depth = 0; stmt = ""
            }
            {
                line = $0; sub(/#.*/, "", line)
                gsub(/[{};]/, " & ", line)
                ntok = split(line, toks, /[[:space:]]+/)
                for (t = 1; t <= ntok; t++) {
                    tok = toks[t]
                    if (tok == "") continue
                    if (tok == "{") {
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", stmt)
                        if (!in_srv && stmt == "server") {
                            in_srv = 1; srv_depth = depth + 1
                            matched = 0; is_default = 0; srv_root = ""; acme_root = ""
                        } else if (in_srv && depth == srv_depth && stmt ~ /^location([[:space:]]|$)/) {
                            loc = stmt
                            sub(/^location[[:space:]]+(([=~*]+|\^~)[[:space:]]+)?/, "", loc)
                            loc = unquote(loc)
                            if (loc ~ /^\/\.well-known(\/acme-challenge)?\/?$/) {
                                in_acme_loc = 1; acme_depth = depth + 1
                            }
                        }
                        depth++
                        stmt = ""
                    } else if (tok == "}") {
                        if (in_acme_loc && depth == acme_depth) { in_acme_loc = 0; acme_depth = 0 }
                        if (in_srv && depth == srv_depth) { finalize_server() }
                        if (depth > 0) depth--
                        stmt = ""
                    } else if (tok == ";") {
                        gsub(/^[[:space:]]+|[[:space:]]+$/, "", stmt)
                        if (in_srv && depth == srv_depth) {
                            if (stmt ~ /^listen[[:space:]]+/ && stmt ~ /(^|[[:space:]])default_server([[:space:]]|$)/) {
                                is_default = 1
                            } else if (dom != "" && stmt ~ /^server_name[[:space:]]+/) {
                                tmp = stmt; sub(/^server_name[[:space:]]+/, "", tmp)
                                n = split(tolower(tmp), names, /[[:space:]]+/)
                                for (i = 1; i <= n; i++) {
                                    pat = unquote(names[i])
                                    if (pat == dom) matched = 2
                                    else if (matched < 1 && substr(pat, 1, 2) == "*." && length(dom) > length(pat) - 1 &&
                                             substr(dom, length(dom) - length(pat) + 2) == substr(pat, 2)) matched = 1
                                    else if (matched < 1 && substr(pat, 1, 1) == "." && length(dom) > length(pat) &&
                                             substr(dom, length(dom) - length(pat) + 1) == pat) matched = 1
                                }
                            } else if (stmt ~ /^root[[:space:]]+/) {
                                tmp = stmt; sub(/^root[[:space:]]+/, "", tmp)
                                tmp = unquote(tmp)
                                if (tmp != "") srv_root = tmp
                            }
                        } else if (in_srv && in_acme_loc && depth == acme_depth && stmt ~ /^root[[:space:]]+/) {
                            tmp = stmt; sub(/^root[[:space:]]+/, "", tmp)
                            tmp = unquote(tmp)
                            if (tmp != "") acme_root = tmp
                        }
                        stmt = ""
                    } else {
                        stmt = (stmt == "" ? tok : stmt " " tok)
                    }
                }
            }
            END {
                finalize_server()
                if (exact_root != "") print exact_root
                else if (wild_root != "") print wild_root
                else if (default_srv_root != "") print default_srv_root
                else if (dom == "" && first_srv_root != "") print first_srv_root
            }
        ' "${confs[@]}" 2>/dev/null | head -1)
        if [[ -n "$root_dir" && -d "$root_dir" ]]; then
            echo "$root_dir"
            return 0
        fi
        if [[ -n "$target_domain" ]]; then
            echo ""
            return 0
        fi
    fi
    local candidate
    for candidate in "/var/lib/nginx/html" "/usr/share/nginx/html" "/var/www/localhost/htdocs" "/var/www/html" "/var/www"; do
        if [[ -d "$candidate" ]]; then
            echo "$candidate"
            return 0
        fi
    done
    echo ""
}

verify_webroot_challenge() (
    local domain=$1 webroot=$2 challenge_dir probe_name probe_val body code target reached=false
    [[ -n "$domain" && -d "$webroot" && ! -L "$webroot" ]] || return 1
    challenge_dir="$webroot/.well-known/acme-challenge"
    local created_wellknown=false created_challenge=false
    [[ -d "$webroot/.well-known" ]] || created_wellknown=true
    [[ -d "$challenge_dir" ]] || created_challenge=true
    mkdir -p -m 0755 -- "$challenge_dir" 2>/dev/null || return 1
    probe_name=".buds-check-$(openssl rand -hex 6 2>/dev/null || echo $$)"
    probe_val="buds-acme-$(openssl rand -hex 8 2>/dev/null || echo ok)"
    trap '
        rm -f -- "$challenge_dir/$probe_name" 2>/dev/null || true
        if [[ "$created_challenge" == true ]]; then rmdir -- "$challenge_dir" 2>/dev/null || true; fi
        if [[ "$created_wellknown" == true ]]; then rmdir -- "$webroot/.well-known" 2>/dev/null || true; fi
    ' EXIT
    printf '%s' "$probe_val" > "$challenge_dir/$probe_name" && chmod 0644 "$challenge_dir/$probe_name" || return 1
    local -a targets=("127.0.0.1" "[::1]")
    if command -v ss >/dev/null 2>&1; then
        local bind_ip
        while IFS= read -r bind_ip; do
            [[ -n "$bind_ip" ]] && targets+=("$bind_ip")
        done < <(ss -H -lnt 2>/dev/null | awk '$4 ~ /:[8][0]$/ {sub(/:80$/, "", $4); if ($4 != "0.0.0.0" && $4 != "*" && $4 != "[::]" && $4 != "127.0.0.1" && $4 != "[::1]") print $4}')
    fi
    for target in "${targets[@]}"; do
        if body=$(curl -q --noproxy '*' -sS --connect-timeout 2 --max-time 4 \
                -H "Host: $domain" -w $'\n%{http_code}' "http://${target}/.well-known/acme-challenge/$probe_name" 2>/dev/null); then
            reached=true
            code=${body##*$'\n'}
            body=${body%$'\n'*}
            if [[ "$code" == "200" && "$body" == "$probe_val" ]]; then
                return 0
            fi
        fi
    done
    # 若本机已有 HTTP 监听响应但返回内容/状态码不匹配，明确判定失败以阻止污染无关站点目录；
    # 仅在完全无本地 TCP 80 可连（如离线单测桩）时放行交由 Certbot 自行校验。
    [[ "$reached" == false ]]
)

ensure_certbot_dns_cloudflare() {
    if certbot plugins 2>/dev/null | grep -qi 'dns-cloudflare'; then return 0; fi
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3-certbot-dns-cloudflare >/dev/null 2>&1 || true
    elif command -v apk >/dev/null 2>&1; then
        apk add --no-cache certbot-dns-cloudflare >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        "$(command -v dnf || command -v yum)" install -y -q python3-certbot-dns-cloudflare >/dev/null 2>&1 || true
    elif command -v pacman >/dev/null 2>&1; then
        pacman -S --needed --noconfirm certbot-dns-cloudflare >/dev/null 2>&1 || true
    fi
    certbot plugins 2>/dev/null | grep -qi 'dns-cloudflare'
}

issue_cloudflare_dns01_cert() (
    set -eo pipefail
    umask 077
    local domain=$1 cf_token="" secret_dir="/etc/letsencrypt/.secrets" cred_file stage_cred="" bak_cred="" had_cred=false out rc=0
    [[ "$domain" =~ ^[a-zA-Z0-9.-]+$ && "$domain" != *..* ]] || { echo "无效域名：$domain" >&2; return 1; }
    if ! ensure_certbot_dns_cloudflare; then
        echo "当前系统缺少 certbot-dns-cloudflare 插件。请安装 python3-certbot-dns-cloudflare 后重试，或选用其他证书方式。" >&2
        return 1
    fi
    echo "Cloudflare DNS-01 验证无需占用本机 80/443 端口，适合同机已有网站或反代环境。"
    echo "请在 Cloudflare「个人资料 -> API 令牌」创建仅包含目标域名区域「区域 -> DNS -> 编辑 (Zone:DNS:Edit)」权限的令牌。"
    if [[ -t 0 ]]; then
        read -rsp "粘贴 Cloudflare API 令牌（输入隐藏，回车取消）：" cf_token || return 1
        echo ""
    else
        read -r cf_token || true
    fi
    cf_token=$(printf '%s' "$cf_token" | tr -d '[:space:]')
    [[ -n "$cf_token" ]] || { echo "已取消录入 Cloudflare API 令牌。" >&2; return 1; }
    if [[ ! "$cf_token" =~ ^[A-Za-z0-9_-]{20,128}$ ]]; then
        echo "令牌格式无效（仅支持 20–128 位字母、数字、下划线或短横线，请勿填入 Global API Key 或多余空格）。" >&2
        return 1
    fi
    [[ ! -L "$secret_dir" ]] && mkdir -p -m 0700 -- "$secret_dir" || return 1
    chown root:root "$secret_dir" 2>/dev/null || true
    chmod 0700 "$secret_dir"
    cred_file="$secret_dir/buds-hy2-cloudflare-${domain}.ini"
    [[ ! -L "$cred_file" ]] || { echo "拒绝写入符号链接凭据文件：$cred_file" >&2; return 1; }
    trap 'rm -f -- "${stage_cred:-}" "${bak_cred:-}" 2>/dev/null || true' EXIT
    if [[ -f "$cred_file" ]]; then
        bak_cred=$(mktemp "$secret_dir/.buds-cf-bak.XXXXXX") || return 1
        chmod 0600 "$bak_cred"
        cp -p -- "$cred_file" "$bak_cred" || return 1
        had_cred=true
    fi
    stage_cred=$(mktemp "$secret_dir/.buds-cf.XXXXXX") || return 1
    chmod 0600 "$stage_cred"
    chown root:root "$stage_cred" 2>/dev/null || true
    printf 'dns_cloudflare_api_token = %s\n' "$cf_token" > "$stage_cred"
    mv -f -- "$stage_cred" "$cred_file"
    stage_cred=""
    out=$(certbot certonly --dns-cloudflare \
        --dns-cloudflare-credentials "$cred_file" \
        --dns-cloudflare-propagation-seconds "${BUDS_CF_PROPAGATION_SECONDS:-20}" \
        -d "$domain" \
        --agree-tos \
        --register-unsafely-without-email \
        --keep-until-expiring \
        --non-interactive 2>&1) || rc=$?
    out=${out//"$cf_token"/[REDACTED]}
    if (( rc != 0 )); then
        if [[ "$had_cred" == true && -n "$bak_cred" && -f "$bak_cred" ]]; then
            mv -f -- "$bak_cred" "$cred_file" 2>/dev/null || true
            bak_cred=""
        elif ! grep -RFqs -- "$cred_file" /etc/letsencrypt/renewal 2>/dev/null; then
            rm -f -- "$cred_file"
            rmdir -- "$secret_dir" 2>/dev/null || true
        fi
        echo "Cloudflare DNS-01 证书签发未通过（原证书保持不变）：" >&2
        printf '%s\n' "$out" | tail -n 12 >&2
        return "$rc"
    fi
    rm -f -- "${bak_cred:-}"
    bak_cred=""
)

upgrade_cert_hook() {
    local force_custom=${1:-} hook=/etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh domain cert_name="" kind backup
    [[ -f "$hook" && ! -L "$hook" ]] || { echo "没有可迁移的 HY2 续签钩子。"; return 0; }
    if kind=$(cert_hook_kind "$hook"); then
        if [[ "$kind" == current ]]; then echo "已安装热更新钩子。"; return 0; fi
        domain=$(sed -nE 's/^DOMAIN=([A-Za-z0-9.-]+)$/\1/p; s/^sync_node_certificate ([A-Za-z0-9.-]+) .*/\1/p' "$hook" | head -1)
        cert_name=$(get_cert_lineage "$domain" 2>/dev/null || echo "$domain")
        write_cert_hook "$hook" "$domain" "$cert_name" && echo "已更新 HY2 续签钩子，下次续签生效。"
        return
    fi
    echo "检测到定制续签钩子：$hook"
    echo "标准热更新钩子行为：仅匹配对应 RENEWED_LINEAGE，校验权威证书链、公钥与域名后原子替换 server.crt/server.key，不重启 HY2 或 Nginx。"
    if [[ "$force_custom" != "--migrate-custom" ]]; then
        echo "此钩子经过定制，默认保留（普通脚本更新绝不覆盖）。如需备份并切换为标准热更新钩子，请执行：buds hy2 renew-hook --migrate-custom" >&2
        return 1
    fi
    domain=$(get_domain)
    [[ "$domain" =~ ^[a-zA-Z0-9.-]+$ && "$domain" != "your.domain.com" ]] ||
        { echo "无法确定有效节点域名，已取消迁移。" >&2; return 1; }
    if ! cert_name=$(resolve_newest_matching_lineage "$domain" "$CONFIG_DIR/server.crt"); then
        cert_name=$(sed -nE 's|.*/etc/letsencrypt/live/([a-zA-Z0-9][a-zA-Z0-9._-]*)(/.*)?|\1|p' "$hook" | head -1)
        if [[ -n "$cert_name" && -d "/etc/letsencrypt/live/$cert_name" ]]; then
            local -a ca_opts=()
            [[ -n "${BUDS_SSL_CA_FILE:-}" && -f "${BUDS_SSL_CA_FILE}" ]] && ca_opts=(-CAfile "$BUDS_SSL_CA_FILE")
            if ! openssl verify ${ca_opts[@]+"${ca_opts[@]}"} -purpose sslserver -verify_hostname "$domain" \
                    -untrusted "/etc/letsencrypt/live/$cert_name/fullchain.pem" "/etc/letsencrypt/live/$cert_name/fullchain.pem" >/dev/null 2>&1; then
                cert_name=""
            fi
        else
            cert_name=""
        fi
    fi
    if [[ -z "$cert_name" ]]; then
        if [[ -d /etc/letsencrypt/live ]]; then
            echo "未在 /etc/letsencrypt/live 下找到覆盖 $domain 的有效权威证书目录，已取消迁移并保留原钩子。" >&2
            return 1
        fi
        cert_name="$domain"
    fi
    backup="${CONFIG_DIR}/hysteria-sync.sh.bak.$(date +%Y%m%d%H%M%S)"
    (umask 077; cp -p -- "$hook" "$backup") || return 1
    write_cert_hook "$hook" "$domain" "$cert_name" force &&
        echo "已备份原定制钩子至 $backup，并切换为标准热更新钩子（绑定证书名：$cert_name）。"
}

renew_test() {
    if is_cert_self_signed; then
        echo -e "\n  ${C_BAR}  ${C_GREEN}✔ 当前节点使用极速自签名 ECC 证书 (100 年超长有效)，无需执行续签。${C_RESET}\n"
    elif [[ -f "/etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh" ]] && command -v certbot >/dev/null 2>&1; then
        echo -e "\n  ${C_BAR}  ${C_ORANGE_BOLD}模拟执行 Let's Encrypt 证书自动续签与挂钩同步...${C_RESET}\n"
        local domain cert_name
        domain=$(get_domain) || return 1
        cert_name=$(get_cert_lineage "$domain") || { echo "无法确定节点证书名称，请检查配置。" >&2; return 1; }
        certbot renew --cert-name "$cert_name" --dry-run --run-deploy-hooks
    else
        echo -e "\n  ${C_BAR}  ${C_AMBER}未检测到 Let's Encrypt 自动续签配置。${C_RESET}\n"
    fi
}

remove_ufw_rule() {
    local rule="$1" family="${2:--}" rules numbers number
    rules=$(LC_ALL=C ufw status numbered 2>/dev/null) || return 1
    if [[ "$rules" == *"Status: active"* ]]; then
        # 按编号倒序删除带本项目注释的条目，分别保护 IPv4/IPv6 的其他规则。
        numbers=$(echo "$rules" | awk -v rule="$rule" -v family="$family" '
          /# buds-hy2[[:space:]]*$/ {
            is6=($0 ~ /\(v6\)/)
            if ((family==4 && is6) || (family==6 && !is6)) next
            line=$0; sub(/^\[[[:space:]]*[0-9]+\][[:space:]]*/, "", line)
            split(line, fields, /[[:space:]]+/)
            if (fields[1]==rule) {sub(/^\[[[:space:]]*/, ""); sub(/\].*$/, ""); print}
          }' | sort -rn)
        for number in $numbers; do
            ufw --force delete "$number" >/dev/null 2>&1 || return 1
        done
    else
        # UFW 停用时，show added 仍可读取持久规则；同时兼容旧格式与带 proto/from 的规则格式。
        rules=$(LC_ALL=C ufw show added 2>/dev/null) || return 1
        local port="${rule%/*}" proto="${rule#*/}"
        local owned_simple="ufw allow ${rule} comment 'buds-hy2'"
        local owned_v4="ufw allow in proto ${proto} from 0.0.0.0/0 to any port ${port} comment 'buds-hy2'"
        local owned_v6="ufw allow in proto ${proto} from ::/0 to any port ${port} comment 'buds-hy2'"
        local has_other=false
        if echo "$rules" | awk -v rule="$rule" -v port="$port" -v proto="$proto" -v tag="comment 'buds-hy2'" '
            /^ufw allow / {
                is_target = ($0 ~ "^ufw allow " rule "([[:space:]]|$)" || ($0 ~ "proto " proto " " && $0 ~ "to any port " port "([[:space:]]|$)"))
                if (is_target && (length($0) < length(tag) || substr($0, length($0)-length(tag)+1) != tag)) {found=1}
            }
            END {exit !found}'; then
            has_other=true
        fi
        if echo "$rules" | grep -Fxq "$owned_simple"; then
            [[ "$has_other" == false ]] || return 1
            ufw --force delete allow "$rule" comment buds-hy2 >/dev/null 2>&1 || return 1
        fi
        if [[ "$family" != 6 ]] && echo "$rules" | grep -Fxq "$owned_v4"; then
            [[ "$has_other" == false ]] || return 1
            ufw --force delete allow in proto "$proto" from 0.0.0.0/0 to any port "$port" comment buds-hy2 >/dev/null 2>&1 || return 1
        fi
        if [[ "$family" != 4 ]] && echo "$rules" | grep -Fxq "$owned_v6"; then
            [[ "$has_other" == false ]] || return 1
            ufw --force delete allow in proto "$proto" from ::/0 to any port "$port" comment buds-hy2 >/dev/null 2>&1 || return 1
        fi
    fi
}

record_firewall_rule() {
    # 仅记录本次成功新增的规则：后端|区域/链|运行时/永久|端口协议。
    (umask 077; printf '%s|%s|%s|%s\n' "$@" >> "${CONFIG_DIR}/.firewall_rule")
    chmod 600 "${CONFIG_DIR}/.firewall_rule"
}

add_ufw_rule() {
    local rule="$1" rules family source
    if ! rules=$(LC_ALL=C ufw status 2>/dev/null); then
        warn "无法读取 UFW 规则，未自动修改 ${rule}。"
        return 0
    fi
    local families=(4)
    if grep -Eq "^[[:space:]]*IPV6=[\"']?yes" /etc/default/ufw 2>/dev/null; then
        families+=(6)
    fi
    for family in "${families[@]}"; do
        if echo "$rules" | awk -v rule="$rule" -v family="$family" '
            {is6=($0 ~ /\(v6\)/); gsub(/ \(v6\)/, "")}
            is6==(family==6) && $1==rule && $2=="ALLOW" &&
                ($3=="Anywhere" || ($3=="IN" && $4=="Anywhere")) {found=1}
            END {exit !found}'; then
            continue
        fi
        source=0.0.0.0/0
        [[ "$family" != 6 ]] || source=::/0
        if ufw allow in proto "${rule#*/}" from "$source" to any port "${rule%/*}" comment buds-hy2 >/dev/null 2>&1; then
            record_firewall_rule ufw "$family" runtime "$rule"
        else
            warn "UFW IPv${family} 放行 ${rule} 失败，请检查服务器或服务商端口规则。"
        fi
    done
}

configure_firewall() {
    info "配置防火墙端口规则: ${UFW_PORT_RULE}..."
    if command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"; then
        add_ufw_rule "$UFW_PORT_RULE"
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        local zone rule mode result
        zone=$(firewall-cmd --get-default-zone) || return 1
        rule="${UFW_PORT_RULE//:/-}"
        for mode in runtime permanent; do
            local options=(--zone="$zone")
            [[ "$mode" != permanent ]] || options+=(--permanent)
            if firewall-cmd "${options[@]}" --query-port="$rule" >/dev/null 2>&1; then
                continue
            else
                result=$?
            fi
            if [[ "$result" == 1 ]] && firewall-cmd "${options[@]}" --add-port="$rule" >/dev/null 2>&1; then
                record_firewall_rule firewalld "$zone" "$mode" "$rule"
            else
                warn "firewalld ${mode} 放行 ${rule} 失败，请检查防火墙权限。"
            fi
        done
    elif command -v iptables >/dev/null 2>&1; then
        local port="${UFW_PORT_RULE%/*}" result
        if iptables -C INPUT -p udp --dport "$port" -j ACCEPT >/dev/null 2>&1 ||
           iptables -C INPUT -p udp --dport "$port" -m comment --comment buds-hy2 -j ACCEPT >/dev/null 2>&1; then
            return 0
        else
            result=$?
        fi
        if [[ "$result" == 1 ]] && iptables -I INPUT -p udp --dport "$port" -m comment --comment buds-hy2 -j ACCEPT >/dev/null 2>&1; then
            record_firewall_rule iptables INPUT runtime "$UFW_PORT_RULE"
            if [[ -x /etc/init.d/iptables ]]; then
                /etc/init.d/iptables save >/dev/null 2>&1 || true
                rc-update add iptables default >/dev/null 2>&1 || true
            fi
        else
            warn "当前环境无法自动放行 UDP ${UFW_PORT_RULE}，请在服务器或服务商面板检查。"
        fi
    else
        info "未检测到可管理的防火墙，请确保服务商已放行 UDP ${UFW_PORT_RULE}。"
    fi
}

cleanup_firewall() {
    local rule_file="${CONFIG_DIR}/.firewall_rule"
    [[ -f "$rule_file" ]] || return 0
    local remaining backend zone mode rule result failed=false changed_iptables=false
    remaining=$(mktemp "${rule_file}.XXXXXX") || return 1
    while IFS='|' read -r backend zone mode rule; do
        result=0
        case "$backend" in
            ufw)
                remove_ufw_rule "$rule" "$zone" || result=1
                ;;
            firewalld)
                local options=(--zone="$zone")
                [[ "$mode" != permanent ]] || options+=(--permanent)
                if firewall-cmd "${options[@]}" --query-port="$rule" >/dev/null 2>&1; then
                    firewall-cmd "${options[@]}" --remove-port="$rule" >/dev/null 2>&1 || result=1
                else
                    [[ "$?" == 1 ]] || result=1
                fi
                ;;
            iptables)
                changed_iptables=true
                if iptables -C "$zone" -p udp --dport "${rule%/*}" -m comment --comment buds-hy2 -j ACCEPT >/dev/null 2>&1; then
                    iptables -D "$zone" -p udp --dport "${rule%/*}" -m comment --comment buds-hy2 -j ACCEPT >/dev/null 2>&1 || result=1
                else
                    [[ "$?" == 1 ]] || result=1
                fi
                ;;
            *)
                # 旧版本只记端口，无法证明未带注释的规则归属，保留这些规则。
                if [[ "$backend" =~ ^[0-9]+(:[0-9]+)?/udp$ ]]; then
                    if command -v ufw >/dev/null 2>&1; then
                        remove_ufw_rule "$backend" || result=1
                    fi
                    if command -v iptables >/dev/null 2>&1 &&
                       iptables -C INPUT -p udp --dport "${backend%/*}" -m comment --comment buds-hy2 -j ACCEPT >/dev/null 2>&1; then
                        iptables -D INPUT -p udp --dport "${backend%/*}" -m comment --comment buds-hy2 -j ACCEPT >/dev/null 2>&1 || result=1
                        changed_iptables=true
                    fi
                    echo "  旧版本防火墙记录缺少归属信息，仅清理带 buds-hy2 标记的规则。"
                else
                    result=1
                fi
                ;;
        esac
        if [[ "$result" != 0 ]]; then
            if ! printf '%s|%s|%s|%s\n' "$backend" "$zone" "$mode" "$rule" >> "$remaining"; then
                rm -f -- "$remaining"
                return 1
            fi
            failed=true
        fi
    done < "$rule_file"
    if [[ "$changed_iptables" == true && -x /etc/init.d/iptables ]]; then
        if ! /etc/init.d/iptables save >/dev/null 2>&1; then
            rm -f "$remaining"
            echo "  保存 iptables 清理结果失败，已保留规则记录，请重试卸载。"
            return 1
        fi
    fi
    if ! mv -f "$remaining" "$rule_file"; then
        rm -f -- "$remaining"
        return 1
    fi
    if [[ "$failed" == true ]]; then
        echo "  部分防火墙规则未能安全清理，已保留配置和规则记录，请检查权限后重试卸载。"
        return 1
    fi
    rm -f "$rule_file"
}

read_root_crontab() {
    local contents
    if contents=$(LC_ALL=C crontab -l 2>&1); then
        printf '%s\n' "$contents"
    elif [[ "$contents" == *"no crontab"* || "$contents" == *"No such file"* ]]; then
        return 0
    else
        echo "无法读取 root 定时任务，未覆盖已有任务。" >&2
        return 1
    fi
}

cleanup_renewal() {
    if [[ -f /etc/systemd/system/buds-hy2-renew.timer ]]; then
        if has_systemd; then
            systemctl disable --now buds-hy2-renew.timer || return 1
        fi
        rm -f /etc/systemd/system/buds-hy2-renew.timer /etc/systemd/system/buds-hy2-renew.service || return 1
        if has_systemd; then systemctl daemon-reload || return 1; fi
    fi
    if command -v crontab >/dev/null 2>&1; then
        local contents
        contents=$(read_root_crontab) || return 1
        if printf '%s\n' "$contents" | grep -q '# buds-hy2-renew$'; then
            printf '%s\n' "$contents" | sed '/# buds-hy2-renew$/d' | crontab - || return 1
        fi
    fi
    if [[ -f /etc/periodic/daily/certbot-renew ]] &&
       grep -q '^# buds-hy2-renew$' /etc/periodic/daily/certbot-renew; then
        rm -f /etc/periodic/daily/certbot-renew
    fi
}

# 专用虚拟地址与公网 CDN 地址分离，同一公网 IP 可同时承载原生和 WARP 连接。
WARP_DIR=/etc/buds-hy2/warp-split
WARP_UNIT=buds-warp-split.service
WARP_WATCH=buds-warp-watch.service
WARP_TIMER=buds-warp-watch.timer
WARP_LIST=/etc/buds-hy2/warp-domains
WARP_GEMINI_FAMILY=/etc/buds-hy2/warp-gemini-family
WARP_EGRESS_FAMILY=/etc/buds-hy2/warp-egress-family
WARP_TOOLS=/etc/buds-hy2/warp-tools
WARP_DNS_STATE=/etc/buds-hy2/warp-dns
WARP_DNS_DROPIN=/etc/systemd/resolved.conf.d/90-buds-warp-static-dns.conf
WARP_STUB=/run/systemd/resolve/stub-resolv.conf

warp_exec_safe() {
    local path=$1 info mode
    while :; do
        info=$(stat -Lc '%u %a' -- "$path") || return 1
        mode=${info##* }
        [[ "$info" == '0 '* && "$mode" =~ ^[0-7]{3,4}$ ]] &&
            (( (8#$mode & 022) == 0 )) || return 1
        [[ "$path" == / ]] && return 0
        path=${path%/*}
        [[ -n "$path" ]] || path=/
    done
}

warp_find_binary() {
    local pid live candidate path version
    pid=$(systemctl show -p MainPID --value sing-box.service 2>/dev/null) || pid=
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then live=$(readlink -e "/proc/$pid/exe") || live=; fi
    for candidate in "${BUDS_SING_BOX_BIN:-}" "$WARP_TOOLS/sing-box" "$live" /etc/s-box/sing-box "$(type -P sing-box || true)" \
        /usr/local/bin/sing-box /usr/bin/sing-box; do
        [[ -n "$candidate" && -f "$candidate" && -x "$candidate" ]] || continue
        path=$(readlink -e -- "$candidate") || continue
        [[ "$path" =~ ^/[a-zA-Z0-9_./-]+$ ]] && warp_exec_safe "$path" || continue
        version=$("$path" version 2>/dev/null | awk 'NR==1 && $1=="sing-box" && $2=="version" {print $3}')
        if [[ "$version" =~ ^1\.([0-9]+)\.[0-9]+$ && ${BASH_REMATCH[1]} -ge 12 ]]; then
            printf '%s %s\n' "$path" "$version"
            return 0
        fi
    done
    echo "没有找到可用的 sing-box 1.12+。可运行 buds hy2 warp setup 下载独立内核。" >&2
    return 1
}

warp_find_profile() {
    local path
    for path in "$WARP_TOOLS/wgcf-profile.conf" /etc/warp/wgcf-profile.conf \
        /etc/warp-unlock/wgcf-profile.conf /etc/wireguard/warp.conf; do
        if [[ -f "$path" && -r "$path" ]]; then printf '%s\n' "$path"; return 0; fi
    done
    echo "缺少独立的 WARP WireGuard 配置。可运行 buds hy2 warp setup 注册并生成。" >&2
    return 1
}

warp_resolve_profile() {
    if [[ -z "${1:-}" ]]; then warp_find_profile; return; fi
    [[ -f "$1" && -r "$1" ]] || { echo "无法读取 WireGuard 配置文件：$1" >&2; return 1; }
    printf '%s\n' "$1"
}

warp_runtime_binary() {
    local path
    path=$(sed -n 's|^ExecStart=\(/[-a-zA-Z0-9_./]*\) run -c .*|\1|p' "$WARP_DIR/$WARP_UNIT") || return 1
    [[ "$path" =~ ^/[a-zA-Z0-9_./-]+$ && -x "$path" ]] && warp_exec_safe "$(readlink -e -- "$path")" ||
        { echo "已配置的 sing-box 无法使用，请检查服务定义。" >&2; return 1; }
    printf '%s\n' "$path"
}

warp_download_tool() (
    local tool=$1 arch url digest member dir
    arch=$(uname -m)
    case "$tool/$arch" in
        sing-box/x86_64|sing-box/amd64)
            arch=amd64; digest=699a1b510aa4396b2176d32d1181920399ebf1e267835da6f3b598d0f7c24968 ;;
        sing-box/aarch64|sing-box/arm64)
            arch=arm64; digest=436441f76ee2f7fe21b5b2d426d3cb261a480455a704865789ad533e4273ec26 ;;
        wgcf/x86_64|wgcf/amd64)
            arch=amd64; digest=4fb7a136aa470ece11d17949c7db07b040ec9c604742dc8680bcf1889f85d0c8 ;;
        wgcf/aarch64|wgcf/arm64)
            arch=arm64; digest=710ab2d8ac145d81a4cf0c11bdb0e05914f77ae2a45f67b87e718d84b4cb7301 ;;
        *) echo "此架构需要手动安装 $tool，详见 README。" >&2; return 1 ;;
    esac
    if [[ "$tool" == sing-box ]]; then
        member="sing-box-1.14.4-linux-$arch/sing-box"
        url="https://github.com/SagerNet/sing-box/releases/download/v1.14.4/${member%/*}.tar.gz"
    else
        url="https://github.com/ViRb3/wgcf/releases/download/v2.3.1/wgcf_2.3.1_linux_${arch}"
    fi
    dir=$(mktemp -d "$WARP_TOOLS/.download.XXXXXX") || return 1
    trap 'rm -rf -- "$dir"' EXIT
    curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 8 --max-time 180 \
        --max-filesize 67108864 "$url" -o "$dir/package" || return 1
    if ! printf '%s  %s\n' "$digest" "$dir/package" | sha256sum --check --status; then
        echo "$tool 下载文件校验失败。" >&2
        return 1
    fi
    if [[ "$tool" == sing-box ]]; then
        tar -xOzf "$dir/package" -- "$member" > "$dir/$tool" || return 1
    else
        mv -- "$dir/package" "$dir/$tool" || return 1
    fi
    chmod 700 "$dir/$tool" && "$dir/$tool" --help >/dev/null && mv -f -- "$dir/$tool" "$WARP_TOOLS/$tool"
)

warp_setup() (
    local detected profile wgcf
    umask 077
    [[ ! -L "$WARP_TOOLS" ]] && mkdir -p -- "$WARP_TOOLS" && warp_exec_safe "$WARP_TOOLS" || return 1
    if [[ "${1:-}" == --managed-core && ! -x "$WARP_TOOLS/sing-box" ]]; then
        warp_download_tool sing-box || return 1
    fi
    detected=$(warp_find_binary 2>/dev/null) || {
        warp_download_tool sing-box || return 1
        detected=$(warp_find_binary) || return 1
    }
    printf 'sing-box：%s\n' "$detected"
    if [[ "${1:-}" == --new-profile && ! -s "$WARP_TOOLS/wgcf-profile.conf" ]] ||
        ! profile=$(warp_find_profile 2>/dev/null); then
        wgcf=$(type -P wgcf) || wgcf="$WARP_TOOLS/wgcf"
        if [[ ! -x "$wgcf" ]]; then warp_download_tool wgcf || return 1; fi
        wgcf=$(readlink -e -- "$wgcf") && warp_exec_safe "$wgcf" || return 1
        cd "$WARP_TOOLS" || return 1
        if [[ ! -s wgcf-account.toml ]]; then
            [[ -t 0 ]] || { echo "请在服务器终端运行此命令并阅读 wgcf 的条款提示。" >&2; return 1; }
            if ! "$wgcf" register; then
                echo "WARP 注册未完成。可重新选择「准备依赖」，已有注册记录会自动复用。" >&2
                return 1
            fi
        fi
        "$wgcf" generate || { echo "生成 WireGuard 配置失败，请检查上方 wgcf 输出。" >&2; return 1; }
        profile=$(warp_find_profile) || return 1
        chmod 600 "$profile" || return 1
    fi
    printf 'WARP 配置：%s\n' "$profile"
    if warp_check_stub 2>/dev/null; then
        echo "依赖已准备。可以选择「启用」。"
    else
        echo "依赖已准备。静态 DNS 主机请选择「迁移 DNS」，再启用分流。"
    fi
)

warp_dns_replace() (
    local source=$1 work
    work=$(mktemp -d /etc/.buds-resolv.XXXXXX) || return 1
    trap 'rm -rf -- "$work"' EXIT
    cp -a -- "$source" "$work/resolv.conf" && mv -Tf -- "$work/resolv.conf" /etc/resolv.conf
)

warp_dns_restore() {
    [[ -d "$WARP_DNS_STATE" ]] || { echo "没有由 buds 切换的 DNS 配置。"; return 0; }
    local original="$WARP_DNS_STATE/resolv.conf" expected="$WARP_DNS_STATE/resolved.conf"
    [[ -f "$original" && -f "$expected" ]] || return 1
    if [[ -L /etc/resolv.conf && $(readlink -- /etc/resolv.conf) == "$WARP_STUB" ]]; then
        :
    elif [[ ! -L /etc/resolv.conf ]] && cmp -s -- /etc/resolv.conf "$original"; then
        :
    else
        echo "/etc/resolv.conf 已被其他程序修改，请先检查 $original。" >&2
        return 1
    fi
    if [[ -e "$WARP_DNS_DROPIN" || -L "$WARP_DNS_DROPIN" ]]; then
        [[ ! -L "$WARP_DNS_DROPIN" ]] && cmp -s -- "$expected" "$WARP_DNS_DROPIN" ||
            { echo "DNS 配置片段已被修改，请检查 $WARP_DNS_DROPIN。" >&2; return 1; }
    fi
    warp_dns_replace "$original" && rm -f -- "$WARP_DNS_DROPIN" &&
        systemctl restart systemd-resolved &&
        rm -f -- "$original" "$expected" &&
        rmdir -- "$WARP_DNS_STATE" || return 1
    echo "已恢复切换前的 DNS 配置。"
}

warp_dns_switch() (
    warp_check_stub 2>/dev/null && { echo "系统已使用 systemd-resolved 存根。"; return 0; }
    systemctl is-active --quiet systemd-resolved && [[ -f "$WARP_STUB" ]] ||
        { echo "需要已运行并开启 127.0.0.53 存根的 systemd-resolved。" >&2; return 1; }
    [[ -f /etc/resolv.conf && ! -L /etc/resolv.conf && ! -e "$WARP_DNS_STATE" &&
        ! -e "$WARP_DNS_DROPIN" && ! -L "$WARP_DNS_DROPIN" ]] ||
        { echo "检测到已有的 DNS 管理或迁移状态，请先检查 /etc/resolv.conf。" >&2; return 1; }
    local upstream dropin_dir mode
    upstream=$(python3 -I - /etc/resolv.conf <<'PY'
from ipaddress import ip_address
import sys
servers = []
try:
    with open(sys.argv[1]) as source:
        for line in source:
            words = line.partition("#")[0].split()
            if not words:
                continue
            if len(words) != 2 or words[0] != "nameserver" or "%" in words[1]:
                raise ValueError()
            address = ip_address(words[1])
            if not address.is_global:
                raise ValueError()
            servers.append(str(address))
    if not servers:
        raise ValueError()
except ValueError:
    sys.exit("自动切换仅支持由公网 nameserver 组成的静态文件；自定义 DNS、search 和 options 需由管理员迁移。")
print(" ".join(dict.fromkeys(servers)))
PY
    ) || return 1
    dropin_dir=$(dirname "$WARP_DNS_DROPIN") || return 1
    mkdir -p -m 0755 -- "$dropin_dir" || return 1
    mode=$(stat -Lc %a -- "$dropin_dir") || return 1
    if (( (8#$mode & 001) == 0 )); then
        echo "解析服务可能无法读取 $dropin_dir。请检查目录是否允许 systemd-resolved 访问。" >&2
        return 1
    fi
    umask 077
    mkdir -p -- "$(dirname "$WARP_DNS_STATE")" &&
        mkdir -- "$WARP_DNS_STATE" || return 1
    if ! cp -a -- /etc/resolv.conf "$WARP_DNS_STATE/resolv.conf" ||
        ! printf '[Resolve]\nDNS=\nDNS=%s\n' "$upstream" > "$WARP_DNS_STATE/resolved.conf"; then
        rm -f -- "$WARP_DNS_STATE"/{resolv.conf,resolved.conf}
        rmdir -- "$WARP_DNS_STATE"
        return 1
    fi
    trap 'rc=$?; if ((rc)); then warp_dns_restore || echo "DNS 自动恢复失败，备份在 $WARP_DNS_STATE。" >&2; fi' EXIT
    local node_dom had_node_dns=false
    node_dom=$(get_domain 2>/dev/null || true)
    if [[ -n "$node_dom" && "$node_dom" != "your.domain.com" && "$node_dom" != *.invalid ]]; then
        if timeout 8 getent ahostsv4 "$node_dom" >/dev/null 2>&1; then had_node_dns=true; fi
    fi
    local work
    work=$(mktemp -d /etc/.buds-resolv-link.XXXXXX) || return 1
    if ! install -m 0644 -- "$WARP_DNS_STATE/resolved.conf" "$work/resolved.conf" ||
        ! ln -- "$work/resolved.conf" "$WARP_DNS_DROPIN" ||
        ! ln -s -- "$WARP_STUB" "$work/resolv.conf" || ! warp_dns_replace "$work/resolv.conf"; then
        rm -f -- "$work"/{resolv.conf,resolved.conf}; rmdir -- "$work"
        return 1
    fi
    rm -f -- "$work"/{resolv.conf,resolved.conf}; rmdir -- "$work"
    systemctl restart systemd-resolved &&
        warp_check_stub &&
        timeout 15 getent ahostsv4 github.com >/dev/null &&
        { [[ "$had_node_dns" != true ]] || timeout 15 getent ahostsv4 "$node_dom" >/dev/null; } ||
        { echo "切换后普通域名或本机站点域名解析失败，正在恢复原配置。" >&2; return 1; }
    echo "系统已使用本机存根，原上游已保留：$upstream。可用 buds hy2 warp dns-restore 撤销。"
)

warp_domains() {
    cat <<'DOMAINS'
google.com google.ad google.ae google.com.af google.com.ag google.al google.am google.co.ao
google.com.ar google.as google.at google.com.au google.az google.ba google.com.bd google.be
google.bf google.bg google.com.bh google.bi google.bj google.com.bn google.com.bo google.com.br
google.bs google.bt google.co.bw google.by google.com.bz google.ca google.cd google.cf
google.cg google.ch google.ci google.co.ck google.cl google.cm google.cn google.com.co
google.co.cr google.com.cu google.cv google.com.cy google.cz google.de google.dj google.dk
google.dm google.com.do google.dz google.com.ec google.ee google.com.eg google.es google.com.et
google.fi google.com.fj google.fm google.fr google.ga google.ge google.gg google.com.gh
google.com.gi google.gl google.gm google.gr google.com.gt google.gy google.com.hk google.hn
google.hr google.ht google.hu google.co.id google.ie google.co.il google.im google.co.in
google.iq google.is google.it google.je google.com.jm google.jo google.co.jp google.co.ke
google.com.kh google.ki google.kg google.co.kr google.com.kw google.kz google.la google.com.lb
google.li google.lk google.co.ls google.lt google.lu google.lv google.com.ly google.co.ma
google.md google.me google.mg google.mk google.ml google.com.mm google.mn google.com.mt
google.mu google.mv google.mw google.com.mx google.com.my google.co.mz google.com.na google.com.ng
google.com.ni google.ne google.nl google.no google.com.np google.nr google.nu google.co.nz
google.com.om google.com.pa google.com.pe google.com.pg google.com.ph google.com.pk google.pl google.pn
google.com.pr google.ps google.pt google.com.py google.com.qa google.ro google.ru google.rw
google.com.sa google.com.sb google.sc google.se google.com.sg google.sh google.si google.sk
google.com.sl google.sn google.so google.sm google.sr google.st google.com.sv google.td
google.tg google.co.th google.com.tj google.tl google.tm google.tn google.to google.com.tr
google.tt google.com.tw google.co.tz google.com.ua google.co.ug google.co.uk google.com.uy google.co.uz
google.com.vc google.co.ve google.co.vi google.com.vn google.vu google.ws google.rs google.co.za
google.co.zm google.co.zw google.cat
googleapis.com googleapis.cn gstatic.com gstatic.cn googleusercontent.com ggpht.com
googleplay.com play.googleapis.cn gvt1.com gvt2.com gvt3.com android.com android.clients.google.com
gmail.com googlemail.com drive.google docs.google goo.gl chrome.com chromecast.com
youtube.com youtu.be yt.be googlevideo.com ytimg.com youtube-nocookie.com youtubei.googleapis.com
youtubekids.com youtubeeducation.com withyoutube.com
gemini.google.com gemini.google gemini.app.google aistudio.google.com makersuite.google.com bard.google.com
deepmind.google deepmind.com ai.google.dev ai.studio
antigravity.google notebooklm.google notebooklm.google.com generativeai.google
DOMAINS
}

# 同一份校验逻辑用于命令行编辑和服务启动。base.json 保留隧道参数。
warp_policy_tool() {
    cat <<'PY'
import json
from ipaddress import ip_address, ip_interface, ip_network
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile

def domain(value):
    if value.endswith("."):
        value = value[:-1]
    if not value or "*" in value:
        raise ValueError("请输入域名，子域名会自动匹配")
    name = value.encode("idna").decode("ascii").lower()
    labels = name.split(".")
    if (len(name) > 253 or len(labels) < 2 or labels[-1].isdigit() or
            not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", x) for x in labels)):
        raise ValueError("域名格式无效：" + value)
    return name

def names(path):
    def parse(lines):
        return {domain(token) for line in lines for token in line.partition("#")[0].split()}
    if path == "-":
        return parse(sys.stdin)
    with open(path, encoding="utf-8-sig") as source:
        return parse(source)

def atomic(path, data):
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent, delete=False) as f:
        try:
            f.write(data)
            f.close()
            os.replace(f.name, path)
        finally:
            if os.path.exists(f.name):
                os.unlink(f.name)

def tunnel_identity(cfg):
    endpoints = cfg.get("endpoints", [])
    if len(endpoints) == 1 and len(endpoints[0].get("peers", [])) == 1:
        peer = endpoints[0]["peers"][0]
        return [peer["address"], peer["public_key"]]
    return None

def effective_egress_family(cfg, dest, egress_path=None):
    endpoint = cfg["endpoints"][0]
    families = {ip_interface(a).version for a in endpoint["address"]}
    families &= {ip_network(net).version for peer in endpoint["peers"] for net in peer["allowed_ips"]}
    explicit = "auto"
    if egress_path and os.path.isfile(egress_path):
        explicit = Path(egress_path).read_text(encoding="utf-8").strip() or "auto"
    if explicit not in ("auto", "ipv4", "ipv6"):
        raise ValueError("WARP 出口地址族须为 auto、ipv4 或 ipv6。")
    if explicit != "auto":
        version = int(explicit[-1])
        if version not in families:
            raise ValueError(f"当前 WireGuard 配置没有可用的 {explicit.upper()} 隧道地址和 AllowedIPs。")
        return explicit, families
    fb_file = Path(dest) / "fallback-family"
    if not fb_file.is_file():
        fb_file = Path("fallback-family")
    if fb_file.is_file():
        try:
            saved, fam = json.loads(fb_file.read_text(encoding="utf-8"))
        except (OSError, ValueError, TypeError):
            saved, fam = None, None
        ident = tunnel_identity(cfg)
        if ident and saved == ident and fam in ("ipv4", "ipv6") and int(fam[-1]) in families:
            return fam, families
    return "auto", families

def apply_egress_family(cfg, selected, eff_family, families):
    inbounds = cfg.get("inbounds", [])
    tun_addrs = inbounds[0].get("address", []) if inbounds else []
    tun_v4 = any(ip_interface(a).version == 4 for a in tun_addrs)
    tun_v6 = any(ip_interface(a).version == 6 for a in tun_addrs)
    for server in cfg["dns"]["servers"]:
        if server.get("tag") == "real":
            if eff_family == "ipv6" and 6 in families:
                server["server"] = "2606:4700:4700::1111"
            elif eff_family == "ipv4" and 4 in families:
                server["server"] = "1.1.1.1"
            else:
                server["server"] = "1.1.1.1" if 4 in families else "2606:4700:4700::1111"
    # 重建干净的 DNS 与路由规则，避免旧版单条 prefer_ipv4 把入站 IPv6 FakeIP 也强制导流到故障 IPv4。
    query_types = ["A", "AAAA"] if tun_v6 else ["A"]
    suppress_types = ["HTTPS", "SVCB"] + ([] if tun_v6 else ["AAAA"])
    dns_rules = [
        {"inbound": "split", "domain_suffix": selected, "query_type": query_types,
         "action": "route", "server": "virtual", "rewrite_ttl": 5},
        {"inbound": "split", "query_type": suppress_types, "action": "predefined", "rcode": "NOERROR"},
    ]
    if eff_family == "ipv6":
        if tun_v6:
            dns_rules.insert(0, {"inbound": "split", "domain_suffix": selected, "query_type": ["A"],
                                 "action": "predefined", "rcode": "NOERROR"})
        resolve_rules = [{"domain_suffix": selected, "action": "resolve", "server": "real", "strategy": "ipv6_only"}]
    elif eff_family == "ipv4":
        if tun_v6:
            dns_rules.insert(0, {"inbound": "split", "domain_suffix": selected, "query_type": ["AAAA"],
                                 "action": "predefined", "rcode": "NOERROR"})
        resolve_rules = [{"domain_suffix": selected, "action": "resolve", "server": "real", "strategy": "ipv4_only"}]
    elif families == {4, 6} and tun_v4 and tun_v6:
        resolve_rules = [
            {"source_ip_cidr": "198.18.240.1/32", "domain_suffix": selected,
             "action": "resolve", "server": "real", "strategy": "prefer_ipv4"},
            {"source_ip_cidr": "fd42:6275:6473::1/128", "domain_suffix": selected,
             "action": "resolve", "server": "real", "strategy": "prefer_ipv6"},
        ]
    else:
        strategy = "ipv4_only" if families == {4} else ("ipv6_only" if families == {6} else "prefer_ipv4")
        resolve_rules = [{"domain_suffix": selected, "action": "resolve", "server": "real", "strategy": strategy}]
    cfg["dns"]["rules"] = dns_rules
    cfg["route"]["rules"] = [
        {"ip_cidr": "198.18.240.2/32", "port": 53, "action": "hijack-dns"},
        *resolve_rules,
        {"domain_suffix": selected, "action": "route", "outbound": "warp"},
        {"action": "reject"},
    ]

def gemini_resolver(cfg, selected, family_path):
    if not family_path or not os.path.isfile(family_path):
        return
    family = Path(family_path).read_text(encoding="utf-8").strip()
    if family == "auto":
        return
    if family not in ("ipv4", "ipv6"):
        raise ValueError("Gemini 出口地址族须为 auto、ipv4 或 ipv6。")
    gemini = (
        "gemini.google.com", "gemini.google", "gemini.app.google", "geminiweb-pa.clients6.google.com",
        "aistudio.google.com", "alkalimakersuite-pa.clients6.google.com", "notebooklm.google", "notebooklm.google.com",
    )
    targets = [host for host in gemini if any(host == d or host.endswith("." + d) for d in selected)]
    if not targets:
        return
    endpoint = cfg["endpoints"][0]
    version = int(family[-1])
    families = {ip_interface(address).version for address in endpoint["address"]}
    allowed = {ip_network(net).version for peer in endpoint["peers"] for net in peer["allowed_ips"]}
    if version not in families & allowed:
        raise ValueError(f"当前 WireGuard 配置没有可用的 {family.upper()} 隧道地址和 AllowedIPs。")
    wanted, suppressed = ("AAAA", "A") if version == 6 else ("A", "AAAA")
    dns_rules = cfg["dns"]["rules"]
    virtual_rule = next((r for r in dns_rules if r.get("server") == "virtual"), {})
    if wanted not in virtual_rule.get("query_type", []):
        raise ValueError(f"当前 WARP 分流无法发布 {wanted} 地址。")
    # TUN 入站和 WireGuard 出站使用同一地址族，让客户端直接选择可用的虚拟地址。
    dns_rules.insert(0, {"inbound": "split", "domain_suffix": targets, "query_type": [suppressed],
                         "action": "predefined", "rcode": "NOERROR"})
    rules = cfg["route"]["rules"]
    for i, rule in enumerate(rules):
        if rule.get("action") == "resolve" and "domain_suffix" in rule:
            gemini_rule = {"domain_suffix": targets, "action": "resolve",
                           "server": rule.get("server", "real"), "strategy": family + "_only"}
            rules[i:i] = [
                gemini_rule,
                {"domain_suffix": targets, "action": "route", "outbound": "warp"},
            ]
            return
    raise ValueError("现有 WARP 配置缺少域名解析规则，请检查配置后重试。")


def render(template, policy, dest, family_path=None, egress_path=None):
    with open(template, encoding="utf-8") as f:
        cfg = json.load(f)
    if os.path.isfile(policy):
        selected = sorted(names(policy))
    else:
        virtual_rule = next((r for r in cfg["dns"]["rules"] if r.get("server") == "virtual"), None)
        selected = sorted(set(virtual_rule["domain_suffix"])) if virtual_rule and "domain_suffix" in virtual_rule else []
    for peer in cfg["endpoints"][0]["peers"]:
        host = peer["address"].rstrip(".").lower()
        if any(host == d or host.endswith("." + d) for d in selected):
            raise ValueError("清单覆盖了 WireGuard 服务器域名，无法通过原生 DNS 建立隧道：" + host)
    if selected:
        eff_family, families = effective_egress_family(cfg, dest, egress_path)
        apply_egress_family(cfg, selected, eff_family, families)
        gemini_resolver(cfg, selected, family_path)
        trace_address = next(s["server"] for s in cfg["dns"]["servers"] if s["tag"] == "real")
        cfg["route"]["rules"].insert(0, {
            "inbound": "split", "network": "tcp", "ip_cidr": "198.18.240.3/32", "port": 443,
            "action": "route", "outbound": "warp", "override_address": trace_address})
    else:
        cfg["dns"]["rules"] = []
        cfg["route"]["rules"] = [{"action": "reject"}]
    out = Path(dest)
    atomic(out / "config.json", json.dumps(cfg))
    atomic(out / "domains", "".join(d + "\n" for d in selected))

def check_resolved_domains(path):
    selected = names(path)
    scope = None
    for line in sys.stdin:
        if not line.strip():
            continue
        header = re.fullmatch(r"\s*(Global|Link \d+ \(([^()]+)\)):\s*(.*)", line.rstrip())
        if header:
            scope, interface, entries = header.groups()
        elif scope and line[0].isspace():
            entries = line.strip()
        else:
            raise ValueError("无法识别 resolvectl domain 输出：" + line.strip())
        if interface == "buds-warp0":
            continue
        for entry in entries.split():
            # 普通搜索域和 ~ 路由域均参与 resolved 的最长后缀匹配。
            suffix = entry.lstrip("~").rstrip(".").lower()
            labels = suffix.split(".")
            if any(".".join(labels[i:]) in selected for i in range(len(labels))):
                raise ValueError(f"DNS 路由域冲突：{scope} 的 {entry} 会匹配 WARP 清单内的查询")
    if scope is None:
        raise ValueError("无法读取 systemd-resolved 的 DNS 路由域")

def resolve_endpoints(path):
    path = Path(path)
    cfg = json.loads(path.read_text())
    for endpoint in cfg["endpoints"]:
        for peer in endpoint["peers"]:
            host = peer["address"]
            try:
                ip_address(host)
                continue
            except ValueError:
                pass
            try:
                infos = socket.getaddrinfo(host, peer["port"], type=socket.SOCK_DGRAM)
            except socket.gaierror:
                raise ValueError(f"无法使用当前系统 DNS 解析 WireGuard 端点：{host}")
            candidates = dict.fromkeys(info[4][0] for info in infos)
            for ip in candidates:
                result = subprocess.run(["ip", "-j", "route", "get", ip],
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                if result.returncode == 0:
                    routes = json.loads(result.stdout)
                    if routes and routes[0].get("dev") not in (None, "buds-warp0"):
                        peer["address"] = ip
                        break
            else:
                raise ValueError(f"WireGuard 端点没有可用的原有网络路由：{host}")
    atomic(path, json.dumps(cfg))

def fallback_port(action):
    # 仅对 Cloudflare 默认 WireGuard 入口使用备用端口。用户指定的自定义端口优先。
    path = Path("config.json")
    if action == "apply-port" and not Path("fallback-port").is_file():
        return
    runtime = json.loads(path.read_text())
    template = json.loads(Path("base.json").read_text())
    ports = (2408, 500, 1701, 4500)
    state = Path("fallback-port")
    if len(runtime.get("endpoints", [])) != 1 or len(template.get("endpoints", [])) != 1:
        return
    endpoint = runtime["endpoints"][0]
    if len(endpoint["peers"]) != 1 or endpoint.get("tag") != "warp":
        return
    peer = endpoint["peers"][0]
    original = template["endpoints"][0]["peers"][0]
    if original["port"] != ports[0]:
        return
    ip = ip_address(peer["address"])
    networks = ("162.159.192.0/24", "162.159.193.0/24", "2606:4700:100::/48")
    if not any(ip in ip_network(net) for net in networks):
        return
    identity = [original["address"], original["public_key"]]
    if action == "next-port":
        if peer["port"] in ports:
            port = ports[(ports.index(peer["port"]) + 1) % len(ports)]
            atomic(state, json.dumps([identity, port]))
            print(f"下次启动将尝试同一 WARP 入口的 UDP {port}。", file=sys.stderr)
    elif state.is_file():
        try:
            saved, port = json.loads(state.read_text())
        except (ValueError, TypeError):
            return
        if saved == identity and port in ports:
            peer["port"] = port
            atomic(path, json.dumps(runtime))

PRESETS = {
    "gemini-only": {
        "gemini.google.com", "gemini.google", "gemini.app.google", "geminiweb-pa.clients6.google.com",
        "aistudio.google.com", "alkalimakersuite-pa.clients6.google.com", "ai.google.dev", "ai.studio",
        "makersuite.google.com", "bard.google.com", "notebooklm.google", "notebooklm.google.com",
        "deepmind.google", "deepmind.com", "generativeai.google", "generativelanguage.googleapis.com",
        "proactivebackend-pa.googleapis.com", "antigravity.google",
    },
    "openai": {"chatgpt.com", "openai.com", "oaistatic.com", "oaiusercontent.com"},
    "claude": {"claude.ai", "anthropic.com", "claude.com"},
}

def match_hosts(current, hosts):
    if not hosts:
        raise ValueError("用法：domains match 域名…")
    selected = names(current)
    for item in hosts:
        target = domain(item)
        hits = sorted((d for d in selected if target == d or target.endswith("." + d)), key=len, reverse=True)
        if hits:
            print(f"{target} → 走 WARP 分流（命中规则：{hits[0]}）")
        else:
            print(f"{target} → 走本机原有直连出口（未命中分流清单）")

def edit(action, current, args):
    if action == "import" and len(args) == 1:
        return names(args[0])
    if action == "preset" and len(args) == 1:
        preset = args[0]
        if preset == "gemini-only":
            return set(PRESETS["gemini-only"])
        selected = names(current)
        if preset == "add-openai":
            return selected | PRESETS["openai"]
        if preset == "remove-openai":
            return selected - PRESETS["openai"]
        if preset == "add-claude":
            return selected | PRESETS["claude"]
        if preset == "remove-claude":
            return selected - PRESETS["claude"]
        raise ValueError("预设仅支持：gemini-only | add-openai | remove-openai | add-claude | remove-claude")
    selected = names(current)
    if action == "add" and args:
        selected.update(map(domain, args))
    elif action == "remove" and args:
        removed = set(map(domain, args))
        missing = removed - selected
        if missing:
            raise ValueError("清单没有此条目：" + ", ".join(sorted(missing)))
        selected -= removed
    elif action == "replace" and len(args) == 2:
        old, new = map(domain, args)
        if old not in selected:
            raise ValueError("清单没有此条目：" + old)
        selected.remove(old)
        selected.add(new)
    elif action != "list" or args:
        raise ValueError("用法：domains list | match 域名… | preset 预设名 | add 域名… | remove 域名… | replace 旧域名 新域名 | import 文件 | reset")
    return selected

def fallback_family(action, value=None):
    state = Path("fallback-family")
    if action == "clear-fallback-family":
        if state.is_file():
            state.unlink()
        return
    if not Path("base.json").is_file():
        return
    template = json.loads(Path("base.json").read_text(encoding="utf-8"))
    ident = tunnel_identity(template)
    if not ident:
        return
    endpoint = template["endpoints"][0]
    families = {ip_interface(a).version for a in endpoint["address"]}
    families &= {ip_network(net).version for peer in endpoint["peers"] for net in peer["allowed_ips"]}
    if value not in ("ipv4", "ipv6") or int(value[-1]) not in families:
        return
    atomic(state, json.dumps([ident, value]))

try:
    action, *args = sys.argv[1:]
    if action == "render":
        render(*args)
    elif action == "same-rules":
        planned, active = (json.loads(Path(path).read_text()) for path in args)
        # 域名与地址族管理只修改这两个区段。端点 IP 和备用端口由启动流程确定。
        sys.exit(0 if all(planned[key] == active[key] for key in ("dns", "route")) else 1)
    elif action == "check-resolved":
        check_resolved_domains(*args)
    elif action in ("next-port", "apply-port"):
        fallback_port(action)
    elif action == "set-fallback-family":
        fallback_family(action, args[0] if args else None)
    elif action == "clear-fallback-family":
        fallback_family(action)
    elif action == "resolve-endpoints":
        resolve_endpoints(*args)
    elif action == "match":
        match_hosts(args[0], args[1:])
    else:
        for item in sorted(edit(action, args[0], args[1:])):
            print(item)
except (ValueError, OSError, UnicodeError) as error:
    sys.exit(str(error))
PY
}

warp_current_domains() {
    if [[ -f "$WARP_LIST" ]]; then
        cat -- "$WARP_LIST"
    elif [[ -f "$WARP_DIR/.buds-managed" && -f "$WARP_DIR/domains" ]]; then
        cat -- "$WARP_DIR/domains"
    else
        warp_domains
    fi
}

# v1.4 已安装的单元也运行 preflight 和 link-up，更新这两个文件即可接入域名管理。
# 后续版本在此补充 healthcheck、保活参数和服务定义，已有安装无需重新启用。
warp_prepare_policy() (
    local stage
    stage=$(mktemp -d "${WARP_DIR}.setup.XXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    if [[ ! -f "$WARP_DIR/base.json" ]]; then
        cp -- "$WARP_DIR/config.json" "$stage/base.json" &&
            mv -- "$stage/base.json" "$WARP_DIR/base.json" || return 1
    fi
    warp_policy_tool > "$stage/policy.py" &&
        warp_link_up_file > "$stage/link-up" &&
        warp_preflight_file > "$stage/preflight" &&
        warp_healthcheck_file > "$stage/healthcheck" || return 1
    local file
    for file in policy.py link-up preflight healthcheck; do
        mv -f -- "$stage/$file" "$WARP_DIR/$file" || return 1
    done
    chmod 700 -- "$WARP_DIR/healthcheck" || return 1
    # 早期版本的 wgcf 配置没有保活；无流量时不再重新握手，隧道失效后无法自愈。
    python3 -I - "$WARP_DIR/base.json" <<'PY' || return 1
import json
import os
import sys
import tempfile
path = sys.argv[1]
with open(path, encoding="utf-8") as source:
    cfg = json.load(source)
changed = False
for endpoint in cfg.get("endpoints", []):
    for peer in endpoint.get("peers", []):
        if not peer.get("persistent_keepalive_interval"):
            peer["persistent_keepalive_interval"] = 25
            changed = True
if changed:
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=os.path.dirname(path), delete=False) as target:
        json.dump(cfg, target)
        name = target.name
    os.chmod(name, 0o600)
    os.replace(name, path)
PY
    [[ "${1:-}" == files-only ]] || warp_sync_units
)

warp_edit_domains() (
    local action=${1:-list} work binary active=false had_previous=false
    local changed="$WARP_LIST" domains="$WARP_LIST" family="$WARP_GEMINI_FAMILY" egress="$WARP_EGRESS_FAMILY"
    local label="域名清单" previous="原清单"
    if (( $# )); then shift; fi
    if [[ "$action" == list || "$action" == match ]]; then
        set -o pipefail
        warp_current_domains | python3 -I -c "$(warp_policy_tool)" "$action" - "$@"
        return
    fi
    case "$action" in
        add|remove|replace|import|reset|preset) ;;
        gemini-family)
            if [[ $# == 0 ]]; then
                printf 'Gemini 出口地址族：%s\n' "$(cat "$family" 2>/dev/null || printf auto)"
                return 0
            fi
            [[ $# == 1 && "$1" =~ ^(auto|ipv4|ipv6)$ ]] || { echo '用法：warp gemini-family [auto|ipv4|ipv6]' >&2; return 2; }
            changed="$family"
            label="Gemini 出口地址族"
            previous="原设置"
            ;;
        egress-family)
            if [[ $# == 0 ]]; then
                local cur_egress auto_note=""
                cur_egress=$(warp_egress_setting)
                if [[ "$cur_egress" == auto && -f "$WARP_DIR/fallback-family" ]]; then
                    auto_note=$(python3 -I - "$WARP_DIR/fallback-family" <<'PY' 2>/dev/null || true
import json, sys
try:
    _, fam = json.loads(open(sys.argv[1]).read())
    if fam in ("ipv4", "ipv6"):
        print(f"（当前自愈收敛为 {fam}）")
except Exception:
    pass
PY
                    )
                fi
                printf 'WARP 全局出口地址族：%s%s\n' "$cur_egress" "$auto_note"
                return 0
            fi
            [[ $# == 1 && "$1" =~ ^(auto|ipv4|ipv6)$ ]] || { echo '用法：warp egress-family [auto|ipv4|ipv6]' >&2; return 2; }
            changed="$egress"
            label="WARP 全局出口地址族"
            previous="原设置"
            ;;
        *) echo "用法：domains {list|match|preset|add|remove|replace|import|reset}" >&2; return 2 ;;
    esac
    umask 077
    mkdir -p -- "$(dirname "$WARP_LIST")" || return 1
    work=$(mktemp -d "${WARP_LIST}.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    warp_current_domains > "$work/current" || return 1
    if [[ "$action" == gemini-family ]]; then
        printf '%s\n' "$1" > "$work/next" || return 1
        domains="$work/current"
        family="$work/next"
    elif [[ "$action" == egress-family ]]; then
        printf '%s\n' "$1" > "$work/next" || return 1
        domains="$work/current"
        egress="$work/next"
        if [[ -d "$WARP_DIR" && "$1" == auto ]]; then
            rm -f -- "$WARP_DIR/fallback-family" 2>/dev/null || true
        fi
    elif { [[ "$action" == reset && $# == 0 ]] || [[ "$action" == preset && $# == 1 && "$1" == google-full ]]; }; then
        warp_domains > "$work/defaults" || return 1
        python3 -I - list "$work/defaults" < <(warp_policy_tool) > "$work/next" || return 1
        domains="$work/next"
    else
        python3 -I -c "$(warp_policy_tool)" "$action" "$work/current" "$@" > "$work/next" || return 1
        domains="$work/next"
    fi
    local self_dom
    self_dom=$(get_domain 2>/dev/null | tr 'A-Z' 'a-z' || true)
    if [[ "$action" != gemini-family && "$action" != egress-family && -n "$self_dom" && "$self_dom" != "your.domain.com" && "$self_dom" != *.invalid ]] &&
        awk -v host="$self_dom" '{for (i=1; i<=NF; i++) {s="." $i; if (host==$i || (length(host)>length(s) && substr(host,length(host)-length(s)+1)==s)) found=1}} END {exit !found}' "$domains"; then
        echo "提示：分流清单覆盖了本机节点/站点域名 $self_dom，本机按域名访问自身时也会经由 WARP。" >&2
    fi
    if [[ -d "$WARP_DIR" ]]; then
        [[ ! -L "$WARP_DIR" && -f "$WARP_DIR/.buds-managed" &&
            "$WARP_DIR/$WARP_UNIT" -ef "/etc/systemd/system/$WARP_UNIT" ]] ||
            { echo "分流服务未完成安装或由其他程序管理，请先检查状态。" >&2; return 1; }
        warp_prepare_policy || return 1
        binary=$(warp_runtime_binary) || return 1
        python3 -I "$WARP_DIR/policy.py" render "$WARP_DIR/base.json" "$domains" "$work" "$family" "$egress" &&
            (cd "$work" && "$binary" check -c config.json) || return 1
        if systemctl is-active --quiet "$WARP_UNIT"; then
            if cmp -s "$work/domains" "$WARP_DIR/domains" && python3 -I "$WARP_DIR/policy.py" same-rules "$work/config.json" "$WARP_DIR/config.json"; then
                mv -f -- "$work/next" "$changed" || return 1
                echo "$label 已保存，当前选路无需重载。"
                return 0
            fi
            active=true
        fi
    fi
    if [[ -f "$changed" ]]; then
        cp -- "$changed" "$work/previous" || return 1
        had_previous=true
    fi
    mv -f -- "$work/next" "$changed" || return 1
    if [[ "$active" == true ]] && ! { systemctl restart "$WARP_UNIT" &&
            { warp_tunnel_probe || { sleep 2; warp_tunnel_probe; }; }; }; then
        if [[ "$had_previous" == true ]]; then
            mv -f -- "$work/previous" "$changed" || return 1
        else
            rm -f -- "$changed" || return 1
        fi
        if ! systemctl restart "$WARP_UNIT"; then
            if [[ $(systemctl show -p Result --value "$WARP_UNIT") != start-limit-hit ]] ||
                ! systemctl reset-failed "$WARP_UNIT" || ! systemctl start "$WARP_UNIT"; then
                echo "已还原${previous}，分流服务恢复失败，请检查日志。" >&2
                return 1
            fi
        fi
        echo "新规则启动失败，已恢复${previous}和服务。" >&2
        return 1
    fi
    if [[ "$active" == true ]]; then
        echo "$label 已生效。"
    else
        echo "$label 已保存，下次启动 WARP 分流时生效。"
    fi
)

warp_config() {
    python3 -I - "$1" "$2" "$3" <<'PY'
import configparser
import ipaddress
import json
from pathlib import Path
import sys
from urllib.parse import urlsplit

profile, domain_file, version = sys.argv[1:]
# wgcf 可为 IPv4、IPv6 分别写一行 Address。只读取参数，不执行配置中的钩子。
wg = configparser.ConfigParser(interpolation=None, strict=True, inline_comment_prefixes=("#",))
addresses = []
allowed = []
lines = []
section = ""
with open(profile, encoding="utf-8-sig") as f:
    for line in f:
        value = line.split("#", 1)[0].strip()
        if value.startswith("["):
            section = value
        key, sep, items = value.partition("=")
        if section == "[Interface]" and sep and key.strip().lower() == "address":
            addresses.extend(str(ipaddress.ip_interface(x.strip())) for x in items.split(","))
        elif section == "[Peer]" and sep and key.strip().lower() == "allowedips":
            allowed.extend(str(ipaddress.ip_network(x.strip())) for x in items.split(","))
        elif sep and key.strip().lower() not in {"privatekey", "publickey", "mtu", "endpoint",
                                                "presharedkey", "reserved", "persistentkeepalive"}:
            continue
        else:
            lines.append(line)
try:
    wg.read_string("".join(lines))
    peer = wg["Peer"]
    endpoint = urlsplit("//" + peer["Endpoint"])
    if not addresses or not allowed or not endpoint.hostname or not endpoint.port:
        raise ValueError
    wg_peer = {"address": endpoint.hostname, "port": endpoint.port, "public_key": peer["PublicKey"],
               "allowed_ips": allowed}
    if "PersistentKeepalive" not in peer:
        # wgcf 不写保活；空会话时保活包会触发重新握手，空闲隧道不会静默失效。
        wg_peer["persistent_keepalive_interval"] = 25
    elif peer["PersistentKeepalive"].lower() != "off":
        wg_peer["persistent_keepalive_interval"] = int(peer["PersistentKeepalive"])
    if "PresharedKey" in peer:
        wg_peer["pre_shared_key"] = peer["PresharedKey"]
    if "Reserved" in peer:
        wg_peer["reserved"] = [int(x) for x in peer["Reserved"].split(",")]
    warp = {"type": "wireguard", "tag": "warp", "system": False, "address": addresses,
            "private_key": wg["Interface"]["PrivateKey"], "mtu": int(wg["Interface"].get("MTU", 1280)),
            "domain_resolver": "bootstrap", "peers": [wg_peer]}
except (ValueError, KeyError, configparser.Error):
    sys.exit("无法读取 WARP 单 Peer WireGuard 配置，请检查 Address、密钥、Endpoint 和 AllowedIPs。")
for existing in (Path("/etc/s-box/sb.json"), Path("/etc/sing-box/config.json")):
    if not existing.is_file():
        continue
    try:
        config = json.loads(existing.read_text())
    except (OSError, ValueError):
        continue
    for entry in config.get("endpoints", []) + config.get("outbounds", []):
        if entry.get("type") == "wireguard" and entry.get("private_key") == warp["private_key"]:
            sys.exit(f"此 WireGuard 身份已配置在 {existing}。请运行 buds hy2 warp setup --new-profile 生成独立身份。")
with open(domain_file) as f:
    domains = f.read().split()
families = {ipaddress.ip_interface(a).version for a in addresses}
families &= {ipaddress.ip_network(n).version for n in allowed}
if not families:
    sys.exit("WireGuard 地址与 AllowedIPs 的协议族不一致。")
strategy = "prefer_ipv4"
if len(families) == 1:
    strategy = "ipv4_only" if 4 in families else "ipv6_only"
tun = {"type": "tun", "tag": "split", "interface_name": "buds-warp0", "stack": "gvisor",
       "address": ["198.18.240.1/32", "fd42:6275:6473::1/128"], "auto_route": False}
ipv6_status = Path("/proc/sys/net/ipv6/conf/all/disable_ipv6")
ipv6 = not (ipv6_status.is_file() and ipv6_status.read_text().strip() == "1")
if tuple(map(int, version.split(".")[:2])) >= (1, 14):
    tun["dns_mode"] = "disabled"
dns = {"servers": [
    {"type": "fakeip", "tag": "virtual", "inet4_range": "198.18.248.0/21",
     "inet6_range": "fd42:6275:6473:1::/96"},
    {"type": "local", "tag": "bootstrap"},
    {"type": "udp", "server": "1.1.1.1" if 4 in families else "2606:4700:4700::1111",
     "tag": "real", "detour": "warp"}],
    "rules": [
        {"inbound": "split", "domain_suffix": domains, "query_type": ["A", "AAAA"],
         "action": "route", "server": "virtual", "rewrite_ttl": 5},
        {"inbound": "split", "query_type": ["HTTPS", "SVCB"], "action": "predefined", "rcode": "NOERROR"}],
    "final": "real"}
route = {"default_domain_resolver": "real", "rules": [
    {"ip_cidr": "198.18.240.2/32", "port": 53, "action": "hijack-dns"},
    {"domain_suffix": domains, "action": "resolve", "server": "real", "strategy": strategy},
    {"domain_suffix": domains, "action": "route", "outbound": "warp"},
    {"action": "reject"}]}
if not ipv6:
    tun["address"].pop()
    del dns["servers"][0]["inet6_range"]
    dns["rules"][0]["query_type"] = ["A"]
    dns["rules"][1]["query_type"].append("AAAA")
json.dump({"inbounds": [tun], "endpoints": [warp], "dns": dns, "route": route,
           "experimental": {"cache_file": {"enabled": True, "store_fakeip": True,
                                           "path": "fakeip.db"}}}, sys.stdout)
PY
}

warp_target_alive() {
    local host path expect family result
    for host in www.google.com www.youtube.com gemini.google.com aistudio.google.com; do
        warp_domain_selected "$host" || continue
        path="/generate_204"
        expect="204"
        if [[ "$host" == gemini.google.com || "$host" == aistudio.google.com ]]; then
            path="/"
            expect="(200|301|302)"
        fi
        for family in -4 -6; do
            if result=$(curl -q --noproxy '*' "$family" -sS --max-time 4 -o /dev/null \
                    -w '%{http_code} %{remote_ip}' "https://${host}${path}" 2>/dev/null) &&
                    [[ "$result" =~ ^${expect}[[:space:]](198\.18\.24[89]\.|198\.18\.25[0-5]\.|fd42:6275:6473:1:) ]]; then
                echo "Trace 暂时失败，$host 分流连接可用，本轮保留当前会话。" >&2
                return 0
            fi
        done
    done
    return 1
}

warp_link_up_file() {
    printf '#!/usr/bin/env bash\nset -eu\n'
    declare -f warp_domain_selected warp_target_alive
    cat <<'LINK_UP'
WARP_DIR=$PWD
[[ -s domains ]] || exit 0
link=buds-warp0
for ((i=0; i<100; i++)); do
    ip -o link show up dev "$link" 2>/dev/null | grep -q . && break
    sleep 0.1
done
ip route replace 198.18.240.2/32 dev "$link"
ip route replace 198.18.240.3/32 dev "$link"
ip route replace 198.18.248.0/21 dev "$link"
if grep -Fq 'fd42:6275:6473::1/128' config.json; then
    ip -6 route replace fd42:6275:6473:1::/96 dev "$link"
fi
resolvectl default-route "$link" no
resolvectl dns "$link" 198.18.240.2
resolvectl dnssec "$link" no
resolvectl dnsovertls "$link" no
mapfile -t domains < <(tr -s '[:space:]' '\n' < domains | sed '/^$/d;s/^/~/')
resolvectl domain "$link" "${domains[@]}"
resolvectl flush-caches
# 路由就绪不等于隧道可用。开机时握手可能无响应，进程却仍在运行；
# 这里必须确认 WARP 出口，否则让单元失败并重启，用新会话重新握手。
if grep -Fq '"198.18.240.3/32"' config.json; then
    for ((i=0; i<8; i++)); do
        if curl -q --noproxy '*' --resolve one.one.one.one:443:198.18.240.3 \
                -fsS --max-time 5 https://one.one.one.one/cdn-cgi/trace 2>/dev/null |
                tr -d '\r' | grep -Eq '^warp=(on|plus)$'; then
            break
        fi
        sleep 2
    done
    if ((i == 8)); then
        warp_target_alive && exit 0
        python3 -I policy.py next-port || true
        echo "WARP 启动探测超时，下一次启动将重新建立会话。" >&2
        exit 1
    fi
fi
LINK_UP
}

warp_healthcheck_file() {
    printf '#!/usr/bin/env bash\nset -eu\n'
    declare -f warp_domain_selected warp_target_check warp_target_alive
    cat <<'HEALTHCHECK'
WARP_DIR=$PWD
stamp=/run/buds-warp-watch.failure
unit=buds-warp-split.service
# 与域名编辑共用排他锁；锁被占用说明正在重载，跳过本轮。
exec 9>/run/buds-warp-split.lock || exit 0
flock -n 9 || exit 0
state=$(systemctl is-active "$unit" 2>/dev/null || true)
case "$state" in
    active|failed) ;;
    *) exit 0 ;;
esac
if [[ "$state" == failed ]]; then
    systemctl is-enabled --quiet "$unit" || exit 0
    # start-limit-hit 只能先清除再启动；启动过程由 link-up 验证隧道。
    systemctl reset-failed "$unit" 2>/dev/null || true
    if systemctl start "$unit"; then
        echo "分流服务处于 $state，已重新启动。"
    else
        echo "分流服务处于 $state，重新启动失败。" >&2
        exit 1
    fi
    exit 0
fi
[[ -s domains && -f config.json ]] || exit 0
grep -Fq '"198.18.240.3/32"' config.json || exit 0
probe() {
    curl -q --noproxy '*' --resolve one.one.one.one:443:198.18.240.3 \
        -fsS --max-time 8 https://one.one.one.one/cdn-cgi/trace 2>/dev/null |
        tr -d '\r' | grep -Eq '^warp=(on|plus)$'
}
TARGET_V4_OK=0; TARGET_V4_FAIL=0; TARGET_V6_OK=0; TARGET_V6_FAIL=0
check_targets() {
    local rep rc=0
    rep=$(mktemp /run/buds-warp-target.XXXXXX 2>/dev/null || echo "")
    WARP_TARGET_REPORT="$rep" warp_target_check || rc=$?
    TARGET_V4_OK=0; TARGET_V4_FAIL=0; TARGET_V6_OK=0; TARGET_V6_FAIL=0
    if [[ -n "$rep" && -f "$rep" ]]; then
        read -r TARGET_V4_OK TARGET_V4_FAIL TARGET_V6_OK TARGET_V6_FAIL < "$rep" || true
        rm -f -- "$rep"
    fi
    return "$rc"
}
tunnel_ok=false
if probe; then
    tunnel_ok=true
else
    sleep 5
    if probe; then tunnel_ok=true; fi
fi
if [[ "$tunnel_ok" == true ]]; then
    if check_targets; then
        rm -f -- "$stamp"
        exit 0
    fi
elif warp_target_alive; then
    rm -f -- "$stamp"
    exit 0
fi
# 本机原生网络也故障时，重启 WARP 无法修复底层连接。
if ! curl -q --noproxy '*' --resolve one.one.one.one:443:1.1.1.1 -fsS --max-time 8 \
        https://one.one.one.one/cdn-cgi/trace -o /dev/null 2>/dev/null; then
    rm -f -- "$stamp"
    echo "原生网络对照探测也失败，本轮保留当前会话。" >&2
    exit 1
fi
invocation=$(systemctl show -p InvocationID --value "$unit")
now=$(date +%s)
previous="" last=0
if [[ -f "$stamp" ]]; then read -r previous last < "$stamp" || true; fi
if [[ -z "$invocation" || "$invocation" != "$previous" || ! "$last" =~ ^[0-9]{1,12}$ ]] ||
        (( now < last || now - last > 900 )); then
    printf '%s %s\n' "$invocation" "$now" > "$stamp"
    echo "首次确认分流出口故障，等待下一轮复查。" >&2
    exit 1
fi
(( now - last >= 180 )) || exit 1
rm -f -- "$stamp"
if [[ "$tunnel_ok" == true ]] && (( TARGET_V6_OK > 0 && TARGET_V6_FAIL == 0 && TARGET_V4_FAIL > 0 )); then
    python3 -I policy.py set-fallback-family ipv6 || python3 -I policy.py next-port || true
    echo "同一会话跨两轮 IPv4 分流超时，IPv6 正常，自动收敛至 IPv6 出口。" >&2
elif [[ "$tunnel_ok" == true ]] && (( TARGET_V4_OK > 0 && TARGET_V4_FAIL == 0 && TARGET_V6_FAIL > 0 )); then
    python3 -I policy.py set-fallback-family ipv4 || python3 -I policy.py next-port || true
    echo "同一会话跨两轮 IPv6 分流超时，IPv4 正常，自动收敛至 IPv4 出口。" >&2
else
    python3 -I policy.py next-port || true
    echo "同一会话跨两轮检测失败，原生网络正常，正在恢复 WARP。" >&2
fi
if ! systemctl restart "$unit"; then
    systemctl reset-failed "$unit" 2>/dev/null || true
    systemctl start "$unit" || { echo "分流服务重启后仍失败，请查看 journalctl -u $unit。" >&2; exit 1; }
fi
HEALTHCHECK
}

# 二进制路径取自已安装单元；文件写入目标目录后由调用方原子替换。
warp_unit_files() {
    local dest=$1 binary=$2
    cat > "$dest/$WARP_UNIT" <<UNIT
[Unit]
Description=Buds WARP domain split routing
After=network-online.target systemd-resolved.service
Wants=network-online.target
Requires=systemd-resolved.service
StartLimitIntervalSec=600
StartLimitBurst=5

[Service]
WorkingDirectory=$WARP_DIR
UMask=0077
ExecStartPre=/usr/bin/env bash $WARP_DIR/preflight
ExecStart=$binary run -c $WARP_DIR/config.json
ExecStartPost=/usr/bin/env bash $WARP_DIR/link-up
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
    cat > "$dest/$WARP_WATCH" <<UNIT
[Unit]
Description=Buds WARP tunnel watchdog
After=network-online.target

[Service]
Type=oneshot
WorkingDirectory=$WARP_DIR
UMask=0077
ExecStart=/usr/bin/env bash $WARP_DIR/healthcheck
UNIT
    cat > "$dest/$WARP_TIMER" <<UNIT
[Unit]
Description=Check the Buds WARP tunnel every few minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=5min
AccuracySec=30s
Unit=$WARP_WATCH

[Install]
WantedBy=timers.target
UNIT
}

# 看门狗单元位于托管目录，不在 systemd 搜索路径内；像主单元一样链接到 /etc/systemd/system 才能被加载。
# 只覆盖指向本项目文件的链接，同名的外部单元一律保留并报错。
warp_watch_links() {
    local name link
    for name in "$WARP_WATCH" "$WARP_TIMER"; do
        link="/etc/systemd/system/$name"
        if [[ ( -e "$link" || -L "$link" ) && ! "$link" -ef "$WARP_DIR/$name" ]]; then
            echo "$link 已被其他文件占用，请先检查。" >&2
            return 1
        fi
        [[ "$link" -ef "$WARP_DIR/$name" ]] || ln -sfn -- "$WARP_DIR/$name" "$link" || return 1
    done
}

# 已托管的安装：仅在定义变化时刷新服务、看门狗和定时器，并保持定时器启用。
warp_sync_units() (
    [[ -d "$WARP_DIR" && ! -L "$WARP_DIR" && -f "$WARP_DIR/.buds-managed" &&
        "$WARP_DIR/$WARP_UNIT" -ef "/etc/systemd/system/$WARP_UNIT" ]] || return 0
    local binary work file changed=false
    binary=$(warp_runtime_binary) || return 1
    umask 077
    work=$(mktemp -d "$WARP_DIR.units.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    warp_unit_files "$work" "$binary" || return 1
    for file in "$WARP_UNIT" "$WARP_WATCH" "$WARP_TIMER"; do
        if ! cmp -s "$work/$file" "$WARP_DIR/$file"; then
            mv -f -- "$work/$file" "$WARP_DIR/$file" || return 1
            changed=true
        fi
    done
    for file in "$WARP_WATCH" "$WARP_TIMER"; do
        [[ -e "/etc/systemd/system/$file" ]] || changed=true
    done
    warp_watch_links || return 1
    if [[ "$changed" == true || $(systemctl show -p NeedDaemonReload --value "$WARP_UNIT") == yes ]]; then
        systemctl daemon-reload || return 1
    fi
    if ! systemctl is-enabled --quiet "$WARP_UNIT"; then return 0; fi
    # 定时器随主服务启用；已启用但未运行（例如曾因缺少脚本而启动失败）时重新拉起。
    if systemctl enable "$WARP_DIR/$WARP_TIMER" >/dev/null 2>&1 &&
        systemctl start "$WARP_TIMER" >/dev/null 2>&1; then
        return 0
    fi
    echo "WARP 看门狗定时器未就绪，请检查 systemctl status $WARP_TIMER。" >&2
    return 1
)

warp_files() {
    local profile=$1 binary=$2 version=$3
    warp_domains > "$WARP_DIR/domains" || return 1
    warp_config "$profile" "$WARP_DIR/domains" "$version" > "$WARP_DIR/config.json" || return 1
    (cd "$WARP_DIR" && "$binary" check -c config.json) || return 1
    warp_prepare_policy || return 1
    warp_unit_files "$WARP_DIR" "$binary"
}

warp_check_stub() {
    awk '$1=="nameserver" {count++; if ($2!="127.0.0.53") other=1}
         END {exit !(count && !other)}' /etc/resolv.conf ||
        { echo "系统 DNS 必须仅使用 127.0.0.53；混用其他 nameserver 会绕过域名分流。" >&2; return 1; }
}

warp_check_routes() {
if ip link show dev buds-warp0 >/dev/null 2>&1; then
    echo "接口 buds-warp0 已被占用。" >&2
    exit 1
fi
python3 -I - <<'PY'
import ipaddress
import json
import subprocess
import sys
from pathlib import Path
ipv6_status = Path("/proc/sys/net/ipv6/conf/all/disable_ipv6")
for family, ranges in [("-4", ["198.18.240.0/30", "198.18.248.0/21"]),
                       ("-6", ["fd42:6275:6473::/126", "fd42:6275:6473:1::/96"])]:
    if family == "-6" and ipv6_status.is_file() and ipv6_status.read_text().strip() == "1":
        continue
    routes = json.loads(subprocess.check_output(["ip", "-j", family, "route", "show", "table", "all"]))
    for r in routes:
        dst = r.get("dst", "default")
        if dst != "default" and any(ipaddress.ip_network(dst, strict=False).overlaps(ipaddress.ip_network(n)) for n in ranges):
            sys.exit("虚拟地址与已有路由冲突：" + dst)
PY
}

warp_preflight_file() {
    printf '#!/usr/bin/env bash\nset -eu\n'
    declare -f warp_check_stub warp_check_routes
    cat <<'PREFLIGHT'
if ip link show dev buds-warp0 >/dev/null 2>&1 &&
    ! ip -o link show up dev buds-warp0 2>/dev/null | grep -q . &&
    ip -o -4 addr show dev buds-warp0 2>/dev/null | grep -q '198\.18\.240\.1/32'; then
    ip link delete dev buds-warp0 2>/dev/null || true
fi
warp_check_stub
warp_check_routes
python3 -I policy.py render base.json ../warp-domains . ../warp-gemini-family ../warp-egress-family
python3 -I policy.py resolve-endpoints config.json
python3 -I policy.py apply-port
if [[ -s domains ]]; then
    set -o pipefail
    LC_ALL=C SYSTEMD_COLORS=0 resolvectl --no-pager domain | python3 -I policy.py check-resolved domains
fi
PREFLIGHT
}

warp_requirements() {
    local tool failed=0
    has_systemd || { echo "此主机未运行 systemd；当前 WARP 路由需要 systemd 和 systemd-resolved。" >&2; return 1; }
    for tool in resolvectl ip python3 curl flock; do
        command -v "$tool" >/dev/null || { echo "缺少 $tool。" >&2; failed=1; }
    done
    [[ -c /dev/net/tun && -r /dev/net/tun && -w /dev/net/tun ]] ||
        { echo "无法访问 /dev/net/tun。容器需要宿主机映射 TUN 并授予 CAP_NET_ADMIN。" >&2; failed=1; }
    systemctl is-active --quiet systemd-resolved ||
        { echo "systemd-resolved 未运行。请先检查发行版的 DNS 管理方式。" >&2; failed=1; }
    if [[ "${1:-}" != before-dns ]] && ! warp_check_stub; then
        echo "静态公网 DNS 可用 buds hy2 warp dns-switch 迁移。其他 DNS 布局请按 README 配置。" >&2
        failed=1
    fi
    return "$failed"
}

warp_check_ephemeral_overlap() {
    local range_path="/proc/sys/net/ipv4/ip_local_port_range"
    local res_path="/proc/sys/net/ipv4/ip_local_reserved_ports"
    [[ -r "$range_path" && -r "$res_path" ]] || return 0
    python3 -I - "$range_path" "$res_path" <<'PY' || true
from pathlib import Path
import re
import sys

def parse_spans(text):
    spans = []
    for item in text.strip().split(","):
        item = item.strip()
        if not item:
            continue
        m = re.fullmatch(r"([0-9]{1,5})(?:-([0-9]{1,5}))?", item)
        if m:
            lo, hi = int(m[1]), int(m[2] or m[1])
            if 1 <= lo <= hi <= 65535:
                spans.append((lo, hi))
    spans.sort()
    merged = []
    for lo, hi in spans:
        if merged and lo <= merged[-1][1] + 1:
            merged[-1] = (merged[-1][0], max(merged[-1][1], hi))
        else:
            merged.append((lo, hi))
    return merged

parts = Path(sys.argv[1]).read_text(encoding="utf-8", errors="ignore").split()
if len(parts) != 2:
    sys.exit(0)
lo, hi = int(parts[0]), int(parts[1])
spans = parse_spans(Path(sys.argv[2]).read_text(encoding="utf-8", errors="ignore"))
max_hole = max((min(e, hi) - max(s, lo) + 1 for s, e in spans if s <= hi and e >= lo), default=0)
if max_hole > 64:
    print(f"警告：系统临时端口范围 ({lo}-{hi}) 与跳跃保留端口存在大段重叠（最大连续重叠 {max_hole} 端口），易导致源端口扎堆与分流超时；请运行 buds hy2 warp repair 修复。", file=sys.stderr)
PY
}

warp_doctor() (
    local detected profile binary version work failed=0
    warp_requirements || failed=1
    warp_check_ephemeral_overlap
    if [[ -f "$WARP_DIR/.buds-managed" ]] && systemctl is-active --quiet "$WARP_UNIT"; then
        warp_runtime_binary || return 1
        echo "WARP 服务已运行。可使用 buds hy2 warp check 检查实际出口。"
        return "$failed"
    fi
    detected=$(warp_find_binary) || failed=1
    profile=$(warp_resolve_profile "${1:-}") || failed=1
    [[ -z "$detected" ]] || printf '已找到 sing-box：%s\n' "$detected"
    [[ -z "$profile" ]] || printf '已找到 WARP 配置：%s\n' "$profile"
    if command -v ip >/dev/null && command -v python3 >/dev/null; then
        warp_check_routes || failed=1
    fi
    if [[ -n "$detected" && -n "$profile" ]] && command -v python3 >/dev/null; then
        read -r binary version <<< "$detected"
        umask 077
        work=$(mktemp -d) || return 1
        trap 'rm -rf -- "$work"' EXIT
        if warp_domains > "$work/default-domains" &&
            warp_config "$profile" "$work/default-domains" "$version" > "$work/base.json" &&
            python3 -I -c "$(warp_policy_tool)" render "$work/base.json" "$WARP_LIST" "$work" "$WARP_GEMINI_FAMILY" "$WARP_EGRESS_FAMILY" &&
            (cd "$work" && "$binary" check -c config.json); then
            echo "配置校验通过。"
        else
            failed=1
        fi
    fi
    if (( !failed )); then echo "启用前检查通过。"; fi
    return "$failed"
)

warp_domain_selected() {
    awk -v host="$1" '{for (i=1; i<=NF; i++) {
        suffix="." $i
        if (host==$i || (length(host)>length(suffix) && substr(host,length(host)-length(suffix)+1)==suffix)) found=1
    }} END {exit !found}' "$WARP_DIR/domains"
}

warp_verify() {
    python3 -I - "$WARP_DIR/domains" <<'PY' || return 1
import ipaddress
import json
import socket
import subprocess
import sys
nets = [ipaddress.ip_network(n) for n in ("198.18.248.0/21", "fd42:6275:6473:1::/96")]
with open(sys.argv[1], encoding="utf-8") as source:
    domains = set(source.read().split())
def matches(host):
    return any(host == d or host.endswith("." + d) for d in domains)
probes = ["play.google.com", "scholar.google.com", "www.youtube.com", "gemini.google.com",
          "chatgpt.com", "claude.ai"]
hosts = [h for h in probes if matches(h)]
if domains and not hosts:
    hosts.append(min(domains))
for host in dict.fromkeys(hosts + ["github.com", "x.com"]):
    split = matches(host)
    ips = {r[4][0] for r in socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)}
    if not ips or any(any(ipaddress.ip_address(ip) in n for n in nets) != split for ip in ips):
        sys.exit(host + " 的系统解析结果与分流策略不符")
    reachable = []
    for ip in sorted(ips):
        result = subprocess.run(["ip", "-j", "route", "get", ip], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if result.returncode and not split:
            continue
        result.check_returncode()
        route = json.loads(result.stdout)[0]
        if (route.get("dev") == "buds-warp0") != split:
            sys.exit(host + " 的内核出口与分流策略不符：" + ip)
        reachable.append(ip)
    if not reachable:
        sys.exit(host + " 没有可用的内核路由")
    print(host, "→", "buds-warp0" if split else "原有出口", ", ".join(reachable))
PY
    if [[ "${1:-}" != routes-only ]] && warp_domain_selected www.google.com; then
        curl -q --noproxy '*' -fsS --max-time 15 -o /dev/null https://www.google.com/generate_204 ||
            { echo "Google HTTPS 连通测试失败。" >&2; return 1; }
    fi
}

warp_target_check() {
    local host family code rc result=0 records ip endpoint path expect label
    local v4_ok=0 v4_fail=0 v6_ok=0 v6_fail=0
    local -a targets=()
    for host in www.google.com www.youtube.com; do
        warp_domain_selected "$host" && targets+=("$host|/generate_204|^204$|HTTPS 204")
    done
    if (( ${#targets[@]} == 0 )); then
        for host in aistudio.google.com chatgpt.com claude.ai; do
            if warp_domain_selected "$host"; then
                targets+=("$host|/|^([23][0-9][0-9])$|HTTPS 连通")
                break
            fi
        done
    fi
    local spec
    for spec in ${targets[@]+"${targets[@]}"}; do
        IFS='|' read -r host path expect label <<< "$spec"
        records=$(python3 -I - "$host" <<'PY'
import ipaddress
import socket
import sys
nets = [ipaddress.ip_network(c) for c in ("198.18.248.0/21", "fd42:6275:6473:1::/96")]
addresses = sorted({row[4][0] for row in socket.getaddrinfo(sys.argv[1], 443, type=socket.SOCK_STREAM)})
for address in addresses:
    ip = ipaddress.ip_address(address)
    if not any(ip in net for net in nets):
        sys.exit("系统解析绕过 WARP：" + address)
    print(ip.version, address)
PY
        ) && [[ -n "$records" ]] || { echo "$host DNS 查询失败。" >&2; result=1; continue; }
        while read -r family ip; do
            endpoint=$ip
            [[ "$family" == 6 ]] && endpoint="[$ip]"
            local attempt first_note=""
            for attempt in 1 2; do
                rc=0
                code=$(curl -q --noproxy '*' "-$family" --resolve "$host:443:$endpoint" \
                        -sS --connect-timeout 5 --max-time 8 -o /dev/null -w '%{http_code} %{time_total}' \
                        "https://${host}${path}" 2>/dev/null) || rc=$?
                if (( rc == 0 )) && [[ "${code%% *}" =~ $expect ]]; then
                    if [[ "$family" == 6 ]]; then v6_ok=$((v6_ok + 1)); else v4_ok=$((v4_ok + 1)); fi
                    if [[ "$attempt" == 1 ]]; then
                        echo "$host IPv$family $label（首次成功，耗时 ${code#* } 秒）"
                    else
                        echo "$host IPv$family $label（${first_note:-首次失败}后第 2 次重试成功，耗时 ${code#* } 秒）"
                    fi
                    break
                fi
                [[ "$rc" != 28 ]] || first_note="首次超时"
                if [[ "$attempt" == 1 ]]; then
                    echo "$host IPv$family 业务探测失败（第 1 次${first_note:+超时}，HTTP 和耗时：${code:-000}），准备复测…" >&2
                else
                    echo "$host IPv$family 业务探测失败（连续 2 次失败，HTTP 和耗时：${code:-000}），请核对该地址族的分流出口。" >&2
                    if [[ "$family" == 6 ]]; then v6_fail=$((v6_fail + 1)); else v4_fail=$((v4_fail + 1)); fi
                    result=1
                fi
            done
        done <<< "$records"
    done
    if [[ -n "${WARP_TARGET_REPORT:-}" ]]; then
        printf '%s %s %s %s\n' "$v4_ok" "$v4_fail" "$v6_ok" "$v6_fail" > "$WARP_TARGET_REPORT" 2>/dev/null || true
    fi
    return "$result"
}

warp_remove() {
    [[ -d "$WARP_DIR" ]] || return 0
    [[ ! -L "$WARP_DIR" && -f "$WARP_DIR/.buds-managed" ]] ||
        { echo "目录缺少 buds 管理标记，已保留：$WARP_DIR" >&2; return 1; }
    if [[ "$WARP_DIR/$WARP_UNIT" -ef "/etc/systemd/system/$WARP_UNIT" ]]; then
        if [[ "/etc/systemd/system/$WARP_TIMER" -ef "$WARP_DIR/$WARP_TIMER" ]]; then
            systemctl disable --now "$WARP_TIMER" >/dev/null 2>&1 || return 1
        fi
        systemctl stop "$WARP_UNIT" && systemctl disable "$WARP_UNIT" || return 1
    elif [[ $(systemctl show -p LoadState --value "$WARP_UNIT") != not-found ]]; then
        echo "检测到同名系统服务，已保留配置，请检查 $WARP_UNIT。" >&2
        return 1
    fi
    local name link
    for name in "$WARP_WATCH" "$WARP_TIMER"; do
        link="/etc/systemd/system/$name"
        if [[ "$link" -ef "$WARP_DIR/$name" ]]; then rm -f -- "$link" || return 1; fi
    done
    rm -f -- /run/buds-warp-watch.failure || return 1
    rm -f -- "$WARP_DIR"/{domains,config.json,base.json,policy.py,preflight,link-up,healthcheck,fakeip.db,fallback-port,fallback-family} \
        "$WARP_DIR/$WARP_UNIT" "$WARP_DIR/$WARP_WATCH" "$WARP_DIR/$WARP_TIMER" || return 1
    rm -f -- "$WARP_DIR/.buds-managed" || return 1
    if ! rmdir -- "$WARP_DIR"; then
        touch "$WARP_DIR/.buds-managed"
        return 1
    fi
    systemctl daemon-reload
}

warp_tunnel_probe() {
    [[ -s "$WARP_DIR/domains" ]] || return 0
    local trace
    if trace=$(curl -q --noproxy '*' --resolve one.one.one.one:443:198.18.240.3 \
        -fsS --max-time 15 https://one.one.one.one/cdn-cgi/trace) &&
        tr -d '\r' <<< "$trace" | grep -Eq '^warp=(on|plus)$'; then
        printf 'WARP 隧道 HTTPS 出口验证通过。'
        awk -F= '/^loc=[A-Z][A-Z]\r?$/ {sub(/\r$/, "", $2); printf " 地区 %s（Cloudflare）", $2} END {print ""}' <<< "$trace"
        return 0
    fi
    echo "无法通过 WARP 隧道确认 Cloudflare 出口，请检查 WireGuard 配置和 UDP 连通性。" >&2
    echo "可用 buds hy2 warp status 查日志；维护时段可选 B → 4 → 9修复。" >&2
    return 1
}

warp_gemini_check() {
    warp_domain_selected gemini.google.com || return 5
    python3 -I - "$WARP_GEMINI_FAMILY" <<'PY'
import ipaddress
import re
import socket
import subprocess
import sys
import time
from pathlib import Path

path = Path(sys.argv[1])
selected = path.read_text().strip() if path.is_file() else "auto"
nets = [ipaddress.ip_network(c) for c in ("198.18.248.0/21", "fd42:6275:6473:1::/96")]
try:
    rows = socket.getaddrinfo("gemini.google.com", 443, type=socket.SOCK_STREAM)
except OSError as exc:
    sys.exit(f"Gemini 系统解析失败：{exc}")
available = {row[0] for row in rows}
resolved_ips = sorted({row[4][0] for row in rows})
bypassed = [ip for ip in resolved_ips if not any(ipaddress.ip_address(ip) in n for n in nets)]
failed = False
attempted = False
region_unknown = False
region_mismatch = False
if bypassed:
    print(f"Gemini 系统解析绕过 WARP（返回真实地址 {', '.join(bypassed)}），请检查 127.0.0.53 存根与域名清单。", file=sys.stderr)
    failed = True
for family in ("4", "6"):
    af = socket.AF_INET if family == "4" else socket.AF_INET6
    if selected in ("ipv4", "ipv6") and selected != "ipv" + family:
        print(f"Gemini IPv{family} 入口：策略已固定为 {selected.upper()}，未启用该地址族。")
        continue
    if af not in available:
        print(f"Gemini IPv{family} 入口：当前系统或隧道未发布 IPv{family} 虚拟地址。")
        continue
    attempted = True
    first_timeout = False
    for attempt in (1, 2):
        start = time.monotonic()
        result = subprocess.run(["curl", "-q", "-" + family, "--noproxy", "*", "-sS",
                                 "--max-time", "10", "--max-filesize", "4194304",
                                 "-H", "Accept-Language: en-US,en", "-w", "\n%{http_code}",
                                 "https://gemini.google.com/app"],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        page, _, status = result.stdout.rpartition(b"\n")
        elapsed = time.monotonic() - start
        http_str = status.decode(errors="replace") or "000"
        if not result.returncode and status[:1] in (b"2", b"3"):
            note = "首次超时后重试成功" if attempt == 2 and first_timeout else (f"第{attempt}次成功")
            region = sorted(set(re.findall(rb'\[1,null,null,\d+,\d+,"([A-Z]{3})"', page)))
            code = ", ".join(tag.decode("ascii") for tag in region) or "未知"
            if status[:1] != b"2" or len(region) != 1:
                region_unknown = True
                verdict = "地区未知"
            elif region == [b"USA"]:
                verdict = "地区符合"
            else:
                region_mismatch = True
                verdict = "地区异常"
            print(f"Gemini IPv{family} 入口：HTTP {http_str}（{note}，{elapsed:.1f} 秒）· 未登录页面地区标记 {code} · {verdict}（预期 USA）")
            break
        if result.returncode == 28:
            first_timeout = True
            state = "超时"
        else:
            state = f"curl={result.returncode}"
        print(f"Gemini IPv{family} 第{attempt}次失败：HTTP {http_str}，{state}，{elapsed:.1f} 秒")
    else:
        print(f"Gemini IPv{family} 入口：连续 2 次请求失败。")
        failed = True
print("说明：以上为未登录页面检测结果；账号登录态与地区权益请在真实会话中确认。")
if failed:
    sys.exit(1)
if not attempted:
    sys.exit(4)
if region_mismatch:
    sys.exit(2)
if region_unknown:
    sys.exit(3)
sys.exit(0)
PY
}

warp_trace() {
    local host result reported split failed=0
    local hosts=(www.cloudflare.com)
    if warp_domain_selected chatgpt.com; then hosts+=(chatgpt.com); fi
    for host in "${hosts[@]}"; do
        split=false
        if warp_domain_selected "$host"; then split=true; fi
        if result=$(curl -q --noproxy '*' -fsS --max-time 8 "https://$host/cdn-cgi/trace") &&
            grep -q '^warp=' <<< "$result"; then
            printf '%s  ' "$host"
            awk -F= '/^(ip|loc|warp)=/ {printf "%s ", $0} END {print ""}' <<< "$result"
            reported=$(sed -n 's/^warp=//p' <<< "$result" | tr -d '\r')
            if [[ "$split" == true && "$reported" == off ]] ||
                [[ "$split" == false && "$reported" != off ]]; then
                echo "出口标记与预期不符，请检查 WARP 配置和 VPS 原有默认出口。" >&2
                failed=1
            fi
        else
            printf '%s 未返回出口诊断信息。\n' "$host"
        fi
    done
    return "$failed"
}

warp_manage() (
    local action=${1:-status} profile=${2:-} detected binary version
    if [[ "$action" == status ]]; then
        if [[ ! -d "$WARP_DIR" ]]; then echo "WARP 分流未启用。"; return 0; fi
        systemctl status "$WARP_UNIT" --no-pager
        return
    fi
    if [[ "$action" == domains || "$action" == gemini-family || "$action" == egress-family ]]; then
        shift
        exec 9>/run/buds-warp-split.lock && flock -x 9 || return 1
        if [[ "$action" == gemini-family || "$action" == egress-family ]]; then
            warp_edit_domains "$action" "$@"
            return
        fi
        warp_edit_domains "$@"
        return
    fi
    if [[ "$action" == doctor ]]; then warp_doctor "$profile"; return; fi
    has_systemd || { echo "WARP 分流需要 systemd 和 systemd-resolved。"; return 1; }
    exec 9>/run/buds-warp-split.lock || return 1
    flock -x 9 || return 1
    case "$action" in
        setup)
            [[ -z "$profile" || "$profile" == --new-profile || "$profile" == --managed-core ]] || return 2
            warp_setup "$profile"; return ;;
        dns-switch)
            [[ ! -d "$WARP_DIR" ]] || { echo "请先运行 buds hy2 warp disable。" >&2; return 1; }
            warp_dns_switch; return ;;
        dns-restore)
            [[ ! -d "$WARP_DIR" ]] || { echo "请先运行 buds hy2 warp disable。" >&2; return 1; }
            warp_dns_restore; return ;;
        disable) warp_remove && echo "WARP 分流已关闭。" ; return ;;
        refresh)
            [[ -d "$WARP_DIR" && ! -L "$WARP_DIR" && -f "$WARP_DIR/.buds-managed" &&
                "$WARP_DIR/$WARP_UNIT" -ef "/etc/systemd/system/$WARP_UNIT" ]] ||
                { echo "无法确认托管服务归属。" >&2; return 1; }
            warp_prepare_policy files-only || return 1
            echo "已刷新启动与巡检脚本，下一次调用时生效。" ; return ;;
        check|repair)
            [[ -d "$WARP_DIR" ]] || { echo "WARP 分流未启用。" >&2; return 1; }
            if [[ "$action" == repair ]]; then
                [[ -f "$WARP_DIR/.buds-managed" && ! -L "$WARP_DIR" &&
                    "$WARP_DIR/$WARP_UNIT" -ef "/etc/systemd/system/$WARP_UNIT" ]] ||
                    { echo "无法确认 WARP 服务归属，已停止修复。" >&2; return 1; }
                warp_prepare_policy || return 1
                if [[ -f "$CONFIG_FILE" ]] && command -v python3 >/dev/null 2>&1; then
                    nodes_tool reserve-ports >/dev/null 2>&1 || true
                fi
            fi
            # 服务未运行（含重启限额停住）：清除状态后启动，启动过程由 link-up 验证隧道。
            if ! systemctl is-active --quiet "$WARP_UNIT"; then
                [[ "$action" == repair ]] || { echo "WARP 服务未运行。B → 4 → 9可修复。" >&2; return 1; }
                systemctl reset-failed "$WARP_UNIT" 2>/dev/null || true
                systemctl start "$WARP_UNIT" || {
                    echo "WARP 服务启动失败。请用 buds hy2 warp status 查看状态和启动日志。" >&2
                    return 1
                }
            elif [[ "$action" == repair && -f "$WARP_DIR/base.json" ]] && grep -Fq '"endpoints"' "$WARP_DIR/base.json" 2>/dev/null; then
                # 若脚本升级后双栈选路规则与当前运行中的 config.json 不一致，先平滑重载使新选路规则生效。
                local render_tmp
                render_tmp=$(mktemp -d "${WARP_DIR}.check.XXXXXX" 2>/dev/null || echo "")
                if [[ -n "$render_tmp" ]]; then
                    if python3 -I "$WARP_DIR/policy.py" render "$WARP_DIR/base.json" "$WARP_LIST" "$render_tmp" "$WARP_GEMINI_FAMILY" "$WARP_EGRESS_FAMILY" 2>/dev/null &&
                        ! python3 -I "$WARP_DIR/policy.py" same-rules "$render_tmp/config.json" "$WARP_DIR/config.json" 2>/dev/null; then
                        echo "检测到分流选路规则已升级，正在重载 WARP 使新版双栈策略生效…"
                        systemctl restart "$WARP_UNIT" || { rm -rf -- "$render_tmp"; return 1; }
                    fi
                    rm -rf -- "$render_tmp"
                fi
            fi
            if [[ -s "$WARP_DIR/domains" ]] && ! grep -Fq '"198.18.240.3/32"' "$WARP_DIR/config.json"; then
                if [[ "$action" == check ]]; then
                    echo "旧配置缺少出口探针。请在维护时段选择 B → 4 → 9更新并验证。" >&2
                    return 1
                fi
                systemctl restart "$WARP_UNIT" || return 1
                grep -Fq '"198.18.240.3/32"' "$WARP_DIR/config.json" ||
                    { echo "重载后仍缺少探针，请核对托管配置。" >&2; return 1; }
            fi
            local failed=0 st_tunnel="通过" st_routes="通过" st_trace="通过" st_target="通过" st_gemini="跳过"
            local rep_file="" v4_ok=0 v4_fail=0 v6_ok=0 v6_fail=0 healed_note=""
            if ! warp_tunnel_probe; then
                if [[ "$action" == repair ]]; then
                    sleep 2
                    if ! warp_tunnel_probe; then
                        echo "两次 WARP 探测失败，按修复请求切换备用端口并重新握手。" >&2
                        (cd "$WARP_DIR" && python3 -I policy.py next-port) || return 1
                        systemctl restart "$WARP_UNIT" && warp_tunnel_probe || return 1
                        healed_note="已轮换端口并重建会话"
                    fi
                else
                    failed=1; st_tunnel="失败"
                fi
            fi
            if ! warp_verify routes-only; then
                if [[ "$action" == repair && -f "$WARP_DIR/link-up" ]]; then
                    echo "检测到内核路由或 systemd-resolved 路由域缺失，正在无中断重挂载分流路由…" >&2
                    (cd "$WARP_DIR" && bash link-up) >/dev/null 2>&1 || systemctl restart "$WARP_UNIT" || true
                    warp_verify routes-only || { failed=1; st_routes="失败"; }
                    [[ "$st_routes" == "通过" ]] && healed_note="${healed_note:+$healed_note；}已自动修复系统路由与解析域"
                else
                    failed=1; st_routes="失败"
                fi
            fi
            warp_trace || { failed=1; st_trace="失败"; }
            rep_file=$(mktemp "${WARP_DIR}.target.XXXXXX" 2>/dev/null || echo "")
            if ! WARP_TARGET_REPORT="$rep_file" warp_target_check; then
                if [[ -n "$rep_file" && -f "$rep_file" ]]; then
                    read -r v4_ok v4_fail v6_ok v6_fail < "$rep_file" || true
                fi
                if [[ "$action" == repair ]]; then
                    echo "检测到目标业务分流异常，正在自动轮换 WARP 端口并重建会话复测…" >&2
                    (cd "$WARP_DIR" && python3 -I policy.py next-port) || true
                    if systemctl restart "$WARP_UNIT"; then
                        resolvectl flush-caches 2>/dev/null || true
                        v4_ok=0; v4_fail=0; v6_ok=0; v6_fail=0
                        if WARP_TARGET_REPORT="$rep_file" warp_target_check; then
                            healed_note="${healed_note:+$healed_note；}已重建会话恢复双栈业务连通"
                        else
                            if [[ -n "$rep_file" && -f "$rep_file" ]]; then
                                read -r v4_ok v4_fail v6_ok v6_fail < "$rep_file" || true
                            fi
                            local target_fam=""
                            if (( v6_ok > 0 && v6_fail == 0 && v4_fail > 0 )); then
                                target_fam="ipv6"
                            elif (( v4_ok > 0 && v4_fail == 0 && v6_fail > 0 )); then
                                target_fam="ipv4"
                            fi
                            if [[ -n "$target_fam" ]] && (cd "$WARP_DIR" && python3 -I policy.py set-fallback-family "$target_fam") &&
                                systemctl restart "$WARP_UNIT"; then
                                resolvectl flush-caches 2>/dev/null || true
                                echo "检测到当前 WARP 隧道单栈阻塞，已自动将分流收敛至健康的 ${target_fam^^} 出口并复测…" >&2
                                if WARP_TARGET_REPORT="$rep_file" warp_target_check; then
                                    st_routes="通过"; st_trace="通过"
                                    warp_verify routes-only >/dev/null 2>&1 || { failed=1; st_routes="失败"; }
                                    warp_trace >/dev/null 2>&1 || { failed=1; st_trace="失败"; }
                                    healed_note="${healed_note:+$healed_note；}已自动收敛至健康 ${target_fam^^} 出口"
                                else
                                    failed=1; st_target="失败"
                                fi
                            else
                                failed=1; st_target="失败"
                            fi
                        fi
                    else
                        failed=1; st_target="失败"
                    fi
                else
                    failed=1; st_target="失败"
                fi
            fi
            [[ -z "$rep_file" ]] || rm -f -- "$rep_file"
            warp_check_ephemeral_overlap
            if [[ -s "$WARP_DIR/domains" ]]; then
                local gemini_rc=0 network_failed="$failed"
                warp_gemini_check || gemini_rc=$?
                case "$gemini_rc" in
                    0) st_gemini="通过（地区符合 USA）" ;;
                    2) st_gemini="地区异常（预期 USA）"; failed=1 ;;
                    3) st_gemini="地区未知"; failed=1 ;;
                    4) st_gemini="未完成检查（无可测地址）"; failed=1 ;;
                    5) st_gemini="跳过（未启用分流）" ;;
                    *) st_gemini="连接或选路失败"; failed=1 ;;
                esac
                printf '诊断汇总 → WARP隧道:%s · 系统选路:%s · 原生对照:%s · Google/YouTube:%s · Gemini:%s\n' \
                    "$st_tunnel" "$st_routes" "$st_trace" "$st_target" "$st_gemini"
                if (( failed == 0 )); then
                    if [[ -n "$healed_note" ]]; then
                        echo "✔ 自愈修复已完成（${healed_note}），所有启用分流出口均已连通。"
                    else
                        echo "分流规则和抽查的出口连通（如需验证真实 HY2 节点握手与分流，可运行 buds hy2 verify）。"
                    fi
                elif (( network_failed == 0 && gemini_rc >= 2 && gemini_rc <= 4 )); then
                    echo "网络探测通过，Gemini 地区检查未通过。请按上方地址族和页面结果核对。" >&2
                elif [[ "$action" == repair ]]; then
                    echo "自动修复已尝试重建会话与切换出口，但仍有环节异常（见上方分段定位）；请检查宿主机 UDP 出站或用 buds hy2 warp setup --new-profile 更换凭据。" >&2
                else
                    echo "部分环节异常（见上方分段结果），检测模式未重启运行中服务；可执行 buds hy2 warp repair（或 B → 4 → 9）自动自愈修复。" >&2
                fi
            else
                echo "域名清单为空，当前流量使用原有出口。"
            fi
            return "$failed" ;;
        enable) ;;
        *) echo "用法：buds hy2 warp {doctor|setup [--new-profile|--managed-core]|dns-switch|dns-restore|enable [配置路径]|status|check|refresh|repair|disable|domains|gemini-family [auto|ipv4|ipv6]|egress-family [auto|ipv4|ipv6]}"; return 2 ;;
    esac
    if [[ -d "$WARP_DIR" ]]; then
        systemctl is-active --quiet "$WARP_UNIT" && { echo "WARP 分流已启用。"; return 0; }
        echo "已有未运行的分流配置，请检查 status，或 disable 后重试。"; return 1
    fi
    warp_requirements || return 1
    [[ $(systemctl show -p LoadState --value "$WARP_UNIT") == not-found ]] ||
        { echo "$WARP_UNIT 已被占用。"; return 1; }
    detected=$(warp_find_binary) && profile=$(warp_resolve_profile "$profile") || return 1
    read -r binary version <<< "$detected"
    umask 077
    mkdir -p "$(dirname "$WARP_DIR")" && mkdir "$WARP_DIR" || return 1
    touch "$WARP_DIR/.buds-managed" || { rmdir "$WARP_DIR"; return 1; }
    trap 'rc=$?; if ((rc)); then warp_remove || echo "清理未完成，请运行 buds hy2 warp disable。" >&2; fi' EXIT
    # A missing setting on an existing deployment means legacy auto. Set the
    # default only on first enable, preserving any explicitly selected family.
    if [[ ! -e "$WARP_EGRESS_FAMILY" ]]; then
        printf 'ipv4\n' > "$WARP_EGRESS_FAMILY" || return 1
    fi
    warp_files "$profile" "$binary" "$version" || return 1
    warp_watch_links || return 1
    if ! systemctl enable "$WARP_DIR/$WARP_UNIT" "$WARP_DIR/$WARP_TIMER" || ! systemctl start "$WARP_UNIT"; then
        echo "WARP 服务启动失败。正在撤销本次启用，可用 journalctl -u $WARP_UNIT 查看原因。" >&2
        return 1
    fi
    systemctl start "$WARP_TIMER" >/dev/null 2>&1 ||
        echo "WARP 看门狗定时器未启动，可运行 systemctl start $WARP_TIMER。" >&2
    if ! { warp_verify && warp_tunnel_probe && warp_trace; }; then
        echo "选路或出口验证失败，正在撤销本次启用。" >&2
        return 1
    fi
    echo "WARP 分流已启用，当前清单选路检查通过。"
)

nodes_source() {
    cat <<'PY'
import argparse
import getpass
import grp
import ipaddress
import json
import os
import pwd
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path


BASE = Path(sys.argv[1])
PRIMARY_LISTEN, PRIMARY_PUBLIC, PRIMARY_DOMAIN = sys.argv[2:5]
ROOT = BASE / "nodes"
UNITS = Path("/etc/systemd/system")
CORE = "/usr/local/bin/hysteria"
NODE_NAME = re.compile(r"[a-z0-9][a-z0-9_-]{0,30}")
FIREWALL_PREFIX = "buds-hy2-node-"
SYSCTL_KEY = "net.ipv4.ip_local_reserved_ports"
PORT_RANGE_KEY = "net.ipv4.ip_local_port_range"
SYSCTL_FILE = Path("/etc/sysctl.d/99-buds-hy2-reserved-ports.conf")


def run(*args, check=True):
    return subprocess.run(args, check=check, universal_newlines=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=40, env={**os.environ, "LC_ALL": "C"})


def active(unit):
    return run("systemctl", "is-active", "--quiet", unit, check=False).returncode == 0


def ports(text):
    found = re.fullmatch(r"([0-9]{1,5})(?:[-:]([0-9]{1,5}))?", text)
    if found:
        start = int(found[1])
        end = int(found[2] or found[1])
        if 1 <= start <= end <= 65535:
            return start, end
    raise ValueError(f"无效 UDP 端口或范围：{text}")


def port_text(span):
    return str(span[0]) if span[0] == span[1] else f"{span[0]}-{span[1]}"


def node_name(value):
    if not NODE_NAME.fullmatch(value) or value == "main":
        raise ValueError("节点名称须使用 1–31 位小写字母、数字、下划线或短横线，main 为主节点。")
    return value


def domain_name(value):
    try:
        value = value.rstrip(".").encode("idna").decode("ascii").lower()
    except UnicodeError:
        raise ValueError("请输入有效域名或 IPv4 地址。") from None
    try:
        address = ipaddress.ip_address(value)
        if address.version == 4:
            return str(address)
        raise ValueError("此入口请为 IPv6 主机填入域名。")
    except ValueError:
        if ":" in value:
            raise ValueError("此入口请为 IPv6 主机填入域名。")
    labels = value.split(".")
    if (len(value) > 253 or len(labels) < 2 or labels[-1].isdigit() or
            any(not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in labels)):
        raise ValueError("请输入有效域名或 IPv4 地址。")
    return value


def masquerade_url(value):
    from urllib.parse import urlsplit
    url = urlsplit(value)
    if (len(value) > 2048 or any(ch.isspace() or ord(ch) < 32 for ch in value)
            or url.scheme != "https" or not url.hostname or url.username is not None
            or url.password is not None or url.fragment):
        raise ValueError("请输入完整 HTTPS 网址，例如 https://www.example.org/，请去掉用户名、密码和 # 片段。")
    domain_name(url.hostname)
    if url.port == 0:
        raise ValueError("网址端口须为 1–65535。")
    return value


def unit_name(name):
    if name == "main":
        return "hysteria-server.service"
    return f"buds-hy2-node-{name}.service"


def load_node(path):
    if ROOT.is_symlink() or path.is_symlink() or not (path / "node.json").is_file():
        raise ValueError(f"找不到托管节点 {path.name}。")
    data = json.loads((path / "node.json").read_text())
    if data.get("name") != path.name:
        raise ValueError(f"节点记录与目录不匹配：{path.name}")
    return data


def nodes():
    if ROOT.is_symlink():
        raise ValueError("节点目录不能是符号链接。")
    if ROOT.is_dir():
        for path in sorted(ROOT.iterdir()):
            if path.is_dir() and NODE_NAME.fullmatch(path.name):
                yield load_node(path)


def listeners():
    for line in run("ss", "-H", "-uanp").stdout.splitlines():
        fields = line.split()
        if len(fields) >= 5:
            port = fields[3].rsplit(":", 1)[-1]
            if port.isdigit():
                yield int(port), set(re.findall(r"\bpid=([0-9]+)", line))


def nft_ports(value):
    if isinstance(value, int):
        yield value, value
    elif isinstance(value, dict) and "range" in value and len(value["range"]) == 2:
        if all(isinstance(n, int) for n in value["range"]):
            yield tuple(value["range"])
    elif isinstance(value, dict) and "set" in value:
        for item in value["set"]:
            yield from nft_ports(item)


def udp_redirects():
    if shutil.which("nft"):
        result = run("nft", "-j", "list", "ruleset", check=False)
        if result.returncode == 0:
            for item in json.loads(result.stdout).get("nftables", []):
                rule = item.get("rule", {})
                expressions = rule.get("expr", [])
                if not any("redirect" in expr or "dnat" in expr for expr in expressions):
                    continue
                for expr in expressions:
                    match = expr.get("match", {})
                    if match.get("op") in ("==", "in") and match.get("left", {}).get("payload") == {
                            "protocol": "udp", "field": "dport"}:
                        for span in nft_ports(match.get("right")):
                            yield span, rule.get("table", "")
    for command in ("iptables-save", "ip6tables-save"):
        if shutil.which(command):
            result = run(command, "-t", "nat", check=False)
            for line in result.stdout.splitlines():
                if " -p udp " not in line:
                    continue
                target = re.search(r" -j (DNAT|REDIRECT|HYSTERIA-PR-[a-f0-9]+)(?: |$)", line)
                match = re.search(r" --dports? ([0-9:,]+)(?: |$)", line)
                if target and match and " ! --dport" not in line:
                    for span in match[1].split(","):
                        first, separator, last = span.partition(":")
                        yield ports(f"{first or 1}-{last or 65535}" if separator else first), target[1]


def port_conflicts(name):
    if not (BASE / "config.yaml").is_file():
        raise ValueError("请先配置主节点，再新增节点。")
    primary = PRIMARY_LISTEN.partition("#")[0].strip() or "443"
    configured_public = PRIMARY_PUBLIC.partition("#")[0].strip() or primary
    reserves = [] if name == "main" else [(ports(p), "主节点监听范围") for p in primary.split(",")]
    public = [] if name == "main" else [(ports(p), "主节点公网范围") for p in configured_public.split(",")]
    own_span = ports(primary) if name == "main" else None
    for node in nodes():
        if node["name"] != name:
            reserves.append((ports(node["ports"]), node["name"]))
            public.append((ports(node["public_ports"]), node["name"]))
        else:
            own_span = ports(node["ports"])

    own_pid = run("systemctl", "show", unit_name(name), "-p", "MainPID", "--value", check=False).stdout.strip()
    owner_map = {}
    for line in run("ss", "-H", "-uanp", check=False).stdout.splitlines():
        fields = line.split()
        if len(fields) >= 5 and fields[3].rsplit(":", 1)[-1].isdigit():
            p = int(fields[3].rsplit(":", 1)[-1])
            procs = sorted(set(re.findall(r'\("([^"]+)"', line)))
            if procs:
                owner_map[p] = "/".join(procs)
    for port, pids in listeners():
        if not own_pid or own_pid == "0" or pids != {own_pid}:
            proc = owner_map.get(port, "")
            if port == 443 and proc and proc != "hysteria":
                desc = f"已监听 UDP 443（{proc}，可能启用了 HTTP/3）"
            elif proc:
                desc = f"已监听 UDP {port}（{proc}）"
            else:
                desc = f"已监听 UDP {port}"
            reserves.append(((port, port), desc))
    for span, table in udp_redirects():
        if (own_span and re.fullmatch(r"hysteria_[a-f0-9]{8}|HYSTERIA-PR-[a-f0-9]{8}", table) and
                own_span[0] < span[0] <= span[1] <= own_span[1]):
            continue
        reserves.append((span, "现有 UDP 转发规则"))
    return reserves, public


def overlaps(span, other):
    return span[0] <= other[1] and other[0] <= span[1]


def port_guide(reservations):
    first, last = 20000, 60999
    free = []
    for (start, end), _ in sorted(reservations + [((last + 1, last + 1), "")]):
        if first < start and first <= last:
            free.append((first, min(last, start - 1)))
        first = max(first, end + 1)
    print("UDP 端口可填 1–65535。单端口示例 24443；连续跳跃示例 40000-40031（也可用冒号）。")
    print("自动分配可填 auto；auto:32 表示自动选 32 个连续端口。")
    print("本机当前可选高位范围（最多列出五段）：" + ("、".join(port_text(s) for s in free[:5]) or "没有空闲段"))
    print("提交时会再次检查。云安全组须放行实际使用的 UDP 端口；NAT 服务器还需核对服务商映射。")


def choose_ports(value, reservations):
    auto = re.fullmatch(r"auto(?::([0-9]{1,3}))?", value)
    if auto:
        count = int(auto[1] or "1")
        if not 1 <= count <= 512:
            raise ValueError("自动跳跃范围长度应为 1–512。")
        first, last = 20000, 60999
        choices = []
        for (start, end), _ in sorted(reservations + [((last + 1, last + 1), "")]):
            if min(start - 1, last) - first + 1 >= count:
                choices.append((first, min(start - count, last - count + 1)))
            first = max(first, end + 1)
        candidates = sum(end - start + 1 for start, end in choices)
        if candidates:
            offset = secrets.randbelow(candidates)
            for start, end in choices:
                if offset <= end - start:
                    return start + offset, start + offset + count - 1
                offset -= end - start + 1
        raise ValueError("未找到可用端口范围，请手动指定。")
    span = ports(value)
    for used, owner in reservations:
        if overlaps(span, used):
            raise ValueError(f"端口 {port_text(span)} 与 {owner}（{port_text(used)}）重叠。")
    return span


def secret(action, previous, label):
    if action == "keep" and previous:
        return previous
    if action == "custom":
        if not sys.stdin.isatty():
            raise ValueError("输入自定义密码需要交互终端。")
        value = getpass.getpass(f"{label}（至少 8 个字符）：")
        if not re.fullmatch(r"[A-Za-z0-9_.@+!%*=-]{8,128}", value):
            raise ValueError("密码长度 8–128，支持字母、数字和 _.@+!%*=-。")
        if value != getpass.getpass(f"再次输入{label}："):
            raise ValueError("两次输入不一致。")
        return value
    return secrets.token_hex(16)


def apply_preferences(args, old):
    data = {"name": args.name}
    domain = args.domain or old.get("domain") or PRIMARY_DOMAIN
    if domain == "your.domain.com" and not args.domain:
        raise ValueError("未识别到主节点地址，请为此节点指定域名或 IPv4 地址。")
    data["domain"] = domain_name(domain)
    reserved, public = port_conflicts(args.name)
    requested = args.ports or old.get("ports") or "auto"
    # 自动选择时同时排除公网映射端口；固定端口分别核查本地监听和公网映射。
    local_span = choose_ports(requested, reserved + public if requested.startswith("auto") else reserved)
    previous_public = old.get("public_ports")
    mapped = args.public_ports or (previous_public if previous_public != old.get("ports") else None)
    public_span = choose_ports(port_text(local_span) if mapped in (None, "same") else mapped, public)
    data["ports"], data["public_ports"] = port_text(local_span), port_text(public_span)
    data["auth"] = secret(args.auth, old.get("auth"), "认证密码")
    data["obfs"] = secret(args.obfs, old.get("obfs"), "混淆密码")
    data["tls"] = args.tls or (old.get("tls") if data["domain"] == old.get("domain") else None) or "auto"
    if getattr(args, "masquerade", None) or old.get("masquerade"):
        data["masquerade"] = masquerade_url(args.masquerade or old["masquerade"])
    return data


def make_certificate(data, old, stage, path):
    domain = data["domain"]
    old_data = load_node(old) if old else {}
    if data["tls"] == "auto":
        cert = BASE / "server.crt"
        key = BASE / "server.key"
        is_ip = bool(re.fullmatch(r"[0-9.]+", domain))
        verification = run("openssl", "verify", "-purpose", "sslserver",
                           "-verify_ip" if is_ip else "-verify_hostname", domain,
                           "-untrusted", str(cert), str(cert), check=False)
        data["tls"] = "shared" if verification.returncode == 0 and key.is_file() else "self"
    if data["tls"] == "shared":
        cert, key = BASE / "server.crt", BASE / "server.key"
        verify = run("openssl", "verify", "-purpose", "sslserver",
                     "-verify_ip" if re.fullmatch(r"[0-9.]+", domain) else "-verify_hostname", domain,
                     "-untrusted", str(cert), str(cert), check=False)
        if verify.returncode or not key.is_file():
            raise ValueError("主节点的 CA 证书未覆盖此地址，或证书文件不可用。请选择自签名。")
        (stage / "server.crt").symlink_to(cert)
        return cert, key
    if old_data.get("tls") == "self" and old_data.get("domain") == domain:
        for name in ("server.crt", "server.key"):
            shutil.copyfile(old / name, stage / name)
    else:
        san = ("IP:" if re.fullmatch(r"[0-9.]+", domain) else "DNS:") + domain
        openssl_config = stage / "openssl.cnf"
        openssl_config.write_text("[req]\nprompt=no\ndistinguished_name=subject\n"
                                  "x509_extensions=extensions\n[subject]\n"
                                  f"CN={domain}\n[extensions]\nsubjectAltName={san}\n")
        run("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
            "-nodes", "-days", "3650", "-config", str(openssl_config),
            "-keyout", str(stage / "server.key"), "-out", str(stage / "server.crt"))
        openssl_config.unlink()
    return path / "server.crt", path / "server.key"


def check_hopping(span):
    if span[0] == span[1]:
        return
    version = run(CORE, "version").stdout
    match = re.search(r"^Version:\s*v?(\d+)\.(\d+)\.(\d+)\s*$", version, re.M)
    if not match or tuple(map(int, match.groups())) < (2, 12, 3):
        raise ValueError("新增端口跳跃需要 Hysteria 2.12.3 或更新版本，以免本机其他 UDP 流量被重定向。可先选用单端口。")
    if not (shutil.which("nft") or shutil.which("iptables")):
        raise ValueError("端口跳跃需要 nftables 或 iptables。")


def parse_spans(text):
    spans = []
    for item in text.split(","):
        item = item.strip()
        if item:
            spans.append(ports(item))
    return merge_spans(spans)


def merge_spans(spans):
    merged = []
    for start, end in sorted(set(spans)):
        if merged and start <= merged[-1][1] + 1:
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    return merged


def subtract_spans(spans, removed):
    kept = []
    for start, end in spans:
        for r0, r1 in removed:
            if end < r0 or start > r1:
                continue
            if start < r0:
                kept.append((start, r0 - 1))
            start = max(start, r1 + 1)
        if start <= end:
            kept.append((start, end))
    return merge_spans(kept)


def spans_text(spans):
    return ",".join(f"{first}-{last}" if first != last else str(first) for first, last in spans)


def parse_port_range(text):
    items = re.findall(r"[0-9]{1,5}", (text or "").strip())
    if len(items) == 2:
        lo, hi = int(items[0]), int(items[1])
        if 1 <= lo <= hi <= 65535:
            return lo, hi
    raise ValueError(f"无法识别系统临时端口范围：{text!r}")


def choose_ephemeral_range(base_range, live_spans):
    lo, hi = base_range
    max_hole = max(
        (min(e, hi) - max(s, lo) + 1 for s, e in live_spans if s <= hi and e >= lo),
        default=0,
    )
    if max_hole <= 64:
        return None
    # 将系统临时端口范围收敛到未被保留段割裂的最宽连续高段，防止 Linux 内核哈希起点撞进保留区后扎堆复用首个可用偶数端口。
    window = (min(32768, lo), 65535)
    gaps = subtract_spans([window], live_spans)
    if not gaps:
        return None
    best = max(gaps, key=lambda g: g[1] - g[0] + 1)
    if best[1] - best[0] + 1 < 4096:
        return None
    return best


def parse_reserved_file(old):
    if not old:
        return [], None, None
    lines = old.splitlines()
    if not lines or not lines[0].startswith("# buds-hy2"):
        raise ValueError(f"无法识别 {SYSCTL_FILE} 的端口记录。")
    owned_seen = None
    reserved_seen = None
    orig_range = None
    prev_managed_range = None
    for line in lines[1:]:
        if line.startswith("# owned: "):
            if owned_seen is not None:
                raise ValueError(f"无法识别 {SYSCTL_FILE} 的端口记录。")
            val = line[len("# owned: "):]
            if not re.fullmatch(r"[0-9,\-]*", val):
                raise ValueError(f"无法识别 {SYSCTL_FILE} 的端口记录。")
            owned_seen = parse_spans(val)
        elif line.startswith("# orig_port_range: "):
            if orig_range is not None:
                raise ValueError(f"无法识别 {SYSCTL_FILE} 的端口记录。")
            orig_range = parse_port_range(line[len("# orig_port_range: "):])
        elif line.startswith(f"{SYSCTL_KEY} = "):
            if reserved_seen is not None:
                raise ValueError(f"无法识别 {SYSCTL_FILE} 的端口记录。")
            val = line[len(f"{SYSCTL_KEY} = "):]
            if not re.fullmatch(r"[0-9,\-]+", val):
                raise ValueError(f"无法识别 {SYSCTL_FILE} 的端口记录。")
            reserved_seen = parse_spans(val)
        elif line.startswith(f"{PORT_RANGE_KEY} = "):
            if prev_managed_range is not None:
                raise ValueError(f"无法识别 {SYSCTL_FILE} 的端口记录。")
            prev_managed_range = parse_port_range(line[len(f"{PORT_RANGE_KEY} = "):])
        else:
            raise ValueError(f"无法识别 {SYSCTL_FILE} 的端口记录。")
    if reserved_seen is None:
        raise ValueError(f"无法识别 {SYSCTL_FILE} 的端口记录。")
    return (owned_seen if owned_seen is not None else reserved_seen), orig_range, prev_managed_range


def sync_reserved_ports(extra=None, primary=None):
    """先保护新旧范围，节点切换完成后再回收归属明确的端口；必要时收拢临时端口池避免源端口扎堆。"""
    spans = [ports(node["ports"]) for node in nodes()]
    if (BASE / "config.yaml").is_file():
        spans.append(ports((primary or PRIMARY_LISTEN).partition("#")[0].strip() or "443"))
    if extra:
        spans.append(ports(extra))
    desired = merge_spans([span for span in spans if span[0] < span[1]])
    if SYSCTL_FILE.is_symlink():
        raise ValueError(f"请先核对符号链接 {SYSCTL_FILE}。")
    if not desired and not SYSCTL_FILE.exists():
        return
    old = SYSCTL_FILE.read_text() if SYSCTL_FILE.exists() else ""
    if old and not old.startswith("# buds-hy2"):
        raise ValueError(f"{SYSCTL_FILE} 已被其他配置占用。")
    previous, orig_range, prev_managed_range = parse_reserved_file(old)
    current = parse_spans(run("sysctl", "-n", SYSCTL_KEY).stdout)
    cur_range = parse_port_range(run("sysctl", "-n", PORT_RANGE_KEY).stdout)
    base_range = orig_range or cur_range
    foreign = subtract_spans(current, previous)
    live = merge_spans(foreign + desired)
    owned = subtract_spans(desired, foreign)
    # sysctl 的赋值会替换整行。宿主机另有持久策略时，不与管理员争夺开机加载顺序。
    external = False
    external_range_managed = False
    for path in external_reservation_files():
        text_ext = path.read_text(errors="replace")
        values = re.findall(r"^\s*-?net[./]ipv4[./]ip_local_reserved_ports\s*=([^#;\n]*)", text_ext, re.M)
        if values:
            external = True
            if not old and not subtract_spans(desired, current) and all(
                    not subtract_spans(desired, parse_spans(value)) for value in values):
                continue
            raise ValueError(f"{path} 也管理源端口。请由管理员合并跳跃范围并应用，或选用单端口。")
        if re.search(r"^\s*-?net[./]ipv4[./]ip_local_port_range\s*=", text_ext, re.M):
            external_range_managed = True
    if external:
        return
    target_range = None
    if desired:
        if not external_range_managed or prev_managed_range is not None:
            target_range = choose_ephemeral_range(base_range, live)
        effective_ephemeral = target_range or base_range
        def available(reservations, rng):
            return sum(end - start + 1 for start, end in subtract_spans([rng], reservations))
        if not available(live, effective_ephemeral) or available(live, effective_ephemeral) < min(1024, available(current, base_range)):
            raise ValueError("所选范围会耗尽系统临时端口或使可用数量低于安全余量。请缩小范围或改用单端口。")
        if target_range is not None:
            desired_range = target_range
        elif orig_range is not None and prev_managed_range is not None and cur_range == prev_managed_range:
            desired_range = orig_range
        else:
            desired_range = cur_range
        lines_out = [
            "# buds-hy2 port hopping",
            f"# owned: {spans_text(owned)}",
        ]
        if target_range is not None:
            lines_out.append(f"# orig_port_range: {base_range[0]} {base_range[1]}")
        lines_out.append(f"{SYSCTL_KEY} = {spans_text(live)}")
        if target_range is not None:
            lines_out.append(f"{PORT_RANGE_KEY} = {target_range[0]} {target_range[1]}")
        content = "\n".join(lines_out) + "\n"
    else:
        content = ""
        if orig_range is not None and prev_managed_range is not None and cur_range == prev_managed_range:
            desired_range = orig_range
        else:
            desired_range = cur_range
    if live != current:
        run("sysctl", "-q", "-w", f"{SYSCTL_KEY}={spans_text(live)}")
        if parse_spans(run("sysctl", "-n", SYSCTL_KEY).stdout) != live:
            raise ValueError("源端口保留回读不一致。请核对其他网络管理程序后重试。")
    if desired_range != cur_range:
        try:
            run("sysctl", "-q", "-w", f"{PORT_RANGE_KEY}={desired_range[0]} {desired_range[1]}")
            if parse_port_range(run("sysctl", "-n", PORT_RANGE_KEY).stdout) != desired_range:
                raise ValueError("系统临时端口范围回读不一致。请核对其他网络管理程序后重试。")
        except Exception:
            if live != current:
                run("sysctl", "-q", "-w", f"{SYSCTL_KEY}={spans_text(current)}")
            raise
    try:
        if content and old != content:
            SYSCTL_FILE.parent.mkdir(parents=True, exist_ok=True)
            atomic_text(SYSCTL_FILE, content)
        elif old and not content:
            SYSCTL_FILE.unlink()
    except OSError:
        if desired_range != cur_range:
            run("sysctl", "-q", "-w", f"{PORT_RANGE_KEY}={cur_range[0]} {cur_range[1]}")
        if live != current:
            run("sysctl", "-q", "-w", f"{SYSCTL_KEY}={spans_text(current)}")
        raise
    if desired:
        print(f"已核对跳跃范围的源端口保护：{spans_text(desired)}")
        if target_range is not None:
            print(f"已同步调整系统临时端口范围（避开跳跃保留段，防源端口扎堆）：{target_range[0]}-{target_range[1]}")


def protect_new_range(requested, previous=None):
    span = ports(requested)
    if span[0] == span[1]:
        return
    sync_reserved_ports(extra=requested)
    new = subtract_spans([span], [ports(previous)] if previous else [])
    try:
        for port, _ in listeners():
            if any(start <= port <= end for start, end in new):
                raise ValueError(f"UDP {port} 已被占用。请选择其他范围。")
    except (Exception, KeyboardInterrupt):
        sync_reserved_ports()
        raise


def external_reservation_files():
    paths = [Path("/etc/sysctl.conf")]
    for directory in ("/etc/sysctl.d", "/run/sysctl.d", "/usr/local/lib/sysctl.d",
                      "/usr/lib/sysctl.d", "/lib/sysctl.d"):
        paths.extend(Path(directory).glob("*.conf"))
    return {path.resolve() for path in paths if path.is_file() and path.resolve() != SYSCTL_FILE.resolve()}


def write_files(data, old, stage, path):
    cert, key = make_certificate(data, old, stage, path)
    (stage / "node.json").write_text(json.dumps(data, indent=2) + "\n")
    (stage / "config.yaml").write_text(
        f'listen: :{data["ports"]}\n'
        f'tls:\n  cert: "{cert}"\n  key: "{key}"\n'
        f'auth:\n  type: password\n  password: "{data["auth"]}"\n'
        f'obfs:\n  type: salamander\n  salamander:\n    password: "{data["obfs"]}"\n'
        'quic:\n'
        '  initStreamReceiveWindow: 16777216\n'
        '  maxStreamReceiveWindow: 16777216\n'
        '  initConnReceiveWindow: 41943040\n'
        '  maxConnReceiveWindow: 41943040\n'
        'masquerade:\n  type: proxy\n  proxy:\n'
        f'    url: {json.dumps(data.get("masquerade", "https://news.ycombinator.com/"))}\n'
        '    rewriteHost: true\n')
    client_tls = "  insecure: false\n"
    if data["tls"] == "self":
        fingerprint = run("openssl", "x509", "-in", str(stage / "server.crt"),
                          "-noout", "-sha256", "-fingerprint").stdout.split("=", 1)[-1].strip()
        if not re.fullmatch(r"(?:[0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}", fingerprint):
            raise ValueError("无法读取节点证书的 SHA-256 指纹。")
        client_tls = f'  insecure: true\n  pinSHA256: "{fingerprint.replace(":", "")}"\n'
    (stage / "client.yaml").write_text(
        f'server: {data["domain"]}:{data["public_ports"]}\n'
        f'auth: "{data["auth"]}"\ntls:\n  sni: {data["domain"]}\n'
        f'{client_tls}'
        f'obfs:\n  type: salamander\n  salamander:\n    password: "{data["obfs"]}"\n'
        'socks5:\n  listen: 127.0.0.1:1080\n')
    start, end = ports(data["ports"])
    caps = []
    if start < 1024:
        caps.append("CAP_NET_BIND_SERVICE")
    if start != end:
        caps.append("CAP_NET_ADMIN")
    capabilities = " ".join(caps)
    (stage / unit_name(data["name"])).write_text(f"""[Unit]
Description=Buds Hysteria 2 node {data['name']}
After=network.target buds-hysteria-egress.service

[Service]
Type=simple
ExecStart={CORE} server --config {path}/config.yaml
WorkingDirectory={path}
User=hysteria
Group=hysteria
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet={capabilities}
AmbientCapabilities={capabilities}
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
""")
    gid = grp.getgrnam("hysteria").gr_gid
    for filename in ("config.yaml", "server.crt", "server.key"):
        file = stage / filename
        if file.exists() and not file.is_symlink():
            os.chown(file, 0, gid)
            file.chmod(0o640)
    os.chown(stage, 0, gid)
    stage.chmod(0o750)


def ufw_rules():
    if not shutil.which("ufw"):
        return None
    result = run("ufw", "status", "numbered").stdout
    if "Status: active" not in result:
        return None
    for line in result.splitlines():
        match = re.fullmatch(r"\[\s*(\d+)\]\s+(\d+(?::\d+)?/udp)( \(v6\))?\s+ALLOW(?: IN)?\s+Anywhere(?: \(v6\))?\s*(?:#\s*(.*))?", line)
        if match:
            yield int(match[1]), match[2], 6 if match[3] else 4, (match[4] or "").strip()


def ufw_active():
    return bool(shutil.which("ufw")) and "Status: active" in run("ufw", "status").stdout


def firewall_port(port):
    return port.replace("-", ":") + "/udp"


def open_firewall(name, port):
    if not ufw_active():
        print(f"请确认主机防火墙和服务商面板已放行 UDP {port}。")
        return
    tag = FIREWALL_PREFIX + name
    requested = firewall_port(port)
    ufw_default = Path("/etc/default/ufw")
    ipv6 = ufw_default.is_file() and re.search(r'^\s*IPV6=["\x27]?yes', ufw_default.read_text(), re.M)
    for family, source in [(4, "0.0.0.0/0")] + ([(6, "::/0")] if ipv6 else []):
        if not any(rule == requested and f == family for _, rule, f, _ in ufw_rules()):
            run("ufw", "allow", "in", "proto", "udp", "from", source,
                "to", "any", "port", requested.split("/")[0], "comment", tag)
            if not any(rule == requested and f == family and owner == tag for _, rule, f, owner in ufw_rules()):
                raise ValueError(f"UFW 未确认 IPv{family} 入站规则 {requested}，请检查现有规则。")


def clean_firewall(name, keep=None):
    if not shutil.which("ufw"):
        return
    tag = FIREWALL_PREFIX + name
    if not ufw_active():
        if f"comment '{tag}'" in run("ufw", "show", "added").stdout:
            raise ValueError("UFW 已停用。请启用 UFW 后重试清除此节点的规则。")
        return
    for number, port, _, owner in sorted(ufw_rules(), reverse=True):
        if owner == tag and port != keep:
            run("ufw", "--force", "delete", str(number))


def unit_link(path):
    return UNITS / unit_name(path.name)


def check_unit_link(path):
    link = unit_link(path)
    if not link.is_symlink() or os.readlink(link) != str(path / link.name):
        raise ValueError(f"{unit_name(path.name)} 不属于此节点，请检查服务文件。")


def start_node(data):
    unit = unit_name(data["name"])
    port = ports(data["ports"])[0]
    run("systemctl", "start", unit)
    for _ in range(30):
        pid = run("systemctl", "show", unit, "-p", "MainPID", "--value").stdout.strip()
        if pid and pid != "0" and any(port == current and pid in pids for current, pids in listeners()):
            if active(unit):
                return
        time.sleep(0.2)
    raise ValueError(f"节点未开始监听 UDP {port}。请查看 journalctl -u {unit}。")


def add_node(args, path, data, stage):
    link = unit_link(path)
    if path.exists() or path.is_symlink() or link.exists() or link.is_symlink():
        raise ValueError(f"节点或服务已存在：{args.name}")
    stage.rename(path)
    unit = unit_name(args.name)
    try:
        link.symlink_to(path / link.name)
    except (OSError, KeyboardInterrupt):
        shutil.rmtree(path)
        raise
    try:
        run("systemctl", "daemon-reload")
        open_firewall(args.name, data["ports"])
        run("systemctl", "enable", unit)
        start_node(data)
    except (Exception, KeyboardInterrupt):
        try:
            remove_node(path)
        except Exception as error:
            raise ValueError(f"新增失败，清理中断，已保留 {args.name} 的配置以便重试删除。{error}") from error
        raise


def remove_node(path):
    unit = unit_name(path.name)
    link = unit_link(path)
    if link.exists() or link.is_symlink():
        check_unit_link(path)
        run("systemctl", "stop", unit)
        clean_firewall(path.name)
        run("systemctl", "disable", unit)
        if link.is_symlink():
            check_unit_link(path)
            link.unlink()
    else:
        run("systemctl", "daemon-reload")
        if run("systemctl", "show", unit, "-p", "LoadState", "--value", check=False).stdout.strip() != "not-found":
            raise ValueError(f"无法确认 {unit} 已移除，请检查系统服务。")
        clean_firewall(path.name)
    run("systemctl", "daemon-reload")
    shutil.rmtree(path)


def edit_node(data, old, path, stage, previous):
    check_unit_link(path)
    unit = unit_name(path.name)
    was_active = active(unit)
    if data == old:
        open_firewall(path.name, data["ports"])
        clean_firewall(path.name, firewall_port(data["ports"]))
        return
    run("systemctl", "stop", unit)
    try:
        path.rename(previous)
        stage.rename(path)
        run("systemctl", "daemon-reload")
        open_firewall(path.name, data["ports"])
        if was_active:
            start_node(data)
    except (Exception, KeyboardInterrupt):
        run("systemctl", "stop", unit)
        if previous.exists():
            if path.exists():
                path.rename(stage)
            previous.rename(path)
        run("systemctl", "daemon-reload")
        if was_active:
            start_node(old)
        clean_firewall(path.name, firewall_port(old["ports"]))
        raise
    shutil.rmtree(previous)
    clean_firewall(path.name, firewall_port(data["ports"]))


def save_node(args):
    node_name(args.name)
    path = ROOT / args.name
    old = load_node(path) if args.action == "edit" else {}
    data = apply_preferences(args, old)
    if old and data["public_ports"] != old["public_ports"] and dict(old, public_ports=data["public_ports"]) == data:
        check_unit_link(path)
        client = path / "client.yaml"
        original = client.read_text()
        pattern = r"^server:[ \t]*" + re.escape(data["domain"] + ":" + old["public_ports"]) + r"[ \t]*$"
        if len(re.findall(pattern, original, re.M)) != 1:
            raise ValueError("客户端地址已自定义，无法安全更新公网映射。")
        updated = re.sub(pattern, "server: " + data["domain"] + ":" + data["public_ports"], original, flags=re.M)
        atomic_text(client, updated)
        try:
            atomic_text(path / "node.json", json.dumps(data, indent=2) + "\n")
        except (OSError, ValueError, KeyboardInterrupt):
            atomic_text(client, original)
            raise
        print(f"公网 UDP 已改为 {data['public_ports']}。请重新导入客户端配置。")
        return
    check_hopping(ports(data["ports"]))
    ROOT.mkdir(exist_ok=True)
    if ROOT.is_symlink():
        raise ValueError("节点目录不能是符号链接。")
    gid = grp.getgrnam("hysteria").gr_gid
    os.chown(ROOT, 0, gid)
    ROOT.chmod(0o750)
    work = Path(tempfile.mkdtemp(prefix=f".{args.name}-", dir=ROOT))
    stage = work / "next"
    previous = work / "previous"
    stage.mkdir()
    try:
        write_files(data, path if old else None, stage, path)
        if not old or old["ports"] != data["ports"]:
            protect_new_range(data["ports"], old.get("ports"))
        if old:
            edit_node(data, old, path, stage, previous)
        else:
            add_node(args, path, data, stage)
    except (Exception, KeyboardInterrupt):
        if not previous.exists():
            sync_reserved_ports()
        raise
    finally:
        if not previous.exists():
            shutil.rmtree(work)
        else:
            print(f"原配置保存在 {previous}，请核对服务后再清理。", file=sys.stderr)
    if not old or old["ports"] != data["ports"]:
        sync_reserved_ports()
    print(f"节点 {args.name} 已保存 · 本地 UDP {data['ports']} · 公网 UDP {data['public_ports']}")
    print(f"查看连接信息：buds hy2 nodes link {args.name}")


def patch_yaml(text, changes):
    try:
        import yaml
    except ImportError:
        raise ValueError("主节点编辑需要 PyYAML。Debian/Ubuntu 执行 apt install python3-yaml，Fedora/RHEL 执行 dnf install python3-pyyaml，Arch 执行 pacman -S python-yaml，然后重试。")
    try:
        root = yaml.compose(text, Loader=yaml.SafeLoader)
        if any(getattr(event, "anchor", None) for event in yaml.parse(text, Loader=yaml.SafeLoader)):
            raise ValueError("配置使用了 YAML 锚点，请先独立展开要修改的设置。")
    except yaml.YAMLError:
        raise ValueError("配置文件 YAML 格式异常，请先在节点菜单查看客户端配置并核对文件。") from None
    edits = []
    for keys, value in changes.items():
        node = root
        for key in keys:
            hits = [v for k, v in node.value if k.value == key] if isinstance(node, yaml.MappingNode) else []
            if len(hits) != 1:
                raise ValueError("配置缺少唯一的字段 " + ".".join(keys) + "，已停止修改。")
            node = hits[0]
        if not isinstance(node, yaml.ScalarNode):
            raise ValueError("不支持自动修改复合字段 " + ".".join(keys))
        if node.value != value:
            edits.append((node.start_mark.index, node.end_mark.index, json.dumps(value, ensure_ascii=False)))
    for start, end, value in sorted(edits, reverse=True):
        text = text[:start] + value + text[end:]
    return text


def primary_capabilities(path, span):
    text = path.read_text()
    # 仅调整本脚本模板声明的权限；其他服务文件和管理员的 drop-in 继续生效。
    for key in ("CapabilityBoundingSet", "AmbientCapabilities"):
        pattern = r"^" + key + r"=([A-Z_0-9 ]*)$"
        lines = re.findall(pattern, text, re.M)
        if len(lines) != 1:
            continue
        caps = lines[0].split()
        for cap, needed in (("CAP_NET_ADMIN", span[0] != span[1]), ("CAP_NET_BIND_SERVICE", span[0] < 1024)):
            if needed and cap not in caps:
                caps.append(cap)
            if not needed and cap in caps:
                caps.remove(cap)
        text = re.sub(pattern, key + "=" + " ".join(caps), text, flags=re.M)
    return text


def atomic_text(path, text):
    if path.is_symlink():
        raise ValueError(f"请先核对符号链接 {path}，已停止修改。")
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix="." + path.name + "-")
    try:
        with os.fdopen(fd, "w") as stream:
            stream.write(text)
            if path.exists():
                stat = path.stat()
                os.fchown(stream.fileno(), stat.st_uid, stat.st_gid)
                os.fchmod(stream.fileno(), stat.st_mode & 0o777)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def primary_firewall(action, directory, port):
    result = run("bash", os.environ["BUDS_NODE_CLI"], "_node-firewall", action, str(directory), port)
    if result.stdout.strip():
        print(result.stdout.strip())


def edit_primary(args):
    if args.tls:
        raise ValueError("主节点证书可能被其他节点复用。请通过原证书管理方式续签，节点菜单可执行模拟续签。")
    server, client = BASE / "config.yaml", BASE / "client.yaml"
    if not server.is_file() or not client.is_file():
        raise ValueError("主节点配置不完整。请先在节点菜单查看客户端配置，生成 client.yaml。")
    if server.is_symlink() or client.is_symlink():
        raise ValueError("主节点使用外部配置链接，请在其管理工具中修改。")
    unit = unit_name("main")
    command = run("systemctl", "show", unit, "-p", "ExecStart", "--value").stdout
    if not re.search(r"argv\[\]=" + re.escape(CORE) + r" server (?:-c |--config[= ])" +
                     re.escape(str(server)) + r"(?:[ ;]|$)", command):
        raise ValueError("主节点服务未直接使用本脚本的配置文件，请先核对 systemctl cat hysteria-server。")
    local = port_text(ports(PRIMARY_LISTEN))
    public = port_text(ports(PRIMARY_PUBLIC or local))
    requested = local
    external = public
    if args.ports or args.public_ports:
        reserved, published = port_conflicts("main")
        if args.ports:
            requested = port_text(choose_ports(args.ports, reserved + published if args.ports.startswith("auto") else reserved))
            if requested != local:
                check_hopping(ports(requested))
        mapped = args.public_ports or ("same" if public == local else public)
        external = port_text(choose_ports(requested if mapped == "same" else mapped, published))
    domain = domain_name(args.domain) if args.domain else PRIMARY_DOMAIN
    if args.domain and domain != PRIMARY_DOMAIN:
        flag = "-checkip" if re.fullmatch(r"[0-9.]+", domain) else "-checkhost"
        # 某些 OpenSSL 版本的 x509 -checkhost 在不匹配时仍返回零。
        check = run("openssl", "x509", "-in", str(BASE / "server.crt"), "-noout", flag, domain)
        if "does match certificate" not in check.stdout:
            raise ValueError("当前主节点证书未覆盖新地址。请先配置覆盖该地址的证书，或新增使用独立证书的节点。")
    server_changes, client_changes = {}, {}
    if args.masquerade:
        server_changes[("masquerade", "proxy", "url")] = masquerade_url(args.masquerade)
    if requested != local:
        match = re.search(r'''^listen:\s*["']?(:[0-9]+(?:[-:][0-9]+)?)["']?\s*(?:#.*)?$''', server.read_text(), re.M)
        if not match:
            raise ValueError("主节点使用了自定义监听地址，保留原绑定；请在原配置中调整。")
        server_changes[("listen",)] = ":" + requested
    if (domain, external) != (PRIMARY_DOMAIN, public):
        client_changes[("server",)] = domain + ":" + external
    if domain != PRIMARY_DOMAIN:
        client_changes[("tls", "sni")] = domain
    for action, keys, client_keys, label in (
            (args.auth, ("auth", "password"), ("auth",), "认证密码"),
            (args.obfs, ("obfs", "salamander", "password"), ("obfs", "salamander", "password"), "混淆密码")):
        if action != "keep":
            server_changes[keys] = client_changes[client_keys] = secret(action, None, label)
    updates = {}
    for path, changes in ((server, server_changes), (client, client_changes)):
        if changes:
            updates[path] = patch_yaml(path.read_text(), changes)
    if external != public:
        updates[BASE / ".public_port"] = external + "\n"
    if requested != local:
        fragment = UNITS / unit
        if fragment.is_file() and not fragment.is_symlink():
            updates[fragment] = primary_capabilities(fragment, ports(requested))
    original = {}
    for path in list(updates):
        if path.is_symlink():
            raise ValueError(f"请先核对符号链接 {path}。")
        old = path.read_text() if path.exists() else None
        if old == updates[path]:
            del updates[path]
        else:
            original[path] = old
    if not updates:
        print("设置与当前配置相同。")
        return
    ledger = BASE / ".firewall_rule"
    if ledger.is_symlink():
        raise ValueError("防火墙记录是符号链接，请先核对。")
    registered = ledger.read_text().splitlines() if ledger.exists() else []
    work = Path(tempfile.mkdtemp(prefix=".main-edit-", dir=str(BASE)))
    pending = work / ".firewall_rule"
    touched = []
    running = active(unit)
    changed_port = local != requested
    restarting = server in updates and running
    stopped = False
    cleanup = True
    try:
        for path, old in original.items():
            if old is not None:
                (work / path.name).write_text(old)
        if changed_port:
            protect_new_range(requested, local)
            primary_firewall("open", work, requested)
        if restarting:
            run("systemctl", "stop", unit)
            stopped = True
        for path, value in updates.items():
            atomic_text(path, value)
            touched.append(path)
        if UNITS / unit in touched:
            run("systemctl", "daemon-reload")
        if restarting:
            start_node({"name": "main", "ports": requested})
        added = pending.read_text().splitlines() if pending.exists() else []
        if added:
            atomic_text(ledger, "\n".join(registered + added) + "\n")
    except (Exception, KeyboardInterrupt):
        try:
            if stopped:
                run("systemctl", "stop", unit)
            for path in reversed(touched):
                if original[path] is None:
                    path.unlink()
                else:
                    atomic_text(path, original[path])
            if UNITS / unit in touched:
                run("systemctl", "daemon-reload")
            if stopped:
                start_node({"name": "main", "ports": local})
            if pending.exists():
                primary_firewall("close", work, requested)
            if changed_port:
                sync_reserved_ports()
        except (Exception, KeyboardInterrupt):
            cleanup = False
            print(f"自动恢复未完成，原文件和防火墙记录保存在 {work}。", file=sys.stderr)
            raise
        raise
    else:
        if changed_port:
            # 仅回收安装记录中归属明确的旧 UDP 规则。网站和用户自建规则保留。
            stale = [line for line in registered if len(line.split("|")) == 4 and
                     line.split("|")[0] in ("ufw", "iptables", "firewalld") and
                     line.split("|")[-1].replace(":", "-") == local + "/udp"]
            if stale:
                pending.write_text("\n".join(stale) + "\n")
                try:
                    primary_firewall("close", work, local)
                    keep = [line for line in registered if line not in stale] + added
                    atomic_text(ledger, "".join(line + "\n" for line in keep))
                except (OSError, subprocess.SubprocessError):
                    print("新端口已保存。部分旧防火墙记录未清理，请核对 .firewall_rule。", file=sys.stderr)
            print(f"请确认服务商已放行公网 UDP {external}。管理员自行添加的旧端口规则须自行核对。")
    finally:
        if cleanup:
            shutil.rmtree(work)
    if changed_port:
        sync_reserved_ports(primary=requested)
    print(f"主节点已保存 · 本地 UDP {requested} · 公网 UDP {external}。请重新导入连接链接或客户端配置。")


def quick_add_preferences(name):
    node_name(name)
    path = ROOT / name
    link = unit_link(path)
    if path.exists() or path.is_symlink() or link.exists() or link.is_symlink():
        print(f"节点或服务已存在：{name}。请换一个名称。", file=sys.stderr)
        sys.exit(3)
    reserved, public = port_conflicts(name)
    default_domain = "" if PRIMARY_DOMAIN == "your.domain.com" else PRIMARY_DOMAIN
    hint = f"（回车沿用 {default_domain}）" if default_domain else ""
    while True:
        try:
            domain = domain_name(input(f"访问域名或 IPv4{hint}：").strip() or default_domain)
            break
        except ValueError as error:
            print(error, file=sys.stderr)

    local_main = PRIMARY_LISTEN.partition("#")[0].strip() or "443"
    public_main = PRIMARY_PUBLIC.partition("#")[0].strip() or local_main
    mapped = (BASE / ".nat-mode").is_file() or public_main.replace(":", "-") != local_main.replace(":", "-")
    port_guide(reserved + public)
    while True:
        requested = input("本地 UDP 端口（回车自动；单端口、范围或 auto:32）：").strip() or "auto"
        try:
            span = choose_ports(requested, reserved + public if requested.startswith("auto") else reserved)
            check_hopping(span)
            local = port_text(span)
            if not mapped:
                choose_ports(local, public)
            break
        except ValueError as error:
            print(error, file=sys.stderr)

    external = local
    if mapped:
        while True:
            requested = input(f"公网 UDP 端口或范围（回车使用 {local}，需在服务商处映射）：").strip() or local
            try:
                external = port_text(choose_ports(requested, public))
                break
            except ValueError as error:
                print(error, file=sys.stderr)

    return argparse.Namespace(action="add", name=name, domain=domain, ports=local,
                              public_ports=external, auth="random", obfs="random", tls=None)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(prog="buds hy2 nodes")
    actions = parser.add_subparsers(dest="action")
    actions.add_parser("list")
    actions.add_parser("names")
    actions.add_parser("quick-add").add_argument("name")
    actions.add_parser("reserve-ports")
    actions.add_parser("prepare-install-ports").add_argument("ports")
    for verb in ("add", "edit"):
        command = actions.add_parser(verb)
        command.add_argument("name")
        command.add_argument("--domain")
        command.add_argument("--masquerade")
        command.add_argument("--ports")
        command.add_argument("--public-ports")
        command.add_argument("--auth", choices=("keep", "random", "custom"), default="keep")
        command.add_argument("--obfs", choices=("keep", "random", "custom"), default="keep")
        command.add_argument("--tls", choices=("auto", "self", "shared"))
    for verb in ("detail", "port-guide", "status", "start", "stop", "restart", "log", "delete"):
        command = actions.add_parser(verb)
        command.add_argument("name")
        if verb == "delete":
            command.add_argument("--yes", action="store_true")
    args = parser.parse_args(sys.argv[5:])
    if not args.action:
        parser.error("请选择一个多节点命令，或使用 --help 查看帮助。")
    if args.action == "prepare-install-ports":
        if (BASE / "config.yaml").exists():
            raise ValueError("已有节点配置，请使用节点菜单更改端口。")
        check_hopping(ports(args.ports))
        protect_new_range(args.ports)
        return
    if args.action == "reserve-ports":
        sync_reserved_ports()
        return
    if args.action in ("list", "names"):
        entries = list(nodes())
        if args.action == "names":
            if (BASE / "config.yaml").is_file():
                print("main")
            for data in entries:
                print(data["name"])
            return
        rows = []
        if (BASE / "config.yaml").is_file():
            state = "运行中" if active("hysteria-server.service") else "已停止"
            rows.append(("main", state, PRIMARY_LISTEN or "443", PRIMARY_PUBLIC or PRIMARY_LISTEN or "443", PRIMARY_DOMAIN))
        for data in entries:
            state = "运行中" if active(unit_name(data["name"])) else "已停止"
            rows.append((data["name"], state, data["ports"], data["public_ports"], data["domain"]))
        if not rows:
            print("尚未配置节点。")
            return
        width = max(len(row[0]) for row in rows)
        width = max(width, 4)
        print(f"{'名称':<{width - 2}}  {'状态':<4}  {'本地 UDP':<11}  {'公网 UDP':<11}  地址")
        for name, state, local, public, domain in rows:
            print(f"{name:<{width}}  {state}  {local:<13}  {public:<13}  {domain}")
        return
    if args.action == "port-guide":
        if args.name != "main":
            node_name(args.name)
        local, published = port_conflicts(args.name)
        port_guide(local + published)
        return
    if args.action == "edit" and args.name == "main":
        import signal
        def cancel(signum, frame):
            raise KeyboardInterrupt
        for signum in (signal.SIGHUP, signal.SIGTERM):
            signal.signal(signum, cancel)
        edit_primary(args)
        return
    if args.action in ("add", "edit", "quick-add"):
        if pwd.getpwnam("hysteria").pw_gid != grp.getgrnam("hysteria").gr_gid:
            raise ValueError("请检查现有 hysteria 服务账户和用户组。")
        if args.action == "quick-add":
            import fcntl
            args = quick_add_preferences(args.name)
            print("正在生成认证密码、混淆密码和证书，并启动节点…", flush=True)
            fcntl.flock(9, fcntl.LOCK_EX)
        save_node(args)
        return
    if args.name == "main":
        raise ValueError("主节点卸载和维护请使用节点区中的主节点菜单。")
    name = node_name(args.name)
    path = ROOT / name
    data = load_node(path)
    unit = unit_name(name)
    if args.action == "detail":
        print(f"{name} · {data['domain']} · 本地 UDP {data['ports']} · 公网 UDP {data['public_ports']} · TLS {data['tls']}")
        return
    if args.action == "delete":
        if not args.yes:
            raise ValueError("删除节点须加 --yes。")
        remove_node(path)
        sync_reserved_ports()
        print(f"已删除节点 {name}。")
        return
    check_unit_link(path)
    if args.action == "log":
        subprocess.run(["journalctl", "-u", unit, "-n", "50", "--no-pager"], check=True)
    elif args.action == "status":
        r = run("systemctl", "status", unit, "--no-pager", check=False)
        print(r.stdout, end="")
    elif args.action == "stop":
        run("systemctl", "stop", unit)
        print(f"已停止节点 {name}。")
    else:
        reserved, public = port_conflicts(name)
        check_hopping(choose_ports(data["ports"], reserved))
        choose_ports(data["public_ports"], public)
        open_firewall(name, data["ports"])
        if args.action == "restart":
            run("systemctl", "stop", unit)
        start_node(data)
        print(f"节点 {name} 正在运行。")


try:
    main()
except (ValueError, OSError, KeyError) as error:
    sys.exit(str(error))
except subprocess.CalledProcessError as error:
    sys.exit((error.stderr or error.stdout or "系统命令执行失败。").strip())
except subprocess.TimeoutExpired:
    sys.exit("系统命令超时，请检查节点和防火墙状态。")
except (EOFError, KeyboardInterrupt):
    sys.exit("操作已取消。")
PY
}

nodes_tool() {
    BUDS_NODE_CLI="${BASH_SOURCE[0]}" python3 -I -c "$(nodes_source)" "$CONFIG_DIR" "$(get_listen)" "$(get_public_ports)" "$(get_domain)" "$@"
}

nodes_manage() (
    local action=${1:-list} name=${2:-}
    if [[ "$action" == reserve-ports || "$action" == prepare-install-ports ]]; then
        exec 9>/run/buds-hy2-nodes.lock && flock -x 9 || return 1
        nodes_tool "$@"; return
    fi
    if [[ "$name" == main ]]; then
        case "$action" in
            detail) printf '主节点 main · %s · 本地 UDP %s · 公网 UDP %s\n' "$(get_domain)" "$(get_listen)" "$(get_public_ports)"; return ;;
            status) status; return ;;
            log) if has_systemd; then journalctl -u hysteria-server -n 50 --no-pager; else tail -n 50 /var/log/hysteria.log; fi; return ;;
            start|stop|restart|client|link)
                if command -v flock >/dev/null; then exec 9>/run/buds-hy2-nodes.lock && flock -x 9 || return 1; fi
                "$action" 9>&-; return ;;
        esac
    fi
    if ! has_systemd; then
        case "$action" in
            names) [[ ! -f "$CONFIG_FILE" ]] || echo main; return 0 ;;
            list) [[ ! -f "$CONFIG_FILE" ]] || nodes_manage detail main; return 0 ;;
        esac
        echo "当前系统未使用 systemd。可管理主节点的运行、链接、配置和日志；自动编辑和新增节点需要 systemd。" >&2
        return 1
    fi
    local dependency
    for dependency in python3 flock ss openssl; do
        if ! command -v "$dependency" >/dev/null; then
            echo "多节点管理缺少 $dependency，可先管理主节点或用系统包管理器安装该工具。" >&2
            case "$action" in
                names) [[ ! -f "$CONFIG_FILE" ]] || echo main; return 0 ;;
                list) [[ ! -f "$CONFIG_FILE" ]] || nodes_manage detail main; return 0 ;;
            esac
            return 1
        fi
    done
    exec 9>/run/buds-hy2-nodes.lock || return 1
    if [[ "$action" != quick-add ]]; then flock -x 9 || return 1; fi
    if [[ "$action" == link || "$action" == client ]]; then
        nodes_tool detail "$name" || return 1
        CONFIG_DIR="$CONFIG_DIR/nodes/$name"
        CONFIG_FILE="$CONFIG_DIR/config.yaml"
        CLIENT_CONFIG_FILE="$CONFIG_DIR/client.yaml"
        NODE_LABEL="$name"
        "$action"
    elif (( $# )); then
        nodes_tool "$@"
    else
        nodes_tool list
    fi
)

ports_tool() {
    python3 -I - "$CONFIG_DIR" "$(get_listen)" "$@" <<'PORTS_PY'
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

CONFIG_DIR = Path(sys.argv[1])
ETC_ROOT = CONFIG_DIR.parent
PRIMARY_LISTEN = sys.argv[2].strip()
ARGS = sys.argv[3:]
OPEN_TAG = "buds-open-port"
BLOCK_TAG = "buds-port-block"
STATE_FILE = ETC_ROOT / "buds-hy2/port-rules.json"
SSH_CONFIG = ETC_ROOT / "ssh/sshd_config"
UFW_DEFAULT = ETC_ROOT / "default/ufw"
IPT_V4 = ETC_ROOT / "iptables/rules.v4"
IPT_V6 = ETC_ROOT / "iptables/rules.v6"
IPT_INIT = ETC_ROOT / "init.d/iptables"
IP6T_INIT = ETC_ROOT / "init.d/ip6tables"
SYSCTL_RESERVED = Path("/proc/sys/net/ipv4/ip_local_reserved_ports")


def find_bin(name):
    extra = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    search_path = os.environ.get("PATH", "")
    if os.name != "nt":
        search_path = f"{search_path}:{extra}" if search_path else extra
    found = shutil.which(name, path=search_path)
    if found:
        return [found]
    if os.name == "nt":
        for folder in search_path.split(os.pathsep):
            if not folder:
                continue
            cand = Path(folder) / name
            if cand.is_file():
                bash = shutil.which("bash") or str(Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Git/bin/bash.exe")
                return [bash, str(cand)]
    return None


def run(name, *args, check=False):
    cmd = find_bin(name)
    if not cmd:
        return subprocess.CompletedProcess([name, *args], 127, "", f"{name}: not found")
    env = {**os.environ, "LC_ALL": "C"}
    if os.name != "nt":
        env["PATH"] = env.get("PATH", "") + ":/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    return subprocess.run([*cmd, *args], check=check, universal_newlines=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30, env=env)


def parse_span(token):
    m = re.fullmatch(r"([0-9]{1,5})(?:[-:]([0-9]{1,5}))?", token.strip())
    if not m:
        raise ValueError(f"无效端口或范围：{token}")
    lo = int(m[1])
    hi = int(m[2] or m[1])
    if not (1 <= lo <= hi <= 65535):
        raise ValueError(f"端口须在 1–65535 且起始不大于结束：{token}")
    return lo, hi


def fmt_span(span, sep="-"):
    return str(span[0]) if span[0] == span[1] else f"{span[0]}{sep}{span[1]}"


def overlaps(a, b):
    return a[0] <= b[1] and b[0] <= a[1]


def parse_port_specs(raw_items, default_proto="both"):
    if default_proto not in ("both", "tcp", "udp"):
        raise ValueError("协议须为 both、tcp 或 udp。")
    specs = []
    seen = set()
    for raw in raw_items:
        for part in re.split(r"[\s,]+", raw.strip()):
            if not part:
                continue
            proto = default_proto
            if "/" in part:
                port_part, proto_part = part.rsplit("/", 1)
                proto_part = proto_part.lower()
                if proto_part in ("tcp", "udp", "both"):
                    part, proto = port_part, proto_part
                elif proto_part in ("tcp+udp", "all"):
                    part, proto = port_part, "both"
                else:
                    raise ValueError(f"不支持的协议后缀：{part}（可用 /tcp、/udp 或 /both）")
            span = parse_span(part)
            protos = ("tcp", "udp") if proto == "both" else (proto,)
            for p in protos:
                key = (span, p)
                if key not in seen:
                    seen.add(key)
                    specs.append(key)
    if not specs:
        raise ValueError("请至少输入一个有效端口或范围（如 8880、15440/udp 或 40000-40010）。")
    return specs


def detect_backend():
    if find_bin("ufw"):
        r = run("ufw", "status")
        if r.returncode == 0 and "Status: active" in r.stdout:
            return "ufw"
    if find_bin("firewall-cmd"):
        if run("firewall-cmd", "--state").returncode == 0:
            return "firewalld"
    if find_bin("iptables"):
        if run("iptables", "-S", "INPUT").returncode == 0:
            return "iptables"
    if find_bin("nft"):
        if run("nft", "list", "ruleset").returncode == 0:
            return "nftables"
    return "none"


def persist_iptables():
    if find_bin("netfilter-persistent"):
        r = run("netfilter-persistent", "save")
        if r.returncode == 0:
            return "netfilter-persistent"
    saved = []
    if IPT_V4.parent.is_dir() and find_bin("iptables-save"):
        r4 = run("iptables-save")
        if r4.returncode == 0:
            atomic_write(IPT_V4, r4.stdout)
            saved.append(str(IPT_V4))
        if find_bin("ip6tables-save"):
            r6 = run("ip6tables-save")
            if r6.returncode == 0:
                atomic_write(IPT_V6, r6.stdout)
                saved.append(str(IPT_V6))
        if saved:
            return "/etc/iptables/rules.v4+v6"
    if IPT_INIT.is_file() and os.access(IPT_INIT, os.X_OK):
        run(str(IPT_INIT), "save")
        if IP6T_INIT.is_file() and os.access(IP6T_INIT, os.X_OK):
            run(str(IP6T_INIT), "save")
        return "/etc/init.d/iptables"
    return "仅当前运行时生效（未检测到持久化服务）"


def atomic_write(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=str(path.parent), delete=False) as f:
        try:
            f.write(content)
            f.close()
            os.chmod(f.name, 0o600)
            os.replace(f.name, path)
        finally:
            if os.path.exists(f.name):
                os.unlink(f.name)


def collect_listeners():
    public_rows = {}
    loopback_rows = []
    all_open_ports = {"tcp": set(), "udp": set()}
    raw = ""
    if find_bin("ss"):
        r = run("ss", "-H", "-tulnp")
        if r.returncode == 0:
            raw = r.stdout
    if not raw and find_bin("netstat"):
        r = run("netstat", "-tulnp")
        if r.returncode == 0:
            raw = r.stdout
    for line in raw.splitlines():
        fields = line.split()
        if len(fields) < 5:
            continue
        proto = fields[0].lower()
        if proto.startswith("tcp"):
            base_proto = "tcp"
            local = fields[3] if fields[1] in ("LISTEN", "UNCONN") else fields[3]
            if fields[1] not in ("LISTEN", "0") and "LISTEN" not in line:
                continue
        elif proto.startswith("udp"):
            base_proto = "udp"
            local = fields[3] if fields[1] in ("UNCONN", "ESTAB") else fields[3]
            if fields[1] == "ESTAB":
                continue
        else:
            continue
        # Handle netstat where State column for UDP may be absent
        if ":" not in local and len(fields) >= 4 and ":" in fields[3]:
            local = fields[3]
        elif ":" not in local and len(fields) >= 5 and ":" in fields[4]:
            local = fields[4]
        if ":" not in local:
            continue
        addr, port_s = local.rsplit(":", 1)
        if not port_s.isdigit():
            continue
        port = int(port_s)
        addr_clean = addr.split("%", 1)[0].strip("[]")
        procs = sorted(set(re.findall(r'\("([^"]+)"', line)))
        if not procs:
            m_np = re.search(r"\b[0-9]+/([A-Za-z0-9_.-]+)", line)
            if m_np:
                procs = [m_np[1]]
        owner = "/".join(procs) or "未知进程"
        all_open_ports[base_proto].add(port)
        is_loop = (addr_clean.startswith("127.") or addr_clean == "::1")
        if is_loop:
            loopback_rows.append((port, base_proto, addr_clean, owner))
        else:
            entry = public_rows.setdefault(port, {"protos": set(), "owners": set()})
            entry["protos"].add(base_proto)
            entry["owners"].add(owner)
    return public_rows, loopback_rows, all_open_ports


def hy2_managed_nodes():
    items = []
    if (CONFIG_DIR / "config.yaml").is_file() and PRIMARY_LISTEN:
        for part in PRIMARY_LISTEN.split(","):
            part = part.strip()
            if part:
                try:
                    items.append(("main", parse_span(part)))
                except ValueError:
                    pass
    nodes_root = CONFIG_DIR / "nodes"
    if nodes_root.is_dir() and not nodes_root.is_symlink():
        for d in sorted(nodes_root.iterdir()):
            nj = d / "node.json"
            if d.is_dir() and not d.is_symlink() and nj.is_file():
                try:
                    data = json.loads(nj.read_text(encoding="utf-8"))
                    items.append((data["name"], parse_span(str(data["ports"]))))
                except Exception:
                    pass
    return items


def ssh_protected_ports(public_rows):
    ports = {p for p, info in public_rows.items() if "tcp" in info["protos"] and "sshd" in info["owners"]}
    if SSH_CONFIG.is_file():
        try:
            for line in SSH_CONFIG.read_text(encoding="utf-8", errors="ignore").splitlines():
                line = line.split("#", 1)[0].strip()
                m = re.match(r"^Port\s+([0-9]{1,5})$", line, re.I)
                if m:
                    ports.add(int(m[1]))
        except OSError:
            pass
    if not ports:
        ports.add(22)
    return sorted(ports)


def parse_iptables_rules():
    rules = []
    policies = {"v4": "ACCEPT", "v6": "ACCEPT"}
    for fam, cmd in (("v4", "iptables"), ("v6", "ip6tables")):
        if not find_bin(cmd):
            continue
        r = run(cmd, "-S", "INPUT")
        if r.returncode != 0:
            continue
        for line in r.stdout.splitlines():
            mp = re.match(r"^-P INPUT (\S+)", line)
            if mp:
                policies[fam] = mp[1]
                continue
            if not line.startswith("-A INPUT "):
                continue
            pm = re.search(r" -p (tcp|udp)\b", line)
            dm = re.search(r" --dports? ([0-9:,]+)\b", line)
            jm = re.search(r" -j (ACCEPT|DROP|REJECT)\b", line)
            if not (pm and dm and jm) or "! --dport" in line:
                continue
            cm = re.search(r' --comment (?:"([^"]+)"|(\S+))', line)
            comment = (cm[1] or cm[2]) if cm else ""
            action = "ALLOW" if jm[1] == "ACCEPT" else "DROP"
            for tok in dm[1].split(","):
                a, sep, b = tok.partition(":")
                span = (int(a or 1), int(b or 65535)) if sep else (int(a), int(a))
                rules.append({"span": span, "proto": pm[1], "action": action, "fam": fam, "tag": comment})
    return rules, policies


def parse_ufw_rules():
    rules = []
    r = run("ufw", "status")
    default_in = "deny"
    rv = run("ufw", "status", "verbose")
    if rv.returncode == 0:
        m = re.search(r"Default:\s*(\S+)\s*\(incoming\)", rv.stdout, re.I)
        if m:
            default_in = m[1].lower()
    if r.returncode != 0:
        return rules, default_in
    for line in r.stdout.splitlines():
        if not re.search(r"\b(ALLOW|DENY|REJECT)\b", line):
            continue
        comment = ""
        if "#" in line:
            line, comment = line.split("#", 1)
            comment = comment.strip()
        is_v6 = "(v6)" in line
        clean = line.replace("(v6)", " ").strip()
        parts = clean.split()
        if len(parts) < 2:
            continue
        m = re.match(r"^([0-9]{1,5}(?::[0-9]{1,5})?)/(tcp|udp)$", parts[0])
        if not m:
            continue
        act = "ALLOW" if "ALLOW" in parts[1] else "DROP"
        span = parse_span(m[1])
        rules.append({"span": span, "proto": m[2], "action": act, "fam": "v6" if is_v6 else "v4", "tag": comment})
    return rules, default_in


def parse_firewalld_rules():
    rules = []
    zone = run("firewall-cmd", "--get-default-zone").stdout.strip() or "public"
    target = run("firewall-cmd", f"--zone={zone}", "--get-target").stdout.strip() or "default"
    ports_out = run("firewall-cmd", f"--zone={zone}", "--list-ports").stdout.split()
    for item in ports_out:
        m = re.match(r"^([0-9]{1,5}(?:-[0-9]{1,5})?)/(tcp|udp)$", item)
        if m:
            rules.append({"span": parse_span(m[1]), "proto": m[2], "action": "ALLOW", "fam": "v4+v6", "tag": zone})
    rich_out = run("firewall-cmd", f"--zone={zone}", "--list-rich-rules").stdout.splitlines()
    for line in rich_out:
        mp = re.search(r'port port="([0-9-]+)" protocol="(tcp|udp)"', line)
        if mp and ("drop" in line or "reject" in line):
            rules.append({"span": parse_span(mp[1]), "proto": mp[2], "action": "DROP", "fam": "v4+v6", "tag": BLOCK_TAG})
    return rules, zone, target


def inspect_nat_redirects(all_open_ports, hy2_nodes):
    entries = []
    if find_bin("nft"):
        r = run("nft", "-j", "list", "ruleset")
        if r.returncode == 0 and r.stdout.strip():
            try:
                data = json.loads(r.stdout).get("nftables", [])
            except ValueError:
                data = []
            for item in data:
                rule = item.get("rule", {})
                exprs = rule.get("expr", [])
                to_port = None
                for e in exprs:
                    for key in ("redirect", "dnat"):
                        if key in e and isinstance(e[key], dict):
                            p = e[key].get("port")
                            if isinstance(p, int):
                                to_port = p
                if to_port is None and not any("redirect" in e or "dnat" in e for e in exprs):
                    continue
                for e in exprs:
                    m = e.get("match", {})
                    lp = m.get("left", {}).get("payload", {})
                    if m.get("op") in ("==", "in") and lp.get("field") == "dport" and lp.get("protocol") in ("udp", "tcp"):
                        proto = lp["protocol"]
                        val = m.get("right")
                        spans = []
                        if isinstance(val, int):
                            spans.append((val, val))
                        elif isinstance(val, dict) and "range" in val and len(val["range"]) == 2:
                            spans.append((int(val["range"][0]), int(val["range"][1])))
                        for sp in spans:
                            tbl = rule.get("table", "")
                            alive = (to_port in all_open_ports[proto]) if to_port else True
                            entries.append({
                                "fam": rule.get("family", "inet"), "proto": proto, "span": sp,
                                "to_port": to_port, "source": f"nft:{tbl}", "alive": alive, "raw": None,
                            })
    for fam, save_cmd, cli_cmd in (("v4", "iptables-save", "iptables"), ("v6", "ip6tables-save", "ip6tables")):
        if not find_bin(save_cmd):
            continue
        r = run(save_cmd, "-t", "nat")
        if r.returncode != 0:
            continue
        for line in r.stdout.splitlines():
            if not line.startswith("-A PREROUTING "):
                continue
            pm = re.search(r" -p (udp|tcp)\b", line)
            dm = re.search(r" --dports? ([0-9:]+)\b", line)
            tm = re.search(r" -j (DNAT|REDIRECT)\b.*?(?:--to-destination :([0-9]+)|--to-ports ([0-9]+))", line)
            if not (pm and dm and tm) or "! --dport" in line:
                continue
            proto = pm[1]
            span = parse_span(dm[1])
            to_port = int(tm[2] or tm[3])
            is_hy2 = any(overlaps(span, hspan) and to_port == hspan[0] for _, hspan in hy2_nodes)
            alive = (to_port in all_open_ports[proto]) or is_hy2
            del_args = line.replace("-A PREROUTING ", "", 1).split()
            entries.append({
                "fam": fam, "proto": proto, "span": span, "to_port": to_port,
                "source": f"{cli_cmd}:nat", "alive": alive, "raw": (cli_cmd, del_args),
            })
    return entries


def merge_rule_views(rules):
    grouped = {}
    for r in rules:
        key = (r["span"], r["proto"], r["action"], r["tag"])
        item = grouped.setdefault(key, {"span": r["span"], "proto": r["proto"], "action": r["action"], "tag": r["tag"], "fams": set()})
        if r["fam"] == "v4+v6":
            item["fams"].update(("v4", "v6"))
        else:
            item["fams"].add(r["fam"])
    out = []
    for k in sorted(grouped, key=lambda x: (x[0][0], x[0][1], x[1], x[2])):
        it = grouped[k]
        fam_str = "IPv4+IPv6" if {"v4", "v6"} <= it["fams"] else ("IPv6" if "v6" in it["fams"] else "IPv4")
        tag = it["tag"]
        if tag == OPEN_TAG:
            owner_desc = "端口管理 (放行)"
        elif tag == BLOCK_TAG:
            owner_desc = "端口管理 (封禁)"
        elif tag.startswith("buds-hy2"):
            owner_desc = f"HY2 节点 ({tag})"
        elif tag:
            owner_desc = tag
        else:
            owner_desc = "系统/管理员规则"
        out.append((it["span"], it["proto"], it["action"], fam_str, owner_desc, tag))
    return out


def is_port_blocked(port, proto, backend, rules, default_allow):
    for r in rules:
        if r["proto"] == proto and r["span"][0] <= port <= r["span"][1]:
            return r["action"] == "DROP"
    return not default_allow


def cmd_list():
    backend = detect_backend()
    public_rows, loopback_rows, all_open_ports = collect_listeners()
    hy2_nodes = hy2_managed_nodes()
    ssh_ports = ssh_protected_ports(public_rows)

    rules = []
    default_allow = True
    if backend == "ufw":
        rules, def_in = parse_ufw_rules()
        default_allow = (def_in == "allow")
        backend_desc = f"UFW (已启用 · 入站默认策略: {def_in.upper()} · 自动持久化)"
    elif backend == "firewalld":
        rules, zone, target = parse_firewalld_rules()
        default_allow = (target.upper() == "ACCEPT")
        backend_desc = f"firewalld (默认区域: {zone} · 策略: {target} · runtime+permanent)"
    elif backend == "iptables":
        rules, pol = parse_iptables_rules()
        default_allow = (pol["v4"] == "ACCEPT")
        persist_mode = "netfilter-persistent" if find_bin("netfilter-persistent") else (
            "/etc/iptables/rules.v4" if IPT_V4.parent.is_dir() else (
                "/etc/init.d/iptables" if IPT_INIT.is_file() else "仅运行时"))
        backend_desc = f"iptables/ip6tables (IPv4 默认: {pol['v4']} · IPv6 默认: {pol['v6']} · 持久化: {persist_mode})"
    elif backend == "nftables":
        backend_desc = "nftables 原生规则集"
    else:
        backend_desc = "未检测到受管主机防火墙（端口可达性取决于容器映射与云安全组）"

    print(f"\n▌ 主机防火墙与开放端口总览\n  防火墙后端：{backend_desc}")

    merged = merge_rule_views(rules)
    print("\n  [1] 显式防火墙端口规则（放行 / 封禁）")
    if not merged:
        print("      （当前无显式单端口规则，入站按默认策略执行）")
    else:
        print(f"      {'端口/范围':<14}  {'协议':<5}  {'动作':<10}  {'地址族':<10}  {'监听状态':<14}  规则归属")
        for span, proto, action, fam_str, owner_desc, _ in merged:
            active_procs = set()
            for p, info in public_rows.items():
                if span[0] <= p <= span[1] and proto in info["protos"]:
                    active_procs.update(info["owners"])
            listen_str = ",".join(sorted(active_procs)) if active_procs else "待监听"
            act_str = "✔ ALLOW" if action == "ALLOW" else "✖ DROP"
            print(f"      {fmt_span(span):<14}  {proto.upper():<5}  {act_str:<9}  {fam_str:<10}  {listen_str:<14}  {owner_desc}")

    print("\n  [2] 本机公网监听端口与实际可达状态")
    if not public_rows:
        print("      （未检测到绑定在 0.0.0.0 / :: 的公网监听套接字）")
    else:
        print(f"      {'端口':<8}  {'协议':<8}  {'进程':<16}  {'状态与备注'}")
        for port in sorted(public_rows):
            info = public_rows[port]
            protos = sorted(info["protos"])
            proto_label = "+".join(p.upper() for p in protos)
            owner = ",".join(sorted(info["owners"]))
            blocked = [p.upper() for p in protos if is_port_blocked(port, p, backend, rules, default_allow)]
            notes = []
            if port in ssh_ports and "tcp" in protos:
                notes.append("SSH 防失联保护")
            for n_name, n_span in hy2_nodes:
                if n_span[0] == port and "udp" in protos:
                    hop = f"，跳跃范围 {fmt_span(n_span)}" if n_span[1] > n_span[0] else ""
                    notes.append(f"HY2 节点 [{n_name}]{hop}")
            if len(blocked) == len(protos):
                state = "✖ 防火墙已封禁"
            elif blocked:
                state = f"⚠ 部分封禁 ({','.join(blocked)} 已拦截)"
            else:
                state = "✔ 公网开放"
            extra = f"（{'；'.join(notes)}）" if notes else ""
            print(f"      {port:<8}  {proto_label:<8}  {owner:<16}  {state}{extra}")

    if loopback_rows:
        summary = "、".join(f"{p}/{pr}({ow})" for p, pr, _, ow in sorted(set(loopback_rows))[:8])
        more = f" 等共 {len(set(loopback_rows))} 项" if len(set(loopback_rows)) > 8 else ""
        print(f"\n  [附] 仅本机回环监听（外部不可直连）：{summary}{more}")

    redirects = inspect_nat_redirects(all_open_ports, hy2_nodes)
    if redirects:
        print("\n  [3] NAT 端口转发 / PREROUTING 重定向巡检")
        seen_red = set()
        for r in redirects:
            key = (r["fam"], r["proto"], r["span"], r["to_port"], r["source"])
            if key in seen_red:
                continue
            seen_red.add(key)
            to_str = f":{r['to_port']}" if r["to_port"] else "本地基准端口"
            if r["alive"]:
                st = "✔ 正常生效"
            else:
                st = f"⚠ 残留死规则（目标 {to_str} 无监听进程，会劫持该段流量！可用 buds hy2 ports clean-dnat 清理）"
            print(f"      {r['fam']} {r['proto'].upper()} {fmt_span(r['span'])} -> {to_str} ({r['source']}) · {st}")
    print("  说明：云厂商控制台安全组（若有）独立于主机系统防火墙，请确保云端安全组同步放行。")


def ufw_ipv6_enabled():
    if UFW_DEFAULT.is_file():
        txt = UFW_DEFAULT.read_text(encoding="utf-8", errors="ignore")
        return bool(re.search(r"^[ \t]*IPV6=[\"']?yes", txt, re.M | re.I))
    return False


def delete_ufw_matching(span, proto, only_tag=None):
    colon_spec = fmt_span(span, ":")
    target_tok = f"{colon_spec}/{proto}"
    r = run("ufw", "status", "numbered")
    if r.returncode != 0:
        return
    nums = []
    for line in r.stdout.splitlines():
        m = re.match(r"^\[\s*([0-9]+)\]\s+(.*)$", line)
        if not m:
            continue
        num, rest = int(m[1]), m[2]
        comment = rest.split("#", 1)[1].strip() if "#" in rest else ""
        if only_tag and comment != only_tag:
            continue
        head = rest.split("#", 1)[0].replace("(v6)", " ").split()
        if head and head[0] == target_tok:
            nums.append(num)
    for num in sorted(nums, reverse=True):
        run("ufw", "--force", "delete", str(num))


def delete_iptables_matching(cmd, table, chain, proto, colon_spec, tags=None):
    r = run(cmd, "-t", table, "-S", chain)
    if r.returncode != 0:
        return 0
    removed = 0
    for line in r.stdout.splitlines():
        if not line.startswith(f"-A {chain} "):
            continue
        if f" -p {proto} " not in line:
            continue
        dm = re.search(r" --dports? ([0-9:]+)\b", line)
        if not dm or dm[1] != colon_spec:
            continue
        cm = re.search(r' --comment (?:"([^"]+)"|(\S+))', line)
        comment = (cm[1] or cm[2]) if cm else ""
        if tags is not None and comment not in tags:
            continue
        del_args = line.replace(f"-A {chain} ", "", 1).split()
        if run(cmd, "-t", table, "-D", chain, *del_args).returncode == 0:
            removed += 1
    return removed


def cmd_open(raw_items, proto):
    specs = parse_port_specs(raw_items, proto)
    backend = detect_backend()
    if backend in ("none", "nftables") and not find_bin("iptables"):
        raise ValueError("当前环境未检测到可管理的 UFW / firewalld / iptables 防火墙。")
    hy2_nodes = hy2_managed_nodes()
    for span, p in specs:
        if p == "udp":
            for n_name, n_span in hy2_nodes:
                if n_span[1] > n_span[0] and overlaps(span, (n_span[0] + 1, n_span[1])):
                    print(f"⚠ 提示：UDP {fmt_span(span)} 与 HY2 节点 [{n_name}] 的跳跃重定向段 ({n_span[0]+1}-{n_span[1]}) 重叠，外部 UDP 包可能被转发至 :{n_span[0]}。", file=sys.stderr)

    persist_note = ""
    if backend == "ufw":
        fams = ["0.0.0.0/0"] + (["::/0"] if ufw_ipv6_enabled() else [])
        for span, p in specs:
            delete_ufw_matching(span, p, only_tag=BLOCK_TAG)
            colon_spec = fmt_span(span, ":")
            for src in fams:
                run("ufw", "allow", "in", "proto", p, "from", src, "to", "any", "port", colon_spec, "comment", OPEN_TAG, check=True)
        persist_note = "UFW 规则已即时生效并持久化"
    elif backend == "firewalld":
        zone = run("firewall-cmd", "--get-default-zone").stdout.strip() or "public"
        for span, p in specs:
            dash_spec = fmt_span(span, "-")
            rich = f'rule port port="{dash_spec}" protocol="{p}" drop'
            for extra in ([], ["--permanent"]):
                run("firewall-cmd", f"--zone={zone}", *extra, f"--remove-rich-rule={rich}")
                run("firewall-cmd", f"--zone={zone}", *extra, f"--add-port={dash_spec}/{p}", check=True)
        persist_note = f"firewalld ({zone}) 已在运行时与永久配置同步生效"
    else:
        cmds = ["iptables"] + (["ip6tables"] if find_bin("ip6tables") else [])
        for span, p in specs:
            colon_spec = fmt_span(span, ":")
            for cmd in cmds:
                delete_iptables_matching(cmd, "filter", "INPUT", p, colon_spec, tags={BLOCK_TAG})
                check_args = ["-p", p, "--dport", colon_spec, "-m", "comment", "--comment", OPEN_TAG, "-j", "ACCEPT"]
                if run(cmd, "-C", "INPUT", *check_args).returncode != 0:
                    run(cmd, "-I", "INPUT", "1", *check_args, check=True)
                if p == "udp" and run(cmd, "-t", "nat", "-S", "PREROUTING").returncode == 0:
                    if run(cmd, "-t", "nat", "-C", "PREROUTING", *check_args).returncode != 0:
                        run(cmd, "-t", "nat", "-I", "PREROUTING", "1", *check_args)
        persist_note = persist_iptables()

    summary = "、".join(f"{fmt_span(s)}/{p.upper()}" for s, p in specs)
    print(f"✔ 已开放端口：{summary}（{persist_note}）。")


def cmd_close(raw_items, proto, assume_yes=False):
    specs = parse_port_specs(raw_items, proto)
    backend = detect_backend()
    if backend in ("none", "nftables") and not find_bin("iptables"):
        raise ValueError("当前环境未检测到可管理的 UFW / firewalld / iptables 防火墙。")
    public_rows, _, _ = collect_listeners()
    ssh_ports = ssh_protected_ports(public_rows)
    hy2_nodes = hy2_managed_nodes()

    for span, p in specs:
        if p == "tcp":
            for sp in ssh_ports:
                if span[0] <= sp <= span[1]:
                    raise ValueError(f"安全拦截：拒绝关闭当前 SSH 远程管理端口 {sp}/TCP，防止服务器失联锁死！")
        if p == "udp":
            for n_name, n_span in hy2_nodes:
                if overlaps(span, n_span):
                    raise ValueError(f"安全拦截：UDP {fmt_span(span)} 与托管 HY2 节点 [{n_name}] ({fmt_span(n_span)}) 重叠，请在 A 区管理节点。")
        if p == "tcp" and not assume_yes:
            for wp in (80, 443):
                if span[0] <= wp <= span[1] and wp in public_rows and "tcp" in public_rows[wp]["protos"]:
                    owners = ",".join(sorted(public_rows[wp]["owners"]))
                    raise ValueError(f"共存保护：端口 {wp}/TCP 正由网站服务 ({owners}) 监听，如确认外部封禁请加 --yes。")

    persist_note = ""
    if backend == "ufw":
        _, def_in = parse_ufw_rules()
        fams = ["0.0.0.0/0"] + (["::/0"] if ufw_ipv6_enabled() else [])
        for span, p in specs:
            delete_ufw_matching(span, p, only_tag=None)
            if def_in == "allow":
                colon_spec = fmt_span(span, ":")
                for src in fams:
                    run("ufw", "deny", "in", "proto", p, "from", src, "to", "any", "port", colon_spec, "comment", BLOCK_TAG, check=True)
        persist_note = "UFW 规则已更新并持久化"
    elif backend == "firewalld":
        _, zone, target = parse_firewalld_rules()
        for span, p in specs:
            dash_spec = fmt_span(span, "-")
            rich = f'rule port port="{dash_spec}" protocol="{p}" drop'
            for extra in ([], ["--permanent"]):
                run("firewall-cmd", f"--zone={zone}", *extra, f"--remove-port={dash_spec}/{p}")
                if target.upper() == "ACCEPT":
                    run("firewall-cmd", f"--zone={zone}", *extra, f"--add-rich-rule={rich}", check=True)
        persist_note = f"firewalld ({zone}) 已更新并持久化"
    else:
        _, pol = parse_iptables_rules()
        cmds = ["iptables"] + (["ip6tables"] if find_bin("ip6tables") else [])
        for span, p in specs:
            colon_spec = fmt_span(span, ":")
            for cmd in cmds:
                fam = "v6" if cmd == "ip6tables" else "v4"
                delete_iptables_matching(cmd, "filter", "INPUT", p, colon_spec, tags={OPEN_TAG, ""})
                delete_iptables_matching(cmd, "nat", "PREROUTING", p, colon_spec, tags={OPEN_TAG})
                if pol.get(fam, "ACCEPT") == "ACCEPT":
                    delete_iptables_matching(cmd, "filter", "INPUT", p, colon_spec, tags={BLOCK_TAG})
                    stateful = ["!", "-i", "lo", "-p", p, "--dport", colon_spec,
                                "-m", "conntrack", "--ctstate", "NEW",
                                "-m", "comment", "--comment", BLOCK_TAG, "-j", "DROP"]
                    if run(cmd, "-I", "INPUT", "1", *stateful).returncode != 0:
                        fallback = ["!", "-i", "lo", "-p", p, "--dport", colon_spec,
                                    "-m", "comment", "--comment", BLOCK_TAG, "-j", "DROP"]
                        run(cmd, "-I", "INPUT", "1", *fallback, check=True)
        persist_note = persist_iptables()

    summary = "、".join(f"{fmt_span(s)}/{p.upper()}" for s, p in specs)
    print(f"✔ 已关闭外部端口访问：{summary}（本机 127.0.0.1 回环与已建立出站回包不受影响 · {persist_note}）。")


def cmd_check(raw_items):
    ports_to_check = []
    for raw in raw_items:
        for tok in re.split(r"[\s,]+", raw.strip()):
            if not tok:
                continue
            tok = tok.split("/", 1)[0]
            lo, hi = parse_span(tok)
            if hi - lo > 32:
                ports_to_check.extend([lo, hi])
            else:
                ports_to_check.extend(range(lo, hi + 1))
    if not ports_to_check:
        raise ValueError("请输入要诊断的端口号（如 buds hy2 ports check 8880 54987）。")

    backend = detect_backend()
    public_rows, loopback_rows, all_open_ports = collect_listeners()
    hy2_nodes = hy2_managed_nodes()
    redirects = inspect_nat_redirects(all_open_ports, hy2_nodes)
    rules, default_allow = [], True
    if backend == "ufw":
        rules, def_in = parse_ufw_rules()
        default_allow = (def_in == "allow")
    elif backend == "firewalld":
        rules, _, target = parse_firewalld_rules()
        default_allow = (target.upper() == "ACCEPT")
    elif backend == "iptables":
        rules, pol = parse_iptables_rules()
        default_allow = (pol["v4"] == "ACCEPT")

    reserved_spans = []
    if SYSCTL_RESERVED.is_file():
        for part in SYSCTL_RESERVED.read_text(encoding="utf-8", errors="ignore").strip().split(","):
            if part.strip():
                try:
                    reserved_spans.append(parse_span(part.strip()))
                except ValueError:
                    pass

    print("\n▌ 端口占用、防火墙与转发劫持诊断")
    for port in dict.fromkeys(ports_to_check):
        pub = public_rows.get(port)
        loops = [(pr, ow) for p, pr, _, ow in loopback_rows if p == port]
        listen_parts = []
        if pub:
            listen_parts.append(f"公网 {'+'.join(sorted(x.upper() for x in pub['protos']))} ({','.join(sorted(pub['owners']))})")
        if loops:
            listen_parts.append("回环 " + ",".join(f"{pr.upper()}:{ow}" for pr, ow in sorted(set(loops))))
        listen_desc = "；".join(listen_parts) or "空闲（无进程监听）"
        tcp_st = "封禁" if is_port_blocked(port, "tcp", backend, rules, default_allow) else "放行"
        udp_st = "封禁" if is_port_blocked(port, "udp", backend, rules, default_allow) else "放行"
        hijacks = [r for r in redirects if r["span"][0] <= port <= r["span"][1]]
        hj_desc = "无"
        if hijacks:
            hj_desc = "；".join(
                f"{r['fam']} {r['proto'].upper()} -> :{r['to_port']} ({'正常' if r['alive'] else '⚠死端口劫持'})"
                for r in hijacks
            )
        res_note = " · 已列入内核源端口保留" if any(s[0] <= port <= s[1] for s in reserved_spans) else ""
        print(f"  端口 {port:<5} │ 监听: {listen_desc} │ 防火墙: TCP {tcp_st} / UDP {udp_st} │ PREROUTING转发: {hj_desc}{res_note}")


def cmd_clean_dnat(assume_yes=False):
    _, _, all_open_ports = collect_listeners()
    hy2_nodes = hy2_managed_nodes()
    redirects = inspect_nat_redirects(all_open_ports, hy2_nodes)
    orphans = [r for r in redirects if not r["alive"] and r["raw"] is not None]
    if not orphans:
        print("✔ 未检测到指向无监听死端口的残留 iptables/ip6tables PREROUTING 转发规则。")
        return
    print("检测到以下指向无监听死端口的残留 PREROUTING 转发规则：")
    for r in orphans:
        print(f"  - {r['fam']} {r['proto'].upper()} {fmt_span(r['span'])} -> :{r['to_port']} ({r['source']})")
    if not assume_yes:
        raise ValueError("请确认以上规则对应的旧服务已停用，附加 --yes 执行清理（或在 C 区第 4 项确认清理）。")
    removed = 0
    for r in orphans:
        cli_cmd, del_args = r["raw"]
        while run(cli_cmd, "-t", "nat", "-D", "PREROUTING", *del_args).returncode == 0:
            removed += 1
    persist_note = persist_iptables()
    print(f"✔ 已清理 {removed} 条残留 PREROUTING 转发规则（{persist_note}）。")


def cmd_reset(assume_yes=False):
    if not assume_yes:
        raise ValueError("清空全部由端口管理器添加的放行/封禁规则须附加 --yes。")
    backend = detect_backend()
    removed = 0
    if backend == "ufw":
        r = run("ufw", "status", "numbered")
        nums = []
        for line in r.stdout.splitlines():
            m = re.match(r"^\[\s*([0-9]+)\]\s+.*#\s*(buds-open-port|buds-port-block)\s*$", line)
            if m:
                nums.append(int(m[1]))
        for num in sorted(nums, reverse=True):
            if run("ufw", "--force", "delete", str(num)).returncode == 0:
                removed += 1
        persist_note = "UFW 已同步持久化"
    elif backend == "firewalld":
        zone = run("firewall-cmd", "--get-default-zone").stdout.strip() or "public"
        for line in run("firewall-cmd", f"--zone={zone}", "--list-rich-rules").stdout.splitlines():
            if "port port=" in line and "drop" in line:
                for extra in ([], ["--permanent"]):
                    run("firewall-cmd", f"--zone={zone}", *extra, f"--remove-rich-rule={line}")
                removed += 1
        persist_note = f"firewalld ({zone}) 已同步"
    else:
        for cmd in ("iptables", "ip6tables"):
            if not find_bin(cmd):
                continue
            for table, chain in (("filter", "INPUT"), ("nat", "PREROUTING")):
                r = run(cmd, "-t", table, "-S", chain)
                if r.returncode != 0:
                    continue
                for line in r.stdout.splitlines():
                    if not line.startswith(f"-A {chain} "):
                        continue
                    if f"--comment {OPEN_TAG}" in line or f'--comment "{OPEN_TAG}"' in line or \
                       f"--comment {BLOCK_TAG}" in line or f'--comment "{BLOCK_TAG}"' in line:
                        del_args = line.replace(f"-A {chain} ", "", 1).split()
                        if run(cmd, "-t", table, "-D", chain, *del_args).returncode == 0:
                            removed += 1
        persist_note = persist_iptables()
    if STATE_FILE.is_file():
        STATE_FILE.unlink()
    print(f"✔ 已移除 {removed} 条由端口管理器创建的自定义端口规则（HY2 节点与系统原有规则保持不变 · {persist_note}）。")


def main():
    os.umask(0o077)
    action = ARGS[0] if ARGS else "list"
    rest = ARGS[1:]
    if action in ("list", "status", "show"):
        if rest:
            raise ValueError("用法：buds hy2 ports list")
        cmd_list()
        return
    if action in ("open", "close"):
        proto = "both"
        assume_yes = False
        items = []
        i = 0
        while i < len(rest):
            arg = rest[i]
            if arg in ("--proto", "-p") and i + 1 < len(rest):
                proto = rest[i + 1].lower()
                i += 2
            elif arg.startswith("--proto="):
                proto = arg.split("=", 1)[1].lower()
                i += 1
            elif arg in ("--tcp",):
                proto = "tcp"; i += 1
            elif arg in ("--udp",):
                proto = "udp"; i += 1
            elif arg in ("--both",):
                proto = "both"; i += 1
            elif arg in ("--yes", "-y"):
                assume_yes = True; i += 1
            elif arg.startswith("-"):
                raise ValueError(f"未知选项：{arg}")
            else:
                items.append(arg); i += 1
        if proto in ("tcp+udp", "all"):
            proto = "both"
        if action == "open":
            cmd_open(items, proto)
        else:
            cmd_close(items, proto, assume_yes=assume_yes)
        return
    if action == "check":
        cmd_check(rest)
        return
    if action == "clean-dnat":
        assume_yes = any(a in ("--yes", "-y") for a in rest)
        if any(a not in ("--yes", "-y") for a in rest):
            raise ValueError("用法：buds hy2 ports clean-dnat [--yes]")
        cmd_clean_dnat(assume_yes=assume_yes)
        return
    if action == "reset":
        assume_yes = any(a in ("--yes", "-y") for a in rest)
        if any(a not in ("--yes", "-y") for a in rest):
            raise ValueError("用法：buds hy2 ports reset [--yes]")
        cmd_reset(assume_yes=assume_yes)
        return
    raise ValueError(
        "用法：buds hy2 ports {list | open <端口...> [--proto both|tcp|udp] | close <端口...> [--proto both|tcp|udp] [--yes] | check <端口...> | clean-dnat [--yes] | reset [--yes]}"
    )


try:
    main()
except ValueError as err:
    sys.exit(str(err))
except subprocess.CalledProcessError as err:
    sys.exit((err.stderr or err.stdout or "防火墙命令执行失败。").strip())
except subprocess.TimeoutExpired:
    sys.exit("防火墙命令执行超时。")
PORTS_PY
}

ports_manage() (
    local action=${1:-list}
    command -v python3 >/dev/null 2>&1 || { echo "端口管理需要系统安装 python3。" >&2; return 1; }
    if [[ "$action" != list && "$action" != status && "$action" != show && "$action" != check ]] && command -v flock >/dev/null 2>&1; then
        exec 7>/run/buds-hy2-ports.lock && flock -x 7 || return 1
    fi
    ports_tool "$@"
)

ports_options() {
    panel_choices "$C_GREEN" "$1" '查看已开放端口' '一键开放端口' '一键关闭端口' \
        '清理残留转发规则' '检测端口占用劫持' '清空托管开放规则'
}

ports_pick_proto() {
    local raw_ports=$1 p_choice
    if [[ "$raw_ports" == */* ]]; then
        echo "both"
        return 0
    fi
    read -rp '选择协议 [1. TCP+UDP (默认)  2. 仅 TCP  3. 仅 UDP]：' p_choice || return 1
    case "${p_choice:-1}" in
        1|both|all) echo "both" ;;
        2|tcp|TCP) echo "tcp" ;;
        3|udp|UDP) echo "udp" ;;
        *) echo "请输入 1、2 或 3。" >&2; return 1 ;;
    esac
}

ports_menu() {
    local choice raw_ports proto confirm
    while true; do
        panel_clear
        panel_section "$C_GREEN" 'C 端口与防火墙管理'
        echo '自动适配 UFW / firewalld / iptables+ip6tables 并持久化，内置防 SSH 失联与残留转发巡检。'
        ports_options "$(panel_width)"
        echo '  0. 返回首页'
        read -rp 'C 区操作编号（0–6）：' choice || return 0
        case "$choice" in
            1) ports_manage list || true ;;
            2)
                echo '支持单端口、多个端口或连续范围，如：17456 8880 15440 40000-40010（也可直接带 /tcp 或 /udp）'
                read -rp '输入要开放的端口或范围（回车取消）：' raw_ports || return 0
                if [[ -z "${raw_ports// /}" ]]; then continue; fi
                if proto=$(ports_pick_proto "$raw_ports"); then
                    ports_manage open "$raw_ports" --proto "$proto" || echo '开放端口未完成，请核对上方提示。'
                fi ;;
            3)
                echo '关闭外部对指定端口的入站访问（自动保护当前 SSH 端口、HY2 节点端口及本机 127.0.0.1 回环通信）'
                read -rp '输入要关闭的端口或范围（回车取消）：' raw_ports || return 0
                if [[ -z "${raw_ports// /}" ]]; then continue; fi
                if proto=$(ports_pick_proto "$raw_ports"); then
                    read -rp "确认关闭外部访问 [${raw_ports}] (${proto^^})？[y/N] " confirm || return 0
                    if [[ "${confirm,,}" == y ]]; then
                        ports_manage close "$raw_ports" --proto "$proto" --yes || echo '关闭端口未完成，请核对上方提示。'
                    else
                        echo '已取消关闭端口。'
                    fi
                fi ;;
            4)
                if ! ports_manage clean-dnat; then
                    read -rp '确认清理以上指向无监听死端口的残留 PREROUTING 转发规则？[y/N] ' confirm || return 0
                    if [[ "${confirm,,}" == y ]]; then
                        ports_manage clean-dnat --yes || echo '清理未完成，请检查权限与防火墙状态。'
                    else
                        echo '已取消清理。'
                    fi
                fi ;;
            5)
                read -rp '输入要诊断的端口号（多个用空格或逗号分隔，回车取消）：' raw_ports || return 0
                if [[ -z "${raw_ports// /}" ]]; then continue; fi
                ports_manage check "$raw_ports" || true ;;
            6)
                read -rp '确认清空由端口管理器添加的全部自定义放行/封禁规则（不影响 HY2 节点与原有服务）？[y/N] ' confirm || return 0
                if [[ "${confirm,,}" == y ]]; then
                    ports_manage reset --yes || echo '清空未完成，请检查上方提示。'
                else
                    echo '已取消清空。'
                fi ;;
            0|'') return 0 ;;
            *) echo '请输入 C 区的 1–6，或输入 0 返回首页。' ;;
        esac
        panel_pause 'C 区' || return 0
    done
}

panel_clear() {
    if [[ -t 1 && "${TERM:-dumb}" != dumb ]]; then printf '\033[H\033[2J'; fi
}

panel_width() {
    local rows width=
    if [[ -t 0 ]]; then
        read -r rows width < <(stty size 2>/dev/null) || width=
    fi
    [[ "$width" =~ ^[1-9][0-9]{0,3}$ ]] || width=${COLUMNS:-80}
    [[ "$width" =~ ^[1-9][0-9]{0,3}$ ]] || width=80
    printf '%s\n' "$width"
}

panel_logo() {
    local width=$1 i
    local -a buds=('█▀▀█ █  █ █▀▀▄ █▀▀▀' '█▀▀▄ █  █ █  █ ▀▀▀█' '█  █ █  █ █  █    █' '▀▀▀▀ ▀▀▀▀ ▀▀▀  ▀▀▀▀')
    local -a hy2=('█  █ █  █ █▀▀█' '█▀▀█ ▀██▀   ▄▀' '█  █   █  ▄▀' '▀  ▀   ▀  ▀▀▀▀')
    if (( width >= 48 )); then
        printf '       %b✧                                      ✦%b\n' "$C_SPARK" "$C_RESET"
    else
        printf '       %b✧    ✦%b\n' "$C_SPARK" "$C_RESET"
    fi
    if (( width >= 38 )); then
        for i in "${!buds[@]}"; do
            printf '  %b%s%b   %b%s%b\n' "$C_ORANGE_BOLD" "${buds[i]}" "$C_RESET" "$C_GRAY_LIGHT" "${hy2[i]}" "$C_RESET"
        done
    else
        printf "  ${C_ORANGE_BOLD}%s${C_RESET}\n" "${buds[@]}"
        printf "  ${C_GRAY_LIGHT}%s${C_RESET}\n" "${hy2[@]}"
    fi
    if (( width >= 52 )); then
        printf '  %bHysteria 2 High-Performance Protocol Suite%b  %bv%s%b\n' "$C_GRAY_LIGHT" "$C_RESET" "$C_CYAN" "$SCRIPT_VERSION" "$C_RESET"
    else
        printf '  %bHysteria 2%b  %bv%s%b\n' "$C_GRAY_LIGHT" "$C_RESET" "$C_CYAN" "$SCRIPT_VERSION" "$C_RESET"
    fi
}

panel_section() {
    printf '\n%b▌ %s%b\n' "$1" "$2" "$C_RESET"
}

panel_choices() {
    local accent=$1 width=$2 count=1 index=0 label non_ascii cells
    shift 2
    local LC_ALL=C
    if (( width >= 80 )); then count=3
    elif (( width >= 52 )); then count=2; fi
    for label in "$@"; do
        index=$((index + 1))
        printf ' %b%2d.%b %s' "$accent" "$index" "$C_RESET" "$label"
        if (( index % count == 0 || index == $# )); then
            printf '\n'
        else
            # 当前选项只有 ASCII 和三字节中文字符；中文在终端占两格。
            non_ascii=${label//[[:print:]]/}
            cells=$(( ${#label} - ${#non_ascii} / 3 ))
            printf '%*s' "$((21 - cells))" ''
        fi
    done
}

panel_pause() {
    if [[ -t 0 && -t 1 ]]; then
        local key
        printf '\n'
        IFS= read -rp "按回车返回$1… " key
    fi
}

nodes_quick_add() {
    local name rc
    printf '\nHysteria 2 新节点安装\n\n'
    while true; do
        read -rp '节点名称（回车自动，输入 0 取消）：' name || return 0
        if [[ "$name" == 0 ]]; then return 0; fi
        name=${name:-node-$(date +%m%d%H%M%S)-$RANDOM}
        if [[ ! "$name" =~ ^[a-z0-9][a-z0-9_-]{0,30}$ || "$name" == main ]]; then
            echo '请输入 1–31 位小写字母、数字、下划线或短横线，名称以字母或数字开头。'
            continue
        fi
        if nodes_manage quick-add "$name"; then break; else rc=$?; fi
        if (( rc != 3 )); then return "$rc"; fi
    done
    nodes_manage link "$name" || printf '节点已启动。可在节点菜单重新查看 %s 的连接链接。\n' "$name"
}

nodes_edit_menu() {
    local name=$1 choice flag value prompt confirm
    local -a packages
    if [[ "$name" == main ]] && has_systemd && command -v python3 >/dev/null && ! python3 -I -c 'import yaml' 2>/dev/null; then
        if command -v apt-get >/dev/null; then packages=(apt-get install -y python3-yaml)
        elif command -v dnf >/dev/null; then packages=(dnf install -y python3-pyyaml)
        elif command -v yum >/dev/null; then packages=(yum install -y python3-pyyaml)
        elif command -v pacman >/dev/null; then packages=(pacman -S --needed --noconfirm python-yaml)
        else echo '编辑主节点需要系统 Python 3 的 PyYAML 包。'; panel_pause 'A 区' || true; return 0; fi
        echo "编辑主节点需要 PyYAML 读取现有配置。将执行：${packages[*]}"
        read -rp '现在安装此依赖？[y/N] ' confirm || return 0
        [[ "${confirm,,}" == y ]] || return 0
        if ! "${packages[@]}" || ! python3 -I -c 'import yaml'; then
            echo '依赖尚未就绪，请核对软件源后重试。'; panel_pause 'A 区' || true; return 0
        fi
    fi
    while true; do
        panel_clear
        printf '\n编辑节点 %s\n\n' "$name"
        if ! nodes_manage detail "$name"; then panel_pause 'A 区' || true; return 0; fi
        echo '改端口或密码会短暂重启这个运行中的节点。完成后请重新导入它的链接。'
        printf '%s\n' '1. 访问地址      2. 本地 UDP 端口' \
            '3. 公网端口映射  4. 重新生成认证和混淆密码' \
            '5. 单独更换认证或混淆密码'
        echo '6. 更换伪装网站'
        if [[ "$name" != main ]]; then echo '7. 选择 TLS 证书'; fi
        echo '0. 返回 A 区'
        read -rp '请选择要修改的设置：' choice || return 0
        case "$choice" in
            1) flag=--domain; prompt='输入已指向这台服务器的域名或 IPv4，如 hy.example.com（回车取消）：'
               if [[ "$name" == main ]]; then echo '新地址须在当前主节点证书覆盖范围内。'; fi ;;
            2) flag=--ports
               nodes_manage port-guide "$name" || { panel_pause '编辑菜单' || return 0; continue; }
               prompt='输入本地 UDP 单端口、跳跃范围、auto 或 auto:32（回车取消）：' ;;
            3) flag=--public-ports
               echo '普通 VPS 输入 same 即可。NAT 用户请照抄服务商分给你的公网 UDP 端口或范围。'
               echo '例如公网 31000 转发到本机 24443，这里填 31000。本机无法检测服务商分配了哪些端口。'
               prompt='输入 1–65535 的端口、连续范围（如 31000-31031）或 same（回车取消）：' ;;
            4)
                read -rp '替换两种密码后需重新导入客户端配置。确认？[y/N] ' value || return 0
                if [[ "${value,,}" == y ]]; then
                    nodes_manage edit "$name" --auth random --obfs random || echo '密码更新未完成。'
                    panel_pause '编辑菜单' || return 0
                fi
                continue ;;
            5)
                echo '认证密码用于登录节点；混淆密码须与客户端的 Salamander 设置一致。'
                echo '输入时屏幕不会显示字符。支持 8–128 位字母、数字和 _.@+!%*=-，需输入两次。'
                read -rp '1. 自定认证密码  2. 自定混淆密码  3. 随机认证密码  4. 随机混淆密码  0. 取消：' value || return 0
                case "$value" in
                    1) nodes_manage edit "$name" --auth custom || echo '密码更新未完成。' ;;
                    2) nodes_manage edit "$name" --obfs custom || echo '密码更新未完成。' ;;
                    3|4)
                        flag=--auth; [[ "$value" != 4 ]] || flag=--obfs
                        read -rp '确认生成新密码？旧客户端需重新导入。[y/N] ' confirm || return 0
                        [[ "${confirm,,}" == y ]] || continue
                        nodes_manage edit "$name" "$flag" random || echo '密码更新未完成。' ;;
                    *) continue ;;
                esac
                panel_pause '编辑菜单' || return 0
                continue ;;
            7) if [[ "$name" == main ]]; then echo "主节点请从 1–6 中选择。"; panel_pause "编辑菜单" || return 0; continue; fi
               echo '建议填 auto 自动选择。self 会生成带指纹的自签名证书；shared 需要主证书覆盖这个地址。'
               flag=--tls; prompt='输入 auto、self 或 shared（回车取消）：' ;;
            6) echo '伪装网站用于回应普通 HTTPS 访问。它不会改变节点地址或 WARP 规则。'
               flag=--masquerade; prompt='输入完整 HTTPS 网址，如 https://www.example.org/（回车取消）：' ;;
            0|'') return 0 ;;
            *) echo '请输入有效编号。'; panel_pause '编辑菜单' || return 0; continue ;;
        esac
        while true; do
            read -rp "$prompt" value || return 0
            [[ -n "$value" ]] || break
            read -rp "将把节点 $name 的这项设置改为 $value。确认提交？[y/N] " confirm || return 0
            [[ "${confirm,,}" == y ]] || break
            if nodes_manage edit "$name" "$flag" "$value"; then
                echo '请在A 区选 3 或 4 获取最新链接或配置。'
                panel_pause '编辑菜单' || return 0
                break
            fi
            echo '修改未完成。请按上方提示处理，或重新输入；回车返回。'
        done
    done
}

nodes_options() {
    panel_choices "$C_ORANGE_BOLD" "$1" '节点列表与端口' '一键新增节点' '连接链接' '客户端配置' \
        '运行状态' '最近日志' '启动节点' '停止节点' '重启节点' '编辑端口、密码等设置' \
        '删除附加节点' '主节点模拟续签' '主节点实时日志' '卸载整套 HY2'
}

nodes_pick() {
    local listed number item i
    local -a names=()
    if ! listed=$(nodes_manage names); then panel_pause 'A 区' || true; return 1; fi
    while IFS= read -r item; do
        [[ -n "$item" ]] || continue
        if [[ "$2" == 11 && "$item" == main ]]; then continue; fi
        names+=("$item")
    done <<< "$listed"
    if (( ${#names[@]} == 0 )); then
        if [[ "$2" == 11 ]]; then echo '没有可删除的附加节点。'
        else echo '未找到节点，请先完成主节点安装。'; fi
        panel_pause 'A 区' || true
        return 1
    fi
    printf '\n选择操作对象\n'
    for i in "${!names[@]}"; do
        if [[ "${names[i]}" == main ]]; then printf '%s. main（主节点）\n' "$((i+1))"
        else printf '%s. %s\n' "$((i+1))" "${names[i]}"; fi
    done
    while read -rp '输入节点编号（0 或回车取消）：' number; do
        [[ -n "$number" && "$number" != 0 ]] || break
        if [[ "$number" =~ ^[1-9][0-9]{0,5}$ ]] && (( number <= ${#names[@]} )); then
            printf -v "$1" '%s' "${names[number-1]}"
            return 0
        fi
        echo '请从列表中选择一个节点编号。'
    done
    return 1
}

nodes_menu() {
    local choice name confirm action
    while true; do
        panel_clear
        panel_section "$C_ORANGE_BOLD" 'A 节点管理'
        nodes_options "$(panel_width)"
        echo '  0. 返回首页'
        read -rp 'A 区操作编号（0–14）：' choice || return 0
        case "$choice" in
            1) nodes_manage list || true ;;
            2) nodes_quick_add || echo '新增未完成，请检查提示。' ;;
            3|4|5|6|7|8|9|10|11)
                nodes_pick name "$choice" || continue
                case "$choice" in
                    3) action=link ;; 4) action=client ;; 5) action=status ;;
                    6) action=log ;; 7) action=start ;;
                    8|9)
                        action=stop; [[ "$choice" != 9 ]] || action=restart
                        read -rp "此操作会中断节点 $name 的现有连接。确认继续？[y/N] " confirm || return 0
                        [[ "${confirm,,}" == y ]] || continue ;;
                    10) nodes_edit_menu "$name"; continue ;;
                    11)
                        read -rp "输入节点名称 $name 确认删除（回车取消）：" confirm || return 0
                        if [[ "$confirm" == "$name" ]]; then
                            nodes_manage delete "$name" --yes || echo '删除未完成，请检查提示。'
                        else echo '已取消删除。'; fi
                        panel_pause 'A 区' || return 0
                        continue ;;
                esac
                nodes_manage "$action" "$name" || echo '操作未完成，请检查提示。' ;;
            12) renew_test || echo '模拟续签未成功，请检查上方日志。' ;;
            13) (trap 'exit 0' INT; log) || true ;;
            14) if uninstall menu; then exit 0; fi ;;
            0|'') return 0 ;;
            *) echo '请输入 A 区的 1–14，或输入 0 返回首页。' ;;
        esac
        panel_pause 'A 区' || return 0
    done
}

uninstall() (
    echo -e "\n  ${C_RED}⚠ 警告: 即将卸载 Hysteria 2 服务！${C_RESET}"
    read -rp "  确认彻底卸载吗？(y/N): " confirm
    if [[ "$confirm" =~ ^[Yy]$ ]]; then
        if command -v flock >/dev/null; then
            exec 9>/run/buds-hy2-nodes.lock && flock -x 9 || return 1
        fi
        if [[ -L "$CONFIG_DIR/nodes" ]] ||
            { [[ -d "$CONFIG_DIR/nodes" ]] && [[ -n "$(find "$CONFIG_DIR/nodes" -mindepth 1 -maxdepth 1 -print -quit)" ]]; }; then
            echo "还有附加节点或待恢复的节点配置。请在多节点管理中逐个处理后再卸载。" >&2
            return 1
        fi
        if command -v flock >/dev/null; then exec 8>/run/buds-hy2-update.lock && flock -x 8 || return 1; fi
        auto_update disable || return 1
        if [[ -f "$WARP_DIR/.buds-managed" ]]; then warp_manage disable || return 1; fi
        if ! cleanup_renewal; then
            echo "  卸载已停止：续签任务未能清理，请处理后重试。" >&2
            return 1
        fi
        # 历史版本可能已删除服务定义。停止失败时，仅在服务仍活动时中止清理。
        if ! stop && { (has_systemd && systemctl is-active --quiet hysteria-server) ||
            (has_openrc && rc-service hysteria-server status >/dev/null 2>&1) ||
            pgrep -fx "$PROCESS_PATTERN" >/dev/null 2>&1; }; then
            echo "  卸载已停止：服务未能停止，请处理后重试。" >&2
            return 1
        fi
        if ! cleanup_firewall; then
            echo "  服务已停止，卸载尚未完成：防火墙清理失败，已保留服务定义、节点配置和待清理规则。" >&2
            return 1
        fi
        if has_systemd; then
            if [[ -f /etc/systemd/system/hysteria-server.service ]] ||
                systemctl is-enabled --quiet hysteria-server; then
                systemctl disable hysteria-server || return 1
            fi
            local override=/etc/systemd/system/hysteria-server.service.d/override.conf
            if [[ -f "$override" && ! -L "$override" ]] && cmp -s "$override" <(printf '%s\n' '[Service]' 'Restart=on-failure' 'RestartSec=3s' 'LimitNOFILE=1048576' 'Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'); then
                rm -f -- "$override" || return 1
            fi
            rm -f /etc/systemd/system/hysteria-server.service || return 1
            rmdir /etc/systemd/system/hysteria-server.service.d 2>/dev/null || true
            systemctl daemon-reload || return 1
        fi
        if has_openrc; then
            if [[ -e /etc/runlevels/default/hysteria-server || -L /etc/runlevels/default/hysteria-server ]]; then
                rc-update del hysteria-server default || return 1
            fi
            rm -f /etc/init.d/hysteria-server || return 1
        fi
        if [[ -f /etc/rc.local ]]; then
            sed -i '\|^/usr/local/bin/hysteria-service start$|d' /etc/rc.local
        fi
        if [[ "$HY2_CLI" -ef "$BUDS_CLI" || ( -L "$HY2_CLI" && $(readlink -- "$HY2_CLI") == "$BUDS_CLI" ) ]]; then rm -f -- "$HY2_CLI" || return 1; fi
        rm -f /usr/local/bin/hysteria "$BUDS_CLI.previous" "$BUDS_CLI.rolled-back" "$BUDS_CLI" /usr/local/bin/hysteria-service || return 1
        rm -f -- "$CONFIG_DIR"/{config.yaml,client.yaml,server.crt,server.key,.public_port,.nat-mode,.version_cache} /var/log/hysteria.log /etc/logrotate.d/hysteria || return 1
        [[ ! -d "$CONFIG_DIR/nodes" ]] || rmdir -- "$CONFIG_DIR/nodes" || return 1
        if [[ -d "$CONFIG_DIR" ]] && ! rmdir -- "$CONFIG_DIR"; then echo "已保留 $CONFIG_DIR 中的其他文件。"; fi
        local hook=/etc/letsencrypt/renewal-hooks/deploy/hysteria-sync.sh
        if cert_hook_kind "$hook" >/dev/null; then rm -f -- "$hook" || return 1; fi
        local cf_secret purge_secrets=false
        local -a retained_secrets=()
        [[ "${1:-}" == "--purge-secrets" || "${2:-}" == "--purge-secrets" ]] && purge_secrets=true
        for cf_secret in /etc/letsencrypt/.secrets/buds-hy2-cloudflare-*.ini; do
            [[ -f "$cf_secret" && ! -L "$cf_secret" ]] || continue
            if [[ "$purge_secrets" == true ]] || ! grep -RFqs -- "$cf_secret" /etc/letsencrypt/renewal 2>/dev/null; then
                rm -f -- "$cf_secret" || true
            else
                retained_secrets+=("$cf_secret")
            fi
        done
        rmdir /etc/letsencrypt/.secrets 2>/dev/null || true
        if (( ${#retained_secrets[@]} > 0 )); then
            echo -e "  ${C_AMBER}⚠ 安全提示：以下 Cloudflare DNS-01 凭据仍被 /etc/letsencrypt/renewal/ 续签配置引用，为避免破坏同机证书续签已默认保留：${C_RESET}"
            for cf_secret in "${retained_secrets[@]}"; do
                echo "    - $cf_secret"
            done
            echo "    若确认无其他服务共用该证书，可手动删除凭据（rm -f 上述文件）并在 Cloudflare 控制台吊销对应 API 令牌。"
        fi
        local tuning=/etc/sysctl.d/99-hysteria-performance.conf sum
        if [[ -f "$tuning" && ! -L "$tuning" ]]; then
            sum=$(openssl dgst -sha256 "$tuning") || return 1
            if [[ "${sum##* }" == 54d17670bc7606e5ac88346aad06d753546e3249faba858bf18edfca278264dd ]] ||
                    { grep -Fxq '# buds-hy2 UDP socket buffers' "$tuning" &&
                        ! grep -Evq '^(# buds-hy2 UDP socket buffers|net[.]core[.][rw]mem_max=67108864)$' "$tuning"; }; then
                rm -f -- "$tuning" || return 1
            fi
        fi
        nodes_tool reserve-ports || echo "  未能清理源端口保留，请检查 /etc/sysctl.d/99-buds-hy2-reserved-ports.conf。" >&2
        if { command -v iptables >/dev/null 2>&1 && iptables -S INPUT 2>/dev/null | grep -qE 'buds-(open-port|port-block)'; } ||
           { command -v ufw >/dev/null 2>&1 && LC_ALL=C ufw status 2>/dev/null | grep -qE 'buds-(open-port|port-block)'; }; then
            echo "  提示：通过端口管理器添加的自定义端口规则已保留（避免影响同机其他服务）。"
        fi
        echo -e "\n  ${C_BAR}  ${C_GREEN}✔ Hysteria 2 服务已卸载，本项目创建的防火墙规则已清理，原有 Nginx 及其他系统服务未作修改。${C_RESET}\n"
    else
        echo -e "\n  已取消卸载。\n"
        if [[ "${1:-}" == menu ]]; then return 1; fi
    fi
)

ensure_hy2_alias() {
    if [[ -L "$HY2_CLI" && $(readlink -- "$HY2_CLI") == "$BUDS_CLI" || "$HY2_CLI" -ef "$BUDS_CLI" ]]; then return 0; fi
    if [[ -e "$HY2_CLI" || -L "$HY2_CLI" ]]; then
        echo "$HY2_CLI 已被占用。可使用 buds hy2。" >&2
        return 1
    fi
    ln -s -- "$BUDS_CLI" "$HY2_CLI"
}

update_script() (
    local mode=${1:-apply} target_dir work version
    target_dir=$(dirname "$BUDS_CLI") || return 1
    if [[ "$mode" == apply ]]; then
        command -v flock >/dev/null || { echo "更新需要系统工具 flock。" >&2; return 1; }
        exec 8>/run/buds-hy2-update.lock && flock -x 8 || return 1
    fi
    [[ -f "$BUDS_CLI" && ! -L "$BUDS_CLI" ]] || { echo "找不到可更新的本地管理脚本。" >&2; return 1; }
    work=$(mktemp -d "$target_dir/.buds_update.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    local timeout=25
    [[ "$mode" != menu ]] || timeout=4
    curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 3 --max-time "$timeout" --max-filesize 1048576 \
        "$UPDATE_URL" -o "$work/buds" || { echo "读取 GitHub main 失败。" >&2; return 1; }
    version=$(sed -n 's/^SCRIPT_VERSION="\([0-9][0-9.]*\)"$/\1/p' "$work/buds")
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || $(head -n 1 "$work/buds") != '#!/usr/bin/env bash' ||
          $(tail -n 1 "$work/buds") != '# end buds-hy2 CLI' ]] || ! bash -n "$work/buds"; then
        echo "下载文件不完整或脚本格式错误，更新已取消。" >&2; return 1
    fi
    if cmp -s "$work/buds" "$BUDS_CLI"; then
        [[ "$mode" == menu ]] || echo "已与 main 一致（v$version）。"
        return 0
    fi
    case "$mode" in
        menu) echo "$version"; return 0 ;;
        check) echo "可更新至 main 的 v$version（脚本内容有变化）。"; return 0 ;;
    esac
    [[ $(bash "$work/buds" hy2 version </dev/null) == "buds-hy2 v$version" ]] || { echo "新版 CLI 自检失败。" >&2; return 1; }
    cp -p -- "$BUDS_CLI" "$work/previous" && mv -fT -- "$work/previous" "$BUDS_CLI.previous" &&
        chmod 755 "$work/buds" && mv -f -- "$work/buds" "$BUDS_CLI" || return 1
    ensure_hy2_alias || true
    echo "已从 GitHub main 更新至 v$version。"
)

check_remote_version() { update_script menu; }

rollback_script() (
    local prev="${BUDS_CLI}.previous" target_dir work prev_ver cur_ver cron_job paused_note=""
    target_dir=$(dirname "$BUDS_CLI") || return 1
    if command -v flock >/dev/null 2>&1; then
        exec 8>/run/buds-hy2-update.lock && flock -x 8 || return 1
    fi
    [[ -f "$BUDS_CLI" && ! -L "$BUDS_CLI" ]] || { echo "找不到当前管理脚本：$BUDS_CLI" >&2; return 1; }
    [[ -f "$prev" && ! -L "$prev" && -s "$prev" ]] || { echo "没有可回退的上一版管理脚本备份 ($prev)。" >&2; return 1; }
    bash -n "$prev" || { echo "备份脚本语法检查未通过，已拒绝回退。" >&2; return 1; }
    prev_ver=$(sed -n 's/^SCRIPT_VERSION="\([0-9][0-9.]*\)"$/\1/p' "$prev" | head -1)
    cur_ver=$(sed -n 's/^SCRIPT_VERSION="\([0-9][0-9.]*\)"$/\1/p' "$BUDS_CLI" | head -1)
    [[ -n "$prev_ver" ]] || prev_ver="previous"
    # 幂等保护：若当前脚本已与备份完全一致，不再重复覆盖 buds.rolled-back 故障样本。
    if cmp -s "$prev" "$BUDS_CLI"; then
        echo "当前管理脚本已是备份版本 v${prev_ver}，无需重复回退（故障样本保留在 ${BUDS_CLI}.rolled-back）。"
        return 0
    fi
    # 优先用标准方式清理托管定时器；若管理员改过定时周期或跨版本模板不同，仅停用定时器而不删改定制文件，绝不阻断紧急回退。
    if auto_update disable 2>/dev/null; then
        paused_note="已同时暂停每小时自动更新。"
    else
        if has_systemd; then
            systemctl disable --now buds-hy2-update.timer 2>/dev/null || systemctl stop buds-hy2-update.timer 2>/dev/null || true
            paused_note="检测到定制或跨版本的自动更新单元，已停用 buds-hy2-update.timer 并保留原单元文件。"
        else
            for cron_job in /etc/periodic/hourly/buds-hy2-update /etc/cron.hourly/buds-hy2-update; do
                if [[ -f "$cron_job" && ! -L "$cron_job" ]]; then
                    chmod a-x "$cron_job" 2>/dev/null || true
                    paused_note="检测到定制每小时更新任务 ($cron_job)，已取消可执行位暂停运行并保留原文件。"
                fi
            done
        fi
        [[ -n "$paused_note" ]] || paused_note="请手动确认自动更新定时任务已暂停，避免再次拉取异常版本。"
    fi
    work=$(mktemp -d "$target_dir/.buds_rollback.XXXXXX") || return 1
    trap 'rm -rf -- "$work"' EXIT
    cp -p -- "$prev" "$work/restored" && chmod 755 "$work/restored" &&
        cp -p -- "$BUDS_CLI" "$work/failed" &&
        mv -fT -- "$work/restored" "$BUDS_CLI" &&
        mv -fT -- "$work/failed" "${BUDS_CLI}.rolled-back" || return 1
    ensure_hy2_alias || true
    echo "已将管理脚本从 v${cur_ver:-unknown} 回退至 v${prev_ver}（运行中的 HY2 与 WARP 服务未重启、连接不断开）。"
    echo "${paused_note}待仓库修复并通过测试后，可执行 buds hy2 update && buds hy2 auto-update enable 恢复跟随 main。"
)

check_node_hopping_and_firewall() {
    local listen=$1 hop_start hop_end
    if [[ "$listen" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        hop_start=${BASH_REMATCH[1]}
        hop_end=${BASH_REMATCH[2]}
        if (( hop_end > hop_start )) && command -v python3 >/dev/null 2>&1 && { command -v nft >/dev/null 2>&1 || command -v iptables-save >/dev/null 2>&1; }; then
            if ! python3 -I - "$hop_start" "$hop_end" <<'PY' 2>/dev/null
import json, re, shutil, subprocess, sys
start, end = int(sys.argv[1]), int(sys.argv[2])
need_lo = start + 1
def run(*cmd):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=10)
def nft_spans(val):
    if isinstance(val, int):
        yield val, val
    elif isinstance(val, dict) and "range" in val and len(val["range"]) == 2:
        r = val["range"]
        if all(isinstance(x, int) for x in r):
            yield r[0], r[1]
    elif isinstance(val, dict) and "set" in val:
        for x in val["set"]:
            yield from nft_spans(x)
covered = False
checked = False
if shutil.which("nft"):
    r = run("nft", "-j", "list", "ruleset")
    if r.returncode == 0 and r.stdout.strip():
        checked = True
        for item in json.loads(r.stdout).get("nftables", []):
            rule = item.get("rule", {})
            exprs = rule.get("expr", [])
            if not any("redirect" in e or "dnat" in e for e in exprs):
                continue
            for e in exprs:
                m = e.get("match", {})
                if m.get("op") in ("==", "in") and m.get("left", {}).get("payload") == {"protocol": "udp", "field": "dport"}:
                    for lo, hi in nft_spans(m.get("right")):
                        if lo <= need_lo and hi >= end:
                            covered = True
for cmd in ("iptables-save", "ip6tables-save"):
    if not covered and shutil.which(cmd):
        r = run(cmd, "-t", "nat")
        if r.returncode == 0:
            checked = True
            for line in r.stdout.splitlines():
                if " -p udp " not in line or " ! --dport" in line:
                    continue
                if not re.search(r" -j (DNAT|REDIRECT|HYSTERIA-PR-[a-f0-9]+)(?: |$)", line):
                    continue
                m = re.search(r" --dports? ([0-9:,]+)(?: |$)", line)
                if m:
                    for part in m[1].split(","):
                        a, sep, b = part.partition(":")
                        lo, hi = (int(a or 1), int(b or 65535)) if sep else (int(a), int(a))
                        if lo <= need_lo and hi >= end:
                            covered = True
sys.exit(0 if (not checked or covered) else 1)
PY
            then
                echo "  [2/4] 端口跳跃转发：未在 nftables/iptables PREROUTING 中检测到覆盖 UDP $((hop_start + 1))-${hop_end} -> ${hop_start} 的重定向规则" >&2
                return 1
            fi
        fi
    fi
    if command -v ufw >/dev/null 2>&1; then
        local ufw_out
        ufw_out=$(LC_ALL=C ufw status 2>/dev/null || true)
        if [[ "$ufw_out" == *"Status: active"* ]]; then
            local want_lo=${listen%%-*} want_hi=${listen##*-}
            if ! awk -v wlo="$want_lo" -v whi="$want_hi" '
                $2 == "ALLOW" && ($3 == "Anywhere" || ($3 == "IN" && $4 == "Anywhere")) {
                    tok = $1
                    if (tok !~ /\/udp$/) next
                    sub(/\/udp$/, "", tok)
                    n = split(tok, p, ":")
                    lo = p[1] + 0; hi = (n > 1 ? p[2] + 0 : lo)
                    if (lo <= wlo + 0 && hi >= whi + 0) { ok = 1; exit }
                }
                END { exit !ok }
            ' <<< "$ufw_out"; then
                echo "  [2/4] 本机防火墙：UFW 已启用，但未检测到放行本节点 UDP ${listen} 的入站规则" >&2
                return 1
            fi
        fi
    fi
    return 0
}

verify_single_node() (
    local name=$1 node_dir="$CONFIG_DIR" cfg_file="$CONFIG_FILE" cli_file="$CLIENT_CONFIG_FILE"
    local is_up=false domain listen listen_host public_ports base_port password obfs_pwd pin="" failed=0
    if [[ "$name" != "main" ]]; then
        [[ "$name" =~ ^[a-z0-9][a-z0-9_-]{0,30}$ ]] || { echo "无效节点名称：$name" >&2; return 1; }
        node_dir="$CONFIG_DIR/nodes/$name"
        cfg_file="$node_dir/config.yaml"
        cli_file="$node_dir/client.yaml"
    fi
    [[ -f "$cfg_file" ]] || { echo "[$name] 未找到节点配置 $cfg_file" >&2; return 1; }

    local CONFIG_DIR="$node_dir" CONFIG_FILE="$cfg_file" CLIENT_CONFIG_FILE="$cli_file"
    domain=$(get_domain)
    listen=$(get_listen)
    listen_host=$(get_listen_host)
    public_ports=$(get_public_ports)
    base_port=$(printf '%s' "$listen" | grep -o '^[0-9]\+' || echo "443")
    password=$(get_password)
    obfs_pwd=$(get_obfs_pwd)

    echo -e "\n  ${C_BAR}  ${C_WHITE}节点端到端验收 · [${name}] (${domain} · 本地 UDP ${listen} / 公网 UDP ${public_ports})${C_RESET}"

    if [[ "$name" == "main" ]]; then
        if has_systemd; then systemctl is-active --quiet hysteria-server 2>/dev/null && is_up=true
        elif has_openrc; then rc-service hysteria-server status 2>/dev/null | grep -q "started" && is_up=true
        else pgrep -fx "$PROCESS_PATTERN" >/dev/null 2>&1 && is_up=true; fi
    else
        has_systemd && systemctl is-active --quiet "buds-hy2-node-${name}.service" 2>/dev/null && is_up=true
    fi
    if [[ "$is_up" == true ]]; then
        echo "  [1/4] 服务进程：运行中（零中断只读验收）"
    else
        echo "  [1/4] 服务进程：未运行，无法建立客户端握手" >&2
        return 1
    fi

    local resolved_ip="" local_public_ip=false
    if [[ -n "$domain" && "$domain" != "your.domain.com" && "$domain" != *.invalid ]]; then
        resolved_ip=$(resolve_domain_ipv4 "$domain" || true)
        if [[ -z "$resolved_ip" ]]; then
            echo "  [2/4] 入口解析：$domain 暂未查到 IPv4 A 记录" >&2
            failed=1
        elif is_cloudflare_proxy_ip "$resolved_ip"; then
            echo "  [2/4] 入口解析：$domain -> $resolved_ip（检测到 Cloudflare 橙云代理，外部 UDP 连接将被丢弃，请改为仅 DNS）" >&2
            failed=1
        else
            if command -v ip >/dev/null 2>&1 && ip -o -4 addr show 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}' | grep -Fxq "$resolved_ip"; then
                local_public_ip=true
            fi
            echo "  [2/4] 入口解析：$domain -> $resolved_ip"
        fi
    else
        echo "  [2/4] 入口解析：$domain（本地/测试域名，跳过公网 DNS 核对）"
    fi

    check_node_hopping_and_firewall "$listen" || failed=1

    if [[ -f "$node_dir/server.crt" && -f "$node_dir/server.key" ]]; then
        local cert_pub key_pub
        cert_pub=$(openssl x509 -in "$node_dir/server.crt" -noout -pubkey 2>/dev/null || true)
        key_pub=$(openssl pkey -in "$node_dir/server.key" -passin pass: -pubout 2>/dev/null || true)
        if [[ -z "$cert_pub" || "$cert_pub" != "$key_pub" ]] || ! openssl x509 -in "$node_dir/server.crt" -noout -checkend 0 >/dev/null 2>&1; then
            echo "  [2/4] 节点证书：证书过期或与私钥不匹配" >&2
            failed=1
        elif is_cert_self_signed; then
            pin=$(get_cert_pin) || { echo "  [2/4] 节点证书：无法计算自签名证书指纹" >&2; return 1; }
            echo "  [2/4] 节点证书：自签名 ECC（SHA-256 指纹校验就绪）"
        else
            echo "  [2/4] 节点证书：CA 签发证书（密钥匹配且在有效期内）"
        fi
    else
        echo "  [2/4] 节点证书：缺少证书或私钥文件" >&2
        return 1
    fi

    local has_local_https=false web_code=""
    if command -v ss >/dev/null 2>&1 && ss -H -lntp 2>/dev/null | awk '$4 ~ /:443$/ {found=1} END {exit !found}'; then
        has_local_https=true
        web_code=$(curl -q --noproxy '*' --resolve "${domain}:443:127.0.0.1" -ksS --connect-timeout 2 --max-time 5 -o /dev/null -w '%{http_code}' "https://${domain}/" 2>/dev/null || true)
        if [[ "$web_code" =~ ^[234][0-9][0-9]$ ]]; then
            echo "  [3/4] 同机网站：本机 TCP 443 直连响应正常（HTTP $web_code）"
        else
            echo "  [3/4] 同机网站：检测到 TCP 443 监听，Host:${domain} 返回 HTTP ${web_code:-000}"
        fi
    else
        echo "  [3/4] 同机网站：本机未检测到独立 TCP 443 网站监听（无需回访比对）"
    fi

    local core_bin="${BUDS_HY2_CORE_BIN:-/usr/local/bin/hysteria}"
    if [[ ! -x "$core_bin" ]]; then
        echo "  [4/4] 节点传输：未找到可执行内核 $core_bin，跳过真实客户端握手。" >&2
        return 1
    fi

    local dial_host="${BUDS_VERIFY_SERVER_HOST:-}"
    if [[ -z "$dial_host" ]]; then
        if [[ -n "$listen_host" ]]; then
            dial_host="$listen_host"
        elif [[ "$local_public_ip" == true ]]; then
            dial_host="$resolved_ip"
        elif command -v ss >/dev/null 2>&1 &&
             ! ss -H -lun 2>/dev/null | awk -v p="$base_port" '$4 ~ "(0\\.0\\.0\\.0|\\*|127\\.0\\.0\\.1):" p "$" {ok=1} END {exit !ok}' &&
             ss -H -lun 2>/dev/null | awk -v p="$base_port" '$4 ~ "(\\[::\\]|\\[::1\\]):" p "$" {ok=1} END {exit !ok}'; then
            dial_host="[::1]"
        else
            dial_host="127.0.0.1"
        fi
    fi

    local work socks_port client_pid="" tls_block
    work=$(mktemp -d) || return 1
    trap '
        if [[ -n "${client_pid:-}" ]]; then kill "$client_pid" 2>/dev/null || true; wait "$client_pid" 2>/dev/null || true; fi
        rm -rf -- "$work"
    ' EXIT
    if command -v python3 >/dev/null 2>&1; then
        socks_port=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()') || socks_port=$((31080 + RANDOM % 10000))
    else
        socks_port=$((31080 + RANDOM % 10000))
    fi
    if [[ -n "$pin" ]]; then
        tls_block=$'  insecure: true\n  pinSHA256: "'"$pin"$'"'
    else
        tls_block='  insecure: false'
        if [[ -n "${BUDS_VERIFY_CA:-}" && -f "${BUDS_VERIFY_CA}" ]]; then
            tls_block+=$'\n  ca: "'"${BUDS_VERIFY_CA}"$'"'
        fi
    fi
    {
        printf 'server: %s:%s\n' "$dial_host" "$base_port"
        printf 'auth: "%s"\n' "$(json_escape "$password")"
        printf 'tls:\n  sni: %s\n%s\n' "$domain" "$tls_block"
        if [[ -n "$obfs_pwd" ]]; then
            printf 'obfs:\n  type: salamander\n  salamander:\n    password: "%s"\n' "$(json_escape "$obfs_pwd")"
        fi
        printf 'socks5:\n  listen: 127.0.0.1:%s\n' "$socks_port"
    } > "$work/client.yaml"
    chmod 600 "$work/client.yaml"

    "$core_bin" client -c "$work/client.yaml" > "$work/client.log" 2>&1 &
    client_pid=$!

    local ready=false i
    for i in {1..20}; do
        if ! kill -0 "$client_pid" 2>/dev/null; then break; fi
        if command -v ss >/dev/null 2>&1 && ss -H -lnt 2>/dev/null | grep -q "127.0.0.1:${socks_port}\\b"; then
            ready=true; break
        fi
        sleep 0.2
    done
    [[ "$ready" == true ]] || sleep 1

    local warp_active=false direct_host split_host
    if has_systemd && systemctl is-active --quiet "$WARP_UNIT" 2>/dev/null && [[ -s "$WARP_DIR/domains" ]]; then
        warp_active=true
    fi

    local direct_url="${BUDS_VERIFY_DIRECT_URL:-https://www.cloudflare.com/cdn-cgi/trace}"
    local split_url="${BUDS_VERIFY_SPLIT_URL:-}"
    if [[ -z "$split_url" ]]; then
        split_url="https://www.google.com/generate_204"
        if [[ "$warp_active" == true ]] && ! warp_domain_selected www.google.com; then
            if warp_domain_selected chatgpt.com; then split_url="https://chatgpt.com/cdn-cgi/trace"
            elif warp_domain_selected claude.ai; then split_url="https://claude.ai/cdn-cgi/trace"
            elif warp_domain_selected gemini.google.com; then split_url="https://gemini.google.com/app"
            elif warp_domain_selected aistudio.google.com; then split_url="https://aistudio.google.com/"
            fi
        fi
    fi
    direct_host=$(printf '%s' "$direct_url" | sed -E 's|^[a-zA-Z]+://([^/:]+).*|\1|')
    split_host=$(printf '%s' "$split_url" | sed -E 's|^[a-zA-Z]+://([^/:]+).*|\1|')

    local trace_out trace_warp="" trace_ip="" trace_loc="" split_out
    if trace_out=$(curl -q --noproxy '' --proxy "socks5h://127.0.0.1:${socks_port}" -fsS --connect-timeout 5 --max-time 12 "$direct_url" 2>/dev/null); then
        if grep -q '^warp=' <<< "$trace_out"; then
            trace_warp=$(sed -n 's/^warp=//p' <<< "$trace_out" | tr -d '\r')
            trace_ip=$(sed -n 's/^ip=//p' <<< "$trace_out" | tr -d '\r')
            trace_loc=$(sed -n 's/^loc=//p' <<< "$trace_out" | tr -d '\r')
            echo "  [4/4] 真实握手与对照站：成功（经节点访问普通域名 → warp=${trace_warp}${trace_loc:+ loc=${trace_loc}}） · 入口 ${dial_host}:${base_port}"
            if [[ "$warp_active" == true ]] && ! warp_domain_selected "$direct_host" && [[ "$trace_warp" != "off" ]]; then
                echo "  [4/4] 对照站分流边界异常：未列入清单的普通域名 ($direct_host) 返回了 warp=${trace_warp}，请检查是否误接管全局出口" >&2
                failed=1
            fi
        else
            echo "  [4/4] 真实握手与对照站：成功（连接 ${dial_host}:${base_port}，返回：$(printf '%s' "$trace_out" | head -n 1)）"
        fi
    else
        echo "  [4/4] 真实握手与对照站：失败（目标 ${dial_host}:${base_port}，请核对节点监听、认证/混淆或上游网络）" >&2
        tail -n 5 "$work/client.log" 2>/dev/null >&2 || true
        return 1
    fi

    if [[ "$warp_active" == true ]]; then
        if grep -Eq '^[[:space:]]*resolver:' "$cfg_file" 2>/dev/null; then
            echo "  [4/4] 服务端解析器检查：$cfg_file 配置了自定义 resolver，可能绕过 127.0.0.53 系统 WARP 域名分流" >&2
            failed=1
        fi
        if [[ -f /etc/resolv.conf ]] && ! warp_check_stub >/dev/null 2>&1; then
            echo "  [4/4] 系统 DNS 存根异常：/etc/resolv.conf 未独占指向 127.0.0.53，域名分流可能被绕过" >&2
            failed=1
        fi
    fi

    local warp_tx_before="" warp_rx_before="" warp_tx_after="" warp_rx_after=""
    if [[ "$warp_active" == true && -r /sys/class/net/buds-warp0/statistics/tx_packets ]]; then
        warp_tx_before=$(< /sys/class/net/buds-warp0/statistics/tx_packets)
        warp_rx_before=$(< /sys/class/net/buds-warp0/statistics/rx_packets)
    fi

    if split_out=$(curl -q --noproxy '' --proxy "socks5h://127.0.0.1:${socks_port}" -sS --connect-timeout 5 --max-time 12 -o "$work/split.body" -w '%{http_code} %{time_total}' "$split_url" 2>/dev/null) &&
        [[ "${split_out%% *}" =~ ^(200|204|301|302)$ ]]; then
        if [[ -n "$warp_tx_before" && -r /sys/class/net/buds-warp0/statistics/tx_packets ]]; then
            warp_tx_after=$(< /sys/class/net/buds-warp0/statistics/tx_packets)
            warp_rx_after=$(< /sys/class/net/buds-warp0/statistics/rx_packets)
        fi
        local split_body_hint="" split_warp="" split_ip=""
        if [[ -s "$work/split.body" ]] && grep -q '^warp=' "$work/split.body" 2>/dev/null; then
            split_warp=$(sed -n 's/^warp=//p' "$work/split.body" | tr -d '\r')
            split_ip=$(sed -n 's/^ip=//p' "$work/split.body" | tr -d '\r')
            split_body_hint=" · warp=${split_warp}${split_ip:+ ip=${split_ip}}"
            if [[ "$warp_active" == true ]] && warp_domain_selected "$split_host"; then
                if [[ ! "$split_warp" =~ ^(on|plus)$ ]] || { [[ -n "$trace_ip" && -n "$split_ip" && "$trace_ip" == "$split_ip" ]]; }; then
                    echo "  [4/4] 分流出口核验失败：目标域名 ($split_host) 未走 WARP 隧道（返回 warp=${split_warp} ip=${split_ip:-未知}）" >&2
                    failed=1
                fi
            fi
        elif [[ -s "$work/split.body" ]] && grep -q '^source=' "$work/split.body" 2>/dev/null; then
            split_body_hint=" · $(tr -d '\r' < "$work/split.body" | head -n 1)"
            if [[ "$warp_active" == true ]] && warp_domain_selected "$split_host" && grep -Eq '^source=(native|direct)' "$work/split.body" 2>/dev/null; then
                echo "  [4/4] 分流出口核验失败：目标域名 ($split_host) 落到了原生直连出口" >&2
                failed=1
            fi
        elif [[ "$warp_active" == true ]] && warp_domain_selected "$split_host"; then
            if [[ -n "$warp_tx_before" && -n "$warp_tx_after" ]]; then
                if (( warp_tx_after > warp_tx_before && warp_rx_after > warp_rx_before )); then
                    split_body_hint=" · 实测报文已穿过 buds-warp0 隧道 (Δtx=$((warp_tx_after - warp_tx_before)), Δrx=$((warp_rx_after - warp_rx_before)))"
                else
                    echo "  [4/4] 分流出口核验失败：经节点访问 $split_host 期间 buds-warp0 无流量增量，请求绕过了 WARP 分流" >&2
                    failed=1
                fi
            else
                split_body_hint=" · 服务端 WARP 域名分流运行中"
            fi
        else
            split_body_hint=" · WARP 未启用，走原生出口"
        fi
        echo "  [4/4] 经节点按域名访问目标：HTTP ${split_out%% *}（耗时 ${split_out#* } 秒${split_body_hint}）"
    else
        echo "  [4/4] 经节点按域名访问目标：失败（HTTP 和耗时：${split_out:-000}，可执行 buds hy2 warp repair 自动修复）" >&2
        failed=1
    fi

    if [[ -n "${BUDS_VERIFY_IP_URL:-}" ]]; then
        local ip_out
        if ip_out=$(curl -q --noproxy '' --proxy "socks5://127.0.0.1:${socks_port}" -fsS --connect-timeout 5 --max-time 10 "$BUDS_VERIFY_IP_URL" 2>/dev/null); then
            echo "  [4/4] 客户端预解析真实 IP 边界：$(printf '%s' "$ip_out" | tr -d '\r' | head -n 1)（仅按域名提交才会命中服务端域名分流）"
        else
            echo "  [4/4] 客户端预解析真实 IP 边界探测失败" >&2
            failed=1
        fi
    fi

    if [[ "$has_local_https" == true && -n "$domain" && "$domain" != "your.domain.com" && "$domain" != *.invalid ]]; then
        local proxy_web_code
        proxy_web_code=$(curl -q --noproxy '' --proxy "socks5h://127.0.0.1:${socks_port}" -ksS --connect-timeout 3 --max-time 6 -o /dev/null -w '%{http_code}' "https://${domain}/" 2>/dev/null || true)
        if [[ "$proxy_web_code" =~ ^[234][0-9][0-9]$ ]]; then
            echo "  [4/4] 开代理访问同机网站：可达（HTTP $proxy_web_code）"
        else
            echo "  [4/4] 开代理访问同机网站：未连通（外部直连 HTTP ${web_code:-正常}；若主机启用了 HY2 出站私网/回环隔离，请在客户端将自有网站设为直连，切勿放宽服务端出站隔离）"
        fi
    fi
    if [[ "$local_public_ip" != true && -n "$resolved_ip" ]]; then
        echo "  [说明] 当前本机网卡未直接持有 $resolved_ip（NAT/端口映射环境）；云安全组与外部运营商 UDP 映射请在客户端实测。"
    else
        echo "  [说明] 本机 QUIC 握手与防火墙/转发规则已核验；云平台外部安全组放行状态以公网客户端连接为准。"
    fi
    return "$failed"
)

verify_nodes() {
    local target=${1:-all} item rc=0 count=0
    if [[ "$target" != "all" ]]; then
        verify_single_node "$target"
        return $?
    fi
    if [[ -f "$CONFIG_FILE" ]]; then
        count=$((count + 1))
        verify_single_node main || rc=1
    fi
    if [[ -d "$CONFIG_DIR/nodes" && ! -L "$CONFIG_DIR/nodes" ]]; then
        local dir
        for dir in "$CONFIG_DIR/nodes"/*; do
            [[ -d "$dir" && ! -L "$dir" && -f "$dir/config.yaml" ]] || continue
            item=$(basename "$dir")
            [[ "$item" =~ ^[a-z0-9][a-z0-9_-]{0,30}$ ]] || continue
            count=$((count + 1))
            verify_single_node "$item" || rc=1
        done
    fi
    if (( count == 0 )); then
        echo "尚未配置可验收的 Hysteria 2 节点。" >&2
        return 1
    fi
    echo ""
    if (( rc == 0 )); then
        echo -e "  ${C_GREEN}✔ 全部 ${count} 个节点的只读端到端验收通过（运行中代理零中断）。${C_RESET}"
    else
        echo -e "  ${C_AMBER}⚠ 部分验收项存在异常（见上方分段定位），运行中服务未受影响。${C_RESET}" >&2
    fi
    return "$rc"
}

auto_update() (
    local action=${1:-status} dir=/etc/systemd/system name=buds-hy2-update
    local cron=/etc/cron.hourly/buds-hy2-update unit target content
    local service=$'[Unit]\nDescription=Update the buds HY2 management script\nAfter=network-online.target\n[Service]\nType=oneshot\nExecStart=/usr/local/bin/buds hy2 update'
    local timer=$'[Unit]\nDescription=Hourly buds HY2 management script update\n[Timer]\nOnCalendar=hourly\nPersistent=true\nRandomizedDelaySec=180\n[Install]\nWantedBy=timers.target'
    local job=$'#!/bin/sh\nexec /usr/local/bin/buds hy2 update'
    [[ ! -d /etc/periodic/hourly ]] || cron=/etc/periodic/hourly/buds-hy2-update
    case "$action" in
        status) if has_systemd; then systemctl is-enabled "$name.timer" && systemctl is-active "$name.timer"
                else [[ -f "$cron" ]] && echo "$cron" && { pgrep -x cron || pgrep -x crond; } >/dev/null; fi; return ;;
        enable|disable) ;;
        *) echo "用法：buds hy2 auto-update enable|disable|status"; return 2 ;;
    esac
    local -a files=() contents=()
    if has_systemd; then
        files+=("$dir/$name.service" "$dir/$name.timer"); contents+=("$service" "$timer")
    elif [[ -d "${cron%/*}" ]]; then
        if [[ "$action" == enable ]] && ! { pgrep -x cron || pgrep -x crond; } >/dev/null; then
            echo "请先启用系统 cron，再执行 buds hy2 auto-update enable。" >&2; return 1
        fi
        files+=("$cron"); contents+=("$job")
    else
        [[ "$action" == disable ]] && return 0
        echo "没有可用的系统定时器。可由宿主机定时执行 buds hy2 update。" >&2; return 1
    fi
    local i stage
    for i in "${!files[@]}"; do
        target=${files[i]}
        if [[ -e "$target" || -L "$target" ]]; then
            if [[ -L "$target" || ! -f "$target" ]] || ! cmp -s "$target" <(printf '%s\n' "${contents[i]}"); then
                echo "已有定制文件 $target，请核对。" >&2; return 1
            fi
        fi
    done
    if [[ "$action" == disable ]]; then
        local present=false
        for target in "${files[@]}"; do [[ ! -e "$target" ]] || present=true; done
        [[ "$present" == true ]] || return 0
        if has_systemd && [[ -f "$dir/$name.timer" ]]; then systemctl disable --now "$name.timer" || return 1; fi
        for target in "${files[@]}"; do [[ ! -e "$target" ]] || rm -f -- "$target" || return 1; done
    else
        command -v flock >/dev/null || { echo "请安装 flock 后启用自动更新。" >&2; return 1; }
        for i in "${!files[@]}"; do
            target=${files[i]}
            [[ ! -e "$target" ]] || continue
            stage=$(mktemp "$target.XXXXXX") || return 1
            printf '%s\n' "${contents[i]}" > "$stage" && chmod 644 "$stage" &&
                { [[ "$target" != "$cron" ]] || chmod 755 "$stage"; } && ln -- "$stage" "$target" || { rm -f "$stage"; return 1; }
            rm -f "$stage"
        done
    fi
        if [[ "$action" == enable ]]; then
            for target in "${files[@]}"; do
                [[ "$target" != "$cron" || ! -f "$target" ]] || chmod 755 "$target" || return 1
            done
        fi
        if has_systemd; then
            systemctl daemon-reload || return 1
            if [[ "$action" == enable ]]; then systemctl enable --now "$name.timer" || return 1; fi
        fi
)

warp_domains_menu() {
    local choice old new file confirm preset_choice
    local -a items
    while true; do
        panel_clear
        printf '\nWARP 域名清单\n'
        echo '清单中的域名及其子域名经 WARP。对所有节点生效；运行中改清单会短暂重载分流。'
        printf '%s\n' '1. 查看清单　2. 添加　3. 删除　4. 替换域名' \
            '5. 从文件替换整份清单　6. 恢复 Google 默认清单' \
            '7. 查询域名是否命中分流　8. 常用分组快捷预设（仅 Gemini / AI）　0. 返回'
        read -rp "请选择： " choice || return
        case "$choice" in
            1) warp_manage domains list || true ;;
            2|3)
                read -ra items -p "只填域名，如 example.org，无需 https:// 或路径。多个用空格分隔（回车取消）： " || return
                if (( ${#items[@]} == 0 )); then continue; fi
                if [[ "$choice" == 2 ]]; then warp_manage domains add "${items[@]}" || true
                else warp_manage domains remove "${items[@]}" || true; fi ;;
            4)
                read -rp "输入清单中要替换的域名（回车取消）： " old || return
                [[ -n "$old" ]] || continue
                read -rp "输入新域名，如 example.org（回车取消）： " new || return
                [[ -n "$new" ]] || continue
                warp_manage domains replace "$old" "$new" || true ;;
            5)
                echo '文件中每行一个域名，空文件会清空清单。可先选 1 查看当前清单。'
                read -rp "输入服务器上的文件路径，如 /root/domains.txt（回车取消）： " file || return
                if [[ -n "$file" ]]; then
                    read -rp '用此文件替换当前清单？[y/N] ' confirm || return 0
                    if [[ "${confirm,,}" == y ]]; then warp_manage domains import "$file" || true; fi
                fi ;;
            6)
                read -rp "用 Google 默认域名替换当前全部条目？[y/N] " confirm || return
                if [[ "$confirm" =~ ^[Yy]$ ]]; then warp_manage domains reset || true; fi ;;
            7)
                read -ra items -p "输入要查询的域名（如 gemini.google.com github.com，回车取消）： " || return
                if (( ${#items[@]} == 0 )); then continue; fi
                warp_manage domains match "${items[@]}" || true ;;
            8)
                echo '1. 仅解锁 Gemini / AI Studio（保留搜索与 YouTube 走本机原生出口）'
                echo '2. 追加 OpenAI / ChatGPT 相关域名    3. 移除 OpenAI / ChatGPT 相关域名'
                echo '4. 追加 Claude / Anthropic 相关域名  5. 移除 Claude / Anthropic 相关域名'
                read -rp '选择预设编号（回车取消）： ' preset_choice || return
                case "$preset_choice" in
                    1)
                        read -rp '将清单切换为仅 Gemini / AI Studio 分流？[y/N] ' confirm || return
                        [[ "${confirm,,}" == y ]] && { warp_manage domains preset gemini-only || true; } ;;
                    2) warp_manage domains preset add-openai || true ;;
                    3) warp_manage domains preset remove-openai || true ;;
                    4) warp_manage domains preset add-claude || true ;;
                    5) warp_manage domains preset remove-claude || true ;;
                    '') continue ;;
                    *) echo '请输入 1 至 5。' ;;
                esac ;;
            0|"") return 0 ;;
            *) echo "请输入 0 至 8。" ;;
        esac
        panel_pause '域名管理' || return 0
    done
}

warp_menu_begin() {
    local confirm switched=false
    if systemctl is-active --quiet "$WARP_UNIT" 2>/dev/null; then
        echo "WARP 分流已经启用，开始检测。"
        warp_manage check
        return
    fi
    warp_requirements before-dns && warp_manage setup || return 1
    if ! warp_check_stub 2>/dev/null; then
        read -rp "首次启用需迁移 DNS，会短暂重启解析服务。确认？[y/N] " confirm || return 1
        if [[ "${confirm,,}" != y ]]; then echo "已取消启用，已准备的依赖可下次复用。"; return 0; fi
        warp_manage dns-switch || return 1
        switched=true
    fi
    if ! warp_manage enable; then
        if [[ "$switched" == true ]]; then warp_manage dns-restore || true; fi
        return 1
    fi
}

warp_egress_setting() {
    if [[ -s "$WARP_EGRESS_FAMILY" ]]; then cat "$WARP_EGRESS_FAMILY"
    elif [[ -d "$WARP_DIR" ]]; then echo auto
    else echo ipv4
    fi
}

warp_options() {
    local lifecycle="安装并启用分流"
    if [[ -d "$WARP_DIR" ]]; then lifecycle="关闭已配置的分流"; fi
    panel_choices "$C_CYAN" "$1" '检测分流与 Gemini 地区' '管理分流域名' '修改名单出口策略' '诊断与维护' "$lifecycle"
}

warp_maintenance_menu() {
    local choice profile confirm
    while true; do
        panel_clear
        panel_section "$C_CYAN" 'WARP 诊断与维护'
        panel_choices "$C_CYAN" "$(panel_width)" '环境诊断' '服务状态和日志' '准备依赖' '安装独立 sing-box' '准备 WARP 配置' \
            '迁移系统 DNS' '恢复原 DNS' '使用已有配置启用' '修复分流服务' '刷新端口保护与托管文件' 'Gemini 单独选路'
        echo '  0. 返回分流管理'
        read -rp '维护编号（0–11）：' choice || return 0
        case "$choice" in
            1) warp_manage doctor || true ;;
            2) warp_manage status || true ;;
            3) warp_manage setup || echo "准备依赖未完成，请参照上方提示。" ;;
            4) warp_manage setup --managed-core || echo "独立内核准备未完成，请参照上方提示。" ;;
            5) echo '已有可用的专用配置时会沿用它。需要注册时会提示确认。'
               warp_manage setup --new-profile || echo '配置未就绪，请查看上方提示。' ;;
            6|7)
                if [[ "$choice" == 6 ]]; then
                    read -rp "迁移系统 DNS 到本机存根，会短暂重启解析服务。确认？[y/N] " confirm || return 0
                    if [[ "${confirm,,}" == y ]]; then
                        warp_manage dns-switch || echo "DNS 迁移未完成，请参照上方提示。"
                    else
                        echo "已取消 DNS 迁移。"
                    fi
                else
                    read -rp "恢复迁移前的 DNS，会短暂重启解析服务。确认？[y/N] " confirm || return 0
                    if [[ "${confirm,,}" == y ]]; then
                        warp_manage dns-restore || echo "DNS 恢复未完成，请参照上方提示。"
                    else
                        echo "已取消 DNS 恢复。"
                    fi
                fi
                ;;
            8)
                read -rp "输入服务器上的 WireGuard .conf 路径；已有配置直接回车自动查找： " profile || return 0
                warp_manage enable "$profile" || echo "启用未完成，可选择 1 查看启用条件。"
                ;;
            9)
                read -rp '修复会更新托管文件，必要时重启 WARP，已有分流连接可能中断。继续？[y/N] ' confirm || return 0
                if [[ "${confirm,,}" == y ]]; then warp_manage repair || echo "修复未完成，请查看上方诊断。"; fi ;;
            10)
                if nodes_manage reserve-ports; then
                    if [[ -d "$WARP_DIR" ]]; then warp_manage refresh || echo "分流保护文件刷新失败。"
                    else echo "已检查节点端口。WARP 尚未启用。"; fi
                else echo "源端口保护检查失败，请处理上方提示后重试。"; fi ;;
            11)
                warp_manage gemini-family || true
                echo 'auto 跟随名单。指定 ipv4 或 ipv6 后，Gemini 将单独选路。'
                read -rp '输入 auto、ipv4 或 ipv6（更改需要短暂重启 WARP，回车返回）: ' profile || return 0
                if [[ -n "$profile" ]]; then warp_manage gemini-family "$profile" || true; fi
                ;;
            0|"") return 0 ;;
            *) echo '请输入 0–11。' ;;
        esac
        panel_pause '维护' || return 0
    done
}

warp_menu() {
    local choice profile confirm state count gemini
    while true; do
        panel_clear
        panel_section "$C_CYAN" 'B WARP 分流管理'
        state="未启用"
        if systemctl is-active --quiet "$WARP_UNIT" 2>/dev/null; then state="运行中"
        elif [[ -d "$WARP_DIR" ]]; then state="已配置，服务停止"
        fi
        count=$(warp_current_domains | awk 'NF {n++} END {print n+0}')
        gemini=$(cat "$WARP_GEMINI_FAMILY" 2>/dev/null || echo auto)
        [[ "$gemini" != auto ]] || gemini="跟随名单"
        echo "状态：$state｜名单：${count}条｜出口策略：$(warp_egress_setting)｜Gemini：$gemini"
        warp_options "$(panel_width)"
        echo '  0. 返回首页'
        read -rp 'B 区操作编号（0–5）：' choice || return 0
        case "$choice" in
            1) warp_manage check || true ;;
            2) warp_domains_menu; continue ;;
            3) echo "当前名单策略：$(warp_egress_setting)。更改可能短暂重启 WARP。"
               read -rp 'ipv4（默认）、ipv6 或 auto（自动），回车返回：' profile || return 0
               if [[ -n "$profile" ]]; then warp_manage egress-family "$profile" || true; fi ;;
            4) warp_maintenance_menu; continue ;;
            5) if [[ -d "$WARP_DIR" ]]; then
                   read -rp '关闭后名单域名将回到原有出口。确认关闭？[y/N] ' confirm || return 0
                   if [[ "${confirm,,}" == y ]]; then warp_manage disable || true; else echo '已取消关闭。'; fi
               else warp_menu_begin || echo '启用未完成，请进入诊断与维护。'
               fi ;;
            0|"") return 0 ;;
            *) echo '请输入 0–5。' ;;
        esac
        panel_pause 'B 区' || return 0
    done
}

show_menu() {
    local remote_ver choice width
    remote_ver=$(check_remote_version 2>/dev/null) || remote_ver=""
    while true; do
        local status_badge domain listen has_update
        local is_running=false
        if has_systemd; then
            if systemctl is-active --quiet hysteria-server 2>/dev/null; then
                is_running=true
            fi
        elif has_openrc; then
            if rc-service hysteria-server status 2>/dev/null | grep -q "started"; then
                is_running=true
            fi
        else
            if pgrep -fx "$PROCESS_PATTERN" >/dev/null 2>&1; then
                is_running=true
            fi
        fi

        if [[ "$is_running" == "true" ]]; then
            status_badge="${C_GREEN}● 运行中${C_RESET}"
        else
            status_badge="${C_RED}● 已停止${C_RESET}"
        fi

        domain=$(get_domain)
        listen=$(get_listen)
        [[ -z "$listen" ]] && listen="未配置"
        has_update=false
        if [[ -n "$remote_ver" ]]; then
            has_update=true
        fi

        panel_clear
        width=$(panel_width)
        panel_logo "$width"
        printf '  主节点  %b    UDP  %b%s%b\n' "$status_badge" "$C_CYAN" "$listen" "$C_RESET"
        printf '  域名    %b%s%b' "$C_WHITE" "$domain" "$C_RESET"
        if (( width < 52 )); then printf '\n '; fi
        printf '   混淆  %bSalamander%b\n' "$C_AMBER" "$C_RESET"
        if [[ "$has_update" == "true" ]]; then
            echo -e "  ${C_BAR}  ${C_SPARK}✦ 发现脚本新版本  v${remote_ver} (当前: v${SCRIPT_VERSION})  ▶ 输入 U 即可更新${C_RESET}"
        fi
        panel_section "$C_ORANGE_BOLD" 'A 节点管理'
        nodes_options "$width"
        panel_section "$C_CYAN" 'B WARP 分流管理'
        warp_options "$width"
        panel_section "$C_GREEN" 'C 端口与防火墙'
        ports_options "$width"
        if (( width < 56 )); then
            printf '  %bU. 更新脚本    V. 端到端验收\n  R. 回退脚本    0. 退出%b\n' "$C_GRAY_LIGHT" "$C_RESET"
        else
            printf '  %bU. 更新脚本    V. 端到端验收    R. 回退脚本    0. 退出%b\n' "$C_GRAY_LIGHT" "$C_RESET"
        fi
        read -rp '先选区域 [A/B/C] › ' choice || return 0
        case "${choice^^}" in
            A) nodes_menu; continue ;;
            B) warp_menu; continue ;;
            C) ports_menu; continue ;;
            U)
                if update_script && [[ -x "$BUDS_CLI" ]]; then
                    panel_pause '首页' || return 0
                    exec "$BUDS_CLI" hy2
                fi ;;
            V) verify_nodes || true ;;
            R)
                if rollback_script && [[ -x "$BUDS_CLI" ]]; then
                    panel_pause '首页' || return 0
                    exec "$BUDS_CLI" hy2
                fi ;;
            0) return 0 ;;
            *) echo '请先输入 A、B 或 C 进入对应区域，再输入该区的编号。' ;;
        esac
        panel_pause '首页' || return 0
    done
}

check_root

case "$1" in
    _node-firewall)
        CONFIG_DIR=$3
        [[ -d "$CONFIG_DIR" && "$CONFIG_DIR" == */.main-edit-* && "$4" =~ ^[0-9]+(-[0-9]+)?$ ]] || exit 2
        case "$2" in
            open)
                UFW_PORT_RULE="${4//-/:}/udp"
                info() { echo "$*"; }
                warn() { echo "$*" >&2; exit 1; }
                configure_firewall ;;
            close) cleanup_firewall ;;
            *) exit 2 ;;
        esac ;;
    status) status ;;
    verify) verify_nodes "${2:-all}" ;;
    log) log ;;
    restart|stop|start|link|client) nodes_manage "$1" main ;;
    warp) shift; warp_manage "$@" ;;
    nodes|node) shift; nodes_manage "$@" ;;
    ports|port) shift; ports_manage "$@" ;;
    renew-hook) upgrade_cert_hook "${2:-}" ;;
    renew-test) renew_test ;;
    uninstall) uninstall "${2:-}" ;;
    update)
        if [[ "${2:-}" == "rollback" ]]; then rollback_script
        else update_script; fi ;;
    rollback) rollback_script ;;
    check-update) update_script check ;;
    auto-update) auto_update "$2" ;;
    version|-v|--version)
        echo "buds-hy2 v${SCRIPT_VERSION}"
        exit 0
        ;;
    *) show_menu ;;
esac
# end buds-hy2 CLI
BUDS_CLI_EOF
}

prepare_install_ports() (
    local BUDS_CLI
    BUDS_CLI=$(mktemp) || return 1
    trap 'rm -f -- "$BUDS_CLI"' EXIT
    write_buds_cli && bash "$BUDS_CLI" hy2 nodes prepare-install-ports "$1"
)

display_summary() {
    echo -e "\n  ${C_BAR}  ${C_GREEN}✔ Hysteria 2 节点部署完成 · DEPLOYMENT SUCCESSFUL${C_RESET}"
    /usr/local/bin/buds hy2 link
    echo -e "  ${C_SUBBAR}  ${C_ORANGE_BOLD}常用管理命令${C_RESET} ${C_GRAY_MID}· CLI COMMANDS${C_RESET}"
    echo -e "     ${C_ORANGE_BOLD}buds hy2${C_RESET}          ${C_GRAY_MID}随时打开 MiMo 极客交互式管理面板${C_RESET}"
    echo -e "     ${C_ORANGE_BOLD}buds hy2 status${C_RESET}   ${C_GRAY_MID}查看服务运行状态与监听端口${C_RESET}"
    echo -e "     ${C_ORANGE_BOLD}buds hy2 link${C_RESET}     ${C_GRAY_MID}查看节点连接链接与导入凭据${C_RESET}"
    echo -e "     ${C_ORANGE_BOLD}buds hy2 log${C_RESET}      ${C_GRAY_MID}查看实时日志 (Ctrl+C 退出)${C_RESET}"
    echo -e "     ${C_ORANGE_BOLD}buds hy2 restart${C_RESET}  ${C_GRAY_MID}重启服务${C_RESET}"
    echo -e "     ${C_ORANGE_BOLD}buds hy2 update${C_RESET}   ${C_GRAY_MID}检查并更新管理脚本到最新版本${C_RESET}\n"
}

main() {
    check_root
    if [[ -f "$CONFIG_FILE" ]]; then
        if [[ -x "$BUDS_CLI" ]]; then
            info "检测到已有节点，打开管理菜单。"
            exec "$BUDS_CLI" hy2
        fi
        error "已有 Hysteria 配置，但管理命令缺失；为避免覆盖现有节点，停止安装。"
        exit 1
    fi
    detect_virtualization
    detect_init_system
    install_dependencies
    collect_parameters
    setup_certificates
    install_official_core
    if [[ "$IS_PORT_HOPPING" == true ]]; then
        prepare_install_ports "${LISTEN_STR#:}" || { error "跳跃端口保护未就绪，请换一个范围或选用单端口后重新安装。"; return 1; }
    fi
    generate_server_config
    tune_kernel_network
    setup_cli
    configure_service
    configure_firewall
    start_service
    "$BUDS_CLI" hy2 auto-update enable || warn "请配置系统定时器，或使用 buds hy2 update 手动更新。"
    display_summary
}

main "$@"
