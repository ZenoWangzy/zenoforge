#!/usr/bin/env python3
import ctypes
import errno
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys
import tempfile

libc = ctypes.CDLL(None, use_errno=True)
write_file = 1 << 1
truncate = 1 << 14
write_access = write_file | sum(1 << bit for bit in range(4, 15))


def syscall(number, *args):
    result = libc.syscall(number, *args)
    if result < 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))
    return result


def outside_git(path):
    result = subprocess.run(['git', '-C', str(path), 'rev-parse', '--git-dir'],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if result.returncode == 0:
        raise RuntimeError('writable location is inside a Git worktree or repository')


def within(path, root):
    try:
        path.relative_to(root)
    except ValueError:
        return False
    return True


def resolve_write_path(name, checkout, kind='report'):
    expanded = Path(os.path.expandvars(os.path.expanduser(name)))
    checkout = checkout.resolve(strict=True)
    raw_parts = expanded.parts if expanded.is_absolute() else Path.cwd().parts + expanded.parts
    checkout_parts = checkout.parts
    if raw_parts[:len(checkout_parts)] != checkout_parts:
        return expanded.resolve(strict=False)
    current = checkout
    for component in raw_parts[len(checkout_parts):]:
        if component in ('', '.'):
            continue
        if component == '..':
            if current == checkout:
                raise RuntimeError(f'{kind} path escapes checkout at ..')
            current = current.parent
            continue
        candidate = current / component
        try:
            resolved = candidate.resolve(strict=False)
        except (OSError, RuntimeError):
            raise RuntimeError(f'{kind} path cannot be resolved safely')
        if not within(resolved, checkout):
            raise RuntimeError(f'{kind} path escapes checkout at {component}')
        current = resolved
    return current


def output_file(name, checkout):
    path = resolve_write_path(name, checkout)
    outside_git(path.parent)
    flags = os.O_WRONLY | os.O_CREAT | getattr(os, 'O_NOFOLLOW', 0)
    fd = os.open(path, flags, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise RuntimeError('report must be a regular file without hard links')
    finally:
        os.close(fd)
    return path


def restrict(paths, files):
    if sys.platform != 'linux' or os.uname().machine not in {'x86_64', 'aarch64', 'arm64', 'riscv64'}:
        raise RuntimeError('Landlock is unavailable on this architecture')
    if syscall(444, 0, 0, 1) < 3:
        raise RuntimeError('Landlock ABI 3 or later is required')
    rules = ctypes.c_uint64(write_access)
    rules_fd = syscall(444, ctypes.byref(rules), ctypes.sizeof(rules), 0)
    class PathRule(ctypes.Structure):
        _pack_ = 1
        _fields_ = [('allowed', ctypes.c_uint64), ('parent', ctypes.c_int32)]
    try:
        for path, access in [(p, write_access) for p in paths] + [(p, write_file | truncate) for p in files] + [(Path('/dev/null'), write_file)]:
            path_fd = os.open(path, os.O_PATH | os.O_CLOEXEC)
            try:
                rule = PathRule(access, path_fd)
                syscall(445, rules_fd, 1, ctypes.byref(rule), 0)
            finally:
                os.close(path_fd)
        if libc.prctl(38, 1, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), 'cannot set no_new_privs')
        syscall(446, rules_fd, 0)
    finally:
        os.close(rules_fd)
    seccomp = ctypes.CDLL('libseccomp.so.2', use_errno=True)
    seccomp.seccomp_init.argtypes = [ctypes.c_uint32]
    seccomp.seccomp_init.restype = ctypes.c_void_p
    seccomp.seccomp_syscall_resolve_name.argtypes = [ctypes.c_char_p]
    seccomp.seccomp_syscall_resolve_name.restype = ctypes.c_int
    seccomp.seccomp_rule_add.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int, ctypes.c_uint]
    seccomp.seccomp_load.argtypes = [ctypes.c_void_p]
    seccomp.seccomp_release.argtypes = [ctypes.c_void_p]
    context = seccomp.seccomp_init(0x7fff0000)
    if not context:
        raise RuntimeError('cannot initialize seccomp')
    try:
        for name in ('chmod', 'fchmod', 'fchmodat', 'fchmodat2', 'chown', 'fchown', 'fchownat', 'lchown',
                     'utime', 'utimes', 'futimesat', 'utimensat', 'setxattr', 'lsetxattr', 'fsetxattr',
                     'removexattr', 'lremovexattr', 'fremovexattr', 'ptrace', 'process_vm_writev'):
            number = seccomp.seccomp_syscall_resolve_name(name.encode())
            if number >= 0 and seccomp.seccomp_rule_add(context, 0x00050000 | errno.EPERM, number, 0) != 0:
                raise RuntimeError('cannot configure seccomp')
        if seccomp.seccomp_load(context) != 0:
            raise RuntimeError('cannot enforce seccomp')
    finally:
        seccomp.seccomp_release(context)


