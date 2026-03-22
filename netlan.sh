#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# NETLAN - Gateway Escolar
# Ubuntu Server 22.04 / 24.04
# Funciones:
# - Instalación guiada
# - NAT con nftables
# - DHCP + DNS cache con dnsmasq
# - Proxy caché HTTP con Squid (intercept + explícito)
# - Menú de administración
# - Estado, logs, leases, backups y reconfiguración
# ============================================================

APP_NAME="NETLAN"
APP_VERSION="2.0"
STATE_DIR="/etc/netlan"
STATE_FILE="${STATE_DIR}/netlan.conf"
BACKUP_DIR_BASE="/root/netlan-backups"
TMP_DIR="/tmp/netlan"
mkdir -p "$STATE_DIR" "$TMP_DIR"

# -----------------------------
# Utilidades generales
# -----------------------------
die() {
  echo "[ERROR] $*" >&2
  exit 1
}

need_root() {
  [[ $EUID -eq 0 ]] || die "Debes ejecutar este script como root."
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Falta el comando requerido: $1"
}

log() {
  echo "[INFO] $*"
}

msgbox() {
  whiptail --title "$APP_NAME" --msgbox "$1" 14 78
}

yesno() {
  whiptail --title "$APP_NAME" --yesno "$1" 14 78
}

inputbox() {
  local title="$1"
  local prompt="$2"
  local default="${3:-}"
  whiptail --title "$title" --inputbox "$prompt" 14 78 "$default" 3>&1 1>&2 2>&3
}

textbox_file() {
  local file="$1"
  if [[ -f "$file" ]]; then
    whiptail --title "$APP_NAME" --textbox "$file" 28 100
  else
    msgbox "No existe el archivo:\n$file"
  fi
}

run_or_msg() {
  local cmd="$1"
  local outfile="${TMP_DIR}/output.txt"
  bash -lc "$cmd" >"$outfile" 2>&1 || true
  whiptail --title "$APP_NAME" --textbox "$outfile" 28 100
}

backup_file() {
  local f="$1"
  local stamp
  stamp="$(date +%F-%H%M%S)"
  mkdir -p "${BACKUP_DIR_BASE}/${stamp}"
  if [[ -f "$f" ]]; then
    cp -a "$f" "${BACKUP_DIR_BASE}/${stamp}/"
  fi
}

save_state() {
  mkdir -p "$STATE_DIR"
  cat > "$STATE_FILE" <<EOF
WAN_IF="${WAN_IF:-}"
LAN_IF="${LAN_IF:-}"
LAN_IP="${LAN_IP:-}"
LAN_CIDR="${LAN_CIDR:-}"
LAN_NETWORK="${LAN_NETWORK:-}"
DHCP_START="${DHCP_START:-}"
DHCP_END="${DHCP_END:-}"
UPSTREAM_DNS1="${UPSTREAM_DNS1:-}"
UPSTREAM_DNS2="${UPSTREAM_DNS2:-}"
SQUID_CACHE_MB="${SQUID_CACHE_MB:-}"
DNS_CACHE_SIZE="${DNS_CACHE_SIZE:-}"
PROXY_EXPLICIT_PORT="${PROXY_EXPLICIT_PORT:-3128}"
PROXY_INTERCEPT_PORT="${PROXY_INTERCEPT_PORT:-3129}"
LOCAL_DOMAIN="${LOCAL_DOMAIN:-liceo.local}"
EOF
  chmod 600 "$STATE_FILE"
}

load_state() {
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE"
  fi
}

