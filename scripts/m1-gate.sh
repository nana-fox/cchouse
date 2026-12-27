#!/usr/bin/env bash
# M1 no-mock integration gate (docs/contracts/m1-retake-plan.md §2.2 item 6, §3 gate B: L0–L2).
#
#   L0  build + every unit test: rust (cargo build/test --release), app swift build/test, cli swift test,
#       guest-image + scripts test-*.sh, app/scripts/build-app.sh (bundled cch / cch-nethelper / pinned xray).
#   L1  real cch-nethelper + real xray from the built bundle:
#         positive — your node(s) from $CCH_GATE_NODES → xray-config → xray → probe-exit (3× stable,
#                    public) → probe-dns (no fake-ip);
#         negative — secret-free bad nodes must fail with exactly the right classified error code
#                    (N4: REALITY against a loopback TLS server that is not REALITY → tls_handshake_failed);
#         resolve-dial-ip — a public name resolves over DoH to a public IPv4; an IP literal → invalid_config.
#   L2  real gateway + VM + guestd + cch + VirtioFS + clipboard, headless: the built app runs against a
#       fresh temporary CCHOUSE_HOME seeded from $CCH_GATE_BASE; cch start / exec, guestd active,
#       VirtioFS both ways, clipboard over vsock both ways (control.sock guest_clipboard_set /
#       guest_clipboard_wait → guestd clipboard_set / clipboard_changed), egress strictly via the node.
#       The host NSPasteboard side of the bridge is focus-gated by design and stays an L3 manual check.
#       The fixed_node lock file, shared folders at ~/share/<name> with cwd mapping, `cch use` / `cch claude` (default account, unshared-cwd
#       hint), an offline account (「离线」, no egress, no DNS, no secrets file) and a host_direct account
#       (DHCP address instead of the gateway's 10.98.0.2, egress via the Mac).
#       A separate first-launch window prepares the official Claude cache over the host network.
#       Close any unrelated test app session before running and use a logged-in macOS desktop.
#
# Usage: scripts/m1-gate.sh [L0] [L1] [L2]        (default: all three)
#   CCH_GATE_NODES  file with `exit=<link>`, optional `front=<link>` and optional `expect_ip=<IPv4>` (the
#                   node's known exit; otherwise L1's probe-exit result is the expectation). Required for
#                   L1 positive / L2 egress (missing → BLOCKED, non-zero exit).
#   CCH_GATE_BASE   optional layout 3 public disk directory (raw, EFI and manifest), APFS cloned.
#                   Defaults to the verified disk ID cache in ~/Library/Caches/cchouse-gate/base/.
#   CCH_GATE_DL_CACHE  optional layout 3 downloads/ directory. Verified files are APFS cloned before cold setup.
#   Without either seed, the isolated App downloads and installs the runtime normally.
#   CCH_GATE_DMG    final candidate DMG to mount read-only (L2 only, no local App build).
#                   Writes m1-result.md and a 0600 m1-result.json in a private report directory.
#   CCH_GATE_LABEL  free text put in the report (e.g. "clash-tun-on").
#   CCH_GATE_REPORT_DIR  default ${TMPDIR:-/tmp}/cch-gate-reports.
#   CCH_BACKGROUND  defaults to 1 (background headless App launch without stealing focus); set 0 to override.
#
# Credentials: this shell never holds a node link. scripts/m1-gate-kit.py reads $CCH_GATE_NODES itself
# and hands links to nethelper / xray over stdin only (`xray run -c stdin:`); Xray's raw output stays in
# that process's memory and only fixed category labels / nethelper's xray-diagnostic code come back.
# Nothing secret is ever an argument. Exit IPs (sensitive, not credentials) reach the kit on fd 3.
#
# Never touches ~/Library/Application Support/cchouse or any backup of it: everything runs under a
# private /tmp/cch-m1-gate.XXXXXX that the EXIT trap removes (only that path, re-validated) after
# stopping the VM, the app and xray. If that directory cannot be created and verified, nothing runs.
set -uo pipefail
umask 077

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KIT="$ROOT/scripts/m1-gate-kit.py"
APP="$ROOT/app/build/cchouse.app"
BIN="$APP/Contents/Resources/bin"
LEVELS="${*:-L0 L1 L2}"
STAMP="$(date +%Y%m%d-%H%M%S)"

# ---------------------------------------------------------------- private work dir (P0)
# Only a fresh, real, user-owned directory matching this exact pattern may ever be deleted.
WORK_RE='^(/private)?/tmp/cch-m1-gate\.[A-Za-z0-9]{6}$'
valid_work() { # valid_work path → 0 iff it is our private temp dir
  local d="${1:-}"
  [ -n "$d" ] && [[ "$d" =~ $WORK_RE ]] && [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ]
}
if [ -z "${CCH_M1_INTERNAL_WORK:-}" ]; then
  exec python3 -I "$KIT" start-work "$ROOT/scripts/m1-gate.sh" "$@"
fi
WORK="$CCH_M1_INTERNAL_WORK"
if ! valid_work "$WORK" ||
   ! python3 -I "$KIT" check-work-lease "$WORK" "${CCH_M1_INTERNAL_LEASE:-}" ; then
  echo "m1-gate: invalid private work directory" >&2
  exit 1
fi
unset CCH_M1_INTERNAL_WORK CCH_M1_INTERNAL_LEASE
readonly WORK
safe_rm_work() { # deletes WORK only if it still is exactly our temp dir
  if valid_work "$WORK" && rm -rf -- "$WORK"; then return 0; fi
  echo "m1-gate: could not safely remove the temporary work directory" >&2
  return 1
}

CALLER_TMP="${TMPDIR:-/tmp}"
REPORT_DIR="${CCH_GATE_REPORT_DIR:-$CALLER_TMP/cch-gate-reports}"
CCH_BACKGROUND="${CCH_BACKGROUND:-1}"
caller_home="${CCHOUSE_HOME:-}"
CCHOUSE_HOME="$WORK/home"   # exported only inside L2 (unit tests resolve the default root themselves)
ACCT="gate01"        # fixed_node
ACCT_OFF="gate02"    # offline
ACCT_NAT="gate03"    # host_direct (only seeded when the base has netmode_dhcp)
TLS_PID=""
APP_PID=""
DMG_MOUNT=""
DMG_SHA=""
APP_COMMIT=""
DISK_ID="" BASE_VERSION="" BASE_DISK_SHA="" GUESTD_COMMIT=""
FAILS=0 BLOCKED=0 PASSES=0
SENSITIVE=()   # exit IPs; given to the kit on fd 3 for scrubbing / leak scans (never as arguments)
GATE_EXIT_IP=""
HOST_EXIT_URL=https://api.ipify.org

stop_tls() {
  if [ -n "$TLS_PID" ]; then
    kill "$TLS_PID" 2>/dev/null
    wait "$TLS_PID" 2>/dev/null
    TLS_PID=""
  fi
}

stop_gate_app() {
  local _
  [ -n "$APP_PID" ] || return 0
  # The app handles TERM by stopping its VMs. The private process group also covers its helpers.
  kill -TERM "$APP_PID" 2>/dev/null
  for _ in $(seq 1 110); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 0.2; done
  kill -KILL -- "-$APP_PID" 2>/dev/null || kill -KILL "$APP_PID" 2>/dev/null
  wait "$APP_PID" 2>/dev/null
  APP_PID=""
}

