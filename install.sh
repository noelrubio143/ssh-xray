#!/bin/bash
# =========================================================================
# AMBER VPN - IP-BASED SELF-SIGNED DEPLOYMENT SUITE (v6.1 Engine)
# =========================================================================
set +m

# Color Palette (256-color extended ANSI)
CYAN='\033[38;5;51m'
BLUE='\033[38;5;39m'
GREEN='\033[38;5;82m'
YELLOW='\033[38;5;220m'
RED='\033[38;5;196m'
PURPLE='\033[38;5;141m'
WHITE='\033[1;37m'
GRAY='\033[38;5;245m'
NC='\033[0m'
BOLD='\033[1m'
TG_LINK="https://t.me/AMBER1432"

cleanup_terminal() {
    setterm -cursor on 2>/dev/null
    echo -e "${NC}"
}
trap cleanup_terminal EXIT INT TERM

spin_pid=""
start_spinner() {
    local msg="$1"
    setterm -cursor off 2>/dev/null
    (
        local delay=0.08
        local spinstr='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
        while true; do
            local temp=${spinstr#?}
            printf "\r\033[K    ${CYAN}%c${NC}  ${WHITE}%s${NC}" "$spinstr" "$msg"
            spinstr=$temp${spinstr%"$temp"}
            sleep $delay
        done
    ) &
    spin_pid=$!
}

stop_spinner() {
    local status="${1:-0}"
    local msg="$2"
    if [ -n "$spin_pid" ]; then
        kill "$spin_pid" &>/dev/null
        wait "$spin_pid" 2>/dev/null
    fi
    setterm -cursor on 2>/dev/null
    if [ "$status" -eq 0 ]; then
        printf "\r\033[K    ${GREEN}✔${NC}  ${WHITE}%s${NC}\n" "$msg"
    else
        printf "\r\033[K    ${RED}✖${NC}  ${WHITE}%s${NC}\n" "$msg"
    fi
}

error_exit() {
    stop_spinner 1 "Task Aborted: $1"
    echo ""
    echo -e "    ${RED}${BOLD}CRITICAL DEPLOYMENT FAILURE${NC}"
    echo -e "    ${WHITE}$1${NC}\n"
    exit 1
}

run_with_progress() {
    local cmd="$1"
    local label="$2"
    local est_time="${3:-12}"
    setterm -cursor off 2>/dev/null
    eval "$cmd" > /tmp/amber_build.log 2>&1 &
    local pid=$!
    local count=0
    local spinstr='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
    while kill -0 "$pid" 2>/dev/null; do
        local spin_idx=$((count % 10))
        local spin_char="${spinstr:$spin_idx:1}"
        local percent=$(( (count * 100) / (est_time * 10) ))
        if [ "$percent" -gt 95 ]; then percent=95; fi
        if [ "$percent" -lt 5 ]; then percent=5; fi
        printf "\r\033[K    ${CYAN}%s${NC}  ${PURPLE}[${CYAN}%3d%%${PURPLE}]${NC}  ${WHITE}%s${NC}" \
        "$spin_char" "$percent" "$label"
        sleep 0.1
        ((count++))
    done
    wait "$pid"
    local exit_code=$?
    setterm -cursor on 2>/dev/null
    if [ "$exit_code" -eq 0 ]; then
        printf "\r\033[K    ${GREEN}✔${NC}  ${PURPLE}[${GREEN}100%%${PURPLE}]${NC}  ${WHITE}%s${NC}\n" "$label"
    else
        printf "\r\033[K    ${RED}✖${NC}  ${PURPLE}[${RED}FAIL${PURPLE}]${NC}  ${WHITE}%s${NC}\n" "$label"
        echo -e "\n${RED}${BOLD}Execution Details:${NC}"
        tail -n 5 /tmp/amber_build.log | sed 's/^/    /g'
        error_exit "Failed step: $label"
    fi
}

SERVER_IP=$(curl -s --connect-timeout 3 https://api.ipify.org || curl -s --connect-timeout 3 https://ifconfig.me || echo "127.0.0.1")

draw_header() {
    clear
    local CPU_MODEL
    CPU_MODEL=$(lscpu 2>/dev/null | grep "Model name" | cut -d':' -f2 | sed -e 's/^[ \t]*//' | head -n1)
    if [ -z "$CPU_MODEL" ]; then CPU_MODEL="Generic CPU Architecture"; fi
    echo ""
    echo -e "    ${CYAN}${BOLD}AMBER VPN NETWORK ACCELERATOR${NC} ${GRAY}(v6.1 IP-Only Engine)${NC}"
    echo -e "    ${GRAY}Public IP :${NC} ${YELLOW}${SERVER_IP}${NC}"
    echo -e "    ${GRAY}Kernel    :${NC} ${GREEN}$(uname -r | cut -d'-' -f1)${NC}"
    echo -e "    ${GRAY}Hardware  :${NC} ${WHITE}${CPU_MODEL:0:40}${NC}"
    echo -e "    ${GRAY}Telegram  :${NC} ${BLUE}${TG_LINK}${NC}"
    echo ""
}

draw_header

if [ "$(id -u)" -ne 0 ]; then
    error_exit "Root execution privilege required. Re-run script using 'sudo -i'."
fi

if command -v apt-get &>/dev/null; then
    PKG_MAN="apt-get"
    export DEBIAN_FRONTEND=noninteractive
    APT_OPT='-o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold"'
elif command -v dnf &>/dev/null; then
    PKG_MAN="dnf"
elif command -v yum &>/dev/null; then
    PKG_MAN="yum"
else
    error_exit "Unsupported Linux distribution."
fi

# ---- Lahat ng download: public, walang token ----
command -v curl >/dev/null 2>&1 || $PKG_MAN install -y -q curl >/dev/null 2>&1
REPO_RAW="https://raw.githubusercontent.com/noelrubio143/ssh-xray/main"
mkdir -p /usr/local/lib
echo 'gh_get() { curl -fsSL "$1" ${2:+-o "$2"}; }' > /usr/local/lib/amber-ghget.sh
. /usr/local/lib/amber-ghget.sh

NET_INTF=$(ip route show | awk '/default/ {print $5}' | head -n1)
if [ -z "$NET_INTF" ]; then NET_INTF="eth0"; fi

# =========================================================================
# PHASE 0: VPS RESOURCE REFRESH & SYSTEM UPGRADE
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 0 : VPS RESOURCE REFRESH & SYSTEM UPGRADE${NC}"
start_spinner "Releasing Stale Package Locks & Flushing RAM Caches..."
sync && echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
rm -f /var/lib/apt/lists/lock /var/cache/apt/archives/lock /var/lib/dpkg/lock* 2>/dev/null
if [ "$PKG_MAN" == "apt-get" ]; then dpkg --configure -a 2>/dev/null; fi
stop_spinner 0 "System Memory Caches Flushed & Package Locks Cleared"

if [ "$PKG_MAN" == "apt-get" ]; then
    run_with_progress "apt-get update -y -qq $APT_OPT" "Synchronizing Package Repositories" 5
    run_with_progress "apt-get upgrade -y -qq $APT_OPT" "Upgrading Base OS System Packages" 15
else
    run_with_progress "$PKG_MAN update -y -q" "Refreshed Package Repositories" 10
fi
echo ""

# =========================================================================
# PHASE 1: HARDWARE MEMORY & SWAP SAFEGUARD
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 1 : HARDWARE MEMORY & SWAP ANALYSIS${NC}"
start_spinner "Evaluating Memory Constraints..."
sleep 0.4
TOTAL_RAM_MB=$(free -m | awk '/^Mem:/ {print $2}')
if [ "$TOTAL_RAM_MB" -lt 1024 ]; then
    stop_spinner 0 "System RAM: ${YELLOW}${TOTAL_RAM_MB}MB (Low-Memory VPS Detected)${NC}"
    if ! swapon --show | grep -q "/swapfile"; then
        run_with_progress "fallocate -l 1G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=1024 2>/dev/null; chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile" "Allocating 1GB Swap Virtual Memory" 4
    else
        echo -e "      ${GREEN}✔${NC}  ${WHITE}1GB Swap Virtual Memory Active${NC}"
    fi
else
    stop_spinner 0 "System RAM: ${GREEN}${TOTAL_RAM_MB}MB (Optimal Hardware Tier)${NC}"
fi
echo ""

# =========================================================================
# PHASE 2: DEPENDENCY DEPLOYMENT & SOCKET CLEANUP
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 2 : DEPENDENCY DEPLOYMENT & SOCKET CLEANUP${NC}"
start_spinner "Stopping Pre-existing Proxy Services..."
systemctl stop nginx badvpn badvpn-udpgw ssh-ws xray amber-ws microsocks gomux ws-stunnel ws-dropbear 2>/dev/null || true
systemctl disable nginx amber-ws >/dev/null 2>&1 || true
stop_spinner 0 "Target Services Cleared"

if [ "$PKG_MAN" == "apt-get" ]; then
    run_with_progress "apt-get install -y -qq $APT_OPT git build-essential cmake g++ make pkg-config curl coreutils unzip python3 cron psmisc sudo openssl libssl-dev iptables iptables-persistent net-tools iproute2 dnsutils bc jq vnstat" "Installing Core Dependencies & Build Tools" 12
else
    run_with_progress "$PKG_MAN install -y -q git gcc gcc-c++ cmake make pkgconfig curl coreutils unzip python3 psmisc sudo openssl openssl-devel iptables iptables-services net-tools iproute bind-utils bc jq vnstat" "Installing Core Dependencies & Build Tools" 12
fi

fuser -k 80/tcp 443/tcp 8080/tcp 1080/tcp 7300/udp 2>/dev/null || true
echo ""

# =========================================================================
# PHASE 3: ENVIRONMENT & CREDENTIALS SETUP
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 3 : ENVIRONMENT & CREDENTIALS SETUP${NC}"
ADMIN_USER="ambervpn"
ADMIN_PASS="ambervpn"
TROJAN_PASSWORD="ambervpn"
UUID=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null || echo "11111111-2222-3333-4444-555555555555")

if ! id "$ADMIN_USER" &>/dev/null; then
    useradd -m -s /bin/bash "$ADMIN_USER" 2>/dev/null
fi
echo "$ADMIN_USER:$ADMIN_PASS" | chpasswd
echo "$ADMIN_USER ALL=(ALL:ALL) ALL" > /etc/sudoers.d/$ADMIN_USER
chmod 440 /etc/sudoers.d/$ADMIN_USER

echo -e "      ${GREEN}✔${NC}  ${WHITE}Target IP Address:${NC} ${CYAN}$SERVER_IP${NC}"
echo -e "      ${GREEN}✔${NC}  ${WHITE}Admin User Configured:${NC} ${YELLOW}$ADMIN_USER${NC}"
echo -e "      ${GREEN}✔${NC}  ${WHITE}Generated Proxy UUID:${NC}  ${YELLOW}$UUID${NC}"

mkdir -p /etc/amber-vpn
cat << CONFIG_ENV > /etc/amber-vpn.conf
UUID="$UUID"
TROJAN_PASSWORD="$TROJAN_PASSWORD"
ADMIN_USER="$ADMIN_USER"
ADMIN_PASS="$ADMIN_PASS"
NET_INTF="$NET_INTF"
SERVER_IP="$SERVER_IP"
CONFIG_ENV
chmod 600 /etc/amber-vpn.conf
echo ""

# =========================================================================
# PHASE 4: KERNEL NETWORK ACCELERATION MATRIX
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 4 : KERNEL NETWORK ACCELERATION MATRIX${NC}"
start_spinner "Applying TCP BBR Congestion Control & Socket Buffer Tuning..."
modprobe tcp_bbr 2>/dev/null || true
cat << 'SYSCTL_HARDEN' > /etc/sysctl.d/99-amber-accelerator.conf
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.ip_forward = 1
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.core.somaxconn = 65535
fs.file-max = 2097152
SYSCTL_HARDEN
sysctl --system &>/dev/null || true
stop_spinner 0 "Kernel Tuning Applied (BBR Enabled, High-Throughput Buffers)"
echo ""

# =========================================================================
# PHASE 5: SSL / TLS CERTIFICATE ACQUISITION ENGINE (IP BOUND)
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 5 : SSL / TLS CERTIFICATE ISSUANCE${NC}"
SSL_DIR="/etc/xray"
mkdir -p "$SSL_DIR"
start_spinner "Generating Self-Signed Certificate Bound to Server IP..."
sleep 1
CERT_PATH="$SSL_DIR/xray.crt"
KEY_PATH="$SSL_DIR/xray.key"

# Generate robust OpenSSL config to ensure IP SAN works on ALL OpenSSL versions
cat << OPENSSL_CNF > /tmp/openssl.cnf
[req]
default_bits = 2048
prompt = no
default_md = sha256
distinguished_name = dn
x509_extensions = v3_req

[dn]
C = US
ST = State
L = City
O = AmberVPN
CN = $SERVER_IP

[v3_req]
subjectAltName = IP:$SERVER_IP
OPENSSL_CNF

openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
-keyout "$KEY_PATH" -out "$CERT_PATH" \
-config /tmp/openssl.cnf &>/dev/null
rm -f /tmp/openssl.cnf

if [ -f "$CERT_PATH" ] && [ -f "$KEY_PATH" ]; then
    stop_spinner 0 "Self-Signed Certificate Successfully Bound to IP $SERVER_IP"
else
    stop_spinner 1 "Failed to Generate Self-Signed Certificate"
    error_exit "Certificate generation failed"
fi

sed -i '/^CERT_PATH=/d' /etc/amber-vpn.conf
sed -i '/^KEY_PATH=/d' /etc/amber-vpn.conf
echo "CERT_PATH=\"$CERT_PATH\"" >> /etc/amber-vpn.conf
echo "KEY_PATH=\"$KEY_PATH\"" >> /etc/amber-vpn.conf
echo ""

# =========================================================================
# PHASE 6: XRAY CORE MULTI-PROTOCOL SUBSYSTEM
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 6 : XRAY MULTI-PROTOCOL SUBSYSTEM${NC}"
install_xray() {
    local zip
    case "$(uname -m)" in
        x86_64)        zip="Xray-linux-64.zip" ;;
        aarch64|arm64) zip="Xray-linux-arm64-v8a.zip" ;;
        armv7l|armv8l) zip="Xray-linux-arm32-v7a.zip" ;;
        *) echo "Unsupported CPU: $(uname -m)"; return 1 ;;
    esac
    gh_get "https://github.com/XTLS/Xray-core/releases/latest/download/$zip" /tmp/xray.zip || return 1
    rm -rf /tmp/xray-extract && mkdir -p /tmp/xray-extract /usr/local/etc/xray
    unzip -o -q /tmp/xray.zip xray -d /tmp/xray-extract || return 1
    install -m 755 /tmp/xray-extract/xray /usr/local/bin/xray || return 1
    rm -rf /tmp/xray.zip /tmp/xray-extract /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d
    cat > /etc/systemd/system/xray.service << 'XRAY_UNIT'
