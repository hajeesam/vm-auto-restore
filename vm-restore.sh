#!/bin/bash
# vm-restore.sh — Fix Once tool #3: auto-restore after a platform VM replacement.
#
# The platform replaces this VM repeatedly (almost daily since 22 Nov 2026).
# Each replacement wipes Xvnc, GUI tools (xdotool/xclip/xterm), Chrome, rotates
# the egress CA (new fingerprint), and kills the local proxy (and the reverse
# tunnel, if one is configured — the VPS tunnel check is optional, off by
# default; this tool is VM-only unless VMRESTORE_VPS_HOST is set).
# This script detects a replacement, reinstalls what is missing from the
# local .deb cache, re-imports the current CA into the NSS DB, hands the
# restart work to liveview-watchdog.sh, relaunches Chrome with CDP, and
# verifies every component.
#
# Modes (exactly one):
#   --check    report only. Changes nothing on disk, installs nothing,
#              restarts nothing, does not invoke the watchdog.
#   --dry-run  show what --apply WOULD do. Changes nothing.
#   --apply    do it. Idempotent: anything already correct is skipped.
#
# Exit: 0 = all components OK / REPAIRED / SKIPPED; 1 = any component FAILED
# (in --check mode: 1 = something is missing and would need repair).
#
# Division of labor with liveview-watchdog.sh (DO NOT duplicate it):
#   restore OWNS: replacement detection, .deb reinstalls, CA re-import,
#                 Chrome install + CDP launch, final verification.
#   watchdog OWNS: restarting Xvnc, local-proxy 8888, reverse tunnel,
#                 reopening Terminal 1/2. Restore INVOKES it once in
#                 --apply mode and verifies the results afterwards.
#
# Safety rules baked in (see README for the stories behind them):
#   - Never `pkill -f` with a pattern that can match this shell's own
#     command line. Bracket tricks (Xvn[c], google-chrom[e]) or pid-from-ss.
#   - Never wait on `apt-get update` (apt lock can hold for many minutes);
#     install ONLY from the local ~/workspace/debs/ cache, sequentially.
#   - certutil runs inside a SUBSHELL with `export HOME=...` first. The
#     `HOME=... certutil` prefix form FAILS (shell expands $HOME before
#     the env assignment applies -> read-only DB). Never use `~` after
#     HOME is exported in that shell.
#   - Proxy password comes from the CURRENT env at runtime only. It is
#     never written to a log or a file by this script.
#   - Never kill another agent's processes; the proxy is killed by pid
#     taken from `ss` (watchdog's job), the tunnel only when the VPS
#     listener check proves it stale (exit 1), never on exit 255
#     (cannot reach VPS = egress down, leave the tunnel alone).
set -u
umask 022

