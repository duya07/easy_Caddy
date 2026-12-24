#!/usr/bin/env python3
"""Isolated Linux acceptance for access passwords, undo, restore and the health check."""
import argparse
import base64
import fcntl
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
import os
from pathlib import Path
import pty
import re
import select
import signal
import socket
import subprocess
import sys
import tarfile
import termios
import threading
import time

sys.dont_write_bytecode = True
from ux_batch1 import (Fixture, Suite, add_site, backups, check, columns, installed_state, menu, order,  # noqa: E402,F401
                       rule, state_110)


# I1: the registry and the Caddyfile can disagree, for example after a manual purge and reinstall.
ONLY_REGISTRY = 'Caddyfile 里已经没有这个站点，只清掉登记。'
ADD_AGAIN = 'Caddyfile 里没有这个站点，会按新后端重新加上。'


def lose_site(c, domain='alpha.test'):
    """Keep the registry line but take the site out of the Caddyfile."""
    empty = c.config.read_bytes()
    add_site(c, 'keep.test', 18081)
    kept = c.config.read_bytes()
    add_site(c, domain, 18080)
    c.config.write_bytes(kept)
    check(kept != empty and domain + ' -> ' in c.registry.read_text(), 'fixture')
    return kept


def delete_missing_site(c):
    kept = lose_site(c)
    registry = c.registry.read_bytes()
    p = c.cli('rm', 'alpha.test', stdin='n\n')
    check(p.returncode == 1 and ONLY_REGISTRY in p.stdout and c.registry.read_bytes() == registry, p)
    check('只删反代' not in p.stdout and c.config.read_bytes() == kept, p)
    p = c.cli('rm', 'alpha.test', stdin='y\n')
    check(p.returncode == 0 and ONLY_REGISTRY in p.stdout, p)
    check(c.registry.read_text() == 'keep.test -> http://127.0.0.1:18081\n' and c.config.read_bytes() == kept, 'only one line goes')
    lose = c.registry.read_bytes()
    c.registry.write_bytes(lose + b'alpha.test -> http://127.0.0.1:18080\n')
    for option in ['--keep-cert', '--delete-cert']:
        c.registry.write_bytes(lose + b'alpha.test -> http://127.0.0.1:18080\n')
        p = c.cli('rm', 'alpha.test', option, '-y')
        check(p.returncode == 0 and c.registry.read_bytes() == lose and c.config.read_bytes() == kept, option, p)


def edit_missing_site(c):
    kept = lose_site(c)
    p = c.cli('edit', 'alpha.test', '18090')
    check(p.returncode == 0 and ADD_AGAIN in p.stdout, p)
    check(c.config.read_bytes() == kept + b'alpha.test {\n    reverse_proxy http://127.0.0.1:18090\n}\n', c.config.read_text())
    check(c.registry.read_text() == 'keep.test -> http://127.0.0.1:18081\nalpha.test -> http://127.0.0.1:18090\n', c.registry.read_text())
    # From the menu the note comes before the question, and the old backend may be entered again.
    c.config.write_bytes(kept)
    p = c.call('proxy_edit_domain alpha.test', '18090\ny\n')
    check(p.returncode == 0 and 0 < p.stdout.find(ADD_AGAIN) < p.stdout.find('确认修改？'), p)
    check(b'alpha.test {\n    reverse_proxy http://127.0.0.1:18090\n}\n' in c.config.read_bytes(), 'site added again')
    p = c.cli('edit', 'alpha.test', '18091')
    check(p.returncode == 0 and ADD_AGAIN not in p.stdout, p)


def complex_site_refused(c):
    add_site(c, 'alpha.test', 18080)
    text = c.config.read_text().replace('alpha.test {', 'alpha.test, www.alpha.test {')
    c.config.write_text(text)
    registry = c.registry.read_bytes()
    for args in [('edit', 'alpha.test', '18090'), ('rm', 'alpha.test', '-y')]:
        p = c.cli(*args)
        check(p.returncode == 1 and ONLY_REGISTRY not in p.stdout and ADD_AGAIN not in p.stdout, args, p)
        check(c.config.read_text() == text and c.registry.read_bytes() == registry, 'nothing may change', args)


# I2: narrow terminals.
def narrow_listing(c):
    c.registry.write_text('alpha.test -> http://192.0.2.10:18080\nbeta.test -> http://127.0.0.1:18080\n')
    c.tool('curl', 'exit 0')
    plain = c.call('proxy_print_registry_table yes').stdout
    check('       → http://192.0.2.10:18080  其它地址 · HTTP  ● 可达\n' in plain, 'pipe output is unchanged', plain)
    rc, text = c.terminal_call('ui_measure; proxy_print_registry_table yes', size=(24, 44))
    check(rc == 0 and '       → http://192.0.2.10:18080\n       其它地址 · HTTP  ● 可达\n' in text, text)
    check(all(columns(x) <= 44 for x in text.split('\n')), text)
    rc, text = c.terminal_call('ui_measure; proxy_print_registry_table yes', size=(24, 80))
    check(rc == 0 and text == plain, text)


def narrow_field(c):
    value = 'https://alpha.example.com  →  http://192.0.2.10:18080'
    command = 'ui_measure; ui_field "将删除：" "' + value + '"'
    check(c.call(command).stdout == '  将删除： ' + value + '\n', 'pipe output is unchanged')
    rc, text = c.terminal_call(command, size=(24, 44))
    check(rc == 0 and text == '  将删除： https://alpha.example.com  →\n           http://192.0.2.10:18080\n', text)
    # An address that only fits on a line of its own must not be cut.
    long = 'https://a-rather-long-name.example.com'
    rc, text = c.terminal_call('ui_measure; ui_field "将删除：" "' + long + '"', size=(24, 44))
    check(rc == 0 and long in text and all(columns(x) <= 44 for x in text.split('\n')), text)


# E: changing the backend replaces the generated directive where it stands.
HASH = '$2a$14$3Ss3OPajPaMHeNmlkEcqM.Klh9t/J9QBtpQi3U/h253QFjqw4Sb1W'
MANUAL_EDIT = '的反代写法被手动改过，脚本不敢自动改。'
LOCAL, REMOTE = 'http://127.0.0.1:18080', 'https://upstream.test'


def proxy(upstream, indent='    ', unit='    '):
    if '127.0.0.1' in upstream:
        return f'{indent}reverse_proxy {upstream}\n'
    return f'{indent}reverse_proxy {upstream} {{\n{indent}{unit}header_up Host {{upstream_hostport}}\n{indent}}}\n'


def auth_block(domain='alpha.test', user='me', secret=HASH):
    return (f'    # easy-caddy-auth-begin {domain}\n    basic_auth {{\n        {user} {secret}\n    }}\n'
            f'    request_header -Authorization\n    # easy-caddy-auth-end {domain}\n')


def policy_block(domain='alpha.test'):
    return (f'    # easy-caddy-certificate-policy-begin {domain}\n    tls {{\n        renewal_window_ratio 0.33333333\n    }}\n'
            f'    # easy-caddy-certificate-policy-end {domain}\n')


def site(c, body, upstream=LOCAL, domain='alpha.test', after='after.test {\n    respond "after"\n}\n'):
    """One registered site between other content; returns the bytes around the given body."""
    if not hasattr(c, 'head'):
        c.head = c.config.read_text()
        c.tool('curl', 'exit 0')
    c.registry.write_text(f'{domain} -> {upstream}\n')
    text = c.head + domain + ' {\n' + body + '}\n' + after
    c.config.write_bytes(text.encode())
    return text


def edit_in_place(c):
    hand = '    basic_auth {\n        someone ' + HASH + '\n    }\n    encode gzip\n'
    nested = '    handle /inner {\n        reverse_proxy ' + LOCAL + '\n    }\n'
    for extra in [hand, policy_block() + auth_block(), nested, '    # reverse_proxy ' + LOCAL + '\n', '']:
        for old, new in [(LOCAL, 'http://127.0.0.1:18090'), (LOCAL, REMOTE), (REMOTE, LOCAL), (REMOTE, 'http://192.0.2.10:81')]:
            for tail in ['', '    header X-Test 1\n']:
                text = site(c, extra + proxy(old) + tail, old)
                p = c.cli('edit', 'alpha.test', new)
                check(p.returncode == 0 and '反向代理修改成功' in p.stdout, extra, old, new, p)
                check(c.config.read_text() == text.replace(extra + proxy(old) + tail, extra + proxy(new) + tail), 'only the directive', c.config.read_text())
                check(c.registry.read_text() == f'alpha.test -> {new}\n', 'registry')
    # caddy fmt indents with tabs; Windows editors leave CRLF. Both styles are kept.
    text = site(c, auth_block() + proxy(REMOTE), REMOTE)
    check(c.execute([c.suite.caddy, 'fmt', '--overwrite', c.config]).returncode == 0, 'fmt')
    text = c.config.read_text()
    check(proxy(REMOTE, '\t', '\t') in text, text)
    for new in [LOCAL, REMOTE]:
        before = c.config.read_text()
        check(c.cli('edit', 'alpha.test', new).returncode == 0, 'after fmt')
        old = REMOTE if new == LOCAL else LOCAL
        check(c.config.read_text() == before.replace(proxy(old, '\t', '\t'), proxy(new, '\t', '\t')), c.config.read_text())
    check(c.config.read_text() == text, 'round trip')
    text = site(c, auth_block() + proxy(LOCAL)).replace('\n', '\r\n')
    c.config.write_bytes(text.encode())
    check(c.cli('edit', 'alpha.test', REMOTE).returncode == 0, 'CRLF')
    check(c.config.read_bytes() == text.replace(proxy(LOCAL).replace('\n', '\r\n'), proxy(REMOTE).replace('\n', '\r\n')).encode(), 'CRLF kept')


