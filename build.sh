#!/bin/bash
set -euo pipefail
unset CDPATH
umask 022

root=$(cd -- "$(dirname -- "$0")" && pwd -P)
fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# -le 2 ]] || fail 'Usage: ./build.sh [dev|release] [output_dir]'
mode=${1:-dev}
[[ $mode == dev || $mode == release ]] || fail 'Mode must be dev or release.'
arch=$(uname -m)
case $arch in arm64) default_vm=1;; x86_64) default_vm=0;; *) fail "Unsupported architecture: $arch";; esac
vm=${WITH_VM:-$default_vm}
[[ $vm == 0 || ($vm == 1 && $arch == arm64) ]] || fail 'WITH_VM must be 0 or 1; the VM requires arm64.'
version=${VERSION:-2.0.0}
build=${BUILD_NUMBER:-$(cat "$root/packaging/BUILD_NUMBER")}
[[ $version =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || fail 'Expected numeric major.minor.patch VERSION.'
[[ $build =~ ^[1-9][0-9]{0,3}$ ]] || fail 'Expected integer BUILD_NUMBER from 1 to 9999.'
name=MacControlLanes
id=com.mac-control-lanes.app
use_git_commit=true
if [[ -n ${MCL_BUILD_COMMIT:-} ]]; then
  [[ $MCL_BUILD_COMMIT =~ ^[0-9a-fA-F]{40}$ ]] || fail 'MCL_BUILD_COMMIT must be a 40-character hex commit SHA.'
  commit=$(printf '%s' "$MCL_BUILD_COMMIT" | tr 'A-F' 'a-f')
  dirty=false
  use_git_commit=false
else
  commit=$(git -C "$root" rev-parse --verify 'HEAD^{commit}')
  tree=$(git -C "$root" status --porcelain --untracked-files=normal)
  dirty=false; [[ -z $tree ]] || dirty=true
fi
derive_team_id() {
  local id_str=$1
  local found=''
  if [[ -n $id_str && $id_str != - ]]; then
    if [[ $id_str =~ \(([A-Z0-9]{10})\)[[:space:]]*$ ]]; then
      found=${BASH_REMATCH[1]}
    else
      local kc_args=()
      if [[ -n ${SIGNING_KEYCHAIN:-} ]]; then kc_args=("$SIGNING_KEYCHAIN"); fi
      local pem
      pem=$(/usr/bin/security find-certificate -c "$id_str" -p "${kc_args[@]}" 2>/dev/null || true)
      if [[ -n $pem ]]; then
        local subj
        subj=$(printf '%s\n' "$pem" | /usr/bin/openssl x509 -noout -subject -nameopt RFC2253 2>/dev/null || true)
        if [[ $subj =~ OU=([A-Z0-9]{10})(,|$) ]]; then
          found=${BASH_REMATCH[1]}
        fi
      fi
    fi
  fi
  printf '%s' "$found"
}
if [[ $mode == release ]]; then
  [[ -n ${SIGNING_IDENTITY:-} && $SIGNING_IDENTITY != - ]] || fail 'Release requires a Developer ID Application SIGNING_IDENTITY; ad-hoc is forbidden.'
  [[ $dirty == false ]] || fail 'Release requires a clean Git worktree.'
  config=${CONFIGURATION:-release}
  [[ $config == release ]] || fail 'Release signing requires CONFIGURATION=release.'
  sign_id=$SIGNING_IDENTITY
else
  name+=' Dev'; id+=.dev
  config=${CONFIGURATION:-debug}
  # Dev builds are ad-hoc unless a Developer ID identity is explicitly provided.
  sign_id=${SIGNING_IDENTITY:--}
fi
if [[ -n ${TEAM_ID:-} ]]; then
  [[ $TEAM_ID =~ ^[A-Z0-9]{10}$ ]] || fail 'TEAM_ID must be ten uppercase letters or digits.'
  team=$TEAM_ID
elif [[ $sign_id != - ]]; then
  team=$(derive_team_id "$sign_id")
  [[ $team =~ ^[A-Z0-9]{10}$ ]] || fail 'Could not derive a ten-character TEAM_ID from SIGNING_IDENTITY; set TEAM_ID explicitly.'
else
  team=''
fi
if [[ $sign_id == - ]]; then
  sign=(--sign - --timestamp=none)
else
  sign=(--sign "$sign_id" --timestamp)
  if [[ -n ${SIGNING_KEYCHAIN:-} ]]; then sign+=(--keychain "$SIGNING_KEYCHAIN"); fi
fi
[[ $config == debug || $config == release ]] || fail 'Expected CONFIGURATION=debug or release.'
audit="$root/scripts/v2/bundle.py"
out=$(/usr/bin/python3 -IB "$audit" output "${2:-$root/out/$mode}" "$mode")
scratch="$out/.swift-scratch"
mkdir "$out/.building" || fail 'Build locked; inspect .building before recovering an interrupted build.'
stage="$out/.building"
trap 'rm -rf -- "$stage"' EXIT
rm -f -- "$out/manifest.json"
mkdir -p "$scratch/tmp" "$scratch/home" "$out/bin"
export TMPDIR="$scratch/tmp/" CLANG_MODULE_CACHE_PATH="$scratch/module-cache" MACOSX_DEPLOYMENT_TARGET=15.0
swift_build() {
  HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" xcrun swift build --package-path "$root" \
    --scratch-path "$scratch" --cache-path "$scratch/cache" --config-path "$scratch/config" \
    --security-path "$scratch/security" --manifest-cache local --configuration "$config" "$@"
}
bin=$(swift_build --show-bin-path)
app="$stage/$name.app"; contents="$app/Contents"; plist="$contents/Info.plist"
helpers="$contents/Helpers"; agent="$contents/Library/LaunchAgents/$id.login.plist"
guardian="$helpers/MCLLockScreenGuardian.app"; guardian_plist="$guardian/Contents/Info.plist"
authplugin="$contents/Library/Security/MCLAuthorizationPlugin.bundle"; authplugin_plist="$authplugin/Contents/Info.plist"
mkdir -p "$contents/MacOS" "$helpers" "${agent%/*}" "$contents/Resources" "$guardian/Contents/MacOS" "$authplugin/Contents/MacOS"
products=(MacControlLanes lanesctl lanes-login MCLLockScreenGuardian)
if [[ $vm == 1 ]]; then products+=(lanes-vm); fi
for product in "${products[@]}"; do
  swift_build --product "$product"
  case $product in
    MacControlLanes) destination="$contents/MacOS/$product";;
    MCLLockScreenGuardian) destination="$guardian/Contents/MacOS/$product";;
    *) destination="$helpers/$product";;
  esac
  install -m 755 "$bin/$product" "$destination"
  /usr/bin/python3 -IB "$audit" clean-rpaths "$destination"
