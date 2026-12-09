#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Guest side of the M2 VM tests (detailed design 9, 19; verification plan
# VT-10 to VT-13, VT-15 to VT-18, VT-20 to VT-38, VT-40 to VT-44, VT-55,
# VT-60 to VT-62, VT-70, VT-71, VT-92, VT-94 and the IPv6 part of VT-80).
# Sources tests/guest/m1.sh for its helpers and the phases of the main configuration; tests/vm.py runs one phase per SSH session. The
# guest is the main configuration with the namespaces, the stand-in and a
# fresh target-check result of the m1 phase network and the phase m2-prep.

# shellcheck source=m1.sh
. "${BASH_SOURCE[0]%/*}/m1.sh"

readonly INSTALLED_LIB=/usr/local/lib/vps-proxy-setup
readonly M2_INPUT="$PRIVATE/m2.input"
readonly TUNING_DROPIN=/etc/systemd/system/x-ui.service.d/90-proxy-vps.conf
# Where the 3X-UI installer downloads the release archive (install.sh v3.11.0,
# install_x-ui: the parent of /usr/local/x-ui).
readonly XUI_ARCHIVE_TMP=/usr/local/x-ui-linux-amd64.tar.gz
readonly FETCH_ITEMS=(fetch.tag fetch.installer fetch.archive fetch.unit fetch.script)
readonly INSTALL_ITEMS=(xui.install xui.version xui.files xui.unit xui.env xui.service xui.ipl tuning.kept
  panel.listen)
readonly PREWRITE_ITEMS=(fresh.version fresh.inbounds fresh.clients fresh.settings target.checked install.result
  api.token)
readonly WRITE_ITEMS=(keys.x25519 keys.short-id write.settings write.reality write.template
  write.clients)
readonly FINISH_ITEMS=(finish.restart finish.sub finish.handoff finish.token finish.record finish.cleanup)
readonly XRAY_CONFIG=/usr/local/x-ui/bin/config.json
readonly HANDOFF=/etc/vps-proxy-setup/handoff
readonly DEPLOY_CONF=/etc/vps-proxy-setup/deploy.conf
readonly TARGET_RECORD=/etc/vps-proxy-setup/target-check/target.example
# The copy of the install result that keeper_start keeps (collect_markers reads it).
readonly RESULT_COPY="$PRIVATE/install-result.env"

# A failure of a driver itself, told apart from the refusal under test (exit 1).
driver_fail() {
  printf 'driver: %s\n' "$*" >&2
  exit 2
}

# deploy_yes NAME CMD...: CMD on a pseudo-terminal, answering yes to the
# confirmation of detailed design 2.5.
deploy_yes() {
  TTY_INPUT=yes capture_tty "$@"
}

# Step 7 deletes the install result. A copy kept while it exists gives the
# leak markers and the token that VT-17 must see refused.
KEEPER_PID=''
keeper_start() {
  rm -f "$RESULT_COPY" "$RESULT_COPY.tmp"
  (
    while :; do
      if [ -s "$XUI_RESULT" ] && cp "$XUI_RESULT" "$RESULT_COPY.tmp" 2>/dev/null; then
        mv -f "$RESULT_COPY.tmp" "$RESULT_COPY"
      fi
      sleep 1
    done
  ) &
  KEEPER_PID=$!
}

keeper_stop() {
  kill "$KEEPER_PID" 2>/dev/null || true
  wait "$KEEPER_PID" 2>/dev/null || true
  rm -f "$RESULT_COPY.tmp"
  [ -s "$RESULT_COPY" ] || fail 'no copy of the install result was kept'
}

# token_http: the HTTP status the install token gets now, on the path that
# step 5 read with it.
token_http() {
  local port base token
  port="$(sed -n 's/^XUI_PANEL_PORT=//p' "$RESULT_COPY")"
  base="$(sed -n 's/^XUI_WEB_BASE_PATH=//p' "$RESULT_COPY")"
  token="$(sed -n 's/^XUI_API_TOKEN=//p' "$RESULT_COPY")"
  {
    printf 'url = "http://127.0.0.1:%s/%s/panel/api/setting/apiTokens"\n' "$port" "${base#/}"
    printf 'header = "Authorization: Bearer %s"\n' "$token"
  } | curl -q -s --noproxy '*' --max-time 30 -o /dev/null -w '%{http_code}' -K - || true
}

# vt17_judge NAME [USERS]: VT-17 after a complete step 7, judged here rather
# than from the tool's items: the install token is refused and has no row; the
# install result and the input file are gone; the handoff is a root 0600 file
# with the panel credentials and the addresses of each user of USERS (comma
# separated, alice,bob by default); the subscription server listens on
# loopback only; deploy.conf holds the keys of detailed design 2.8. Only
# judgments are archived.
vt17_judge() {
  local name="$1" users="${2-alice,bob}" code state uri
  [ ! -e "$XUI_RESULT" ] || fail "$name: the install result is still there"
  [ ! -e "$M2_INPUT" ] || fail "$name: the input file is still there"
  code="$(token_http)"
  [ "$code" = 401 ] || fail "$name: the install token got HTTP $code"
  [ "$(vps_fn port_state 2096)" = loopback ] || fail "$name: the subscription server listens beyond loopback"
  [ "$(stat -c '%F|%u|%a' /etc/vps-proxy-setup)" = 'directory|0|700' ] ||
    fail "$name: /etc/vps-proxy-setup is not a root directory with mode 0700"
  state="$(vps_fn xui_db_state)" || fail "$name: database not readable"
  uri="$(vps_fn xui_db_uri "$state")" || fail "$name: database not readable"
  python3 - "$uri" "$HANDOFF" "$DEPLOY_CONF" "$RESULT_COPY" "$TARGET_RECORD" "$(tool_version)" \
    "$(vps_fn pin_value VPS_PIN_XUI_VERSION)" "$(vps_fn pin_value VPS_PIN_CLOUDFLARED_VERSION)" "$users" \
    >"$phase_dir/$name-vt17.txt" <<'PY' || { cat "$phase_dir/$name-vt17.txt"; fail "$name: VT-17 checks failed"; }
import json, os, re, sqlite3, stat, sys

uri, handoff, conf, result, record, tool, xui, cfd = sys.argv[1:9]
users = sys.argv[9].split(',')
lines, fails = [], []


def check(ok, what):
    lines.append(('PASS ' if ok else 'FAIL ') + what)
    if not ok:
        fails.append(what)


def root_0600(path):
    st = os.lstat(path)
    return stat.S_ISREG(st.st_mode) and st.st_uid == 0 and stat.S_IMODE(st.st_mode) == 0o600


def pairs(path):
    out = {}
    with open(path) as fh:
        for line in fh:
            key, _, value = line.rstrip('\n').partition('=')
            out.setdefault(key, value)
    return out


con = sqlite3.connect(uri, uri=True, timeout=5)
check(con.execute('SELECT count(*) FROM api_tokens').fetchone()[0] == 0, 'database: no API token left')
paths = dict(con.execute("SELECT key, value FROM settings WHERE key IN "
                         "('subPath', 'subClashPath', 'subURI', 'subClashURI')").fetchall())
clients = con.execute('SELECT email, sub_id FROM clients ORDER BY id').fetchall()
con.close()


def url(key, sub_id):
    return 'https://sub.proxy.example/' + paths.get(key, '').strip('/') + '/' + sub_id


res = pairs(result)
check(root_0600(handoff), 'handoff: a root file with mode 0600')
with open(handoff) as fh:
    h = json.load(fh)
p = h.get('panel') or {}
check(set(h) == {'format', 'panel', 'users'} and h['format'] == 1
      and set(p) == {'username', 'password', 'webBasePath', 'port'}, 'handoff: format 1 with the fields of 15.2')
check(p.get('username') == res.get('XUI_USERNAME') and p.get('password') == res.get('XUI_PASSWORD'),
      'handoff: the panel credentials of the install result')
check(p.get('webBasePath') == '/' + res.get('XUI_WEB_BASE_PATH', '').strip('/') + '/'
      and p.get('port') == int(res.get('XUI_PANEL_PORT', '0')), 'handoff: webBasePath and panel port')
want = [{'email': e, 'subscriptionUrl': url('subPath', s), 'mihomoUrl': url('subClashPath', s)} for e, s in clients]
check([e for e, _ in clients] == users and h.get('users') == want,
      "handoff: each user's two addresses under https://<sub_host>/ with the kept paths")
check(all(u.get('subscriptionUrl') == paths.get('subURI', '-') + s and u.get('mihomoUrl') == paths.get('subClashURI', '-') + s
          for u, (_, s) in zip(h.get('users') or [], clients)) and len(h.get('users') or []) == len(clients),
      "handoff: each address is subURI or subClashURI followed by the user's subId (VT-43)")

check(root_0600(conf), 'deploy.conf: a root file with mode 0600')
rec = pairs(conf)
expect = {'tool_version': tool, 'xui_version': xui, 'cloudflared_version': cfd, 'mode': 'deploy',
          'sub_host': 'sub.proxy.example', 'node_ip': '192.0.2.1', 'target': 'target.example',
          'target_check_time': pairs(record).get('time'), 'ipv6_ai_egress': 'off'}
check(set(rec) == set(expect) | {'deployed_at'} and all(rec[k] == v for k, v in expect.items()),
      'deploy.conf: the keys of detailed design 2.8 with the values of this deploy')
check(re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z', rec.get('deployed_at', '')) is not None,
      'deploy.conf: deployed_at in UTC')
print(''.join(line + '\n' for line in lines), end='')
sys.exit(1 if fails else 0)
PY
  log "$name: VT-17 checks passed"
}

# No private scratch directory of the tool is left behind (detailed design 2.6).
expect_no_tmp() {
  [ -z "$(find /tmp -maxdepth 1 -name 'vps-proxy-setup.*' -print -quit)" ] ||
    fail "$1: the tool left a scratch directory in /tmp"
}

# A digest of the same length with every hex digit changed.
other_hex() {
  tr '0-9a-f' '1-9a-f0' <<<"$1"
}

# pin_of PATH: the pinned digest of an installed 3X-UI file.
pin_of() {
  vps_fn xui_pin_lines | awk -v path="$1" '$2 == path { print $1 }'
}

phase_m2_prep() {
  settle
  trust_ca on
  capture m2-target-check "$TOOL" target-check target.example
  expect_rc m2-target-check 0
  write_input "$M2_INPUT"
}

# vt11_case NAME ITEM PIN: deploy with the pinned value PIN changed in a copy of
# pins.sh, bound over the installed one in a private mount namespace. It must
# stop at step 2 with ITEM failing, before any change (VT-11). A changed pin
# stands for a changed download: the comparison is the same.
vt11_case() {
  local name="vt11-$1" item="$2" pin="$3" pins="$PRIVATE/pins-$1.sh"
  [ "$(grep -cF -- "'$pin'" "$INSTALLED_LIB/pins.sh")" = 1 ] || fail "$name: the pin is not in pins.sh once"
  sed "s/'$pin'/'$(other_hex "$pin")'/" "$INSTALLED_LIB/pins.sh" >"$pins"
  chmod 0644 "$pins"
  ! cmp -s "$pins" "$INSTALLED_LIB/pins.sh" || fail "$name: the pin was not changed"
  TTY_INPUT=yes observe "$name" capture_tty "${BOUND[@]}" "$pins" "$INSTALLED_LIB/pins.sh" \
    "$TOOL" deploy --input "$M2_INPUT"
  expect_rc "$name" 1
  expect_clean "$name"
  expect_err "$name" '[x] 第 2 步未完成：主机未改动'
  expect_fails "$name" "$item"
  expect_no_secret "$name"
  expect_no_tmp "$name"
}

phase_vt11() {
  settle
  vt11_case commit fetch.tag "$(vps_fn pin_value VPS_PIN_XUI_COMMIT)"
  vt11_case archive fetch.archive "$(vps_fn pin_value VPS_PIN_XUI_TARBALL_SHA256)"
  vt11_case script fetch.script "$(pin_of /usr/bin/x-ui)"
  vt11_case unit fetch.unit "$(pin_of /etc/systemd/system/x-ui.service)"
}

# VT-33 ④: the main configuration has no usable IPv6, so the preflight of a
# deploy with FR-13 enabled reports ipv6.egress and stops before the
# confirmation, with the state summary unchanged (FR-12).
phase_vt33_preflight() {
  settle
  write_input "$PRIVATE/vt33.input" ipv6_ai_egress=on
  observe vt33-preflight capture_tty "$TOOL" deploy --input "$PRIVATE/vt33.input"
  expect_rc vt33-preflight 1
  expect_clean vt33-preflight
  expect_err vt33-preflight '[x] 预检不通过，主机未改动'
  expect_fails vt33-preflight ipv6.egress
  expect_text vt33-preflight '没有可用的 IPv6 出站前提'
  expect_no_secret vt33-preflight
}

# VT-10, VT-16 and VT-17 through the deploy entry; VT-13 on its output.
phase_vt10() {
  local port tuning out
  settle
  port="$(state_value panel_port)"
  tuning="$(sha256sum <"$TUNING_DROPIN")"
  keeper_start
  deploy_yes vt10 "$TOOL" deploy --input "$M2_INPUT"
  keeper_stop
  collect_markers
  expect_rc vt10 1
  expect_clean vt10
  expect_err vt10 '输入 yes 继续'
  expect_err vt10 '[x] 第 1～7 步完成'
  expect_report vt10 PASS "${PREFLIGHT_PASS[@]}" "${FETCH_ITEMS[@]}" "${INSTALL_ITEMS[@]}" "${PREWRITE_ITEMS[@]}" \
    "${WRITE_ITEMS[@]}" "${FINISH_ITEMS[@]}"
  expect_fails vt10
  expect_no_secret vt10
  expect_no_tmp vt10

  # The expected results of VT-10, judged here rather than from the tool's items.
  out="$(/usr/local/x-ui/x-ui -v)"
  [ "$out" = "$(vps_fn pin_value VPS_PIN_XUI_VERSION)" ] || fail "VT-10: x-ui -v printed $out"
  vps_fn xui_pin_lines | sha256sum -c - >"$phase_dir/vt10-digests.txt" || fail 'VT-10: an installed file differs from its pin'
  ss -Hltn "sport = :$port" >"$phase_dir/vt10-panel-listen.txt"
  [ "$(vps_fn port_state "$port")" = loopback ] || fail 'VT-10: the panel listens beyond loopback'
  [ -z "$(find /etc/fail2ban -name '3x-ipl*' -print -quit 2>/dev/null)" ] || fail 'VT-10: 3x-ipl files exist'
  if fail2ban-client status 2>/dev/null | grep -q '3x-ipl'; then
    fail 'VT-10: the 3x-ipl jail is loaded'
  fi
  [ "$(sha256sum <"$TUNING_DROPIN")" = "$tuning" ] || fail 'VT-10: 90-proxy-vps.conf changed'
  vt17_judge vt10
  vt16_judge vt10 off
  scan_markers
}

# vt16_db NAME IPV6 [USERS]: VT-16 on the read-only database, independent of
# the tool's own items, for the users of USERS (comma separated, alice,bob by
# default). Only judgments and the digest of the shortId are archived.
vt16_db() {
  local name="$1" state uri
  state="$(vps_fn xui_db_state)" || fail "$name: database not readable"
  uri="$(vps_fn xui_db_uri "$state")" || fail "$name: database not readable"
  python3 - "$uri" "$phase_dir/$name-vt16-db.txt" "$phase_dir/$name-sid-digest.txt" "$2" "${3-alice,bob}" \
    "$BUNDLE/share/vps-proxy-setup/clash-rules.yaml" <<'PY'
import hashlib, json, re, sqlite3, sys

uri, out, sid_out, ipv6 = sys.argv[1:5]
with open(sys.argv[6], 'rb') as fh:
    rules_text = fh.read()
target, sub_host, node_ip, users = 'target.example', 'sub.proxy.example', '192.0.2.1', sys.argv[5].split(',')
uuid_re = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
lines, fails = [], []


def check(ok, what):
    lines.append(('PASS ' if ok else 'FAIL ') + what)
    if not ok:
        fails.append(what)


def obj(text):
    try:
        value = json.loads(text or 'null')
    except ValueError:
        return {}
    return value if isinstance(value, dict) else {}


con = sqlite3.connect(uri, uri=True, timeout=5)
con.row_factory = sqlite3.Row
ins = [dict(r) for r in con.execute('SELECT * FROM inbounds ORDER BY id')]
real = [i for i in ins if i['protocol'] == 'vless']
check(len(ins) == 1 and len(real) == 1, f'inbounds: only the vless one ({len(ins)} in all)')
# What deploy writes as the finalRules of direct, and of ai-ipv6 (requirements D48).
final = [{'action': 'block', 'ip': ['geoip:private']}, {'action': 'block', 'ip': ['geoip:cn']}, {'action': 'allow'}]
if real:
    r = real[0]
    rs, rset, rsn = obj(r['stream_settings']), obj(r['settings']), obj(r['sniffing'])
    rr = rs.get('realitySettings') or {}
    check(r['port'] == 443 and r['listen'] == '' and r['enable'] == 1 and r['node_id'] is None,
          'REALITY: 443 on all addresses, enabled, local')
    check(rs.get('network') == 'tcp' and rs.get('security') == 'reality', 'REALITY: tcp with reality')
    check(rr.get('target') == target + ':443' and 'dest' not in rr, 'REALITY: target ' + target + ':443')
    check(rsn == {'enabled': True, 'destOverride': ['http', 'tls', 'quic'], 'metadataOnly': False,
                  'routeOnly': False, 'ipsExcluded': [], 'domainsExcluded': []},
          'REALITY: sniffing http, tls, quic; routeOnly and metadataOnly off; nothing excluded')
    check(rr.get('serverNames') == [target], 'REALITY: serverNames is the target only')
    sids = rr.get('shortIds')
    ok_sid = (isinstance(sids, list) and len(sids) == 1 and isinstance(sids[0], str)
              and re.fullmatch('[0-9a-f]{16}', sids[0]) is not None)
    check(ok_sid, 'REALITY: one shortId of 16 lowercase hex characters')
    if ok_sid:
        with open(sid_out, 'w') as fh:
            fh.write(hashlib.sha256(sids[0].encode()).hexdigest() + '\n')
    rk = rr.get('settings') or {}
    check(bool(rr.get('privateKey')) and bool(rk.get('publicKey')), 'REALITY: key pair present')
    check(rk.get('fingerprint') == 'chrome' and rr.get('xver', 0) == 0, 'REALITY: fingerprint chrome, xver 0')
    check(rset.get('decryption') == 'none' and r['disable_flow'] == 0, 'REALITY: decryption none, flow allowed')
    check(r['share_addr_strategy'] == 'custom' and r['share_addr'] == node_ip and r['exclude_from_sub'] == 0,
          'REALITY: shared as the node IPv4, in the subscription')

    rows = con.execute("SELECT value FROM settings WHERE key = 'xrayTemplateConfig'").fetchall()
    check(len(rows) == 1, 'template: one xrayTemplateConfig')
    t = obj(rows[0][0]) if rows else {}
    rules = (t.get('routing') or {}).get('rules') or []
    # The rules of the default template of 3X-UI v3.11.0 (detailed design 17). Every
    # template save keeps the api rule first (EnsureStatsRouting).
    default = [{'inboundTag': ['api'], 'outboundTag': 'api', 'type': 'field'},
               {'ip': ['geoip:private'], 'outboundTag': 'blocked', 'type': 'field'},
               {'outboundTag': 'blocked', 'protocol': ['bittorrent'], 'type': 'field'}]
    obs = t.get('outbounds') or []
    check([(o.get('settings') or {}).get('finalRules') for o in obs if o.get('tag') == 'direct'] == [final],
          'template: the finalRules of direct block private addresses and geoip:cn, then allow')
    if ipv6 == 'off':
        check(rules == default, 'template: the default rules only, the api rule first')
        check(all(o.get('tag') != 'ai-ipv6' for o in obs), 'template: no ai-ipv6 outbound')
    else:
        # FR-13 (detailed design 4.4, 9.11): the second rule; the outbound
        # appended, with the finalRules of direct; no dns.
        ai_rule = {'type': 'field', 'inboundTag': [r['tag']], 'domain': ['geosite:openai', 'geosite:anthropic'],
                   'outboundTag': 'ai-ipv6'}
        check(rules == default[:1] + [ai_rule] + default[1:],
              'template: the api rule, the FR-13 rule second, then the other default rules')
        ai = {'tag': 'ai-ipv6', 'protocol': 'freedom', 'settings': {'finalRules': final},
              'streamSettings': {'sockopt': {'domainStrategy': 'ForceIPv6v4'}}}
        check(obs[-1:] == [ai] and [o.get('tag') for o in obs].count('ai-ipv6') == 1,
              'template: one ai-ipv6 outbound, last, with the finalRules of direct')
        check('dns' not in t, 'template: no dns')
    check((t.get('routing') or {}).get('domainStrategy', 'AsIs') == 'AsIs', 'template: domainStrategy AsIs')
    check([o.get('tag') for o in t.get('outbounds') or []][:2] == ['direct', 'blocked'],
          'template: direct is the first outbound')

    cl = [dict(c) for c in con.execute('SELECT * FROM clients ORDER BY id')]
    check([c['email'] for c in cl] == users, 'clients: the users of the input, in order')
    check(all(c['flow'] == 'xtls-rprx-vision' and c['limit_ip'] == 0 and c['enable'] == 1 for c in cl),
          'clients: Vision, no IP limit, enabled')
    check(len({c['uuid'] for c in cl}) == len(cl) and all(re.fullmatch(uuid_re, c['uuid'] or '') for c in cl),
          'clients: distinct UUIDs')
    check(len({c['sub_id'] for c in cl}) == len(cl) and all(c['sub_id'] for c in cl),
          'clients: distinct subscription IDs')
    links = [tuple(x) for x in con.execute('SELECT c.email, ci.inbound_id FROM client_inbounds ci '
                                           'JOIN clients c ON c.id = ci.client_id ORDER BY c.id, ci.inbound_id')]
    check(links == [(u, r['id']) for u in users], 'clients: each linked to the REALITY inbound only')

settings = {}
for key, value in con.execute('SELECT key, value FROM settings'):
    settings.setdefault(key, []).append(value)


def one(key):
    values = settings.get(key, [])
    return values[0] if len(values) == 1 else None


expect = {'subEnable': 'true', 'subListen': '127.0.0.1', 'subPort': '2096', 'subDomain': sub_host,
          'subCertFile': '', 'subKeyFile': '', 'subClashEnable': 'true', 'subClashEnableRouting': 'true',
          'subJsonEnable': 'false', 'subInfoNodeEnable': 'false', 'subUpdates': '12',
          'remarkTemplate': '{{INBOUND}}'}
bad = [k for k, v in expect.items() if one(k) != v]
check(not bad, 'settings: the table of solution design 7.5' + (f' (differ: {" ".join(bad)})' if bad else ''))
sp, cp = one('subPath') or '', one('subClashPath') or ''
check(re.fullmatch('/[a-z0-9]{16}/', sp) is not None and re.fullmatch('/[a-z0-9]{16}/', cp) is not None,
      'settings: the random subscription paths are kept')
check(one('subURI') == 'https://' + sub_host + sp and one('subClashURI') == 'https://' + sub_host + cp,
      'settings: subURI and subClashURI hold the paths')
check(one('subClashRules') is not None and one('subClashRules').encode('utf-8') == rules_text,
      "settings: subClashRules is the repository's rule text byte for byte (VT-44)")
con.close()
with open(out, 'w') as fh:
    fh.write(''.join(line + '\n' for line in lines))
print(''.join(line + '\n' for line in lines), end='')
sys.exit(1 if fails else 0)
PY
}

# vt16_config MODE [IPV6]: the configuration 3X-UI generated for Xray against
# the database (detailed design 17). MODE info only counts the users already in
# it; MODE full judges it, with IPV6 on also the FR-13 rule and outbound.
vt16_config() {
  local state uri
  state="$(vps_fn xui_db_state)" && uri="$(vps_fn xui_db_uri "$state")" || return 1
  python3 - "$uri" "$XRAY_CONFIG" "$1" "${2-off}" <<'PY'
import json, sqlite3, sys

uri, path, mode, ipv6 = sys.argv[1:5]
con = sqlite3.connect(uri, uri=True, timeout=5)
con.row_factory = sqlite3.Row
db = {r['protocol']: dict(r) for r in con.execute('SELECT * FROM inbounds')}
tpl = json.loads(con.execute("SELECT value FROM settings WHERE key = 'xrayTemplateConfig'").fetchone()[0])
emails = [r[0] for r in con.execute('SELECT email FROM clients ORDER BY id')]
con.close()
with open(path) as fh:
    cfg = json.load(fh)
by_tag = {i.get('tag'): i for i in cfg.get('inbounds') or []}
real = by_tag.get(db['vless']['tag'])
clients = ((real or {}).get('settings') or {}).get('clients') or []
if mode == 'info':
    print(f'users in the generated configuration: {len(clients)}')
    sys.exit(0)
fails = []


def check(ok, what):
    print(('PASS ' if ok else 'FAIL ') + what)
    if not ok:
        fails.append(what)


check(real is not None and real.get('port') == 443, 'generated: the REALITY inbound on 443')
check(set(by_tag) == {db['vless']['tag'], 'api'}, 'generated: only the REALITY inbound and the api inbound')
check(sorted(c.get('email') for c in clients) == sorted(emails)
      and all(c.get('flow') == 'xtls-rprx-vision' for c in clients), 'generated: every user, with Vision')
rr_db = (json.loads(db['vless']['stream_settings']).get('realitySettings') or {})
rr = ((real or {}).get('streamSettings') or {}).get('realitySettings') or {}
check(all(rr.get(k) == rr_db.get(k) for k in ('target', 'serverNames', 'shortIds', 'privateKey')),
      'generated: REALITY target, serverNames, shortIds and key as in the database')
check((real or {}).get('sniffing') == json.loads(db['vless']['sniffing']),
      'generated: REALITY sniffing as in the database')
n = 2 if ipv6 == 'on' else 1
check(((cfg.get('routing') or {}).get('rules') or [])[:n] == tpl['routing']['rules'][:n],
      'generated: the api rule' + (' and the FR-13 rule' if n == 2 else '') + ' as in the template')
check([o for o in cfg.get('outbounds') or [] if o.get('tag') == 'direct'][:1]
      == [o for o in tpl.get('outbounds') or [] if o.get('tag') == 'direct'][:1],
      'generated: the direct outbound, with its finalRules, as in the template')
if ipv6 == 'on':
    ai = [o for o in cfg.get('outbounds') or [] if o.get('tag') == 'ai-ipv6']
    check(len(ai) == 1 and ai == [o for o in tpl.get('outbounds') or [] if o.get('tag') == 'ai-ipv6'],
          'generated: the ai-ipv6 outbound as in the template')
check([o.get('tag') for o in cfg.get('outbounds') or []][:1] == ['direct'], 'generated: direct first')
sys.exit(1 if fails else 0)
PY
}

# vt16_judge NAME IPV6 [USERS]: the database, then the generated
# configuration. 3X-UI may give new users to the running Xray without
# rewriting the file, and the panel restart of step 7 does not restart Xray
# (SIGHUP, main.go), so the file is judged after a restart of x-ui; the count
# before is kept as evidence.
vt16_judge() {
  local name="$1"
  vt16_db "$name" "$2" "${3-alice,bob}" || fail "$name: VT-16 database checks failed"
  vt16_config info >"$phase_dir/$name-vt16-config-before.txt" 2>&1 || true
  systemctl restart x-ui.service
  wait_xui_stable
  vt16_config full "$2" | tee "$phase_dir/$name-vt16-config.txt" ||
    fail "$name: VT-16 generated configuration checks failed"
}

# The seam of detailed design 19 for VT-12 and VT-13, run through deploy_fn:
# the real steps 2 and 3; the filter over the whole real installer output (the
# credentials come before its last 20 lines) and the end shown; one installed
# file replaced; the real step 4. Exit status 2 means the driver itself failed.
# shellcheck disable=SC2031 # runs inside deploy_fn, where deploy_install sets VPS_INSTALL_LOG
vt12_steps() {
  trap vps_cleanup EXIT
  VPS_PANEL_PORT="$(state_value panel_port)"
  vps_tmp_init
  deploy_prefetch
  deploy_install || { printf 'driver: the installer exited with %s\n' "$?" >&2; exit 2; }
  install -m 0600 "$VPS_INSTALL_LOG" "$PRIVATE/vt12-install.log"
  install_log_filtered >"$PRIVATE/vt13-filtered.txt" || true
  printf '== install_log_tail\n' >&2
  install_log_tail
  printf '== step 4\n' >&2
  python3 -c 'import sys; p = sys.argv[1]; b = bytearray(open(p, "rb").read()); b[-1] ^= 1; open(p, "wb").write(b)' \
    /usr/bin/x-ui
  deploy_verify_install
  printf 'driver: step 4 did not stop\n' >&2
  exit 2
}

