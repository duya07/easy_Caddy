#!/usr/bin/env python3
"""Isolated Linux acceptance for the 1.2.0 usability batch; real Bash, mocked services."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pty
import re
import select
import shlex
import shutil
import struct
import subprocess
import sys
import tarfile
import termios
import time
import unicodedata


class Suite:
    def __init__(self, args):
        self.out = Path(args.evidence_dir).resolve()
        assert str(self.out).startswith('/tmp/') and os.geteuid() == 0
        self.out.mkdir(mode=0o700, parents=True, exist_ok=False)
        self.script = Path(args.script).resolve()
        self.caddy = Path(args.caddy_bin).resolve()
        self.only = [x for x in args.only.split(',') if x]
        self.results = []

    def case(self, name, callback):
        if self.only and name not in self.only:
            return
        try:
            fixture = Fixture(self, name)
            callback(fixture)
            blocked = fixture.root / 'blocked.trace'
            assert not blocked.exists(), 'blocked operation: ' + blocked.read_text()
            status, reason = 'passed', ''
        except Exception as exc:
            status, reason = 'failed', repr(exc)
        self.results.append({'case': name, 'status': status, 'reason': reason[:4000]})
        print(status.upper() + ' ' + name + ' ' + reason[:400], flush=True)

    def finish(self):
        summary = {'sourceSha256': hashlib.sha256(self.script.read_bytes()).hexdigest(),
                   'passed': sum(x['status'] == 'passed' for x in self.results),
                   'failed': sum(x['status'] == 'failed' for x in self.results), 'results': self.results}
        (self.out / 'summary.json').write_text(json.dumps(summary, ensure_ascii=False, indent=2))
        print(json.dumps({k: v for k, v in summary.items() if k != 'results'}), flush=True)
        return 1 if summary['failed'] or not self.results else 0


class Fixture:
    def __init__(self, suite, name):
        self.suite = suite
        self.root = suite.out / name
        self.root.mkdir(mode=0o700)
        for sub in ['bin', 'state', 'storage', 'units', 'worker', 'config', 'home']:
            (self.root / sub).mkdir(mode=0o700)
        self.config = self.root / 'config/Caddyfile'
        self.registry = self.root / 'registry'
        self.state = self.root / 'state'
        self.config.write_text('{\n admin off\n storage file_system {\n  root '
                               + json.dumps(str(self.root / 'storage')) + '\n }\n}\n')
        self.registry.write_text('')
        # Even an old product with fixed system paths must never write outside the fixture.
        self.tool('sudo', 'for x in "$@"; do case "$x" in /etc/*|/usr/*|/root/*|/var/*) '
                  'printf "sudo %s\\n" "$*" >> "$UX_ROOT/blocked.trace"; exit 90;; esac; done\nexec "$@"')
        self.tool('systemctl', 'printf "%s\\n" "$*" >> "$UX_ROOT/service.trace"\n'
                  'case "$1" in show) case "$*" in *MainPID*) echo 0;; *User*) echo root;; esac;;\n'
                  ' is-active) echo active;; esac\nexit 0')
        self.tool('journalctl', 'cat -- "$UX_ROOT/journal" 2>/dev/null; exit 0')
        for name in ['apt-get', 'gpg', 'curl']:
            self.tool(name, 'printf "%s\\n" "' + name + ' $*" >> "$UX_ROOT/blocked.trace"; exit 90')
        (self.root / 'bin/caddy').symlink_to(suite.caddy)
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(('CERT_', 'CADDY', 'ECADDY', 'EASY_')) and k not in ('COLUMNS', 'NO_COLOR')}
        self.env.update(EASY_CADDY_TEST_MODE='1', UX_ROOT=str(self.root), HOME=str(self.root / 'home'),
                        PATH=str(self.root / 'bin') + ':/usr/bin:/bin', CADDYFILE=str(self.config),
                        PROXY_CONFIG_FILE=str(self.registry), CERT_STATE_DIR=str(self.state),
                        CERT_STORAGE_DIR_OVERRIDE=str(self.root / 'storage'),
                        CERT_WORKER_INSTALL_DIR=str(self.root / 'worker'),
                        CERT_SYSTEMD_UNIT_DIR=str(self.root / 'units'),
                        LOG_SYSTEMD_UNIT_DIR=str(self.root / 'units'),
                        LOG_MANAGER_STATE_DIR=str(self.root / 'logs'),
                        EASY_CADDY_CONFIG_DIR=str(self.root / 'state'), EASY_CADDY_UNDO_DIR=str(self.root / 'state/undo'),
                        CADDY_APT_KEYRING=str(self.root / 'keyring.gpg'), CADDY_APT_LIST=str(self.root / 'caddy.list'),
                        BACKUP_OUTPUT_DIR=str(self.root / 'home'),
                        DEPENDENCY_STATE_DIR=str(self.root / 'dependencies'), TERM='xterm-256color', LC_ALL='C.UTF-8')
        self.steps = 0

    def tool(self, name, body):
        path = self.root / 'bin' / name
        # Debian 11 without merged /usr keeps mv, tar and others in /bin only.
        body = re.sub(r'/usr/bin/([a-z0-9]+)', lambda x: shutil.which(x[1], path='/usr/bin:/bin') or x[0], body)
        path.write_text('#!/bin/bash\n' + body + '\n')
        path.chmod(0o700)

    def certificate(self, domain, days=90, issuer='fixture'):
        leaf = self.root / 'storage/certificates' / issuer / domain
        leaf.mkdir(parents=True, exist_ok=True)
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', str(days),
                        '-subj', '/CN=' + domain, '-addext', 'subjectAltName=DNS:' + domain,
                        '-keyout', str(leaf / (domain + '.key')), '-out', str(leaf / (domain + '.crt'))],
                       check=True, capture_output=True, timeout=20)
        return leaf / (domain + '.crt')

    def execute(self, argv, stdin='', timeout=60):
        self.steps += 1
        p = subprocess.run([str(x) for x in argv], input=stdin, text=True, capture_output=True,
                           env=self.env, timeout=timeout)
        (self.root / f'step-{self.steps:03d}.json').write_text(json.dumps(
            {'argv': [str(x) for x in argv], 'exit': p.returncode, 'stdout': p.stdout, 'stderr': p.stderr},
            ensure_ascii=False, indent=2))
        return p

    def call(self, command, stdin='', timeout=60):
        return self.execute(['/bin/bash', '-c', 'source "$1" || exit 98; ' + command, '_', self.suite.script],
                            stdin, timeout)

    def terminal(self, argv, steps=(), size=(24, 80), stdin=None, timeout=30):
        """Run on a real PTY; steps are (marker, answer) or (marker, answer, new size). Returns (exit, plain text)."""
        self.steps += 1
        master, slave = pty.openpty()
        resize = lambda rows, cols: fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', rows, cols, 0, 0))
        resize(*size)
        proc = subprocess.Popen([str(x) for x in argv], stdin=slave if stdin is None else subprocess.PIPE,
                                stdout=slave, stderr=slave, env=self.env, start_new_session=True)
        if stdin is not None:
            proc.stdin.write(stdin.encode())
            proc.stdin.close()
        raw, seen, steps, deadline = bytearray(), 0, list(steps), time.monotonic() + timeout
        try:
            while time.monotonic() < deadline:
                if select.select([master], [], [], .1)[0]:
                    raw += os.read(master, 65536)
                elif proc.poll() is not None:
                    break
                while steps and steps[0][0].encode() in raw[seen:]:
                    marker, answer, *extra = steps.pop(0)
                    seen = raw.index(marker.encode(), seen) + len(marker.encode())
                    if extra:
                        resize(*extra[0])
                    os.write(master, answer.encode())
            check(proc.poll() is not None and not steps, 'terminal timeout', steps, raw.decode('utf-8', 'replace')[-1500:])
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait()
            os.close(master)
            os.close(slave)
            (self.root / f'step-{self.steps:03d}.terminal').write_bytes(raw)
        text = re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]', '', raw.decode('utf-8')).replace('\r\n', '\n')
        return proc.returncode, text

    def terminal_call(self, command, *args, **options):
        return self.terminal(['/bin/bash', '-c', 'source "$1" || exit 98; ' + command, '_', self.suite.script], *args, **options)

    def cli(self, *args, stdin=''):
        return self.execute(['/bin/bash', self.suite.script, *args], stdin)


def check(condition, *detail):
    if not condition:
        raise AssertionError(detail)


# A1: a lost process-substitution status must not turn complete data into a failure.
WAIT_LOST = 'wait() { return 127; }; '


def sync_status_lost(c):
    cert = c.certificate('alpha.test')
    root = shlex.quote(str(c.root / 'storage'))
    p = c.call(WAIT_LOST + 'certificate_candidates ' + root + ' alpha.test')
    check(p.returncode == 0 and p.stdout == str(cert) + '\0', p)
    p = c.call(WAIT_LOST + 'certificate_select_pair ' + root + ' alpha.test')
    check(p.returncode == 0 and p.stdout.strip() == str(cert), p)
    export = c.root / 'export'
    (c.state / 'export-directory').write_text(str(export) + '\n')
    (c.state / 'export-domains').write_text('alpha.test\n')
    p = c.call(WAIT_LOST + 'sync_certificates')
    check(p.returncode == 0 and (export / 'alpha.test/fullchain.pem').read_bytes() == cert.read_bytes(), p)
    for function in ['list_certificates', 'certificate_technical_details', 'certificate_context_certificates',
                     '_cb_collect_domains ' + root + ' "" ""']:
        p = c.call(WAIT_LOST + function)
        check(p.returncode == 0 and 'alpha.test' in p.stdout, function, p)


def sync_real_failure(c):
    c.certificate('alpha.test')
    root = shlex.quote(str(c.root / 'storage'))
    (c.state / 'export-directory').write_text(str(c.root / 'export') + '\n')
    (c.state / 'export-domains').write_text('alpha.test\n')
    # Complete output followed by a nonzero status is still a failure.
    c.tool('find', '/usr/bin/find "$@"; exit 1')
    p = c.call('certificate_candidates ' + root)
    check(p.returncode != 0 and '证书目录遍历失败' in p.stderr, p)
    p = c.call('certificate_select_pair ' + root + ' alpha.test')
    check(p.returncode == 1, p)
    p = c.call('sync_certificates')
    check(p.returncode != 0 and not (c.root / 'export/alpha.test').exists(), p)
    check('无法发现证书' in (c.state / 'sync.log').read_text(), 'sync.log')
    # A producer killed before it can report has no end record.
    c.tool('find', '/usr/bin/find "$@"')
    p = c.call('certificate_candidates() { printf "/partial.crt\\0"; kill -9 "$BASHPID"; }; '
               'certificate_select_pair ' + root + ' alpha.test')
    check(p.returncode == 1, p)


def sync_stress(c):
    c.certificate('alpha.test')
    root = shlex.quote(str(c.root / 'storage'))
    p = c.call('fail=0; for ((i=0;i<3000;i++)); do out=$(_cb_collect_domains ' + root +
               ' "" "") && [ "$out" = alpha.test ] || fail=$((fail+1)); done; echo "fail=$fail"', timeout=600)
    check(p.stdout.strip() == 'fail=0', p.stdout, p.stderr[-500:])


# A2: the background snapshot follows the script without touching units or services.
WARN_REFRESH = '! 后台证书任务没能更新到新版，仍按旧版运行。'


def versioned(c, version):
    lines = c.suite.script.read_text(encoding='utf-8').split('\n')
    index = next(i for i, x in enumerate(lines) if x.startswith("SCRIPT_VERSION='"))
    lines[index] = "SCRIPT_VERSION='" + version + "'"
    return '\n'.join(lines).encode()


def install_worker(c, data):
    path = c.root / 'worker/easyCaddy.sh'
    path.write_bytes(data)
    path.chmod(0o700)
    return path


def worker_refresh(c):
    current = c.suite.script.read_bytes()
    for unit in ['easy-caddy-cert-sync.service', 'easy-caddy-cert-sync.timer']:
        (c.root / 'units' / unit).write_text('unit marker\n')
    for run in [lambda: c.cli('version'), lambda: c.execute(['/bin/bash', c.suite.script], '0\n')]:
        worker = install_worker(c, versioned(c, '0.9.0'))
        inode = worker.stat().st_ino
        p = run()
        check(p.returncode == 0 and worker.read_bytes() == current, p)
        check(worker.stat().st_ino != inode and worker.stat().st_mode & 0o777 == 0o700, 'atomic replacement')
    # The installed command itself (source == target) must refresh too.
    command = c.root / 'bin/ecaddy'
    command.write_bytes(current)
    command.chmod(0o755)
    c.env['ECADDY_BIN'] = str(command)
    worker = install_worker(c, versioned(c, '0.9.0'))
    p = c.execute([command, 'version'])
    check(p.returncode == 0 and worker.read_bytes() == current, p)
    check([x.name for x in (c.root / 'worker').iterdir()] == ['easyCaddy.sh'], 'no temporary files')
    check(all(x.read_text() == 'unit marker\n' for x in (c.root / 'units').iterdir()), 'units untouched')
    trace = c.root / 'service.trace'
    check(not trace.exists() or all(x.startswith('is-active') for x in trace.read_text().splitlines()), 'no service calls')


def worker_untouched(c):
    c.cli('version')
    worker = c.root / 'worker/easyCaddy.sh'
    check(not worker.exists(), 'must not create a snapshot')
    same = c.suite.script.read_bytes() + b'\n# same version marker\n'
    foreign = versioned(c, '0.9.0').replace(b'# EASY_CADDY_SCRIPT_ID=duya07/easy_Caddy', b'# another-script')
    for data in [same, versioned(c, '99.0.0'), foreign]:
        install_worker(c, data)
        check(c.cli('version').returncode == 0 and worker.read_bytes() == data, 'snapshot must stay')
    old = versioned(c, '0.9.0')
    install_worker(c, old)
    os.chown(worker, 65534, 65534)
    check(c.cli('version').returncode == 0 and worker.read_bytes() == old, 'foreign owner')
    worker.unlink()
    victim = c.root / 'victim'
    victim.write_bytes(old)
    worker.symlink_to(victim)
    check(c.cli('version').returncode == 0 and worker.is_symlink() and victim.read_bytes() == old, 'symlink')
    worker.unlink()
    install_worker(c, old)
    for entry in ['--sync-certificates', '--certificate-maintenance']:
        check(c.cli(entry).returncode == 0 and worker.read_bytes() == old, entry)


def worker_refresh_failure(c):
    old = versioned(c, '0.9.0')
    worker = install_worker(c, old)
    c.tool('mv', 'exit 77')
    p = c.cli('version')
    check(p.returncode == 0 and p.stdout.startswith('easy_Caddy ') and worker.read_bytes() == old, p)
    check(p.stderr.strip() == WARN_REFRESH, p.stderr)
    check([x.name for x in worker.parent.iterdir()] == ['easyCaddy.sh'], 'temporary file left')


def worker_refresh_after_update(c):
    source = c.root / 'local.sh'
    source.write_bytes(c.suite.script.read_bytes())
    remote = c.root / 'remote.sh'
    remote.write_bytes(versioned(c, '99.0.0'))
    worker = install_worker(c, versioned(c, '0.9.0'))
    c.tool('curl', 'while [ "$#" -gt 0 ]; do case "$1" in --output) shift; out=$1;; esac; shift; done\n'
           'cat -- "$UX_ROOT/remote.sh" > "$out"')
    p = c.execute(['/bin/bash', source, '--update'], 'y\n')
    check(p.returncode == 0 and '更新成功' in p.stdout and source.read_bytes() == remote.read_bytes(), p)
    check(worker.read_bytes() == remote.read_bytes() and '仍按原版运行' not in p.stdout, p)


# A4/B5: package operations against an apt/gpg/systemctl model with one ordered trace.
def package_tools(c):
    c.env['UX_CADDY'] = str(c.suite.caddy)
    c.tool('apt-get', 'printf "apt-get %s\\n" "$*" >> "$UX_ROOT/order.trace"\n'
           'n=$(grep -c "^apt-get update" "$UX_ROOT/order.trace")\ncase "$*" in\n'
           ' update) [ "${FAULT:-}" != "update$n" ] || exit 100;;\n'
           ' *remove*) [ "${FAULT:-}" != not-packaged ] || exit 0\n   if [ "${FAULT:-}" = purge ]; then rm -f "$UX_ROOT/active-caddy"; exit 100; fi\n'
           '   rm -rf "$UX_ROOT/bin/caddy" "$UX_ROOT/config" "$UX_ROOT/active-caddy" "$UX_ROOT/storage";;\n'
           ' *" caddy") [ "${FAULT:-}" != caddy ] || exit 100; [ "${FAULT:-}" = missing ] || ln -sf "$UX_CADDY" "$UX_ROOT/bin/caddy";;\n'
           ' *) [ "${FAULT:-}" != tools ] || exit 100;; esac\nexit 0')
    c.tool('dpkg-query', 'exit 1')
    c.tool('curl', 'url=; out=\nfor x in "$@"; do case "$x" in https:*) url=$x;; esac; done\n'
           'while [ "$#" -gt 0 ]; do case "$1" in -o) out=$2; shift;; esac; shift; done\n'
           'case "$url" in *gpg.key) name=key; body="NEW KEY";; *) name=list; body="deb NEW LIST";; esac\n'
           '[ "${FAULT:-}" != "$name-download" ] || { [ -z "$out" ] || printf partial > "$out"; exit 22; }\n'
           '[ "${FAULT:-}" != "$name-empty" ] || body=\n'
           'if [ -n "$out" ]; then printf %s "$body" > "$out"; else printf %s "$body"; fi')
    # Like gpg: asks before overwriting unless told not to, and cannot ask without an answer.
    c.tool('gpg', 'out=; yes=no; in=\nwhile [ "$#" -gt 0 ]; do case "$1" in -o) out=$2; shift;; --yes) yes=yes;; -*) ;; *) in=$1;; esac; shift; done\n'
           '[ "${FAULT:-}" != gpg ] || exit 2\n'
           'if [ -e "$out" ] && [ "$yes" = no ]; then echo "File exists. Overwrite? (y/N)" >> "$UX_ROOT/asked.trace"; exit 2; fi\n'
           'cat ${in:+"$in"} > "$out"')
    c.tool('systemctl', 'printf "systemctl %s\\n" "$*" >> "$UX_ROOT/order.trace"\na=()\nfor x in "$@"; do case "$x" in --*) ;; *) a+=("$x");; esac; done\n'
           'case "${a[0]}" in is-active) [ -e "$UX_ROOT/active-${a[1]}" ]; exit;; show) case "$*" in *MainPID*) echo 0;; esac;;\n'
           ' stop|disable) for x in "${a[@]:1}"; do rm -f "$UX_ROOT/active-$x"; done;;\n'
           ' start) for x in "${a[@]:1}"; do : > "$UX_ROOT/active-$x"; done;; esac\nexit 0')


def order(c):
    path = c.root / 'order.trace'
    return path.read_text().splitlines() if path.exists() else []


def install_success(c):
    package_tools(c)
    keyring, listing = c.root / 'keyring.gpg', c.root / 'caddy.list'
    keyring.write_text('OLD KEY')
    listing.write_text('OLD LIST')
    for _ in range(2):
        (c.root / 'bin/caddy').unlink()
        p = c.call('install_caddy')
        check(p.returncode == 0 and 'Caddy 安装成功' in p.stdout, p)
        check(any(x.startswith('apt-get install') and ' gnupg ' in x + ' ' for x in order(c)), 'gpg dependency', order(c))
        check(keyring.read_text() == 'NEW KEY' and listing.read_text() == 'deb NEW LIST', 'installed files')
        check(keyring.stat().st_mode & 0o777 == 0o644 and listing.stat().st_mode & 0o777 == 0o644, 'readable by apt')
    check(not (c.root / 'asked.trace').exists(), 'gpg must never ask')


def without_caddy(c):
    """Caddy may really be installed on the test host, so removing the fixture's copy is not enough."""
    (c.root / 'bin/caddy').unlink(missing_ok=True)
    tools = c.root / 'tools'
    tools.mkdir()
    for directory in ['/usr/bin', '/bin']:
        for tool in Path(directory).iterdir():
            if tool.name != 'caddy' and not (tools / tool.name).is_symlink():
                (tools / tool.name).symlink_to(tool)
    c.env['PATH'] = f'{c.root / "bin"}:{tools}'


