#!/usr/bin/env python3
"""Check Docker images for wasted space, leftover files and secrets.

The images are analyzed with dive (https://github.com/wagoodman/dive). Files
deleted in a later layer are still found, as they stay in the image.
Without image arguments, all local o5gc/*:latest images are checked.
"""

import argparse
import fnmatch
import json
import math
import os
import re
import subprocess
import sys
import tempfile
from collections import namedtuple
from pathlib import Path

DIVE_IMAGE = os.environ.get('DIVE_IMAGE', 'docker.io/wagoodman/dive:v0.13.1')
DOCKER_SOCK = '/var/run/docker.sock'
DEFAULT_IGNORE_FILE = Path(__file__).resolve().with_suffix('.ignore')

Rule = namedtuple('Rule', 'severity id description regex')
# matched against the paths of all files in all layers (without leading
# slash); empty files are only reported as errors
RULES = [
    Rule('error', 'ssh-private-key', 'SSH private key', r'^root/\.ssh/id_[^/.]+$'),
    Rule('error', 'ssh-host-key', 'SSH host key', r'^etc/ssh/ssh_host_[^/]+_key$'),
    Rule('warn', 'apt-lists', 'apt package lists', r'^var/lib/apt/lists/[^/]+$'),
    Rule('warn', 'deb-files', 'Debian packages', r'\.deb$'),
    Rule('warn', 'ccache', 'ccache files', r'(^|/)\.ccache/'),
    Rule('warn', 'pip-cache', 'pip cache', r'^root/\.cache/pip/'),
    Rule('warn', 'npm-cache', 'npm cache', r'^root/\.npm/_cacache/'),
    Rule('warn', 'go-cache', 'Go build cache', r'^root/(\.cache/go-build|go/pkg/mod/cache)/'),
    Rule('warn', 'object-files', 'object files', r'^o5gc/.+\.o$'),
    Rule('warn', 'tmp-files', 'temporary files', r'^tmp/'),
]
RULE_IDS = {r.id for r in RULES}
LIMIT_CHECKS = {'wasted-space', 'large-layer'}
WHITEOUT = re.compile(r'(^|/)\.wh\.')  # overlay whiteout entries are no files

GHA = os.environ.get('GITHUB_ACTIONS') == 'true'
COLOR = sys.stdout.isatty() or GHA
BOLD, DIM, RED, YELLOW, RESET = (
    ('\033[1m', '\033[2m', '\033[31m', '\033[33m', '\033[0m') if COLOR else ('',) * 5)
SI = {'': 1, 'k': 1e3, 'K': 1e3, 'M': 1e6, 'G': 1e9, 'T': 1e12}


def parse_size(text):
    m = re.fullmatch(r'(\d+(?:\.\d+)?)([kKMGT]?)B?', text)
    if not m:
        raise ValueError(f'invalid size: {text}')
    return int(float(m[1]) * SI[m[2]])


def human(size):
    if size < 1000:
        return f'{size}B'
    for unit in 'kMGT':
        size /= 1000
        if size < 1000 or unit == 'T':
            return f'{math.ceil(size * 10) / 10:.1f}{unit}B'


Ignore = namedtuple('Ignore', 'image check arg')


def read_ignore_file(path):
    """Read the exceptions, one per line: <image> <check> [<argument>]"""
    ignores = []
    for lineno, line in enumerate(path.read_text().splitlines(), 1):
        fields = re.sub(r'(^|\s)#.*', '', line).split()
        if not fields:
            continue
        where = f'{path}:{lineno}'
        if len(fields) not in (2, 3):
            sys.exit(f"{where}: expected '<image> <check> [<argument>]'")
        image, check, arg = (fields + [''])[:3]
        try:
            if check in LIMIT_CHECKS:
                arg = parse_size(arg) and arg if arg else None
            elif check == '*' or check in RULE_IDS:
                arg = re.compile(arg) if arg else None
            else:
                sys.exit(f"{where}: unknown check '{check}'")
        except (ValueError, re.error):
            sys.exit(f"{where}: invalid argument '{arg}'")
        ignores.append(Ignore(image, check, arg))
    return ignores


