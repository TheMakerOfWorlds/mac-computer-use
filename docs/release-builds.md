# Release builds for `MacControlLanes.app`

End users who enable `desktop_engine = "native"` install and auto-update `~/Applications/MacControlLanes.app` from signed and notarized GitHub Releases without needing Xcode, Swift, or an Apple Developer account. Only the maintainer holds signing and notarization credentials.

## Maintainer one-time setup

1. **Developer ID Application certificate**
   Install a **Developer ID Application** certificate and private key in your login keychain for the Apple Developer Team that owns `com.mac-control-lanes.app`. Verify it is visible to `codesign`:
   ```sh
   security find-identity -v -p codesigning
   ```
   Use **Developer ID Application** (not Developer ID Installer, Apple Development, or a self-signed certificate).

2. **App Store Connect team API key**
   Create a **Team** App Store Connect API key with the **Developer** role (individual keys are not supported by `notarize.sh`). Download the `.p8` private key once and store it outside the repository with mode `0600`, for example:
   ```sh
   mkdir -p -m 700 ~/.config/mac-control-lanes/release
   mv ~/Downloads/AuthKey_KEYID12345.p8 ~/.config/mac-control-lanes/release/
   chmod 600 ~/.config/mac-control-lanes/release/AuthKey_KEYID12345.p8
   ```

3. **Notary credentials file (`notary.env`)**
   Create `~/.config/mac-control-lanes/release/notary.env` with mode `0600` (or point `MCL_NOTARY_ENV` / `--notary-env` at another path):
   ```sh
   install -m 600 /dev/null ~/.config/mac-control-lanes/release/notary.env
   ```
   Populate it with your team values:
   ```dotenv
   ASC_KEY_FILE=~/.config/mac-control-lanes/release/AuthKey_KEYID12345.p8
   ASC_KEY_ID=KEYID12345
   ASC_ISSUER_ID=00000000-0000-0000-0000-000000000000
   TEAM_ID=ABCDE12345
   # Optional overrides:
   # MANIFEST_RSA_KEY=~/.config/mac-control-lanes/release/update-metadata-key.pem
   # SIGNING_IDENTITY=Developer ID Application: Example Organization (ABCDE12345)
   ```
   Never commit `notary.env`, `.p8` keys, or private PEM files.

4. **Metadata RSA-3072 signing key**
   Generate the release-manifest signing key pair once:
   ```sh
   ./scripts/v2/publish-release.py --init-metadata-key
   ```
   This writes:
   - `~/.config/mac-control-lanes/release/update-metadata-key.pem` (mode `0600`, private — stays on the maintainer's Mac)
   - `packaging/update-root.pem` (public — commit this file to `main` so clients can verify `release.json.sig`)

   The script prints the public SPKI DER SHA-256. `publish-release.py` and `scripts/v2/verify-metadata.sh` derive it automatically from `packaging/update-root.pem` unless `MANIFEST_PUBLIC_KEY_SHA256` is explicitly set.

## Publishing a release

1. **Preflight check** (verifies clean `main` matching `origin/main`, `gh auth status`, `xcrun notarytool`, Developer ID identity, `notary.env` permissions, matching metadata key pair, and release version ordering):
   ```sh
   ./scripts/v2/publish-release.py --check --version 2.1.0
   ```

2. **Build, smoke-test, notarize, sign, verify, and publish**:
   ```sh
   ./scripts/v2/publish-release.py --publish --version 2.1.0
   ```
   Pass `--repo OWNER/NAME` to publish to a different GitHub repository (defaults to `TheMakerOfWorlds/mac-control-lanes`).

   What `--publish` does:
   - Computes `BUILD_NUMBER = max(packaging/BUILD_NUMBER, latest published release.json build) + 1` and passes `VERSION` and `BUILD_NUMBER` via environment variables (no commit required).
   - Runs `build.sh release`, `scripts/v2/smoke.sh`, and `scripts/v2/notarize.sh` in a fresh temporary directory outside the repository.
   - Signs `release.json` with the RSA-3072 metadata key into `release.json.sig`.
   - Verifies the archive, signature, code signature, notarization staple, and Gatekeeper assessment with `scripts/v2/check-archive.sh` into a fresh unpack directory.
   - Creates (or resumes) a **draft** release for `vX.Y.Z`, uploads all four assets (`MacControlLanes-X.Y.Z.zip`, `SHA256SUMS`, `release.json`, `release.json.sig`) with `--clobber`, verifies every uploaded asset's `state == "uploaded"`, exact byte size, and `sha256` digest via the GitHub API, and only then promotes the draft to published (`--draft=false --latest`).
   - Refuses to overwrite an already-published tag or publish a version less than or equal to the latest published version.

## How clients install and update

When `desktop = true` and `desktop_engine = "native"` in `~/.config/mac-control-lanes/config.toml`, `install.sh` and the background `update.sh` launchd job call `install_native_app`:

- **`native_app_source = "auto"` (default):** Fetches `release.json` and `release.json.sig` from the latest GitHub Release (falling back to authenticated `gh release download` if HTTPS fails), verifies the RSA-3072 signature against `packaging/update-root.pem`, checks schema/architecture/team consistency (refusing a team change against an already-installed Developer ID app so macOS privacy grants survive), downloads and verifies the archive's byte size, SHA-256, and zip entries, validates `codesign`, `xcrun stapler`, and `spctl`, swaps the app atomically, and probes `lanesctl status --json` (rolling back to the previous app if the probe fails). Checks are throttled to at most once per hour via `~/.local/share/mac-control-lanes/.native-app-release.json`. If no release is available or the Mac is offline, `"auto"` falls back to the local Swift build path.
- **`native_app_source = "release"`:** Uses signed GitHub Releases only; keeps the installed app on any failure.
- **`native_app_source = "local"`:** Skips GitHub Releases and builds locally from source with Swift 6.1+ and a local Developer ID Application identity:
  ```toml
  desktop_engine = "native"
  native_app_source = "local"
  ```
- Optional overrides: `native_app_repo = "OWNER/NAME"` and `native_app_team = "ABCDE12345"`.

Run `./doctor.sh` to see whether `MacControlLanes.app` is ready and whether it was installed from a signed release (`release vX.Y.Z`) or a `local build`.
