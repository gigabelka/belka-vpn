#!/usr/bin/env bash
# verify.sh — end-to-end checks for belka-vpn.
#
# On RU:  bash scripts/verify.sh
# On FOREIGN:  bash scripts/verify.sh --role foreign
#
# Exit code 0 only when there are no FAIL results.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
. "$SCRIPT_DIR/lib.sh"

TARGET_ROLE=ru
GOOGLE_ONLY=0
EXPECT_COUNTRY=""
EXPECT_EGRESS=""
while (( $# )); do
  case "$1" in
    --role) TARGET_ROLE=$2; shift 2 ;;
    --google-only) GOOGLE_ONLY=1; shift ;;
    --expect-country)
      EXPECT_COUNTRY=${2:-}
      [[ -n $EXPECT_COUNTRY ]] || { echo "--expect-country requires a value" >&2; exit 2; }
      EXPECT_COUNTRY=${EXPECT_COUNTRY,,}
      shift 2 ;;
    --expect-egress)
      EXPECT_EGRESS=${2:-}
      [[ -n $EXPECT_EGRESS ]] || { echo "--expect-egress requires a value" >&2; exit 2; }
      shift 2 ;;
    -h|--help)
      echo "Usage: verify.sh [--role ru|foreign] [--expect-egress IP] [--google-only [--expect-country CC]]"
      exit 0
      ;;
    *) echo "unknown argument: $1" >&2; exit 1 ;;
  esac
done
if [[ -n $EXPECT_COUNTRY && $GOOGLE_ONLY != 1 ]]; then
  echo "--expect-country requires --google-only" >&2
  exit 2
fi
if [[ -n $EXPECT_COUNTRY && ! $EXPECT_COUNTRY =~ ^[a-z]{2}$ ]]; then
  echo "--expect-country must be a two-letter country code" >&2
  exit 2
fi
if (( GOOGLE_ONLY )) && [[ -n $EXPECT_EGRESS ]]; then
  echo "--expect-egress requires the full verification run" >&2
  exit 2
fi

belka_init verify
need_root
case "$TARGET_ROLE" in
  ru) ENV_FILE=${ENV_FILE:-/etc/belka-vpn/ru.env} ;;
  foreign) ENV_FILE=${ENV_FILE:-/etc/belka-vpn/foreign.env} ;;
  *) die "role must be ru or foreign" ;;
esac
load_env_file "$ENV_FILE" || warn "env file not found: $ENV_FILE"
apply_defaults

if [[ $TARGET_ROLE == ru ]]; then
  if [[ -r $BELKA_CONFIG_DIR/foreign-handoff.env ]]; then
    load_checked_handoff "$BELKA_CONFIG_DIR/foreign-handoff.env" foreign "$ENV_FILE"
  elif [[ -r /root/belka-foreign-handoff.env ]]; then
    load_checked_handoff /root/belka-foreign-handoff.env foreign "$ENV_FILE"
  else
    warn "FOREIGN handoff not found; using env defaults for the tunnel endpoints"
  fi
elif [[ -r $BELKA_CONFIG_DIR/ru-handoff.env ]]; then
  load_checked_handoff "$BELKA_CONFIG_DIR/ru-handoff.env" ru "$ENV_FILE"
fi
if [[ $TARGET_ROLE == foreign ]]; then
  validate_flags ENABLE_UFW GOOGLE_IPV6_EGRESS
fi

STRICT_EGRESS=0
if [[ -n $EXPECT_EGRESS ]] && ! ipv4_to_int "$EXPECT_EGRESS" >/dev/null 2>&1; then
  die "--expect-egress is not a valid IPv4 address: $EXPECT_EGRESS"
fi
if [[ -n $EXPECT_EGRESS ]]; then
  STRICT_EGRESS=1
elif [[ $TARGET_ROLE == ru ]]; then
  EXPECT_EGRESS=${FOREIGN_PUBLIC_IP:-}
fi

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); log PASS "$*"; }
bad() { FAIL=$((FAIL + 1)); log FAIL "$*"; }

check_socks_egress() {
  local actual
  if ! actual=$(socks_egress_ipv4); then
    bad "SOCKS IPv4 egress check failed"
  elif [[ -z $EXPECT_EGRESS || $actual == "$EXPECT_EGRESS" ]]; then
    ok "SOCKS IPv4 egress is $actual"
  elif (( STRICT_EGRESS )); then
    bad "SOCKS IPv4 egress is $actual, expected $EXPECT_EGRESS"
  else
    warn "SOCKS IPv4 egress is $actual, default expectation $EXPECT_EGRESS (secondary egress or NAT? use --expect-egress)"
  fi
}

