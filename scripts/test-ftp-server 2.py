#!/usr/bin/env python3
"""Throwaway plain-FTP server for Moor's integration tests.

Standard library only. Binds 127.0.0.1, one user/password, passive mode
(PASV and EPSV), one thread per control connection. Not secure and not
meant for anything but tests; see scripts/test-ftp-server.sh.

Behaviour knobs (so the client can be tested against differing servers):
  --no-mlsd            MLSD and MLST answer 500 and FEAT omits them.
  --rmd-code N         reply code for RMD on a non-empty directory (default 550).
  --rnto-overwrite     RNTO silently replaces an existing target. By default
                       it refuses with 550, like many real servers.

Files whose name starts with "slow-" are served by RETR at about 1 MB/s so
cancellation tests have time to cancel.
"""
import argparse
import os
import posixpath
import socket
import socketserver
import stat
import time

ARGS = None
ROOT = None


class Session(socketserver.StreamRequestHandler):
    def setup(self):
        super().setup()
        self.user = None
        self.authed = False
        self.cwd = "/"
        self.rnfr = None
        self.pasv = None

    # -- helpers -----------------------------------------------------------
    def reply(self, text):
        self.wfile.write((text + "\r\n").encode("utf-8", "surrogateescape"))
        self.wfile.flush()

    def virt(self, arg):
        """Normalized virtual absolute path for a client argument."""
        if not arg:
            arg = "."
        p = arg if arg.startswith("/") else posixpath.join(self.cwd, arg)
        p = posixpath.normpath(p)
        if not p.startswith("/"):
            p = "/"
        if p.startswith("//"):
            p = "/" + p.lstrip("/")
        return p

    def real(self, vpath):
        return os.path.join(ROOT, vpath.lstrip("/"))

    def close_pasv(self):
        if self.pasv:
            try:
                self.pasv.close()
            except OSError:
                pass
            self.pasv = None

    def open_data(self):
        if not self.pasv:
            self.reply("425 Use PASV or EPSV first.")
            return None
        lsock = self.pasv
        self.pasv = None
        lsock.settimeout(10)
        try:
            self.reply("150 Opening data connection.")
            conn, _ = lsock.accept()
            return conn
        except OSError:
            self.reply("425 Can't open data connection.")
            return None
        finally:
            lsock.close()

    def listener(self):
        self.close_pasv()
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        s.listen(1)
        self.pasv = s
        return s.getsockname()[1]

    def mlsx_facts(self, st):
        kind = "dir" if stat.S_ISDIR(st.st_mode) else "file"
        mod = time.strftime("%Y%m%d%H%M%S", time.gmtime(st.st_mtime))
        return "type=%s;size=%d;modify=%s;UNIX.mode=%04o;" % (
            kind, st.st_size, mod, stat.S_IMODE(st.st_mode))

    def ls_line(self, name, st, target=None):
        mode = stat.filemode(st.st_mode)
        t = time.localtime(st.st_mtime)  # LIST has no zone; clients assume local
        if time.time() - st.st_mtime < 180 * 86400:
            when = time.strftime("%b %d %H:%M", t)
        else:
            when = time.strftime("%b %d  %Y", t)
        line = "%s   1 ftp ftp %12d %s %s" % (mode, st.st_size, when, name)
        if stat.S_ISLNK(st.st_mode) and target is not None:
            line += " -> " + target  # as ls -l and real servers print links
        return line

    # -- main loop ---------------------------------------------------------
    def handle(self):
        self.reply("220 moor test ftpd ready")
        while True:
            try:
                raw = self.rfile.readline(8192)
            except (OSError, ConnectionError):
                break
            if not raw:
                break
            line = raw.decode("utf-8", "surrogateescape").rstrip("\r\n")
            cmd, _, arg = line.partition(" ")
            cmd = cmd.upper()
            if ARGS.verbose and cmd != "PASS":
                print("%s %s" % (cmd, arg), flush=True)
            fn = getattr(self, "do_" + cmd, None)
            try:
                if cmd == "QUIT":
                    self.reply("221 Goodbye.")
                    break
                if cmd not in ("USER", "PASS", "FEAT", "OPTS", "NOOP", "SYST") and not self.authed:
                    self.reply("530 Please login with USER and PASS.")
                    continue
                if fn is None:
                    self.reply("500 Unknown command.")
                else:
                    fn(arg)
            except (OSError, ConnectionError):
                try:
                    self.reply("451 Local error.")
                except OSError:
                    break
        self.close_pasv()

    # -- commands ----------------------------------------------------------
    def do_USER(self, arg):
        self.user = arg
        self.authed = False
        self.reply("331 Password required.")

    def do_PASS(self, arg):
        if self.user == ARGS.user and arg == ARGS.password:
            self.authed = True
            self.reply("230 Logged in.")
        else:
            self.reply("530 Login incorrect.")

    def do_SYST(self, arg):
        self.reply("215 UNIX Type: L8")

    def do_FEAT(self, arg):
        self.wfile.write(b"211-Features:\r\n")
        if not ARGS.no_mlsd:
            self.wfile.write(b" MLST type*;size*;modify*;UNIX.mode*;\r\n MLSD\r\n")
        self.wfile.write(b" EPSV\r\n SIZE\r\n MDTM\r\n UTF8\r\n211 End\r\n")
        self.wfile.flush()

    def do_OPTS(self, arg):
        self.reply("200 OK")

    def do_NOOP(self, arg):
        self.reply("200 OK")

    def do_TYPE(self, arg):
        self.reply("200 Type set.")

    def do_MODE(self, arg):
        self.reply("200 OK")

    def do_STRU(self, arg):
        self.reply("200 OK")

    def do_PWD(self, arg):
        self.reply('257 "%s" is the current directory.' % self.cwd.replace('"', '""'))

    do_XPWD = do_PWD

    def do_CWD(self, arg):
        v = self.virt(arg)
        if os.path.isdir(self.real(v)):
            self.cwd = v
            self.reply("250 OK.")
        else:
            self.reply("550 No such directory.")

    def do_CDUP(self, arg):
        self.do_CWD("..")

    def do_EPSV(self, arg):
        port = self.listener()
        self.reply("229 Entering Extended Passive Mode (|||%d|)" % port)

    def do_PASV(self, arg):
        port = self.listener()
        self.reply("227 Entering Passive Mode (127,0,0,1,%d,%d)" % (port >> 8, port & 255))

    def _send_text(self, text):
        conn = self.open_data()
        if not conn:
            return
        try:
            conn.sendall(text.encode("utf-8", "surrogateescape"))
            conn.close()
            self.reply("226 Transfer complete.")
        except OSError:
            self.reply("426 Connection closed; transfer aborted.")

    def do_LIST(self, arg):
        # Ignore ls-style flags such as "-a".
        words = [w for w in arg.split(" ") if w]
        while words and words[0].startswith("-"):
            words.pop(0)
        v = self.virt(" ".join(words))
        real = self.real(v)
        if not os.path.exists(real):
            return self.reply("550 No such file or directory.")
        lines = []
        if os.path.isdir(real):
            for name in sorted(os.listdir(real)):
                try:
                    full = os.path.join(real, name)
                    st = os.lstat(full)
                    target = os.readlink(full) if stat.S_ISLNK(st.st_mode) else None
                    lines.append(self.ls_line(name, st, target))
                except OSError:
                    pass
        else:
            lines.append(self.ls_line(posixpath.basename(v), os.lstat(real)))
        self._send_text("".join(l + "\r\n" for l in lines))

    def do_MLSD(self, arg):
        if ARGS.no_mlsd:
            return self.reply("500 MLSD not understood.")
        v = self.virt(arg)
        real = self.real(v)
        if not os.path.exists(real):
            return self.reply("550 No such directory.")
        if not os.path.isdir(real):
            return self.reply("501 Not a directory.")
        lines = []
        for name in sorted(os.listdir(real)):
            full = os.path.join(real, name)
            try:
                st = os.lstat(full)
            except OSError:
                continue
            if stat.S_ISLNK(st.st_mode):
                facts = "type=OS.unix=slink:%s;size=%d;" % (os.readlink(full), st.st_size)
            else:
                facts = self.mlsx_facts(st)
            lines.append("%s %s\r\n" % (facts, name))
        self._send_text("".join(lines))

    def do_MLST(self, arg):
        if ARGS.no_mlsd:
            return self.reply("500 MLST not understood.")
        v = self.virt(arg)
        real = self.real(v)
        if not os.path.exists(real):
            return self.reply("550 No such file or directory.")
        st = os.stat(real)
        self.wfile.write(("250- Listing %s\r\n %s %s\r\n250 End\r\n" % (
            v, self.mlsx_facts(st), v)).encode("utf-8", "surrogateescape"))
        self.wfile.flush()

    def do_SIZE(self, arg):
        real = self.real(self.virt(arg))
        if os.path.isfile(real):
            self.reply("213 %d" % os.path.getsize(real))
        else:
            self.reply("550 Not a regular file.")

    def do_MDTM(self, arg):
        real = self.real(self.virt(arg))
        if os.path.isfile(real):
            self.reply("213 " + time.strftime("%Y%m%d%H%M%S", time.gmtime(os.path.getmtime(real))))
        else:
            self.reply("550 Not a regular file.")

    def do_RETR(self, arg):
        v = self.virt(arg)
        real = self.real(v)
        if not os.path.isfile(real):
            return self.reply("550 No such file.")
        conn = self.open_data()
        if not conn:
            return
        slow = posixpath.basename(v).startswith("slow-")
        try:
            with open(real, "rb") as f:
                while True:
                    chunk = f.read(65536)
                    if not chunk:
                        break
                    conn.sendall(chunk)
                    if slow:
                        time.sleep(0.0625)  # 64 KiB per 62.5 ms = 1 MiB/s
            conn.close()
            self.reply("226 Transfer complete.")
        except OSError:
            try:
                conn.close()
            except OSError:
                pass
            self.reply("426 Connection closed; transfer aborted.")

    def do_STOR(self, arg):
        v = self.virt(arg)
        real = self.real(v)
        if not os.path.isdir(os.path.dirname(real)) or os.path.isdir(real):
            return self.reply("550 Cannot create file.")
        conn = self.open_data()
        if not conn:
            return
        try:
            conn.settimeout(30)
            with open(real, "wb") as f:
                while True:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    f.write(chunk)
            conn.close()
            self.reply("226 Transfer complete.")
        except OSError:
            self.reply("426 Connection closed; transfer aborted.")

    def do_DELE(self, arg):
        real = self.real(self.virt(arg))
        if os.path.isfile(real) or os.path.islink(real):
            os.remove(real)
            self.reply("250 Deleted.")
        else:
            self.reply("550 No such file.")

    def do_MKD(self, arg):
        v = self.virt(arg)
        real = self.real(v)
        if os.path.lexists(real):
            return self.reply("550 File exists.")
        if not os.path.isdir(os.path.dirname(real)):
            return self.reply("550 No such directory.")
        os.mkdir(real)
        self.reply('257 "%s" created.' % v.replace('"', '""'))

    def do_RMD(self, arg):
        real = self.real(self.virt(arg))
        if not os.path.isdir(real):
            return self.reply("550 No such directory.")
        try:
            os.rmdir(real)
            self.reply("250 Removed.")
        except OSError:
            self.reply("%d Directory not empty." % ARGS.rmd_code)

    def do_RNFR(self, arg):
        real = self.real(self.virt(arg))
        if os.path.lexists(real):
            self.rnfr = real
            self.reply("350 Ready for RNTO.")
        else:
            self.rnfr = None
            self.reply("550 No such file or directory.")

    def do_RNTO(self, arg):
        src, self.rnfr = self.rnfr, None
        if not src:
            return self.reply("503 RNFR required first.")
        real = self.real(self.virt(arg))
        if not os.path.isdir(os.path.dirname(real)):
            return self.reply("550 No such directory.")
        if os.path.lexists(real) and not ARGS.rnto_overwrite:
            return self.reply("550 Target exists.")
        try:
            os.rename(src, real)
            self.reply("250 Renamed.")
        except OSError:
            self.reply("550 Rename failed.")


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 64


def main():
    global ARGS, ROOT
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=2121)
    ap.add_argument("--root", required=True)
    ap.add_argument("--user", default="moor")
    ap.add_argument("--password", default="moorpass")
    ap.add_argument("--no-mlsd", action="store_true")
    ap.add_argument("--rmd-code", type=int, default=550)
    ap.add_argument("--rnto-overwrite", action="store_true")
    ap.add_argument("--verbose", action="store_true", help="log every command to stdout")
    ARGS = ap.parse_args()
    ROOT = os.path.realpath(ARGS.root)
    os.makedirs(ROOT, exist_ok=True)
    srv = Server(("127.0.0.1", ARGS.port), Session)
    print("listening on 127.0.0.1:%d root=%s" % (ARGS.port, ROOT), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
