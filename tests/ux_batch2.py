#!/usr/bin/env python3
"""Isolated Linux acceptance for access passwords, undo, restore and the health check."""
import argparse
from pathlib import Path
import sys

sys.dont_write_bytecode = True
from ux_batch1 import Fixture, Suite, add_site, check, columns  # noqa: E402,F401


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


CASES = [('i1-delete-when-site-is-gone', delete_missing_site),
         ('i1-edit-adds-missing-site-again', edit_missing_site),
         ('i1-complex-site-still-refused', complex_site_refused),
         ('i2-narrow-listing', narrow_listing),
         ('i2-narrow-field', narrow_field)]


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
