"""Shared staged-output, inventory, and signature policy checks. macOS system Python."""

import hashlib
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[2]
BASE_ID = "com.mac-control-lanes.app"
TAB_GROUPS = "Contents/Resources/tab-groups-extension"
TAB_GROUP_FILES = ("manifest.json", "background.js")
GUARDIAN_APP = "Contents/Helpers/MCLLockScreenGuardian.app"
GUARDIAN = GUARDIAN_APP + "/Contents/MacOS/MCLLockScreenGuardian"
AUTHPLUGIN_BUNDLE = "Contents/Library/Security/MCLAuthorizationPlugin.bundle"
AUTHPLUGIN = AUTHPLUGIN_BUNDLE + "/Contents/MacOS/MCLAuthorizationPlugin"
# The authorization plug-in is loaded into SecurityAgent/authorizationhost: pure C/Obj-C, no Swift runtime, no GUI stack.
AUTHPLUGIN_DYLIBS = frozenset({
    "/System/Library/Frameworks/Security.framework/Versions/A/Security",
    "/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation",
    "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation",
    "/System/Library/Frameworks/SystemConfiguration.framework/Versions/A/SystemConfiguration",
    "/usr/lib/libobjc.A.dylib",
    "/usr/lib/libSystem.B.dylib",
})
AUTHPLUGIN_EXPORTS = ["_AuthorizationPluginCreate"]


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def output_dir(raw, mode):
    path = Path(raw).resolve()
    real_home = Path(pwd.getpwuid(os.getuid()).pw_dir).resolve()
    lowered = [part.lower() for part in path.parts]
    forbidden = {"applications", "keychains", "launchagents", "launchdaemons", ".git"}
    require(not any(part in forbidden or part.endswith(".app") for part in lowered), "Refusing an install/system directory")
    require(not any(part == "library" and index == 1 for index, part in enumerate(lowered)), "Refusing /Library")
    require(not (lowered[1:2] == ["system"] or "/.local/share/mac-control-lanes/" in (str(path).lower() + "/")), "Refusing installed state")
    require(path != real_home and path not in ROOT.parents and path != ROOT, "Expected a dedicated output directory")
    if ROOT in path.parents:
        require(ROOT / "out" in path.parents, "In the checkout use out/<name>")
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    marker = path / ".mcl-build-root"
    if any(path.iterdir()):
        require(not marker.is_symlink() and marker.is_file() and marker.read_text() == mode + "\n", "Not an isolated build directory for " + mode)
    else:
        with marker.open("x") as stream:
            stream.write(mode + "\n")
    for item in (".swift-scratch", "bin", ".building", "manifest.json", "MacControlLanes.app", "MacControlLanes Dev.app"):
        require(not (path / item).is_symlink(), "Unexpected symlink in output: " + item)
    print(path)


def check_authplugin_linkage(dylibs, exports):
    """Exact policy for the authorization plug-in's load commands and exported symbols."""
    unexpected = sorted(set(dylibs) - AUTHPLUGIN_DYLIBS)
    require(not unexpected, f"Unexpected authorization plug-in linkage: {unexpected}")
    require("/System/Library/Frameworks/Security.framework/Versions/A/Security" in dylibs, "Authorization plug-in must link Security")
    require(sorted(exports) == AUTHPLUGIN_EXPORTS, f"Unexpected authorization plug-in exports: {sorted(exports)}")


def signing_identifier(bundle_id, relative):
    if relative == "Contents/MacOS/MacControlLanes":
        return bundle_id
    if relative == GUARDIAN:
        return bundle_id + ".guardian"
    if relative == AUTHPLUGIN:
        return bundle_id + ".authplugin"
    return bundle_id + "." + Path(relative).name


def stage_tab_groups(app):
    destination = app / TAB_GROUPS
    destination.mkdir(mode=0o700)
    destination.chmod(0o700)
    for name in TAB_GROUP_FILES:
        target = destination / name
        shutil.copyfile(ROOT / "packaging/tab-groups-extension" / name, target)
        target.chmod(0o644)