detect_netplan_file() {
  local found
  found="$(find /etc/netplan -maxdepth 1 -type f | head -n 1 || true)"
  if [[ -n "$found" ]]; then
    NETPLAN_FILE="$found"
  else
    NETPLAN_FILE="/etc/netplan/00-installer-config.yaml"
  fi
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

list_interfaces() {
  ip -o link show | awk -F': ' '{print $2}' | grep -v '^lo$'
}

menu_interfaces() {
  local title="$1"
  local prompt="$2"
  local options=()
  local iface
  while IFS= read -r iface; do
    options+=("$iface" "")
  done < <(list_interfaces)
  whiptail --title "$title" --menu "$prompt" 20 78 10 "${options[@]}" 3>&1 1>&2 2>&3
}

choose_from_file() {
  local title="$1"
  local file="$2"
  local options=()
  local line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    options+=("$line" "")
  done < "$file"
  whiptail --title "$title" --menu "Selecciona una opción" 20 78 10 "${options[@]}" 3>&1 1>&2 2>&3
}

install_packages() {
  log "Instalando paquetes..."
  apt update
  apt install -y \
    whiptail dnsmasq squid nftables net-tools iproute2 curl wget \
    lsof procps systemd-resolved ca-certificates
}

configure_netplan() {
  detect_netplan_file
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
}

enable_ip_forward() {
  backup_file "/etc/sysctl.conf"
  if grep -q '^#\?net.ipv4.ip_forward=' /etc/sysctl.conf; then
    sed -i 's/^#\?net.ipv4.ip_forward=.*/net.ipv4.ip_forward=1/' /etc/sysctl.conf
  else
    echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf
  fi
  sysctl -p >/dev/null
}

configure_dnsmasq() {
  backup_file "/etc/dnsmasq.conf"

  cat > /etc/dnsmasq.conf <<EOF
# ===========================
# dnsmasq - NETLAN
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

domain=${LOCAL_DOMAIN}
local=/${LOCAL_DOMAIN}/
expand-hosts

address=/proxy.${LOCAL_DOMAIN}/${LAN_IP}
address=/gateway.${LOCAL_DOMAIN}/${LAN_IP}
EOF

  systemctl enable dnsmasq
  systemctl restart dnsmasq
}

configure_squid() {
  backup_file "/etc/squid/squid.conf"

  cat > /etc/squid/squid.conf <<EOF
# ===========================
# Squid - NETLAN
# ===========================
visible_hostname proxy.${LOCAL_DOMAIN}

# Proxy explícito
http_port ${PROXY_EXPLICIT_PORT}

# Proxy intercept HTTP
http_port ${PROXY_INTERCEPT_PORT} intercept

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

refresh_pattern ^ftp:           1440  20% 10080
refresh_pattern ^gopher:        1440   0% 1440
refresh_pattern -i (/cgi-bin/|\\?) 0   0% 0
refresh_pattern .               0     20% 4320

access_log /var/log/squid/access.log
cache_log /var/log/squid/cache.log
coredump_dir /var/spool/squid
EOF

  rm -rf /var/spool/squid/*
  squid -z || true
  systemctl enable squid
  systemctl restart squid
}

configure_nftables() {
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

    ip protocol icmp accept

    # SSH desde LAN
    iifname "${LAN_IF}" tcp dport 22 accept

    # DNS + DHCP desde LAN
    iifname "${LAN_IF}" udp dport 53 accept
    iifname "${LAN_IF}" tcp dport 53 accept
    iifname "${LAN_IF}" udp dport 67 accept
    iifname "${LAN_IF}" udp dport 68 accept

    # Proxy explícito / intercept
    iifname "${LAN_IF}" tcp dport ${PROXY_EXPLICIT_PORT} accept
    iifname "${LAN_IF}" tcp dport ${PROXY_INTERCEPT_PORT} accept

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

    # Interceptar HTTP desde LAN y enviarlo a Squid intercept
    iifname "${LAN_IF}" tcp dport 80 redirect to :${PROXY_INTERCEPT_PORT}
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
}

write_summary() {
  cat > /root/RESUMEN-NETLAN.txt <<EOF
=========================================
RESUMEN NETLAN
=========================================
Versión: ${APP_VERSION}
WAN: ${WAN_IF}
LAN: ${LAN_IF}
IP LAN servidor: ${LAN_IP}/${LAN_CIDR}
Red LAN: ${LAN_NETWORK}/${LAN_CIDR}
DHCP: ${DHCP_START} - ${DHCP_END}
DNS local: ${LAN_IP}
DNS upstream: ${UPSTREAM_DNS1}, ${UPSTREAM_DNS2}
Proxy explícito: http://${LAN_IP}:${PROXY_EXPLICIT_PORT}
Proxy transparente HTTP: habilitado
Dominio local: ${LOCAL_DOMAIN}
Backups: ${BACKUP_DIR_BASE}

Pruebas:
1) Cliente obtiene IP por DHCP
2) ping ${LAN_IP}
3) nslookup gateway.${LOCAL_DOMAIN} ${LAN_IP}
4) Navegación HTTP
5) tail -f /var/log/squid/access.log
EOF
}

initial_wizard() {
  WAN_IF="$(menu_interfaces "Interfaz WAN" "Selecciona la interfaz que sale a Internet")"
  LAN_IF="$(menu_interfaces "Interfaz LAN" "Selecciona la interfaz que va hacia la red interna/switches")"

  [[ "$WAN_IF" != "$LAN_IF" ]] || die "WAN y LAN no pueden ser la misma interfaz."

  LAN_IP="$(inputbox "IP LAN" "Ingresa la IP LAN del gateway" "${LAN_IP:-192.168.10.1}")"
  LAN_CIDR="$(inputbox "CIDR" "Ingresa el prefijo CIDR de la LAN" "${LAN_CIDR:-24}")"
  DHCP_START="$(inputbox "DHCP inicio" "Primera IP del rango DHCP" "${DHCP_START:-192.168.10.100}")"
  DHCP_END="$(inputbox "DHCP fin" "Última IP del rango DHCP" "${DHCP_END:-192.168.10.220}")"
  UPSTREAM_DNS1="$(inputbox "DNS 1" "DNS upstream principal" "${UPSTREAM_DNS1:-1.1.1.1}")"
  UPSTREAM_DNS2="$(inputbox "DNS 2" "DNS upstream secundario" "${UPSTREAM_DNS2:-8.8.8.8}")"
  SQUID_CACHE_MB="$(inputbox "Caché Squid" "Tamaño de caché Squid en MB" "${SQUID_CACHE_MB:-4096}")"
  DNS_CACHE_SIZE="$(inputbox "Caché DNS" "cache-size para dnsmasq" "${DNS_CACHE_SIZE:-10000}")"
  PROXY_EXPLICIT_PORT="$(inputbox "Puerto proxy explícito" "Puerto proxy manual" "${PROXY_EXPLICIT_PORT:-3128}")"
  PROXY_INTERCEPT_PORT="$(inputbox "Puerto proxy intercept" "Puerto proxy transparente HTTP" "${PROXY_INTERCEPT_PORT:-3129}")"
  LOCAL_DOMAIN="$(inputbox "Dominio local" "Dominio interno LAN" "${LOCAL_DOMAIN:-liceo.local}")"

  readarray -t NETINFO < <(calc_network)
  LAN_NETWORK="${NETINFO[0]}"
  LAN_NETMASK="${NETINFO[1]}"
  LAN_BROADCAST="${NETINFO[2]}"

  local summary
  summary="Resumen de configuración:

WAN: $WAN_IF
LAN: $LAN_IF
IP LAN: $LAN_IP/$LAN_CIDR
Red: $LAN_NETWORK
DHCP: $DHCP_START - $DHCP_END
DNS upstream: $UPSTREAM_DNS1, $UPSTREAM_DNS2
Squid cache: ${SQUID_CACHE_MB} MB
dnsmasq cache-size: $DNS_CACHE_SIZE
Proxy explícito: $PROXY_EXPLICIT_PORT
Proxy intercept: $PROXY_INTERCEPT_PORT
Dominio: $LOCAL_DOMAIN

¿Aplicar configuración?"

  yesno "$summary" || return 1

  install_packages
  configure_netplan
  enable_ip_forward
  configure_dnsmasq
  configure_squid
  configure_nftables
  save_state
  write_summary

  msgbox "Instalación y configuración terminadas.\n\nResumen guardado en:\n/root/RESUMEN-NETLAN.txt"
}

reconfigure_network_wizard() {
  load_state
  WAN_IF="$(menu_interfaces "Interfaz WAN" "Selecciona la interfaz WAN")"
  LAN_IF="$(menu_interfaces "Interfaz LAN" "Selecciona la interfaz LAN")"
  [[ "$WAN_IF" != "$LAN_IF" ]] || die "WAN y LAN no pueden ser la misma interfaz."

  LAN_IP="$(inputbox "IP LAN" "Nueva IP LAN" "${LAN_IP:-192.168.10.1}")"
  LAN_CIDR="$(inputbox "CIDR" "Nuevo prefijo CIDR" "${LAN_CIDR:-24}")"
  readarray -t NETINFO < <(calc_network)
  LAN_NETWORK="${NETINFO[0]}"

  save_state
  configure_netplan
  configure_nftables
  write_summary
  msgbox "Red reconfigurada correctamente."
}

reconfigure_dhcp_dns_wizard() {
  load_state
  DHCP_START="$(inputbox "DHCP inicio" "Primera IP DHCP" "${DHCP_START:-192.168.10.100}")"
  DHCP_END="$(inputbox "DHCP fin" "Última IP DHCP" "${DHCP_END:-192.168.10.220}")"
  UPSTREAM_DNS1="$(inputbox "DNS 1" "DNS upstream principal" "${UPSTREAM_DNS1:-1.1.1.1}")"
  UPSTREAM_DNS2="$(inputbox "DNS 2" "DNS upstream secundario" "${UPSTREAM_DNS2:-8.8.8.8}")"
  DNS_CACHE_SIZE="$(inputbox "Caché DNS" "cache-size dnsmasq" "${DNS_CACHE_SIZE:-10000}")"
  LOCAL_DOMAIN="$(inputbox "Dominio local" "Dominio interno" "${LOCAL_DOMAIN:-liceo.local}")"

  save_state
  configure_dnsmasq
  write_summary
  msgbox "DHCP y DNS reconfigurados."
}

reconfigure_proxy_wizard() {
  load_state
  SQUID_CACHE_MB="$(inputbox "Caché Squid" "Tamaño de caché en MB" "${SQUID_CACHE_MB:-4096}")"
  PROXY_EXPLICIT_PORT="$(inputbox "Puerto proxy explícito" "Puerto proxy manual" "${PROXY_EXPLICIT_PORT:-3128}")"
  PROXY_INTERCEPT_PORT="$(inputbox "Puerto proxy intercept" "Puerto proxy transparente HTTP" "${PROXY_INTERCEPT_PORT:-3129}")"

  save_state
  configure_squid
  configure_nftables
  write_summary
  msgbox "Proxy reconfigurado."
}

restart_services_menu() {
  local opt
  opt=$(whiptail --title "$APP_NAME" --menu "Reiniciar servicios" 18 70 8 \
    "1" "dnsmasq" \
    "2" "squid" \
    "3" "nftables" \
    "4" "todos" \
    "5" "volver" 3>&1 1>&2 2>&3) || return 0

  case "$opt" in
    1) systemctl restart dnsmasq ;;
    2) systemctl restart squid ;;
    3) systemctl restart nftables ;;
    4)
      systemctl restart dnsmasq
      systemctl restart squid
      systemctl restart nftables
      ;;
    5) return 0 ;;
  esac

  msgbox "Servicio(s) reiniciado(s) correctamente."
}

status_menu() {
  local outfile="${TMP_DIR}/status.txt"
  {
    echo "===== IDENTIDAD ====="
    hostnamectl || true
    echo
    echo "===== INTERFACES ====="
    ip -brief a || true
    echo
    echo "===== RUTAS ====="
    ip route || true
    echo
    echo "===== SERVICIOS ====="
    systemctl --no-pager --full status dnsmasq squid nftables 2>/dev/null || true
    echo
    echo "===== SOCKETS CLAVE ====="
    ss -lntup | egrep '(:53|:67|:68|:3128|:3129|:22)' || true
    echo
    echo "===== REGLAS NFT ====="
    nft list ruleset || true
    echo
    echo "===== IP FORWARD ====="
    sysctl net.ipv4.ip_forward || true
    echo
    echo "===== USO DE DISCO ====="
    df -h || true
    echo
    echo "===== MEMORIA ====="
    free -h || true
    echo
    echo "===== UPTIME ====="
    uptime || true
  } > "$outfile" 2>&1

  whiptail --title "$APP_NAME - Estado general" --textbox "$outfile" 30 110
}

show_logs_menu() {
  local opt
  opt=$(whiptail --title "$APP_NAME" --menu "Ver logs" 18 70 8 \
    "1" "/var/log/squid/access.log" \
    "2" "/var/log/squid/cache.log" \
    "3" "journalctl dnsmasq" \
    "4" "journalctl squid" \
    "5" "journalctl nftables" \
    "6" "volver" 3>&1 1>&2 2>&3) || return 0

  case "$opt" in
    1) textbox_file "/var/log/squid/access.log" ;;
    2) textbox_file "/var/log/squid/cache.log" ;;
    3) run_or_msg "journalctl -u dnsmasq -n 200 --no-pager" ;;
    4) run_or_msg "journalctl -u squid -n 200 --no-pager" ;;
    5) run_or_msg "journalctl -u nftables -n 200 --no-pager" ;;
    6) return 0 ;;
  esac
}

show_leases() {
  if [[ -f /var/lib/misc/dnsmasq.leases ]]; then
    textbox_file "/var/lib/misc/dnsmasq.leases"
  else
    msgbox "No existe el archivo de leases de dnsmasq todavía."
  fi
}

edit_raw_configs_menu() {
  local opt
  opt=$(whiptail --title "$APP_NAME" --menu "Editar archivos manualmente" 18 78 8 \
    "1" "Netplan" \
    "2" "dnsmasq.conf" \
    "3" "squid.conf" \
    "4" "nftables.conf" \
    "5" "volver" 3>&1 1>&2 2>&3) || return 0

  detect_netplan_file
  case "$opt" in
    1)
      backup_file "$NETPLAN_FILE"
      ${EDITOR:-nano} "$NETPLAN_FILE"
      netplan generate && netplan apply
      ;;
    2)
      backup_file "/etc/dnsmasq.conf"
      ${EDITOR:-nano} /etc/dnsmasq.conf
      systemctl restart dnsmasq
      ;;
    3)
      backup_file "/etc/squid/squid.conf"
      ${EDITOR:-nano} /etc/squid/squid.conf
      squid -k parse
      systemctl restart squid
      ;;
    4)
      backup_file "/etc/nftables.conf"
      ${EDITOR:-nano} /etc/nftables.conf
      nft -f /etc/nftables.conf
      systemctl restart nftables
      ;;
    5) return 0 ;;
  esac

  msgbox "Cambios aplicados."
}

restore_backup_menu() {
  mkdir -p "$BACKUP_DIR_BASE"
  local listfile="${TMP_DIR}/backups.txt"
  find "$BACKUP_DIR_BASE" -mindepth 1 -maxdepth 1 -type d | sort -r > "$listfile" || true

  if [[ ! -s "$listfile" ]]; then
    msgbox "No hay backups disponibles."
    return 0
  fi

  local selected
  selected="$(choose_from_file "Restaurar backup" "$listfile")" || return 0

  if ! yesno "Se restaurarán archivos desde:\n$selected\n\n¿Continuar?"; then
    return 0
  fi

  for f in "$selected"/*; do
    [[ -f "$f" ]] || continue
    local base
    base="$(basename "$f")"
    case "$base" in
      dnsmasq.conf) cp -a "$f" /etc/dnsmasq.conf ;;
      squid.conf) cp -a "$f" /etc/squid/squid.conf ;;
      nftables.conf) cp -a "$f" /etc/nftables.conf ;;
      *.yaml) detect_netplan_file; cp -a "$f" "$NETPLAN_FILE" ;;
    esac
  done

  netplan generate || true
  netplan apply || true
  systemctl restart dnsmasq || true
  systemctl restart squid || true
  systemctl restart nftables || true

  msgbox "Backup restaurado."
}

quick_tests_menu() {
  load_state
  local outfile="${TMP_DIR}/tests.txt"
  {
    echo "===== PRUEBAS RÁPIDAS ====="
    echo
    echo "1) Ping gateway LAN"
    ping -c 2 "${LAN_IP:-127.0.0.1}" || true
    echo
    echo "2) Resolución DNS externa vía dnsmasq"
    command -v dig >/dev/null 2>&1 && dig @"${LAN_IP:-127.0.0.1}" ubuntu.com +short || echo "dig no instalado"
    echo
    echo "3) Resolución local"
    command -v getent >/dev/null 2>&1 && getent hosts "gateway.${LOCAL_DOMAIN:-liceo.local}" || true
    echo
    echo "4) Servicios escuchando"
    ss -lntup | egrep '(:53|:67|:68|:3128|:3129|:22)' || true
    echo
    echo "5) Default route"
    ip route | grep default || true
  } > "$outfile" 2>&1

  whiptail --title "$APP_NAME - Pruebas rápidas" --textbox "$outfile" 28 100
}

first_run_menu() {
  if [[ ! -f "$STATE_FILE" ]]; then
    if yesno "No existe configuración previa de NETLAN.\n\n¿Quieres ejecutar el asistente inicial ahora?"; then
      initial_wizard || true
    fi
  fi
}

main_menu() {
  while true; do
    local option
    option=$(whiptail --title "$APP_NAME v${APP_VERSION}" --menu "Selecciona una opción" 24 90 14 \
      "1"  "Instalación / configuración inicial guiada" \
      "2"  "Ver estado general" \
      "3"  "Ver interfaces y rutas" \
      "4"  "Ver clientes DHCP (leases)" \
      "5"  "Ver logs" \
      "6"  "Reiniciar servicios" \
      "7"  "Reconfigurar red (WAN/LAN/IP/CIDR)" \
      "8"  "Reconfigurar DHCP/DNS" \
      "9"  "Reconfigurar proxy Squid" \
      "10" "Editar archivos manualmente" \
      "11" "Pruebas rápidas" \
      "12" "Restaurar backup" \
      "13" "Ver resumen actual" \
      "14" "Salir" 3>&1 1>&2 2>&3) || break

    case "$option" in
      1) initial_wizard || true ;;
      2) status_menu ;;
      3) run_or_msg "ip -brief a; echo; ip route" ;;
      4) show_leases ;;
      5) show_logs_menu ;;
      6) restart_services_menu ;;
      7) reconfigure_network_wizard ;;
      8) reconfigure_dhcp_dns_wizard ;;
      9) reconfigure_proxy_wizard ;;
      10) edit_raw_configs_menu ;;
      11) quick_tests_menu ;;
      12) restore_backup_menu ;;
      13)
        write_summary
        textbox_file "/root/RESUMEN-NETLAN.txt"
        ;;
      14) break ;;
    esac
  done
}

# -----------------------------
# Inicio
# -----------------------------
need_root
need_cmd bash
need_cmd ip
need_cmd awk
need_cmd sed
need_cmd grep
need_cmd systemctl
need_cmd whiptail || {
  apt update && apt install -y whiptail
}
need_cmd python3 || {
  apt update && apt install -y python3
}

load_state
first_run_menu
main_menu
