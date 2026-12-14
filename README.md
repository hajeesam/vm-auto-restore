<p align="center">
  <img src="docs/assets/hero.svg" alt="VM Auto-Restore — the platform replaced the VM again, the machine puts itself back together" width="100%">
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green.svg" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/bash-5.x-blue.svg" alt="Bash 5.x">
  <img src="https://img.shields.io/badge/dependencies-bash%20%2B%20coreutils-brightgreen.svg" alt="Dependencies: bash + coreutils">
  <img src="https://img.shields.io/badge/platform-linux-lightgrey.svg" alt="Platform: Linux">
</p>

# The platform replaced the VM again. The machine puts itself back together.

**VM Auto-Restore automatically restores a Linux desktop VM after the
platform recycles it** — reinstall what is missing, re-import the rotated
egress CA, and verify every piece. No more manual repeat of the same
recovery steps after every replacement.

```
● 09:07 — platform replaces the VM (again)
│
● Xvnc dead · xdotool gone · Chrome gone · CA fingerprint rotated
│
● ./vm-restore.sh --apply
│   reinstall GUI tools from local .debs  → OK
│   reinstall Chrome                      → OK
│   re-import rotated CA into NSS DB      → OK
│   watchdog restarts VNC / proxy / tunnel → OK
│   launch Chrome with CDP :9333          → OK
│
✓ --check: all components OK. Back to work.
```

**Detect the replacement. Restore only what is missing. Verify everything.**

---

## The problem, in detail

Some cloud platforms recycle virtual machines without warning — a new
machine, a fresh disk, the same hostname. Everything installed by hand
after the last boot is gone. If your workflow depends on a GUI desktop
(VNC), a browser with a debugging port, and an egress proxy with a
rotating CA, every replacement means the same manual recovery checklist,
done from memory, under time pressure — and every step has a trap.

What breaks on this machine, every single time:

| What breaks | Symptom |
|---|---|
| Xvnc, GUI tools (xdotool/xclip/xterm) | gone; no display, no automation |
| google-chrome | gone (no CDP :9333) |
| Egress CA | new fingerprint every replacement; Chrome shows cert errors until re-imported |
| Browser extension force-install policy (`/etc/.../okx.json`) | `/etc` is ephemeral — wiped |
| Extension update server (:8443) | down; extensions cannot install/update |
| Local proxy :8888 + reverse tunnel to the VPS | dead processes |

### Live evidence

11 Dec 2026, two replacements in one morning:

- **~09:07 WITA** — VM replaced (boot `6d90fe6f-…`). At 11:29 (uptime
  2:21): GUI tools present, Xvnc :5901 and proxy :8888 up, VPS listener
  up — but google-chrome **missing**, the extension policy **missing**,
  the ext-update server **down**, and the NSS DB still held the **stale
  CA** (`0A:4D:21:FA:…`) while the current PEM was `AC:3B:B6:F7:…`.
- **~11:41 WITA** — the VM was replaced **again while this tool was
  being verified** (new boot `a1a479f9-…`, uptime 1 minute). The
  `--check` run caught it live: now even the GUI tools were gone and
  the CA had rotated **again** (`64:5B:37:C3:…`). The tool's own test
  suite failed one live assertion — not because the tool was wrong, but
  because the machine under it had just been swapped. That is the
  problem, in one incident.

Memory was tight both times (752 MB available / 8 GB) but `dmesg` showed
**no OOM** since boot and `oomKills 0` — the cause is platform
recycling, not current job overload (heavy compute already moved to a
separate VPS). So this tool is about **automatic recovery, not load
reduction**.

---

## How it works

```mermaid
flowchart TD
    A["Boot / cron"] --> B["vm-restore.sh --check"]
    B --> C{"boot_id changed?"}
    C -->|Yes| D["Replacement detected"]
    C -->|No| E["Check every component directly"]
    D --> F["Reinstall missing .debs (local cache, sequential)"]
    E --> F
    F --> G["Install Chrome from local .deb if missing"]
    G --> H["Recreate extension policy if /etc was wiped"]
    H --> I["Restart ext-update server :8443 if silent"]
    I --> J{"CA fingerprint PEM vs NSS DB"}
    J -->|Mismatch| K["certutil -D stale + -A current, re-verify"]
    J -->|Match| L["Invoke liveview-watchdog.sh once"]
    K --> L
    L --> M["Verify: VNC :5901 · proxy :8888 → 200 · VPS listener · CDP :9333"]
    M --> N["Per-component report: OK / REPAIRED / FAILED / SKIPPED"]
```