def edit_refused(c):
    for body, registered in [(proxy(LOCAL), 'http://127.0.0.1:1'),                            # edited by hand
                             ('    reverse_proxy ' + LOCAL + ' http://127.0.0.1:2\n', LOCAL),  # extra argument
                             ('    reverse_proxy ' + LOCAL + ' {\n        header_up X y\n    }\n', LOCAL),
                             (proxy(LOCAL) + proxy(LOCAL), LOCAL),
                             ('    handle {\n        reverse_proxy ' + LOCAL + '\n    }\n', LOCAL),
                             ('    respond "x\n' + proxy(LOCAL) + '    y"\n', LOCAL)]:
        text = site(c, body, registered)
        registry = c.registry.read_text()
        p = c.cli('edit', 'alpha.test', '18099')
        check(p.returncode == 1 and '  ! alpha.test ' + MANUAL_EDIT + '\n  请用 ecaddy caddyfile 直接改后端地址。\n' in p.stdout, body, p)
        check(c.config.read_text() == text and c.registry.read_text() == registry, 'nothing may change', body)


# E: access passwords.
PASSWORD = 'Tr0ub4dor & $(x) 密码'
SET, OFF = '访问密码已设置：alpha.test', '访问密码已取消，任何人都能打开：alpha.test'


def auth(c, *args, stdin=PASSWORD + '\n'):
    return c.cli('auth', 'alpha.test', *args, stdin=stdin)


def auth_round_trip(c):
    for body in [proxy(LOCAL), policy_block() + proxy(LOCAL), policy_block() + '    encode gzip\n' + proxy(LOCAL)]:
        text = site(c, body)
        registry = c.registry.read_bytes()
        p = auth(c, '--user', 'me')
        check(p.returncode == 0 and '  ✓ ' + SET + '\n' in p.stdout, p)
        now = c.config.read_text()
        found = re.search(r'\$2a\$\S{56}', now)
        check(found, now)
        policy = policy_block() if policy_block() in body else ''
        check(now == text.replace('alpha.test {\n' + policy, 'alpha.test {\n' + policy + auth_block(secret=found[0])), 'fixed layout', now)
        check(c.registry.read_bytes() == registry, 'registry')
        # Another password replaces the segment where it stands.
        p = auth(c, '--user=other.name')
        check(p.returncode == 0 and c.config.read_text().count('basic_auth {') == 1 and found[0] not in c.config.read_text() and
              '        other.name $2a$' in c.config.read_text(), p)
        p = auth(c, '--off', stdin='')
        check(p.returncode == 0 and '  ✓ ' + OFF + '\n' in p.stdout and c.config.read_text() == text, 'byte for byte', p)
        p = auth(c, '--off', stdin='')
        check(p.returncode == 0 and '没有设置访问密码' in p.stdout and c.config.read_text() == text, p)


def auth_input_rules(c):
    text = site(c, proxy(LOCAL))
    for secret, message in [('short77', '密码太短，至少 8 位。'), ('', '密码太短，至少 8 位。'), ('密码密码密码密', '密码太短，至少 8 位。'),
                            ('x' * 73, '密码太长，请缩短一些。'), ('密' * 25, '密码太长，请缩短一些。'),
                            ('with\ttab-inside', '密码里有不能识别的字符。'), ('windows-line\r', '密码里有不能识别的字符。')]:
        for locale in ['C.UTF-8', 'C']:
            c.env['LC_ALL'] = locale
            p = auth(c, '--user', 'me', stdin=secret + '\n')
            check(p.returncode == 1 and message in p.stderr and c.config.read_text() == text, repr(secret), locale, p)
    c.env['LC_ALL'] = 'C.UTF-8'
    for user, message in [('a b', '用户名只能用'), ('a:b', '用户名只能用'), ('x' * 33, '用户名只能用'), ('{', '用户名只能用'), ('名字', '用户名只能用'),
                          ('import', '这个用户名不能用，请换一个。'), ('Import', '这个用户名不能用，请换一个。')]:
        p = auth(c, '--user', user)
        check(p.returncode == 1 and message in p.stderr and c.config.read_text() == text, user, p)
    for secret in ['x' * 72, '密码密码密码密码', '12345678']:
        check(auth(c, '--user', 'x' * 32, stdin=secret).returncode == 0, 'accepted without a final newline', secret)
    for args in [(), ('--user',), ('--user', ''), ('--bogus',), ('--user', 'me', '--off'), ('extra',)]:
        check(auth(c, *args).returncode == 2, args)
    check(c.cli('auth').returncode == 2, 'domain is required')
    p = c.cli('auth', 'missing.test', '--user', 'me', stdin=PASSWORD)
    check(p.returncode == 1 and '没有找到这个反代：missing.test' in p.stderr, p)
    # A hash that does not look like bcrypt must never reach the Caddyfile.
    before = c.config.read_bytes()
    c.tool('caddy.real', 'exec "' + str(c.suite.caddy) + '" "$@"')
    (c.root / 'bin/caddy').unlink()
    c.tool('caddy', 'case "$1" in hash-password) echo "not a hash }";; *) exec "' + str(c.suite.caddy) + '" "$@";; esac')
    p = auth(c, '--user', 'me')
    check(p.returncode == 1 and '没有改动' in p.stderr and c.config.read_bytes() == before, p)


def auth_prompts(c):
    text = site(c, proxy(LOCAL))
    again = '再输一遍：'
    code, out = c.terminal([*['/bin/bash', c.suite.script], 'auth', 'alpha.test'], [
        ('用户名：', 'a b\n'), ('最多 32 位。', ''), ('用户名：', 'import\n'), ('请换一个。', ''), ('用户名：', ' me \n'),
        ('密码（至少 8 位，输入时不显示）：', 'short\n'), ('密码太短', ''), ('不显示）：', PASSWORD + '\n'), (again, 'different-one\n'),
        ('两次输入不一样，请重新输入。', ''), ('不显示）：', PASSWORD + '\n'), (again, PASSWORD + '\n')])
    check(code == 0 and SET in out and 'short' not in out and 'different-one' not in out and 'dor &' not in out, out)
    check('  打开这个网站时，要先输入用户名和密码。\n  手机 App 或 API 直接访问的网站不适合用，它们可能会连不上。\n' in out, out)
    first = c.config.read_text()
    check('        me $2a$' in first, first)
    # Already set: change it (same user name) or take it away; leaving changes nothing.
    command = ['/bin/bash', c.suite.script, 'auth', 'alpha.test']
    code, out = c.terminal(command, [('请选择：', '0\n')])
    check(code == 0 and re.search('1  换一个密码\n    2  取消密码\n    0  返回\n', out) and c.config.read_text() == first, out)
    code, out = c.terminal(command, [('请选择：', '1\n'), ('不显示）：', PASSWORD + '\n'), (again, PASSWORD + '\n')])
    check(code == 0 and '用户名：' not in out and '        me $2a$' in c.config.read_text() and c.config.read_text() != first, out)
    code, out = c.terminal(command, [('请选择：', '2\n')])
    check(code == 0 and OFF in out and c.config.read_text() == text, out)
    # End of input at any question cancels.
    for steps in [[('用户名：', '\x04')], [('用户名：', 'me\n'), ('不显示）：', '\x04')],
                  [('用户名：', 'me\n'), ('不显示）：', PASSWORD + '\n'), (again, '\x04')]]:
        code, out = c.terminal(command, steps)
        check(code == 1 and '已取消' in out and c.config.read_text() == text, steps, out)