phase_vt12() {
  local port i listen_rows raw kept lines
  settle
  port="$(state_value panel_port)"
  capture vt12 deploy_fn vt12_steps
  collect_markers
  expect_rc vt12 1
  expect_clean vt12
  expect_report vt12 PASS "${FETCH_ITEMS[@]}" xui.version
  expect_fails vt12 xui.files
  expect_err vt12 '[x] 第 4 步未完成'
  expect_err vt12 'SR-9'
  if grep -qE '^\[[A-Z]+\] (xui\.unit|panel\.listen) ' "$phase_dir/vt12.out"; then
    fail 'vt12: step 4 went on after the file check'
  fi
  # Nothing written: the panel still listens where the installer left it.
  for i in $(seq 30); do
    listening "$port" && break
    sleep 1
  done
  ss -Hltn "sport = :$port" >"$phase_dir/vt12-panel-listen.txt"
  [ "$(vps_fn port_state "$port")" = exposed ] || fail 'vt12: the panel listen address was changed'
  listen_rows="$(python3 - "file:$XUI_DB?mode=ro" <<'PY'
import sqlite3, sys

con = sqlite3.connect(sys.argv[1], uri=True, timeout=5)
print(con.execute("SELECT COUNT(*) FROM settings WHERE key = 'webListen' AND value <> ''").fetchone()[0])
PY
  )"
  [ "$listen_rows" = 0 ] || fail 'vt12: webListen was written'

  # VT-13 on the real output of the installer: it holds the credentials, the
  # whole of it filtered and the end shown do not. Only counts are archived.
  raw="$(grep -cF -f "$PRIVATE/markers" "$PRIVATE/vt12-install.log" || true)"
  kept="$(grep -cF -f "$PRIVATE/markers" "$PRIVATE/vt13-filtered.txt" || true)"
  lines="$(wc -l <"$PRIVATE/vt13-filtered.txt")"
  printf 'installer output: %s lines with a test secret; filtered: %s lines, %s with a test secret\n' \
    "$raw" "$lines" "$kept" | tee "$phase_dir/vt13-filter.txt"
  [ "$raw" -gt 0 ] || fail 'vt13: the installer output holds none of the credentials; the filter test would prove nothing'
  [ "$kept" = 0 ] || fail 'vt13: the filtered installer output holds a test secret'
  [ "$lines" -gt 0 ] || fail 'vt13: the filter removed every line'
  sed -n '/^== install_log_tail$/,/^== step 4$/p' "$phase_dir/vt12.err" >"$phase_dir/vt13-tail.txt"
  grep -q '^    ' "$phase_dir/vt13-tail.txt" || fail 'vt13: the filtered end of the installer output is empty'
  expect_no_secret vt12
  expect_no_tmp vt12
  scan_markers
}

# VT-13 with a failing installer: the release archive cannot be written where
# the installer downloads it, after its package step (install.sh v3.11.0).
phase_vt13_fail() {
  settle
  install -d -m 0755 "$XUI_ARCHIVE_TMP"
  deploy_yes vt13-fail "$TOOL" deploy --input "$M2_INPUT"
  collect_markers
  expect_rc vt13-fail 1
  expect_clean vt13-fail
  expect_report vt13-fail PASS "${FETCH_ITEMS[@]}"
  expect_fails vt13-fail
  expect_err vt13-fail '[x] 安装器失败'
  expect_err vt13-fail 'Download x-ui'
  expect_err vt13-fail '[x] 第 3 步未完成'
  if grep -qE '^\[[A-Z]+\] xui\.install ' "$phase_dir/vt13-fail.out"; then
    fail 'vt13-fail: the failed installer was reported as finished'
  fi
  expect_no_secret vt13-fail
  expect_no_tmp vt13-fail
  scan_markers
}

# vt15_inject CASE: the change of VT-15, made by the driver through the real
# API with the install token, between steps 4 and 5 (detailed design 19).
# shellcheck disable=SC2031 # runs inside deploy_fn, where the module sets these
vt15_inject() {
  local id
  jq -n '{enable: true, remark: "vt15", listen: "127.0.0.1", port: 8443, protocol: "vless",
    settings: {clients: [], decryption: "none", encryption: "none"},
    streamSettings: {network: "tcp", security: "none"}, sniffing: {enabled: false}}' >"$VPS_TMP/vt15-inbound.json"
  case "$1" in
    inbound)
      api_write POST inbounds/add "$VPS_TMP/vt15-inbound.json" application/json '(.id | type) == "number"' ||
        driver_fail "inbounds/add: $? (HTTP $VPS_API_HTTP)"
      ;;
    client)
      # A user needs an inbound: add both, detach the user, delete the inbound.
      api_write POST inbounds/add "$VPS_TMP/vt15-inbound.json" application/json '(.id | type) == "number"' ||
        driver_fail "inbounds/add: $? (HTTP $VPS_API_HTTP)"
      id="$(jq '.obj.id' "$VPS_API_OUT")"
      jq -n --argjson id "$id" '{client: {email: "vt15", enable: true, limitIp: 0, totalGB: 0, expiryTime: 0,
        tgId: 0}, inboundIds: [$id]}' >"$VPS_TMP/vt15-client.json"
      api_write POST clients/add "$VPS_TMP/vt15-client.json" application/json true ||
        driver_fail "clients/add: $? (HTTP $VPS_API_HTTP)"
      jq -n --argjson id "$id" '{inboundIds: [$id]}' >"$VPS_TMP/vt15-detach.json"
      api_write POST clients/vt15/detach "$VPS_TMP/vt15-detach.json" application/json true ||
        driver_fail "detach: $? (HTTP $VPS_API_HTTP)"
      api_write POST "inbounds/del/$id" '' '' true || driver_fail "inbounds/del: $? (HTTP $VPS_API_HTTP)"
      ;;
    settings)
      api_read POST setting/all 'type == "object"' || driver_fail "setting/all (HTTP $VPS_API_HTTP)"
      jq --argjson view "$VPS_VIEW_KEYS" '.obj | delpaths([$view[] | [.]]) | .subDomain = "other.proxy.example"' \
        "$VPS_API_OUT" >"$VPS_TMP/vt15-settings.json"
      api_write POST setting/update "$VPS_TMP/vt15-settings.json" application/json true ||
        driver_fail "setting/update: $? (HTTP $VPS_API_HTTP)"
      ;;
    *) driver_fail "unknown case $1" ;;
  esac
}

# The driver of VT-15, run through deploy_fn: the real steps 2 to 4, the
# change, database digests with a control pair, then the real step 5, which
# must refuse.
# shellcheck disable=SC2031 # runs inside deploy_fn, where the module sets these
vt15_steps() {
  trap vps_cleanup EXIT
  # The modules are loaded here already; loading them again in vps_fn would
  # redefine their read-only variables and fail.
  vps_fn() { ("$@"); }
  parse_deploy_args --input "$M2_INPUT"
  load_deploy_inputs
  VPS_PANEL_PORT="$(state_value panel_port)"
  vps_tmp_init
  deploy_prefetch
  deploy_install || driver_fail "the installer exited with $?"
  deploy_verify_install
  install_result_read || driver_fail "install result: $VPS_REASON"
  vt15_inject "$1"
  sleep 5
  db_digest "$phase_dir/db-vt15-c1.json"
  sleep 10
  db_digest "$phase_dir/db-vt15-before.json"
  printf '== step 5\n'
  deploy_prewrite
  driver_fail 'step 5 did not stop'
}

# VT-15 CASE ITEM: step 5 refuses with only ITEM failing, before any write and
# without the API reads that can write; the database is unchanged and the
# input and install result are kept.
vt15_case() {
  local name="vt15-$1" db
  settle
  capture "$name" deploy_fn vt15_steps "$1"
  db_digest "$phase_dir/db-vt15-after.json"
  collect_markers
  expect_rc "$name" 1
  expect_clean "$name"
  expect_err "$name" '[x] 第 5 步未完成'
  expect_fails "$name" "$2"
  if sed -n '/^== step 5$/,$p' "$phase_dir/$name.out" | grep -qE '^\[[A-Z]+\] (install\.result|api\.token|keys\.|write\.)'; then
    fail "$name: step 5 went on after the refusal"
  fi
  for db in c1 before after; do
    jq -e '.state == "ro"' "$phase_dir/db-vt15-$db.json" >/dev/null || fail "$name: digest $db not taken read-only"
  done
  dbcmp vt15-before vt15-after vt15-c1 vt15-before || fail "$name: the database changed in step 5"
  [ -s "$XUI_RESULT" ] || fail "$name: the install result is gone"
  [ -s "$M2_INPUT" ] || fail "$name: the input file is gone"
  expect_no_secret "$name"
  expect_no_tmp "$name"
  scan_markers
}

phase_vt15_inbound() { vt15_case inbound fresh.inbounds; }
phase_vt15_client() { vt15_case client fresh.clients; }
phase_vt15_settings() { vt15_case settings fresh.settings; }

# The driver of VT-17 for the token, run through deploy_fn: the whole deploy,
# with the request function replaced so that the response to the token delete
# is lost, after the request was sent (MODE lost) or without sending it (MODE
# unsent) (detailed design 19). The confirmation is answered on stdin.
# shellcheck disable=SC2031,SC2034 # runs inside deploy_fn; the module reads VPS_VERSION
vt17_token() {
  trap vps_cleanup EXIT
  VPS_VERSION="$(tool_version)"
  VT17_MODE="$1"
  eval "vt17_api_call() $(declare -f api_call | sed 1d)"
  # shellcheck disable=SC2329 # replaces the function of the module
  api_call() {
    if [[ "$2" == setting/apiTokens/delete/* ]]; then
      [ "$VT17_MODE" = unsent ] || vt17_api_call "$@" || true
      VPS_API_HTTP=000
      return 1
    fi
    vt17_api_call "$@"
  }
  cmd_deploy --input "$M2_INPUT" <<<yes
}

# A lost response to a delete that took effect: step 7 proves the revocation
# by the refused token and the missing row, and completes.
phase_vt17_lost() {
  local name=vt17-lost
  settle
  keeper_start
  capture "$name" deploy_fn vt17_token lost
  keeper_stop
  collect_markers
  expect_rc "$name" 1
  expect_clean "$name"
  expect_err "$name" '[x] 第 1～7 步完成'
  expect_report "$name" PASS "${WRITE_ITEMS[@]}" "${FINISH_ITEMS[@]}"
  expect_fails "$name"
  vt17_judge "$name"
  expect_no_secret "$name"
  expect_no_tmp "$name"
  scan_markers
}

# A lost response to a delete that never arrived: the token still works, so
# step 7 must not call it revoked; it stops and keeps the install result and
# the input file (detailed design 15.3).
phase_vt17_unsent() {
  local name=vt17-unsent code
  settle
  keeper_start
  capture "$name" deploy_fn vt17_token unsent
  keeper_stop
  collect_markers
  expect_rc "$name" 1
  expect_clean "$name"
  expect_err "$name" '[x] 第 7 步未完成：安装 token 的撤销结果未知'
  expect_report "$name" PASS finish.restart finish.sub finish.handoff
  expect_fails "$name" finish.token
  code="$(token_http)"
  [ "$code" = 200 ] || fail "$name: the install token got HTTP $code; it should still be valid"
  [ -s "$XUI_RESULT" ] || fail "$name: the install result is gone"
  [ -s "$M2_INPUT" ] || fail "$name: the input file is gone"
  [ -s "$HANDOFF" ] || fail "$name: no handoff"
  [ ! -e "$DEPLOY_CONF" ] || fail "$name: deploy.conf was written"
  expect_no_secret "$name"
  expect_no_tmp "$name"
  scan_markers
}

# The driver of VT-18 for users, run through deploy_fn: the whole deploy, with
# the request function replaced so that the second clients/add is refused
# (MODE refused), or is sent and its response lost (MODE lost) (detailed
# design 19). The confirmation is answered on stdin.
# shellcheck disable=SC2031 # runs inside deploy_fn, where the module sets these
vt18_users() {
  trap vps_cleanup EXIT
  VT18_MODE="$1"
  VT18_N=0
  eval "vt18_api_call() $(declare -f api_call | sed 1d)"
  # shellcheck disable=SC2329 # replaces the function of the module
  api_call() {
    if [ "$2" = clients/add ]; then
      VT18_N=$((VT18_N + 1))
      if [ "$VT18_N" -eq 2 ] && [ "$VT18_MODE" = refused ]; then
        VPS_API_OUT="$VPS_TMP/api-response"
        printf '{"success":false,"msg":"vt18","obj":null}\n' >"$VPS_API_OUT"
        VPS_API_HTTP=200
        return 0
      fi
      if [ "$VT18_N" -eq 2 ]; then
        vt18_api_call "$@" || true
        VPS_API_HTTP=000
        return 1
      fi
    fi
    vt18_api_call "$@"
  }
  cmd_deploy --input "$M2_INPUT" <<<yes
}

# vt18_db_users: the users in the database, one per line.
vt18_db_users() {
  local state uri
  state="$(vps_fn xui_db_state)" || fail 'database not readable'
  uri="$(vps_fn xui_db_uri "$state")" || fail 'database not readable'
  python3 - "$uri" <<'PY'
import sqlite3, sys

con = sqlite3.connect(sys.argv[1], uri=True, timeout=5)
for (email,) in con.execute('SELECT email FROM clients ORDER BY id'):
    print(email)
for (protocol,) in con.execute('SELECT protocol FROM inbounds ORDER BY id'):
    print('inbound', protocol)
PY
}

# VT-18 with the second user's request refused or its response lost: the deploy
# stops and says what is written; nothing is undone.
vt18_case() {
  local name="vt18-$1" users
  settle
  capture "$name" deploy_fn vt18_users "$1"
  collect_markers
  expect_rc "$name" 1
  expect_clean "$name"
  expect_err "$name" '[x] 第 6 步未完成'
  expect_err "$name" '已写入：订阅设置、REALITY 入站、Xray 模板、使用者 alice；其后的写入未执行'
  expect_err "$name" "$2"
  expect_fails "$name" write.clients
  users="$(vt18_db_users)"
  printf '%s\n' "$users" >"$phase_dir/$name-db.txt"
  [ "$users" = "$3" ] || fail "$name: the database holds [$(tr '\n' ' ' <<<"$users")]"
  vt16_db "$name-partial" off >/dev/null || true
  expect_no_secret "$name"
  expect_no_tmp "$name"
  scan_markers
}

# VT-18, continued: the documented cleanup (solution design 7.3), after which
# the preflight passes with 90-proxy-vps.conf in place, a new deploy completes
# and the strict verification of vps-tuning passes. Removing
# /etc/vps-proxy-setup also removes the target-check result, so target-check
# runs again against the stand-in, as the preflight asks.
vt18_redeploy() {
  local tuning saved="$PRIVATE/90-proxy-vps.conf"
  tuning="$(sha256sum <"$TUNING_DROPIN")"
  cp -p "$TUNING_DROPIN" "$saved"
  printf 'y\n' | x-ui uninstall >"$phase_dir/vt18-uninstall.txt" 2>&1 || true
  [ ! -e /usr/local/x-ui ] && [ ! -e /etc/x-ui ] || fail 'vt18: x-ui uninstall left 3X-UI behind'
  install -d -m 0755 "${TUNING_DROPIN%/*}"
  cp -p "$saved" "$TUNING_DROPIN"
  rm -rf /etc/vps-proxy-setup
  systemctl daemon-reload
  [ "$(sha256sum <"$TUNING_DROPIN")" = "$tuning" ] || fail 'vt18: 90-proxy-vps.conf was not restored'

  netns_pair vpsns-standin vps-standin0 198.51.100.1 "$STANDIN"
  standin strict
  capture vt18-target-check "$TOOL" target-check target.example
  expect_rc vt18-target-check 0
  write_input "$M2_INPUT"
  # The preflight alone: end of file at the confirmation cancels.
  capture_tty vt18-preflight "$TOOL" deploy --input "$M2_INPUT"
  expect_rc vt18-preflight 1
  expect_err vt18-preflight '[x] 已取消，主机未改动'
  expect_report vt18-preflight PASS "${PREFLIGHT_PASS[@]}"
  expect_fails vt18-preflight

  keeper_start
  deploy_yes vt18-redeploy "$TOOL" deploy --input "$M2_INPUT"
  keeper_stop
  # The secrets of the first deploy stay markers too.
  cp "$PRIVATE/markers" "$PRIVATE/markers-first"
  collect_markers
  sort -u -o "$PRIVATE/markers" "$PRIVATE/markers" "$PRIVATE/markers-first"
  expect_rc vt18-redeploy 1
  expect_clean vt18-redeploy
  expect_err vt18-redeploy '[x] 第 1～7 步完成'
  expect_report vt18-redeploy PASS "${FETCH_ITEMS[@]}" "${INSTALL_ITEMS[@]}" "${PREWRITE_ITEMS[@]}" \
    "${WRITE_ITEMS[@]}" "${FINISH_ITEMS[@]}"
  expect_fails vt18-redeploy
  vt16_db vt18-redeploy off >/dev/null || fail 'vt18-redeploy: VT-16 database checks failed'
  vt17_judge vt18-redeploy
  [ "$(sha256sum <"$TUNING_DROPIN")" = "$tuning" ] || fail 'vt18-redeploy: 90-proxy-vps.conf changed'
  capture vt18-tuning-strict env REQUIRE_PROXY_SERVICE=1 PROXY_SERVICE_UNITS=x-ui.service dvt verify
  expect_rc vt18-tuning-strict 0
  expect_no_secret vt18-redeploy
  expect_no_tmp vt18-redeploy
  scan_markers
}

phase_vt18_refused() {
  vt18_case refused '创建使用者 bob被拒绝' $'alice\ninbound vless'
  vt18_redeploy
}

# A lost response: the user was written, and the deploy says the result is unknown.
phase_vt18_lost() {
  vt18_case lost '创建使用者 bob的结果未知，可能已经写入' $'alice\nbob\ninbound vless'
}

# The drivers of VT-18 for the shortId: the generator replaced by one that
# fails, then by one that prints upper-case hex. Nothing is written before the
# shortId is checked, so the second run starts at step 5 on the same host.
vt18_sid_fail() {
  trap vps_cleanup EXIT
  # shellcheck disable=SC2329 # replaces the function of the module
  new_short_id() { return 1; }
  cmd_deploy --input "$M2_INPUT" <<<yes
}

vt18_sid_upper() {
  trap vps_cleanup EXIT
  # shellcheck disable=SC2329 # replaces the function of the module
  new_short_id() { printf '0123456789ABCDEF\n'; }
  parse_deploy_args --input "$M2_INPUT"
  load_deploy_inputs
  VPS_PANEL_PORT="$(state_value panel_port)"
  vps_tmp_init
  deploy_prewrite
  deploy_write
  driver_fail 'step 6 did not stop'
}

phase_vt18_short_id() {
  local name db
  settle
  for name in vt18-sid-fail vt18-sid-upper; do
    capture "$name" deploy_fn "${name//-/_}"
    collect_markers
    expect_rc "$name" 1
    expect_clean "$name"
    expect_err "$name" '[x] 第 6 步未完成：shortId 生成失败，REALITY 入站未创建。还没有写入业务配置'
    expect_fails "$name" keys.short-id
    db="$(vt18_db_users)"
    [ -z "$db" ] || fail "$name: the database holds [$(tr '\n' ' ' <<<"$db")]"
    expect_no_secret "$name"
    expect_no_tmp "$name"
  done
  scan_markers
}

# --- VT-70 and VT-71 at M2 (detailed design 9.6) ------------------------------

# The panel session of the VT-71 drivers. Step 7 revokes the install token, so
# the drivers log in with the credentials of the handoff file, as the
# administrator would (verification plan 2). At the fixed commit, GET
# <webBasePath>csrf-token starts a session and returns its CSRF token; POST
# <webBasePath>login takes the form fields username and password with that
# token in X-CSRF-Token; the session keeps the token after the login, and the
# API accepts the session cookie, with the token on unsafe methods
# (internal/web/controller/index.go, controller/api.go, session/csrf.go).
# The credentials, webBasePath and token stay in $PRIVATE and reach curl as a
# config on stdin, never as arguments.
readonly PANEL_JAR="$PRIVATE/panel-cookies"
readonly PANEL_OUT="$PRIVATE/panel-response.json"
PANEL_HTTP=000

# panel_request PATH EXTRA_CONFIG [CURL_ARGS...]: one request to the panel on
# loopback in the session; EXTRA_CONFIG, when not empty, is a private file of
# further config lines. Sets PANEL_HTTP; the response is in PANEL_OUT.
panel_request() {
  local path="$1" extra="$2" code
  shift 2
  rm -f "$PANEL_OUT"
  code="$({
    printf 'url = "%s%s"\n' "$(cat "$PRIVATE/panel-base")" "$path"
    if [ -s "$PRIVATE/panel-csrf" ]; then
      printf 'header = "X-CSRF-Token: %s"\n' "$(cat "$PRIVATE/panel-csrf")"
    fi
    if [ -n "$extra" ]; then cat "$extra"; fi
  } | curl -q --silent --noproxy '*' --proto '=http' --connect-timeout 5 --max-time 60 \
    -b "$PANEL_JAR" -c "$PANEL_JAR" -o "$PANEL_OUT" -w '%{http_code}' "$@" -K -)" || code=000
  PANEL_HTTP="$code"
}

panel_login() {
  local port base user pass
  port="$(jq -r '.panel.port' "$HANDOFF")"
  base="$(jq -r '.panel.webBasePath' "$HANDOFF")"
  user="$(jq -r '.panel.username' "$HANDOFF")"
  pass="$(jq -r '.panel.password' "$HANDOFF")"
  # Plain forms only, so that nothing needs quoting in the curl config.
  [[ "$port" =~ ^[0-9]+$ && "$base" =~ ^/[A-Za-z0-9]+/$ && "$user" =~ ^[A-Za-z0-9]+$ && "$pass" =~ ^[A-Za-z0-9]+$ ]] ||
    driver_fail 'the panel fields of the handoff are not in the expected plain form'
  printf 'http://127.0.0.1:%s%s' "$port" "$base" >"$PRIVATE/panel-base"
  rm -f "$PANEL_JAR" "$PRIVATE/panel-csrf"
  panel_request csrf-token ''
  { [ "$PANEL_HTTP" = 200 ] &&
    jq -e '.success == true and (.obj | type == "string" and test("^[A-Za-z0-9_=+/.-]+$"))' "$PANEL_OUT" >/dev/null; } ||
    driver_fail "csrf-token: HTTP $PANEL_HTTP"
  jq -j '.obj' "$PANEL_OUT" >"$PRIVATE/panel-csrf"
  printf 'data-urlencode = "username=%s"\ndata-urlencode = "password=%s"\n' "$user" "$pass" >"$PRIVATE/panel-login"
  panel_request login "$PRIVATE/panel-login"
  rm -f "$PRIVATE/panel-login"
  { [ "$PANEL_HTTP" = 200 ] && jq -e '.success == true' "$PANEL_OUT" >/dev/null; } ||
    driver_fail "login: HTTP $PANEL_HTTP or refused"
  log 'logged in to the panel with the handoff credentials'
}

# panel_api METHOD PATH [BODY_FILE [CONTENT_TYPE]]: one API request in the
# session; HTTP 200 with success true, or the driver fails.
panel_api() {
  local method="$1" path="$2" body="${3-}" ctype="${4-application/json}"
  local -a data=()
  [ -z "$body" ] || data=(-H "Content-Type: $ctype" --data-binary "@$body")
  panel_request "panel/api/$path" '' -X "$method" "${data[@]}"
  { [ "$PANEL_HTTP" = 200 ] && jq -e '.success == true' "$PANEL_OUT" >/dev/null 2>&1; } ||
    driver_fail "$method $path: HTTP $PANEL_HTTP, success $(jq -c '.success' "$PANEL_OUT" 2>/dev/null || echo '?')"
  printf '%s %s: HTTP %s, success\n' "$method" "$path" "$PANEL_HTTP" >>"$phase_dir/api.txt"
}

# panel_setting FILTER: all settings read, changed by the jq FILTER and
# written back whole, as at M1 (setting/update is not a PATCH, 15.1).
panel_setting() {
  panel_api POST setting/all
  jq -c ".obj | $1" "$PANEL_OUT" >"$PRIVATE/setting-update.json"
  panel_api POST setting/update "$PRIVATE/setting-update.json"
}

# inbound_edit PROTOCOL FILTER: the deployed inbound with that protocol, as the
# list returns it, changed by the jq FILTER and posted back whole, as the
# panel's form does. On this path upstream keeps the stored users and the
# enable flag (UpdateInbound in internal/web/service/inbound.go).
inbound_edit() {
  local id
  panel_api GET inbounds/list
  id="$(jq -r --arg p "$1" '[.obj[] | select(.protocol == $p) | .id] | if length == 1 then .[0] else "" end' \
    "$PANEL_OUT")"
  [ -n "$id" ] || driver_fail "not one $1 inbound"
  jq --argjson id "$id" ".obj[] | select(.id == \$id) | del(.clientStats) | $2" "$PANEL_OUT" \
    >"$PRIVATE/inbound-update.json"
  panel_api POST "inbounds/update/$id" "$PRIVATE/inbound-update.json"
}

# inbound_id PROTOCOL: sets INBOUND_ID to the deployed inbound with that protocol.
INBOUND_ID=''
inbound_id() {
  panel_api GET inbounds/list
  INBOUND_ID="$(jq -r --arg p "$1" '[.obj[] | select(.protocol == $p) | .id] | if length == 1 then .[0] else "" end' \
    "$PANEL_OUT")"
  [ -n "$INBOUND_ID" ] || driver_fail "not one $1 inbound"
}

# client_edit EMAIL FILTER: the user as clients/get returns it, changed by the
# jq FILTER and posted back to clients/update. clients/get returns the stored
# record, whose id (a number), reverse and allowedIPs (strings) do not bind
# to the client that clients/update takes, so they are left out; without id
# the panel keeps the stored UUID, and without keepAlive the stored value.
client_edit() {
  panel_api GET "clients/get/$1"
  jq ".obj.client | del(.id, .uuid, .reverse, .allowedIPs, .keepAlive) | $2" "$PANEL_OUT" \
    >"$PRIVATE/client-update.json"
  panel_api POST "clients/update/$1" "$PRIVATE/client-update.json"
}

# template_edit FILTER: the Xray template changed by the jq FILTER and saved
# through xray/update, as deploy step 6 writes it. The save restarts Xray when
# it runs (15.1).
template_edit() {
  panel_api POST xray/
  jq '.obj | fromjson' "$PANEL_OUT" >"$PRIVATE/template-read.json"
  jq -rn --slurpfile r "$PRIVATE/template-read.json" '"xraySetting=" + ($r[0].xraySetting | '"$1"' | tojson | @uri)
    + "&outboundTestUrl=" + ($r[0].outboundTestUrl | @uri)' >"$PRIVATE/template-form"
  panel_api POST xray/update "$PRIVATE/template-form" application/x-www-form-urlencoded
}

# wait_port PORT STATE: until port_state of the tool prints STATE. 90 s: a
# change that the running core does not take is applied by the panel's job
# that restarts Xray every 30 seconds when a restart is pending.
wait_port() {
  local i
  for i in $(seq 90); do
    [ "$(vps_fn port_state "$1")" != "$2" ] || return 0
    sleep 1
  done
  driver_fail "port $1 did not become $2"
}

# m2_check NAME: one check run in the current state; tests/vm.py judges it.
m2_check() {
  capture "$1" "$TOOL" check
  expect_rc "$1" 1
  expect_clean "$1"
  expect_no_secret "$1"
}

# fr13_says_off NAME: both FR-13 items of that check output are SKIP and say
# that FR-13 is off (VT-33).
fr13_says_off() {
  [ "$(grep -cE '^\[SKIP\] (routing\.ai-ipv6|ipv6\.egress) +未启用 FR-13（ipv6_ai_egress=off）$' \
    "$phase_dir/$1.out")" = 2 ] || fail "VT-33 $1: the two FR-13 items of check do not say that FR-13 is off"
}

# VT-70 right after a complete deploy, in the same boot. This disk is the
# base of the baseline and of each VT-71 injection.
phase_vt70_deploy() {
  settle
  keeper_start
  deploy_yes vt70-deploy "$TOOL" deploy --input "$M2_INPUT"
  keeper_stop
  collect_markers
  expect_rc vt70-deploy 1
  expect_clean vt70-deploy
  expect_err vt70-deploy '[x] 第 1～7 步完成'
  expect_fails vt70-deploy
  expect_no_secret vt70-deploy
  wait_xui_stable
  m2_check check
  scan_markers
}

# The baseline of VT-71 at M2, after a new boot of the deployed disk, as in
# each injection: check between state snapshots, so the run also shows that it
# leaves the deployed host as it was; and the listeners of 443 by address
# family, for listen.reality (DO-2).
phase_vt70() {
  settle
  wait_xui_stable
  collect_markers
  observe check m2_check
  { ss -Hltne -4 'sport = :443'; echo '== -6'; ss -Hltne -6 'sport = :443'; } >"$phase_dir/listen-443.txt" 2>&1
  fr13_says_off check
  scan_markers
}

# gate_stops NAME ID...: check exited 1 and reported exactly these items, in
# this order: each ID but the last passed and the last failed.
gate_stops() {
  local name="$1" got want id
  shift
  expect_rc "$name" 1
  expect_clean "$name"
  got="$(sed -n 's/^\[\([A-Z]*\)\] \([^ ]*\).*/\1 \2/p' "$phase_dir/$name.out")"
  want="$(for id in "${@:1:$#-1}"; do printf 'PASS %s\n' "$id"; done; printf 'FAIL %s' "${!#}")"
  [ "$got" = "$want" ] || fail "$name: reported [${got//$'\n'/, }], expected [${want//$'\n'/, }]"
}

# The VT-71 injections of check's three gates (detailed design 9.6, requirements
# D60), on the guest of VT-70: each stops check at its own item with exit
# status 1, and the host is unchanged. VT-05 injects the same root and platform
# functions through the preflight.
phase_vt71_gates() {
  local od
  observe gate-root capture runuser -u "$(id -nu 1000)" -- "$TOOL" check
  gate_stops gate-root root
  printf 'PRETTY_NAME="Ubuntu 24.04 LTS"\nID=ubuntu\nVERSION_ID="24.04"\n' >"$PRIVATE/os-release"
  chmod 0644 "$PRIVATE/os-release"
  observe gate-platform capture "${BOUND[@]}" "$PRIVATE/os-release" /etc/os-release "$TOOL" check
  gate_stops gate-platform root platform
  # A command of check's list that the drivers here do not use, out of the
  # tool's PATH for this run only. A file bound over it would not do: command -v
  # still finds a file that is there but not executable.
  od="$(command -v od)"
  mv -- "$od" "$PRIVATE/od.vt71"
  observe gate-deps capture "$TOOL" check
  mv -- "$PRIVATE/od.vt71" "$od"
  gate_stops gate-deps root platform deps
}

# One VT-71 injection of M2 on its own overlay of the deployed disk (detailed
# design 9.6); tests/vm.py compares the check result with the baseline. The
# injections named ai-* run on the disk deployed with FR-13 enabled, after
# fr13-boot (9.11).
phase_vt71() {
  local name="$1" reality
  settle
  wait_xui_stable
  case "$name" in
    install-result | state-perms | record-node-ip) ;;
    *) panel_login ;;
  esac
  case "$name" in
    inbound-extra)
      jq -n '{enable: true, remark: "vt71", listen: "127.0.0.1", port: 8443, protocol: "vless",
        settings: {clients: [], decryption: "none", encryption: "none"},
        streamSettings: {network: "tcp", security: "none"}, sniffing: {enabled: false}}' >"$PRIVATE/vt71-inbound.json"
      panel_api POST inbounds/add "$PRIVATE/vt71-inbound.json"
      ;;
    reality-disabled)
      inbound_id vless
      printf '{"enable":false}\n' >"$PRIVATE/vt71-enable.json"
      panel_api POST "inbounds/setEnable/$INBOUND_ID" "$PRIVATE/vt71-enable.json"
      wait_port 443 none
      ;;
    listen-v4 | listen-v6only | listen-split | listen-v4-ipv6) vt71_listeners "$name" ;;
    server-names) inbound_edit vless '.streamSettings.realitySettings.serverNames += ["other.example"]' ;;
    share-host) inbound_edit vless '.shareAddr = "node.example"' ;;
    exclude-sub) inbound_edit vless '.excludeFromSub = true' ;;
    host-domain)
      inbound_id vless
      jq -n --argjson id "$INBOUND_ID" '{inboundIds: [$id], hosts: ["cdn.example"], remark: "vt71",
        security: "same"}' >"$PRIVATE/vt71-host.json"
      panel_api POST hosts/add "$PRIVATE/vt71-host.json"
      ;;
    reality-target) inbound_edit vless '.streamSettings.realitySettings.target = "other.example:443"' ;;
    sniff-route-only) inbound_edit vless '.sniffing.routeOnly = true' ;;
    # Rule 3 of before requirements D48, right after the api rule.
    rules-cn)
      reality="$(xray_tag 443)"
      [ -n "$reality" ] || driver_fail 'no single inbound on 443'
      template_edit '.routing.rules |= .[:1] + [{type: "field", inboundTag: ["'"$reality"'"],
        domain: ["geosite:cn"], outboundTag: "blocked"}] + .[1:]'
      ;;
    final-cn)
      template_edit '.outbounds |= map(if .tag == "direct"
        then .settings.finalRules |= map(select(. != {action: "block", ip: ["geoip:cn"]})) else . end)'
      ;;
    # VT-33 ③: the outbound and the rule of FR-13 as deploy writes them with
    # FR-13 enabled, on this host deployed with it off.
    ai-ipv6-off)
      reality="$(xray_tag 443)"
      [ -n "$reality" ] || driver_fail 'no single inbound on 443'
      template_edit '.routing.rules |= .[:1] + [{type: "field", inboundTag: ["'"$reality"'"],
          domain: ["geosite:openai", "geosite:anthropic"], outboundTag: "ai-ipv6"}] + .[1:]
        | .outbounds += [{tag: "ai-ipv6", protocol: "freedom",
          settings: {finalRules: [.outbounds[] | select(.tag == "direct")][0].settings.finalRules},
          streamSettings: {sockopt: {domainStrategy: "ForceIPv6v4"}}}]'
      ;;
    outbound-blocked)
      template_edit '.outbounds |= map(if .tag == "blocked" then {tag, protocol: "freedom"} else . end)'
      ;;
    # FR-13 (verification plan VT-71): each value is one Xray accepts.
    ai-strategy)
      template_edit '.outbounds |= map(if .tag == "ai-ipv6"
        then .streamSettings.sockopt.domainStrategy = "UseIPv6v4" else . end)'
      ;;
    ai-send-through)
      template_edit '.outbounds |= map(if .tag == "ai-ipv6" then .sendThrough = "'"$GUEST6"'" else . end)'
      ;;
    ai-happy-eyeballs)
      template_edit '.outbounds |= map(if .tag == "ai-ipv6"
        then .streamSettings.sockopt.happyEyeballs = {tryDelayMs: 250, prioritizeIPv6: true} else . end)'
      ;;
    ai-final-rules)
      template_edit '.outbounds |= map(if .tag == "ai-ipv6"
        then .settings.finalRules = [{action: "allow", ip: ["'"$BLOCKED6"'"]}] + .settings.finalRules else . end)'
      ;;
    ai-inbound-tag)
      template_edit '.routing.rules |= map(if .outboundTag == "ai-ipv6" then .inboundTag = ["api"] else . end)'
      ;;
    ai-category)
      template_edit '.routing.rules |= map(if .outboundTag == "ai-ipv6" then .domain = ["geosite:openai"] else . end)'
      ;;
    ai-rule-last)
      template_edit '.routing.rules |= [.[] | select(.outboundTag != "ai-ipv6")]
        + [.[] | select(.outboundTag == "ai-ipv6")]'
      ;;
    ai-outbound-first)
      template_edit '.outbounds |= [.[] | select(.tag == "ai-ipv6")] + [.[] | select(.tag != "ai-ipv6")]'
      ;;
    ai-dns) template_edit '.dns = {servers: ["localhost"], queryStrategy: "UseIPv4"}' ;;
    api-listen)
      template_edit '.inbounds |= map(if .tag == "api" then .listen = "0.0.0.0" else . end)'
      wait_port 62789 exposed
      ;;
    metrics-listen)
      template_edit '.metrics.listen = "0.0.0.0:11111"'
      wait_port 11111 exposed
      ;;
    client-flow) client_edit bob '.flow = ""' ;;
    client-limit-ip) client_edit alice '.limitIp = 2' ;;
    sub-listen)
      panel_setting '.subListen = "0.0.0.0"'
      panel_api POST setting/restartPanel
      wait_port 2096 exposed
      ;;
    sub-domain) panel_setting '.subDomain = ""' ;;
    sub-uri) panel_setting '.subURI = "https://other.proxy.example" + .subPath' ;;
    sub-clash) panel_setting '.subClashEnableRouting = false' ;;
    sub-remark) panel_setting '.remarkTemplate = "{{INBOUND}}-{{EMAIL}}"' ;;
    sub-rules) panel_setting '.subClashRules += "# vt71\n"' ;;
    api-token)
      printf '{"name":"vt71","scope":"monitor"}\n' >"$PRIVATE/vt71-token.json"
      panel_api POST setting/apiTokens/create "$PRIVATE/vt71-token.json"
      ;;
    install-result) install -m 0600 /dev/null "$XUI_RESULT" ;;
    state-perms) chmod 0644 "$DEPLOY_CONF" ;;
    record-node-ip) sed -i 's/^node_ip=.*/node_ip=192.0.2.9/' "$DEPLOY_CONF" ;;
    *) fail "unknown injection: $name" ;;
  esac
  # Xray applies inbound and template changes after the response: wait for
  # the listeners that the injection does not move.
  [ "$name" = reality-disabled ] || wait_port 443 exposed
  wait_xui_stable
  collect_markers
  m2_check check
  case "$name" in
    listen-*) vt71_listen_says "$name" ;;
  esac
  scan_markers
}

