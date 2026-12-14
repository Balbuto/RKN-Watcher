#!/usr/bin/env bash
# Focused regressions for RKN list updates, GeoIP rules, IPv6, and snapshots.
set -Eeuo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export repo
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/lists" "$tmp/state" "$tmp/snapshots" "$tmp/locks"

cat > "$tmp/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=""
follow=0
conditional=0
while (($#)); do
    case "$1" in
        -o) shift; out=${1:-} ;;
        -z) shift; conditional=1 ;;
        -*) [[ "$1" == *L* ]] && follow=1 ;;
    esac
    shift
done
if [[ "${FAKE_CURL_FAIL:-0}" == 1 ]]; then
    printf '503'
    exit 22
fi
if [[ "${FAKE_CURL_HTTP:-}" == 304 ]]; then
    if [[ "${FAKE_CURL_REQUIRE_CONDITIONAL:-0}" == 1 ]] && (( ! conditional )); then
        exit 97
    fi
    printf '304'
    exit 0
fi
if (( ! follow )); then
    printf '302'
    exit 0
fi
[[ -n "$out" ]] || exit 98
if [[ "${FAKE_CURL_EMPTY:-0}" == 1 ]]; then
    printf '200'
    exit 0
fi
[[ -f "${FAKE_CURL_BODY:-}" ]] || exit 98
cp -- "$FAKE_CURL_BODY" "$out"
printf '200'
SH

cat > "$tmp/bin/ipset" <<'PY'
#!/usr/bin/env python3
import json, os, shlex, sys
path = os.environ["FAKE_IPSET_STATE"]
try:
    with open(path, encoding="utf-8") as fh:
        sets = json.load(fh)
except (OSError, ValueError):
    sets = {}
args = sys.argv[1:]
if args and args[0] == "restore":
    if os.environ.get("FAKE_IPSET_RESTORE_FAIL") == "1":
        sys.stdin.read()
        raise SystemExit(42)
    for raw in sys.stdin:
        parts = shlex.split(raw)
        if not parts:
            continue
        if parts[0] == "create":
            sets.setdefault(parts[1], [])
        elif parts[0] == "flush":
            sets[parts[1]] = []
        elif parts[0] == "add":
            sets.setdefault(parts[1], []).append(parts[2])
elif args and args[0] == "create":
    sets.setdefault(args[1], [])
elif args and args[0] == "swap":
    left, right = args[1], args[2]
    sets[left], sets[right] = sets.get(right, []), sets.get(left, [])
elif args and args[0] == "destroy":
    sets.pop(args[-1], None)
elif args and args[0] == "save":
    if os.environ.get("FAKE_IPSET_SAVE_FAIL") == "1":
        raise SystemExit(42)
    print("create RKN_TEST hash:net")
with open(path, "w", encoding="utf-8") as fh:
    json.dump(sets, fh)
PY

cat > "$tmp/bin/rules-save4" <<'SH'
#!/usr/bin/env bash
[[ "${FAKE_RULES_SAVE4_FAIL:-0}" == 1 ]] && exit 42
printf '*filter\n:INPUT ACCEPT [0:0]\nCOMMIT\n'
SH
cat > "$tmp/bin/rules-save6" <<'SH'
#!/usr/bin/env bash
[[ "${FAKE_RULES_SAVE6_FAIL:-0}" == 1 ]] && exit 42
printf '*filter\n:INPUT ACCEPT [0:0]\nCOMMIT\n'
SH
chmod +x "$tmp/bin/curl" "$tmp/bin/ipset" "$tmp/bin/rules-save4" "$tmp/bin/rules-save6"

cat > "$tmp/tspu.list" <<'EOF'
198.51.100.0/24
198.51.101.0/24
EOF
cat > "$tmp/gov.list" <<'EOF'
add blacklist-v4 198.51.100.0/24
add blacklist-v4 198.51.101.0/24
EOF
python3 - "$tmp/ipsets.json" <<'PY'
import json, sys
json.dump({
    "TSPUIPS": [f"192.0.2.{n}/32" for n in range(1, 11)],
    "GOVIPS": [f"203.0.113.{n}/32" for n in range(1, 11)],
}, open(sys.argv[1], "w", encoding="utf-8"))
PY
printf '10\n' > "$tmp/state/tspu_count.txt"
printf '10\n' > "$tmp/state/gov_count.txt"

