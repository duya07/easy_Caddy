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
import tarfile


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
                        EASY_CADDY_CONFIG_DIR=str(self.root / 'state'),
                        CADDY_APT_KEYRING=str(self.root / 'keyring.gpg'), CADDY_APT_LIST=str(self.root / 'caddy.list'),
                        BACKUP_OUTPUT_DIR=str(self.root / 'home'),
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


# A4/B5: package operations against an apt/gpg/systemctl model with one ordered trace.
def package_tools(c):
    c.env['UX_CADDY'] = str(c.suite.caddy)
    c.tool('apt-get', 'printf "apt-get %s\\n" "$*" >> "$UX_ROOT/order.trace"\n'
           'n=$(grep -c "^apt-get update" "$UX_ROOT/order.trace")\ncase "$*" in\n'
           ' update) [ "${FAULT:-}" != "update$n" ] || exit 100;;\n'
           ' *remove*) if [ "${FAULT:-}" = purge ]; then rm -f "$UX_ROOT/active-caddy"; exit 100; fi\n'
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
        check(keyring.read_text() == 'NEW KEY' and listing.read_text() == 'deb NEW LIST', 'installed files')
        check(keyring.stat().st_mode & 0o777 == 0o644 and listing.stat().st_mode & 0o777 == 0o644, 'readable by apt')
    check(not (c.root / 'asked.trace').exists(), 'gpg must never ask')


def install_failures(c):
    package_tools(c)
    keyring, listing = c.root / 'keyring.gpg', c.root / 'caddy.list'
    for fault in ['update1', 'tools', 'key-download', 'key-empty', 'gpg', 'list-download', 'list-empty', 'update2', 'caddy', 'missing']:
        keyring.write_text('OLD KEY')
        listing.write_text('OLD LIST')
        (c.root / 'order.trace').unlink(missing_ok=True)
        (c.root / 'bin/caddy').unlink(missing_ok=True)
        c.env['FAULT'] = fault
        # Main menu 10, then 0: the menu must survive the failure.
        p = c.execute(['/bin/bash', c.suite.script], '10\n0\n')
        check('! 安装没有完成：' in p.stdout and '  网络正常后重新运行安装即可，不会影响已有配置。' in p.stdout, fault, p)
        check(p.returncode == 0 and '退出脚本。' in p.stdout and 'Caddy 安装成功' not in p.stdout, fault, p)
        if fault not in ['update2', 'caddy', 'missing']:
            check(keyring.read_text() == 'OLD KEY' and listing.read_text() == 'OLD LIST', fault, 'partial files installed')
            check(not any(x.startswith('apt-get') and x.endswith(' caddy') for x in order(c)), fault, 'continued after failure')
        (c.root / 'order.trace').unlink()
        check(c.cli('install').returncode == 1, fault, 'exit status')


CONFIRM = ['! 将要执行：', '· 卸载 Caddy，所有站点立即停止访问', '· 删除 Caddy 申请的全部证书；重装并重新添加站点后才会重新申请',
           '· 删除反代登记、续签和复制设置、脚本的两个后台任务', '保留：ecaddy 命令、已经复制出去的证书']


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
    for unit in ['caddy', 'easy-caddy-cert-sync.timer']:
        (c.root / ('active-' + unit)).write_text('')


def tree(c):
    skip = ('bin', 'step-', 'order.trace', 'home')
    return {str(x.relative_to(c.root)): x.read_bytes() if x.is_file() else None for x in sorted(c.root.rglob('*'))
            if not str(x.relative_to(c.root)).startswith(skip)}


def backups(c):
    return sorted((c.root / 'home').iterdir())


def uninstall_complete(c):
    installed_state(c)
    p = c.call('remove_caddy', 'yes\n')
    check(p.returncode == 0, p)
    for line in CONFIRM + ['· 删除 ' + str(c.root / 'config') + '（含手写配置和历史备份）']:
        check('  ' + line + '\n' in p.stdout, line, p.stdout)
    check(len(backups(c)) == 1, backups(c))
    backup = backups(c)[0]
    check('  会先备份配置（不含证书）到 ' + str(backup) + '\n' in p.stdout, p.stdout)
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


CASES = [('a1-lost-status-is-not-a-failure', sync_status_lost),
         ('a1-real-failure-still-reported', sync_real_failure),
         ('a1-nested-read-stress', sync_stress),
         ('a2-worker-refreshed-from-menu-and-command', worker_refresh),
         ('a2-worker-left-alone-when-not-eligible', worker_untouched),
         ('a2-refresh-failure-only-warns', worker_refresh_failure),
         ('a2-script-update-refreshes-worker', worker_refresh_after_update),
         ('a4-install-overwrites-key-without-asking', install_success),
         ('a4-install-stops-at-every-failed-step', install_failures),
         ('b5-uninstall-backs-up-then-cleans', uninstall_complete),
         ('b5-backup-contents-and-manifest', backup_contents),
         ('b5-backup-failure-stops-uninstall', uninstall_backup_failure),
         ('b5-apt-failure-keeps-state-and-services', uninstall_apt_failure),
         ('b5-uninstall-needs-yes', uninstall_cancelled)]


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
