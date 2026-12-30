#!/usr/bin/env python3
"""Isolated Linux acceptance for the port hint, static sites, redirects, adoption and the main menu."""
import argparse
import base64
import json
from pathlib import Path
import re
import shlex
import shutil
import socket
import ssl
import subprocess
import sys

sys.dont_write_bytecode = True
from ux_batch1 import Suite, add_site, check, columns, copying  # noqa: E402
from ux_batch2 import (HASH, LOCAL, PASSWORD, auth, auth_block, diff, doctor, exact, healthy, policy_block, proxy, restore, running_caddy,  # noqa: E402
                       served, sockets, wait)


# M: the main menu.
LABELS = {1: '添加反向代理', 2: '管理站点', 3: '更换反代后端', 4: '删除反向代理', 5: '证书管理', 6: '服务状态', 7: '重启 Caddy',
          8: '查看日志', 9: '编辑 Caddyfile', 10: '安装 Caddy', 11: '检查并安装依赖', 12: '设置日志轮转', 13: '检查并更新脚本',
          14: '卸载 Caddy', 15: '卸载依赖', 16: '体检', 17: '备份与恢复', 18: '撤销上次改动', 19: '静态网站和跳转', 0: '退出'}
GROUPS = ['站点', '证书', 'Caddy 服务', '检查与恢复', '安装与维护']
RULE = '  ' + '─' * 42
NARROW = '''  1 添加反向代理       2 管理站点
  3 更换反代后端       4 删除反向代理
 19 静态网站和跳转

  5 证书管理

  6 服务状态           7 重启 Caddy
  8 查看日志           9 编辑 Caddyfile

 16 体检              17 备份与恢复
 18 撤销上次改动

 10 安装 Caddy        11 检查并安装依赖
 12 设置日志轮转      13 检查并更新脚本
 14 卸载 Caddy        15 卸载依赖

  0 退出
'''


def numbered(text):
    """Every number with the text after it, whether there are one or two on a line."""
    return {int(n): label.strip() for n, label in re.findall(r'(?m)(?:^|(?<=  )) *(\d{1,2}) {1,2}(\S.*?)(?=   *\d{1,2} \S|  |$)', text)}


def main_menu(c, width):
    code, text = c.terminal(['/bin/bash', c.suite.script], [('请选择：', '0\n')], size=(50, width))
    check(code == 0, text)
    return text.split('  › 请选择')[0]


def narrow_home(c):
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    c.env['ECADDY_BIN'] = str(c.root / 'bin/caddy')
    text = main_menu(c, 44)
    head, _, body = text.partition(RULE + '\n')
    check(body == NARROW + '\n', body)
    version = re.search(r"SCRIPT_VERSION='(.+)'", c.suite.script.read_text())[1]
    check(head.lstrip('\n') == f'  Caddy ● 运行中   反代 1   脚本版本：{version}\n', head)
    # A copy that is not ready yet is still reported.
    copying(c, 'alpha.test')
    check('证书副本：0/1' in main_menu(c, 44).partition(RULE)[0], 'certificate summary')


def home_widths(c):
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    for width in [20, 44, 59, 60, 80]:
        text = main_menu(c, width)
        if width >= 44:
            check(all(columns(x) <= width for x in text.split('\n')), width, text)
        check(numbered(text) == LABELS, width, numbered(text))
        groups = [x.strip() for x in text.split('\n') if x.strip() in GROUPS]
        check(groups == (GROUPS if width >= 60 else []), width, groups)
        check(('只检查，不改动' in text) == (width >= 60) and ('一键部署与管理' in text) == (width >= 60), width, text)
        check(re.search(r'(?s)16 .*18 .*10 ', text), 'checks come before installation', text)


def home_piped(c):
    # Not a terminal: one column with descriptions, whatever COLUMNS says.
    for value in ['', '44']:
        c.env['COLUMNS'] = value
        p = c.execute(['/bin/bash', c.suite.script], '0\n')
        check(p.returncode == 0 and re.search(r'(?m)^ +1  添加反向代理', p.stdout) and re.search(r'(?m)^ +2  管理站点', p.stdout), p)
        check([x.strip() for x in p.stdout.split('\n') if x.strip() in GROUPS] == GROUPS, p.stdout)


def home_numbers(c):
    # The numbers still open the same pages in the narrow layout.
    for number, title in [(7, '重启 Caddy'), (16, '体检'), (18, '撤销上次改动')]:
        code, text = c.terminal(['/bin/bash', c.suite.script], [('请选择：', f'{number}\n'), ('按回车返回', '\n'), ('请选择：', '0\n')], size=(50, 44))
        check(code == 0 and f'\n  {title}\n  ───' in text, number, text)


# J: ports that are in use on this server.
HINT = '  这台服务器上正在使用的端口：\n'
ASK = '后端地址：'


def hint(c, size=(40, 80)):
    code, text = c.terminal_call('ui_measure; proxy_port_hint; echo END', size=size)
    check(code == 0 and text.endswith('END\n'), text)
    return text[:-4]


def fake_ss(c):
    c.tool('ss', 'echo "$*" >> "$UX_ROOT/ss.trace"; cat -- "$UX_ROOT/sockets"')


def port_list(c):
    fake_ss(c)
    sockets(c, ('0.0.0.0:8080', 'docker-proxy'), ('*:8080', 'docker-proxy'), ('127.0.0.1:3000', 'node'), ('*:9000', ''), ('[::ffff:127.0.0.1]:5000', 'java'),
            ('[::ffff:0.0.0.0]:5001', 'mapped'), ('[::]:6001', 'six'), ('127.0.0.2:6002', 'other'), ('[::ffff:127.0.0.2]:6003', 'other'), ('127.0.0.10:6004', 'other'),
            ('127.0.0.53%lo:53', 'systemd-resolve'), ('127.0.0.1%lo:7000', 'local'), ('0.0.0.0:22', 'sshd'), ('*:443', 'caddy'), ('127.0.0.1:2019', 'caddy'),
            ('[::1]:6000', 'six'), ('192.0.2.7:7100', 'card'), ('127.0.0.1:10000', 'last'))
    check(hint(c) == HINT + '     3000  node\n     5000  java\n     5001  mapped\n     7000  local\n     8080  Docker 容器\n     9000\n    10000  last\n\n'.rstrip('\n') + '\n', hint(c))
    check(set((c.root / 'ss.trace').read_text().splitlines()) == {'-Hltnp'}, 'command')
    # The same port twice: the name that can be read wins. A socket shared with sshd is not a backend.
    sockets(c, ('0.0.0.0:3000', ''), ('*:3000', 'node'))
    (c.root / 'sockets').open('a').write('LISTEN 0 4096 *:22 *:* users:(("systemd",pid=1,fd=99),("sshd",pid=9,fd=3))\n')
    check(hint(c) == HINT + '     3000  node\n', hint(c))


def port_limits(c):
    fake_ss(c)
    ports = list(range(4000, 4012))
    sockets(c, *[(f'127.0.0.1:{x}', 'app') for x in reversed(ports)])
    text = hint(c)
    check(text == HINT + ''.join(f'     {x}  app\n' for x in ports), text)
    sockets(c, *[(f'127.0.0.1:{x}', 'app') for x in reversed(ports + [4012, 4013, 4014])])
    text = hint(c)
    check(text == HINT + ''.join(f'     {x}  app\n' for x in ports) + '  还有 3 个没有列出。\n', text)
    # Program names come from outside.
    sockets(c, ('127.0.0.1:3000', '\x1b[31mred\x07'), ('127.0.0.1:3001', '名' * 15), ('127.0.0.1:3002', 'x' * 40), ('127.0.0.1:3003', '%s$(id)'))
    code, text = c.terminal_call('proxy_port_hint', size=(24, 44))
    raw = sorted(c.root.glob('step-*.terminal'))[-1].read_bytes()
    check(code == 0 and b'\x07' not in raw and b'\x1b[31m' not in raw, raw)
    check(text == HINT + '     3000  [31mred\n     3001  ' + '名' * 10 + '\n     3002  ' + 'x' * 20 + '\n     3003  %s$(id)\n', text)


def port_silent(c):
    fake_ss(c)
    for entries in [(), (('*:443', 'caddy'), ('0.0.0.0:53', 'dns'))]:
        sockets(c, *entries)
        check(hint(c) == '', entries, hint(c))
    sockets(c, ('127.0.0.1:3000', 'node'))
    check(c.call('proxy_port_hint').stdout == '', 'not a terminal')
    for body in ['exit 1', 'cat -- "$UX_ROOT/sockets"; exit 1', 'sleep 20']:
        c.tool('ss', body)
        check(hint(c) == '', body)
    (c.root / 'bin/ss').unlink()
    check(c.terminal_call('command() { [ "$2" != ss ] && builtin command "$@"; }; ss() { return 127; }; proxy_port_hint')[1] == '', 'no ss')


def port_places(c):
    fake_ss(c)
    sockets(c, ('127.0.0.1:3000', 'node'))
    steps = [('你的域名：', 'alpha.test\n'), (ASK, '\n'), (ASK, '18080\n'), ('回车添加，输入 n 取消：', 'n\n')]
    code, text = c.terminal_call('ui_measure; proxy_wizard any', steps, size=(50, 80))
    check('没写协议时默认使用 HTTP。\n' + HINT + '     3000  node\n  › ' + ASK in text and text.count(HINT) == 1, text)
    # An empty answer is still refused: nothing is filled in.
    check('后端地址不能为空' in text and not c.registry.read_text(), text)
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    code, text = c.terminal_call('ui_measure; proxy_edit_domain alpha.test', [(ASK, '18081\n'), ('回车修改，输入 n 取消：', 'n\n')], size=(50, 80))
    check('没写协议时默认使用 HTTP。\n' + HINT + '     3000  node\n  › ' + ASK in text, text)


# N: "caddy fmt" and Windows line ends must not hide the generated certificate section.
def fmt(c):
    subprocess.run([str(c.suite.caddy), 'fmt', '--overwrite', str(c.config)], check=True, capture_output=True, timeout=20)
    check(b'\n\t# easy-caddy-certificate-policy-begin ' in c.config.read_bytes(), 'caddy fmt uses tabs')


def crlf(c):
    c.config.write_bytes(c.config.read_bytes().replace(b'\r\n', b'\n').replace(b'\n', b'\r\n'))


def adapts(c):
    p = subprocess.run([str(c.suite.caddy), 'adapt', '--adapter', 'caddyfile', '--config', str(c.config)], capture_output=True, text=True, timeout=20)
    check(p.returncode == 0, p, c.config.read_text())


def sections(c, domain='alpha.test'):
    """The certificate sections in the file: exactly one complete pair is right."""
    lines = [x.strip() for x in c.config.read_text().split('\n')]
    marks = [x.split()[1] for x in lines if x.startswith('# easy-caddy-certificate-policy-') and x.endswith(' ' + domain)]
    check(marks == ['easy-caddy-certificate-policy-begin', 'easy-caddy-certificate-policy-end'], marks, c.config.read_text())
    first = lines.index('# easy-caddy-certificate-policy-begin ' + domain)
    return '\n'.join(lines[first + 1:lines.index('# easy-caddy-certificate-policy-end ' + domain)])


