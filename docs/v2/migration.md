# Moving from v1 to v2

Keep v1 as the default. This bridge reads the existing TOML and chooses an engine once per new MCP session. It does not install or replace any launcher, register an MCP server, move user data, start an app, or redirect an open session. An integration must call it behind the existing launchers before these controls affect installed clients. A path to an executable is not proof of native MCP, lock, permission, or tool parity.

## Opt in on a canary

1. Retain the last working v1 release, Python and Node runtimes, engine dependencies, signed helpers, and browser/SSH configuration. Verify that an unchanged existing client still works. Record server names and versions, not passwords, tokens, or actual cookie values.
2. Stage the signed `MacControlLanes.app` alongside v1. Use the passive doctor checks, then verify a deliberate binary self-test and the appropriate gates below. Stage on a disposable canary: the bridge's engine selection is global for a configuration, not a per-lane rollout manifest.
3. Add the optional extensions to `~/.config/mac-control-lanes/config.toml` (or `$MCL_CONFIG_DIR/config.toml`). Keep root `desktop`, root browser `engine`, `allow_foreground`, and other existing root keys outside the new tables. Do not create a `[desktop]` table: v1 uses a root Boolean.

```toml
[v2]
engine = "native"                      # Omit or use "compat" for v1
surface = "compact"                    # Native host accepts "compact"
app_path = "/Applications/MacControlLanes.app" # Optional
rollback_to_v1 = false

[vms.guest]                            # Optional; not a v1 lane
label = "Isolated guest"
backend = "embedded"                   # embedded, tart, lume
transport = "vsock"                     # Default for embedded; Tart and Lume use ssh
cpu_count = 4
memory_mib = 8192
disk_gib = 64
auto_start = false
idle_suspend_minutes = 15              # 0 disables the idle timer
```

The CLI is `MacControlLanes.app/Contents/Helpers/lanesctl`. An absolute `MCL_LANESCTL_BIN` (or `~/…`) is an explicit pin, followed by a configured `v2.app_path` when no environment pin is set. A broken pin goes to v1 rather than silently selecting a different native executable. With no pins, discovery tries `/Applications/MacControlLanes.app` and then the checkout’s `out/dev/bin/lanesctl`. The selected executable must be in a trusted directory; a symlink cannot lead outside its verified root. This is a filesystem check, not signing or runtime verification.

The native plan runs `lanesctl mcp --lane <name> --surface <surface> --engine native`. The explicit engine pins the admission decision; the v1 root browser engine cannot send `lanesctl` back through a compatibility shim. The plan preserves `MCL_CLIENT_ID`, `MCL_STATE_DIR` and `MCL_TOKEN_FILE` when set. These select an already-enrolled client and its local state; the bridge does not read the token, enroll the client or pass through arbitrary secrets.

Exact v1 registration names and argument tokens come from the v1 registry, including custom names and prefixes. The stock SSH names are `peekaboo-<remote>` and `chrome-<remote>-<profile>`, not a new `remote-*` alias. Configured guests get `vm-<id>`; they have no v1 equivalent. VM resources must be positive integers and suspend time nonnegative; host- or image-specific hardware minima are a provider preflight. Keep actual guest disk, identity and enrolled-key paths in private VM manifests, not TOML. The bridge checks separation of its managed `DATA/vms` tree from worker profiles, host Chrome and browser output; adapters must separately verify their enrolled storage and identity.

`doctor_v2_checks` checks the app bundle, whether the CLI is available for a self-test, VM configuration, the optional companion and native messaging manifest, and v1 rollback files. It does not execute `--self-test`, start Chrome, check live grants, or connect over SSH. `ready` means file-level readiness only; `unchecked` does not mean absent. The original `doctor.sh` remains the v1 health check.

**TCC re-onboarding:** Accessibility and Screen Recording grants do not automatically transfer from `Lanes Helper.app` or Peekaboo to `MacControlLanes.app`. Keep their old signed identities and paths intact for rollback. Have the operator grant permissions to the correct new app in System Settings as needed, then verify each grant on the intended desktop or guest. Do not launch prompts during a passive check or assume the grants can be copied. Keep desktop lanes on v1 if native grants or locked-session behavior have not been demonstrated.

## Roll back new sessions

Create the rollback marker in the existing config directory. `mkdir` publishes the switch atomically without modifying `config.toml`:

