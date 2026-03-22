#!/usr/bin/env bash
set -euo pipefail

APP_NAME="NETLAN"
APP_VERSION="3.0"
STATE_DIR="/etc/netlan"
STATE_FILE="${STATE_DIR}/netlan.conf"
BACKUP_DIR_BASE="/root/netlan-backups"
TMP_DIR="/tmp/netlan"

mkdir -p "$STATE_DIR" "$TMP_DIR"

# ============================================================
# UTILIDADES
# ============================================================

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

msgbox() {
  whiptail --title "$APP_NAME" --msgbox "$1" 16 80
}

yesno() {
  whiptail --title "$APP_NAME" --yesno "$1" 16 80
}

inputbox() {
  local title="$1"
  local prompt="$2"
  local default="${3:-}"
  whiptail --title "$title" --inputbox "$prompt" 14 80 "$default" 3>&1 1>&2 2>&3
}

textbox_file() {
  local file="$1"
  if [[ -f "$file" ]]; then
    whiptail --title "$APP_NAME" --textbox "$file" 30 110
  else
    msgbox "No existe el archivo:\n$file"
  fi
}

run_or_msg() {
  local cmd="$1"
  local outfile="${TMP_DIR}/output.txt"
  bash -lc "$cmd" >"$outfile" 2>&1 || true
  whiptail --title "$APP_NAME" --textbox "$outfile" 30 110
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
SQUID_CACHE_MB="${SQUID_CACHE_MB:-4096}"
DNS_CACHE_SIZE="${DNS_CACHE_SIZE:-10000}"
PROXY_EXPLICIT_PORT="${PROXY_EXPLICIT_PORT:-3128}"
PROXY_INTERCEPT_PORT="${PROXY_INTERCEPT_PORT:-3129}"
LOCAL_DOMAIN="${LOCAL_DOMAIN:-liceo.local}"
APACHE_PORT="${APACHE_PORT:-80}"
INTERNAL_SITE_NAME="${INTERNAL_SITE_NAME:-intranet}"
INTERNAL_FILE_SHARE_NAME="${INTERNAL_FILE_SHARE_NAME:-SoporteTI}"
FILE_SHARE_PATH="${FILE_SHARE_PATH:-/srv/soporte-ti}"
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
  whiptail --title "$title" --menu "$prompt" 20 80 10 "${options[@]}" 3>&1 1>&2 2>&3
}

# ============================================================
# ACERCA DE / ABOUT
# ============================================================

show_about() {
  cat > "${TMP_DIR}/about.txt" <<'EOF'
=========================================================
NETLAN - Gateway Escolar
Versión 3.0
=========================================================

Proyecto orientado a infraestructura escolar y soporte TI.

Acerca del autor funcional de esta implementación:
---------------------------------------------------------
Profe Pedro Rojas
Docente de Informática, Telecomunicaciones y Redes.
Enfoque:
- Redes de computadoras
- Servicios LAN
- Infraestructura educativa
- Automatización de servidores
- Soporte TI en entorno escolar

Visión:
Construir una solución práctica para liceos y laboratorios,
capaz de entregar:
- salida a Internet controlada
- proxy y caché
- DHCP y DNS local
- web interna
- servidor de archivos
- administración guiada

Este panel está pensado para facilitar la gestión técnica
de una red educativa, con enfoque didáctico y operativo.

Frase de combate:
"Si la red del liceo sobrevive a recreo + YouTube + Windows Update,
entonces la configuración está buena."
EOF

  textbox_file "${TMP_DIR}/about.txt"
}

# ============================================================
# INSTALACIÓN DE PAQUETES
# ============================================================

install_packages() {
  apt update
  apt install -y \
    whiptail dnsmasq squid nftables net-tools iproute2 curl wget \
    lsof procps ca-certificates python3 apache2 samba
}

# ============================================================
# CONFIGURACIÓN DE RED
# ============================================================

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

# ============================================================
# DNSMASQ (DHCP + DNS CACHE + REGISTROS LOCALES)
# ============================================================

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

