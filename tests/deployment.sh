#!/usr/bin/env bash
# Exercise failure paths without root or live services.
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."
# shellcheck source=scripts/install-foreign.sh
source scripts/install-foreign.sh

test_dir=$(mktemp -d)
trap 'rm -r -- "$test_dir"' EXIT
LOG=$test_dir/test.log
exec 3>&1

expect_failure() {
  local wanted=$1 output
  shift
  if output=$("$@" 3>&1 2>&1); then
    printf 'expected failure: %s\n' "$wanted" >&2
    exit 1
  fi
  if [[ $output != *"$wanted"* ]]; then
    printf 'unexpected failure: %s\n' "$output" >&2
    exit 1
  fi
}

apply_defaults
RU_PUBLIC_IP=192.0.2.10
FOREIGN_PUBLIC_IP=198.51.100.10
REALITY_SNI=www.example.org
SSH_PORT=22
printf -v pubkey '%043d=' 0
cat >"$test_dir/ru-handoff.env" <<EOF
BELKA_ROLE=ru
RU_PUBLIC_IP=$RU_PUBLIC_IP
RU_TUNNEL_IP=$RU_TUNNEL_IP
RU_PUBLIC_KEY=$pubkey
EOF
cat >"$test_dir/foreign-handoff.env" <<EOF
BELKA_ROLE=foreign
FOREIGN_PUBLIC_IP=$FOREIGN_PUBLIC_IP
RU_PUBLIC_IP=$RU_PUBLIC_IP
AWG_PORT=$AWG_PORT
TUNNEL_NET=$TUNNEL_NET
FOREIGN_TUNNEL_IP=$FOREIGN_TUNNEL_IP
RU_TUNNEL_IP=$RU_TUNNEL_IP
SOCKS_PORT=$SOCKS_PORT
AWG_MTU=1280
FOREIGN_PUBLIC_KEY=$pubkey
AWG_JC=4
AWG_JMIN=40
AWG_JMAX=200
AWG_S1=15
AWG_S2=18
AWG_H1=1
AWG_H2=2
AWG_H3=3
AWG_H4=4
REALITY_SNI=example.org
EOF
load_checked_handoff "$test_dir/ru-handoff.env" ru foreign.env
load_checked_handoff "$test_dir/foreign-handoff.env" foreign ru.env
[[ $AWG_MTU == 1280 && $REALITY_SNI != example.org ]]
RU_PUBLIC_IP=192.0.2.20 expect_failure 'RU_PUBLIC_IP in foreign.env' \
  load_checked_handoff "$test_dir/ru-handoff.env" ru foreign.env
RU_PUBLIC_IP=192.0.2.20 expect_failure 'RU_PUBLIC_IP in ru.env' \
  load_checked_handoff "$test_dir/foreign-handoff.env" foreign ru.env
FOREIGN_PUBLIC_IP=198.51.100.20 expect_failure 'FOREIGN_PUBLIC_IP in ru.env' \
  load_checked_handoff "$test_dir/foreign-handoff.env" foreign ru.env

printf 'SSH_PORT=22\r\n' >"$test_dir/env"
expect_failure 'must use LF and UTF-8 without BOM' load_env_file "$test_dir/env"
printf '\xEF\xBB\xBFSSH_PORT=22\n' >"$test_dir/env"
expect_failure 'must use LF and UTF-8 without BOM' load_env_file "$test_dir/env"

ip() { printf '%s\n' "$mock_routes"; }
validate_tunnel_net
mock_routes=$'default via 192.0.2.1 dev eth0\n172.16.0.0/24 dev awg0' check_tunnel_conflict
mock_routes='172.16.0.0/16 dev eth0' expect_failure 'overlaps an existing route' check_tunnel_conflict
mock_routes='local 172.16.0.5 dev eth0 table local' expect_failure 'overlaps an existing route' check_tunnel_conflict

ss() { printf '%s\n' "$mock_listener"; }
systemctl() {
  case "$1" in
    is-active) [[ $* == *ssh.socket ]] ;;
    show) printf '%s\n' "$mock_listen_property" ;;
  esac
}
mock_listener='LISTEN 0 128 *:22 *:* users:(("sshd",pid=1,fd=3))' check_ssh_listener
mock_listener='LISTEN 0 128 *:22 *:* users:(("systemd",pid=1,fd=3))' \
  mock_listen_property='[::]:22 (Stream)' check_ssh_listener
