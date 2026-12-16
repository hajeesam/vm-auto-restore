#!/bin/bash
# test-vm-restore.sh — tests for vm-restore.sh (Fix Once tool #3).
#
# Part A (LIVE, read-only): runs --check and --dry-run on the real VM with
#   the infrastructure variables UNSET, and asserts the report format, that
#   every verdict is valid, that the exit code matches whether anything
#   FAILED, that the CA + tunnel checks SKIP with a clear message naming
#   the variable (never silently fall back to somebody else's server),
#   and that nothing was changed (no state file, no log file, no .deb
#   touched). It never asserts a frozen live fact — the VM can be replaced
#   mid-test. NEVER runs --apply on the live VM.
# Part B (MOCKED): runs --apply/--check/--dry-run against fixtures with
#   stubbed binaries in PATH (dpkg-query, sudo, dpkg, certutil, openssl,
#   curl, ssh, pgrep) and asserts the exact repair behaviour per scenario,
#   including the no-config skips. No real installs, no live restarts.
#
# Usage: bash test-vm-restore.sh
# Exit 0 when all PASS, 1 when any FAIL.
set -u
SCRIPT="$HOME/workspace/labs/vm-auto-restore/vm-restore.sh"
PASS=0; FAIL=0
check() { # check <name> <ok: 0/1> [extra]
  if [ "$2" = "0" ]; then PASS=$((PASS+1)); echo "PASS $1";
  else FAIL=$((FAIL+1)); echo "FAIL $1 ${3:-}"; fi
}

# ============================================================ Part A: live =
echo "=== Part A: live --check / --dry-run (read-only) ==="
# Live truth is NOT frozen: the platform can replace the VM mid-test (it
# did on 11 Dec ~11:41 — gui-tools went from OK to FAILED between runs),
# and --apply can restore everything to OK (it did on 11 Dec ~11:40).
# So Part A NEVER asserts a frozen live fact. It asserts: the report
# format, that every verdict is a valid one, that the exit code matches
# whether anything FAILED, and that --check/--dry-run change nothing.
# It runs with the four infrastructure variables UNSET (env -u) so the
# no-config behaviour is tested deterministically on any machine: the
# CA check and the tunnel check must SKIP with a clear message naming
# the variable, never silently fall back to somebody else's server.
TOOL_DIR="$(dirname "$SCRIPT")"
STATE_FILE="$HOME/.vm-restore-state"
LOG_FILE="$HOME/workspace/labs/vm-auto-restore/restore.log"
DEBS_BEFORE="$(ls "$HOME/workspace/debs" 2>/dev/null | sort | md5sum | cut -d' ' -f1)"
STATE_BEFORE="absent"; [ -f "$STATE_FILE" ] && STATE_BEFORE="present"
LOG_BEFORE="absent"; [ -f "$LOG_FILE" ] && LOG_BEFORE="present"

env -u VMRESTORE_VPS_HOST -u VMRESTORE_CA_PEM -u VMRESTORE_CA_NICKNAME -u VMRESTORE_POLICY_JSON \
  bash "$SCRIPT" --check > /tmp/vm-restore-check.out 2>&1
CHECK_RC=$?
OUT="$(cat /tmp/vm-restore-check.out)"
echo "$OUT" | grep -q "^COMPONENT" && check "A1 --check prints summary table" 0 || check "A1 --check prints summary table" 1
echo "$OUT" | grep -q "^gui-tools" && check "A2 --check lists gui-tools" 0 || check "A2 --check lists gui-tools" 1
echo "$OUT" | grep -q "^chrome " && check "A3 --check lists chrome" 0 || check "A3 --check lists chrome" 1
echo "$OUT" | grep -q "^ca-egress" && check "A4 --check lists ca-egress" 0 || check "A4 --check lists ca-egress" 1
echo "$OUT" | grep -q "^chrome-cdp" && check "A5 --check lists chrome-cdp" 0 || check "A5 --check lists chrome-cdp" 1
echo "$OUT" | grep -q "^runtime" && check "A6 --check lists runtime" 0 || check "A6 --check lists runtime" 1
echo "$OUT" | grep -Eq "^gui-tools *(OK|FAILED|REPAIRED|SKIPPED)" && check "A7 live: gui-tools verdict valid" 0 || check "A7 live: gui-tools verdict valid" 1 "$(echo "$OUT" | grep '^gui-tools' || true)"
echo "$OUT" | grep -Eq "^chrome *(OK|FAILED|REPAIRED|SKIPPED)" && check "A8 live: chrome verdict valid" 0 || check "A8 live: chrome verdict valid" 1 "$(echo "$OUT" | grep '^chrome ' || true)"
echo "$OUT" | grep -q "^ca-egress *SKIPPED" && check "A9 no-config: ca-egress SKIPPED" 0 || check "A9 no-config: ca-egress SKIPPED" 1 "$(echo "$OUT" | grep '^ca-egress' || true)"
echo "$OUT" | grep -q "VMRESTORE_CA_PEM" && check "A10 no-config: skip message names VMRESTORE_CA_PEM" 0 || check "A10 no-config: skip message names VMRESTORE_CA_PEM" 1
echo "$OUT" | grep -Eq "^chrome-cdp *(OK|FAILED|REPAIRED|SKIPPED)" && check "A11 live: chrome-cdp verdict valid" 0 || check "A11 live: chrome-cdp verdict valid" 1 "$(echo "$OUT" | grep '^chrome-cdp' || true)"
echo "$OUT" | grep '^runtime' | grep -q "VMRESTORE_VPS_HOST not set" && check "A12 no-config: runtime names the unset VMRESTORE_VPS_HOST" 0 || check "A12 no-config: runtime names the unset VMRESTORE_VPS_HOST" 1 "$(echo "$OUT" | grep '^runtime' || true)"
if echo "$OUT" | grep -q "FAILED"; then EXPECT_RC=1; else EXPECT_RC=0; fi
[ "$CHECK_RC" = "$EXPECT_RC" ] && check "A13 --check exit code matches FAILED presence (rc=$CHECK_RC)" 0 || check "A13 --check exit code matches FAILED presence" 1 "rc=$CHECK_RC expect=$EXPECT_RC"