[Unit]
Description=Xray Service
After=network.target nss-lookup.target

[Service]
User=root
ExecStart=/usr/local/bin/xray run -config /usr/local/etc/xray/config.json
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
XRAY_UNIT
    systemctl daemon-reload
}
run_with_progress "install_xray" "Deploying Xray-Core" 10

cat << XRAY_CONF > /usr/local/etc/xray/config.json
{
  "log": { "loglevel": "warning" },
  "dns": { "servers": [ "1.1.1.1", "8.8.8.8", "localhost" ] },
  "inbounds": [
    { "port": 14016, "listen": "127.0.0.1", "protocol": "vless", "settings": { "clients": [ { "id": "$UUID" } ], "decryption": "none" }, "streamSettings": { "network": "ws", "wsSettings": { "path": "/vless" } } },
    { "port": 23456, "listen": "127.0.0.1", "protocol": "vmess", "settings": { "clients": [ { "id": "$UUID" } ] }, "streamSettings": { "network": "ws", "wsSettings": { "path": "/vmess" } } },
    { "port": 25432, "listen": "127.0.0.1", "protocol": "trojan", "settings": { "clients": [ { "password": "$TROJAN_PASSWORD" } ] }, "streamSettings": { "network": "ws", "wsSettings": { "path": "/trojan-ws" } } }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct" }, { "protocol": "blackhole", "tag": "block" } ]
}
XRAY_CONF

systemctl restart xray && systemctl enable xray >/dev/null 2>&1
echo -e "      ${GREEN}✔${NC}  ${WHITE}Xray Active with Routing Enabled${NC}"
echo ""

# =========================================================================
# PHASE 7: GOMUX EDGE + SSH WEBSOCKET
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 7 : GOMUX & SOCKET ROUTING INFRASTRUCTURE${NC}"
run_repo_script() {
    gh_get "$REPO_RAW/$1" /tmp/repo-step.sh || return 1
    sed -i 's/\r$//' /tmp/repo-step.sh
    bash /tmp/repo-step.sh
}
run_with_progress "run_repo_script insshws.sh" "Installing SSH WebSocket (ws-stunnel :700)" 90
run_with_progress "run_repo_script ins-gomux.sh" "Installing gomux (80/443/8080 -> SSH + Xray)" 90
rm -f /tmp/repo-step.sh
echo ""

# =========================================================================
# PHASE 8: BADVPN UDPGW & MICROSOCKS SUBSYSTEM
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 8 : BADVPN UDPGW & MICROSOCKS SUBSYSTEM${NC}"
compile_badvpn() {
    if [ "$(uname -m)" = "x86_64" ]; then
        gh_get "$REPO_RAW/newudpgw" /usr/local/bin/badvpn-udpgw || return 1
        chmod +x /usr/local/bin/badvpn-udpgw
        return
    fi
    rm -rf /tmp/badvpn-build
    git clone --depth 1 https://github.com/ambrop72/badvpn.git /tmp/badvpn-build
    cd /tmp/badvpn-build || return
    cmake -DBUILD_NOTHING_BY_DEFAULT=1 -DBUILD_UDPGW=1 .
    make -j"$(nproc 2>/dev/null || echo 1)"
    cp udpgw/badvpn-udpgw /usr/local/bin/badvpn-udpgw
    chmod +x /usr/local/bin/badvpn-udpgw
    cd / && rm -rf /tmp/badvpn-build
}
run_with_progress "compile_badvpn" "Compiling & Deploying BadVPN UDPGW (Port 7300)" 12

cat << 'SYSTEMD_BADVPN' > /etc/systemd/system/badvpn.service
[Unit]
Description=BadVPN UDP Gateway Daemon
After=network.target

[Service]
ExecStart=/usr/local/bin/badvpn-udpgw --listen-addr 127.0.0.1:7300 --max-clients 1000 --max-connections-for-client 10
Restart=always
RestartSec=3
User=root

[Install]
WantedBy=multi-user.target
SYSTEMD_BADVPN

compile_microsocks() {
    rm -rf /tmp/microsocks-build
    git clone --depth 1 https://github.com/rofl0r/microsocks.git /tmp/microsocks-build
    cd /tmp/microsocks-build || return
    make -j"$(nproc 2>/dev/null || echo 1)"
    cp microsocks /usr/local/bin/microsocks
    chmod +x /usr/local/bin/microsocks
    cd / && rm -rf /tmp/microsocks-build
}
run_with_progress "compile_microsocks" "Compiling & Deploying MicroSocks Proxy (Port 1080)" 8

cat << 'SYSTEMD_MICROSOCKS' > /etc/systemd/system/microsocks.service
[Unit]
Description=MicroSocks Lightweight SOCKS5 Server
After=network.target

[Service]
ExecStart=/usr/local/bin/microsocks -i 0.0.0.0 -p 1080
Restart=always
RestartSec=3
User=nobody

[Install]
WantedBy=multi-user.target
SYSTEMD_MICROSOCKS

systemctl daemon-reload
systemctl start badvpn microsocks
systemctl enable badvpn microsocks >/dev/null 2>&1
echo -e "      ${GREEN}✔${NC}  ${WHITE}BadVPN UDPGW (UDP:7300) & MicroSocks (SOCKS5:1080) Active${NC}"
echo ""

# =========================================================================
# PHASE 9: CLI MANAGEMENT DASHBOARD (AMBER-MENU)
# =========================================================================
echo -e "    ${CYAN}${BOLD}PHASE 9 : COMPILING CLI DASHBOARD${NC}"
cat << 'CLI_MENU' > /usr/local/bin/amber-menu
#!/bin/bash
CYAN='\033[38;5;51m'
BLUE='\033[38;5;39m'
GREEN='\033[38;5;82m'
YELLOW='\033[38;5;220m'
RED='\033[38;5;196m'
PURPLE='\033[38;5;141m'
WHITE='\033[1;37m'
GRAY='\033[38;5;245m'
NC='\033[0m'
BOLD='\033[1m'

source /etc/amber-vpn.conf

format_bytes() {
    local bytes=$1
    if [[ $bytes -lt 1024 ]]; then echo "${bytes} B"
    elif [[ $bytes -lt 1048576 ]]; then echo "$((bytes / 1024)) KB"
    elif [[ $bytes -lt 1073741824 ]]; then echo "$((bytes / 1048576)) MB"
    else echo "$((bytes / 1073741824)) GB"
    fi
}

get_network_usage() {
    if [ -f "/sys/class/net/$NET_INTF/statistics/rx_bytes" ]; then
        RX=$(cat /sys/class/net/$NET_INTF/statistics/rx_bytes)
        TX=$(cat /sys/class/net/$NET_INTF/statistics/tx_bytes)
        echo "RX: $(format_bytes $RX)  |  TX: $(format_bytes $TX)"
    else
        echo "Data unavailable"
    fi
}

generate_links() {
    source /etc/amber-vpn.conf
    VLESS_LINK="vless://$UUID@$SERVER_IP:443?path=%2Fvless&security=tls&allowInsecure=1&encryption=none&type=ws#ambervpn_VLESS"
    VMESS_JSON=$(echo -n "{\"v\":\"2\",\"ps\":\"ambervpn_VMESS\",\"add\":\"$SERVER_IP\",\"port\":\"443\",\"id\":\"$UUID\",\"aid\":\"0\",\"scy\":\"auto\",\"net\":\"ws\",\"type\":\"none\",\"host\":\"$SERVER_IP\",\"path\":\"/vmess\",\"tls\":\"tls\",\"sni\":\"$SERVER_IP\",\"skip-cert-verify\":true}" | base64 | tr -d '\r\n')
    VMESS_LINK="vmess://$VMESS_JSON"
    TROJAN_LINK="trojan://$TROJAN_PASSWORD@$SERVER_IP:443?path=%2Ftrojan-ws&security=tls&allowInsecure=1&type=ws#ambervpn_TROJAN"
}

show_dashboard() {
    clear
    generate_links
    local CPU_USE=$(top -bn1 | grep "Cpu(s)" | sed "s/.*, *\([0-9.]*\)%* id.*/\1/" | awk '{print 100 - $1"%"}')
    local RAM_USE=$(free -m | awk '/Mem:/ { printf("%3.1f%%", $3/$2*100) }')
    local UPTIME=$(uptime -p | sed 's/up //')
    local NET_STATS=$(get_network_usage)
    
    echo ""
    echo -e "    ${CYAN}${BOLD}AMBER VPN  |  ADVANCED CLI DASHBOARD${NC}"
    echo -e "    ${GRAY}Host IP :${NC} ${YELLOW}$SERVER_IP${NC}"
    echo ""
    echo -e "    ${WHITE}${BOLD}SYSTEM TELEMETRY${NC}"
    echo -e "      ${GRAY}Uptime  :${NC} ${GREEN}$UPTIME${NC}"
    echo -e "      ${GRAY}Load    :${NC} ${WHITE}CPU: $CPU_USE  |  RAM: $RAM_USE${NC}"
    echo -e "      ${GRAY}Network :${NC} ${PURPLE}$NET_STATS${NC}"
    echo ""
    echo -e "    ${WHITE}${BOLD}MANAGEMENT MODULES${NC}"
    echo -e "      ${PURPLE}1)${NC} View Active Credentials & URIs"
    echo -e "      ${PURPLE}2)${NC} Service Status & Power Controls"
    echo -e "      ${PURPLE}3)${NC} Change Passwords (Trojan & Admin)"
    echo -e "      ${PURPLE}4)${NC} Security: Regenerate VPN UUID"
    echo -e "      ${PURPLE}5)${NC} Force Renew Current SSL Certificate"
    echo -e "      ${PURPLE}6)${NC} Live System Logs Monitor"
    echo -e "      ${PURPLE}7)${NC} Xray Accounts (gawa / view / delete)"
    echo -e "      ${PURPLE}8)${NC} SSH Accounts (gawa / view / delete)"
    echo -e "      ${PURPLE}9)${NC} Slipstream DNS tunnel (install / manage)"
    echo -e "      ${PURPLE}0)${NC} Exit CLI"
    echo ""
}

view_credentials() {
    clear
    generate_links
    echo ""
    echo -e "    ${GREEN}${BOLD}ACTIVE CREDENTIALS & CONNECTION URIs${NC}"
    echo ""
    echo -e "    ${WHITE}${BOLD}SERVER ACCESS${NC}"
    echo -e "      ${GRAY}Admin User :${NC} ${YELLOW}$ADMIN_USER${NC}"
    echo -e "      ${GRAY}Admin Pass :${NC} ${YELLOW}$ADMIN_PASS${NC}"
    echo ""
    echo -e "    ${WHITE}${BOLD}AUXILIARY PROXIES${NC}"
    echo -e "      ${GRAY}BadVPN UDPGW Port :${NC} ${YELLOW}7300${NC}"
    echo -e "      ${GRAY}MicroSocks Port   :${NC} ${YELLOW}1080 (SOCKS5)${NC}"
    echo ""
    echo -e "    ${WHITE}${BOLD}XRAY PROTOCOL KEYS${NC}"
    echo -e "      ${GRAY}UUID        :${NC} ${YELLOW}$UUID${NC}"
    echo -e "      ${GRAY}Trojan Key :${NC} ${YELLOW}$TROJAN_PASSWORD${NC}"
    echo ""
    echo -e "    ${PURPLE}${BOLD}CLIENT URIs${NC}"
    echo -e "      ${GRAY}VLESS WS TLS:${NC}\n${WHITE}$VLESS_LINK${NC}\n"
    echo -e "      ${GRAY}VMESS WS TLS:${NC}\n${WHITE}$VMESS_LINK${NC}\n"
    echo -e "      ${GRAY}TROJAN WS TLS:${NC}\n${WHITE}$TROJAN_LINK${NC}\n"
    echo -e "    ${WHITE}${BOLD}CUSTOM HTTP PAYLOAD (SSH-WS)${NC}"
    echo -e "      ${YELLOW}GET / HTTP/1.1[crlf]Host: $SERVER_IP[crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf][crlf]${NC}"
    echo ""
    read -p "    Press [Enter] to return..."
}

manage_services() {
    clear
    echo ""
    echo -e "    ${WHITE}${BOLD}CORE SERVICE STATUS${NC}"
    echo ""
    for srv in gomux ws-stunnel xray badvpn microsocks; do
        if systemctl is-active --quiet "$srv"; then
            printf "      %-12s :  ${GREEN}ONLINE${NC}\n" "$srv"
        else
            printf "      %-12s :  ${RED}OFFLINE${NC}\n" "$srv"
        fi
    done
    echo ""
    echo -e "      ${PURPLE}1)${NC} Restart All Services"
    echo -e "      ${PURPLE}2)${NC} Return to Dashboard"
    echo ""
    read -p "    Select Option: " srv_opt
    if [ "$srv_opt" == "1" ]; then
        echo -e "\n${GRAY}Restarting infrastructure...${NC}"
        systemctl restart gomux ws-stunnel xray badvpn microsocks
        echo -e "    ${GREEN}✔ Services successfully reloaded.${NC}"
        sleep 2
    fi
}

change_passwords() {
    clear
    echo ""
    echo -e "    ${CYAN}${BOLD}PASSWORD & CREDENTIAL MANAGEMENT${NC}"
    echo -e "      ${PURPLE}1)${NC} Change Trojan Proxy Password"
    echo -e "      ${PURPLE}2)${NC} Change System Admin User Password ($ADMIN_USER)"
    echo -e "      ${PURPLE}3)${NC} Change Both Passwords"
    echo -e "      ${PURPLE}0)${NC} Return to Dashboard"
    echo ""
    read -p "    Select Option: " pass_opt
    case $pass_opt in
        1)
            read -p "    Enter new Trojan password: " NEW_TROJAN
            if [ -n "$NEW_TROJAN" ]; then
                jq --arg p "$NEW_TROJAN" '.inbounds[2].settings.clients[0].password = $p' /usr/local/etc/xray/config.json > /tmp/xray.json && mv /tmp/xray.json /usr/local/etc/xray/config.json
                sed -i "s/TROJAN_PASSWORD=.*/TROJAN_PASSWORD=\"$NEW_TROJAN\"/g" /etc/amber-vpn.conf
                source /etc/amber-vpn.conf
                systemctl restart xray
                echo -e "    ${GREEN}✔ Trojan password updated and Xray reloaded!${NC}"
            fi
            ;;
        2)
            read -p "    Enter new password for $ADMIN_USER: " NEW_ADMIN_PASS
            if [ -n "$NEW_ADMIN_PASS" ]; then
                echo "$ADMIN_USER:$NEW_ADMIN_PASS" | chpasswd
                sed -i "s/ADMIN_PASS=.*/ADMIN_PASS=\"$NEW_ADMIN_PASS\"/g" /etc/amber-vpn.conf
                source /etc/amber-vpn.conf
                echo -e "    ${GREEN}✔ Admin user password updated!${NC}"
            fi
            ;;
        3)
            read -p "    Enter new Trojan password: " NEW_TROJAN
            read -p "    Enter new password for $ADMIN_USER: " NEW_ADMIN_PASS
            if [ -n "$NEW_TROJAN" ]; then
                jq --arg p "$NEW_TROJAN" '.inbounds[2].settings.clients[0].password = $p' /usr/local/etc/xray/config.json > /tmp/xray.json && mv /tmp/xray.json /usr/local/etc/xray/config.json
                sed -i "s/TROJAN_PASSWORD=.*/TROJAN_PASSWORD=\"$NEW_TROJAN\"/g" /etc/amber-vpn.conf
                systemctl restart xray
            fi
            if [ -n "$NEW_ADMIN_PASS" ]; then
                echo "$ADMIN_USER:$NEW_ADMIN_PASS" | chpasswd
                sed -i "s/ADMIN_PASS=.*/ADMIN_PASS=\"$NEW_ADMIN_PASS\"/g" /etc/amber-vpn.conf
            fi
            source /etc/amber-vpn.conf
            echo -e "    ${GREEN}✔ Credentials updated successfully!${NC}"
            ;;
        0) return ;;
        *) echo -e "    ${RED}Invalid selection${NC}" ;;
    esac
    sleep 2
}