def reformatted_renewal(c, change):
    c.certificate('alpha.test')
    add_site(c)
    check(c.cli('cert', 'renew', 'alpha.test', '--days', '30').returncode == 0, 'fixture')
    ratio = sections(c)
    for options, wanted in [(['--days', '20'], 'renewal_window_ratio'), (['--off'], 'easy-caddy-fixed'), (['--days', '20'], 'renewal_window_ratio')]:
        change(c)
        p = c.cli('cert', 'renew', 'alpha.test', *options)
        check(p.returncode == 0 and '手工 TLS' not in p.stdout + p.stderr, options, p)
        check(wanted in sections(c) and sections(c) != ratio and 'reverse_proxy http://127.0.0.1:18080' in c.config.read_text(), options, c.config.read_text())
        adapts(c)
    # The background job settles after rewriting the section once.
    change(c)
    for _ in range(2):
        check(c.cli('--certificate-maintenance').returncode == 0, 'maintenance')
    settled = c.config.read_bytes()
    check(c.cli('--certificate-maintenance').returncode == 0 and c.config.read_bytes() == settled, 'must not rewrite every minute')
    sections(c)


def reformatted_delete(c, change):
    c.certificate('alpha.test')
    add_site(c)
    check(c.cli('cert', 'renew', 'alpha.test', '--days', '30').returncode == 0, 'fixture')
    change(c)
    p = c.cli('rm', 'alpha.test', '--keep-cert', '-y')
    text = c.config.read_text()
    check(p.returncode == 0 and not c.registry.read_text() and 'reverse_proxy' not in text and 'managed for certificate issuance' in text, p, text)
    check('renewal_window_ratio' in sections(c), text)
    adapts(c)


def reformatted_placeholder(c, change):
    c.certificate('alpha.test')
    check(c.cli('cert', 'add', 'alpha.test').returncode == 0, 'fixture')
    change(c)
    p = c.call('certificate_placeholder_domains')
    check(p.stdout == 'alpha.test\n', p)
    p = c.cli('add', 'alpha.test', '18080')
    text = c.config.read_text()
    check(p.returncode == 0 and '已沿用之前为 alpha.test 单独申请的证书和续签设置' in p.stdout, p)
    check('managed for certificate issuance' not in text and 'reverse_proxy http://127.0.0.1:18080' in text and 'renewal_window_ratio' in sections(c), text)
    adapts(c)
    # Removing only the certificate works for a reformatted placeholder as well.
    check(c.cli('cert', 'add', 'beta.test').returncode == 0, 'fixture')
    change(c)
    p = c.cli('cert', 'rm', 'beta.test', '-y')
    check(p.returncode == 0 and 'beta.test' not in c.config.read_text(), p)


def reformatted(callback):
    def run(c):
        empty = c.config.read_bytes()
        for change in [fmt, crlf]:
            c.config.write_bytes(empty)
            c.registry.write_text('')
            for path in (c.state / 'automation').glob('*'):
                path.unlink()
            callback(c, change)
    return run


def incomplete_sections(c):
    """Looser spacing must not mean looser rules."""
    c.certificate('alpha.test')
    add_site(c)
    check(c.cli('cert', 'renew', 'alpha.test', '--days', '30').returncode == 0, 'fixture')
    fmt(c)
    good = c.config.read_text()
    begin, end = ('\t# easy-caddy-certificate-policy-' + x + ' alpha.test\n' for x in ['begin', 'end'])
    manual = '手工 TLS 或 import'
    for old, new, reason in [(begin, begin + begin, '标记不完整'), (end, end + begin + end, '标记不完整'), (end, '', '标记不完整'), (begin, '', '标记不完整'),
                             (begin, begin.replace('test\n', 'test x\n'), '标记不完整'), (begin, begin.replace('test\n', 'test2\n'), '标记不完整'),
                             (end, end + '\ttls internal\n', manual), (end, end + '\timport snippet\n', manual)]:
        text = good.replace(old, new)
        check(text != good, 'fixture', old)
        for data in [text, text.replace('\n', '\r\n')]:
            c.config.write_bytes(data.encode())
            p = c.cli('cert', 'renew', 'alpha.test', '--days', '20')
            check(p.returncode != 0 and reason in p.stdout + p.stderr and c.config.read_bytes() == data.encode(), new, p)
            if reason != manual:
                p = c.cli('rm', 'alpha.test', '--keep-cert', '-y')
                check(p.returncode != 0 and c.config.read_bytes() == data.encode(), new, p)


# K: static sites and redirects live in the Caddyfile only; the registry keeps listing proxies.
def static(path, domain='alpha.test'):
    return (f'    # easy-caddy-site-begin {domain} static\n    root * "{path}"\n    @easy_caddy_hidden {{\n        path */.*\n'
            f'        not path /.well-known/*\n    }}\n    error @easy_caddy_hidden 404\n    file_server\n    # easy-caddy-site-end {domain}\n')


def redirect(url, domain='alpha.test'):
    return f'    # easy-caddy-site-begin {domain} redirect\n    redir {url}\n    # easy-caddy-site-end {domain}\n'


def web(c, name='site'):
    """A directory with a start page. Sites under /tmp are refused, so the fixture's srv/ poses as /srv when it is resolved."""
    c.tool('realpath', '[ "$1" = -e ] || exec /usr/bin/realpath "$@"\nout=$(/usr/bin/realpath "$@") || exit 1\n'
           'case "$out" in "$UX_ROOT"/srv*) out=${out#"$UX_ROOT"};; esac\nprintf "%s\\n" "$out"')
    path = c.root / 'srv' / name
    path.mkdir(parents=True, exist_ok=True)
    (path / 'index.html').write_text('start ' + name)
    return path


def unchanged(c, before, *detail):
    check(exact(c) == before, 'nothing may change', diff(before, exact(c)), *detail)


def mixed(c):
    """One of everything: proxy, static site, redirect, certificate-only site and a handwritten one."""
    c.tool('curl', 'exit 0')
    c.registry.write_text(f'proxy.test -> {LOCAL}\n')
    c.config.write_text(c.config.read_text() + 'proxy.test {\n' + proxy(LOCAL) + '}\nstatic.test {\n' + static(web(c), 'static.test') + '}\nold.test {\n'
                        + redirect('https://new.example.com{uri}', 'old.test') + '}\nhand.test {\n    reverse_proxy 127.0.0.1:18099 127.0.0.1:18098\n}\nonly.test {\n'
                        + policy_block('only.test') + '    respond "This host is managed for certificate issuance." 404\n}\n')


# The text that is written, and reading it back.
READ = 'site_read alpha.test; printf "%s|%s|%s\\n" "$SITE_KIND" "$SITE_TARGET" "$(site_label)"'
CHANGED = '（设置被手动改过）'


def section_text(c):
    for kind, target, wanted in [('static', '/srv/a b/中文', static('/srv/a b/中文')), ('redirect', 'https://new.example.com', redirect('https://new.example.com{uri}')),
                                 ('redirect', 'http://new.example.com:8080', redirect('http://new.example.com:8080{uri}')),
                                 ('redirect', 'https://new.example.com/a/', redirect('https://new.example.com/a/')), ('redirect', 'https://new.example.com?x=1', redirect('https://new.example.com?x=1')),
                                 ('redirect', 'https://new.example.com#top', redirect('https://new.example.com#top'))]:
        p = c.call(f'site_section alpha.test {kind} {shlex.quote(target)}')
        check(p.returncode == 0 and p.stdout == wanted, target, p)
        text = 'alpha.test {\n' + wanted + '    encode gzip\n}\n'
        for change in [lambda: None, lambda: fmt_only(c), lambda: crlf(c)]:
            c.config.write_text(c.config.read_text().split('alpha.test {')[0] + text)
            change()
            p = c.call(READ)
            check(p.stdout == f'{kind}|{target}|{"静态网站" if kind == "static" else "跳转"}\n', target, p, c.config.read_text())


def fmt_only(c):
    subprocess.run([str(c.suite.caddy), 'fmt', '--overwrite', str(c.config)], check=True, capture_output=True, timeout=20)


SPACES = ['\u0085', '\u00a0', '\u1680', *map(chr, range(0x2000, 0x200b)), '\u2028', '\u2029', '\u202f', '\u205f', '\u3000', ' ', '\t']


def section_refuses(c):
    """The generator itself refuses, whoever calls it."""
    evil = ['\n    respond "x"', '\r', '}', '{', '"', '\\', '`', '{env.HOME}', '\x7f']
    for kind, base in [('static', '/srv/a'), ('redirect', 'https://new.example.com/a')]:
        for part in evil + (SPACES if kind == 'redirect' else ['\u0080', '\u0085', '\u009f']):
            p = c.call(f'site_section alpha.test {kind} {shlex.quote(base + part + "z")}')
            check(p.returncode == 1 and not p.stdout, kind, repr(part), p)
    for kind, target in [('static', 'srv/a'), ('static', ''), ('redirect', 'ftp://x'), ('redirect', 'https://'), ('redirect', 'https://:80/'), ('redirect', 'https:///x'),
                         ('redirect', 'https://user@/x'), ('redirect', '/x'), ('other', '/srv/a')]:
        p = c.call(f'site_section alpha.test {kind} {shlex.quote(target)}')
        check(p.returncode == 1 and not p.stdout, kind, target, p)
    p = c.call('site_section alpha.test static /srv/网站é\u00a0ÿ')
    check(p.returncode == 0 and 'root * "/srv/网站é\u00a0ÿ"' in p.stdout, 'ordinary letters', p)
    p = c.call('site_section "alpha.test {" static /srv/a')
    check(p.returncode == 1 and not p.stdout, p)


def section_changed(c):
    """Anything that is not exactly what the script writes is shown, never edited."""
    path = web(c)
    head = c.config.read_text()
    good = static(path)
    broken = [good.replace('    file_server\n', '    file_server browse\n'), good.replace('error @easy_caddy_hidden 404\n', 'error @easy_caddy_hidden 403\n'), good.replace('        path */.*\n', ''),
              good.replace('    # easy-caddy-site-end alpha.test\n', ''), good.replace('    # easy-caddy-site-begin alpha.test static\n', ''), good + good,
              good.replace(' static\n', ' other\n'), good.replace(' static\n', '\n'), good.replace(' static\n', ' redirect\n'), good.replace(f'"{path}"', str(path)),
              good.replace(f'"{path}"', '"{env.HOME}"'), '    handle {\n' + good + '    }\n', redirect('https://new.example.com'), redirect('https://new.example.com/a{uri}'),
              redirect('https://new.example.com{uri} 301')]
    for body in broken:
        c.config.write_text(head + 'alpha.test {\n' + body + '}\n')
        before = exact(c)
        p = c.call(READ)
        check(p.stdout.startswith('broken||') and CHANGED in p.stdout, body, p)
        check(c.call('site_domains').stdout == 'alpha.test\n', body)
        p = c.cli('info', 'alpha.test')
        check(p.returncode == 0 and CHANGED in p.stdout, p)
        for args in [('static', 'alpha.test', web(c, 'other')), ('redirect', 'alpha.test', 'https://b.example.com'), ('auth', 'alpha.test', '--user', 'me')]:
            p = c.cli(*args, stdin=PASSWORD + '\n')
            check(p.returncode == 1 and '  ! alpha.test 的设置被手动改过，脚本不敢自动改。\n  请用 ecaddy caddyfile 直接修改。\n' in p.stdout, args, p)
        unchanged(c, before, body)
    # Deleting is still possible.
    p = c.cli('rm', 'alpha.test', '-y')
    check(p.returncode == 0 and c.config.read_text() == head and '✓ 站点删除成功：https://alpha.test\n' in p.stdout, p)
    # Not a site of its own: a shared block cannot be edited or listed as intact.
    c.config.write_text(head + 'alpha.test, www.alpha.test {\n' + good + '}\n')
    check(c.call(READ).stdout.startswith('broken|'), 'shared block')
    # Markers of another name, a comment elsewhere, or no such site.
    c.config.write_text(head + '# easy-caddy-site-begin alpha.test static\nbeta.test {\n    respond "x"\n}\n')
    check(c.call(READ).stdout.startswith('none|') and not c.call('site_domains').stdout, 'comment outside a site')


