#!/usr/bin/env bash
# Offline checks; compatible with the stock macOS Bash 3.2.
set -uo pipefail
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
FAILED=0
report() {
  if "$@" >/dev/null 2>&1; then printf '✅ %s\n' "$LABEL";
  else printf '❌ %s\n' "$LABEL"; FAILED=$((FAILED + 1)); fi
}
LABEL='Синтаксис серверного скрипта'; report bash -n "$SELF_DIR/server-setup.sh"
LABEL='Синтаксис selftest'; report bash -n "$0"
LABEL='Синтаксис рубильника Mac'; report bash -n "$SELF_DIR/mac-killswitch.sh"
if command -v shellcheck >/dev/null 2>&1; then
  LABEL='ShellCheck'; report shellcheck -x "$SELF_DIR/server-setup.sh" "$SELF_DIR/mac-killswitch.sh" "$0"
else
  printf '✅ ShellCheck: необязательная проверка пропущена - не установлен\n'
fi
if ! command -v python3 >/dev/null 2>&1 || [ ! -f "$SELF_DIR/server-setup.sh" ]; then
  printf '❌ Для проверки нужны python3 и server-setup.sh\n'; exit 1
fi
WORK_TEST="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK_TEST"' EXIT
# shellcheck source=server-setup.sh
SVOY_VPN_SELFTEST=1 source "$SELF_DIR/server-setup.sh"
init_defaults
fixture() {
  ENV_KEYS=(); ENV_VALUES=()
  env_put SERVER_IP 192.0.2.10
  env_put COUNTRY DE
  env_put REALITY_TARGET www.samsung.com
  env_put REALITY_PRIVATE_KEY AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
  env_put REALITY_PUBLIC_KEY BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
  env_put REALITY_SHORT_ID 0123456789abcdef
  env_put DEVICES phone,laptop,work-pc
  env_put SHARED_SERVER no
  env_put SEND_THROUGH yes
  env_put UUID_phone 11111111-1111-4111-8111-111111111111
  env_put UUID_laptop 22222222-2222-4222-8222-222222222222
  env_put UUID_work-pc 33333333-3333-4333-8333-333333333333
}
fixture
LABEL='Выдуманные настройки проходят проверку'; report validate_env
save_env "$WORK_TEST/settings"
LABEL='Сборка JSON'; report render_config server "$WORK_TEST/settings" "$WORK_TEST/server.json"
LABEL='Валидный JSON'; report python3 -m json.tool "$WORK_TEST/server.json"
LABEL='Все четыре закрепления IPv4, устройства и access: none'
report python3 - "$WORK_TEST/server.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
assert c['log']['access'] == 'none'
assert c['dns']['queryStrategy'] == 'UseIPv4'
assert c['outbounds'][0]['sendThrough'] == '192.0.2.10'
assert c['outbounds'][0]['streamSettings']['sockopt']['domainStrategy'] == 'UseIPv4'
assert {'type':'field','ip':['::/0'],'outboundTag':'block'} in c['routing']['rules']
assert [x['email'] for x in c['inbounds'][0]['settings']['clients']] == ['phone','laptop','work-pc']
PY
env_put SEND_THROUGH no
save_env "$WORK_TEST/settings"
render_config server "$WORK_TEST/settings" "$WORK_TEST/nat.json"
LABEL='За NAT убирается только sendThrough'
report python3 - "$WORK_TEST/server.json" "$WORK_TEST/nat.json" <<'PY'
import json, sys
before, after = [json.load(open(p)) for p in sys.argv[1:]]
del before['outbounds'][0]['sendThrough']
assert before == after
PY
LABEL='Временный клиент: SOCKS только на loopback, нужный IP и Reality'
render_config client "$WORK_TEST/settings" "$WORK_TEST/client.json"
report python3 - "$WORK_TEST/client.json" <<'PY'
import json, sys
c=json.load(open(sys.argv[1]))
assert c['inbounds'][0]['listen']=='127.0.0.1'
assert c['inbounds'][0]['port']==10808
assert c['outbounds'][0]['settings']['vnext'][0]['address']=='192.0.2.10'
assert c['outbounds'][0]['streamSettings']['realitySettings']['serverName']=='www.samsung.com'
PY
write_link phone "$WORK_TEST/link.txt"
LABEL='Ссылка точно соответствует шаблону'
report python3 - "$WORK_TEST/link.txt" <<'PY'
import sys
expected='vless://11111111-1111-4111-8111-111111111111@192.0.2.10:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.samsung.com&fp=chrome&pbk=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB&sid=0123456789abcdef&type=tcp#Svoy-VPN-DE-phone\n'
assert open(sys.argv[1]).read()==expected
PY
reject_env() { ! (load_env "$WORK_TEST/bad") >/dev/null 2>&1; }
for bad in 'UNKNOWN=value' 'COUNTRY=$(id)' 'COUNTRY=DE;id' 'COUNTRY=D E' 'COUNTRY' 'COUNTRY=DE=US'; do
  printf '%s\n' "$bad" >"$WORK_TEST/bad"
  LABEL='Парсер отвергает опасную/неизвестную запись'; report reject_env
