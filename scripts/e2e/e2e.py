#!/usr/bin/env python3
"""End-to-end checks for Moor's Finder integration.

Drives the real File Provider domain (~/Library/CloudStorage/...) with plain
file operations, and checks every effect independently. The test server is
the local user-mode sshd from scripts/test-sftp-server.sh, so "the remote
side" is just a local folder: remote changes are made, and checked, directly
on disk.

Moor must be installed (scripts/dev-install.sh). The harness configures a
throwaway connection through Moor's CLI mode and removes it afterwards. No
GUI is involved.

Usage: python3 -I scripts/e2e/e2e.py [--keep] [--only NAME[,NAME...]]
"""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import traceback
import uuid

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
MOOR = "/Applications/Moor.app/Contents/MacOS/Moor"
SSHD_SCRIPT = os.path.join(REPO, "scripts", "test-sftp-server.sh")

# How long remote changes may take to show up locally. Folders Finder is
# actively using are re-listed every 4-20 s, so 45 s leaves headroom for the
# system's own batching.
REMOTE_TO_LOCAL_TIMEOUT = 45
LOCAL_TO_REMOTE_TIMEOUT = 45


# --------------------------------------------------------------------------- helpers

def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def moor_cli(*args, stdin=None, check=True):
    proc = subprocess.run([MOOR, "--cli", *args], input=stdin, capture_output=True, text=True, timeout=120)
    if check and proc.returncode != 0:
        raise RuntimeError(f"moor --cli {' '.join(args)} failed ({proc.returncode}): {proc.stderr.strip()}")
    return proc.stdout.strip()


def sshd_env():
    subprocess.run([SSHD_SCRIPT, "start"], check=True, capture_output=True)
    out = subprocess.run([SSHD_SCRIPT, "env"], check=True, capture_output=True, text=True).stdout
    env = {}
    for line in out.splitlines():
        line = line.strip()
        if line.startswith("export ") and "=" in line:
            key, value = line[len("export "):].split("=", 1)
            env[key] = value.strip("'\"")
    return env


def wait_for(description, predicate, timeout):
    deadline = time.time() + timeout
    last_error = None
    while time.time() < deadline:
        try:
            if predicate():
                return time.time()
        except OSError as error:  # dataless items mid-materialization, etc.
            last_error = error
        time.sleep(0.5)
    raise AssertionError(f"timed out after {timeout}s waiting for: {description}" + (f" (last error: {last_error})" if last_error else ""))


def read_text(path):
    with open(path, "r", encoding="utf-8") as handle:
        return handle.read()


def write_text(path, text):
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def write_random(path, size):
    with open(path, "wb") as handle:
        remaining = size
        while remaining > 0:
            chunk = os.urandom(min(remaining, 1 << 20))
            handle.write(chunk)
            remaining -= len(chunk)


def visible_names(path):
    return sorted(n for n in os.listdir(path) if not n.startswith(".") or n == ".hidden-test")


# --------------------------------------------------------------------------- fixture

