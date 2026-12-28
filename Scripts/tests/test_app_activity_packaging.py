"""Exercise the community activity switch without building, signing or publishing."""

import io
import json
from pathlib import Path
import plistlib
import shutil
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import community_release as release
from lib import verify_app_bundle as verify


class StagedBeforeSigning(Exception):
    pass


class ActivityPackagingTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name).resolve()
        self.app = self.directory / "input"
        self.manifest = Path("Contents/Resources/PrivacyInfo.xcprivacy")
        self.privacy = self.app / self.manifest
        self.privacy.parent.mkdir(parents=True)
        self.neutral = (release.ROOT / "Apps/Mac/Resources/PrivacyInfo.xcprivacy").read_bytes()
        self.privacy.write_bytes(self.neutral)
        config = json.loads((release.ROOT / "Distribution/sparkle.json").read_text())
        self.key = config["publicKey"]
        self.info = dict(CFBundleIdentifier=release.APP_ID, CFBundleShortVersionString="0.14.0",
                         ODFWebsiteURL="https://openduckframe.cn/",
                         ODFRepositoryURL="https://github.com/" + config["repository"],
                         SUFeedURL=config["feedUrl"], SUPublicEDKey=self.key,
                         SUEnableAutomaticChecks=True, SUScheduledCheckInterval=14400,
                         SUEnableSystemProfiling=False, SUVerifyUpdateBeforeExtraction=True,
                         SURequireSignedFeed=True)

    def stage(self, *flags):
        release.write_plist(self.app / "Contents/Info.plist", self.info)
        quick = Path("Contents/PlugIns") / release.EXTENSION
        (self.app / quick / "Contents/Resources").mkdir(parents=True)
        release.write_plist(self.app / quick / "Contents/Info.plist", {})
        (self.app / quick / self.manifest).write_bytes(self.neutral)
        (self.app / release.COMMAND).parent.mkdir()
        (self.app / release.COMMAND).write_bytes(b"")
        output = self.directory / "out"
        args = ["community_release.py", "--app", str(self.app),
                "--version", self.info["CFBundleShortVersionString"], "--build-number", "1",
                "--binary-source-commit", "0" * 40, "--notes", __file__,
                "--previous-feed", "unused", "--output", str(output), "--signing-keychain", "unused", *flags]

        def command(argv):
            tool = Path(argv[0]).name
            if tool == "security":
                return json.loads((release.ROOT / "Distribution/community-signing.json").read_text())["certificateSHA1"].upper()
            if tool == "generate_keys":
                return self.key
            if tool == "ditto":
                shutil.copytree(argv[1], argv[2])
            elif tool == "codesign":
                raise StagedBeforeSigning()
            else:
                self.assertIn(tool, ("verify_app_bundle.sh", "git"))

        with patch.object(sys, "argv", args), patch.object(release, "run", command):
            with self.assertRaises(StagedBeforeSigning):
                release.main()
        staged = output / "staging/OpenDuckFrame.app"
        self.assertEqual(release.plist(self.app / "Contents/Info.plist"), self.info)
        self.assertEqual(self.privacy.read_bytes(), self.neutral)
        self.assertEqual((staged / quick / self.manifest).read_bytes(), self.neutral)
        extension = release.plist(staged / quick / "Contents/Info.plist")
        self.assertNotIn("ODFAppActivityEnabled", extension)
        self.assertNotIn("SUScheduledCheckInterval", extension)
        info = release.plist(staged / "Contents/Info.plist")
        verify.verify_activity_privacy(staged, info)
        return info, (staged / self.manifest).read_bytes()

    def test_community_update_schedule(self):
        self.info["SUScheduledCheckInterval"] = 86400
        info, _ = self.stage()
        self.assertIs(info["SUEnableAutomaticChecks"], True)
        self.assertEqual(info["SUScheduledCheckInterval"], 4 * 60 * 60)
        self.assertIs(info["SUAutomaticallyUpdate"], False)

    def test_update_schedule_verification(self):
        verify.verify_update_schedule({})
        verify.verify_update_schedule(self.info)
        invalid = [
            {"SUScheduledCheckInterval": 14400},
            {k: v for k, v in self.info.items() if k != "SUScheduledCheckInterval"},
            dict(self.info, SUScheduledCheckInterval=86400),
            dict(self.info, SUScheduledCheckInterval="14400"),
            dict(self.info, SUEnableAutomaticChecks=False),
        ]
        for info in invalid:
            with self.subTest(info=info), self.assertRaises(verify.BundleError):
                verify.verify_update_schedule(info)

    def test_default_stays_neutral(self):
        info, privacy = self.stage()
        self.assertNotIn("ODFAppActivityEnabled", info)
        self.assertEqual(privacy, self.neutral)

    def test_explicit_flag_enables_only_main_app_with_separate_diagnostics(self):
        info, privacy = self.stage("--app-activity")
        self.assertIs(info["ODFAppActivityEnabled"], True)
        manifest = plistlib.loads(privacy)
        declarations = manifest.pop("NSPrivacyCollectedDataTypes")
        self.assertEqual(dict(manifest, NSPrivacyCollectedDataTypes=[]), plistlib.loads(self.neutral))
        expected = {"DeviceID", "ProductInteraction", "OtherDataTypes", "OtherDiagnosticData", "PerformanceData"}
        self.assertEqual({row["NSPrivacyCollectedDataType"] for row in declarations},
                         {"NSPrivacyCollectedDataType" + name for name in expected})
        for item in declarations:
            diagnostic = item["NSPrivacyCollectedDataType"].endswith(("OtherDiagnosticData", "PerformanceData"))
            self.assertIs(item["NSPrivacyCollectedDataTypeLinked"], not diagnostic)
            self.assertIs(item["NSPrivacyCollectedDataTypeTracking"], False)
            purpose = "AppFunctionality" if diagnostic else "Analytics"
            self.assertEqual(item["NSPrivacyCollectedDataTypePurposes"], ["NSPrivacyCollectedDataTypePurpose" + purpose])

    def test_old_community_build_does_not_declare_performance(self):
        self.info["CFBundleShortVersionString"] = "0.13.1"
        info, privacy = self.stage("--app-activity")
        rows = plistlib.loads(privacy)["NSPrivacyCollectedDataTypes"]
        self.assertEqual({row["NSPrivacyCollectedDataType"] for row in rows},
                         {"NSPrivacyCollectedDataType" + category for category in
                          ("DeviceID", "ProductInteraction", "OtherDataTypes", "OtherDiagnosticData")})
        with self.assertRaises(verify.BundleError):
            verify.verify_activity_privacy(self.directory / "out/staging/OpenDuckFrame.app",
                                               dict(info, CFBundleShortVersionString="0.14.0"))

    def test_performance_cannot_be_linked_tracked_or_used_as_analytics(self):
        release.configure_activity(self.app, self.info, True)
        manifest = release.plist(self.privacy)
        rows = manifest["NSPrivacyCollectedDataTypes"]
        perf = next(row for row in rows if row["NSPrivacyCollectedDataType"].endswith("PerformanceData"))
        for change in (dict(NSPrivacyCollectedDataTypeLinked=True),
                       dict(NSPrivacyCollectedDataTypeTracking=True),
                       dict(NSPrivacyCollectedDataTypePurposes=["NSPrivacyCollectedDataTypePurposeAnalytics"])):
            with self.subTest(change=change), self.assertRaises(verify.BundleError):
                updated = [dict(row, **change) if row is perf else row for row in rows]
                release.write_plist(self.privacy, dict(manifest, NSPrivacyCollectedDataTypes=updated))
                verify.verify_activity_privacy(self.app, self.info)

    def test_switch_is_not_inherited(self):
        release.configure_activity(self.app, self.info, True)
        release.configure_activity(self.app, self.info, False)
        self.assertNotIn("ODFAppActivityEnabled", self.info)
        self.assertEqual(release.plist(self.privacy), plistlib.loads(self.neutral))

    def test_custom_feed_blocked_before_staging(self):
        self.info["SUFeedURL"] = "https://example.invalid/updates"
        with patch.object(sys, "stderr", io.StringIO()) as error, self.assertRaises(SystemExit):
            self.stage("--app-activity")
        self.assertIn("official community", error.getvalue())
        self.assertFalse((self.directory / "out").exists())

    def test_enabled_verification_requires_pinned_signature(self):
        release.configure_activity(self.app, self.info, True)
        self.info.update(CFBundleName="OpenDuckFrame", CFBundleDisplayName="OpenDuckFrame",
                         SPProductName="OpenDuckFrame", CFBundleExecutable="OpenDuckFrame",
                         LSMinimumSystemVersion="14.0")
        release.write_plist(self.app / "Contents/Info.plist", self.info)
        (self.app / "Contents/MacOS").mkdir()
        (self.app / "Contents/MacOS/OpenDuckFrame").touch()
        lock = self.directory / "lock.json"
        lock.write_text(json.dumps({"target": {"arch": "arm64", "macos_min": "14.0"}}))
        with self.assertRaisesRegex(verify.BundleError, "community signature"):
            verify.verify_bundle(self.app, lock, {}, verify_codesign=False)
        with patch.object(verify, "run", side_effect=verify.BundleError("wrong identity")) as check:
            with self.assertRaisesRegex(verify.BundleError, "wrong identity"):
                verify.verify_bundle(self.app, lock, {})
        self.assertEqual(check.call_args.args[0][:3], ["codesign", "--verify", "--strict"])
        self.assertIn("certificate root =", check.call_args.args[0][3])

    def test_reject_wrong_channel_and_old_binary(self):
        release.configure_activity(self.app, self.info, True)
        invalid = dict(CFBundleIdentifier="another.app", CFBundleShortVersionString="0.12.5",
                       ODFWebsiteURL="", ODFRepositoryURL="", SUFeedURL="https://example.invalid",
                       SUPublicEDKey="", SUEnableSystemProfiling=True, SURequireSignedFeed=False,
                       SUVerifyUpdateBeforeExtraction=False,
                       ODFAppActivityEnabled=1)
        for key, value in invalid.items():
            with self.subTest(key=key), self.assertRaises(verify.BundleError):
                verify.verify_activity_privacy(self.app, {**self.info, key: value})

    def test_invalid_disclosures_rejected(self):
        with self.assertRaises(verify.BundleError):
            verify.verify_activity_privacy(self.app, dict(self.info, ODFAppActivityEnabled=True))
        release.configure_activity(self.app, self.info, True)
        with self.assertRaises(verify.BundleError):
            verify.verify_activity_privacy(self.app, dict(self.info, ODFAppActivityEnabled=False))
        manifest = release.plist(self.privacy)
        rows = manifest["NSPrivacyCollectedDataTypes"]
        for change in (rows[:-1], rows + rows[:1], [*rows[:-1], dict(rows[-1], NSPrivacyCollectedDataTypeLinked=True)],
                       [dict(rows[0], NSPrivacyCollectedDataTypeTracking=True), *rows[1:]],
                       [dict(rows[0], NSPrivacyCollectedDataTypePurposes=[]), *rows[1:]]):
            release.write_plist(self.privacy, dict(manifest, NSPrivacyCollectedDataTypes=change))
            with self.assertRaises(verify.BundleError):
                verify.verify_activity_privacy(self.app, self.info)


if __name__ == "__main__":
    unittest.main()