```mermaid
sequenceDiagram
    participant R as vm-restore
    participant VM as Fresh VM
    participant W as liveview-watchdog
    participant VPS as VPS
    R->>VM: read boot_id, compare with marker
    R->>VM: dpkg-query each GUI tool (exact versions)
    R->>VM: sudo dpkg -i only the missing .debs
    R->>VM: openssl fingerprint vs NSS DB
    alt CA mismatch
        R->>VM: certutil -D stale, -A current, re-verify
    end
    R->>W: invoke once (Xvnc / proxy / tunnel / terminals)
    R->>VPS: check tunnel listener on the VPS itself (optional, off by default)
    R->>VM: launch Chrome --remote-debugging-port=9333 if silent
    R->>R: report per component, exit 0 only if all OK
```

`vm-restore.sh --check | --dry-run | --apply`

1. **Replacement detection** — compares `boot_id` from
   `/proc/sys/kernel/random/boot_id` with the marker in
   `~/.vm-restore-state` (written by a previous `--apply`). A change
   means the VM was replaced. Every component is also checked directly,
   so a run never reinstalls when nothing is missing.
2. **GUI tools** — checks each package with `dpkg-query` (exact versions:
   xdotool/libxdo3 `3.20160805.1-5build1`, xclip `0.13-3`, xterm
   `390-1ubuntu3` + xbitmaps `1.1.1-2.2`, libxtst6 `1.2.3-1.1ubuntu0.1`).
   Only the missing ones are installed with `sudo dpkg -i` from the local
   `.deb` cache, **sequentially**, in dependency order: libxtst6 before
   libxdo3 (libxdo3 depends on it — installing it first leaves it
   unconfigured), libxdo3 before xdotool, xbitmaps before xterm. After the
   loop, one final `dpkg --configure -a` + re-verify runs before anything
   is declared still broken.
3. **Chrome** — installs `google-chrome-stable` from the local .deb
   (first `~/workspace/debs/`, fallback `~/chrome-profiles/`) if the
   binary is missing.
4. **Extension policy** — recreates the Chrome force-install policy
   (`/etc/opt/chrome/policies/managed/*.json`) if `/etc` was wiped. The
   content comes from `VMRESTORE_POLICY_JSON` (see Configuration); the
   example in this README uses a wallet extension, but any
   `ExtensionInstallForcelist` JSON works.
5. **Extension update server** — (re)starts the Node server on :8443 if
   `https://localhost:8443/update.xml` does not respond. The old server is
   killed by pid from its pidfile only.
6. **Egress CA** — compares the SHA-256 fingerprint of the CA PEM file
   (`VMRESTORE_CA_PEM`) with the `VMRESTORE_CA_NICKNAME` entry in the NSS
   DB (`~/.pki/nssdb` under the Chrome home). On mismatch: `certutil -D`
   the stale entry, `certutil -A` the current one, then re-verifies the
   fingerprint matches. If the two variables are unset, this step reports
   SKIPPED with a clear message instead of guessing.
7. **Runtime (watchdog owns it)** — invokes `liveview-watchdog.sh` once,
   then verifies: Xvnc :5901 listening and proxy :8888 returns 200. If
   a VPS is configured (`VMRESTORE_VPS_HOST` set), it also verifies the
   reverse-tunnel listener on the VPS itself — checked on the VPS, not
   just the local ssh process; otherwise that check is skipped
   (VM-only mode).
8. **Chrome CDP** — if `:9333/json/version` is silent, launches Chrome
   via `open-profile.sh` (profile 1, `--remote-debugging-port=9333`) or,
   if the launcher is absent, directly with the same flags
   (`HOME=chrome-home`, `--no-sandbox`, `--proxy-server=127.0.0.1:8888`,
   `--user-data-dir=…/chrome-user`). If a Chrome process already runs
   without the flag, it is NOT killed — that needs a human decision.
9. **Report** — a per-component table (`OK / REPAIRED / FAILED /
   SKIPPED`) and exit `0` only when nothing failed. `--check` exits `1`
   when anything needs repair.