regenerate_credentials() {
    clear
    echo ""
    echo -e "    ${RED}${BOLD}SECURITY: REGENERATE PROTOCOL UUID${NC}"
    echo -e "    ${GRAY}This will update your VLESS/VMESS user ID.${NC}"
    echo ""
    read -p "    Are you sure you want to proceed? (y/N): " confirm
    if [[ "$confirm" =~ ^[Yy]$ ]]; then
        NEW_UUID=$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid)
        jq --arg u "$NEW_UUID" '.inbounds[0].settings.clients[0].id = $u | .inbounds[1].settings.clients[0].id = $u' /usr/local/etc/xray/config.json > /tmp/xray.json && mv /tmp/xray.json /usr/local/etc/xray/config.json
        sed -i "s/UUID=.*/UUID=\"$NEW_UUID\"/g" /etc/amber-vpn.conf
        source /etc/amber-vpn.conf
        systemctl restart xray
        echo -e "\n${GREEN}✔ UUID successfully regenerated and applied.${NC}"
        echo -e "    ${GRAY}New UUID:${NC} ${YELLOW}$NEW_UUID${NC}"
        sleep 3
    fi
}

renew_ssl() {
    clear
    echo ""
    echo -e "    ${CYAN}${BOLD}REGENERATE SELF-SIGNED SSL CERTIFICATE${NC}"
    echo -e "    ${GRAY}Creating new certificate bound to IP: $SERVER_IP${NC}"
    echo ""
    SSL_DIR="/etc/xray"
    CERT_PATH="$SSL_DIR/xray.crt"
    KEY_PATH="$SSL_DIR/xray.key"
    
    [ -f "$CERT_PATH" ] && cp "$CERT_PATH" "$CERT_PATH.backup.$(date +%s)"
    [ -f "$KEY_PATH" ] && cp "$KEY_PATH" "$KEY_PATH.backup.$(date +%s)"
    
    cat << OPENSSL_CNF > /tmp/openssl.cnf
[req]
default_bits = 2048
prompt = no
default_md = sha256
distinguished_name = dn
x509_extensions = v3_req

[dn]
C = US
ST = State
L = City
O = AmberVPN
CN = $SERVER_IP

[v3_req]
subjectAltName = IP:$SERVER_IP
OPENSSL_CNF

    openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
    -keyout "$KEY_PATH" -out "$CERT_PATH" \
    -config /tmp/openssl.cnf &>/dev/null
    rm -f /tmp/openssl.cnf

    if [ -f "$CERT_PATH" ] && [ -f "$KEY_PATH" ]; then
        echo -e "    ${GREEN}✔ New self-signed certificate successfully generated!${NC}"
        systemctl restart gomux
        echo -e "    ${GREEN}✔ gomux restarted with new certificate.${NC}"
    else
        echo -e "    ${RED}✖ Certificate generation failed. Restoring backup.${NC}"
        [ -f "$CERT_PATH.backup."* ] && cp "$CERT_PATH.backup."* "$CERT_PATH" 2>/dev/null
        [ -f "$KEY_PATH.backup."* ] && cp "$KEY_PATH.backup."* "$KEY_PATH" 2>/dev/null
    fi
    echo ""
    read -p "    Press [Enter] to return..."
}

