# shellcheck shell=bash
# target-check (detailed design 2.7, 5): checks a candidate REALITY target from
# this VPS, address by address, and publishes the result for the preflight
# item target.checked.
# Globals defined here are read by the other modules, which ShellCheck checks separately.
# shellcheck disable=SC2034

readonly VPS_PROBE_HOST_DEFAULT=vps-proxy-setup-probe.invalid
readonly VPS_TLS_TIMEOUT=15
readonly VPS_TLS_ATTEMPTS=5
readonly VPS_BODY_MAX=4194304
readonly VPS_TC_MAX_ADDRS=16
readonly VPS_TC_MAX_REDIRECTS=5
# ip and jq judge the local IPv6 as the item ipv6.egress does.
readonly VPS_TC_DEPS=(curl openssl getent ip jq sha256sum timeout)
# The check items of a complete record, in output order.
readonly VPS_TARGET_ITEMS=(root deps resolve tls.handshake tls.version tls.alpn tls.cert tls.group \
  http.root probe.host probe.authority)
# The items checked at each address.
readonly VPS_TC_ADDR_ITEMS=(tls.handshake tls.version tls.alpn tls.cert tls.group http.root probe.host \
  probe.authority)
readonly VPS_TARGET_RECORD_KEYS=(format version time target probe_host summary result)
readonly VPS_TARGET_MAX_AGE=$((7 * 24 * 3600))

# Lines of the record: "check.ID=LEVEL NOTE" and "address=FAMILY ADDRESS[ 未测：REASON]".
VPS_TC_LINES=()
VPS_TC_ADDR_LINES=()
# The addresses checked, and per "ID|ADDRESS" the level and the note.
VPS_TC_ADDRS=()
declare -gA VPS_TC_LEVEL=() VPS_TC_NOTE=()

tc_report() {
  local level="$1" id="$2" note="$3"
  report "$level" "$id" "$note"
  VPS_TC_LINES+=("check.$id=$level ${note//[[:cntrl:]]/ }")
}

tc_skip_rest() {
  local reason="$1" id
  for id in "${VPS_TC_ADDR_ITEMS[@]}"; do
    if [ "$id" = tls.group ]; then
      tc_report INFO "$id" "$reason，未测（不判定）"
    else
      tc_report SKIP "$id" "$reason"
    fi
  done
}

# tc_note ID ADDRESS LEVEL NOTE: the result of one item at one address.
tc_note() {
  VPS_TC_LEVEL["$1|$2"]="$3"
  VPS_TC_NOTE["$1|$2"]="$4"
}

tc_rank() {
  case "$1" in
    FAIL) printf 4 ;;
    WARN) printf 3 ;;
    SKIP) printf 2 ;;
    PASS) printf 1 ;;
    *) printf 0 ;;
  esac
}

# One line per item: the worst level of its addresses, a skipped address
# above a passed one, so the item passes only if every address passed; the
# note lists the addresses with their own levels.
tc_report_items() {
  local id addr level worst note
  for id in "${VPS_TC_ADDR_ITEMS[@]}"; do
    worst=INFO
    note=''
    for addr in "${VPS_TC_ADDRS[@]}"; do
      level="${VPS_TC_LEVEL["$id|$addr"]}"
      [ "$(tc_rank "$level")" -le "$(tc_rank "$worst")" ] || worst="$level"
      note+="${note:+；}$addr $level：${VPS_TC_NOTE["$id|$addr"]}"
    done
    tc_report "$worst" "$id" "$note"
  done
}

# tls_probe ADDRESS GROUPS: one TLS handshake to ADDRESS:443 with the SNI of
# the target, offering h2 and http/1.1 and only GROUPS. Prints openssl's
# output; returns its status.
tls_probe() {
  local connect="$1"
  [[ "$connect" != *:* ]] || connect="[$connect]"
  timeout --kill-after=2 "$VPS_TLS_TIMEOUT" openssl s_client -connect "$connect:443" -servername "$VPS_TC_TARGET" \
    -verify_hostname "$VPS_TC_TARGET" -alpn h2,http/1.1 -groups "$2" -showcerts </dev/null 2>&1
}