def auth_interrupt(c):
    """Ctrl-C on a controlling terminal: nothing changes and typing is visible again."""
    text = site(c, proxy(LOCAL))
    for stop_at in ['不显示）：', '再输一遍：']:
        master, slave = pty.openpty()
        proc = subprocess.Popen(['/bin/bash', str(c.suite.script), 'auth', 'alpha.test'], stdin=slave, stdout=slave, stderr=slave, env=c.env,
                                start_new_session=True, preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
        raw, steps, deadline, hidden = b'', [('用户名：', b'me\n'), ('不显示）：', PASSWORD.encode() + b'\n'), ('再输一遍：', b'')], time.monotonic() + 30, None
        while time.monotonic() < deadline and (proc.poll() is None or select.select([master], [], [], .1)[0]):
            if select.select([master], [], [], .1)[0]:
                raw += os.read(master, 65536)
            if steps and steps[0][0].encode() in raw:
                marker, answer = steps.pop(0)
                if marker == stop_at:
                    time.sleep(.3)
                    hidden = not termios.tcgetattr(slave)[3] & termios.ECHO
                    steps, answer = [], b'typed\x03'
                os.write(master, answer)
        check(proc.poll() is not None and proc.returncode in (-signal.SIGINT, 128 + signal.SIGINT), 'must stop', proc.returncode, raw.decode())
        check(hidden and termios.tcgetattr(slave)[3] & termios.ECHO, 'echo must be off while typing and back afterwards', hidden)
        check(b'typed' not in raw and c.config.read_text() == text, raw.decode())
        os.close(master)
        os.close(slave)


def auth_no_leak(c):
    """Record every command with its environment, and keep whatever would have been deleted."""
    site(c, proxy(LOCAL))
    (c.root / 'tmp').mkdir()
    (c.root / 'trash').mkdir()
    c.env.update(TMPDIR=str(c.root / 'tmp'), password='outer', again='outer', hash='outer', SHELLOPTS='allexport')
    wrapper = ('{ printf "%s|" "$0" "$@"; echo; env; } >> "$UX_ROOT/commands.trace"\n')
    c.tool('rm', wrapper + 'for x in "$@"; do case "$x" in -*) ;; *) [ ! -e "$x" ] || cp -a -- "$x" "$UX_ROOT/trash/$RANDOM$RANDOM";; esac; done\nexec /usr/bin/rm "$@"')
    (c.root / 'bin/caddy').unlink()
    c.tool('caddy', wrapper + 'exec "' + str(c.suite.caddy) + '" "$@"')
    for name in ['sed', 'awk', 'head', 'tail', 'cat', 'cp', 'mv', 'mktemp', 'stty', 'cmp', 'grep']:
        c.tool(name, wrapper + 'exec /usr/bin/' + name + ' "$@"')
    p = auth(c, '--user', 'me')
    check(p.returncode == 0, p)
    code, out = c.terminal(['/bin/bash', c.suite.script, 'auth', 'alpha.test'], [
        ('请选择：', '1\n'), ('不显示）：', PASSWORD + '\n'), ('再输一遍：', PASSWORD + '\n')])
    check(code == 0 and SET in out, out)
    # A failing validation: Caddy quotes the configuration, hash included.
    c.config.write_text(c.config.read_text().replace('respond "after"', 'nosuch'))
    p = auth(c, '--user', 'me')
    check(p.returncode == 1, p)
    check(b'hash-password' in (c.root / 'commands.trace').read_bytes() and len(list((c.root / 'trash').iterdir())) > 3, 'the recorder works')
    for path in c.root.rglob('*'):
        if path.is_file() and not path.is_symlink():
            data = path.read_bytes()
            check(PASSWORD.encode() not in data and b'Tr0ub4dor' not in data, 'plain password found', path)


def auth_errors_hide_hash(c):
    text = site(c, proxy(LOCAL))
    (c.root / 'bin/caddy').unlink()
    c.tool('caddy', 'if [ "$1" = validate ]; then for x; do f=$x; done; grep -oE "me .2a.*" "$f" | sed "s/^/Error: File to import not found: /; s/$/, at x:3/" >&2; exit 1; fi\n'
           'exec "' + str(c.suite.caddy) + '" "$@"')
    p = auth(c, '--user', 'me')
    check(p.returncode == 1 and 'File to import not found: me ***, at x:3' in p.stderr and '$2a$' not in p.stdout + p.stderr, p)
    check(c.config.read_text() == text, 'unchanged')


def auth_old_directive(c):
    site(c, proxy(LOCAL))
    (c.root / 'bin/caddy').unlink()
    c.tool('caddy', 'case "$1" in adapt) if grep -q "basic_auth {"; then echo "unrecognized directive: basic_auth" >&2; exit 1; fi;; esac\n'
           '[ "$1" = adapt ] || exec "' + str(c.suite.caddy) + '" "$@"')
    p = auth(c, '--user', 'me')
    check(p.returncode == 0 and '    basicauth {\n' in c.config.read_text() and 'basic_auth' not in c.config.read_text(), p)
    check('  密码  已设置，用户名 me\n' in c.cli('info', 'alpha.test').stdout, 'recognised')


def auth_segment_checks(c):
    good, unreadable, by_hand = auth_block(), '  密码  读不到，请检查 Caddyfile\n', '  密码  已设置（手写）\n'
    begin, end = '    # easy-caddy-auth-begin alpha.test\n', '    # easy-caddy-auth-end alpha.test\n'
    for body, shown in [(good.replace(end, ''), unreadable), (good.replace(begin, ''), unreadable), (good + good, unreadable),
                        (end + begin, unreadable), (auth_block('other.test'), unreadable), (begin + end, unreadable),
                        (good.replace(HASH, 'plain'), by_hand),
                        ('    basic_auth {\n        a ' + HASH + '\n    }\n', by_hand), ('    basicauth /x {\n        a ' + HASH + '\n    }\n', by_hand),
                        ('    forward_auth 127.0.0.1:9 {\n        uri /check\n    }\n', by_hand),
                        ('    handle /x {\n        basic_auth {\n            a ' + HASH + '\n        }\n    }\n', by_hand),
                        (good.replace('    }\n', '        second ' + HASH + '\n    }\n'), by_hand)]:
        text = site(c, body + proxy(LOCAL))
        for args in [('--user', 'me'), ('--off',)]:
            p = auth(c, *args)
            check(p.returncode == 1 and c.config.read_text() == text, body, p)
            if shown == by_hand:
                check('  ! 这个网站里已经有手写的登录设置，脚本不会改它。\n  请用 ecaddy caddyfile 修改。\n' in p.stdout, p)
        check(shown in c.cli('info', 'alpha.test').stdout and '未设置' not in c.cli('info', 'alpha.test').stdout, body)
        listing = c.cli('ls').stdout
        check(('  需要密码\n' if shown == by_hand else '密码  读不到，请检查 Caddyfile\n') in listing, listing)
    # caddy fmt keeps the segment usable.
    site(c, good + proxy(LOCAL))
    check(c.execute([c.suite.caddy, 'fmt', '--overwrite', c.config]).returncode == 0, 'fmt')
    check('  密码  已设置，用户名 me\n' in c.cli('info', 'alpha.test').stdout and auth(c, '--off').returncode == 0, 'after fmt')
    check('auth' not in c.config.read_text(), c.config.read_text())


def auth_shown(c):
    site(c, proxy(LOCAL))
    check('  密码  未设置\n' in c.cli('info', 'alpha.test').stdout and '需要密码' not in c.cli('ls').stdout, 'not set')
    site(c, auth_block() + proxy('http://192.0.2.10:18080'), 'http://192.0.2.10:18080')
    check('       → http://192.0.2.10:18080  其它地址 · HTTP  ● 可达  需要密码\n' in c.cli('ls').stdout, c.cli('ls').stdout)
    code, text = c.terminal(['/bin/bash', c.suite.script, 'ls'], size=(24, 44))
    check('       其它地址 · HTTP  ● 可达  需要密码\n' in text and all(columns(x) <= 44 for x in text.split('\n')), text)
    code, text = c.terminal(['/bin/bash', c.suite.script], [
        ('请输入选项: ', '2\n'), ('回车返回：', '1\n'), ('请选择：', '2\n'), ('取消密码', ''), ('请选择：', '0\n'), ('请选择：', '2\n'), ('请选择：', '2\n'),
        ('按回车返回', '\n'), ('未设置', ''), ('请选择：', '0\n'), ('回车返回：', '\n'), ('请输入选项: ', '0\n')], size=(24, 44))
    check(code == 0 and '  密码  已设置，用户名 me\n' in text and re.search('    2  访问密码 +已设置\n    3  证书设置 +续签 / 复制\n    4  查看日志\n    5  删除站点\n    0  返回\n', text), text)
    check('auth' not in c.config.read_text(), 'taken away from the page')


def auth_survives(c):
    """Renewal settings, background maintenance and backend changes keep the segment byte for byte."""
    state_110(c)
    old = c.config.read_text()
    for domain, user in [('plain.test', 'tls'), ('on.test', 'me'), ('fixed.test', 'me')]:
        p = c.cli('auth', domain, '--user', user, stdin=PASSWORD)
        check(p.returncode == 0, 'site written by 1.1.0', p)

    def segments():
        return re.findall(r'    # easy-caddy-auth-begin .*?# easy-caddy-auth-end \S+\n', c.config.read_text(), re.S)
    kept = segments()
    check(len(kept) == 3 and re.sub(r'    # easy-caddy-auth-begin .*?# easy-caddy-auth-end \S+\n', '', c.config.read_text(), flags=re.S) == old, 'only added')
    c.certificate('plain.test')
    for args in [('cert', 'renew', 'plain.test', '--days', '20'), ('cert', 'renew', 'on.test', '--off'), ('cert', 'renew', 'fixed.test', '--days', '9'),
                 ('--certificate-maintenance',), ('cert', 'renew', 'plain.test', '--off'), ('--certificate-maintenance',),
                 ('edit', 'plain.test', 'https://upstream.test'), ('edit', 'on.test', '18099'), ('edit', 'fixed.test', '18098')]:
        before = c.config.read_bytes()
        p = c.cli(*args)
        check(p.returncode == 0 and segments() == kept, args, p)
        check(args[0] == '--certificate-maintenance' or c.config.read_bytes() != before, 'the step did something', args)
    # A new certificate makes the maintenance task rewrite the site.
    c.cli('cert', 'renew', 'on.test', '--days', '30')
    rule(c, 'off 0 waiting', 'on.test')
    before = c.config.read_bytes()
    check(c.cli('--certificate-maintenance').returncode == 0 and c.config.read_bytes() != before and segments() == kept, 'maintenance')
    # Deleting the proxy drops the password, whether the certificate stays or not.
    p = c.cli('rm', 'on.test', '--keep-cert', '-y')
    text = c.config.read_text()
    check(p.returncode == 0 and 'on.test {' in text and 'easy-caddy-auth-begin on.test' not in text and len(segments()) == 2, p, text)
    p = c.cli('add', 'on.test', '18081')
    check(p.returncode == 0 and 'easy-caddy-auth-begin on.test' not in c.config.read_text() and len(segments()) == 2, 'no empty segment')
    check(c.cli('rm', 'plain.test', '--delete-cert', '-y').returncode == 0 and len(segments()) == 1, 'deleted')


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def real_caddy(c):
    """A running Caddy asks for the password, and the backend never sees it."""
    seen = []

    class Backend(BaseHTTPRequestHandler):
        def do_GET(self):
            seen.append(dict(self.headers))
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'backend answer')

        def log_message(self, *args):
            pass
    server = HTTPServer(('127.0.0.1', 0), Backend)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    https, http = free_port(), free_port()
    c.config.write_text('{\n    admin unix/' + str(c.root / 'admin.sock') + '\n    http_port ' + str(http) + '\n    https_port ' + str(https) +
                        '\n    default_bind 127.0.0.1\n    local_certs\n    skip_install_trust\n    storage file_system ' + str(c.root / 'storage') + '\n}\n')
    c.tool('systemctl', 'case "$1" in reload) exec "' + str(c.suite.caddy) + '" reload --adapter caddyfile --config "$CADDYFILE" --address "unix/$UX_ROOT/admin.sock";;\n'
           ' is-active) echo active;; show) echo 0;; esac')
    env = {**c.env, 'XDG_DATA_HOME': str(c.root / 'home'), 'XDG_CONFIG_HOME': str(c.root / 'home')}
    with open(c.root / 'caddy.log', 'wb') as log:
        proc = subprocess.Popen([str(c.suite.caddy), 'run', '--adapter', 'caddyfile', '--config', str(c.config)], env=env, stdout=log, stderr=log)

    def ask(credentials=None):
        argv = ['/usr/bin/curl', '-ks', '--noproxy', '*', '-o', '/dev/stdout', '-w', '\n%{http_code}', '--max-time', '10', '--resolve', f'alpha.test:{https}:127.0.0.1']
        if credentials:
            argv += ['-H', 'Authorization: Basic ' + base64.b64encode(credentials.encode()).decode()]
        return subprocess.run([*argv, f'https://alpha.test:{https}/'], capture_output=True, text=True, env=env).stdout.rsplit('\n', 1)
    try:
        deadline = time.monotonic() + 15
        while not (c.root / 'admin.sock').exists() and time.monotonic() < deadline:
            time.sleep(.1)
        check(c.cli('add', 'alpha.test', str(server.server_port)).returncode == 0, 'add')
        while ask() != ['backend answer', '200'] and time.monotonic() < deadline:
            time.sleep(.2)
        check(ask() == ['backend answer', '200'], 'open site', ask())
        check(auth(c, '--user', 'me').returncode == 0, 'set')
        count = len(seen)
        check(ask() == ['', '401'] and ask('me:wrong-password') == ['', '401'] and len(seen) == count, 'must be refused', ask())
        answer = ask('me:' + PASSWORD)
        check(answer == ['backend answer', '200'], 'right password', answer)
        check(len(seen) == count + 1 and not any(k.lower() == 'authorization' for k in seen[-1]), 'password reached the backend', seen[-1])
        # Changing the backend must not open the site even for a moment.
        check(c.cli('edit', 'alpha.test', 'localhost:' + str(server.server_port)).returncode == 0 and ask()[1] == '401', 'after edit')
        check(auth(c, '--off').returncode == 0 and ask() == ['backend answer', '200'], 'open again')
    finally:
        proc.terminate()
        proc.wait(10)
        server.shutdown()


