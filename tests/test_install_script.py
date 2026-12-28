"""Tests for docs/public/install.sh (one-line Mac installer).

Every test runs the real POSIX script against stand-in tools on a private PATH
inside a temp directory so it works identically on macOS and Linux CI without
touching /Applications, ~/.local or the network.
"""

from __future__ import annotations

import os
import shutil
import stat
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "docs" / "public" / "install.sh"

BASE_TOOLS = ("sh", "mkdir", "rm", "mv", "grep", "mktemp", "sleep", "chmod", "cp", "printf", "cat")


def _link_base_tools(bin_dir: Path) -> None:
    """Expose only the minimal POSIX utilities the script needs, never the host's uv/brew."""
    search = ("/bin", "/usr/bin")
    for name in BASE_TOOLS:
        for folder in search:
            src = Path(folder) / name
            if src.is_file() and os.access(src, os.X_OK):
                dst = bin_dir / name
                if not dst.exists():
                    dst.symlink_to(src)
                break


def _write_exe(path: Path, body: str) -> None:
    path.write_text(body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _make_app_zip(path: Path, marker: str = "new-build") -> None:
    with zipfile.ZipFile(path, "w") as zf:
        zf.writestr("Voice2Text.app/Contents/MacOS/Voice2Text", marker)
        zf.writestr("Voice2Text.app/Contents/Info.plist", f"<plist>{marker}</plist>")


class TestInstallScript(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        _link_base_tools(self.bin_dir)
        self.app_dir = self.root / "Applications"
        self.app_dir.mkdir()
        self.log = self.root / "calls.log"
        self.zip_file = self.root / "Voice2Text-0.8.1.zip"
        _make_app_zip(self.zip_file)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _install_fakes(
        self,
        *,
        os_name: str = "Darwin",
        arch_name: str = "arm64",
        macos: str = "14.0",
        uv_tool: str | None = None,
        team_id: str = "7V3HZUL435",
        codesign_ok: bool = True,
        latest_url: str = "https://github.com/lucharo/voice2text/releases/tag/v0.8.1",
    ) -> None:
        log = str(self.log)
        zip_src = str(self.zip_file)
        if uv_tool is not None:
            uv_dir = self.home / ".local/bin"
            uv_dir.mkdir(parents=True, exist_ok=True)
            _write_exe(uv_dir / "uv", f"""#!/bin/sh
echo "uv $*" >> {log!r}
if [ "$2" = list ]; then echo "{uv_tool}"; else exit "${{UV_FAILS:-0}}"; fi
""")
        _write_exe(self.bin_dir / "sw_vers", f"#!/bin/sh\necho {macos}\n")
        _write_exe(
            self.bin_dir / "uname",
            f"""#!/bin/sh
if [ "$1" = "-s" ]; then echo {os_name!r}; else echo {arch_name!r}; fi
""",
        )
        # Fake curl handles: (1) latest redirect probe, (2) zip download.
        _write_exe(
            self.bin_dir / "curl",
            f"""#!/bin/sh
echo "curl $*" >> {log!r}
case " $* " in
  *" -w "*)
    printf '%s' {latest_url!r}
    exit 0
    ;;
esac
out=""
while [ $# -gt 0 ]; do
  if [ "$1" = "-o" ]; then out="$2"; shift 2; continue; fi
  shift
done
cp {zip_src!r} "$out"
""",
        )
        py = os.path.realpath(os.sys.executable)
        _write_exe(
            self.bin_dir / "ditto",
            f"""#!/bin/sh
if [ "$1" = "-x" ] && [ "$2" = "-k" ]; then
  {py!r} -c "import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])" "$3" "$4" || exit 1
  chmod +x "$4/Voice2Text.app/Contents/MacOS/"*
else
  {py!r} -c "import shutil, sys; shutil.copytree(sys.argv[1], sys.argv[2], symlinks=True)" "$1" "$2"
fi
""",
        )
        verify_rc = 0 if codesign_ok else 1
        _write_exe(
            self.bin_dir / "codesign",
            f"""#!/bin/sh
echo "codesign $*" >> {log!r}
if [ "$1" = "--verify" ]; then exit {verify_rc}; fi
echo "Authority=Developer ID Application: Luis Chaves Rodriguez ({team_id})" >&2
echo "TeamIdentifier={team_id}" >&2
""",
        )
        _write_exe(
            self.bin_dir / "open",
            f"""#!/bin/sh
echo "open $*" >> {log!r}
""",
        )

    def _run(self, extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = {
            "HOME": str(self.home),
            "PATH": str(self.bin_dir),
            "V2T_UV_SEARCH_DIRS": str(self.home / ".local/bin"),
            "V2T_INSTALL_APP_DIR": str(self.app_dir),
            "V2T_INSTALL_NO_QUIT": "1",
        }
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["/bin/sh", str(SCRIPT)],
            env=env,
            capture_output=True,
            text=True,
            check=False,
            timeout=30,
        )

    def test_checks_the_new_engine_before_quitting_or_upgrading_python(self) -> None:
        self._install_fakes(uv_tool="voice2text v0.9.1")
        old = self.app_dir / "Voice2Text.app/Contents/MacOS/Voice2Text"
        old.parent.mkdir(parents=True)
        _write_exe(self.bin_dir / "pgrep", f"#!/bin/sh\necho checked >> {str(self.log)!r}; exit 1\n")
        for behaviour in ("exec sleep 60", "exit 0", "echo v2t 0.9.1", "echo v2t 0.10.0; exit 1", "echo v2t 0.10.0"):
            with self.subTest(behaviour):
                old.write_text("old-build")
                self.log.write_text("")
                _make_app_zip(self.zip_file)
                with zipfile.ZipFile(self.zip_file, "a") as archive:
                    archive.writestr("Voice2Text.app/Contents/MacOS/v2t", f'''#!/bin/sh
[ "$*" = --version ] || exit 1
echo $$ > "$HOME/probe"
{behaviour}
''')
                res = self._run({"V2T_INSTALL_VERSION": "0.10.0", "V2T_INSTALL_NO_QUIT": "0", "V2T_INSTALL_NO_OPEN": "1"})
                if behaviour == "echo v2t 0.10.0":
                    self.assertEqual(res.returncode, 0, res.stderr)
                    self.assertEqual(old.read_text(), "new-build")
                    self.assertIn("uv tool install", self.log.read_text())
                else:
                    self.assertNotEqual(res.returncode, 0, res.stdout)
                    self.assertIn("IT", res.stderr)
                    self.assertEqual(old.read_text(), "old-build")
                    self.assertNotIn("checked", self.log.read_text())
                    self.assertNotIn("uv tool", self.log.read_text())
                with self.assertRaises(ProcessLookupError):
                    os.kill(int((self.home / "probe").read_text()), 0)
                (self.home / "probe").unlink()

    def test_cask_checks_the_staged_engine_before_installing(self) -> None:
        # Run the cask's actual preflight, with Homebrew's staging folder and no installed app.
        cask = ROOT / "Casks/voice2text.rb"
        interpreter = shutil.which("ruby")
        self.assertIsNotNone(interpreter)
        ruby = '''
class Staging
  def version(value = nil); ENV["RELEASE"] = value if value; ENV["RELEASE"]; end
  def method_missing(*); end
  def preflight_steps(&block); instance_eval(&block); exit 0; end
  def unless_path_exists(path, &block); instance_eval(&block) unless File.exist?(path); end
  def run(command, args:, chdir:); exit 1 unless system(command, *args, chdir: chdir); end
  def touch(path); File.write(path, ""); end
end
def cask(name, &block); Staging.new.instance_eval(&block); end
load ARGV.first
abort "no preflight"
'''
        engine = self.root / "Voice2Text.app/Contents/MacOS/v2t"
        engine.parent.mkdir(parents=True)

        def preflight():
            return subprocess.run(
                [interpreter, "--disable-gems", "-e", ruby, str(cask)], cwd=self.root, capture_output=True, text=True,
                env={"HOME": str(self.home), "PATH": str(self.bin_dir)}, timeout=30, check=False,
            )

        for behaviour in ("exec /bin/sleep 60", "echo v2t 0.0.0", 'echo "v2t $RELEASE"'):
            with self.subTest(behaviour):
                _write_exe(engine, f'#!/bin/sh\n[ "$*" = --version ] || exit 1\necho $$ > "$HOME/probe"\n{behaviour}\n')
                res = preflight()
                if "$RELEASE" in behaviour:
                    self.assertEqual(res.returncode, 0, res.stderr)
                else:
                    self.assertNotEqual(res.returncode, 0)
                    self.assertIn("IT", res.stderr)
                with self.assertRaises(ProcessLookupError):
                    os.kill(int((self.home / "probe").read_text()), 0)
                (self.home / "probe").unlink()

        # Homebrew reruns preflight on the restored staging folder during rollback.
        _write_exe(engine, "#!/bin/sh\nexit 1\n")
        self.assertEqual(preflight().returncode, 0)

    def test_script_has_valid_posix_sh_syntax(self) -> None:
        result = subprocess.run(["/bin/sh", "-n", str(SCRIPT)], capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_installs_the_signed_app_and_nothing_else(self) -> None:
        self._install_fakes()
        res = self._run({"V2T_INSTALL_NO_OPEN": "1"})
        self.assertEqual(res.returncode, 0, res.stderr)
        installed = self.app_dir / "Voice2Text.app/Contents/MacOS/Voice2Text"
        self.assertEqual(installed.read_text(), "new-build")
        self.assertEqual([p.name for p in self.home.iterdir()], [])

    def test_brings_the_python_v2t_of_an_older_version_up_to_date(self) -> None:
        upgrade = "uv tool install --upgrade voice2text"
        cases = {  # what `uv tool list` says, and whether it is brought up to date
            "voice2text v0.9.1": True,
            "voice2text v0.10.0": False,
            "ruff v0.9.1": False,
        }
        for listed, updated in cases.items():
            with self.subTest(listed):
                self.log.write_text("")
                self._install_fakes(uv_tool=listed)
                res = self._run({"V2T_INSTALL_NO_OPEN": "1"})
                self.assertEqual(res.returncode, 0, res.stderr)
                calls = [c for c in self.log.read_text().splitlines() if c.startswith("uv ")]
                self.assertEqual(calls, ["uv tool list"] + [upgrade] * updated)

    def test_says_what_to_run_when_uv_cannot_update_it(self) -> None:
        self._install_fakes(uv_tool="voice2text v0.9.1")
        res = self._run({"V2T_INSTALL_NO_OPEN": "1", "UV_FAILS": "1"})
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("Run: uv tool install --upgrade voice2text", res.stdout)

    def test_opens_the_app_again_when_it_will_show_its_setup_window(self) -> None:
        self._install_fakes()
        (self.bin_dir / "sleep").unlink()  # a link to the real one
        _write_exe(self.bin_dir / "sleep", f"#!/bin/sh\necho \"sleep $*\" >> {str(self.log)!r}\n")
        opened = f"open {self.app_dir / 'Voice2Text.app'}"
        hint = "If you do not see it, move this window aside: it may be behind."
        cases = {  # what the Mac holds: files in v2t's folder, what the app remembers, whether setup opens
            "new": ((), (), True),
            "only the empty folders v2t makes": (("history/",), (), True),
            "settings": (("config.toml",), (), False),
            "history": (("history/history.sqlite",), (), False),
            "old history": (("history/transcriptions.jsonl",), (), False),
            "setup left midway": (("config.toml",), ("onboardingStarted",), True),
            "setup done": ((), ("onboardingStarted", "onboardingDone"), False),
        }
        for n, (name, (files, remembered, setup)) in enumerate(cases.items()):
            with self.subTest(name):
                self.log.write_text("")
                data = self.root / f"data-{n}"
                data.mkdir()
                if any(file.startswith("history") for file in files):
                    (data / "history").mkdir()
                for file in files:
                    if not file.endswith("/"):
                        (data / file).touch()
                known = "|".join(f"'read com.lucharo.voice2text {key}'" for key in remembered) or "none"
                _write_exe(self.bin_dir / "defaults", f'#!/bin/sh\ncase "$*" in {known}) echo 1 ;; *) exit 1 ;; esac\n')
                res = self._run({"V2T_HOME": str(data)})
                self.assertEqual(res.returncode, 0, res.stderr)
                calls = [c for c in self.log.read_text().splitlines() if c.startswith(("open ", "sleep "))]
                self.assertEqual(calls, [opened, "sleep 3", opened] if setup else [opened])
                self.assertEqual(hint in res.stdout, setup)

    def test_replaces_existing_bundle_atomically(self) -> None:
        self._install_fakes()
        old = self.app_dir / "Voice2Text.app/Contents/MacOS"
        old.mkdir(parents=True)
        (old / "Voice2Text").write_text("old-build")
        res = self._run({"V2T_INSTALL_NO_OPEN": "1"})
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual((old / "Voice2Text").read_text(), "new-build")
        leftovers = [p.name for p in self.app_dir.iterdir() if p.name.startswith(".Voice2Text")]
        self.assertEqual(leftovers, [])

    def test_says_the_old_app_still_runs_when_it_ignores_the_request_to_quit(self) -> None:
        self._install_fakes()
        _write_exe(self.bin_dir / "osascript", f"#!/bin/sh\necho quit >> {str(self.log)!r}\n")
        (self.bin_dir / "sleep").unlink()  # a link to the real one
        _write_exe(self.bin_dir / "sleep", "#!/bin/sh\n")
        gone = self.root / "gone"
        _write_exe(self.bin_dir / "pgrep", f"#!/bin/sh\n[ ! -e {str(gone)!r} ]\n")
        warning = "The old version is still running. Quit it from its menu-bar icon, then open Voice2Text again."
        for quits in (False, True):
            with self.subTest(quits=quits):
                self.log.write_text("")
                if quits:
                    _write_exe(self.bin_dir / "osascript", f"#!/bin/sh\necho quit >> {str(self.log)!r}\n: > {str(gone)!r}\n")
                res = self._run({"V2T_INSTALL_NO_QUIT": "0"})
                self.assertEqual(res.returncode, 0, res.stderr)
                calls = self.log.read_text().splitlines()
                self.assertIn("quit", calls)
                self.assertEqual(
                    (warning in res.stdout, any(call.startswith("open ") for call in calls)), (not quits, quits))
                installed = self.app_dir / "Voice2Text.app/Contents/MacOS/Voice2Text"
                self.assertEqual(installed.read_text(), "new-build")

    def test_refuses_wrong_team_id_and_preserves_existing_app(self) -> None:
        self._install_fakes(team_id="WRONGTEAM9")
        old = self.app_dir / "Voice2Text.app/Contents/MacOS"
        old.mkdir(parents=True)
        (old / "Voice2Text").write_text("keep-me")
        res = self._run({"V2T_INSTALL_NO_OPEN": "1"})
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("unexpected signing team", res.stderr)
        self.assertEqual((old / "Voice2Text").read_text(), "keep-me")

    def test_refuses_non_macos_and_intel_mac(self) -> None:
        self._install_fakes(os_name="Linux", arch_name="arm64")
        res = self._run()
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("for macOS", res.stderr)

        self._install_fakes(os_name="Darwin", arch_name="x86_64")
        res = self._run()
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Apple Silicon", res.stderr)

    def test_points_an_older_macos_to_the_last_version_that_runs_there(self) -> None:
        self._install_fakes(macos="13.7.2")
        res = self._run({"V2T_INSTALL_NO_OPEN": "1"})
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("faq/#macos-13", res.stderr)
        self.assertEqual(list(self.app_dir.iterdir()), [])

    def test_rejects_malformed_version_override(self) -> None:
        self._install_fakes()
        for bad in ("../0.8.1", "0.8..1", "0.8.1/bad"):
            with self.subTest(bad=bad):
                res = self._run({"V2T_INSTALL_VERSION": bad, "V2T_INSTALL_NO_OPEN": "1"})
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("invalid release version", res.stderr)


if __name__ == "__main__":
    unittest.main()
