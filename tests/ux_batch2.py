#!/usr/bin/env python3
"""Isolated Linux acceptance for access passwords, undo, restore and the health check."""
import argparse
import base64
import fcntl
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
from pathlib import Path
import pty
import re
import select
import signal
import socket
import subprocess
import sys
import termios
import threading
import time

sys.dont_write_bytecode = True
from ux_batch1 import Fixture, Suite, add_site, check, columns, menu, rule, state_110  # noqa: E402,F401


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
        check(code == 0 and '  将撤销： ' + action + '（0 分钟前）\n' in out and '  ✓ 已撤销：' + action + '\n' in out, args, out)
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
         ('h-lock-and-two-at-once', undo_locking)]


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