# H: undo.
NOTHING, CHANGED = '没有可以撤销的改动。', '上次改动之后，配置又有变化，不能自动撤销。'
HINT = '  改错了可以撤销：ecaddy undo\n'


def both(c):
    return c.config.read_bytes(), c.registry.read_bytes() if c.registry.exists() else None


def undo_round_trips(c):
    site(c, policy_block() + proxy(LOCAL))
    rule(c, 'on 30 waiting')
    for args, action in [(('add', 'new.test', '18085'), '添加 new.test'), (('edit', 'alpha.test', REMOTE), '把 alpha.test 的后端改为 ' + REMOTE),
                         (('rm', 'alpha.test', '-y'), '删除 alpha.test'), (('auth', 'alpha.test', '--user', 'me'), '设置 alpha.test 的访问密码')]:
        before = both(c)
        p = c.cli(*args, stdin=PASSWORD)
        check(p.returncode == 0 and both(c) != before and HINT not in p.stdout, args, p)
        record = c.state / 'undo'
        check(record.stat().st_mode & 0o777 == 0o700 and all(x.stat().st_mode & 0o777 == 0o600 for x in record.iterdir()), 'modes')
        if args[0] == 'auth':
            first = both(c)
            check(c.cli('auth', 'alpha.test', '--off').returncode == 0 and both(c) == before, 'off')
            p = c.cli('undo', '-y')
            check(p.returncode == 0 and '已撤销：取消 alpha.test 的访问密码' in p.stdout and both(c) == first, p)
            check(c.cli('auth', 'alpha.test', '--off').returncode == 0 and c.cli(*args, stdin=PASSWORD).returncode == 0, 'again')
        code, out = c.terminal(['/bin/bash', c.suite.script, 'undo'], [('确认撤销？[Y/n，回车=撤销]：', '\n')], size=(24, 100))
        check(code == 0 and '  将撤销：' + action + '（0 分钟前）\n' in out and '  ✓ 已撤销：' + action + '\n' in out, args, out)
        check(both(c) == before and not record.exists(), 'byte for byte, once', args)
        p = c.cli('undo', '-y')
        check(p.returncode == 1 and NOTHING in p.stdout and both(c) == before, p)
    # Without a registry file before the change there is none afterwards either.
    c.registry.unlink()
    before = both(c)
    check(c.cli('add', 'new.test', '18085').returncode == 0 and c.registry.exists(), 'add')
    check(c.cli('undo', '-y').returncode == 0 and both(c) == before, 'registry must be gone again')


def undo_asks_first(c):
    add_site(c)
    before = both(c)
    p = c.cli('undo')
    check(p.returncode == 2 and '-y' in p.stderr and both(c) == before, p)
    check(c.cli('undo', 'extra', '-y').returncode == 2, 'no arguments')
    for answer in ['n\n', '\x04']:
        code, out = c.terminal(['/bin/bash', c.suite.script, 'undo'], [('确认撤销？', answer)])
        check(code == 1 and '已取消' in out and both(c) == before, out)
    p = menu(c, '18\n\n0\n')
    check('✓ 已撤销：添加 alpha.test' in p.stdout and both(c) != before, p)


def undo_menu_hint(c):
    p = menu(c, '1\nalpha.test\n18080\n\n3\n1\n18081\n\n4\n1\n1\n0\n')
    check(p.stdout.count(HINT) == 3, p.stdout)
    add_site(c)
    p = menu(c, '4\n1\n2\n0\n')
    check('反向代理删除成功' in p.stdout and HINT not in p.stdout and not (c.state / 'undo').exists(), p)