env -u VMRESTORE_VPS_HOST -u VMRESTORE_CA_PEM -u VMRESTORE_CA_NICKNAME -u VMRESTORE_POLICY_JSON \
  bash "$SCRIPT" --dry-run > /tmp/vm-restore-dry.out 2>&1
DRY_RC=$?
DRY="$(cat /tmp/vm-restore-dry.out)"
if echo "$OUT" | grep -q "^chrome *FAILED"; then
  echo "$DRY" | grep -q "\[would run\] sudo dpkg -i.*google-chrome" && check "A14 --dry-run shows chrome install plan (chrome was FAILED)" 0 || check "A14 --dry-run shows chrome install plan (chrome was FAILED)" 1
else
  check "A14 --dry-run: chrome was not FAILED, no install plan needed" 0
fi
echo "$DRY" | grep -q "^ca-egress *SKIPPED" && check "A15 no-config: --dry-run also SKIPs the CA check" 0 || check "A15 no-config: --dry-run also SKIPs the CA check" 1
[ "$DRY_RC" = "0" ] && check "A16 --dry-run exits 0 (nothing failed, only planned/skipped)" 0 || check "A16 --dry-run exits 0 (nothing failed, only planned/skipped)" 1 "rc=$DRY_RC"

# --check / --dry-run must change nothing on disk.
[ "$(ls "$HOME/workspace/debs" 2>/dev/null | sort | md5sum | cut -d' ' -f1)" = "$DEBS_BEFORE" ] \
  && check "A17 debs dir untouched" 0 || check "A17 debs dir untouched" 1
STATE_AFTER="absent"; [ -f "$STATE_FILE" ] && STATE_AFTER="present"
[ "$STATE_BEFORE" = "$STATE_AFTER" ] && check "A18 state file untouched by --check/--dry-run" 0 || check "A18 state file untouched by --check/--dry-run" 1 "was $STATE_BEFORE now $STATE_AFTER"
LOG_AFTER="absent"; [ -f "$LOG_FILE" ] && LOG_AFTER="present"
[ "$LOG_BEFORE" = "$LOG_AFTER" ] && check "A19 no log file created by --check/--dry-run" 0 || check "A19 no log file created by --check/--dry-run" 1 "was $LOG_BEFORE now $LOG_AFTER"
# Repo hygiene: no infrastructure of the author may leak into the
# committed files. (This test file itself contains the literal patterns,
# and restore.log is a local run artifact, so both are excluded.)
if grep -r -e "43.156.76.209" -e "198.19.0.1" --exclude=test-vm-restore.sh --exclude=restore.log --exclude-dir=.git "$TOOL_DIR" >/dev/null 2>&1; then
  check "A20 repo hygiene: no author VPS/upstream IP in committed files" 1 "$(grep -r -e '43.156.76.209' -e '198.19.0.1' --exclude=test-vm-restore.sh --exclude=restore.log --exclude-dir=.git "$TOOL_DIR" | head -3)"
else
  check "A20 repo hygiene: no author VPS/upstream IP in committed files" 0
fi

# ========================================================= Part B: mocked ==
echo "=== Part B: mocked --apply scenarios ==="
FIXT="$(mktemp -d /tmp/vm-restore-test-XXXXXX)"
trap 'rm -rf "$FIXT"' EXIT
mkdir -p "$FIXT/bin" "$FIXT/debs" "$FIXT/nssdb" "$FIXT/chrome-home" "$FIXT/logs"
BOOT_NOW="$(cat /proc/sys/kernel/random/boot_id)"

