#!/usr/bin/env python3
"""Soak test for Moor's Finder sync against a real server.

Clones an existing connection (credentials are copied inside Moor, never
seen by this script) to a scratch folder on the same server, then for
--minutes keeps changing files on both sides: in Finder's folder (plain
file operations) and on the server (through `Moor --cli put/rm`, which
uses its own sessions). After every change it waits until both sides
agree, and records how long that took. Server-side state is read with
`Moor --cli ls --recursive`, independently of Finder.

Everything happens under ROOT/soak-<run> on the server (ROOT defaults to
/moor-test and must be named moor-test). The run folder and the cloned
connection are removed at the end unless --keep is given.

Optionally, --watch PATH follows a file the server itself keeps writing
(e.g. the Minecraft server's logs/latest.log) through the *original*
connection's Finder folder, read-only, and reports how far Finder lags.

Usage:
  python3 -I scripts/e2e/soak.py --source-id UUID [--minutes 30]
      [--root /moor-test] [--watch /logs/latest.log] [--keep]
      [--idle-every 4] [--idle-seconds 150]

Every --idle-every cycles it waits --idle-seconds before the server change,
so the system ends the idle extension and the change has to arrive through
the app's watchdog; those latencies are reported separately.
"""

import argparse
import json
import os
import random
import statistics
import subprocess
import sys
import time
import uuid

MOOR = "/Applications/Moor.app/Contents/MacOS/Moor"
CONVERGE_TIMEOUT = 120


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def cli(*args, check=True, stdin=None):
    """stdin, if given, is bytes; output is decoded either way."""
    proc = subprocess.run([MOOR, "--cli", *args], capture_output=True, timeout=180,
                          input=stdin if stdin is not None else b"")
    proc.stdout, proc.stderr = proc.stdout.decode(errors="replace"), proc.stderr.decode(errors="replace")
    if check and proc.returncode != 0:
        raise RuntimeError(f"moor --cli {args[0]} failed ({proc.returncode}): {proc.stderr.strip()}")
    return proc.stdout.strip()


def local_tree(root):
    """{relative path: size or 'dir'} for visible items under root."""
    tree = {}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if not d.startswith(".")]
        rel_dir = os.path.relpath(dirpath, root)
        for d in dirnames:
            tree[os.path.normpath(os.path.join(rel_dir, d))] = "dir"
        for f in filenames:
            if f.startswith("."):
                continue
            path = os.path.join(dirpath, f)
            tree[os.path.normpath(os.path.join(rel_dir, f))] = os.stat(path).st_size
    return tree


def remote_tree(server_id, remote_root):
    rows = json.loads(cli("ls", "--recursive", "--id", server_id, "--path", remote_root) or "[]")
    tree = {}
    for row in rows:
        if any(part.startswith(".") for part in row["path"].split("/")):
            continue
        tree[row["path"]] = "dir" if row["kind"] == "directory" else row["size"]
    return tree


def describe_diff(a, b):
    only_a = sorted(set(a) - set(b))
    only_b = sorted(set(b) - set(a))
    differ = sorted(k for k in set(a) & set(b) if a[k] != b[k])
    return f"only in Finder: {only_a[:5]}, only on server: {only_b[:5]}, differ: {[(k, a[k], b[k]) for k in differ[:5]]}"