now_ms() {
  local ns
  ns="$(date +%s%N)"
  printf '%d\n' $((ns / 1000000))
}

# http_fetch PROTO ADDRESS HOST_HEADER PATH OUT_PREFIX: GET https://TARGET PATH
# at ADDRESS, with TLS 1.3 and only X25519, without following redirects.
# Writes at most VPS_BODY_MAX bytes of the body to OUT_PREFIX.body and prints
# "STATUS SHA256 REDIRECT_URL" (redirect may be empty). Returns 1 when curl
# fails, and 2 when PROTO is h2 but the response came over another version:
# --http2 falls back to HTTP/1.1 when ALPN does not select h2.
http_fetch() {
  local proto="$1" addr="$2" host="$3" path="$4" out="$5" meta status rest version redirect hash rc=0
  [[ "$addr" != *:* ]] || addr="[$addr]"
  # head stops the transfer at VPS_BODY_MAX (detailed design 5) and curl then
  # ends with 23, a write error. The status goes to stderr, which carries
  # nothing else without --show-error. --noproxy keeps these requests direct,
  # like the TLS probe, when https_proxy is inherited. -q, which must come
  # first, skips .curlrc: a "location" there would follow the redirects.
  # --resolve holds the connection to ADDRESS; --globoff takes a path from a
  # redirect as it is.
  local -a opts=(-q --silent --noproxy '*' --max-time "$VPS_TLS_TIMEOUT" --connect-timeout "$VPS_TLS_TIMEOUT"
    --proto '=https' --tlsv1.3 --curves X25519 --resolve "$VPS_TC_TARGET:443:$addr" --globoff
    --output - --write-out '%{stderr}%{http_code} %{http_version} %{redirect_url}')
  if [ "$proto" = h2 ]; then
    opts+=(--http2)
  else
    opts+=(--http1.1)
  fi
  [ "$VPS_TC_INSECURE" -eq 0 ] || opts+=(--insecure)
  [ "$host" = "$VPS_TC_TARGET" ] || opts+=(--header "Host: $host")
  curl "${opts[@]}" "https://$VPS_TC_TARGET$path" 2>"$out.meta" | head -c "$VPS_BODY_MAX" >"$out.body" || rc=$?
  case "$rc" in
    0) ;;
    23) [ "$(wc -c <"$out.body")" -eq "$VPS_BODY_MAX" ] || return 1 ;;
    *) return 1 ;;
  esac
  meta="$(<"$out.meta")"
  status="${meta%% *}"
  rest="${meta#* }"
  version="${rest%% *}"
  redirect="${rest#* }"
  [ "$redirect" != "$rest" ] || redirect=''
  [ "$proto" != h2 ] || [ "$version" = 2 ] || return 2
  hash="$(sha256sum <"$out.body")" || return 1
  printf '%s %s %s\n' "$status" "${hash%% *}" "$redirect"
}