export PATH="$tmp/bin:$PATH" T="$tmp" FAKE_IPSET_STATE="$tmp/ipsets.json"
RKN_LIB="$repo/lib/lists.sh" bash -c '
    LIST_CACHE_DIR="$T/lists"; STATE_DIR="$T/state"; UPDATE_LOG="$T/update.log"
    TSPU_URL="https://lists.invalid/tspu.txt"; GOV_URL="https://lists.invalid/gov.txt"
    MIN_SHRINK_PERCENT=50; MAX_GROW_FACTOR=5
    ensure_dirs() { mkdir -p "$LIST_CACHE_DIR" "$STATE_DIR"; }
    log_update() { :; }
    error() { printf "ERROR: %s\n" "$*" >&2; }
    parse_number() { printf "%s\n" "${1//[^0-9]/}"; }
    ensure_ipset_exists() { ipset create "$1" "${2:-hash:net}" family "${4:-inet}" maxelem "${3:-2000000}" -exist; }
    has_ip6tables() { return 1; }
    source "$RKN_LIB"

    export FAKE_CURL_BODY="$T/tspu.list" FAKE_CURL_FAIL=0 RKN_ALLOW_LIST_SHRINK=0
    if update_tspublock_list >"$T/tspu-shrink.out" 2>"$T/tspu-shrink.err"; then
        echo "FAIL: TSPU sanity gate accepted shrink" >&2; exit 1
    fi
    grep -q "список изменился подозрительно" "$T/tspu-shrink.err" || {
        echo "FAIL: redirect was not followed to the list response" >&2; cat "$T/tspu-shrink.err" >&2; exit 1;
    }
    [[ ! -e "$LIST_CACHE_DIR/tspu.raw" ]] || { echo "FAIL: rejected TSPU list replaced the last-good cache" >&2; exit 1; }
    python3 - <<"PY"
import json, os
sets=json.load(open(os.environ["FAKE_IPSET_STATE"], encoding="utf-8"))
assert len(sets["TSPUIPS"]) == 10, sets["TSPUIPS"]
PY

    export FAKE_CURL_BODY="$T/gov.list"
    if update_govips_list >"$T/gov-shrink.out" 2>"$T/gov-shrink.err"; then
        echo "FAIL: GOVIPS sanity gate accepted shrink" >&2; exit 1
    fi
    grep -q "список изменился подозрительно" "$T/gov-shrink.err" || {
        echo "FAIL: GOVIPS did not reach the sanity gate" >&2; cat "$T/gov-shrink.err" >&2; exit 1;
    }
    python3 - <<"PY"
import json, os
sets=json.load(open(os.environ["FAKE_IPSET_STATE"], encoding="utf-8"))
assert len(sets["GOVIPS"]) == 10, sets["GOVIPS"]
PY

    # A growth beyond MAX_GROW_FACTOR is rejected without changing the active set or cache.
    python3 - "$T/tspu-large.list" <<"PY"
import sys
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    for n in range(51):
        fh.write(f"198.18.{n // 256}.{n % 256}/32\n")
PY
    export FAKE_CURL_BODY="$T/tspu-large.list"
    if update_tspublock_list >/dev/null 2>"$T/tspu-large.err"; then
        echo "FAIL: TSPU sanity gate accepted oversized list" >&2; exit 1
    fi
    [[ ! -e "$LIST_CACHE_DIR/tspu.raw" ]] || { echo "FAIL: oversized TSPU list replaced cache" >&2; exit 1; }
    python3 - <<"PY"