cleanup_work() {
  stop_tls
  stop_gate_app
  if [ -n "$DMG_MOUNT" ] && ! hdiutil detach "$DMG_MOUNT" -quiet; then
    echo "m1-gate: could not detach candidate; private directory has been retained" >&2
    return 1
  fi
  safe_rm_work
}
cleanup() {
  local rc=$?
  trap '' HUP INT TERM
  cleanup_work || { [ "$rc" -ne 0 ] || rc=1; }
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Test/build subprocesses may leave temporary files when interrupted. Keep them under the EXIT trap.
export TMPDIR="$WORK/tmp/"
mkdir -p "$TMPDIR" || exit 1

if [ -n "${CCH_GATE_DMG:-}" ]; then
  [ "$LEVELS" = L2 ] || { echo 'm1-gate: candidate mode requires exactly L2' >&2; exit 2; }
  if [ -z "${CCH_GATE_REPORT_DIR:-}" ]; then
    REPORT_DIR="$(mktemp -d "$CALLER_TMP/cch-m1-evidence.XXXXXX")" || exit 1
  fi
  if [ ! -d "$REPORT_DIR" ] || [ -L "$REPORT_DIR" ] ||
     [ "$(stat -f '%Lp:%u' "$REPORT_DIR")" != "700:$(id -u)" ]; then
    echo 'm1-gate: candidate mode requires a private CCH_GATE_REPORT_DIR (mktemp -d)' >&2
    exit 2
  fi
  if [ -e "$REPORT_DIR/m1-result.json" ] || [ -L "$REPORT_DIR/m1-result.json" ]; then
    echo 'm1-gate: candidate result already exists; use a fresh evidence directory' >&2
    exit 2
  fi
  REPORT="$REPORT_DIR/m1-result.md"
  if [ -e "$REPORT" ] || [ -L "$REPORT" ]; then
    echo 'm1-gate: candidate report already exists; use a fresh evidence directory' >&2
    exit 2
  fi
else
  REPORT="$REPORT_DIR/m1-gate-$STAMP.md"
  mkdir -p "$REPORT_DIR" 2>/dev/null
fi

# ---------------------------------------------------------------- helpers
log() { printf '%s\n' "$*" | tee -a "$REPORT" >/dev/null; printf '%s\n' "$*" >&2; }
pass() { PASSES=$((PASSES + 1)); log "- ✅ $1"; }
fail() { FAILS=$((FAILS + 1)); log "- ❌ $1"; }
blocked() { BLOCKED=$((BLOCKED + 1)); log "- ⛔ BLOCKED: $1"; }
section() { log ""; log "## $1"; }
kit() { python3 -I "$KIT" "$@"; }
sensitive_fd3() { printf '%s\n' ${SENSITIVE[@]+"${SENSITIVE[@]}"}; }
scrub() { kit scrub --fd3 3< <(sensitive_fd3); }

# jget KEY.PATH… : reads one JSON document on stdin, prints the value at each dotted path ("" if absent).
jget() { python3 -I -c '
import json, sys
try: doc = json.load(sys.stdin)
except Exception: doc = None
for path in sys.argv[1:]:
    v = doc
    for k in path.split("."):
        if isinstance(v, list) and k.isdigit() and int(k) < len(v): v = v[int(k)]
        elif isinstance(v, dict): v = v.get(k)
        else: v = None
    print("" if v is None else (json.dumps(v, ensure_ascii=False) if isinstance(v, (dict, list)) else v))' "$@"; }

# Category counts → "label×n …" (labels come from the kit's fixed table only).
cats_line() { python3 -I -c '
import json, sys
c = json.loads(sys.argv[1] or "{}")
print(" ".join("%s×%d" % (k, v) for k, v in sorted(c.items())) or "（无）")' "$1"; }

# Runs a command, keeps only its last few lines in a private file (never in the report unscrubbed).
step() { # step "name" cmd...
  local name="$1"; shift
  local out="$WORK/step-$(echo "$name" | tr -c 'a-zA-Z0-9' '_').log"
  "$@" >"$out" 2>&1
  local rc=$?
  if [ $rc -eq 0 ]; then pass "$name"; return 0; fi
  fail "${name}（退出码 ${rc}；末尾输出见下）"
  tail -n 15 "$out" | sed 's/^/      /' | scrub >>"$REPORT"
  return 1
}

free_port() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

timeout_run() { # timeout_run seconds cmd... (an external command, whole seconds)
  # The command runs in a process group of its own, so a timeout can end all of it and nothing else.
  # 15 s after TERM comes KILL: cch may take 10 s to detach. Whatever outlives the command is killed too.
  # 124 means that the time ran out, or that this timer failed: never a result of the command itself.
  (
    # Settings such as PERL5OPT can break the timer, and no command here needs them.
    unset ${!PERL@} ${!VERSIONER_PERL@}
    export PERL_BADLANG=0
    exec /usr/bin/perl -e '
      use POSIX qw(:signal_h);
      my ($gate, $left) = splice @ARGV, 0, 2;
      my $parent = getppid;
      my $late = 0;
      # Unlike kill 0, getpgrp fails for an exited gate that nobody has reaped yet (macOS).
      exit 124 if getpgrp($gate) < 0;
      pipe(my $gone, my $alive) or exit 124;
      # The group leader only waits for this process to end, however that happens, then kills the group.
      # Until it is reaped below, the group ID cannot be reused by anyone else.
      $SIG{TERM} = "IGNORE";
      my $group = fork;
      defined $group or exit 124;
      if (!$group) {
        $SIG{$_} = "IGNORE" for qw(HUP INT QUIT);
        setpgrp(0, 0);
        close $_ for $alive, *STDIN, *STDOUT, *STDERR;
        1 while !defined sysread($gone, my $byte, 1);
        kill "KILL", -$$;
        exit;
      }
      $SIG{TERM} = "DEFAULT";
      setpgrp($group, $group);
      my $command = fork;
      defined $command or exit 124;
      if (!$command) {
        setpgrp(0, $group) or exit 124;
        delete $ENV{PERL_BADLANG};
        exec { $ARGV[0] } @ARGV;
        print STDERR "timeout_run: $ARGV[0]: $!\n";
        exit($!{ENOENT} ? 127 : 126);
      }
      $SIG{$_} = "DEFAULT" for qw(INT QUIT);
      # Hold neither end of the pipes the command is part of.
      open STDIN, "<", "/dev/null";
      open $_, ">", "/dev/null" for *STDOUT, *STDERR;
      $SIG{ALRM} = sub {
        alarm 1;
        # The caller may be a subshell that outlives the gate.
        exit 124 if getppid != $parent or getpgrp($gate) < 0;
        $left--;
        $late = kill "TERM", -$group if $left == 0;
        kill "KILL", -$group if $left <= -15;
      };
      # The caller may have blocked the signal.
      sigprocmask(SIG_UNBLOCK, POSIX::SigSet->new(SIGALRM)) or exit 124;
      alarm 1;
      1 while waitpid($command, 0) != $command;
      my $status = $?;
      alarm 0;
      kill "KILL", -$group;
      waitpid $group, 0;
      exit 124 if $late;
      exit($status & 127 ? 128 + ($status & 127) : $status >> 8);
    ' "$$" "$@"
  ) 0<&0 &   # explicit stdin: async jobs otherwise get /dev/null
  wait "$!"
}

expect_code() { # expect_code "name" expected actual
  if [ -n "$3" ] && [ "$3" = "$2" ]; then pass "$1 → $3"; else fail "$1：期望 $2，实际 ${3:-（无错误码/未失败）}"; fi
}

case "${CCH_GATE_NODES:-}" in
  *"Application Support/cchouse"*|*cchouse-cli*) echo "m1-gate: refusing to read nodes from a cchouse data directory or its backup" >&2; exit 2 ;;
esac
NODES="$(kit nodes-summary)"

if ! (
  if [ -n "${CCH_GATE_DMG:-}" ]; then set -C; fi
  {
    echo "# M1 gate report $STAMP"
    echo ""
    echo "- levels: $LEVELS"
    echo "- label: ${CCH_GATE_LABEL:-（未标注，请用 CCH_GATE_LABEL 标注 Clash TUN 开/关）}"
    echo "- host: $(sw_vers -productVersion 2>/dev/null) $(uname -m)"
    echo "- git: $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)$(git -C "$ROOT" diff --quiet 2>/dev/null || echo ' (dirty)')"
    if [ "$NODES" = none ]; then echo "- nodes: 未提供"; else echo "- nodes: 已提供（${NODES}）"; fi
  } >"$REPORT"
) 2>/dev/null; then
  echo "m1-gate: cannot write report under $REPORT_DIR" >&2; exit 1
fi

# ---------------------------------------------------------------- L0
run_l0() {
  section "L0 · 构建与全量单测"
  step "锁定的 Rust、musl guestd、App 与 CLI" bash "$ROOT/scripts/ci-native.sh" test
  # Only the hermetic test-*.sh (soak-disk.sh boots VMs from a data root and is not a unit test).
  for t in "$ROOT"/guest-image/tests/test-*.sh "$ROOT"/scripts/tests/test-*.sh; do
    [ -f "$t" ] && step "$(basename "$(dirname "$(dirname "$t")")"): $(basename "$t")" bash "$t"
  done
  step "app/scripts/build-app.sh" "$ROOT/app/scripts/build-app.sh"
}

# ---------------------------------------------------------------- L1
# session NODE_SRC PROBE… → JSON on stdout (node from the nodes file, or a secret-free link on stdin).
session() { local src="$1"; shift; local a=() p; for p in "$@"; do a+=(--probe "$p"); done; kit xray-session "$BIN" --node "$src" "${a[@]}"; }

run_l1() {
  section "L1 · 真 nethelper + xray"
  for h in cch-nethelper xray; do
    [ -x "$BIN/$h" ] || { fail "缺少 $BIN/${h}（先跑 L0 或 app/scripts/build-app.sh）"; return; }
  done
  log "- xray: $("$BIN/xray" version | head -1 | awk '{print $1, $2}')（配置经 stdin，原始输出不落盘）"

  log ""; log "### 负向（无凭据坏节点，错误码严格匹配）"
  local r
  # N1: nothing listens on TEST-NET-1 → direct SOCKS5 probe cannot connect.
  printf '%s' '{"proxy":"192.0.2.1:1080","timeout_ms":4000}' |
    timeout_run 20 "$BIN/cch-nethelper" probe-exit >/dev/null 2>"$WORK/n1.err"
  expect_code "N1 直连 SOCKS5 不可达" upstream_connect_failed "$(head -1 "$WORK/n1.err" | jget error_code)"

  # N2/N3: unreachable exit behind xray; then wrong inbound credentials.
  r="$(printf '%s' '{"exit":"socks5://gate:gate@192.0.2.1:1080"}' | session stdin probe-exit probe-exit:badauth)"
  if [ "$(jget start_ok <<<"$r")" = True ]; then
    expect_code "N2 xray → 不可达出口" upstream_connect_failed "$(jget results.0.refined <<<"$r")"
    expect_code "N3 SOCKS 认证错误" proxy_auth_failed "$(jget results.1.refined <<<"$r")"
    log "    xray 诊断类别：$(cats_line "$(jget categories <<<"$r")")"
  else
    fail "N2 xray 未能启动（$(jget start_code <<<"$r")）"
  fi

  # N4: VLESS REALITY with a made-up key against a loopback TLS server that is not a REALITY server.
  # Loopback keeps host routing (Clash TUN, captive DNS) out of it, so Xray always reaches the handshake:
  # the probe must be classified exactly tls_handshake_failed, from Xray's own evidence.
  local tport; tport="$(free_port)"
  if openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=localhost -days 1 \
       -keyout "$WORK/n4.key" -out "$WORK/n4.crt" >/dev/null 2>&1; then
    python3 -I "$KIT" tls-server "$tport" "$WORK/n4.crt" "$WORK/n4.key" >/dev/null 2>&1 &
    TLS_PID=$!
    sleep 0.5
    r="$(printf '{"exit":"vless://00000000-0000-4000-8000-000000000000@127.0.0.1:%s?security=reality&sni=localhost&pbk=Z84J2IelR9ch3k8VtlVhhs5ycBUlXA7wHBWcBrjqnAw&sid=01&fp=chrome&type=tcp&flow=xtls-rprx-vision"}' "$tport" |
      session stdin probe-exit)"
    stop_tls
    if [ "$(jget start_ok <<<"$r")" = True ]; then
      expect_code "N4 REALITY 公钥错误（探测结果，经 xray 证据归类）" tls_handshake_failed "$(jget results.0.refined <<<"$r")"
      expect_code "N4 xray-diagnostic 归类" tls_handshake_failed "$(jget diag <<<"$r")"
      log "    xray 诊断类别：$(cats_line "$(jget categories <<<"$r")")"
    else
      fail "N4 xray 未能启动（$(jget start_code <<<"$r")）"
    fi
  else
    fail "N4 无法生成本地 TLS 证书（openssl）"
  fi

  # N5: malformed link is rejected before any I/O.
  r="$(printf '%s' '{"exit":"vless://not-a-node"}' | session stdin probe-exit)"
  local n5; n5="$(jget start_code <<<"$r")"
  if [ "$n5" = invalid_config ] || [ "$n5" = invalid_request ]; then pass "N5 非法节点链接 → $n5"
  else fail "N5 非法节点链接：期望 invalid_config，实际 ${n5:-（已启动）}"; fi

  log ""; log "### resolve-dial-ip（宿主 DoH 解析节点拨号 IP，无凭据）"
  # Parse before shell substitution can strip trailing newlines from field values.
  # pipefail preserves a nonzero helper status even when stdout looks valid.
  local d1
  if d1="$(printf '%s' '{"host":"dns.google","timeout_ms":8000}' |
    timeout_run 30 "$BIN/cch-nethelper" resolve-dial-ip 2>/dev/null |
    python3 -I -c '
import json, re, sys
try:
    doc = json.load(sys.stdin)
except (ValueError, RecursionError):
    doc = None
if not isinstance(doc, dict):
    print("JSON")
elif doc.get("host") != "dns.google":
    print("host")
elif doc.get("source") not in ("google_doh", "cloudflare_doh", "alidns_doh", "dnspod_doh"):  # dial_ip.rs
    print("source")
elif not isinstance(doc.get("ip"), str) or not re.fullmatch(r"[0-9.]{7,15}", doc["ip"]):
    print("ip")
else:
    print(doc["source"], doc["ip"])')"; then
    case "$d1" in
      JSON) fail "D1 resolve-dial-ip 响应不是有效 JSON 对象" ;;
      host|source|ip) fail "D1 resolve-dial-ip ${d1} 字段缺失或不匹配" ;;
      *)
        if kit public-ipv4 "${d1#* }"; then
          pass "D1 resolve-dial-ip 公共域名 → 公网 IPv4（${d1%% *}）"
        else
          fail "D1 resolve-dial-ip ip 字段不是公网 IPv4"
        fi ;;
    esac
  else
    fail "D1 resolve-dial-ip 探测失败（退出码 $?）"
  fi
  printf '%s' '{"host":"203.0.113.9","timeout_ms":4000}' |
    timeout_run 20 "$BIN/cch-nethelper" resolve-dial-ip >/dev/null 2>"$WORK/d2.err"
  expect_code "D2 resolve-dial-ip 拒绝 IP 字面量" invalid_config "$(head -1 "$WORK/d2.err" | jget error_code)"

  log ""; log "### 正向（真实节点）"
  if [ "$NODES" = none ]; then
    blocked "未提供 CCH_GATE_NODES（exit=… [front=…]）：真实节点正向无法验证"
    return
  fi
  r="$(session nodes probe-exit probe-exit probe-exit probe-dns)"
  if [ "$(jget start_ok <<<"$r")" != True ]; then fail "P0 xray-config/启动失败（$(jget start_code <<<"$r")）"; return; fi
  pass "P0 nethelper 生成配置（stdin），xray 经 stdin 启动"
  local i ip ips=()
  for i in 0 1 2; do
    if [ "$(jget results.$i.ok <<<"$r")" = True ]; then
      ip="$(jget results.$i.ip <<<"$r")"; ips+=("$ip"); SENSITIVE+=("$ip")
    else
      fail "P1 第 $((i + 1)) 次出口查询失败（$(jget results.$i.refined <<<"$r")）"
      log "    xray 诊断类别：$(cats_line "$(jget categories <<<"$r")")"; return
    fi
  done
  if [ "${ips[0]}" = "${ips[1]}" ] && [ "${ips[1]}" = "${ips[2]}" ]; then pass "P1 出口 IP 三次一致"; else fail "P1 出口 IP 不稳定"; fi
  if kit public-ipv4 "${ips[0]}"; then pass "P2 出口 IP 为公网 IPv4（非保留 / fake-ip）"
  else fail "P2 出口 IP 落在保留网段（fake-ip / 本地代理劫持？）"; fi
  if [ "$(jget results.3.ok <<<"$r")" = True ]; then pass "P3 经节点 DNS（TCP 8.8.8.8:53）正常、无 fake-ip"
  else fail "P3 DNS 检查失败（$(jget results.3.refined <<<"$r")）"; fi
  GATE_EXIT_IP="${ips[0]}"
  log "    xray 诊断类别：$(cats_line "$(jget categories <<<"$r")")"
}

