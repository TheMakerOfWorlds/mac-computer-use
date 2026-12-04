# Agent Setup Runbook — Mac Control Lanes

When a user pastes this repo URL and asks you to set it up, execute steps 1–6 in order. Keep messages short, batch questions, and never print or commit pairing tokens, keys, or credentials.

## 1. Clone and check prerequisites

If not already inside a checkout of this repo, clone it:

```sh
git clone https://github.com/TheMakerOfWorlds/mac-control-lanes.git ~/mac-control-lanes
cd ~/mac-control-lanes
```

Check prerequisites in one shell command:
- macOS 15+ (`sw_vers -productVersion`)
- Python 3.11+ (`./python.sh --version`)
- Node.js 20+ and npm (`node -v && npm -v`)
- Google Chrome (`test -d "/Applications/Google Chrome.app"`)

If anything is missing and `brew` is on `PATH`, install it (`brew install python@3.12 node` and/or `brew install --cask google-chrome`) and re-verify. If `brew` is absent or macOS < 15, tell the user what is missing and stop.

For a browser-only installation, skip steps 2 and 4b. Preview with `./install.sh --browser-only --dry-run`, then use `./install.sh --browser-only` at step 4. This persists `desktop = false` without replacing existing profiles, workers or remotes. It does not open System Settings or bootstrap Chrome in the foreground. For unattended jobs, configure `[workers.<id>]` with `label`, `use` and an optional `viewport = "1440x900"`; these are isolated headless profiles that keep their own logins and also work while the screen is locked.

## 2. Peekaboo and macOS Privacy toggles