# Registros internos
address=/gateway.${LOCAL_DOMAIN}/${LAN_IP}
address=/proxy.${LOCAL_DOMAIN}/${LAN_IP}
address=/intranet.${LOCAL_DOMAIN}/${LAN_IP}
address=/archivos.${LOCAL_DOMAIN}/${LAN_IP}
address=/soporte.${LOCAL_DOMAIN}/${LAN_IP}
EOF

  systemctl enable dnsmasq
  systemctl restart dnsmasq
}

# ============================================================
# SQUID
# ============================================================

configure_squid() {
  backup_file "/etc/squid/squid.conf"

  cat > /etc/squid/squid.conf <<EOF
visible_hostname proxy.${LOCAL_DOMAIN}

http_port ${PROXY_EXPLICIT_PORT}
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
refresh_pattern -i (/cgi-bin/|\?) 0   0% 0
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

# ============================================================
# APACHE - WEB INTERNA
# ============================================================

configure_apache() {
  backup_file "/etc/apache2/ports.conf"

  mkdir -p /var/www/${INTERNAL_SITE_NAME}

  cat > /var/www/${INTERNAL_SITE_NAME}/index.html <<EOF
<!DOCTYPE html>
<html lang="es">
<head>
  <meta charset="UTF-8">
  <title>Intranet ${LOCAL_DOMAIN}</title>
  <style>
    body { font-family: Arial, sans-serif; margin: 40px; background:#f5f7fb; color:#222; }
    .box { background:#fff; padding:30px; border-radius:12px; box-shadow:0 4px 18px rgba(0,0,0,.08); max-width:900px; }
    h1 { color:#1a4d8f; }
    code { background:#eee; padding:2px 6px; border-radius:6px; }
    ul { line-height: 1.8; }
  </style>
</head>
<body>
  <div class="box">
    <h1>Bienvenido a la Intranet del Liceo</h1>
    <p>Servidor interno levantado con NETLAN.</p>
    <p><strong>Administrador funcional:</strong> Profe Pedro Rojas</p>

    <h2>Servicios internos disponibles</h2>
    <ul>
      <li>Gateway: <code>http://gateway.${LOCAL_DOMAIN}</code></li>
      <li>Proxy: <code>http://proxy.${LOCAL_DOMAIN}:${PROXY_EXPLICIT_PORT}</code></li>
      <li>Intranet: <code>http://intranet.${LOCAL_DOMAIN}</code></li>
      <li>Archivos: <code>\\\\archivos.${LOCAL_DOMAIN}\\${INTERNAL_FILE_SHARE_NAME}</code></li>
    </ul>

    <h2>Soporte TI</h2>
    <p>Este servidor puede usarse para publicar documentación, formularios, inventario, guías técnicas, instaladores y recursos internos.</p>

    <h2>Estado base</h2>
    <ul>
      <li>DNS local activo</li>
      <li>DHCP activo</li>
      <li>Proxy HTTP activo</li>
      <li>Servidor web interno activo</li>
      <li>Servidor de archivos activo</li>
    </ul>
  </div>
</body>
</html>
EOF

  cat > /etc/apache2/sites-available/${INTERNAL_SITE_NAME}.conf <<EOF
<VirtualHost *:${APACHE_PORT}>
    ServerName intranet.${LOCAL_DOMAIN}
    ServerAlias soporte.${LOCAL_DOMAIN}
    DocumentRoot /var/www/${INTERNAL_SITE_NAME}

    <Directory /var/www/${INTERNAL_SITE_NAME}>
        AllowOverride All
        Require all granted
    </Directory>

    ErrorLog \${APACHE_LOG_DIR}/${INTERNAL_SITE_NAME}_error.log
    CustomLog \${APACHE_LOG_DIR}/${INTERNAL_SITE_NAME}_access.log combined
</VirtualHost>
EOF

  a2dissite 000-default.conf >/dev/null 2>&1 || true
  a2ensite ${INTERNAL_SITE_NAME}.conf >/dev/null
  a2enmod rewrite >/dev/null || true

  systemctl enable apache2
  systemctl restart apache2
}

# ============================================================
# SAMBA - ARCHIVOS INTERNOS
# ============================================================

configure_samba() {
  backup_file "/etc/samba/smb.conf"

  mkdir -p "${FILE_SHARE_PATH}"
  chmod 2775 "${FILE_SHARE_PATH}"

  cat > "${FILE_SHARE_PATH}/LEEME.txt" <<EOF
Recurso compartido interno del liceo.
Administrador funcional: Profe Pedro Rojas

Uso sugerido:
- Instaladores
- Drivers
- Documentación TI
- Respaldos técnicos
- Material de soporte interno
EOF

  cat > /etc/samba/smb.conf <<EOF
[global]
   workgroup = WORKGROUP
   server string = NETLAN File Server
   netbios name = NETLAN
   security = user
   map to guest = Bad User
   dns proxy = no

[${INTERNAL_FILE_SHARE_NAME}]
   path = ${FILE_SHARE_PATH}
   browseable = yes
   read only = no
   guest ok = yes
   force user = nobody
   force group = nogroup
   create mask = 0664
   directory mask = 2775
EOF

  systemctl enable smbd
  systemctl restart smbd
}

# ============================================================
# NFTABLES
# ============================================================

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

    # DNS + DHCP
    iifname "${LAN_IF}" udp dport 53 accept
    iifname "${LAN_IF}" tcp dport 53 accept
    iifname "${LAN_IF}" udp dport 67 accept
    iifname "${LAN_IF}" udp dport 68 accept

    # Proxy
    iifname "${LAN_IF}" tcp dport ${PROXY_EXPLICIT_PORT} accept
    iifname "${LAN_IF}" tcp dport ${PROXY_INTERCEPT_PORT} accept

    # Web interna
    iifname "${LAN_IF}" tcp dport ${APACHE_PORT} accept

    # Samba
    iifname "${LAN_IF}" tcp dport 139 accept
    iifname "${LAN_IF}" tcp dport 445 accept
    iifname "${LAN_IF}" udp dport 137 accept
    iifname "${LAN_IF}" udp dport 138 accept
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
    iifname "${LAN_IF}" tcp dport 80 redirect to :${PROXY_INTERCEPT_PORT}
  }

  chain postrouting {
    type nat hook postrouting priority 100;
    oifname "${WAN_IF}" masquerade
  }
}
EOF

  systemctl enable nftables
  systemctl restart nftables
}

# ============================================================
# RESUMEN
# ============================================================

write_summary() {
  cat > /root/RESUMEN-NETLAN.txt <<EOF
=========================================
RESUMEN NETLAN
=========================================
Versión: ${APP_VERSION}
Administrador funcional: Profe Pedro Rojas

WAN: ${WAN_IF}
LAN: ${LAN_IF}
IP LAN servidor: ${LAN_IP}/${LAN_CIDR}
Red LAN: ${LAN_NETWORK}/${LAN_CIDR}

DHCP: ${DHCP_START} - ${DHCP_END}
DNS local: ${LAN_IP}
DNS upstream: ${UPSTREAM_DNS1}, ${UPSTREAM_DNS2}
Dominio local: ${LOCAL_DOMAIN}

Proxy explícito: http://${LAN_IP}:${PROXY_EXPLICIT_PORT}
Proxy transparente HTTP: habilitado

Web interna:
- http://intranet.${LOCAL_DOMAIN}
- http://soporte.${LOCAL_DOMAIN}

Servidor de archivos:
- \\\\archivos.${LOCAL_DOMAIN}\\${INTERNAL_FILE_SHARE_NAME}
- Ruta local: ${FILE_SHARE_PATH}

Backups: ${BACKUP_DIR_BASE}
EOF
}

# ============================================================
# ASISTENTE INICIAL
# ============================================================

initial_wizard() {
  WAN_IF="$(menu_interfaces "Interfaz WAN" "Selecciona la interfaz que sale a Internet")"
  LAN_IF="$(menu_interfaces "Interfaz LAN" "Selecciona la interfaz que va hacia la red interna")"

  [[ "$WAN_IF" != "$LAN_IF" ]] || die "WAN y LAN no pueden ser la misma interfaz."

  LAN_IP="$(inputbox "IP LAN" "IP LAN del gateway" "${LAN_IP:-192.168.10.1}")"
  LAN_CIDR="$(inputbox "CIDR" "Prefijo CIDR LAN" "${LAN_CIDR:-24}")"
  DHCP_START="$(inputbox "DHCP inicio" "Primera IP del rango DHCP" "${DHCP_START:-192.168.10.100}")"
  DHCP_END="$(inputbox "DHCP fin" "Última IP del rango DHCP" "${DHCP_END:-192.168.10.220}")"
  UPSTREAM_DNS1="$(inputbox "DNS 1" "DNS upstream principal" "${UPSTREAM_DNS1:-1.1.1.1}")"
  UPSTREAM_DNS2="$(inputbox "DNS 2" "DNS upstream secundario" "${UPSTREAM_DNS2:-8.8.8.8}")"
  SQUID_CACHE_MB="$(inputbox "Caché Squid" "Tamaño caché Squid MB" "${SQUID_CACHE_MB:-4096}")"
  DNS_CACHE_SIZE="$(inputbox "Caché DNS" "cache-size dnsmasq" "${DNS_CACHE_SIZE:-10000}")"
  PROXY_EXPLICIT_PORT="$(inputbox "Puerto proxy explícito" "Puerto proxy manual" "${PROXY_EXPLICIT_PORT:-3128}")"
  PROXY_INTERCEPT_PORT="$(inputbox "Puerto proxy intercept" "Puerto proxy transparente" "${PROXY_INTERCEPT_PORT:-3129}")"
  LOCAL_DOMAIN="$(inputbox "Dominio local" "Dominio interno" "${LOCAL_DOMAIN:-liceo.local}")"
  APACHE_PORT="$(inputbox "Puerto web interno" "Puerto Apache" "${APACHE_PORT:-80}")"
  INTERNAL_SITE_NAME="$(inputbox "Nombre sitio interno" "Nombre del sitio Apache" "${INTERNAL_SITE_NAME:-intranet}")"
  INTERNAL_FILE_SHARE_NAME="$(inputbox "Nombre recurso compartido" "Nombre share Samba" "${INTERNAL_FILE_SHARE_NAME:-SoporteTI}")"
  FILE_SHARE_PATH="$(inputbox "Ruta del recurso compartido" "Carpeta local para Samba" "${FILE_SHARE_PATH:-/srv/soporte-ti}")"

  readarray -t NETINFO < <(calc_network)
  LAN_NETWORK="${NETINFO[0]}"

  local summary
  summary="Resumen de configuración:

WAN: $WAN_IF
LAN: $LAN_IF
LAN IP: $LAN_IP/$LAN_CIDR
Red: $LAN_NETWORK
DHCP: $DHCP_START - $DHCP_END
DNS upstream: $UPSTREAM_DNS1, $UPSTREAM_DNS2
Dominio: $LOCAL_DOMAIN
Web interna: intranet.$LOCAL_DOMAIN
Servidor archivos: archivos.$LOCAL_DOMAIN
Share: $INTERNAL_FILE_SHARE_NAME

¿Aplicar configuración?"

  yesno "$summary" || return 1

  install_packages
  configure_netplan
  enable_ip_forward
  configure_dnsmasq
  configure_squid
  configure_apache
  configure_samba
  configure_nftables
  save_state
  write_summary

  msgbox "Configuración inicial completada.\n\nResumen: /root/RESUMEN-NETLAN.txt"
}

# ============================================================
# RECONFIGURACIONES
# ============================================================

reconfigure_network_wizard() {
  load_state
  WAN_IF="$(menu_interfaces "Interfaz WAN" "Selecciona la interfaz WAN")"
  LAN_IF="$(menu_interfaces "Interfaz LAN" "Selecciona la interfaz LAN")"
  [[ "$WAN_IF" != "$LAN_IF" ]] || die "WAN y LAN no pueden ser la misma interfaz."

  LAN_IP="$(inputbox "IP LAN" "Nueva IP LAN" "${LAN_IP:-192.168.10.1}")"
  LAN_CIDR="$(inputbox "CIDR" "Nuevo CIDR" "${LAN_CIDR:-24}")"

  readarray -t NETINFO < <(calc_network)
  LAN_NETWORK="${NETINFO[0]}"

  save_state
  configure_netplan
  configure_dnsmasq
  configure_squid
  configure_apache
  configure_nftables
  write_summary
  msgbox "Red reconfigurada correctamente."
}

reconfigure_dhcp_dns_wizard() {
  load_state
  DHCP_START="$(inputbox "DHCP inicio" "Primera IP DHCP" "${DHCP_START:-192.168.10.100}")"
  DHCP_END="$(inputbox "DHCP fin" "Última IP DHCP" "${DHCP_END:-192.168.10.220}")"
  UPSTREAM_DNS1="$(inputbox "DNS 1" "DNS principal" "${UPSTREAM_DNS1:-1.1.1.1}")"
  UPSTREAM_DNS2="$(inputbox "DNS 2" "DNS secundario" "${UPSTREAM_DNS2:-8.8.8.8}")"
  DNS_CACHE_SIZE="$(inputbox "Caché DNS" "Nuevo cache-size" "${DNS_CACHE_SIZE:-10000}")"
  LOCAL_DOMAIN="$(inputbox "Dominio local" "Dominio interno" "${LOCAL_DOMAIN:-liceo.local}")"

  save_state
  configure_dnsmasq
  configure_apache
  write_summary
  msgbox "DHCP y DNS reconfigurados."
}

reconfigure_proxy_wizard() {
  load_state
  SQUID_CACHE_MB="$(inputbox "Caché Squid" "Tamaño caché MB" "${SQUID_CACHE_MB:-4096}")"
  PROXY_EXPLICIT_PORT="$(inputbox "Proxy explícito" "Puerto proxy explícito" "${PROXY_EXPLICIT_PORT:-3128}")"
  PROXY_INTERCEPT_PORT="$(inputbox "Proxy intercept" "Puerto proxy transparente" "${PROXY_INTERCEPT_PORT:-3129}")"

  save_state
  configure_squid
  configure_nftables
  write_summary
  msgbox "Proxy reconfigurado."
}

reconfigure_internal_services_wizard() {
  load_state
  APACHE_PORT="$(inputbox "Puerto web" "Puerto Apache interno" "${APACHE_PORT:-80}")"
  INTERNAL_SITE_NAME="$(inputbox "Nombre sitio" "Nombre del sitio interno" "${INTERNAL_SITE_NAME:-intranet}")"
  INTERNAL_FILE_SHARE_NAME="$(inputbox "Nombre share" "Nombre del recurso Samba" "${INTERNAL_FILE_SHARE_NAME:-SoporteTI}")"
  FILE_SHARE_PATH="$(inputbox "Ruta share" "Ruta local de Samba" "${FILE_SHARE_PATH:-/srv/soporte-ti}")"

  save_state
  configure_apache
  configure_samba
  configure_nftables
  write_summary
  msgbox "Servicios internos reconfigurados."
}

# ============================================================
# ESTADO / LOGS / PRUEBAS
# ============================================================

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
    systemctl --no-pager --full status dnsmasq squid apache2 smbd nftables 2>/dev/null || true
    echo
    echo "===== SOCKETS CLAVE ====="
    ss -lntup | egrep '(:53|:67|:68|:3128|:3129|:80|:139|:445|:22)' || true
    echo
    echo "===== REGLAS NFT ====="
    nft list ruleset || true
    echo
    echo "===== DISCO ====="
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
  opt=$(whiptail --title "$APP_NAME" --menu "Ver logs" 22 80 10 \
    "1" "Squid access.log" \
    "2" "Squid cache.log" \
    "3" "Apache access.log" \
    "4" "Apache error.log" \
    "5" "journalctl dnsmasq" \
    "6" "journalctl squid" \
    "7" "journalctl apache2" \
    "8" "journalctl smbd" \
    "9" "volver" 3>&1 1>&2 2>&3) || return 0

  case "$opt" in
    1) textbox_file "/var/log/squid/access.log" ;;
    2) textbox_file "/var/log/squid/cache.log" ;;
    3) textbox_file "/var/log/apache2/${INTERNAL_SITE_NAME}_access.log" ;;
    4) textbox_file "/var/log/apache2/${INTERNAL_SITE_NAME}_error.log" ;;
    5) run_or_msg "journalctl -u dnsmasq -n 200 --no-pager" ;;
    6) run_or_msg "journalctl -u squid -n 200 --no-pager" ;;
    7) run_or_msg "journalctl -u apache2 -n 200 --no-pager" ;;
    8) run_or_msg "journalctl -u smbd -n 200 --no-pager" ;;
    9) return 0 ;;
  esac
}