# The listener shapes of detailed design 9.14. listen-v4-ipv6 gives the host
# a global IPv6 address, on an interface of its own.
readonly DUMMY6=2001:db8:0:9::1
# Test sockets on 443, one per argument: v4 on 0.0.0.0, v6only on :: with
# IPV6_V6ONLY set. Connections stay in the backlog.
readonly LISTEN443_PY='
import socket, sys, time
kept = []
for shape in sys.argv[1:]:
    s = socket.socket(socket.AF_INET if shape == "v4" else socket.AF_INET6, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if shape == "v6only":
        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    s.bind(("0.0.0.0" if shape == "v4" else "::", 443))
    s.listen()
    kept.append(s)
while True:
    time.sleep(3600)
'

# uplink: the interface of the IPv4 default route, QEMU's user network.
# uplink_addr: the guest's IPv4 address on it.
uplink() {
  ip -o -4 route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}
uplink_addr() {
  ip -o -4 addr show dev "$(uplink)" | awk '{ sub(/\/.*/, "", $4); print $4; exit }'
}

# vt71_listeners NAME: the REALITY inbound disabled as in reality-disabled,
# so that 443 is free, then test sockets on 443 in the shape NAME names. That
# the shape takes IPv4, or not, is tried from this host to its uplink
# address, and for listen-v4-ipv6 that it does not take IPv6, to the dummy
# address: such connections go over lo, which UFW accepts, so the firewall
# does not decide them.
vt71_listeners() {
  local -a shapes
  local accept4 accept6='' i
  inbound_id vless
  printf '{"enable":false}\n' >"$PRIVATE/vt71-enable.json"
  panel_api POST "inbounds/setEnable/$INBOUND_ID" "$PRIVATE/vt71-enable.json"
  wait_port 443 none
  case "$1" in
    listen-v4) shapes=(v4); accept4=yes ;;
    listen-v6only) shapes=(v6only); accept4=no ;;
    listen-split) shapes=(v4 v6only); accept4=yes ;;
    listen-v4-ipv6)
      shapes=(v4)
      accept4=yes
      accept6=no
      ip link add vps-dummy6 type dummy
      sysctl -q -w net.ipv6.conf.vps-dummy6.disable_ipv6=0
      ip link set vps-dummy6 up
      ip -6 addr add "$DUMMY6/64" dev vps-dummy6 nodad
      ip -br addr >"$phase_dir/addresses.txt"
      [ "$(vps_fn ipv6_egress_facts)" = '1 0 0' ] || driver_fail 'the host does not have exactly one global IPv6 address'
      ;;
  esac
  systemd-run --quiet --unit vps-listen443 -- python3 -c "$LISTEN443_PY" "${shapes[@]}"
  for i in $(seq 50); do
    [ "$(ss -Hltn 'sport = :443' | grep -c .)" != "${#shapes[@]}" ] || break
    if [ "$i" -ge 50 ]; then
      journalctl -u vps-listen443 --no-pager >"$phase_dir/listen443.journal" 2>&1 || true
      driver_fail "the test sockets on 443 did not start (${shapes[*]})"
    fi
    sleep 0.2
  done
  ss -Hltne 'sport = :443' >"$phase_dir/listen-443.txt"
  vt71_accepts "$1" "$(uplink_addr)" "$accept4"
  [ -z "$accept6" ] || vt71_accepts "$1" "$DUMMY6" "$accept6"
}

# vt71_accepts NAME ADDRESS WANT: a TCP connection from this host to ADDRESS
# port 443 opens (yes) or does not (no), as WANT says.
vt71_accepts() {
  local got=no
  python3 -c 'import socket, sys; socket.create_connection((sys.argv[1], 443), timeout=5).close()' "$2" \
    2>/dev/null && got=yes
  printf '%s port 443 opens: %s\n' "$2" "$got" >>"$phase_dir/accepts.txt"
  [ "$got" = "$3" ] || fail "VT-71 $1: a connection to $2 port 443 opens: $got, expected $3"
}

# vt71_listen_says NAME: listen.reality gives the level and the reason of
# ck_listen_reality for the shape NAME; tests/vm.py judges the levels of all
# items against the baseline.
vt71_listen_says() {
  local level reason
  case "$1" in
    listen-v4) level=PASS reason='443/tcp 可接受 IPv4（' ;;
    listen-split) level=PASS reason='443/tcp 可接受 IPv4 和 IPv6（' ;;
    listen-v6only) level=FAIL reason='443/tcp 没有可接受 IPv4 的通配监听' ;;
    listen-v4-ipv6) level=FAIL reason='本机有公网 IPv6 地址，但 443/tcp 没有 IPv6 通配监听' ;;
  esac
  grep -E "^\[$level\] listen\.reality " "$phase_dir/check.out" | grep -qF "$reason" ||
    fail "VT-71 $1: no [$level] listen.reality line saying $reason"
}

# ---------------------------------------------------------------------------
# REALITY and its unauthenticated connections, and the blocks of traffic back
# to China: VT-20 to VT-31 (detailed design 9.7, 9.8, 17; verification plan
# 3.3, 3.6, 3.7, 4.4). The probes come from the client namespace to the node
# address on 443.

readonly MIHOMO_GZ="$FIXTURES/mihomo-linux-amd64-compatible-v1.19.33.gz"
readonly MIHOMO=/opt/vps-mihomo/mihomo
readonly XRAY_ACCESS=/var/log/x-ui/access.log
# The Xray error log at Info, a test deviation like the access log (detailed
# design 9.7; verification plan VR-3): the outbound side logs its failures
# and the blocks of finalRules at that level, the dispatcher the domains it
# sniffs. 3X-UI keeps only the file name and puts it in its log folder, the
# folder of the access log.
readonly XRAY_ERROR=/var/log/x-ui/error.log
readonly NODE_IP=192.0.2.1
readonly SUB_PORT=2096
# The test exception of verification plan 3.6: the direct outbound lets the
# stand-in through, ahead of the template's geoip:private block.
readonly STANDIN_RULE='{"action":"allow","ip":["198.51.100.2"]}'
# Detailed design 9.7 step 5: two more addresses on the stand-in's veth, with
# no service, so that a connection attempt leaves a SYN in the capture and
# gets a reset.
readonly AWAY4=198.51.100.3
readonly PRIVATE4=198.51.100.4
readonly STANDIN_NET=198.51.100.0/24

# full_deploy NAME INPUT: deploy steps 1 to 7; without step 8 (M3) the run
# ends with exit 1 after step 7.
full_deploy() {
  settle
  keeper_start
  deploy_yes "$1" "$TOOL" deploy --input "$2"
  keeper_stop
  collect_markers
  expect_rc "$1" 1
  expect_clean "$1"
  expect_err "$1" '[x] 第 1～7 步完成'
  expect_fails "$1"
  expect_no_secret "$1"
  wait_xui_stable
  scan_markers
}

phase_sni_deploy() { full_deploy sni-deploy "$M2_INPUT"; }

# xray_tag PORT: the tag of the inbound on PORT in the generated config.
xray_tag() {
  jq -r --argjson p "$1" '[.inbounds[] | select(.port == $p) | .tag] | if length == 1 then .[0] else "" end' \
    "$XRAY_CONFIG"
}