# ---------------------------------------------------------------- L2
guest_on() { # guest_on ACCT cmd… (run in the shared folder so cwd maps without a GUI approval prompt)
  local a="$1"; shift
  (cd "$SHARE" && timeout_run 45 "$BIN/cch" "$a" -- "$@" </dev/null 2>>"$WORK/cch.err")
}
guest() { guest_on "$ACCT" "$@"; }
# A failing cch or a crashed probe does not show that the guest is cut off, only a probe that ran to its end inside the guest.
guest_cut_off() { # guest_cut_off ACCT tcp|dns PASS_TEXT FAIL_TEXT
  local probe expected out peer reachable="" peers='208.67.222.222/53 1.1.1.1/443 8.8.8.8/443'
  case "$2" in
    # Whoever completes a TCP connection got out, even if the peer then keeps silent. No DNS involved.
    # An address that this Mac cannot reach either would hide a leak.
    tcp)
      for peer in $peers; do
        if timeout_run 5 /bin/bash -c "exec 3<>/dev/tcp/$peer" 2>/dev/null; then reachable=1; break; fi
      done
      if [ -z "$reachable" ]; then blocked "$3：宿主也连不上探测地址，不能验证"; return; fi
      probe='(for peer in '"$peers"'; do
      timeout 5 bash -c "exec 3<>/dev/tcp/$peer"; rc=$?
      case "$rc" in 1 | 124) ;; *) exit "$rc" ;; esac
    done; exit 1)' expected=' 1 ' ;;
    # The gateway drops queries while it is not connected. The guest then retries for minutes. It has IPv4 only.
    dns) probe='timeout 20 getent ahostsv4 www.gstatic.com' expected=' 2 124 ' ;;
  esac
  if ! out="$(guest_on "$1" sh -c "$probe"' >/dev/null 2>&1; echo "probe=$?"')"; then
    fail "$3：客机里的探测没有正常完成"; return
  fi
  out="$(tr -d '\r' <<<"$out" | tail -n 1)"
  if [ "$out" = probe=0 ]; then fail "$4"
  elif [[ "$out" =~ ^probe=[0-9]+$ && "$expected" == *" ${out#probe=} "* ]]; then pass "$3"
  else fail "$3：客机里的探测结果不能说明问题（${out:-无输出}）"; fi
}
# Check the control protocol enum, independently of localized CLI rendering.
list_state() {
  control '{"cmd":"list"}' | python3 -I -c '
import json, sys
response = json.load(sys.stdin)
assert response["ok"] is True
print(next(account["state"] for account in response["accounts"] if account["id"] == sys.argv[1]))
' "$1"
}
# cch_claude DIR args… → `cch claude` (default account) run from DIR; stderr to $WORK/claude.err
cch_claude() { local d="$1"; shift; (cd "$d" && timeout_run 360 "$BIN/cch" claude "$@" </dev/null 2>"$WORK/claude.err"); }
unshared_cwd_refused() {
  local unshared="$WORK/unshared-gate" rc_data=0 rc_unshared=0
  mkdir -p "$unshared" || return 1
  (cd "$CCHOUSE_HOME" && timeout_run 45 "$BIN/cch" "$ACCT" -- true </dev/null >/dev/null 2>>"$WORK/cch.err") || rc_data=$?
  (cd "$unshared" && timeout_run 45 "$BIN/cch" "$ACCT" -- true </dev/null >/dev/null 2>>"$WORK/cch.err") || rc_unshared=$?
  [ "$rc_data" -eq 125 ] && [ "$rc_unshared" -eq 3 ]
}
# As the desktop user on :0 (same display / Xauthority as cch-guestd.service).
guest_x() { # guest_x 'shell snippet'
  local xc="export DISPLAY=:0 XAUTHORITY=/home/claude/.Xauthority; $1"
  guest sh -c "if [ \$(id -u) = 0 ]; then sudo -u claude sh -c '$xc'; else sh -c '$xc'; fi"
}
control() { # control JSON → response line (request on stdin, never argv)
  printf '%s' "$1" | timeout_run 90 python3 -I "$KIT" control "$CCHOUSE_HOME/run/control.sock"
}