# Which directories may be opened to the public.
WIDE = '这个目录范围太大，会公开不该公开的文件。请选里面具体的网站目录。'
SYSTEM = '这里是系统目录，不能公开。建议把网站文件放到 /var/www/alpha.test。'
TEMPORARY = 'Caddy 看不到 /tmp 里的文件（系统给它单独隔离了一份）。请换个目录。'


def directory_table(c):
    table = {'wide': '/ /home /home/a /var /opt /mnt /media /www', 'tmp': '/tmp /tmp/x /var/tmp /var/tmp/x/y',
             'system': '/root /root/x /etc /etc/caddy /proc /sys/x /dev /boot /run /run/x /bin /sbin /lib /lib64 /usr /usr/share /usr/share/nginx /usr/share/doc /usr/local/x '
                       '/usr/share/nginx/htmlx /var/lib /var/lib/x /var/log /var/backups /var/wwwx /var/cache /var/spool/x /www/server /www/server/x',
             'ok': '/srv /srv/x /home/a/www /home/a/b/c /var/www /var/www/x /opt/x /mnt/disk /media/x /www/site /www/serverx /usr/share/nginx/html /usr/share/nginx/html/x '
                   '/usr/share/caddy /usr/local/nginx/html /usr/local/openresty/nginx/html/x /etcetera /usrdata /variety /rooted /tmpfiles /homes /data'}
    pairs = [(path, kind) for kind, paths in table.items() for path in paths.split()]
    p = c.call('for x in ' + ' '.join(x for x, _ in pairs) + '; do printf "%s %s\\n" "$x" "$(site_directory_class "$x")"; done')
    check(p.stdout == ''.join(f'{x} {y}\n' for x, y in pairs), [x for x in p.stdout.split('\n') if x and tuple(x.split()) not in pairs])


def directory_refused(c):
    good = web(c)
    links = c.root / 'srv/links'
    links.mkdir()
    for name, target in {'etc': '/etc', 'home': '/home', 'usr': '/usr/share', 'log': '/var/log', 'dangling': '/nowhere', 'file': good / 'index.html', 'loop': links / 'loop'}.items():
        (links / name).symlink_to(target)
    before = exact(c)
    inside = str(links)
    for path, reason in [('/nowhere', '没有这个目录：/nowhere'), (good / 'index.html', f'没有这个目录：{good}/index.html'), (inside + '/dangling', f'没有这个目录：{inside}/dangling'),
                         (inside + '/file', f'没有这个目录：{inside}/file'), (inside + '/loop', f'没有这个目录：{inside}/loop'), ('/', WIDE), ('/home', WIDE), ('/home/', WIDE), ('/var', WIDE), ('/opt', WIDE), (inside + '/home', WIDE),
                         ('/etc', SYSTEM), ('/etc/', SYSTEM), ('/usr/share', SYSTEM), ('/var/lib', SYSTEM), (inside + '/etc', SYSTEM), (inside + '/usr', SYSTEM), (inside + '/log', SYSTEM), (inside + '/etc/ssl', SYSTEM),
                         ('/tmp', TEMPORARY), (c.root / 'config', TEMPORARY), ('/var/tmp', TEMPORARY), ('site', '请填完整路径，例如 /var/www/site。'), ('./site', '请填完整路径，例如 /var/www/site。'),
                         ('~other/site', '请填完整路径，例如 /var/www/site。'), ('', '请填完整路径，例如 /var/www/site。'),
                         *[(str(good) + x, '目录名里有不能用的字符：引号、大括号、反斜杠。') for x in ['\n}\nevil.test {\n    respond "x"', '"', '{env.HOME}', '}', '\\', '`', '\tx']]]:
        p = c.cli('static', 'alpha.test', path)
        check(p.returncode == 1 and '  ! ' + reason + '\n' in p.stdout and '✓' not in p.stdout, repr(path), p)
        unchanged(c, before, path)
        if '\n' not in str(path):
            p = c.call('site_wizard static', f'alpha.test\n{path}\n')
            check(p.returncode == 1 and '  ! ' + reason + '\n' in p.stdout and '请核对以下内容' not in p.stdout, repr(path), p)
            unchanged(c, before, path)


def directory_accepted(c):
    head = c.config.read_text()
    site = web(c, 'with space/中文 目录')
    (c.root / 'srv/current').symlink_to(site)
    c.env['HOME'] = str(c.root / 'srv')
    for given, written in [(str(site), site), (str(site) + '///', site), (str(c.root / 'srv/current'), c.root / 'srv/current'), ('~/current/', c.root / 'srv/current'),
                           (str(site) + '/../中文 目录/.', site), ('  ' + str(site) + ' ', site)]:
        c.config.write_text(head)
        p = c.cli('static', 'alpha.test', given)
        check(p.returncode == 0 and c.config.read_text() == head + 'alpha.test {\n' + static(written) + '}\n', given, p, c.config.read_text())
        check(f'  ✓ 静态网站已添加：https://alpha.test → {written}\n' in p.stdout and not c.registry.read_text(), p)
        adapts(c)


def directory_dots(c):
    """Caddy resolves ".." by name, the kernel follows links first. What is checked must be what Caddy opens."""
    deep = web(c, 'one/two/three')
    (c.root / 'srv/one/etc').mkdir()
    link = c.root / 'link'
    link.symlink_to(deep)
    # Through the link this is srv/one/etc; by name it is <root>/../etc... here: the directory "config" next to the link.
    (c.root / 'srv/one/two/config').mkdir()
    given = f'{link}/../config'
    check(Path(given).resolve() == c.root / 'srv/one/two/config', 'the kernel sees the harmless one')
    before = exact(c)
    p = c.cli('static', 'alpha.test', given)
    check(p.returncode == 1 and TEMPORARY in p.stdout, p)
    unchanged(c, before)
    # The same with the real /etc: enough ".." to leave through the name.
    up = '/..' * (len(c.root.parts))
    p = c.cli('static', 'alpha.test', f'{link}{up}/etc')
    check(p.returncode == 1 and SYSTEM in p.stdout, p)
    unchanged(c, before)
    # Written by name when it is fine, so both agree.
    (c.root / 'srv/link').symlink_to(deep)
    web(c, 'plain')
    p = c.cli('static', 'alpha.test', f'{c.root}/srv/link/../plain')
    check(p.returncode == 0 and static(c.root / 'srv/plain') in c.config.read_text(), p)


def open_up(c):
    """Let other users reach the fixture's directories."""
    for path in [c.suite.out, c.root, c.root / 'srv']:
        path.chmod(0o711)


def directory_permission(c):
    path = web(c)
    c.tool('systemctl', 'printf "%s\\n" "$*" >> "$UX_ROOT/service.trace"\ncase "$1" in show) case "$*" in *MainPID*) echo 0;; *User*) cat "$UX_ROOT/user";; esac;; is-active) echo active;; esac')
    user = c.root / 'user'
    refused = '  ! Caddy 没有权限读取这个目录。\n  可以把文件放到 /var/www/alpha.test，或给它读取权限。\n'
    before = exact(c)
    user.write_text('nobody\n')
    p = c.cli('static', 'alpha.test', path)     # a parent directory is closed
    check(p.returncode == 1 and refused in p.stdout, p)
    unchanged(c, before)
    open_up(c)
    for mode, code in [(0o700, 1), (0o744, 1), (0o711, 1), (0o755, 0)]:
        path.chmod(mode)
        p = c.call(f'site_directory_check {shlex.quote(str(path))} alpha.test')
        check(p.returncode == code and (refused in p.stdout) == (code == 1), oct(mode), p)
        check(path.stat().st_mode & 0o777 == mode, 'never changes permissions')
    path.chmod(0o700)
    # Runs as root, or it cannot be told: not checked.
    for text in ['', 'root\n', '0\n', 'no-such-user-here\n']:
        user.write_text(text)
        check(c.call(f'site_directory_check {shlex.quote(str(path))} alpha.test').returncode == 0, repr(text))
    user.write_text('nobody\n')
    c.tool('runuser', 'exit 1')
    check(c.call(f'site_directory_readable {shlex.quote(str(path))}').returncode == 2, 'runuser itself does not work')
    c.suite.out.chmod(0o700)


NO_INDEX = '  ! 目录里没有 index.html，打开首页会显示 404。\n'
OUTSIDE = '  ! 有链接指到了目录外，那些文件也会公开：\n'
UNFINISHED = '  ! 文件太多，没有查完有没有链接指到目录外。\n'


def directory_notes(c):
    path = web(c)
    notes = lambda: c.call(f'site_directory_notes {shlex.quote(str(path))}').stdout
    check(notes() == '', notes())
    (path / 'index.html').rename(path / 'page.html')
    (path / 'inside').symlink_to(path / 'page.html')
    (path / 'gone').symlink_to('/nowhere')
    (path / '.git').mkdir()
    (path / '.git/hidden').symlink_to('/etc')
    check(notes() == NO_INDEX, 'links inside, broken ones and hidden ones are fine', notes())
    (path / 'sub').mkdir()
    (path / 'sub/secret').symlink_to('/etc/passwd')
    (path / '.well-known').mkdir()
    (path / '.well-known/other').symlink_to('/etc')
    text = notes()
    check(text.startswith(NO_INDEX + OUTSIDE) and f'  {path}/sub/secret → /etc/passwd\n' in text and '/.well-known/other → /etc\n' in text and text.count('→') == 2, text)
    for i in range(5):
        (path / f'x{i}').symlink_to('/etc')
    check(notes().count('→') == 3, 'at most three', notes())
    # They are part of what is confirmed, and do not stop it.
    p = c.call('site_wizard static', f'alpha.test\n{path}\ny\n')
    check(p.returncode == 0 and p.stdout.index('请核对以下内容') < p.stdout.index(OUTSIDE) < p.stdout.index('回车添加，') < p.stdout.index('✓ 静态网站已添加'), p)
    # A search that does not finish says so.
    c.tool('timeout', 'case "$2" in find) printf "%s\\0" ' + shlex.quote(str(path / 'inside')) + '; exit 124;; esac; exec /usr/bin/timeout "$@"')
    check(notes() == NO_INDEX + UNFINISHED, notes())


# Where a redirect may go.
BAD_START = '网址要以 http:// 或 https:// 开头，例如 https://new.example.com'
BAD_CHARACTER = '网址里有不能用的字符：空格、引号、大括号、反斜杠。'