view_logs() {
    clear
    echo ""
    echo -e "    ${WHITE}${BOLD}SYSTEM LOGS MONITOR${NC}"
    echo -e "      ${PURPLE}1)${NC} Xray Core Logs"
    echo -e "      ${PURPLE}2)${NC} gomux Logs"
    echo -e "      ${PURPLE}3)${NC} ws-dropbear Logs"
    echo -e "      ${PURPLE}4)${NC} ws-stunnel Logs"
    echo -e "      ${PURPLE}5)${NC} BadVPN UDPGW Logs"
    echo -e "      ${PURPLE}6)${NC} MicroSocks Logs"
    echo -e "      ${PURPLE}0)${NC} Return to Dashboard"
    echo ""
    read -p "    Select Log Stream: " log_opt
    echo -e "    ${GRAY}(Press CTRL+C to exit log view)${NC}\n"
    case $log_opt in
        1) journalctl -u xray -f --lines=30 ;;
        2) journalctl -u gomux -f --lines=30 ;;
        3) journalctl -u ws-dropbear -f --lines=30 ;;
        4) journalctl -u ws-stunnel -f --lines=30 ;;
        5) journalctl -u badvpn -f --lines=30 ;;
        6) journalctl -u microsocks -f --lines=30 ;;
        *) return ;;
    esac
}

