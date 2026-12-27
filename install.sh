#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
export LC_ALL=C
[[ ${EUID} -eq 0 ]] || { echo 'Run as root: sudo bash install.sh' >&2; exit 1; }
[[ -t 0 ]] || { echo 'Interactive terminal required (three client names)' >&2; exit 1; }
source /etc/os-release
[[ "${ID:-}" == ubuntu ]] || { echo 'Ubuntu only' >&2; exit 1; }
[[ "${VERSION_ID:-}" == 22.04 || "${VERSION_ID:-}" == 24.04 || "${VERSION_ID:-}" == 26.04 ]] || { echo "Ubuntu ${VERSION_ID:-?} not tested; aborting" >&2; exit 1; }
if [[ -f /etc/x-ui/x-ui.db ]]; then
  echo 'Existing x-ui database detected. Do not run installer on an existing panel.' >&2
  exit 1
fi
printf '\n=== 3x-ui anti-DPI provisioning (Ubuntu fresh VPS) ===\n'
read -rp 'Имя клиента #01 [user01]: ' N1; N1=${N1:-user01}
read -rp 'Имя клиента #02 [user02]: ' N2; N2=${N2:-user02}
read -rp 'Имя клиента #03 [user03]: ' N3; N3=${N3:-user03}
for name in "$N1" "$N2" "$N3"; do
  [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || { echo 'Используйте латиницу и цифры, без пробелов.'; exit 1; }
done
[[ "$N1" != "$N2" && "$N1" != "$N3" && "$N2" != "$N3" ]] || { echo 'Имена должны различаться.'; exit 1; }
while :; do
  read -rp 'IPv4 или домен VPS (Enter = определить IPv4): ' SERVER
  [[ -z "$SERVER" || "$SERVER" =~ ^[A-Za-z0-9.-]+$ ]] && break
  echo 'Invalid address. Try again.'
done
read -rp 'Целевой сайт REALITY с TLS 1.3 [www.microsoft.com]: ' TARGET
TARGET=${TARGET:-www.microsoft.com}
[[ "$TARGET" =~ ^[A-Za-z0-9.-]+$ ]] || exit 1
while :; do
  read -rp "Ваш домен для сертификата Let's Encrypt (Enter = пропустить TLS): " DOMAIN
  DOMAIN=${DOMAIN%.}
  DOMAIN=${DOMAIN,,}
  [[ -z "$DOMAIN" ]] && break
  if [[ ${#DOMAIN} -le 253 && "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then break; fi
  echo 'Enter a domain only, without https://, path or port.'
done
TLS_CERT=''; TLS_KEY=''; ACME_EMAIL=''
if [[ -n "$DOMAIN" ]]; then
  read -rp "Email для Let's Encrypt (необязательно): " ACME_EMAIL
  printf 'Для %s нужен открытый TCP 80. При подтверждении вы принимаете условия Let’s Encrypt (https://letsencrypt.org/repository/).\n' "$DOMAIN"
fi
while true; do
  read -rp 'Обновить пакеты Ubuntu, включая SSH, и установить 3x-ui? [y/yes/да или N] ' CONFIRM || { echo 'Ввод прерван.'; exit 1; }
  case "$CONFIRM" in
    [yY]|[yY][eE][sS]|д|Д|да|Да|ДА|дА) break ;;
    ''|[nN]|[nN][oO]|н|Н|нет|Нет|НЕТ) echo 'Установка отменена.'; exit 0 ;;
    *) echo 'Введите y, yes или да для установки. Для отмены нажмите Enter.' ;;
  esac
done

HERE=$(mktemp -d)
trap 'rm -rf -- "$HERE"' EXIT
curl -fsSL --retry 3 'https://raw.githubusercontent.com/henk911/3x-ui-installer/36a68fc300f6c107fe471edaa80970f9ade40e71/configure.py' -o "$HERE/configure.py"
echo "d8c9cea1abdbe033e95cb9a27a68745c74ba14b6fc2d09ad1ddbde8e4209eaca  $HERE/configure.py" | sha256sum -c -
export DEBIAN_FRONTEND=noninteractive
run_apt() {
  local log="$HERE/apt.log" deadline=$((SECONDS + 600)) status
  while true; do
    if apt-get "$@" 2>&1 | tee "$log"; then
      return 0
    else
      status=$?
    fi
    if ! grep -Eq '^E: (Could not get lock |Unable to acquire the dpkg frontend lock|Unable to lock directory )' "$log"; then
      return "$status"
    fi
    if (( SECONDS >= deadline )); then
      echo 'APT занят более 10 минут. Проверьте процессы apt и dpkg. Файлы блокировки не удаляйте.' >&2
      return "$status"
    fi
    echo 'APT занят другим процессом. Повтор через 10 секунд…' >&2
    sleep 10
  done
}
run_apt update
run_apt -y upgrade
run_apt -y full-upgrade
run_apt install -y --no-install-recommends curl ca-certificates python3 openssl iproute2 iptables ufw unattended-upgrades
# Detect public IPv4 when needed; never guess a private/local address.
PUBLIC_IP=''
if [[ -z "$SERVER" || -n "$DOMAIN" ]]; then
  PUBLIC_IP=$(curl -4fsS --max-time 12 --retry 1 https://api.ipify.org || true)
  if ! python3 -c 'import ipaddress,sys; assert ipaddress.IPv4Address(sys.argv[1]).is_global' "$PUBLIC_IP" 2>/dev/null; then
    PUBLIC_IP=''
    echo 'Could not detect a public IPv4 automatically.'
    read -rp 'Enter the public IPv4 of this VPS: ' PUBLIC_IP
    python3 -c 'import ipaddress,sys; assert ipaddress.IPv4Address(sys.argv[1]).is_global' "$PUBLIC_IP" || { echo 'Invalid public IPv4' >&2; exit 1; }
  fi
  SERVER=${SERVER:-$PUBLIC_IP}
  echo "Public IPv4: $PUBLIC_IP"
fi
# Check the selected REALITY cover domain via TLS 1.3 before provisioning.
if ! timeout 15 openssl s_client -brief -tls1_3 -connect "${TARGET}:443" -servername "$TARGET" </dev/null 2>&1 | grep -E 'Protocol version: +TLSv1[.]3' >/dev/null; then
  echo "REALITY target ${TARGET} does not pass a TLS 1.3 connection check from this VPS. Choose another domain." >&2
  exit 1
fi

# A rollback-friendly local copy before modifying any existing state.
install -d -m 700 /root/3xui-bootstrap
cp -a "$HERE/configure.py" /root/3xui-bootstrap/configure.py
if ss -ltnH 'sport = :443' | grep -q .; then echo 'TCP 443 busy; aborting' >&2; exit 1; fi

# Issue or reuse a trusted certificate before installing the panel.
# HTTP-01 standalone uses TCP 80, left reachable for future renewals.
if [[ -n "$DOMAIN" ]]; then
  run_apt install -y --no-install-recommends certbot dnsutils
  echo "Checking DNS for $DOMAIN ..."
  if ! python3 - "$DOMAIN" "$PUBLIC_IP" <<'PYDNS'
import ipaddress, json, subprocess, sys
domain, public = sys.argv[1:]
def lookup(kind):
    p = subprocess.run(['dig', '+short', '+time=5', '+tries=2', domain, kind], capture_output=True, text=True, timeout=20)
    if p.returncode != 0:
        raise SystemExit('DNS lookup failed: ' + kind)
    out = set()
    for line in p.stdout.splitlines():
        try: out.add(ipaddress.ip_address(line.strip()))
        except ValueError: pass
    return out
a = lookup('A')
aaaa = lookup('AAAA')
print('A:', ', '.join(map(str, sorted(a))) or '(none)')
print('AAAA:', ', '.join(map(str, sorted(aaaa))) or '(none)')
if a != {ipaddress.IPv4Address(public)}:
    raise SystemExit('DNS A must point directly to the detected VPS IPv4. Disable DNS proxying and correct stale records.')
interfaces = json.loads(subprocess.check_output(['ip','-j','-6','addr','show','scope','global'], text=True))
local6 = {ipaddress.IPv6Address(info['local']) for iface in interfaces for info in iface.get('addr_info', []) if info.get('family') == 'inet6'}
if aaaa - local6:
    raise SystemExit('DNS AAAA does not belong to this VPS. Correct it or remove it.')
PYDNS
  then
    echo 'Fix DNS, wait for propagation, then rerun the installer. No panel installed yet.' >&2
    exit 1
  fi
  if ss -ltnH 'sport = :80' | grep -q .; then
    echo 'TCP 80 is already in use. Free it for Certbot; no service will be stopped automatically.' >&2
    exit 1
  fi
  if ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 80/tcp
  fi
  echo 'If your provider has a cloud firewall, allow inbound TCP 80 now. It must remain available for renewal.'
  ACME_ARGS=(--non-interactive --agree-tos)
  if [[ -n "$ACME_EMAIL" ]]; then
    ACME_ARGS+=(--email "$ACME_EMAIL")
  else
    ACME_ARGS+=(--register-unsafely-without-email)
  fi
  if ! certbot certonly --standalone --preferred-challenges http --keep-until-expiring --cert-name "$DOMAIN" -d "$DOMAIN" "${ACME_ARGS[@]}"; then
    echo 'Certificate issuance failed. Check DNS, public TCP 80 and /var/log/letsencrypt/letsencrypt.log. No panel installed yet.' >&2
    exit 1
  fi
  TLS_CERT="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
  TLS_KEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
  [[ -s "$TLS_CERT" && -s "$TLS_KEY" ]] || { echo 'Certificate or key not found' >&2; exit 1; }
  openssl x509 -in "$TLS_CERT" -noout -checkend 0 >/dev/null
  openssl x509 -in "$TLS_CERT" -noout -checkhost "$DOMAIN" | grep -q 'does match certificate'
  CERT_PUB=$(openssl x509 -in "$TLS_CERT" -pubkey -noout)
  KEY_PUB=$(openssl pkey -in "$TLS_KEY" -pubout)
  [[ "$CERT_PUB" == "$KEY_PUB" ]] || { echo 'Certificate and private key do not match' >&2; exit 1; }
  echo "Certificate ready: $TLS_CERT"
fi

# Fix a concrete stable version; verified install.sh checks release checksum.
VERSION=v3.13.0
curl -fLSs --retry 3 'https://raw.githubusercontent.com/MHSanaei/3x-ui/v3.13.0/install.sh' -o /root/3xui-bootstrap/upstream-install.sh
# Choose strong random local panel credentials, never publish management port.
ADMIN_USER="admin$(openssl rand -hex 5)"
ADMIN_PASS="$(openssl rand -hex 24)"
PANEL_PORT=38491
if ss -ltnH "sport = :$PANEL_PORT" | grep -q .; then echo 'Panel TCP port busy' >&2; exit 1; fi
BASEPATH="panel-$(openssl rand -hex 10)"
# Block management port from public interfaces *before* upstream starts (it initially binds publicly).
iptables -I INPUT 1 -p tcp --dport "$PANEL_PORT" ! -s 127.0.0.1 -j REJECT
if command -v ip6tables >/dev/null 2>&1; then
  ip6tables -I INPUT 1 -p tcp --dport "$PANEL_PORT" ! -s ::1 -j REJECT || true
fi
export XUI_NONINTERACTIVE=1 XUI_DB_TYPE=sqlite XUI_SSL_MODE=none
export XUI_USERNAME="$ADMIN_USER" XUI_PASSWORD="$ADMIN_PASS" XUI_PANEL_PORT="$PANEL_PORT" XUI_WEB_BASE_PATH="$BASEPATH"
bash /root/3xui-bootstrap/upstream-install.sh "$VERSION" | tee /root/3xui-bootstrap/install.log

# WARNING: upstream noninteractive skip-SSL explicitly listens publicly; rectify BEFORE saving anything.
systemctl stop x-ui
/usr/local/x-ui/x-ui setting -listenIP 127.0.0.1
systemctl start x-ui
for i in {1..30}; do
  if curl -fsS --max-time 2 "http://127.0.0.1:$PANEL_PORT/$BASEPATH/" -o /dev/null; then break; fi
  sleep 2
done

python3 "$HERE/configure.py" \
  --port "$PANEL_PORT" --web-path "$BASEPATH" --user "$ADMIN_USER" \
  --names "$N1" "$N2" "$N3" --server-address "$SERVER" --target "$TARGET" \
  --domain "$DOMAIN" --cert "$TLS_CERT" --key "$TLS_KEY"
# Respect existing UFW state; never enable a new firewall or change SSH rules.
if ufw status 2>/dev/null | grep -q '^Status: active'; then
  # Open only ports actually provisioned; external provider firewalls still require changes.
  python3 - <<'PYPORTS' | while read -r tcpport; do ufw allow "${tcpport}/tcp"; done
import json
with open('/root/3xui-setup-results.json') as f: data=json.load(f)
for entry in data['inbounds']:
    print(entry['port'])
PYPORTS
fi
# Ensure all expected TCP listeners are present; does not prove access from Russia.
for attempt in {1..20}; do
  missing=0
  while read -r tcpport; do
    if ! ss -ltnH "sport = :$tcpport" | grep -q .; then missing=1; fi
  done < <(python3 -c 'import json; d=json.load(open("/root/3xui-setup-results.json")); [print(x["port"]) for x in d["inbounds"]]')
  (( missing == 0 )) && break
  sleep 2
done
if (( missing != 0 )); then
  echo 'A configured inbound is not listening. Inspect: journalctl -u x-ui -n 100 --no-pager' >&2
  exit 1
fi

# Certbot renews certificates automatically; restart x-ui only after this certificate renews.
if [[ -n "$DOMAIN" ]]; then
  install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
  HOOK=/etc/letsencrypt/renewal-hooks/deploy/50-3xui-reload
  cat > "$HOOK" <<EOFHOOK
#!/bin/sh
set -eu
[ "\${RENEWED_LINEAGE:-}" = "/etc/letsencrypt/live/$DOMAIN" ] || exit 0
if systemctl is-active --quiet x-ui; then
  systemctl restart x-ui
fi
EOFHOOK
  chmod 755 "$HOOK"
  if systemctl enable --now certbot.timer; then
    echo 'Automatic certificate renewal timer enabled.'
  else
    echo 'WARNING: cannot enable certbot.timer. Inspect systemctl status certbot.timer.' >&2
  fi
  if certbot renew --cert-name "$DOMAIN" --dry-run; then
    echo 'Certificate renewal dry run successful.'
  else
    echo 'WARNING: renewal dry run failed; TLS was provisioned, but check Certbot log and TCP 80 before relying on renewal.' >&2
  fi
fi

cat > /root/3xui-bootstrap/access.txt <<EOF
3x-ui ${VERSION}
Panel: http://127.0.0.1:${PANEL_PORT}/${BASEPATH}/
Login: ${ADMIN_USER}
Password: ${ADMIN_PASS}
SSH access from your workstation:
ssh -L ${PANEL_PORT}:127.0.0.1:${PANEL_PORT} root@${SERVER}
Then open http://127.0.0.1:${PANEL_PORT}/${BASEPATH}/
IMPORTANT: Allow all provisioned inbound TCP ports in the VPS provider firewall.
If TLS was configured, keep TCP 80 available for automatic certificate renewal.
EOF
chmod 600 /root/3xui-bootstrap/access.txt
printf '\n=== Installation finished ===\n'
cat /root/3xui-bootstrap/access.txt
printf '\nInbound metadata: /root/3xui-setup-results.json\n'
printf 'Server status: systemctl status x-ui --no-pager\n'
if [[ -n "$DOMAIN" ]]; then printf 'TLS certificate: %s\nRenewal timer: systemctl status certbot.timer --no-pager\n' "$TLS_CERT"; fi
printf 'WARNING: apt full-upgrade may require a reboot to activate a new kernel.\n'
