#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# LICEO GATEWAY SETUP
# Ubuntu Server: NAT + DHCP + DNS cache + Squid HTTP intercept
# Autor: uso educativo / administración de red
# ============================================================

if [[ $EUID -ne 0 ]]; then
  echo "Este script debe ejecutarse como root."
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Falta el comando requerido: $1"
    exit 1
  }
}

need_cmd apt
need_cmd ip
need_cmd awk
need_cmd sed
need_cmd grep
need_cmd systemctl

apt update
apt install -y whiptail dnsmasq squid nftables net-tools iproute2 curl

BACKUP_DIR="/root/backup-liceo-gateway-$(date +%F-%H%M%S)"
mkdir -p "$BACKUP_DIR"

backup_file() {
  local f="$1"
  if [[ -f "$f" ]]; then
    cp -a "$f" "$BACKUP_DIR/"
  fi
}

msg() {
  whiptail --title "Liceo Gateway" --msgbox "$1" 12 78
}

inputbox() {
  local title="$1"
  local prompt="$2"
  local default="${3:-}"
  whiptail --title "$title" --inputbox "$prompt" 12 78 "$default" 3>&1 1>&2 2>&3
}

menu_interfaces() {
  local title="$1"
  local prompt="$2"
  local options=()
  while IFS= read -r line; do
    iface=$(echo "$line" | awk -F: '{print $2}' | xargs)
    [[ "$iface" == "lo" ]] && continue
    options+=("$iface" "")
  done < <(ip -o link show)

  whiptail --title "$title" --menu "$prompt" 18 78 8 "${options[@]}" 3>&1 1>&2 2>&3
}

yesno() {
  whiptail --title "Confirmación" --yesno "$1" 12 78
}

calc_network() {
  python3 - <<PY
import ipaddress
ip = ipaddress.ip_interface("${LAN_IP}/${LAN_CIDR}")
print(ip.network.network_address)
print(ip.network.netmask)
print(ip.network.broadcast_address)
PY
}

msg "Este asistente configurará Ubuntu Server como gateway LAN:
- WAN hacia Internet
- LAN interna
- DHCP + DNS caché con dnsmasq
- NAT con nftables
- Proxy caché HTTP transparente con Squid
- Proxy explícito opcional en puerto 3128"

WAN_IF=$(menu_interfaces "Interfaz WAN" "Selecciona la interfaz que sale a Internet")
LAN_IF=$(menu_interfaces "Interfaz LAN" "Selecciona la interfaz que va hacia la red interna/switches")

if [[ "$WAN_IF" == "$LAN_IF" ]]; then
  echo "WAN y LAN no pueden ser la misma interfaz."
  exit 1
fi

LAN_IP=$(inputbox "IP LAN" "Ingresa la IP del servidor en la LAN" "192.168.10.1")
LAN_CIDR=$(inputbox "Máscara CIDR" "Ingresa el prefijo CIDR de la LAN" "24")
DHCP_START=$(inputbox "DHCP inicio" "Primera IP del rango DHCP" "192.168.10.100")
DHCP_END=$(inputbox "DHCP fin" "Última IP del rango DHCP" "192.168.10.220")
UPSTREAM_DNS1=$(inputbox "DNS upstream 1" "DNS externo principal" "1.1.1.1")
UPSTREAM_DNS2=$(inputbox "DNS upstream 2" "DNS externo secundario" "8.8.8.8")
SQUID_CACHE_MB=$(inputbox "Caché Squid" "Tamaño de caché en MB para Squid" "4096")
DNS_CACHE_SIZE=$(inputbox "Caché DNS" "Tamaño de caché de dnsmasq" "10000")

readarray -t NETINFO < <(calc_network)
LAN_NETWORK="${NETINFO[0]}"
LAN_NETMASK="${NETINFO[1]}"
LAN_BROADCAST="${NETINFO[2]}"

SUMMARY="Resumen de configuración:

WAN: $WAN_IF
LAN: $LAN_IF
IP LAN servidor: $LAN_IP/$LAN_CIDR
Red LAN: $LAN_NETWORK
Máscara: $LAN_NETMASK
Broadcast: $LAN_BROADCAST
DHCP: $DHCP_START - $DHCP_END
DNS upstream: $UPSTREAM_DNS1, $UPSTREAM_DNS2
Squid cache: ${SQUID_CACHE_MB} MB
dnsmasq cache-size: $DNS_CACHE_SIZE

¿Aplicar configuración?"

if ! yesno "$SUMMARY"; then
  echo "Operación cancelada."
  exit 0
fi

# ------------------------------------------------------------
# NETPLAN
# ------------------------------------------------------------
NETPLAN_FILE=$(find /etc/netplan -maxdepth 1 -type f | head -n 1)
[[ -z "${NETPLAN_FILE:-}" ]] && NETPLAN_FILE="/etc/netplan/00-installer-config.yaml"

backup_file "$NETPLAN_FILE"

cat > "$NETPLAN_FILE" <<EOF
network:
  version: 2
  renderer: networkd
  ethernets:
    ${WAN_IF}:
      dhcp4: true
    ${LAN_IF}:
      dhcp4: false
      addresses:
        - ${LAN_IP}/${LAN_CIDR}
EOF

netplan generate
netplan apply

# ------------------------------------------------------------
# SYSCTL - IP FORWARD
# ------------------------------------------------------------
backup_file "/etc/sysctl.conf"

if grep -q '^#\?net.ipv4.ip_forward=' /etc/sysctl.conf; then
  sed -i 's/^#\?net.ipv4.ip_forward=.*/net.ipv4.ip_forward=1/' /etc/sysctl.conf
else
  echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf
fi

sysctl -p