XCONF="/usr/local/etc/xray/config.json"
XDB="/etc/amber-vpn/xray-users.db"    # user proto id expiry
SDB="/etc/amber-vpn/ssh-users.db"     # user expiry
touch "$XDB" "$SDB" 2>/dev/null; chmod 600 "$XDB" "$SDB" 2>/dev/null
SPASS="/etc/amber-vpn/ssh-pass.db"    # user:password (root lang)
PDB="/var/lib/amber-panel/db.json"    # database ng subscriber panel
( umask 077; touch "$SPASS" ) 2>/dev/null; chmod 600 "$SPASS" 2>/dev/null

apply_xray() {  # $@ = jq arguments + filter
    local tmp; tmp=$(mktemp /tmp/xray.XXXXXX.json)
    if jq "$@" "$XCONF" > "$tmp" && xray run -test -config "$tmp" >/dev/null 2>&1; then
        cat "$tmp" > "$XCONF"; rm -f "$tmp"; systemctl restart xray
    else
        rm -f "$tmp"; echo -e "    ${RED}✖ Invalid Xray config, walang binago.${NC}"; return 1
    fi
}

ask_account() {  # sets NEW_USER, DAYS, EXP
    read -p "    Username: " NEW_USER
    [[ "$NEW_USER" =~ ^[a-z][a-z0-9_-]{2,23}$ ]] || { echo -e "    ${RED}3-24 characters: maliit na letra, numero, _ o - (letra ang una).${NC}"; return 1; }
    read -p "    Ilang araw [30]: " DAYS; DAYS=${DAYS:-30}
    [[ "$DAYS" =~ ^[1-9][0-9]{0,3}$ ]] || { echo -e "    ${RED}Numero lang.${NC}"; return 1; }
    EXP=$(date -d "+$DAYS days" +%F)
}