import json, os
sets=json.load(open(os.environ["FAKE_IPSET_STATE"], encoding="utf-8"))
assert len(sets["TSPUIPS"]) == 10, sets["TSPUIPS"]
PY

    export FAKE_CURL_BODY="$T/tspu.list" RKN_ALLOW_LIST_SHRINK=1
    update_tspublock_list >/dev/null
    [[ -s "$LIST_CACHE_DIR/tspu.raw" ]] || { echo "FAIL: successful TSPU fetch did not publish cache" >&2; exit 1; }
    [[ "$(cat "$STATE_DIR/tspu_count.txt")" == 2 ]] || { echo "FAIL: accepted TSPU count not recorded" >&2; exit 1; }
    before=$(sha256sum "$LIST_CACHE_DIR/tspu.raw")

    # 304 must consume the existing accepted cache, not an empty temporary file.
    export FAKE_CURL_HTTP=304 FAKE_CURL_REQUIRE_CONDITIONAL=1
    update_tspublock_list >/dev/null
    after=$(sha256sum "$LIST_CACHE_DIR/tspu.raw")
    [[ "$before" == "$after" ]] || { echo "FAIL: 304 changed the last-good cache" >&2; exit 1; }
    unset FAKE_CURL_HTTP FAKE_CURL_REQUIRE_CONDITIONAL

    # A 304 without a usable cache and an empty 200 response are both failures.
    export FAKE_CURL_HTTP=304
    missing_cache="$T/lists/no-cache.raw"
    missing_stage=$(mktemp "$T/lists/no-cache.new.XXXXXX")
    if fetch_url "$TSPU_URL" "$missing_cache" "$missing_stage"; then
        echo "FAIL: 304 without a cache was accepted" >&2; exit 1
    fi
    [[ ! -e "$missing_cache" ]] || { echo "FAIL: empty 304 created a cache" >&2; exit 1; }
    unset FAKE_CURL_HTTP

    export FAKE_CURL_HTTP=200 FAKE_CURL_EMPTY=1
    if update_tspublock_list >/dev/null 2>&1; then echo "FAIL: empty 200 response was accepted" >&2; exit 1; fi
    unset FAKE_CURL_HTTP FAKE_CURL_EMPTY
    after=$(sha256sum "$LIST_CACHE_DIR/tspu.raw")
    [[ "$before" == "$after" ]] || { echo "FAIL: empty response replaced last-good cache" >&2; exit 1; }

    export FAKE_CURL_FAIL=1
    if update_tspublock_list >/dev/null; then echo "FAIL: failed fetch was accepted" >&2; exit 1; fi
    unset FAKE_CURL_FAIL
    after=$(sha256sum "$LIST_CACHE_DIR/tspu.raw")
    [[ "$before" == "$after" ]] || { echo "FAIL: failed fetch truncated last-good cache" >&2; exit 1; }

    # An accepted new body is not published if the ipset staging/swap step fails.
    cat > "$T/tspu-next.list" <<"EOF"
198.51.100.0/24
198.51.101.0/24
198.51.102.0/24
EOF
    export FAKE_CURL_BODY="$T/tspu-next.list" FAKE_IPSET_RESTORE_FAIL=1
    if update_tspublock_list >/dev/null 2>&1; then echo "FAIL: ipset restore failure was accepted" >&2; exit 1; fi
    unset FAKE_IPSET_RESTORE_FAIL
    after=$(sha256sum "$LIST_CACHE_DIR/tspu.raw")
    [[ "$before" == "$after" ]] || { echo "FAIL: failed ipset replace promoted a new cache" >&2; exit 1; }
    [[ "$(cat "$STATE_DIR/tspu_count.txt")" == 2 ]] || { echo "FAIL: failed ipset replace changed the count" >&2; exit 1; }
    python3 - <<"PY"
import json, os
sets=json.load(open(os.environ["FAKE_IPSET_STATE"], encoding="utf-8"))
assert len(sets["TSPUIPS"]) == 2, sets["TSPUIPS"]
PY
' bash

echo 'PASS: redirects, 304/empty/error responses, sanity shrink/growth, and ipset failure preserve last-good state'

