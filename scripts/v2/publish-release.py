#!/usr/bin/env python3
"""Maintainer release publisher for signed and notarized MacControlLanes.app releases.

Usage:
  ./scripts/v2/publish-release.py --init-metadata-key
  ./scripts/v2/publish-release.py --check [--version X.Y.Z] [--repo OWNER/NAME]
  ./scripts/v2/publish-release.py --publish --version X.Y.Z [--repo OWNER/NAME]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Callable

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_REPO = "TheMakerOfWorlds/mac-control-lanes"
DEFAULT_RELEASE_DIR = Path.home() / ".config/mac-control-lanes/release"
DEFAULT_NOTARY_ENV = DEFAULT_RELEASE_DIR / "notary.env"
DEFAULT_METADATA_KEY = DEFAULT_RELEASE_DIR / "update-metadata-key.pem"
DEFAULT_PUB_PEM = ROOT / "packaging/update-root.pem"

VERSION_RE = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
TAG_RE = re.compile(r"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
TEAM_RE = re.compile(r"^[A-Z0-9]{10}$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
IDENTITY_RE = re.compile(r'"(Developer ID Application: [^"]+\(([A-Z0-9]{10})\))"')

REQUIRED_NOTARY_KEYS = ("ASC_KEY_FILE", "ASC_KEY_ID", "ASC_ISSUER_ID", "TEAM_ID")
ALLOWED_ENV_KEYS = (*REQUIRED_NOTARY_KEYS, "MANIFEST_RSA_KEY", "SIGNING_IDENTITY")


class ReleaseError(RuntimeError):
    """Raised when a preflight, build, verification, or publish step fails."""


def parse_version(raw: str) -> tuple[int, int, int]:
    match = VERSION_RE.fullmatch(raw)
    if not match:
        raise ReleaseError(f"Expected numeric major.minor.patch version, got: {raw!r}")
    return (int(match.group(1)), int(match.group(2)), int(match.group(3)))


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def derive_public_key_sha256(pub_pem: Path, *, runner: Callable[..., Any] = subprocess.run) -> str:
    """Return lowercase hex SHA-256 of the SPKI DER bytes of an RSA public PEM."""
    if not pub_pem.is_file() or pub_pem.is_symlink():
        raise ReleaseError(f"Metadata public key not found: {pub_pem}")
    res = runner(
        ["/usr/bin/openssl", "rsa", "-pubin", "-in", str(pub_pem), "-pubout", "-outform", "DER"],
        capture_output=True,
        check=False,
    )
    if res.returncode != 0 or not res.stdout:
        raise ReleaseError(f"Failed to read RSA public key {pub_pem}")
    return hashlib.sha256(res.stdout).hexdigest()


def verify_key_pair_match(
    priv_key: Path, pub_pem: Path, *, runner: Callable[..., Any] = subprocess.run
) -> str:
    """Verify private key is RSA-3072 and its public key matches pub_pem; return SPKI DER SHA-256."""
    text_res = runner(
        ["/usr/bin/openssl", "rsa", "-pubin", "-in", str(pub_pem), "-noout", "-text"],
        capture_output=True,
        text=True,
        check=False,
    )
    if text_res.returncode != 0 or "(3072 bit)" not in (text_res.stdout or ""):
        raise ReleaseError(f"RSA-3072 metadata public key required at {pub_pem}")
    pub_der_res = runner(
        ["/usr/bin/openssl", "rsa", "-pubin", "-in", str(pub_pem), "-pubout", "-outform", "DER"],
        capture_output=True,
        check=False,
    )
    priv_der_res = runner(
        ["/usr/bin/openssl", "rsa", "-in", str(priv_key), "-pubout", "-outform", "DER"],
        capture_output=True,
        check=False,
    )
    if pub_der_res.returncode != 0 or priv_der_res.returncode != 0:
        raise ReleaseError("Failed to compare metadata private and public keys")
    if pub_der_res.stdout != priv_der_res.stdout:
        raise ReleaseError(f"Metadata private key does not match {pub_pem}")
    return hashlib.sha256(pub_der_res.stdout).hexdigest()


def init_metadata_key(
    *,
    key_path: Path = DEFAULT_METADATA_KEY,
    pub_path: Path = DEFAULT_PUB_PEM,
    force: bool = False,
    runner: Callable[..., Any] = subprocess.run,
) -> str:
    """Generate an RSA-3072 metadata signing key pair and return the public SPKI DER SHA-256."""
    key_path = Path(key_path).expanduser()
    pub_path = Path(pub_path)
    if key_path.exists() and not force:
        raise ReleaseError(
            f"Metadata private key already exists at {key_path} (pass --force to overwrite)"
        )
    key_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(key_path.parent, 0o700)
    pub_path.parent.mkdir(parents=True, exist_ok=True)

    # Create private key atomically with 0600 permissions before writing key material.
    fd, tmp_key_raw = tempfile.mkstemp(prefix=".update-metadata-key-", dir=key_path.parent)
    os.close(fd)
    tmp_key = Path(tmp_key_raw)
    try:
        os.chmod(tmp_key, 0o600)
        res = runner(
            ["/usr/bin/openssl", "genrsa", "-out", str(tmp_key), "3072"],
            capture_output=True,
            check=False,
        )
        if res.returncode != 0:
            raise ReleaseError("openssl genrsa failed")
        os.chmod(tmp_key, 0o600)
        pub_res = runner(
            ["/usr/bin/openssl", "rsa", "-in", str(tmp_key), "-pubout", "-out", str(pub_path)],
            capture_output=True,
            check=False,
        )
        if pub_res.returncode != 0:
            raise ReleaseError("openssl rsa -pubout failed")
        os.chmod(pub_path, 0o644)
        os.replace(tmp_key, key_path)
        os.chmod(key_path, 0o600)
    finally:
        tmp_key.unlink(missing_ok=True)

    return derive_public_key_sha256(pub_path, runner=runner)


def parse_env_file(path: Path) -> dict[str, str]:
    """Parse a KEY=VALUE file (mode 0600, regular file). Never logs values."""
    if path.is_symlink() or not path.is_file():
        raise ReleaseError(f"Notary credentials file missing or not a regular file: {path}")
    info = path.lstat()
    if stat.S_IMODE(info.st_mode) != 0o600:
        raise ReleaseError(f"Notary credentials file must have mode 0600: {path}")
    parsed: dict[str, str] = {}
    for lineno, raw_line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):].strip()
        if "=" not in line:
            raise ReleaseError(f"Invalid line {lineno} in {path.name}")
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        if key in ALLOWED_ENV_KEYS:
            parsed[key] = val
    return parsed


def load_credentials(
    *,
    notary_env_path: Path | None = None,
    metadata_key_path: Path | None = None,
    environ: dict[str, str] | None = None,
) -> dict[str, str]:
    """Load notary + signing credentials from env vars and/or notary.env without printing values."""
    env = os.environ if environ is None else environ
    env_file = (
        Path(notary_env_path).expanduser()
        if notary_env_path is not None
        else Path(env.get("MCL_NOTARY_ENV") or DEFAULT_NOTARY_ENV).expanduser()
    )
    creds: dict[str, str] = {}
    if env_file.exists() or env_file.is_symlink():
        creds.update(parse_env_file(env_file))
    for key in ALLOWED_ENV_KEYS:
        if env.get(key):
            creds[key] = env[key]

    missing = [key for key in REQUIRED_NOTARY_KEYS if not creds.get(key)]
    if missing:
        raise ReleaseError(
            f"Missing notary credentials ({', '.join(missing)}); set env vars or populate {env_file}"
        )
    if not TEAM_RE.fullmatch(creds["TEAM_ID"]):
        raise ReleaseError("TEAM_ID must be 10 uppercase letters or digits")

    asc_key = Path(creds["ASC_KEY_FILE"]).expanduser()
    if asc_key.is_symlink() or not asc_key.is_file() or asc_key.stat().st_size == 0:
        raise ReleaseError("ASC_KEY_FILE is missing, empty, or not a regular file")
    creds["ASC_KEY_FILE"] = str(asc_key)

    key_path = (
        Path(metadata_key_path).expanduser()
        if metadata_key_path is not None
        else Path(creds.get("MANIFEST_RSA_KEY") or DEFAULT_METADATA_KEY).expanduser()
    )
    if key_path.is_symlink() or not key_path.is_file():
        raise ReleaseError(f"Metadata RSA private key not found: {key_path}")
    if stat.S_IMODE(key_path.lstat().st_mode) & 0o077:
        raise ReleaseError(f"Metadata RSA private key must not be group/world readable: {key_path}")
    creds["MANIFEST_RSA_KEY"] = str(key_path)
    return creds


def find_developer_id(
    team_id: str,
    explicit_identity: str = "",
    *,
    runner: Callable[..., Any] = subprocess.run,
) -> str:
    """Find a valid Developer ID Application signing identity in the keychain matching team_id."""
    res = runner(
        ["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        raise ReleaseError("security find-identity failed")
    matches = IDENTITY_RE.findall(res.stdout or "")
    if explicit_identity:
        for full, found_team in matches:
            if full == explicit_identity:
                if found_team != team_id:
                    raise ReleaseError("SIGNING_IDENTITY team does not match TEAM_ID")
                return full
        raise ReleaseError("Configured SIGNING_IDENTITY not found in codesigning keychain")
    for full, found_team in matches:
        if found_team == team_id:
            return full
    raise ReleaseError("No Developer ID Application signing identity found for configured TEAM_ID")


LOCATE_DRAFT_ATTEMPTS = 15
LOCATE_DRAFT_DELAY = 2.0


def list_releases(repo: str, *, runner: Callable[..., Any] = subprocess.run) -> list[dict[str, Any]]:
    res = runner(
        ["gh", "api", f"repos/{repo}/releases?per_page=100"],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        raise ReleaseError(f"Failed to list releases for {repo}: {(res.stderr or '').strip()}")
    try:
        data = json.loads(res.stdout or "[]")
    except json.JSONDecodeError as exc:
        raise ReleaseError(f"Invalid JSON from GitHub releases API: {exc}") from None
    if not isinstance(data, list):
        raise ReleaseError("Unexpected GitHub releases API response")
    return data


def analyze_releases(
    releases: list[dict[str, Any]], version: str | None
) -> dict[str, Any]:
    """Check published tag immutability, version ordering, latest published release, and leftover draft."""
    published: list[tuple[tuple[int, int, int], dict[str, Any]]] = []
    draft_for_target: dict[str, Any] | None = None
    target_tag = f"v{version}" if version else None

    for rel in releases:
        if not isinstance(rel, dict):
            continue
        tag = str(rel.get("tag_name") or "")
        is_draft = bool(rel.get("draft"))
        if target_tag and tag == target_tag:
            if not is_draft:
                raise ReleaseError(f"Release {target_tag} is already published and immutable")
            draft_for_target = rel
        if not is_draft:
            match = TAG_RE.fullmatch(tag)
            if match:
                ver_tuple = (int(match.group(1)), int(match.group(2)), int(match.group(3)))
                published.append((ver_tuple, rel))

    published.sort(key=lambda item: item[0])
    latest_ver, latest_rel = published[-1] if published else (None, None)

    if version is not None:
        target_ver = parse_version(version)
        if latest_ver is not None and target_ver <= latest_ver:
            latest_str = ".".join(str(x) for x in latest_ver)
            raise ReleaseError(
                f"Version {version} must be greater than latest published version {latest_str}"
            )

    return {
        "latest_version": ".".join(str(x) for x in latest_ver) if latest_ver else None,
        "latest_release": latest_rel,
        "draft_release": draft_for_target,
    }


def fetch_published_build_number(
    repo: str,
    latest_release: dict[str, Any] | None,
    *,
    runner: Callable[..., Any] = subprocess.run,
) -> int:
    """Return the build number from the latest published release.json, or 0 if none exists."""
    if not latest_release:
        return 0
    tag = str(latest_release.get("tag_name") or "")
    assets = latest_release.get("assets") or []
    if not any(isinstance(a, dict) and a.get("name") == "release.json" for a in assets):
        return 0
    res = runner(
        ["gh", "release", "download", tag, "--repo", repo, "--pattern", "release.json", "--output", "-"],
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0 or not (res.stdout or "").strip():
        raise ReleaseError(f"Failed to download release.json from latest published release {tag}")
    try:
        manifest = json.loads(res.stdout)
    except json.JSONDecodeError as exc:
        raise ReleaseError(f"Invalid release.json in {tag}: {exc}") from None
    build = manifest.get("build")
    if type(build) is not int or not 1 <= build <= 9999:
        raise ReleaseError(f"Invalid build number in {tag} release.json: {build!r}")
    return build


def compute_build_number(
    repo: str,
    latest_release: dict[str, Any] | None,
    *,
    root: Path = ROOT,
    runner: Callable[..., Any] = subprocess.run,
) -> int:
    """Compute next BUILD_NUMBER = max(packaging/BUILD_NUMBER, last published release.json build) + 1."""
    build_file = root / "packaging/BUILD_NUMBER"
    local_raw = build_file.read_text(encoding="utf-8").strip()
    if not re.fullmatch(r"[1-9][0-9]{0,3}", local_raw):
        raise ReleaseError(f"Invalid integer in {build_file}: {local_raw!r}")
    local_build = int(local_raw)
    published_build = fetch_published_build_number(repo, latest_release, runner=runner)
    next_build = max(local_build, published_build) + 1
    if not 1 <= next_build <= 9999:
        raise ReleaseError(f"Computed BUILD_NUMBER out of range (1..9999): {next_build}")
    return next_build


def preflight(
    *,
    repo: str = DEFAULT_REPO,
    version: str | None = None,
    notary_env_path: Path | None = None,
    metadata_key_path: Path | None = None,
    pub_pem_path: Path | None = None,
    root: Path = ROOT,
    environ: dict[str, str] | None = None,
    runner: Callable[..., Any] = subprocess.run,
) -> dict[str, Any]:
    """Run all preflight checks and return resolved context (without printing secrets)."""
    if not REPO_RE.fullmatch(repo):
        raise ReleaseError(f"Invalid --repo format (expected OWNER/NAME): {repo!r}")
    if version is not None:
        parse_version(version)

    # 1. Clean git worktree on main equal to origin/main
    status_res = runner(
        ["git", "-C", str(root), "status", "--porcelain", "--untracked-files=normal"],
        capture_output=True,
        text=True,
        check=False,
    )
    if status_res.returncode != 0:
        raise ReleaseError("git status failed")
    if (status_res.stdout or "").strip():
        raise ReleaseError("Git worktree is not clean")

    branch_res = runner(
        ["git", "-C", str(root), "rev-parse", "--abbrev-ref", "HEAD"],
        capture_output=True,
        text=True,
        check=False,
    )
    if branch_res.returncode != 0 or (branch_res.stdout or "").strip() != "main":
        raise ReleaseError(f"Must be on branch 'main' (currently {(branch_res.stdout or '').strip()!r})")

    fetch_res = runner(
        ["git", "-C", str(root), "fetch", "--quiet", "origin", "main"],
        capture_output=True,
        text=True,
        check=False,
    )
    if fetch_res.returncode != 0:
        raise ReleaseError(f"git fetch origin main failed: {(fetch_res.stderr or '').strip()}")

    head_res = runner(
        ["git", "-C", str(root), "rev-parse", "--verify", "HEAD^{commit}"],
        capture_output=True,
        text=True,
        check=False,
    )
    origin_res = runner(
        ["git", "-C", str(root), "rev-parse", "--verify", "origin/main^{commit}"],
        capture_output=True,
        text=True,
        check=False,
    )
    head_sha = (head_res.stdout or "").strip()
    origin_sha = (origin_res.stdout or "").strip()
    if not SHA_RE.fullmatch(head_sha) or head_sha != origin_sha:
        raise ReleaseError("HEAD must equal origin/main before publishing")

    # 2. gh auth status
    gh_res = runner(["gh", "auth", "status"], capture_output=True, text=True, check=False)
    if gh_res.returncode != 0:
        raise ReleaseError("gh auth status failed; run 'gh auth login' first")

    # 3. xcrun notarytool available
    notary_res = runner(["/usr/bin/xcrun", "notarytool", "--version"], capture_output=True, text=True, check=False)
    if notary_res.returncode != 0:
        raise ReleaseError("xcrun notarytool is unavailable")

    # 4. Credentials & metadata key pair
    creds = load_credentials(
        notary_env_path=notary_env_path,
        metadata_key_path=metadata_key_path,
        environ=environ,
    )
    pub_pem = Path(pub_pem_path) if pub_pem_path is not None else (root / "packaging/update-root.pem")
    pub_sha256 = verify_key_pair_match(Path(creds["MANIFEST_RSA_KEY"]), pub_pem, runner=runner)

    # 5. Developer ID Application identity in keychain
    identity = find_developer_id(
        creds["TEAM_ID"],
        explicit_identity=creds.get("SIGNING_IDENTITY", ""),
        runner=runner,
    )

    # 6. GitHub releases state
    releases = list_releases(repo, runner=runner)
    rel_info = analyze_releases(releases, version)

    return {
        "repo": repo,
        "commit": head_sha,
        "creds": creds,
        "identity": identity,
        "pub_pem": pub_pem,
        "pub_sha256": pub_sha256,
        **rel_info,
    }


def verify_uploaded_assets(
    release_payload: dict[str, Any],
    expected_files: dict[str, tuple[int, str]],
) -> None:
    """Verify every expected asset on the draft release is uploaded with exact size and sha256 digest."""
    assets = release_payload.get("assets")
    if not isinstance(assets, list):
        raise ReleaseError("GitHub release response missing assets list")
    by_name: dict[str, dict[str, Any]] = {}
    for asset in assets:
        if isinstance(asset, dict) and isinstance(asset.get("name"), str):
            by_name[asset["name"]] = asset

    if set(by_name.keys()) != set(expected_files.keys()):
        raise ReleaseError(
            f"Draft asset inventory mismatch: expected {sorted(expected_files)}, got {sorted(by_name)}"
        )

    for name, (expected_size, expected_sha256) in expected_files.items():
        asset = by_name[name]
        if asset.get("state") != "uploaded":
            raise ReleaseError(f"Asset {name} not in uploaded state: {asset.get('state')!r}")
        if asset.get("size") != expected_size:
            raise ReleaseError(
                f"Asset {name} size mismatch: expected {expected_size}, got {asset.get('size')!r}"
            )
        expected_digest = f"sha256:{expected_sha256}"
        if asset.get("digest") != expected_digest:
            raise ReleaseError(
                f"Asset {name} digest mismatch: expected {expected_digest}, got {asset.get('digest')!r}"
            )


def publish(
    *,
    version: str,
    repo: str = DEFAULT_REPO,
    notary_env_path: Path | None = None,
    metadata_key_path: Path | None = None,
    pub_pem_path: Path | None = None,
    root: Path = ROOT,
    environ: dict[str, str] | None = None,
    runner: Callable[..., Any] = subprocess.run,
    temp_parent: Path | None = None,
    sleep: Callable[[float], Any] = time.sleep,
) -> dict[str, Any]:
    """Run full preflight, build, smoke, notarize, sign, verify, draft upload, and promotion."""
    ctx = preflight(
        repo=repo,
        version=version,
        notary_env_path=notary_env_path,
        metadata_key_path=metadata_key_path,
        pub_pem_path=pub_pem_path,
        root=root,
        environ=environ,
        runner=runner,
    )
    commit = ctx["commit"]
    creds = ctx["creds"]
    identity = ctx["identity"]
    pub_sha256 = ctx["pub_sha256"]
    tag = f"v{version}"
    build_number = compute_build_number(repo, ctx["latest_release"], root=root, runner=runner)

    base_env = dict(os.environ if environ is None else environ)
    work = Path(tempfile.mkdtemp(prefix="mcl-release-", dir=temp_parent))
    try:
        build_dir = work / "build"
        unpack_dir = work / "unpack"

        # 1. Build release app
        build_env = {
            **base_env,
            "SIGNING_IDENTITY": identity,
            "TEAM_ID": creds["TEAM_ID"],
            "VERSION": version,
            "BUILD_NUMBER": str(build_number),
        }
        res = runner(
            [str(root / "build.sh"), "release", str(build_dir)],
            cwd=str(root),
            env=build_env,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise ReleaseError(f"build.sh release failed: {(res.stderr or res.stdout or '').strip()}")

        # 2. Smoke check
        smoke_env = {**base_env, "TEAM_ID": creds["TEAM_ID"]}
        res = runner(
            [str(root / "scripts/v2/smoke.sh"), str(build_dir)],
            cwd=str(root),
            env=smoke_env,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise ReleaseError(f"smoke.sh failed: {(res.stderr or res.stdout or '').strip()}")

        # 3. Notarize + staple + repack
        notary_env = {
            **base_env,
            "ASC_KEY_FILE": creds["ASC_KEY_FILE"],
            "ASC_KEY_ID": creds["ASC_KEY_ID"],
            "ASC_ISSUER_ID": creds["ASC_ISSUER_ID"],
            "TEAM_ID": creds["TEAM_ID"],
        }
        res = runner(
            [str(root / "scripts/v2/notarize.sh"), str(build_dir)],
            cwd=str(root),
            env=notary_env,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise ReleaseError(f"notarize.sh failed: {(res.stderr or res.stdout or '').strip()}")

        dist = build_dir / "dist"
        archive_name = f"MacControlLanes-{version}.zip"
        manifest_path = dist / "release.json"
        sig_path = dist / "release.json.sig"

        # 4. Sign release.json into release.json.sig
        res = runner(
            [
                "/usr/bin/openssl",
                "dgst",
                "-sha256",
                "-sign",
                creds["MANIFEST_RSA_KEY"],
                "-out",
                str(sig_path),
                str(manifest_path),
            ],
            capture_output=True,
            check=False,
        )
        if res.returncode != 0 or not sig_path.is_file():
            raise ReleaseError("Failed to sign release.json with metadata RSA key")

        # 5. Verify archive + signature + stapled code in a fresh unpack dir
        check_env = {
            **base_env,
            "TEAM_ID": creds["TEAM_ID"],
            "MANIFEST_PUBLIC_KEY_SHA256": base_env.get("MANIFEST_PUBLIC_KEY_SHA256") or pub_sha256,
        }
        res = runner(
            [str(root / "scripts/v2/check-archive.sh"), str(dist), tag, commit, str(unpack_dir)],
            cwd=str(root),
            env=check_env,
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise ReleaseError(f"check-archive.sh failed: {(res.stderr or res.stdout or '').strip()}")

        # 6. Collect local asset sizes and digests
        asset_names = (archive_name, "SHA256SUMS", "release.json", "release.json.sig")
        asset_paths = [dist / name for name in asset_names]
        for path in asset_paths:
            if not path.is_file():
                raise ReleaseError(f"Expected release asset missing: {path.name}")
        expected_files = {path.name: (path.stat().st_size, sha256_file(path)) for path in asset_paths}

        # 7. Draft-first create or resume
        title = f"MacControlLanes {tag}"
        notes = f"Signed and notarized MacControlLanes.app {tag} (build {build_number}, commit {commit[:12]})."
        draft = ctx["draft_release"]
        if draft is None:
            res = runner(
                [
                    "gh", "release", "create", tag,
                    "--repo", repo,
                    "--draft",
                    "--target", commit,
                    "--title", title,
                    "--notes", notes,
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                raise ReleaseError(f"gh release create --draft failed: {(res.stderr or '').strip()}")
            # Resolve created draft ID via releases API (GitHub can take a few seconds to list a new draft)
            draft = None
            for attempt in range(LOCATE_DRAFT_ATTEMPTS):
                refreshed = list_releases(repo, runner=runner)
                draft = next(
                    (r for r in refreshed if isinstance(r, dict) and r.get("tag_name") == tag and r.get("draft")),
                    None,
                )
                if draft is not None:
                    break
                if attempt + 1 < LOCATE_DRAFT_ATTEMPTS:
                    sleep(LOCATE_DRAFT_DELAY)
            if draft is None or draft.get("id") is None:
                raise ReleaseError(f"Created draft release for {tag} could not be located via GitHub API")
        else:
            res = runner(
                [
                    "gh", "release", "edit", tag,
                    "--repo", repo,
                    "--target", commit,
                    "--title", title,
                    "--notes", notes,
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            if res.returncode != 0:
                raise ReleaseError(f"gh release edit on existing draft failed: {(res.stderr or '').strip()}")

        draft_id = draft["id"]

        # 8. Upload all four assets with --clobber
        res = runner(
            ["gh", "release", "upload", tag, "--repo", repo, "--clobber", *(str(p) for p in asset_paths)],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise ReleaseError(f"gh release upload failed: {(res.stderr or '').strip()}")

        # 9. Fetch draft by release ID and verify uploaded asset state, exact size, and sha256 digest
        res = runner(
            ["gh", "api", f"repos/{repo}/releases/{draft_id}"],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise ReleaseError(f"Failed to fetch draft release {draft_id}: {(res.stderr or '').strip()}")
        try:
            draft_payload = json.loads(res.stdout or "{}")
        except json.JSONDecodeError as exc:
            raise ReleaseError(f"Invalid JSON fetching draft release {draft_id}: {exc}") from None
        verify_uploaded_assets(draft_payload, expected_files)

        # 10. Promote draft to published latest release
        res = runner(
            ["gh", "release", "edit", tag, "--repo", repo, "--draft=false", "--latest"],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            raise ReleaseError(f"Failed to promote draft release {tag}: {(res.stderr or '').strip()}")

        return {
            "tag": tag,
            "version": version,
            "build": build_number,
            "commit": commit,
            "repo": repo,
            "assets": sorted(expected_files.keys()),
        }
    finally:
        shutil.rmtree(work, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build, sign, notarize, and publish MacControlLanes.app releases.")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--check", action="store_true", help="Run preflight checks only")
    action.add_argument("--publish", action="store_true", help="Build, notarize, sign, verify, and publish release")
    action.add_argument("--init-metadata-key", action="store_true", help="Generate RSA-3072 metadata signing key pair")
    parser.add_argument("--version", help="Release version in X.Y.Z format (required with --publish)")
    parser.add_argument("--repo", default=DEFAULT_REPO, help=f"GitHub repo OWNER/NAME (default: {DEFAULT_REPO})")
    parser.add_argument("--notary-env", type=Path, default=None, help=f"Path to notary.env (default: {DEFAULT_NOTARY_ENV})")
    parser.add_argument("--metadata-key", type=Path, default=None, help=f"Path to RSA private key (default: {DEFAULT_METADATA_KEY})")
    parser.add_argument("--pub-out", type=Path, default=DEFAULT_PUB_PEM, help="Path for public PEM output (--init-metadata-key)")
    parser.add_argument("--force", action="store_true", help="Allow --init-metadata-key to overwrite an existing key")
    args = parser.parse_args(argv)

    if args.init_metadata_key:
        key_dest = args.metadata_key or Path(os.environ.get("MANIFEST_RSA_KEY") or DEFAULT_METADATA_KEY)
        digest = init_metadata_key(key_path=key_dest, pub_path=args.pub_out, force=args.force)
        print(f"Wrote private key: {key_dest} (mode 0600)")
        print(f"Wrote public PEM:  {args.pub_out}")
        print(f"SPKI DER SHA-256:  {digest}")
        return 0

    if args.check:
        ctx = preflight(
            repo=args.repo,
            version=args.version,
            notary_env_path=args.notary_env,
            metadata_key_path=args.metadata_key,
        )
        next_build = compute_build_number(args.repo, ctx["latest_release"])
        print(f"OK   Preflight passed for {ctx['repo']} @ {ctx['commit'][:12]}")
        print(f"INFO Signing identity: {ctx['identity']}")
        print(f"INFO Metadata key SHA-256: {ctx['pub_sha256']}")
        print(f"INFO Latest published: {ctx['latest_version'] or 'none'} | Next BUILD_NUMBER: {next_build}")
        if ctx["draft_release"]:
            print(f"INFO Existing draft for v{args.version} (id={ctx['draft_release'].get('id')}) will be resumed")
        return 0

    if not args.version:
        parser.error("--publish requires --version X.Y.Z")
    result = publish(
        version=args.version,
        repo=args.repo,
        notary_env_path=args.notary_env,
        metadata_key_path=args.metadata_key,
    )
    print(f"Published {result['tag']} (build {result['build']}) to {result['repo']} ({', '.join(result['assets'])})")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except ReleaseError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        raise SystemExit(1)