def redirect_targets(c):
    head = c.config.read_text()
    before = exact(c)
    inject = 'https://new.example.com\n}\nevil.test {\n    respond "x"'
    for url, reason in [('new.example.com', BAD_START), ('ftp://new.example.com', BAD_START), ('https://', BAD_START), ('https://:443', BAD_START), ('', BAD_START), ('/path', BAD_START),
                        *[('https://new.example.com/' + x + 'z', BAD_CHARACTER) for x in ['}', '{', '{env.HOME}', '"', '\\', '`', '\x01', *SPACES]], (inject, BAD_CHARACTER),
                        *[(x, '不能跳转到自己。') for x in ['https://alpha.test', 'http://ALPHA.test/x', 'https://alpha.test.:443/x', 'http://alpha.test:80', 'https://me@alpha.test/']]]:
        p = c.cli('redirect', 'alpha.test', url)
        check(p.returncode == 1 and p.stdout == '  ! ' + reason + '\n', repr(url), p)
        unchanged(c, before, url)
        if '\n' not in url:
            p = c.call('site_wizard redirect', f'alpha.test\n{url}\n')
            check(p.returncode == 1 and '  ! ' + reason + '\n' in p.stdout and '请核对以下内容' not in p.stdout, repr(url), p)
            unchanged(c, before, url)
    p = c.call('site_wizard redirect', f'alpha.test\n{inject}\n')
    check('evil' not in c.config.read_text(), p)
    for url, target, written in [('https://new.example.com', 'https://new.example.com', 'https://new.example.com{uri}'), ('HTTPS://New.example.com/', 'https://New.example.com', 'https://New.example.com{uri}'),
                                 ('http://new.example.com:81/a?b=c#d', 'http://new.example.com:81/a?b=c#d', 'http://new.example.com:81/a?b=c#d'), ('https://new.example.com//', 'https://new.example.com//', 'https://new.example.com//'),
                                 ('https://new.example.com?q', 'https://new.example.com?q', 'https://new.example.com?q'), ('https://www.alpha.test', 'https://www.alpha.test', 'https://www.alpha.test{uri}')]:
        c.config.write_text(head)
        p = c.cli('redirect', 'alpha.test', url)
        check(p.returncode == 0 and f'  ✓ 跳转已添加：https://alpha.test → {target}\n' in p.stdout, url, p)
        check(c.config.read_text() == head + 'alpha.test {\n' + redirect(written) + '}\n' and not c.registry.read_text(), url, c.config.read_text())
        adapts(c)


# The command line.
def site_commands(c):
    one, two = web(c, 'one'), web(c, 'two')
    head = c.config.read_text()
    p = c.cli('static', 'alpha.test', one)
    check(p.returncode == 0 and p.stdout.endswith('证书由 Caddy 自动申请；查看进度：ecaddy cert ls\n') and '撤销' not in p.stdout, p)
    p = c.cli('redirect', 'beta.test', 'https://new.example.com')
    check(p.returncode == 0, p)
    text = c.config.read_text()
    check(text == head + 'alpha.test {\n' + static(one) + '}\nbeta.test {\n' + redirect('https://new.example.com{uri}', 'beta.test') + '}\n', text)
    before = exact(c)
    for args, message in [(('static', 'alpha.test', one), '目录没有变化，无需修改。'), (('redirect', 'beta.test', 'https://new.example.com/'), '网址没有变化，无需修改。')]:
        p = c.cli(*args)
        check(p.returncode == 0 and p.stdout == '  ' + message + '\n', p)
        unchanged(c, before, 'no write and no undo record')
    for args, message in [(('static', 'beta.test', one), '  ! beta.test 已经是跳转。\n  要改的话，请在列表里选它。\n'), (('redirect', 'alpha.test', 'https://x.example.com'), '  ! alpha.test 已经是静态网站。\n  要改的话，请在列表里选它。\n'),
                          (('add', 'alpha.test', '18080'), '  ! alpha.test 现在是静态网站，请先删除它再添加反代。\n'), (('add', 'beta.test', '18080'), '  ! beta.test 现在是跳转，请先删除它再添加反代。\n')]:
        p = c.cli(*args)
        check(p.returncode == 1 and p.stdout == message, args, p)
        unchanged(c, before, args)
    for args, message in [(('edit', 'alpha.test', '18080'), 'alpha.test 是静态网站，请用：ecaddy static alpha.test <目录>'), (('edit', 'beta.test', '18080'), 'beta.test 是跳转，请用：ecaddy redirect beta.test <网址>')]:
        p = c.cli(*args)
        check(p.returncode == 1 and message in p.stderr, args, p)
        unchanged(c, before, args)
    p = c.cli('auth', 'beta.test', '--user', 'me', stdin=PASSWORD + '\n')
    check(p.returncode == 1 and '  ! 跳转不支持访问密码。\n' in p.stdout, p)
    unchanged(c, before)
    p = c.cli('static', 'alpha.test', two)
    check(p.returncode == 0 and p.stdout == f'  配置检查通过，Caddy 可以读取这份配置。\n  ✓ 目录已更换：https://alpha.test → {two}\n', p)
    p = c.cli('redirect', 'beta.test', 'https://other.example.com/x')
    check(p.returncode == 0 and p.stdout.endswith('  ✓ 网址已更换：https://beta.test → https://other.example.com/x\n'), p)
    check(c.config.read_text() == text.replace(str(one), str(two)).replace('https://new.example.com{uri}', 'https://other.example.com/x'), c.config.read_text())
    # A name that is a proxy already.
    c.registry.write_text(f'gamma.test -> {LOCAL}\n')
    before = exact(c)
    for args in [('static', 'gamma.test', one), ('redirect', 'gamma.test', 'https://x.example.com')]:
        p = c.cli(*args)
        check(p.returncode == 1 and p.stdout == '  ! gamma.test 已经是反向代理。要换成别的用途，请先删除反代。\n', p)
        unchanged(c, before)
    # A handwritten site stays.
    c.config.write_text(c.config.read_text() + 'hand.test {\n    respond "mine"\n}\n')
    before = exact(c)
    p = c.cli('static', 'hand.test', one)
    check(p.returncode == 1 and '已有 hand.test 的手写站点，脚本不会覆盖它' in p.stdout, p)
    unchanged(c, before)
    for args in [('static',), ('static', 'x.test'), ('redirect', 'x.test'), ('redirect', 'x.test', 'https://a.test', 'more')]:
        p = c.cli(*args)
        check(p.returncode == 2 and '需要两个参数：<你的域名> <' + ('目录' if args[0] == 'static' else '网址') + '>。' in p.stderr, p)
    p = c.cli('static', 'x.test:80', one)
    check('顺序是：ecaddy static <你的域名> <目录>' in p.stderr, p)
    for command, first in [('static', '用法：ecaddy static <你的域名> <目录>\n打开这个目录里的文件。已经添加过就更换目录。\n不显示文件列表。隐藏文件（如 .env）不公开，/.well-known/ 下除外。\n例：ecaddy static www.example.com /var/www/site\n'),
                           ('redirect', '用法：ecaddy redirect <你的域名> <网址>\n访问这个域名时跳到别的网址。已经添加过就更换网址。\n网址只写到域名时，会保留访问的路径；写了路径，就都跳到那个地址。\n例：ecaddy redirect old.example.com https://new.example.com\n')]:
        check(c.cli(command, '-h').stdout == first, command)
    check('\n静态网站和跳转：\n  static <' in c.cli('-h').stdout, 'general help')
    check('你是不是想用：ecaddy redirect' in c.cli('redirct').stderr and '你是不是想用：ecaddy static' in c.cli('statc').stderr, 'suggestion')


def site_takes_over_certificate(c):
    """A certificate-only site is reused, with its renewal settings."""
    path = web(c)
    c.certificate('alpha.test')
    check(c.cli('cert', 'add', 'alpha.test').returncode == 0, 'fixture')
    policy = sections(c)
    for args in [('static', 'alpha.test', path), ('redirect', 'alpha.test', 'https://new.example.com')]:
        saved = c.config.read_bytes()
        p = c.cli(*args)
        text = c.config.read_text()
        check(p.returncode == 0 and '添加后会直接沿用这张证书' in p.stdout and 'managed for certificate' not in text and sections(c) == policy, p, text)
        check(text.index('certificate-policy-end') < text.index('easy-caddy-site-begin'), text)
        adapts(c)
        c.config.write_bytes(saved)


def replace_keeps_everything(c):
    """Changing the target swaps one section; password, certificate and handwritten lines keep their bytes."""
    one, two = web(c, 'one'), web(c, 'two')
    head = c.config.read_text()
    extra = '    encode gzip   \n    header X-A "b c"\n\n    # mine\n    handle /api/* {\n        reverse_proxy 127.0.0.1:9\n    }\n'
    for body in [policy_block() + auth_block() + '%s' + extra, extra + '%s' + policy_block()]:
        for change in [lambda: None, lambda: fmt_only(c), lambda: crlf(c)]:
            c.config.write_text(head + 'alpha.test {\n' + body % static(one) + '}\nafter.test {\n    respond "after"\n}\n')
            change()
            saved = c.config.read_bytes()
            p = c.cli('static', 'alpha.test', two)
            check(p.returncode == 0 and c.config.read_bytes() == saved.replace(str(one).encode(), str(two).encode()), p, c.config.read_text())
            p = c.cli('undo', '-y')
            check(p.returncode == 0 and f'把 alpha.test 的目录改为 {two}' in p.stdout and c.config.read_bytes() == saved, p)
    p = c.cli('cert', 'renew', 'alpha.test', '--days', '20')
    check(p.returncode == 0 and c.call(READ).stdout.startswith('static|'), p)


def site_undo(c):
    path = web(c)
    c.registry.write_text(f'keep.test -> {LOCAL}\n')
    head = exact(c, 'config', 'registry')

    def undone(action):
        p = c.cli('undo', '-y')
        check(p.returncode == 0 and '✓ 已撤销：' + action + '\n' in p.stdout and '将撤销：' + action + '（0 分钟前）' in p.stdout, action, p)
    for args, action in [(('static', 'alpha.test', path), '添加静态网站 alpha.test'), (('redirect', 'alpha.test', 'https://new.example.com'), '添加跳转 alpha.test')]:
        check(c.cli(*args).returncode == 0, args)
        undone(action)
        check({k: v[3] for k, v in exact(c, 'config', 'registry').items() if '.backup' not in k} == {k: v[3] for k, v in head.items()} or c.config.read_bytes() == head['config/Caddyfile'][3], action)
    check(c.cli('redirect', 'alpha.test', 'https://new.example.com').returncode == 0, 'add')
    saved = c.config.read_bytes()
    check(c.cli('redirect', 'alpha.test', 'https://new.example.com/x').returncode == 0, 'change')
    undone('把 alpha.test 的跳转改为 https://new.example.com/x')
    check(c.config.read_bytes() == saved, 'exactly')
    check(c.cli('rm', 'alpha.test', '-y').returncode == 0, 'rm')
    undone('删除 alpha.test')
    check(c.config.read_bytes() == saved and c.registry.read_text() == f'keep.test -> {LOCAL}\n', 'exactly')