done
printf 'COUNTRY=DE\nCOUNTRY=US\n' >"$WORK_TEST/bad"
LABEL='Парсер отвергает дубли ключей'; report reject_env
LABEL='Парсер сохраняет UUID имени с дефисом'
report bash -c 'SVOY_VPN_SELFTEST=1 source "$1"; init_defaults; load_env "$2"; env_get UUID_work-pc; [[ "$VALUE" == 33333333-3333-4333-8333-333333333333 ]]' _ "$SELF_DIR/server-setup.sh" "$WORK_TEST/settings"
reject_devices() { ! (validate_devices "$1") >/dev/null 2>&1; }
for bad in '' 'Phone' '-phone' 'a_b' 'phone,,laptop' 'phone,' 'phone,phone' '../phone' 'a b' 'abcdefghijklmnopqrstuvwxyz123456'; do
  LABEL='Плохое имя или список устройств отвергается'; report reject_devices "$bad"
done
LABEL='Имена с цифрами и дефисами принимаются'; report validate_devices 'phone,work-pc,2'
fixture
save_env "$WORK_TEST/before"
load_env "$WORK_TEST/before"
save_env "$WORK_TEST/after"
LABEL='Повторное чтение сохраняет настройки'; report cmp -s "$WORK_TEST/before" "$WORK_TEST/after"
env_put DEVICES laptop,work-pc
prune_devices
save_env "$WORK_TEST/after"
render_config server "$WORK_TEST/after" "$WORK_TEST/pruned.json"
LABEL='Удалённое устройство исчезает, UUID оставшихся сохраняются'
report python3 - "$WORK_TEST/pruned.json" "$WORK_TEST/after" <<'PY'
import json, sys
clients=json.load(open(sys.argv[1]))['inbounds'][0]['settings']['clients']
assert [c['email'] for c in clients]==['laptop','work-pc']
assert clients[0]['id']=='22222222-2222-4222-8222-222222222222'
assert 'UUID_phone=' not in open(sys.argv[2]).read()
PY

LABEL='Файлы настроек, JSON и ссылок имеют права 600'
report python3 - "$WORK_TEST/settings" "$WORK_TEST/server.json" "$WORK_TEST/link.txt" <<'PYMODE'
import os, stat, sys
assert all(stat.S_IMODE(os.stat(p).st_mode)==0o600 for p in sys.argv[1:])
PYMODE
# Real functions run in a child shell; all fixtures are invented and all output is captured.
fixture
save_env "$WORK_TEST/fixture"
LABEL='Повторный setup сохраняет ключи и UUID; добавление создаёт только недостающее'
report bash -e -c '
SVOY_VPN_SELFTEST=1 source "$1"; init_defaults
WORK="$2/repeat"; mkdir -p "$WORK"; chmod 700 "$WORK"
DATA_DIR="$WORK"; ENV_FILE="$2/fixture"
load_env "$ENV_FILE"
OBSERVED_IP=192.0.2.10; OBSERVED_COUNTRY=DE; SHARED_SERVER=no; SEND_THROUGH=yes
XRAY="$WORK/xray-fake"
printf "#!/bin/sh\n[ \"\$1\" = uuid ] || exit 1\nprintf \"44444444-4444-4444-8444-444444444444\\\\n\"\n" >"$XRAY"
chmod +x "$XRAY"
prepare_secrets >"$WORK/output" 2>&1
cmp -s "$WORK/settings.pending" "$ENV_FILE"
[ ! -s "$WORK/output" ]
ARG_DEVICES=phone,work-pc,tablet
prepare_secrets >>"$WORK/output" 2>&1
[ ! -s "$WORK/output" ]
python3 - "$WORK/settings.pending" "$ENV_FILE" <<"PYREPEAT"
import sys
read=lambda p: dict(line.rstrip().split("=",1) for line in open(p))
a,b=map(read,sys.argv[1:])
assert a["DEVICES"]=="phone,work-pc,tablet"
assert "UUID_laptop" not in a
assert a["UUID_tablet"]=="44444444-4444-4444-8444-444444444444"
for k in ["UUID_phone","UUID_work-pc","REALITY_PRIVATE_KEY","REALITY_PUBLIC_KEY","REALITY_SHORT_ID"]:
    assert a[k]==b[k]