# ------------------------------------------------------------
# DNSMASQ
# ------------------------------------------------------------
backup_file "/etc/dnsmasq.conf"

cat > /etc/dnsmasq.conf <<EOF
# ===========================
# dnsmasq - LAN liceo
# ===========================
interface=${LAN_IF}
bind-interfaces

domain-needed
bogus-priv
no-resolv

server=${UPSTREAM_DNS1}
server=${UPSTREAM_DNS2}

cache-size=${DNS_CACHE_SIZE}

dhcp-authoritative
dhcp-range=${DHCP_START},${DHCP_END},12h
dhcp-option=option:router,${LAN_IP}
dhcp-option=option:dns-server,${LAN_IP}

# nombres locales
domain=liceo.local
local=/liceo.local/
expand-hosts

address=/proxy.liceo.local/${LAN_IP}
address=/gateway.liceo.local/${LAN_IP}
EOF

systemctl enable dnsmasq
systemctl restart dnsmasq

# ------------------------------------------------------------
# SQUID
# ------------------------------------------------------------
backup_file "/etc/squid/squid.conf"

cat > /etc/squid/squid.conf <<EOF
# ===========================
# Squid - proxy caché liceo
# ===========================
visible_hostname proxy.liceo.local

# Proxy explícito (opcional en navegadores)
http_port 3128

# Proxy transparente/intercept para HTTP
http_port 3129 intercept

# Red local permitida
acl localnet src ${LAN_NETWORK}/${LAN_CIDR}
acl SSL_ports port 443
acl Safe_ports port 80
acl Safe_ports port 21
acl Safe_ports port 70
acl Safe_ports port 210
acl Safe_ports port 280
acl Safe_ports port 488
acl Safe_ports port 591
acl Safe_ports port 777
acl CONNECT method CONNECT

http_access deny !Safe_ports
http_access deny CONNECT !SSL_ports
http_access allow localhost manager
http_access deny manager
http_access allow localnet
http_access allow localhost
http_access deny all

cache_mem 256 MB
maximum_object_size 128 MB
cache_dir aufs /var/spool/squid ${SQUID_CACHE_MB} 16 256

refresh_pattern ^ftp:           1440    20% 10080
refresh_pattern ^gopher:        1440     0%  1440
refresh_pattern -i (/cgi-bin/|\?) 0      0%     0
refresh_pattern .               0       20% 4320

access_log /var/log/squid/access.log
cache_log /var/log/squid/cache.log
coredump_dir /var/spool/squid
EOF

rm -rf /var/spool/squid/*
squid -z || true
systemctl enable squid
systemctl restart squid

# ------------------------------------------------------------
# NFTABLES
# ------------------------------------------------------------
backup_file "/etc/nftables.conf"

cat > /etc/nftables.conf <<EOF
#!/usr/sbin/nft -f

flush ruleset

table inet filter {
  chain input {
    type filter hook input priority 0;
    policy drop;

    iif "lo" accept
    ct state established,related accept

    # ICMP
    ip protocol icmp accept

    # SSH desde LAN
    iifname "${LAN_IF}" tcp dport 22 accept

    # DNS + DHCP desde LAN
    iifname "${LAN_IF}" udp dport 53 accept
    iifname "${LAN_IF}" tcp dport 53 accept
    iifname "${LAN_IF}" udp dport 67 accept
    iifname "${LAN_IF}" udp dport 68 accept

    # Proxy explícito / intercept
    iifname "${LAN_IF}" tcp dport 3128 accept
    iifname "${LAN_IF}" tcp dport 3129 accept

    # HTTP local opcional
    iifname "${LAN_IF}" tcp dport 80 accept
  }

  chain forward {
    type filter hook forward priority 0;
    policy drop;

    ct state established,related accept
    iifname "${LAN_IF}" oifname "${WAN_IF}" accept
    iifname "${WAN_IF}" oifname "${LAN_IF}" ct state established,related accept
  }

  chain output {
    type filter hook output priority 0;
    policy accept;
  }
}

table ip nat {
  chain prerouting {
    type nat hook prerouting priority -100;

    # Interceptar HTTP desde la LAN y enviarlo a Squid intercept
    iifname "${LAN_IF}" tcp dport 80 redirect to :3129
  }

  chain postrouting {
    type nat hook postrouting priority 100;

    # NAT hacia Internet
    oifname "${WAN_IF}" masquerade
  }
}
EOF

systemctl enable nftables
systemctl restart nftables

# ------------------------------------------------------------
# INFORMACIÓN FINAL
# ------------------------------------------------------------
cat > /root/RESUMEN-LICEO-GATEWAY.txt <<EOF
=========================================
RESUMEN LICEO GATEWAY
=========================================
WAN: ${WAN_IF}
LAN: ${LAN_IF}
IP LAN servidor: ${LAN_IP}/${LAN_CIDR}
Red LAN: ${LAN_NETWORK}/${LAN_CIDR}
DHCP: ${DHCP_START} - ${DHCP_END}
DNS local: ${LAN_IP}
Proxy explícito: http://${LAN_IP}:3128
Proxy transparente HTTP: habilitado
Backups: ${BACKUP_DIR}

Pruebas:
1) Conectar un cliente a la LAN
2) Verificar IP por DHCP
3) Probar ping a ${LAN_IP}
4) Probar resolución DNS
5) Navegar por HTTP y revisar:
   tail -f /var/log/squid/access.log
EOF

msg "Configuración terminada.

Archivo resumen:
 /root/RESUMEN-LICEO-GATEWAY.txt

Proxy explícito:
 http://${LAN_IP}:3128

Proxy transparente HTTP:
 activo mediante nftables -> Squid 3129

Ahora conviene reiniciar el servidor y probar con un equipo cliente."