# ---------------------------------------------------------------- config ---
# Every environment-specific value lives here and is set by environment
# variables VMRESTORE_* (also how the tests inject mocks). Values that
# identify YOUR infrastructure have NO default on purpose: the tool must
# never silently fall back to somebody else's server. If a required one
# is unset, that component reports SKIPPED/FAILED with a clear message
# naming the variable — it never guesses. See README "Configuration".
# Generic values (paths under $HOME, conventional ports) keep safe
# defaults; override them the same way if yours differ. The VPS tunnel
# check is VM-only by default: its host, user, and port have NO defaults.
REAL_HOME="${VMRESTORE_HOME:-$HOME}"
DEBS_DIR="${VMRESTORE_DEBS_DIR:-$REAL_HOME/workspace/debs}"
CHROME_HOME="${VMRESTORE_CHROME_HOME:-$REAL_HOME/chrome-profiles/chrome-home}"
NSSDB="${VMRESTORE_NSSDB:-$CHROME_HOME/.pki/nssdb}"
CA_PEM="${VMRESTORE_CA_PEM:-}"
CA_NICKNAME="${VMRESTORE_CA_NICKNAME:-}"
VNC_PASSWD="${VMRESTORE_VNC_PASSWD:-$REAL_HOME/.vnc/passwd}"
LOCAL_PROXY_JS="${VMRESTORE_LOCAL_PROXY_JS:-$REAL_HOME/chrome-profiles/local-proxy.js}"
CHROME_PROFILES_DIR="${VMRESTORE_CHROME_PROFILES_DIR:-$REAL_HOME/chrome-profiles}"
# open-profile.sh (the user's Chrome launcher) already knows the full flag
# set: HOME=chrome-home, --no-sandbox, proxy-server 127.0.0.1:8888,
# --user-data-dir=$CHROME_PROFILES_DIR/chrome-user, --profile-directory.
# It also recreates the ephemeral /etc OKX policy and the ext-update server.
# Restore uses it when present; otherwise it launches Chrome directly with
# the same flags (see step 6).
CHROME_LAUNCHER="${VMRESTORE_CHROME_LAUNCHER:-$CHROME_PROFILES_DIR/open-profile.sh}"
CHROME_USER_DATA_DIR="${VMRESTORE_CHROME_USER_DATA_DIR:-$CHROME_PROFILES_DIR/chrome-user}"
CHROME_PROFILE="${VMRESTORE_CHROME_PROFILE:-Profile 1}"
POLICY_FILE="${VMRESTORE_POLICY_FILE:-/etc/opt/chrome/policies/managed/okx.json}"
POLICY_JSON="${VMRESTORE_POLICY_JSON:-}"
EXT_UPDATE_DIR="${VMRESTORE_EXT_UPDATE_DIR:-$CHROME_PROFILES_DIR/ext-update-server}"
EXT_UPDATE_JS="${VMRESTORE_EXT_UPDATE_JS:-$EXT_UPDATE_DIR/ext-update-server.js}"
EXT_UPDATE_CA="${VMRESTORE_EXT_UPDATE_CA:-$EXT_UPDATE_DIR/ca.crt}"
EXT_UPDATE_PID="${VMRESTORE_EXT_UPDATE_PID:-$EXT_UPDATE_DIR/ext-update-server.pid}"
WATCHDOG="${VMRESTORE_WATCHDOG:-$REAL_HOME/workspace/liveview-watchdog.sh}"
STATE_FILE="${VMRESTORE_STATE_FILE:-$REAL_HOME/.vm-restore-state}"
LOG_FILE="${VMRESTORE_LOG:-$REAL_HOME/workspace/labs/vm-auto-restore/restore.log}"
# VPS tunnel check (OPTIONAL, OFF by default): this tool is VM-only unless
# you set VMRESTORE_VPS_HOST yourself. When it is set, VMRESTORE_VPS_USER
# and VMRESTORE_TUNNEL_PORT must be set too, or the tunnel check reports
# misconfigured instead of guessing. No host, user, or port is defaulted.
VPS_HOST="${VMRESTORE_VPS_HOST:-}"
VPS_USER="${VMRESTORE_VPS_USER:-}"
SSH_KEY="${VMRESTORE_SSH_KEY:-$REAL_HOME/.ssh/id_ed25519}"
TUNNEL_REMOTE_PORT="${VMRESTORE_TUNNEL_PORT:-}"
LOCAL_VNC_PORT="${VMRESTORE_VNC_PORT:-5901}"
PROXY_PORT="${VMRESTORE_PROXY_PORT:-8888}"
UPSTREAM_HOST="${VMRESTORE_UPSTREAM_HOST:-}"
UPSTREAM_PORT="${VMRESTORE_UPSTREAM_PORT:-3128}"
CDP_PORT="${VMRESTORE_CDP_PORT:-9333}"
# Test hook: 1 = skip watchdog invoke, tunnel check and Chrome launch
# (install + CA logic still runs, against stubbed binaries in PATH).
SKIP_RUNTIME="${VMRESTORE_SKIP_RUNTIME:-0}"

MODE="check"
for a in "$@"; do
  case "$a" in
    --check) MODE="check" ;;
    --dry-run) MODE="dry-run" ;;
    --apply) MODE="apply" ;;
    -h|--help)
      sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown argument: $a (use --check | --dry-run | --apply)" >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------- helpers --
declare -a SUMMARY=()   # "component|STATUS|detail"
FAILED=0

log() {  # stdout always; log file only in --apply mode
  echo "[$(date '+%F %T')] $*"
  if [ "$MODE" = "apply" ]; then
    echo "[$(date '+%F %T')] $*" >> "$LOG_FILE" 2>/dev/null || true
  fi
}
note() {  # progress line, stdout only (never contains secrets)
  echo "[$MODE] $*"
}
report() {  # report <component> <STATUS> <detail>
  SUMMARY+=("$1|$2|$3")
  [ "$2" = "FAILED" ] && FAILED=1
  note "$1: $2 — $3"
}
boot_id() { cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo "unknown"; }

