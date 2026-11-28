#!/usr/bin/env python3
"""Run the GUI's Mole bridge against temporary application bundles on macOS."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import tempfile
import time
import unittest


MOLE = Path(__file__).resolve().parents[3] / "components/Mole/macos"
BUNDLE_ID = "local.strata.tests.UninstallFixture"

# Use Mole's production inventory and deletion checks, scoped to the fake
# home. The test-only Trash sink never invokes Finder or the system Trash.
FIXTURE_HOOKS = r"""
mole_test_isolate_uninstall_inventory
has_full_disk_access() { touch "$HOME/global-fda-probe"; return 1; }
if [[ "${TRACE_DISCOVERY:-0}" == 1 ]]; then
    eval "$(declare -f run_with_timeout | sed '1s/run_with_timeout/fixture_run_with_timeout/')"
    run_with_timeout() {
        local timeout="$1"
        shift
        (IFS=$'\t'; printf '%s\n' "$*") >> "$HOME/probes"
        fixture_run_with_timeout "$timeout" "$@"
    }
fi
pgrep() {
    [[ "$*" == "-qx Fixture" && "${FIXTURE_RUNNING:-0}" == 1 ]]
}
if [[ "${FIXTURE_CASK:-0}" == 1 ]]; then
    get_brew_cask_name() { printf 'fixture-cask\n'; }
elif [[ "${PAUSE_SCAN:-0}" == 1 ]]; then
    get_brew_cask_name() {
        touch "$HOME/scan-started"
        sleep 60
    }
elif [[ "${FIXTURE_LAUNCH_AFTER_SCAN:-0}" == 1 ]]; then
    get_brew_cask_name() { touch "$HOME/launch-during-scan"; return 1; }
fi
# Exercise a background service recreating its data immediately after the
# fixture app's Trash move and before Mole starts processing related files.
if [[ -n "${RECREATE_DATA:-}" || "${REINSTALL_APP:-0}" == 1 ]]; then
    mv() {
        command mv "$@" || return $?
        if [[ "$1" == "$FIXTURE_APP" && "$2" == "$MOLE_TEST_TRASH_DIR/"* ]]; then
            if [[ "${REINSTALL_APP:-0}" == 1 ]]; then
                cp -R "$2" "$FIXTURE_APP" || return $?
                touch "$FIXTURE_APP/new-version"
            else
                command mv "$RECREATE_DATA" "$HOME/reviewed-data" || return $?
                mkdir "$RECREATE_DATA" || return $?
                printf 'new data\n' > "$RECREATE_DATA/new.txt"
            fi
        fi
    }