mock_listener='LISTEN 0 128 127.0.0.1:22 *:* users:(("sshd",pid=1,fd=3))' \
  expect_failure 'no external sshd or ssh.socket listener' check_ssh_listener
mock_listener='LISTEN 0 128 *:22 *:* users:(("other",pid=1,fd=3))' \
  expect_failure 'no external sshd or ssh.socket listener' check_ssh_listener

(
  AWG_DIR=$test_dir
  XRAY_CONFIG=$test_dir/unrelated.json
  XRAY_AWG_DROPIN=$test_dir/dropin.conf
  ENABLE_UFW=0
  ip() {
    [[ $1 == -4 ]] || return 1
    printf 'default via 192.0.2.1 dev eth0\n'
  }
  systemctl() { return 1; }
  ss() {
    if [[ ${*: -1} == "sport = :$SOCKS_PORT" ]]; then
      printf '%s\n' "$mock_listener"
    fi
  }
  mock_listener='LISTEN 0 128 127.0.0.1:1080 *:* users:(("other",pid=1,fd=3))' preflight_foreign
  mock_listener='LISTEN 0 128 0.0.0.0:1080 *:* users:(("other",pid=1,fd=3))' \
    expect_failure 'already in use on the FOREIGN tunnel bind address' preflight_foreign
  printf '[Interface]\n' >"$AWG_DIR/awg0.conf"
  expect_failure 'does not match a Belka configuration' preflight_foreign
  rm -f "$AWG_DIR/awg0.conf"
  printf '{}\n' >"$XRAY_CONFIG"
  expect_failure 'Xray installation is not managed by Belka' preflight_foreign
)

firewall=$test_dir/firewall
mkdir "$firewall"
cat >"$firewall/ufw-added" <<'EOF'
ufw limit 22/tcp
ufw allow from 192.0.2.10 to any port 443 proto udp comment 'belka-vpn-tunnel'
ufw allow from 192.0.2.30 to any port 22 proto tcp
EOF
cat >"$firewall/current" <<'EOF'
ufw limit 22/tcp
ufw allow from 192.0.2.20 to any port 443 proto udp comment 'belka-vpn-tunnel'
ufw allow from 192.0.2.30 to any port 22 proto tcp
EOF
printf '%s\n' 'Status: active' >"$firewall/ufw-status"
printf '%s\n' 'DEFAULT_INPUT_POLICY="DROP"' 'DEFAULT_OUTPUT_POLICY="ACCEPT"' >"$firewall/ufw-defaults"
ufw() {
  if [[ $* == 'show added' ]]; then
    cat "$firewall/current"
  else
    printf '%s\n' "$*" >>"$firewall/actions"
  fi
}
restore_foreign_firewall "$firewall"
grep -Fxq 'allow from 192.0.2.10 to any port 443 proto udp comment belka-vpn-tunnel' "$firewall/actions"
grep -Fxq -- '--force delete allow from 192.0.2.20 to any port 443 proto udp' "$firewall/actions"
grep -Fxq -- '--force default deny incoming' "$firewall/actions"
if grep -Fq '192.0.2.30' "$firewall/actions"; then
  exit 1
fi

# Simulate a failed reconfiguration after overwriting the AWG and Xray state.
if (
  BELKA_CONFIG_DIR=$test_dir/state
  XRAY_CONFIG=$test_dir/xray.json
  HE_UNIT=$test_dir/he.service
  ENABLE_UFW=0
  foreign_state_files=("$test_dir/awg0.conf" "$XRAY_CONFIG" "$HE_UNIT")
  install() { mkdir -p -- "${@: -1}"; }
  systemctl() {
    case "$1 $*" in
      *belka-he-ipv6*) return 1 ;;
      *) return 0 ;;
    esac
  }
  xray_socks_endpoint() { printf '%s\t%s\n' "$FOREIGN_TUNNEL_IP" "$SOCKS_PORT"; }
  xray_socks_ready() { return 0; }
  restart_xray_ready() { [[ $(<"$XRAY_CONFIG") == previous ]]; }
  printf previous >"$XRAY_CONFIG"
  printf previous >"$test_dir/awg0.conf"
  backup_foreign
  printf changed >"$XRAY_CONFIG"
  printf changed >"$test_dir/awg0.conf"
  exit 17
); then
  exit 1
else
  test "$?" -eq 17
fi
[[ $(<"$test_dir/xray.json") == previous && $(<"$test_dir/awg0.conf") == previous ]]
printf '%s\n' 'Deployment checks passed'