show_leases() {
  if [[ -f /var/lib/misc/dnsmasq.leases ]]; then
    textbox_file "/var/lib/misc/dnsmasq.leases"
  else
    msgbox "No existe aún el archivo de leases de dnsmasq."
  fi
}

quick_tests_menu() {
  load_state
  local outfile="${TMP_DIR}/tests.txt"
  {
    echo "===== PRUEBAS RÁPIDAS ====="
    echo
    echo "1) Gateway"
    ping -c 2 "${LAN_IP:-127.0.0.1}" || true
    echo
    echo "2) DNS interno"
    getent hosts "intranet.${LOCAL_DOMAIN:-liceo.local}" || true
    getent hosts "archivos.${LOCAL_DOMAIN:-liceo.local}" || true
    echo
    echo "3) Apache"
    curl -I "http://127.0.0.1:${APACHE_PORT:-80}" || true
    echo
    echo "4) Samba"
    systemctl status smbd --no-pager || true
    echo
    echo "5) Puertos"
    ss -lntup | egrep '(:53|:67|:68|:3128|:3129|:80|:139|:445)' || true
  } > "$outfile" 2>&1

  textbox_file "$outfile"
}

# ============================================================
# REINICIO DE SERVICIOS
# ============================================================

restart_services_menu() {
  local opt
  opt=$(whiptail --title "$APP_NAME" --menu "Reiniciar servicios" 22 80 10 \
    "1" "dnsmasq" \
    "2" "squid" \
    "3" "apache2" \
    "4" "smbd" \
    "5" "nftables" \
    "6" "todos" \
    "7" "volver" 3>&1 1>&2 2>&3) || return 0

  case "$opt" in
    1) systemctl restart dnsmasq ;;
    2) systemctl restart squid ;;
    3) systemctl restart apache2 ;;
    4) systemctl restart smbd ;;
    5) systemctl restart nftables ;;
    6)
      systemctl restart dnsmasq
      systemctl restart squid
      systemctl restart apache2
      systemctl restart smbd
      systemctl restart nftables
      ;;
    7) return 0 ;;
  esac

  msgbox "Servicio(s) reiniciado(s) correctamente."
}

