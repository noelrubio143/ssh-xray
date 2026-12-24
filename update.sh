#!/bin/bash
# AMBER update: panel at amber-menu. "bash update.sh all" = pati ws-stunnel at gomux.
[ "$(id -u)" = 0 ] || { echo "Run as root"; exit 1; }
[ -x /usr/local/bin/amber-menu ] || { echo "Wala pang install. Patakbuhin muna ang install.sh"; exit 1; }
R=https://raw.githubusercontent.com/noelrubio143/ssh-xray/main
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
FILES="install.sh panel-install.sh"
[ "$1" = all ] && FILES="$FILES insshws.sh ins-gomux.sh"
# i-download at i-check muna lahat bago may baguhin
for f in $FILES; do
    curl -fsSL "$R/$f" -o "$T/$f" && sed -i 's/\r$//' "$T/$f" && bash -n "$T/$f" || { echo "[!] Sira o wala: $f. Walang binago."; exit 1; }
done
sed -n "/^cat << 'CLI_MENU'/,/^CLI_MENU\$/p" "$T/install.sh" | sed '1d;$d' > "$T/menu"
[ -s "$T/menu" ] && bash -n "$T/menu" && install -m 755 "$T/menu" /usr/local/bin/amber-menu && echo "[OK] amber-menu"
if [ "$1" = all ]; then
    mkdir -p /usr/local/lib
    echo 'gh_get() { curl -fsSL "$1" ${2:+-o "$2"}; }' > /usr/local/lib/amber-ghget.sh
    bash "$T/insshws.sh" && bash "$T/ins-gomux.sh" || echo "[!] May error sa ws-stunnel o gomux"
fi
bash "$T/panel-install.sh"

# ---- Slipstream: i-update ang script; kung wala pa, i-install ----
if curl -fsSL "$R/slipstream.sh" -o "$T/slip" && bash -n "$T/slip"; then
    install -m 755 "$T/slip" /root/slipstream.sh
    mkdir -p /usr/local/lib
    echo 'gh_get() { curl -fsSL "$1" ${2:+-o "$2"}; }' > /usr/local/lib/amber-ghget.sh
    if [ -f /etc/slipstream-rust/slipstream-rust-all.conf ]; then
        echo "[OK] Slipstream naka-install na. Pamahalaan: amber-menu -> 9"
    else
        echo "Ii-install ang slipstream (piliin ang mode na 'all')..."
        bash /root/slipstream.sh
    fi
else
    echo "[!] Wala o sira ang slipstream.sh sa repo"
fi