# ------------------------------------------------- 1. replacement detect --
CURRENT_BOOT="$(boot_id)"
REPLACEMENT="unknown"
if [ -f "$STATE_FILE" ]; then
  STORED_BOOT="$(grep -E '^boot_id=' "$STATE_FILE" 2>/dev/null | cut -d= -f2)"
  if [ -n "$STORED_BOOT" ] && [ "$STORED_BOOT" != "$CURRENT_BOOT" ]; then
    REPLACEMENT="yes"
    # Informational only (detection is not itself a repair): per-component
    # checks below decide what actually needs fixing.
    report "replacement" "OK" "boot_id changed ($STORED_BOOT -> $CURRENT_BOOT); VM was replaced since last run"
  elif [ "$STORED_BOOT" = "$CURRENT_BOOT" ]; then
    REPLACEMENT="no"
    report "replacement" "OK" "same boot_id $CURRENT_BOOT — no replacement since last run"
  else
    REPLACEMENT="unknown"
    report "replacement" "OK" "state file unreadable, falling back to per-component checks (boot $CURRENT_BOOT)"
  fi
else
  REPLACEMENT="unknown"
  report "replacement" "OK" "no state file yet (first run); per-component checks decide what is missing (boot $CURRENT_BOOT)"
fi

# ------------------------------------------------------- 2. GUI tools ------
# pkg | expected version (dpkg-query) | deb file in DEBS_DIR — install order
# matters, it follows the dependency chain: libxtst6 BEFORE libxdo3
# (libxdo3 depends on libxtst6 — the old order installed libxdo3 first
# and dpkg left it unconfigured, 11 Dec 2026), libxdo3 before xdotool,
# xbitmaps before xterm.
GUI_PKGS=(
  "libxtst6|2:1.2.3-1.1ubuntu0.1|libxtst6_1.2.3-1.1ubuntu0.1_amd64.deb"
  "libxdo3|1:3.20160805.1-5build1|libxdo3_3.20160805.1-5build1_amd64.deb"
  "xbitmaps|1.1.1-2.2|xbitmaps.deb"
  "xclip|0.13-3|xclip_0.13-3_amd64.deb"
  "xdotool|1:3.20160805.1-5build1|xdotool_3.20160805.1-5build1_amd64.deb"
  "xterm|390-1ubuntu3|xterm_390-1ubuntu3_amd64.deb"
)
pkg_ok() {  # pkg_ok <pkg> <expected-version>
  local st ver
  st="$(dpkg-query -W -f='${Status} ${Version}' "$1" 2>/dev/null || echo "missing")"
  ver="$(echo "$st" | awk '{print $NF}')"
  [ "$st" != "missing" ] && echo "$st" | grep -q "install ok installed" \
    && [ "$ver" = "$2" ]
}
MISSING_GUI=()
for spec in "${GUI_PKGS[@]}"; do
  pkg="${spec%%|*}"; rest="${spec#*|}"
  ver="${rest%%|*}"; deb="${rest#*|}"
  if pkg_ok "$pkg" "$ver"; then
    note "gui-tools: $pkg $ver OK"
  else
    MISSING_GUI+=("$pkg|$deb")
    note "gui-tools: $pkg MISSING or wrong version (want $ver)"
  fi
done
if [ "${#MISSING_GUI[@]}" -eq 0 ]; then
  report "gui-tools" "OK" "xdotool/xclip/xterm/libxdo3/libxtst6/xbitmaps all at expected versions"
else
  if [ "$MODE" = "check" ]; then
    report "gui-tools" "FAILED" "missing/wrong: $(printf '%s ' "${MISSING_GUI[@]%%|*}")— run --apply to reinstall from $DEBS_DIR"
  else
    # Install SEQUENTIALLY (parallel dpkg/curl is a known trap: only one
    # file lands, the rest 404/partial). Never apt-get update (apt lock).
    gui_failed=""
    for item in "${MISSING_GUI[@]}"; do
      pkg="${item%%|*}"; deb="${item#*|}"
      if [ ! -f "$DEBS_DIR/$deb" ]; then gui_failed="$gui_failed $pkg(no-deb-file)"; continue; fi
      if [ "$MODE" = "apply" ]; then
        if sudo dpkg -i "$DEBS_DIR/$deb" >>"$LOG_FILE" 2>&1; then
          note "gui-tools: installed $pkg from $deb"
        else
          sudo dpkg --configure -a >>"$LOG_FILE" 2>&1 || true
          note "gui-tools: dpkg -i $deb failed, ran dpkg --configure -a"
        fi
        spec_ver=""; for s in "${GUI_PKGS[@]}"; do [ "${s%%|*}" = "$pkg" ] && spec_ver="$(echo "$s" | cut -d'|' -f2)"; done
        pkg_ok "$pkg" "$spec_ver" || gui_failed="$gui_failed $pkg(still-bad)"
      else
        echo "[would run] sudo dpkg -i $DEBS_DIR/$deb"
      fi
    done
    # Second chance for dependency-order hiccups: one final
    # `dpkg --configure -a` + re-verify of anything still flagged, before
    # declaring it broken. (A package installed before its own dependency
    # is left unconfigured until a later configure pass fixes it.)
    if [ "$MODE" = "apply" ] && [ -n "$gui_failed" ]; then
      sudo dpkg --configure -a >>"$LOG_FILE" 2>&1 || true
      still=""
      for f in $gui_failed; do
        fpkg="${f%%(*}"
        fver=""; for s in "${GUI_PKGS[@]}"; do [ "${s%%|*}" = "$fpkg" ] && fver="$(echo "$s" | cut -d'|' -f2)"; done
        pkg_ok "$fpkg" "$fver" || still="$still $f"
      done
      gui_failed="$still"
    fi
    if [ "$MODE" = "dry-run" ]; then
      report "gui-tools" "OK" "dry-run: would install $(printf '%s ' "${MISSING_GUI[@]%%|*}")"
    elif [ -n "$gui_failed" ]; then
      report "gui-tools" "FAILED" "still broken after install:$gui_failed"
    else
      report "gui-tools" "REPAIRED" "installed $(printf '%s ' "${MISSING_GUI[@]%%|*}")from local .deb cache"
    fi
  fi