# ============================================================
# EDICIÓN MANUAL
# ============================================================

edit_raw_configs_menu() {
  local opt
  opt=$(whiptail --title "$APP_NAME" --menu "Editar archivos manualmente" 22 85 10 \
    "1" "Netplan" \
    "2" "dnsmasq.conf" \
    "3" "squid.conf" \
    "4" "Apache site" \
    "5" "smb.conf" \
    "6" "nftables.conf" \
    "7" "volver" 3>&1 1>&2 2>&3) || return 0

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
      backup_file "/etc/apache2/sites-available/${INTERNAL_SITE_NAME}.conf"
      ${EDITOR:-nano} "/etc/apache2/sites-available/${INTERNAL_SITE_NAME}.conf"
      apache2ctl configtest
      systemctl restart apache2
      ;;
    5)
      backup_file "/etc/samba/smb.conf"
      ${EDITOR:-nano} /etc/samba/smb.conf
      testparm -s
      systemctl restart smbd
      ;;
    6)
      backup_file "/etc/nftables.conf"
      ${EDITOR:-nano} /etc/nftables.conf
      nft -f /etc/nftables.conf
      systemctl restart nftables
      ;;
    7) return 0 ;;
  esac

  msgbox "Cambios aplicados."
}

# ============================================================
# RESTAURAR BACKUP
# ============================================================