PYTHONDONTWRITEBYTECODE=1 python3 - "$repo/geoip_apply.py" <<'PY'
import importlib.util
import tempfile
from pathlib import Path
from unittest import mock
import urllib.request

path = Path(__import__('sys').argv[1])
spec = importlib.util.spec_from_file_location("rkn_geoip_regression", path)
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)

hook, stages, jumps = g.build_hook_rules(False, [], [], [], [], [], [443], "strict")
assert hook == [["-i", "lo", "-j", "RETURN"],
                ["-m", "conntrack", "--ctstate", "ESTABLISHED,RELATED", "-j", "RETURN"]], hook
preview4 = g.render_ruleset(hook, stages, jumps, g.MANAGED_CHAINS)
hook_lines4 = [line for line in preview4.splitlines() if line.startswith("-A " + g.HOOK_CHAIN + " ")]
assert hook_lines4[:2] == [
    "-A " + g.HOOK_CHAIN + " -i lo -j RETURN",
    "-A " + g.HOOK_CHAIN + " -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN",
], hook_lines4
strict_guard = ["-m", "comment", "--comment", "rkn-watcher-strict", "-j", "RKN_PROTECT"]
assert jumps[-1] == strict_guard, jumps
protect = dict(stages)[g.PROTECT_CHAIN]
assert protect[-1] == ["-j", "DROP"]
allowed_protocols = {rule[rule.index("-p") + 1] for rule in protect
                     if "-p" in rule and rule[-1] == "RETURN"}
assert allowed_protocols == {"tcp", "udp"}, protect

_, deny_stages, _ = g.build_hook_rules(False, [], [53], [], [], [], [443], "geoip_only")
deny_rules = dict(deny_stages)[g.DENY_CHAIN]
assert {rule[rule.index("-p") + 1] for rule in deny_rules if "-p" in rule} == {"tcp", "udp"}

hook, stages, jumps = g.build_hook_rules(True, [], [], [], [22], ["RU"], [443], "geoip_only")
geoip = dict(stages)[g.ACTION_CHAIN]
allow_protocols = {rule[rule.index("-p") + 1] for rule in geoip
                   if "-p" in rule and rule[-1] == "RETURN"}
assert allow_protocols == {"tcp", "udp"}, geoip
geoip_jump_protocols = {jump[jump.index("-p") + 1] for jump in jumps
                        if "-p" in jump and jump[-1] == g.ACTION_CHAIN}
assert geoip_jump_protocols == {"tcp", "udp"}, jumps

hook6, stages6, jumps6 = g.build_hook_rules(
    True, ["2001:db8::1"], [], ["2001:db8::2"], [], ["RU"], [443], "strict",
    deny_set=g.DENY_IP_SET6, allow_set=g.ALLOW_IP_SET6, country_set=g.COUNTRY_SET6)
body = g.render_ruleset(hook6, stages6, jumps6, g.MANAGED_CHAINS6)
hook_lines6 = [line for line in body.splitlines() if line.startswith("-A " + g.HOOK_CHAIN6 + " ")]
assert hook_lines6[:2] == [
    "-A " + g.HOOK_CHAIN6 + " -i lo -j RETURN",
    "-A " + g.HOOK_CHAIN6 + " -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN",
], hook_lines6
declared = {line.split()[0][1:] for line in body.splitlines() if line.startswith(":")}
assert {name for name, _ in stages6} <= declared, (declared, stages6)
assert {g.HOOK_CHAIN6, g.DENY_CHAIN, g.ACTION_CHAIN, g.PROTECT_CHAIN} <= declared
assert jumps6[-1] == ["-m", "comment", "--comment", "rkn-watcher-strict", "-j", g.PROTECT_CHAIN], jumps6

class Response:
    def __init__(self, body): self.body = body
    def __enter__(self): return self
    def __exit__(self, *args): return False
    def read(self): return self.body