# url_split URL: sets VPS_URL_SCHEME, VPS_URL_HOST (lower case), VPS_URL_PORT
# (the scheme's default when absent) and VPS_URL_PATH (with the query, without
# the fragment) of an absolute URL, as curl gives a redirect.
VPS_URL_SCHEME=''
VPS_URL_HOST=''
VPS_URL_PORT=''
VPS_URL_PATH=''
url_split() {
  local rest authority
  VPS_URL_SCHEME="${1%%://*}"
  VPS_URL_SCHEME="${VPS_URL_SCHEME,,}"
  rest="${1#*://}"
  authority="${rest%%[/?#]*}"
  VPS_URL_PATH="${rest:${#authority}}"
  VPS_URL_PATH="${VPS_URL_PATH%%#*}"
  [[ "$VPS_URL_PATH" == /* ]] || VPS_URL_PATH="/$VPS_URL_PATH"
  authority="${authority##*@}"
  if [[ "$authority" == \[* ]]; then
    VPS_URL_HOST="${authority%%]*}]"
    rest="${authority#"$VPS_URL_HOST"}"
  else
    VPS_URL_HOST="${authority%%:*}"
    rest="${authority#"$VPS_URL_HOST"}"
  fi
  VPS_URL_HOST="${VPS_URL_HOST,,}"
  VPS_URL_PORT="${rest#:}"
  if [ -z "$VPS_URL_PORT" ]; then
    case "$VPS_URL_SCHEME" in
      https) VPS_URL_PORT=443 ;;
      http) VPS_URL_PORT=80 ;;
    esac
  fi
}

# A gate stop is a result, not an interruption, so it clears the exit note.
tc_check_root_deps() {
  if [ "$(id -u)" -ne 0 ]; then
    tc_report FAIL root '必须以 root 运行'
    VPS_EXIT_NOTE=''
    stop_at_gate
  fi
  tc_report PASS root '以 root 运行'
  if ! deps_report deps "${VPS_TC_DEPS[@]}"; then
    VPS_EXIT_NOTE=''
    stop_at_gate
  fi
  VPS_TC_LINES+=('check.deps=PASS 依赖的命令齐全')
}

# fetch_failed STATUS WHAT: the reason, from http_fetch's STATUS, that the
# request WHAT gave no usable response.
fetch_failed() {
  if [ "$1" -eq 2 ]; then
    printf '%s没有协商到 HTTP/2（curl 改用了别的版本）' "$2"
  else
    printf '%s失败' "$2"
  fi
}

# tc_resolve: the addresses of the target (detailed design 5). Sets
# VPS_TC_ADDRS and VPS_TC_ADDR_LINES and reports resolve; returns 1 when the
# addresses cannot be checked, after the other items were reported.
# --no-addrconfig lists the IPv6 addresses also on a host without IPv6, so
# that the record names them as not checked.
tc_resolve() {
  local resolved addr facts usable routes count six=0 reason='' untested=''
  local -a v4=() v6=()
  resolved="$(getent --no-addrconfig ahosts -- "$VPS_TC_TARGET" 2>/dev/null)" || resolved=''
  while IFS= read -r addr; do
    case "$addr" in
      '') ;;
      *:*) v6+=("$addr") ;;
      *) v4+=("$addr") ;;
    esac
  done < <(awk '!seen[$1]++ { print $1 }' <<<"$resolved")
  if [ "${#v4[@]}" -eq 0 ]; then
    reason='没有 IPv4 地址'
    if [ "${#v6[@]}" -gt 0 ]; then
      tc_report FAIL resolve "解析不到 $VPS_TC_TARGET 的 IPv4 地址（只有 IPv6 地址：$(join_by ' ' "${v6[@]}")）"
    else
      tc_report FAIL resolve "解析不到 $VPS_TC_TARGET 的地址"
    fi
  elif [ "${#v6[@]}" -gt 0 ]; then
    if ! facts="$(ipv6_egress_facts)"; then
      reason='无法读取本机的 IPv6 地址或路由'
      tc_report FAIL resolve "$reason，不能确定是否要核实 IPv6 地址 $(join_by ' ' "${v6[@]}")"
    else
      read -r usable _ routes <<<"$facts"
      if [ "$usable" -gt 0 ] && [ "$routes" -gt 0 ]; then
        six=1
      else
        untested='本机没有可用的 IPv6'
      fi
    fi
  fi
  if [ -z "$reason" ]; then
    count="${#v4[@]}"
    [ "$six" -eq 0 ] || count=$((count + ${#v6[@]}))
    if [ "$count" -gt "$VPS_TC_MAX_ADDRS" ]; then
      reason="要核实的地址多于 $VPS_TC_MAX_ADDRS 个"
      tc_report FAIL resolve "要核实的地址有 $count 个，多于 $VPS_TC_MAX_ADDRS 个；只核实一部分不能算通过"
    fi
  fi
  if [ -n "$reason" ]; then
    for addr in "${v4[@]}"; do
      VPS_TC_ADDR_LINES+=("ipv4 $addr 未测：$reason")
    done
    for addr in "${v6[@]}"; do
      VPS_TC_ADDR_LINES+=("ipv6 $addr 未测：$reason")
    done
    tc_skip_rest "$reason"
    return 1
  fi
  for addr in "${v4[@]}"; do
    VPS_TC_ADDR_LINES+=("ipv4 $addr")
  done
  VPS_TC_ADDRS=("${v4[@]}")
  for addr in "${v6[@]}"; do
    if [ "$six" -eq 1 ]; then
      VPS_TC_ADDR_LINES+=("ipv6 $addr")
      VPS_TC_ADDRS+=("$addr")
    else
      VPS_TC_ADDR_LINES+=("ipv6 $addr 未测：$untested")
    fi
  done
  reason="地址：$(join_by ' ' "${v4[@]}" "${v6[@]}")；要核实：$(join_by ' ' "${VPS_TC_ADDRS[@]}")"
  [ -z "$untested" ] || reason+="；IPv6 地址未测（$untested）"
  tc_report INFO resolve "$reason；是否在共享 CDN 上、是否与本机同一网络，按文档查询网络归属"
}

# tc_root ADDRESS: http.root at ADDRESS (detailed design 5).
tc_root() {
  local addr="$1" path=/ hops=0 res status redirect rc unverified=''
  [ "$VPS_TC_INSECURE" -eq 0 ] || unverified='（证书无效，未验证证书）'
  while :; do
    rc=0
    res="$(http_fetch h2 "$addr" "$VPS_TC_TARGET" "$path" "$VPS_TMP/root")" || rc=$?
    if [ "$rc" -ne 0 ]; then
      tc_note http.root "$addr" FAIL "$(fetch_failed "$rc" "经 h2 请求 $path ")$unverified"
      return 0
    fi
    read -r status _ redirect <<<"$res"
    case "$status" in
      200)
        if [ "$hops" -eq 0 ]; then
          tc_note http.root "$addr" PASS "/ 返回 200$unverified"
        else
          tc_note http.root "$addr" PASS "/ 经 $hops 次同一主机名的跳转到 $path，返回 200$unverified"
        fi
        return 0
        ;;
      3??) ;;
      *)
        tc_note http.root "$addr" FAIL "$path 返回 $status$unverified"
        return 0
        ;;
    esac
    if [ -z "$redirect" ]; then
      tc_note http.root "$addr" FAIL "$path 返回 $status，但没有跳转地址$unverified"
      return 0
    fi
    url_split "$redirect"
    if [ "$VPS_URL_SCHEME" != https ]; then
      tc_note http.root "$addr" FAIL "$path 返回 $status，跳转到 ${VPS_URL_SCHEME:-未知} 协议$unverified"
      return 0
    elif [ "$VPS_URL_HOST" != "${VPS_TC_TARGET,,}" ]; then
      tc_note http.root "$addr" FAIL "$path 返回 $status，跳转到别的主机名 $VPS_URL_HOST$unverified"
      return 0
    elif [ "$VPS_URL_PORT" != 443 ]; then
      tc_note http.root "$addr" FAIL "$path 返回 $status，跳转到端口 $VPS_URL_PORT$unverified"
      return 0
    fi
    hops=$((hops + 1))
    if [ "$hops" -gt "$VPS_TC_MAX_REDIRECTS" ]; then
      tc_note http.root "$addr" FAIL "跳转超过 $VPS_TC_MAX_REDIRECTS 次$unverified"
      return 0
    fi
    path="$VPS_URL_PATH"
  done
}

# probe_judge ID PROTO ADDRESS: the cross-authority probe of detailed design 5.
probe_judge() {
  local id="$1" proto="$2" addr="$3" base1 base2 probe rc=0
  local s1 h1 s2 h2 sp hp
  local clean='只能发现交叉路由，结果干净不证明隔离'
  base1="$(http_fetch "$proto" "$addr" "$VPS_TC_TARGET" / "$VPS_TMP/$id.base1")" &&
    base2="$(http_fetch "$proto" "$addr" "$VPS_TC_TARGET" / "$VPS_TMP/$id.base2")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    tc_note "$id" "$addr" WARN "$(fetch_failed "$rc" '以目标为 Host 的基准请求')，无法比较"
    return 0
  fi
  probe="$(http_fetch "$proto" "$addr" "$VPS_TC_PROBE" / "$VPS_TMP/$id.probe")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    tc_note "$id" "$addr" WARN "$(fetch_failed "$rc" "探测请求（Host 为 $VPS_TC_PROBE）")，无法判定"
    return 0
  fi
  read -r s1 h1 _ <<<"$base1"
  read -r s2 h2 _ <<<"$base2"
  read -r sp hp _ <<<"$probe"
  if [[ "$sp" != 2?? ]]; then
    tc_note "$id" "$addr" PASS "探测请求返回 $sp；$clean"
  elif [ "$hp" = "$h1" ] || [ "$hp" = "$h2" ]; then
    tc_note "$id" "$addr" PASS "探测请求返回 $sp，内容与基准相同；$clean"
  elif [ "$h1" = "$h2" ]; then
    tc_note "$id" "$addr" FAIL "按 Host 返回了别的内容（探测 $sp，基准 $s1），可能交叉路由"
  else
    tc_note "$id" "$addr" WARN "探测请求返回 $sp，但两次基准的内容不同（动态页面），无法按内容比较"
  fi
}

# tc_check_address ADDRESS: the items of detailed design 5 at one address,
# each connection held to it with the SNI of the target.
tc_check_address() {
  local addr="$1" out ms ok=0 first='' sorted min med max list version alpn verify cert issuer enddate group id
  local -a times=()
  VPS_TC_INSECURE=0
  for _ in $(seq "$VPS_TLS_ATTEMPTS"); do
    ms="$(now_ms)"
    if out="$(tls_probe "$addr" X25519)" && [[ "$out" == *$'\nNew, TLS'* || "$out" == 'New, TLS'* ]]; then
      times+=($(($(now_ms) - ms)))
      ok=$((ok + 1))
      [ -n "$first" ] || first="$out"
    fi
  done
  if [ "$ok" -eq 0 ]; then
    tc_note tls.handshake "$addr" FAIL "$VPS_TLS_ATTEMPTS 次只提供 X25519 的 TLS 握手全部失败"
    for id in tls.version tls.alpn tls.cert http.root probe.host probe.authority; do
      tc_note "$id" "$addr" SKIP '握手失败'
    done
    tc_note tls.group "$addr" INFO '握手失败，未测（不判定）'
    return 0
  fi
  sorted="$(printf '%s\n' "${times[@]}" | sort -n)"
  min="$(head -n 1 <<<"$sorted")"
  max="$(tail -n 1 <<<"$sorted")"
  med="$(sed -n "$(((ok + 1) / 2))p" <<<"$sorted")"
  list="握手耗时最小 ${min} ms，中位数 ${med} ms，最大 ${max} ms"
  if [ "$ok" -lt "$VPS_TLS_ATTEMPTS" ]; then
    tc_note tls.handshake "$addr" WARN "只提供 X25519，$VPS_TLS_ATTEMPTS 次中 $ok 次成功；$list"
  else
    tc_note tls.handshake "$addr" PASS "只提供 X25519，$VPS_TLS_ATTEMPTS 次都成功；$list"
  fi

  # sed quits at the first match itself: head closing the pipe early could
  # kill sed with SIGPIPE under pipefail (detailed design 8).
  version="$(sed -n 's/^New, \(TLSv[0-9.]*\), Cipher is .*/\1/p;T;q' <<<"$first")"
  if [ "$version" = TLSv1.3 ]; then
    tc_note tls.version "$addr" PASS 'TLS 1.3'
  else
    tc_note tls.version "$addr" FAIL "协商的是 ${version:-未知}，不是 TLS 1.3"
  fi
  alpn="$(sed -n 's/^ALPN protocol: //p;T;q' <<<"$first")"
  if [ "$alpn" = h2 ]; then
    tc_note tls.alpn "$addr" PASS '提供 h2,http/1.1 时协商到 h2'
  else
    tc_note tls.alpn "$addr" FAIL "提供 h2,http/1.1 时协商到的不是 h2（${alpn:-没有协商 ALPN}）"
  fi
  verify="$(sed -n 's/^ *Verify return code: //p' <<<"$first" | tail -n 1)"
  cert="$(sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p;/-----END CERTIFICATE-----/q' <<<"$first")"
  issuer="$(openssl x509 -noout -issuer <<<"$cert" 2>/dev/null)" || issuer=''
  enddate="$(openssl x509 -noout -enddate <<<"$cert" 2>/dev/null)" || enddate=''
  issuer="${issuer#issuer=}"
  enddate="${enddate#notAfter=}"
  if [ "${verify%% *}" = 0 ]; then
    tc_note tls.cert "$addr" PASS "证书链和主机名有效；签发者 ${issuer:-未知}，到期 ${enddate:-未知}"
  else
    VPS_TC_INSECURE=1
    tc_note tls.cert "$addr" FAIL "证书无效（${verify:-没有验证结果}）；签发者 ${issuer:-未知}，到期 ${enddate:-未知}"
  fi

  group=''
  if out="$(tls_probe "$addr" X25519MLKEM768:X25519)"; then
    group="$(sed -n 's/^Negotiated TLS1\.3 group: //p;T;q' <<<"$out")"
    [ -n "$group" ] || group="$(sed -n 's/^\(Server\|Peer\) Temp Key: \([^,]*\).*/\2/p;T;q' <<<"$out")"
  fi
  tc_note tls.group "$addr" INFO "提供 X25519MLKEM768 和 X25519 时协商到 ${group:-未知}（不判定）"

  tc_root "$addr"
  probe_judge probe.host http1.1 "$addr"
  probe_judge probe.authority h2 "$addr"
}

# Publish the record: a temporary file in the same directory, then a rename,
# so a reader sees the old or the new record and never a partial one.
tc_publish() {
  local tmp line result=PASS
  [ "$VPS_COUNT_FAIL" -eq 0 ] || result=FAIL
  # Each failure below says itself that nothing was published.
  if ! { [ -d "$VPS_ETC_DIR" ] || mkdir -m 0700 -- "$VPS_ETC_DIR"; } 2>/dev/null ||
    ! { [ -d "$VPS_TARGET_DIR" ] || mkdir -m 0700 -- "$VPS_TARGET_DIR"; } 2>/dev/null; then
    VPS_EXIT_NOTE=''
    printf '[x] 无法创建 %s，结果未发布\n' "$VPS_TARGET_DIR" >&2
    return 1
  fi
  tmp="$(mktemp -- "$VPS_TARGET_DIR/.$VPS_TC_TARGET.XXXXXXXX" 2>/dev/null)" || {
    VPS_EXIT_NOTE=''
    printf '[x] 无法在 %s 中写入，结果未发布\n' "$VPS_TARGET_DIR" >&2
    return 1
  }
  VPS_CLEANUP+=("$tmp")
  # From here the exit note depends on whether the rename below has happened.
  VPS_EXIT_NOTE_TMP="$tmp"
  if ! {
    {
      printf 'format=2\nversion=%s\ntime=%s\ntarget=%s\nprobe_host=%s\n' \
        "$VPS_VERSION" "$VPS_TC_TIME" "$VPS_TC_TARGET" "$VPS_TC_PROBE"
      for line in "${VPS_TC_ADDR_LINES[@]}"; do
        printf 'address=%s\n' "$line"
      done
      for line in "${VPS_TC_LINES[@]}"; do
        printf '%s\n' "$line"
      done
      printf 'summary=pass:%d fail:%d warn:%d skip:%d\nresult=%s\n' \
        "$VPS_COUNT_PASS" "$VPS_COUNT_FAIL" "$VPS_COUNT_WARN" "$VPS_COUNT_SKIP" "$result"
    } >"$tmp" 2>/dev/null && chmod 0600 -- "$tmp" 2>/dev/null &&
      mv -f -- "$tmp" "$VPS_TARGET_DIR/$VPS_TC_TARGET" 2>/dev/null
  }; then
    VPS_EXIT_NOTE=''
    printf '[x] 写入 %s 失败，结果未发布\n' "$VPS_TARGET_DIR/$VPS_TC_TARGET" >&2
    return 1
  fi
  printf '\n结果已写入 %s\n' "$VPS_TARGET_DIR/$VPS_TC_TARGET"
}

cmd_target_check() {
  local arg addr
  VPS_TC_TARGET=''
  VPS_TC_PROBE="$VPS_PROBE_HOST_DEFAULT"
  VPS_TC_INSECURE=0
  while [ "$#" -gt 0 ]; do
    arg="$1"
    case "$arg" in
      --probe-host=*)
        shift
        set -- --probe-host "${arg#*=}" "$@"
        continue
        ;;
      --probe-host)
        [ "$#" -ge 2 ] || usage_error '--probe-host 缺少取值'
        VPS_TC_PROBE="$2"
        shift 2
        ;;
      -*) usage_error "未知参数：$arg" ;;
      *)
        [ -z "$VPS_TC_TARGET" ] || usage_error "多余的参数：$arg"
        VPS_TC_TARGET="$arg"
        shift
        ;;
    esac
  done
  [ -n "$VPS_TC_TARGET" ] || usage_error 'target-check 缺少主机名'
  hostname_reason "$VPS_TC_TARGET" 2 || usage_error "主机名不合法：$VPS_REASON"
  hostname_reason "$VPS_TC_PROBE" 2 || usage_error "--probe-host 不合法：$VPS_REASON"
  [ "$VPS_TC_PROBE" != "$VPS_TC_TARGET" ] || usage_error '--probe-host 不能与目标相同'

  # From the end of the argument checks until the record is renamed into
  # place, an internal error or a signal leaves the old record, and the exit
  # says so (detailed design 2.7).
  VPS_EXIT_NOTE="[x] target-check 中途结束，结果未发布；$VPS_TARGET_DIR/$VPS_TC_TARGET 本次未更新"
  tc_check_root_deps
  vps_tmp_init
  VPS_TC_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  if tc_resolve; then
    for addr in "${VPS_TC_ADDRS[@]}"; do
      tc_check_address "$addr"
    done
    tc_report_items
  fi

  if tc_publish; then
    finish_checks
  fi
  report_summary
  exit "$VPS_EXIT_FAIL"
}