# --- stub binaries (driven by $STUB_DIR env) ---
cat > "$FIXT/bin/dpkg-query" <<'EOF'
#!/bin/bash
# usage: dpkg-query -W -f='...' <pkg>  -> prints "install ok installed <ver>" or exits 1
pkg="${@: -1}"
line="$(grep -E "^${pkg}\|" "$STUB_DIR/installed.txt" 2>/dev/null | head -1)"
[ -z "$line" ] && exit 1
ver="${line#*|}"; echo "install ok installed $ver"; exit 0
EOF
cat > "$FIXT/bin/dpkg" <<'EOF'
#!/bin/bash
echo "dpkg $*" >> "$STUB_DIR/calls.log"
if [ "$1" = "-i" ]; then
  deb="$(basename "$2")"
  case "$deb" in
    libxdo3_*) echo "libxdo3|1:3.20160805.1-5build1" >> "$STUB_DIR/installed.txt" ;;
    libxtst6_*) echo "libxtst6|2:1.2.3-1.1ubuntu0.1" >> "$STUB_DIR/installed.txt" ;;
    xbitmaps.deb) echo "xbitmaps|1.1.1-2.2" >> "$STUB_DIR/installed.txt" ;;
    xclip_*) echo "xclip|0.13-3" >> "$STUB_DIR/installed.txt" ;;
    xdotool_*) echo "xdotool|1:3.20160805.1-5build1" >> "$STUB_DIR/installed.txt" ;;
    xterm_*) echo "xterm|390-1ubuntu3" >> "$STUB_DIR/installed.txt" ;;
    google-chrome-*) echo "google-chrome-stable|1:0" >> "$STUB_DIR/installed.txt"; touch "$STUB_DIR/chrome-installed" ;;
  esac
fi
exit 0
EOF
cat > "$FIXT/bin/sudo" <<'EOF'
#!/bin/bash
echo "sudo $*" >> "$STUB_DIR/calls.log"
exec "$@"
EOF
cat > "$FIXT/bin/certutil" <<'EOF'
#!/bin/bash
echo "certutil $*" >> "$STUB_DIR/calls.log"
if [ "$1" = "-L" ]; then cat "$STUB_DIR/nss-cert.pem"; exit 0; fi
if [ "$1" = "-D" ]; then exit 0; fi
if [ "$1" = "-A" ]; then
  # -i <file>: "import" by copying the PEM content over the stored cert
  prev=""; for a in "$@"; do [ "$prev" = "-i" ] && cp "$a" "$STUB_DIR/nss-cert.pem"; prev="$a"; done
  exit 0
fi
exit 0
EOF
cat > "$FIXT/bin/openssl" <<'EOF'
#!/bin/bash
# x509 -in <file> ... -> PEM fp; stdin (piped cert) -> fp by marker
if [ "$1" = "x509" ]; then
  infile=""; prev=""
  for a in "$@"; do [ "$prev" = "-in" ] && infile="$a"; prev="$a"; done
  if [ -n "$infile" ]; then echo "SHA256 Fingerprint=$STUB_PEM_FP"; exit 0; fi
  data="$(cat)"
  case "$data" in
    *MARKER-PEM*) echo "SHA256 Fingerprint=$STUB_PEM_FP" ;;
    *) echo "SHA256 Fingerprint=$STUB_NSS_FP" ;;
  esac
  exit 0
fi
exec /usr/bin/openssl "$@"
EOF
cat > "$FIXT/bin/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "$STUB_DIR/calls.log"
# CDP probe succeeds only when the scenario marked CDP up (cdp-up file,
# created by the launcher stub); everything else stays unresponsive.
case "$*" in
  *":9333/json/version"*) [ -f "$STUB_DIR/cdp-up" ] && exit 0 || exit 7 ;;
