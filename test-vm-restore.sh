#!/bin/bash
# test-vm-restore.sh — tests for vm-restore.sh (Fix Once tool #3).
#
# Part A (LIVE, read-only): runs --check and --dry-run on the real VM and
#   asserts the report format + that nothing was changed (no state file,
#   no log file, no .deb touched). NEVER runs --apply on the live VM.
# Part B (MOCKED): runs --apply against fixtures with stubbed binaries in
#   PATH (dpkg-query, sudo, dpkg, certutil, openssl, curl) and asserts the
#   exact repair behaviour per scenario. No real installs, no live restarts.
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
STATE_FILE="$HOME/.vm-restore-state"
LOG_FILE="$HOME/workspace/labs/vm-auto-restore/restore.log"
DEBS_BEFORE="$(ls "$HOME/workspace/debs" | sort | md5sum | cut -d' ' -f1)"
STATE_BEFORE="absent"; [ -f "$STATE_FILE" ] && STATE_BEFORE="present"
LOG_BEFORE="absent"; [ -f "$LOG_FILE" ] && LOG_BEFORE="present"

bash "$SCRIPT" --check > /tmp/vm-restore-check.out 2>&1
CHECK_RC=$?
OUT="$(cat /tmp/vm-restore-check.out)"
echo "$OUT" | grep -q "^COMPONENT" && check "A1 --check prints summary table" 0 || check "A1 --check prints summary table" 1
echo "$OUT" | grep -q "^gui-tools" && check "A2 --check lists gui-tools" 0 || check "A2 --check lists gui-tools" 1
echo "$OUT" | grep -q "^chrome " && check "A3 --check lists chrome" 0 || check "A3 --check lists chrome" 1
echo "$OUT" | grep -q "^ca-egress" && check "A4 --check lists ca-egress" 0 || check "A4 --check lists ca-egress" 1
echo "$OUT" | grep -q "^chrome-cdp" && check "A5 --check lists chrome-cdp" 0 || check "A5 --check lists chrome-cdp" 1
echo "$OUT" | grep -q "^runtime" && check "A6 --check lists runtime" 0 || check "A6 --check lists runtime" 1
# Live truth is NOT frozen: the platform can replace the VM mid-test
# (it did on 11 Dec ~11:41, between the builder's run and this re-run —
# gui-tools went from OK to FAILED). So A7 only asserts the verdict is a
# valid one (OK or FAILED), never an error; the stable facts across
# replacements are A8 (Chrome always missing) + A9 (CA always mismatched)
# + A10 (CDP always silent) until --apply runs.
echo "$OUT" | grep -Eq "^gui-tools *(OK|FAILED)" && check "A7 live: gui-tools verdict valid (OK or FAILED)" 0 || check "A7 live: gui-tools verdict valid (OK or FAILED)" 1 "$(echo "$OUT" | grep '^gui-tools' || true)"
echo "$OUT" | grep -q "^chrome *FAILED" && check "A8 live: chrome FAILED (missing)" 0 || check "A8 live: chrome FAILED (missing)" 1 "$(echo "$OUT" | grep '^chrome ' || true)"
echo "$OUT" | grep -q "MISMATCH" && check "A9 live: ca-egress reports MISMATCH" 0 || check "A9 live: ca-egress reports MISMATCH" 1 "$(echo "$OUT" | grep '^ca-egress' || true)"
echo "$OUT" | grep -q "^chrome-cdp *FAILED" && check "A10 live: chrome-cdp FAILED (silent)" 0 || check "A10 live: chrome-cdp FAILED (silent)" 1 "$(echo "$OUT" | grep '^chrome-cdp' || true)"
[ "$CHECK_RC" = "1" ] && check "A11 --check exits 1 when repairs are needed" 0 || check "A11 --check exits 1 when repairs are needed" 1 "rc=$CHECK_RC"