class Checker:
    def __init__(self, args, ignores):
        self.args = args
        self.ignores = ignores
        self.counts = {'error': 0, 'warn': 0, 'ignored': 0}
        self.summary_rows = []

    def report(self, severity, image, msg):
        if severity == 'warn' and self.args.strict:
            severity = 'error'
        self.counts[severity] += 1
        self.image_counts[severity] += 1
        if severity == 'ignored':
            print(f'  {DIM}IGNORED {msg}{RESET}')
        elif GHA:
            print(f'::{"error" if severity == "error" else "warning"} title=dive {image}::{msg}')
        elif severity == 'error':
            print(f'  {RED}ERROR{RESET}   {msg}')
        else:
            print(f'  {YELLOW}WARN{RESET}    {msg}')

    def run_dive(self, image, out_dir):
        out = out_dir / (re.sub('[/:]', '-', image) + '.json')
        proc = subprocess.run(
            ['docker', 'run', '--rm',
             '--user', f'{os.getuid()}:{os.stat(DOCKER_SOCK).st_gid}',
             '--volume', f'{DOCKER_SOCK}:{DOCKER_SOCK}',
             '--volume', f'{out_dir}:{out_dir}',
             DIVE_IMAGE, image, '--json', str(out)],
            capture_output=True, text=True)
        if proc.returncode != 0:
            lines = [l for l in proc.stdout.splitlines() + proc.stderr.splitlines()
                     if l and not l.startswith('exit status')]
            raise RuntimeError(f'dive failed: {lines[-1] if lines else proc.returncode}')
        data = json.loads(out.read_text())
        if not self.args.keep:
            out.unlink()
        return data

    def check(self, image, out_dir):
        self.image_counts = {'error': 0, 'warn': 0, 'ignored': 0}
        exists = subprocess.run(['docker', 'image', 'inspect', image],
                                capture_output=True).returncode == 0
        try:
            if not exists:
                raise RuntimeError('image not found')
            data = self.run_dive(image, out_dir)
        except RuntimeError as e:
            print(f'{BOLD}{image}{RESET}')
            self.report('error', image, str(e))
            self.summary_rows.append(f'| {image} | | | | :x: {"not found" if not exists else "dive failed"} |')
            return

        # exceptions for this image, matched against its name without
        # registry, namespace and tag (o5gc/oai-amf:latest -> oai-amf)
        name = re.split('[:@]', image.rsplit('/', 1)[-1])[0]
        ignores = [i for i in self.ignores if fnmatch.fnmatchcase(name, i.image)]
        limits = {'wasted-space': (self.args.max_wasted, 'error'),
                  'large-layer': (self.args.max_layer, 'warn')}
        for i in ignores:
            if i.check in LIMIT_CHECKS:
                limit, severity = limits[i.check]
                limits[i.check] = (i.arg, severity) if i.arg else (limit, 'ignored')

        img = data['image']
        size, wasted = img['sizeBytes'], img['inefficientBytes']
        print(f'{BOLD}{image}{RESET}  {human(size)}, wasted {human(wasted)}, '
              f'efficiency {img["efficiencyScore"]:.3f}')

        max_layer, severity = limits['large-layer']
        for layer in data['layer']:
            if layer['sizeBytes'] > parse_size(max_layer):
                command = ' '.join(layer['command'].split())[:120]
                self.report(severity, image,
                            f'[large-layer] layer {layer["index"]} is {human(layer["sizeBytes"])} '
                            f'(> {max_layer}): {command}')

        files = [f for layer in data['layer'] for f in layer['fileList'] or []
                 if not f['isDir'] and not WHITEOUT.search(f['path'])]
        for rule in RULES:
            found = {'ignored': [], rule.severity: []}
            for f in files:
                if not re.search(rule.regex, f['path']):
                    continue
                if rule.severity != 'error' and f['size'] == 0:
                    continue
                ignored = any(i.check in (rule.id, '*') and (not i.arg or i.arg.search(f['path']))
                              for i in ignores)
                found['ignored' if ignored else rule.severity].append(f)
            for severity, matches in found.items():
                if matches:
                    paths = sorted({'/' + f['path'] for f in matches})
                    more = f' (+{len(paths) - 1} more)' if len(paths) > 1 else ''
                    self.report(severity, image,
                                f'[{rule.id}] {rule.description}: {len(matches)} file(s), '
                                f'{human(sum(f["size"] for f in matches))}: {paths[0]}{more}')

        max_wasted, severity = limits['wasted-space']
        exceeded = wasted > parse_size(max_wasted)
        if exceeded:
            self.report(severity, image,
                        f'[wasted-space] wasted space {human(wasted)} exceeds '
                        f'{max_wasted}')
        if self.args.show_wasted or (exceeded and severity != 'ignored'):
            top = sorted(img['fileReference'], key=lambda f: -f['sizeBytes'])
            for f in top[:self.args.top or None]:
                print(f'          {human(f["sizeBytes"]):>10}  x{f["count"]:<3} {f["file"]}')

        c = self.image_counts
        result = (f':x: {c["error"]} error(s)' if c['error'] else
                  f':warning: {c["warn"]} warning(s)' if c['warn'] else ':white_check_mark:')
        if c['ignored']:
            result += f' ({c["ignored"]} ignored)'
        self.summary_rows.append(f'| {image} | {human(size)} | {human(wasted)} | '
                                 f'{img["efficiencyScore"]:.3f} | {result} |')


