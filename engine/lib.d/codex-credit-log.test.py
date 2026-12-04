import importlib.util
from datetime import datetime, timedelta, timezone
from pathlib import Path
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("codex_credit_log", ROOT / "codex-credit-log.py")
CREDIT_LOG = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(CREDIT_LOG)


class CodexCreditLogTest(unittest.TestCase):
    def test_append_removes_old_days_and_keeps_cutoff_day_and_newer_rows(self):
        now = datetime.now(timezone.utc).replace(microsecond=0)
        cutoff_day = now.date() - timedelta(days=365)
        newer_day = cutoff_day + timedelta(days=1)
        older_day = cutoff_day - timedelta(days=1)
        old_row = f"{older_day.isoformat()}T23:59:59Z\treview\told\tbalance=20\tspent=5"
        cutoff_row = f"{cutoff_day.isoformat()}T00:00:00Z\treview\tcutoff\tbalance=19\tspent=6"
        newer_row = f"{newer_day.isoformat()}T12:00:00Z\tarbiter\tnewer\tbalance=18\tspent=7"
        current_row = f"{now.strftime('%Y-%m-%dT%H:%M:%SZ')}\treview\tcurrent\tbalance=29000.5\tspent=582"

        with tempfile.TemporaryDirectory() as directory:
            log_path = Path(directory) / "codex-credits.log"
            log_path.write_text("\n".join((old_row, cutoff_row, newer_row)) + "\n", encoding="utf-8")

            CREDIT_LOG.append_credit_record(log_path, "review", "current", "29000.5", "582", now)

            self.assertEqual(log_path.read_text(encoding="utf-8").splitlines(), [cutoff_row, newer_row, current_row])


if __name__ == "__main__":
    unittest.main()
