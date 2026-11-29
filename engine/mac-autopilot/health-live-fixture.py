import importlib
import sys
from datetime import datetime, timezone


module_name = sys.argv.pop(1)
index = sys.argv.index('--now')
frozen = datetime.fromisoformat(sys.argv[index + 1].replace('Z', '+00:00'))
del sys.argv[index:index + 2]
module = importlib.import_module(module_name)

if module_name == 'quota_spend':
    run = module.subprocess.run

    def run_frozen(command, **kwargs):
        return run([sys.executable, __file__, 'node_health', *command[2:], '--now', frozen.isoformat()], **kwargs)

    module.subprocess.run = run_frozen


class FrozenDateTime(datetime):
    @classmethod
    def now(cls, tz=None):
        return frozen.astimezone(tz) if tz else frozen.astimezone(timezone.utc).replace(tzinfo=None)


module.datetime = FrozenDateTime
result = module.main()
if result:
    sys.exit(result)
