# Live staging verification

Run `scripts/v2/live-staging-test.sh` after building on macOS. Pass a marked
build directory as a positional argument (default: `out/dev`). It checks the
bundle signatures and manifest before executing binaries. The summary separates
PASS, SKIP and FAIL; any FAIL exits nonzero. No release keys are needed.

- **Native:** runs the packaged executable self-tests and `lanesctl doctor
  --json` in disposable state. A missing running broker or optional Chrome
  extension is an expected doctor warning. The VM helper checks the live VZ
  capability flag; this does not create or boot a guest.
- **Chrome:** automatically runs with the installed Google Chrome 158+;
  `--chrome` makes a missing installation a failure and `--no-chrome` disables
  it. A private headless process uses a new profile and a CDP pipe (no discovery,
  listening debugger, or personal tabs). The check queries the real full AX tree,
  types a name, checks a box, clicks Save and validates the loopback server's
  POST. This is a direct CDP transport test, not broker browser-lane coverage.
- **Desktop:** `--desktop` opts in to a temporary accessory broker and background
  TextEdit window. The client/socket and pairing files belong to this run;
  broker filesystem writes are confined to the temporary directory. `status`
  checks the broker's passive grants. Missing grants, non-active session, or
  an existing TextEdit process cause SKIP before opening a document. This check
  never requests TCC, launches System Settings, sends Apple Events, or uses the
  clipboard or foreground input. Only the uniquely marked scratch editor is
  edited and closed through MCP. If identity, autosave, or closure cannot be
  proven, the script reports FAIL, retains the scratch path for inspection, and
  does not issue a global close or quit.

## Locked Computer Use (opt-in)

Every build ships `Contents/Library/Security/MCLAuthorizationPlugin.bundle` and
`Contents/Helpers/MCLLockScreenGuardian.app` signed but **inert**: nothing is
loaded by macOS until an administrator installs it. `build.sh`, `smoke.sh` and
`verify-release-code.sh` already audit both (identifiers `…guardian` and
`…authplugin`, hardened runtime, empty entitlements, and a plug-in that links
only system Security/Foundation/CoreFoundation/SystemConfiguration, libobjc and
libSystem and exports only `_AuthorizationPluginCreate`).

### Safe checks (no root, no system changes)

For a build that lists `locked-use` in `lanesctl --help`, run these checks as
the logged-in user, without `sudo`, on an unlocked Mac with the owner present:

- `lanesctl locked-use status`: on a clean staging Mac, expect the feature to
  be neither installed nor enabled. If the command is absent, report SKIP.
- `lanesctl locked-use test-curtain --seconds 3 --capture-probe`: use a
  non-sensitive test window. Check that the curtain covers every display and
  clears after three seconds; repeat and move the pointer to check early exit.
  Record the capture-probe result separately from what you saw on the displays.

Neither check should install software or change the authorization database.
A passing curtain check demonstrates display behavior in an **unlocked**
session, not macOS lock, relock, Touch ID, or Platform SSO behavior. Ordinary
desktop staging should still report SKIP when the session is locked.

### Admin-consented install procedure (owner-initiated only)

This is the only procedure that writes to `/Library/Security/` or the
authorization database. Run it only when the Mac's owner has explicitly agreed,
on a dedicated test Mac or VM with **no real data**, with a second admin
account and a recovery path (local password known, FileVault recovery key or
Recovery OS access) in hand. Use a release, notarized, Developer ID
build. An ad-hoc dev build's plug-in only checks the broker's
signing identifier, offers no code-identity protection, and must not be
installed outside a throwaway VM.

1. `lanesctl locked-use install --dry-run`: review the exact authorization
   rule diff, the backup path and the file copy plan. Nothing is changed. Stop
   if the current rule does not match the expected stock shape (for example, a
   managed Mac with a custom or Platform SSO login policy).
2. `sudo lanesctl locked-use install`: verifies the nested plug-in signature,
   backs up the original rule, copies the bundle to
   `/Library/Security/SecurityAgentPlugins/` and applies the rule. It refuses
   to run without root and refuses ad-hoc builds unless the explicit insecure
   override is given.
3. `lanesctl locked-use status`: expect installed and **not** enabled.
4. Enable explicitly (the `enable` verb if `lanesctl locked-use --help` lists
   it, otherwise the menu-bar **Locked Use…** toggle), then check `status`.
5. Test: lock the screen, issue one desktop turn from a paired client and
   confirm that the curtain covers every display, the turn runs, and the Mac
   relocks immediately afterwards. Repeat and touch the trackpad mid-turn:
   expect an immediate relock, `pausedUntilManualUnlock`, and refusal of
   further locked turns until a manual unlock. Then confirm that a person at
   the keyboard can still unlock with the password **and** with Touch ID (and
   Apple Watch, if configured). Check that a keychain item that requires the
   unlocked data protection keychain is accessible afterwards.
6. `sudo lanesctl locked-use uninstall`: restores the backed-up rule
   (hash-verified) and removes the bundle; `status` reports not installed.
   Always uninstall at the end of a session, including after any failure.

Record each step as PASS or FAIL; any deviation fails closed (the console stays
locked) and must be followed by step 6.

### Known platform caveats

- **Keychain (Apple DTS, `FB13128730`):** Apple DTS has cited a known bug in
  which a screensaver-context plug-in unlock leaves the data protection
  keychain locked (reported from Sequoia; no known workaround). Treat a
  locked keychain after step 5 as this issue, not a pass.
- **Touch ID:** Apple documents no contract that a modified
  `system.login.screensaver` rule keeps presenting Touch ID or password
  fallback. Third-party plug-ins have been reported to hang Touch ID unlock.
  Losing either factor is a FAIL; uninstall immediately.
- **Platform SSO / managed Macs:** Platform SSO and MDM-managed login policies
  may already customize the rule; one report shows password unlock failing
  while Touch ID still worked. Do not install on a Platform SSO or managed Mac.
- A lit display, a valid lease and an authorization result are not proof of an
  unlocked console: confirm the session state separately. The research
  decision is to keep the stock rule unchanged by default
  (`lanes-v2-research/16-macos-authorization-plugin-screensaver.md`); this
  procedure exists to validate a spike, not to ship the feature.