```sh
mkdir -m 700 "${MCL_CONFIG_DIR:-$HOME/.config/mac-control-lanes}/rollback-to-v1"
```

If the marker already exists, rollback is already active. Setting `rollback_to_v1 = true` in `[v2]` has the same admission effect, and a missing or rejected native binary falls back to v1 before handoff. None of these routes migrates data, changes the active release, restarts a process, or retries an action. Existing sessions retain their engine. New `vm-*` sessions report that no v1 fallback exists; they never substitute the host or another guest. Check new v1 admissions and let healthy native sessions drain. To re-enable native admissions after qualification, remove the marker with `rmdir` and ensure the config flag is false. Keep the legacy release and its dependencies until the rollback window is explicitly retired.

## Jackson and PR #3 acceptance checklist

These are the 58 requirements from `09-jackson-parity-and-migration.md` at baseline `62a3b4694567a821a520c01324743b51a6fa210e`. They are acceptance criteria, not passed tests. Keep an unqualified resource on v1. This bridge covers config/registry planning, the legacy lock directory and identities for local serialized lanes, and a pre-handoff rollback decision. The native runtime still has to prove that it uses the same locks and honors the same policy.

### Config and registrations

| Check | What to preserve or verify |
|---|---|
| C01 | Keep the v1 browser engine, transport and explicit-CDP constraint; root `desktop = true`, background-first `allow_foreground = true`, empty prefix/skips and default repo. Browser-only disables only the local desktop. |
| C02 | Preserve unique `Default`/`Profile N` bindings, exact lane IDs and overrides, labels, accounts, `use` and `summary`. Never infer a rename; `summary` only changes the displayed hint. |
| C03 | Keep the worker schema closed (`label`, `use`, `viewport`), default `1440x900`, persistent isolated profile/output and one live browser per ID. |
| C04 | Keep remote SSH aliases, labels, 1–60 second timeouts (default 10), desktop and profile settings, and optional `profile_details` guidance. Resolve the actual profile and permissions on the remote Mac. |
| C05 | Honor existing roots, `[paths]` and `[client_paths]`, including cache/lock overrides. Keep tolerant v1 lane loading separate from strict install validation; reject duplicate registered names. |
| C06 | Retain installed launcher paths and arguments, native messaging origin, `pair-chrome`, `bootstrap-chrome`, install/update/doctor scripts, `python.sh`, and profile detection. Keep legacy `current/src` entry points usable. |
| C07 | Preserve v1 config/client bytes unless the user opts in, plus private token, lock, cache, backup, helper, runtime, release, dependency, worker, output and companion paths and modes. Don’t copy personal profile data. |
| C08 | Verify established environment overrides for client homes, caches, lock tuning, idle timers, notifications, Chrome executable/data, helper/socket/signing, updater and Python, including the short socket path. Keep private test overrides out of ordinary admission; independently qualify environment compatibility. |
| R01 | Test default and relocated Claude Code, Codex, Gemini CLI, Claude Desktop and Antigravity registrations. Deduplicate resolved paths and don’t create files for uninstalled clients. |
| R02 | Test two T3 Antigravity instances, their sibling `GEMINI.md` files and explicit JSON/TOML/Markdown paths. Don’t assume automatic discovery of other hubs or write global Gemini guidance by default. |
| R03 | Own JSON entries by exact managed command; preserve all other fields/approvals, reject unowned name collisions and keep no-op bytes unchanged. |
| R04 | Replace only the managed Codex TOML block. Preserve markers, outside comments, enabled states, nested env, tool lists and timeouts; fail closed when ownership or parsing is ambiguous. |
| R05 | Replace only the managed `GEMINI.md` block, preserve surrounding prose and reject malformed markers. |
| R06 | Plan all client writes first; use private backups and atomic per-file writes, detect edits since planning and recover safely from interrupted multi-client updates. |

### Locks and MCP lifecycle