On `desktop_engine = "native"` installs, Peekaboo is not needed: `./install.sh --peekaboo-only --no-wait` installs `MacControlLanes.app` and checks its readiness instead (exit `0` when ready, `2` if Accessibility / Screen Recording still need to be granted in the app's **Setup & Permissions**).

On default (`peekaboo`) installs, install Peekaboo and check Accessibility + Screen Recording permissions without blocking:

```sh
./install.sh --peekaboo-only --no-wait
```

- Exit `0`: both permissions are already granted — proceed to Step 3.
- Exit `2`: Peekaboo is installed and System Settings has been opened to the missing Privacy pane(s). Tell the user in **one short message** exactly which two toggles to flip on for **Peekaboo** (**Accessibility** and **Screen & System Audio Recording**) and which System Settings pane opened (`Privacy & Security → Accessibility` and `Screen & System Audio Recording`).
- Then poll until both are granted (`./install.sh --peekaboo-only`), or call `wait_for_user(until="peekaboo_trusted", app="System Settings")` if the `peekaboo` MCP lane is already active, or—if your harness only delivers messages at turn end—wait for the user's reply and re-run `./install.sh --peekaboo-only --no-wait`.

## 3. Detect Chrome profiles and ask their purpose

Run read-only profile detection (never launches Chrome or touches profile data):

```sh
./python.sh src/detect-profiles.py --dry-run
```

Ask the user in **one batched question** what each detected Chrome profile is for, proposing a short lowercase lane ID (`^[a-z][a-z0-9-]{0,31}$`) and a sensible default `use` hint inferred from the profile label, account name, and email domain (e.g., `personal` — "Personal shopping, email"; `work` — "Work email, docs"). Let them confirm, edit, or skip profiles.

Write their answers non-interactively to `~/.config/mac-control-lanes/config.toml` (mode `0600`):

```sh
./python.sh src/detect-profiles.py --yes \
  --id 'Default=personal' --use 'Default=Personal shopping, email' \
  --id 'Profile 1=work' --use 'Profile 1=Work email, docs'
```

Use `--skip 'Profile N'` for any profile the user wants excluded; it is saved as `skip_profiles` in config.toml so later installs and bootstraps never re-add it. For profiles already present in `~/.config/mac-control-lanes/config.toml`, edit their `use` lines directly without overwriting other sections.

## 4. Run the rest of the installer and verify

Chrome lanes use the Playwright Extension (`chrome_transport = "extension"`, the default). Only if the user asks for it, set `"auto"` or `"cdp"` (Patchright only) to use Chrome 144+'s consent-based remote debugging (`chrome://inspect/#remote-debugging`): Chrome then asks the user to Allow each new connection and shows its automation bar while connected. For colored CDP Tab Groups, have the user **Load unpacked** `~/.local/share/mac-control-lanes/tab-groups-extension` at `chrome://extensions`.

In desktop mode with extension bootstrap enabled, warn the user briefly if any profile still needs the Playwright Extension or pairing token (automated bootstrapping via Peekaboo takes over the screen for ~1 min per profile), then run:

```sh
./install.sh
```

This installs Patchright 1.64.3 and Playwright MCP 0.0.85, stages `~/.local/share/mac-control-lanes/current`, writes launchers in `~/.local/share/mac-control-lanes/bin/`, merges MCP registrations for detected clients (with mode-`0600` backups in `~/.config/mac-control-lanes/backups/`), installs the launchd auto-updater (`com.mac-control-lanes.autoupdate`), bootstraps Chrome profiles, and runs `./doctor.sh`. Pass `--no-auto-update` only if the user opted out.

Fix failures yourself where possible:
- **Peekaboo bridge not running:** lanes start it automatically; otherwise run `open -g -a Peekaboo` and re-run `./doctor.sh`.
- **Automated Chrome pairing failed for `<id>`:** retry once with `"$HOME/.local/share/mac-control-lanes/bin/bootstrap-chrome" <id>`. If the extension itself is missing, ask the user to install the Playwright Extension in that profile from the Chrome Web Store (`https://chromewebstore.google.com/detail/mmlmfjhmonkocbjadbfplnigmagldckm`); pairing then happens automatically (the lane reads the token from Chrome when it starts, or run `"$HOME/.local/share/mac-control-lanes/bin/pair-chrome" <id>`).
- **Nonstandard MCP client path:** add it under `[client_paths]` in `~/.config/mac-control-lanes/config.toml` and re-run `./install.sh --skip-chrome-bootstrap`.


### 4b. Lanes Helper Accessibility (Electron background control, optional but recommended)

Skip this step for browser-only or `desktop_engine = "native"` installs. Step 4's `./install.sh` builds and starts an invisible LaunchAgent (`Lanes Helper.app`, bundle ID `com.mac-control-lanes.helper`, `LSBackgroundOnly=true`, zero Dock or menu-bar icon) listening on `~/.config/mac-control-lanes/helper.sock`. On first untrusted launch, it prompts macOS via `AXIsProcessTrustedWithOptions` so it registers in Accessibility automatically. After step 4 (the installer also opens that pane and waits up to 60 s), use Peekaboo (`foreground: true`) to open **System Settings → Privacy & Security → Accessibility** (`x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility`) and toggle **Lanes Helper** on (adding `~/.local/share/mac-control-lanes/Lanes Helper.app` via `+` if not yet listed). If macOS shows a password/Touch ID sheet or blocks the synthetic toggle, ask the user in one short line to authenticate and flip **Lanes Helper** on, and call `wait_for_user(until="helper_trusted", app="System Settings")` to resume automatically once granted. Verify with `./doctor.sh` (`OK   Lanes Helper running (Accessibility granted)`). If skipped or ungranted, everything else works identically.

### 4c. Native desktop app (optional)

Only if the user asks for it: set `desktop_engine = "native"` in `~/.config/mac-control-lanes/config.toml`, re-run `./install.sh --skip-chrome-bootstrap` (downloads the signed, notarized app from the latest GitHub Release; without a release it builds locally if Swift 6.1+ and a `Developer ID Application` identity exist), then open the **MacControlLanes** menu-bar icon → **Setup & Permissions** and switch on Accessibility and Screen & System Audio Recording (ask the user to authenticate if macOS shows a password/Touch ID sheet). Verify with `./doctor.sh` (`OK   Mac Control Lanes app ready`).

On native installs, Peekaboo and Lanes Helper are not needed (the installer, `doctor.sh`, `update.sh`, and `bootstrap-chrome` skip them and use `MacControlLanes.app` directly). To remove them once native is working:
- Unload and delete LaunchAgents: `~/Library/LaunchAgents/com.mac-control-lanes.helper.plist` (`launchctl bootout gui/$(id -u)/com.mac-control-lanes.helper`) and `~/Library/LaunchAgents/com.peekaboo.bridge.plist` if present (`launchctl bootout gui/$(id -u)/com.peekaboo.bridge`).
- Delete the configured `peekaboo_cli` / `peekaboo_app` (default `~/.local/share/mac-control-lanes/peekaboo-<ver>`), `~/.local/share/mac-control-lanes/Lanes Helper.app`, and `~/.config/mac-control-lanes/helper.sock`.

## 5. Optional second Mac (SSH lanes)

Ask the user whether they have a second Mac to control over SSH. If yes:
1. Verify non-interactive SSH works: `ssh -o BatchMode=yes <alias> true` (configure the host alias in `~/.ssh/config` if needed).
2. Confirm `mac-control-lanes` is installed and paired on the second Mac.
3. Add a `[remotes.<id>]` block to `~/.config/mac-control-lanes/config.toml` (`ssh_host`, `label`, `timeout`, `desktop`, `profiles` — see `config.example.toml`).
4. Re-run `./install.sh --skip-chrome-bootstrap` and `./doctor.sh`.

## 6. Finish with a 5-line summary

Reply with a concise **5-line summary**:
1. Configured lanes (`peekaboo` if enabled, `chrome-<id>`, `chrome-headless`, headless workers, and any remote lanes) and what each is for.
2. Reminder to restart MCP clients (Claude Code, Codex, Gemini CLI, Antigravity, Claude Desktop) to load the registered servers.
3. Auto-update behavior: `com.mac-control-lanes.autoupdate` checks `origin/main` every 6 hours and at login, runs tests in staging, swaps `current`, verifies with `doctor.sh`, and rolls back on failure (manual update: `~/.local/share/mac-control-lanes/current/update.sh`).
4. Health check command: `~/.local/share/mac-control-lanes/current/doctor.sh`.
5. Bugs and PRs: report issues or open a PR against `TheMakerOfWorlds/mac-control-lanes` (see `CONTRIBUTING.md`).