def undo_refusals(c):
    site(c, proxy(LOCAL))
    record = c.state / 'undo'

    def fresh():
        c.config.write_bytes(text)
        c.registry.write_bytes(registry)
        check(c.cli('edit', 'alpha.test', '18090').returncode == 0, 'fixture')
        return both(c)
    text, registry = both(c)
    # Any later change of either file, and the background task that rewrites the certificate settings.
    for change in [lambda: c.config.write_bytes(c.config.read_bytes() + b'\n'), lambda: c.registry.write_bytes(c.registry.read_bytes() + b'\n'),
                   lambda: c.registry.unlink(), lambda: c.cli('cert', 'renew', 'alpha.test', '--days', '20')]:
        done = fresh()
        change()
        now = both(c)
        check(now != done, 'changed')
        p = c.cli('undo', '-y')
        check(p.returncode == 1 and '  ! ' + CHANGED + '\n  可以用 ecaddy caddyfile 手动改，或从备份恢复。\n' in p.stdout and both(c) == now, p)
    # A damaged record is not used.
    for damage in [lambda: (record / 'caddyfile').write_text('respond "x"\n'), lambda: (record / 'registry').write_text(''), lambda: (record / 'record').write_text(''),
                   lambda: (record / 'record').write_text((record / 'record').read_text().replace('format=1', 'format=2')),
                   lambda: (record / 'record').unlink(), lambda: (record / 'record').chmod(0o666), lambda: os.chown(record, 65534, 65534)]:
        done = fresh()
        damage()
        p = c.cli('undo', '-y')
        check(p.returncode == 1 and NOTHING in p.stdout and both(c) == done, p)
        os.chown(record, 0, 0)
    # Deleting certificates makes the last change impossible to take back completely.
    c.certificate('other.test')
    fresh()
    check(c.cli('cert', 'rm', 'other.test', '-y').returncode == 0 and not record.exists(), 'certificate removed')
    fresh()
    check(c.cli('rm', 'alpha.test', '--delete-cert', '-y').returncode == 0 and not record.exists(), 'with certificate')


def undo_failures(c):
    site(c, proxy(LOCAL))
    check(c.cli('edit', 'alpha.test', '18090').returncode == 0, 'fixture')
    record = c.state / 'undo'

    def saved():
        return {x.name: x.read_bytes() for x in record.iterdir()}
    keep, state = saved(), both(c)
    # A change that fails leaves the previous record alone; so does an undo that fails.
    c.tool('systemctl', '[ "$1" != reload ] || [ -e "$UX_ROOT/second" ] || { : > "$UX_ROOT/second"; exit 1; }\ncase "$1" in is-active) echo active;; show) echo 0;; esac')
    for args in [('edit', 'alpha.test', '18091'), ('undo', '-y')]:
        (c.root / 'second').unlink(missing_ok=True)
        p = c.cli(*args)
        check(p.returncode == 1 and '原配置和注册表已恢复' in p.stdout and saved() == keep and both(c) == state, args, p)
    # Saving fails: the change stands, the old record must not survive it.
    c.tool('sha256sum', 'exit 1')
    p = c.cli('edit', 'alpha.test', '18092')
    check(p.returncode == 0 and '这次改动没有留下撤销记录。' in p.stdout and not record.exists(), p)
    (c.root / 'bin/sha256sum').unlink()
    check(c.cli('edit', 'alpha.test', '18093').returncode == 0 and record.exists(), 'record again')
    c.tool('chmod', 'exit 1')
    p = c.cli('edit', 'alpha.test', '18094')
    check(p.returncode == 0 and '  ! 这次改动没有留下撤销记录。\n' in p.stdout and '反向代理修改成功' in p.stdout, p)
    check(not record.exists() and not list(c.state.glob('.easy-caddy-undo.*')) and '18094' in c.config.read_text(), 'no stale record')


def undo_locking(c):
    add_site(c)
    state = both(c)
    with open(str(c.config) + '.easy-caddy.lock') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        p = c.cli('undo', '-y')
        check(p.returncode == 1 and both(c) == state and (c.state / 'undo').exists(), p)
        # Two at once: both read the record while neither can commit yet.
        argv = ['/bin/bash', str(c.suite.script), 'undo', '-y']
        runs = [subprocess.Popen(argv, env=c.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) for _ in range(2)]
        time.sleep(4)
        check(all(x.poll() is None for x in runs), 'both must be waiting')
        fcntl.flock(lock, fcntl.LOCK_UN)
        outputs = [x.communicate(timeout=40)[0] for x in runs]
    check(sorted(x.returncode for x in runs) == [0, 1] and sum('已撤销' in x for x in outputs) == 1, outputs)
    check('alpha.test' not in c.config.read_text() and not (c.state / 'undo').exists(), 'undone once')


# G: backup and restore. Every refusal and every failure must leave the files exactly as they were.
BROKEN = '! 这份备份不完整或被改过，没有恢复。'
ROLLED_BACK = '! 恢复没有成功，已经退回原来的配置。'
LOCKS = ['config/Caddyfile.easy-caddy.lock', 'state/automation.lock', 'state/sync.lock']


def exact(c, *places):
    """Type, mode, owner and content of everything a restore may touch; symlinks are never followed."""
    result = {}
    for place in places or ('config', 'state', 'registry'):
        top = c.root / place
        for path in [top, *sorted(top.rglob('*'))] if not top.is_symlink() and top.is_dir() else [top]:
            if path.is_symlink() or path.exists():
                info = path.lstat()
                body = os.readlink(path) if path.is_symlink() else path.read_bytes() if path.is_file() else None
                result[str(path.relative_to(c.root))] = (info.st_mode, info.st_uid, info.st_gid, body)
    return result


def rich_state(c):
    """State with every kind of object a real server has, then a backup of it. Returns (backup, what it holds)."""
    installed_state(c)
    outside = c.root / 'outside'
    outside.mkdir()
    (outside / 'secret.pem').write_text('outside')
    config = c.root / 'config'
    (config / 'linked').symlink_to(outside)
    (config / 'dangling').symlink_to('../nowhere')
    (config / 'line\nbreak').write_text('odd name')
    (config / 'pair-a').write_text('same inode')
    os.link(config / 'pair-a', config / 'pair-b')
    key = config / 'easy-caddy-fixed/alpha.test/.pair.abc123/alpha.test.key'
    key.chmod(0o600)
    for path in [key, key.parent, key.parent.parent]:
        os.chown(path, 65534, 65534)
    (config / 'shared').mkdir()
    (config / 'shared').chmod(0o2775)
    for name in [*LOCKS, 'state/export-domains']:
        (c.root / name).chmod(0o600)
    c.config.chmod(0o644)
    c.config.write_text(c.config.read_text() + 'alpha.test {\n' + auth_block() + proxy(LOCAL) + '}\n')
    output = c.root / 'home/old.tar.gz'
    p = c.cli('backup', output)
    check(p.returncode == 0, p)
    return output, exact(c)


def change_everything(c):
    config = c.root / 'config'
    c.config.write_text(c.config.read_text().replace(LOCAL, 'http://127.0.0.1:19999') + 'later.test {\n    respond "later"\n}\n')
    c.registry.write_text('later.test -> http://127.0.0.1:19999\n')
    c.registry.chmod(0o640)
    (config / 'sites with space/hand.caddy').write_text('changed')
    (config / 'sites with space').chmod(0o711)
    (config / 'later.caddy').write_text('stays')
    (config / 'dangling').unlink()
    (config / 'dangling').mkdir()
    (config / 'dangling/inside').write_text('directory where the backup has a link')
    (config / 'line\nbreak').unlink()
    (c.root / 'config/shared').rmdir()
    (c.root / 'config/shared').write_text('file where the backup has a directory')
    (c.state / 'automation/later.test').write_text('on 30 waiting\n')
    (c.state / 'automation/alpha.test').unlink()
    (c.state / 'extra').mkdir()
    (c.state / 'extra/deep').write_text('goes')
    (c.state / 'undo').mkdir()
    (c.state / 'undo/record').write_text('old record')
    return exact(c)


def restore(c, path, *options):
    return c.cli('restore', path, *(options or ['-y']))