def site_delete(c):
    path = web(c)
    c.certificate('alpha.test')
    head = c.config.read_text()
    c.registry.write_text(f'keep.test -> {LOCAL}\n')
    check(c.cli('static', 'alpha.test', path).returncode == 0, 'add')
    saved = c.config.read_bytes()
    before = exact(c)
    p = c.cli('rm', 'alpha.test', stdin='0\n')
    check(p.returncode == 1 and f'将删除： https://alpha.test  →  {path}\n' in p.stdout and re.search('(?m)^    1  只删站点 +证书文件留着，但不再续签$', p.stdout) and '2  连证书一起删' in p.stdout and '反代' not in p.stdout, p)
    unchanged(c, before)
    p = c.cli('rm', 'alpha.test', stdin='1\n')
    check(p.returncode == 0 and '  ✓ 站点删除成功：https://alpha.test\n' in p.stdout and c.config.read_text() == head and (c.root / 'storage/certificates/fixture/alpha.test').exists(), p)
    # With renewal settings the certificate-only site stays.
    c.config.write_bytes(saved)
    check(c.cli('cert', 'renew', 'alpha.test', '--days', '30').returncode == 0, 'renew')
    p = c.cli('rm', 'alpha.test', '-y')
    check(p.returncode == 0 and '以后再添加站点时会沿用' in p.stdout and c.call('certificate_placeholder_domains').stdout == 'alpha.test\n' and 'renewal_window_ratio' in sections(c), p)
    check('easy-caddy-site' not in c.config.read_text(), c.config.read_text())
    check(c.cli('static', 'alpha.test', path).returncode == 0, 'add again')
    p = c.cli('rm', 'alpha.test', '--delete-cert', '-y')
    check(p.returncode == 0 and c.config.read_text() == head and not (c.root / 'storage/certificates/fixture/alpha.test').exists() and not (c.state / 'automation/alpha.test').exists(), p)
    check(c.registry.read_text() == f'keep.test -> {LOCAL}\n' and c.cli('undo', '-y').returncode == 1, 'the registry is not involved')


# Every place that lists domains.
def everywhere(c):
    mixed(c)
    text = c.config.read_text()
    for name in ['proxy.test', 'static.test', 'old.test', 'only.test']:
        c.certificate(name)
    known = {'proxy.test': '反代', 'static.test': '静态网站', 'old.test': '跳转', 'only.test': '仅证书（未反代）'}
    check(set(c.call('certificate_available_domains').stdout.split()) >= {'proxy.test', 'static.test', 'old.test'}, 'available')
    p = c.call('certificate_known_domains')
    check(dict(x.split('\t') for x in p.stdout.splitlines()) == known, p)
    p = c.call('certificate_remove_menu', '0\n')
    check(all(re.search(rf'(?m)^ +\d  {re.escape(k)} +{re.escape(v)}$', p.stdout) for k, v in known.items()), p.stdout)
    p = c.cli('ls')
    check(p.returncode == 0 and '脚本添加的反向代理（1 个）' in p.stdout, p)
    check('\n\n  静态网站和跳转（2 个）\n   2  https://static.test\n       静态网站  ' + str(c.root / 'srv/site') + '\n   3  https://old.test\n       跳转  https://new.example.com\n\n  只申请了证书' in p.stdout, p.stdout)
    check(p.stdout.split('手写的反代')[1].count(' - ') == 1 and '- hand.test' in p.stdout, p.stdout)
    for name, word in [('static.test', '静态网站'), ('old.test', '跳转')]:
        before = exact(c)
        p = c.cli('cert', 'rm', name, '-y')
        check(p.returncode == 1 and f'  ! {name} 还有{word}在使用这张证书。\n  只删证书，Caddy 会立即重新申请。一起删除会停用站点，手写配置也会删除，无法撤销。\n' in p.stdout, p)
        p = c.cli('cert', 'rm', name, stdin='n\n')
        check(p.returncode == 1 and '连同站点一起删除？[y/N]：' in p.stdout, p)
        unchanged(c, before)
        for command in ['info', 'cert log', 'cert renew', 'cert copy']:
            p = c.cli(*command.split(), name, *(['--days', '30'] if 'renew' in command else []))
            check('没有找到' not in p.stdout + p.stderr, command, p)
            if command == 'cert renew':
                check(p.returncode == 0 and 'renewal_window_ratio' in sections(c, name) and c.call(READ.replace('alpha.test', name)).stdout.startswith(word == '跳转' and 'redirect|' or 'static|'), p)
    c.config.write_text(text)
    p = c.cli('cert', 'rm', 'old.test', stdin='y\n')
    check(p.returncode == 0 and 'old.test' not in c.config.read_text() and not (c.root / 'storage/certificates/fixture/old.test').exists(), p)


def site_info(c):
    mixed(c)
    path = c.root / 'srv/site'
    c.certificate('static.test')
    p = c.cli('info', 'static.test')
    check(p.returncode == 0 and re.sub(r'\d+ 天', 'N 天', p.stdout) == f'  类型  静态网站\n  目录  {path}\n  证书  有效，还剩 N 天\n  证书复制  未开启\n  访问密码  未设置\n', p)
    p = c.cli('info', 'old.test')
    check(p.returncode == 0 and p.stdout.startswith('  类型  跳转\n  网址  https://new.example.com\n  证书  正在等待签发\n') and '密码' not in p.stdout, p)
    path.rename(c.root / 'srv/moved')
    p = c.cli('info', 'static.test')
    check(p.returncode == 0 and f'  目录  {path}\n  ! 没有这个目录：{path}\n  证书' in p.stdout, p)
    check(c.cli('info', 'hand.test').returncode == 1 and c.cli('info', 'nobody.test').returncode == 1, 'unknown')


# The menus.
MENU = '输入编号管理，或选 a / b：'


def site_menus(c):
    path, other = web(c), web(c, 'other')
    c.certificate('alpha.test')
    page, back = '请选择：', '按回车返回'
    steps = [('请选择：', '19\n'), (MENU, 'a\n'), ('你的域名：', 'alpha.test\n'), ('目录：', f'{path}\n'), ('回车添加，输入 n 取消：', '\n'), (back, '\n'),
             (MENU, 'b\n'), ('你的域名：', 'old.test\n'), ('网址：', 'https://new.example.com\n'), ('回车添加，输入 n 取消：', '\n'), ('请选择：', 'r\n'), (back, '\n'), (MENU, '9\n'), (back, '\n'),
             (MENU, '1\n'), (page, '1\n'), ('目录：', f'{other}\n'), ('回车修改，输入 n 取消：', '\n'), (back, '\n'), (page, '2\n'), ('用户名：', 'me\n'), ('最多72字节）：', PASSWORD + '\n'), ('再输一遍：', PASSWORD + '\n'), (back, '\n'), (page, '0\n'),
             (MENU, '2\n'), (page, '1\n'), ('网址：', 'https://b.example.com/x\n'), ('回车修改，输入 n 取消：', '\n'), (back, '\n'), (page, '2\n'), ('续签 / 复制', ''), (page, '0\n')]
    # On a redirect's page there is no password entry, so 2 is the certificate page and 4 deletes.
    steps = [x for x in steps if x != ('续签 / 复制', '')] + [(page, '4\n'), ('回车取消：', '1\n'), (back, '\n'), (MENU, '0\n'), ('请选择：', '0\n')]
    code, text = c.terminal(['/bin/bash', c.suite.script], steps, size=(60, 100), timeout=90)
    check(code == 0, text[-3000:])
    check('  静态网站和跳转\n' in text and '\n  还没有。\n\n    a  添加静态网站\n    b  添加跳转\n    0  返回\n  › ' + MENU in text, text[:3000])
    check(f'✓ 静态网站已添加：https://alpha.test → {path}\n  改错了可以撤销：ecaddy undo\n' in text and '✓ 跳转已添加：https://old.test → https://new.example.com\n  改错了可以撤销：ecaddy undo\n' in text, text)
    check(f'\n   1  https://alpha.test\n       静态网站  {path}\n   2  https://old.test\n       跳转  https://new.example.com\n\n    a  添加静态网站' in text, text)
    check('没有选项 9，请输入菜单里的编号。' in text, text)
    check(re.search(r'\n\n    1  更换目录\n    2  访问密码 +未设置\n    3  证书设置 +续签 / 复制\n    4  查看日志\n    5  删除站点\n    0  返回\n', text), text)
    check(re.search(r'\n\n    1  更换网址\n    2  证书设置 +续签 / 复制\n    3  查看日志\n    4  删除站点\n    0  返回\n', text), text)
    check(f'静态网站  {other}  需要密码\n' in text and '✓ 站点删除成功：https://old.test' in text and '    1  自动续签\n' in text, text)
    check(c.config.read_text().count('easy-caddy-site-begin') == 1 and 'basic_auth' in c.config.read_text(), c.config.read_text())


def browse_numbers(c):
    mixed(c)
    ask, page = '接管手写站点，回车返回：', '请选择：'
    code, text = c.terminal_call('proxy_browse_menu', [(ask, '4\n'), (ask, '1\n'), (page, '0\n'), (ask, '2\n'), (page, '0\n'), (ask, '3\n'), (page, '5\n'), ('按回车返回', '\n'), (page, '0\n'), (ask, '\n')], size=(60, 100), timeout=60)
    check(code == 0 and '请输入 1-3 之间的编号。' in text, text)
    order = [text.index(x) for x in ['1  更换后端', '1  更换目录', '1  更换网址']]
    check(order == sorted(order) and '没有选项 5，请输入菜单里的编号。' in text, text)
    # Without any proxy the numbers start at 1.
    c.registry.write_text('')
    c.config.write_text(re.sub(r'(?s)proxy\.test \{.*?\n\}\n', '', c.config.read_text()))
    code, text = c.terminal_call('proxy_browse_menu', [(ask, '1\n'), (page, '0\n'), (ask, '\n')], size=(60, 100))
    check(code == 0 and '1  更换目录' in text, text)


def narrow_sites(c):
    mixed(c)
    c.config.write_text(re.sub(r'(?s)hand\.test \{.*?\n\}\n', '', c.config.read_text()))
    for command, answer in [('site_menu', [(MENU, '0\n')]), ('show_reverse_proxies', []), ('proxy_site_menu static.test', [('请选择：', '0\n')])]:
        code, text = c.terminal_call('ui_measure; ' + command, answer, size=(50, 44))
        # Only the fixture's own long paths may be cut, never shortened.
        check(all(columns(x) <= 44 or str(c.root) in x for x in text.split('\n')), command, text)
    check('反代 1   静态/跳转 2\n' in main_menu(c, 44), 'status line')
    text = main_menu(c, 80)
    check('反代 1   静态/跳转 2   脚本版本：' in text and '19  静态网站和跳转      打开目录里的文件 / 跳到别的网址\n' in text, text)


# Password, health check, backup.
def static_password(c):
    path = web(c)
    check(c.cli('static', 'alpha.test', path).returncode == 0, 'add')
    p = auth(c, '--user', 'me')
    check(p.returncode == 0 and '访问密码  已设置，用户名 me\n' in c.cli('info', 'alpha.test').stdout and '静态网站  ' + str(path) + '  需要密码\n' in c.cli('ls').stdout, p)
    secret = re.search(r'(?s)    # easy-caddy-auth-begin.*?auth-end alpha.test\n', c.config.read_text())[0]
    check(c.cli('static', 'alpha.test', web(c, 'two')).returncode == 0 and secret in c.config.read_text(), 'kept')
    p = auth(c, '--off', stdin='')
    check(p.returncode == 0 and 'basic_auth' not in c.config.read_text(), p)