def only_fixture_caddy(c):
    without_caddy(c)
    (c.root / 'bin/caddy').symlink_to(c.suite.caddy)


def install_failures(c):
    package_tools(c)
    without_caddy(c)
    keyring, listing = c.root / 'keyring.gpg', c.root / 'caddy.list'
    for fault in ['update1', 'tools', 'key-download', 'key-empty', 'gpg', 'list-download', 'list-empty', 'update2', 'caddy', 'missing']:
        keyring.write_text('OLD KEY')
        listing.write_text('OLD LIST')
        (c.root / 'order.trace').unlink(missing_ok=True)
        (c.root / 'bin/caddy').unlink(missing_ok=True)
        c.env['FAULT'] = fault
        # Main menu 10, then 0: the menu must survive the failure.
        p = c.execute(['/bin/bash', c.suite.script], '10\n0\n')
        check('，站点配置未改。\n' in p.stdout and '  请先看上面的报错。如果是网络问题，\n  等这台服务器能正常上网后再安装。\n' in p.stdout, fault, p)
        check(p.returncode == 0 and '退出脚本。' in p.stdout and 'Caddy 安装成功' not in p.stdout, fault, p)
        if fault not in ['update2', 'caddy', 'missing']:
            check(keyring.read_text() == 'OLD KEY' and listing.read_text() == 'OLD LIST', fault, 'partial files installed')
            check(not any(x.startswith('apt-get') and x.endswith(' caddy') for x in order(c)), fault, 'continued after failure')
        (c.root / 'order.trace').unlink()
        check(c.cli('install').returncode == 1, fault, 'exit status')


