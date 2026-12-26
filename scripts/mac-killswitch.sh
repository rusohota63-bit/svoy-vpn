#!/bin/bash
# Аварийно: sudo pfctl -a com.apple/000.svoy-vpn-killswitch -F rules
# Блокировка Claude без VPN («kill switch»). Подробно - раздел «Рубильник» в SKILL.md.
#
# Что делает: правило встроенного фаервола macOS (pf) пускает трафик к адресам
# Anthropic/Claude (killswitch-targets.conf) ТОЛЬКО через туннель - интерфейсы utun*.
# Если Happ выключен, упал, ещё не подключился после загрузки или сам решил
# отправить Claude «напрямую», соединение с Anthropic обрывается сразу, а не уходит
# с настоящего адреса. Всё остальное не трогается: российские сайты напрямую,
# локальная сеть, SSH к серверу, сам VPN.
#
# Команды (без sudo):
#   status     включена ли блокировка (проверка-маячок; с sudo - подробности pf)
#   probe      одно слово: on | off | unknown
#   rules      напечатать правила pf, ничего не применяя
#   test       локальные проверки без сети, sudo и изменения pf
#   check      сверить адреса сервисов Claude (DNS) со списком killswitch-targets.conf
# Команды (с sudo):
#   on         включить сейчас
#   off        выключить и НЕ включать после перезагрузки, пока не скажешь on
#   install --server IP  автозапуск при загрузке Мака (LaunchDaemon) + включить
#   uninstall  убрать автозапуск и выключить
#   boot       служебная: её запускает launchd при загрузке
#
# Аварийно, без этого скрипта (снимает только наши правила, остальное не трогает):
#   sudo pfctl -a com.apple/000.svoy-vpn-killswitch -F rules
#
# /etc/pf.conf не меняется: правила грузятся в собственный якорь внутри точки
# com.apple/*, которую система сама держит в главном наборе правил.
# Bash 3.2 (стандартный в macOS).
set -uo pipefail
umask 022
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

ANCHOR="com.apple/000.svoy-vpn-killswitch"
TABLE="svpn_claude"
CANARY_PORT=47998
UTUN_MAX=63
LABEL="com.svoy-vpn.killswitch"
INSTALL_DIR="/Library/Application Support/svoy-vpn-killswitch"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
# /var/run пишет не только root (группа daemon), поэтому свои файлы - в отдельной папке root 700.
RUN_DIR="/var/run/svoy-vpn-killswitch"
TOKEN_FILE="$RUN_DIR/token"
LOCK_DIR="$RUN_DIR/lock"
DISABLED_FLAG="$INSTALL_DIR/disabled"
SERVER_FILE="$INSTALL_DIR/server-ip"
SERVER_IP=""
# Сети, которые правило не имеет права задевать (локалка, туннель Happ, сам VPN-сервер).
PROTECTED4="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 198.18.0.0/15 224.0.0.0/3"

HERE="$(cd "$(dirname "$0")" && pwd)"
SELF="$HERE/$(basename "$0")"
TARGETS="$HERE/killswitch-targets.conf"
# Подмена списка - только для тестов и только без root (sudo/launchd её всё равно не передают).
if [ "$(id -u)" != 0 ] && [ -n "${SVOY_VPN_KS_TARGETS:-}" ]; then TARGETS="$SVOY_VPN_KS_TARGETS"; fi

say() { printf '%s\n' "$*"; }
die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
stamp() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

need_root() {
  if [ "$(id -u)" != 0 ] && [ "$1" = install ]; then
    die "нужен sudo: sudo bash \"$SELF\" install --server $SERVER_IP"
  fi
  [ "$(id -u)" = 0 ] || die "нужен sudo: sudo bash \"$SELF\" $1"
}

# ---------- проверка входных данных: чистый bash ----------
# Включение и автозапуск при загрузке не зависят от Python: на Маке без «инструментов
# разработчика» /usr/bin/python3 - заглушка. Python нужен только для test, check и маячка status.
need_python() {
  /usr/bin/python3 -I -B -c 'import ipaddress, socket' >/dev/null 2>&1 ||
    die "для этой проверки нужен Python 3 (инструменты разработчика: xcode-select --install); сам рубильник работает и без него"
}