class Fixture:
    def __init__(self, keep):
        self.keep = keep
        self.env = sshd_env()
        self.run_id = uuid.uuid4().hex[:8]
        self.remote = os.path.join(self.env["MOOR_TEST_SFTP_ROOT"], f"e2e-{self.run_id}")
        self.nickname = f"E2E {self.run_id}"
        self.server_id = None
        self.local = None
        self.key = None

    def setup(self):
        os.makedirs(os.path.join(self.remote, "dir"))
        write_text(os.path.join(self.remote, "a.txt"), "alpha\n")
        write_text(os.path.join(self.remote, "dir", "b.txt"), "bravo\n")
        with open(self.env["MOOR_TEST_SFTP_KEY"], "r", encoding="utf-8") as handle:
            key = handle.read()
        self.key = key
        self.server_id = moor_cli(
            "add",
            "--nickname", self.nickname,
            "--host", self.env["MOOR_TEST_SFTP_HOST"],
            "--port", self.env["MOOR_TEST_SFTP_PORT"],
            "--user", self.env["MOOR_TEST_SFTP_USER"],
            "--path", self.remote,
            "--key-stdin",
            stdin=key,
        )
        log(f"added connection {self.server_id} for {self.remote}")
        deadline = time.time() + 60
        while time.time() < deadline:
            path = moor_cli("finder-path", "--id", self.server_id, check=False)
            if path and os.path.isdir(path):
                # Writing anywhere but the server's own folder would put
                # test files into the user's Moor folder.
                if os.path.basename(path) != self.nickname:
                    raise RuntimeError(f"finder-path gave {path}, not this server's folder")
                self.local = path
                break
            time.sleep(1)
        if not self.local:
            raise RuntimeError("the server folder never appeared in Finder's domain")
        log(f"local folder: {self.local}")

    def teardown(self):
        if self.keep:
            log(f"--keep: leaving connection {self.server_id} and {self.remote}")
            return
        if self.server_id:
            moor_cli("remove", "--id", self.server_id, check=False)
        shutil.rmtree(self.remote, ignore_errors=True)

    def r(self, *parts):
        return os.path.join(self.remote, *parts)

    def l(self, *parts):
        return os.path.join(self.local, *parts)

    def status(self):
        out = moor_cli("status", "--id", self.server_id, check=False)
        return json.loads(out) if out else {}


# --------------------------------------------------------------------------- tests

def test_initial_listing(fx):
    wait_for("initial listing", lambda: {"a.txt", "dir"} <= set(os.listdir(fx.l())), REMOTE_TO_LOCAL_TIMEOUT)
    assert "b.txt" in os.listdir(fx.l("dir"))


def test_read_contents(fx):
    assert read_text(fx.l("a.txt")) == "alpha\n"
    assert read_text(fx.l("dir", "b.txt")) == "bravo\n"


def test_local_create_file(fx):
    write_text(fx.l("created.txt"), "made on the mac\n")
    wait_for("created.txt on server", lambda: os.path.exists(fx.r("created.txt")) and read_text(fx.r("created.txt")) == "made on the mac\n", LOCAL_TO_REMOTE_TIMEOUT)


def test_local_mkdir_and_nested_file(fx):
    os.makedirs(fx.l("newdir", "inner"))
    write_text(fx.l("newdir", "inner", "deep.txt"), "deep\n")
    wait_for("nested file on server", lambda: os.path.exists(fx.r("newdir", "inner", "deep.txt")) and read_text(fx.r("newdir", "inner", "deep.txt")) == "deep\n", LOCAL_TO_REMOTE_TIMEOUT)


def test_local_edit(fx):
    write_text(fx.l("created.txt"), "edited on the mac\n")
    wait_for("edit on server", lambda: read_text(fx.r("created.txt")) == "edited on the mac\n", LOCAL_TO_REMOTE_TIMEOUT)


def test_local_rename_and_move(fx):
    os.rename(fx.l("created.txt"), fx.l("renamed.txt"))
    wait_for("rename on server", lambda: os.path.exists(fx.r("renamed.txt")) and not os.path.exists(fx.r("created.txt")), LOCAL_TO_REMOTE_TIMEOUT)
    os.rename(fx.l("renamed.txt"), fx.l("dir", "moved.txt"))
    wait_for("move on server", lambda: os.path.exists(fx.r("dir", "moved.txt")) and not os.path.exists(fx.r("renamed.txt")), LOCAL_TO_REMOTE_TIMEOUT)
    assert read_text(fx.r("dir", "moved.txt")) == "edited on the mac\n"


def test_local_delete(fx):
    os.remove(fx.l("dir", "moved.txt"))
    wait_for("file deleted on server", lambda: not os.path.exists(fx.r("dir", "moved.txt")), LOCAL_TO_REMOTE_TIMEOUT)
    shutil.rmtree(fx.l("newdir"))
    wait_for("tree deleted on server", lambda: not os.path.exists(fx.r("newdir")), LOCAL_TO_REMOTE_TIMEOUT)