Real `--check` output on a freshly replaced VM:

```
COMPONENT    STATUS    DETAIL
replacement  OK        no state file yet (first run); per-component checks decide what is missing
gui-tools    FAILED    missing/wrong: libxdo3 libxtst6 xbitmaps xclip xdotool xterm
chrome       FAILED    google-chrome MISSING — run --apply to install from local .deb
chrome-policy FAILED   OKX policy missing at /etc/opt/chrome/policies/managed/okx.json
ext-update   FAILED    https://localhost:8443/update.xml not responding
ca-egress    FAILED    MISMATCH: NSS fp 0A:4D:21:FA:… vs current PEM fp 64:5B:37:C3:…
runtime      FAILED    Xvnc=0 proxy=0 tunnel=skipped-no-vps-host (tunnel check skipped: VMRESTORE_VPS_HOST not set)
chrome-cdp   FAILED    CDP :9333 silent
RESULT: FAILED — one or more components need attention
```

---

## Division of labor with the watchdog

`~/workspace/liveview-watchdog.sh` already auto-restarts Xvnc, the local
proxy, the reverse tunnel, and Terminal 1/2 every few minutes. This tool
does **not** duplicate any of that:

| Owner | Owns |
|---|---|
| **vm-restore** (this tool) | replacement detection, .deb reinstalls, CA re-import, Chrome install + CDP launch, extension policy, ext-update server, final verification |
| **liveview-watchdog** | restarting Xvnc / proxy / tunnel / terminals when they die mid-boot |

In `--apply` mode restore invokes the watchdog once and verifies the
results. In `--check` / `--dry-run` it never invokes the watchdog and
changes nothing.

---

## Quickstart

```bash
git clone https://github.com/hajeesam/vm-auto-restore.git
cd vm-auto-restore
```

### Step 0: Configure it for YOUR machine (required)

This tool is **VM-only by default**. There are no defaults for
infrastructure that identifies your setup — the tool refuses to guess
and says so clearly instead. Copy this block, fill in your own values,
and use it as the prefix for every run below (and for any cron job —
the tool itself installs none):

```bash
export VMRESTORE_CA_PEM="/etc/ssl/certs/your-egress-ca.pem"  # your MITM/egress CA file (no default)
export VMRESTORE_CA_NICKNAME="Your Egress CA"                # its nickname in the NSS DB (no default)
export VMRESTORE_POLICY_JSON='{"ExtensionInstallForcelist":["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa;https://localhost:8443/update.xml"]}'
# ^ your Chrome force-install policy JSON (no default; any ExtensionInstallForcelist works)
```

With these unset, the CA check reports SKIPPED and names the missing
variables, and recreating the extension policy fails with a clear
message. Nothing silently falls back to somebody else's server.

```bash
# Optional — reverse-tunnel check to your own VPS. OFF by default: the
# tool never touches a VPS unless you set all three of these.
# export VMRESTORE_VPS_HOST="your-vps.example.com"
# export VMRESTORE_VPS_USER="your-ssh-user"
# export VMRESTORE_TUNNEL_PORT="<tunnel-port-on-your-vps>"
```

### Path 1: Report only — safe anytime, changes nothing

```bash
./vm-restore.sh --check
```

### Path 2: Show what `--apply` would do, without doing it

```bash
./vm-restore.sh --dry-run
```

### Path 3: Do it (idempotent; a healthy VM is a no-op except reporting)

```bash
./vm-restore.sh --apply
```

Suggested cron (proposed, NOT installed): run `--check` on boot and
every 15 minutes; if it exits non-zero, run `--apply` — each invocation
with the same `VMRESTORE_*` exports above. The exact cron lines are the
operator's call — the tool itself installs nothing.

---

## Safety rules and traps (each learned the hard way)

- **Never `pkill -f` with a pattern that can match this shell's own
  command line.** Bracket tricks (`Xvn[c]`, `google-chrom[e]`) or
  pid-from-`ss`/pidfile. A plain `pkill -f local-proxy.js` once killed
  the shell running it.
- **Never wait on `apt-get update`.** The apt lock can hold for many
  minutes after a VM replacement. Install only from the local .deb
  cache, sequentially — parallel `curl`/`dpkg` lands only one file.