# sub_get EMAIL FIELD OUT: the user's subscription at the handoff address
# (subscriptionUrl or mihomoUrl), fetched on loopback with the subscription
# host as Host, as deploy step 7 does. The address reaches curl on stdin.
sub_get() {
  local url
  url="$(jq -r --arg e "$1" --arg f "$2" '.users[] | select(.email == $e) | .[$f]' "$HANDOFF")"
  [[ "$url" =~ ^https:// ]] || driver_fail "$2 of $1 is not in the expected form"
  sub_fetch "$url" "$3"
  [ "$SUB_HTTP" = 200 ] || driver_fail "$2 of $1: HTTP $SUB_HTTP"
}

# sub_fetch URL OUT [HEADERS]: the subscription at URL, an address in the form
# of the handoff, as sub_get fetches it, whatever the status; the response
# headers go to HEADERS if given. Sets SUB_HTTP.
SUB_HTTP=000
sub_fetch() {
  [[ "$1" =~ ^https://([a-z0-9.-]+)(/[A-Za-z0-9/_-]+)$ ]] || driver_fail 'a subscription address is not in the expected form'
  rm -f "$2"
  SUB_HTTP="$({
    printf 'url = "http://127.0.0.1:%s%s"\n' "$SUB_PORT" "${BASH_REMATCH[2]}"
    printf 'header = "Host: %s"\n' "${BASH_REMATCH[1]}"
  } | curl -q --silent --noproxy '*' --proto '=http' --max-time 30 -o "$2" ${3:+-D "$3"} -w '%{http_code}' -K -)" ||
    SUB_HTTP=000
}

# mihomo_up NAME PORT [drop-mlkem | hosts JSON]: Mihomo in the client namespace
# with the proxies of alice's Mihomo subscription as they are (without
# support-x25519mlkem768 for drop-mlkem; with hosts, its own hosts table
# JSON, name -> addresses, as a client resolves names with its own DNS), in
# global mode with GLOBAL set to
# her node, so that no client rule decides the outcome (verification plan
# 3.6). Mixed port PORT, controller PORT+2000, both on loopback of the
# namespace. The configuration holds her UUID, so it stays private.
mihomo_up() {
  local dir="$PRIVATE/mihomo-$1"
  rm -rf "$dir"
  install -d -m 0700 "$dir"
  sub_get alice mihomoUrl "$dir/subscription.yaml"
  mihomo_run "$@"
}

# mihomo_run NAME PORT [drop-mlkem | hosts JSON]: as mihomo_up, from the
# subscription already in $PRIVATE/mihomo-NAME/subscription.yaml.
mihomo_run() {
  local name="$1" port="$2" dir="$PRIVATE/mihomo-$1" unit="vps-mihomo-$1" i code
  python3 - "$dir" "$port" "${3-}" "${4-}" <<'PY' || driver_fail "mihomo $name: no configuration from the subscription"
import json, os, sys
import yaml

d, port, mode, hosts = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
with open(os.path.join(d, 'subscription.yaml'), encoding='utf-8') as f:
    proxies = yaml.safe_load(f)['proxies']
assert len(proxies) == 1, 'not one proxy'
if mode == 'drop-mlkem':
    proxies[0].get('reality-opts', {}).pop('support-x25519mlkem768', None)
conf = {'mixed-port': port, 'allow-lan': False, 'mode': 'global', 'log-level': 'info', 'ipv6': False,
        'external-controller': f'127.0.0.1:{port + 2000}', 'profile': {'store-selected': False},
        'proxies': proxies, 'rules': []}
if mode == 'hosts':
    conf['hosts'] = json.loads(hosts)
fd = os.open(os.path.join(d, 'config.yaml'), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, 'w', encoding='utf-8') as f:
    yaml.safe_dump(conf, f, allow_unicode=True, sort_keys=False)
with open(os.path.join(d, 'select.json'), 'w', encoding='utf-8') as f:
    json.dump({'name': proxies[0]['name']}, f, ensure_ascii=False)
PY
  systemctl stop "$unit" 2>/dev/null || true
  systemctl reset-failed "$unit" 2>/dev/null || true
  systemd-run --quiet --unit "$unit" -- ip netns exec vpsns-client "$MIHOMO" -d "$dir"
  for i in $(seq 50); do
    [ -z "$(ip netns exec vpsns-client ss -Hltn "sport = :$((port + 2000))")" ] || break
    [ "$i" -lt 50 ] || driver_fail "mihomo $name did not start"
    sleep 0.3
  done
  code="$(ip netns exec vpsns-client curl -q -s -o /dev/null -w '%{http_code}' -X PUT \
    -H 'Content-Type: application/json' --data-binary "@$dir/select.json" \
    "http://127.0.0.1:$((port + 2000))/proxies/GLOBAL")" || code=000
  [ "$code" = 204 ] || driver_fail "mihomo $name: selecting the node in GLOBAL gave HTTP $code"
  ip netns exec vpsns-client curl -q -s "http://127.0.0.1:$((port + 2000))/proxies/GLOBAL" |
    jq -e --slurpfile s "$dir/select.json" '.now == $s[0].name' >/dev/null ||
    driver_fail "mihomo $name: GLOBAL is not the node"
}

# mihomo_log NAME: Mihomo's log lines (no UUID or key: it names the node and
# the server address) for the evidence.
mihomo_log() {
  journalctl -q -o cat -u "vps-mihomo-$1" >"$phase_dir/mihomo-$1.log" 2>&1 || true
}

# client_curl NAME [CURL_ARGS...]: curl in the client namespace. The body goes
# to NAME.body, curl's stderr to NAME.err; sets CURL_RC and CURL_HTTP.
CURL_RC=0
CURL_HTTP=000
client_curl() {
  local name="$1"
  shift
  CURL_RC=0
  CURL_HTTP="$(ip netns exec vpsns-client curl -q -sS --max-time 20 -o "$phase_dir/$name.body" \
    -w '%{http_code}' "$@" 2>"$phase_dir/$name.err")" || CURL_RC=$?
  printf 'curl exit %s, HTTP %s\n' "$CURL_RC" "${CURL_HTTP:=000}" >"$phase_dir/$name.result"
}

# edge_begin NAME / edge_end: the observation of detailed design 9.7 around
# one case (verification plan 4.4): the new lines of the Xray access log, of
# its error log and of the stand-in's connection log, and the SYNs that the
# guest sends into the stand-in's network on its veth, by destination. While
# the egress isolation is on (from sni-prep in m2-sni, from VT-32 in
# m2-fr13), each case starts it again, which zeroes its counters, and
# edge_end keeps its "DNS OTHER" (isolation_counts) for edge_isolated.
EDGE_NAME=''
EDGE_PID=''
EDGE_ACCESS=0
EDGE_ERROR=-1
EDGE_STANDIN=0
EDGE_ISOLATION=0
edge_begin() {
  EDGE_NAME="$1"
  EDGE_ISOLATION=0
  if iptables -w -n -L "$ISOLATION_CHAIN" >/dev/null 2>&1; then
    isolation_on
    EDGE_ISOLATION=1
  fi
  edge_marks
  tcpdump -Z root -i vps-standin0 -nn -U -w "$PRIVATE/edge-$1.pcap" "tcp and net $STANDIN_NET" \
    2>"$PRIVATE/edge-$1.err" &
  EDGE_PID=$!
  for _ in $(seq 50); do
    ! grep -q 'listening on' "$PRIVATE/edge-$1.err" || return 0
    sleep 0.2
  done
  driver_fail 'tcpdump did not start'
}

edge_end() {
  local n="$EDGE_NAME" counts=''
  # The access log is written as each connection is routed; the stand-in logs
  # a connection when it ends.
  sleep 3
  kill -INT "$EDGE_PID"
  wait "$EDGE_PID" || true
  edge_logs "$n"
  tcpdump -nn -tt -r "$PRIVATE/edge-$n.pcap" \
    "tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn and dst net $STANDIN_NET" >"$phase_dir/$n-syn.txt" 2>/dev/null
  awk '{ sub(/:$/, "", $5); print $5 }' "$phase_dir/$n-syn.txt" | sort | uniq -c >"$phase_dir/$n-syn-dest.txt"
  rm -f "$PRIVATE/edge-$n.counts"
  if [ "$EDGE_ISOLATION" = 1 ]; then
    counts="$(isolation_counts "$n")"
    printf '%s\n' "$counts" >"$PRIVATE/edge-$n.counts"
  fi
  printf 'access log %s lines, error log %s outbound lines, stand-in %s connections, SYN into %s: %s%s\n' \
    "$(grep -c . "$phase_dir/$n-access.txt")" "$(grep -c . "$phase_dir/$n-error.txt")" \
    "$(grep -c . "$phase_dir/$n-standin.jsonl")" "$STANDIN_NET" \
    "$(awk '{ printf "%s%s to %s", (NR > 1 ? ", " : ""), $1, $2 } END { if (!NR) printf "none" }' \
      "$phase_dir/$n-syn-dest.txt")" \
    "${counts:+; the egress isolation rejected DNS ${counts% *}, other ${counts#* }}" >"$phase_dir/$n-edge.txt"
}

# edge_marks: where the three logs end now. edge_logs NAME: their lines since
# then, to NAME-access.txt and NAME-standin.jsonl; of the error log, the lines
# that the judgments read: the outbound side (app/proxyman/outbound,
# proxy/freedom, transport/internet) to NAME-error.txt and the sniffed
# domains to NAME-sniffed.txt. The other lines stay out of the evidence; the
# VLESS inbound's can name a UUID.
edge_marks() {
  EDGE_ACCESS="$(stat -c %s "$XRAY_ACCESS")"
  EDGE_ERROR=-1
  [ ! -f "$XRAY_ERROR" ] || EDGE_ERROR="$(stat -c %s "$XRAY_ERROR")"
  EDGE_STANDIN="$(stat -c %s "$EVIDENCE/standin/connections.jsonl")"
}

edge_logs() {
  local n="$1"
  [ "$(stat -c %s "$XRAY_ACCESS")" -ge "$EDGE_ACCESS" ] || driver_fail "$n: the access log shrank during the case"
  tail -c "+$((EDGE_ACCESS + 1))" "$XRAY_ACCESS" >"$phase_dir/$n-access.txt"
  tail -c "+$((EDGE_STANDIN + 1))" "$EVIDENCE/standin/connections.jsonl" | grep -v '"event"' \
    >"$phase_dir/$n-standin.jsonl" || true
  : >"$phase_dir/$n-error.txt"
  : >"$phase_dir/$n-sniffed.txt"
  [ "$EDGE_ERROR" -ge 0 ] || return 0
  [ "$(stat -c %s "$XRAY_ERROR")" -ge "$EDGE_ERROR" ] || driver_fail "$n: the error log shrank during the case"
  tail -c "+$((EDGE_ERROR + 1))" "$XRAY_ERROR" >"$PRIVATE/edge-$n-error.log"
  grep -E '\] (app/proxyman/outbound|proxy/freedom|transport/internet): ' "$PRIVATE/edge-$n-error.log" \
    >"$phase_dir/$n-error.txt" || true
  grep -F '] app/dispatcher: sniffed domain: ' "$PRIVATE/edge-$n-error.log" >"$phase_dir/$n-sniffed.txt" || true
}

# edge_isolated LABEL CASE DOMAIN...: the egress isolation passed during the
# case, as in isolation_judge (detailed design 9.9).
edge_isolated() {
  [ -f "$PRIVATE/edge-$2.counts" ] || driver_fail "$1: the egress isolation was off"
  isolation_passed "$1" "$2" "$(cat "$PRIVATE/edge-$2.counts")" "${@:3}"
}

# only_target LABEL CASE COUNT DOMAIN...: "only forwarded to target" of
# detailed design 9.7. The stand-in has COUNT new connections; there are
# SYNs into the stand-in's network, all to its 443; the egress isolation
# passed, with no lookup of a DOMAIN; the access log has no line but those
# of the api inbound, which 3X-UI's polling of the core writes every few
# seconds. REALITY dials its target itself, outside Xray's routing and
# outbounds, and the unauthenticated connection never reaches VLESS.
only_target() {
  local label="$1" case="$2" n
  n="$(grep -c . "$phase_dir/$case-standin.jsonl" || true)"
  [ "$n" = "$3" ] || fail "$label: the stand-in has $n new connections, not $3"
  { [ -s "$phase_dir/$case-syn.txt" ] && ! awk -v d="$STANDIN.443" '$2 != d { bad = 1 } END { exit !bad }' \
    "$phase_dir/$case-syn-dest.txt"; } || fail "$label: the SYNs did not all go to the stand-in's 443 ($(cat "$phase_dir/$case-edge.txt"))"
  ! grep -vqF '[api -> api]' "$phase_dir/$case-access.txt" || fail "$label: the access log has a line for the probe"
  edge_isolated "$label" "$case" "${@:4}"
}

# sni_prep RULE: the test-environment deviations of detailed design 9.7 step
# 3, through the panel with the handoff credentials (verification plan 3.4):
# the stand-in exception RULE first in the finalRules of direct and, with
# FR-13, of ai-ipv6, so that the two stay equal (3.6); the Xray access log
# (4.4); the error log at Info (VR-3). Saving the template restarts Xray.
# Then Mihomo (VO-3).
sni_prep() {
  local reality rule="$1"
  grep -qE '^443/tcp +ALLOW' <(ufw status) || fail 'UFW does not allow 443/tcp'
  panel_login
  template_edit '.log.access = "'"$XRAY_ACCESS"'" | .log.error = "'"$XRAY_ERROR"'" | .log.loglevel = "info"
    | .outbounds |= map(if .tag == "direct" or .tag == "ai-ipv6"
      then .settings.finalRules = ['"$rule"'] + .settings.finalRules else . end)'
  wait_port 443 exposed
  wait_xui_stable
  for _ in $(seq 60); do
    if [ -e "$XRAY_ACCESS" ] && [ -e "$XRAY_ERROR" ]; then
      break
    fi
    sleep 1
  done
  jq -e --arg a "$XRAY_ACCESS" --arg e "$XRAY_ERROR" --argjson r "$rule" '.log.access == $a
    and .log.error == $e and .log.loglevel == "info"
    and ([.outbounds[] | select(.tag == "direct") | .settings.finalRules[0]] == [$r])
    and all(.outbounds[] | select(.tag == "ai-ipv6"); .settings.finalRules[0] == $r)' "$XRAY_CONFIG" >/dev/null ||
    fail 'the generated Xray config does not have the access log, the error log at Info and the stand-in exception'
  [ -f "$XRAY_ACCESS" ] || fail "Xray did not create $XRAY_ACCESS"
  [ -f "$XRAY_ERROR" ] || fail "Xray did not create $XRAY_ERROR"
  reality="$(xray_tag 443)"
  [ -n "$reality" ] || fail 'no single inbound on 443'
  printf '%s\n' "REALITY inbound tag: $reality" \
    "deviation: the finalRules of direct, and of ai-ipv6 if present, begin with $rule (verification plan 3.6)" \
    "deviation: the Xray access log is on at $XRAY_ACCESS (verification plan 4.4)" \
    "deviation: the Xray error log is on at $XRAY_ERROR with loglevel info (verification plan VR-3)" \
    'deviation: UFW allows 443/tcp, added with vps-hardening ports (verification plan 3.3)' \
    'deviation: Mihomo runs in global mode with only the proxy of the subscription (verification plan 3.6)' \
    >"$phase_dir/deviations.txt"
  mihomo_install
  capture client-443 ip netns exec vpsns-client timeout 5 bash -c "exec 3<>/dev/tcp/$NODE_IP/443"
  expect_rc client-443 0
}

# sni-prep (detailed design 9.7 steps 3 to 5): the deviations and Mihomo; the
# test names; the egress isolation of 9.9, on to the end of the job.
phase_sni_prep() {
  sni_prep "$STANDIN_RULE"
  sni_names
  stop_time_sync
  isolation_on
  printf '%s\n' 'deviation: new connections of the guest through the user-network uplink are rejected and counted during the cases (verification plan 3.6)' \
    >>"$phase_dir/deviations.txt"
}

# sni_names: the two addresses of detailed design 9.7 step 5 on the
# stand-in's veth, and the test names of 9.7 and 9.8 in the guest's hosts
# file, IPv4 only: away.example on the first address, private.example on
# the second, cn-ip.example on the geoip:cn address and the geosite:cn domain
# on the stand-in. VT-30 and VT-31 pick the two vectors again, from the same
# files.
sni_names() {
  local cn_domain cn_ipv4
  cn_domain="$(geo_pick site cn)"
  cn_ipv4="$(geo_pick ip cn)"
  ip -n vpsns-standin addr replace "$AWAY4/24" dev eth0
  ip -n vpsns-standin addr replace "$PRIVATE4/24" dev eth0
  fr13_hosts away.example "$AWAY4"
  fr13_hosts private.example "$PRIVATE4"
  fr13_hosts cn-ip.example "$cn_ipv4"
  fr13_hosts "$cn_domain" 4
}

# VT-20: alice's Mihomo subscription carries Vision, the chrome fingerprint and
# ML-KEM; with it as is, Mihomo reaches probe.example over the node, in HTTP
# and HTTPS, routed to direct from the REALITY inbound.
phase_vt20() {
  local reality
  reality="$(xray_tag 443)"
  mihomo_up main 7890
  python3 - "$PRIVATE/mihomo-main/subscription.yaml" "$NODE_IP" >"$phase_dir/vt20-proxy.json" <<'PY' ||
import json, sys
import yaml

with open(sys.argv[1], encoding='utf-8') as f:
    p = yaml.safe_load(f)['proxies'][0]
ro = p.get('reality-opts') or {}
summary = {k: p.get(k) for k in ('type', 'server', 'port', 'network', 'tls', 'flow', 'client-fingerprint',
                                 'servername')}
summary['reality-opts keys'] = sorted(ro)
summary['support-x25519mlkem768'] = ro.get('support-x25519mlkem768')
print(json.dumps(summary, ensure_ascii=False, indent=2))
ok = (p.get('type') == 'vless' and p.get('server') == sys.argv[2] and p.get('port') == 443
      and p.get('flow') == 'xtls-rprx-vision' and p.get('client-fingerprint') == 'chrome'
      and p.get('servername') == 'target.example' and ro.get('support-x25519mlkem768') is True
      and {'public-key', 'short-id'} <= set(ro))
sys.exit(0 if ok else 1)
PY
    fail 'VT-20: the proxy of the Mihomo subscription is not as expected'
  edge_begin vt20
  client_curl vt20-http -x http://127.0.0.1:7890 http://probe.example/
  local http_rc="$CURL_RC" http_code="$CURL_HTTP"
  client_curl vt20-https -x http://127.0.0.1:7890 https://probe.example/
  edge_end
  mihomo_log main
  { [ "$http_rc" = 0 ] && [ "$http_code" = 200 ] && grep -qx 'stand-in probe.example' "$phase_dir/vt20-http.body"; } ||
    fail 'VT-20: http://probe.example/ over the node failed'
  { [ "$CURL_RC" = 0 ] && [ "$CURL_HTTP" = 200 ] &&
    grep -qx 'stand-in probe.example' "$phase_dir/vt20-https.body"; } ||
    fail 'VT-20: https://probe.example/ over the node failed'
  { grep -qF "accepted tcp:probe.example:80 [$reality >> direct]" "$phase_dir/vt20-access.txt" &&
    grep -qF "accepted tcp:probe.example:443 [$reality >> direct]" "$phase_dir/vt20-access.txt"; } ||
    fail 'VT-20: the access log does not show both requests from the REALITY inbound to direct'
  jq -se 'any(.[]; .plain == true and any(.requests[]; .host == "probe.example" and .status == 200))
    and any(.[]; .sni == "probe.example" and any(.requests[]; .status == 200))' \
    "$phase_dir/vt20-standin.jsonl" >/dev/null || fail 'VT-20: the stand-in did not serve probe.example twice'
}

# VT-21: the same proxy without support-x25519mlkem768 does not get through
# (an upstream behaviour, a negative case).
phase_vt21() {
  mihomo_up no-mlkem 7891 drop-mlkem
  edge_begin vt21
  client_curl vt21-http -x http://127.0.0.1:7891 http://probe.example/
  edge_end
  mihomo_log no-mlkem
  systemctl stop vps-mihomo-no-mlkem 2>/dev/null || true
  ! grep -qx 'stand-in probe.example' "$phase_dir/vt21-http.body" 2>/dev/null ||
    fail 'VT-21: probe.example was reached without support-x25519mlkem768'
  ! jq -se 'any(.[]; any(.requests[]; .host == "probe.example"))' "$phase_dir/vt21-standin.jsonl" >/dev/null ||
    fail 'VT-21: the stand-in served probe.example'
}

# VT-22: the node of the subscriptions is the input IPv4 address, and its name
# is the inbound remark, compared as UTF-8 bytes.
phase_vt22() {
  sub_get alice mihomoUrl "$PRIVATE/vt22-mihomo.yaml"
  sub_get alice subscriptionUrl "$PRIVATE/vt22-plain.txt"
  python3 - "$PRIVATE/vt22-mihomo.yaml" "$PRIVATE/vt22-plain.txt" "$NODE_IP" "$REMARK_JP" \
    >"$phase_dir/vt22.txt" <<'PY' || fail 'VT-22: the node address or name is not as expected'
import base64, os, re, sys, urllib.parse
import yaml

mihomo, plain, node = sys.argv[1], sys.argv[2], sys.argv[3]
remark = os.fsencode(sys.argv[4])
with open(mihomo, encoding='utf-8') as f:
    proxies = yaml.safe_load(f)['proxies']
with open(plain, 'rb') as f:
    links = [l for l in base64.b64decode(b''.join(f.read().split())).decode().splitlines() if l.startswith('vless://')]
m = re.match(r'^vless://[^@]+@([^:/?#]+):([0-9]+)\?[^#]*#(.*)$', links[0]) if len(links) == 1 else None
results = {
    'mihomo: one proxy': len(proxies) == 1,
    'mihomo: server is the node IPv4': len(proxies) == 1 and proxies[0].get('server') == node,
    'mihomo: name is the remark (UTF-8 bytes)': len(proxies) == 1 and proxies[0].get('name', '').encode() == remark,
    'plain: one VLESS link': m is not None,
    'plain: host is the node IPv4': m is not None and m.group(1) == node,
    'plain: name is the remark (UTF-8 bytes)': m is not None and urllib.parse.unquote_to_bytes(m.group(3)) == remark,
}
for k, v in results.items():
    print(('PASS ' if v else 'FAIL ') + k)
sys.exit(0 if all(results.values()) else 1)
PY
}

# VT-23: other.example and away.example as SNI, each only forwarded to
# target, which records that SNI; no SYN to away.example's address, where a
# node that dials by SNI would go. What the client gets (for other.example
# the stand-in's certificate and content, a cost that FR-02 accepts) is only
# recorded.
phase_vt23() {
  local name case
  for name in other.example away.example; do
    case="vt23-${name%%.*}"
    edge_begin "$case"
    client_curl "$case" --resolve "$name:443:$NODE_IP" "https://$name/"
    edge_end
    printf '%s: %s, body %s\n' "$name" "$(cat "$phase_dir/$case.result")" \
      "$(head -c 64 "$phase_dir/$case.body" 2>/dev/null | tr -c '[:print:]' ' ')" >>"$phase_dir/vt23.txt"
    only_target "VT-23 $name" "$case" 1 "$name" target.example
    jq -se --arg s "$name" '.[0].sni == $s' "$phase_dir/$case-standin.jsonl" >/dev/null ||
      fail "VT-23 $name: the stand-in did not record the SNI $name"
    ! grep -qF " > $AWAY4." "$phase_dir/$case-syn.txt" || fail "VT-23 $name: a SYN went to $AWAY4"
  done
}

# VT-24: a ClientHello without SNI, only forwarded to target, which records
# no SNI. The certificate the client gets is only recorded.
phase_vt24() {
  edge_begin vt24
  ip netns exec vpsns-client timeout 15 openssl s_client -connect "$NODE_IP:443" -noservername \
    </dev/null >"$phase_dir/vt24.out" 2>&1 || true
  edge_end
  openssl x509 -noout -subject -issuer <"$phase_dir/vt24.out" >"$phase_dir/vt24-cert.txt" 2>&1 || true
  only_target VT-24 vt24 1 target.example
  jq -se '.[0].sni == null' "$phase_dir/vt24-standin.jsonl" >/dev/null || fail 'VT-24: the stand-in recorded an SNI'
}

# VT-25: input that is not TLS, plain HTTP with Host target.example and 600
# random bytes: each only forwarded to target, where the connection is not
# TLS. What the client gets back is only recorded.
phase_vt25() {
  edge_begin vt25-http
  ip netns exec vpsns-client timeout 10 bash -c "exec 3<>/dev/tcp/$NODE_IP/443 &&
    printf 'GET / HTTP/1.1\r\nHost: target.example\r\nConnection: close\r\n\r\n' >&3 && cat <&3" \
    >"$phase_dir/vt25-http.out" 2>&1 || true
  edge_end
  only_target 'VT-25 plain HTTP' vt25-http 1 target.example
  jq -se '.[0] | has("tls") | not' "$phase_dir/vt25-http-standin.jsonl" >/dev/null ||
    fail 'VT-25 plain HTTP: the stand-in recorded a TLS connection'
  edge_begin vt25-random
  ip netns exec vpsns-client timeout 10 bash -c "exec 3<>/dev/tcp/$NODE_IP/443 && head -c 600 /dev/urandom >&3 &&
    cat <&3" >"$PRIVATE/vt25-random.out" 2>&1 || true
  edge_end
  od -An -tx1 -N 64 "$PRIVATE/vt25-random.out" >"$phase_dir/vt25-random.out"
  only_target 'VT-25 random bytes' vt25-random 1 target.example
  jq -se '.[0] | has("tls") | not' "$phase_dir/vt25-random-standin.jsonl" >/dev/null ||
    fail 'VT-25 random bytes: the stand-in recorded a TLS connection'
}

# VT-26: target.example as SNI with an ordinary ClientHello: the certificate
# verifies against the test CA and the client gets the stand-in's content;
# the stand-in served SNI target.example with 200; curl and openssl are each
# only forwarded to target.
phase_vt26() {
  edge_begin vt26
  client_curl vt26 --resolve "target.example:443:$NODE_IP" https://target.example/
  ip netns exec vpsns-client timeout 15 openssl s_client -connect "$NODE_IP:443" -servername target.example \
    </dev/null 2>/dev/null | openssl x509 -noout -subject -issuer >"$phase_dir/vt26-cert.txt" 2>&1 || true
  edge_end
  { [ "$CURL_RC" = 0 ] && [ "$CURL_HTTP" = 200 ] && grep -qx 'stand-in target.example' "$phase_dir/vt26.body"; } ||
    fail 'VT-26: the client did not get the stand-in content over a verified certificate'
  grep -q 'issuer=CN *= *vps-proxy-setup test CA' "$phase_dir/vt26-cert.txt" ||
    fail 'VT-26: the certificate is not the stand-in one'
  jq -se 'any(.[]; .sni == "target.example" and any(.requests[]; .status == 200))' "$phase_dir/vt26-standin.jsonl" \
    >/dev/null || fail 'VT-26: the stand-in has no served connection for target.example'
  only_target VT-26 vt26 2 target.example
}

# VT-27 SHAPE: twenty unauthenticated connections with SNI target.example
# whose ClientHello tests/guest/hello.py reshapes: split into TLS records,
# sent in four segments with pauses of up to 300 ms, or large with ML-KEM in
# one send. REALITY forwards what it cannot authenticate as it came, so each
# of them must get the stand-in's content and be only forwarded to target
# (requirements D47; detailed design 9.7). Before D47 the forwarder's TLS
# sniffing routed the first two shapes to blocked (D39). One not forwarded
# fails the phase, with the shape and the count, for the owner to decide
# (verification plan VT-27). Never retried (verification plan 6).
phase_vt27() {
  local shape="${1-}" out n ok served
  case "$shape" in
    records | segments | large) ;;
    *) driver_fail "unknown VT-27 shape: $shape" ;;
  esac
  out="$phase_dir/vt27-$shape"
  edge_begin "vt27-$shape"
  ip netns exec vpsns-client python3 "$BUNDLE/tests/guest/hello.py" --host "$NODE_IP" --shape "$shape" --count 20 \
    >"$out.jsonl" 2>"$out.err" || true
  edge_end
  n="$(grep -c . "$out.jsonl")" || true
  [ "$n" = 20 ] || driver_fail "VT-27 $shape: $n attempts recorded"
  # The driver itself: the ClientHello went out in the intended shape. A
  # connection the server closes partway shows a prefix of the plan.
  case "$shape" in
    records) jq -se 'all(.[]; .records >= 3 and .sent == .planned)' "$out.jsonl" >/dev/null ;;
    segments) jq -se 'all(.[]; (.planned | length) == 4 and (.sent | length) >= 1
        and .sent == .planned[0:(.sent | length)] and ((.sent | length) == 4 or has("error"))
        and ([.gaps, [0.1, 0.2, 0.3]] | transpose | all(.[0] == null or .[0] >= .[1])))' "$out.jsonl" >/dev/null ;;
    large) jq -se 'all(.[]; (.groups | index("X25519MLKEM768")) != null and .sent == .planned
        and (.planned | length) == 1)' "$out.jsonl" >/dev/null ;;
  esac || driver_fail "VT-27 $shape: the ClientHello was not sent in that shape"
  ok="$(jq -s '[.[] | select(.ok)] | length' "$out.jsonl")"
  served="$(jq -s '[.[] | select(.sni == "target.example" and any(.requests[]; .status == 200))] | length' \
    "$out-standin.jsonl")"
  printf '%s\n' "$shape: client got the body $ok of $n" "stand-in served $served" "$(cat "$out-edge.txt")" \
    "pieces sent of $(jq -s '.[0].planned | length' "$out.jsonl"): $(jq -rs '[.[] | .sent | length] | group_by(.)
      | map("\(.[0]) in \(length)") | join(", ")' "$out.jsonl")" >"$out.txt"
  { [ "$ok" = 20 ] && [ "$served" = 20 ]; } ||
    fail "VT-27 $shape: not every connection was forwarded ($(paste -sd ';' "$out.txt"))"
  only_target "VT-27 $shape" "vt27-$shape" 20 target.example
}

# VT-28: cross-authority probes over the node, SNI target.example with
# Host: other.example over HTTP/1.1 and :authority other.example over h2 (curl
# turns the Host header into :authority, detailed design 10, DO-8). With the
# stand-in routing by SNI, the client must not get other.example's content.
# Against the stand-in routing by Host the probes are only recorded: they show
# that the boundary does not look inside TLS (detailed design 17). Under
# both, the stand-in got the two probes and they were only forwarded to
# target, judged once the stand-in routes by SNI again.
phase_vt28() {
  local mode proto
  for mode in strict cross; do
    standin "$mode"
    edge_begin "vt28-$mode"
    for proto in http1.1 http2; do
      client_curl "vt28-$mode-$proto" "--$proto" --resolve "target.example:443:$NODE_IP" -H 'Host: other.example' \
        https://target.example/
    done
    edge_end
    # The driver itself: both probes reached the stand-in with SNI
    # target.example and authority other.example.
    jq -se 'any(.[]; .sni == "target.example" and any(.requests[]; .proto == "http/1.1" and .host == "other.example"))
      and any(.[]; .sni == "target.example" and any(.requests[]; .proto == "h2" and .authority == "other.example"))' \
      "$phase_dir/vt28-$mode-standin.jsonl" >/dev/null ||
      { standin strict; driver_fail "VT-28 $mode: the probes did not reach the stand-in as intended"; }
    for proto in http1.1 http2; do
      printf '%s %s: %s, body %s\n' "$mode" "$proto" "$(cat "$phase_dir/vt28-$mode-$proto.result")" \
        "$(head -c 64 "$phase_dir/vt28-$mode-$proto.body" | tr -c '[:print:]' ' ')"
    done >>"$phase_dir/vt28.txt"
  done
  standin strict
  for mode in strict cross; do
    only_target "VT-28 $mode" "vt28-$mode" 2 target.example other.example
  done
  for proto in http1.1 http2; do
    ! grep -q 'stand-in other.example' "$phase_dir/vt28-strict-$proto.body" ||
      fail "VT-28: $proto with Host other.example got other.example's content from the stand-in routing by SNI"
  done
}

# vt29_side NAME ADDRESS [PREFIX...]: the handshake and the response of the
# stand-in at ADDRESS:443 with SNI target.example, as key=value lines in
# NAME.txt; PREFIX runs the commands in a namespace.
vt29_side() {
  local name="$1" addr="$2" out="$phase_dir/vt29-$1" code version size connect app first
  shift 2
  "$@" timeout 15 openssl s_client -connect "$addr:443" -servername target.example -alpn h2,http/1.1 \
    </dev/null >"$out.tls" 2>&1 || true
  read -r code version size connect app first < <("$@" curl -q -sS --noproxy '*' --max-time 20 \
    --resolve "target.example:443:$addr" -o "$out.body" \
    -w '%{http_code} %{http_version} %{size_download} %{time_connect} %{time_appconnect} %{time_starttransfer}\n' \
    https://target.example/ 2>"$out.curl-err" || true)
  {
    printf 'protocol=%s\n' "$(sed -n 's/^ *Protocol *: *//p' "$out.tls" | head -1)"
    printf 'cipher=%s\n' "$(sed -n 's/^New, [^,]*, Cipher is //p' "$out.tls" | head -1)"
    printf 'group=%s\n' "$(sed -n 's/^Negotiated TLS1.3 group: //p' "$out.tls" | head -1)"
    printf 'alpn=%s\n' "$(sed -n 's/^ALPN protocol: //p' "$out.tls" | head -1)"
    printf 'verify=%s\n' "$(sed -n 's/^Verify return code: //p' "$out.tls" | head -1)"
    printf 'certificate_sha256=%s\n' "$(openssl x509 -noout -fingerprint -sha256 <"$out.tls" 2>/dev/null | sed 's/.*=//')"
    printf 'http_status=%s\n' "${code-}"
    printf 'http_version=%s\n' "${version-}"
    printf 'body_bytes=%s\n' "${size-}"
    printf 'body_sha256=%s\n' "$(sha256sum <"$out.body" 2>/dev/null | cut -d' ' -f1)"
  } >"$out.txt"
  printf '%s: connect %s s, TLS done %s s, first byte %s s\n' "$name" "${connect-}" "${app-}" "${first-}" \
    >>"$phase_dir/vt29-timings.txt"
}

# VT-29: the stand-in reached from the guest directly and over the node's 443,
# both with SNI target.example, compared. Only recorded (verification plan
# VT-29); the phase fails only if a side could not be measured.
phase_vt29() {
  local key d n
  vt29_side direct "$STANDIN"
  vt29_side node "$NODE_IP" ip netns exec vpsns-client
  for key in protocol cipher group alpn verify certificate_sha256 http_status http_version body_bytes body_sha256; do
    d="$(sed -n "s/^$key=//p" "$phase_dir/vt29-direct.txt")"
    n="$(sed -n "s/^$key=//p" "$phase_dir/vt29-node.txt")"
    if [ "$d" = "$n" ]; then
      printf '%s: same (%s)\n' "$key" "$d"
    else
      printf '%s: direct %s, node %s\n' "$key" "$d" "$n"
    fi
  done >"$phase_dir/vt29.txt"
  for d in direct node; do
    { grep -qx 'protocol=TLSv1.3' "$phase_dir/vt29-$d.txt" && grep -qx 'http_status=200' "$phase_dir/vt29-$d.txt"; } ||
      fail "VT-29: the $d side could not be measured"
  done
}

# VT-30 and VT-31 (detailed design 9.8): the test vectors come from the geo
# data the release bundles, chosen at run time (verification plan 3.7), so the
# repository names none: the first domain of type Domain or Full in
# geosite:cn, and the second address of the first IPv4 block of at most /30
# and of the first IPv6 block of at most /126 in geoip:cn
# (tests/guest/geodat.py). The choice depends only on the files, so each
# phase makes it again.
readonly GEO_DIR="${XRAY_CONFIG%/*}"

# geo_pick site|ip|ip6 CODE: the vector of that list, on standard output.
geo_pick() {
  local file=geosite.dat
  case "$1" in
    ip | ip6) file=geoip.dat ;;
  esac
  python3 "$BUNDLE/tests/guest/geodat.py" "$1" "$GEO_DIR/$file" "$2" ||
    driver_fail "no test vector for $1 $2 in the bundled $file"
}

# route_test CASE INBOUND_TAG FIELD VALUE: one query to the panel's route test
# (POST panel/api/xray/routeTest, detailed design 19), which asks the running
# core which outbound it would pick, without sending traffic. FIELD is domain
# or ip. The answer goes to routes.jsonl. The form ends without a newline: the
# panel takes form values as sent, and a newline after the last one would
# make the tag one that no rule names.
route_test() {
  jq -jn --arg t "$2" --arg f "$3" --arg v "$4" '"\($f)=\($v | @uri)&port=443&network=tcp&inboundTag=\($t | @uri)"' \
    >"$PRIVATE/route-test-form"
  panel_api POST xray/routeTest "$PRIVATE/route-test-form" application/x-www-form-urlencoded
  jq -c --arg c "$1" --arg f "$3" --arg v "$4" '{case: $c, query: "\($f) \($v)", matched: .obj.matched,
    outboundTag: .obj.outboundTag}' "$PANEL_OUT" >>"$phase_dir/routes.jsonl"
}

# route_is CASE MATCHED TAG: the answer of that case.
route_is() {
  jq -se --arg c "$1" --argjson m "$2" --arg t "$3" '[.[] | select(.case == $c)]
    | length == 1 and .[0].matched == $m and .[0].outboundTag == $t' "$phase_dir/routes.jsonl" >/dev/null
}