fi

# ---------------------------------------------------------- 3. Chrome ------
chrome_ok() { command -v google-chrome >/dev/null 2>&1 || dpkg-query -W -f='${Status}' google-chrome-stable 2>/dev/null | grep -q "install ok installed"; }
CHROME_DEB="$DEBS_DIR/google-chrome-stable_current_amd64.deb"
[ -f "$CHROME_DEB" ] || CHROME_DEB="$CHROME_PROFILES_DIR/google-chrome-stable_current_amd64.deb"
if chrome_ok; then
  report "chrome" "OK" "google-chrome present ($(command -v google-chrome || echo dpkg))"
else
  if [ "$MODE" = "check" ]; then
    report "chrome" "FAILED" "google-chrome MISSING — run --apply to install from local .deb"
  elif [ ! -f "$CHROME_DEB" ]; then
    report "chrome" "FAILED" "google-chrome missing and no .deb in $DEBS_DIR nor $CHROME_PROFILES_DIR"
  else
    if [ "$MODE" = "apply" ]; then
      if sudo dpkg -i "$CHROME_DEB" >>"$LOG_FILE" 2>&1 && chrome_ok; then
        report "chrome" "REPAIRED" "installed google-chrome-stable from $CHROME_DEB"
      else
        sudo dpkg --configure -a >>"$LOG_FILE" 2>&1 || true
        if chrome_ok; then
          report "chrome" "REPAIRED" "installed after dpkg --configure -a"
        else
          report "chrome" "FAILED" "dpkg -i failed (probably unmet deps; do NOT apt-get install -f while apt lock may hold — see README)"
        fi
      fi
    else
      echo "[would run] sudo dpkg -i $CHROME_DEB"
      report "chrome" "OK" "dry-run: would install google-chrome-stable"
    fi
  fi
fi

# ---------------------------------- 3b. extension force-install policy ---
# /etc is ephemeral: the policy that force-installs a browser extension
# (in the author's setup: a wallet extension) is wiped on every VM
# replacement. The launcher recreates it; restore does the same check so
# a headless restore does not leave Chrome without the extension.
# The policy content comes from VMRESTORE_POLICY_JSON (see Configuration);
# no extension ID is hardcoded here. When it is unset, the check only
# verifies the file exists and carries an ExtensionInstallForcelist.
policy_ok() {
  [ -f "$POLICY_FILE" ] || return 1
  if [ -n "$POLICY_JSON" ]; then
    [ "$(cat "$POLICY_FILE" 2>/dev/null)" = "$POLICY_JSON" ]
  else
    grep -q "ExtensionInstallForcelist" "$POLICY_FILE" 2>/dev/null
  fi
}
if policy_ok; then
  report "chrome-policy" "OK" "extension force-install policy present at $POLICY_FILE"
