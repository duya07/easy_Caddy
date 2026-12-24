#!/usr/bin/env python3
"""Isolated Linux acceptance for the port hint, static sites, redirects, adoption and the main menu."""
import argparse
from pathlib import Path
import re
import subprocess
import sys

sys.dont_write_bytecode = True
from ux_batch1 import Suite, add_site, check, columns, copying  # noqa: E402
from ux_batch2 import sockets  # noqa: E402


# M: the main menu.
LABELS = {1: '添加反向代理', 2: '查看反向代理', 3: '修改反向代理', 4: '删除反向代理', 5: '证书管理', 6: '服务状态', 7: '重启 Caddy',
          8: '日志查看', 9: '手动编辑 Caddyfile', 10: '安装 Caddy', 11: '依赖检测与安装', 12: '日志轮转设置', 13: '检查 / 更新脚本',
          14: '卸载 Caddy', 15: '依赖卸载', 16: '体检', 17: '备份与恢复', 18: '撤销上次改动', 0: '退出'}
GROUPS = ['反向代理', '证书', 'Caddy 服务', '检查与恢复', '安装与维护']
RULE = '  ' + '─' * 42
NARROW = '''  1 添加反向代理       2 查看反向代理
  3 修改反向代理       4 删除反向代理

  5 证书管理

  6 服务状态           7 重启 Caddy
  8 日志查看           9 手动编辑 Caddyfile

 16 体检              17 备份与恢复
 18 撤销上次改动

 10 安装 Caddy        11 依赖检测与安装
 12 日志轮转设置      13 检查 / 更新脚本
 14 卸载 Caddy        15 依赖卸载

  0 退出
'''


def numbered(text):
    """Every number with the text after it, whether there are one or two on a line."""
    return {int(n): label.strip() for n, label in re.findall(r'(?m)(?:^|(?<=  )) *(\d{1,2}) {1,2}(\S.*?)(?=   *\d{1,2} \S|  |$)', text)}


def main_menu(c, width):
    code, text = c.terminal(['/bin/bash', c.suite.script], [('请输入选项: ', '0\n')], size=(50, width))
    check(code == 0, text)
    return text.split('  › 请输入选项')[0]


def narrow_home(c):
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    c.env['ECADDY_BIN'] = str(c.root / 'bin/caddy')
    text = main_menu(c, 44)
    head, _, body = text.partition(RULE + '\n')
    check(body == NARROW + '\n', body)
    version = re.search(r"SCRIPT_VERSION='(.+)'", c.suite.script.read_text())[1]
    check(head.lstrip('\n') == f'  Caddy ● 运行中   反代 1 个\n  脚本版本：{version}\n', head)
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
        check(p.returncode == 0 and re.search(r'(?m)^ +1  添加反向代理', p.stdout) and re.search(r'(?m)^ +2  查看反向代理', p.stdout), p)
        check([x.strip() for x in p.stdout.split('\n') if x.strip() in GROUPS] == GROUPS, p.stdout)


def home_numbers(c):
    # The numbers still open the same pages in the narrow layout.
    for number, title in [(7, '重启 Caddy'), (16, '体检'), (18, '撤销上次改动')]:
        code, text = c.terminal(['/bin/bash', c.suite.script], [('请输入选项: ', f'{number}\n'), ('按回车返回', '\n'), ('请输入选项: ', '0\n')], size=(50, 44))
        check(code == 0 and f'\n  {title}\n  ───' in text, number, text)


# J: ports that are in use on this server.
HINT = '  本机正在使用的端口：\n'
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
    steps = [('你的域名：', 'alpha.test\n'), (ASK, '\n'), (ASK, '18080\n'), ('回车=添加]：', 'n\n')]
    code, text = c.terminal_call('ui_measure; proxy_wizard any', steps, size=(50, 80))
    check('按 http 处理\n' + HINT + '     3000  node\n  › ' + ASK in text and text.count(HINT) == 1, text)
    # An empty answer is still refused: nothing is filled in.
    check('后端地址不能为空' in text and not c.registry.read_text(), text)
    c.registry.write_text('alpha.test -> http://127.0.0.1:18080\n')
    code, text = c.terminal_call('ui_measure; proxy_edit_domain alpha.test', [(ASK, '18081\n'), ('回车=修改]：', 'n\n')], size=(50, 80))
    check('按 http 处理\n' + HINT + '     3000  node\n  › ' + ASK in text, text)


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


CASES = [('m-narrow-layout', narrow_home),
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
         ('n-incomplete-sections-refused', incomplete_sections)]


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
