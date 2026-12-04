import hashlib
import importlib.util
import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent


def _load_publish_module():
    spec = importlib.util.spec_from_file_location("publish_release", HERE / "publish-release.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


pub_mod = _load_publish_module()


def completed(stdout="", stderr="", returncode=0):
    return subprocess.CompletedProcess([], returncode, stdout=stdout, stderr=stderr)


class PublishReleaseTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.work = Path(self.scratch.name)
        self.repo_root = self.work / "repo"
        (self.repo_root / "packaging").mkdir(parents=True)
        (self.repo_root / "packaging/BUILD_NUMBER").write_text("2000\n", encoding="utf-8")

        self.release_dir = self.work / "release-secrets"
        self.release_dir.mkdir(mode=0o700)
        self.asc_key = self.release_dir / "AuthKey_FAKEKEY123.p8"
        self.asc_key.write_text("-----BEGIN PRIVATE KEY-----\nFAKE\n-----END PRIVATE KEY-----\n", encoding="utf-8")
        os.chmod(self.asc_key, 0o600)

        self.priv_key = self.release_dir / "update-metadata-key.pem"
        self.pub_pem = self.repo_root / "packaging/update-root.pem"
        self.pub_sha256 = pub_mod.init_metadata_key(key_path=self.priv_key, pub_path=self.pub_pem)

        self.notary_env = self.release_dir / "notary.env"
        self.notary_env.write_text(
            f"ASC_KEY_FILE={self.asc_key}\n"
            "ASC_KEY_ID=FAKEKEY123\n"
            "ASC_ISSUER_ID=00000000-0000-0000-0000-000000000000\n"
            "TEAM_ID=ABCDE12345\n"
            f"MANIFEST_RSA_KEY={self.priv_key}\n",
            encoding="utf-8",
        )
        os.chmod(self.notary_env, 0o600)

    def test_init_metadata_key_permissions_and_overwrite_guard(self):
        key_dir = self.work / "new-keys"
        priv = key_dir / "meta.pem"
        pub = self.work / "out-pub.pem"
        digest = pub_mod.init_metadata_key(key_path=priv, pub_path=pub)
        self.assertEqual(len(digest), 64)
        self.assertEqual(stat.S_IMODE(key_dir.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(priv.stat().st_mode), 0o600)
        self.assertEqual(pub_mod.derive_public_key_sha256(pub), digest)
        with self.assertRaisesRegex(pub_mod.ReleaseError, "already exists"):
            pub_mod.init_metadata_key(key_path=priv, pub_path=pub)
        digest2 = pub_mod.init_metadata_key(key_path=priv, pub_path=pub, force=True)
        self.assertEqual(len(digest2), 64)
        self.assertNotEqual(digest, digest2)

    def test_load_credentials_enforces_0600_mode(self):
        os.chmod(self.notary_env, 0o644)
        with self.assertRaisesRegex(pub_mod.ReleaseError, "0600"):
            pub_mod.load_credentials(notary_env_path=self.notary_env, environ={})
        os.chmod(self.notary_env, 0o600)
        creds = pub_mod.load_credentials(notary_env_path=self.notary_env, environ={})
        self.assertEqual(creds["TEAM_ID"], "ABCDE12345")

    def test_published_tag_immutability_and_version_ordering(self):
        releases = [
            {"id": 10, "tag_name": "v2.0.0", "draft": False},
            {"id": 11, "tag_name": "v2.1.0", "draft": True},
        ]
        with self.assertRaisesRegex(pub_mod.ReleaseError, "already published"):
            pub_mod.analyze_releases(releases, "2.0.0")
        with self.assertRaisesRegex(pub_mod.ReleaseError, "greater than"):
            pub_mod.analyze_releases(releases, "1.9.9")

        info = pub_mod.analyze_releases(releases, "2.1.0")
        self.assertEqual(info["latest_version"], "2.0.0")
        self.assertEqual(info["draft_release"]["id"], 11)

        info2 = pub_mod.analyze_releases(releases, "2.2.0")
        self.assertIsNone(info2["draft_release"])

    def test_compute_build_number_uses_max_of_local_and_published(self):
        # No published release -> packaging/BUILD_NUMBER + 1
        self.assertEqual(
            pub_mod.compute_build_number("owner/repo", None, root=self.repo_root),
            2001,
        )

        # Published build higher than local -> published + 1
        latest = {"tag_name": "v2.0.0", "assets": [{"name": "release.json"}]}
        res = pub_mod.compute_build_number(
            "owner/repo",
            latest,
            root=self.repo_root,
            runner=lambda cmd, **kw: completed(json.dumps({"build": 2005})),
        )
        self.assertEqual(res, 2006)

        # Local build higher than published -> local + 1
        (self.repo_root / "packaging/BUILD_NUMBER").write_text("2010\n", encoding="utf-8")
        res2 = pub_mod.compute_build_number(
            "owner/repo",
            latest,
            root=self.repo_root,
            runner=lambda cmd, **kw: completed(json.dumps({"build": 2005})),
        )
        self.assertEqual(res2, 2011)

    def _make_publish_runner(
        self,
        *,
        existing_releases,
        version="2.1.0",
        commit="a" * 40,
        tamper_uploaded=None,
    ):
        calls = []
        uploaded_files = {}
        draft_state = {"releases": list(existing_releases), "next_id": 99}

        def runner(cmd, **kw):
            calls.append((cmd, kw))
            # Let real openssl run so key verification and signing are genuinely tested
            if cmd[0] == "/usr/bin/openssl":
                return subprocess.run(cmd, **kw)
            if cmd[0] == "git":
                if "status" in cmd:
                    return completed("")
                if "--abbrev-ref" in cmd:
                    return completed("main\n")
                if "fetch" in cmd:
                    return completed("")
                if "rev-parse" in cmd:
                    return completed(commit + "\n")
            if cmd[:2] == ["/usr/bin/xcrun", "notarytool"]:
                return completed("notarytool 1.0\n")
            if cmd[0] == "/usr/bin/security":
                return completed('  1) ABC123 "Developer ID Application: Example Corp (ABCDE12345)"\n')
            if cmd[0] == "gh":
                if cmd[1:3] == ["auth", "status"]:
                    return completed("Logged in")
                if cmd[1] == "api" and "releases?per_page=100" in cmd[2]:
                    return completed(json.dumps(draft_state["releases"]))
                if cmd[1:3] == ["release", "download"]:
                    return completed(json.dumps({"build": 2002}))
                if cmd[1:3] == ["release", "create"]:
                    tag = cmd[3]
                    draft_state["releases"].append({"id": draft_state["next_id"], "tag_name": tag, "draft": True, "assets": []})
                    return completed("")
                if cmd[1:3] == ["release", "upload"]:
                    for raw_path in cmd[cmd.index("--clobber") + 1:]:
                        p = Path(raw_path)
                        uploaded_files[p.name] = (p.stat().st_size, pub_mod.sha256_file(p))
                    return completed("")
                if cmd[1] == "api" and "/releases/" in cmd[2]:
                    assets = []
                    for name, (size, digest) in uploaded_files.items():
                        entry = {"name": name, "state": "uploaded", "size": size, "digest": f"sha256:{digest}"}
                        assets.append(entry)
                    if tamper_uploaded:
                        tamper_uploaded(assets)
                    return completed(json.dumps({"id": draft_state["next_id"], "draft": True, "assets": assets}))
                if cmd[1:3] == ["release", "edit"]:
                    return completed("")
            if cmd[0].endswith("build.sh"):
                build_dir = Path(cmd[2])
                build_dir.mkdir(parents=True, exist_ok=True)
                (build_dir / ".mcl-build-root").write_text("release\n", encoding="utf-8")
                return completed("Verified")
            if cmd[0].endswith("smoke.sh"):
                return completed("Smoke passed")
            if cmd[0].endswith("notarize.sh"):
                build_dir = Path(cmd[1])
                dist = build_dir / "dist"
                dist.mkdir(parents=True, exist_ok=True)
                archive = dist / f"MacControlLanes-{version}.zip"
                archive.write_bytes(b"PK\x05\x06" + b"\x00" * 18)
                sha = pub_mod.sha256_file(archive)
                (dist / "SHA256SUMS").write_text(f"{sha}  {archive.name}\n", encoding="utf-8")
                (dist / "release.json").write_text(
                    json.dumps(
                        {
                            "schema": 1,
                            "channel": "stable",
                            "bundleID": "com.mac-control-lanes.app",
                            "team": "ABCDE12345",
                            "tag": f"v{version}",
                            "version": version,
                            "commit": commit,
                            "build": 2003,
                            "arch": "arm64",
                            "asset": archive.name,
                            "bytes": archive.stat().st_size,
                            "sha256": sha,
                            "notaryID": "12345678-1234-1234-1234-123456789abc",
                        }
                    ),
                    encoding="utf-8",
                )
                return completed("Stapled")
            if cmd[0].endswith("check-archive.sh"):
                return completed("Verified archive")
            raise AssertionError(f"Unexpected command: {cmd}")

        return runner, calls

    def test_publish_fresh_draft_verifies_and_promotes(self):
        existing = [{"id": 1, "tag_name": "v2.0.0", "draft": False, "assets": [{"name": "release.json"}]}]
        runner, calls = self._make_publish_runner(existing_releases=existing, version="2.1.0")
        result = pub_mod.publish(
            version="2.1.0",
            repo="owner/repo",
            notary_env_path=self.notary_env,
            pub_pem_path=self.pub_pem,
            root=self.repo_root,
            environ={},
            runner=runner,
            temp_parent=self.work,
        )
        self.assertEqual(result["tag"], "v2.1.0")
        self.assertEqual(result["build"], 2003)
        build_call = next(kw for cmd, kw in calls if cmd[0].endswith("build.sh"))
        self.assertEqual(build_call["env"]["VERSION"], "2.1.0")
        self.assertEqual(build_call["env"]["BUILD_NUMBER"], "2003")
        check_call = next(kw for cmd, kw in calls if cmd[0].endswith("check-archive.sh"))
        self.assertEqual(check_call["env"]["MANIFEST_PUBLIC_KEY_SHA256"], self.pub_sha256)
        gh_cmds = [cmd for cmd, _ in calls if cmd[0] == "gh"]
        self.assertTrue(any(cmd[1:3] == ["release", "create"] and "--draft" in cmd for cmd in gh_cmds))
        self.assertTrue(any(cmd[1:3] == ["release", "upload"] and "--clobber" in cmd for cmd in gh_cmds))
        self.assertTrue(any(cmd[1:3] == ["release", "edit"] and "--draft=false" in cmd and "--latest" in cmd for cmd in gh_cmds))

    def test_publish_resumes_existing_draft_without_recreating(self):
        existing = [
            {"id": 1, "tag_name": "v2.0.0", "draft": False, "assets": [{"name": "release.json"}]},
            {"id": 42, "tag_name": "v2.1.0", "draft": True, "assets": []},
        ]
        runner, calls = self._make_publish_runner(existing_releases=existing, version="2.1.0")
        pub_mod.publish(
            version="2.1.0",
            repo="owner/repo",
            notary_env_path=self.notary_env,
            pub_pem_path=self.pub_pem,
            root=self.repo_root,
            environ={},
            runner=runner,
            temp_parent=self.work,
        )
        gh_cmds = [cmd for cmd, _ in calls if cmd[0] == "gh"]
        self.assertFalse(any(cmd[1:3] == ["release", "create"] for cmd in gh_cmds))
        self.assertTrue(any(cmd[1:3] == ["api", "repos/owner/repo/releases/42"] for cmd in gh_cmds))
        self.assertTrue(any(cmd[1:3] == ["release", "edit"] and "--draft=false" in cmd for cmd in gh_cmds))

    def test_digest_or_size_mismatch_blocks_promotion(self):
        cases = (
            ("digest", lambda assets: assets[0].update({"digest": "sha256:" + "0" * 64})),
            ("size", lambda assets: assets[0].update({"size": 999999})),
            ("state", lambda assets: assets[0].update({"state": "starter"})),
            ("extra", lambda assets: assets.append({"name": "rogue.zip", "state": "uploaded", "size": 1, "digest": "sha256:" + "1" * 64})),
        )
        for label, tamper in cases:
            with self.subTest(case=label):
                runner, calls = self._make_publish_runner(existing_releases=[], version="2.1.0", tamper_uploaded=tamper)
                with self.assertRaises(pub_mod.ReleaseError):
                    pub_mod.publish(
                        version="2.1.0",
                        repo="owner/repo",
                        notary_env_path=self.notary_env,
                        pub_pem_path=self.pub_pem,
                        root=self.repo_root,
                        environ={},
                        runner=runner,
                        temp_parent=self.work,
                    )
                gh_cmds = [cmd for cmd, _ in calls if cmd[0] == "gh"]
                self.assertFalse(
                    any(cmd[1:3] == ["release", "edit"] and "--draft=false" in cmd for cmd in gh_cmds),
                    f"Promotion should have been blocked on {label} mismatch",
                )


if __name__ == "__main__":
    unittest.main()