# VT-30: Mihomo as in VT-20 asks the node for five names over plain HTTP,
# each its own case. 1 the geoip:cn address, 2 cn-ip.example (on it), 4
# private.example (on the second address without a service): the finalRules
# of direct block them, so the error log has the blocked target and the
# client gets no answer; the pinned core does not end such a connection in
# time (#7238), so curl gives up after 15 s. 3 the geosite:cn domain (on the
# stand-in) gets the stand-in's answer to an unknown Host, 5 probe.example its
# content. Every request goes from the REALITY inbound to direct with no rule
# matched, and the egress isolation passes: a connection to the geoip:cn
# address that got through would leave by the uplink.
phase_vt30() {
  local reality cn_domain cn_ipv4 i name addr
  reality="$(xray_tag 443)"
  cn_domain="$(geo_pick site cn)"
  cn_ipv4="$(geo_pick ip cn)"
  { (cd "$GEO_DIR" && sha256sum geosite.dat geoip.dat); printf '%s\n' "geosite:cn $cn_domain" "geoip:cn $cn_ipv4"; } \
    >"$phase_dir/vt30-vectors.txt"
  mihomo_up main 7890
  i=0
  for name in "$cn_ipv4" cn-ip.example "$cn_domain" private.example probe.example; do
    i=$((i + 1))
    edge_begin "vt30-$i"
    client_curl "vt30-$i" --max-time 15 -x http://127.0.0.1:7890 "http://$name/"
    edge_end
    printf '%s %s: %s\n' "$i" "$name" "$(cat "$phase_dir/vt30-$i.result")" >>"$phase_dir/vt30.txt"
    grep -qF "accepted tcp:$name:80 [$reality >> direct]" "$phase_dir/vt30-$i-access.txt" ||
      fail "VT-30 $i: the access log does not show $name from the REALITY inbound to direct with no rule matched"
    case "$i" in
      1 | 2 | 4)
        addr="$cn_ipv4"
        [ "$i" != 4 ] || addr="$PRIVATE4"
        [ "$CURL_HTTP" = 000 ] || fail "VT-30 $i: $name got an answer (HTTP $CURL_HTTP)"
        grep -qF "blocked target: tcp:$addr:80" "$phase_dir/vt30-$i-error.txt" ||
          fail "VT-30 $i: the error log has no blocked target tcp:$addr:80 for $name"
        ;;
      3)
        { [ "$CURL_HTTP" = 404 ] && jq -se --arg h "$name" 'any(.[]; .plain and .requests[0].host == $h)' \
          "$phase_dir/vt30-$i-standin.jsonl" >/dev/null; } ||
          fail "VT-30 $i: $name did not get the stand-in's answer to an unknown Host"
        ;;
      5)
        { [ "$CURL_RC" = 0 ] && [ "$CURL_HTTP" = 200 ] && grep -qx 'stand-in probe.example' "$phase_dir/vt30-$i.body" &&
          jq -se 'any(.[]; .plain and .requests[0].host == "probe.example")' "$phase_dir/vt30-$i-standin.jsonl" \
            >/dev/null; } || fail 'VT-30 5: http://probe.example/ over the node failed'
        ;;
    esac
    edge_isolated "VT-30 $i" "vt30-$i" "$cn_domain" cn-ip.example private.example probe.example
  done
  ! grep -qF " > $PRIVATE4." "$phase_dir/vt30-4-syn.txt" || fail "VT-30 4: a SYN went to $PRIVATE4"
  mihomo_log main
}

# VT-31 ①: tests/guest/udpsend.py sends ten datagrams through Mihomo's SOCKS5
# UDP to the echo port of the geoip:cn address, as an address. The node
# routes them from the REALITY inbound to direct with no rule matched, and
# the finalRules of direct drop them without a log line, so the egress
# isolation is the evidence that none left the guest.
phase_vt31() {
  local reality cn_ipv4 total direct
  reality="$(xray_tag 443)"
  cn_ipv4="$(geo_pick ip cn)"
  printf 'geoip:cn %s\n' "$cn_ipv4" >"$phase_dir/vt31-vectors.txt"
  mihomo_up main 7890
  edge_begin vt31
  ip netns exec vpsns-client python3 "$BUNDLE/tests/guest/udpsend.py" --proxy 127.0.0.1:7890 --host "$cn_ipv4" \
    --port "$UDP_ECHO_PORT" --count 10 >"$phase_dir/vt31.jsonl"
  edge_end
  mihomo_log main
  jq -e '.sent == 10 and (has("error") | not)' "$phase_dir/vt31.jsonl" >/dev/null ||
    fail "VT-31: the client did not send ten datagrams to $cn_ipv4"
  total="$(grep -cF ' accepted udp:' "$phase_dir/vt31-access.txt" || true)"
  direct="$(grep -cF " accepted udp:$cn_ipv4:$UDP_ECHO_PORT [$reality >> direct]" "$phase_dir/vt31-access.txt" || true)"
  { [ "$total" -ge 1 ] && [ "$direct" = "$total" ]; } ||
    fail "VT-31: not every UDP line of the access log ($direct of $total) is $cn_ipv4 from the REALITY inbound to direct"
  edge_isolated VT-31 vt31
}

# ---------------------------------------------------------------------------
# FR-13 (detailed design 9.9 to 9.11; verification plan 3.3, 3.6, 4.5): the
# overlay with an IPv6 /64 on the stand-in's veth, deployed with FR-13 enabled
# (and once with it off); the dual-stack stand-in; the egress isolation;
# VT-32 to VT-34; VT-16 on that overlay. The cases, the regressions and the
# FR-13 injections of VT-71 boot overlays of the deployed disk.

# The guest's end of the stand-in's veth (phase network of m1.sh).
readonly GUEST4=198.51.100.1
readonly GUEST6=2001:db8:0:6::1
readonly STANDIN6=2001:db8:0:6::2
readonly GUEST6_EXTRA=2001:db8:0:6::3
readonly UDP_ECHO_PORT=7
readonly FR13_INPUT="$PRIVATE/fr13.input"
# The exception of verification plan 3.6 on this overlay: both stand-in
# addresses, first in the finalRules of direct and of ai-ipv6.
readonly STANDIN_RULE6='{"action":"allow","ip":["198.51.100.2","2001:db8:0:6::2"]}'
readonly HOSTS_MARK='# vps-fr13'
readonly ISOLATION_CHAIN=VPS-ISOLATION
# VT-34: an address on the /64 that is not the stand-in's. The exception of
# verification plan 3.6 names only the stand-in, so the finalRules of
# ai-ipv6 block it as a private address.
readonly BLOCKED6=2001:db8:0:6::9

# IPv6 on the stand-in's veth only: no router advertisements, no temporary
# addresses, no duplicate address detection, so that the one global address
# is usable at once. The guest's IPv6 default route points into the stand-in
# namespace; the client namespace stays IPv4 only (verification plan 3.3).
phase_fr13_net() {
  local conf
  for conf in accept_ra=0 autoconf=0 use_tempaddr=0 disable_ipv6=0; do
    sysctl -q -w "net.ipv6.conf.vps-standin0.$conf"
    ip netns exec vpsns-standin sysctl -q -w "net.ipv6.conf.eth0.$conf"
  done
  ip netns exec vpsns-standin sysctl -q -w net.ipv6.conf.all.disable_ipv6=0
  ip -6 addr add "$GUEST6/64" dev vps-standin0 nodad
  ip -n vpsns-standin -6 addr add "$STANDIN6/64" dev eth0 nodad
  ip -6 route add default via "$STANDIN6" dev vps-standin0
  capture ping6 ping -6 -c 1 -W 5 "$STANDIN6"
  expect_rc ping6 0
  { ip -br addr; echo '== -6 route'; ip -6 route; } >"$phase_dir/addresses.txt"
  [ "$(vps_fn ipv6_egress_facts)" = '1 0 1' ] || fail 'the guest does not have exactly one usable IPv6 address and route'
}

# A new boot of the disk deployed with FR-13 enabled, before the cases and
# each VT-71 injection: the namespaces again, and the guest's IPv6. The
# stand-in starts in fr13-prep.
phase_fr13_boot() {
  settle
  test_namespaces
  capture client-ping ip netns exec vpsns-client ping -c 1 -W 5 192.0.2.1
  expect_rc client-ping 0
  phase_fr13_net
  wait_xui_stable
}

phase_fr13_deploy() {
  write_input "$FR13_INPUT" ipv6_ai_egress=on
  full_deploy fr13-deploy "$FR13_INPUT"
}

# VT-16 on the overlay with FR-13 enabled (verification plan 4.5), right after
# the deploy, before fr13-prep saves the template again: as on the main
# configuration, with the FR-13 rule sixth and the ai-ipv6 outbound last.
phase_fr13_vt16() {
  collect_markers
  vt16_judge fr13 on
  scan_markers
}

# fr13_hosts NAME [4|6|ADDRESS]...: /etc/hosts maps NAME to the stand-in's
# IPv4 address, its IPv6 address, another address, or, with nothing given,
# to nothing; the lines carry HOSTS_MARK. Go reads the hosts file again at
# most every five seconds, so the core sees the change after the wait. The
# test names of m2-sni use it too (sni_names).
fr13_hosts() {
  local name="$1" kind
  grep -vF -- " $name $HOSTS_MARK" /etc/hosts >"$PRIVATE/hosts.new" || true
  for kind in "${@:2}"; do
    case "$kind" in
      4) printf '%s %s %s\n' "$STANDIN" "$name" "$HOSTS_MARK" ;;
      6) printf '%s %s %s\n' "$STANDIN6" "$name" "$HOSTS_MARK" ;;
      *) printf '%s %s %s\n' "$kind" "$name" "$HOSTS_MARK" ;;
    esac >>"$PRIVATE/hosts.new"
  done
  cat "$PRIVATE/hosts.new" >/etc/hosts
  sleep 6
}

# The dual-stack stand-in (verification plan 3.6), serving the two test
# domains, the deviations with both stand-in addresses, and the test names of
# m2-sni for the regressions (detailed design 9.11).
phase_fr13_prep() {
  local openai anthropic
  openai="$(geo_pick site openai)"
  anthropic="$(geo_pick site anthropic)"
  standin strict --listen6 "$STANDIN6" --udp-port "$UDP_ECHO_PORT" --host "$openai" --host "$anthropic"
  sni_prep "$STANDIN_RULE6"
  sni_names
  capture standin-http4 curl -q -fsS --noproxy '*' --max-time 10 -o /dev/null -H 'Host: probe.example' \
    "http://$STANDIN/"
  expect_rc standin-http4 0
  capture standin-http6 curl -q -fsS --noproxy '*' --max-time 10 -o /dev/null -H 'Host: probe.example' \
    "http://[$STANDIN6]/"
  expect_rc standin-http6 0
  { ls -l /etc/resolv.conf; cat /etc/resolv.conf; } >"$phase_dir/resolv.txt" 2>&1
  printf '%s\n' 'deviation: new connections of the guest through the user-network uplink are rejected and counted during the FR-13 cases (verification plan 3.6)' \
    >>"$phase_dir/deviations.txt"
}

# isolation_on: verification plan 3.6. New connections that the guest opens
# through the user-network uplink, DNS queries included, are logged, rejected
# and counted, port 53 apart from the rest. Connections the runner forwards
# in are not new in that direction. Zeroes the counters.
#
# The rejected DNS queries come from systemd-resolved, which hides who asked
# it (runs 41488828274 and 41571076881). So the isolation also starts two
# diagnostics, as units that outlive the phase's session until the next
# isolation_on: a capture of the queries that local processes send to the
# resolver stub on loopback, and every 0.2 s the sockets to port 53 with
# their processes. isolation_counts archives both; they are not judged. It
# also sets the resolver's log level to debug, which names what is looked
# up, also for clients that ask over D-Bus or Varlink rather than port 53;
# isolation_judge reads that log.
ISOLATION_SINCE=''
readonly DNS_DIAG_UNITS=(vps-dnsdiag-capture vps-dnsdiag-sockets)
isolation_on() {
  local up cmd unit
  up="$(ip -j -4 route show default | jq -r 'if length == 1 then .[0].dev else empty end')"
  [ -n "$up" ] || driver_fail 'no single IPv4 default route for the egress isolation'
  for cmd in iptables ip6tables; do
    if "$cmd" -w -N "$ISOLATION_CHAIN" 2>/dev/null; then
      "$cmd" -w -A "$ISOLATION_CHAIN" -j LOG --log-prefix 'vps-isolation: ' --log-uid
      "$cmd" -w -A "$ISOLATION_CHAIN" -p udp --dport 53 -j REJECT
      "$cmd" -w -A "$ISOLATION_CHAIN" -p tcp --dport 53 -j REJECT
      "$cmd" -w -A "$ISOLATION_CHAIN" -j REJECT
      "$cmd" -w -I OUTPUT 1 -o "$up" -m conntrack --ctstate NEW -j "$ISOLATION_CHAIN"
    fi
    "$cmd" -w -Z "$ISOLATION_CHAIN"
  done
  # Debian's apt-listchanges.timer starts apt-listchanges.service every hour
  # until the service has fetched its database; in run 41580793882 those
  # fetches made systemd-resolved send 504 rejected DNS queries. Like the
  # time sync, it stops for the cases.
  systemctl stop apt-listchanges.timer apt-listchanges.service 2>/dev/null || true
  for unit in "${DNS_DIAG_UNITS[@]}"; do
    systemctl stop "$unit" 2>/dev/null || true
    systemctl reset-failed "$unit" 2>/dev/null || true
  done
  rm -f "$PRIVATE/dnsdiag.pcap" "$PRIVATE/dnsdiag.err" "$PRIVATE/dnsdiag-sockets.txt"
  systemd-run --quiet --unit vps-dnsdiag-capture -p "StandardError=file:$PRIVATE/dnsdiag.err" -- \
    tcpdump -Z root -i lo -nn -U -w "$PRIVATE/dnsdiag.pcap" 'port 53'
  systemd-run --quiet --unit vps-dnsdiag-sockets -p "StandardOutput=file:$PRIVATE/dnsdiag-sockets.txt" -- \
    bash -c 'while :; do ss -Htunap "( dport = :53 )" 2>/dev/null || true; sleep 0.2; done'
  for _ in $(seq 50); do
    ! grep -qs 'listening on' "$PRIVATE/dnsdiag.err" || break
    sleep 0.2
  done
  grep -qs 'listening on' "$PRIVATE/dnsdiag.err" || driver_fail 'the DNS capture on loopback did not start'
  resolvectl log-level debug
  [ "$(resolvectl log-level)" = debug ] || driver_fail 'the log level of systemd-resolved is not debug'
  ISOLATION_SINCE="$(date '+%Y-%m-%d %H:%M:%S')"
}

# isolation_counts NAME: "DNS OTHER" rejected since isolation_on, written with
# the logged packets to NAME-isolation.txt; the diagnostics so far to
# NAME-dns-queries.txt (one line per query to the stub),
# NAME-dns-sockets.txt (the sampled sockets without their local address,
# counted) and NAME-resolved.txt (the resolver's log).
isolation_counts() {
  local cmd dns=0 other=0 packets
  for cmd in iptables ip6tables; do
    mapfile -t packets < <("$cmd" -w -L "$ISOLATION_CHAIN" -v -x -n | awk 'NR > 2 { print $1 }')
    [ "${#packets[@]}" = 4 ] || driver_fail "the $cmd isolation chain does not have four rules"
    dns=$((dns + packets[1] + packets[2]))
    other=$((other + packets[3]))
  done
  {
    printf 'rejected since %s: DNS %s, other %s\n' "$ISOLATION_SINCE" "$dns" "$other"
    journalctl -q -k --since "$ISOLATION_SINCE" -g 'vps-isolation: ' -o short-iso 2>/dev/null || true
  } >"$phase_dir/$1-isolation.txt"
  tcpdump -nn -tt -r "$PRIVATE/dnsdiag.pcap" 'dst port 53' >"$phase_dir/$1-dns-queries.txt" 2>/dev/null || true
  awk '{ $5 = ""; print }' "$PRIVATE/dnsdiag-sockets.txt" 2>/dev/null | sort | uniq -c >"$phase_dir/$1-dns-sockets.txt" || true
  journalctl -q -u systemd-resolved --since "$ISOLATION_SINCE" -o short-iso >"$phase_dir/$1-resolved.txt" 2>/dev/null || true
  [ "$(resolvectl log-level)" = debug ] || driver_fail 'systemd-resolved left the debug level during the cases'
  [ -z "$(journalctl -q --since "$ISOLATION_SINCE" -g '^Suppressed [0-9]+ messages from .*systemd-resolved' 2>/dev/null)" ] ||
    driver_fail 'the journal suppressed messages of systemd-resolved, so its log is incomplete'
  printf '%s %s\n' "$dns" "$other"
}

# isolation_judge LABEL NAME DOMAIN...: the egress isolation as the owner
# decided on 2026-11-02 (detailed design 9.10). systemd-resolved sends every
# DNS query of the guest upstream, so the DNS count cannot tell the cases
# from background lookups, such as the public-IP check that 3X-UI's status
# task runs every few minutes. The isolation passes when it rejected nothing
# but DNS and the resolver's log since isolation_on has no lookup of any of
# the test domains DOMAIN; the rejected DNS queries and the names asked for
# are archived, not judged.
isolation_judge() {
  local counts
  counts="$(isolation_counts "$2")"
  isolation_passed "$1" "$2" "$counts" "${@:3}"
}

# isolation_passed LABEL NAME COUNTS DOMAIN...: COUNTS, the "DNS OTHER" of
# isolation_counts NAME, has nothing but DNS, and the resolver's log that it
# archived has no lookup of a DOMAIN.
isolation_passed() {
  local domain
  [ "${3#* }" = 0 ] || fail "$1: the egress isolation rejected ${3#* } connections other than DNS"
  for domain in "${@:4}"; do
    ! resolved_asked "$2" "$domain" || fail "$1: systemd-resolved was asked for $domain"
  done
}

# resolved_asked NAME DOMAIN: whether the resolver's log that
# isolation_counts NAME archived has a lookup of DOMAIN.
resolved_asked() {
  grep -qiF -- "Looking up RR for $2 IN " "$phase_dir/$1-resolved.txt"
}

# fr13_begin NAME / fr13_end: edge_begin and edge_end for the dual-stack
# stand-in: the new lines of the three logs (edge_logs), and on the guest's
# veth towards the stand-in the SYNs to the HTTP port and the UDP datagrams
# to each of its two addresses. The capture also keeps every other IPv6
# packet: the guest's IPv6 default route uses this veth (VT-31 ②). tcpdump's
# tcp[] does not reach into IPv6, so SYNs are taken from the decoded flags.
# Every REALITY handshake also makes the node dial its target, target.example
# on the stand-in's IPv4 port 443; those SYNs are counted apart.
fr13_begin() {
  EDGE_NAME="$1"
  edge_marks
  tcpdump -Z root -i vps-standin0 -nn -U -w "$PRIVATE/edge-$1.pcap" "host $STANDIN or ip6" \
    2>"$PRIVATE/edge-$1.err" &
  EDGE_PID=$!
  for _ in $(seq 50); do
    ! grep -q 'listening on' "$PRIVATE/edge-$1.err" || return 0
    sleep 0.2
  done
  driver_fail 'tcpdump did not start'
}

fr13_end() {
  local n="$EDGE_NAME" kind address
  sleep 3
  kill -INT "$EDGE_PID"
  wait "$EDGE_PID" || true
  edge_logs "$n"
  for kind in 4 6; do
    address="$STANDIN"
    [ "$kind" = 4 ] || address="$STANDIN6"
    tcpdump -nn -tt -r "$PRIVATE/edge-$n.pcap" "tcp and dst host $address and dst port 80" 2>/dev/null |
      awk '/Flags \[S\],/' >"$phase_dir/$n-syn$kind.txt"
    tcpdump -nn -tt -r "$PRIVATE/edge-$n.pcap" "udp and dst host $address" >"$phase_dir/$n-udp$kind.txt" 2>/dev/null
  done
  tcpdump -nn -tt -r "$PRIVATE/edge-$n.pcap" "tcp and dst host $STANDIN and dst port 443" 2>/dev/null |
    awk '/Flags \[S\],/' >"$phase_dir/$n-syn4-target.txt"
  printf 'access log %s lines, stand-in %s records; SYN to port 80 on IPv4 %s, on IPv6 %s; UDP to IPv4 %s, to IPv6 %s; SYN to the target on IPv4 port 443 %s\n' \
    "$(grep -c . "$phase_dir/$n-access.txt")" "$(grep -c . "$phase_dir/$n-standin.jsonl")" \
    "$(grep -c . "$phase_dir/$n-syn4.txt")" "$(grep -c . "$phase_dir/$n-syn6.txt")" \
    "$(grep -c . "$phase_dir/$n-udp4.txt")" "$(grep -c . "$phase_dir/$n-udp6.txt")" \
    "$(grep -c . "$phase_dir/$n-syn4-target.txt")" >"$phase_dir/$n-edge.txt"
}

# fr13_get CASE NAME COUNT: COUNT plain HTTP requests for NAME over the node
# (Mihomo in global mode, as in VT-20); writes CASE.txt with one line per
# request and sets FR13_OK to how many got 200 with the stand-in's body for
# NAME.
FR13_OK=0
fr13_get() {
  local i
  FR13_OK=0
  : >"$phase_dir/$1.txt"
  for i in $(seq "$3"); do
    client_curl "$1-$i" -x http://127.0.0.1:7890 "http://$2/"
    printf '%s: curl exit %s, HTTP %s\n' "$i" "$CURL_RC" "$CURL_HTTP" >>"$phase_dir/$1.txt"
    if [ "$CURL_RC" = 0 ] && [ "$CURL_HTTP" = 200 ] && grep -qxF "stand-in $2" "$phase_dir/$1-$i.body"; then
      FR13_OK=$((FR13_OK + 1))
    fi
  done
}

# fr13_tcp LABEL CASE NAME COUNT FAMILY [SOURCE]: the judgment of one case
# that succeeds over TCP: the stand-in's HTTP service got exactly COUNT
# connections for NAME, all on its address of FAMILY (4 or 6) and from SOURCE
# (default the guest's address of that family on the veth); no SYN went to
# its HTTP port of the other family; every other TCP connection to the
# stand-in is the node reaching its target (target.example on IPv4 port 443,
# see fr13_end); the access log routed each request from the REALITY inbound
# to ai-ipv6.
fr13_tcp() {
  local label="$1 $2" case="$2" name="$3" count="$4" reality address source other
  if [ "$5" = 6 ]; then
    address="$STANDIN6" source="${6:-$GUEST6}" other=4
  else
    address="$STANDIN" source="${6:-$GUEST4}" other=6
  fi
  reality="$(xray_tag 443)"
  jq -se --arg h "$name" --argjson c "$count" --arg l "$address:80" --arg s "$source" '[.[] | select(.plain)]
    | length == $c and all(.[]; .local == $l and (.peer | sub(":[0-9]+$"; "")) == $s
      and .requests[0].host == $h and .requests[0].status == 200)' "$phase_dir/$case-standin.jsonl" >/dev/null ||
    fail "$label: the stand-in did not get exactly $count HTTP connections for $name on $address from $source"
  fr13_only_target "$label" "$case"
  [ ! -s "$phase_dir/$case-syn$other.txt" ] || fail "$label: a SYN went to the stand-in's IPv$other HTTP port"
  [ "$(grep -cF "accepted tcp:$name:80 [$reality -> ai-ipv6]" "$phase_dir/$case-access.txt")" = "$count" ] ||
    fail "$label: the access log does not route each request for $name from the REALITY inbound to ai-ipv6"
}

# fr13_only_target LABEL CASE: every TCP connection of the case to the
# stand-in other than its HTTP service is the node reaching its target.
fr13_only_target() {
  jq -se --arg t "$STANDIN:443" 'all(.[] | select((.plain or .udp) | not); .local == $t and .sni == "target.example")' \
    "$phase_dir/$2-standin.jsonl" >/dev/null ||
    fail "$1: the stand-in got a TCP connection that is neither HTTP nor the node reaching its target"
}

# VT-32, TCP. The route test first; then the two test domains on both
# stand-in addresses, ten requests each; one of them on the IPv6 address
# only, ten requests; check; a second address on the /64, check and one
# request. The egress isolation is on throughout; tests/vm.py judges the two
# check results.
phase_vt32() {
  local reality openai anthropic seen
  reality="$(xray_tag 443)"
  openai="$(geo_pick site openai)"
  anthropic="$(geo_pick site anthropic)"
  printf '%s\n' "geosite:openai: $openai" "geosite:anthropic: $anthropic" >"$phase_dir/vt32-domains.txt"
  stop_time_sync
  isolation_on
  panel_login
  rm -f "$phase_dir/routes.jsonl"
  route_test openai "$reality" domain "$openai"
  route_test anthropic "$reality" domain "$anthropic"
  jq -r '"\(.case) (\(.query)): matched \(.matched), outbound \(if .outboundTag == "" then "none" else .outboundTag end)"' \
    "$phase_dir/routes.jsonl" >"$phase_dir/vt32-routes.txt"
  route_is openai true ai-ipv6 || fail "VT-32: $openai from the REALITY inbound is not routed to ai-ipv6"
  route_is anthropic true ai-ipv6 || fail "VT-32: $anthropic from the REALITY inbound is not routed to ai-ipv6"

  fr13_hosts "$openai" 4 6
  fr13_hosts "$anthropic" 4 6
  mihomo_up main 7890
  fr13_begin vt32-dual-openai
  fr13_get vt32-dual-openai "$openai" 10
  fr13_end
  [ "$FR13_OK" = 10 ] || fail "VT-32: $FR13_OK of 10 requests for $openai (both addresses) succeeded"
  fr13_tcp VT-32 vt32-dual-openai "$openai" 10 6
  fr13_begin vt32-dual-anthropic
  fr13_get vt32-dual-anthropic "$anthropic" 10
  fr13_end
  [ "$FR13_OK" = 10 ] || fail "VT-32: $FR13_OK of 10 requests for $anthropic (both addresses) succeeded"
  fr13_tcp VT-32 vt32-dual-anthropic "$anthropic" 10 6

  fr13_hosts "$anthropic" 6
  fr13_begin vt32-v6only
  fr13_get vt32-v6only "$anthropic" 10
  fr13_end
  [ "$FR13_OK" = 10 ] || fail "VT-32: $FR13_OK of 10 requests for $anthropic (IPv6 only) succeeded"
  fr13_tcp VT-32 vt32-v6only "$anthropic" 10 6
  mihomo_log main

  m2_check check
  isolation_judge VT-32 vt32 "$openai" "$anthropic"

  ip -6 addr add "$GUEST6_EXTRA/64" dev vps-standin0 nodad
  m2_check check-extra
  fr13_begin vt32-extra
  fr13_get vt32-extra "$openai" 1
  fr13_end
  [ "$FR13_OK" = 1 ] || fail "VT-32: the request for $openai after the second address failed"
  seen="$(jq -rs '[.[] | select(.plain) | .peer | sub(":[0-9]+$"; "")] | unique | join(" ")' \
    "$phase_dir/vt32-extra-standin.jsonl")"
  printf 'source address seen by the stand-in with two addresses on the /64: %s\n' "$seen" \
    >"$phase_dir/vt32-extra.txt"
  case "$seen" in
    "$GUEST6" | "$GUEST6_EXTRA") fr13_tcp VT-32 vt32-extra "$openai" 1 6 "$seen" ;;
    *) fail "VT-32: after the second address the stand-in saw the source $seen" ;;
  esac
  isolation_judge 'VT-32 after the second address' vt32-extra "$openai" "$anthropic"
}

# VT-32, UDP: tests/guest/udpsend.py sends ten datagrams to each test domain,
# on both stand-in addresses, as a domain through Mihomo's SOCKS5 UDP to the
# stand-in's echo port. Mihomo resolves the destination of UDP itself before
# it sends (ResolveUDP in adapter/outbound/vless.go at v1.19.33) and does not
# read the guest's hosts file, so it gets the two names in its own hosts
# table, as a client with its own DNS would. The node then receives an IP
# literal, which the FR-13 rule does not match: judged as accepted in D40
# (requirements), not as verification plan 4.5 expects. Every UDP line of the
# access log is a stand-in address from the REALITY inbound to blocked, by the
# template's geoip:private rule, since the stand-ins are private addresses (a
# public address falls through to direct); none names a test domain, and no
# datagram reaches the stand-in. A test domain in the access log means
# Mihomo has stopped resolving UDP itself: review D40.
phase_vt32_udp() {
  local openai anthropic
  openai="$(geo_pick site openai)"
  anthropic="$(geo_pick site anthropic)"
  stop_time_sync
  isolation_on
  fr13_hosts "$openai" 4 6
  fr13_hosts "$anthropic" 4 6
  mihomo_up main 7890 hosts "$(fr13_udp_hosts "$openai" "$anthropic")"
  fr13_begin vt32-udp
  fr13_udp_send vt32-udp "$openai" "$anthropic"
  fr13_end
  mihomo_log main
  isolation_judge 'VT-32 UDP' vt32-udp "$openai" "$anthropic"
  fr13_udp_judge 'VT-32 UDP' vt32-udp "$openai" "$anthropic"
}