def install_missing_packages(c):
    """Retrying cannot help when the package source itself no longer has the files."""
    package_tools(c)
    without_caddy(c)
    retry = '  请先看上面的报错。如果是网络问题，\n  等这台服务器能正常上网后再安装。\n'
    advice = ('  软件源 {} 找不到所需文件。\n  系统可能已停止维护，或软件源换了地址。\n'
              '  反复重试未必有用，可换软件源或升级系统。\n')
    clock = ('  软件源的文件还没到生效时间。\n  这台服务器的时间很可能慢了。\n'
             '  请用 date 核对时间，校准后再安装。\n')
    # apt says the same thing for an abandoned source and for a clock that runs fast, so name both.
    expired = ('  软件源 {} 的文件已过期。\n  请用 date 核对时间。快了就校准后再试。\n'
               '  如果时间没错，可能是系统版本停止维护，\n  或软件源换了地址。\n')
    for error, host in [
            ('E: Failed to fetch http://deb.debian.org/debian-security/pool/updates/main/j/jq/jq_1.6_amd64.deb  404  Not Found [IP: 192.0.2.1 80]', 'deb.debian.org'),
            ('E: Failed to fetch https://user:secret@mirror.example.com:8443/debian/pool/x.deb  404  Not Found', 'mirror.example.com:8443'),
            ("E: The repository 'http://old.example.com/ubuntu focal Release' does not have a Release file.", 'old.example.com'),
            ("E: The repository 'http://old.example.com/ubuntu focal Release' no longer has a Release file.", 'old.example.com'),
            ('E: 仓库 “http://old.example.com/ubuntu focal Release” 没有 Release 文件。', 'old.example.com'),
            ('E: Release file for http://old.example.com/debian/dists/buster/InRelease is expired (invalid since 9d).', expired),
            ('W: Failed to fetch http://first.example.com/InRelease  Temporary failure resolving\nE: Failed to fetch http://second.example.com/x.deb  404  Not Found', 'second.example.com'),
            ('E: Failed to fetch http://deb.debian.org/debian/dists/bullseye/InRelease  Temporary failure resolving', ''),
            ('E: Failed to fetch http://deb.debian.org/debian/pool/x_404.deb  Could not connect', ''),
            # A wrong clock has its own advice; a warning about some other source is not the reason.
            ('E: Release file for http://deb.debian.org/debian/dists/trixie/InRelease is not valid yet (invalid for another 3h).', clock),
            ('\x1b[1;31mE: \x1b[0mRelease file for http://deb.debian.org/debian/dists/trixie/InRelease is not valid yet (invalid for another 3h).\x1b[0m', clock),
            # Correcting the clock does not bring back missing files, so the dead source is named first.
            ('E: Release file for http://deb.debian.org/debian/dists/trixie/InRelease is not valid yet (invalid for another 3h).\n'
             "E: The repository 'http://old.example.com/ubuntu focal Release' does not have a Release file.", 'old.example.com'),
            ('W: Release file for http://other.example.com/InRelease is not valid yet (invalid for another 3h).\nE: Unable to correct problems, you have held broken packages.', ''),
            # apt's own Chinese wording: "not valid yet" also says expired, only the part in brackets differs.
            ('E: http://deb.debian.org/debian/dists/trixie/InRelease 的 Release 文件已经过期(已经过期了 2小时 59分 50秒)。该仓库的更新将不会应用。', clock),
            ('E: http://old.example.com/debian/dists/buster/InRelease 的 Release 文件已经过期(自 9天 0小时 0分 0秒 起处于无效状态)。该仓库的更新将不会应用。', expired),
            # APT::Color puts escape codes before and after "E: ".
            ("\x1b[1;31mE: \x1b[0mThe repository 'http://old.example.com/ubuntu focal Release' does not have a Release file.\x1b[0m", 'old.example.com'),
            ('\x1b[1;31mE: \x1b[0mFailed to fetch http://old.example.com/x.deb  404  Not Found\x1b[0m', 'old.example.com'),
            ('\x1b[1;33mW: \x1b[0mFailed to fetch http://other.example.com/InRelease  404  Not Found\x1b[0m\n'
             '\x1b[1;31mE: \x1b[0mFailed to fetch http://deb.debian.org/x.deb  Temporary failure resolving\x1b[0m', ''),
            ('W: Failed to fetch http://other.example.com/InRelease  404  Not Found\nE: Failed to fetch http://deb.debian.org/x.deb  Temporary failure resolving', ''),
            ('E: Unable to correct problems, you have held broken packages.', '')]:
        (c.root / 'apt.err').write_text(error + '\n')
        for step in ['update', 'install -y debian-keyring']:
            c.tool('apt-get', 'echo "normal output"\ncase "$*" in "' + step + '"*) cat -- "$UX_ROOT/apt.err" >&2; exit 100;; esac')
            p = c.cli('install')
            check(p.returncode == 1 and '失败，站点配置未改。\n' in p.stdout and 'normal output' in p.stdout, step, p)
            check(error in p.stderr and 'secret' not in p.stdout, 'the original error stays visible', p)
            expected = host.format('old.example.com') if host in (clock, expired) else advice.format(host) if host else retry
            shown = [x for x in [retry, clock, '的文件已过期。', '找不到所需文件。'] if x in p.stdout]
            check(expected in p.stdout and len(shown) == 1, step, error, p)
    # Only Chinese and English wording is known, so apt is asked for English in any other language.
    c.tool('apt-get', 'printf "%s|%s\\n" "${LC_ALL-}" "${LANGUAGE-}" >> "$UX_ROOT/lang.trace"; exit 100')
    before = {x: c.env.pop(x, None) for x in ['LC_ALL', 'LC_MESSAGES', 'LANG', 'LANGUAGE']}
    for env, seen in [({'LANG': 'de_DE.UTF-8'}, 'C|'), ({'LANG': 'en_US.UTF-8', 'LANGUAGE': 'en_US:de'}, 'C|en_US:de'), ({'LC_ALL': 'ja_JP.UTF-8', 'LANG': 'zh_CN.UTF-8'}, 'C|'),
                      ({'LANG': 'zh_CN.UTF-8'}, '|'), ({'LANG': 'en_US.UTF-8', 'LANGUAGE': 'zh_CN:zh'}, '|zh_CN:zh'), ({'LC_ALL': 'zh_CN.UTF-8', 'LANG': 'de_DE.UTF-8'}, 'zh_CN.UTF-8|')]:
        (c.root / 'lang.trace').unlink(missing_ok=True)
        c.env.update(env)
        c.cli('install')
        for x in env:
            del c.env[x]
        check((c.root / 'lang.trace').read_text() == seen + '\n', env, (c.root / 'lang.trace').read_text())
    c.env.update({x: y for x, y in before.items() if y is not None})
    # An earlier warning must not explain a later, unrelated failure.
    c.tool('apt-get', 'echo "W: http://old.example.com/x  404  Not Found" >&2')
    c.env['FAULT'] = 'key-download'
    p = c.cli('install')
    check(p.returncode == 1 and '! Caddy 软件源密钥下载失败，站点配置未改。\n' in p.stdout and retry in p.stdout, p)


CONFIRM = ['! 卸载 Caddy 后，所有站点会立即停用。', '以下内容会被删除：', '· Caddy 申请的全部证书。重装后，\n    要重新添加站点才会再次申请证书。',
           '· 反代登记、续签和复制设置，\n    以及脚本的两个后台任务', '保留：ecaddy 命令、已经复制出去的证书']