xray_link() {  # user proto id
    case $2 in
        vless)  echo "vless://$3@$SERVER_IP:443?path=%2Fvless&security=tls&allowInsecure=1&encryption=none&type=ws#$1" ;;
        trojan) echo "trojan://$3@$SERVER_IP:443?path=%2Ftrojan-ws&security=tls&allowInsecure=1&type=ws#$1" ;;
        vmess)  echo "vmess://$(jq -cn --arg n "$1" --arg a "$SERVER_IP" --arg i "$3" '{v:"2",ps:$n,add:$a,port:"443",id:$i,aid:"0",scy:"auto",net:"ws",type:"none",host:$a,path:"/vmess",tls:"tls",sni:$a,"skip-cert-verify":true}' | base64 -w0)" ;;
    esac
}

create_xray() {
    local proto idx key id
    echo -e "      ${PURPLE}1)${NC} VLESS   ${PURPLE}2)${NC} VMESS   ${PURPLE}3)${NC} TROJAN"
    read -p "    Protocol: " p
    case $p in 1) proto=vless; idx=0; key=id ;; 2) proto=vmess; idx=1; key=id ;; 3) proto=trojan; idx=2; key=password ;; *) return ;; esac
    ask_account || return
    awk -v u="$NEW_USER" '$1==u{f=1} END{exit !f}' "$XDB" && { echo -e "    ${RED}May ganyang username na.${NC}"; return; }
    id=$(cat /proc/sys/kernel/random/uuid)
    apply_xray --argjson n "$idx" --arg k "$key" --arg v "$id" --arg e "$NEW_USER" \
        '.inbounds[$n].settings.clients += [{($k): $v, email: $e}]' || return
    echo "$NEW_USER $proto $id $EXP" >> "$XDB"
    echo -e "\n    ${GREEN}✔ Nagawa. Expiry: $EXP${NC}\n"
    xray_link "$NEW_USER" "$proto" "$id"
}