# VT-32 ③ ④, sniffing (requirements D52; detailed design 9.9). Both test
# domains on both stand-in addresses. ③ curl asks Mihomo's SOCKS5 ten times
# for http://198.51.100.2/ with Host the first test domain; the URL names an
# address and Mihomo has no sniffer, so the node gets the address. The
# REALITY inbound sniffs the Host, and the FR-13 rule sends each request to
# ai-ipv6 and so to the IPv6 stand-in; the access log keeps the address that
# the inbound received. ④ tests/guest/quicinit.py builds a QUIC Initial whose
# ClientHello names the first test domain, and udpsend.py sends it three
# times to the stand-in's echo port, as an address, over Mihomo's SOCKS5 UDP
# (XUDP to the node). ④ is only recorded: which stand-in got it, the
# sniffed domains, the outbounds of the access log.
phase_vt32_sniff() {
  local reality openai anthropic i ok=0 v4 v6 sniffed
  reality="$(xray_tag 443)"
  openai="$(geo_pick site openai)"
  anthropic="$(geo_pick site anthropic)"
  printf '%s\n' "geosite:openai: $openai" "geosite:anthropic: $anthropic" >"$phase_dir/vt32-sniff-domains.txt"
  stop_time_sync
  isolation_on
  fr13_hosts "$openai" 4 6
  fr13_hosts "$anthropic" 4 6
  mihomo_up main 7890
  fr13_begin vt32-sniff-http
  : >"$phase_dir/vt32-sniff-http.txt"
  for i in $(seq 10); do
    client_curl "vt32-sniff-http-$i" -x socks5://127.0.0.1:7890 -H "Host: $openai" "http://$STANDIN/"
    printf '%s: curl exit %s, HTTP %s\n' "$i" "$CURL_RC" "$CURL_HTTP" >>"$phase_dir/vt32-sniff-http.txt"
    if [ "$CURL_RC" = 0 ] && [ "$CURL_HTTP" = 200 ] && grep -qxF "stand-in $openai" "$phase_dir/vt32-sniff-http-$i.body"
    then
      ok=$((ok + 1))
    fi
  done
  fr13_end
  [ "$ok" = 10 ] || fail "VT-32 ③: $ok of 10 requests for http://$STANDIN/ with Host $openai succeeded"
  jq -se --arg h "$openai" --arg l "$STANDIN6:80" '[.[] | select(.plain)]
    | length == 10 and all(.[]; .local == $l and .requests[0].host == $h and .requests[0].status == 200)' \
    "$phase_dir/vt32-sniff-http-standin.jsonl" >/dev/null ||
    fail "VT-32 ③: the stand-in did not get exactly 10 HTTP connections for $openai on $STANDIN6"
  fr13_only_target 'VT-32 ③' vt32-sniff-http
  [ ! -s "$phase_dir/vt32-sniff-http-syn4.txt" ] || fail "VT-32 ③: a SYN went to the stand-in's IPv4 HTTP port"
  sniffed="$(awk -v d="$openai" '$NF == d { n++ } END { print n + 0 }' "$phase_dir/vt32-sniff-http-sniffed.txt")"
  [ "$sniffed" = 10 ] || fail "VT-32 ③: the error log has $sniffed lines that sniffed $openai, not 10"
  [ "$(grep -cF "accepted tcp:$STANDIN:80 [$reality -> ai-ipv6]" "$phase_dir/vt32-sniff-http-access.txt")" = 10 ] ||
    fail "VT-32 ③: the access log does not route each request for $STANDIN:80 from the REALITY inbound to ai-ipv6"

  python3 "$BUNDLE/tests/guest/quicinit.py" --sni "$openai" --out "$PRIVATE/quic-initial.bin" \
    >"$phase_dir/vt32-sniff-quic-packet.json" || driver_fail 'VT-32 ④: no QUIC Initial'
  fr13_begin vt32-sniff-quic
  ip netns exec vpsns-client python3 "$BUNDLE/tests/guest/udpsend.py" --proxy 127.0.0.1:7890 --host "$STANDIN" \
    --port "$UDP_ECHO_PORT" --count 3 --payload "$PRIVATE/quic-initial.bin" >"$phase_dir/vt32-sniff-quic.jsonl"
  fr13_end
  mihomo_log main
  v4="$(jq -s --arg l "$STANDIN:$UDP_ECHO_PORT" '[.[] | select(.udp and .local == $l and .size == 1200)] | length' \
    "$phase_dir/vt32-sniff-quic-standin.jsonl")"
  v6="$(jq -s --arg l "$STANDIN6:$UDP_ECHO_PORT" '[.[] | select(.udp and .local == $l and .size == 1200)] | length' \
    "$phase_dir/vt32-sniff-quic-standin.jsonl")"
  sniffed="$(awk -v d="$openai" '$NF == d { n++ } END { print n + 0 }' "$phase_dir/vt32-sniff-quic-sniffed.txt")"
  {
    printf 'client: %s\n' "$(cat "$phase_dir/vt32-sniff-quic.jsonl")"
    printf 'the Initial at the IPv4 stand-in %s times, at the IPv6 stand-in %s times\n' "$v4" "$v6"
    printf 'error log lines that sniffed %s: %s\n' "$openai" "$sniffed"
    printf 'UDP lines of the access log:\n'
    grep -F ' accepted udp:' "$phase_dir/vt32-sniff-quic-access.txt" | sed -E 's/^.* accepted //' | sort | uniq -c || true
    if [ "$v6" -gt 0 ]; then
      printf 'recorded: QUIC over XUDP is sniffed to its domain (verification plan VT-32 ④)\n'
    else
      printf 'recorded: QUIC over XUDP is not sniffed to its domain (verification plan VT-32 ④)\n'
    fi
  } >"$phase_dir/vt32-sniff-quic.txt"
  isolation_judge 'VT-32 sniffing' vt32-sniff "$openai" "$anthropic"
}

# fr13_udp_hosts NAME...: Mihomo's hosts table for the UDP cases, each NAME
# to both stand-in addresses.
fr13_udp_hosts() {
  printf '%s\n' "$@" | jq -cRn --arg v4 "$STANDIN" --arg v6 "$STANDIN6" '[inputs | {(.): [$v4, $v6]}] | add'
}

# fr13_udp_send CASE NAME...: ten datagrams to each NAME, as a domain, through
# Mihomo's SOCKS5 UDP to the stand-in's echo port; one line per NAME in
# CASE.jsonl.
fr13_udp_send() {
  local case="$1" name
  for name in "${@:2}"; do
    ip netns exec vpsns-client python3 "$BUNDLE/tests/guest/udpsend.py" --proxy 127.0.0.1:7890 --host "$name" \
      --port "$UDP_ECHO_PORT" --count 10 >>"$phase_dir/$case.jsonl"
  done
}

# fr13_udp_judge LABEL CASE NAME...: the behaviour accepted in D40 (see
# phase_vt32_udp): the client sent ten datagrams to each NAME; the node never
# received a NAME as the destination; every UDP line of the access log, at
# least two, is a stand-in address from the REALITY inbound to blocked; no
# datagram reached the stand-in or shows in the capture.
fr13_udp_judge() {
  local label="$1" case="$2" name reality total literal
  reality="$(xray_tag 443)"
  grep -F ' accepted udp:' "$phase_dir/$case-access.txt" | sed -E 's/^.* accepted //' | sort | uniq -c \
    >"$phase_dir/$case-node.txt" || true
  for name in "${@:3}"; do
    jq -se --arg h "$name" '[.[] | select(.host == $h)] | length == 1 and .[0].sent == 10 and (.[0] | has("error") | not)' \
      "$phase_dir/$case.jsonl" >/dev/null || fail "$label: the client did not send ten datagrams to $name"
    ! grep -qF " accepted udp:$name:" "$phase_dir/$case-access.txt" ||
      fail "$label: the node received $name as the destination; Mihomo no longer resolves UDP itself, review D40"
  done
  total="$(grep -cF ' accepted udp:' "$phase_dir/$case-access.txt" || true)"
  literal="$(grep -cF -e " accepted udp:$STANDIN:$UDP_ECHO_PORT [$reality -> blocked]" \
    -e " accepted udp:[$STANDIN6]:$UDP_ECHO_PORT [$reality -> blocked]" "$phase_dir/$case-access.txt" || true)"
  [ "$total" -ge 2 ] && [ "$literal" = "$total" ] ||
    fail "$label: not every UDP line of the access log ($literal of $total, at least 2) is a stand-in address to blocked"
  jq -se 'all(.[]; .udp | not)' "$phase_dir/$case-standin.jsonl" >/dev/null ||
    fail "$label: a datagram reached the stand-in"
  [ ! -s "$phase_dir/$case-udp4.txt" ] && [ ! -s "$phase_dir/$case-udp6.txt" ] ||
    fail "$label: the capture has a datagram to the stand-in"
}

# fr13_one_address: VT-32 leaves a second address on the /64; the cases after
# it start again from one address and one default route.
fr13_one_address() {
  if grep -qF " $GUEST6_EXTRA/" <(ip -6 addr show dev vps-standin0); then
    ip -6 addr del "$GUEST6_EXTRA/64" dev vps-standin0
  fi
  [ "$(vps_fn ipv6_egress_facts)" = '1 0 1' ] ||
    driver_fail 'the guest does not have exactly one usable IPv6 address and route'
}

# VT-33 ①, on the overlay with FR-13 enabled. The route test of the two
# stand-in literals from the REALITY inbound does not give ai-ipv6; a test
# domain with only the IPv4 stand-in in the hosts file still goes to ai-ipv6,
# which reaches it over IPv4 (ForceIPv6v4 falls back when there is no IPv6
# address); probe.example goes to direct, by the access log; cn-ip.example
# is blocked by the finalRules of direct, by the error log (detailed design
# 9.8). The egress isolation is on throughout.
phase_vt33() {
  local reality openai cn_ipv4 cn_rc cn_code
  reality="$(xray_tag 443)"
  openai="$(geo_pick site openai)"
  cn_ipv4="$(geo_pick ip cn)"
  printf '%s\n' "geosite:openai: $openai" "geoip:cn: $cn_ipv4" >"$phase_dir/vt33-domains.txt"
  fr13_one_address
  stop_time_sync
  isolation_on
  panel_login
  rm -f "$phase_dir/routes.jsonl"
  route_test literal4 "$reality" ip "$STANDIN"
  route_test literal6 "$reality" ip "$STANDIN6"
  jq -r '"\(.case) (\(.query)): matched \(.matched), outbound \(if .outboundTag == "" then "none" else .outboundTag end)"' \
    "$phase_dir/routes.jsonl" >"$phase_dir/vt33-routes.txt"
  jq -se 'length == 2 and all(.[]; .outboundTag != "ai-ipv6")' "$phase_dir/routes.jsonl" >/dev/null ||
    fail 'VT-33: a stand-in literal from the REALITY inbound would go to ai-ipv6'

  fr13_hosts "$openai" 4
  mihomo_up main 7890
  fr13_begin vt33-v4only
  fr13_get vt33-v4only "$openai" 10
  fr13_end
  [ "$FR13_OK" = 10 ] || fail "VT-33: $FR13_OK of 10 requests for $openai (IPv4 only) succeeded"
  fr13_tcp VT-33 vt33-v4only "$openai" 10 4

  fr13_begin vt33-others
  client_curl vt33-cn --max-time 15 -x http://127.0.0.1:7890 http://cn-ip.example/
  cn_rc="$CURL_RC" cn_code="$CURL_HTTP"
  client_curl vt33-probe -x http://127.0.0.1:7890 http://probe.example/
  fr13_end
  mihomo_log main
  printf '%s\n' "cn-ip.example: curl exit $cn_rc, HTTP $cn_code" "probe.example: curl exit $CURL_RC, HTTP $CURL_HTTP" \
    >"$phase_dir/vt33-others.txt"
  [ "$cn_code" = 000 ] || fail "VT-33: cn-ip.example got an answer (HTTP $cn_code)"
  error_line_has vt33-others "blocked target: tcp:$cn_ipv4:80" ||
    fail "VT-33: the error log has no blocked target tcp:$cn_ipv4:80 for cn-ip.example"
  { [ "$CURL_RC" = 0 ] && [ "$CURL_HTTP" = 200 ] && grep -qx 'stand-in probe.example' "$phase_dir/vt33-probe.body"; } ||
    fail 'VT-33: http://probe.example/ over the node failed'
  grep -qF "accepted tcp:probe.example:80 [$reality >> direct]" "$phase_dir/vt33-others-access.txt" ||
    fail 'VT-33: the access log does not show probe.example from the REALITY inbound to direct'
  isolation_judge VT-33 vt33 "$openai" cn-ip.example
}

# VT-33 ②: the same overlay deployed with FR-13 off.
phase_fr13_off_deploy() { full_deploy fr13-off-deploy "$M2_INPUT"; }

# The database part of VT-16 on that deploy, for its shortId digest: the two
# deploys of the job compare their shortIds (tests/vm.py).
phase_fr13_off_vt16() {
  collect_markers
  vt16_db fr13-off off || fail 'fr13-off: VT-16 database checks failed'
  scan_markers
}

# Neither the template nor the generated config has the outbound or the rule
# of FR-13. A test domain with both stand-in addresses goes to direct, by the
# access log. Its address family is recorded, not judged: direct has no
# domain strategy of its own, and the system's choice between the two
# families is not part of FR-13. tests/vm.py judges check against the M2
# baseline; here, that its two FR-13 items say that FR-13 is off.
phase_vt33_off() {
  local reality openai
  reality="$(xray_tag 443)"
  openai="$(geo_pick site openai)"
  printf 'geosite:openai: %s\n' "$openai" >"$phase_dir/vt33-off-domains.txt"
  stop_time_sync
  isolation_on
  panel_login
  panel_api POST xray/
  jq -e '.obj | fromjson | .xraySetting | ([.outbounds[]? | select(.tag == "ai-ipv6")] | length == 0)
    and ([.routing.rules[]? | select(.outboundTag == "ai-ipv6")] | length == 0)' "$PANEL_OUT" >/dev/null ||
    fail 'VT-33: the Xray template has the outbound or the rule of FR-13'
  jq -e '([.outbounds[] | select(.tag == "ai-ipv6")] | length == 0)
    and ([.routing.rules[] | select(.outboundTag == "ai-ipv6")] | length == 0)' "$XRAY_CONFIG" >/dev/null ||
    fail 'VT-33: the generated Xray config has the outbound or the rule of FR-13'

  fr13_hosts "$openai" 4 6
  mihomo_up main 7890
  fr13_begin vt33-off
  fr13_get vt33-off "$openai" 10
  fr13_end
  mihomo_log main
  jq -r '[.[] | select(.plain) | .local] | group_by(.) | map("\(length) on \(.[0])") | join(", ")' -s \
    "$phase_dir/vt33-off-standin.jsonl" >"$phase_dir/vt33-off-family.txt"
  [ "$FR13_OK" = 10 ] || fail "VT-33: $FR13_OK of 10 requests for $openai succeeded with FR-13 off"
  jq -se --arg h "$openai" --arg a "$STANDIN:80" --arg b "$STANDIN6:80" '[.[] | select(.plain)]
    | length == 10 and all(.[]; (.local == $a or .local == $b) and .requests[0].host == $h)' \
    "$phase_dir/vt33-off-standin.jsonl" >/dev/null ||
    fail "VT-33: the stand-in did not get exactly 10 HTTP connections for $openai with FR-13 off"
  fr13_only_target 'VT-33 vt33-off' vt33-off
  [ "$(grep -cF "accepted tcp:$openai:80 [$reality >> direct]" "$phase_dir/vt33-off-access.txt")" = 10 ] ||
    fail "VT-33: with FR-13 off the access log does not route each request for $openai to direct"
  m2_check check
  fr13_says_off check
  isolation_judge 'VT-33 with FR-13 off' vt33-off "$openai"
}

# standin6_filter -I|-D TARGET...: insert or delete the rule of the stand-in's
# namespace that answers TCP to its IPv6 HTTP port with TARGET.
standin6_filter() {
  local op="$1"
  shift
  ip netns exec vpsns-standin ip6tables -w "$op" INPUT -p tcp -d "$STANDIN6" --dport 80 "$@"
}

# error_line_has CASE TEXT...: one outbound line of the case's Xray error log
# has every TEXT.
error_line_has() {
  local line text
  while IFS= read -r line; do
    for text in "${@:2}"; do
      [[ "$line" == *"$text"* ]] || continue 2
    done
    return 0
  done <"$phase_dir/$1-error.txt"
  return 1
}

# vt34_case CASE NAME MAX_TIME TEXT...: one request for NAME over the node,
# which curl gives up after MAX_TIME seconds; it must fail. The stand-in's
# HTTP service got no connection on either address, no SYN went to its IPv4
# HTTP port, every other TCP connection is the node reaching its target, the
# access log routed the request from the REALITY inbound to ai-ipv6, and one
# outbound line of the Xray error log has every TEXT. The first TEXT is
# awaited for up to a minute after curl returns: a failed lookup is logged
# when the resolver gives up.
vt34_case() {
  local case="$1" name="$2" reality
  reality="$(xray_tag 443)"
  fr13_begin "$case"
  client_curl "$case" --max-time "$3" -x http://127.0.0.1:7890 "http://$name/"
  for _ in $(seq 60); do
    ! grep -qF -- "$4" <(tail -c "+$((EDGE_ERROR + 1))" "$XRAY_ERROR") || break
    sleep 1
  done
  fr13_end
  ! { [ "$CURL_RC" = 0 ] && [ "$CURL_HTTP" = 200 ]; } || fail "VT-34 $case: the request for $name succeeded"
  jq -se '[.[] | select(.plain)] | length == 0' "$phase_dir/$case-standin.jsonl" >/dev/null ||
    fail "VT-34 $case: the stand-in's HTTP service got a connection"
  fr13_only_target "VT-34 $case" "$case"
  [ ! -s "$phase_dir/$case-syn4.txt" ] || fail "VT-34 $case: a SYN went to the stand-in's IPv4 HTTP port"
  grep -qF "accepted tcp:$name:80 [$reality -> ai-ipv6]" "$phase_dir/$case-access.txt" ||
    fail "VT-34 $case: the access log does not route the request for $name from the REALITY inbound to ai-ipv6"
  error_line_has "$case" "${@:4}" || fail "VT-34 $case: no outbound line of the Xray error log has: ${*:4}"
}

# VT-34, on the overlay with FR-13 enabled. The Xray error log is on at Info
# since fr13-prep (sni_prep), a test deviation: the outbound logs its
# failures at that level. A test domain with both stand-in addresses fails
# in each case: the IPv6 stand-in refuses; it drops (Xray dials five times,
# up to 16 s each, so the
# client waits longer than that); the AAAA is another address of the /64,
# which the finalRules of ai-ipv6 block; the guest has no IPv6 address or
# route, where UDP is judged as in VT-32 (D40), a test domain with only the
# IPv4 stand-in still succeeds over IPv4, and tests/vm.py judges check; no
# hosts record, where the lookup goes to DNS, which the egress isolation
# rejects. Before that last case the isolation passes as in isolation_judge;
# in it, the isolation rejects DNS queries and nothing else, and the
# resolver's log has the lookup of the test domain.
phase_vt34() {
  local openai anthropic n
  openai="$(geo_pick site openai)"
  anthropic="$(geo_pick site anthropic)"
  printf '%s\n' "geosite:openai: $openai" "geosite:anthropic: $anthropic" >"$phase_dir/vt34-domains.txt"
  fr13_one_address
  stop_time_sync
  { jq -e --arg e "$XRAY_ERROR" '.log.error == $e and .log.loglevel == "info"' "$XRAY_CONFIG" >/dev/null &&
    [ -f "$XRAY_ERROR" ]; } || fail "the Xray error log is not on at $XRAY_ERROR with loglevel info"
  isolation_on
  fr13_hosts "$openai" 4 6
  mihomo_up main 7890

  standin6_filter -I -j REJECT --reject-with tcp-reset
  vt34_case vt34-refused "$openai" 20 "failed to open connection to tcp:$openai:80" "[$STANDIN6]:80" \
    'connection refused'
  standin6_filter -D -j REJECT --reject-with tcp-reset
  standin6_filter -I -j DROP
  vt34_case vt34-dropped "$openai" 120 "failed to open connection to tcp:$openai:80" "[$STANDIN6]:80" 'i/o timeout'
  standin6_filter -D -j DROP
  fr13_hosts "$openai" 4 "$BLOCKED6"
  vt34_case vt34-blocked "$openai" 20 "blocked target: tcp:[$BLOCKED6]:80"
  isolation_judge VT-34 vt34 "$openai" "$anthropic"

  fr13_hosts "$openai" 4 6
  fr13_hosts "$anthropic" 4
  ip -6 route del default via "$STANDIN6" dev vps-standin0
  ip -6 addr del "$GUEST6/64" dev vps-standin0
  [ "$(vps_fn ipv6_egress_facts)" = '0 0 0' ] || driver_fail 'the guest still has an IPv6 address or route'
  vt34_case vt34-noipv6 "$openai" 20 "failed to open connection to tcp:$openai:80" "[$STANDIN6]:80" \
    'network is unreachable'
  fr13_begin vt34-noipv6-v4only
  fr13_get vt34-noipv6-v4only "$anthropic" 10
  fr13_end
  [ "$FR13_OK" = 10 ] || fail "VT-34: without IPv6, $FR13_OK of 10 requests for $anthropic (IPv4 only) succeeded"
  fr13_tcp VT-34 vt34-noipv6-v4only "$anthropic" 10 4
  m2_check check-noipv6
  mihomo_up main 7890 hosts "$(fr13_udp_hosts "$openai" "$anthropic")"
  fr13_begin vt34-noipv6-udp
  fr13_udp_send vt34-noipv6-udp "$openai" "$anthropic"
  fr13_end
  fr13_udp_judge 'VT-34 UDP' vt34-noipv6-udp "$openai" "$anthropic"
  mihomo_log main
  ip -6 addr add "$GUEST6/64" dev vps-standin0 nodad
  ip -6 route add default via "$STANDIN6" dev vps-standin0
  [ "$(vps_fn ipv6_egress_facts)" = '1 0 1' ] || driver_fail 'the IPv6 address and route did not come back'
  isolation_judge 'VT-34 without IPv6' vt34-noipv6 "$openai" "$anthropic"

  mihomo_up main 7890
  fr13_hosts "$openai"
  isolation_on
  vt34_case vt34-nodns "$openai" 20 "failed to get IP address for domain $openai"
  n="$(isolation_counts vt34-nodns)"
  [ "${n% *}" -gt 0 ] && [ "${n#* }" = 0 ] ||
    fail "VT-34 vt34-nodns: the egress isolation rejected ${n% *} DNS queries and ${n#* } other connections; expected DNS queries only"
  resolved_asked vt34-nodns "$openai" || fail "VT-34 vt34-nodns: the resolver's log has no lookup of $openai"
  ! resolved_asked vt34-nodns "$anthropic" || fail "VT-34 vt34-nodns: systemd-resolved was asked for $anthropic"
}

# VT-31 ② (detailed design 9.11), on the overlay with FR-13 enabled: the
# first test domain only on the geoip:cn IPv6 address goes to ai-ipv6, whose
# finalRules block it: the error log has the blocked target and the client
# gets no answer; no SYN to that address shows on the veth that the guest's
# IPv6 default route uses. The hosts record goes back to both stand-in
# addresses afterwards.
phase_vt31_ipv6() {
  local reality openai cn_ipv6
  reality="$(xray_tag 443)"
  openai="$(geo_pick site openai)"
  cn_ipv6="$(geo_pick ip6 cn)"
  printf '%s\n' "geosite:openai: $openai" "geoip:cn IPv6: $cn_ipv6" >"$phase_dir/vt31-ipv6-vectors.txt"
  fr13_one_address
  stop_time_sync
  isolation_on
  fr13_hosts "$openai" "$cn_ipv6"
  mihomo_up main 7890
  fr13_begin vt31-ipv6
  client_curl vt31-ipv6 --max-time 15 -x http://127.0.0.1:7890 "http://$openai/"
  fr13_end
  mihomo_log main
  fr13_hosts "$openai" 4 6
  tcpdump -nn -tt -r "$PRIVATE/edge-vt31-ipv6.pcap" "tcp and dst host $cn_ipv6" 2>/dev/null |
    awk '/Flags \[S\],/' >"$phase_dir/vt31-ipv6-syn.txt"
  [ "$CURL_HTTP" = 000 ] || fail "VT-31 ②: $openai got an answer (HTTP $CURL_HTTP)"
  error_line_has vt31-ipv6 "blocked target: tcp:[$cn_ipv6]:80" ||
    fail "VT-31 ②: the error log has no blocked target tcp:[$cn_ipv6]:80"
  grep -qF "accepted tcp:$openai:80 [$reality -> ai-ipv6]" "$phase_dir/vt31-ipv6-access.txt" ||
    fail "VT-31 ②: the access log does not route the request for $openai from the REALITY inbound to ai-ipv6"
  [ ! -s "$phase_dir/vt31-ipv6-syn.txt" ] || fail "VT-31 ②: a SYN went to $cn_ipv6"
  isolation_judge 'VT-31 ②' vt31-ipv6 "$openai"
}