def installed_state(c):
    package_tools(c)
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    config = c.root / 'config'
    (config / 'Caddyfile.manual-backup.1').write_text('history')
    (config / 'Caddyfile.easy-caddy.lock').write_text('')
    (config / 'sites with space').mkdir()
    (config / 'sites with space/hand.caddy').write_text('hand written')
    pair = config / 'easy-caddy-fixed/alpha.test/.pair.abc123'
    pair.mkdir(parents=True)
    (pair / 'alpha.test.key').write_text('fixed key')
    for name in ['.easy-caddy-validate.x', 'Caddyfile.candidate.x']:
        (config / name).write_text('temporary')
    (config / '.easy-caddy-edit.x').mkdir()
    (config / '.easy-caddy-edit.x/candidate.caddy').write_text('temporary')
    (c.state / 'automation').mkdir()
    for name, text in {'export-directory': str(c.root / 'export') + '\n', 'export-domains': 'alpha.test\n', 'sync.log': 'log\n',
                       'sync.lock': '', 'automation.lock': '', '.domains.x': 'temporary', 'automation/alpha.test': 'off 0 fixed\n',
                       'automation/.rule.x': 'temporary'}.items():
        (c.state / name).write_text(text)
    for unit in ['cert-sync', 'logrotate']:
        for kind in ['timer', 'service']:
            (c.root / 'units' / f'easy-caddy-{unit}.{kind}').write_text('unit')
    (c.root / 'logs').mkdir()
    (c.root / 'logs/logrotate.conf').write_text('conf')
    (c.root / 'dependencies').mkdir()
    (c.root / 'dependencies/installed-packages').write_text('jq\n')
    install_worker(c, c.suite.script.read_bytes())
    (c.root / 'worker/backups').mkdir()
    (c.root / 'worker/backups/ecaddy.backup').write_text('old script')
    (c.root / 'export/alpha.test').mkdir(parents=True)
    (c.root / 'export/alpha.test/fullchain.pem').write_text('exported')
    (c.root / 'keyring.gpg').write_text('key')
    (c.root / 'caddy.list').write_text('list')
    for unit in ['caddy', 'easy-caddy-cert-sync.timer', 'easy-caddy-logrotate.timer']:
        (c.root / ('active-' + unit)).write_text('')


def tree(c):
    skip = ('bin', 'step-', 'order.trace', 'home')
    return {str(x.relative_to(c.root)): x.read_bytes() if x.is_file() else None for x in sorted(c.root.rglob('*'))
            if not str(x.relative_to(c.root)).startswith(skip)}


def backups(c):
    return sorted((c.root / 'home').iterdir())


def uninstall_complete(c):
    installed_state(c)
    only_fixture_caddy(c)
    p = c.call('remove_caddy', 'yes\n')
    check(p.returncode == 0, p)
    for line in CONFIRM + ['· ' + str(c.root / 'config') + '（含手写配置和历史备份）']:
        check('  ' + line + '\n' in p.stdout, line, p.stdout)
    check(len(backups(c)) == 1, backups(c))
    backup = backups(c)[0]
    check('  卸载前会备份配置，不含 Caddy 证书库。\n  备份可能含密码或私钥，请勿外传。\n  备份文件：\n  ' + str(backup) + '\n' in p.stdout, p.stdout)
    check('  ✓ Caddy 已卸载。配置备份：' + str(backup) + '\n  备份里可能有密码或私钥，不要发给别人。' in p.stdout, p.stdout)
    check(backup.name.startswith('easy-caddy-backup-') and backup.stat().st_mode & 0o777 == 0o600 and backup.stat().st_uid == 0, 'mode')
    trace = order(c)
    purge = next(i for i, x in enumerate(trace) if 'remove --purge' in x)
    stops = [i for i, x in enumerate(trace) if x.startswith('systemctl stop')]
    check(stops and max(stops) < purge, trace)
    check(not any(x.startswith('systemctl stop') and x.split()[-1] == 'caddy' for x in trace), 'caddy stopped before apt')
    for gone in ['registry', 'config', 'state', 'logs', 'worker/easyCaddy.sh', 'keyring.gpg', 'caddy.list']:
        check(not (c.root / gone).exists(), gone)
    check(not list((c.root / 'units').iterdir()), 'units left')
    for kept in ['dependencies/installed-packages', 'worker/backups/ecaddy.backup', 'export/alpha.test/fullchain.pem']:
        check((c.root / kept).exists(), kept)


def backup_contents(c):
    installed_state(c)
    c.certificate('alpha.test')
    before = tree(c)
    output = c.root / 'home/one.tar.gz'
    p = c.call('backup_create ' + shlex.quote(str(output)))
    check(p.returncode == 0 and tree(c) == before, p)
    base = str(c.root).lstrip('/')
    with tarfile.open(output) as archive:
        members = {x.name: x for x in archive.getmembers()}
        files = {n: archive.extractfile(x).read() for n, x in members.items() if x.isfile()}
    expected = {base + '/' + x for x in ['registry', 'config/Caddyfile', 'config/Caddyfile.manual-backup.1',
                'config/sites with space/hand.caddy', 'config/easy-caddy-fixed/alpha.test/.pair.abc123/alpha.test.key',
                'state/export-directory', 'state/export-domains', 'state/sync.log', 'state/automation/alpha.test']}
    check(set(files) == expected | {'MANIFEST'}, sorted(set(files) ^ (expected | {'MANIFEST'})))
    for name in expected:
        check(files[name] == (Path('/') / name).read_bytes(), 'backup differs from the original', name)
    # Extracting must not touch the mode of shared parents such as /etc.
    check(base not in members and base + '/config' in members, 'parent directories')
    lines = files['MANIFEST'].decode().splitlines()
    check(lines[0] == 'format=1' and lines[1].startswith('script_version=') and lines[2].startswith('created_utc=') and lines[2].endswith('Z'), lines)
    check({x[66:]: x[:64] for x in lines[3:]} == {n: hashlib.sha256(files[n]).hexdigest() for n in expected}, lines)
    check(output.stat().st_mode & 0o777 == 0o600 and [x.name for x in backups(c)] == ['one.tar.gz'], backups(c))
    data = output.read_bytes()
    check(c.call('backup_create ' + shlex.quote(str(output))).returncode != 0 and output.read_bytes() == data, 'must not overwrite')


def uninstall_backup_failure(c):
    installed_state(c)
    before = tree(c)
    for body in ['exit 1', 'case "$*" in *-t*z*f*|*-tz*) exit 1;; esac\nexec /usr/bin/tar "$@"']:
        c.tool('tar', body)
        p = c.call('remove_caddy', 'yes\n')
        check(p.returncode == 1 and '! 备份没有成功，已停止卸载，什么都没有删除。' in p.stdout, p)
        check(tree(c) == before and not backups(c), 'state changed')
        check(not any(x.startswith('apt-get') or ' stop ' in x for x in order(c)), order(c))


def uninstall_apt_failure(c):
    installed_state(c)
    before = tree(c)
    c.env['FAULT'] = 'purge'
    p = c.call('remove_caddy', 'yes\n')
    check(p.returncode == 1 and len(backups(c)) == 1, p)
    check('! 卸载没有完成，配置和登记都还在。备份：' + str(backups(c)[0]) in p.stdout, p.stdout)
    # Includes the active-* markers: running units are running again, stopped ones stay stopped.
    check(tree(c) == before, set(tree(c)) ^ set(before))


def uninstall_cancelled(c):
    installed_state(c)
    before = tree(c)
    for answer, code in [('y\n', 0), ('\n', 0), ('', 1)]:
        p = c.call('remove_caddy', answer)
        check(p.returncode == code and tree(c) == before and not backups(c) and not order(c), answer, p)


# A3/B3: copying is only ever cancelled explicitly; adding a proxy confirms the plan instead.
def domains(c):
    path = c.state / 'export-domains'
    return path.read_text().split() if path.exists() else []


def copying(c, *names):
    (c.state / 'export-directory').write_text(str(c.root / 'export') + '\n')
    (c.state / 'export-domains').write_text(''.join(x + '\n' for x in names))


def menu(c, text):
    return c.execute(['/bin/bash', c.suite.script], text)


def copy_menu(c):
    cert = c.certificate('alpha.test')
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    # Domain, then only the directory: no y/N question in between.
    p = menu(c, '5\n7\nalpha.test\n' + str(c.root / 'export') + '\n0\n0\n')
    check(p.returncode == 0 and '要复制证书和私钥给其他程序吗' not in p.stdout, p)
    check(domains(c) == ['alpha.test'] and (c.root / 'export/alpha.test/fullchain.pem').read_bytes() == cert.read_bytes(), p)
    check((c.root / 'units/easy-caddy-cert-sync.timer').exists(), 'timer')
    # Already enabled: one more sync, target shown, never cancelled whatever follows.
    renewed = c.certificate('alpha.test', 80).read_bytes()
    p = menu(c, '5\n7\nalpha.test\n\n\n0\n0\n')
    check('alpha.test 已经开启自动复制，不用重复设置。' in p.stdout and str(c.root / 'export/alpha.test') in p.stdout, p)
    check(domains(c) == ['alpha.test'] and (c.root / 'export/alpha.test/fullchain.pem').read_bytes() == renewed, p)
    p = menu(c, '5\n8\nalpha.test\n0\n0\n')
    check(domains(c) == [] and '已停止为 alpha.test 自动复制证书。已复制的文件会保留。' in p.stdout, p)


def copy_command(c):
    c.certificate('alpha.test')
    p = c.cli('cert', 'copy', 'alpha.test')
    check(p.returncode == 1 and p.stderr == '错误：还没有设置复制目录，请先运行：ecaddy cert dir <父目录>\n' and p.stdout == '', p)
    check(not domains(c), 'registered without directory')
    copying(c)
    p = c.cli('cert', 'copy', 'alpha.test')
    check(p.returncode == 0 and p.stdout.endswith('已开启 alpha.test 的自动复制，签发或续签后会更新证书和私钥副本。\n'), p)
    p = c.cli('cert', 'copy', 'alpha.test')
    check(p.returncode == 0 and 'alpha.test 已经开启自动复制，不用重复设置。' in p.stdout and domains(c) == ['alpha.test'], p)
    check(c.cli('cert', 'uncopy', 'alpha.test').returncode == 0 and domains(c) == [], 'uncopy')


def request_keeps_copy(c):
    copying(c, 'alpha.test')
    p = menu(c, '5\n3\nalpha.test\n\n\n0\n0\n')
    check('要复制证书和私钥给其他程序吗' not in p.stdout and 'alpha.test {' in c.config.read_text(), p)
    check(domains(c) == ['alpha.test'], domains(c))
    # A domain that is not registered is still asked, and Enter means no.
    p = menu(c, '5\n3\nbeta.test\n\n\n\n0\n0\n')
    check('要复制证书和私钥给其他程序吗' in p.stdout and domains(c) == ['alpha.test'], p)


CONFIRM_ADD, CONFIRM_EDIT = '回车添加，输入 n 取消：', '回车修改，输入 n 取消：'