# target_record_check FILE TARGET: whether FILE is a valid record (detailed
# design 2.7). Sets VPS_TR_STATE to "pass", "fail" or "invalid", with
# VPS_TR_REASON, VPS_TR_AGE (seconds), VPS_TR_WARNS (item IDs with WARN) and
# VPS_TR_TIME (the time of the record; deploy writes it into deploy.conf).
VPS_TR_STATE=''
VPS_TR_REASON=''
VPS_TR_AGE=0
VPS_TR_WARNS=''
VPS_TR_TIME=''
target_record_check() {
  local file="$1" target="$2" attrs line key value id level when now
  local pass=0 fail=0 warn=0 skip=0 v4_count=0
  local address_re='^(ipv4 [0-9.]+|ipv6 [0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*)( 未测：.+)?$'
  local -a addresses=()
  local -A rec=() items=() seen=()
  VPS_TR_STATE=invalid
  VPS_TR_WARNS=''
  VPS_TR_AGE=0
  VPS_TR_TIME=''
  if [ -L "$file" ] || [ ! -e "$file" ]; then
    VPS_TR_REASON='没有核实结果'
    return 0
  fi
  attrs="$(file_attrs "$file")" || attrs=''
  if [ "$attrs" != 'regular file|0|600' ]; then
    VPS_TR_REASON='结果文件不是属于 root、权限 0600 的普通文件'
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *=*) ;;
      *)
        VPS_TR_REASON='结果文件格式不可识别'
        return 0
        ;;
    esac
    key="${line%%=*}"
    value="${line#*=}"
    case "$key" in
      check.*)
        id="${key#check.}"
        if [ -n "${items[$id]+set}" ]; then
          VPS_TR_REASON="结果文件中检查项 $id 重复"
          return 0
        fi
        items[$id]="${value%% *}"
        ;;
      address) addresses+=("$value") ;;
      *)
        if [ -n "${rec[$key]+set}" ]; then
          VPS_TR_REASON="结果文件中 $key 重复"
          return 0
        fi
        rec[$key]="$value"
        ;;
    esac
  done <"$file"
  for key in "${VPS_TARGET_RECORD_KEYS[@]}"; do
    if [ -z "${rec[$key]+set}" ]; then
      VPS_TR_REASON="结果文件缺少 $key（可能被截断）"
      return 0
    fi
  done
  if [ "${rec[format]}" = 1 ]; then
    VPS_TR_REASON='结果文件是旧的格式（format=1），门禁已改为逐个地址核实，要重新核实'
    return 0
  elif [ "${rec[format]}" != 2 ]; then
    VPS_TR_REASON='结果文件的格式未知'
    return 0
  fi
  if [ "${rec[target]}" != "$target" ]; then
    VPS_TR_REASON='结果文件中的目标与输入不一致'
    return 0
  fi
  for value in "${addresses[@]}"; do
    if ! [[ "$value" =~ $address_re ]]; then
      VPS_TR_REASON='结果文件中有不可识别的地址行'
      return 0
    fi
    line="${value#* }"
    line="${line%% *}"
    if [ -n "${seen[$line]+set}" ]; then
      VPS_TR_REASON="结果文件中地址 $line 重复"
      return 0
    fi
    seen[$line]=1
    [[ "$value" != ipv4\ * ]] || v4_count=$((v4_count + 1))
  done
  if [ "$v4_count" -eq 0 ]; then
    VPS_TR_REASON='结果文件中没有 IPv4 地址'
    return 0
  fi
  when="$(date -u -d "${rec[time]}" +%s 2>/dev/null)" || when=''
  now="$(date -u +%s)"
  if ! is_uint "$when" || ! [[ "${rec[time]}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
    [ "$when" -gt "$now" ]; then
    VPS_TR_REASON='结果文件的时间无效或晚于本机当前时间'
    return 0
  fi
  for id in "${VPS_TARGET_ITEMS[@]}"; do
    level="${items[$id]-}"
    case "$level" in
      PASS) pass=$((pass + 1)) ;;
      FAIL) fail=$((fail + 1)) ;;
      WARN)
        warn=$((warn + 1))
        VPS_TR_WARNS+="${VPS_TR_WARNS:+ }$id"
        ;;
      SKIP) skip=$((skip + 1)) ;;
      INFO) ;;
      *)
        VPS_TR_REASON="结果文件缺少检查项 $id"
        return 0
        ;;
    esac
  done
  if [ "${#items[@]}" -ne "${#VPS_TARGET_ITEMS[@]}" ]; then
    VPS_TR_REASON='结果文件中有未知的检查项'
    return 0
  fi
  if [ "${rec[summary]}" != "pass:$pass fail:$fail warn:$warn skip:$skip" ]; then
    VPS_TR_REASON='结果文件的汇总与检查项不一致'
    return 0
  fi
  VPS_TR_AGE=$((now - when))
  VPS_TR_TIME="${rec[time]}"
  if [ "${rec[result]}" = PASS ] && [ "$fail" -eq 0 ]; then
    VPS_TR_STATE=pass
  elif [ "${rec[result]}" = FAIL ] && [ "$fail" -gt 0 ]; then
    VPS_TR_STATE=fail
    VPS_TR_REASON='核实结果不通过'
  else
    VPS_TR_REASON='结果文件的结论与检查项不一致'
  fi
}