with tempfile.TemporaryDirectory() as cache:
    g.CACHE_DIR = cache
    calls = []
    def fake_urlopen(url, timeout=30):
        calls.append(str(url))
        return Response(b"192.0.2.0/24\n2001:db8::/32\n")
    with mock.patch.object(urllib.request, "urlopen", side_effect=fake_urlopen):
        assert g.fetch_country_entries("US", version=4) == ["192.0.2.0/24"]
        assert g.fetch_country_entries("US", version=6) == ["2001:db8::/32"]
    assert "/ipblocks/data/aggregated/us-aggregated.zone" in calls[0], calls
    assert "/ipv6/ipaddresses/aggregated/us-aggregated.zone" in calls[1], calls

selected_tools = {
    "iptables-legacy", "iptables-legacy-restore",
    "ip6tables-legacy", "ip6tables-legacy-restore",
}
with mock.patch.object(g, "backend_args", return_value=["legacy"]), \
     mock.patch.object(g.shutil, "which",
                       side_effect=lambda name: f"/mock/{name}" if name in selected_tools else None), \
     mock.patch.object(g.subprocess, "run") as command:
    for family in ("iptables", "ip6tables"):
        g.run([family, "-C", "INPUT"], check=False)
        assert command.call_args.args[0] == [f"{family}-legacy", "-w", "5", "-C", "INPUT"]
        g.run([f"{family}-restore"], check=False)
        assert command.call_args.args[0] == [f"{family}-legacy-restore", "-w", "5"]

print("PASS: strict and GeoIP rules cover TCP/UDP; IPv6 stages/data and backend selection are generated")
PY

# Snapshot regressions: failed saves never publish a directory or advance LAST.
T="$tmp" bash -c '
    SNAPSHOT_DIR="$T/snapshots"; LOCK_DIR="$T/locks"
    SNAPSHOT_LOCK_FILE="$LOCK_DIR/snapshot.lock"
    DEFAULT_KEEP_SNAPSHOTS=10; SNAPSHOT_MAX_AGE_DAYS=30
    ensure_dirs() { mkdir -p "$SNAPSHOT_DIR" "$LOCK_DIR"; }
    with_lock() { local lock=$1; shift; "$@"; }
    has_ip6tables() { return 0; }
    _netfilter_tool() {
        case "$1" in
            iptables) printf "%s/bin/rules-save4" "$T" ;;
            ip6tables) printf "%s/bin/rules-save6" "$T" ;;
            *) return 1 ;;
        esac
    }
    get_setting() { printf "%s" "$2"; }
    log_action() { :; }
    error() { printf "ERROR: %s\n" "$*" >&2; }
    warn() { printf "WARN: %s\n" "$*" >&2; }
    success() { :; }
    info() { :; }
    source "$repo/lib/snapshots.sh"
    stamp=$(snapshot_state)
    [[ -s "$SNAPSHOT_DIR/$stamp/rules.v4" && -s "$SNAPSHOT_DIR/$stamp/rules.v6" && -f "$SNAPSHOT_DIR/$stamp/sets" ]]
    [[ "$(cat "$SNAPSHOT_DIR/LAST")" == "$stamp" ]]

    for fail_var in FAKE_RULES_SAVE4_FAIL FAKE_RULES_SAVE6_FAIL FAKE_IPSET_SAVE_FAIL; do
        export "$fail_var=1"
        if snapshot_state >/dev/null 2>&1; then echo "FAIL: failed $fail_var was accepted" >&2; exit 1; fi
        unset "$fail_var"
        [[ "$(cat "$SNAPSHOT_DIR/LAST")" == "$stamp" ]] || {
            echo "FAIL: $fail_var advanced LAST" >&2; exit 1;
        }
        [[ $(find "$SNAPSHOT_DIR" -mindepth 1 -maxdepth 1 -type d ! -name ".*" | wc -l) == 1 ]] || {
            echo "FAIL: $fail_var published a partial snapshot" >&2; exit 1;
        }
    done
' 

echo 'PASS: IPv4/IPv6 rules and ipsets are all required before a snapshot is published'