def add_flow(c):
    before = c.config.read_bytes()
    for answer, text in [('n\n', '已取消，没有改动。'), ('NO\n', '已取消，没有改动。'), ('', '已取消')]:
        p = c.call('proxy_wizard any', 'alpha.test\n18080\n' + answer)
        check(p.returncode == 1 and CONFIRM_ADD in p.stdout and text in p.stdout, p)
        check(c.config.read_bytes() == before and c.registry.read_text() == '', 'changed after cancelling')
    p = c.call('proxy_wizard any', 'alpha.test\n18080\n\n')
    check(p.returncode == 0 and '要复制证书和私钥给其他程序吗' not in p.stdout, p)
    check(p.stdout.index('请核对以下地址') < p.stdout.index(CONFIRM_ADD) < p.stdout.index('配置成功'), p.stdout)
    check('  要把证书给其他程序用：证书管理 → 7。\n' in p.stdout, p.stdout)
    check(c.registry.read_text() == 'alpha.test -> http://127.0.0.1:18080\n' and not domains(c), 'registry')


def edit_flow(c):
    check(c.call('apply_reverse_proxy alpha.test http://127.0.0.1:18080').returncode == 0, 'fixture')
    before = (c.config.read_bytes(), c.registry.read_bytes())
    for function, head in [('proxy_wizard any', 'alpha.test\ny\n18081\n'), ('proxy_edit_wizard', '1\n18081\n')]:
        for answer in ['n\n', '']:
            p = c.call(function, head + answer)
            check(p.returncode == 1 and CONFIRM_EDIT in p.stdout and '已取消' in p.stdout, p)
            check((c.config.read_bytes(), c.registry.read_bytes()) == before, 'changed after cancelling')
        p = c.call(function, head + '\n')
        check(p.returncode == 0 and c.registry.read_text() == 'alpha.test -> http://127.0.0.1:18081\n', p)
        check(c.call('apply_reverse_proxy alpha.test http://127.0.0.1:18080 replace').returncode == 0, 'reset')


def same_session(c):
    """Answers given earlier in one menu session must not decide what a later action does."""
    copying(c, 'copied.test')
    c.certificate('copied.test')
    p = menu(c, '5\n3\nonly.test\n\n\n\n0\n'            # request a certificate, no copy
             '1\ncopied.test\n18080\n\n1\nplain.test\n18081\n\n0\n')
    check(p.returncode == 0 and p.stdout.count('反向代理配置成功') == 2, p)
    check(domains(c) == ['copied.test'] and (c.root / 'export/copied.test/fullchain.pem').exists(), domains(c))
    # Same with "copy" answered first: the next plain proxy must not be registered.
    p = menu(c, '5\n3\nwanted.test\n\n\ny\n0\n1\nother.test\n18082\n\n0\n')
    check('反向代理配置成功' in p.stdout and domains(c) == ['copied.test', 'wanted.test'], p, domains(c))


# A6: real terminal width, wrapping by display width.
def columns(text):
    return sum(2 if unicodedata.east_asian_width(x) in 'WF' else 1 for x in text)


LONG_TEXT = ('证书通常在几十秒内签发；运行 ecaddy cert wait app.example.com 查看，'
             '文件在 /root/cert/app.example.com/fullchain.pem，“仅 DNS”→ 再等一会儿。')


def wrap_text(c):
    tokens = re.findall(r'[!-~]+', LONG_TEXT)
    for locale in ['C.UTF-8', 'C']:
        c.env['LC_ALL'] = locale
        for width in [1, 2, 3, 5, 10, 20, 44, 60, 80, 200]:
            for function, first, rest in [('ui_sub', '  ', '  '), ('ui_warn', '  ! ', '    '), ('ui_ok', '  ✓ ', '    '),
                                          ('ui_sub "· "', '  · ', '    ')]:
                command = 'ui_measure; ' + (function + shlex.quote(LONG_TEXT) if '"' in function else function + ' ' + shlex.quote(LONG_TEXT))
                code, text = c.terminal_call(command, size=(24, width), timeout=10)
                lines = text.rstrip('\n').split('\n')
                room = max(width - len(first), 2)
                check(code == 0 and lines[0].startswith(first) and all(x.startswith(rest) for x in lines[1:]), locale, width, lines)
                bodies = [x[len(first):] for x in lines]
                check(all(columns(x) <= room for x in bodies), locale, width, lines)
                check(''.join(bodies).replace(' ', '') == LONG_TEXT.replace(' ', ''), 'text lost', locale, width, lines)
                for token in tokens:
                    if len(token) <= room:
                        check(any(token in x for x in bodies), 'token split', token, width, lines)
        p = c.call('ui_sub ' + shlex.quote(LONG_TEXT))
        check(p.stdout == '  ' + LONG_TEXT + '\n', 'piped output must stay on one line', p)


def width_sources(c):
    show = 'ui_measure; _ui_cols; echo; ui_rule 90 -'
    code, text = c.terminal_call(show, size=(24, 44))
    check(text.split('\n')[0] == '44' and columns(text.split('\n')[1]) == 44, text)
    code, text = c.terminal_call(show, size=(24, 44), stdin='')
    check(text.split('\n')[0] == '44', 'stdin is a pipe', text)
    for size, rule in [(10, 20), (20, 20), (64, 64), (150, 64)]:
        code, text = c.terminal_call(show, size=(24, size))
        check(text.split('\n')[0] == str(size) and columns(text.split('\n')[1]) == rule, size, text)
    check(c.call(show).stdout.split('\n')[0] == '80', 'not a terminal')
    for value, expected in [('50', '50'), ('0', '44'), ('abc', '44'), ('', '44')]:
        c.env['COLUMNS'] = value
        code, text = c.terminal_call(show, size=(24, 44))
        check(text.split('\n')[0] == expected, value, text)


def width_table(c):
    p = c.call('for x in "─" "│" "┌" "·" "→" "●" "○" "◆" "✓" "›" "…" "“" "”" "a"; do _ui_width "$x"; done; echo; for x in 中 ， 。 （; do _ui_width "$x"; done')
    check(p.stdout == '1' * 14 + '\n' + '2' * 4, p.stdout)


def narrow_menu(c):
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    copying(c, 'alpha.test')
    c.tool('stty', 'echo x >> "$UX_ROOT/stty.trace"; exec /usr/bin/stty "$@"')
    ask = '请选择：'
    code, text = c.terminal(['/bin/bash', c.suite.script], [(ask, '6\n'), ('按回车返回', '\n', (40, 100)), (ask, '0\n')], size=(40, 42))
    first, second = text.split('Caddy 服务状态')[0], text.split('按回车返回')[1]
    lines = first.split('\n')
    check(code == 0 and all(columns(x) <= 42 for x in lines), [x for x in lines if columns(x) > 42])
    status = next(i for i, x in enumerate(lines) if '反代 1' in x)
    check('脚本版本' not in lines[status] and lines[status + 1].startswith('  脚本版本：'), lines[status:status + 2])
    check(any('反代 1   脚本版本：' in x for x in second.split('\n')) and '─' * 62 in second, 'resized page', second)
    check(len((c.root / 'stty.trace').read_text().split()) <= 3, 'width read more than once per page')


# A7: choosing an entry never probes; viewing probes concurrently and keeps the order.
def slow_backends(c, count):
    c.registry.write_text(''.join(f'site{i}.test -> http://192.0.2.{i}:8080\n' for i in range(1, count + 1)))
    # Later entries answer first, so ordering must come from the registry.
    c.tool('curl', 'url="${@: -1}"; n=${url#http://192.0.2.}; n=${n%%:*}\necho "$n" >> "$UX_ROOT/probe.trace"\n'
           'case "$n" in 1) sleep 1.5;; *) sleep 0.5;; esac\n[ $((n % 2)) = 1 ]')


def no_probe_when_choosing(c):
    slow_backends(c, 3)
    for function in ['proxy_edit_wizard', 'delete_reverse_proxy']:
        p = c.call(function, '0\n')
        check('site3.test' in p.stdout and '可达' not in p.stdout and not (c.root / 'probe.trace').exists(), function, p)


def concurrent_probe(c):
    slow_backends(c, 40)
    for run in [lambda: c.cli('ls'), lambda: menu(c, '2\n0\n')]:
        (c.root / 'probe.trace').unlink(missing_ok=True)
        began = time.monotonic()
        p = run()
        elapsed = time.monotonic() - began
        rows = re.findall(r'https://site(\d+)\.test\n +→ http://192\.0\.2\.(\d+):8080 .*(●|○) (可达|不可达)\n', p.stdout)
        check([int(x[0]) for x in rows] == list(range(1, 41)), p.stdout)
        check(all(x[0] == x[1] and x[3] == ('可达' if int(x[0]) % 2 else '不可达') for x in rows), rows)
        check(elapsed < 6 and len((c.root / 'probe.trace').read_text().split()) == 40, elapsed)


# A8
def domain_logs(c):
    c.registry.write_text('example.com -> http://127.0.0.1:18080\n')
    keep = ['{"identifier":"example.com"}', 'obtain EXAMPLE.COM: failed', 'app.example.com then example.com', 'example.com']
    drop = ['app.example.com only', 'example.com.evil.test', 'my-example.com', 'example.community', 'xexample.com', 'example.com-old', 'exampleXcom']
    (c.root / 'journal').write_text('\n'.join(keep + drop) + '\n')
    (c.state / 'sync.log').write_text('T1 [example.com] synced mine\nT2 [app.example.com] synced other\nT3 [app.example.com] error see [example.com]\n')
    p = c.cli('cert', 'log', 'example.com')
    check(p.returncode == 0 and p.stdout.splitlines()[1:] == ['T1 [example.com] synced mine'] + keep, p.stdout)


def domain_selection(c):
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    (c.root / 'journal').write_text('alpha.test entry\n')
    for text in ['8\n4\n  alpha.test \n0\n0\n', '5\n10\n 1 \n0\n0\n']:
        p = menu(c, text)
        check('alpha.test entry' in p.stdout and '  › 请选择域名编号或输入域名（0 取消）：' in p.stdout, p.stdout)
        page = p.stdout[p.stdout.index('按域名查看日志\n' if text[0] == '8' else '查看域名日志\n  -'):p.stdout.index('域名日志：')]
        check(page.count('alpha.test') == 1, 'listed twice', page)