esac
exit 7  # nothing else responds in fixtures (ext-update down, proxy untested)
EOF
cat > "$FIXT/bin/pgrep" <<'EOF'
#!/bin/bash
# Scenario-driven: prints $STUB_DIR/pgrep-out (one "pid cmdline" per line).
if [ -s "$STUB_DIR/pgrep-out" ]; then cat "$STUB_DIR/pgrep-out"; exit 0; fi
exit 1
EOF
cat > "$FIXT/bin/ssh" <<'EOF'
#!/bin/bash
echo "ssh $*" >> "$STUB_DIR/calls.log"
exit "${STUB_SSH_RC:-0}"
EOF
# NOTE: the google-chrome stub lives OUTSIDE $FIXT/bin on purpose — it is
# copied into the scenario dir only when that scenario has Chrome, so
# `command -v google-chrome` really fails in the missing-Chrome scenario.
cat > "$FIXT/google-chrome-stub" <<'EOF'
#!/bin/bash
echo "chrome launched: $*" >> "$STUB_DIR/calls.log"
exit 0
EOF
chmod +x "$FIXT"/bin/* "$FIXT/google-chrome-stub"
# Sanitized PATH: mocked runs must not see the REAL google-chrome (or any
# other real binary the script probes with `command -v`) from /usr/bin —
# on a healthy VM that binary exists and would make the missing-Chrome
# scenario silently pass (B4 failed exactly like this on 11 Dec 2026
# after the live VM was restored). cleanbin mirrors /usr/bin + /bin
# except google-chrome; stubbed tools still resolve to $FIXT/bin first.
mkdir -p "$FIXT/cleanbin"
for b in /usr/bin /bin; do
  for f in "$b"/*; do
    [ -e "$f" ] || continue
    [ "$(basename "$f")" = "google-chrome" ] && continue
    ln -s "$f" "$FIXT/cleanbin/$(basename "$f")" 2>/dev/null || true
  done
done

setup_fixture() { # setup_fixture <scenario-dir> <installed-set> <nss-marker> <chrome:0/1> <boot:current|old>
  local d="$1"; mkdir -p "$d"
  export STUB_DIR="$d"
  : > "$d/calls.log"; : > "$d/installed.txt"
  case "$2" in
    all) printf '%s\n' "libxdo3|1:3.20160805.1-5build1" "libxtst6|2:1.2.3-1.1ubuntu0.1" "xbitmaps|1.1.1-2.2" "xclip|0.13-3" "xdotool|1:3.20160805.1-5build1" "xterm|390-1ubuntu3" > "$d/installed.txt" ;;
    no-xdotool) printf '%s\n' "libxdo3|1:3.20160805.1-5build1" "libxtst6|2:1.2.3-1.1ubuntu0.1" "xbitmaps|1.1.1-2.2" "xclip|0.13-3" "xterm|390-1ubuntu3" > "$d/installed.txt" ;;
    none) : > "$d/installed.txt" ;;
  esac
  printf -- '-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\n' "$3" > "$d/nss-cert.pem"
  printf -- '-----BEGIN CERTIFICATE-----\nMARKER-PEM\n-----END CERTIFICATE-----\n' > "$d/ca.pem"
  export STUB_PEM_FP="AA:BB:CC:PEM"; export STUB_NSS_FP="11:22:33:NSS"
  touch "$d/debs-marker"
  for f in libxdo3_3.20160805.1-5build1_amd64.deb libxtst6_1.2.3-1.1ubuntu0.1_amd64.deb xbitmaps.deb xclip_0.13-3_amd64.deb xdotool_3.20160805.1-5build1_amd64.deb xterm_390-1ubuntu3_amd64.deb google-chrome-stable_current_amd64.deb; do
    touch "$d/$f"
  done
  # policy file with two placeholder extension IDs (healthy). The IDs are
  # fake 32-char strings on purpose — no real extension is referenced.
  printf '%s' '{"ExtensionInstallForcelist":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa;https://localhost:8443/update.xml","bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb;https://localhost:8443/update.xml"]}' > "$d/policy.json"
  if [ "$4" = "1" ]; then cp "$FIXT/google-chrome-stub" "$d/google-chrome"; chmod +x "$d/google-chrome"; else rm -f "$d/google-chrome"; fi
  if [ "$5" = "current" ]; then printf 'boot_id=%s\n' "$BOOT_NOW" > "$d/state"; else printf 'boot_id=%s\n' "OLD-BOOT-0000" > "$d/state"; fi
}
run_mocked() { # run_mocked <scenario-dir> <mode> [NAME=value ...] -> stdout in $MOCK_OUT, rc in $MOCK_RC
  # Extra NAME=value args override the fixture env for that run (used by
  # the no-config scenarios, which empty a variable to test the skip).
  local d="$1" mode="$2"; shift 2
  export STUB_DIR="$d"
  PATH="$d:$FIXT/bin:$FIXT/cleanbin" \
  VMRESTORE_HOME="$FIXT" \
  VMRESTORE_DEBS_DIR="$d" \
  VMRESTORE_CHROME_HOME="$d/chrome-home" \
  VMRESTORE_NSSDB="$d/nssdb" \
  VMRESTORE_CA_PEM="$d/ca.pem" \
  VMRESTORE_CA_NICKNAME="Test Egress CA" \
  VMRESTORE_STATE_FILE="$d/state" \
  VMRESTORE_LOG="$d/restore.log" \
  VMRESTORE_WATCHDOG="$d/no-watchdog" \
  VMRESTORE_POLICY_FILE="$d/policy.json" \
  VMRESTORE_EXT_UPDATE_JS="$d/no-ext-server.js" \
  VMRESTORE_SKIP_RUNTIME=1 \
  env "$@" bash "$SCRIPT" "$mode" > "$d/out.txt" 2>&1
  MOCK_RC=$?; MOCK_OUT="$(cat "$d/out.txt")"
}

run_mocked_runtime() { # like run_mocked but SKIP_RUNTIME=0: the runtime
  # section really runs (against the ssh stub, never the real network).
  local d="$1" mode="$2"; shift 2
  export STUB_DIR="$d"
  PATH="$d:$FIXT/bin:$FIXT/cleanbin" \
  VMRESTORE_HOME="$FIXT" \
  VMRESTORE_DEBS_DIR="$d" \
  VMRESTORE_CHROME_HOME="$d/chrome-home" \
  VMRESTORE_NSSDB="$d/nssdb" \
  VMRESTORE_CA_PEM="$d/ca.pem" \
  VMRESTORE_CA_NICKNAME="Test Egress CA" \
  VMRESTORE_STATE_FILE="$d/state" \
  VMRESTORE_LOG="$d/restore.log" \
  VMRESTORE_WATCHDOG="$d/no-watchdog" \
  VMRESTORE_POLICY_FILE="$d/policy.json" \
  VMRESTORE_EXT_UPDATE_JS="$d/no-ext-server.js" \
  VMRESTORE_SKIP_RUNTIME=0 \
  env "$@" bash "$SCRIPT" "$mode" > "$d/out.txt" 2>&1
  MOCK_RC=$?; MOCK_OUT="$(cat "$d/out.txt")"
}

# B1: healthy VM = no-op (no installs, no CA re-import, exit 0).
S1="$FIXT/s1"; setup_fixture "$S1" all MARKER-PEM 1 current
run_mocked "$S1" --apply
[ "$MOCK_RC" = "0" ] && check "B1 healthy: exit 0" 0 || check "B1 healthy: exit 0" 1 "rc=$MOCK_RC"
grep -q "dpkg -i" "$S1/calls.log" && check "B1 healthy: no dpkg -i calls" 1 "$(cat "$S1/calls.log")" || check "B1 healthy: no dpkg -i calls" 0
grep -q "certutil -D\|certutil -A" "$S1/calls.log" && check "B1 healthy: no certutil -D/-A calls" 1 "$(cat "$S1/calls.log")" || check "B1 healthy: no certutil -D/-A calls" 0
echo "$MOCK_OUT" | grep -q "^ca-egress *OK" && check "B1 healthy: ca-egress OK" 0 || check "B1 healthy: ca-egress OK" 1
echo "$MOCK_OUT" | grep -q "^gui-tools *OK" && check "B1 healthy: gui-tools OK" 0 || check "B1 healthy: gui-tools OK" 1
echo "$MOCK_OUT" | grep -q "^chrome *OK" && check "B1 healthy: chrome OK" 0 || check "B1 healthy: chrome OK" 1

# B2: missing xdotool only = install ONLY the xdotool deb.
S2="$FIXT/s2"; setup_fixture "$S2" no-xdotool MARKER-PEM 1 current
run_mocked "$S2" --apply
[ "$MOCK_RC" = "0" ] && check "B2 missing-xdotool: exit 0" 0 || check "B2 missing-xdotool: exit 0" 1 "rc=$MOCK_RC"
grep -q "dpkg -i .*/xdotool_3.20160805.1-5build1_amd64.deb" "$S2/calls.log" && check "B2 installs xdotool deb" 0 || check "B2 installs xdotool deb" 1 "$(cat "$S2/calls.log")"
grep -q "xterm_390" "$S2/calls.log" && check "B2 does NOT touch xterm" 1 "$(cat "$S2/calls.log")" || check "B2 does NOT touch xterm" 0
grep -q "xclip_0.13" "$S2/calls.log" && check "B2 does NOT touch xclip" 1 "$(cat "$S2/calls.log")" || check "B2 does NOT touch xclip" 0
echo "$MOCK_OUT" | grep -q "^gui-tools *REPAIRED" && check "B2 gui-tools REPAIRED" 0 || check "B2 gui-tools REPAIRED" 1