def copy_if_present(source, destination):
    if source.is_file():
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, destination)
        destination.chmod(0o600)


def main():
    provider, repo, capture, *command = sys.argv[1:]
    if not command or provider not in {'codex', 'zcode'}:
        raise RuntimeError('invalid read-only worker command')
    checkout = Path(repo).resolve(strict=True)
    tmp = resolve_write_path(os.environ['TMPDIR'], checkout, 'temporary directory').resolve(strict=True)
    outside_git(tmp)
    files = [output_file(name, checkout) for name in (capture, os.environ.get('ZF_WORKER_REPORT', '')) if name]
    original_home = Path(os.environ['HOME'])
    original_codex_home = Path(os.environ.get('CODEX_HOME', original_home / '.codex'))
    with tempfile.TemporaryDirectory(prefix='read-only-', dir=tmp) as temp:
        home = Path(temp) / 'home'
        home.mkdir()
        runtime_tmp = Path(temp) / 'tmp'
        runtime_tmp.mkdir()
        codex_home = home / '.codex'
        codex_home.mkdir()
        credentials = Path(os.environ.get('ZCODE_CREDENTIALS_FILE', original_home / '.zcode/v2/credentials.json'))
        for source, destination in (
            (credentials, home / '.zcode/v2/credentials.json'),
            (original_home / '.zcode/cli/config.json', home / '.zcode/cli/config.json'),
            (original_codex_home / 'auth.json', codex_home / 'auth.json'),
            (original_codex_home / 'config.toml', codex_home / 'config.toml'),
        ):
            copy_if_present(source, destination)
        env = os.environ.copy()
        env.update(HOME=str(home), TMPDIR=str(runtime_tmp), CODEX_HOME=str(codex_home),
                   ZCODE_CREDENTIALS_FILE=str(home / '.zcode/v2/credentials.json'))
        for key in ('XDG_CONFIG_HOME', 'XDG_CACHE_HOME', 'XDG_DATA_HOME', 'GH_TOKEN', 'GITHUB_TOKEN'):
            env.pop(key, None)
        started_file = os.environ.get('ZF_WORKER_STARTED_FILE') or None
        if started_file:
            ready_read, ready_write = os.pipe()
            release_read, release_write = os.pipe()
        pid = os.fork()
        if pid == 0:
            if started_file:
                os.close(ready_read)
                os.close(release_write)
            try:
                restrict([Path(temp)], files)
                os.chdir(checkout)
                if started_file:
                    os.write(ready_write, b'1')
                    os.close(ready_write)
                    if os.read(release_read, 1) != b'1':
                        os._exit(74)
                    os.close(release_read)
                os.execvpe(command[0], command, env)
            except (OSError, RuntimeError) as error:
                print(f'worker: read-only enforcement unavailable: {error}', file=sys.stderr)
                os._exit(126)
        def forward(signum, _frame):
            try:
                os.kill(pid, signum)
            except ProcessLookupError:
                pass
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, forward)
        start_status = 0
        if started_file:
            os.close(ready_write)
            os.close(release_read)
            ready = os.read(ready_read, 1)
            os.close(ready_read)
            if ready == b'1':
                try:
                    Path(started_file).touch()
                except OSError:
                    print('worker: cannot record backend start', file=sys.stderr)
                    start_status = 74
                    try:
                        os.write(release_write, b'0')
                    except OSError:
                        pass
                else:
                    try:
                        os.write(release_write, b'1')
                    except OSError:
                        pass
            os.close(release_write)
        _, status = os.waitpid(pid, 0)
        result = os.waitstatus_to_exitcode(status)
        return start_status or (result if result >= 0 else 128 - result)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, RuntimeError, KeyError) as error:
        print(f'worker: read-only enforcement unavailable: {error}', file=sys.stderr)
        sys.exit(126)