done
# Authorization plug-in: a pure C/Obj-C MH_BUNDLE (no Swift runtime, no AppKit), shipped inert.
if [[ $sign_id == - ]]; then
  plugin_defines=(-DMCL_EXPECTED_BROKER_ID="\"$id\"" -DMCL_ALLOW_ADHOC_PEER=1)
else
  plugin_defines=(-DMCL_EXPECTED_TEAM_ID="\"$team\"" -DMCL_EXPECTED_BROKER_ID="\"$id\"")
fi
mkdir -p "$scratch/authplugin"
xcrun --sdk macosx clang -arch "$arch" -mmacosx-version-min=15.0 -fobjc-arc -O2 -Wall -Wextra -Werror -fvisibility=hidden -bundle \
  "${plugin_defines[@]}" -Wl,-exported_symbol,_AuthorizationPluginCreate \
  -framework Security -framework Foundation -framework CoreFoundation -framework SystemConfiguration \
  "$root/plugin/MCLAuthorizationPlugin.m" "$root/plugin/MCLLeaseClient.m" -o "$scratch/authplugin/MCLAuthorizationPlugin"
install -m 755 "$scratch/authplugin/MCLAuthorizationPlugin" "$authplugin/Contents/MacOS/MCLAuthorizationPlugin"
sed -e "s/__BUNDLE_ID__/$id.authplugin/" -e "s/__VERSION__/$version/" -e "s/__BUILD__/$build/" \
  "$root/plugin/Info.plist.in" > "$scratch/authplugin/Info.plist"