# B3: CA mismatch = delete + re-import, then fingerprints match.
S3="$FIXT/s3"; setup_fixture "$S3" all MARKER-NSS 1 current
run_mocked "$S3" --apply
[ "$MOCK_RC" = "0" ] && check "B3 ca-mismatch: exit 0" 0 || check "B3 ca-mismatch: exit 0" 1 "rc=$MOCK_RC"
grep -q "certutil -D" "$S3/calls.log" && check "B3 certutil -D (delete stale) ran" 0 || check "B3 certutil -D (delete stale) ran" 1 "$(cat "$S3/calls.log")"
grep -q "certutil -A" "$S3/calls.log" && check "B3 certutil -A (import current) ran" 0 || check "B3 certutil -A (import current) ran" 1 "$(cat "$S3/calls.log")"
echo "$MOCK_OUT" | grep -q "^ca-egress *REPAIRED" && check "B3 ca-egress REPAIRED" 0 || check "B3 ca-egress REPAIRED" 1
grep -q "MARKER-PEM" "$S3/nss-cert.pem" && check "B3 stored cert is now the current PEM" 0 || check "B3 stored cert is now the current PEM" 1

# B4: missing Chrome = install Chrome deb.
S4="$FIXT/s4"; setup_fixture "$S4" all MARKER-PEM 0 current
run_mocked "$S4" --apply
[ "$MOCK_RC" = "0" ] && check "B4 missing-chrome: exit 0" 0 || check "B4 missing-chrome: exit 0" 1 "rc=$MOCK_RC"
grep -q "dpkg -i .*/google-chrome-stable_current_amd64.deb" "$S4/calls.log" && check "B4 installs chrome deb" 0 || check "B4 installs chrome deb" 1 "$(cat "$S4/calls.log")"
echo "$MOCK_OUT" | grep -q "^chrome *REPAIRED" && check "B4 chrome REPAIRED" 0 || check "B4 chrome REPAIRED" 1

# B5: old boot_id in state = replacement detected.
S5="$FIXT/s5"; setup_fixture "$S5" all MARKER-PEM 1 old
run_mocked "$S5" --apply
echo "$MOCK_OUT" | grep -q "boot_id changed" && check "B5 old boot_id -> replacement detected" 0 || check "B5 old boot_id -> replacement detected" 1
grep -q "boot_id=$BOOT_NOW" "$S5/state" && check "B5 state file updated to current boot_id" 0 || check "B5 state file updated to current boot_id" 1

# B6: --check on a broken fixture changes nothing (no sudo calls, no state change).
S6="$FIXT/s6"; setup_fixture "$S6" no-xdotool MARKER-NSS 1 current
cp "$S6/state" "$S6/state.before"
run_mocked "$S6" --check
[ "$MOCK_RC" = "1" ] && check "B6 --check exits 1 on broken fixture" 0 || check "B6 --check exits 1 on broken fixture" 1 "rc=$MOCK_RC"
grep -q "sudo" "$S6/calls.log" && check "B6 --check makes no sudo calls" 1 "$(cat "$S6/calls.log")" || check "B6 --check makes no sudo calls" 0
diff -q "$S6/state" "$S6/state.before" >/dev/null && check "B6 --check leaves state file untouched" 0 || check "B6 --check leaves state file untouched" 1
[ ! -f "$S6/restore.log" ] && check "B6 --check creates no log file" 0 || check "B6 --check creates no log file" 1