assert b["DEVICES"]=="phone,laptop,work-pc" # staging did not change active settings
PYREPEAT
' _ "$SELF_DIR/server-setup.sh" "$WORK_TEST"
LABEL='Рендер и запись ссылок не выводят секреты в stdout/stderr'
report bash -e -c '
SVOY_VPN_SELFTEST=1 source "$1"; init_defaults
{ load_env "$2/fixture"; validate_env; save_env "$2/silent-settings";
  render_config server "$2/silent-settings" "$2/silent.json";
  write_link phone "$2/silent-link"; } >"$2/output" 2>&1
[ ! -s "$2/output" ]
' _ "$SELF_DIR/server-setup.sh" "$WORK_TEST"
LABEL='Неверные аргументы возвращают код 2'
report bash -c '
SVOY_VPN_SELFTEST=1 source "$1"; init_defaults
for args in "" "unknown" "setup --devices" "setup --devices bad_name" "check --runs 0" "check --runs 1000" "check --target example.com" "setup --runs 2" "setup --target a..com"; do
  (parse_args $args) >/dev/null 2>&1; [ "$?" -eq 2 ] || exit 1
done
parse_args check --runs 10
' _ "$SELF_DIR/server-setup.sh"
LABEL='Чужой 443 возвращает код 3; общий TCP-сервер определяется'
report bash -e -c '
SVOY_VPN_SELFTEST=1 source "$1"; init_defaults
listener_records() { printf "22|sshd|public\n443|nginx|public\n"; }
set +e; (inspect_listeners) >/dev/null 2>&1; rc=$?; set -e
[ "$rc" -eq 3 ]
listener_records() { printf "22|sshd|public\n443|xray|public\n3000|node|public\n3000|node|public\n5432|postgres|local\n"; }
inspect_listeners >/dev/null
[ "$SHARED_SERVER" = yes ] && [ "${#PUBLIC_PORTS[@]}" -eq 1 ] && [ "${PUBLIC_PORTS[0]}" = 3000 ]
listener_records() { printf "22|sshd|public\n443|xray|public\n"; }
inspect_listeners >/dev/null
[ "$SHARED_SERVER" = no ]
' _ "$SELF_DIR/server-setup.sh"
LABEL='Активный UFW получает только разрешения 22 и 443'
report bash -e -c '
SVOY_VPN_SELFTEST=1 source "$1"; init_defaults
CALLS="$2/ufw-calls"
ufw() { if [ "$1" = status ]; then printf "Status: active\n"; else printf "%s\n" "$*" >>"$CALLS"; fi; }
configure_firewall >/dev/null
printf "allow 22/tcp\nallow 443/tcp\n" >"$2/ufw-expected"
cmp -s "$CALLS" "$2/ufw-expected"
' _ "$SELF_DIR/server-setup.sh" "$WORK_TEST"
LABEL='Несовпадение имени сертификата отвергается даже при exit 0 OpenSSL'
report bash -e -c '
SVOY_VPN_SELFTEST=1 source "$1"; init_defaults
openssl() { printf "Hostname www.samsung.com does NOT match certificate\n"; return 0; }
if certificate_matches unused www.samsung.com; then exit 1; fi
openssl() { printf "Hostname www.samsung.com does match certificate\n"; return 0; }
certificate_matches unused www.samsung.com
' _ "$SELF_DIR/server-setup.sh"

