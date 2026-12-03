import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

if __package__:
    from ._support import CONTRACTS, ROOT, isolated_env, unavailable
else:
    from _support import CONTRACTS, ROOT, isolated_env, unavailable


FIXTURES = Path(__file__).resolve().parent / "fixtures"


class IsolationContractTests(unittest.TestCase):
    def test_wire_denials_and_indeterminate_outcome_are_distinct(self):
        source = CONTRACTS.read_text(encoding="utf-8")
        for case, value in (
            ("foregroundDisallowed", "foreground_disallowed"),
            ("staleRef", "stale_ref"),
            ("sessionLocked", "session_locked"),
            ("outcomeUnknown", "outcome_unknown"),
            ("dispatchedUnverified", "dispatched_unverified"),
            ("refusedBeforeDispatch", "refused_before_dispatch"),
            ("borrowedTabCloseDenied", "borrowed_tab_close_denied"),
            ("privilegedFrameDenied", "privileged_frame_denied"),
            ("foreignContextDenied", "foreign_context_denied"),
        ):
            with self.subTest(case=case):
                self.assertRegex(source, rf'(?m)^\s*case {case} = "{value}"$')
        self.assertRegex(source, r"(?m)^\s*public static let maxSocketPathBytes = 100$")

    def test_forbidden_activation_shortcuts_are_absent_from_native_input(self):
        for path in sorted((ROOT / "Sources/MCLDesktopInput").glob("*.swift")):
            with self.subTest(file=path.name):
                self.assertIsNone(re.search(r"\b(SLPSPostEventRecordTo|activateWindowTargetOnly)\s*\(",
                                            path.read_text(encoding="utf-8")))


class NativeProbe(unittest.TestCase):
    fixture = None
    sources = ()
    module = None
    dependencies = ()

    @classmethod
    def setUpClass(cls):
        if sys.platform != "darwin" or not Path("/usr/bin/swift").is_file():
            cls.require_or_skip("Local macOS Swift toolchain is required for source probes")
        missing = [str(path) for path in cls.sources if not (ROOT / path).is_file()]
        if missing:
            cls.require_or_skip("Native source probe is waiting for " + ", ".join(missing))
        cls.temporary = tempfile.TemporaryDirectory(prefix="mcl-adversarial-probe-", dir="/tmp")
        try:
            cls.build_probe()
        except BaseException:
            cls.temporary.cleanup()
            raise

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    @classmethod
    def build_probe(cls):
        cls.root = Path(cls.temporary.name)
        cls.env = isolated_env(cls.root)
        cls.env["CLANG_MODULE_CACHE_PATH"] = str(cls.root / "module-cache")
        cls.env["SWIFTPM_MODULECACHE_OVERRIDE"] = str(cls.root / "module-cache")
        contracts = cls.root / "Sources/MCLContracts"
        probe = cls.root / "Sources/Probe"
        contracts.mkdir(parents=True)
        probe.mkdir()
        shutil.copyfile(CONTRACTS, contracts / CONTRACTS.name)
        shutil.copyfile(FIXTURES / cls.fixture, probe / "Fixture.swift")
        sources = ((ROOT / cls.module).glob("*.swift") if cls.module else (ROOT / path for path in cls.sources))
        for source in sorted(sources):
            if source.name != "main.swift" and "\n@main" not in "\n" + source.read_text(encoding="utf-8"):  # the probe has its own entry point
                shutil.copyfile(source, probe / source.name)
        targets = ['.target(name: "MCLContracts")']
        for index, dependency in enumerate(cls.dependencies):  # each may import the ones listed before it
            destination = cls.root / "Sources" / dependency
            destination.mkdir()
            for source in (ROOT / "Sources" / dependency).glob("*.swift"):
                shutil.copyfile(source, destination / source.name)
            targets.append(f'.target(name: "{dependency}", dependencies: {json.dumps(["MCLContracts", *cls.dependencies[:index]])})')
        dependencies = json.dumps(["MCLContracts", *cls.dependencies])
        targets.append(f'.executableTarget(name: "Probe", dependencies: {dependencies})')
        (cls.root / "Package.swift").write_text(
            '// swift-tools-version: 6.0\nimport PackageDescription\n'
            'let package = Package(name: "AdversarialProbe", platforms: [.macOS(.v15)], targets: [\n'
            + ',\n'.join(targets) + '\n'
            '])\n', encoding="utf-8",
        )
        build = ["/usr/bin/swift", "build", "--scratch-path", str(cls.root / "build"),
                 "--cache-path", str(cls.root / "cache"), "--config-path", str(cls.root / "config"),
                 "--security-path", str(cls.root / "state"), "--manifest-cache", "local", "--jobs", "2"]
        result = cls.command(*build, timeout=150)
        if result.returncode:
            output = result.stdout + result.stderr
            diagnostics = "\n".join(line for line in output.splitlines() if "error:" in line and len(line) < 1000)
            raise AssertionError("Local source probe did not build:\n" + (diagnostics or output[-5000:]))
        result = cls.command(*build, "--show-bin-path", timeout=20)
        if result.returncode:
            raise AssertionError(result.stderr)
        cls.binary = Path(result.stdout.strip()) / "Probe"

    @classmethod
    def require_or_skip(cls, reason):
        if os.environ.get("MCL_REQUIRE_ARTIFACTS") == "1":
            raise AssertionError(reason)
        raise unittest.SkipTest(reason)

    @classmethod
    def command(cls, *arguments, timeout):
        return subprocess.run(arguments, cwd=cls.root, env=cls.env, capture_output=True, text=True, timeout=timeout)

    def probe(self, scenario):
        result = self.command(str(self.binary), scenario, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.strip(), f"pass {scenario}")


class SocketIsolationTests(NativeProbe):
    fixture = "socket_guard.swift"
    module = "Sources/lanesctl"
    dependencies = ("MCLProtocol", "MCLSemantics", "MCLLockedUse")
    sources = tuple(f"Sources/lanesctl/{name}.swift" for name in (
        "CLIParser", "RuntimePaths", "SocketRelay", "TOMLConfigReader",
    ))

    def test_tmpdir_over_one_hundred_bytes_uses_bounded_fallback_without_connecting(self):
        self.probe("socket-length")


class DesktopIsolationTests(NativeProbe):
    fixture = "desktop_gates.swift"
    module = "Sources/MCLDesktopInput"
    dependencies = ("MCLRouting", "MCLDesktopObserve")
    sources = ("Sources/MCLDesktopInput/DesktopInputService.swift", "Sources/MCLDesktopInput/Verification.swift")

    def test_strict_mode_refuses_foreground_with_or_without_a_grant(self):
        self.probe("strict-foreground")

    def test_locked_session_refuses_before_target_resolution(self):
        self.probe("locked")

    def test_stale_receipt_and_stale_ref_refuse_before_preparing_dispatch(self):
        self.probe("stale")

    def test_uncertain_dispatch_stops_batch_and_cannot_replay(self):
        self.probe("uncertain")


class BrowserIsolationTests(NativeProbe):
    fixture = "browser_gates.swift"
    module = "Sources/MCLBrowserCDP"
    sources = ("Sources/MCLBrowserCDP/TabLedger.swift",)

    def test_forged_and_stolen_handles_do_not_reach_transport(self):
        self.probe("session-isolation")

    def test_borrowed_tab_cannot_be_closed_directly_or_during_cleanup(self):
        self.probe("borrowed-close")

    def test_paused_password_manager_oopif_is_resumed_and_detached_without_parent_loss(self):
        self.probe("privileged-oopif")

    def test_service_worker_commands_never_reach_transport(self):
        self.probe("service-worker")