# Probes Google's own geo database through the FOREIGN SOCKS, which also
# exercises Xray's direct outbound and its sendThrough source address.
google_only_check() {
  local country
  country=$(google_country --socks5-hostname "${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}")
  case "$country" in
    "") bad "could not read Google's country for the FOREIGN exit (x-country)" ;;
    ru) bad "Google geolocates the FOREIGN exit as RU" ;;
    *)
      if [[ -n $EXPECT_COUNTRY && $country != "$EXPECT_COUNTRY" ]]; then
        bad "Google sees the FOREIGN exit as ${country}, expected ${EXPECT_COUNTRY}"
      else
        ok "Google sees the FOREIGN exit as ${country}"
      fi
      ;;
  esac
}

if (( GOOGLE_ONLY )); then
  google_only_check
  log INFO "result: PASS=${PASS} FAIL=${FAIL}"
  (( FAIL == 0 )) || exit 1
  exit 0
fi

check_awg() {
  if systemctl is-active -q awg-quick@awg0; then
    ok "awg-quick@awg0 is active"
  else
    bad "awg-quick@awg0 is not active"
    return
  fi

  local hs age rx
  hs=$(awg show awg0 latest-handshakes 2>/dev/null | awk 'NR==1{print $2}' || true)
  hs=${hs:-0}
  age=$(( $(date +%s) - hs ))
  if (( hs > 0 && age < 180 )); then
    ok "AmneziaWG handshake ${age}s ago"
  else
    bad "AmneziaWG handshake missing/stale (${age}s)"
  fi

  rx=$(awg show awg0 transfer 2>/dev/null | awk 'NR==1{print $2}' || true)
  if (( ${rx:-0} > 0 )); then
    ok "AmneziaWG RX ${rx} bytes"
  else
    bad "no RX traffic on awg0"
  fi
}