LABEL='Откат сохраняет прежние конфиг и настройки при сбое службы'
report bash -e -c '
SVOY_VPN_SELFTEST=1 source "$1"; init_defaults
WORK="$2/rollback"; DATA_DIR="$WORK/data"; ENV_FILE="$DATA_DIR/settings"
mkdir -p "$WORK/config" "$DATA_DIR"
load_env "$2/fixture"; save_env "$WORK/settings.pending"; save_env "$ENV_FILE"
render_config server "$WORK/settings.pending" "$WORK/config/config.json"
cp "$WORK/config/config.json" "$WORK/original.json"
XRAY=true
install() {
  local args=()
  while [ "$#" -gt 0 ]; do
    case "$1" in -o|-g) shift 2 ;; *) args[${#args[@]}]="$1"; shift ;; esac
  done
  command install "${args[@]}"
}
activate_xray() { return 1; }
systemctl() { return 0; }
set +e; (apply_config "$WORK/config") >"$WORK/result" 2>&1; rc=$?; set -e
[ "$rc" -eq 1 ]
cmp -s "$WORK/original.json" "$WORK/config/config.json"
cmp -s "$2/fixture" "$ENV_FILE"
env_put REALITY_TARGET www.example.com; save_env "$WORK/settings.pending"
set +e; (apply_config "$WORK/config") >"$WORK/result" 2>&1; rc=$?; set -e
[ "$rc" -eq 1 ]
cmp -s "$WORK/original.json" "$WORK/config/config.json"
cmp -s "$2/fixture" "$ENV_FILE"
' _ "$SELF_DIR/server-setup.sh" "$WORK_TEST"
LABEL='Файлы исключённых устройств удаляются, новые остаются закрытыми'
report bash -e -c '
SVOY_VPN_SELFTEST=1 source "$1"; init_defaults
umask 077
WORK="$2/links-case"; DATA_DIR="$WORK/data"; mkdir -p "$DATA_DIR/links"
load_env "$2/fixture"; env_put DEVICES phone
printf old >"$DATA_DIR/links/laptop.txt"; printf old >"$DATA_DIR/links/laptop.png"
qrencode() { cat >/dev/null; printf fixture-image >"$2"; }
write_links >"$WORK/result" 2>&1
[ ! -e "$DATA_DIR/links/laptop.txt" ] && [ ! -e "$DATA_DIR/links/laptop.png" ]
python3 - "$DATA_DIR/links" "$WORK/result" <<"PYLINKS"
from pathlib import Path
import stat,sys
p=Path(sys.argv[1]); output=Path(sys.argv[2]).read_text()
assert sorted(x.name for x in p.iterdir())==["phone.png","phone.txt"]
assert all(stat.S_IMODE(x.stat().st_mode)==0o600 for x in p.iterdir())
assert "vless://" not in output and "11111111-1111-4111-8111-111111111111" not in output
PYLINKS
' _ "$SELF_DIR/server-setup.sh" "$WORK_TEST"
LABEL='SELFTEST-режим только объявляет функции'
report bash -e -c '
unset DATA_DIR WORK
SVOY_VPN_SELFTEST=1 source "$1"
[ -z "${DATA_DIR+x}" ] && [ -z "${WORK+x}" ]
declare -F main >/dev/null
' _ "$SELF_DIR/server-setup.sh"
LABEL='Рубильник: аргументы install, защита сервера и полный список сетей'
report python3 - "$SELF_DIR" <<'PY'
from pathlib import Path
import ipaddress, os, subprocess, sys
scripts=Path(sys.argv[1]); ks=scripts/'mac-killswitch.sh'
def run(*args):
    return subprocess.run(['/bin/bash', str(ks), *args], capture_output=True, text=True)
for args in [(), ('--server',), ('--other', '8.8.8.8'), ('--server', '8.8.8.8', 'extra')]:
    r=run('install', *args)
    assert r.returncode == 2 and 'install --server' in r.stderr
for ip in ['1.2.3', '256.1.1.1', '8.8.8.8.', '08.8.8.8', '8.8.8.8/32',
           '8.8.8.8;id', '::1', '127.0.0.1', '10.1.2.3', '172.16.0.1', '192.168.1.1',
           '169.254.1.1', '100.64.0.1', '198.18.0.1', '192.0.2.10', '224.0.0.1', '0.0.0.0']:
    r=run('install', '--server', ip)
    assert r.returncode == 2 and 'публичный IPv4' in r.stderr, ip
if os.geteuid() != 0:
    r=run('install', '--server', '8.8.8.8')
    assert r.returncode == 1 and 'нужен sudo' in r.stderr
else:
    raise AssertionError('selftest рубильника нужно запускать без sudo')
r=run('rules', '--server', '8.8.8.8')
assert r.returncode == 0, r.stderr
table=next(line for line in r.stdout.splitlines() if line.startswith('table <svpn_claude>'))
nets=[line.split('#')[0].split()[1] for line in (scripts/'killswitch-targets.conf').read_text().splitlines()
      if line.split('#')[0].split()[:1] == ['net']]
assert {n.strip() for n in table.split('{')[1].split('}')[0].split(',')} == set(nets)
assert all(ipaddress.ip_address('8.8.8.8') not in ipaddress.ip_network(n) for n in nets)
assert '8.8.8.8' not in r.stdout
assert '2600:1901:0:b25e::' in nets
# Refuse a server inside the blocking table before root or any installation writes.
r=run('install', '--server', '160.79.104.10')
assert r.returncode != 0 and 'спис' in r.stderr
r=run('rules', '--server', '160.79.104.10')
assert r.returncode != 0 and not r.stdout
PY
if command -v pfctl >/dev/null 2>&1 || [ -x /sbin/pfctl ]; then
  LABEL='Рубильник: test без sudo, настоящий pfctl -n'; report bash "$SELF_DIR/mac-killswitch.sh" test
else
  printf '✅ Рубильник test: пропущено - pfctl отсутствует (нужен Mac)\n'
fi
[ "$FAILED" -eq 0 ]