remove_xray() {  # user
    apply_xray --arg e "$1" '(.inbounds[].settings.clients) |= map(select(.email != $e))' || return 1
    sed -i "/^$1 /d" "$XDB"
}

create_ssh() {
    local pass
    ask_account || return
    id "$NEW_USER" &>/dev/null && { echo -e "    ${RED}May ganyang user na sa system.${NC}"; return; }
    read -p "    Password: " pass
    [[ -n "$pass" && "$pass" != *:* ]] || { echo -e "    ${RED}Bawal ang blangko o may ':'.${NC}"; return; }
    useradd -M -s /bin/false -e "$(date -d "+$((DAYS + 1)) days" +%F)" "$NEW_USER" || return
    echo "$NEW_USER:$pass" | chpasswd || { userdel "$NEW_USER"; return; }
    echo "$NEW_USER $EXP" >> "$SDB"
    sed -i "/^$NEW_USER:/d" "$SPASS" 2>/dev/null; echo "$NEW_USER:$pass" >> "$SPASS"
    echo -e "\n    ${GREEN}✔ SSH account nagawa${NC}"
    echo "    Host     : $SERVER_IP"
    echo "    Ports    : 80, 443, 8080"
    echo "    Username : $NEW_USER"
    echo "    Password : $pass"
    echo "    Expiry   : $EXP"
    echo "    Payload  : GET / HTTP/1.1[crlf]Host: $SERVER_IP[crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf][crlf]"
}

L="${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"