install -m 644 "$scratch/authplugin/Info.plist" "$authplugin_plist"
# Lock-screen guardian: nested LSUIElement helper app.
rm -f -- "$scratch/guardian-Info.plist"
plutil -create xml1 "$scratch/guardian-Info.plist"
plutil -insert CFBundleIdentifier -string "$id.guardian" "$scratch/guardian-Info.plist"
plutil -insert CFBundleExecutable -string MCLLockScreenGuardian "$scratch/guardian-Info.plist"
plutil -insert CFBundleName -string MCLLockScreenGuardian "$scratch/guardian-Info.plist"
plutil -insert CFBundlePackageType -string APPL "$scratch/guardian-Info.plist"
plutil -insert CFBundleInfoDictionaryVersion -string 6.0 "$scratch/guardian-Info.plist"
plutil -insert CFBundleShortVersionString -string "$version" "$scratch/guardian-Info.plist"
plutil -insert CFBundleVersion -string "$build" "$scratch/guardian-Info.plist"
plutil -insert LSMinimumSystemVersion -string 15.0 "$scratch/guardian-Info.plist"
plutil -insert LSUIElement -bool true "$scratch/guardian-Info.plist"
install -m 644 "$scratch/guardian-Info.plist" "$guardian_plist"
install -m 644 "$root/packaging/Info.plist" "$plist"
install -m 644 "$root/packaging/Login.plist" "$agent"
install -m 644 "$root/packaging/inbox.py" "$contents/Resources/inbox.py"
install -m 644 "$root/packaging/AppIcon.icns" "$contents/Resources/AppIcon.icns"
/usr/bin/python3 -IB "$audit" stage-tab-groups "$app"
plutil -replace CFBundleIdentifier -string "$id" "$plist"
plutil -replace CFBundleName -string "$name" "$plist"
plutil -replace CFBundleDisplayName -string "$name" "$plist"
plutil -replace CFBundleShortVersionString -string "$version" "$plist"
plutil -replace CFBundleVersion -string "$build" "$plist"
plutil -replace Label -string "$id.login" "$agent"
plutil -lint "$plist" "$agent" "$guardian_plist" "$authplugin_plist" "$root"/packaging/*.entitlements
find "$app" -type d -exec chmod 755 {} +
sign_code() { /usr/bin/codesign --force --options runtime "${sign[@]}" "$@"; }
for product in lanesctl lanes-login; do sign_code --identifier "$id.$product" "$helpers/$product"; done
if [[ $vm == 1 ]]; then sign_code --identifier "$id.lanes-vm" --entitlements "$root/packaging/VM.entitlements" "$helpers/lanes-vm"; fi
# Nested code is signed inside-out with empty entitlements, before the outer app seals it.
sign_code --identifier "$id.guardian" "$guardian/Contents/MacOS/MCLLockScreenGuardian"
sign_code --identifier "$id.guardian" "$guardian"
sign_code --identifier "$id.authplugin" "$authplugin"
sign_code --entitlements "$root/packaging/App.entitlements" "$app"
/usr/bin/codesign --verify --strict --deep --all-architectures "$app"
if [[ $mode == dev && $sign_id != - ]]; then
  # Developer ID dev build: pin every signed part to Apple's Developer ID chain and TEAM_ID.
  developer_id="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$team\""
  parts=("$app" "$helpers/lanesctl" "$helpers/lanes-login" "$guardian" "$authplugin")
  identifiers=("$id" "$id.lanesctl" "$id.lanes-login" "$id.guardian" "$id.authplugin")
  if [[ $vm == 1 ]]; then parts+=("$helpers/lanes-vm"); identifiers+=("$id.lanes-vm"); fi
  for index in "${!parts[@]}"; do
    /usr/bin/codesign --verify --strict --all-architectures -R "=$developer_id and identifier \"${identifiers[index]}\"" "${parts[index]}"
  done
fi
if [[ $mode == release ]]; then
  TEAM_ID="$team" WITH_VM="$vm" "$root/scripts/v2/verify-release-code.sh" "$app"
  if [[ $use_git_commit == true ]]; then
    end_commit=$(git -C "$root" rev-parse HEAD)
    end_tree=$(git -C "$root" status --porcelain --untracked-files=normal)
    [[ $end_commit == "$commit" && -z $end_tree ]] || fail 'Source changed during release build.'
  fi
fi
/usr/bin/python3 -IB "$audit" manifest "$app" "$arch" "$vm" "$commit" "$dirty" "$config" "$(xcrun swift --version)" > "$stage/manifest.json"
rm -rf -- "$out/$name.app"
mv -- "$app" "$out/$name.app"
ln -sfn "../$name.app/Contents/Helpers/lanesctl" "$out/bin/lanesctl"
mv -- "$stage/manifest.json" "$out/manifest.json"
printf 'Verified %s\n' "$out/$name.app"