ip4_ok() {           # строго A.B.C.D, числа 0-255 без ведущих нулей
  [[ "$1" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
  [ "${BASH_REMATCH[1]}" -le 255 ] && [ "${BASH_REMATCH[2]}" -le 255 ] &&
    [ "${BASH_REMATCH[3]}" -le 255 ] && [ "${BASH_REMATCH[4]}" -le 255 ]
}
ip4_int() {
  local IFS=.
  set -f; set -- $1; set +f
  echo $(( (10#$1 << 24) | (10#$2 << 16) | (10#$3 << 8) | 10#$4 ))
}
cidr4_contains() {   # cidr4_contains A.B.C.D/N  E.F.G.H
  local net="${1%/*}" bits=32 mask
  case "$1" in */*) bits="${1#*/}" ;; esac
  if [ "$bits" -eq 0 ]; then mask=0; else mask=$(( (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF )); fi
  [ $(( $(ip4_int "$net") & mask )) -eq $(( $(ip4_int "$2") & mask )) ]
}
ip6_groups() {       # число групп в части адреса без «::»; любая кривая группа = отказ
  local rest="$1:" g n=0
  [ -n "$1" ] || { echo 0; return 0; }
  while [ -n "$rest" ]; do
    g="${rest%%:*}"; rest="${rest#*:}"
    [[ "$g" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
    n=$((n + 1))
  done
  echo "$n"
}
ip6_ok() {           # только глобальные 2000::/3, группы по 1-4 hex, не больше одного «::»
  local a="$1" nl nr
  [ "${#a}" -le 39 ] || return 1
  [[ "$a" =~ ^[23][0-9a-fA-F]{3}(:|$) ]] || return 1
  case "$a" in
    *:::*|*::*::*) return 1 ;;
    *::*) nl="$(ip6_groups "${a%%::*}")" || return 1
          nr="$(ip6_groups "${a#*::}")" || return 1
          [ $((nl + nr)) -le 7 ] ;;
    *)    nl="$(ip6_groups "$a")" || return 1
          [ "$nl" -eq 8 ] ;;
  esac
}
valid_net() {        # 0 = адрес можно класть в правило
  local a="$1" addr bits="" p
  case "$a" in */|*/*/*) return 1 ;; esac
  addr="${a%/*}"
  case "$a" in */*) bits="${a#*/}" ;; esac
  if [[ "$addr" =~ ^[0-9.]+$ ]]; then
    ip4_ok "$addr" || return 1
    if [ -n "$bits" ]; then [[ "$bits" =~ ^(1[6-9]|2[0-9]|3[0-2])$ ]] || return 1; fi
    # Не задевать локальные сети и сам VPN-сервер: блоки пересекаются, только если один содержит начало другого.
    for p in $PROTECTED4 ${SERVER_IP:+$SERVER_IP/32}; do
      cidr4_contains "$a" "${p%/*}" && return 1
      cidr4_contains "$p" "$addr" && return 1
    done
    return 0
  fi
  ip6_ok "$addr" || return 1
  if [ -n "$bits" ]; then [[ "$bits" =~ ^(2[4-9]|[3-9][0-9]|1[01][0-9]|12[0-8])$ ]] || return 1; fi
  return 0
}
valid_host() {
  [ "${#1}" -le 253 ] && [[ "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]
}

server_error() { printf 'ОШИБКА: нужен публичный IPv4 VPN-сервера, без пробелов и маски.\n' >&2; }
validate_server() {
  local p
  ip4_ok "$1" || { server_error; return 2; }
  for p in $PROTECTED4 192.0.0.0/24 192.0.2.0/24 198.51.100.0/24 203.0.113.0/24; do
    cidr4_contains "$p" "$1" && { server_error; return 2; }
  done
  return 0
}

server_args() {
  [ "$#" -eq 2 ] && [ "$1" = --server ] || {
    printf 'ОШИБКА: установка - install --server <публичный IPv4>\n' >&2; exit 2;
  }
  validate_server "$2" || exit 2
  SERVER_IP="$2"
}

load_server() {
  [ -f "$SERVER_FILE" ] && [ ! -L "$SERVER_FILE" ] && dir_is_safe "$SERVER_FILE" ||
    die "нет безопасно сохранённого адреса сервера - выполни install --server IP"
  IFS= read -r SERVER_IP <"$SERVER_FILE" || die "не прочитать адрес сервера"
  validate_server "$SERVER_IP" || exit 2
}

bad_list() {
  printf 'ОШИБКА: проверь список killswitch-targets.conf: адреса, маски, повторы и пересечение с VPN-сервером.\n' >&2
}
read_targets() {     # read_targets net|host - печатает проверенные значения; любая кривая строка = отказ без вывода
  local want="$1" raw line n=0 seen=" " key out=""
  [ -f "$TARGETS" ] || { bad_list; return 1; }
  while IFS= read -r raw || [ -n "$raw" ]; do
    line="${raw%%#*}"
    set -f; set -- $line; set +f
    [ $# -eq 0 ] && continue
    [ $# -eq 2 ] || { bad_list; return 1; }
    case "$1" in
      net)  valid_net "$2" || { bad_list; return 1; } ;;
      host) valid_host "$2" || { bad_list; return 1; } ;;
      *)    bad_list; return 1 ;;
    esac
    key="$1:$(printf '%s' "$2" | tr 'A-F' 'a-f')"
    case "$seen" in *" $key "*) bad_list; return 1 ;; esac
    seen="$seen$key "
    if [ "$1" = "$want" ]; then out="$out$2"$'\n'; n=$((n + 1)); fi
  done <"$TARGETS"
  [ "$n" -gt 0 ] || { bad_list; return 1; }
  printf '%s' "$out"
}

render_rules() {
  local nets list ifs="" i
  nets="$(read_targets net)" || return 1
  list="$(printf '%s\n' "$nets" | paste -sd, - | sed 's/,/, /g')"
  i=0
  while [ "$i" -le "$UTUN_MAX" ]; do ifs="$ifs utun$i"; i=$((i + 1)); done
  cat <<EOF
# svoy-vpn-killswitch: сгенерировано mac-killswitch.sh из killswitch-targets.conf, руками не править.
table <$TABLE> const { $list }
# Маячок для проверки без sudo (status): соединение к 127.0.0.1:$CANARY_PORT
# не проходит, только пока эти правила загружены и pf включён.
block return out quick on lo0 proto tcp from any to 127.0.0.1 port $CANARY_PORT
# К Anthropic/Claude - только через туннель. no state: состояние не «переплывает»
# на Wi-Fi, если туннель пропал посреди соединения.
pass out quick on {$ifs } from any to <$TABLE> no state
block return out quick from any to <$TABLE>
EOF
}

# ---------- маячок: работает без root, к Anthropic не ходит ----------
probe() {   # печатает on | off | unknown
  /usr/bin/python3 -I -B - "$CANARY_PORT" 2>/dev/null <<'PY' || echo unknown
import socket, sys
port = int(sys.argv[1])
import time
for attempt in range(3):          # порт мог на миг занять другой вызов status
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        srv.bind(('127.0.0.1', port))
        srv.listen(1)
        break
    except OSError:
        srv.close(); time.sleep(0.2)
else:
    print('unknown'); sys.exit(0)
cli = socket.socket()
cli.settimeout(0.5)
try:
    cli.connect(('127.0.0.1', port))
    print('off')          # соединение прошло: правил нет или pf выключен
except OSError:
    print('on')           # pf оборвал соединение: наши правила действуют
finally:
    cli.close(); srv.close()
PY
}

# ---------- pf (всё ниже - только под root) ----------
ensure_run_dir() {   # своя папка: не симлинк, владелец root, права 700
  if [ ! -e "$RUN_DIR" ] && [ ! -L "$RUN_DIR" ]; then
    mkdir -m 700 "$RUN_DIR" || die "не создать $RUN_DIR"
  fi
  [ -d "$RUN_DIR" ] && [ ! -L "$RUN_DIR" ] || die "$RUN_DIR - не папка (подмена?), не трогаю"
  [ "$(stat -f '%Su %Lp' "$RUN_DIR")" = "root 700" ] || die "$RUN_DIR чужая или открытая, не трогаю"
}

lock() {     # замок от одновременных запусков; чужой мёртвый замок снимаем
  local i=0 pid
  ensure_run_dir
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    pid="$(tr -cd '0-9' <"$LOCK_DIR/pid" 2>/dev/null)"
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then rm -rf "$LOCK_DIR"; continue; fi
    i=$((i + 1))
    [ "$i" -lt 180 ] || die "занято другим запуском (замок $LOCK_DIR)"
    sleep 1
  done
  printf '%s\n' "$$" >"$LOCK_DIR/pid"
  trap unlock EXIT
}
unlock() { rm -rf "$LOCK_DIR"; trap - EXIT; }

# Именно фильтр-точка (строка начинается с anchor), а не scrub-anchor/nat-anchor.
anchor_point_present() { pfctl -sr 2>/dev/null | grep -q '^anchor "com.apple/\*"'; }

ensure_anchor_point() {
  anchor_point_present && return 0
  if [ -n "$(pfctl -sr 2>/dev/null)" ]; then
    die "в главных правилах pf нет точки com.apple/* - их заменила другая программа. Ничего не трогаю."
  fi
  # Главные правила пусты (так бывает, если системная загрузка pf ещё не прошла).
  # Грузим системный /etc/pf.conf - ровно то, что macOS делает при старте.
  grep -q '^anchor "com.apple/\*"' /etc/pf.conf || die "/etc/pf.conf без точки com.apple/* - не трогаю"
  pfctl -q -f /etc/pf.conf 2>/dev/null || die "не удалось загрузить /etc/pf.conf"
  anchor_point_present || die "точка com.apple/* так и не появилась"
}

pf_enabled() { pfctl -s info 2>/dev/null | grep -q '^Status: Enabled'; }
anchor_rules() { pfctl -a "$ANCHOR" -sr 2>/dev/null | grep -c . ; }
table_size() { pfctl -a "$ANCHOR" -t "$TABLE" -T show 2>/dev/null | grep -c . ; }

do_on() {
  local tmp out token old expect
  tmp="$(mktemp "$RUN_DIR/rules.XXXXXX")" || die "mktemp"
  render_rules >"$tmp" || { rm -f "$tmp"; die "правила не собраны - проверь killswitch-targets.conf"; }
  expect="$(read_targets net | grep -c .)"
  ensure_anchor_point
  # Правила и таблица грузятся одним файлом: либо всё, либо ничего.
  if ! pfctl -q -a "$ANCHOR" -f "$tmp"; then rm -f "$tmp"; die "pf не принял правила"; fi
  rm -f "$tmp"
  # Включаем pf «по ссылке» (-E): так он не выключится, когда его отпустит кто-то другой,
  # и наш off не выключит pf тем, кому он нужен. Сначала берём новую ссылку, потом отпускаем старую.
  out="$(pfctl -E 2>&1)"
  token="$(printf '%s\n' "$out" | sed -n 's/^Token : *\([0-9][0-9]*\).*/\1/p' | head -1)"
  [ -n "$token" ] || die "pf не выдал подтверждение включения"
  if [ -s "$TOKEN_FILE" ]; then
    old="$(tr -cd '0-9' <"$TOKEN_FILE")"
    [ -n "$old" ] && [ "$old" != "$token" ] && pfctl -X "$old" >/dev/null 2>&1
  fi
  (umask 077; printf '%s\n' "$token" >"$TOKEN_FILE")
  rm -f "$DISABLED_FLAG" || die "не снять отметку off"
  pf_enabled || die "pf не включился"
  [ "$(anchor_rules)" -ge 3 ] || die "правила не видны в якоре $ANCHOR"
  [ "$(table_size)" -eq "$expect" ] || die "в таблице $(table_size) адресов вместо $expect"
  stamp "Блокировка ВКЛЮЧЕНА: $expect адресов Anthropic/Claude - только через VPN."
}

do_off() {
  local tok
  # Только наши правила и таблица; чужие правила и соединения не трогаем.
  pfctl -q -a "$ANCHOR" -F rules 2>/dev/null || die "не снять правила рубильника"
  pfctl -q -a "$ANCHOR" -F Tables 2>/dev/null || die "не очистить таблицу рубильника"
  if [ -s "$TOKEN_FILE" ]; then
    tok="$(tr -cd '0-9' <"$TOKEN_FILE")"
    [ -n "$tok" ] && pfctl -X "$tok" >/dev/null 2>&1
    rm -f "$TOKEN_FILE"
  fi
  if [ -d "$INSTALL_DIR" ]; then
    : >"$DISABLED_FLAG" || die "не сохранить отметку off"
  fi
  stamp "Блокировка ВЫКЛЮЧЕНА. Claude снова может ходить мимо VPN."
}

dir_is_safe() {   # владелец root, никто кроме root не пишет
  local s
  s="$(stat -f '%Su %Lp' "$1" 2>/dev/null)" || return 1
  [ "${s%% *}" = root ] || return 1
  [ $(( 8#${s#* } & 8#022 )) -eq 0 ]
}

render_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array>
<string>/bin/bash</string><string>$INSTALL_DIR/mac-killswitch.sh</string><string>boot</string>
</array>
<key>RunAtLoad</key><true/>
</dict></plist>
EOF
}

safe_install_paths() {
  local d
  for d in / /Library "/Library/Application Support" /Library/LaunchDaemons; do
    [ ! -L "$d" ] && dir_is_safe "$d" || die "небезопасная папка: $d"
  done
  for d in "$INSTALL_DIR" "$INSTALL_DIR/mac-killswitch.sh" "$INSTALL_DIR/killswitch-targets.conf" "$SERVER_FILE" "$DISABLED_FLAG" "$PLIST"; do
    [ ! -L "$d" ] || die "вместо файла или папки ссылка: $d"
    if [ -e "$d" ]; then dir_is_safe "$d" || die "чужой или открытый на запись путь: $d"; fi
  done
}

do_install() {
  local tmp
  [ "$HERE" != "$INSTALL_DIR" ] || die "install запускай из исходной папки скилла"
  render_rules >/dev/null || die "список адресов с ошибкой - не ставлю"
  safe_install_paths
  tmp="$(mktemp "$RUN_DIR/plist.XXXXXX")" || die "не создать временный plist"
  render_plist >"$tmp" || die "не собрать plist"
  plutil -lint -s "$tmp" || { rm -f "$tmp"; die "ошибка в plist"; }
  # launchd runs only the root-owned installed copy.
  install -d -o root -g wheel -m 755 "$INSTALL_DIR" || die "не создать папку установки"
  install -o root -g wheel -m 755 "$SELF" "$INSTALL_DIR/mac-killswitch.sh" || die "не сохранить скрипт"
  install -o root -g wheel -m 644 "$TARGETS" "$INSTALL_DIR/killswitch-targets.conf" || die "не сохранить список"
  printf '%s\n' "$SERVER_IP" >"$SERVER_FILE" || die "не сохранить адрес сервера"
  chown root:wheel "$SERVER_FILE" && chmod 644 "$SERVER_FILE" || die "не защитить адрес сервера"
  install -o root -g wheel -m 644 "$tmp" "$PLIST" || die "не сохранить plist"
  rm -f "$tmp"
  TARGETS="$INSTALL_DIR/killswitch-targets.conf"
  do_on
  launchctl bootout "system/$LABEL" >/dev/null 2>&1 || :
  launchctl bootstrap system "$PLIST" || die "не включить автозапуск"
  say "Автозапуск: установлен. После перезагрузки блокировка включится сама."
}

do_uninstall() {
  launchctl bootout "system/$LABEL" >/dev/null 2>&1
  rm -f "$PLIST"
  do_off
  rm -rf "$INSTALL_DIR"
  say "Автозапуск убран, копия в $INSTALL_DIR удалена."
}

do_boot() {   # замок берём только на время включения, не на ожидание
  local i=0
  if [ -f "$DISABLED_FLAG" ]; then stamp "Выключено командой off - при загрузке не включаю."; return 0; fi
  # Системная служба com.apple.pfctl тоже грузит /etc/pf.conf при старте - ждём её до 2 минут.
  while ! anchor_point_present && [ "$i" -lt 120 ]; do sleep 1; i=$((i + 1)); done
  lock
  if [ ! -f "$DISABLED_FLAG" ]; then load_server; do_on; fi
  unlock
  # Если кто-то перезагрузил правила pf сразу после нас - включаем ещё раз (но не после off).
  sleep 30
  lock
  if [ ! -f "$DISABLED_FLAG" ] && { [ "$(anchor_rules)" -lt 3 ] || ! pf_enabled; }; then
    stamp "Правила пропали после загрузки - включаю повторно."; load_server; do_on
  fi
  unlock
}

do_status() {
  local p
  p="$(probe)"
  case "$p" in
    on)  say "Блокировка: ВКЛЮЧЕНА - Claude ходит только через VPN." ;;
    off) say "Блокировка: ВЫКЛЮЧЕНА - если VPN упадёт, Claude пойдёт с твоего настоящего адреса." ;;
    *)   say "Блокировка: не удалось проверить (проверь Python 3 и порт $CANARY_PORT)." ;;
  esac
  if [ -f "$PLIST" ]; then say "Автозапуск: установлен."; else say "Автозапуск: не установлен."; fi
  if [ "$(id -u)" = 0 ]; then
    if pf_enabled; then say "pf: включён"; else say "pf: выключен"; fi
    say "Правил в якоре $ANCHOR: $(anchor_rules); адресов в таблице: $(table_size)"
    if [ -f "$DISABLED_FLAG" ]; then say "Отметка «выключено командой off»: есть (после перезагрузки не включится)"; fi
  else
    say "(подробности pf - с sudo: sudo bash \"$SELF\" status)"
  fi
}

do_check() {   # без root, только DNS: все ли адреса сервисов Claude покрыты списком
  need_python
  local nets hosts
  nets="$(read_targets net)" || exit 1
  hosts="$(read_targets host)" || exit 1
  /usr/bin/python3 -I -B - "$nets" "$hosts" <<'PY'
import ipaddress, socket, sys
nets = [ipaddress.ip_network(n, strict=False) for n in sys.argv[1].split()]
bad = 0
for host in sys.argv[2].split():
    try:
        addrs = sorted({ai[4][0] for ai in socket.getaddrinfo(host, 443, proto=socket.IPPROTO_TCP)})
    except OSError as e:
        bad += 1
        print('  ?    {:32} не удалось найти адрес ({})'.format(host, e.__class__.__name__)); continue
    for a in addrs:
        ip = ipaddress.ip_address(a.split('%')[0])
        ok = any(ip in n for n in nets)
        bad += not ok
        print('  {}  {:32} {}'.format('ok  ' if ok else 'НЕТ!', host, a))
print('\nВсе адреса покрыты.' if not bad else
      '\n{} проблем: адрес не покрыт или DNS недоступен. Непокрытые адреса добавь строкой net в killswitch-targets.conf и переустанови.'.format(bad))
sys.exit(1 if bad else 0)
PY
}

do_test() (
  [ "$(id -u)" != 0 ] || die "test запускай без sudo"
  need_python
  command -v pfctl >/dev/null 2>&1 || die "test нужен Mac с pfctl"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/svoy-vpn-ks-test.XXXXXX")" || die "не создать папку теста"
  trap 'rm -rf "$tmp"' EXIT
  bash -n "$SELF" || exit 1
  render_plist >"$tmp/daemon.plist"
  plutil -lint -s "$tmp/daemon.plist" || exit 1
  # A fictional test server is supplied explicitly; no saved configuration is read.
  bash "$SELF" rules --server 8.8.8.8 >"$tmp/rules.pf" || exit 1
  pfctl -q -a "$ANCHOR" -nf "$tmp/rules.pf" 2>"$tmp/pf.err" || {
    say "ОШИБКА: pfctl -n отверг правила"; return 1;
  }
  pfctl -a "$ANCHOR" -nvf "$tmp/rules.pf" >"$tmp/parsed" 2>"$tmp/pf.err" || exit 1
  /usr/bin/python3 -I -B - "$SELF" "$tmp" "$TABLE" "$INSTALL_DIR" "$LABEL" <<'PY'
import os, pathlib, plistlib, subprocess, sys
script, temp, table, install_dir, label = sys.argv[1:]
temp = pathlib.Path(temp)
with (temp/'daemon.plist').open('rb') as f:
    plist = plistlib.load(f)
assert plist == {'Label': label, 'ProgramArguments': ['/bin/bash', install_dir+'/mac-killswitch.sh', 'boot'], 'RunAtLoad': True}
parsed = (temp/'parsed').read_text().splitlines()
expected_rules = ['block return out quick on lo0 inet proto tcp from any to 127.0.0.1 port = 47998']
expected_rules += ['pass out quick on utun%d from any to <%s> no state' % (i, table) for i in range(64)]
expected_rules += [f'block return out quick from any to <{table}>']
# quick uses the first matching rule: a block before tunnel passes would break VPN.
assert parsed[1:] == expected_rules, 'Неверный порядок или состав правил pf'
assert parsed[0].startswith('table <'+table+'>')
assert '160.79.104.0/21' in parsed[0] and '2600:1901:0:b25e::' in parsed[0]
env = os.environ.copy()
env.pop('SVOY_VPN_KS_TARGETS', None)
def run(*args, targets=None):
    local_env = env.copy()
    if targets is not None:
        path = temp/'targets.conf'; path.write_text(targets)
        local_env['SVOY_VPN_KS_TARGETS'] = str(path)
    return subprocess.run(['/bin/bash', script, *args], capture_output=True, text=True, env=local_env)
for line in ['net 0.0.0.0/0', 'net 10.0.0.0/8', 'net 192.168.0.0/24', 'net 8.8.0.0/16',
             'net 8.8.8.8', 'net 198.18.0.1', 'net 127.0.0.1', 'net 160.79.0.0/8',
             'net 1.2.3.4 } pass all', 'net 1.2.3.4;', 'net 300.1.1.1', 'net 1.2.3',
             'net fe80::/10', 'net ::1', 'net 2607:6bc0::/16', 'net *', 'foo 1.2.3.4',
             'host evil;rm', 'host ../x', 'net 1.2.3.4/33', 'net 1.2.3.4/',
             'net 1.2.3.0/24/8', 'net 2607:6bc0::/', 'net 2607::::1', 'net 2607:1',
             'net 2607:6bc0::/129', 'net 160.79.104.0/21', 'net 1.2.3.4.', 'net 01.2.3.4']:
    r = run('rules', '--server', '8.8.8.8', targets='net 160.79.104.0/21\n'+line+'\n')
    assert r.returncode != 0 and not r.stdout, line
r = run('rules', '--server', '8.8.8.8', targets='# пусто\n')
assert r.returncode != 0 and not r.stdout
r = run('rules', '--server', '8.8.8.8', targets='net 1.2.3.4 # комментарий\nnet 2a00:1450::/32\n\n')
assert r.returncode == 0 and '{ 1.2.3.4, 2a00:1450::/32 }' in r.stdout
for command in ['on', 'off', 'uninstall', 'boot', 'install']:
    args = [command] + (['--server', '8.8.8.8'] if command == 'install' else [])
    r = run(*args)
    assert r.returncode == 1 and 'нужен sudo' in r.stderr, command
r = run('probe')
assert r.returncode == 0 and r.stdout.strip() in {'on', 'off', 'unknown'}
r = run('status')
assert r.returncode == 0 and r.stdout.startswith('Блокировка: ') and '\nАвтозапуск: ' in r.stdout
print('✅ Синтаксис, plist, порядок правил pfctl -n, кривые списки, status/probe и отказ без sudo.')
PY
)

cmd="${1:-status}"
[ "$#" -eq 0 ] || shift
case "$cmd" in
  install) server_args "$@"; render_rules >/dev/null || exit 1 ;;
  rules|check)
    if [ "$#" -gt 0 ]; then server_args "$@"
    elif [ -e "$SERVER_FILE" ]; then load_server; fi ;;
  *) [ "$#" -eq 0 ] || { say "ОШИБКА: лишние аргументы" >&2; exit 2; } ;;
esac
case "$cmd" in
  status)    do_status ;;
  probe)     probe ;;
  rules)     render_rules || exit 1 ;;
  check)     do_check ;;
  test)      do_test ;;
  on|off|install|uninstall|boot)
    need_root "$cmd"
    [ "$(uname -s)" = Darwin ] || die "рубильник работает только на Mac"
    if [ "$cmd" = boot ]; then
      TARGETS="$INSTALL_DIR/killswitch-targets.conf"; do_boot
    else
      lock
      case "$cmd" in
        on) load_server; TARGETS="$INSTALL_DIR/killswitch-targets.conf"; do_on ;;
        off) safe_install_paths; do_off ;;
        install) do_install ;;
        uninstall) safe_install_paths; do_uninstall ;;
      esac
    fi ;;
  *) say "Команды: status | probe | rules | check | test | on | off | install --server IP | uninstall | boot"; exit 2 ;;
esac