def restore_round_trip(c):
    output, saved = rich_state(c)
    current = change_everything(c)
    inodes = {x: (c.root / x).stat().st_ino for x in LOCKS + ['config', 'state']}
    p = restore(c, output)
    check(p.returncode == 0 and '  ✓ 已恢复 1 个反代。\n' in p.stdout, p)
    now = exact(c)
    temporary = lambda x: '/.' in x and '.pair.' not in x or '.candidate.' in x
    for name, value in saved.items():
        if not temporary(name):
            check(now.get(name) == value, name, now.get(name), value)
    # The Caddy directory keeps what the backup does not know; the script's own directory becomes the backup.
    check(now['config/later.caddy'] == current['config/later.caddy'], 'extra file in the Caddy directory')
    check({x for x in now if x.startswith('state')} == {x for x in saved if x.startswith('state') and not temporary(x)}, sorted(now))
    check(inodes == {x: (c.root / x).stat().st_ino for x in inodes}, 'locks and directories must stay in place')
    check((c.root / 'outside/secret.pem').read_text() == 'outside' and not (c.state / 'undo').exists(), 'outside, undo')
    check((c.root / 'config/pair-a').read_text() == (c.root / 'config/pair-b').read_text() == 'same inode', 'hard links')
    check(order(c)[-1] == 'systemctl enable --now easy-caddy-cert-sync.timer' and 'systemctl reload caddy' in order(c), order(c))
    # The automatic backup holds what was replaced and can be restored as well.
    automatic = [x for x in backups(c) if x.name.startswith('easy-caddy-backup-')]
    check(len(automatic) == 1 and len(backups(c)) == 2 and str(automatic[0]) in p.stdout, backups(c))
    # There "dangling" was a directory; following the link that is there now could write somewhere else.
    p = restore(c, automatic[0])
    check(p.returncode == 1 and 'config/dangling 是链接，和备份里的不一样，没有恢复。' in p.stdout and exact(c) == now, p)
    (c.root / 'config/dangling').unlink()
    p = restore(c, automatic[0])
    check(p.returncode == 0, p)
    again = exact(c)
    for name in ['config/Caddyfile', 'registry', 'state/automation/later.test', 'config/dangling/inside', 'config/shared', 'state/extra/deep']:
        check(again[name] == current[name], name, again.get(name))
    check('state/automation/alpha.test' not in again, 'extra setting must go')


def repack(source, target, change=lambda members: members, manifest=None, owner=None):
    """Rewrite a backup; members are [TarInfo, data] and the checksums are recomputed unless manifest is given."""
    with tarfile.open(source) as archive:
        members = [[x, archive.extractfile(x).read() if x.isfile() else b''] for x in archive.getmembers()]
    head = b''.join(members[0][1].splitlines(True)[:3])
    members = change(members)
    files = sorted((x.name.encode(), d) for x, d in members if x.isfile() and x.name != 'MANIFEST')
    body = head + b''.join(hashlib.sha256(d).hexdigest().encode() + b'  ' + n + b'\n' for n, d in files if b'\n' not in n)
    with tarfile.open(target, 'w:gz') as archive:
        for info, data in members:
            if info.name == 'MANIFEST':
                data = manifest(body) if manifest else body
            info.pax_headers = {}
            info.size = len(data) if info.isfile() else 0
            if owner:
                info.uname, info.gname, info.uid, info.gid = owner
            archive.addfile(info, io.BytesIO(data) if info.isfile() else None)


def member(name, kind=tarfile.REGTYPE, link='', data=b'x', mode=0o644):
    info = tarfile.TarInfo(name)
    info.type, info.linkname, info.mode = kind, link, mode
    return [info, data if kind == tarfile.REGTYPE else b'']


def simple_state(c):
    installed_state(c)
    output = c.root / 'home/old.tar.gz'
    check(c.cli('backup', output).returncode == 0, 'backup')
    c.registry.write_text('later.test -> http://127.0.0.1:19999\n')
    c.config.write_text(c.config.read_text() + 'later.test {\n    respond "later"\n}\n')
    return output, exact(c)