class Soak:
    def __init__(self, args):
        self.args = args
        self.run = uuid.uuid4().hex[:8]
        root = args.root.rstrip("/")
        if os.path.basename(root) != "moor-test":
            raise SystemExit("--root must be a folder named moor-test")
        self.remote_root = f"{root}/soak-{self.run}"
        self.server_id = None
        self.local = None
        self.latencies = {"finder->server": [], "server->finder": [], "server->finder after idle": []}
        self.failures = []
        self.ops = 0

    # ------------------------------------------------------------------ setup

    def setup(self):
        self.server_id = cli("clone", "--id", self.args.source_id, "--nickname", f"Moor soak {self.run}",
                             "--path", self.remote_root, "--create-path")
        log(f"cloned connection {self.server_id} -> {self.remote_root}")
        deadline = time.time() + 120
        while time.time() < deadline:
            path = cli("finder-path", "--id", self.server_id, check=False)
            if path and os.path.isdir(path):
                if os.path.basename(path) != f"Moor soak {self.run}":
                    raise RuntimeError(f"finder-path gave {path}, not the soak server's folder")
                self.local = path
                break
            time.sleep(1)
        if not self.local:
            raise RuntimeError("the soak folder never appeared in Finder")
        log(f"Finder folder: {self.local}")

    def teardown(self):
        if self.args.keep:
            log(f"--keep: leaving {self.server_id} and {self.remote_root}")
            return
        if self.server_id:
            cli("rm", "--id", self.server_id, "--path", self.remote_root, check=False)
            cli("remove", "--id", self.server_id, check=False)
        log("cleaned up")

    # ------------------------------------------------------------- operations

    def files(self):
        return [k for k, v in local_tree(self.local).items() if v != "dir"]

    def dirs(self):
        return [k for k, v in local_tree(self.local).items() if v == "dir"]

    def random_bytes(self):
        size = random.choice([0, 10, 1000, 50_000, 700_000, 3_000_000])
        return os.urandom(size)

    def local_op(self):
        files, dirs = self.files(), self.dirs()
        choice = random.choice(["create", "create", "edit", "rename", "mkdir", "delete", "nested"])
        if choice in ("edit", "rename", "delete") and not files:
            choice = "create"
        if choice == "nested" and not dirs:
            choice = "mkdir"
        name = f"f-{uuid.uuid4().hex[:6]}.bin"
        if choice == "create":
            with open(os.path.join(self.local, name), "wb") as handle:
                handle.write(self.random_bytes())
        elif choice == "nested":
            with open(os.path.join(self.local, random.choice(dirs), name), "wb") as handle:
                handle.write(self.random_bytes())
        elif choice == "edit":
            with open(os.path.join(self.local, random.choice(files)), "wb") as handle:
                handle.write(self.random_bytes())
        elif choice == "rename":
            src = random.choice(files)
            os.rename(os.path.join(self.local, src), os.path.join(self.local, os.path.dirname(src), "r-" + name))
        elif choice == "mkdir":
            os.mkdir(os.path.join(self.local, f"d-{uuid.uuid4().hex[:6]}"))
        elif choice == "delete":
            os.remove(os.path.join(self.local, random.choice(files)))
        return f"Finder {choice}"

    def remote_op(self):
        tree = remote_tree(self.server_id, self.remote_root)
        files = [k for k, v in tree.items() if v != "dir"]
        choice = random.choice(["create", "create", "edit", "delete"])
        if choice != "create" and not files:
            choice = "create"
        if choice == "delete":
            cli("rm", "--id", self.server_id, "--path", f"{self.remote_root}/{random.choice(files)}")
            return "server delete"
        target = f"s-{uuid.uuid4().hex[:6]}.bin" if choice == "create" else random.choice(files)
        # Through stdin: the CLI is sandboxed and can't open our temp files.
        cli("put", "--id", self.server_id, "--path", f"{self.remote_root}/{target}", "--from", "-",
            stdin=self.random_bytes())
        return f"server {choice}"

    def wait_converged(self, direction, what, record_as=None):
        """Waits until Finder's folder and the server list the same tree.

        Only the side that's catching up is polled: after a Finder change
        the server listing (one SSH login per poll, so every 2 s), after a
        server change Finder's folder (cheap, every 0.5 s). Latencies
        toward the server include the CLI's own login, about a second.
        """
        started = time.time()
        last = None
        stable = None
        while time.time() - started < CONVERGE_TIMEOUT:
            try:
                if direction == "finder->server":
                    local, remote = local_tree(self.local), remote_tree(self.server_id, self.remote_root)
                else:
                    if stable is None:
                        stable = remote_tree(self.server_id, self.remote_root)
                    local, remote = local_tree(self.local), stable
                if local == remote:
                    elapsed = time.time() - started
                    self.latencies[record_as or direction].append(elapsed)
                    return elapsed
                last = describe_diff(local, remote)
            except (OSError, RuntimeError, json.JSONDecodeError) as error:
                last = f"error: {error}"
            # Each server check is a fresh login (`Moor --cli ls`).
            time.sleep(self.args.poll_seconds if direction == "finder->server" else 0.5)
        self.failures.append(f"{what}: no agreement after {CONVERGE_TIMEOUT}s ({last})")
        log(f"FAIL {what}: {last}")
        return None

    def check_status(self):
        status = json.loads(cli("status", "--id", self.server_id, check=False) or "{}")
        if status.get("health") != "connected":
            self.failures.append(f"status {status.get('health')}: {status.get('message')}")
            log(f"status not connected: {status}")

    def watch_check(self):
        if not self.args.watch:
            return
        local = cli("finder-path", "--id", self.args.source_id, "--path", self.args.watch, check=False)
        rows = json.loads(cli("ls", "--id", self.args.source_id, "--path", self.args.watch, check=False) or "[]")
        if not local or not rows or not os.path.exists(local):
            log(f"watch: can't compare {self.args.watch} yet")
            return
        local_size, server_size = os.stat(local).st_size, rows[0]["size"]
        log(f"watch {self.args.watch}: Finder {local_size} bytes, server {server_size} bytes, lag {server_size - local_size}")

    # -------------------------------------------------------------------- run

    def run_loop(self):
        deadline = time.time() + self.args.minutes * 60
        cycle = 0
        while time.time() < deadline:
            cycle += 1
            what = self.local_op()
            self.ops += 1
            took = self.wait_converged("finder->server", what)
            if took is not None:
                log(f"{what}: agreed in {took:.1f}s")
            idle = self.args.idle_every and cycle % self.args.idle_every == 0
            if idle:
                # Long enough for the system to end the idle extension: the
                # next server change then only shows up if the app's
                # watchdog wakes it.
                log(f"idle for {self.args.idle_seconds}s")
                time.sleep(self.args.idle_seconds)
            what = self.remote_op()
            self.ops += 1
            took = self.wait_converged("server->finder", what,
                                       record_as="server->finder after idle" if idle else None)
            if took is not None:
                log(f"{what}{' (after idle)' if idle else ''}: agreed in {took:.1f}s")
            if cycle % 5 == 0:
                self.check_status()
                self.watch_check()

    def report(self):
        print()
        print(f"{self.ops} operations, {len(self.failures)} failures")
        for direction, values in self.latencies.items():
            if values:
                values = sorted(values)
                p95 = values[min(len(values) - 1, int(len(values) * 0.95))]
                print(f"  {direction}: n={len(values)} median {statistics.median(values):.1f}s p95 {p95:.1f}s max {values[-1]:.1f}s")
        for failure in self.failures:
            print(f"  FAIL {failure}")
        return 1 if self.failures else 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-id", required=True, help="connection to clone (its credentials are reused)")
    parser.add_argument("--minutes", type=float, default=30)
    parser.add_argument("--root", default="/moor-test")
    parser.add_argument("--watch", help="server path of a file the server keeps writing, followed read-only")
    parser.add_argument("--keep", action="store_true")
    parser.add_argument("--poll-seconds", type=float, default=2,
                        help="wait between server checks, each a new login; managed hosts throttle "
                             "frequent logins (one rejected them after ~25 min at 2 s), so use 6+ there")
    parser.add_argument("--idle-every", type=int, default=4, help="pause before every Nth server change (0: never)")
    # Past the engine's 120 s hot window, after which its keep-alive stops
    # and the system ends the extension within seconds.
    parser.add_argument("--idle-seconds", type=float, default=150)
    args = parser.parse_args()
    soak = Soak(args)
    try:
        soak.setup()
        soak.run_loop()
    finally:
        soak.teardown()
    return soak.report()


if __name__ == "__main__":
    sys.exit(main())