seed_base() {
  local base="$1" home="$2" f
  mkdir -p "$home"/{base,run,secrets,accounts} || return 1
  chmod 700 "$home" "$home/secrets" || return 1
  printf '3\n' >"$home/layout-version" || return 1
  for f in debian13-arm64.raw debian13-arm64.efi manifest.json; do
    cp -c "$base/$f" "$home/base/$f" || return 1
  done
}

safe_base_path() {
  local dir="$1" real_home
  case "$dir/" in *"Application Support/cchouse"*|*cchouse-cli*) return 1 ;; esac
  if [ -n "$caller_home" ] && real_home="$(cd "$caller_home" 2>/dev/null && pwd -P)"; then
    case "$dir/" in "$real_home/"*) return 1 ;; esac
  fi
  while [ "$dir" != / ]; do
    if [ -e "$dir/layout-version" ] || [ -L "$dir/layout-version" ] ||
       { [ -d "$dir/accounts" ] && { [ -d "$dir/secrets" ] || [ -e "$dir/state.json" ]; }; }; then
      return 1
    fi
    dir="$(dirname "$dir")"
  done
}

verify_base() {
  local base="$1" expected_id="$2" expected_version="$3" media efi_sha
  if [ ! -f "$base/manifest.json" ] || [ -L "$base/manifest.json" ] ||
     ! "$WORK/gate-manifest" "$base/manifest.json" >"$WORK/base-metadata.json" 2>"$WORK/manifest.out"; then
    BASE_VALIDATION_ERROR="公共盘 manifest 无效，请使用当前 App 生成的运行环境"
    return 1
  fi
  for media in debian13-arm64.raw debian13-arm64.efi; do
    [ -f "$base/$media" ] && [ ! -L "$base/$media" ] || { BASE_VALIDATION_ERROR="缺少公共盘文件"; return 1; }
  done
  BASE_VERSION="$(jget base_version <"$WORK/base-metadata.json")"
  BASE_DISK_SHA="$(jget base_disk_sha256 <"$WORK/base-metadata.json")"
  DISK_ID="$(jget disk_id <"$WORK/base-metadata.json")"
  efi_sha="$(jget base_efi_sha256 <"$WORK/base-metadata.json")"
  if [ -n "$expected_id" ] && { [ "$DISK_ID" != "$expected_id" ] || [ "$BASE_VERSION" != "$expected_version" ]; }; then
    BASE_VALIDATION_ERROR="公共盘与候选 App 的运行环境清单不符"
    return 1
  fi
  if [ "$(shasum -a 256 <"$base/debian13-arm64.raw" | awk '{print $1}')" != "$BASE_DISK_SHA" ] ||
     [ "$(shasum -a 256 <"$base/debian13-arm64.efi" | awk '{print $1}')" != "$efi_sha" ]; then
    BASE_VALIDATION_ERROR="公共盘 raw 或 EFI SHA-256 不匹配"
    return 1
  fi
}