# The IPv6 part of VT-80 (detailed design 9.11), after the regressions on the
# overlay with FR-13 enabled, where the guest has one usable IPv6 address:
# the IPv6 stand-in also serves TLS on 443 and target.example gets its
# address; then instead GUEST6_EXTRA, which fr13_one_address took from the
# guest, on the stand-in's veth without a service.
#
# On this overlay, unconnected UDP sockets on a wildcard address and an
# ephemeral port open and close in the guest's namespace during the second
# case; they are already in its first snapshot, before target-check starts
# (runs 46849784961 and 46855114558). The sampler below found each held by
# x-ui, the 3X-UI panel, for a few seconds (runs 46862827876 and
# 46864895477). target-check sends no UDP (the capture of VT-80 in
# m1-preflight). The comparison allows such sockets in this phase only; one
# held by target-check or a command it runs fails.
phase_vt80_ipv6() {
  local openai anthropic sampler
  openai="$(geo_pick site openai)"
  anthropic="$(geo_pick site anthropic)"
  fr13_one_address
  TARGET_CASE_ALLOW='^[-+]udp (0\.0\.0\.0|\[::\]|\*):(3[2-9]|[45][0-9]|60)[0-9]{3}$'
  (
    while :; do
      # The columns of the snapshot's listener list: netid first, local address fifth.
      ss -Hltnup 2>/dev/null | T="$(date +%T)" awk '$1 == "udp" { n = split($5, a, ":"); p = a[n] + 0
        if (p >= 32768 && $5 ~ /^(0\.0\.0\.0|\[::\]|\*):/) {
          name = $0; sub(/.*users:\(\("/, "", name); sub(/".*/, "", name); print ENVIRON["T"], $5, name } }'
      sleep 0.5
    done
  ) >"$phase_dir/vt80-ipv6-udp.txt" 2>/dev/null &
  sampler=$!
  standin strict --listen6 "$STANDIN6" --udp-port "$UDP_ECHO_PORT" --host "$openai" --host "$anthropic" --tls6
  fr13_hosts target.example 6
  target_case vt80-ipv6 0 target.example
  expect_addr vt80-ipv6 "$STANDIN" PASS "${TC_ADDR_GATES[@]}"
  expect_addr vt80-ipv6 "$STANDIN6" PASS "${TC_ADDR_GATES[@]}"
  record_ok PASS ipv6
  grep -qx "address=ipv6 $STANDIN6" "$phase_dir/record-ipv6.txt" ||
    fail 'VT-80: the record does not list the IPv6 stand-in as checked'
  ip -n vpsns-standin -6 addr add "$GUEST6_EXTRA/64" dev eth0 nodad
  fr13_hosts target.example "$GUEST6_EXTRA"
  target_case vt80-ipv6-none 1 target.example
  fr13_hosts target.example
  ip -n vpsns-standin -6 addr del "$GUEST6_EXTRA/64" dev eth0
  kill "$sampler"
  wait "$sampler" 2>/dev/null || true
  TARGET_CASE_ALLOW=''
  if grep -E ' (bash|vps-proxy-setu[a-z]*|openssl|curl|getent|timeout)$' "$phase_dir/vt80-ipv6-udp.txt"; then
    fail 'VT-80: target-check or a command it runs held a UDP socket'
  fi
  standin strict --listen6 "$STANDIN6" --udp-port "$UDP_ECHO_PORT" --host "$openai" --host "$anthropic"
  expect_fails vt80-ipv6-none tls.handshake
  expect_text vt80-ipv6-none "$GUEST6_EXTRA FAIL：5 次只提供 X25519 的 TLS 握手全部失败"
  expect_addr vt80-ipv6-none "$STANDIN" PASS "${TC_ADDR_GATES[@]}"
  record_ok FAIL ipv6-none
}

# ---------------------------------------------------------------------------
# Users (VT-35 to VT-38, detailed design 9.12). A deploy with five codes. After
# the administrator's step that opens 443 and the deviations of m2-sni, the
# test driver disables bob, resets carol and deletes dave through the panel
# API with the handoff credentials (verification plan 3.4). alice is never
# changed: her request in the same window as the changed user's shows that
# the path works. A request is one curl for http://probe.example/ through
# that user's Mihomo, in global mode with only the user's node; it works when
# the stand-in serves it.

readonly USERS_LIST=alice,bob,carol,dave,erin

phase_users_deploy() {
  write_input "$M2_INPUT" "users=$USERS_LIST"
  full_deploy users-deploy "$M2_INPUT"
}

# VT-35: one client per code, whose email is the code, each linked to the
# REALITY inbound; the UUIDs differ, and so do the subscription IDs; the
# handoff lists the five users and the generated config has them. These are
# the checks of VT-16 and VT-17 with the five codes.
phase_vt35() {
  collect_markers
  vt16_judge vt35 off "$USERS_LIST"
  vt17_judge vt35 "$USERS_LIST"
  scan_markers
}

phase_users_prep() {
  sni_prep "$STANDIN_RULE"
  : >"$PRIVATE/markers-users"
}

# mihomo_install: the test client from its checked fixture, and the YAML
# module the drivers read its configuration with.
mihomo_install() {
  fixture_check
  install -d -m 0755 "${MIHOMO%/*}"
  gunzip -c "$MIHOMO_GZ" >"$MIHOMO.tmp"
  chmod 0755 "$MIHOMO.tmp"
  mv -f "$MIHOMO.tmp" "$MIHOMO"
  "$MIHOMO" -v >"$phase_dir/mihomo-version.txt"
  python3 -c 'import yaml' || fail 'python3-yaml is missing'
}

# ---------------------------------------------------------------------------
# The subscription and the rule text on the client (VT-40 to VT-42, detailed
# design 9.13), with alice's Mihomo subscription. Before users-prep, so before
# the egress isolation: Mihomo loads the rule sets through the node from the
# internet. The client namespace has no route beyond 192.0.2.0/24 and no
# resolver, so whatever a rule sends DIRECT fails there without leaving it;
# the AI test names point at the stand-in in /etc/hosts, so Xray's connection
# for them ends in the blocked target of finalRules (verification plan 3.6).
readonly VT42_PORT=7990
readonly VT42_LISTS=(geosite/private geosite/openai geosite/anthropic geosite/apple-cn geosite/microsoft@cn
  geosite/geolocation-!cn geosite/cn geoip/cn)
readonly VT42_MARK='# vps-vt42'
phase_sub_client() {
  local dir="$PRIVATE/mihomo-vt42" url path id code list i n
  local -A name=()
  collect_markers
  mihomo_install
  rm -rf "$dir"
  install -d -m 0700 "$dir" "$dir/lists"
  url="$(jq -r '.users[] | select(.email == "alice") | .mihomoUrl' "$HANDOFF")"
  [[ "$url" =~ ^https://[^/]+(/.+)/([^/]+)$ ]] || driver_fail "alice's Mihomo address is not in the expected form"
  path="${BASH_REMATCH[1]}" id="${BASH_REMATCH[2]}"

  # VT-40: the YAML, its proxy and rules, the header; and Mihomo parses it.
  sub_fetch "$url" "$dir/subscription.yaml" "$PRIVATE/vt40-headers.txt"
  [ "$SUB_HTTP" = 200 ] || fail "VT-40: alice's Mihomo subscription gave HTTP $SUB_HTTP"
  vt40_judge "$dir/subscription.yaml" "$PRIVATE/vt40-headers.txt"
  capture vt40-parse ip netns exec vpsns-client timeout 60 "$MIHOMO" -t -d "$dir" -f "$dir/subscription.yaml"
  expect_rc vt40-parse 0

  # VT-41: another Host, and a subscription ID that does not exist.
  sub_fetch "https://other.example$path/$id" "$PRIVATE/vt41-host.body"
  printf 'other Host: HTTP %s\n' "$SUB_HTTP" >"$phase_dir/vt41.txt"
  [ "$SUB_HTTP" = 403 ] || fail "VT-41: another Host gave HTTP $SUB_HTTP"
  sub_fetch "https://sub.proxy.example$path/$(openssl rand -hex 8)" "$PRIVATE/vt41-id.body"
  printf 'unknown subscription ID: HTTP %s\n' "$SUB_HTTP" >>"$phase_dir/vt41.txt"
  vt41_judge "$PRIVATE/vt41-id.body"

  # VT-42: the subscription as it is, in rule mode.
  python3 - "$dir" "$VT42_PORT" <<'PY' || driver_fail 'VT-42: no configuration from the subscription'
import os, sys
import yaml

d, port = sys.argv[1], int(sys.argv[2])
with open(os.path.join(d, 'subscription.yaml'), encoding='utf-8') as f:
    conf = yaml.safe_load(f)
conf.update({'mixed-port': port, 'allow-lan': False, 'mode': 'rule', 'log-level': 'info', 'ipv6': False,
             'external-controller': f'127.0.0.1:{port + 2000}', 'profile': {'store-selected': False}})
fd = os.open(os.path.join(d, 'config.yaml'), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, 'w', encoding='utf-8') as f:
    yaml.safe_dump(conf, f, allow_unicode=True, sort_keys=False)
PY
  systemctl stop vps-mihomo-vt42 2>/dev/null || true
  systemctl reset-failed vps-mihomo-vt42 2>/dev/null || true
  systemd-run --quiet --unit vps-mihomo-vt42 -- ip netns exec vpsns-client "$MIHOMO" -d "$dir"
  # The rule sets come through the node at start; each must hold rules.
  for i in $(seq 120); do
    n="$(ip netns exec vpsns-client curl -q -s --max-time 5 "http://127.0.0.1:$((VT42_PORT + 2000))/providers/rules" |
      jq '[.providers[] | select(.vehicleType == "HTTP" and .ruleCount > 0)] | length' 2>/dev/null)" || n=0
    [ "${n:-0}" -lt 9 ] || break
    sleep 1
  done
  ip netns exec vpsns-client curl -q -s --max-time 5 "http://127.0.0.1:$((VT42_PORT + 2000))/providers/rules" |
    jq -S '.providers | map_values({vehicleType, behavior, format, ruleCount})' >"$phase_dir/vt42-providers.json" || true
  [ "${n:-0}" -ge 9 ] || fail "VT-42: $n of the 9 rule sets loaded through the node"
  # The text form of the same sets, through the proxy from the same host: the
  # foreign test address reached through the node, and the test names.
  for list in "${VT42_LISTS[@]}"; do
    code="$(ip netns exec vpsns-client curl -q -s --globoff --max-time 120 -x "http://127.0.0.1:$VT42_PORT" \
      -o "$dir/lists/${list//\//-}.list" -w '%{http_code}' \
      "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/$list.list")" || code=000
    printf '%s HTTP %s\n' "$list" "$code" >>"$phase_dir/vt42-lists.txt"
    [ "$code" = 200 ] || fail "VT-42: the list $list through the proxy gave HTTP $code"
  done
  while read -r i n; do
    name[$i]="$n"
  done < <(vt42_names "$dir/lists")
  [ -n "${name[cn]-}" ] && [ -n "${name[cnip]-}" ] && [ -n "${name[openai]-}" ] && [ -n "${name[anthropic]-}" ] ||
    driver_fail 'VT-42: no test names from the lists'
  printf '%s %s %s %s\n' "$STANDIN" "${name[openai]}" "${name[anthropic]}" "$VT42_MARK" >>/etc/hosts
  vt42_tcp "http://10.255.255.1/"
  vt42_tcp "http://${name[cn]}/"
  vt42_tcp "http://${name[cnip]}/"
  vt42_tcp "https://${name[openai]}/"
  vt42_tcp "https://${name[anthropic]}/"
  for i in openai anthropic; do
    ip netns exec vpsns-client python3 "$BUNDLE/tests/guest/udpsend.py" --proxy "127.0.0.1:$VT42_PORT" \
      --host "${name[$i]}" --port 443 --count 1 >>"$phase_dir/vt42-udp.txt" 2>&1 || true
  done
  sleep 2
  sed -i "/ $VT42_MARK\$/d" /etc/hosts
  systemctl stop vps-mihomo-vt42 2>/dev/null || true
  mihomo_log vt42
  vt42_judge "$phase_dir/mihomo-vt42.log" "${name[cn]}" "${name[cnip]}" "${name[openai]}" "${name[anthropic]}"
  scan_markers
}

# vt42_tcp URL: one request through the VT-42 client; it may fail.
vt42_tcp() {
  ip netns exec vpsns-client curl -q -s --globoff --max-time 10 -x "http://127.0.0.1:$VT42_PORT" -o /dev/null "$1" ||
    true
}

# vt40_judge SUBSCRIPTION HEADERS: VT-40 on alice's Mihomo subscription; only
# judgments are archived.
vt40_judge() {
  local state uri
  state="$(vps_fn xui_db_state)" || fail 'VT-40: database not readable'
  uri="$(vps_fn xui_db_uri "$state")" || fail 'VT-40: database not readable'
  python3 - "$1" "$2" "$BUNDLE/share/vps-proxy-setup/clash-rules.yaml" "$uri" "$NODE_IP" \
    >"$phase_dir/vt40.txt" <<'PY' || { cat "$phase_dir/vt40.txt"; fail 'VT-40 checks failed'; }
import sqlite3, sys
import yaml

sub, headers, rules, uri, node = sys.argv[1:6]
lines, fails = [], []


def check(ok, what):
    lines.append(('PASS ' if ok else 'FAIL ') + what)
    if not ok:
        fails.append(what)


with open(sub, encoding='utf-8') as f:
    text = f.read()
doc = yaml.safe_load(text)
with open(rules, encoding='utf-8') as f:
    repo = yaml.safe_load(f)
con = sqlite3.connect(uri, uri=True, timeout=5)
uuids = dict(con.execute('SELECT email, uuid FROM clients').fetchall())
con.close()
doc = doc if isinstance(doc, dict) else {}
proxies = doc.get('proxies') if isinstance(doc.get('proxies'), list) else []
p = proxies[0] if len(proxies) == 1 and isinstance(proxies[0], dict) else {}
check(len(proxies) == 1, 'one proxy')
check(p.get('type') == 'vless' and p.get('uuid') == uuids.get('alice') and p.get('server') == node
      and p.get('port') == 443, "the proxy is alice's VLESS node on the node address, port 443")
check(len(uuids) > 1 and not any(u and u in text for e, u in uuids.items() if e != 'alice'), "no other user's UUID")
check((p.get('reality-opts') or {}).get('support-x25519mlkem768') is True, 'REALITY with support-x25519mlkem768: true')
check(not any(isinstance(x, dict) and x.get('server') == '127.0.0.1' and x.get('port') == 1080 for x in proxies),
      'no placeholder proxy at 127.0.0.1:1080')
check(doc.get('rule-providers') == repo['rule-providers'] and doc.get('rules') == repo['rules'],
      'the rule sets and rules of the rule text')
check([g.get('name') for g in doc.get('proxy-groups') or [] if isinstance(g, dict)] == ['PROXY'],
      "3X-UI's one group, PROXY")
with open(headers, encoding='latin-1') as f:
    names = [line.split(':', 1)[0].strip().lower() for line in f if ':' in line]
check('subscription-userinfo' in names, 'a Subscription-Userinfo header')
print(''.join(line + '\n' for line in lines), end='')
sys.exit(1 if fails else 0)
PY
}

# vt41_judge BODY: the answer for an unknown subscription ID has no proxy and
# none of the users' UUIDs.
vt41_judge() {
  local state uri
  state="$(vps_fn xui_db_state)" || fail 'VT-41: database not readable'
  uri="$(vps_fn xui_db_uri "$state")" || fail 'VT-41: database not readable'
  python3 - "$1" "$uri" >>"$phase_dir/vt41.txt" <<'PY' || fail 'VT-41: the unknown subscription ID returned a node'
import sqlite3, sys
import yaml

body, uri = sys.argv[1:3]
with open(body, 'rb') as f:
    data = f.read()
con = sqlite3.connect(uri, uri=True, timeout=5)
uuids = [u for (u,) in con.execute('SELECT uuid FROM clients') if u]
con.close()
text = data.decode('utf-8', 'replace')
try:
    doc = yaml.safe_load(text)
except yaml.YAMLError:
    doc = None
proxies = doc.get('proxies') if isinstance(doc, dict) and isinstance(doc.get('proxies'), list) else []
ok = not proxies and not any(u in text for u in uuids)
print(('PASS' if ok else 'FAIL') + f' unknown subscription ID: {len(proxies)} proxies, no UUID of a user: {not any(u in text for u in uuids)}')
sys.exit(0 if ok else 1)
PY
}

# vt42_names DIR: "key name" lines from the lists of DIR: a cn domain that no
# earlier rule set covers, an address of the first cn IPv4 block, and one name
# from each AI set that the non-cn set also covers and the private set does
# not, so that its TCP goes by non-cn-domain (an AI set also lists third-party
# names outside it, run 47055949430).
vt42_names() {
  python3 - "$1" <<'PY'
import ipaddress, os, re, sys

d = sys.argv[1]


def load(name):
    full, suffix = [], set()
    with open(os.path.join(d, name + '.list'), encoding='utf-8') as f:
        for line in f:
            line = line.strip().lower()
            if not line or line.startswith('#'):
                continue
            if line.startswith('+.'):
                suffix.add(line[2:])
                full.append(line[2:])
            else:
                full.append(line)
    return full, suffix


def covered(host, sets):
    full, suffix = sets
    parts = host.split('.')
    return host in full or any('.'.join(parts[i:]) in suffix for i in range(len(parts)))


sets = {n: load(n) for n in ('geosite-private', 'geosite-openai', 'geosite-anthropic', 'geosite-apple-cn',
                             'geosite-microsoft@cn', 'geosite-geolocation-!cn', 'geosite-cn')}
earlier = [sets[n] for n in ('geosite-private', 'geosite-openai', 'geosite-anthropic', 'geosite-apple-cn',
                             'geosite-microsoft@cn', 'geosite-geolocation-!cn')]
plain = re.compile(r'^[a-z0-9-]+(\.[a-z0-9-]+)+$')
for host in sorted(set(sets['geosite-cn'][0])):
    if plain.match(host) and not any(covered(host, s) for s in earlier):
        print('cn', host)
        break
with open(os.path.join(d, 'geoip-cn.list'), encoding='utf-8') as f:
    nets = sorted(ipaddress.ip_network(x.strip()) for x in f if x.strip() and ':' not in x)
if nets:
    print('cnip', nets[0].network_address + 1)
for key in ('openai', 'anthropic'):
    for host in sorted(set(sets['geosite-' + key][0])):
        if (plain.match(host) and covered(host, sets['geosite-geolocation-!cn'])
                and not covered(host, sets['geosite-private'])):
            print(key, host)
            break
PY
}

# vt42_judge LOG CN CNIP OPENAI ANTHROPIC: the rule Mihomo names for each
# request, from its own log line, whether the connection then succeeded or not.
vt42_judge() {
  python3 - "$@" >"$phase_dir/vt42.txt" <<'PY' || { cat "$phase_dir/vt42.txt"; fail 'VT-42 checks failed'; }
import re, sys

log, cn, cnip, openai, anthropic = sys.argv[1:6]
with open(log, encoding='utf-8', errors='replace') as f:
    text = f.read()
cases = [
    ('a private address', 'TCP', '10.255.255.1:80', 'RuleSet', 'private-ip', 'DIRECT'),
    ('the cn test domain', 'TCP', f'{cn}:80', 'RuleSet', 'cn-domain', 'DIRECT'),
    ('the cn test address', 'TCP', f'{cnip}:80', 'RuleSet', 'cn-ip', 'DIRECT'),
    ('the foreign test address', 'TCP', 'raw.githubusercontent.com:443', 'RuleSet', 'non-cn-domain', 'PROXY'),
    ('the openai test domain, TCP 443', 'TCP', f'{openai}:443', 'RuleSet', 'non-cn-domain', 'PROXY'),
    ('the anthropic test domain, TCP 443', 'TCP', f'{anthropic}:443', 'RuleSet', 'non-cn-domain', 'PROXY'),
    # Mihomo names a logic rule by its parsed sub-rules, not by the text of
    # the rule (run 47055949430).
    ('the openai test domain, UDP 443', 'UDP', f'{openai}:443', 'AND',
     '((Network,udp) && (DstPort,443) && (RuleSet,openai))', 'REJECT'),
    ('the anthropic test domain, UDP 443', 'UDP', f'{anthropic}:443', 'AND',
     '((Network,udp) && (DstPort,443) && (RuleSet,anthropic))', 'REJECT'),
]
fails = 0
for what, net, dest, kind, payload, target in cases:
    e = re.escape
    ok_line = rf'\[{net}\] \S+ --> {e(dest)} match {e(kind)}\({e(payload)}\) using {e(target)}\b'
    err_line = rf'\[{net}\] dial {e(target)} \(match {e(kind)}/{e(payload)}\) \S+ --> {e(dest)} error'
    hits = [line for line in text.splitlines() if re.search(ok_line, line) or re.search(err_line, line)]
    # Lines without a rule (the rule sets' own downloads, INNER) do not count.
    others = [line for line in text.splitlines()
              if f'[{net}] ' in line and f'--> {dest} ' in line and 'match ' in line and line not in hits]
    ok = bool(hits) and not others
    fails += not ok
    print(('PASS ' if ok else 'FAIL ') + f'{what}: {kind}({payload}) using {target}'
          + ('' if ok else f' ({len(hits)} matching lines, {len(others)} other lines)'))
sys.exit(1 if fails else 0)
PY
}

# users_markers: the leak markers of now, together with all those collected
# before in this job, so that the UUID and the subscription ID a user had
# before a change stay in the scan.
users_markers() {
  touch "$PRIVATE/markers-users"
  collect_markers
  sort -u "$PRIVATE/markers" "$PRIVATE/markers-users" -o "$PRIVATE/markers-users"
  cp "$PRIVATE/markers-users" "$PRIVATE/markers"
}

# users_port EMAIL: the mixed port of the user's Mihomo.
users_port() {
  case "$1" in
    alice) printf '7891\n' ;;
    bob) printf '7892\n' ;;
    carol) printf '7893\n' ;;
    dave) printf '7894\n' ;;
    erin) printf '7895\n' ;;
    *) driver_fail "no Mihomo port for $1" ;;
  esac
}

# users_url EMAIL: the user's Mihomo address: the handoff's, or the one VT-37
# keeps privately after the reset.
users_url() {
  if [ -s "$PRIVATE/users-url-$1" ]; then
    cat "$PRIVATE/users-url-$1"
  else
    jq -r --arg e "$1" '.users[] | select(.email == $e) | .mihomoUrl' "$HANDOFF"
  fi
}

# users_up EMAIL: Mihomo with the user's node, from the subscription at
# users_url, which must serve one proxy; unit vps-mihomo-EMAIL.
users_up() {
  local dir="$PRIVATE/mihomo-$1"
  rm -rf "$dir"
  install -d -m 0700 "$dir"
  sub_fetch "$(users_url "$1")" "$dir/subscription.yaml"
  [ "$SUB_HTTP" = 200 ] || driver_fail "the Mihomo subscription of $1: HTTP $SUB_HTTP"
  mihomo_run "$1" "$(users_port "$1")"
}

# users_get NAME PORT: one request through the Mihomo on PORT; true when the
# stand-in served it.
users_get() {
  client_curl "$1" -x "http://127.0.0.1:$2" http://probe.example/
  [ "$CURL_RC" = 0 ] && [ "$CURL_HTTP" = 200 ] && grep -qx 'stand-in probe.example' "$phase_dir/$1.body"
}

# users_until_fails NAME PORT: requests every 5 seconds until one fails, for
# up to 90 seconds: 3X-UI gives the change to the running Xray, or, when it
# cannot, its job restarts Xray within 30 seconds (wait_port). Then two more
# must fail too. How many still worked is evidence.
users_until_fails() {
  local i
  for i in $(seq 18); do
    if ! users_get "$1-wait$i" "$2"; then
      printf 'request %s was the first to fail\n' "$i" >"$phase_dir/$1-wait.txt"
      users_get "$1-again1" "$2" && return 1
      users_get "$1-again2" "$2" && return 1
      return 0
    fi
    sleep 5
  done
  printf 'all 18 requests worked\n' >"$phase_dir/$1-wait.txt"
  return 1
}

# users_sub NAME FILE UUIDS: a summary of the Mihomo subscription in FILE
# (absent when the server sent no body), fetched with status SUB_HTTP, to
# NAME.json in the evidence: the status, the size and, for each proxy, its
# name, type, server and port, and whether its UUID is the user's UUID before
# the change ("old"), after it ("new") or another. UUIDS is a private JSON
# file with old and, after a reset, new. The VLESS proxies go to
# $PRIVATE/mihomo-NAME/subscription.yaml for mihomo_run; prints their number.
users_sub() {
  local dir="$PRIVATE/mihomo-$1"
  rm -rf "$dir"
  install -d -m 0700 "$dir"
  python3 - "$2" "$3" "$SUB_HTTP" "$dir/subscription.yaml" "$phase_dir/$1.json" <<'PY' ||
import json, os, sys
import yaml

path, uuids, status, out, summary = sys.argv[1:6]
with open(uuids) as f:
    known = json.load(f)
size, error, proxies = None, None, []
if os.path.exists(path):
    with open(path, 'rb') as f:
        data = f.read()
    size = len(data)
    try:
        doc = yaml.safe_load(data.decode('utf-8')) if data.strip() else None
    except (UnicodeDecodeError, yaml.YAMLError):
        doc, error = None, 'not YAML'
    if isinstance(doc, dict) and isinstance(doc.get('proxies'), list):
        proxies = [p for p in doc['proxies'] if isinstance(p, dict)]
    elif doc is not None and error is None:
        error = 'no proxies list'


def label(p):
    if 'uuid' not in p:
        return None
    return next((k for k in ('old', 'new') if known.get(k) and p['uuid'] == known[k]), 'other')


rows = [{'name': p.get('name'), 'type': p.get('type'), 'server': p.get('server'), 'port': p.get('port'),
         'uuid': label(p)} for p in proxies]
with open(summary, 'w', encoding='utf-8') as f:
    json.dump({'http': status, 'bytes': size, 'error': error, 'proxies': rows}, f, ensure_ascii=False, indent=2)
vless = [p for p in proxies if p.get('type') == 'vless']
if vless:
    fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as f:
        yaml.safe_dump({'proxies': vless}, f, allow_unicode=True, sort_keys=False)
print(len(vless))
PY
    driver_fail "$1: the subscription could not be summarised"
}

# users_begin NAME EMAIL: the Mihomo of alice and of the user, and a request
# through each works; the user is enabled, and the UUID the panel returns for
# the user goes privately to NAME-uuids.json as old.
users_begin() {
  users_up alice
  users_up "$2"
  users_get "$1-alice-before" "$(users_port alice)" || driver_fail "$1: alice's request failed before the change"
  users_get "$1-$2-before" "$(users_port "$2")" || driver_fail "$1: $2's request failed before the change"
  panel_login
  panel_api GET "clients/get/$2"
  jq -e '.obj.client.enable == true' "$PANEL_OUT" >/dev/null || driver_fail "$1: $2 is not enabled"
  jq '{old: .obj.client.uuid}' "$PANEL_OUT" >"$PRIVATE/$1-uuids.json"
}

# users_redact NAME UUIDS: the access log lines of the window NAME, with the
# UUIDs of UUIDS (old, new) as <old UUID> and <new UUID> and any other UUID as
# <UUID>. Xray v26.10.21 names the UUID it rejects ("invalid request user id:
# <UUID>", proxy/vless/encoding/encoding.go), and a UUID is a test secret.
users_redact() {
  python3 - "$phase_dir/$1-access.txt" "$2" <<'PY' || driver_fail "$1: the access log could not be redacted"
import json, os, re, sys

path, uuids = sys.argv[1:3]
with open(uuids) as f:
    known = json.load(f)
with open(path, encoding='utf-8', errors='replace') as f:
    text = f.read()
for key in ('old', 'new'):
    if known.get(key):
        text = text.replace(known[key], f'<{key} UUID>')
text = re.sub('[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}', '<UUID>', text)
with open(path + '.tmp', 'w', encoding='utf-8') as f:
    f.write(text)
os.replace(path + '.tmp', path)
PY
}

# users_after NAME EMAIL: after the change, the user's requests come to fail
# (users_until_fails). Then, in one window of the access log, one more of
# them fails and one of alice's works; the log has her connection, none of
# the user's, and Xray's rejection of the user's old UUID.
users_after() {
  local port reality
  port="$(users_port "$2")"
  users_until_fails "$1-$2" "$port" || fail "$1: $2's requests did not come to fail within 90 seconds"
  reality="$(xray_tag 443)"
  edge_begin "$1"
  local works=0
  ! users_get "$1-$2" "$port" || works=1
  users_get "$1-alice" "$(users_port alice)" || works="$works-alice"
  edge_end
  users_redact "$1" "$PRIVATE/$1-uuids.json"
  mihomo_log alice
  mihomo_log "$2"
  [ "$works" = 0 ] || fail "$1: in the window, $2's request worked or alice's failed ($works)"
  grep -qE "accepted tcp:probe\.example:80 \[$reality >> direct\] email: alice\$" "$phase_dir/$1-access.txt" ||
    fail "$1: the access log has no connection of alice"
  ! grep -qE " email: $2\$" "$phase_dir/$1-access.txt" || fail "$1: the access log has a connection of $2"
  grep -qF 'invalid request user id: <old UUID>' "$phase_dir/$1-access.txt" ||
    fail "$1: the access log has no rejection of $2's old UUID"
}

# users_unusable NAME EMAIL: what the user's subscription at the handoff
# address returns now, summarised as NAME-sub; a request through a VLESS
# proxy in it fails, three times.
users_unusable() {
  local n
  sub_fetch "$(jq -r --arg e "$2" '.users[] | select(.email == $e) | .mihomoUrl' "$HANDOFF")" \
    "$PRIVATE/$1-sub.yaml"
  n="$(users_sub "$1-sub" "$PRIVATE/$1-sub.yaml" "$PRIVATE/$1-uuids.json")"
  printf '%s VLESS proxies in the subscription of %s\n' "$n" "$2" >"$phase_dir/$1-sub.txt"
  [ "$n" -gt 0 ] || return 0
  mihomo_run "$1-sub" 7896
  if users_get "$1-sub1" 7896 || users_get "$1-sub2" 7896 || users_get "$1-sub3" 7896; then
    fail "$1: a request through the node in $2's subscription worked"
  fi
  mihomo_log "$1-sub"
  systemctl stop "vps-mihomo-$1-sub"
}

# users_save TAG EMAIL...: each user's Mihomo subscription now, privately.
users_save() {
  local tag="$1" email
  shift
  for email in "$@"; do
    sub_fetch "$(users_url "$email")" "$PRIVATE/users-$tag-$email.yaml"
    [ "$SUB_HTTP" = 200 ] || driver_fail "the Mihomo subscription of $email: HTTP $SUB_HTTP"
  done
}

# users_same TAG EMAIL...: each user's subscription has the one proxy that
# users_save kept under TAG, the same in every field but the display name
# (whether that changed too is recorded), and a request through the user's
# Mihomo works.
users_same() {
  local tag="$1" email
  shift
  for email in "$@"; do
    sub_fetch "$(users_url "$email")" "$PRIVATE/users-$tag-$email-after.yaml"
    [ "$SUB_HTTP" = 200 ] || fail "$tag: the Mihomo subscription of $email gave HTTP $SUB_HTTP"
    printf '%s: ' "$email" >>"$phase_dir/$tag-names.txt"
    python3 - "$PRIVATE/users-$tag-$email.yaml" "$PRIVATE/users-$tag-$email-after.yaml" \
      >>"$phase_dir/$tag-names.txt" <<'PY' ||
import sys
import yaml

before, after = (yaml.safe_load(open(p, encoding='utf-8'))['proxies'] for p in sys.argv[1:3])
ok = len(before) == len(after) == 1
if ok:
    print('name ' + ('unchanged' if before[0].get('name') == after[0].get('name') else 'changed'))
    ok = {k: v for k, v in before[0].items() if k != 'name'} == {k: v for k, v in after[0].items() if k != 'name'}
sys.exit(0 if ok else 1)
PY
      fail "$tag: the proxy of $email's subscription changed"
    users_up "$email"
    users_get "$tag-$email-same" "$(users_port "$email")" || fail "$tag: $email's request failed"
    mihomo_log "$email"
  done
  printf 'subscription and request unchanged: %s\n' "$*" >"$phase_dir/$tag-others.txt"
}

