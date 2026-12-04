#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$here/../.." && pwd -P)
pub="$root/packaging/update-root.pem"
[[ -f $pub ]] || { echo 'Provision the reviewed metadata verification key first.' >&2; exit 1; }
key_hash=$(/usr/bin/openssl rsa -pubin -in "$pub" -pubout -outform DER | shasum -a 256 | awk '{print $1}')
if [[ -n ${MANIFEST_PUBLIC_KEY_SHA256:-} ]]; then
  [[ $MANIFEST_PUBLIC_KEY_SHA256 =~ ^[a-f0-9]{64}$ ]] || { echo 'Provision the reviewed metadata verification key first.' >&2; exit 1; }
  [[ $key_hash == "$MANIFEST_PUBLIC_KEY_SHA256" ]] || { echo 'Unexpected metadata trust anchor.' >&2; exit 1; }
fi
key_description=$(/usr/bin/openssl rsa -pubin -in "$pub" -noout -text)
[[ $key_description == *'(3072 bit)'* ]] || { echo 'RSA-3072 metadata key required.' >&2; exit 1; }
if [[ $# == 1 && $1 == --key-only ]]; then exit 0; fi
[[ $# == 3 ]] || { echo 'Usage: verify-metadata.sh <dist_dir> <tag> <commit> | --key-only' >&2; exit 2; }
dist=$(cd "$1" && pwd -P); tag=$2; commit=$3
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && $commit =~ ^[0-9a-f]{40}$ && ${TEAM_ID:-} =~ ^[A-Z0-9]{10}$ ]] || exit 1
archive="MacControlLanes-${tag#v}.zip"
[[ $(stat -f %z "$dist/release.json.sig") == 384 ]] || { echo 'Invalid RSA-3072 signature length.' >&2; exit 1; }
/usr/bin/openssl dgst -sha256 -verify "$pub" -signature "$dist/release.json.sig" "$dist/release.json"
/usr/bin/python3 -IB - "$dist" "$tag" "$commit" "$archive" "$TEAM_ID" "${RELEASE_ARCH:-$(uname -m)}" <<'PY'
import hashlib, json, re, sys
from pathlib import Path
root, tag, commit, asset, team, arch = sys.argv[1:]; root = Path(root)
files = list(root.iterdir())
if {item.name for item in files} != {asset, 'release.json', 'release.json.sig', 'SHA256SUMS'} or any(item.is_symlink() or not item.is_file() for item in files):
    sys.exit('Unexpected release asset inventory')
manifest = json.loads((root / 'release.json').read_bytes())
digest = hashlib.sha256()
with (root / asset).open('rb') as stream:
    for block in iter(lambda: stream.read(1048576), b''): digest.update(block)
expected = dict(schema=1, channel='stable', bundleID='com.mac-control-lanes.app', team=team, arch=arch, tag=tag,
                version=tag[1:], commit=commit, asset=asset, bytes=(root / asset).stat().st_size, sha256=digest.hexdigest())
if any(type(manifest.get(key)) != type(value) or manifest[key] != value for key, value in expected.items()): sys.exit('Release identity/bytes mismatch')
if type(manifest.get('build')) != int or not 1 <= manifest['build'] <= 9999: sys.exit('Invalid build')
if not re.fullmatch(r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}', str(manifest.get('notaryID'))): sys.exit('Missing notary ID')
if (root / 'SHA256SUMS').read_bytes() != f'{digest.hexdigest()}  {asset}\n'.encode(): sys.exit('SHA256SUMS mismatch')
PY