def site_doctor(c):
    keep = healthy(c)
    path = web(c)
    good = c.config.read_text()
    doctor(c, 0, '✓ 反代登记和配置一致（1 个）', absent=['网站目录'])
    c.config.write_text(good + 'static.test {\n' + static(path, 'static.test') + '}\nold.test {\n' + redirect('https://new.example.com{uri}', 'old.test') + '}\n')
    for name in ['static.test', 'old.test']:
        c.certificate(name)
    c.tool('curl', 'echo probed >> "$UX_ROOT/probe.trace"; exit 1')
    doctor(c, 0, '✓ 反代登记和配置一致（1 个）', '✓ 网站目录都正常', '✓ 域名都有解析记录', '✓ 后端都有响应', '✓ 证书都正常')
    check(not (c.root / 'probe.trace').exists(), 'a directory or an address is not a backend')
    # Without any proxy nothing is said about backends.
    registry, config = c.registry.read_text(), c.config.read_text()
    c.registry.write_text('')
    c.config.write_text(re.sub(r'(?s)alpha\.test \{.*?\n\}\n', '', config))
    doctor(c, 0, '✓ 网站目录都正常', '✓ 域名都有解析记录', '✓ 证书都正常', absent=['后端'])
    c.registry.write_text(registry)
    c.config.write_text(config)
    (c.root / 'dns-old.test').write_text('2')
    doctor(c, 1, '! old.test 没有解析记录')
    (c.root / 'dns-old.test').unlink()
    path.rename(c.root / 'srv/moved')
    doctor(c, 1, f'! static.test 的目录不见了：{path}', '处理：ecaddy info static.test', absent=['网站目录都正常'])
    (c.root / 'srv/moved').rename(path)
    c.tool('systemctl', 'printf "%s\\n" "$*" >> "$UX_ROOT/order.trace"\ncase "$1" in show) case "$*" in *User*) cat "$UX_ROOT/user" || exit 1;; esac;; is-active) echo active;; esac')
    (c.root / 'user').write_text('nobody\n')
    doctor(c, 1, f'! static.test 的目录 Caddy 读不了：{path}', '处理：ecaddy info static.test', absent=['网站目录都正常'])
    (c.root / 'user').unlink()
    doctor(c, 0, '— 没有检查：static.test 的目录 Caddy 能不能读（查不到它用哪个用户运行）', absent=['网站目录都正常'])
    (c.root / 'user').write_text('root\n')
    c.config.write_text(config.replace('    file_server\n', '    file_server browse\n'))
    doctor(c, 0, '— 没有检查：static.test 的目录（设置被手动改过）')
    keep.close()


def site_restore(c):
    mixed(c)
    (c.state / 'export-domains').write_text('')
    output = c.root / 'home/saved.tar.gz'
    p = c.cli('backup', output)
    check(p.returncode == 0 and '  不含网站文件，请自己备份目录。\n' in p.stdout, p)
    saved = c.config.read_bytes()
    c.config.write_text('x.test {\n    respond "x"\n}\n')
    p = restore(c, output)
    check(p.returncode == 0 and '  反代：1 个\n  静态网站和跳转：2 个\n  备份不含网站文件，请另行恢复网站目录。\n' in p.stdout and '  ✓ 已恢复 1 个反代、2 个静态网站和跳转。\n' in p.stdout and c.config.read_bytes() == saved, p)
    # Only a missing certificate of a static site is left to report.
    for name in ['proxy.test', 'old.test']:
        c.certificate(name)
    check('没有证书的域名会自动重新申请' in restore(c, output).stdout, 'missing certificate')
    c.certificate('static.test')
    check('没有证书的域名会自动重新申请' not in restore(c, output).stdout, 'all there')
    # Without these sites the text is as before.
    c.config.write_text('x.test {\n    respond "x"\n}\n')
    p = c.cli('backup', c.root / 'home/plain.tar.gz')
    check(p.returncode == 0 and '网站' not in p.stdout, p)
    p = restore(c, c.root / 'home/plain.tar.gz')
    check(p.returncode == 0 and '网站' not in p.stdout, p)


RELEASE_110 = 'ab7864c204cc9b453c97a35805ee2bdec70756fb'


def old_version(c):
    """Version 1.1.0 must not touch the new sites: it takes them for handwritten ones."""
    old = c.root / 'old.sh'
    if c.suite.old_script:
        old.write_bytes(Path(c.suite.old_script).read_bytes())
    else:
        old.write_bytes(subprocess.run(['git', '-C', str(Path(__file__).resolve().parent), 'show', RELEASE_110 + ':easyCaddy.sh'], check=True, capture_output=True).stdout)
    check("SCRIPT_VERSION='1.1.0'" in old.read_text(), 'not the old version')
    mixed(c)
    before = (c.config.read_bytes(), c.registry.read_bytes())
    p = c.execute(['/bin/bash', old, 'ls'])
    check(p.returncode == 0 and '（1 个）' in p.stdout, p)
    for name in ['static.test', 'old.test']:
        for args in [('add', name, '18080'), ('edit', name, '18080'), ('rm', name, '-y'), ('info', name)]:
            p = c.execute(['/bin/bash', old, *args])
            check(p.returncode != 0 and (c.config.read_bytes(), c.registry.read_bytes()) == before, args, p)


# L: handwritten proxies can be handed over to the script.
HOST = '    reverse_proxy https://up.example.com {\n        header_up Host {upstream_hostport}\n    }\n'
# What is written by hand, the line that replaces it (None: nothing changes), and the address that is registered.
FORMS = [('localhost:3000', 'http://localhost:3000', 'http://localhost:3000'), ('127.0.0.1:3000', 'http://127.0.0.1:3000', 'http://127.0.0.1:3000'),
         ('[::1]:3000', 'http://[::1]:3000', 'http://[::1]:3000'), (':3000', 'http://127.0.0.1:3000', 'http://127.0.0.1:3000'),
         ('http://127.0.0.1:3000', None, 'http://127.0.0.1:3000'), ('http://localhost:3000', None, 'http://localhost:3000'), ('https://localhost:3000', None, 'https://localhost:3000')]
MANUAL = '    encode gzip   \n\n    # mine\n    header X-A "b c"\n    log\n    basic_auth /admin/* {\n        me ' + HASH + '\n    }\n'


def handwritten(c, body, domain='alpha.test'):
    if not hasattr(c, 'top'):
        c.top = c.config.read_text()
        c.tool('curl', 'exit 0')
    c.config.write_text(c.top + 'before.test {\n    respond "before"\n}\n' + domain + ' {\n' + body + '}\nafter.test {\n    respond "after"\n}\n')
    c.registry.write_text(f'keep.test -> {LOCAL}\n')


def loaded(c):
    p = subprocess.run([str(c.suite.caddy), 'adapt', '--adapter', 'caddyfile', '--config', str(c.config)], capture_output=True, text=True, timeout=20)
    check(p.returncode == 0, p, c.config.read_text())
    return json.loads(p.stdout)


def adopt_forms(c):
    """Only the one line changes, whatever surrounds it and however the file is formatted; Caddy still does the same."""
    for old, new, address in FORMS:
        for change in [lambda: None, lambda: fmt_only(c), lambda: crlf(c)]:
            handwritten(c, MANUAL + f'    reverse_proxy {old}\n    header X-Z z\n')
            change()
            saved, before = c.config.read_bytes(), loaded(c)
            p = c.cli('adopt', 'alpha.test', stdin='\n')
            check(p.returncode == 0 and f'  接管后，可以用脚本改后端、设密码、删除这个站点。\n  alpha.test  →  {address}\n' in p.stdout and '  ✓ 已接管：alpha.test\n' in p.stdout, old, p)
            if new:
                check(f'  会改这一行：\n    - reverse_proxy {old}\n    + reverse_proxy {new}\n  其他内容不动。\n' in p.stdout and 'Caddyfile 不用改' not in p.stdout, p)
            else:
                check('  Caddyfile 不用改。\n' in p.stdout and '会改这一行' not in p.stdout, p)
            wanted = saved.replace(b'reverse_proxy ' + old.encode(), b'reverse_proxy ' + (new or old).encode())
            check(c.config.read_bytes() == wanted and c.registry.read_text() == f'keep.test -> {LOCAL}\nalpha.test -> {address}\n', old, c.config.read_bytes())
            check(old == ':3000' or loaded(c) == before, 'same behaviour', old)
            p = c.cli('undo', '-y')
            check(p.returncode == 0 and '✓ 已撤销：接管 alpha.test\n' in p.stdout and c.config.read_bytes() == saved and c.registry.read_text() == f'keep.test -> {LOCAL}\n', p)
    # Another server: only when it is already written the way the script does it.
    for change in [lambda: None, lambda: fmt_only(c), lambda: crlf(c)]:
        handwritten(c, '    encode gzip\n' + HOST)
        change()
        saved = c.config.read_bytes()
        p = c.cli('adopt', 'ALPHA.test', '-y')
        check(p.returncode == 0 and '  Caddyfile 不用改。\n' in p.stdout and c.config.read_bytes() == saved and c.registry.read_text().endswith('\nalpha.test -> https://up.example.com\n'), p)


def adopted_is_managed(c):
    """After that it is an ordinary proxy: change, password, listing; the other bytes stay."""
    extra = '\tencode gzip   \n\n\t# mine\n\theader X-A "b c"\n'
    for line in ['\treverse_proxy\tlocalhost:3000  \n', '\treverse_proxy http://127.0.0.1:3000\n']:
        handwritten(c, extra + line + '\tlog\n')
        text = c.config.read_text()
        check(c.cli('adopt', 'alpha.test', '-y').returncode == 0, line)
        adopted = c.config.read_text()
        check(adopted.split('\treverse_proxy')[0] == text.split('\treverse_proxy')[0] and adopted.split('\tlog\n')[1] == text.split('\tlog\n')[1], adopted)
        p = c.cli('edit', 'alpha.test', '18081')
        check(p.returncode == 0 and c.config.read_text() == re.sub(r'\treverse_proxy.*\n', '\treverse_proxy http://127.0.0.1:18081\n', text), p, c.config.read_text())
        edited = c.config.read_text()
        check(auth(c, '--user', 'me').returncode == 0 and '已设置，用户名 me' in c.cli('info', 'alpha.test').stdout, 'password')
        check(re.sub(r'(?s) *# easy-caddy-auth-begin.*?auth-end alpha.test\n', '', c.config.read_text()) == edited, c.config.read_text())
        p = c.cli('ls')
        check('（2 个）' in p.stdout and '手写的反代' not in p.stdout, p)
        p = c.cli('adopt', 'alpha.test', '-y')
        check(p.returncode == 1 and '  ! alpha.test 已经由脚本管理，不用接管。\n' in p.stdout, p)


REASONS = {
    'many': '一个站点写了多个域名', 'address': '地址里带端口、路径或通配符', 'import': '里面用了 import', 'several': '有不止一个反代，或反代写在 handle 里',
    'extra': '反代带有额外设置', 'other': '后端是其他地址，接管会改变发给它的 Host', 'odd': '写法太特殊，脚本认不出来'}