def backend_hint(c):
    p = c.call('proxy_show_plan alpha.test http://127.0.0.1:1')
    check('  ! 没检测到有程序在用本机端口 1。\n    可以先保存，稍后再启动后端。\n' in p.stdout, p.stdout)


HELP = {'status': '用法：ecaddy status\n查看 Caddy 是否在运行，以及最近几行日志。\n',
        'restart': '用法：ecaddy restart\n重启 Caddy，所有站点会中断 1-2 秒。只是改了配置时用 ecaddy reload，不会中断。\n',
        'reload': '用法：ecaddy reload\n重新加载 Caddyfile，站点不中断。配置有错时继续使用旧配置。\n',
        'check': '用法：ecaddy check\n检查 Caddyfile 有没有写错，不会生效，也不会改动文件。\n',
        'caddyfile': '用法：ecaddy caddyfile\n用编辑器修改 Caddyfile。保存后先检查，通过才生效；没通过时原配置不变。\n'
                     '默认用 nano，没有则用 vi；想换编辑器：EDITOR=vim ecaddy caddyfile\n',
        'install': '用法：ecaddy install\n从 Caddy 官方软件源安装 Caddy。已经安装时只显示版本。\n',
        'update': '用法：ecaddy update [--check]\n更新这个脚本，不影响反代、证书和 Caddy 本身。更新前会备份旧脚本。\n'
                  '  --check   只检查有没有新版本\n',
        'info': '用法：ecaddy info <你的域名>\n查看一个站点的后端（或目录、网址）、密码、证书和复制状态。\n',
        'version': '用法：ecaddy version\n显示脚本版本。\n'}


def command_help(c):
    for command, text in HELP.items():
        for args in [(command, '-h'), (command, '--help'), ('help', command)]:
            p = c.cli(*args)
            check(p.returncode == 0 and p.stdout == text and p.stderr == '', args, p)
    check(not (c.root / 'service.trace').exists(), 'help must not act')


# B6
def suggestions(c):
    for args, wanted in [(['ad'], 'add'), (['lst'], 'ls'), (['statsu'], 'status'), (['relaod'], 'reload'), (['udpate'], 'update'),
                         (['cert', 'renwe'], 'cert renew'), (['cert', 'cpoy'], 'cert copy'), (['cert', 'unknown'], None),
                         (['l'], None), (['zz'], None), (['something'], None), (['a' * 5000], None)]:
        p = c.cli(*args)
        found = re.findall('^你是不是想用：ecaddy (.*)$', p.stdout + p.stderr, re.M)
        check(p.returncode == 2 and found == ([wanted] if wanted else []), args, p)
    check(not (c.root / 'service.trace').exists(), 'suggestion must not run anything')


# B1: records as Caddy 2.11 writes them to the journal.
ACME = 'urn:ietf:params:acme:error:'


def challenge(kind, detail, domain='alpha.test', ago=180, via='http-01'):
    return json.dumps({'level': 'error', 'ts': time.time() - ago, 'logger': 'http.acme_client', 'msg': 'challenge failed',
                       'identifier': domain, 'challenge_type': via,
                       'problem': {'type': ACME + kind, 'title': '', 'detail': detail, 'instance': '', 'subproblems': None}})


def summary(error, domain='alpha.test', ago=170):
    return json.dumps({'level': 'error', 'ts': time.time() - ago, 'logger': 'tls.obtain', 'msg': 'could not get certificate from issuer',
                       'identifier': domain, 'issuer': 'acme-v02.api.letsencrypt.org-directory', 'error': error})


def obtained(domain='alpha.test', ago=60):
    return json.dumps({'level': 'info', 'ts': time.time() - ago, 'logger': 'tls.obtain', 'msg': 'certificate obtained successfully',
                       'identifier': domain, 'issuer': 'acme-v02.api.letsencrypt.org-directory'})


def noise(domain='alpha.test'):
    return [json.dumps({'level': 'error', 'ts': time.time(), 'logger': 'tls.obtain', 'msg': 'will retry', 'error': '[' + domain + '] Obtain: x', 'attempt': 1}),
            json.dumps({'level': 'error', 'ts': time.time(), 'logger': 'tls', 'msg': 'job failed', 'identifier': domain,
                        'error': domain + ': obtaining certificate: unable to acquire lock: open x.lock: no such file or directory'})]


REASONS = {
    'dns': ('域名还没有解析', '到域名商添加 A 记录，指向这台服务器的公网 IP。'),
    'connection': ('外面连不上这台服务器的 80 或 443 端口', '请检查云服务商的安全组和这台服务器的防火墙，放行 TCP 80 和 443。'),
    'unauthorized': ('验证请求可能到了其他服务器或代理', '确认域名指向这台服务器；有 AAAA 记录也要一起核对。用了 Cloudflare 小黄云的，先改成“仅 DNS”再等签发。'),
    'rate': ('申请次数太多，CA 暂时不再受理', '不要反复删除重申。Caddy 稍后会自动再试。'),
    'rate-until': ('申请次数太多，CA 暂时不再受理', '不要反复删除重申。2026-12-30 08:15 UTC 之后会自动再试。'),
    'caa': ('域名的 CAA 记录不允许这个 CA 签发', '到域名商修改或删除 CAA 记录。'),
    'rejected': ('CA 不接受这个域名', '检查域名有没有写错；内网域名和示例域名申请不到公网证书。'),
    'ca': ('这台服务器连不上证书颁发机构', '检查服务器能否访问外网、DNS 是否正常。')}
LE = 'https://acme-v02.api.letsencrypt.org/acme/new-order'
SAMPLES = [
    ('dns', challenge('dns', 'DNS problem: NXDOMAIN looking up A for alpha.test - check that a DNS record exists for this domain')),
    ('dns', challenge('dns', 'no valid A records found for alpha.test; no valid AAAA records found for alpha.test')),
    ('dns', summary('[alpha.test] solving challenges: alpha.test: no solvers available (order=x): HTTP 400 ' + ACME + 'dns - DNS problem')),
    ('connection', challenge('connection', '192.0.2.10: Fetching http://alpha.test/.well-known/acme-challenge/x: Timeout during connect (likely firewall problem)')),
    ('connection', challenge('connection', '192.0.2.10: Fetching http://alpha.test/.well-known/acme-challenge/x: Connection refused')),
    ('connection', challenge('unauthorized', 'Failed to connect to alpha.test:443 for the tls-alpn-01 challenge', via='tls-alpn-01')),
    ('unauthorized', challenge('unauthorized', '192.0.2.10: Invalid response from http://alpha.test/.well-known/acme-challenge/x: 404')),
    ('unauthorized', challenge('unauthorized', 'Cannot negotiate ALPN protocol "acme-tls/1" for tls-alpn-01 challenge', via='tls-alpn-01')),
    ('rate', summary('[alpha.test] creating new order: attempt 1: ' + LE + ': HTTP 429 ' + ACME + 'rateLimited - too many failed authorizations (5) for "alpha.test" in the last 1h0m0s')),
    ('rate-until', summary('[alpha.test] creating new order: attempt 1: ' + LE + ': HTTP 429 ' + ACME + 'rateLimited - too many certificates (5) already issued '
                           'for this exact set of identifiers in the last 168h0m0s, retry after 2026-12-30 08:15:00 UTC: see https://letsencrypt.org/docs/rate-limits/')),
    ('caa', challenge('caa', 'CAA record for alpha.test prevents issuance')),
    ('rejected', summary('[alpha.test] creating new order: attempt 1: ' + LE + ': HTTP 400 ' + ACME + 'rejectedIdentifier - Cannot issue for "alpha.test": '
                         'Domain name does not end with a valid public suffix (TLD)')),
    ('ca', summary('[alpha.test] creating new order: provisioning client: performing request: Get "https://acme-v02.api.letsencrypt.org/directory": '
                   'dial tcp: lookup acme-v02.api.letsencrypt.org: i/o timeout'))]


def journal(c, *lines):
    (c.root / 'journal').write_text('\n'.join(lines) + '\n')


def reason(c, domain='alpha.test'):
    p = c.call('certificate_failure_reason ' + domain)
    lines = p.stdout.rstrip('\n').split('\n')
    return p.returncode, tuple(lines[1:])


def failure_classes(c):
    c.env['TZ'] = 'UTC'
    for kind, line in SAMPLES:
        journal(c, 'not json {', *noise(), line, *noise())
        check(reason(c) == (0, REASONS[kind]), kind, reason(c), line)
    long = 'agent said \x1b[31mred\x07\u202e ' + 'x' * 400
    journal(c, challenge('serverInternal', long))
    code, lines = reason(c)
    check(code == 0 and lines[0] == 'Caddy 报告了一个错误' and len(lines[1]) == 200, lines)
    check(lines[1].startswith('agent said [31mred ') and not re.search('[\x00-\x1f\x7f-\x9f\u202e]', lines[1]), repr(lines[1]))


def failure_rounds(c):
    dns = challenge('dns', 'DNS problem: NXDOMAIN looking up A for alpha.test')
    refused = challenge('connection', 'Connection refused', ago=100)
    alpn = challenge('unauthorized', 'Cannot negotiate ALPN protocol', via='tls-alpn-01')
    limited = summary('HTTP 429 ' + ACME + 'rateLimited - too many certificates')
    generic = summary('[alpha.test] Obtain: something else')
    none = (1, ())
    for name, lines, expected in [
            ('nothing', noise(), none),
            ('other domains', [challenge('dns', 'NXDOMAIN', domain=x) for x in ['app.alpha.test', 'alpha.test.example.com', 'xalpha.test', 'beta.test']], none),
            ('malformed', ['{"msg":"challenge failed","identifier":"alpha.test"', '[]', 'null', '"alpha.test challenge failed"',
                           '{"msg":"challenge failed","identifier":["alpha.test"]}'], none),
            ('succeeded later', [dns, generic, obtained()], none),
            ('another domain succeeded', [dns, generic, obtained('beta.test')], (0, REASONS['dns'])),
            ('failed after success', [obtained(), dns, generic], (0, REASONS['dns'])),
            ('challenge preferred over summary', [dns, generic], (0, REASONS['dns'])),
            ('http-01 preferred', [dns, alpn, generic], (0, REASONS['dns'])),
            ('latest summary without challenge', [dns, generic, limited], (0, REASONS['rate'])),
            ('earlier round ignored', [dns, generic, refused, generic], (0, REASONS['connection'])),
            ('newer challenge after summary', [dns, limited, refused], (0, REASONS['connection'])),
            ('uppercase identifier', [challenge('dns', 'NXDOMAIN', domain='ALPHA.test')], (0, REASONS['dns']))]:
        journal(c, *lines)
        check(reason(c) == expected, name, reason(c))