# apply/update must not proceed when a complete pre-change snapshot is unavailable.
T="$tmp" bash -c '
    set -Eeuo pipefail
    UPDATE_LOCK_FILE="$T/update.lock"
    with_lock() { local lock=$1; shift; "$@"; }
    snapshot_state() { return 1; }
    error() { :; }
    log_update() { :; }
    notify_failure() { :; }
    restore_ipset_state() { touch "$T/rules-mutated"; }
    source "$repo/lib/lists.sh"
    if apply_all; then echo "FAIL: apply continued after snapshot failure" >&2; exit 1; fi
    if update_all; then echo "FAIL: update continued after snapshot failure" >&2; exit 1; fi
    [[ ! -e "$T/rules-mutated" ]] || { echo "FAIL: firewall work started without a snapshot" >&2; exit 1; }
'
cat > "$tmp/bin/geoip-preview" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/geoip-preview.calls"
SH
chmod +x "$tmp/bin/geoip-preview"
T="$tmp" bash -c '
    set -Eeuo pipefail
    UPDATE_LOCK_FILE="$T/update.lock"
    GEOIP_APPLY_SCRIPT="$T/bin/geoip-preview"
    with_lock() { local lock=$1; shift; "$@"; }
    snapshot_state() { touch "$T/side-effect-snapshot"; }
    restore_ipset_state() { touch "$T/side-effect-ipset"; }
    setup_tspublock_rules() { touch "$T/side-effect-tspu"; }
    setup_govips_rules() { touch "$T/side-effect-gov"; }
    save_ipset_state() { touch "$T/side-effect-save"; }
    source "$repo/lib/lists.sh"
    apply_all --dry-run --force > "$T/dry-run.out"
    [[ "$(cat "$T/geoip-preview.calls")" == "apply --dry-run --force" ]]
    grep -Fq "# Dry-run: firewall, ipset, and snapshots are not modified." "$T/dry-run.out"
    for marker in "$T"/side-effect-*; do
        [[ ! -e "$marker" ]] || { echo "FAIL: dry-run produced ${marker##*/}" >&2; exit 1; }
    done
'
T="$tmp" RKN_ASSUME_YES=1 bash -c '
    set -Eeuo pipefail
    source "$repo/lib/services.sh"
    SETTINGS_FILE="$T/settings.conf"; touch "$SETTINGS_FILE"
    WHITELIST_FILE="$T/whitelist.json"; BLACKLIST_FILE="$T/blacklist.json"
    check_root() { :; }; require_commands() { :; }; install_dependencies() { :; }
    ensure_dirs() { :; }; backup_config() { :; }; copy_self_to_install_dir() { :; }
    write_default_settings_if_missing() { :; }; write_default_json_if_missing() { :; }
    copy_helper_scripts() { :; }; normalize_existing_json_files() { :; }
    create_launcher() { :; }; write_systemd_units() { :; }; write_logrotate_config() { :; }
    enable_or_disable_timer() { :; }; ensure_ipset_exists() { :; }
    warn() { :; }; info() { :; }; success() { :; }
    error() { printf "%s\\n" "$*" >> "$T/service-errors.log"; }
    update_all() { return 1; }; apply_all() { return 1; }
    if install_or_upgrade; then
        echo "FAIL: install reported success after safe reapply failed" >&2; exit 1
    fi
    grep -Fq "Не удалось безопасно применить текущие правила" "$T/service-errors.log"
'
echo 'PASS: apply/update fail closed on snapshot errors; dry-run and service recovery are fail-safe'

