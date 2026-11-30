#!/usr/bin/env python3
import fnmatch
import re
import subprocess
import sys

CALL = re.compile(r'''(?:zf_config_file|sched_config_file|zfConfigFile|zfConfigJson|zf_config_json)\s*\(?\s*(["'`]?)([^"'`\s,)]+)\1''')
DYNAMIC = re.compile(r'\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*')


def relevant(repo, head, paths):
    for path in paths:
        if fnmatch.fnmatchcase(path, 'engine/land-direct-main*.sh') or path == 'tools/pin-vecta.sh':
            return True
    candidates = [path.removeprefix('engine/') for path in paths if path.startswith('engine/')]
    if not candidates:
        return False
    for ref in ('origin/main', head):
        result = subprocess.run(
            ['git', '-C', repo, 'grep', '-I', '-l', '-z', '-e', 'zf_config_file', '-e', 'sched_config_file',
             '-e', 'zfConfigFile', '-e', 'zfConfigJson', '-e', 'zf_config_json', ref, '--', 'engine',
             ':(exclude,glob)engine/**/*.test.*', ':(exclude,glob)engine/**/test-*', ':(exclude,glob)engine/**/*.env'],
            capture_output=True,
        )
        if result.returncode not in (0, 1):
            raise RuntimeError(result.stderr.decode(errors='replace').strip() or f'cannot inspect config references at {ref}')
        blobs = [name for name in result.stdout.split(b'\0') if name]
        if not blobs:
            continue
        batch = subprocess.run(['git', '-C', repo, 'cat-file', '--batch'], input=b'\n'.join(blobs) + b'\n', capture_output=True, check=True)
        position = 0
        for _ in blobs:
            end = batch.stdout.index(b'\n', position)
            header = batch.stdout[position:end].split()
            if len(header) != 3 or header[1] != b'blob':
                raise RuntimeError(f'cannot read config references at {ref}')
            length = int(header[2])
            content = batch.stdout[end + 1:end + 1 + length].decode('utf-8', errors='ignore')
            position = end + 2 + length
            for _, arg in CALL.findall(content):
                if arg.startswith(('$', '/', '-')) or '/' not in arg and '.' not in arg:
                    continue
                pattern = DYNAMIC.sub('*', arg)
                if any(fnmatch.fnmatchcase(candidate, pattern) for candidate in candidates):
                    return True
    return False


def main():
    if len(sys.argv) < 3:
        return 2
    try:
        print('yes' if relevant(sys.argv[1], sys.argv[2], sys.argv[3:]) else 'no')
    except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError) as error:
        print(f'zf-pin-scope: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
