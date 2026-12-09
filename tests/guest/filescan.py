#!/usr/bin/env python3
"""VT-55's file scan (detailed design 9.16). Walks the files under a root
without following symbolic links, skipping the kernel's virtual file systems
and the excluded paths, and prints one JSON object:

- names: the paths named acme.sh, .acme.sh or acme.sh.env; acme_like: the
  other paths with "acme" in their name, only to be recorded;
- content: for each form of a stored Cloudflare credential, the regular
  files that hold it, read whole, binary files included: the PEM header of
  cloudflared's account certificate, whose JSON holds an API token
  (cloudflared 2026.10.5 credentials/origin_cert.go), and the keys acme.sh
  saves the Cloudflare credentials of its dns_cf hook under in account.conf
  (SAVED_CF_..., acme.sh _saveaccountconf_mutable);
- hooks: the cron tables and root's shell start-up files that mention
  acme.sh, as its cron job and its acme.sh.env line do; hook_files: the
  files of those paths that were read;
- expected: for each --expect path, whether it was read as a regular file;
- files, bytes, seconds, skipped (virtual file systems under the root),
  vanished (paths gone during the walk) and errors (other read errors).

  filescan.py --root / --exclude /opt/vps-bundle --expect /etc/x-ui/x-ui.db
"""
import argparse
import json
import os
import re
import stat
import time

# Split, so that this file does not hold them whole.
CONTENT = {
    'cloudflared-cert': b'-----BEGIN ' + b'ARGO TUNNEL TOKEN-----',
    'acme-cf-saved': b'SAVED_' + b'CF_',
}
HOOK = b'acme.sh'
NAMES = {'acme.sh', '.acme.sh', 'acme.sh.env'}
# Under the root. acme.sh adds its line to the first of these start-up files
# that exists (_detect_profile).
HOOK_PATHS = ('etc/crontab', 'etc/cron.d', 'etc/cron.hourly', 'etc/cron.daily', 'etc/cron.weekly',
              'etc/cron.monthly', 'var/spool/cron', 'root/.bashrc', 'root/.bash_profile', 'root/.profile',
              'root/.zshrc')
VIRTUAL = {'proc', 'sysfs', 'cgroup', 'cgroup2', 'devpts', 'mqueue', 'debugfs', 'tracefs', 'securityfs',
           'pstore', 'bpf', 'configfs', 'fusectl', 'hugetlbfs', 'autofs', 'binfmt_misc', 'efivarfs', 'nsfs',
           'rpc_pipefs', 'selinuxfs'}


def mounts():
    """(mount point, file system type) from /proc/self/mountinfo."""
    with open('/proc/self/mountinfo', encoding='utf-8', errors='surrogateescape') as f:
        for line in f:
            left, _, right = line.partition(' - ')
            point = re.sub(r'\\([0-7]{3})', lambda m: chr(int(m.group(1), 8)), left.split()[4])
            yield point, right.split()[0]


def under(path, top):
    return path == top or path.startswith(top.rstrip(os.sep) + os.sep)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', required=True)
    parser.add_argument('--exclude', action='append', default=[])
    parser.add_argument('--expect', action='append', default=[])
    parser.add_argument('--chunk', type=int, default=1 << 20, help='bytes read at a time')
    args = parser.parse_args()
    root = os.path.abspath(args.root)
    skipped = sorted((p, t) for p, t in mounts() if t in VIRTUAL and under(p, root) and p != root)
    skip = {p for p, _ in skipped} | {os.path.abspath(p) for p in args.exclude}
    hooks = [os.path.join(root, *p.split('/')) for p in HOOK_PATHS]
    out = {'root': root, 'excluded': sorted(os.path.abspath(p) for p in args.exclude),
           'skipped': [f'{p} ({t})' for p, t in skipped], 'files': 0, 'bytes': 0,
           'names': [], 'acme_like': [], 'content': {k: [] for k in CONTENT}, 'hooks': [], 'hook_files': [],
           'expected': {os.path.abspath(p): False for p in args.expect}, 'vanished': [], 'errors': []}
    begin = time.monotonic()

    def failed(e):
        if isinstance(e, FileNotFoundError):
            out['vanished'].append(e.filename)
        else:
            out['errors'].append([e.filename, e.strerror])

    def read(path):
        hook = any(under(path, h) for h in hooks)
        markers = list(CONTENT.items()) + ([('hook', HOOK)] if hook else [])
        keep = max(len(m) for _, m in markers) - 1
        found, tail = set(), b''
        try:
            # No blocking on a file that became a FIFO after the walk saw it.
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except OSError as e:
            failed(e)
            return
        with os.fdopen(fd, 'rb') as f:
            if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                return
            try:
                while len(found) < len(markers):
                    block = f.read(args.chunk)
                    if not block:
                        break
                    out['bytes'] += len(block)
                    data = tail + block
                    found.update(k for k, m in markers if m in data)
                    tail = data[-keep:]
            except OSError as e:
                failed(e)
                return
        out['files'] += 1
        if path in out['expected']:
            out['expected'][path] = True
        if hook:
            out['hook_files'].append(path)
            if 'hook' in found:
                out['hooks'].append(path)
        for k in CONTENT:
            if k in found:
                out['content'][k].append(path)

    for top, dirs, files in os.walk(root, onerror=failed):
        dirs[:] = sorted(d for d in dirs if os.path.join(top, d) not in skip)
        files = sorted(f for f in files if os.path.join(top, f) not in skip)
        for name in dirs + files:
            if name in NAMES:
                out['names'].append(os.path.join(top, name))
            elif 'acme' in name.lower():
                out['acme_like'].append(os.path.join(top, name))
        for name in files:
            path = os.path.join(top, name)
            try:
                if not stat.S_ISREG(os.lstat(path).st_mode):
                    continue
            except OSError as e:
                failed(e)
                continue
            read(path)
    out['seconds'] = round(time.monotonic() - begin, 1)
    print(json.dumps(out, indent=1, sort_keys=True))


if __name__ == '__main__':
    main()