# B7: CA variables unset = CA check SKIPPED with a clear message, no
# certutil calls, and the run still exits 0 (a skip is not a failure).
S7="$FIXT/s7"; setup_fixture "$S7" all MARKER-PEM 1 current
run_mocked "$S7" --apply VMRESTORE_CA_PEM= VMRESTORE_CA_NICKNAME=
[ "$MOCK_RC" = "0" ] && check "B7 no-CA-config: exit 0" 0 || check "B7 no-CA-config: exit 0" 1 "rc=$MOCK_RC"
echo "$MOCK_OUT" | grep -q "^ca-egress *SKIPPED" && check "B7 no-CA-config: ca-egress SKIPPED" 0 || check "B7 no-CA-config: ca-egress SKIPPED" 1
echo "$MOCK_OUT" | grep -q "VMRESTORE_CA_PEM" && check "B7 no-CA-config: message names VMRESTORE_CA_PEM" 0 || check "B7 no-CA-config: message names VMRESTORE_CA_PEM" 1
grep -q "certutil -D\|certutil -A" "$S7/calls.log" && check "B7 no-CA-config: no certutil -D/-A calls" 1 "$(cat "$S7/calls.log")" || check "B7 no-CA-config: no certutil -D/-A calls" 0

# B8: no VPS configured (VMRESTORE_VPS_HOST empty) = tunnel check skipped
# with a clear message, and NO ssh call is made at all (nothing guessed).
S8="$FIXT/s8"; setup_fixture "$S8" all MARKER-PEM 1 current
run_mocked_runtime "$S8" --check VMRESTORE_VPS_HOST=
echo "$MOCK_OUT" | grep '^runtime' | grep -q "VMRESTORE_VPS_HOST not set" && check "B8 no VPS: skip message names VMRESTORE_VPS_HOST" 0 || check "B8 no VPS: skip message names VMRESTORE_VPS_HOST" 1 "$(echo "$MOCK_OUT" | grep '^runtime' || true)"
grep -q "^ssh " "$S8/calls.log" && check "B8 no VPS: no ssh call made" 1 "$(cat "$S8/calls.log")" || check "B8 no VPS: no ssh call made" 0

# B9: VPS fully configured (host + user + port) = tunnel verified against
# the VPS listener via ssh to the configured host (203.0.113.10 is a
# TEST-NET documentation IP; the port is an arbitrary test value).
S9="$FIXT/s9"; setup_fixture "$S9" all MARKER-PEM 1 current
run_mocked_runtime "$S9" --check VMRESTORE_VPS_HOST=203.0.113.10 VMRESTORE_VPS_USER=testuser VMRESTORE_TUNNEL_PORT=22001 STUB_SSH_RC=0
grep -q "ssh .*testuser@203.0.113.10" "$S9/calls.log" && check "B9 VPS set: ssh called with the configured user@host" 0 || check "B9 VPS set: ssh called with the configured user@host" 1 "$(cat "$S9/calls.log")"
grep -q ":22001" "$S9/calls.log" && check "B9 VPS set: ssh checks the configured tunnel port" 0 || check "B9 VPS set: ssh checks the configured tunnel port" 1 "$(cat "$S9/calls.log")"
echo "$MOCK_OUT" | grep '^runtime' | grep -q "tunnel=ok" && check "B9 VPS set: tunnel verified ok" 0 || check "B9 VPS set: tunnel verified ok" 1 "$(echo "$MOCK_OUT" | grep '^runtime' || true)"

# B10: --dry-run on a broken fixture shows the repair plan, changes nothing.
S10="$FIXT/s10"; setup_fixture "$S10" no-xdotool MARKER-NSS 1 current
run_mocked "$S10" --dry-run
[ "$MOCK_RC" = "0" ] && check "B10 --dry-run exits 0" 0 || check "B10 --dry-run exits 0" 1 "rc=$MOCK_RC"
echo "$MOCK_OUT" | grep -q "\[would run\] sudo dpkg -i" && check "B10 --dry-run shows dpkg install plan" 0 || check "B10 --dry-run shows dpkg install plan" 1
echo "$MOCK_OUT" | grep -q "\[would run\] certutil -D" && check "B10 --dry-run shows CA re-import plan" 0 || check "B10 --dry-run shows CA re-import plan" 1
grep -q "sudo" "$S10/calls.log" && check "B10 --dry-run makes no sudo calls" 1 "$(cat "$S10/calls.log")" || check "B10 --dry-run makes no sudo calls" 0