else
  if [ "$MODE" = "check" ]; then
    report "chrome-policy" "FAILED" "extension policy missing at $POLICY_FILE — run --apply to recreate it"
  elif [ "$MODE" = "dry-run" ]; then
    echo "[would run] sudo mkdir -p $(dirname "$POLICY_FILE") && printf '%s' '<policy-json>' | sudo tee $POLICY_FILE"
    report "chrome-policy" "OK" "dry-run: would recreate extension force-install policy"
  elif [ -z "$POLICY_JSON" ]; then
    report "chrome-policy" "FAILED" "policy missing and VMRESTORE_POLICY_JSON is not set — set it to the ExtensionInstallForcelist JSON (see README Configuration)"
  else
    sudo mkdir -p "$(dirname "$POLICY_FILE")" >>"$LOG_FILE" 2>&1
    if printf '%s' "$POLICY_JSON" | sudo tee "$POLICY_FILE" >>"$LOG_FILE" 2>&1 \
       && policy_ok; then
      report "chrome-policy" "REPAIRED" "recreated extension force-install policy at $POLICY_FILE"
    else
      report "chrome-policy" "FAILED" "could not write $POLICY_FILE"
    fi
  fi
fi

# -------------------------------------------- 3c. extension update server --
# Serves extension updates at https://localhost:8443/update.xml (the policy
# above points at it). Not covered by the watchdog; the launcher starts it, and so
# does restore. Old server is killed by pid from its pidfile only — never
# by pkill on a name pattern.
if curl -s --max-time 5 --cacert "$EXT_UPDATE_CA" -o /dev/null https://localhost:8443/update.xml 2>/dev/null; then
  report "ext-update" "OK" "extension update server responds on :8443"
else
  if [ "$MODE" = "check" ]; then
    report "ext-update" "FAILED" "https://localhost:8443/update.xml not responding — run --apply to (re)start it"
  elif [ "$MODE" = "dry-run" ]; then
    echo "[would run] node $EXT_UPDATE_JS (setsid nohup, pidfile $EXT_UPDATE_PID)"
    report "ext-update" "OK" "dry-run: would (re)start extension update server"
  elif [ "$SKIP_RUNTIME" = "1" ]; then
    report "ext-update" "SKIPPED" "SKIP_RUNTIME=1 (tests)"
  elif [ ! -f "$EXT_UPDATE_JS" ]; then
    report "ext-update" "FAILED" "server script missing: $EXT_UPDATE_JS"
  else
    # Kill by pidfile ONLY after verifying the pid still belongs to the
    # ext-update server: a stale pidfile (VM replaced, pid reused) once
    # pointed at the restore run itself and killed it (2026-12-16).
    if [ -f "$EXT_UPDATE_PID" ]; then
      _epid="$(cat "$EXT_UPDATE_PID" 2>/dev/null)"
      if [ -n "$_epid" ] && [ "$_epid" != "$$" ] && [ "$_epid" != "$PPID" ] \
         && grep -q "ext-update-server" "/proc/$_epid/cmdline" 2>/dev/null; then
        kill "$_epid" 2>/dev/null || true
        sleep 1
      else
        echo "ext-update: stale pidfile (pid ${_epid:-?} is not the server); not killing" >>"$LOG_FILE"
      fi
      rm -f "$EXT_UPDATE_PID"
    fi
    setsid nohup node "$EXT_UPDATE_JS" >>"$LOG_FILE" 2>&1 < /dev/null &
    echo $! > "$EXT_UPDATE_PID"
    sleep 2
    if curl -s --max-time 5 --cacert "$EXT_UPDATE_CA" -o /dev/null https://localhost:8443/update.xml 2>/dev/null; then
      report "ext-update" "REPAIRED" "extension update server (re)started on :8443"
    else
      report "ext-update" "FAILED" "server started but :8443 still not responding"
    fi
  fi
fi

# ------------------------------------------------------ 4. egress CA -------
# Fingerprint of the PEM on disk (the CURRENT CA after a VM replacement).
pem_fp() { openssl x509 -in "$CA_PEM" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }
# Fingerprint of the cert in the NSS DB. MUST run in a subshell with
# `export HOME=$CHROME_HOME` first: the `HOME=... certutil` prefix form
# FAILS because the shell expands $HOME before the env assignment applies.
nss_fp() {
  ( export HOME="$CHROME_HOME"
    certutil -L -d "sql:$NSSDB" -n "$CA_NICKNAME" -a 2>/dev/null \
      | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 )
}
if [ -z "$CA_PEM" ] || [ -z "$CA_NICKNAME" ]; then
  report "ca-egress" "SKIPPED" "VMRESTORE_CA_PEM and VMRESTORE_CA_NICKNAME are not set — set both to enable the CA check (see README Configuration)"
else
PEM_FP="$(pem_fp)"
NSS_FP="$(nss_fp)"
if [ -z "$PEM_FP" ]; then
  report "ca-egress" "FAILED" "cannot read $CA_PEM (file missing?)"
