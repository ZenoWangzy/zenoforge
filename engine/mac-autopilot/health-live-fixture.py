import importlib
import sys
from datetime import datetime, timezone


module_name = sys.argv.pop(1)
index = sys.argv.index('--now')
frozen = datetime.fromisoformat(sys.argv[index + 1].replace('Z', '+00:00'))
del sys.argv[index:index + 2]
module = importlib.import_module(module_name)

if module_name == 'quota_spend':
    popen = module.subprocess.Popen

    def popen_frozen(command, *popen_args, **kwargs):
        frozen_command = [sys.executable, __file__, 'node_health', *command[2:], '--now', frozen.isoformat()]
        return popen(frozen_command, *popen_args, **kwargs)

    module.subprocess.Popen = popen_frozen


class FrozenDateTime(datetime):
    @classmethod
    def now(cls, tz=None):
        return frozen.astimezone(tz) if tz else frozen.astimezone(timezone.utc).replace(tzinfo=None)


module.datetime = FrozenDateTime
result = module.main()
if result:
    sys.exit(result)