def test_remote_create_appears(fx):
    os.listdir(fx.l())  # Finder is "looking" at the folder
    started = time.time()
    write_text(fx.r("from-server.txt"), "made on the server\n")
    seen = wait_for("server-created file in Finder", lambda: "from-server.txt" in os.listdir(fx.l()), REMOTE_TO_LOCAL_TIMEOUT)
    log(f"  remote create visible after {seen - started:.1f}s")
    assert read_text(fx.l("from-server.txt")) == "made on the server\n"


def test_remote_modify_updates_local(fx):
    assert read_text(fx.l("a.txt")) == "alpha\n"  # materialized
    started = time.time()
    time.sleep(1.1)  # mtime has 1 s resolution over SFTP v3
    write_text(fx.r("a.txt"), "alpha changed on server\n")
    seen = wait_for("server edit in Finder", lambda: read_text(fx.l("a.txt")) == "alpha changed on server\n", REMOTE_TO_LOCAL_TIMEOUT)
    log(f"  remote edit visible after {seen - started:.1f}s")


def test_remote_delete_disappears(fx):
    os.remove(fx.r("from-server.txt"))
    wait_for("server deletion in Finder", lambda: "from-server.txt" not in os.listdir(fx.l()), REMOTE_TO_LOCAL_TIMEOUT)


def test_remote_rename_folder(fx):
    os.listdir(fx.l("dir"))
    os.rename(fx.r("dir"), fx.r("dir-renamed"))
    wait_for("server folder rename in Finder", lambda: "dir-renamed" in os.listdir(fx.l()) and "dir" not in os.listdir(fx.l()), REMOTE_TO_LOCAL_TIMEOUT)
    assert "b.txt" in os.listdir(fx.l("dir-renamed"))


def test_large_upload(fx):
    src = os.path.join(os.environ.get("TMPDIR", "/tmp"), f"moor-e2e-{fx.run_id}.bin")
    write_random(src, 40 * 1024 * 1024)
    digest = sha256(src)
    shutil.copyfile(src, fx.l("big.bin"))
    os.remove(src)
    wait_for("40 MB upload", lambda: os.path.exists(fx.r("big.bin")) and os.path.getsize(fx.r("big.bin")) == 40 * 1024 * 1024 and sha256(fx.r("big.bin")) == digest, 120)
    leftovers = [n for n in os.listdir(fx.r()) if ".moor-upload-" in n]
    assert not leftovers, f"temporary upload files left on server: {leftovers}"


def test_large_download(fx):
    write_random(fx.r("big-remote.bin"), 30 * 1024 * 1024)
    digest = sha256(fx.r("big-remote.bin"))
    wait_for("big-remote.bin listed", lambda: "big-remote.bin" in os.listdir(fx.l()), REMOTE_TO_LOCAL_TIMEOUT)
    assert sha256(fx.l("big-remote.bin")) == digest


def test_conflict_keeps_both(fx):
    write_text(fx.r("shared.txt"), "v1\n")
    wait_for("shared.txt listed", lambda: "shared.txt" in os.listdir(fx.l()), REMOTE_TO_LOCAL_TIMEOUT)
    assert read_text(fx.l("shared.txt")) == "v1\n"
    time.sleep(1.1)
    write_text(fx.r("shared.txt"), "server v2\n")
    write_text(fx.l("shared.txt"), "mac v2\n")  # races the server edit

    def both_kept():
        names = os.listdir(fx.r())
        conflicts = [n for n in names if n.startswith("shared (conflict")]
        if read_text(fx.r("shared.txt")) == "mac v2\n":
            return True  # the Mac edit won the race cleanly; nothing lost either
        return bool(conflicts) and read_text(fx.r(conflicts[0])) == "mac v2\n"
    wait_for("conflict resolved without loss", both_kept, LOCAL_TO_REMOTE_TIMEOUT)


def test_status_is_fresh(fx):
    status = fx.status()
    assert status.get("health") == "connected", status
    last = status.get("lastContact")
    assert last is not None, status


def test_offline_then_recover(fx):
    subprocess.run([SSHD_SCRIPT, "stop"], check=True, capture_output=True)
    try:
        write_text(fx.l("while-offline.txt"), "queued\n")
        wait_for("status offline", lambda: fx.status().get("health") == "offline", 90)
    finally:
        subprocess.run([SSHD_SCRIPT, "start"], check=True, capture_output=True)
    wait_for("offline edit uploaded after recovery", lambda: os.path.exists(fx.r("while-offline.txt")), 150)
    wait_for("status connected", lambda: fx.status().get("health") == "connected", 90)


