#!/usr/bin/env bash
# All sensitive data stays on the server. Never run with shell tracing.

init_defaults() {
  XRAY_VERSION=v26.10.31
  INSTALLER_COMMIT=04e6f3bd9534811ed901a48c47b2c042dd64eb3a
  INSTALLER_SHA256=934ecb26ded1089f849ac238d5170f1159fe4b6ca300d4f1e67730bd41fe58cf
  XRAY=/usr/local/bin/xray
  DATA_DIR=/root/svoy-vpn
  ENV_FILE="$DATA_DIR/server.env"
  TRACE_URL=https://api.anthropic.com/cdn-cgi/trace
  ENV_KEYS=(); ENV_VALUES=(); PUBLIC_PORTS=()
  WORK=''; CLIENT_PID=''; CLIENT_DIR=''; FAILURE=''; VALUE=''
  MODE=''; ARG_DEVICES=''; ARG_TARGET=''; RUNS=10
  OBSERVED_IP=''; OBSERVED_COUNTRY=''; SHARED_SERVER=no; SEND_THROUGH=no
}
log() { printf '%s\n' "$*"; }
die() { FAILURE="$1"; exit "${2:-1}"; }
# No untrusted values in diagnostics, including invalid env keys and values.
env_get() {
  local i
  VALUE=''
  for ((i=0; i<${#ENV_KEYS[@]}; i++)); do
    if [ "${ENV_KEYS[$i]}" = "$1" ]; then VALUE="${ENV_VALUES[$i]}"; return 0; fi
  done
}
env_put() {
  local i
  for ((i=0; i<${#ENV_KEYS[@]}; i++)); do
    if [ "${ENV_KEYS[$i]}" = "$1" ]; then ENV_VALUES[$i]="$2"; return 0; fi
  done
  ENV_KEYS[${#ENV_KEYS[@]}]="$1"; ENV_VALUES[${#ENV_VALUES[@]}]="$2"
}
validate_devices() {
  local rest="$1" name seen=,
  [ -n "$rest" ] || return 1
  case "$rest" in ,*|*,|*,,*) return 1 ;; esac
  while [ -n "$rest" ]; do
    name="${rest%%,*}"
    [[ "$name" =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || return 1
    case "$seen" in *",$name,"*) return 1 ;; esac
    seen="$seen$name,"
    if [ "$rest" = "$name" ]; then break; fi
    rest="${rest#*,}"
  done
}
valid_ip() {
  local part rest="$1"
  [[ "$rest" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  while [ -n "$rest" ]; do
    part="${rest%%.*}"
    [ "$((10#$part))" -le 255 ] || return 1
    [ "$rest" != "$part" ] || break
    rest="${rest#*.}"
  done
}
valid_target() {
  local label rest="$1"
  [ "${#rest}" -le 253 ] || return 1
  [[ "$rest" =~ ^[a-z0-9][a-z0-9.-]*\.[a-z]{2,}$ ]] || return 1
  while [ -n "$rest" ]; do
    label="${rest%%.*}"
    [[ "$label" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || return 1
    [ "$rest" != "$label" ] || break
    rest="${rest#*.}"
  done
}
validate_value() {
  local key="$1" val="$2"
  case "$key" in
    SERVER_IP) valid_ip "$val" ;;
    COUNTRY) [[ "$val" =~ ^[A-Z]{2}$ ]] ;;
    REALITY_TARGET) valid_target "$val" ;;
    REALITY_PRIVATE_KEY|REALITY_PUBLIC_KEY) [[ "$val" =~ ^[A-Za-z0-9_-]{43}$ ]] ;;
    REALITY_SHORT_ID) [[ "$val" =~ ^([0-9a-f]{2}){1,8}$ ]] ;;
    DEVICES) validate_devices "$val" ;;
    SHARED_SERVER|SEND_THROUGH) [[ "$val" == yes || "$val" == no ]] ;;
    UUID_*) [[ "${key#UUID_}" =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] &&
      [[ "$val" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] ;;
    *) return 1 ;;
  esac
}
load_env() {
  local line key val seen='|'
  ENV_KEYS=(); ENV_VALUES=()
  [ -f "$1" ] || return 0
  [ ! -L "$1" ] || die 'Файл настроек не должен быть ссылкой.'
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue ;; esac
    [[ "$line" == *=* ]] || die 'Некорректная запись в файле настроек.'
    key="${line%%=*}"; val="${line#*=}"
    validate_value "$key" "$val" || die 'Недопустимый ключ или значение в файле настроек.'
    case "$seen" in *"|$key|"*) die 'Повтор ключа в файле настроек.' ;; esac
    seen="$seen$key|"
    env_put "$key" "$val"
  done <"$1"
}
validate_env() {
  local key rest name
  for key in SERVER_IP COUNTRY REALITY_TARGET REALITY_PRIVATE_KEY REALITY_PUBLIC_KEY REALITY_SHORT_ID DEVICES SHARED_SERVER SEND_THROUGH; do
    env_get "$key"; validate_value "$key" "$VALUE" || return 1
  done
  env_get DEVICES; rest="$VALUE"
  while [ -n "$rest" ]; do
    name="${rest%%,*}"; env_get "UUID_$name"
    validate_value "UUID_$name" "$VALUE" || return 1
    [ "$rest" != "$name" ] || break
    rest="${rest#*,}"
  done
}
save_env() {
  local i file="$1"
  (umask 077; : >"$file")
  chmod 600 "$file"
  for ((i=0; i<${#ENV_KEYS[@]}; i++)); do
    printf '%s=%s\n' "${ENV_KEYS[$i]}" "${ENV_VALUES[$i]}" >>"$file"
  done
}
prune_devices() {
  local devices i key
  env_get DEVICES; devices=",$VALUE,"
  local keys=() vals=()
  for ((i=0; i<${#ENV_KEYS[@]}; i++)); do
    key="${ENV_KEYS[$i]}"
    case "$key" in UUID_*) case "$devices" in *",${key#UUID_},"*) ;; *) continue ;; esac ;; esac
    keys[${#keys[@]}]="$key"; vals[${#vals[@]}]="${ENV_VALUES[$i]}"
  done
  ENV_KEYS=("${keys[@]}"); ENV_VALUES=("${vals[@]}")
}
render_config() {
  # Python writes directly to a private file, never stdout, including on errors.
  python3 - "$1" "$2" "$3" 2>/dev/null <<'PY'
import json, os, sys
try:
    mode, source, dest = sys.argv[1:]
    e = dict(line.rstrip('\n').split('=', 1) for line in open(source) if line.strip() and not line.startswith('#'))
    names=e['DEVICES'].split(',')
    if mode == 'server':
        c={
          'log':{'loglevel':'warning','access':'none','dnsLog':False},
          'dns':{'servers':['https+local://1.1.1.1/dns-query','https+local://8.8.8.8/dns-query'],'queryStrategy':'UseIPv4'},
          'inbounds':[{'tag':'vless-reality','listen':'0.0.0.0','port':443,'protocol':'vless',
            'settings':{'clients':[{'id':e['UUID_'+n],'flow':'xtls-rprx-vision','email':n} for n in names],'decryption':'none'},
            'streamSettings':{'network':'tcp','security':'reality','realitySettings':{
              'show':False,'target':e['REALITY_TARGET']+':443','xver':0,'serverNames':[e['REALITY_TARGET']],
              'privateKey':e['REALITY_PRIVATE_KEY'],'shortIds':[e['REALITY_SHORT_ID']]}},
            'sniffing':{'enabled':True,'destOverride':['http','tls','quic'],'routeOnly':True}}],
          'outbounds':[{'tag':'direct','protocol':'freedom','sendThrough':e['SERVER_IP'],'settings':{},
            'streamSettings':{'sockopt':{'domainStrategy':'UseIPv4'}}},{'tag':'block','protocol':'blackhole'}],
          'routing':{'domainStrategy':'IPIfNonMatch','rules':[
            {'type':'field','ip':['geoip:private'],'outboundTag':'block'},
            {'type':'field','protocol':['bittorrent'],'outboundTag':'block'},
            {'type':'field','ip':['::/0'],'outboundTag':'block'}]}}
        if e['SEND_THROUGH']=='no': del c['outbounds'][0]['sendThrough']
    elif mode == 'client':
        c={'log':{'loglevel':'warning','access':'none'},
           'inbounds':[{'tag':'socks-test','listen':'127.0.0.1','port':10808,'protocol':'socks','settings':{'auth':'noauth','udp':False}}],
           'outbounds':[{'tag':'proxy','protocol':'vless','settings':{'vnext':[{'address':e['SERVER_IP'],'port':443,
             'users':[{'id':e['UUID_'+names[0]],'encryption':'none','flow':'xtls-rprx-vision'}]}]},
             'streamSettings':{'network':'tcp','security':'reality','realitySettings':{'serverName':e['REALITY_TARGET'],
               'fingerprint':'chrome','publicKey':e['REALITY_PUBLIC_KEY'],'shortId':e['REALITY_SHORT_ID']}}}]}
    else: raise ValueError()
    fd=os.open(dest, os.O_WRONLY|os.O_CREAT|os.O_TRUNC, 0o600)
    with os.fdopen(fd,'w') as f: json.dump(c,f,indent=2); f.write('\n')
except Exception:
    sys.exit(1)
PY
}
write_link() {
  local name="$1" file="$2" uuid ip country target pub sid
  env_get "UUID_$name"; uuid="$VALUE"
  env_get SERVER_IP; ip="$VALUE"
  env_get COUNTRY; country="$VALUE"
  env_get REALITY_TARGET; target="$VALUE"
  env_get REALITY_PUBLIC_KEY; pub="$VALUE"
  env_get REALITY_SHORT_ID; sid="$VALUE"
  (umask 077; printf 'vless://%s@%s:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#Svoy-VPN-%s-%s\n' \
    "$uuid" "$ip" "$target" "$pub" "$sid" "$country" "$name" >"$file")
  chmod 600 "$file"
}
parse_args() {
  MODE="${1:-}"; [ "$#" -gt 0 ] && shift
  case "$MODE" in setup|check) ;; *) die 'Используй setup или check.' 2 ;; esac
  local seen=,
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || die 'У параметра отсутствует значение.' 2
    case "$seen" in *",$1,"*) die 'Параметр указан дважды.' 2 ;; esac
    seen="$seen$1,"
    case "$MODE:$1" in
      setup:--devices) validate_devices "$2" || die 'Неверные имена устройств.' 2; ARG_DEVICES="$2" ;;
      setup:--target) valid_target "$2" || die 'Неверное имя сайта для маскировки.' 2; ARG_TARGET="$2" ;;
      check:--runs) [[ "$2" =~ ^[1-9][0-9]{0,2}$ ]] || die 'Число проверок: от 1 до 999.' 2; RUNS="$2" ;;
      *) die 'Неизвестный параметр для этого режима.' 2 ;;
    esac
    shift 2
  done
}
listener_records() {
  # ss process arguments are never printed. Keep only port, program and scope.
  ss -H -ltnp | python3 -c '
import ipaddress, re, sys
for line in sys.stdin:
    fields=line.split()
    if len(fields)<5: sys.exit(1)
    endpoint=fields[3]; host, port=endpoint.rsplit(":",1)
    host=host.strip("[]").split("%",1)[0]
    try:
        addr=ipaddress.ip_address(host)
        loop=addr.is_loopback or (getattr(addr,"ipv4_mapped",None) and addr.ipv4_mapped.is_loopback)
    except ValueError:
        if host!="*": sys.exit(1)
        loop=False
    names=re.findall(r"\(\(\"([^\"]+)\"|,\(\"([^\"]+)\"",line)
    names=sorted(set(a or b for a,b in names)) or ["unknown"]
    for name in names:
        name=re.sub(r"[^a-zA-Z0-9_.-]","?",name)[:50]
        print(port+"|"+name+"|"+("local" if loop else "public"))
'
}
inspect_listeners() {
  local records port prog scope seen=, n
  records="$(listener_records)" || die 'Не удалось проверить занятые порты.'
  PUBLIC_PORTS=(); SHARED_SERVER=no
  while IFS='|' read -r port prog scope; do
    [ -n "$port" ] || continue
    if [ "$port" = 443 ] && [ "$prog" != xray ]; then
      die "Порт 443 занят программой $prog - на этом сервере уже работает сайт, VPN сюда не встанет; возьми отдельный сервер." 3
    fi
    [ "$scope" = public ] || continue
    log "Публичный TCP-порт: $port ($prog)."
    case "$port:$prog" in 22:sshd|22:systemd|443:xray) continue ;; esac
    SHARED_SERVER=yes
    case "$seen" in *",$port,"*) continue ;; esac
    n=${#PUBLIC_PORTS[@]}; PUBLIC_PORTS[$n]="$port"; seen="$seen$port,"
  done <<<"$records"
  log "SHARED_SERVER=$SHARED_SERVER"
}
preflight() {
  [ "$(id -u)" = 0 ] || die 'Запусти скрипт на сервере от root.'
  local os version command_name trace
  os="$(sed -n 's/^ID=//p' /etc/os-release | tr -d '"')"
  version="$(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d '"')"
  [ "$os" = ubuntu ] || die 'Нужна Ubuntu 24.04 (допустима 22.04).' 4
  case "$version" in
    24.04) ;; 22.04) log 'Предупреждение: Ubuntu 22.04; рекомендуем 24.04.' ;;
    *) die 'Нужна Ubuntu 24.04 (допустима 22.04).' 4 ;;
  esac
  # Ubuntu VPS images normally have these already; do not change the machine to inspect it.
  for command_name in curl ss ip python3 sshd flock; do
    command -v "$command_name" >/dev/null || die 'Для предпроверки нужны curl, iproute2, python3, openssh-server и util-linux. Попроси хостинг подготовить Ubuntu VPS.'
  done
  inspect_listeners
  trace="$(curl -4 -fsS --noproxy '*' --connect-timeout 10 --max-time 30 "$TRACE_URL" 2>/dev/null)" || die 'Не удалось узнать внешний адрес и страну.'
  OBSERVED_IP="$(printf '%s\n' "$trace" | sed -n 's/^ip=//p')"
  OBSERVED_COUNTRY="$(printf '%s\n' "$trace" | sed -n 's/^loc=//p')"
  valid_ip "$OBSERVED_IP" || die 'Сервис проверки не вернул IPv4.'
  [[ "$OBSERVED_COUNTRY" =~ ^[A-Z]{2}$ ]] || die 'Сервис проверки не вернул страну.'
  log "Внешний адрес: $OBSERVED_IP; страна: $OBSERVED_COUNTRY."
  if ip -4 -o addr show | awk '{split($4,a,"/"); print a[1]}' | grep -Fx "$OBSERVED_IP" >/dev/null; then
    SEND_THROUGH=yes
  else
    SEND_THROUGH=no
    log 'Сервер за NAT: исходящий адрес не привязываем к сетевой карте.'
  fi
  if [ "$MODE" = setup ]; then
    [ -s /root/.ssh/authorized_keys ] || die 'Сначала добавь публичный SSH-ключ root: authorized_keys пуст.'
    ssh-keygen -l -f /root/.ssh/authorized_keys >/dev/null 2>&1 || die 'В authorized_keys нет корректного SSH-ключа.'
  fi
  load_env "$ENV_FILE"
  env_get SERVER_IP
  [ -z "$VALUE" ] || [ "$VALUE" = "$OBSERVED_IP" ] || die 'Адрес сервера изменился. Проверь, что выбран нужный VPS.'
  env_get COUNTRY
  [ -z "$VALUE" ] || [ "$VALUE" = "$OBSERVED_COUNTRY" ] || die 'Страна сервера изменилась. Проверь VPS у хостинга.'
  if [ "$MODE" = check ]; then
    validate_env || die 'Настройки неполны: сначала нужен setup.'
  fi
}
ssh_key_only() {
  local effective context="${1:-}"
  if [ -n "$context" ]; then
    effective="$(sshd -T -C "$context" 2>/dev/null)" || return 1
  else
    effective="$(sshd -T 2>/dev/null)" || return 1
  fi
  printf '%s\n' "$effective" | grep -Fx 'passwordauthentication no' >/dev/null || return 1
  printf '%s\n' "$effective" | grep -Fx 'kbdinteractiveauthentication no' >/dev/null || return 1
  printf '%s\n' "$effective" | grep -E '^permitrootlogin (without-password|prohibit-password)$' >/dev/null || return 1
  printf '%s\n' "$effective" | grep -Fx 'pubkeyauthentication yes' >/dev/null
}
ssh_current_context() {
  local remote remote_port local_addr local_port
  if [ -n "${SSH_CONNECTION:-}" ]; then
    read -r remote remote_port local_addr local_port <<<"$SSH_CONNECTION"
    ssh_key_only "user=root,host=$remote,addr=$remote,laddr=$local_addr,lport=$local_port"
  else
    ssh_key_only 'user=root,host=localhost,addr=127.0.0.1'
  fi
}
harden_ssh() {
  local conf=/etc/ssh/sshd_config.d/00-hardening.conf had=no
  mkdir -p /etc/ssh/sshd_config.d
  if [ -f "$conf" ]; then cp -p "$conf" "$WORK/ssh.previous"; had=yes; fi
  cat >"$conf" <<'CONF'
# Managed by svoy-vpn; precedes cloud-init settings.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
PubkeyAuthentication yes
CONF
  chmod 644 "$conf"
  if ! sshd -t >/dev/null 2>&1 || ! ssh_key_only || ! ssh_current_context; then
    if [ "$had" = yes ]; then cp -p "$WORK/ssh.previous" "$conf"; else rm -f "$conf"; fi
    die 'Настройки SSH конфликтуют с правилами сервера; прежний файл восстановлен, SSH не перезапущен.'
  fi
  # Ubuntu 24.04 may run sshd via ssh.socket; restart keeps open sessions alive.
  systemctl reload ssh.service >/dev/null 2>&1 || systemctl restart ssh.service >/dev/null 2>&1 ||
    die 'Не удалось перечитать настройки SSH.'
  log 'SSH: вход только по ключу.'
}
configure_firewall() {
  local port status defaults="${1:-/etc/default/ufw}"
  status="$(LC_ALL=C ufw status)" || die 'Не удалось проверить UFW.'
  if printf '%s\n' "$status" | grep -Fx 'Status: active' >/dev/null; then
    ufw allow 22/tcp >/dev/null 2>&1
    ufw allow 443/tcp >/dev/null 2>&1
    log 'UFW уже включён: добавлены 22 и 443, остальные правила сохранены.'
  elif printf '%s\n' "$status" | grep -Fx 'Status: inactive' >/dev/null; then
    if grep -q '^IPV6=' "$defaults"; then
      sed -i 's/^IPV6=.*/IPV6=yes/' "$defaults"
    else
      printf '\nIPV6=yes\n' >>"$defaults"
    fi
    ufw allow 22/tcp >/dev/null 2>&1
    ufw allow 443/tcp >/dev/null 2>&1
    for port in "${PUBLIC_PORTS[@]}"; do
      ufw allow "$port/tcp" >/dev/null 2>&1
      log "Сохранён доступ к TCP-порту $port."
    done
    ufw default deny incoming >/dev/null 2>&1
    ufw default allow outgoing >/dev/null 2>&1
    ufw --force enable >/dev/null 2>&1
  else
    die 'Неизвестное состояние UFW; правила не изменены.'
  fi
}
reboot_setting_is() {
  apt-config dump | grep -Fx "Unattended-Upgrade::Automatic-Reboot \"$1\";" >/dev/null
}
harden_server() {
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
  log 'Устанавливаю защиту сервера. Это может занять несколько минут.'
  # Disable reboot before package changes, including on a shared VPS.
  mkdir -p /etc/apt/apt.conf.d
  printf 'Unattended-Upgrade::Automatic-Reboot "false";\n' >/etc/apt/apt.conf.d/zz-svoy-vpn-reboot
  reboot_setting_is false || die 'Не удалось отключить автоматическую перезагрузку.'
  apt-get update -qq >/dev/null 2>&1
  if [ "$SHARED_SERVER" = no ]; then
    apt-get -y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade >/dev/null 2>&1
  else
    log 'Общий сервер: полное обновление и ночная перезагрузка отключены.'
  fi
  apt-get -y -qq -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install \
    ufw fail2ban unattended-upgrades curl unzip openssl ca-certificates qrencode python3 >/dev/null 2>&1
  harden_ssh
  configure_firewall
  mkdir -p /etc/fail2ban/jail.d
  cat >/etc/fail2ban/jail.d/svoy-vpn.local <<'CONF'
[sshd]
enabled = true
backend = systemd
CONF
  systemctl enable --now fail2ban >/dev/null 2>&1
  systemctl restart fail2ban >/dev/null 2>&1
  local i
  for ((i=0; i<20; i++)); do
    if fail2ban-client status sshd >/dev/null 2>&1; then break; fi
    sleep 0.5
  done
  fail2ban-client status sshd >/dev/null 2>&1 || die 'Защита SSH fail2ban не запустилась.'
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
CONF
  if [ "$SHARED_SERVER" = yes ]; then
    printf 'Unattended-Upgrade::Automatic-Reboot "false";\n' >/etc/apt/apt.conf.d/zz-svoy-vpn-reboot
  else
    # Dedicated VPS: UTC also keeps 05:00 stable across daylight-saving changes.
    timedatectl set-timezone UTC >/dev/null 2>&1
    [ "$(date +%Z)" = UTC ] || die 'Не удалось установить часовой пояс UTC на отдельном VPS.'
    printf 'Unattended-Upgrade::Automatic-Reboot "true";\nUnattended-Upgrade::Automatic-Reboot-Time "05:00";\n' >/etc/apt/apt.conf.d/zz-svoy-vpn-reboot
    log 'Отдельный VPS: часовой пояс UTC, ночная перезагрузка в 05:00 UTC.'
  fi
  if [ "$SHARED_SERVER" = yes ]; then
    reboot_setting_is false || die 'Правила apt перекрывают запрет перезагрузки общего сервера.'
  else
    reboot_setting_is true || die 'Правила apt перекрывают настройку перезагрузки.'
  fi
  systemctl enable --now unattended-upgrades >/dev/null 2>&1
  cat >/etc/sysctl.d/60-svoy-vpn.conf <<'CONF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.mptcp.enabled = 0
CONF
  sysctl --system >/dev/null 2>&1
}
xray_version_ok() {
  local version
  [ -x "$XRAY" ] || return 1
  version="$("$XRAY" version 2>/dev/null | awk 'NR==1 {print "v"$2}')" || return 1
  [ "$version" = "$XRAY_VERSION" ]
}
install_xray() {
  if xray_version_ok; then
    log "Xray $XRAY_VERSION уже установлен."
  else
    curl -4 -fsSL --connect-timeout 15 --max-time 120 -o "$WORK/install-release.sh" \
      "https://raw.githubusercontent.com/XTLS/Xray-install/$INSTALLER_COMMIT/install-release.sh" >/dev/null 2>&1
    local sum
    sum="$(sha256sum "$WORK/install-release.sh")"; sum="${sum%% *}"
    [ "$sum" = "$INSTALLER_SHA256" ] || die 'Контрольная сумма установщика не совпала. Установка остановлена.'
    bash "$WORK/install-release.sh" install --version "$XRAY_VERSION" --without-logfiles >/dev/null 2>&1
    xray_version_ok || die 'Версия Xray после установки не совпадает с закреплённой.'
  fi
  id xray >/dev/null 2>&1 || die 'Нет служебного пользователя xray.'
}
derive_public_key() {
  save_env "$1/key-input"
  python3 - "$1" 2>/dev/null <<'PYKEY' || return 1
import base64, pathlib, sys
p=pathlib.Path(sys.argv[1])
e=dict(line.rstrip('\n').split('=',1) for line in (p/'key-input').read_text().splitlines())
raw=base64.urlsafe_b64decode(e['REALITY_PRIVATE_KEY']+'=')
assert len(raw)==32
(p/'private.der').write_bytes(bytes.fromhex('302e020100300506032b656e04220420')+raw)
PYKEY
  openssl pkey -inform DER -in "$1/private.der" -pubout -outform DER -out "$1/public.der" >/dev/null 2>&1 || return 1
  python3 - "$1" 2>/dev/null <<'PYKEY' || return 1
import base64, pathlib, sys
p=pathlib.Path(sys.argv[1]); raw=(p/'public.der').read_bytes()
assert raw[:12]==bytes.fromhex('302a300506032b656e032100') and len(raw)==44
(p/'public.txt').write_text(base64.urlsafe_b64encode(raw[-32:]).decode().rstrip('=')+'\n')
PYKEY
}
prepare_secrets() {
  local keypair private public rest name
  env_put SERVER_IP "$OBSERVED_IP"; env_put COUNTRY "$OBSERVED_COUNTRY"
  env_put SHARED_SERVER "$SHARED_SERVER"; env_put SEND_THROUGH "$SEND_THROUGH"
  env_get REALITY_TARGET
  env_put REALITY_TARGET "${ARG_TARGET:-${VALUE:-www.samsung.com}}"
  env_get DEVICES
  env_put DEVICES "${ARG_DEVICES:-${VALUE:-phone,laptop}}"
  env_get REALITY_PRIVATE_KEY; private="$VALUE"
  env_get REALITY_PUBLIC_KEY; public="$VALUE"
  if [ -z "$private" ]; then
    [ -z "$public" ] || die 'Есть публичный ключ, но утрачен приватный: автоматическая замена запрещена.'
    keypair="$("$XRAY" x25519 2>/dev/null)" || die 'Не удалось создать ключи Reality.'
  elif [ -z "$public" ]; then
    derive_public_key "$WORK" || die 'Не удалось восстановить публичный ключ Reality.'
    IFS= read -r public <"$WORK/public.txt"
    env_put REALITY_PUBLIC_KEY "$public"
    keypair='' 
  else
    keypair=''
  fi
  if [ -n "$keypair" ]; then
    private="$(printf '%s\n' "$keypair" | awk -F': *' '/^PrivateKey:|^Private key:/ {print $2}')"
    public="$(printf '%s\n' "$keypair" | awk -F': *' '/^Password:|^Public key:/ {print $2}')"
    validate_value REALITY_PRIVATE_KEY "$private" && validate_value REALITY_PUBLIC_KEY "$public" || die 'Не удалось разобрать ответ Xray при создании ключей.'
    env_put REALITY_PRIVATE_KEY "$private"; env_put REALITY_PUBLIC_KEY "$public"
  fi
  unset keypair private public
  env_get REALITY_SHORT_ID
  if [ -z "$VALUE" ]; then
    local short_id
    short_id="$(openssl rand -hex 8 2>/dev/null)" || die 'Не удалось создать shortId.'
    env_put REALITY_SHORT_ID "$short_id"
  fi
  env_get DEVICES; rest="$VALUE"
  while [ -n "$rest" ]; do
    name="${rest%%,*}"; env_get "UUID_$name"
    if [ -z "$VALUE" ]; then
      local uuid
      uuid="$("$XRAY" uuid 2>/dev/null)" || die 'Не удалось создать идентификатор устройства.'
      env_put "UUID_$name" "$uuid"
    fi
    [ "$rest" != "$name" ] || break
    rest="${rest#*,}"
  done
  prune_devices
  validate_env || die 'Созданные настройки не прошли проверку.'
  save_env "$WORK/settings.pending"
}
apply_config() {
  local dir="${1:-/usr/local/etc/xray}" file changed=yes
  file="$dir/config.json"
  render_config server "$WORK/settings.pending" "$WORK/server.json" || die 'Не удалось собрать конфиг Xray.'
  "$XRAY" run -test -config "$WORK/server.json" >/dev/null 2>&1 || die 'Конфиг не прошёл проверку Xray; рабочий файл не изменён.'
  install -d -m 750 -o root -g xray "$dir"
  # Back up even an unchanged file: service activation can fail independently of rendering.
  if [ -f "$file" ]; then cp -p "$file" "$WORK/config.previous.json"; fi
  install -m 600 "$WORK/settings.pending" "$DATA_DIR/.server.pending"
  if [ -f "$file" ] && cmp -s "$WORK/server.json" "$file"; then
    changed=no
    log 'Конфиг не изменился.'
  else
    install -m 640 -o root -g xray "$WORK/server.json" "$dir/config.pending.json"
    mv -f "$dir/config.pending.json" "$file"
  fi
  if ! activate_xray "$file" "$changed"; then
    rm -f "$DATA_DIR/.server.pending"
    restore_config "$file" || die 'Не удалось запустить Xray и восстановить работу прежнего конфига.'
    die 'Xray не запустился; предыдущий конфиг восстановлен.'
  fi
  if ! mv -f "$DATA_DIR/.server.pending" "$ENV_FILE"; then
    restore_config "$file" || die 'Не удалось сохранить настройки и восстановить работу прежнего конфига.'
    die 'Не удалось сохранить настройки; предыдущий конфиг восстановлен.'
  fi
  if [ "$changed" = yes ]; then log 'Конфиг Xray обновлён.'; fi
}
activate_xray() {
  # Explicit checks: this function is called in a conditional, where Bash disables errexit.
  chown root:xray "$1" && chmod 640 "$1" || return 1
  systemctl enable xray >/dev/null 2>&1 || return 1
  if [ "$2" = yes ]; then
    systemctl restart xray >/dev/null 2>&1 || return 1
  else
    systemctl is-active --quiet xray || systemctl start xray >/dev/null 2>&1 || return 1
  fi
  sleep 1
  systemctl is-active --quiet xray
}
restore_config() {
  if [ -f "$WORK/config.previous.json" ]; then
    cp -p "$WORK/config.previous.json" "$1" || return 1
    systemctl restart xray >/dev/null 2>&1 || return 1
    systemctl is-active --quiet xray
  else
    rm -f "$1" || return 1
    systemctl stop xray >/dev/null 2>&1
  fi
}
write_links() {
  local rest name file devices
  install -d -m 700 "$DATA_DIR/links"
  env_get DEVICES; rest="$VALUE"; devices=",$VALUE,"
  while [ -n "$rest" ]; do
    name="${rest%%,*}"
    write_link "$name" "$WORK/link.txt"
    # QR without the trailing newline of the .txt file: some scanners keep it in the link.
    tr -d '\n' <"$WORK/link.txt" | qrencode -o "$WORK/link.png" >/dev/null 2>&1 || die 'Не удалось создать QR.'
    install -m 600 "$WORK/link.txt" "$DATA_DIR/links/$name.txt"
    install -m 600 "$WORK/link.png" "$DATA_DIR/links/$name.png"
    log "Файлы устройства: $DATA_DIR/links/$name.txt и $DATA_DIR/links/$name.png"
    [ "$rest" != "$name" ] || break
    rest="${rest#*,}"
  done
  for file in "$DATA_DIR/links/"*.txt "$DATA_DIR/links/"*.png; do
    [ -f "$file" ] || continue
    name="${file##*/}"; name="${name%.*}"
    case "$devices" in *",$name,"*) ;; *) rm -f "$file" ;; esac
  done
}
cleanup_client() {
  local i
  if [ -n "$CLIENT_PID" ]; then
    kill "$CLIENT_PID" >/dev/null 2>&1 || true
    for ((i=0; i<30; i++)); do
      kill -0 "$CLIENT_PID" >/dev/null 2>&1 || break
      sleep 0.1
    done
    if kill -0 "$CLIENT_PID" >/dev/null 2>&1; then kill -KILL "$CLIENT_PID" >/dev/null 2>&1 || true; fi
    wait "$CLIENT_PID" 2>/dev/null || true
    kill -0 "$CLIENT_PID" >/dev/null 2>&1 && return 1
    CLIENT_PID=''
  fi
  if [ -n "$CLIENT_DIR" ]; then
    rm -rf "$CLIENT_DIR"
    [ ! -e "$CLIENT_DIR" ] || return 1
    CLIENT_DIR=''
  fi
  return 0
}
no_client_leftovers() {
  local dirs
  dirs="$(find /root -maxdepth 1 -type d -name '.svoy-vpn-check.*' -print -quit)" || return 1
  [ -z "$dirs" ] || return 1
  if pgrep -f '[x]ray run -config /root/[.]svoy-vpn-check\.' >/dev/null 2>&1; then return 1; fi
}
certificate_matches() {
  local result
  result="$(openssl x509 -in "$1" -noout -checkhost "$2" 2>/dev/null)" || return 1
  [ "$result" = "Hostname $2 does match certificate" ]
}
check_server() {
  local status occupied i response got_ip got_country ip country ok=0 target cert
  systemctl is-active --quiet xray || die 'Xray не работает.'
  systemctl is-enabled --quiet xray || die 'Автозапуск Xray выключен.'
  xray_version_ok || die 'Версия Xray не совпадает с закреплённой.'
  log "Xray: active, enabled, $XRAY_VERSION."
  sshd -t >/dev/null 2>&1 && ssh_key_only && ssh_current_context || die 'SSH не настроен на вход только по ключу.'
  log 'SSH: вход только по ключу.'
  systemctl is-active --quiet fail2ban && fail2ban-client status sshd >/dev/null 2>&1 || die 'Не работает защита SSH fail2ban.'
  log 'fail2ban: защита SSH работает.'
  status="$(LC_ALL=C ufw status)" || die 'Не удалось проверить UFW.'
  printf '%s\n' "$status" | grep -Fx 'Status: active' >/dev/null || die 'UFW выключен.'
  printf '%s\n' "$status" | grep -E '^443/tcp[[:space:]]+ALLOW[[:space:]]' >/dev/null || die 'В UFW нет разрешения 443/tcp.'
  printf '%s\n' "$status" | grep -E '^22/tcp[[:space:]]+ALLOW[[:space:]]' >/dev/null || die 'В UFW нет разрешения 22/tcp.'
  log 'UFW: включён, 22/tcp и 443/tcp разрешены.'
  listener_records | grep -Fx '443|xray|public' >/dev/null || die 'Xray не слушает публичный порт 443.'
  no_client_leftovers || die 'Остался временный клиент от прошлого запуска; нужна проверка его процесса и папки.'
  occupied="$(ss -H -ltn 'sport = :10808')" || die 'Не удалось проверить порт временного клиента.'
  [ -z "$occupied" ] || die 'Порт 10808 занят; временный клиент не запускался.'
  CLIENT_DIR="$(mktemp -d /root/.svoy-vpn-check.XXXXXX)"
  render_config client "$ENV_FILE" "$CLIENT_DIR/client.json" || die 'Не удалось собрать временный клиент.'
  "$XRAY" run -test -config "$CLIENT_DIR/client.json" >/dev/null 2>&1 || die 'Временный клиент не прошёл проверку Xray.'
  "$XRAY" run -config "$CLIENT_DIR/client.json" >/dev/null 2>&1 &
  CLIENT_PID=$!
  for ((i=0; i<50; i++)); do
    kill -0 "$CLIENT_PID" >/dev/null 2>&1 || die 'Временный клиент завершился до проверки.'
    if ss -H -ltnp 'sport = :10808' | grep -F "pid=$CLIENT_PID," >/dev/null; then break; fi
    sleep 0.2
  done
  ss -H -ltnp 'sport = :10808' | grep -F "pid=$CLIENT_PID," >/dev/null || die 'Временный клиент не открыл свой порт.'
  env_get SERVER_IP; ip="$VALUE"; env_get COUNTRY; country="$VALUE"
  for ((i=1; i<=RUNS; i++)); do
    response=''
    if response="$(curl -fsS --noproxy '' --connect-timeout 10 --max-time 25 --socks5-hostname 127.0.0.1:10808 "$TRACE_URL" 2>/dev/null)"; then
      got_ip="$(printf '%s\n' "$response" | sed -n 's/^ip=//p')"
      got_country="$(printf '%s\n' "$response" | sed -n 's/^loc=//p')"
      if [ "$got_ip" = "$ip" ] && [ "$got_country" = "$country" ]; then
        ok=$((ok + 1)); log "Проверка $i/$RUNS: адрес и страна совпали."
      else
        log "Проверка $i/$RUNS: адрес или страна не совпали."
      fi
    else
      log "Проверка $i/$RUNS: нет ответа через VPN."
    fi
  done
  cleanup_client || die 'Не удалось убрать временный клиент.'
  no_client_leftovers || die 'После проверки остались папки или процессы временного клиента.'
  log 'Временный клиент удалён: папок и процессов не осталось.'
  [ "$ok" -eq "$RUNS" ] || die "Сквозная проверка: $ok/$RUNS успешных запросов."
  log "Сквозная проверка: $ok/$RUNS."
  env_get REALITY_TARGET; target="$VALUE"
  cert="$WORK/certificate.pem"
  # s_client output is private, not sent to the terminal. Verify SANs, including wildcard certificates.
  timeout 25 openssl s_client -connect 127.0.0.1:443 -servername "$target" -showcerts </dev/null >"$cert" 2>/dev/null || die 'Маскировка: сервер не вернул сертификат.'
  certificate_matches "$cert" "$target" || die 'Маскировка: сертификат не соответствует сайту.'
  log "Маскировка: сертификат соответствует $target."
}
finish() {
  local rc=$?
  trap - EXIT ERR INT TERM HUP
  set +e
  if ! cleanup_client; then rc=1; FAILURE='Не удалось убрать временный клиент.'; fi
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
  if [ -f /var/run/reboot-required ]; then log 'REBOOT_REQUIRED'; fi
  if [ "$rc" -eq 0 ]; then
    log 'RESULT: OK'
  else
    log "RESULT: FAIL ${FAILURE:-Ошибка выполнения; проверь доступность сервера и повтори.}"
  fi
  exit "$rc"
}
main() {
  set +x
  set +v
  set -Eeuo pipefail
  umask 077
  export LC_ALL=C
  init_defaults
  trap finish EXIT
  trap 'FAILURE="Ошибка выполнения; секретные данные скрыты."; exit 1' ERR
  trap 'FAILURE="Операция прервана; временный клиент убран."; exit 1' INT TERM HUP
  parse_args "$@"
  preflight
  # No changes, including a lock or temporary directory, until preflight succeeds.
  exec 9>/run/svoy-vpn.lock
  flock -n 9 || die 'Другой запуск уже работает. Дождись его окончания.'
  # Re-read after taking the lock: another setup may have finished during preflight.
  load_env "$ENV_FILE"
  env_get SERVER_IP
  [ -z "$VALUE" ] || [ "$VALUE" = "$OBSERVED_IP" ] || die 'Настройки адреса изменились во время предпроверки.'
  env_get COUNTRY
  [ -z "$VALUE" ] || [ "$VALUE" = "$OBSERVED_COUNTRY" ] || die 'Настройки страны изменились во время предпроверки.'
  inspect_listeners
  WORK="$(mktemp -d /root/.svoy-vpn-work.XXXXXX)"
  if [ "$MODE" = setup ]; then
    [ ! -L "$DATA_DIR" ] && [ ! -L "$DATA_DIR/links" ] || die 'Каталог VPN не должен быть символической ссылкой.'
    install -d -m 700 "$DATA_DIR"
    harden_server
    install_xray
    prepare_secrets
    apply_config
    write_links
  fi
  check_server
}

# Sourcing for offline tests has no side effects: only functions are declared.
if [ "${SVOY_VPN_SELFTEST:-0}" != 1 ]; then
  main "$@" 2>/dev/null
fi