ONE = '    reverse_proxy localhost:3000\n'
REFUSED = [('alpha.test, www.alpha.test', ONE, 'many'), ('alpha.test www.alpha.test', ONE, 'many'), ('alpha.test:8443', ONE, 'address'), ('*.alpha.test', ONE, 'address'), (':8080', ONE, 'address'),
           ('alpha.test', '    import common\n' + ONE, 'import'), ('alpha.test', '    import common\n', 'import'), ('alpha.test', '    handle {\n        import common\n    }\n' + ONE, 'import'),
           ('alpha.test', ONE + ONE, 'several'), ('alpha.test', '    handle {\n    ' + ONE + '    }\n', 'several'), ('alpha.test', ONE + '    route /x {\n    ' + ONE + '    }\n', 'several'),
           ('alpha.test', '    reverse_proxy /api localhost:3000\n', 'extra'), ('alpha.test', '    @x path /a\n    reverse_proxy @x localhost:3000\n', 'extra'), ('alpha.test', '    reverse_proxy * localhost:3000\n', 'extra'),
           ('alpha.test', '    reverse_proxy localhost:3000 localhost:3001\n', 'extra'), ('alpha.test', '    reverse_proxy localhost:3000 {\n        flush_interval -1\n    }\n', 'extra'),
           ('alpha.test', '    reverse_proxy {\n        to localhost:3000\n    }\n', 'extra'), ('alpha.test', HOST.replace('    }\n', '        flush_interval -1\n    }\n'), 'extra'),
           ('alpha.test', HOST.replace('{upstream_hostport}', 'x.example.com'), 'extra'),
           ('alpha.test', '    reverse_proxy https://up.example.com\n', 'other'), ('alpha.test', '    reverse_proxy 192.0.2.7:80\n', 'other'), ('alpha.test', '    reverse_proxy app:3000\n', 'other'),
           ('alpha.test', '    reverse_proxy 3000\n', 'odd'), ('alpha.test', '    reverse_proxy h2c://localhost:3000\n', 'odd'), ('alpha.test', '    reverse_proxy {env.APP}\n', 'odd'), ('alpha.test', '    reverse_proxy unix//run/app.sock\n', 'odd'),
           ('alpha.test', '    reverse_proxy localhost:3000 # mine\n', 'odd'), ('alpha.test', '    reverse_proxy "localhost:3000"\n', 'odd'), ('alpha.test', '    reverse_proxy \\\n        localhost:3000\n', 'odd'),
           ('alpha.test', '    "reverse_proxy" localhost:3000\n', 'odd'), ('alpha.test', ONE + '    "reverse_proxy" localhost:3001\n', 'several'), ('http://alpha.test', ONE, 'odd'), ('{$SITE:alpha.test}', ONE, 'odd'),
           ('alpha.test', ONE + '    respond <<X\n        hi\n        X\n', 'odd'),
           *[('alpha.test', f'    reverse_proxy {x}\n', 'odd') for x in ['localhost:3000-3005', ':3000-3005', 'localhost:3000/x', 'http://localhost:3000/x', 'localhost:99999', 'localhost']]]


def adopt_refused(c):
    head = '(common) {\n    encode gzip\n}\n'
    for name, body, reason in REFUSED:
        handwritten(c, body, name)
        c.config.write_text(c.config.read_text().replace('before.test {', head + 'before.test {'))
        before = exact(c)
        p = c.cli('adopt')
        check(p.returncode == 0 and '没有可以接管的手写站点。\n\n  不能接管（1 个）\n   - ' + name.replace('test www', 'test, www') + '\n     ' + REASONS[reason] + '\n' in p.stdout, name, body, p)
        unchanged(c, before, body)
        if 'alpha.test' in name and name[0] not in '*{':
            p = c.cli('adopt', 'alpha.test', '-y')
            refused = '不能接管 alpha.test：' + REASONS[reason] + '。' if name in ('alpha.test', 'alpha.test, www.alpha.test', 'alpha.test www.alpha.test') else '没有找到这个手写的反代：alpha.test'
            check(p.returncode == 1 and '  ! ' + refused + '\n' in p.stdout and '✓' not in p.stdout, name, body, p)
            unchanged(c, before, body)
    check({x[2] for x in REFUSED} == set(REASONS), 'every reason')
    # Whatever the reason: when Caddy would do something else afterwards, nothing is written.
    handwritten(c, ONE)
    before = exact(c)
    same = c.root / 'home/same.caddy'
    same.write_text(c.config.read_text().replace('localhost:3000', 'http://localhost:3000'))
    other = c.root / 'home/other.caddy'
    other.write_text(c.config.read_text().replace('localhost:3000', '127.0.0.1:3000'))
    p = c.call(f'for x in {shlex.quote(str(same))} {shlex.quote(str(other))}; do caddy_same_config "$CADDYFILE" "$x"; echo $?; done')
    check(p.stdout == '0\n1\n', p)
    p = c.call('caddy_same_config() { return 1; }; adopt_site alpha.test yes')
    check(p.returncode == 1 and '  ! 不能接管 alpha.test：' + REASONS['odd'] + '。\n' in p.stdout, p)
    unchanged(c, before)
    # A site from another file cannot be seen, so nothing may be changed.
    handwritten(c, ONE)
    c.config.write_text(c.config.read_text().replace('before.test {', 'import more/*\nbefore.test {'))
    before = exact(c)
    check('   - alpha.test\n     ' + REASONS['odd'] in c.cli('adopt').stdout and c.cli('adopt', 'alpha.test', '-y').returncode == 1, 'import at the top')
    unchanged(c, before)


def adopt_command(c):
    check(c.cli('adopt', '-h').stdout == '用法：ecaddy adopt [你的域名]\n把 Caddyfile 里手写的反代交给脚本管理，之后可以改后端、设密码、删除。\n不写域名时，只列出哪些能接管，不会改动。\n', 'help')
    check('\n  adopt [你的域名] ' in c.cli('-h').stdout.split('静态网站和跳转：')[0] and '你是不是想用：ecaddy adopt' in c.cli('adpt').stderr, 'overview')
    p = c.cli('adopt')
    check(p.returncode == 0 and p.stdout == '  没有可以接管的手写站点。\n', p)
    handwritten(c, ONE)
    c.config.write_text(c.config.read_text() + 'beta.test {\n' + HOST + '}\ntwo.test {\n' + ONE + ONE + '}\n' + 'static.test {\n' + static(web(c), 'static.test') + '}\n')
    before = exact(c)
    p = c.cli('adopt')
    check(p.returncode == 0 and p.stdout == '  可以接管（2 个）\n   1  https://alpha.test\n       → localhost:3000\n   2  https://beta.test\n       → https://up.example.com\n\n'
          '  不能接管（1 个）\n   - two.test\n     ' + REASONS['several'] + '\n', p)
    for args, answer, code, message in [(['alpha.test'], 'n\n', 1, '已取消，没有改动。'), (['alpha.test'], '', 1, '输入结束，已取消。'), (['before.test', '-y'], '', 1, '  ! 没有找到这个手写的反代：before.test\n'),
                                        (['nobody.test', '-y'], '', 1, '没有找到这个手写的反代：nobody.test'), (['static.test', '-y'], '', 1, 'static.test 已经由脚本管理，不用接管。'),
                                        (['keep.test', '-y'], '', 1, 'keep.test 已经由脚本管理，不用接管。'), (['a.test', 'b.test'], '', 2, '最多一个参数：[你的域名]。'), (['a.test:80'], '', 1, '错误：你的域名不需要带端口（Caddy 自动使用 80/443）。\n')]:
        p = c.cli('adopt', *args, stdin=answer)
        check(p.returncode == code and message in p.stdout + p.stderr, args, p)
        unchanged(c, before, args)
    # A failed reload puts both files back.
    c.tool('systemctl', '[ "$1" != reload ]')
    p = c.cli('adopt', 'alpha.test', '-y')
    after = exact(c)
    check(p.returncode == 1 and '✓ 已接管' not in p.stdout and all(after[x] == before[x] for x in ['config/Caddyfile', 'registry']), p, diff(before, after))
    # The original could not be loaded again either, so the material for repairing it by hand is kept.
    kept = Path(re.search(r'恢复材料保留在：?\s*(/\S+)', p.stdout)[1])
    check((kept / 'original.caddy').read_bytes() == c.config.read_bytes(), p)
    shutil.rmtree(kept)


def adopt_menus(c):
    handwritten(c, ONE)
    c.config.write_text(c.config.read_text() + 'two.test {\n' + ONE + ONE + '}\n')
    ask, plain, pick, back = '编号管理，m 接管手写站点，回车返回：', '输入编号管理，回车返回：', '输入编号接管，回车返回：', '按回车返回'
    code, text = c.terminal_call('UI_MENU=1; proxy_browse_menu', [(ask, 'M\n'), (pick, '2\n'), (back, '\n'), (pick, '1\n'), ('回车接管，输入 n 取消：', '\n'), (back, '\n'), (back, '\n'), (ask, '2\n'), ('请选择：', '0\n'), (ask, '\n')], size=(60, 100), timeout=60)
    check(code == 0 and '请输入 1-1 之间的编号。' in text and '✓ 已接管：alpha.test\n  改错了可以撤销：ecaddy undo\n' in text and '1  更换后端' in text, text)
    check('没有可以接管的手写站点。\n\n  不能接管（1 个）' in text, text)
    # Without any handwritten proxy the prompt is the old one; without any managed one m still works.
    handwritten(c, '    respond "x"\n')
    code, text = c.terminal_call('proxy_browse_menu', [(plain, 'm\n'), (plain, '\n')], size=(60, 100))
    check(code == 0 and '请输入 1-1 之间的编号。' in text and ' m ' not in text, text)
    handwritten(c, ONE)
    c.registry.write_text('')
    code, text = c.terminal_call('ui_measure; proxy_browse_menu', [(ask, '1\n'), (ask, 'm\n'), (pick, '\n'), (ask, '\n')], size=(60, 44))
    check(code == 0 and '请输入 m，或直接回车返回。' in text and '可以接管（1 个）' in text, text)
    check(all(columns(x) <= 44 for x in text.split('接管手写站点\n  ──')[1].split('› ' + pick)[0].split('\n')), text)


def adopt_prompt(c):
    # The prompt fits a phone, and an import alone does not offer to take anything over.
    ask, plain = '编号管理，m 接管手写站点，回车返回：', '输入编号管理，回车返回：'
    handwritten(c, ONE)
    code, text = c.terminal_call('ui_measure; proxy_browse_menu', [(ask, '\n')], size=(60, 44))
    check(code == 0 and columns('  › ' + ask) <= 44 and 'Caddyfile 里手写的反代\n' in text and '不会改动' not in text, text)
    (c.config.parent / 'part.caddy').write_text('respond "x"\n')
    handwritten(c, '    import part.caddy\n')
    code, text = c.terminal_call('proxy_browse_menu', [(plain, '\n')], size=(60, 100))
    check(code == 0 and ' m ' not in text, text)
    p = c.cli('adopt')
    check(p.returncode == 0 and '里面用了 import' in p.stdout, p)


def other_port(c):
    # Another port on the same name is another service, not a loop.
    p = c.cli('redirect', 'alpha.test', 'https://alpha.test:8443')
    check(p.returncode == 0 and 'redir https://alpha.test:8443{uri}' in c.config.read_text(), p)


def emptied_section(c):
    # A section whose content was deleted or padded by hand counts as changed by hand.
    head = c.config.read_text()
    (c.root / 'srv/new').mkdir(parents=True)
    for kind, body in [('static', ''), ('redirect', ''), ('static', '\n'), ('redirect', '    redir https://new.test{uri}\n\n'), ('redirect', '    redir {uri}\n')]:
        c.config.write_text(head + f'alpha.test {{\n    # easy-caddy-site-begin alpha.test {kind}\n{body}    # easy-caddy-site-end alpha.test\n}}\n')
        before = exact(c)
        p = c.call('site_read alpha.test; echo "$SITE_KIND/$SITE_HINT"')
        check(p.stdout == f'broken/{kind}\n', kind, body, p)
        for args in [('static', 'alpha.test', c.root / 'srv/new'), ('redirect', 'alpha.test', 'https://new.example.com')]:
            p = c.cli(*args)
            check(p.returncode == 1 and '的设置被手动改过，脚本不敢自动改。' in p.stdout and exact(c) == before, args, body, p)