elif [ -z "$NSS_FP" ]; then
  if [ "$MODE" = "check" ]; then
    report "ca-egress" "FAILED" "'$CA_NICKNAME' NOT in NSS DB $NSSDB (PEM fp $PEM_FP)"
  else
    if [ "$MODE" = "apply" ]; then
      ( export HOME="$CHROME_HOME"
        certutil -A -d "sql:$NSSDB" -n "$CA_NICKNAME" -t "CT,C,c" -i "$CA_PEM" >>"$LOG_FILE" 2>&1 )
      NSS_FP="$(nss_fp)"
      [ "$NSS_FP" = "$PEM_FP" ] \
        && report "ca-egress" "REPAIRED" "imported '$CA_NICKNAME' into NSS DB (fp $PEM_FP)" \
        || report "ca-egress" "FAILED" "import ran but fingerprint still does not match PEM"
    else
      echo "[would run] certutil -A -d sql:$NSSDB -n '$CA_NICKNAME' -t CT,C,c -i $CA_PEM"
      report "ca-egress" "OK" "dry-run: would import missing CA into NSS DB"
    fi
  fi
elif [ "$NSS_FP" = "$PEM_FP" ]; then
  report "ca-egress" "OK" "NSS DB matches current PEM (fp $PEM_FP)"
else
  if [ "$MODE" = "check" ]; then
    report "ca-egress" "FAILED" "MISMATCH: NSS fp $NSS_FP vs current PEM fp $PEM_FP — Chrome would show cert errors"
  else
    if [ "$MODE" = "apply" ]; then
      ( export HOME="$CHROME_HOME"
        certutil -D -d "sql:$NSSDB" -n "$CA_NICKNAME" >>"$LOG_FILE" 2>&1 || true
        certutil -A -d "sql:$NSSDB" -n "$CA_NICKNAME" -t "CT,C,c" -i "$CA_PEM" >>"$LOG_FILE" 2>&1 )
      NSS_FP="$(nss_fp)"
      [ "$NSS_FP" = "$PEM_FP" ] \
        && report "ca-egress" "REPAIRED" "deleted stale CA, imported current one (fp $PEM_FP)" \
        || report "ca-egress" "FAILED" "re-import ran but fingerprint still $NSS_FP, want $PEM_FP"
    else
      echo "[would run] certutil -D -d sql:$NSSDB -n '$CA_NICKNAME' && certutil -A -d sql:$NSSDB -n '$CA_NICKNAME' -t CT,C,c -i $CA_PEM"
      report "ca-egress" "OK" "dry-run: would delete stale CA and import current one"
    fi
  fi
fi
fi

# ------------------------------------------- 5. runtime (watchdog owns) ---
if [ "$SKIP_RUNTIME" = "1" ]; then
  report "runtime" "SKIPPED" "SKIP_RUNTIME=1 (tests): watchdog/tunnel/Chrome launch not run"