gate_cache_home() {
  (cd "$HOME" && pwd -P)
}

cache_base() {
  # Stage only the three verified base files and publish the directory atomically.
  python3 -I - "$1" "$2" "$3" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile

source, parent = map(Path, sys.argv[1:3])
disk_id = sys.argv[3]
for part in ("Library", "Caches", "cchouse-gate", "base"):
    parent /= part
    parent.mkdir(exist_ok=True, mode=0o700)
    if parent.is_symlink() or not parent.is_dir() or (parent / "layout-version").exists():
        sys.exit("unsafe L2 cache directory")
    if part in ("cchouse-gate", "base") and (parent.stat().st_uid != os.getuid() or parent.stat().st_mode & 0o077):
        sys.exit("L2 cache directory must be private")

target = parent / disk_id
if not target.exists() and not target.is_symlink():
    with tempfile.TemporaryDirectory(prefix=".prepare-", dir=parent) as work:
        staged = Path(work) / "base"
        staged.mkdir(mode=0o700)
        for name in ("debian13-arm64.raw", "debian13-arm64.efi", "manifest.json"):
            subprocess.run(["cp", "-c", source / name, staged / name], check=True)
        try:
            staged.rename(target)
        except OSError:
            if not target.is_dir() or target.is_symlink():
                raise
PY
}

seed_account() { # seed_account ACCT MODE (clone of the temporary base)
  local acct="$1" mode="$2" dir="$CCHOUSE_HOME/accounts/$1"
  mkdir -p "$dir/logs" || return 1
  cp -c "$CCHOUSE_HOME/base/debian13-arm64.raw" "$dir/disk.raw" || return 1
  cp -c "$CCHOUSE_HOME/base/debian13-arm64.efi" "$dir/efi.nvram" || return 1
  chmod 600 "$dir/disk.raw" "$dir/efi.nvram" || return 1
  # The kit reads node links from the private nodes file and writes them only to 0600 secrets.
  kit seed "$CCHOUSE_HOME" "$acct" "$SHARE" "$mode" <"$WORK/base-metadata.json"
}

prepare_host_claude() {
  local base="$1" prep_home="$WORK/cache-prep-home" version started="$SECONDS" failure
  mkdir -p "$prep_home" || return 1
  if [ -n "$base" ]; then seed_base "$base" "$prep_home" || return 1; fi
  if [ -n "${CCH_GATE_DL_CACHE:-}" ]; then
    local cache file
    cache="$(cd "$CCH_GATE_DL_CACHE" && pwd -P)" || return 1
    safe_base_path "$cache" || return 1
    [ -d "$cache/sha256" ] && [ ! -L "$cache/sha256" ] || return 1
    mkdir -p "$prep_home/downloads/sha256" || return 1
    printf '3\n' >"$prep_home/layout-version" || return 1
    for file in "$cache"/sha256/*; do
      [[ "${file##*/}" =~ ^[a-f0-9]{64}$ ]] && [ -f "$file" ] && [ ! -L "$file" ] || continue
      cp -c "$file" "$prep_home/downloads/sha256/" || return 1
    done
  fi
  env -u CCH_LAUNCHED_BY_CLI CCHOUSE_HOME="$prep_home" CCH_BACKGROUND="${CCH_BACKGROUND:-1}" \
    python3 -I -c 'import os, sys; os.setpgid(0, 0); os.execv(sys.argv[1], sys.argv[1:])' \
    "$APP/Contents/MacOS/cchouse" >"$WORK/claude-prep.out" 2>&1 &
  APP_PID=$!
  while [ ! -s "$prep_home/claude-bin/current" ] || [ ! -s "$prep_home/base/manifest.json" ]; do
    # Same fast-fail as release-smoke.sh: the app reports and keeps running after a failed preparation.
    if failure="$(grep -m1 'cchouse: runtime preparation failed:' "$WORK/claude-prep.out" 2>/dev/null)"; then
      stop_gate_app
      printf 'm1-gate: %s\n' "${failure#*cchouse: }" >&2
      return 1
    fi
    if ! kill -0 "$APP_PID" 2>/dev/null || (( SECONDS - started >= 1800 )); then
      stop_gate_app
      return 1
    fi
    sleep 2
  done
  stop_gate_app
  version="$(cat "$prep_home/claude-bin/current")" || return 1
  [[ "$version" =~ ^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,6}(-[A-Za-z0-9._-]+)?$ ]] || return 1
  [ -x "$prep_home/claude-bin/versions/$version/claude" ] || return 1
  [ -s "$prep_home/claude-bin/versions/$version/manifest.json" ] || return 1
  printf '%s\n' "$version"
}

run_l2_claude() {
  local version="$1" out rc=0 directory
  # EX_UNAVAILABLE is the guest wrapper's fail-closed missing-cache contract.
  cch_claude "$SHARE" --version >/dev/null || rc=$?
  if [ "$rc" = 69 ]; then
    pass '缺宿主缓存时，cch claude 返回 69'
  else
    fail '缺宿主缓存时，cch claude 的退出码不符'
  fi

  # Publish the already verified host cache into the existing VirtioFS directory. The App
  # watches the marker on use, so write it after the version directory and receipt are in place.
  local cache="$CCHOUSE_HOME/claude-bin" prepared="$WORK/cache-prep-home/claude-bin"
  if ! { mkdir "$cache/versions" && ditto "$prepared/versions/$version" "$cache/versions/$version" &&
         cp "$prepared/current" "$cache/current.tmp" && mv "$cache/current.tmp" "$cache/current"; }; then
    fail '无法把 App 准备的 Claude 缓存放入临时 VM 共享'
    return
  fi

  if guest findmnt -rn -t virtiofs -o OPTIONS --mountpoint /mnt/cchclaude | tr -d '\r' | grep -Eq '(^|,)ro(,|$)' &&
     guest test -x "/mnt/cchclaude/versions/$version/claude"; then
    pass '宿主 Claude 缓存经只读 VirtioFS 挂载'
  else
    fail '客机未读到只读 VirtioFS Claude 缓存'
  fi
  for directory in "$SHARE" "$CCHOUSE_HOME"; do
    rc=0
    out="$(cch_claude "$directory" --version | tr -d '\r')" || rc=$?
    if [ "$rc" = 0 ] && awk -v version="$version" '$1 == version { found = 1 } END { exit !found }' <<<"$out"; then
      if [ "$directory" = "$SHARE" ]; then
        pass '共享目录下 cch claude --version 与宿主缓存版本一致'
      else
        pass '未共享目录下 cch claude --version 与宿主缓存版本一致'
      fi
    else
      fail 'cch claude --version 的缓存版本或退出码不符'
    fi
  done
  if unshared_cwd_refused; then pass '未共享目录与数据目录在非交互下严格拒绝（不回退家目录）'
  else fail '未共享目录或数据目录未被严格拒绝'; fi
}

host_exit_ip() {
  local ip
  # VZNAT does not use the caller's application-layer proxy or curl config.
  ip="$(
    unset http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY ftp_proxy FTP_PROXY
    curl -q --noproxy '*' -4 -fsS -m 10 "$HOST_EXIT_URL" 2>/dev/null | tr -d '\r\n '
  )" || return 1
  kit public-ipv4 "$ip" || return 1
  printf '%s' "$ip"
}