restore_backup_menu() {
  mkdir -p "$BACKUP_DIR_BASE"
  local listfile="${TMP_DIR}/backups.txt"
  find "$BACKUP_DIR_BASE" -mindepth 1 -maxdepth 1 -type d | sort -r > "$listfile" || true

  if [[ ! -s "$listfile" ]]; then
    msgbox "No hay backups disponibles."
    return 0
  fi

  local selected
  selected="$(whiptail --title "Backups" --menu "Selecciona backup" 22 90 10 $(awk '{print $0 " \"\""}' "$listfile") 3>&1 1>&2 2>&3)" || return 0

  yesno "Se restaurarán archivos desde:\n$selected\n\n¿Continuar?" || return 0

  for f in "$selected"/*; do
    [[ -f "$f" ]] || continue
    local base
    base="$(basename "$f")"
    case "$base" in
      dnsmasq.conf) cp -a "$f" /etc/dnsmasq.conf ;;
      squid.conf) cp -a "$f" /etc/squid/squid.conf ;;
      smb.conf) cp -a "$f" /etc/samba/smb.conf ;;
      nftables.conf) cp -a "$f" /etc/nftables.conf ;;
      *.yaml) detect_netplan_file; cp -a "$f" "$NETPLAN_FILE" ;;
      *.conf) 
        if [[ "$base" == "${INTERNAL_SITE_NAME}.conf" ]]; then
          cp -a "$f" "/etc/apache2/sites-available/${INTERNAL_SITE_NAME}.conf"
        fi
        ;;
    esac
  done

  netplan generate || true
  netplan apply || true
  systemctl restart dnsmasq || true
  systemctl restart squid || true
  systemctl restart apache2 || true
  systemctl restart smbd || true
  systemctl restart nftables || true

  msgbox "Backup restaurado."
}

# ============================================================
# PRIMERA EJECUCIÓN
# ============================================================

first_run_menu() {
  if [[ ! -f "$STATE_FILE" ]]; then
    if yesno "No existe configuración previa.\n\n¿Deseas ejecutar el asistente inicial ahora?"; then
      initial_wizard || true
    fi
  fi
}

# ============================================================
# MENÚ PRINCIPAL
# ============================================================

main_menu() {
  while true; do
    local option
    option=$(whiptail --title "$APP_NAME v${APP_VERSION}" --menu "Panel principal" 28 95 16 \
      "1"  "Instalación / configuración inicial guiada" \
      "2"  "Ver estado general" \
      "3"  "Ver interfaces y rutas" \
      "4"  "Ver clientes DHCP (leases)" \
      "5"  "Ver logs" \
      "6"  "Reiniciar servicios" \
      "7"  "Reconfigurar red (WAN/LAN/IP/CIDR)" \
      "8"  "Reconfigurar DHCP/DNS" \
      "9"  "Reconfigurar proxy" \
      "10" "Reconfigurar servicios internos (web/archivos)" \
      "11" "Editar archivos manualmente" \
      "12" "Pruebas rápidas" \
      "13" "Restaurar backup" \
      "14" "Ver resumen actual" \
      "15" "About / Acerca de Profe Pedro Rojas" \
      "16" "Salir" 3>&1 1>&2 2>&3) || break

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
      10) reconfigure_internal_services_wizard ;;
      11) edit_raw_configs_menu ;;
      12) quick_tests_menu ;;
      13) restore_backup_menu ;;
      14)
        write_summary
        textbox_file "/root/RESUMEN-NETLAN.txt"
        ;;
      15) show_about ;;
      16) break ;;
    esac
  done
}

# ============================================================
# INICIO
# ============================================================

need_root
need_cmd bash
need_cmd ip
need_cmd awk
need_cmd sed
need_cmd grep
need_cmd systemctl

if ! command -v whiptail >/dev/null 2>&1; then
  apt update && apt install -y whiptail
fi

if ! command -v python3 >/dev/null 2>&1; then
  apt update && apt install -y python3
fi

load_state
first_run_menu
main_menu