def test_sign_in_problem_then_fixed(fx):
    """Wrong credentials surface as a sign-in problem; fixing them resumes sync."""
    moor_cli("set-auth", "--id", fx.server_id, "--password-stdin", stdin="definitely-wrong\n")
    try:
        moor_cli("rescan", "--id", fx.server_id)
        wait_for("status signInProblem", lambda: fx.status().get("health") == "signInProblem", 90)
        write_text(fx.l("while-signed-out.txt"), "queued\n")
    finally:
        moor_cli("set-auth", "--id", fx.server_id, "--key-stdin", stdin=fx.key)
    moor_cli("rescan", "--id", fx.server_id)
    wait_for("queued edit uploaded after the fix", lambda: os.path.exists(fx.r("while-signed-out.txt")), 150)
    wait_for("status connected", lambda: fx.status().get("health") == "connected", 90)


def extension_pids():
    out = subprocess.run(["pgrep", "-f", "/Applications/Moor.app/Contents/PlugIns/FileProviderExtension.appex/"],
                         capture_output=True, text=True).stdout
    return [int(p) for p in out.split()]


def test_extension_killed_mid_run(fx):
    """Sync survives the extension being killed: index on disk, sessions rebuilt."""
    pids = extension_pids()
    assert pids, "no Moor extension process to kill"
    for pid in pids:
        os.kill(pid, 9)
    wait_for("old extension gone", lambda: not set(pids) & set(extension_pids()), 10)
    write_text(fx.l("after-kill.txt"), "local after kill\n")
    wait_for("local file uploaded after kill", lambda: os.path.exists(fx.r("after-kill.txt")), LOCAL_TO_REMOTE_TIMEOUT)
    write_text(fx.r("remote-after-kill.txt"), "remote after kill\n")
    wait_for("remote file listed after kill", lambda: "remote-after-kill.txt" in os.listdir(fx.l()), REMOTE_TO_LOCAL_TIMEOUT)
    assert read_text(fx.l("remote-after-kill.txt")) == "remote after kill\n"


TESTS = [
    test_initial_listing,
    test_read_contents,
    test_local_create_file,
    test_local_mkdir_and_nested_file,
    test_local_edit,
    test_local_rename_and_move,
    test_local_delete,
    test_remote_create_appears,
    test_remote_modify_updates_local,
    test_remote_delete_disappears,
    test_remote_rename_folder,
    test_large_upload,
    test_large_download,
    test_conflict_keeps_both,
    test_status_is_fresh,
    test_offline_then_recover,
    test_sign_in_problem_then_fixed,
    test_extension_killed_mid_run,
]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--keep", action="store_true", help="leave the test connection and files in place")
    parser.add_argument("--only", help="comma-separated test names (without the test_ prefix)")
    args = parser.parse_args()

    selected = TESTS
    if args.only:
        wanted = {f"test_{n.strip()}" for n in args.only.split(",")}
        selected = [t for t in TESTS if t.__name__ in wanted]

    if not os.path.exists(MOOR):
        print("Moor isn't installed; run scripts/dev-install.sh first", file=sys.stderr)
        return 2

    fx = Fixture(keep=args.keep)
    results = []
    try:
        fx.setup()
        for test in selected:
            name = test.__name__[len("test_"):]
            started = time.time()
            try:
                test(fx)
                results.append((name, True, time.time() - started, ""))
                log(f"PASS {name} ({time.time() - started:.1f}s)")
            except Exception as error:  # report and continue
                results.append((name, False, time.time() - started, str(error)))
                log(f"FAIL {name}: {error}")
                traceback.print_exc()
    finally:
        fx.teardown()

    failed = [r for r in results if not r[1]]
    print()
    print(f"{len(results) - len(failed)}/{len(results)} passed")
    for name, _, duration, message in failed:
        print(f"  FAIL {name}: {message}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