run_l2() {
  section "L2 · 真 gateway + VM + guestd + cch + VirtioFS + 剪贴板（无头）"
  local base="${CCH_GATE_BASE:-}" pinned="" claude_version="" expected_id="" expected_version="" cache=""
  local BASE_VALIDATION_ERROR=""
  if [ -n "${CCH_GATE_DMG:-}" ]; then
    [ "$LEVELS" = L2 ] && [ -f "$CCH_GATE_DMG" ] || { fail "CCH_GATE_DMG 只用于 L2 且必须是镜像文件"; return; }
    DMG_SHA="$(shasum -a 256 <"$CCH_GATE_DMG" | awk '{print $1}')" || { fail "无法计算候选镜像 SHA-256"; return; }
    local mountpoint="$WORK/volume"
    mkdir "$mountpoint" && hdiutil attach "$CCH_GATE_DMG" -readonly -nobrowse -noautoopen \
      -mountpoint "$mountpoint" -quiet || { fail "无法挂载候选镜像"; return; }
    DMG_MOUNT="$mountpoint"
    APP="$DMG_MOUNT/cchouse.app"
    BIN="$APP/Contents/Resources/bin"
    local source_commit
    APP_COMMIT="$(/usr/libexec/PlistBuddy -c 'Print :CCHGitCommit' "$APP/Contents/Info.plist")"
    source_commit="$(git -C "$ROOT" rev-parse --verify HEAD)"
    if ! [[ "$APP_COMMIT" =~ ^[0-9a-f]{40}$ ]] || [ "$APP_COMMIT" != "$source_commit" ] ||
       [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
      fail "候选 App 的完整提交与当前干净的 L2 门禁 checkout 不一致"
      return
    fi
    log "- 候选 App 提交：$APP_COMMIT"
    log "- 候选 DMG SHA-256：$DMG_SHA"
    pinned="$(python3 -I "$ROOT/scripts/release-acceptance.py" runtime-pin "$APP")" ||
      { fail "候选 App 的运行环境清单或 guestd 校验失败"; return; }
    expected_id="$(jget disk_id <<<"$pinned")"
    expected_version="$(jget version <<<"$pinned")"
    GUESTD_COMMIT="$(jget guestd_commit <<<"$pinned")"
    log "- guestd 提交：$GUESTD_COMMIT"
  fi
  [ -x "$APP/Contents/MacOS/cchouse" ] && [ -x "$BIN/cch" ] || { fail "缺少 App（先跑 L0）"; return; }
  export CCHOUSE_HOME
  if ! swiftc -warnings-as-errors "$ROOT/app/Sources/CCHCore/BaseManifest.swift" "$ROOT/scripts/m1-gate-manifest.swift" \
       -o "$WORK/gate-manifest" >"$WORK/manifest-build.out" 2>&1; then
    fail "无法编译公共盘清单解析器"
    return
  fi
  if [ -n "$base" ]; then
    base="$(cd "$base" && pwd -P)" || { fail "CCH_GATE_BASE 目录不存在"; return; }
    safe_base_path "$base" || { fail "CCH_GATE_BASE 不能指向 cchouse 数据目录或其备份"; return; }
    verify_base "$base" "$expected_id" "$expected_version" || { fail "$BASE_VALIDATION_ERROR"; return; }
  else
    if [ -z "$pinned" ]; then
      local manifest="$APP/Contents/Resources/runtime-manifest.json"
      expected_id="$(jget disk_id <"$manifest")"
      expected_version="$(jget manifest_version <"$manifest")"
    fi
    if ! [[ "$expected_id" =~ ^[a-f0-9]{64}$ ]] || [ -z "$expected_version" ]; then
      fail "App 运行环境清单缺少有效的公共盘标识"; return
    fi
    local cache_home
    if cache_home="$(gate_cache_home)"; then
      cache="$cache_home/Library/Caches/cchouse-gate/base/$expected_id"
    fi
    if [ -n "$cache" ] && [ -d "$cache" ] && [ ! -L "$cache" ] &&
       [ "$(stat -f '%Lp:%u' "$cache")" = "700:$(id -u)" ]; then
      local cached
      if cached="$(cd "$cache" && pwd -P)" && [ "$cached" = "$cache" ] && safe_base_path "$cached" &&
         verify_base "$cached" "$expected_id" "$expected_version"; then
        base="$cached"
        pass "使用已校验的 L2 公共盘缓存"
      else
        log "- L2 公共盘缓存不可用，回退到宿主首启准备"
      fi
    fi
    if [ -z "$base" ]; then
      if ! prepare_host_claude "" >"$WORK/claude-version"; then
        fail "App 未通过宿主首启流程准备运行环境与 Claude Code"; return
      fi
      base="$WORK/cache-prep-home/base"
      claude_version="$(cat "$WORK/claude-version")"
      verify_base "$base" "$expected_id" "$expected_version" || { fail "$BASE_VALIDATION_ERROR"; return; }
      pass "App 通过宿主首启流程准备运行环境与 Claude Code"
      if [ -n "$cache" ] && ! { safe_base_path "$cache" &&
         cache_base "$base" "$cache_home" "$expected_id" >"$WORK/base-cache.out" 2>&1; }; then
        log "- 无法保存 L2 公共盘缓存，本轮继续使用已校验的首启产物"
      fi
    fi
  fi
  log "- 运行环境 disk_id：$DISK_ID"
  log "- 公共盘 SHA-256：$BASE_DISK_SHA"
  log "- 运行环境清单：$BASE_VERSION"
  pass "公共盘通过正式清单解析及 raw / EFI 校验"
  run_l2_vm "$base" "${claude_version:-}"
}

run_l2_vm() {
  local base="$1" claude_version="$2"
  # Without a real node the VM still boots (gateway fails closed); egress is then BLOCKED.
  SHARE="$WORK/share-gate"; mkdir -p "$SHARE"
  { seed_base "$base" "$CCHOUSE_HOME" && seed_account "$ACCT" fixed_node &&
    seed_account "$ACCT_OFF" offline && seed_account "$ACCT_NAT" host_direct; } ||
    { fail "无法在临时 CCHOUSE_HOME 建立测试账号"; return; }
  pass "临时 CCHOUSE_HOME 已建立（layout-version=3，账号从公共盘克隆，节点写入 0600 secrets）"
  local share_root="/home/claude/share"
  if [ ! -e "$CCHOUSE_HOME/secrets/$ACCT_OFF.json" ] && [ -z "$(jget proxy <"$CCHOUSE_HOME/accounts/$ACCT_OFF/config.json")" ]; then
    pass "offline 账号无节点、无 secrets 文件"
  else fail "offline 账号带有节点或 secrets 文件"; fi

  if [ -z "$claude_version" ]; then
    if ! prepare_host_claude "$base" >"$WORK/claude-version"; then
      fail "App 未通过宿主首启流程准备 Claude Code"
      return
    fi
    claude_version="$(cat "$WORK/claude-version")"
    pass "App 通过宿主首启流程准备 Claude Code"
  fi

  CCH_BACKGROUND="${CCH_BACKGROUND:-1}" \
    python3 -I -c 'import os, sys; os.setpgid(0, 0); os.execv(sys.argv[1], sys.argv[1:])' \
    "$APP/Contents/MacOS/cchouse" >"$WORK/app.out" 2>&1 &
  APP_PID=$!
  if [ -n "$DMG_SHA" ]; then export CCH_EXPECT_APP_PID="$APP_PID"; fi
  local i
  for ((i = 0; i < 150; i++)); do
    if ! kill -0 "$APP_PID" 2>/dev/null; then fail "候选 App 提前退出"; return; fi
    [ -S "$CCHOUSE_HOME/run/control.sock" ] && break
    sleep 0.2
  done
  if [ ! -S "$CCHOUSE_HOME/run/control.sock" ]; then fail "app 未创建 control.sock"; return; fi
  if [ -n "$DMG_SHA" ] && ! candidate_app_alive; then
    fail "候选 App 提前退出或 control.sock 不属于挂载的候选 App"
    return
  fi
  pass "app 启动并监听 control.sock"
  # cch finds the socket through CCHOUSE_HOME (exported above); `list` never launches anything.
  local hostip=""
  if timeout_run 15 "$BIN/cch" list 2>&1 | awk -v account="$ACCT" '$1 == account {found = 1} END {exit !found}'; then pass "cch list 列出 $ACCT"; else fail "cch list 未列出 $ACCT"; fi
  # The app heals a missing lock of a fixed_node config at load: the one-way lock is now on disk.
  if [ -f "$CCHOUSE_HOME/accounts/$ACCT/.fixed-node-locked" ] && [ ! -e "$CCHOUSE_HOME/accounts/$ACCT_OFF/.fixed-node-locked" ]; then
    pass "fixed_node 单向锁文件已建立（offline 账号无锁）"
  else fail "fixed_node 锁文件状态不符"; fi

  if ! timeout_run 240 "$BIN/cch" start "$ACCT" >"$WORK/start.out" 2>&1; then
    fail "cch start 失败：$(tail -1 "$WORK/start.out" | scrub)"; return
  fi
  pass "cch start：VM 开机、guestd 上线"

  local ok=""
  for ((i = 0; i < 6; i++)); do
    if guest true >/dev/null; then ok=1; break; fi; sleep 3
  done
  if [ -z "$ok" ]; then
    fail "cch $ACCT -- true 不通：$(tail -2 "$WORK/cch.err" | tr '\n' ' ' | scrub)"; return
  fi
  pass "cch exec 往返（PTY 退出码透传）"
  guest sh -c 'exit 7' >/dev/null 2>&1; [ $? -eq 7 ] && pass "退出码 7 透传" || fail "退出码未透传"

  if guest systemctl is-active --quiet cch-guestd; then pass "客机 cch-guestd active"; else fail "客机 cch-guestd 非 active"; fi

  # VirtioFS both ways at ~/share/<name>; OPEN2 default (same_path=false) enters /mnt/share/<name>.
  local mount="$share_root/$(basename "$SHARE")" raw_mount="/mnt/share/$(basename "$SHARE")" token
  token="$(openssl rand -hex 8)"
  if [ "$(guest pwd 2>/dev/null | tr -d '\r\n')" = "$raw_mount" ]; then pass "宿主共享目录 cwd → 客机 $raw_mount"
  else fail "宿主共享目录 cwd 未映射到客机 $raw_mount"; fi
  echo "host-$token" >"$SHARE/from-host.txt"
  if guest cat "$mount/from-host.txt" 2>/dev/null | tr -d '\r' | grep -q "host-$token"; then pass "VirtioFS 宿主 → 客机"
  else fail "VirtioFS 宿主 → 客机不可见"; fi
  guest sh -c "echo guest-$token > '$mount/from-guest.txt'" >/dev/null 2>&1
  if grep -q "guest-$token" "$SHARE/from-guest.txt" 2>/dev/null; then pass "VirtioFS 客机 → 宿主"
  else fail "VirtioFS 客机 → 宿主不可见"; fi
  if [ "$(guest sh -c "ls '$share_root'" 2>/dev/null | tr -d '\r')" = "$(basename "$SHARE")" ]; then
    pass "客机仅见已授权共享（${share_root}）"
  else fail "客机 $share_root 内容与授权不符"; fi

  # Clipboard over the real vsock channel (guestd port 1024), both directions.
  # host → guest: control guest_clipboard_set → guestd clipboard_set → guest X clipboard.
  local c1="clip-h2g-$token" resp got=""
  resp="$(control "{\"cmd\":\"guest_clipboard_set\",\"account\":\"$ACCT\",\"text\":\"$c1\"}")"
  if [ "$(jget ok <<<"$resp")" = True ]; then
    for ((i = 0; i < 5; i++)); do
      got="$(guest_x 'xclip -selection clipboard -o' 2>/dev/null | tr -d '\r')"
      [ "$got" = "$c1" ] && break; sleep 1
    done
    if [ "$got" = "$c1" ]; then pass "剪贴板 宿主 → 客机（vsock clipboard_set → 客机 X 剪贴板）"
    else fail "剪贴板 宿主 → 客机：客机 X 剪贴板未收到（vsock 已应答）"; fi
  else
    fail "剪贴板 宿主 → 客机：guest_clipboard_set 失败（$(jget code <<<"$resp")）"
  fi
  # guest → host: a new guest X selection owner → guestd clipboard_changed event over vsock.
  local c2="clip-g2h-$token" want
  want="$(printf '%s' "$c2" | shasum -a 256 | awk '{print $1}')"
  control "{\"cmd\":\"guest_clipboard_wait\",\"account\":\"$ACCT\",\"timeout_ms\":20000}" >"$WORK/clipwait.json" 2>/dev/null &
  local wpid=$!
  sleep 0.5
  # xclip's owner process dies with the exec session's PTY: keep the session open across guestd's 300 ms polls.
  guest_x "printf %s $c2 | xclip -selection clipboard -i >/dev/null 2>&1; sleep 3" >/dev/null 2>&1
  wait "$wpid"
  resp="$(cat "$WORK/clipwait.json" 2>/dev/null)"
  if [ "$(jget ok <<<"$resp")" = True ] && [ "$(jget sha256 <<<"$resp")" = "$want" ]; then
    pass "剪贴板 客机 → 宿主（vsock clipboard_changed 事件，sha256 一致）"
  else
    fail "剪贴板 客机 → 宿主：未收到一致的 clipboard_changed（$(jget code <<<"$resp")）"
  fi
  log "- ℹ️ 宿主 NSPasteboard 一侧受前台/焦点门控（ClipboardPolicy），无头无法真实触发，列入 L3 人工项。"

  # cch use / cch claude: the default account, persisted in state.json, is what `cch claude` runs in.
  local out
  out="$(timeout_run 15 "$BIN/cch" use "$ACCT" 2>&1)"
  if [ $? -eq 0 ] && [ "$(jget default_account <"$CCHOUSE_HOME/state.json")" = "$ACCT" ]; then
    pass "cch use $ACCT 设为默认账号（写入 state.json）"
  else fail "cch use $ACCT 失败：$(tail -1 <<<"$out" | scrub)"; fi
  local default_response
  default_response="$(control '{"cmd":"get_default"}')"
  if [ "$(jget ok <<<"$default_response")" = True ] && [ "$(jget account <<<"$default_response")" = "$ACCT" ]; then
    pass "控制协议返回默认账号 $ACCT"
  else fail "控制协议未返回默认账号 $ACCT"; fi
  run_l2_claude "$claude_version"

  # Egress through gateway → xray → node: guest exit must equal the node's exit and differ from the host's.
  hostip="$(host_exit_ip)" && SENSITIVE+=("$hostip")
  if [ "$NODES" = none ]; then
    blocked "未提供真实节点：客机出口无法验证（当前为不可达占位节点，网关应 fail-closed）"
    guest_cut_off "$ACCT" tcp "占位节点下客机无法出网（零直连）" "占位节点下客机仍能出网（不应直连）"
  else
    local expect gip=""
    expect="$(kit nodes-expect-ip)"
    if [ -z "$expect" ]; then
      if [ -z "$GATE_EXIT_IP" ]; then
        local r; r="$(session nodes probe-exit)"
        [ "$(jget results.0.ok <<<"$r")" = True ] && GATE_EXIT_IP="$(jget results.0.ip <<<"$r")"
      fi
      expect="$GATE_EXIT_IP"
    fi
    [ -n "$expect" ] && SENSITIVE+=("$expect")
    for ((i = 0; i < 20; i++)); do
      gip="$(guest curl -q --noproxy '*' -4 -fsS -m 10 "$HOST_EXIT_URL" 2>/dev/null | tr -d '\r\n ')"; [ -n "$gip" ] && break; sleep 3
    done
    [ -n "$gip" ] && SENSITIVE+=("$gip")
    if [ -z "$gip" ]; then fail "客机经节点出网失败"
    elif ! kit public-ipv4 "$gip"; then fail "客机出口不是公网 IPv4"
    elif [ -z "$expect" ]; then fail "无法确定节点期望出口（expect_ip 未给且 probe-exit 失败）"
    elif [ "$gip" != "$expect" ]; then fail "客机出口与节点期望出口不一致"
    elif [ -z "$hostip" ]; then blocked "宿主无法直连出口探测端点，环境不可比，不能验证客机与宿主出口不同"
    elif [ "$gip" = "$hostip" ]; then fail "客机出口与宿主出口相同（疑似直连或宿主同走该节点）"
    else pass "客机经 gateway → xray → 节点出网（= 节点出口，≠ 宿主出口）"; fi
  fi

  if timeout_run 60 "$BIN/cch" stop "$ACCT" >/dev/null 2>&1; then pass "cch stop 关机"; else fail "cch stop 失败"; fi

  run_l2_offline
  run_l2_host_direct "$hostip"

  # Everything this run wrote (app data root minus the product secrets store, app/cch output) is scanned
  # for node credentials (config.json legitimately stores last_probe.ip, so exit IPs are only scrubbed
  # from the shareable $REPORT on line 592 via --fd3).
  if kit leak-scan "$WORK" --exclude secrets --exclude disk.raw --exclude efi.nvram --exclude debian13-arm64.raw \
       --exclude debian13-arm64.efi >/dev/null; then
    pass "临时数据目录与运行输出零明文凭据"
  else fail "临时数据目录（除 secrets/）或运行输出出现明文凭据"; fi
}

# offline: the VM runs with the gateway NIC never armed — no egress, no DNS, shown as 「离线」.
run_l2_offline() {
  log ""; log "### offline 账号（${ACCT_OFF}）"
  if ! timeout_run 240 "$BIN/cch" start "$ACCT_OFF" >"$WORK/start-off.out" 2>&1; then
    fail "cch start $ACCT_OFF 失败：$(tail -1 "$WORK/start-off.out" | scrub)"; return
  fi
  pass "offline 账号开机、guestd 上线"
  if [ "$(list_state "$ACCT_OFF")" = offline ]; then pass "$ACCT_OFF 状态为 offline"
  else fail "$ACCT_OFF 状态不为 offline"; fi
  local ok="" i
  for ((i = 0; i < 6; i++)); do guest_on "$ACCT_OFF" true >/dev/null && { ok=1; break; }; sleep 3; done
  if [ -z "$ok" ]; then fail "cch $ACCT_OFF -- true 不通"
  else
    guest_cut_off "$ACCT_OFF" tcp "offline 账号无法出网" "offline 账号仍能出网"
    guest_cut_off "$ACCT_OFF" dns "offline 账号无 DNS" "offline 账号仍能解析 DNS"
  fi
  if timeout_run 60 "$BIN/cch" stop "$ACCT_OFF" >/dev/null 2>&1; then pass "cch stop $ACCT_OFF"; else fail "cch stop $ACCT_OFF 失败"; fi
}

# host_direct: VZNAT through the Mac (DHCP lease, not the gateway's 10.98.0.2); not isolated by design.
run_l2_host_direct() { # run_l2_host_direct HOST_EXIT_IP_OR_EMPTY
  local hostip="$1"
  log ""; log "### host_direct 账号（${ACCT_NAT}）"
  if ! timeout_run 240 "$BIN/cch" start "$ACCT_NAT" >"$WORK/start-nat.out" 2>&1; then
    fail "cch start $ACCT_NAT 失败：$(tail -1 "$WORK/start-nat.out" | scrub)"; return
  fi
  pass "host_direct 账号开机、guestd 上线"
  if [ "$(list_state "$ACCT_NAT")" = online ]; then pass "$ACCT_NAT 状态为 online"
  else fail "$ACCT_NAT 状态不为 online"; fi
  local addr="" i
  for ((i = 0; i < 10; i++)); do
    addr="$(guest_on "$ACCT_NAT" sh -c "ip -4 -o addr show scope global | awk '{print \$4}' | cut -d/ -f1 | head -1" 2>/dev/null | tr -d '\r\n ')"
    [ -n "$addr" ] && break; sleep 3
  done
  if [ -z "$addr" ]; then fail "host_direct 客机未取得 IPv4 地址（DHCP）"
  elif [ "$addr" = 10.98.0.2 ]; then fail "host_direct 客机仍是网关静态地址 10.98.0.2（netmode 未切到 DHCP）"
  else pass "host_direct 客机经 DHCP 取得地址（非 10.98.0.2）"; fi
  local gip="" attempts=10
  [ -n "$hostip" ] || attempts=1
  for ((i = 0; i < attempts; i++)); do
    gip="$(guest_on "$ACCT_NAT" curl -q --noproxy '*' -4 -fsS -m 10 "$HOST_EXIT_URL" 2>/dev/null | tr -d '\r\n ')"
    if kit public-ipv4 "$gip"; then break; fi
    gip=""
    [ "$((i + 1))" -eq "$attempts" ] || sleep 3
  done
  [ -n "$gip" ] && SENSITIVE+=("$gip")
  if [ -z "$hostip" ]; then
    [ -z "$gip" ] || pass "host_direct 客机经本机网络出网"
    blocked "host_direct 宿主无法直连同一出口探测端点，环境不可比"
  elif [ -z "$gip" ]; then fail "host_direct 客机无法经本机网络出网"
  elif [ "$gip" != "$hostip" ]; then fail "host_direct 客机出口与宿主出口不一致"
  else pass "host_direct 客机经本机网络出网（= 宿主出口）"; fi
  if timeout_run 60 "$BIN/cch" stop "$ACCT_NAT" >/dev/null 2>&1; then pass "cch stop $ACCT_NAT"; else fail "cch stop $ACCT_NAT 失败"; fi
}

candidate_app_alive() {
  local response
  kill -0 "$APP_PID" 2>/dev/null && kit check-app "$APP_PID" "$APP/Contents/MacOS/cchouse" || return 1
  response="$(control '{"cmd":"list"}')" || return 1
  [ "$(jget ok <<<"$response")" = True ]
}

# ---------------------------------------------------------------- run
for lv in $LEVELS; do
  case "$lv" in
    L0) run_l0 ;;
    L1) run_l1 ;;
    L2) run_l2 ;;
    *) echo "m1-gate: unknown level $lv (L0 L1 L2)" >&2; exit 2 ;;
  esac
