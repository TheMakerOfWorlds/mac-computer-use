# Migrating an Existing Mac to Mac Control Lanes

This guide converts a Mac running the legacy `~/.local/share/agent-control` and `~/.config/agent-control` layout to the repo-managed `mac-control-lanes` layout while preserving existing Chrome profiles and extension pairing tokens.

Running agent sessions keep their current processes until restarted; new sessions pick up the migrated lanes.

## 1. Back up existing configuration

```sh
BACKUP="$HOME/.config/mac-control-lanes-migration-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p -m 700 "$BACKUP"
for p in \
  "$HOME/.claude.json" \
  "$HOME/.codex/config.toml" \
  "$HOME/.gemini/settings.json" \
  "$HOME/.gemini/antigravity/mcp_config.json" \
  "$HOME/Library/Application Support/Claude/claude_desktop_config.json"; do
  [ -f "$p" ] && cp -p "$p" "$BACKUP/$(basename "$p")"
done
```

If you also use custom client config paths (for example a shared provider hub), copy those files into `"$BACKUP"` as well.

## 2. Clone the repository

```sh
gh repo clone TheMakerOfWorlds/mac-computer-use "$HOME/mac-control-lanes"
cd "$HOME/mac-control-lanes"
```

## 3. Create `~/.config/mac-control-lanes/config.toml`

Create the config directory and seed `config.toml` from `config.example.toml`:

```sh
mkdir -p -m 700 "$HOME/.config/mac-control-lanes"
cp -n config.example.toml "$HOME/.config/mac-control-lanes/config.toml"
chmod 600 "$HOME/.config/mac-control-lanes/config.toml"
```

Edit `~/.config/mac-control-lanes/config.toml` to map each Chrome profile on **this** Mac (using the folder names from your legacy `~/.config/agent-control/chrome-profiles.tsv` or `chrome://version`):

```toml
engine = "patchright"
repo = "TheMakerOfWorlds/mac-computer-use"

[profiles.work]
directory = "Profile 10"
label = "Work"
use = "Work tasks"
# account = "user@example.org"

# Optional: second Mac reached over SSH (set up and verify ~/.ssh/config first)
# [remotes.other]
# ssh_host = "other-mac"
# label = "Other Mac"
# timeout = 10
# desktop = true
# profiles = ["work"]

# Optional: nonstandard client config files
# [client_paths]
# json = ["~/path/to/custom/claude.json"]
# codex = ["~/path/to/custom/config.toml"]
```

## 4. Copy existing Chrome pairing tokens (without printing them)

Preserve your existing extension pairing tokens so you do not need to re-pair every Chrome profile:

```sh
mkdir -p -m 700 "$HOME/.config/mac-control-lanes/chrome-tokens"
if [ -d "$HOME/.config/agent-control/chrome-tokens" ]; then
  cp -p "$HOME/.config/agent-control/chrome-tokens/"* "$HOME/.config/mac-control-lanes/chrome-tokens/" 2>/dev/null || true
  chmod 600 "$HOME/.config/mac-control-lanes/chrome-tokens/"* 2>/dev/null || true
fi
```

## 5. Remove legacy lane entries before running `install.sh`

`install.sh` refuses to overwrite existing MCP servers whose names collide with lanes it manages (`peekaboo`, `chrome-*`, `peekaboo-*`).

Remove the legacy `peekaboo*` and `chrome-*` entries from each client config (after confirming your backup in Step 1 succeeded), then preview with a dry run:

```sh
./install.sh --dry-run
```

Confirm the listed server names and client files look right, then install:

```sh
./install.sh
```

Pass `--no-auto-update` if you do not want the 6-hour + login launchd updater installed on this Mac.

## 6. Verify with `doctor.sh`

```sh
./doctor.sh
```

Every check should report `OK` (or `INFO` for optional items). Start a fresh agent session and confirm `peekaboo` and `chrome-*` tools load from `~/.local/share/mac-control-lanes/bin/`.

Repeat Steps 1–6 on your second Mac if you use cross-Mac SSH lanes. Once both Macs are verified, you may optionally archive or remove `~/.local/share/agent-control` and `~/.config/agent-control`.

## Rollback

If anything goes wrong before removing the legacy directories:

1. Unload and remove the auto-update launchd agent (if installed):

   ```sh
   launchctl bootout "gui/$(id -u)/com.mac-control-lanes.autoupdate" 2>/dev/null || true
   rm -f "$HOME/Library/LaunchAgents/com.mac-control-lanes.autoupdate.plist"
   ```

2. Restore the client config backups from Step 1 (or from `~/.config/mac-control-lanes/backups/`):

   ```sh
   cp -p "$BACKUP/.claude.json" "$HOME/.claude.json"
   cp -p "$BACKUP/config.toml" "$HOME/.codex/config.toml"
   # Repeat for any other client configs backed up in Step 1
   ```

3. Restart your MCP clients. Your legacy `~/.local/bin/agent-*-mcp`, `~/.local/share/agent-control`, and `~/.config/agent-control` files were never modified and will resume immediately.
