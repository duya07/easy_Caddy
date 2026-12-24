#!/usr/bin/env python3
"""Isolated Linux acceptance for the 1.2.0 usability batch; real Bash, mocked services."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys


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
            callback(Fixture(self, name))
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
        self.tool('sudo', 'exec "$@"')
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
                        DEPENDENCY_STATE_DIR=str(self.root / 'dependencies'), TERM='xterm-256color', LC_ALL='C.UTF-8')
        self.steps = 0

    def tool(self, name, body):
        path = self.root / 'bin' / name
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


CASES = [('a1-lost-status-is-not-a-failure', sync_status_lost),
         ('a1-real-failure-still-reported', sync_real_failure),
         ('a1-nested-read-stress', sync_stress),
         ('a2-worker-refreshed-from-menu-and-command', worker_refresh),
         ('a2-worker-left-alone-when-not-eligible', worker_untouched),
         ('a2-refresh-failure-only-warns', worker_refresh_failure),
         ('a2-script-update-refreshes-worker', worker_refresh_after_update)]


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