done

if [ -n "$DMG_SHA" ] && [ -n "$APP_PID" ] && ! candidate_app_alive; then
  fail "候选 App 提前退出或 control.sock 已更换"
fi
if [ -n "$DMG_SHA" ] && [ "$(shasum -a 256 <"$CCH_GATE_DMG" | awk '{print $1}')" != "$DMG_SHA" ]; then
  fail "候选 DMG 在 L2 期间发生变化"
fi
section "结论"
log "- 通过 $PASSES · 失败 $FAILS · 阻塞 $BLOCKED"

if [ "$FAILS" -gt 0 ]; then VERDICT="FAIL"; RC=1
elif [ "$BLOCKED" -gt 0 ]; then VERDICT="BLOCKED"; RC=4
else VERDICT="PASS"; RC=0; fi
if ! printf '%s\n' "- 报告明文凭据扫描：0 命中" "- 结果：**$VERDICT**" >>"$REPORT"; then
  echo "m1-gate: cannot write report" >&2
  exit 3
fi

# Check the final report, including its footer, before writing the digest receipt.
kit leak-scan "$REPORT" --fd3 3< <(sensitive_fd3) >/dev/null; SCAN=$?
if [ "$SCAN" = 1 ]; then
  rm -f "$REPORT"
  echo "m1-gate: report contained a node secret and was deleted" >&2
  exit 3
elif [ "$SCAN" != 0 ]; then
  rm -f -- "$REPORT"
  echo "m1-gate: report scan failed (missing / unreadable report); result not trusted" >&2
  exit 3
fi

if [ -n "${CCH_GATE_DMG:-}" ]; then
  # A failed detach or cleanup must not produce a PASS receipt.
  trap '' HUP INT TERM
  trap - EXIT
  cleanup_work || exit 1
  kit write-result "$REPORT" "$DMG_SHA" "$APP_COMMIT" "$LEVELS" "$VERDICT" "$PASSES" "$FAILS" "$BLOCKED" \
    "$DISK_ID" "$BASE_VERSION" "$BASE_DISK_SHA" "$GUESTD_COMMIT" || exit 3
fi
echo "m1-gate: $VERDICT — report: $REPORT" >&2
exit "$RC"