# B11: install order respects the dependency chain (libxtst6 before
# libxdo3 — libxdo3 depends on libxtst6; the old order failed live on
# 11 Dec 2026 with libxdo3 left unconfigured).
XTST_LINE="$(grep -n '^  "libxtst6|' "$SCRIPT" | cut -d: -f1)"
XDO3_LINE="$(grep -n '^  "libxdo3|' "$SCRIPT" | cut -d: -f1)"
[ -n "$XTST_LINE" ] && [ -n "$XDO3_LINE" ] && [ "$XTST_LINE" -lt "$XDO3_LINE" ] \
  && check "B11 install order: libxtst6 before libxdo3" 0 \
  || check "B11 install order: libxtst6 before libxdo3" 1 "libxtst6@$XTST_LINE libxdo3@$XDO3_LINE"

# B12: VPS host set but user/port missing = misconfigured (named clearly),
# and no ssh call is made at all.
S12="$FIXT/s12"; setup_fixture "$S12" all MARKER-PEM 1 current
run_mocked_runtime "$S12" --check VMRESTORE_VPS_HOST=203.0.113.10
echo "$MOCK_OUT" | grep '^runtime' | grep -q "tunnel=misconfigured" && check "B12 VPS half-configured: tunnel=misconfigured" 0 || check "B12 VPS half-configured: tunnel=misconfigured" 1 "$(echo "$MOCK_OUT" | grep '^runtime' || true)"
echo "$MOCK_OUT" | grep -q "VMRESTORE_VPS_USER" && check "B12 VPS half-configured: message names VMRESTORE_VPS_USER" 0 || check "B12 VPS half-configured: message names VMRESTORE_VPS_USER" 1
grep -q "^ssh " "$S12/calls.log" && check "B12 VPS half-configured: no ssh call made" 1 "$(cat "$S12/calls.log")" || check "B12 VPS half-configured: no ssh call made" 0

# B13: foreign Chrome (other profile/port) + our CDP down -> MUST launch.
# (Regression: the old pgrep guard mistook any chrome for ours and never
# relaunched CDP after VM replacement — 12 + 14 Dec 2026.)
S13="$FIXT/s13"; setup_fixture "$S13" all MARKER-PEM 1 current
mkdir -p "$S13/chrome-user"
printf '4242 /usr/bin/google-chrome --headless --user-data-dir=/other/agent-profile --remote-debugging-port=9335\n' > "$S13/pgrep-out"
cat > "$S13/launcher.sh" <<'EOF'
#!/bin/bash
echo "launcher $*" >> "$STUB_DIR/calls.log"
touch "$STUB_DIR/cdp-up"
EOF
chmod +x "$S13/launcher.sh"
run_mocked_runtime "$S13" --apply VMRESTORE_CHROME_LAUNCHER="$S13/launcher.sh" VMRESTORE_CHROME_USER_DATA_DIR="$S13/chrome-user"
grep -q "^launcher " "$S13/calls.log" && check "B13 foreign chrome: our Chrome launched" 0 || check "B13 foreign chrome: our Chrome launched" 1 "$(cat "$S13/calls.log")"
echo "$MOCK_OUT" | grep -q "^chrome-cdp *REPAIRED" && check "B13 foreign chrome: chrome-cdp REPAIRED" 0 || check "B13 foreign chrome: chrome-cdp REPAIRED" 1 "$(echo "$MOCK_OUT" | grep '^chrome-cdp' || true)"

# B14: OUR Chrome profile running without CDP -> FAILED, no launch (singleton).
S14="$FIXT/s14"; setup_fixture "$S14" all MARKER-PEM 1 current
mkdir -p "$S14/chrome-user"
printf '4243 /usr/bin/google-chrome --user-data-dir=%s --profile-directory=Profile\ 1\n' "$S14/chrome-user" > "$S14/pgrep-out"
cp "$S13/launcher.sh" "$S14/launcher.sh"
run_mocked_runtime "$S14" --apply VMRESTORE_CHROME_LAUNCHER="$S14/launcher.sh" VMRESTORE_CHROME_USER_DATA_DIR="$S14/chrome-user"
grep -q "^launcher " "$S14/calls.log" && check "B14 our chrome running: NOT launched again" 1 "$(cat "$S14/calls.log")" || check "B14 our chrome running: NOT launched again" 0
echo "$MOCK_OUT" | grep -q "^chrome-cdp *FAILED" && check "B14 our chrome running: chrome-cdp FAILED (human decision)" 0 || check "B14 our chrome running: chrome-cdp FAILED (human decision)" 1 "$(echo "$MOCK_OUT" | grep '^chrome-cdp' || true)"

# B15: CDP already up -> OK, no double launch.
S15="$FIXT/s15"; setup_fixture "$S15" all MARKER-PEM 1 current
mkdir -p "$S15/chrome-user"; touch "$S15/cdp-up"
cp "$S13/launcher.sh" "$S15/launcher.sh"
run_mocked_runtime "$S15" --apply VMRESTORE_CHROME_LAUNCHER="$S15/launcher.sh" VMRESTORE_CHROME_USER_DATA_DIR="$S15/chrome-user"
grep -q "^launcher " "$S15/calls.log" && check "B15 CDP up: no double launch" 1 "$(cat "$S15/calls.log")" || check "B15 CDP up: no double launch" 0
echo "$MOCK_OUT" | grep -q "^chrome-cdp *OK" && check "B15 CDP up: chrome-cdp OK" 0 || check "B15 CDP up: chrome-cdp OK" 1 "$(echo "$MOCK_OUT" | grep '^chrome-cdp' || true)"