def failure_display(c):
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\nbeta.test -> http://127.0.0.1:18081\nokay.test -> http://127.0.0.1:18082\n')
    c.certificate('okay.test')
    c.tool('journalctl', 'printf "%s\\n" "$*" >> "$UX_ROOT/journal.trace"; [ ! -e "$UX_ROOT/journal-fails" ] || exit 1; cat -- "$UX_ROOT/journal"')
    journal(c, challenge('dns', 'NXDOMAIN'), challenge('dns', 'NXDOMAIN', domain='okay.test'))
    title = '  ! 证书没有签发：域名还没有解析（3 分钟前）\n'
    p = c.cli('cert', 'ls')
    check(p.returncode == 0 and p.stdout.count(title) == 1 and REASONS['dns'][1] not in p.stdout, p.stdout)
    check('正在等待签发' in p.stdout.split('beta.test')[1], 'unknown stays pending')
    check((c.root / 'journal.trace').read_text() == '-u caddy -o cat -n 3000\n', 'one read for the whole list')
    code, text = c.terminal(['/bin/bash', c.suite.script, 'cert', 'ls'], size=(40, 100))
    check(title + '  ' + REASONS['dns'][1] + '\n  改好后不用重新添加，Caddy 会自动重试。\n' in text, text)
    code, text = c.terminal(['/bin/bash', c.suite.script], [('请选择：', '5\n'), ('请选择：', '1\n'), ('请输入编号 (0 返回): ', '1\n'),
                            ('按回车返回', '\n'), ('请输入编号 (0 返回): ', '0\n'), ('请选择：', '0\n'), ('请选择：', '0\n')], size=(50, 100))
    check(title in text and REASONS['dns'][1] in text, 'details page', text)
    (c.root / 'journal-fails').write_text('')
    p = c.cli('cert', 'ls')
    check(p.returncode == 0 and p.stdout.count('  读不到 Caddy 日志，暂时查不到原因。\n') == 1 and '证书没有签发' not in p.stdout, p.stdout)


def failure_watch(c):
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    c.tool('journalctl', 'echo x >> "$UX_ROOT/journal.trace"; cat -- "$UX_ROOT/journal"')
    wait, hint = '还在等待可用证书', '可另开终端运行 ecaddy logs'
    # Each refresh advances the clock by 10 seconds, so 13 refreshes pass the two-minute mark.
    clock = 'unset SECONDS; SECONDS=0; ui_measure() { UI_COLS=100; SECONDS=$((SECONDS+10)); }; certificate_watch_domain alpha.test'
    steps = [('请选择：', '\n')] + [(wait, 'x\n')] * 11 + [('回车继续等待', '\n'), (wait, 'r\n')]
    journal(c, challenge('dns', 'NXDOMAIN'))
    code, text = c.terminal_call(clock, steps)
    check(code == 0 and text.count('证书没有签发：') == 1 and hint not in text, 'same reason repeated or hint shown', text)
    reads = len((c.root / 'journal.trace').read_text().split())
    check(3 <= reads <= 8, 'at most one read per 15 seconds', reads)
    # The reason changes while waiting.
    c.tool('journalctl', 'echo x >> "$UX_ROOT/journal.trace"; n=$(wc -l < "$UX_ROOT/journal.trace"); if [ "$n" -gt 3 ]; then cat -- "$UX_ROOT/second"; else cat -- "$UX_ROOT/journal"; fi')
    (c.root / 'second').write_text(challenge('connection', 'Connection refused') + '\n')
    (c.root / 'journal.trace').unlink()
    code, text = c.terminal_call(clock, steps)
    check(text.count('域名还没有解析') == 1 and text.count('证书没有签发：外面连不上') == 1, text)
    # Without a known reason the old hint stays.
    journal(c, *noise())
    (c.root / 'second').write_text('')
    code, text = c.terminal_call(clock, steps)
    check('证书没有签发' not in text and hint in text, text)


# B4
def rule(c, text, domain='alpha.test'):
    (c.state / 'automation').mkdir(mode=0o700, exist_ok=True)
    (c.state / 'automation' / domain).write_text(text + '\n')


def add_site(c, domain='alpha.test', port=18080):
    p = c.call(f'apply_reverse_proxy {domain} http://127.0.0.1:{port}')
    check(p.returncode == 0, p)


def delete_choices(c):
    for state, note in [(None, '证书文件留着，但不再续签'), ('on', '保留证书，继续自动续签'), ('off', '证书保留，自动续签仍是关闭的')]:
        for answer in ['1', ' 1 ', '2']:
            cert = c.certificate('alpha.test')
            add_site(c)
            if state:
                p = c.call('certificate_automation_set alpha.test ' + ('on 30' if state == 'on' else 'off 0'))
                check(p.returncode == 0, p)
            before = (c.config.read_bytes(), c.registry.read_bytes())
            for cancel in ['0\n', '\n', 'y\n', '3\n', '']:
                p = c.cli('rm', 'alpha.test', stdin=cancel)
                check(p.returncode == 1 and (c.config.read_bytes(), c.registry.read_bytes()) == before, cancel, p)
            p = c.cli('rm', 'alpha.test', stdin=answer + '\n')
            check(p.returncode == 0 and c.registry.read_text() == '', state, answer, p)
            check(re.search('^    1  只删反代 +' + note + '$', p.stdout, re.M) and
                  re.search('^    2  连证书一起删\n       无法撤销。会删除证书和续签设置。\n       自动复制会停止，已复制的文件会保留。$', p.stdout, re.M) and '  › 选 1 或 2 立即删除，回车取消：' in p.stdout, p.stdout)
            check('确定删除' not in p.stdout, 'asked twice')
            config = c.config.read_text()
            if answer == '2':
                check('alpha.test {' not in config and not cert.exists() and not (c.state / 'automation/alpha.test').exists(), config)
            else:
                check(cert.exists() and ('alpha.test {' in config) == bool(state) and 'reverse_proxy' not in config, state, config)
                check(c.cli('cert', 'rm', 'alpha.test', '-y').returncode == 0, 'cleanup')


def delete_options(c):
    for options, stdin, code in [(['-y'], '', 0), (['--keep-cert'], 'y\n', 0), (['--keep-cert'], '1\n', 1), (['--delete-cert'], 'n\n', 1), (['--delete-cert', '-y'], '', 0)]:
        c.registry.write_text('')
        c.config.write_text(c.config.read_text().split('alpha.test {')[0])
        cert = c.certificate('alpha.test')
        add_site(c)
        p = c.cli('rm', 'alpha.test', *options, stdin=stdin)
        check(p.returncode == code and '只删反代' not in p.stdout and ('确定删除？[y/N]：' in p.stdout) == ('-y' not in options), options, p)
        check(cert.exists() == ('--delete-cert' not in options or code == 1), options)


# B2
def site_info(c):
    add_site(c, port=1)
    p = c.cli('info', 'alpha.test')
    check(p.returncode == 0 and p.stdout == '  后端  http://127.0.0.1:1  ○ 未运行\n  证书  正在等待签发\n  证书复制  未开启\n  访问密码  未设置\n', p)
    journal(c, challenge('dns', 'NXDOMAIN'))
    # One site was asked for, so the advice belongs here even without a terminal.
    check('  ! 证书没有签发：域名还没有解析（3 分钟前）\n  ' + REASONS['dns'][1] + '\n  改好后不用重新添加，Caddy 会自动重试。\n' in c.cli('info', 'ALPHA.test').stdout, 'reason')
    c.certificate('alpha.test', 54)
    copying(c, 'alpha.test')
    p = c.cli('info', 'alpha.test')
    # A certificate issued this very second still has all 54 days.
    p.stdout = p.stdout.replace('还剩 54 天', '还剩 53 天')
    check(p.stdout == '  后端  http://127.0.0.1:1  ○ 未运行\n  证书  有效，还剩 53 天\n  证书复制  ' + str(c.root / 'export/alpha.test') + '\n  访问密码  未设置\n', p)
    c.config.write_text(c.config.read_text() + 'hand.test {\n    reverse_proxy 127.0.0.1:1\n}\n')
    for domain in ['missing.test', 'hand.test']:
        p = c.cli('info', domain)
        check(p.returncode == 1 and p.stdout == '' and '没有找到这个站点：' + domain in p.stderr, p)
    check(c.cli('info').returncode == 2 and c.cli('info', 'a.test', 'b.test').returncode == 2, 'usage')
    check('  info <你的域名>                查看一个站点的后端（或目录、网址）、密码、证书和复制状态\n' in c.cli('-h').stdout, 'help')