| Check | What to preserve or verify |
|---|---|
| L01 | Use the same `flock` inodes from independent processes: `peekaboo.lock`, `chrome-Default.lock`/`chrome-Profile-N.lock` and `apps/app-pid-<pid>.lock`. Never replace/unlink live lock files. |
| L02 | Acquire session → lane → app, release in reverse. Share scoped reads; exclude same-app writes, and take the exclusive lane lock for foreground, unscoped, mismatched and other unsafe operations. Keep serialize-all. |
| L03 | Keep the signed-in browser handshake exclusive until success; share independent calls and fence profile-wide writes, traces, capture and state changes. Ordinary close is session-local; the headless direct engine is separate. |
| L04 | Use one acquisition deadline (default 30 seconds), with lane-specific overrides, bounded backoff and a clear busy error. Verify contention from independent processes in both directions. |
| L05 | Keep newline-framed stdio, JSON-RPC IDs/errors/results, notifications/progress, bidirectional callbacks and lazy warm discovery. Forward real cursors; do not substitute page one. |
| L06 | Keep single-flight lazy start, negotiated initialization, protocol/mode/fingerprint cache scoping and private writes, schema-aware `list_changed`, and generation fences on all pending replies. |
| L07 | Keep idle stop/restart (desktop default 600 seconds), snapshot invalidation, half-close/crash handling and bounded process-group shutdown. EOF is not an explicit browser close. |
| L08 | Lock timeout measures acquisition, not action delivery. Fence a hung writer and report uncertain outcome; release only after the retired owner can no longer act. Require re-observation; never replay a possibly delivered action. |

### Desktop, browser and profiles

| Check | What to preserve or verify |
|---|---|
| D01 | Compare actual Peekaboo observation, AX/input, clipboard, app/window/menu/dialog/Dock/Space, permissions and delegated tool families and sub-actions; include typed results, scoped receipts and `wait_for_user`. Don’t widen delegated authority. |
| D02 | Default background-first: keep ordinary observation and background launches non-activating by default while allowing foreground and clipboard access whenever needed. |
| D03 | Check the pinned Peekaboo process/socket on every lazy start; keep the background launch, settle/pin and on-demand fallback. Don’t open a bare connection to the v1 bridge. Verify Accessibility and Screen Recording separately. |
| D04 | Retain the optional same-UID Electron helper and its newline-JSON/socket contract, AX preparation, and text/key/click semantics with `outcome_unknown` reporting on timed-out AX writes (no artificial target or password-field blocks). |
| D05 | Fall back only after evidence of non-delivery, never from a policy refusal or guessed coordinate conversion. Lost or truncated write results are uncertain, not permission to retry. |
| D06 | Keep stable app/helper identity, signing, Swift/Objective-C fallback and LaunchAgent recovery. Don’t replace a signed working helper with a weaker identity when signing is unavailable. Prove native grants separately. |
| B01 | Preserve Patchright `auto`/`cdp`/`extension` semantics, Playwright extension mode, forced-CDP token independence, profile hints, `vision,pdf,devtools` caps, output isolation and the private short socket path. |
| B02 | Keep one approved, scoped CDP broker per Chrome data root; isolate sessions, targets/descendants and page-scoped state. Keep approval/attach single-flight, revocation and bounded cleanup. A listener does not prove approval. |
| B03 | Keep CDP limits on adopting arbitrary user tabs and never grant `chrome.debugger` via the optional Tab Groups companion. Preserve its stable MV3 ID, native messaging allowlist and opt-in as well as no-companion behavior. |
| B04 | Preserve tab ownership, explicit sharing/release, idle extension detach and transparent reattach. `browser_close` closes owned tabs only, reports partial failure and reconnects on demand. Cold Chrome may still take focus. |
| B05 | Keep sandboxed headless workers with minimal env, no signed-in token, private profile/output and locked-screen operation where verified. Prove one owner per ID and no personal-data or output overlap, including case/Unicode and symlinks. |
| B06 | Verify browser artifacts and diagnostics for the full negotiated inventory, including screenshot/PDF, recording, tracing and video. Keep explicit dead-relay sweeping guarded and background patches pinned and idempotent. |
| P01 | Keep read-only `Local State` discovery, folder ordering, stable unique IDs, explicit mappings/skips and merge-only behavior; honor dry-run, consent and no-auto-profile modes. |
| P02 | Keep skip behavior separate from removal and explicit re-inclusion. Preserve directory-based pairs, live rotation, private atomic `0600` files, non-echoing manual recovery and conservative setup-tab reporting. |
| P03 | Keep `chrome_profile_auth_status` separate from discovery and pairing: read-only SQLite metadata, registry ordering and aliases, graded likelihood and uncertainty; no cookie values, visited URLs, live-login claims or wrong registry on relocation. |