# B16: DevToolsActivePort in OUR profile names :9333 but CDP silent and no
# process match -> our Chrome wedged; FAILED, no launch.
S16="$FIXT/s16"; setup_fixture "$S16" all MARKER-PEM 1 current
mkdir -p "$S16/chrome-user"; printf '9333\n/devtools/browser/fake\n' > "$S16/chrome-user/DevToolsActivePort"
cp "$S13/launcher.sh" "$S16/launcher.sh"
run_mocked_runtime "$S16" --apply VMRESTORE_CHROME_LAUNCHER="$S16/launcher.sh" VMRESTORE_CHROME_USER_DATA_DIR="$S16/chrome-user"
grep -q "^launcher " "$S16/calls.log" && check "B16 DevToolsActivePort wedged: NOT launched" 1 "$(cat "$S16/calls.log")" || check "B16 DevToolsActivePort wedged: NOT launched" 0
echo "$MOCK_OUT" | grep -q "^chrome-cdp *FAILED" && check "B16 DevToolsActivePort wedged: chrome-cdp FAILED" 0 || check "B16 DevToolsActivePort wedged: chrome-cdp FAILED" 1 "$(echo "$MOCK_OUT" | grep '^chrome-cdp' || true)"

# B17: NO Chrome at all — only the guard's own grep pipeline is visible
# to pgrep (self-match regression, 14 Dec 2026 08:19). Must launch.
S17="$FIXT/s17"; setup_fixture "$S17" all MARKER-PEM 1 current
mkdir -p "$S17/chrome-user"
printf '9999 grep -F -- --user-data-dir=%s\n' "$S17/chrome-user" > "$S17/pgrep-out"
cp "$S13/launcher.sh" "$S17/launcher.sh"
run_mocked_runtime "$S17" --apply VMRESTORE_CHROME_LAUNCHER="$S17/launcher.sh" VMRESTORE_CHROME_USER_DATA_DIR="$S17/chrome-user"
grep -q "^launcher " "$S17/calls.log" && check "B17 grep self-match only: Chrome launched" 0 || check "B17 grep self-match only: Chrome launched" 1 "$(cat "$S17/calls.log")"
echo "$MOCK_OUT" | grep -q "^chrome-cdp *REPAIRED" && check "B17 grep self-match only: chrome-cdp REPAIRED" 0 || check "B17 grep self-match only: chrome-cdp REPAIRED" 1 "$(echo "$MOCK_OUT" | grep '^chrome-cdp' || true)"

# B18: grep self-match PLUS our real Chrome -> still blocked (filter must
# not blind the guard to the real process).
S18="$FIXT/s18"; setup_fixture "$S18" all MARKER-PEM 1 current
mkdir -p "$S18/chrome-user"
printf '9999 grep -F -- --user-data-dir=%s\n4244 /opt/google/chrome/chrome --user-data-dir=%s --profile-directory=Profile\ 1\n' "$S18/chrome-user" "$S18/chrome-user" > "$S18/pgrep-out"
cp "$S13/launcher.sh" "$S18/launcher.sh"
run_mocked_runtime "$S18" --apply VMRESTORE_CHROME_LAUNCHER="$S18/launcher.sh" VMRESTORE_CHROME_USER_DATA_DIR="$S18/chrome-user"
grep -q "^launcher " "$S18/calls.log" && check "B18 self-match + our chrome: NOT launched" 1 "$(cat "$S18/calls.log")" || check "B18 self-match + our chrome: NOT launched" 0
echo "$MOCK_OUT" | grep -q "^chrome-cdp *FAILED" && check "B18 self-match + our chrome: chrome-cdp FAILED" 0 || check "B18 self-match + our chrome: chrome-cdp FAILED" 1 "$(echo "$MOCK_OUT" | grep '^chrome-cdp' || true)"

echo
# B19: stale ext-update pidfile pointing at an unrelated process (pid
# reused after VM replacement) must NOT be killed (2026-12-16: it killed
# the restore run itself).
S19="$FIXT/s19"; setup_fixture "$S19" all MARKER-PEM 1 current
touch "$S19/cdp-up"
printf 'console.log("stub")\n' > "$S19/ext-update-server.js"
printf '#!/bin/bash\necho "node $*" >> "$STUB_DIR/calls.log"\n' > "$S19/node"; chmod +x "$S19/node"
sleep 60 & SLEEP_PID=$!
echo "$SLEEP_PID" > "$S19/ext-update-server.pid"
run_mocked_runtime "$S19" --apply VMRESTORE_EXT_UPDATE_JS="$S19/ext-update-server.js" VMRESTORE_EXT_UPDATE_PID="$S19/ext-update-server.pid"
kill -0 "$SLEEP_PID" 2>/dev/null && check "B19 stale pidfile: unrelated process NOT killed" 0 || check "B19 stale pidfile: unrelated process NOT killed" 1
grep -q "stale pidfile" "$S19/restore.log" && check "B19 stale pidfile logged" 0 || check "B19 stale pidfile logged" 1 "$(cat "$S19/restore.log" 2>/dev/null | tail -3)"
kill "$SLEEP_PID" 2>/dev/null || true

echo "RESULT: $PASS PASS, $FAIL FAIL"
[ "$FAIL" = "0" ] && exit 0 || exit 1