bash "$SCRIPT" --dry-run > /tmp/vm-restore-dry.out 2>&1
DRY_RC=$?
DRY="$(cat /tmp/vm-restore-dry.out)"
echo "$DRY" | grep -q "\[would run\] sudo dpkg -i.*google-chrome" && check "A12 --dry-run shows chrome install plan" 0 || check "A12 --dry-run shows chrome install plan" 1
echo "$DRY" | grep -q "\[would run\] certutil -D" && check "A13 --dry-run shows CA re-import plan" 0 || check "A13 --dry-run shows CA re-import plan" 1
[ "$DRY_RC" = "0" ] && check "A14 --dry-run exits 0 (nothing failed, only planned)" 0 || check "A14 --dry-run exits 0 (nothing failed, only planned)" 1 "rc=$DRY_RC"

# --check / --dry-run must change nothing on disk.
[ "$(ls "$HOME/workspace/debs" | sort | md5sum | cut -d' ' -f1)" = "$DEBS_BEFORE" ] \
  && check "A15 debs dir untouched" 0 || check "A15 debs dir untouched" 1
STATE_AFTER="absent"; [ -f "$STATE_FILE" ] && STATE_AFTER="present"
[ "$STATE_BEFORE" = "$STATE_AFTER" ] && check "A16 state file untouched by --check/--dry-run" 0 || check "A16 state file untouched by --check/--dry-run" 1 "was $STATE_BEFORE now $STATE_AFTER"
LOG_AFTER="absent"; [ -f "$LOG_FILE" ] && LOG_AFTER="present"
[ "$LOG_BEFORE" = "$LOG_AFTER" ] && check "A17 no log file created by --check/--dry-run" 0 || check "A17 no log file created by --check/--dry-run" 1 "was $LOG_BEFORE now $LOG_AFTER"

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
exit 7  # nothing responds in fixtures (ext-update down, proxy untested)
EOF
cat > "$FIXT/bin/pgrep" <<'EOF'
#!/bin/bash
exit 1  # no chrome process in fixtures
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
  # policy file with both extension IDs (healthy) unless scenario says otherwise
  printf '%s' '{"ExtensionInstallForcelist":["mcohilncbfahbmgdjkbpemcciiolgcge;https://localhost:8443/update.xml","nkbihfbeogaeaoehlefnkodbefgpgknn;https://localhost:8443/update.xml"]}' > "$d/policy.json"
  if [ "$4" = "1" ]; then cp "$FIXT/google-chrome-stub" "$d/google-chrome"; chmod +x "$d/google-chrome"; else rm -f "$d/google-chrome"; fi
  if [ "$5" = "current" ]; then printf 'boot_id=%s\n' "$BOOT_NOW" > "$d/state"; else printf 'boot_id=%s\n' "OLD-BOOT-0000" > "$d/state"; fi
}
run_mocked() { # run_mocked <scenario-dir> <mode> -> stdout in $MOCK_OUT, rc in $MOCK_RC
  local d="$1" mode="$2"
  export STUB_DIR="$d"
  PATH="$d:$FIXT/bin:/usr/bin:/bin" \
  VMRESTORE_HOME="$FIXT" \
  VMRESTORE_DEBS_DIR="$d" \
  VMRESTORE_CHROME_HOME="$d/chrome-home" \
  VMRESTORE_NSSDB="$d/nssdb" \
  VMRESTORE_CA_PEM="$d/ca.pem" \
  VMRESTORE_STATE_FILE="$d/state" \
  VMRESTORE_LOG="$d/restore.log" \
  VMRESTORE_WATCHDOG="$d/no-watchdog" \
  VMRESTORE_POLICY_FILE="$d/policy.json" \
  VMRESTORE_EXT_UPDATE_JS="$d/no-ext-server.js" \
  VMRESTORE_SKIP_RUNTIME=1 \
  bash "$SCRIPT" "$mode" > "$d/out.txt" 2>&1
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

echo
echo "RESULT: $PASS PASS, $FAIL FAIL"
[ "$FAIL" = "0" ] && exit 0 || exit 1
