#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
python3 - "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" <<'PY'
import importlib.machinery
import importlib.util
import os
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch

script = Path(sys.argv[1]) / 'bin' / 'tput-watch'

def load_watch(release_unit):
    with patch.dict(os.environ):
        if release_unit is None:
            os.environ.pop('ZF_RELEASE_UNIT', None)
        else:
            os.environ['ZF_RELEASE_UNIT'] = release_unit
        loader = importlib.machinery.SourceFileLoader('tput_watch', str(script))
        spec = importlib.util.spec_from_file_location('tput_watch', script, loader=loader)
        watch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(watch)
    return watch

def capture_deployed_marker(watch):
    calls = []

    def command(args, **kwargs):
        calls.append(args)
        return subprocess.CompletedProcess(args, 0, stdout='', stderr='')

    watch.command = command
    assert watch.deployed_marker() is None
    return calls

custom = load_watch('other-batch')
custom_calls = capture_deployed_marker(custom)
assert custom_calls[0][custom_calls[0].index('-u') + 1] == 'other-batch'
assert custom.release_is_running([{'ActiveState': 'active', 'Id': 'other-batch.service'}])

default = load_watch(None)
default_calls = capture_deployed_marker(default)
assert default_calls[0][default_calls[0].index('-u') + 1] == 'vecta-release-batch'
assert default.release_is_running([{'ActiveState': 'active', 'Id': 'vecta-release-batch.service'}])
assert default.release_is_running([{'ActiveState': 'active', 'Id': 'release-loop-next.service'}])
print('tput-watch-release-unit.test.sh: pass')
PY