- **certutil needs `export HOME=…` in a subshell first.** The
  `HOME=… certutil …` prefix form FAILS: the shell expands `$HOME`
  before the env assignment applies, so certutil opens the wrong DB
  read-only. Never use `~` after HOME is exported in that shell.
- **Proxy password comes from the current env at runtime only.** It is
  never written to a log or a file by this script.
- **Tunnel verdict comes from the VPS listener.** Exit `255` (cannot
  reach VPS) means egress is down — leave the tunnel alone. Only exit
  `1` (reachable, no listener) means stale. A live-looking local `ssh`
  process proves nothing.
- **Never kill another agent's processes.** The proxy is killed by pid
  from `ss` (watchdog's job); the ext-update server by pid from its
  pidfile.
- **A Chrome running without `--remote-debugging-port` is left alone.**
  Killing it would drop live sessions; a human decides.

## What it cannot fix

- It cannot stop the platform recycling the VM. It only makes each
  replacement cheap and automatic.
- It cannot fix memory pressure. If the VM is replaced because of OOM
  rather than platform recycling, the underlying load still needs
  addressing (heavy compute already moved to a separate VPS).
- It cannot fix a dead egress proxy or a down VPS — those are reported
  as FAILED/UNKNOWN, not papered over.
- It does not touch browser profiles, wallets, or tokens.

## Configuration (adapting it to your own VM)

All environment-specific values are `VMRESTORE_*` variables at the top
of `vm-restore.sh` (which is also how the tests inject mocks). The
generic core — boot-id detection, version-checked .deb reinstall, CA
fingerprint compare-and-reimport, CDP launch + verify — needs only
these values changed:

| Variable | Required? | What it is |
|---|---|---|
| `VMRESTORE_VPS_HOST` | Optional — default empty | Your VPS / jump host. Only set it to enable the tunnel check; without it the tool is VM-only and the check is SKIPPED, never guessed. |
| `VMRESTORE_VPS_USER` | Optional — default empty | SSH user on that host. Required only when `VMRESTORE_VPS_HOST` is set. |
| `VMRESTORE_TUNNEL_PORT` | Optional — default empty | Tunnel port on the VPS. Required only when `VMRESTORE_VPS_HOST` is set; a half-configured tunnel reports misconfigured and names the missing variable. |
| `VMRESTORE_UPSTREAM_HOST` / `VMRESTORE_UPSTREAM_PORT` | No (reserved) | Your egress proxy upstream. No default; currently used by the watchdog's proxy rebuild, not by restore itself. |
| `VMRESTORE_CA_PEM` / `VMRESTORE_CA_NICKNAME` | Yes, for the CA check | Your MITM/egress CA certificate file and its nickname in the NSS DB. No defaults — without both, the CA step is SKIPPED with a clear message. |
| `VMRESTORE_POLICY_JSON` | Yes, to recreate the policy | Your Chrome `ExtensionInstallForcelist` JSON. No default and no extension ID is hardcoded anywhere in the script. |
| `VMRESTORE_DEBS_DIR` | No (default `~/workspace/debs`) | Local `.deb` cache directory. |
| `VMRESTORE_CHROME_HOME` / `VMRESTORE_CHROME_PROFILES_DIR` | No (defaults under `$HOME`) | Chrome home / profiles directories. |
| `VMRESTORE_WATCHDOG` | No (default `~/workspace/liveview-watchdog.sh`) | Path to the watchdog script that owns VNC/proxy/tunnel restarts. |
| `VMRESTORE_VNC_PORT` / `VMRESTORE_PROXY_PORT` / `VMRESTORE_CDP_PORT` | No (defaults `5901` / `8888` / `9333`) | Ports for VNC, the local proxy, and Chrome CDP. |

A scheduled run must export the same variables — put the `export`
block from Quickstart Step 0 in front of the script invocation in your
cron job or systemd unit, not in the repository.

## Files

| File | What it does |
|---|---|
| `vm-restore.sh` | The whole tool: detection, reinstalls, CA, policy, ext-update, watchdog call, CDP, report. |
| `test-vm-restore.sh` | Live read-only tests + mocked `--apply` scenarios. |
| `docs/assets/hero.svg` | The banner at the top of this README. |

## Tests

```bash
bash test-vm-restore.sh   # 74 checks, 0 failures (14 Dec 2026)
```

- **Part A (live, read-only):** `--check`/`--dry-run` on the real VM
  with the infrastructure variables unset; asserts the report format,
  that every verdict is valid, that the exit code matches whether
  anything FAILED, that the CA + tunnel checks SKIP with a clear message
  naming the variable, that nothing changed (no state file, no log,
  .deb dir untouched), and that no author infrastructure (VPS/upstream
  IP) appears in the committed files. Never runs `--apply` on the live
  VM, and never asserts a frozen live fact — the platform replaced the
  VM *during* verification once and flipped the live truth under the
  test, so the test documents that instead of pretending live truth is
  frozen.
- **Part B (mocked):** `--apply`/`--check`/`--dry-run` against fixtures
  with stubbed binaries (`dpkg-query`, `sudo`, `dpkg`, `certutil`,
  `openssl`, `curl`, `ssh`, `pgrep`) covering: healthy VM = no-op;
  missing xdotool = install only that deb; CA mismatch = delete +
  re-import, fingerprints match after; missing Chrome = install Chrome
  deb; old boot_id = replacement detected and state updated; `--check`
  on a broken fixture = exit 1, zero sudo calls, state/log untouched;
  CA variables unset = CA check SKIPPED, no certutil calls; VPS host
  unset = tunnel check skipped and no ssh call at all; VPS host set =
  tunnel verified via ssh to that host; VPS host set but user/port
  missing = misconfigured, named clearly, no ssh call; `--dry-run`
  shows the repair plan and makes no sudo calls; install order respects
  the dependency chain (libxtst6 before libxdo3). Mocked runs use a sanitized PATH
  that mirrors `/usr/bin` without the real `google-chrome`, so a test
  never silently passes because the machine it runs on happens to
  have Chrome installed.

---

## CDP guard scoping

The Chrome relaunch guard is scoped to **our own profile**: it blocks relaunch only when a Chrome using our `--user-data-dir` (or our `DevToolsActivePort` naming our CDP port) appears to run without answering CDP — the singleton case where a second launch would just forward to the running instance. Other agents' headless Chromes on other ports/profiles are ignored and logged, never mistaken for ours. (Regression fixed after 12 + 14 Dec 2026, when a foreign Chrome on :9334/:9335 suppressed our :9333 relaunch after VM replacement.) The process scan is additionally filtered to real Chrome binaries by argv0 basename — an unfiltered `pgrep | grep -F -- --user-data-dir=...` pipeline matches its own grep process (whose cmdline contains the search string) and blocks every relaunch; that self-match regression (14 Dec 2026 08:19) is covered by dedicated tests.

## FAQ

**Will it reinstall everything on every run?**
No. Every component is checked first (exact package versions, binary
presence, fingerprint equality, port responses). A healthy VM is a no-op.

**Why not just use `apt-get install`?**
After a replacement the apt lock can hold for many minutes and the
package lists may be empty. The local `.deb` cache is deterministic and
needs no network — that is the whole point after an outage.

**Why does the CA change every replacement?**
The egress proxy's CA is generated per VM. Chrome trusts it only via
the NSS DB, so the DB must be updated to the new fingerprint each time —
comparing fingerprints first is what makes the step safe and idempotent.

**What if the VM is replaced while `--apply` is running?**
Each step re-checks before acting, and the final verification reports
what actually ended up OK. Re-running `--apply` is safe; it repairs
whatever is still missing.

## Applying it (for the operator)

1. Review `vm-restore.sh` (one file, ~23 KB) and run
   `./vm-restore.sh --check` — on a freshly replaced VM it reports
   Chrome, the extension policy, the ext-update server, the CA, and
   usually the GUI tools as FAILED.
2. Run `./vm-restore.sh --dry-run` and confirm the plan matches the
   failures.
3. Run `./vm-restore.sh --apply`, then re-run `--check` — everything
   should be OK. Verify in particular: `google-chrome` exists,
   CDP `:9333/json/version` responds, and the NSS fingerprint equals
   the PEM fingerprint.
4. Decide on the cron (proposal above: `--check` on boot + every
   15 min, `--apply` on non-zero exit) and install it.
5. On the NEXT VM replacement, watch one `--apply` run end-to-end and
   confirm no step needs manual help. If any step fails, report it with
   the log (`restore.log` in this folder) — that is the next iteration.

## License

MIT — see [LICENSE](LICENSE).
