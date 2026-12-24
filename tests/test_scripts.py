"""Runs the scripts against stand-ins for docker, findmnt, ss and friends.
python3 -m unittest discover tests"""
import http.server
import os
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# A container kept in a folder: accounts/<name> holds a uid, owners/<name> the
# uid that owns /backup/<name>. Every change is written to log.
DOCKER = r"""#!/bin/bash
S="$STATE"
case "$1" in
  ps) case "$*" in *table*) echo TABLE ;; *) [ -f "$S/down" ] && { echo "Cannot connect to the Docker daemon" >&2; exit 1; }; cat "$S/ps" ;; esac; exit ;;
  logs|system) exit ;;
esac
shift 2
[ -f "$S/down" ] && exit 1
case "$1" in
  true) ;;
  id) u="${@: -1}"; [ -f "$S/accounts/$u" ] || exit 1
      if [ "$2" = -u ]; then cat "$S/accounts/$u"; else echo "uid=$(cat "$S/accounts/$u")($u)"; fi ;;
  useradd) echo "$*" >> "$S/log"; [ -f "$S/useradd-fails" ] && { echo "UID 2000 is not unique" >&2; exit 4; }
      echo "$4" > "$S/accounts/$7" ;;
  usermod) echo "$*" >> "$S/log"; echo "$3" > "$S/accounts/$4" ;;
  stat) cat "$S/owners/${4##*/}" 2>/dev/null ;;
  chown) echo "$*" >> "$S/log"; cp "$S/accounts/${3%:}" "$S/owners/${4##*/}" ;;
esac
"""