def restore_refuses(c):
    output, before = simple_state(c)
    base = str(c.root).lstrip('/')
    bad = c.root / 'home/bad.tar.gz'
    outside = c.root / 'outside'
    outside.mkdir()

    def refused(label, text=BROKEN, path=bad):
        kept = len(backups(c))
        p = restore(c, path)
        check(p.returncode == 1 and text in p.stdout, label, p)
        check(exact(c) == before and len(backups(c)) == kept and not list(outside.iterdir()), label, 'something changed')
        check(not any('reload' in x or 'enable' in x for x in order(c)), label, order(c))

    # The rewriting helper itself produces an acceptable archive, so each refusal below has its own cause.
    repack(output, bad)
    p = c.call('mkdir "$UX_ROOT/unpack"; cd "$UX_ROOT/home" && restore_unpack bad.tar.gz "$UX_ROOT/unpack"')
    check(p.returncode == 0, 'control', p)
    add = lambda *x, **y: lambda members: members + [member(*x, **y)]
    drop = lambda name: lambda members: [x for x in members if x[0].name != base + '/' + name]

    def content(members):
        return [[i, d + b'!' if i.name.endswith('hand.caddy') else d] for i, d in members]

    def replaced(name, kind, link=''):
        return lambda members: [member(i.name, kind, link) if i.name == base + '/' + name else [i, d] for i, d in members]

    for label, change in {
            'absolute path': add('/' + base + '/config/x'), 'absolute outside': add(str(outside / 'x')),
            'dot dot': add(base + '/config/../outside/x'), 'leading dot dot': add('../x'), 'dot': add(base + '/config/./x'),
            'elsewhere': add(base + '/outside/x'), 'sibling prefix': add(base + '/config-other', tarfile.DIRTYPE),
            'duplicate': add(base + '/config/Caddyfile'), 'hard link': add(base + '/config/x', tarfile.LNKTYPE, base + '/config/Caddyfile'),
            'character device': add(base + '/config/x', tarfile.CHRTYPE), 'block device': add(base + '/config/x', tarfile.BLKTYPE),
            'fifo': add(base + '/config/x', tarfile.FIFOTYPE),
            'Caddyfile is a link': replaced('config/Caddyfile', tarfile.SYMTYPE, str(outside / 'x')),
            'registry is a link': replaced('registry', tarfile.SYMTYPE, str(outside / 'x')),
            'config is a link': lambda m: [x for x in m if not x[0].name.startswith(base + '/config')] + [member(base + '/config', tarfile.SYMTYPE, str(outside))],
            'state is a file': lambda m: [x for x in m if not x[0].name.startswith(base + '/state')] + [member(base + '/state')],
            'member below a link': lambda m: m + [member(base + '/config/l', tarfile.SYMTYPE, str(outside)), member(base + '/config/l/x')],
            'missing parent': add(base + '/config/none/x'), 'lock file': add(base + '/state/sync.lock'),
            'config lock': add(base + '/config/Caddyfile.easy-caddy.lock'), 'undo': add(base + '/state/undo', tarfile.DIRTYPE),
            'no Caddyfile': drop('config/Caddyfile'), 'no manifest': lambda m: m[1:]}.items():
        repack(output, bad, change)
        refused(label)
    for label, change in {'changed content': content, 'extra file': add(base + '/config/x'), 'missing file': drop('registry')}.items():
        with tarfile.open(output) as archive:
            original = archive.extractfile('MANIFEST').read()
        repack(output, bad, change, manifest=lambda body: original)
        refused(label)
    for label, change in {'no format': lambda b: b[9:], 'bad time': lambda b: b.replace(b'created_utc=', b'created_utc=$(touch x)'),
                          'format=0': lambda b: b.replace(b'format=1', b'format=0'), 'trailing line': lambda b: b + b'x\n'}.items():
        repack(output, bad, manifest=change)
        refused(label)
    for version in ['2', '10']:
        repack(output, bad, add('new-layout/x'), manifest=lambda b: b.replace(b'format=1', b'format=' + version.encode()))
        refused('newer', '! 这份备份由更新的版本生成，请先更新脚本：ecaddy update')
    data = output.read_bytes()
    for label, damaged in {'cut short': data[:len(data) // 2], 'trailing garbage': data + b'garbage', 'empty': b'', 'text': b'text'}.items():
        bad.write_bytes(damaged)
        refused(label)
    bad.write_bytes(data)
    for label, change in {'group writable': lambda: bad.chmod(0o620), 'world writable': lambda: bad.chmod(0o602),
                          'other owner': lambda: (bad.chmod(0o600), os.chown(bad, 65534, 65534))}.items():
        change()
        refused(label)
    bad.unlink()
    refused('nothing there', '! 找不到备份文件：' + str(bad))
    bad.symlink_to(output)
    refused('link to a good backup')
    bad.unlink()
    refused('directory', path=c.root / 'home')
    (c.root / 'bin/caddy').unlink()
    refused('no Caddy', '! 请先安装 Caddy：ecaddy install', output)


def restore_live_links(c):
    output, _ = simple_state(c)
    elsewhere = c.root / 'elsewhere'
    for name in ['config/sites with space', 'config/Caddyfile', 'registry']:
        (c.root / name).rename(elsewhere)
        (c.root / name).symlink_to(elsewhere)
        before, there = exact(c), elsewhere.lstat().st_ino
        p = restore(c, output)
        check(p.returncode == 1 and f'! 现在的 {c.root / name} 是链接，和备份里的不一样，没有恢复。' in p.stdout, p)
        check(exact(c) == before and elsewhere.lstat().st_ino == there and backups(c) == [output], name)
        (c.root / name).unlink()
        elsewhere.rename(c.root / name)


def restore_owner_names(c):
    output, _ = simple_state(c)
    target = c.root / 'home/names.tar.gz'
    for owner, wanted in [(('nobody', 'nogroup', 12345, 12346), (65534, 65534)), (('no-such-user', 'no-such-group', 12345, 12346), (12345, 12346))]:
        def change(members):
            for info, _ in members:
                if info.name.endswith('alpha.test.key'):
                    info.uname, info.gname, info.uid, info.gid = owner
            return members
        repack(output, target, change)
        p = restore(c, target)
        info = (c.root / 'config/easy-caddy-fixed/alpha.test/.pair.abc123/alpha.test.key').stat()
        check(p.returncode == 0 and (info.st_uid, info.st_gid) == wanted, owner, info, p)
    # Names must be in the archive in the first place.
    os.chown(c.root / 'config/Caddyfile.manual-backup.1', 65534, 65534)
    check(c.cli('backup', c.root / 'home/new.tar.gz').returncode == 0, 'backup')
    with tarfile.open(c.root / 'home/new.tar.gz') as archive:
        info = archive.getmember(str(c.root).lstrip('/') + '/config/Caddyfile.manual-backup.1')
        check((info.uname, info.gname) == ('nobody', 'nogroup'), info.uname)


def restore_failures(c):
    output, _ = rich_state(c)
    before = change_everything(c)
    # The backup's Caddyfile is well packed but wrong.
    broken = c.root / 'home/broken.tar.gz'
    name = str(c.root).lstrip('/') + '/config/Caddyfile'
    with tarfile.open(output) as archive:
        odd = [x.name for x in archive.getmembers() if '\n' in x.name]

    def wrong(members):
        return [[i, d + b'broken.test {\n    basic_auth {\n        me ' + HASH.encode() + b' extra words\n    }\n}\n' if i.name == name else d]
                for i, d in members if i.name not in odd]
    repack(output, broken, wrong)
    p = restore(c, broken)
    check(p.returncode == 1 and '备份里的配置没有通过检查' in p.stderr and ROLLED_BACK in p.stdout, p)
    check(HASH not in p.stdout + p.stderr, 'hash shown')
    check(exact(c) == before and 'systemctl reload caddy' not in order(c), 'validate', diff(before, exact(c)))
    # Reload refused: the old files come back first, then they are loaded again.
    c.tool('systemctl', 'case "$1" in is-active) exit 0;; reload) echo x >> "$UX_ROOT/reloads"; grep -q later.test "$CADDYFILE"; exit;; esac; exit 0')
    p = restore(c, output)
    check(p.returncode == 1 and ROLLED_BACK in p.stdout and 'ecaddy restart' not in p.stdout, p)
    check(exact(c) == before and (c.root / 'reloads').read_text() == 'x\nx\n', 'reload', diff(before, exact(c)))
    c.tool('systemctl', 'case "$1" in reload) exit 1;; esac; exit 0')
    p = restore(c, output)
    check(p.returncode == 1 and 'Caddy 没能重新加载原来的配置，请运行：ecaddy restart' in p.stdout and exact(c) == before, p)
    c.tool('systemctl', 'exit 0')
    # Any single step may fail; what was done so far is undone.
    for tool in ['mv', 'chmod', 'chown', 'mkdir', 'rm']:
        for number in [1, 2, 4, 9]:
            count = c.root / 'count'
            count.unlink(missing_ok=True)
            c.tool(tool, 'case "$*" in *"$UX_ROOT/config"*|*"$UX_ROOT/state"*|*"$UX_ROOT/registry"*)\n case "$*" in *home/.easy-caddy-restore*/saved*) ;; *)\n'
                   f'  echo x >> "$UX_ROOT/count"; [ "$(wc -l < "$UX_ROOT/count")" != {number} ] || exit 1;; esac;; esac\nexec /usr/bin/{tool} "$@"')
            p = restore(c, output)
            (c.root / 'bin' / tool).unlink()
            if len(count.read_text().splitlines()) < number:
                check(p.returncode == 0 and tool in ('mkdir', 'rm', 'chown', 'chmod'), tool, number, p)
                check(exact(c) != before, 'restored')
                rich_reset(c, before)
                continue
            check(p.returncode == 1 and exact(c) == before, tool, number, p, diff(before, exact(c)))
    left = [x for x in backups(c) if x.name.startswith('.')]
    check(not left and not list((c.root / 'config').rglob('.easy-caddy-restore*')), left)


def diff(before, after):
    return {x: (before.get(x), after.get(x)) for x in {*before, *after} if before.get(x) != after.get(x)}


def rich_reset(c, state):
    """Put back a state recorded by exact()."""
    for place in ['config', 'state', 'registry']:
        subprocess.run(['rm', '-rf', '--', str(c.root / place)], check=True)
    for name, (mode, uid, gid, body) in state.items():
        path = c.root / name
        if isinstance(body, str):
            path.symlink_to(body)
        elif body is None:
            path.mkdir()
        else:
            path.write_bytes(body)
        os.lchown(path, uid, gid)
        if not isinstance(body, str):
            path.chmod(mode & 0o7777)
    check(exact(c) == state, 'reset')


def restore_interrupted(c):
    output, _ = rich_state(c)
    before = change_everything(c)
    # A signal right after any replacement.
    for number, name in [(1, 'INT'), (3, 'TERM'), (6, 'HUP'), (8, 'INT')]:
        (c.root / 'count').unlink(missing_ok=True)
        c.tool('mv', '/usr/bin/mv "$@" || exit 1\ncase "$*" in *.easy-caddy-restore.*)\n echo x >> "$UX_ROOT/count"\n'
               f' [ "$(wc -l < "$UX_ROOT/count")" != {number} ] || kill -{name} "$PPID";; esac')
        p = restore(c, output)
        check(p.returncode == 128 + getattr(signal, 'SIG' + name) and ROLLED_BACK in p.stdout, number, name, p)
        check(len((c.root / 'count').read_text().splitlines()) > number, 'nothing was put back')
        check(exact(c) == before, number, name, diff(before, exact(c)))
    (c.root / 'bin/mv').unlink()
    # Ctrl-C reaches the whole process group, here while everything is swapped and being checked.
    real = os.path.realpath(c.root / 'bin/caddy')
    (c.root / 'bin/caddy').unlink()
    c.tool('caddy', 'case "$*" in validate*"$CADDYFILE") : > "$UX_ROOT/paused"; sleep 30;; esac\nexec ' + real + ' "$@"')
    run = subprocess.Popen(['/bin/bash', str(c.suite.script), 'restore', str(output), '-y'], env=c.env, start_new_session=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    deadline = time.monotonic() + 30
    while not (c.root / 'paused').exists():
        check(run.poll() is None and time.monotonic() < deadline, 'never paused')
        time.sleep(.05)
    check(exact(c)['registry'] != before['registry'], 'must be in the middle')
    # Meanwhile nobody else can take any of the three locks.
    for name in LOCKS:
        with open(c.root / name) as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                check(False, 'lock was free', name)
            except BlockingIOError:
                pass
    os.killpg(run.pid, signal.SIGINT)
    text = run.communicate(timeout=30)[0]
    check(run.returncode == 130 and ROLLED_BACK in text and exact(c) == before, text, diff(before, exact(c)))
    check(not [x for x in backups(c) if x.name.startswith('.')], backups(c))


def restore_rollback_fails(c):
    output, before = simple_state(c)
    (c.root / 'bin/systemctl').unlink()
    c.tool('systemctl', '[ "$1" != reload ] || { : > "$UX_ROOT/failing"; exit 1; }\nexit 0')
    c.tool('mv', 'if [ -e "$UX_ROOT/failing" ]; then case "$*" in *"$UX_ROOT/registry") exit 1;; esac; fi\nexec /usr/bin/mv "$@"')
    p = restore(c, output)
    found = re.search(r'原来的文件也没能全部放回。原件在：(\S+)\n', p.stdout)
    check(p.returncode == 1 and found and ROLLED_BACK not in p.stdout, p)
    check(Path(found[1] + str(c.registry)).read_bytes() == before['registry'][3], 'the original must be where it says')
    check(exact(c)['config/Caddyfile'] == before['config/Caddyfile'], 'the rest still goes back')


def restore_locks(c):
    output, before = simple_state(c)
    c.tool('flock', 'a=()\nfor x in "$@"; do [ "$x" != 20 ] || x=1; a+=("$x"); done\nexec /usr/bin/flock "${a[@]}"')
    for name in LOCKS:
        with open(c.root / name) as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            p = restore(c, output)
            check(p.returncode == 1 and '错误：' in p.stderr and exact(c) == before and backups(c) == [output], name, p)
    # The order is fixed: whoever holds the first lock keeps restore away from the others.
    with open(c.root / LOCKS[1]) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        run = subprocess.Popen(['/bin/bash', str(c.suite.script), 'restore', str(output), '-y'], env=c.env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        while run.poll() is None:
            for name in [LOCKS[0], LOCKS[2]]:
                with open(c.root / name) as other:
                    fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
            time.sleep(.05)
    (c.root / 'bin/flock').unlink()
    # A failing automatic backup stops everything.
    c.tool('sha256sum', 'case "$PWD" in *.easy-caddy-backup.*) exit 1;; esac\nexec /usr/bin/sha256sum "$@"')
    p = restore(c, output)
    check(p.returncode == 1 and '! 现在的配置没有备份成功，没有恢复。' in p.stdout and exact(c) == before and backups(c) == [output], p)


def restore_prompts(c):
    output, before = simple_state(c)
    p = restore(c, output, '--')
    check(p.returncode == 2 and '-y' in p.stderr and exact(c) == before, p)
    argv = ['/bin/bash', c.suite.script, 'restore', output]
    for answer in ['\n', 'n\n', '\x04']:
        code, out = c.terminal(argv, [('确认恢复？[y/N]：', answer)], size=(40, 200))
        check(code == 1 and '已取消' in out and exact(c) == before and backups(c) == [output], out)
    check(re.search(r'  备份时间：\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\n  反代：1 个\n  ! 会替换现在的 Caddyfile、反代登记、续签和复制设置\n'
                    r'  现在的配置会先备份到 ' + re.escape(str(c.root / 'home')) + r'/easy-caddy-backup-\d{8}-\d{6}\.tar\.gz\n', out), out)
    code, out = c.terminal(argv, [('确认恢复？[y/N]：', 'y\n')], size=(40, 44))
    check(code == 0 and '✓ 已恢复 1 个反代。' in out and '没有证书的域名会自动重新申请' in out and exact(c) != before, out)
    check('Caddy 没有在运行' not in out, out)
    # Stopped Caddy stays stopped.
    (c.root / 'active-caddy').unlink()
    (c.root / 'order.trace').unlink()
    p = restore(c, output)
    check(p.returncode == 0 and '  Caddy 没有在运行，启动后生效：ecaddy restart\n' in p.stdout, p)
    check(not any(x.split()[1] in ('start', 'restart', 'reload') for x in order(c)), order(c))
    # The background job is separate: its failure neither undoes the restore nor hides it.
    c.tool('systemctl', 'case "$*" in *enable*) exit 1;; esac; exit 0')
    p = restore(c, output)
    check(p.returncode == 0 and '✓ 已恢复 1 个反代。' in p.stdout and '后台证书任务没有装好，可以重试：ecaddy cert copy alpha.test' in p.stdout, p)


def backup_menu(c):
    installed_state(c)
    p = menu(c, '17\n1\n2\n\n0\n0\n')
    made = backups(c)
    check(len(made) == 1 and '  ✓ 已备份：' + str(made[0]) + '\n  不含证书；备份里可能有密码或私钥，不要发给别人。\n' in p.stdout, p)
    check(re.search(r'\n    1  立即备份\n    2  从备份恢复\n    0  返回\n', p.stdout) and '    1  ' + made[0].name + '\n' in p.stdout, p)
    # Newest first, ten at most, other files not offered.
    for number in range(12):
        path = c.root / f'home/easy-caddy-backup-20250101-0000{number:02d}.tar.gz'
        path.write_bytes(made[0].read_bytes())
        path.chmod(0o600)
        os.utime(path, (1000 + number, 1000 + number))
    (c.root / 'home/other.tar.gz').write_text('x')
    c.registry.write_text('later.test -> http://127.0.0.1:19999\n')
    p = menu(c, '17\n2\n99\n0\n0\n')
    listed = re.findall(r'\n +(\d+)  (easy-caddy-backup-\S+)', p.stdout)
    check(listed == [(str(i + 1), x) for i, x in enumerate([made[0].name] + [f'easy-caddy-backup-20250101-0000{n:02d}.tar.gz' for n in range(11, 2, -1)])], listed)
    check('没有编号 99' in p.stdout and 'later.test' in c.registry.read_text(), p)
    p = menu(c, '17\n2\n1\ny\n0\n0\n')
    check('✓ 已恢复 1 个反代。' in p.stdout and c.registry.read_text().startswith('alpha.test'), p)
    c.registry.write_text('later.test -> http://127.0.0.1:19999\n')
    p = menu(c, '17\n2\n' + str(made[0]) + '\ny\n0\n0\n')
    check('✓ 已恢复 1 个反代。' in p.stdout and c.registry.read_text().startswith('alpha.test'), p)


def backup_command(c):
    installed_state(c)
    p = c.cli('backup')
    check(p.returncode == 0 and re.fullmatch(r'easy-caddy-backup-\d{8}-\d{6}\.tar\.gz', backups(c)[0].name), p)
    check(backups(c)[0].stat().st_mode & 0o777 == 0o600, 'mode')
    first = backups(c)[0].read_bytes()
    p = c.execute(['/bin/bash', '-c', 'cd "$UX_ROOT/home" && exec /bin/bash "$1" backup mine.tar.gz', '_', c.suite.script])
    check(p.returncode == 0 and '✓ 已备份：' + str(c.root / 'home/mine.tar.gz') in p.stdout, p)
    for args, code in [((c.root / 'home/mine.tar.gz',), 1), ((c.root / 'none/x.tar.gz',), 1), (('a', 'b'), 2)]:
        p = c.cli('backup', *args)
        check(p.returncode == code and p.stderr.startswith('错误：') and '✓' not in p.stdout and len(backups(c)) == 2, args, p)
    check(backups(c)[0].read_bytes() == first, 'untouched')
    c.config.unlink()
    p = c.cli('backup')
    check(p.returncode == 1 and '没有找到可以备份的 Caddyfile' in p.stderr and len(backups(c)) == 2, p)


def uninstall_then_restore(c):
    output, saved = rich_state(c)
    output.unlink()
    p = c.call('remove_caddy', 'yes\n')
    check(p.returncode == 0 and len(backups(c)) == 1, p)
    backup = backups(c)[0]
    check('\n  重装后可以恢复：ecaddy restore ' + str(backup) + '\n' in p.stdout, p)
    check(not (c.root / 'config').exists() and not c.registry.exists() and not (c.root / 'worker/easyCaddy.sh').exists(), 'uninstalled')
    p = restore(c, backup)
    check(p.returncode == 1 and '请先安装 Caddy：ecaddy install' in p.stdout and not (c.root / 'config').exists(), p)
    (c.root / 'bin/caddy').symlink_to(c.suite.caddy)
    p = restore(c, backup)
    check(p.returncode == 0 and '✓ 已恢复 1 个反代。' in p.stdout, p)
    now = exact(c)
    for name, value in saved.items():
        if name not in LOCKS and not ('/.' in name and '.pair.' not in name or '.candidate.' in name):
            check(now.get(name) == value, name, now.get(name), value)
    check((c.root / 'worker/easyCaddy.sh').read_bytes() == c.suite.script.read_bytes() and
          'systemctl enable --now easy-caddy-cert-sync.timer' in order(c), 'background job')


CASES = [('i1-delete-when-site-is-gone', delete_missing_site),
         ('i1-edit-adds-missing-site-again', edit_missing_site),
         ('i1-complex-site-still-refused', complex_site_refused),
         ('i2-narrow-listing', narrow_listing),
         ('i2-narrow-field', narrow_field),
         ('e2-edit-replaces-only-the-directive', edit_in_place),
         ('e2-edit-refuses-changed-directives', edit_refused),
         ('e3-set-change-and-remove', auth_round_trip),
         ('e3-input-rules-and-exit-status', auth_input_rules),
         ('e3-prompts', auth_prompts),
         ('e3-interrupt-restores-echo', auth_interrupt),
         ('e3-password-never-leaves-the-shell', auth_no_leak),
         ('e3-errors-hide-the-hash', auth_errors_hide_hash),
         ('e1-directive-name-before-2.8', auth_old_directive),
         ('e1-damaged-or-handwritten-settings', auth_segment_checks),
         ('e3-shown-in-info-list-and-page', auth_shown),
         ('e2-kept-by-every-writer', auth_survives),
         ('e3-real-caddy-asks-for-password', real_caddy),
         ('h-each-action-round-trip', undo_round_trips),
         ('h-asks-first', undo_asks_first),
         ('h-menu-hint', undo_menu_hint),
         ('h-later-changes-and-damaged-records', undo_refusals),
         ('h-failures-and-records', undo_failures),
         ('h-lock-and-two-at-once', undo_locking),
         ('g-backup-command', backup_command),
         ('g-backup-menu', backup_menu),
         ('g-restore-round-trip', restore_round_trip),
         ('g-restore-refuses-bad-archives', restore_refuses),
         ('g-restore-stops-at-live-links', restore_live_links),
         ('g-restore-owners-by-name', restore_owner_names),
         ('g-restore-failures-roll-back', restore_failures),
         ('g-restore-interrupted-rolls-back', restore_interrupted),
         ('g-restore-says-where-originals-are', restore_rollback_fails),
         ('g-restore-locks', restore_locks),
         ('g-restore-prompts-and-services', restore_prompts),
         ('g-uninstall-then-restore', uninstall_then_restore)]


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