else
  if [ "$MODE" = "apply" ]; then
    if [ -x "$WATCHDOG" ]; then
      log "invoking watchdog $WATCHDOG (owns Xvnc/proxy/tunnel/terminals)"
      "$WATCHDOG" >>"$LOG_FILE" 2>&1 || log "watchdog exited non-zero (see its own log)"
    else
      report "runtime" "FAILED" "watchdog missing/not executable: $WATCHDOG"
    fi
  fi
  # Verify afterwards (read-only in every mode).
  if [ "$MODE" != "apply" ] || [ -x "$WATCHDOG" ]; then
    xvnc_ok=0; ss -tln 2>/dev/null | grep -q ":$LOCAL_VNC_PORT" && xvnc_ok=1
    proxy_ok=0; [ "$(curl -s --max-time 8 -x "http://127.0.0.1:$PROXY_PORT" -o /dev/null -w '%{http_code}' https://example.com 2>/dev/null)" = "200" ] && proxy_ok=1
    # Tunnel (OPTIONAL, off by default): verify against the VPS LISTENER,
    # never just the local process. No VPS configured (VMRESTORE_VPS_HOST
    # empty) => VM-only mode, the check is skipped, never guessed. VPS
    # host set but user/port missing => misconfigured, say so clearly.
    tunnel="unknown"
    if [ -z "$VPS_HOST" ]; then
      tunnel="skipped-no-vps-host"
    elif [ -z "$VPS_USER" ] || [ -z "$TUNNEL_REMOTE_PORT" ]; then
      tunnel="misconfigured"
    elif [ "$MODE" = "check" ] || [ "$MODE" = "apply" ]; then
      # timeout wrapper: ConnectTimeout does NOT bound the ProxyCommand
      # nc CONNECT, which can hang for minutes while egress flaps
      # (observed 2026-12-13: verify ssh hung 7+ min). rc 124 = timed
      # out reaching VPS = egress unknown, never "stale".
      timeout 35 ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=12 -o StrictHostKeyChecking=accept-new \
        -o ProxyCommand="nc -X connect -x 127.0.0.1:$PROXY_PORT %h %p" \
        "$VPS_USER@$VPS_HOST" "ss -tln | grep -q \":$TUNNEL_REMOTE_PORT\"" 2>/dev/null
      rc=$?
      case "$rc" in
        0) tunnel="ok" ;;
        255|124) tunnel="unknown-egress-down" ;;
        *) tunnel="stale-no-listener" ;;
      esac
    fi
    tunnel_ok=0
    [ "$tunnel" = "ok" ] && tunnel_ok=1
    [ "$tunnel" = "skipped-no-vps-host" ] && tunnel_ok=1
    if [ "$xvnc_ok" = "1" ] && [ "$proxy_ok" = "1" ] && [ "$tunnel_ok" = "1" ]; then
      detail="Xvnc :$LOCAL_VNC_PORT up, proxy :$PROXY_PORT returns 200, VPS listener :$TUNNEL_REMOTE_PORT up"
      [ "$tunnel" = "skipped-no-vps-host" ] && detail="Xvnc :$LOCAL_VNC_PORT up, proxy :$PROXY_PORT returns 200; tunnel check skipped (VMRESTORE_VPS_HOST not set — set it to verify the reverse tunnel)"
      report "runtime" "OK" "$detail"
    elif [ "$MODE" = "check" ]; then
      detail="Xvnc=$xvnc_ok proxy=$proxy_ok tunnel=$tunnel — run --apply (watchdog restarts these)"
      [ "$tunnel" = "skipped-no-vps-host" ] && detail="$detail (tunnel check skipped: VMRESTORE_VPS_HOST not set)"
      [ "$tunnel" = "misconfigured" ] && detail="$detail (VPS tunnel misconfigured: set VMRESTORE_VPS_USER and VMRESTORE_TUNNEL_PORT along with VMRESTORE_VPS_HOST)"
      report "runtime" "FAILED" "$detail"
    elif [ "$MODE" = "dry-run" ]; then
      report "runtime" "OK" "dry-run: would invoke watchdog; now Xvnc=$xvnc_ok proxy=$proxy_ok tunnel=$tunnel"
    else
      if [ "$tunnel" = "unknown-egress-down" ]; then
        report "runtime" "FAILED" "Xvnc=$xvnc_ok proxy=$proxy_ok tunnel=UNKNOWN (cannot reach VPS — egress down; tunnel left alone per rule)"
      else
        detail="after watchdog: Xvnc=$xvnc_ok proxy=$proxy_ok tunnel=$tunnel — see watchdog log"
        [ "$tunnel" = "misconfigured" ] && detail="$detail (VPS tunnel misconfigured: set VMRESTORE_VPS_USER and VMRESTORE_TUNNEL_PORT along with VMRESTORE_VPS_HOST)"
        report "runtime" "FAILED" "$detail"
      fi
    fi
  fi
fi

# ------------------------------------------------- 6. Chrome CDP launch ---
if [ "$SKIP_RUNTIME" = "1" ]; then
  report "chrome-cdp" "SKIPPED" "SKIP_RUNTIME=1 (tests)"