def site_page(c):
    for index, domain in enumerate(['alpha.test', 'beta.test']):
        add_site(c, domain, index + 1)
    c.certificate('alpha.test', 54)
    (c.root / 'journal').write_text('alpha.test log line\n')
    top, listing, page, back = '请选择：', '输入编号管理，回车返回：', '请选择：', '按回车返回'
    code, text = c.terminal(['/bin/bash', c.suite.script], [
        (top, '2\n'), (listing, '9\n'), ('请输入 1-2 之间的编号', ''), (listing, '1\n'),
        (page, '1\n'), ('后端地址：', '3\n'), (CONFIRM_EDIT, '\n'), (back, '\n'),
        (page, '4\n'), ('alpha.test log line', ''), (back, '\n'),
        (page, '3\n'), ('开启自动复制', ''), (page, '2\n'), ('请输入证书父目录', str(c.root / 'export') + '\n'), (back, '\n'),
        (page, '3\n'), ('停止自动复制', ''), (page, '0\n'),
        (page, '3\n'), (page, '1\n'), ('自动续签吗', '\n'), ('提前多少天', '20\n'), (back, '\n'),
        (page, '5\n'), ('回车取消：', '0\n'), (back, '\n'),
        (page, '5\n'), ('回车取消：', '2\n'), (back, '\n'), (listing, '\n'), (top, '0\n')], size=(60, 100), timeout=60)
    check(code == 0, text)
    pages = [x for x in text.split('  1  更换后端')[:-1]]
    first = '\n'.join(pages[0].rstrip().split('\n')[-4:]).replace('还剩 54 天', '还剩 53 天')
    check(first == '  后端  http://127.0.0.1:1  ○ 未运行\n  证书  有效，还剩 53 天\n  证书复制  未开启\n  访问密码  未设置', first)
    check('  后端  http://127.0.0.1:3  ' in pages[1] and '  证书复制  ' + str(c.root / 'export/alpha.test') in pages[3], 'refreshed after each action')
    menu_text = text.split('  1  更换后端')[1].split('请选择')[0]
    check(re.match(r'\n    2  访问密码 +未设置\n    3  证书设置 +续签 / 复制\n    4  查看日志\n    5  删除站点\n    0  返回\n', menu_text), menu_text)
    after = text.split('反向代理删除成功')[1].split(listing)[0].split('管理站点')
    check(len(after) == 2 and 'https://beta.test' in after[1] and 'https://alpha.test' not in after[1], 'back to the list after deleting', after)
    check(c.registry.read_text() == 'beta.test -> http://127.0.0.1:2\n' and domains(c) == [], 'state')


def listing_without_terminal(c):
    add_site(c)
    for p in [c.cli('ls'), menu(c, '2\n0\n')]:
        check(p.returncode == 0 and 'https://alpha.test' in p.stdout and '输入编号管理' not in p.stdout, p)
    code, text = c.terminal(['/bin/bash', c.suite.script, 'ls'])
    check(code == 0 and '输入编号管理' not in text, text)


# State written by 1.1.0, byte for byte apart from fixture paths.
SITES_110 = '''plain.test {
    reverse_proxy http://127.0.0.1:18080
}
on.test {
    # easy-caddy-certificate-policy-begin on.test
    tls {
        renewal_window_ratio 0.22222222
    }
    # easy-caddy-certificate-policy-end on.test
    reverse_proxy http://127.0.0.1:18081
}
fixed.test {
    # easy-caddy-certificate-policy-begin fixed.test
    tls "PAIR/fixed.test.crt" "PAIR/fixed.test.key"
    # easy-caddy-certificate-policy-end fixed.test
    reverse_proxy https://upstream.test {
        header_up Host {upstream_hostport}
    }
}

only.test {
    # easy-caddy-certificate-policy-begin only.test
    tls {
        renewal_window_ratio 0.33333333
    }
    # easy-caddy-certificate-policy-end only.test
    respond "This host is managed for certificate issuance." 404
}

waiting.test {
    # easy-caddy-certificate-policy-begin waiting.test
    # Waiting for the first certificate before loading a fixed copy.
    # easy-caddy-certificate-policy-end waiting.test
    respond "This host is managed for certificate issuance." 404
}
'''


def state_110(c):
    certs = {x: c.certificate(x) for x in ['on.test', 'fixed.test', 'only.test']}
    pair = c.root / 'config/easy-caddy-fixed/fixed.test/.pair.8l61PY'
    pair.mkdir(parents=True, mode=0o700)
    for suffix in ['.crt', '.key']:
        (pair / ('fixed.test' + suffix)).write_bytes(certs['fixed.test'].with_suffix(suffix).read_bytes())
        (pair / ('fixed.test' + suffix)).chmod(0o600)
    c.config.write_text(c.config.read_text() + SITES_110.replace('PAIR', str(pair)))
    c.registry.write_text('plain.test -> http://127.0.0.1:18080\non.test -> http://127.0.0.1:18081\nfixed.test -> https://upstream.test\n')
    for domain, text in {'on.test': 'on 20 active', 'fixed.test': 'off 0 fixed', 'only.test': 'on 30 active', 'waiting.test': 'off 0 waiting'}.items():
        rule(c, text, domain)
    copying(c, 'on.test', 'plain.test')
    for path in [*c.state.glob('export-*'), *(c.state / 'automation').iterdir()]:
        path.chmod(0o600)
    c.tool('curl', 'exit 0')
    return certs


def upgrade_from_110(c):
    certs = state_110(c)
    kept = [c.config, c.registry, c.state / 'export-directory', c.state / 'export-domains', *sorted((c.state / 'automation').iterdir())]
    before = [x.read_bytes() for x in kept]
    # Reading and synchronising must accept the old files and leave them alone.
    p = c.cli('ls')
    check(p.returncode == 0 and all('https://' + x in p.stdout for x in ['plain.test', 'on.test', 'fixed.test']), p)
    p = c.cli('cert', 'ls')
    check(p.returncode == 0 and all(x in p.stdout for x in ['plain.test', 'on.test', 'fixed.test', 'only.test', 'waiting.test']), p)
    p = c.cli('info', 'on.test')
    check(p.returncode == 0 and '  证书复制  ' + str(c.root / 'export/on.test') + '\n' in p.stdout, p)
    check('  证书复制  未开启\n' in c.cli('info', 'fixed.test').stdout, 'not copied')
    p = c.cli('cert', 'sync')
    check(p.returncode == 0 and (c.root / 'export/on.test/fullchain.pem').read_bytes() == certs['on.test'].read_bytes(), p)
    check(c.cli('--certificate-maintenance').returncode == 0, 'maintenance')
    check([x.read_bytes() for x in kept] == before, 'old state rewritten')
    # Every kind of site can still be changed by the new version.
    p = c.cli('edit', 'on.test', '18090')
    check(p.returncode == 0 and 'renewal_window_ratio 0.22222222' in c.config.read_text() and domains(c) == ['on.test', 'plain.test'], p)
    p = c.cli('add', 'only.test', '18091')
    check(p.returncode == 0 and 'only.test -> http://127.0.0.1:18091\n' in c.registry.read_text(), p)
    check((c.state / 'automation/only.test').read_text() == 'on 30 active\n', 'renewal setting lost')
    p = c.cli('cert', 'renew', 'fixed.test', '--days', '30')
    check(p.returncode == 0 and 'easy-caddy-fixed' not in c.config.read_text() and (c.state / 'automation/fixed.test').read_text().startswith('on 30 '), p)
    c.certificate('waiting.test')
    p = c.cli('--certificate-maintenance')
    check(p.returncode == 0 and (c.state / 'automation/waiting.test').read_text() == 'off 0 fixed\n' and
          'easy-caddy-fixed/waiting.test' in c.config.read_text(), p)
    check(c.cli('cert', 'uncopy', 'plain.test').returncode == 0 and domains(c) == ['on.test'], 'uncopy')
    p = c.cli('rm', 'on.test', stdin='1\n')
    check(p.returncode == 0 and '保留证书，继续自动续签' in p.stdout and 'on.test {' in c.config.read_text() and certs['on.test'].exists(), p)
    p = c.cli('cert', 'rm', 'on.test', '-y')
    check(p.returncode == 0 and 'on.test {' not in c.config.read_text().split('\n') and not certs['on.test'].exists() and domains(c) == [], p)


CASES = [('a1-lost-status-is-not-a-failure', sync_status_lost),
         ('a1-real-failure-still-reported', sync_real_failure),
         ('a1-nested-read-stress', sync_stress),
         ('a2-worker-refreshed-from-menu-and-command', worker_refresh),
         ('a2-worker-left-alone-when-not-eligible', worker_untouched),
         ('a2-refresh-failure-only-warns', worker_refresh_failure),
         ('a2-script-update-refreshes-worker', worker_refresh_after_update),
         ('a4-install-overwrites-key-without-asking', install_success),
         ('a4-install-stops-at-every-failed-step', install_failures),
         ('a4-install-explains-missing-packages', install_missing_packages),
         ('b5-uninstall-backs-up-then-cleans', uninstall_complete),
         ('b5-backup-contents-and-manifest', backup_contents),
         ('b5-backup-failure-stops-uninstall', uninstall_backup_failure),
         ('b5-apt-failure-keeps-state-and-services', uninstall_apt_failure),
         ('b5-uninstall-needs-yes', uninstall_cancelled),
         ('a3-menu-enables-copy-without-asking-again', copy_menu),
         ('a3-command-output-and-exit-status-kept', copy_command),
         ('a3-certificate-request-never-cancels-copy', request_keeps_copy),
         ('b3-add-confirms-plan-and-skips-copy-question', add_flow),
         ('b3-edit-and-replace-confirm', edit_flow),
         ('b3-earlier-answers-do-not-leak', same_session),
         ('a6-wrap-by-display-width', wrap_text),
         ('a6-width-sources-and-rule-limits', width_sources),
         ('a6-symbol-widths', width_table),
         ('a6-menu-fits-narrow-terminal', narrow_menu),
         ('a7-choosing-does-not-probe', no_probe_when_choosing),
         ('a7-viewing-probes-concurrently-in-order', concurrent_probe),
         ('a8-logs-match-whole-domain', domain_logs),
         ('a8-domain-selection-trims-and-lists-once', domain_selection),
         ('a8-backend-not-listening-hint', backend_hint),
         ('a8-command-help', command_help),
         ('b6-command-suggestions', suggestions),
         ('b1-failure-classification', failure_classes),
         ('b1-latest-round-only', failure_rounds),
         ('b1-reason-shown-in-lists-and-details', failure_display),
         ('b1-waiting-page-shows-changes-only', failure_watch),
         ('b4-delete-offers-two-choices', delete_choices),
         ('b4-delete-options-unchanged', delete_options),
         ('b2-info-command', site_info),
         ('b2-site-page-actions', site_page),
         ('b2-listing-unchanged-outside-terminal-menu', listing_without_terminal),
         ('upgrade-uses-state-from-1.1.0', upgrade_from_110)]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--script', default=str(Path(__file__).resolve().parents[1] / 'easyCaddy.sh'))
    parser.add_argument('--caddy-bin', required=True)
    parser.add_argument('--evidence-dir', required=True)
    parser.add_argument('--only', default='')
    suite = Suite(parser.parse_args())
    for name, callback in CASES:
        suite.case(name, callback)
    return suite.finish()


if __name__ == '__main__':
    sys.exit(main())