def nested_info(bundle_id, version, build):
    """Exact Info.plist policies for the nested guardian app and authorization plug-in."""
    guardian = dict(CFBundleIdentifier=bundle_id + ".guardian", CFBundleExecutable="MCLLockScreenGuardian",
                    CFBundleName="MCLLockScreenGuardian", CFBundlePackageType="APPL", CFBundleInfoDictionaryVersion="6.0",
                    CFBundleShortVersionString=version, CFBundleVersion=build, LSMinimumSystemVersion="15.0", LSUIElement=True)
    template = (ROOT / "plugin/Info.plist.in").read_text()
    for key, value in (("__BUNDLE_ID__", bundle_id + ".authplugin"), ("__VERSION__", version), ("__BUILD__", build)):
        template = template.replace(key, value)
    return {GUARDIAN_APP + "/Contents/Info.plist": guardian,
            AUTHPLUGIN_BUNDLE + "/Contents/Info.plist": plistlib.loads(template.encode())}


def contents(app, arch, vm, mode):
    require(mode in ("dev", "release") and arch in ("arm64", "x86_64") and vm in ("0", "1"), "Invalid build policy")
    require(vm == "0" or arch == "arm64", "VM requires arm64")
    name = "MacControlLanes" + (" Dev" if mode == "dev" else "")
    bundle_id = BASE_ID + (".dev" if mode == "dev" else "")
    require(app.name == name + ".app" and app.is_dir() and not app.is_symlink(), "Unexpected app bundle")
    main = "Contents/MacOS/MacControlLanes"
    login = f"Contents/Library/LaunchAgents/{bundle_id}.login.plist"
    binaries = [main, "Contents/Helpers/lanesctl", "Contents/Helpers/lanes-login"]
    if vm == "1":
        binaries.append("Contents/Helpers/lanes-vm")
    binaries += [GUARDIAN, AUTHPLUGIN]
    nested = [GUARDIAN_APP, AUTHPLUGIN_BUNDLE]
    expected = set(binaries + [login, "Contents/Resources/inbox.py", "Contents/Info.plist", "Contents/Resources/AppIcon.icns", "Contents/_CodeSignature/CodeResources"] +
                   [f"{item}/Contents/{leaf}" for item in nested for leaf in ("Info.plist", "_CodeSignature/CodeResources")])
    expected.update(f"{TAB_GROUPS}/{name}" for name in TAB_GROUP_FILES)
    shipped = plistlib.loads((app / "Contents/Info.plist").read_bytes()).get("CFBundleShortVersionString", "")
    if mode == "release" and re.fullmatch(r"2\.0\.[0-3]", shipped) and not (app / "Contents/Resources/inbox.py").exists():
        expected.remove("Contents/Resources/inbox.py")  # releases before the optional inbox
    if mode == "release" and (app / "Contents/CodeResources").exists():
        expected.add("Contents/CodeResources")
    directories = {str(parent) for item in expected for parent in Path(item).parents}
    seen = set()
    for item in [app, *app.rglob("*")]:
        relative = str(item.relative_to(app))
        permissions = item.lstat().st_mode
        require(not item.is_symlink() and not permissions & 0o7022, f"Unsafe mode: {relative}")
        if stat.S_ISDIR(permissions):
            require(relative in directories, f"Unexpected directory: {relative}")
        else:
            require(stat.S_ISREG(permissions) and relative in expected, f"Unexpected file: {relative}")
            require(bool(permissions & 0o111) == (relative in binaries), f"Wrong executable mode: {relative}")
            seen.add(relative)
    require(expected == seen, f"Missing from bundle: {sorted(expected - seen)}")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    template = plistlib.loads((ROOT / "packaging/Info.plist").read_bytes())
    template.update(CFBundleIdentifier=bundle_id, CFBundleName=name, CFBundleDisplayName=name,
                    CFBundleVersion=info.get("CFBundleVersion"), CFBundleShortVersionString=info.get("CFBundleShortVersionString"))
    require(plistlib.dumps(info) == plistlib.dumps(template), "Info.plist differs from bundle policy")
    require(re.fullmatch(r"[1-9][0-9]{0,3}", info["CFBundleVersion"]) and re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", info["CFBundleShortVersionString"]), "Invalid bundle version")
    for relative, policy in nested_info(bundle_id, info["CFBundleShortVersionString"], info["CFBundleVersion"]).items():
        require(plistlib.dumps(plistlib.loads((app / relative).read_bytes())) == plistlib.dumps(policy), f"Unexpected nested Info.plist: {relative}")
    agent = {"Label": bundle_id + ".login", "BundleProgram": "Contents/Helpers/lanes-login", "RunAtLoad": True, "LimitLoadToSessionType": "Aqua"}
    require(plistlib.dumps(plistlib.loads((app / login).read_bytes())) == plistlib.dumps(agent), "Unexpected login item policy")
    for relative in binaries:
        binary = app / relative
        slices = subprocess.check_output(["/usr/bin/lipo", "-archs", binary], text=True).split()
        require(slices == [arch], f"Unexpected slices: {relative}: {slices}")
        meta = subprocess.check_output(["/usr/bin/codesign", "-dvvv", "--arch", arch, binary], stderr=subprocess.STDOUT, text=True)
        identifier = signing_identifier(bundle_id, relative)
        require(f"Identifier={identifier}" in meta.splitlines() and re.search(r"flags=0x[\da-f]+\([^)]*\bruntime\b", meta), f"Bad signing identity/runtime: {relative}")
        proc = subprocess.run(["/usr/bin/codesign", "--display", "--arch", arch, "--entitlements", "-", "--xml", binary], stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True)
        actual = plistlib.loads(proc.stdout) if proc.stdout else {}
        entitlement = ("com.apple.security.automation.apple-events" if relative == main else
                       "com.apple.security.virtualization" if binary.name == "lanes-vm" else None)
        require(plistlib.dumps(actual) == plistlib.dumps({entitlement: True} if entitlement else {}), f"Unexpected entitlements: {relative}")
        if mode == "release":
            require(re.search(r"^Timestamp=.+$", meta, re.M), f"No secure timestamp: {relative}")
        commands = subprocess.check_output(["/usr/bin/otool", "-l", binary], text=True).split("Load command ")[1:]
        target = [block for block in commands if re.search(r"\bcmd LC_BUILD_VERSION\b", block)]
        require(len(target) == 1 and re.search(r"\bplatform (?:1|macos)\s", target[0], re.I) and
                re.search(r"\bminos 15\.0(?:\.0)?\s", target[0]), f"Wrong deployment target: {relative}")
        dylibs = []
        for block in commands:
            if re.search(r"\bcmd LC_(?:LOAD(?:_WEAK|_UPWARD)?|REEXPORT|LAZY_LOAD)_DYLIB\b", block):
                require(re.search(r"^\s+name (?:/System/Library/|/usr/lib/|@rpath/libswift[^/ ]*\.dylib \(offset)", block, re.M)
                        and "/../" not in block, f"Non-system dylib: {relative}")
                dylibs.append(re.search(r"^\s+name (.+) \(offset [0-9]+\)$", block, re.M)[1])
            if re.search(r"\bcmd LC_RPATH\b", block):
                require(relative != AUTHPLUGIN and re.search(r"^\s+path /usr/lib/swift \(offset", block, re.M), f"Unsafe runtime search path: {relative}")
        header = subprocess.check_output(["/usr/bin/otool", "-hv", binary], text=True)
        require(re.search(r"\b" + ("BUNDLE" if relative == AUTHPLUGIN else "EXECUTE") + r"\b", header), f"Unexpected Mach-O file type: {relative}")
        if relative == AUTHPLUGIN:
            exports = subprocess.check_output(["/usr/bin/nm", "-gjU", binary], text=True).split()
            check_authplugin_linkage(dylibs, exports)
    return info, binaries


def digest(path):
    with path.open("rb") as stream:
        result = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(block)
        return result.hexdigest()


def clean_rpaths(binary):
    load_commands = subprocess.check_output(["/usr/bin/otool", "-l", binary], text=True)
    changes = []
    for block in load_commands.split("Load command ")[1:]:
        if re.search(r"\bcmd LC_RPATH\b", block):
            path = re.search(r"^\s+path (.+) \(offset [0-9]+\)$", block, re.M)
            require(path is not None, "Unrecognized runtime search path")
            if path[1] != "/usr/lib/swift":
                changes.extend(["-delete_rpath", path[1]])
    if changes:
        subprocess.run(["/usr/bin/install_name_tool", *changes, binary], check=True)


def manifest(arguments):
    app, arch, vm, commit, dirty, config, swift = arguments
    app = Path(app)
    mode = "dev" if app.name == "MacControlLanes Dev.app" else "release"
    info, binaries = contents(app, arch, vm, mode)
    print(json.dumps(dict(schema=1, mode=mode, version=info["CFBundleShortVersionString"], build=int(info["CFBundleVersion"]),
                          bundleID=info["CFBundleIdentifier"], commit=commit, dirty=dirty == "true", arch=arch, withVM=vm == "1",
                          configuration=config, swiftVersion=swift, sha256={name: digest(app / name) for name in binaries}), indent=2))


def check_manifest(out, app):
    record = json.loads((out / "manifest.json").read_bytes())
    mode = (out / ".mcl-build-root").read_text().strip()
    arch = os.uname().machine
    require(record["arch"] == arch and type(record["withVM"]) is bool and record["mode"] == mode, "Manifest/bundle policy mismatch")
    info, binaries = contents(app, arch, "1" if record["withVM"] else "0", mode)
    require(record["schema"] == 1 and record["version"] == info["CFBundleShortVersionString"] and
            record["build"] == int(info["CFBundleVersion"]) and record["bundleID"] == info["CFBundleIdentifier"], "Manifest/bundle version mismatch")
    require(record["sha256"] == {name: digest(app / name) for name in binaries}, "Signed binary digest mismatch")
    require(os.readlink(out / "bin/lanesctl") == f"../{app.name}/Contents/Helpers/lanesctl", "Incorrect CLI launcher")
    return binaries


def smoke(out, app):
    binaries = check_manifest(out, app)
    with tempfile.TemporaryDirectory(prefix="mcl smoke ", dir=out) as raw:
        work = Path(raw)
        home, state, temp, config, data = [work / item for item in ("Test Home", "Synthetic State", "tmp", "config", "data")]
        for path in (home, state, temp, config, data):
            path.mkdir(mode=0o700)
        env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "HOME": str(home), "CFFIXED_USER_HOME": str(home),
               "TMPDIR": str(temp) + "/", "MCL_STATE_DIR": str(state), "MCL_CONFIG_DIR": str(config), "MCL_DATA_DIR": str(data),
               "XDG_CONFIG_HOME": str(config), "XDG_DATA_HOME": str(data), "XDG_STATE_HOME": str(state), "XDG_CACHE_HOME": str(temp)}
        # The authorization plug-in is a loadable MH_BUNDLE, not an executable; smoke.sh audits its linkage/exports.
        executables = [name for name in binaries if name != AUTHPLUGIN]
        for name in executables:
            json_output = name == GUARDIAN
            print(f"--self-test: {Path(name).name}" + (" (JSON)" if json_output else ""), flush=True)
            command = out / "bin/lanesctl" if name.endswith("/lanesctl") else app / name
            with subprocess.Popen([command, "--self-test"], env=env, cwd=home, stdin=subprocess.DEVNULL, start_new_session=True,
                                  stdout=subprocess.PIPE if json_output else None) as proc:
                try:
                    stdout, _ = proc.communicate(timeout=30)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    raise SystemExit(f"Self-test timed out: {name}")
                require(proc.returncode == 0, f"Self-test failed: {name}")
            if json_output:
                try:
                    json.loads(stdout)
                except ValueError:
                    raise SystemExit(f"Self-test did not print valid JSON: {name}")
                sys.stdout.buffer.write(stdout)
                sys.stdout.flush()
    print(f"Smoke passed ({os.uname().machine}, {len(executables)} executables).")


if __name__ == "__main__":
    command, *args = sys.argv[1:]
    if command == "output":
        output_dir(*args)
    elif command == "stage-tab-groups":
        stage_tab_groups(Path(*args))
    elif command == "manifest":
        manifest(args)
    elif command == "audit":
        bundle, *policy = args
        contents(Path(bundle), *policy)
    elif command == "smoke":
        smoke(*(Path(arg) for arg in args))
    elif command == "check-manifest":
        check_manifest(*(Path(arg) for arg in args))
    elif command == "clean-rpaths":
        clean_rpaths(*args)
    else:
        raise SystemExit("Unknown bundle command")