def domain_with_port(c):
    # Only commands that take a second argument may talk about one.
    for command, more in [('info', []), ('rm', ['-y']), ('auth', ['--off'])]:
        p = c.cli(command, 'alpha.test:80', *more)
        check(p.returncode == 1 and '你的域名不需要带端口（Caddy 自动使用 80/443）。' in p.stderr and '第二个参数' not in p.stderr and '下一步' not in p.stderr, command, p)
    p = c.cli('add', 'alpha.test:80', '3000')
    check('后端写在第二个参数，顺序是：ecaddy add <你的域名> <后端>' in p.stderr, p)


def busy_leftover(c):
    # Another change holds the lock: nothing is written and no copy of the Caddyfile is left in the temporary directory.
    add_site(c)
    temporary = c.root / 'only-here'
    temporary.mkdir()
    c.env['TMPDIR'] = str(temporary)
    c.tool('flock', 'case "$*" in *20*) exit 1;; esac; exec /usr/bin/flock "$@"')
    before = exact(c)
    p = c.cli('edit', 'alpha.test', '18081')
    check(p.returncode != 0 and '配置事务锁暂忙' in p.stdout + p.stderr and exact(c) == before, p)
    check(list(temporary.iterdir()) == [], [str(x) for x in temporary.rglob('*')])


# Deleting a site that has more in it than the script wrote.
WARNING = '  ! 这个站点里还有手写的内容，会一起删掉。\n'


def delete_warning(c):
    path = web(c)
    own = {'proxy': proxy(LOCAL), 'remote': proxy('https://up.example.com'), 'static': static(path), 'redirect': redirect('https://new.example.com{uri}')}
    waiting = '    # easy-caddy-certificate-policy-begin alpha.test\n    # Waiting for the first certificate before disabling renewal.\n    # easy-caddy-certificate-policy-end alpha.test\n'
    c.tool('curl', 'exit 0')
    top = c.config.read_text()

    def attempt(kind, body, warned, change):
        c.config.write_text(top + 'alpha.test {\n' + body + '}\n')
        change()
        address = {'proxy': LOCAL, 'remote': 'https://up.example.com'}.get(kind)
        c.registry.write_text(f'alpha.test -> {address}\n' if address else '')
        before = exact(c)
        p = c.cli('rm', 'alpha.test', stdin='0\n')
        check(p.returncode == 1 and p.stdout.count(WARNING) == warned and (not warned or p.stdout.index(WARNING) < p.stdout.index('选 1 或 2 立即删除')), kind, body, p)
        unchanged(c, before)
        p = c.cli('rm', 'alpha.test', '-y')
        check(p.returncode == 0 and p.stdout.count(WARNING) == warned and 'alpha.test' not in c.config.read_text(), kind, body, p)
    changes = [lambda: None, lambda: fmt_only(c), lambda: crlf(c)]
    for kind, body in own.items():
        clean = [body, policy_block() + body, waiting + body] + ([policy_block() + auth_block() + body] if kind != 'redirect' else [])
        for text in clean:
            for change in changes:
                attempt(kind, text, 0, change)
        for more in ['    encode gzip\n', '    # a note\n', '    basic_auth {\n        me ' + HASH + '\n    }\n', '    tls internal\n']:
            attempt(kind, body + more, 1, changes[0])
            attempt(kind, more + body, 1, changes[1])
    # Hidden inside the certificate section, or a changed proxy.
    attempt('proxy', policy_block().replace('    tls {', '    respond /x "y"\n    tls {') + own['proxy'], 1, changes[0])
    attempt('proxy', own['proxy'].replace('18080', '18081'), 1, changes[0])
    attempt('static', own['static'].replace('file_server\n', 'file_server browse\n'), 1, changes[0])


# Real Caddy.
def fetch(https, path, domain='alpha.test', user=''):
    """One request with the path exactly as given."""
    context = ssl._create_unverified_context()
    with socket.create_connection(('127.0.0.1', https), timeout=5) as tcp, context.wrap_socket(tcp, server_hostname=domain) as tls:
        extra = 'Authorization: Basic ' + base64.b64encode(user.encode()).decode() + '\r\n' if user else ''
        tls.sendall(f'GET {path} HTTP/1.1\r\nHost: {domain}\r\n{extra}Connection: close\r\n\r\n'.encode())
        data = b''
        while part := tls.recv(65536):
            data += part
    head, _, body = data.partition(b'\r\n\r\n')
    lines = head.decode().split('\r\n')
    return int(lines[0].split()[1]), {k.lower(): v for k, v in (x.split(': ', 1) for x in lines[1:])}, body


SHOWN = {'/': b'start', '/a.b.txt': b'open', '/x..y': b'open', '/%E4%B8%AD%E6%96%87.txt': b'open', '/.well-known/x': b'open', '/sub/page.html': b'open'}
HIDDEN = ['/.git/config', '/.git', '/.git/', '/.env', '/.env/', '//.env', '/sub/.env', '/sub/.svn/x', '/sub%2f.env', '/sub/%2eenv', '/sub\\.env', '/.well-known/../.env', '/.well-known/%2e%2e/.env',
          '/.well-known/..%2f.env', '/.WELL-KNOWN/../.env', '/./.env', '/sub/..//.env', '/.well-known%2f..%2f.env', '/%2eenv', '/%2Egit/config', '/.env?x=/.well-known/']


def real_static(c):
    with running_caddy(c) as https:
        path, second = web(c, '中文 with space'), web(c, 'second')
        for name in ['a.b.txt', 'x..y', '中文.txt', '.well-known/x', 'sub/page.html', '.git/config', '.env', 'sub/.env', 'sub/.svn/x']:
            (path / name).parent.mkdir(exist_ok=True)
            (path / name).write_text('secret' if name != '.well-known/x' and '/.' in '/' + name else 'open')
        check(c.cli('static', 'alpha.test', path).returncode == 0, 'add')
        wait(lambda: isinstance(served(https), bytes), 'no certificate')

        def visit(user=''):
            for url, text in SHOWN.items():
                status, _, body = fetch(https, url, user=user)
                check(status == 200 and body.startswith(text), url, status, body)
            for url in HIDDEN:
                status, _, body = fetch(https, url, user=user)
                check(status == 404 and b'secret' not in body, url, status, body)
            status, _, body = fetch(https, '/sub/', user=user)
            check(status == 404 and b'page.html' not in body, 'no listing', status, body)
        visit()
        fmt_only(c)
        check(c.cli('reload').returncode == 0, 'reload')
        visit()
        check(auth(c, '--user', 'me').returncode == 0, 'password')
        for url in [*SHOWN, *HIDDEN]:
            status, _, body = fetch(https, url)
            check(status == 401 and b'secret' not in body and b'open' not in body, url, status, body)
        check(fetch(https, '/', user='me:wrong pass')[0] == 401, 'wrong password')
        visit('me:' + PASSWORD)
        # Another directory: still closed, and it is the new one.
        check(c.cli('static', 'alpha.test', second).returncode == 0, 'change')
        check(fetch(https, '/')[0] == 401 and fetch(https, '/', user='me:' + PASSWORD)[2] == b'start second', 'after the change')
        # Going back must not open it either.
        check(c.cli('undo', '-y').returncode == 0 and fetch(https, '/')[0] == 401 and fetch(https, '/', user='me:' + PASSWORD)[2].startswith(b'start'), 'after undo')
        # Switching a release through a link needs no change in the script.
        check(auth(c, '--off', stdin='').returncode == 0, 'off')
        link = c.root / 'srv/current'
        link.symlink_to(path)
        check(c.cli('static', 'alpha.test', link).returncode == 0 and fetch(https, '/')[2].startswith('start 中文'.encode()), 'link')
        link.unlink()
        link.symlink_to(second)
        check(fetch(https, '/')[2] == b'start second', 'link moved')


def real_redirect(c):
    with running_caddy(c) as https:
        check(c.cli('redirect', 'alpha.test', 'https://new.example.com').returncode == 0, 'add')
        wait(lambda: isinstance(served(https), bytes), 'no certificate')
        for url in ['/', '/a/b?c=d&e', '/%E4%B8%AD?x=%2F']:
            status, headers, _ = fetch(https, url)
            check(status == 302 and headers['location'] == 'https://new.example.com' + url, url, status, headers)
        for target in ['https://new.example.com/fixed', 'https://new.example.com/?from=old', 'https://new.example.com/#part']:
            check(c.cli('redirect', 'alpha.test', target).returncode == 0, target)
            for url in ['/', '/a/b?c=d']:
                status, headers, _ = fetch(https, url)
                check(status == 302 and headers['location'] == target, url, status, headers)


CASES = [('m-narrow-layout', narrow_home),
         ('z-adopt-prompt', adopt_prompt), ('z-emptied-section', emptied_section), ('z-redirect-to-another-port', other_port),
         ('z-domain-with-port', domain_with_port), ('z-busy-leaves-nothing', busy_leftover),
         ('m-widths', home_widths),
         ('m-not-a-terminal', home_piped),
         ('m-numbers-still-work', home_numbers),
         ('j-lists-usable-ports', port_list),
         ('j-limits-and-names', port_limits),
         ('j-says-nothing', port_silent),
         ('j-shown-before-the-question', port_places),
         ('n-renewal-after-reformatting', reformatted(reformatted_renewal)),
         ('n-delete-after-reformatting', reformatted(reformatted_delete)),
         ('n-placeholder-after-reformatting', reformatted(reformatted_placeholder)),
         ('n-incomplete-sections-refused', incomplete_sections),
         ('k-section-text', section_text),
         ('k-section-refuses-injection', section_refuses),
         ('k-changed-by-hand', section_changed),
         ('k-directory-table', directory_table),
         ('k-directory-refused', directory_refused),
         ('k-directory-accepted', directory_accepted),
         ('k-directory-dots', directory_dots),
         ('k-directory-permission', directory_permission),
         ('k-directory-notes', directory_notes),
         ('k-redirect-targets', redirect_targets),
         ('k-commands', site_commands),
         ('k-takes-over-certificate', site_takes_over_certificate),
         ('k-replace-keeps-everything', replace_keeps_everything),
         ('k-undo', site_undo),
         ('k-delete', site_delete),
         ('k-every-list', everywhere),
         ('k-info', site_info),
         ('k-menus', site_menus),
         ('k-browse-numbers', browse_numbers),
         ('k-narrow', narrow_sites),
         ('k-password', static_password),
         ('k-doctor', site_doctor),
         ('k-backup-and-restore', site_restore),
         ('k-version-110-leaves-them-alone', old_version),
         ('l-adopt-every-form', adopt_forms),
         ('l-adopted-is-managed', adopted_is_managed),
         ('l-refusals', adopt_refused),
         ('l-command', adopt_command),
         ('l-menus', adopt_menus),
         ('l-delete-warns-about-manual-content', delete_warning),
         ('k-real-static-site', real_static),
         ('k-real-redirect', real_redirect)]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--script', default=str(Path(__file__).resolve().parents[1] / 'easyCaddy.sh'))
    parser.add_argument('--caddy-bin', required=True)
    parser.add_argument('--evidence-dir', required=True)
    parser.add_argument('--only', default='')
    parser.add_argument('--old-script', default='', help='easyCaddy.sh of version 1.1.0; read from git when missing')
    args = parser.parse_args()
    suite = Suite(args)
    suite.old_script = args.old_script
    for name, callback in CASES:
        suite.case(name, callback)
    return suite.finish()


if __name__ == '__main__':
    sys.exit(main())