class Case(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        for name in ("bin", "accounts", "owners", "drive"):
            (self.dir / name).mkdir()
        self.command("docker", DOCKER)
        self.command("logger", "#!/bin/sh\n")
        self.env = {**os.environ, "STATE": str(self.dir),
                    "PATH": f"{self.dir}/bin:{os.environ['PATH']}", "WAIT_SECONDS": "0"}

    def command(self, name, text):
        path = self.dir / "bin" / name
        path.write_text(text)
        path.chmod(0o755)

    def run_script(self, name, *args):
        return subprocess.run(["bash", str(ROOT / "scripts" / name), *args],
                              env=self.env, capture_output=True, text=True, timeout=30)

    def log(self):
        path = self.dir / "log"
        return path.read_text() if path.exists() else ""


class FixAccounts(Case):
    USERS = {"primary": "2000", "admin": "2001", "laptop": "2002"}

    def healthy(self):
        for user, uid in self.USERS.items():
            (self.dir / "accounts" / user).write_text(uid)
            (self.dir / "owners" / user).write_text(uid)

    def test_creates_missing_accounts_with_pinned_uids(self):
        result = self.run_script("timenest-fix-accounts.sh")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for user, uid in self.USERS.items():
            self.assertEqual((self.dir / "accounts" / user).read_text().strip(), uid)

    def test_leaves_a_correct_system_alone(self):
        self.healthy()
        result = self.run_script("timenest-fix-accounts.sh")
        self.assertIn("all accounts correct: primary admin laptop", result.stdout)
        self.assertEqual(self.log(), "")

    def test_drifted_uid_is_moved_and_backups_stay_with_the_pinned_uid(self):
        self.healthy()
        (self.dir / "accounts/primary").write_text("998")
        result = self.run_script("timenest-fix-accounts.sh")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(self.log(), "usermod -u 2000 primary\n")

    def test_wrong_owner_is_fixed(self):
        self.healthy()
        (self.dir / "owners/laptop").write_text("1000")
        self.run_script("timenest-fix-accounts.sh")
        self.assertEqual(self.log(), "chown -R laptop: /backup/laptop\n")

    def test_failure_is_reported_not_hidden(self):
        (self.dir / "useradd-fails").touch()
        result = self.run_script("timenest-fix-accounts.sh")
        self.assertEqual(result.returncode, 1)
        self.assertIn("UID 2000 is not unique", result.stdout)
        self.assertNotIn("all accounts correct", result.stdout)

    def test_container_never_ready(self):
        (self.dir / "down").touch()
        result = self.run_script("timenest-fix-accounts.sh")
        self.assertEqual(result.returncode, 1)
        self.assertIn("never became ready", result.stdout)

    def test_other_users(self):
        self.env["USERS"] = "mum:3000"
        self.run_script("timenest-fix-accounts.sh")
        self.assertEqual([p.name for p in (self.dir / "accounts").iterdir()], ["mum"])
        self.env["USERS"] = "mum;reboot:3000"
        self.assertEqual(self.run_script("timenest-fix-accounts.sh").returncode, 1)


class HealthCheck(Case):
    def setUp(self):
        super().setUp()
        self.drive = self.dir / "drive"
        for user, uid in FixAccounts.USERS.items():
            (self.dir / "accounts" / user).write_text(uid)
        (self.dir / "ps").write_text("immich_server|running|Up 3 days (healthy)\n")
        self.command("findmnt", f'#!/bin/sh\n[ ! -e "{self.dir}/unmounted" ]\n')
        self.command("ss", "#!/bin/sh\nfor p in ${PORTS:-139 445 1390 4445}; do echo \"LISTEN 0 50 0.0.0.0:$p 0.0.0.0:*\"; done\n")
        self.command("dig", "#!/bin/sh\necho ${DNS-192.0.2.1}\n")
        self.command("systemctl", "#!/bin/sh\n[ $1 = is-enabled ] && echo enabled\n")
        self.command("df", "#!/bin/sh\necho 'Use% Mounted on'\necho \" ${USED:-40}% /\"\n")
        self.env.update(MOUNTS=str(self.drive), BACKUP_ROOT=str(self.drive))

    def problems(self):
        result = self.run_script("health-check.sh", "--quiet")
        self.assertEqual(result.returncode, 1 if result.stdout else 0, result.stderr)
        return result.stdout

    def test_healthy_is_silent(self):
        self.assertEqual(self.problems(), "")
        full = self.run_script("health-check.sh")
        self.assertEqual(full.returncode, 0)
        self.assertIn("All good.", full.stdout)

    def test_containers(self):
        (self.dir / "ps").write_text(
            "a|running|Up 2 hours (unhealthy)\nb|restarting|Restarting (1) 4 seconds ago\nc|exited|Exited (0) 1 hour ago\n")
        out = self.problems()
        self.assertIn("a is running but unhealthy", out)
        self.assertIn("b is restarting", out)
        self.assertIn("c is exited", out)

    def test_docker_down(self):
        (self.dir / "down").touch()
        self.assertIn("Docker is not answering: Cannot connect", self.problems())

    def test_drive_not_mounted(self):
        (self.dir / "unmounted").touch()
        self.assertIn(f"{self.drive} is NOT mounted", self.problems())

    def test_disk_nearly_full(self):
        self.env["USED"] = "93"
        self.assertEqual(self.problems(), "- / is 93% full\n")

    def test_port_139_is_not_confused_with_1390(self):
        self.env["PORTS"] = "445 1390 4445"
        self.assertEqual(self.problems(), "- nothing is listening on :139\n")

    def test_missing_account_and_dns(self):
        (self.dir / "accounts/admin").unlink()
        self.env["DNS"] = ""
        out = self.problems()
        self.assertIn("admin has no Unix account", out)
        self.assertIn("did not answer a DNS query", out)

    def test_old_backup(self):
        for user, days in (("primary", 1), ("laptop", 9)):
            bundle = self.drive / user / "Mac.sparsebundle"
            bundle.mkdir(parents=True)
            (bundle / "Info.plist").touch()
            stamp = time.time() - days * 86400 - 60
            os.utime(bundle / "Info.plist", (stamp, stamp))
        self.assertEqual(self.problems(), "- no backup from laptop for 9 days\n")

    def test_notification(self):
        got = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                got.append(self.rfile.read(int(self.headers["Content-Length"])).decode())
                self.send_response(200)
                self.end_headers()

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.env["NOTIFY_URL"] = f"http://127.0.0.1:{server.server_port}/topic"
        self.assertEqual(self.problems(), "")
        self.assertEqual(got, [])
        self.env["USED"] = "93"
        self.problems()
        self.assertEqual(got, ["- / is 93% full"])


if __name__ == "__main__":
    unittest.main()
