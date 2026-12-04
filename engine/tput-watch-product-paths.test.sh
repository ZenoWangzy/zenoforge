#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

python3 - "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/bin/tput-watch" <<'PY'
import importlib.machinery
import importlib.util
import os
import subprocess
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(sys.argv[1]))

apps_timestamp = 1700000000
lib_timestamp = 1700000100
log_output = (
    f"COMMIT\tapps-sha\t{apps_timestamp}\napps/a.ts\n"
    f"COMMIT\tlib-sha\t{lib_timestamp}\nlib/b.ts\n"
)


def product_commit_age(prefixes, variable="ZF_PRODUCT_PATH_PREFIXES"):
    os.environ.pop("ZF_PRODUCT_PATH_PREFIXES", None)
    os.environ.pop("ZF_PRODUCT_PREFIXES", None)
    if prefixes is not None:
        os.environ[variable] = prefixes
    loader = importlib.machinery.SourceFileLoader("tput_watch", sys.argv[1])
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)

    def command(args, cwd=None, timeout=20):
        if args[1] == "rev-parse":
            return subprocess.CompletedProcess(args, 0, "deployed-sha\n", "")
        if args[1] == "merge-base":
            return subprocess.CompletedProcess(args, 0, "", "")
        if args[1] == "log":
            return subprocess.CompletedProcess(args, 0, log_output, "")
        raise AssertionError(f"unexpected command: {args}")

    module.command = command
    return module.product_commit_age("deployed-sha")


assert product_commit_age(None) == (1, float(apps_timestamp))
assert product_commit_age("lib/") == (1, float(lib_timestamp))
assert product_commit_age("lib/", "ZF_PRODUCT_PREFIXES") == (1, float(lib_timestamp))
assert product_commit_age("") == (1, float(apps_timestamp))
PY

printf '%s\n' 'tput-watch-product-paths.test.sh: pass'