check_hiddify_routing() {
  local cfg=/opt/hiddify-manager/generated/xray.json
  [[ -d /opt/hiddify-manager ]] || return 0
  if [[ ! -r $cfg ]]; then
    bad "Hiddify xray config not found: $cfg (apply the panel and rerun verify)"
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1; then
    bad "jq not found; cannot verify Hiddify routing"
    return 0
  fi
  if ! jq -e . "$cfg" >/dev/null 2>&1; then
    bad "Hiddify generated xray config is not valid JSON"
    return 0
  fi

  # Hiddify 14.x writes SOCKS endpoints as settings.address/port and tags them socks-<id>;
  # older layouts use settings.servers[0]. Support both.
  local socks_count socks_tags tags_json tag domain_count google_count google_full_count telegram_count
  local ai_count domain_idx telegram_idx rutracker_cc_count rutracker_wiki_count no_sniff_tags
  local openai_count chatgpt_count openai_geo_count vless_count
  socks_count=$(jq --arg ip "$FOREIGN_TUNNEL_IP" --arg port "$SOCKS_PORT" '
    [.outbounds[]?
     | select(.protocol == "socks")
     | select((.settings.address // (.settings.servers // [])[0].address // "") == $ip)
     | select(((.settings.port // (.settings.servers // [])[0].port // "") | tostring) == $port)
    ] | length' "$cfg")
  socks_tags=$(jq -r --arg ip "$FOREIGN_TUNNEL_IP" --arg port "$SOCKS_PORT" '
    .outbounds[]?
    | select(.protocol == "socks")
    | select((.settings.address // (.settings.servers // [])[0].address // "") == $ip)
    | select(((.settings.port // (.settings.servers // [])[0].port // "") | tostring) == $port)
    | .tag // empty' "$cfg")
  tags_json=$(printf '%s\n' "$socks_tags" | jq -R . | jq -s 'map(select(length > 0))')

  # FOREIGN-Domains, FOREIGN-Google-IP and FOREIGN-Telegram-IP.
  if (( socks_count >= 3 )); then
    ok "Hiddify has ${socks_count} SOCKS outbound(s) to ${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}"
  else
    bad "Hiddify has ${socks_count} SOCKS outbound(s) to ${FOREIGN_TUNNEL_IP}:${SOCKS_PORT} (expected 3)"
  fi

  while IFS= read -r tag; do
    [[ -n $tag ]] || continue
    if jq -e --arg t "$tag" '
        [.routing.rules[]?
         | select(.outboundTag == $t)
         | select((((.domain // []) | length) > 0) or (((.ip // []) | length) > 0))
        ] | length > 0' "$cfg" >/dev/null 2>&1; then
      ok "Hiddify routing rule for outbound ${tag}"
    else
      bad "Hiddify has no routing rule for outbound ${tag}"
    fi
  done <<< "$socks_tags"

  domain_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | select(((.domain // []) | length) > 0)
    ] | length' "$cfg")
  if (( domain_count > 0 )); then
    ok "Hiddify routes domain/geosite lists to a SOCKS outbound"
  else
    bad "Hiddify has no domain/geosite rule pointing to a SOCKS outbound"
  fi

  # Google coverage guards Gemini/YouTube: accept the subdomain-matching forms
  # Hiddify emits for a bare site entry plus the geosite tag. An exact
  # full:google.com match does not cover gemini.google.com and friends.
  google_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | (.domain // [])[]
     | select(. == "google.com" or . == "domain:google.com"
              or . == "geosite:google")] | length' "$cfg")
  google_full_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | (.domain // [])[]
     | select(. == "full:google.com")] | length' "$cfg")
  if (( google_count > 0 )); then
    ok "Hiddify routes google.com/geosite:google to a SOCKS outbound"
  elif (( google_full_count > 0 )); then
    warn "Hiddify routes only full:google.com to SOCKS; subdomains (gemini.google.com) are not covered"
  else
    bad "Hiddify routes no google.com/geosite:google rule to a SOCKS outbound"
  fi

  # `.google` (brand TLD), ai.studio and *-unleash.goog are NOT covered by
  # google.com or geosite:google. They must be listed explicitly or come from
  # geosite:google-gemini; otherwise signed-in Gemini can egress Direct with a
  # RU address while the rest goes through FOREIGN (mixed IPs).
  ai_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | (.domain // [])[]
     | select(. == "geosite:google-gemini" or . == "geosite:google-deepmind"
              or . == "ai.studio" or . == "domain:ai.studio" or . == "full:ai.studio"
              or . == "gemini.google" or . == "domain:gemini.google" or . == "full:gemini.google"
              or . == "generativeai.google" or . == "domain:generativeai.google"
              or . == "google.dev" or . == "domain:google.dev")] | length' "$cfg")
  if (( ai_count > 0 )); then
    ok "Hiddify routes Google AI (.google / ai.studio) hosts to a SOCKS outbound"
  else
    warn "Hiddify does not route Google AI hosts (ai.studio, gemini.google, generativeai.google); signed-in Gemini may leave via Direct"
  fi

  # OpenAI/ChatGPT/Codex are listed explicitly. Check the two base hosts
  # separately: only chatgpt.com leaves Codex/API on Direct and vice versa.
  # geosite:openai and the category-ai tags can cover both, but geo files lag.
  openai_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | (.domain // [])[]
     | select(. == "openai.com" or . == "domain:openai.com")] | length' "$cfg")
  chatgpt_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | (.domain // [])[]
     | select(. == "chatgpt.com" or . == "domain:chatgpt.com")] | length' "$cfg")
  openai_geo_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | (.domain // [])[]
     | select(. == "geosite:openai" or . == "geosite:category-ai-chat-!cn"
              or . == "geosite:category-ai-!cn")] | length' "$cfg")
  if (( openai_count > 0 && chatgpt_count > 0 )); then
    ok "Hiddify routes openai.com/chatgpt.com (OpenAI/ChatGPT/Codex) to a SOCKS outbound"
  elif (( openai_geo_count > 0 )); then
    warn "Hiddify routes OpenAI/ChatGPT only via geosite (or geosite plus part of the explicit list); paste the full /root/belka-foreign-domains.txt"
  elif (( openai_count > 0 || chatgpt_count > 0 )); then
    bad "Hiddify routes only part of OpenAI/ChatGPT and has no geosite fallback; paste the full /root/belka-foreign-domains.txt"
  else
    bad "Hiddify routes no openai.com/chatgpt.com (ChatGPT/Codex leave via Direct); full:openai.com does not cover api.openai.com"
  fi

  # Rutracker/Rutor/Instagram are listed explicitly (no geosite tag is assumed),
  # so a missing entry means that service leaves via Direct with a RU IP.
  blocked_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | (.domain // [])[] | sub("^domain:"; "")
     | select(. == "instagram.com" or . == "rutracker.org" or . == "rutor.info")
    ] | unique | length' "$cfg")
  if (( blocked_count >= 3 )); then
    ok "Hiddify routes rutracker.org/rutor.info/instagram.com to a SOCKS outbound"
  elif (( blocked_count > 0 )); then
    warn "Hiddify routes only part of rutracker/rutor/instagram; paste the full /root/belka-foreign-domains.txt"
  else
    bad "Hiddify routes no rutracker/rutor/instagram domains to a SOCKS outbound"
  fi

  # rutracker.org loads its CSS/JS/images from static.rutracker.cc and links the
  # rutracker.wiki wiki; a missing host hangs on Direct and renders unstyled.
  # Check the hosts separately: a combined count would pass with only one of them.
  rutracker_cc_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | (.domain // [])[]
     | select(. == "rutracker.cc" or . == "domain:rutracker.cc")] | length' "$cfg")
  rutracker_wiki_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | (.domain // [])[]
     | select(. == "rutracker.wiki" or . == "domain:rutracker.wiki")] | length' "$cfg")
  if (( rutracker_cc_count > 0 && rutracker_wiki_count > 0 )); then
    ok "Hiddify routes rutracker.cc/rutracker.wiki (rutracker static assets/wiki) to a SOCKS outbound"
  elif (( rutracker_cc_count > 0 || rutracker_wiki_count > 0 )); then
    warn "Hiddify routes only part of rutracker.cc/rutracker.wiki; paste the full /root/belka-foreign-domains.txt"
  else
    warn "Hiddify does not route rutracker.cc/rutracker.wiki; rutracker.org loads slowly without styles/images"
  fi

  telegram_count=$(jq --argjson tags "$tags_json" '
    [.routing.rules[]?
     | select(.outboundTag as $t | ($tags | index($t // "")) != null)
     | select(((.ip // []) | index("geoip:telegram")) != null)
    ] | length' "$cfg")
  if (( telegram_count > 0 )); then
    ok "Hiddify routes geoip:telegram to a SOCKS outbound"
  else
    bad "Hiddify has no geoip:telegram rule pointing to a SOCKS outbound"
  fi

  domain_idx=$(jq --argjson tags "$tags_json" '
    [.routing.rules | to_entries[]?
     | select(.value.outboundTag as $t | ($tags | index($t // "")) != null)
     | select(((.value.domain // []) | length) > 0)
     | .key] | min // -1' "$cfg")
  telegram_idx=$(jq '
    [.routing.rules | to_entries[]?
     | select(((.value.ip // []) | index("geoip:telegram")) != null)
     | .key] | min // -1' "$cfg")
  if [[ $domain_idx != -1 && $telegram_idx != -1 ]] && (( domain_idx < telegram_idx )); then
    ok "Hiddify rule order: domain lists are matched before geoip:telegram"
  else
    bad "Hiddify rule order is wrong: domain lists must be matched before geoip:telegram"
  fi

  # geoip:google is allowed only in its own IP-only rule (FOREIGN-Google-IP)
  # below the domain rule; mixed with domains, IPOnDemand would resolve Google
  # domains through Russian DNS first.
  if jq -e '
      [.routing.rules[]?
       | select(((.domain // []) | length) > 0)
       | ((.domain // [])[]), ((.ip // [])[])
       | select(. == "geoip:google")] | length > 0' "$cfg" >/dev/null 2>&1; then
    bad "Hiddify has geoip:google in a rule with domains (must be its own FOREIGN-Google-IP outbound)"
  fi

  google_ip_idx=$(jq --argjson tags "$tags_json" '
    [.routing.rules | to_entries[]?
     | select(.value.outboundTag as $t | ($tags | index($t // "")) != null)
     | select(((.value.domain // []) | length) == 0)
     | select(((.value.ip // []) | index("geoip:google")) != null)
     | .key] | min // -1' "$cfg")
  if [[ $google_ip_idx == -1 ]]; then
    bad "Hiddify has no geoip:google rule to a SOCKS outbound (FOREIGN-Google-IP); Google connections without a domain leave via Direct"
  elif [[ $domain_idx != -1 ]] && (( domain_idx < google_ip_idx )); then
    ok "Hiddify routes geoip:google to a SOCKS outbound, after the domain lists"
  else
    bad "Hiddify rule order is wrong: domain lists must be matched before geoip:google"
  fi

  # Block with "Domestic sites" ON emits geoip:ru / domain:ru -> blackhole, so
  # Russian sites stop working instead of leaving via Direct.
  if jq -e '
      [.routing.rules[]?
       | select(.outboundTag == "blackhole")
       | ((.ip // [])[]), ((.domain // [])[])
       | select(. == "geoip:ru" or . == "domain:ru" or . == "geosite:category-ru")
      ] | length > 0' "$cfg" >/dev/null 2>&1; then
    bad "Hiddify blocks Russian sites (geoip:ru/domain:ru -> blackhole); turn off Domestic sites on the Block outbound"
  else
    ok "Hiddify does not blackhole Russian sites (Block: Domestic sites OFF)"
  fi

  # Hiddify 14.2 generates the REALITY-termination inbounds without "sniffing"
  # (xray/server/presets/reality_termination.j2), so a connection whose
  # destination arrives as a bare IP cannot match domain rules and leaves via
  # Direct. install-ru.sh overrides that built-in proxy template; every
  # client-facing VLESS inbound must sniff http/tls/quic with routeOnly=false.
  vless_count=$(jq '[.inbounds[]? | select(.protocol == "vless")] | length' "$cfg")
  no_sniff_tags=$(jq -r '
      def sniff_ok:
        ((.sniffing.enabled // false) == true)
        and ((.sniffing.routeOnly // false) == false)
        and (([(.sniffing.destOverride // [])[]
               | select(. == "http" or . == "tls" or . == "quic")]
              | unique | length) == 3);
      [.inbounds[]?
       | select(.protocol == "vless")
       | select(sniff_ok | not)
       | (.tag // "(no tag)")]
      | join(", ")' "$cfg")
  if (( vless_count == 0 )); then
    bad "Hiddify has no VLESS inbounds; the client-facing Reality inbound is missing"
  elif [[ -z $no_sniff_tags ]]; then
    ok "all ${vless_count} Hiddify VLESS inbound(s) sniff http/tls/quic (routeOnly=false)"
  else
    bad "Hiddify VLESS inbound(s) without full sniffing: ${no_sniff_tags}; require enabled http/tls/quic with routeOnly=false (run install-ru.sh)"
  fi
}

# Signed-out probe through FOREIGN: checks the exit IP, not Google account eligibility.
check_gemini() {
  local country code tmp ai_code ai_tmp
  country=$(curl -4 -fsS --max-time 15 --socks5-hostname "${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}" \
    https://ipinfo.io/country 2>/dev/null | tr -d '[:space:]' || true)
  case "$country" in
    "") warn "Gemini: could not determine FOREIGN exit country (ipinfo.io)" ;;
    RU) bad "Gemini: FOREIGN egress geolocates to Russia" ;;
    *)  ok "Gemini: FOREIGN exit country is ${country}" ;;
  esac

  # Gemini enforces Google's own geo database, which can disagree with ipinfo.io.
  local gcountry
  gcountry=$(google_country --socks5-hostname "${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}")
  case "$gcountry" in
    "") warn "Gemini: could not read Google's country for the FOREIGN exit (x-country)" ;;
    ru) warn "Gemini: Google geolocates the FOREIGN exit as RU; signed-in Gemini is blocked (see GOOGLE_IPV6_EGRESS in docs/troubleshooting.md)" ;;
    *)  ok "Gemini: Google sees the FOREIGN exit as ${gcountry}" ;;
  esac

  tmp=$(mktemp)
  code=$(curl -4 -sS -L --compressed --max-time 25 \
    -H 'Accept-Language: ru-RU,ru;q=0.9,en;q=0.8' \
    --socks5-hostname "${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}" \
    -o "$tmp" -w '%{http_code}' \
    'https://gemini.google.com/?hl=ru' 2>/dev/null || true)
  if grep -aEqi 'not available in your country|not available in your region|недоступен в вашей стране|не поддерживается в вашей стране' "$tmp"; then
    warn "Gemini shows a region-block page via FOREIGN (check exit IP x-country and the Google account country)"
  elif [[ $code == 2* || $code == 3* ]]; then
    ok "Gemini via FOREIGN returns ${code} (exit-level check, no region marker)"
  else
    warn "Gemini via FOREIGN returned ${code:-no response}; check manually"
  fi
  rm -f "$tmp"

  # AI Studio is a second Gemini-family host; it exercises the same exit path
  # and a different hostname set (ai.studio, aistudio.google.com).
  ai_tmp=$(mktemp)
  ai_code=$(curl -4 -sS -L --compressed --max-time 25 \
    --socks5-hostname "${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}" \
    -o "$ai_tmp" -w '%{http_code}' \
    'https://aistudio.google.com/' 2>/dev/null || true)
  if grep -aEqi 'not available in your country|not available in your region|недоступен в вашей стране|не поддерживается в вашей стране' "$ai_tmp"; then
    warn "AI Studio shows a region-block page via FOREIGN (check exit IP x-country and the Google account country)"
  elif [[ $ai_code == 2* || $ai_code == 3* ]]; then
    ok "AI Studio via FOREIGN returns ${ai_code}"
  else
    warn "AI Studio via FOREIGN returned ${ai_code:-no response}; check routing and exit IP"
  fi
  rm -f "$ai_tmp"
}

check_foreign() {
  check_awg
  if systemctl is-active -q xray; then
    ok "xray is active"
  else
    bad "xray is not active"
  fi
  local proto sockets endpoint="${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}"
  for proto in tcp udp; do
    local mode=t
    [[ $proto == tcp ]] || mode=u
    if ! sockets=$(ss "-Hln$mode" "sport = :$SOCKS_PORT" | awk '{print $(NF-1)}'); then
      bad "could not read $proto listeners on port $SOCKS_PORT"
    elif [[ $proto == tcp ]] && ! grep -Fxq "$endpoint" <<< "$sockets"; then
      bad "SOCKS does not listen on $endpoint ($proto)"
    elif awk -v endpoint="$endpoint" '
        NF && $1 != endpoint && $1 !~ /^127\./ && $1 !~ /^\[::1\]:/ { exposed=1 }
        END { exit !exposed }' <<< "$sockets"; then
      bad "unexpected non-loopback $proto listener on SOCKS port $SOCKS_PORT"
    elif [[ $proto == tcp ]]; then
      ok "SOCKS listens on $endpoint (TCP) and has no external bind"
    fi
  done
  local xcfg=/usr/local/etc/xray/config.json got
  if ! got=$(jq -er '.outbounds[]? | select(.tag == "direct") | .sendThrough // ""' \
      "$xcfg" 2>/dev/null); then
    bad "could not read direct sendThrough from $xcfg"
  elif [[ $got != "$FOREIGN_EGRESS_IPV4" ]]; then
    bad "Xray direct sendThrough is ${got:-unset}, expected ${FOREIGN_EGRESS_IPV4:-unset}; rerun install-foreign.sh"
  elif [[ -n $FOREIGN_EGRESS_IPV4 ]]; then
    ok "Xray direct outbound uses local source $FOREIGN_EGRESS_IPV4"
  fi
  check_socks_egress
  check_foreign_firewall
  if [[ $GOOGLE_IPV6_EGRESS == 1 ]]; then
    check_google_ipv6
  fi
}

check_foreign_firewall() {
  [[ $ENABLE_UFW == 1 ]] || return 0
  local status added rule desired drift=0
  if ! status=$(LC_ALL=C ufw status 2>/dev/null) \
      || ! grep -Fxq "Status: active" <<< "$status"; then
    bad "ufw is not active (ENABLE_UFW=1)"
    return
  fi
  if [[ -z ${RU_PUBLIC_IP:-} ]] || ! added=$(LC_ALL=C ufw show added 2>/dev/null); then
    bad "could not compare configured UFW rules with the FOREIGN env"
    return
  fi
  desired=$(foreign_ufw_rules)
  while IFS= read -r rule; do
    if ! ufw_rule_present "$added" "$rule"; then
      bad "UFW rule is missing: $rule"
      drift=1
    fi
  done <<< "$desired"
  while IFS= read -r rule; do
    if ! grep -Fxq "$rule" <<< "$desired"; then
      bad "obsolete Belka UFW rule: $rule"
      drift=1
    fi
  done < <(foreign_ufw_managed_rules <<< "$added")
  if (( ! drift )); then
    ok "ufw is active and expected FOREIGN rules are configured"
  fi
}

check_google_ipv6() {
  if [[ -n $HE_SERVER_IPV4 ]]; then
    if systemctl is-active -q belka-he-ipv6; then
      ok "HE IPv6 tunnel (belka-he-ipv6) is active"
    else
      bad "HE IPv6 tunnel (belka-he-ipv6) is not active"
    fi
  fi
  if grep -q . <<< "$(ip -6 route show default 2>/dev/null)"; then
    ok "IPv6 default route present"
  else
    bad "no IPv6 default route: Google traffic (ForceIPv6) will fail"
    return
  fi
  local code country
  code=$(curl -6 -sS -o /dev/null -w '%{http_code}' --max-time 15 \
    https://www.google.com/generate_204 2>/dev/null || true)
  if [[ $code == 204 ]]; then
    ok "Google over IPv6 returns 204"
  else
    bad "Google over IPv6 returns ${code:-no response}"
  fi
  country=$(google_country -6)
  case "$country" in
    "") warn "could not read Google's country for the IPv6 egress" ;;
    ru) warn "Google geolocates the IPv6 egress as RU; Gemini stays blocked" ;;
    *)  ok "Google sees the IPv6 egress as ${country}" ;;
  esac
  if grep -q '"google-v6"' /usr/local/etc/xray/config.json 2>/dev/null; then
    ok "Xray routes Google via outbound google-v6"
  else
    bad "Xray config has no google-v6 outbound (rerun install-foreign.sh)"
  fi
}

check_ru() {
  check_awg
  check_hiddify_routing

  if systemctl is-active -q hiddify-xray; then
    ok "hiddify-xray is active"
  else
    bad "hiddify-xray is not active"
  fi
  if grep -q . <<< "$(ss -Hlnt 'sport = :443' 2>/dev/null)"; then
    ok "TCP/443 is listening"
  else
    bad "TCP/443 is not listening (check the Reality entry point)"
  fi
  if [[ ! -d /opt/hiddify-manager ]]; then
    bad "Hiddify Manager is missing"
  elif ! systemctl is-active -q hiddify-panel; then
    bad "hiddify-panel is not active"
  else
    ok "hiddify-panel is active"
  fi

  if timeout 5 bash -c "</dev/tcp/${FOREIGN_TUNNEL_IP}/${SOCKS_PORT}" 2>/dev/null; then
    ok "SOCKS TCP reachable at ${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}"
  else
    bad "SOCKS TCP unreachable at ${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}"
    return
  fi

  check_socks_egress

  local code
  code=$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 20 \
    --socks5-hostname "${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}" \
    https://www.youtube.com/generate_204 2>/dev/null || true)
  if [[ $code == 204 ]]; then
    ok "YouTube via FOREIGN returns 204"
  else
    bad "YouTube via FOREIGN returns ${code:-no response}"
  fi

  code=$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 20 \
    --socks5-hostname "${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}" \
    https://api.anthropic.com/v1/messages 2>/dev/null || true)
  case "$code" in
    400|401|404|405) ok "Anthropic via FOREIGN returns ${code} (not region-blocked)" ;;
    403) bad "Anthropic returns 403: the exit is still blocked or not FOREIGN" ;;
    *) warn "Anthropic returned ${code:-no response}; check manually" ;;
  esac

  # OpenAI geofences before auth: unauthenticated /v1/models returns 401 from a
  # supported country and 403 (Country, region, ... not supported) from a
  # blocked one. Do not probe chatgpt.com: Cloudflare returns 403/challenge to
  # curl regardless of region and would look like a region block.
  code=$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 20 \
    --socks5-hostname "${FOREIGN_TUNNEL_IP}:${SOCKS_PORT}" \
    https://api.openai.com/v1/models 2>/dev/null || true)
  case "$code" in
    401) ok "OpenAI API via FOREIGN returns 401 (not region-blocked)" ;;
    403) bad "OpenAI API returns 403: the exit is still blocked or not FOREIGN" ;;
    *) warn "OpenAI API returned ${code:-no response}; check manually" ;;
  esac

  check_gemini
}

if [[ $TARGET_ROLE == foreign ]]; then
  check_foreign
else
  check_ru
fi

log INFO "result: PASS=${PASS} FAIL=${FAIL}"
if (( FAIL > 0 )); then
  exit 1
fi