pick_account() {  # xray | ssh, pamagat -> sets PICK, PPROTO, PID, PEXP
    local db=$XDB rows n=1 u a b c pick
    [ "$1" = ssh ] && db=$SDB
    clear; echo -e "$L\n    ${CYAN}${BOLD}$2 ${1^^} ACCOUNT${NC}\n$L"
    mapfile -t rows < <(grep -v '^[[:space:]]*$' "$db" 2>/dev/null)
    if [ ${#rows[@]} -eq 0 ]; then echo -e "\n    Walang ${1^^} account."; return 1; fi
    printf "    %-4s %-8s %-18s %s\n" "No" "Type" "Username" "Expiry"; echo -e "$L"
    for c in "${rows[@]}"; do
        if [ "$1" = ssh ]; then read -r u b <<< "$c"; a=ssh
        else read -r u a _ b <<< "$c"; fi
        printf "    %-4s %-8s %-18s %s\n" "$n" "${a^^}" "$u" "$b"; n=$((n + 1))
    done
    echo -e "$L"
    read -rp "    Pumili ng numero (0 = bumalik): " pick
    [[ "$pick" =~ ^[1-9][0-9]{0,4}$ ]] && (( pick <= ${#rows[@]} )) || return 1
    if [ "$1" = ssh ]; then read -r PICK PEXP <<< "${rows[pick-1]}"; PPROTO=ssh; PID=""
    else read -r PICK PPROTO PID PEXP <<< "${rows[pick-1]}"; fi
}

slip_info() {
    local d
    d=$(sed -n 's/^DOMAIN="\?\([^"]*\).*/\1/p' /etc/slipstream-rust/slipstream-rust-all.conf 2>/dev/null | head -n1)
    [ -n "$d" ] && echo "    Slipstream  : $d"
}

ssh_password() {  # user
    local p
    p=$(awk -v u="$1" 'index($0, u":")==1 {print substr($0, length(u)+2); exit}' "$SPASS" 2>/dev/null)
    # account na gawa ng panel bago ang update: nasa database ng panel ang password
    [ -n "$p" ] || p=$(jq -r --arg u "$1" 'to_entries[] | select((.key|endswith(":ssh")) and .value.user==$u) | .value.text' "$PDB" 2>/dev/null | sed -n 's/^Password: //p' | head -n1)
    echo "${p:-(hindi naka-save: gawa bago ang update)}"
}

view_account() {  # xray | ssh
    pick_account "$1" "VIEW" || return
    clear; echo -e "$L\n    ${GREEN}${BOLD}${PPROTO^^} ACCOUNT${NC}\n$L"
    if [ "$1" = ssh ]; then
        echo "    Username    : $PICK"
        echo "    Password    : $(ssh_password "$PICK")"
        echo "    Expired On  : $PEXP"
        echo -e "$L"
        echo "    Host / IP   : $SERVER_IP"
        echo "    SSH WS      : 80, 8080"
        echo "    SSH SSL WS  : 443"
        echo "    UDPGW       : 7300"
        slip_info
        echo -e "$L"
        echo "    Payload     : GET / HTTP/1.1[crlf]Host: $SERVER_IP[crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf][crlf]"
    else
        local path=/vless label=id
        [ "$PPROTO" = vmess ] && path=/vmess
        [ "$PPROTO" = trojan ] && { path=/trojan-ws; label=key; }
        echo "    Remarks     : $PICK"
        echo "    Host / IP   : $SERVER_IP"
        echo "    Port TLS    : 443"
        printf "    %-12s: %s\n" "$label" "$PID"
        echo "    Network     : ws"
        echo "    Path        : $path"
        echo "    Expired On  : $PEXP"
        slip_info
        echo -e "$L"
        echo "    Link TLS:"
        xray_link "$PICK" "$PPROTO" "$PID"
    fi
    echo -e "$L"
}

forget_account() {  # kind user: alisin din sa panel para makagawa ulit ang subscriber
    [ -f "$PDB" ] || return 0
    local out
    out=$(jq --arg k ":$1" --arg u "$2" 'with_entries(select(((.key|endswith($k)) and .value.user==$u) | not))' "$PDB") && printf '%s\n' "$out" > "$PDB"
}

delete_account() {  # xray | ssh
    local ok
    pick_account "$1" "DELETE" || return
    read -rp "    Burahin si $PICK? (y/N): " ok
    [[ "$ok" =~ ^[Yy]$ ]] || { echo "    Hindi binura."; return; }
    if [ "$1" = ssh ]; then
        pkill -KILL -u "$PICK" 2>/dev/null
        if id "$PICK" &>/dev/null; then userdel -f "$PICK" || { echo -e "    ${RED}✖ Hindi nabura.${NC}"; return; }; fi
        sed -i "/^$PICK /d" "$SDB"; sed -i "/^$PICK:/d" "$SPASS" 2>/dev/null
    else
        remove_xray "$PICK" || return
    fi
    forget_account "$PPROTO" "$PICK"
    echo -e "    ${GREEN}✔ Nabura: $PICK (${PPROTO^^}, expiry $PEXP)${NC}"
}

account_menu() {  # xray | ssh
    local db=$XDB
    [ "$1" = ssh ] && db=$SDB
    clear
    echo -e "\n    ${CYAN}${BOLD}${1^^} ACCOUNTS${NC}"
    echo -e "      ${PURPLE}1)${NC} Gumawa ng account"
    echo -e "      ${PURPLE}2)${NC} View account"
    echo -e "      ${PURPLE}3)${NC} Delete account"
    echo -e "      ${PURPLE}4)${NC} Listahan ng members"
    echo -e "      ${PURPLE}0)${NC} Bumalik\n"
    read -p "    Select Option: " a_opt
    case $a_opt in
        1) create_$1 ;;
        2) view_account "$1" ;;
        3) delete_account "$1" ;;
        4) if [ "$1" = ssh ]; then awk '{print "    "$1"  exp "$2}' "$db"
           else awk '{print "    "$1"  "$2"  exp "$4}' "$db"; fi
           echo "    Kabuuan: $(grep -c . "$db")" ;;
        *) return ;;
    esac
    echo ""; read -p "    Press [Enter] to return..."
}

expire_xray() {  # tinatawag ng cron
    local today u p i e
    today=$(date +%F)
    for u in $(awk -v t="$today" '$4 < t {print $1}' "$XDB"); do remove_xray "$u"; done
}

if [ "$1" = "expire" ]; then expire_xray; exit 0; fi

while true; do
    show_dashboard
    read -p "    Select Module [0-9]: " main_opt
    case $main_opt in
        1) view_credentials ;;
        2) manage_services ;;
        3) change_passwords ;;
        4) regenerate_credentials ;;
        5) renew_ssl ;;
        6) view_logs ;;
        7) account_menu xray ;;
        8) account_menu ssh ;;
        9) curl -fsSL -o /root/slipstream.sh https://raw.githubusercontent.com/noelrubio143/ssh-xray/main/slipstream.sh && bash /root/slipstream.sh || { echo "    Hindi ma-run ang slipstream.sh (na-upload na ba?)"; sleep 3; } ;;
        0) clear; exit 0 ;;
        *) echo -e "    ${RED}Invalid selection${NC}"; sleep 1 ;;
    esac
done
CLI_MENU

chmod +x /usr/local/bin/amber-menu
# araw-araw na pagtanggal ng expired na Xray account (SSH: kusang nag-e-expire)
echo "5 0 * * * root /usr/local/bin/amber-menu expire >/dev/null 2>&1" > /etc/cron.d/amber-expire
chmod 644 /etc/cron.d/amber-expire
systemctl enable --now cron >/dev/null 2>&1 || systemctl enable --now crond >/dev/null 2>&1 || true
echo -e "      ${GREEN}✔${NC}  ${WHITE}Management Interface Deployed to /usr/local/bin/amber-menu${NC}"
echo ""
echo -e "    ${GREEN}${BOLD}DEPLOYMENT COMPLETE${NC}"
echo -e "    ${WHITE}Execute command ${CYAN}amber-menu${WHITE} to access the control panel.${NC}"
echo ""

# ---- zram + swap ----
SWAP_SH="$(dirname "$(readlink -f "$0")")/swap.sh"
[ -f "$SWAP_SH" ] && bash "$SWAP_SH"

# ---- Subscriber panel (hiwalay na script; puwedeng patakbuhin ulit mag-isa) ----
PANEL_SH="$(dirname "$(readlink -f "$0")")/panel-install.sh"
if [ -f "$PANEL_SH" ]; then bash "$PANEL_SH"; else echo "    Wala ang panel-install.sh sa tabi ng install.sh."; fi