else
  cdp_ok=0
  curl -s --max-time 5 "http://127.0.0.1:$CDP_PORT/json/version" >/dev/null 2>&1 && cdp_ok=1
  if [ "$cdp_ok" = "1" ]; then
    report "chrome-cdp" "OK" "CDP :$CDP_PORT responds"
  elif [ "$MODE" = "check" ]; then
    report "chrome-cdp" "FAILED" "CDP :$CDP_PORT silent — run --apply to launch Chrome with --remote-debugging-port"
  elif [ "$MODE" = "dry-run" ]; then
    report "chrome-cdp" "OK" "dry-run: would launch Chrome with --remote-debugging-port=$CDP_PORT"
  else
    # Never launch blindly if OUR Chrome profile is already running
    # without the flag: the profile is a singleton, a second launch just
    # forwards to the running instance and CDP stays dead; killing it
    # would drop live sessions, so that needs a human decision.
    # The guard is scoped to OUR user-data-dir (plus our DevToolsActivePort
    # file) — NOT any chrome process. Other agents' headless Chromes on
    # other ports/profiles must not block our launch (false-positive
    # 12 + 14 Dec 2026: foreign Chrome on :9334/:9335 was mistaken for
    # ours and CDP :9333 was never relaunched after VM replacement).
    # Real Chrome processes only: filter pgrep output to lines whose
    # argv0 basename is a Chrome binary. Without this, the guard's own
    # grep pipeline matches itself (its cmdline contains the literal
    # --user-data-dir=...chrome-user string) and the guard blocks every
    # relaunch forever (14 Dec 2026 08:19, run after the 04:16 fix).
    chrome_procs() {
      pgrep -af 'chrom[e]' 2>/dev/null | awk '{cmd=$2; n=split(cmd,parts,"/"); b=parts[n]; if (b=="google-chrome" || b=="google-chrome-stable" || b=="chrome" || b=="chromium" || b=="chromium-browser") print}'
    }
    our_chrome_blocking() {
      if chrome_procs | grep -F -- "--user-data-dir=$CHROME_USER_DATA_DIR" >/dev/null 2>&1; then
        return 0
      fi
      local dap="$CHROME_USER_DATA_DIR/DevToolsActivePort" dap_port=""
      if [ -f "$dap" ]; then
        dap_port="$(head -1 "$dap" 2>/dev/null)"
        [ "$dap_port" = "$CDP_PORT" ] && return 0
      fi
      return 1
    }
    if our_chrome_blocking; then
      report "chrome-cdp" "FAILED" "our Chrome profile ($CHROME_USER_DATA_DIR) appears to run but CDP :$CDP_PORT is silent (launched without --remote-debugging-port, or wedged) — stop it manually, then re-run --apply"
    else
      if [ -n "$(chrome_procs)" ]; then
        log "foreign Chrome process(es) present (other profiles/ports) — ignored; launching our Chrome on CDP :$CDP_PORT"
      fi
      # Same flags as open-profile.sh: HOME=chrome-home (its NSS DB holds
      # the egress CA), --no-sandbox, --proxy-server 127.0.0.1:8888, the
      # real user-data-dir + profile. The launcher takes the profile number
      # then extra args, so it gets "1 --remote-debugging-port=...".
      # TRAP: a Chrome launched WITHOUT --remote-debugging-port runs fine
      # but CDP is dead — that is why the check above refuses to kill it
      # and asks a human instead.
      if [ -x "$CHROME_LAUNCHER" ]; then
        log "launching Chrome via $CHROME_LAUNCHER"
        setsid nohup env DISPLAY=:1 "$CHROME_LAUNCHER" 1 \
          --remote-debugging-port="$CDP_PORT" about:blank \
          >>"$LOG_FILE" 2>&1 < /dev/null &
      else
        log "launching google-chrome --remote-debugging-port=$CDP_PORT (no launcher found)"
        setsid nohup env DISPLAY=:1 HOME="$CHROME_HOME" google-chrome --no-sandbox \
          --disable-gpu --disable-dev-shm-usage \
          --user-data-dir="$CHROME_USER_DATA_DIR" --profile-directory="$CHROME_PROFILE" \
          --proxy-server="http://127.0.0.1:$PROXY_PORT" \
          --proxy-bypass-list="localhost,127.0.0.1" \
          --remote-debugging-port="$CDP_PORT" --remote-debugging-address=127.0.0.1 \
          --no-first-run --no-default-browser-check about:blank \
          >>"$LOG_FILE" 2>&1 < /dev/null &
      fi
      sleep 8
      if curl -s --max-time 5 "http://127.0.0.1:$CDP_PORT/json/version" >/dev/null 2>&1; then
        report "chrome-cdp" "REPAIRED" "Chrome launched, CDP :$CDP_PORT now responds"
      else
        report "chrome-cdp" "FAILED" "Chrome launched but CDP :$CDP_PORT still silent after 8s"
      fi
    fi
  fi
fi

# ------------------------------------------------------- 7. state + report -
if [ "$MODE" = "apply" ]; then
  { echo "boot_id=$CURRENT_BOOT"; echo "last_run=$(date -Iseconds)"; echo "mode=apply"; } > "$STATE_FILE" 2>/dev/null \
    && note "state: recorded boot_id $CURRENT_BOOT in $STATE_FILE" \
    || note "state: WARNING could not write $STATE_FILE"
fi

echo "================ vm-restore [$MODE] ================"
printf '%-12s %-9s %s\n' "COMPONENT" "STATUS" "DETAIL"
for line in "${SUMMARY[@]}"; do
  IFS='|' read -r c s d <<< "$line"
  printf '%-12s %-9s %s\n' "$c" "$s" "$d"
done
echo "======================================================"
if [ "$FAILED" = "1" ]; then
  echo "RESULT: FAILED — one or more components need attention (see above)"
  exit 1
fi
echo "RESULT: OK"
exit 0