### SSH and human handoff

| Check | What to preserve or verify |
|---|---|
| S01 | Keep a quoted, noninteractive SSH command using the configured alias, no PTY or shared control socket, timeouts and the remote relative launcher path. The remote owns profile policy and locks. |
| S02 | Keep scoped and protocol-aware cache, fast warm `initialize`/first list, background refresh (default 600 seconds), and bounded cold discovery. Don’t label a cold offline result a complete inventory. |
| S03 | Negotiate single-flight before forwarding live calls; keep callbacks, parallel discovery, errors/recovery, cursor and `list_changed` behavior. Distinguish unreachable from broken remotes; no send replay. |
| H01 | Preserve nonblocking challenge/2FA and TCC annotations, original results, label/origin and cooldowns; don’t report notifications that were suppressed or failed. |
| H02 | Detection is advisory and non-blocking: agents may handle logins, 2FA codes, and trusted TCC prompts autonomously or call `wait_for_user` when human input is needed while unrelated work continues. |
| H03 | Keep lock-free, backend-free `wait_for_user`: idle/app/window/permission/file predicates, ~1 Hz observation, 8-second idle and 600-second default timeout (300-second call cap), progress and honest unknown state. |

### Installer, updater and release gates

| Check | What to preserve or verify |
|---|---|
| I01 | Keep v1 prerequisites for rollback and side-effect-free `--dry-run`, with compatible exit statuses. Preview must not write, lock, launch UI or contact remotes. |
| I02 | Preserve `--browser-only`, `--peekaboo-only`, `--no-wait`, `--skip-chrome-bootstrap` and other distinct modes. Browser-only cannot trigger foreground setup or remove an existing helper. |
| I03 | Digest-check pinned artifacts, keep private wrappers/runtime state, locked/patched dependencies and their predecessor, stable signed helper and browser companion. Optional helper failure must be recoverable. |
| I04 | Coordinate both installer and updater, including their distinct locks. The v1 manual install does not have the updater’s post-publication rollback. |
| I05 | Preserve updater opt-out, repo and schedule, bounded noninteractive fetch, immutable staged source, required pre-publication checks and same-SHA artifact reconciliation. |
| I06 | Journal old and new state before atomic publication. Restore old release/dependencies after hard failure, resume interruptions, and don’t promise rollback where there is no predecessor. |
| I07 | Keep v1 doctor exit semantics and mode-specific checks, separating approval, mere listener presence, unavailable Chrome data and optional groups. Verify v2’s additive checks are passive. |
| I08 | Preserve bounded release/dependency/log/output pruning while protecting live and rollback generations regardless of age. Keep v1’s 200 MiB/24 h browser-output limits and no symlink or arbitrary-directory deletion. |
| G01 | Round-trip populated v1 fixtures with custom paths, profiles, existing registrations/approvals, workers and remotes; require zero unexpected byte changes and fail closed on conflicts or concurrent edits. |
| G02 | Differential-test both engines’ negotiated MCP schemas, results, callbacks/progress and positive and negative behavior across every exposed tool/sub-action and cache mode. |
| G03 | Rehearse v1/v1, v1/v2, v2/v1 and v2/v2 ownership and locking; include crash/late-response/no-replay tests and preserve old idle sessions and leases. |
| G04 | Use consented disposable Chrome and desktops to test both transports, group/no-group behavior, isolated workers, both authority modes, locked states and helper grants. Mark synthetic evidence as such. |
| G05 | Verify all four local/remote generation pairings, warm/offline/recovery/cursor behavior and no replay. A warm matching cache should initialize under 1 second and serve the first list under 0.5 seconds. |
| G06 | Inject staging, publication, provisioning and doctor failures. Test offline rollback while old stdio, a browser tab and a worker remain in flight, including a first lazy legacy call after rollback. |
| G07 | Have Jackson or an authorized representative verify real clients, installed names/paths and actual permissions. Report versions, continuity, timings and exceptions; keep any failing resource on v1. |

For production, deploy the v1-default bridge first, stage signed native services without sharing writable caches or activating apps, then canary each resource type before broader admission. A future route manifest must pin the executable generation per session and interlock publication with rollback; one stable path is not enough if old sessions later load shared dependencies. Do not call the migration zero-downtime until G03–G07 demonstrate it.