# users_db_count EMAIL: the user's rows in the clients table, read only.
users_db_count() {
  local state uri
  state="$(vps_fn xui_db_state)" || driver_fail 'database not readable'
  uri="$(vps_fn xui_db_uri "$state")" || driver_fail 'database not readable'
  python3 - "$uri" "$1" <<'PY'
import sqlite3, sys

con = sqlite3.connect(sys.argv[1], uri=True, timeout=5)
print(con.execute('SELECT count(*) FROM clients WHERE email = ?', (sys.argv[2],)).fetchone()[0])
PY
}

# VT-36: bob disabled through the panel API, the record with enable false
# sent to clients/update (client_edit). His requests fail, and the access log
# of the window has no connection of his; what his subscription returns then
# is recorded, and no node in it is usable.
phase_vt36() {
  users_markers
  users_begin vt36 bob
  client_edit bob '.enable = false'
  panel_api GET clients/get/bob
  jq -e '.obj.client.enable == false' "$PANEL_OUT" >/dev/null || fail 'VT-36: the panel does not return bob as disabled'
  users_after vt36 bob
  users_unusable vt36 bob
  users_markers
  scan_markers
}

# VT-37: carol's UUID and subscription ID reset through the panel API, as the
# panel's form does: a new UUID from server/getNewUUID and a new subscription
# ID of 16 lowercase letters and digits, sent with the rest of her record to
# clients/update. Her old address returns no node and a request with her old
# UUID fails; her new address returns one node with the new UUID, and a
# request through it works; the subscriptions and requests of alice, dave and
# erin do not change.
phase_vt37() {
  local url n
  users_markers
  users_save vt37 alice dave erin
  users_begin vt37 carol
  url="$(users_url carol)"
  jq '.obj.client' "$PANEL_OUT" >"$PRIVATE/vt37-client.json"
  panel_api GET server/getNewUUID
  python3 - "$PRIVATE/vt37-client.json" "$PANEL_OUT" "$PRIVATE/vt37-uuids.json" "$PRIVATE/client-update.json" \
    "$PRIVATE/vt37-sid" <<'PY' || driver_fail 'VT-37: no new UUID and subscription ID'
import json, os, re, secrets, string, sys

client_path, new_path, uuids_path, body_path, sid_path = sys.argv[1:6]
with open(client_path) as f:
    client = json.load(f)
with open(new_path) as f:
    new = json.load(f)['obj']['uuid']
sid = ''.join(secrets.choice(string.ascii_lowercase + string.digits) for _ in range(16))
assert re.fullmatch('[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}', new)
assert new != client['uuid'] and sid != client['subId']


def private(path, text):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as f:
        f.write(text)


private(uuids_path, json.dumps({'old': client['uuid'], 'new': new}))
# As client_edit: the stored record without the fields clients/update does
# not take, with the new UUID as id.
body = {k: v for k, v in client.items() if k not in ('id', 'uuid', 'reverse', 'allowedIPs', 'keepAlive')}
body.update(id=new, subId=sid)
private(body_path, json.dumps(body))
private(sid_path, sid)
PY
  panel_api POST clients/update/carol "$PRIVATE/client-update.json"
  panel_api GET clients/get/carol
  python3 - "$PANEL_OUT" "$PRIVATE/vt37-uuids.json" "$PRIVATE/vt37-sid" <<'PY' ||
import json, sys

with open(sys.argv[1]) as f:
    c = json.load(f)['obj']['client']
with open(sys.argv[2]) as f:
    u = json.load(f)
with open(sys.argv[3]) as f:
    sid = f.read()
sys.exit(0 if c.get('uuid') == u['new'] and c.get('subId') == sid and c.get('enable') is True else 1)
PY
    fail 'VT-37: the panel does not return the new UUID and subscription ID of carol'
  users_after vt37 carol

  sub_fetch "$url" "$PRIVATE/vt37-old.yaml"
  n="$(users_sub vt37-old "$PRIVATE/vt37-old.yaml" "$PRIVATE/vt37-uuids.json")"
  [ "$n" = 0 ] || fail "VT-37: carol's old address still returns $n VLESS proxies"

  printf '%s/%s' "${url%/*}" "$(cat "$PRIVATE/vt37-sid")" >"$PRIVATE/users-url-carol"
  sub_fetch "$(users_url carol)" "$PRIVATE/vt37-new.yaml"
  [ "$SUB_HTTP" = 200 ] || fail "VT-37: carol's new address gave HTTP $SUB_HTTP"
  users_sub vt37-new "$PRIVATE/vt37-new.yaml" "$PRIVATE/vt37-uuids.json" >/dev/null
  jq -e '[.proxies[] | select(.type == "vless")] | length == 1 and .[0].uuid == "new"' \
    "$phase_dir/vt37-new.json" >/dev/null || fail "VT-37: carol's new address does not return one node with her new UUID"
  users_up carol
  edge_begin vt37-new
  local works=0
  users_get vt37-carol-new "$(users_port carol)" || works=1
  edge_end
  users_redact vt37-new "$PRIVATE/vt37-uuids.json"
  mihomo_log carol
  [ "$works" = 0 ] || fail "VT-37: carol's request with the new UUID failed"
  grep -qE "accepted tcp:probe\.example:80 \[$(xray_tag 443) >> direct\] email: carol\$" \
    "$phase_dir/vt37-new-access.txt" || fail 'VT-37: the access log has no connection of carol with the new UUID'

  users_same vt37 alice dave erin
  users_markers
  scan_markers
}

# VT-38: dave deleted through the panel API (clients/del) and gone from the
# database. As VT-36; the subscriptions and requests of alice, carol (at her
# new address) and erin do not change.
phase_vt38() {
  users_markers
  users_save vt38 alice carol erin
  users_begin vt38 dave
  panel_api POST clients/del/dave
  [ "$(users_db_count dave)" = 0 ] || fail 'VT-38: dave is still in the clients table'
  users_after vt38 dave
  users_unusable vt38 dave
  users_same vt38 alice carol erin
  users_markers
  scan_markers
}

# ---------------------------------------------------------------------------
# Ports: VT-60 to VT-62 (detailed design 9.14; verification plan 4.9). The
# deployed host with 443/tcp open, before the test deviations. The runner
# probes the forwarded ports (tests/vm.py probe_ports) between the phases
# ports-begin and vt60.

# The runner, as the guest sees it on QEMU's user network.
readonly QEMU_HOST=10.0.2.2
readonly PORTS_PCAP="$PRIVATE/ports.pcap"
readonly PORTS_PROBE="$PRIVATE/ports-probe.json"
readonly SUB_HOST=sub.proxy.example
readonly CFD_METRICS_PORT=20241
# LLMNR: the main configuration listens on it at every address, TCP and UDP
# (run 48067478365, detailed design 9.14).
readonly LLMNR_PORT=5355

# ports-begin: the TCP and UDP listeners, UFW, the sshd jail, where the
# stand-in's log ends, and a capture on the uplink of the SYNs and resets
# between the guest and the runner, which runs on until phase vt60.
phase_ports_begin() {
  local dev i
  ss -Hltnp >"$phase_dir/tcp-listeners.txt"
  ss -Hlnup >"$phase_dir/udp-listeners.txt"
  ufw status verbose >"$phase_dir/ufw.txt"
  fail2ban-client status sshd >"$phase_dir/sshd-jail.txt"
  stat -c %s "$EVIDENCE/standin/connections.jsonl" >"$PRIVATE/ports-standin-offset"
  dev="$(uplink)"
  [ -n "$dev" ] || driver_fail 'no IPv4 default route'
  uplink_addr >"$PRIVATE/ports-guest"
  printf 'uplink %s, guest address %s\n' "$dev" "$(cat "$PRIVATE/ports-guest")" >"$phase_dir/uplink.txt"
  rm -f "$PORTS_PCAP" "$PORTS_PROBE"
  systemctl reset-failed vps-ports-capture.service 2>/dev/null || true
  systemd-run --quiet --unit vps-ports-capture -- tcpdump -Z root -i "$dev" -nn -U -w "$PORTS_PCAP" \
    "tcp and host $QEMU_HOST and tcp[tcpflags] & (tcp-syn|tcp-rst) != 0"
  # tcpdump writes the file header once the capture is active.
  for i in $(seq 50); do
    [ "$(stat -c %s "$PORTS_PCAP" 2>/dev/null || echo 0)" -lt 24 ] || return 0
    [ "$i" -lt 50 ] || break
    sleep 0.2
  done
  driver_fail 'tcpdump did not start'
}

# ports_count GUEST PORT KIND: in the capture, the SYNs from the runner to
# GUEST:PORT (syn), the SYN-ACKs from it (synack) or its resets (rst).
ports_count() {
  awk -v g="$1.$2" -v h="$QEMU_HOST." -v k="$3" '
    k == "syn" && index($3, h) == 1 && $5 == g ":" && $7 == "[S]," { n++ }
    k == "synack" && $3 == g && $7 == "[S.]," { n++ }
    k == "rst" && $3 == g && $7 ~ /^\[R/ { n++ }
    END { print n + 0 }' "$phase_dir/capture.txt"
}

# ports_result PORT PROBE: the runner's result of PROBE (quiet, tls-none,
# tls-sub, tls-target) on PORT.
ports_result() {
  jq -r --argjson p "$1" --arg k "$2" '.[] | select(.port == $p and .probe == $k) | .result' "$PORTS_PROBE"
}

# VT-60 and VT-61 (detailed design 9.14): from the runner's results, the
# capture and the stand-in's log. The ports to probe follow from this host;
# every TCP listener outside loopback must be one of them.
phase_vt60() {
  local guest port syn synack kind der extra want got leaf n i offset
  local -a closed
  systemctl stop vps-ports-capture.service 2>/dev/null || true
  [ -s "$PORTS_PROBE" ] || driver_fail 'no results from the runner'
  [ -s "$PORTS_PCAP" ] || driver_fail 'no capture from ports-begin'
  cp "$PORTS_PROBE" "$phase_dir/probe.json"
  tcpdump -nn -tt -r "$PORTS_PCAP" >"$phase_dir/capture.txt" 2>/dev/null || driver_fail 'the capture is unreadable'
  guest="$(cat "$PRIVATE/ports-guest")"

  closed=(80 "$(state_value panel_port)" "$SUB_PORT"
    "$(jq -r '[.inbounds[] | select(.tag == "api") | .port] | if length == 1 then .[0] else "" end' "$XRAY_CONFIG")"
    "$CFD_METRICS_PORT" "$(jq -r '.metrics.listen // "" | sub("^.*:"; "")' "$XRAY_CONFIG")" "$LLMNR_PORT")
  for port in "${closed[@]}"; do
    [[ "$port" =~ ^[0-9]+$ ]] || driver_fail "a port to probe is not known (${closed[*]})"
  done
  want="$(printf '%s\n' 22 443 "${closed[@]}" | sort -nu | tr '\n' ' ')"
  got="$(jq -r '[.[].port] | unique | .[]' "$PORTS_PROBE" | sort -nu | tr '\n' ' ')"
  [ "$want" = "$got" ] || driver_fail "the runner probed the ports $got; this host needs $want"
  jq -e 'group_by(.port) | all(([.[].probe] | sort) == ["quiet", "tls-none", "tls-sub", "tls-target"])' \
    "$PORTS_PROBE" >/dev/null || driver_fail 'not one result of each probe for each port'
  ! jq -e 'any(.[]; .result == "no forward")' "$PORTS_PROBE" >/dev/null ||
    driver_fail 'a forwarded port did not accept on the runner'
  extra="$(awk '{ a = $4; p = a; sub(/.*:/, "", p); sub(/:[^:]*$/, "", a); gsub(/[][]/, "", a); sub(/%.*/, "", a)
      if (a !~ /^127\./ && a != "::1") print p }' "$EVIDENCE/ports-begin/tcp-listeners.txt" | sort -nu |
    grep -vxF -f <(printf '%s\n' 22 443 "${closed[@]}") || true)"
  [ -z "$extra" ] || fail "VT-61: TCP listeners outside loopback on ports not probed: $(tr '\n' ' ' <<<"$extra")"

  # VT-60: a probed port answers when the guest sends a SYN-ACK to the runner.
  # The table first, so that a failure leaves every port in the evidence.
  : >"$phase_dir/ports.txt"
  for port in 22 443 "${closed[@]}"; do
    printf '%s: SYN in %s, SYN-ACK out %s, RST out %s; unasked %s; TLS without SNI, with %s, with target.example: %s\n' \
      "$port" "$(ports_count "$guest" "$port" syn)" "$(ports_count "$guest" "$port" synack)" \
      "$(ports_count "$guest" "$port" rst)" \
      "$(jq -r --argjson p "$port" '.[] | select(.port == $p and .probe == "quiet") | .result + (if .first_line then " (" + .first_line + ")" else "" end)' "$PORTS_PROBE")" \
      "$SUB_HOST" "$(for kind in tls-none tls-sub tls-target; do ports_result "$port" "$kind"; done | paste -sd, -)" \
      >>"$phase_dir/ports.txt"
  done
  for port in 22 443 "${closed[@]}"; do
    syn="$(ports_count "$guest" "$port" syn)"
    synack="$(ports_count "$guest" "$port" synack)"
    [ "$syn" -ge 1 ] || driver_fail "no SYN of the runner reached port $port"
    case "$port" in
      22 | 443) [ "$synack" -ge 1 ] || fail "VT-60: port $port did not answer the runner" ;;
      *)
        [ "$synack" = 0 ] || fail "VT-60: port $port answered the runner"
        [ "$(ports_result "$port" quiet)" != data ] || fail "VT-60: port $port sent data to the runner"
        ;;
    esac
  done
  jq -e '.[] | select(.port == 22 and .probe == "quiet") | .result == "data" and (.first_line | startswith("SSH-2.0-"))' \
    "$PORTS_PROBE" >/dev/null || fail 'VT-60: port 22 did not send an SSH banner to the runner'

  # VT-61: only 443 presents a certificate, the stand-in's to each of the
  # three ClientHellos, and none names the subscription host.
  leaf="$(openssl x509 -in "$CA_DIR/leaf.crt" -noout -fingerprint -sha256)"
  n=0
  while IFS=$'\t' read -r port kind der; do
    printf '%s' "$der" | base64 -d >"$PRIVATE/ports-cert.der" || driver_fail 'a certificate from the runner is not base64'
    openssl x509 -inform DER -in "$PRIVATE/ports-cert.der" -noout -subject -issuer -ext subjectAltName \
      -fingerprint -sha256 >"$phase_dir/cert-$port-$kind.txt" 2>&1 ||
      fail "VT-61: port $port ($kind) presented something that is not a certificate"
    ! grep -qiF "$SUB_HOST" "$phase_dir/cert-$port-$kind.txt" ||
      fail "VT-61: port $port ($kind) presented a certificate that names $SUB_HOST"
    [ "$port" = 443 ] || fail "VT-61: port $port ($kind) presented a certificate"
    grep -qxF "$leaf" "$phase_dir/cert-$port-$kind.txt" ||
      fail "VT-61: port 443 ($kind) presented a certificate other than the stand-in's"
    n=$((n + 1))
  done < <(jq -r '.[] | select(.der) | [.port, .probe, .der] | @tsv' "$PORTS_PROBE")
  [ "$n" = 3 ] || fail "VT-61: port 443 presented $n certificates, not one to each of the three ClientHellos"

  # REALITY forwarded the three to the target: the stand-in completed three
  # handshakes, with no SNI, the subscription host and target.example. It
  # logs a connection when it ends.
  offset="$(cat "$PRIVATE/ports-standin-offset")"
  for i in $(seq 30); do
    tail -c "+$((offset + 1))" "$EVIDENCE/standin/connections.jsonl" | grep -v '"event"' >"$phase_dir/standin.jsonl" || true
    [ "$(jq -s --arg l "$STANDIN:443" '[.[] | select(.tls and .local == $l)] | length' "$phase_dir/standin.jsonl")" \
      -lt 3 ] || break
    [ "$i" -lt 30 ] || break
    sleep 1
  done
  got="$(jq -sr --arg l "$STANDIN:443" '[.[] | select(.tls and .local == $l) | .sni // "-"] | sort | join(" ")' \
    "$phase_dir/standin.jsonl")"
  [ "$got" = "- $SUB_HOST target.example" ] ||
    fail "VT-61: the stand-in's TLS connections had the SNIs '$got', not none, $SUB_HOST and target.example"
  fail2ban-client status sshd >"$phase_dir/sshd-jail.txt"
  scan_markers
}

# VT-62: vps-hardening's verify passes on the deployed host with 443/tcp open.
phase_vt62() {
  capture vt62 "$VH" verify
  expect_rc vt62 0
}

# ---------------------------------------------------------------------------
# VT-92 and VT-94 (detailed design 9.15).

# VT-94: on the host of VT-62, vps-hardening's verify and the strict
# verification of vps-tuning (its README: x-ui.service active, and NOFILE of
# at least 65536 in its configuration, its main process and their direct
# children) both pass. The warning count at the end of the second is only
# recorded.
phase_vt94() {
  capture vt94-hardening "$VH" verify
  capture vt94-tuning env REQUIRE_PROXY_SERVICE=1 PROXY_SERVICE_UNITS=x-ui.service dvt verify
  expect_rc vt94-hardening 0
  expect_rc vt94-tuning 0
}

readonly VT92_COUNT=45
readonly VT92_PORT=7892
# Well above REALITY's wait after Xray starts: until its probe of the target
# ends, about 5 seconds after the start, an authenticated connection waits
# 5 seconds at a time (detailed design 9.15, 14). With a timeout of 5 seconds
# those requests failed or succeeded by milliseconds.
readonly VT92_TIMEOUT=20
# The line of verification plan VT-92 for "seconds", in seconds.
readonly VT92_LIMIT=10

# xui_procs: the main process of x-ui and its direct children (Xray), or "-".
xui_procs() {
  local main children=''
  main="$(systemctl show -P MainPID x-ui.service)"
  [ "$main" = 0 ] || children="$(pgrep -d ' ' -P "$main" || true)"
  printf '%s %s\n' "$main" "${children:--}"
}

# VT-92: Mihomo as in VT-20; outage.py asks for probe.example through it once
# a second, each request on a new connection; after five successes x-ui is
# restarted. The judge bounds the interruption from the requests on either
# side of the failed ones. The observation of 9.7 around it, and the lines of
# the error log where Xray starts, are evidence only.
phase_vt92() {
  local pid before after t0 t1 i ok rc=0 judged=0
  mihomo_up vt92 "$VT92_PORT"
  before="$(xui_procs)"
  edge_begin vt92
  ip netns exec vpsns-client python3 "$BUNDLE/tests/guest/outage.py" --proxy "127.0.0.1:$VT92_PORT" \
    --url http://probe.example/ --body 'stand-in probe.example' --count "$VT92_COUNT" --timeout "$VT92_TIMEOUT" \
    >"$phase_dir/vt92.jsonl" &
  pid=$!
  for i in $(seq 150); do
    ok="$(grep -c '"ok": true' "$phase_dir/vt92.jsonl" || true)"
    [ "$ok" -lt 5 ] || break
    if [ "$i" -eq 150 ]; then
      kill "$pid" "$EDGE_PID" 2>/dev/null || true
      driver_fail 'VT-92: five requests did not succeed before the restart'
    fi
    sleep 0.1
  done
  t0="$(date +%s.%N)"
  systemctl restart x-ui.service || rc=$?
  t1="$(date +%s.%N)"
  wait "$pid" || { kill "$EDGE_PID" 2>/dev/null || true; driver_fail 'VT-92: outage.py failed'; }
  edge_end
  grep -F '] core: ' "$PRIVATE/edge-vt92-error.log" >"$phase_dir/vt92-core.txt" || true
  wait_xui_stable
  after="$(xui_procs)"
  mihomo_log vt92
  systemctl stop vps-mihomo-vt92 2>/dev/null || true
  printf '%s\n' "systemctl restart x-ui.service: began $t0, returned $t1, exit $rc" \
    "x-ui main process and its children before: $before" "after: $after" >"$phase_dir/vt92-restart.txt"
  [ "$rc" = 0 ] || fail "VT-92: systemctl restart x-ui.service exited $rc"
  { [ "${after%% *}" != 0 ] && [ "${after%% *}" != "${before%% *}" ]; } ||
    driver_fail 'VT-92: the main process of x-ui did not change'
  python3 - "$phase_dir/vt92.jsonl" "$t0" "$VT92_COUNT" "$VT92_LIMIT" >"$phase_dir/vt92-result.txt" <<'PY' ||
import json
import sys

path, t0, count, limit = sys.argv[1], float(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4])
with open(path, encoding='utf-8') as f:
    recs = sorted((json.loads(line) for line in f if line.strip()), key=lambda r: r['seq'])
for r in recs:
    print(f"{r['seq']:2d} start {r['start'] - t0:+7.2f} s, end {r['end'] - t0:+7.2f} s: "
          f"{'ok' if r['ok'] else 'failed'}, status {r['status']} {r.get('error', '')}".rstrip())
if recs:
    slow = max(recs, key=lambda r: r['end'] - r['start'])
    print(f"slowest request: {slow['seq']}, started {slow['start'] - t0:+.2f} s, took {slow['end'] - slow['start']:.2f} s")


def done(code, text):
    print(text)
    sys.exit(code)


# Times are relative to the start of the restart command.
if [r['seq'] for r in recs] != list(range(count)):
    done(2, f'{len(recs)} of {count} requests recorded')
step = max(b['start'] - a['start'] for a, b in zip(recs, recs[1:]))
if step > 1.5:
    done(2, f'the requests did not start once a second (largest step {step:.2f} s)')
before = [r for r in recs if r['end'] < t0]
if len(before) < 5 or not all(r['ok'] for r in before):
    done(2, 'not every request that ended before the restart succeeded')
ok = [r for r in recs if r['ok']]
failed = [r for r in recs if not r['ok']]
if failed:
    # Up at the start of A, the last success before the first failure; up
    # again by the end of B, the first success after the last failure.
    first, last = failed[0], failed[-1]
    earlier = [r for r in ok if r['seq'] < first['seq']]
    if not earlier:
        done(2, 'no request succeeded before the first failure')
    a = earlier[-1]
    later = [r for r in ok if r['seq'] > last['seq']]
    print(f"{len(failed)} requests failed; they started from {first['start'] - t0:+.2f} s "
          f"to {last['start'] - t0:+.2f} s")
    if not later:
        done(1, f"no request succeeded after the last failure, {last['end'] - t0:+.2f} s")
    b = later[0]
    if len(later) < 5:
        done(1, f'only {len(later)} requests after the last failure')
else:
    print('no request failed')
    a, b = max(zip(ok, ok[1:]), key=lambda p: p[1]['end'] - p[0]['start'])
bound = b['end'] - a['start']
print(f"upper bound of the interruption: {bound:.2f} s, from the start of request {a['seq']} "
      f"to the end of request {b['seq']}")
if bound > limit:
    done(1, f'the interruption may have lasted {bound:.2f} s, more than {limit:g} s')
done(0, f'the interruption lasted at most {bound:.2f} s')
PY
    judged=$?
  tail -n 4 "$phase_dir/vt92-result.txt" | sed 's/^/    /'
  case "$judged" in
    0) ;;
    2) driver_fail "VT-92: $(tail -n 1 "$phase_dir/vt92-result.txt")" ;;
    *) fail "VT-92: $(tail -n 1 "$phase_dir/vt92-result.txt")" ;;
  esac
}

# ---------------------------------------------------------------------------
# VT-55 (detailed design 9.16).

readonly VT55_CONTROL=/var/tmp/vt55-control

# VT-55: on the host of VT-94, none of the forms of acme.sh and of a stored
# Cloudflare API Token that tests/guest/filescan.py looks for, in any file
# outside the kernel's virtual file systems, the bundle (its tests hold the
# forms) and the evidence. The same scan must then find each form in a planted
# tree, or finding nothing would prove nothing.
phase_vt55() {
  local judged=0
  python3 "$BUNDLE/tests/guest/filescan.py" --root / --exclude "$BUNDLE" --exclude "$EVIDENCE" \
    --expect "$XUI_DB" --expect /usr/local/x-ui/x-ui --expect /etc/crontab --expect /root/.bashrc \
    >"$phase_dir/vt55-scan.json" || driver_fail 'VT-55: the scan of the host failed'
  rm -rf "$VT55_CONTROL"
  python3 - "$VT55_CONTROL" <<'PY' || driver_fail 'VT-55: planting the control tree failed'
import os
import sys


def put(rel, data):
    path = os.path.join(sys.argv[1], rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'wb') as f:
        f.write(data)


# Split as in filescan.py.
cert = b'-----BEGIN ' + b'ARGO TUNNEL TOKEN-----'
saved = b'SAVED_' + b'CF_'
put('root/.acme.sh/acme.sh', b'#!/bin/sh\n')
put('root/.acme.sh/acme.sh.env', b'alias acme.sh=true\n')
put('root/.acme.sh/account.conf', saved + b"Token='x'\n")
put('root/.cloudflared/cert.pem', cert + b'\neA==\n')
# Binary, and the header across two of the scan's 1 MiB blocks.
put('var/lib/blob.db', b'\0' * (2**20 - 10) + cert + b'\0' * 100)
put('etc/cron.d/acme', b'0 0 * * * root "/root/.acme.sh"/acme.sh --cron\n')
put('root/.bashrc', b'. "/root/.acme.sh/acme.sh.env"\n')
PY
  python3 "$BUNDLE/tests/guest/filescan.py" --root "$VT55_CONTROL" >"$phase_dir/vt55-control.json" ||
    driver_fail 'VT-55: the scan of the control tree failed'
  rm -rf "$VT55_CONTROL"
  python3 - "$phase_dir/vt55-scan.json" "$phase_dir/vt55-control.json" "$VT55_CONTROL" \
    >"$phase_dir/vt55-result.txt" <<'PY' ||
import json
import os
import sys

scan_path, control_path, control_root = sys.argv[1:4]


def done(code, text):
    print(text)
    sys.exit(code)


def found(scan):
    return dict({'names': sorted(scan['names']), 'hooks': sorted(scan['hooks'])},
                **{k: sorted(v) for k, v in scan['content'].items()})


def planted(*rel):
    return sorted(os.path.join(control_root, r) for r in rel)


try:
    with open(scan_path, encoding='utf-8') as f:
        scan = json.load(f)
    with open(control_path, encoding='utf-8') as f:
        control = json.load(f)
except (OSError, ValueError) as e:
    done(2, f'cannot read the scans: {e}')
print(f"host: {scan['files']} files, {scan['bytes']} bytes in {scan['seconds']} s; excluded "
      f"{', '.join(scan['excluded'])}; skipped {len(scan['skipped'])} virtual file systems")
print(f"hook files read: {', '.join(scan['hook_files']) or 'none'}")
print(f"other names with acme: {', '.join(scan['acme_like']) or 'none'}")
print(f"paths gone during the scan: {len(scan['vanished'])}")
want = {'names': planted('root/.acme.sh', 'root/.acme.sh/acme.sh', 'root/.acme.sh/acme.sh.env'),
        'hooks': planted('etc/cron.d/acme', 'root/.bashrc'),
        'cloudflared-cert': planted('root/.cloudflared/cert.pem', 'var/lib/blob.db'),
        'acme-cf-saved': planted('root/.acme.sh/account.conf')}
if control['errors'] or found(control) != want:
    done(2, f'the scan of the planted tree found {found(control)}, not {want}')
print(f'planted tree: all {sum(map(len, want.values()))} planted items found')
unread = [p for p, read in scan['expected'].items() if not read]
if scan['errors'] or unread:
    done(2, f"the scan of the host is incomplete: errors {scan['errors'][:3]}, not read {unread}")
hits = found(scan)
if any(hits.values()):
    done(1, 'found ' + '; '.join(f"{k}: {', '.join(v)}" for k, v in hits.items() if v))
done(0, 'no acme.sh and no stored Cloudflare API Token in the forms scanned')
PY
    judged=$?
  tail -n 6 "$phase_dir/vt55-result.txt" | sed 's/^/    /'
  case "$judged" in
    0) ;;
    2) driver_fail "VT-55: $(tail -n 1 "$phase_dir/vt55-result.txt")" ;;
    *) fail "VT-55: $(tail -n 1 "$phase_dir/vt55-result.txt")" ;;
  esac
}

main "$@"