def main():
    checks = '\n'.join(f'  {r.id:<19} {r.description} ({r.severity})' for r in RULES)
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=f'checks (the ids are used in the ignore file):\n'
               f'  wasted-space        wasted space of the image exceeds --max-wasted\n'
               f'  large-layer         a layer is larger than --max-layer\n{checks}\n\n'
               f'environment:\n  DIVE_IMAGE          dive container image ({DIVE_IMAGE})\n\n'
               f'Exit status: 0 if no errors were found, 1 otherwise. In GitHub Actions,\n'
               f'errors and warnings are added as annotations and a summary table is\n'
               f'written to $GITHUB_STEP_SUMMARY.')
    parser.add_argument('images', nargs='*', metavar='image')
    parser.add_argument('--max-wasted', default='50MB', metavar='SIZE',
                        help='error if an image wastes more space (default: %(default)s)')
    parser.add_argument('--max-layer', default='1GB', metavar='SIZE',
                        help='warn about layers that are larger (default: %(default)s)')
    parser.add_argument('--top', type=int, default=5, metavar='N',
                        help='number of wasted files listed, 0 for all (default: %(default)s)')
    parser.add_argument('--show-wasted', action='store_true',
                        help='list the wasted files of every image, not only of '
                             'images over the limit')
    parser.add_argument('--strict', action='store_true', help='treat warnings as errors')
    parser.add_argument('--ignore-file', type=Path, metavar='FILE',
                        help=f'exceptions per image (default: {DEFAULT_IGNORE_FILE})')
    parser.add_argument('--no-ignore', action='store_true', help='do not read the ignore file')
    parser.add_argument('--keep', type=Path, metavar='DIR', help='keep the dive JSON exports in DIR')
    args = parser.parse_args()

    for size in (args.max_wasted, args.max_layer):
        try:
            parse_size(size)
        except ValueError as e:
            parser.error(str(e))

    ignores = []
    if not args.no_ignore:
        if args.ignore_file:
            if not args.ignore_file.is_file():
                parser.error(f'ignore file not found: {args.ignore_file}')
            ignores = read_ignore_file(args.ignore_file)
        elif DEFAULT_IGNORE_FILE.is_file():
            ignores = read_ignore_file(DEFAULT_IGNORE_FILE)

    images = args.images or sorted(set(subprocess.run(
        ['docker', 'image', 'ls', '--filter', 'reference=o5gc/*:latest',
         '--format', '{{.Repository}}:{{.Tag}}'],
        capture_output=True, text=True, check=True).stdout.split()))
    if not images:
        sys.exit('no o5gc/*:latest images found')

    checker = Checker(args, ignores)
    with tempfile.TemporaryDirectory() as tmp:
        out_dir = args.keep.resolve() if args.keep else Path(tmp)
        out_dir.mkdir(parents=True, exist_ok=True)
        for image in images:
            checker.check(image, out_dir)

    n = checker.counts
    print(f'\n{len(images)} image(s) checked: {n["error"]} error(s), '
          f'{n["warn"]} warning(s), {n["ignored"]} ignored')

    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as f:
            f.write('### dive image check\n\n'
                    '| image | size | wasted | efficiency | result |\n'
                    '|---|--:|--:|--:|---|\n')
            f.write('\n'.join(checker.summary_rows) + '\n\n')
            f.write(f'{n["error"]} error(s), {n["warn"]} warning(s), {n["ignored"]} ignored, '
                    f'wasted space limit {args.max_wasted}\n')

    return 1 if n['error'] else 0


if __name__ == '__main__':
    sys.exit(main())