# Both normal and emergency uninstall must remove the IPv6 hook, stage chains, and GeoIP sets.
T="$tmp" bash -c '
    RKN_ROOT="$repo"
    source "$RKN_ROOT/lib/config.sh"
    source "$RKN_ROOT/lib/common.sh"
    source "$RKN_ROOT/lib/firewall.sh"
    source "$RKN_ROOT/lib/services.sh"
    TRACE="$T/cleanup.trace"
    has_ip6tables() { return 0; }
    remove_rule_all() { printf "rule %s\\n" "$*" >> "$TRACE"; }
    ipt() { printf "ipt %s\\n" "$*" >> "$TRACE"; }
    ipt6() { printf "ipt6 %s\\n" "$*" >> "$TRACE"; }
    ipset() { printf "ipset %s\\n" "$*" >> "$TRACE"; }
    remove_managed_firewall
    grep -Fxq "rule 6 INPUT -m comment --comment rkn-watcher-geoip-hook -j RKN_GEOIP_HOOK6" "$TRACE"
    grep -Fxq "ipt6 -F RKN_GEOIP_HOOK6" "$TRACE"
    grep -Fxq "ipt6 -F GEOIP_DROP" "$TRACE"
    grep -Fxq "ipset destroy GEOIP_COUNTRIES_ALLOW6" "$TRACE"
' 
mkdir -p "$tmp/fallback-bin"
for cmd in iptables ip6tables ipset systemctl; do
    cat > "$tmp/fallback-bin/$cmd" <<'SH'
#!/usr/bin/env bash
printf '%s %s\\n' "${0##*/}" "$*" >> "$TRACE"
[[ " $* " == *" -C "* ]] && exit 1
exit 0
SH
    chmod +x "$tmp/fallback-bin/$cmd"
done
T="$tmp" PATH="$tmp/fallback-bin:$PATH" bash -c '
    set -Eeuo pipefail
    RKN_ROOT="$repo"
    TRACE="$T/fallback.trace"; export TRACE
    PATH="$T/fallback-bin:$PATH"; export PATH
    IPT_WAIT=5; BIN_PATH=/not-installed/rkn-watcher
    MANAGED_CHAINS=(TSPUBLOCK GOVBLOCK GEOIP_DROP RKN_GEOIP_HOOK RKN_DENY RKN_PROTECT)
    MANAGED_CHAINS_V6=(TSPUBLOCK6 GOVBLOCK6 RKN_GEOIP_HOOK6 GEOIP_DROP RKN_DENY RKN_PROTECT)
    MANAGED_IPSETS=(TSPUIPS GOVIPS GEOIP_ALLOW_IPS GEOIP_DENY_IPS GEOIP_COUNTRIES_ALLOW)
    MANAGED_IPSETS_V6=(TSPUIPS6 GOVIPS6 GEOIP_ALLOW_IPS6 GEOIP_DENY_IPS6 GEOIP_COUNTRIES_ALLOW6)
    info() { :; }; success() { :; }
    rm() { printf "rm %s\\n" "$*" >> "$TRACE"; }
    source <(sed -n "/^remove_rule_all() {/,/^read_manifest_packages() {/p" "$RKN_ROOT/installer.sh" | head -n -1)
    manual_cleanup
    grep -Fq "ip6tables -w 5 -F RKN_GEOIP_HOOK6" "$TRACE"
    grep -Fq "ip6tables -w 5 -F GEOIP_DROP" "$TRACE"
    grep -Fq "ip6tables -w 5 -F RKN_DENY" "$TRACE"
    grep -Fq "ip6tables -w 5 -F RKN_PROTECT" "$TRACE"
    grep -Fq "ipset destroy GEOIP_COUNTRIES_ALLOW6" "$TRACE"
'
grep -Fq 'MANAGED_CHAINS_V6=(TSPUBLOCK6 GOVBLOCK6 RKN_GEOIP_HOOK6 GEOIP_DROP RKN_DENY RKN_PROTECT)' \
    "$repo/installer.sh"
grep -Fq 'MANAGED_IPSETS_V6=(TSPUIPS6 GOVIPS6 GEOIP_ALLOW_IPS6 GEOIP_DENY_IPS6 GEOIP_COUNTRIES_ALLOW6)' \
    "$repo/installer.sh"
echo 'PASS: normal and emergency uninstall clean IPv6 hooks, stage chains, and GeoIP sets'