fi
# Record any attempted CLI teardown independently of macOS test-mode guards.
stop_launch_services() { echo stop_launch_services >> "$HOME/teardown"; }
remove_login_item() { echo remove_login_item >> "$HOME/teardown"; }
force_kill_app() { echo force_kill_app >> "$HOME/teardown"; }
remove_apps_from_dock() { echo remove_apps_from_dock >> "$HOME/teardown"; }
# The temporary apps are never launched. Model the idle fixture machine or
# the macOS denial that makes Mole retain a cache whose owner may be active.
ps() {
    case "$*" in
        '-axo pid,ppid,comm,args')
            [[ "${DENY_PROCESS_TABLE:-0}" != 1 ]] || return 1
            printf 'PID PPID COMM ARGS\n1 0 launchd /sbin/launchd\n'
            ;;
        '-axo pid=,comm=')
            printf '1 /sbin/launchd\n'
            if [[ -e "$HOME/launch-during-scan" ]]; then
                printf '200 %s/Contents/MacOS/Fixture\n' "$FIXTURE_APP"
            fi
            ;;
        *) return 1 ;;
    esac
}
"""


class UninstallTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(prefix="strata-uninstall-bundle-")
        cls.addClassCleanup(temp.cleanup)
        cli = Path(temp.name) / "Fixture.app/Contents/Resources/mole-cli"
        (cli / "bin").mkdir(parents=True)
        shutil.copytree(MOLE / "lib", cli / "lib")
        cls.bridge = cli / "bin/desktop-uninstall.sh"
        shutil.copy(MOLE / "bin/desktop-uninstall.sh", cls.bridge)
        # Launch the exact packaged entry point. Install the isolated machine
        # hooks after the underlying CLI has loaded its production helpers.
        cli_source = cli / "bin/uninstall.sh"
        shutil.copy(MOLE / "bin/uninstall.sh", cli_source)
        with cli_source.open("a") as bootstrap:
            bootstrap.write("\n" + (MOLE / "tests/helpers/uninstall.bash").read_text() + FIXTURE_HOOKS)

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="strata-uninstall-")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve() / "home"
        self.trash = self.home / ".Trash"
        self.trash.mkdir(parents=True)
        self.app = self.make_app("Strata 测试 Fixture")
        self.cache = self.home / "Library/Caches" / BUNDLE_ID
        self.support = self.home / "Library/Application Support" / BUNDLE_ID
        self.foreign = self.home / "Library/Application Support/local.unrelated"
        for path in (self.cache, self.support, self.foreign):
            path.mkdir(parents=True)
            (path / "fixture.txt").write_text(str(path))
        self.preferences = self.home / "Library/Preferences" / f"{BUNDLE_ID}.plist"
        self.preferences.parent.mkdir(parents=True)
        self.preferences.write_bytes(plistlib.dumps({"retain": True}))
        self.inodes = {path: path.stat().st_ino for path in (self.app, self.cache, self.support)}
        self.environment = {
            "HOME": str(self.home), "CFFIXED_USER_HOME": str(self.home),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
            "TMPDIR": temp.name, "MOLE_TEST_MODE": "1", "MOLE_TEST_NO_AUTH": "1",
            "MOLE_TEST_TRASH_DIR": str(self.trash),
            "MOLE_TEST_APP_FAMILY_ROOT": str(self.home / "Applications"),
        }

    def make_app(self, name, identifier=BUNDLE_ID):
        app = self.home / "Applications" / f"{name}.app"
        executable = app / "Contents/MacOS/Fixture"
        executable.parent.mkdir(parents=True)
        executable.write_text("#!/bin/sh\nexit 0\n")
        executable.chmod(0o700)
        info = {"CFBundlePackageType": "APPL", "CFBundleIdentifier": identifier,
                "CFBundleExecutable": "Fixture", "CFBundleName": name,
                "CFBundleShortVersionString": "1.0"}
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        return app

    def command_line(self, command, app, *args):
        return [self.bridge, command, app, *args]

    def invoke(self, command, app, *args, error=None):
        result = subprocess.run(
            self.command_line(command, app, *args), cwd=self.home, env=self.environment,
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=90)
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(f"STRATA_UNINSTALL_ERROR {error}", result.stderr.splitlines(),
                          result.stderr)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def preview(self):
        plan = json.loads(self.invoke("preview", self.app))
        self.assertEqual(plan["application"], str(self.app))
        self.assertTrue(plan["token"])
        return plan

    def assert_in_trash(self, path):
        self.assertFalse(path.exists())
        self.assertIn(self.inodes[path], {item.stat().st_ino for item in self.trash.iterdir()})

    def test_preview_and_default_selection(self):
        plan = self.preview()
        self.assertIn(str(self.cache), plan["automatic"])
        self.assertIn(str(self.support), plan["personal"])
        self.assertTrue(self.app.is_dir())
        self.assertTrue(self.cache.is_dir())
        self.assertEqual(list(self.trash.iterdir()), [])
        self.invoke("apply", self.app, plan["token"])
        self.assert_in_trash(self.app)
        self.assert_in_trash(self.cache)
        self.assertTrue(self.support.is_dir())
        self.assertTrue(self.preferences.is_file())
        self.assertTrue(self.foreign.is_dir())
        self.assertFalse((self.home / "teardown").exists())

    def test_only_reviewed_personal_paths_can_be_selected(self):
        plan = self.preview()
        self.assertIn(str(self.preferences), plan["personal"])
        self.invoke("apply", self.app, plan["token"], self.foreign, error="selection")
        self.assertTrue(self.app.is_dir())
        self.assertTrue(self.cache.is_dir())
        self.assertEqual(list(self.trash.iterdir()), [])
        self.invoke("apply", self.app, plan["token"], self.support)
        self.assert_in_trash(self.support)
        self.assertTrue(self.preferences.is_file())
        self.assertTrue(self.foreign.is_dir())

    def test_changed_app_requires_new_review(self):
        plan = self.preview()
        self.app.rename(self.home / "previous.app")
        self.make_app(self.app.stem)
        self.invoke("apply", self.app, plan["token"], error="changed")
        self.assertTrue(self.app.is_dir())
        self.assertTrue(self.cache.is_dir())
        self.assertEqual(list(self.trash.iterdir()), [])

    def test_replaced_personal_directory_requires_new_review(self):
        plan = self.preview()
        self.support.rename(self.home / "old-support")
        self.support.mkdir()
        self.invoke("apply", self.app, plan["token"], self.support, error="changed")
        self.assertTrue(self.app.is_dir())
        self.assertTrue(self.support.is_dir())
        self.assertEqual(list(self.trash.iterdir()), [])

    def test_new_copy_keeps_shared_files(self):
        plan = self.preview()
        sibling = self.make_app("Strata 测试 Fixture Copy")
        self.invoke("apply", self.app, plan["token"], error="changed")
        updated = self.preview()
        self.assertNotIn(str(self.cache), updated["automatic"])
        self.assertNotIn(str(self.support), updated["personal"])
        self.invoke("apply", self.app, updated["token"])
        self.assert_in_trash(self.app)
        self.assertTrue(sibling.is_dir())
        self.assertTrue(self.cache.is_dir())
        self.assertTrue(self.support.is_dir())

    def test_protected_bundle_is_refused(self):
        protected = self.make_app("Protected Fixture", "com.apple.finder")
        self.invoke("preview", protected, error="protected")
        own_app = self.make_app("Strata", "local.strata.DiskWorkspace")
        self.invoke("preview", own_app, error="protected")
        alias = self.home / "Applications/Fixture Alias.app"
        alias.symlink_to(self.app, target_is_directory=True)
        self.invoke("preview", alias, error="protected")
        self.assertTrue(protected.is_dir())
        self.assertEqual(list(self.trash.iterdir()), [])

    def test_vendor_uninstaller_is_required(self):
        vendor = self.make_app("Vendor Fixture", "com.eset.fixture")
        self.invoke("preview", vendor, error="vendor")
        self.assertTrue(vendor.is_dir())
        self.assertEqual(list(self.trash.iterdir()), [])

    def test_apply_rechecks_running_app_and_cask_ownership(self):
        plan = self.preview()
        for setting, error in (("FIXTURE_RUNNING", "running"), ("FIXTURE_CASK", "managed")):
            with self.subTest(state=setting):
                self.environment[setting] = "1"
                self.invoke("apply", self.app, plan["token"], error=error)
                self.environment.pop(setting)
                self.assertTrue(self.app.is_dir())
                self.assertEqual(list(self.trash.iterdir()), [])

    def test_cancel_during_scan_keeps_all_files(self):
        self.environment["PAUSE_SCAN"] = "1"
        marker = self.home / "scan-started"
        with subprocess.Popen(
                self.command_line("preview", self.app), cwd=self.home, env=self.environment,
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                start_new_session=True) as child:
            try:
                deadline = time.monotonic() + 15
                while not marker.exists() and child.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.05)
                self.assertTrue(marker.exists(), "Bridge did not enter the scan")
                os.killpg(child.pid, signal.SIGTERM)
                output, _ = child.communicate(timeout=10)
                self.assertNotEqual(child.returncode, 0)
                self.assertEqual(output, b"")
            finally:
                if child.poll() is None:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.communicate()
        self.assertTrue(self.app.is_dir())
        self.assertTrue(self.cache.is_dir())
        self.assertTrue(self.support.is_dir())
        self.assertEqual(list(self.trash.iterdir()), [])

    def test_app_launched_after_discovery_is_kept(self):
        plan = self.preview()
        self.environment.update(FIXTURE_LAUNCH_AFTER_SCAN="1", FIXTURE_APP=str(self.app))
        self.invoke("apply", self.app, plan["token"], error="running")
        self.assertEqual(self.app.stat().st_ino, self.inodes[self.app])
        self.assertTrue(self.cache.is_dir())
        self.assertTrue(self.support.is_dir())
        self.assertEqual(list(self.trash.iterdir()), [])

    def test_partial_failure_preserves_unmoved_items(self):
        plan = self.preview()
        self.environment["DENY_PROCESS_TABLE"] = "1"
        self.invoke("apply", self.app, plan["token"], error="partial")
        self.assert_in_trash(self.app)
        self.assertTrue(self.cache.is_dir())
        self.assertTrue(self.support.is_dir())

    def test_data_recreated_after_bundle_move_stays_in_place(self):
        plan = self.preview()
        self.environment.update(FIXTURE_APP=str(self.app), RECREATE_DATA=str(self.support))
        self.invoke("apply", self.app, plan["token"], self.support, error="partial")
        self.assert_in_trash(self.app)
        self.assertEqual((self.support / "new.txt").read_text(), "new data\n")
        self.assertTrue((self.home / "reviewed-data/fixture.txt").is_file())

    def test_reinstall_after_bundle_move_reports_partial_and_keeps_data(self):
        plan = self.preview()
        self.environment.update(FIXTURE_APP=str(self.app), REINSTALL_APP="1")
        self.invoke("apply", self.app, plan["token"], self.support, error="partial")
        self.assertTrue((self.app / "new-version").is_file())
        self.assertNotEqual(self.app.stat().st_ino, self.inodes[self.app])
        self.assertEqual([item.stat().st_ino for item in self.trash.iterdir()], [self.inodes[self.app]])
        self.assertTrue(self.cache.is_dir())
        self.assertTrue(self.support.is_dir())

    def test_group_container_is_review_only(self):
        group = self.home / "Library/Group Containers" / f"group.{BUNDLE_ID}"
        group.mkdir(parents=True)
        (group / "record").write_text("shared by multiple apps")
        plan = self.preview()
        self.assertIn(str(group), plan["reviewOnly"])
        self.assertNotIn(str(group), plan["personal"])
        self.invoke("apply", self.app, plan["token"], group, error="selection")
        self.assertTrue(self.app.is_dir())
        self.invoke("apply", self.app, plan["token"], self.support)
        self.assertEqual((group / "record").read_text(), "shared by multiple apps")

    def test_selected_container_with_media_library_is_kept(self):
        container = self.home / "Library/Containers" / BUNDLE_ID
        music_library = container / "Data/Projects.musiclibrary"
        music_library.mkdir(parents=True)
        sample = music_library / "fixture"
        sample.write_text("test library")
        plan = self.preview()
        self.assertIn(str(container), plan["personal"])
        self.invoke("apply", self.app, plan["token"], container, error="partial")
        self.assert_in_trash(self.app)
        self.assertEqual(sample.read_text(), "test library")
        self.assertFalse((self.home / "global-fda-probe").exists())

    def test_selected_ordinary_container_moves_without_global_permission_probe(self):
        container = self.home / "Library/Containers" / BUNDLE_ID
        documents = container / "Data/Documents"
        documents.mkdir(parents=True)
        (documents / "notes.txt").write_text("fixture")
        self.inodes[container] = container.stat().st_ino
        plan = self.preview()
        self.assertIn(str(container), plan["personal"])
        self.invoke("apply", self.app, plan["token"], container)
        self.assert_in_trash(container)
        self.assertFalse((self.home / "global-fda-probe").exists())

    def test_preview_does_not_traverse_unrelated_app_or_media_data(self):
        library = self.home / "Library"
        support = library / "Application Support"
        app = self.make_app("ChatGPT Classic", "com.openai.chat")
        vendor_data = support / "OpenAI/ChatGPT Classic"
        vendor_data.mkdir(parents=True)
        cache_root = library / "Caches"
        logs = library / "Logs"
        for root in (cache_root, logs):
            (root / "com.apple.Music").mkdir(parents=True)
        uuid_container = library / "Containers/0310BBE9-1234-4678-9999-123456789ABC"
        uuid_container.mkdir(parents=True)
        metadata = uuid_container / ".com.apple.containermanagerd.metadata.plist"
        metadata.write_bytes(plistlib.dumps({"MCMMetadataIdentifier": "com.apple.Music"}))
        # Both manifests point to the selected app. Only the real browser
        # registry is eligible for inspection, regardless of manifest content.
        manifest = json.dumps({"path": str(app / "Contents/MacOS/Fixture")})
        media = support / "Music"
        supported = support / "Google/Chrome/NativeMessagingHosts/fixture.json"
        unrelated = media / "NativeMessagingHosts/private.json"
        for path in (supported, unrelated):
            path.parent.mkdir(parents=True)
            path.write_text(manifest)
        (support / "Chromium").symlink_to(media, target_is_directory=True)
        redirected_logs = library / "Unrelated Logs"
        redirected_logs.mkdir()
        report = redirected_logs / "Fixture-2026.ips"
        report.write_text("unrelated diagnostic")
        reports_alias = logs / "DiagnosticReports"
        reports_alias.symlink_to(redirected_logs, target_is_directory=True)

        self.environment["TRACE_DISCOVERY"] = "1"
        plan = json.loads(self.invoke("preview", app))
        paths = plan["automatic"] + plan["personal"] + plan["reviewOnly"]
        self.assertIn(str(vendor_data), paths)
        self.assertIn(str(supported), paths)
        self.assertNotIn(str(unrelated), paths)
        self.assertNotIn(str(report), paths)
        self.assertNotIn(str(reports_alias / report.name), paths)
        probes = (self.home / "probes").read_text().splitlines()
        self.assertTrue(probes)
        for record in probes:
            executable, *args = record.split("\t")
            self.assertFalse({"du", "/usr/bin/du", "mdls", "/usr/bin/mdls"}.intersection(
                [executable, *args]), record)
            if Path(executable).name == "find" and args[0] in map(str, (support, cache_root, logs)):
                self.assertIn("-maxdepth", args, record)
                self.assertLessEqual(int(args[args.index("-maxdepth") + 1]), 1, record)
            for arg in args:
                for protected in (media, cache_root / "com.apple.Music", logs / "com.apple.Music",
                                  support / "Chromium", uuid_container, redirected_logs, reports_alias):
                    self.assertFalse(arg == str(protected) or arg.startswith(str(protected) + "/"), record)
        self.assertTrue(app.is_dir())
        self.assertEqual(list(self.trash.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
