#!/usr/bin/env python3
"""Keep flutter/lib/mydesk/i18n tables in sync with tr('...') calls.

Usage: i18n_sync.py [--en new_en.json]
  Lists source strings missing from en.dart. With --en (a JSON map of source -> English),
  appends them to en.dart and, when the `opencc` module is available, to zh_tw.dart (s2twp).
"""
import json, os, re, sys

ROOT = os.path.join(os.path.dirname(__file__), '..', 'flutter', 'lib', 'mydesk')
I18N = os.path.join(ROOT, 'i18n')
CALL = re.compile(r"tr\(\s*'((?:[^'\\\n]|\\.)*)'")
ENTRY = re.compile(r"^  '((?:[^'\\]|\\.)*)':", re.M)
TW_FIX = {'賬號': '帳號', '賬戶': '帳戶', '網絡卡': '網路卡'}


def source_keys():
    keys = []
    for r, _, fs in os.walk(ROOT):
        if os.path.abspath(r).startswith(os.path.abspath(I18N)):
            continue
        for f in sorted(fs):
            if f.endswith('.dart'):
                for m in CALL.finditer(open(os.path.join(r, f), encoding='utf-8').read()):
                    if m.group(1) not in keys:
                        keys.append(m.group(1))
    return keys


def table_keys(name):
    return set(ENTRY.findall(open(os.path.join(I18N, name), encoding='utf-8').read()))


def append(name, pairs):
    path = os.path.join(I18N, name)
    s = open(path, encoding='utf-8').read().rstrip()
    assert s.endswith('};'), path
    add = ''.join("  '%s':\n      '%s',\n" % (k, v) for k, v in pairs)
    open(path, 'w', encoding='utf-8').write(s[:-2] + add + '};\n')


def main():
    keys = source_keys()
    missing = [k for k in keys if k not in table_keys('en.dart')]
    if '--en' not in sys.argv:
        for k in missing:
            print(k)
        return 1 if missing else 0
    new = json.load(open(sys.argv[sys.argv.index('--en') + 1], encoding='utf-8'))
    pairs = [(k, new[k].replace("'", "\\'")) for k in missing if k in new]
    append('en.dart', pairs)
    try:
        from opencc import OpenCC
        cc = OpenCC('s2twp')
        tw = table_keys('zh_tw.dart')
        tw_pairs = []
        for k, _ in pairs:
            v = cc.convert(k)
            for a, b in TW_FIX.items():
                v = v.replace(a, b)
            if v != k and k not in tw:
                tw_pairs.append((k, v))
        append('zh_tw.dart', tw_pairs)
    except ImportError:
        print('opencc not installed: zh_tw.dart not updated', file=sys.stderr)
    left = [k for k in missing if k not in new]
    for k in left:
        print('still missing:', k)
    return 1 if left else 0


if __name__ == '__main__':
    sys.exit(main())
