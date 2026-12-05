pin-vecta: result=prepared landed=no

## CI failures from run 47422042076

- `engine/shortcut-ratchet.test.sh`:
  > shortcut-ratchet.test.sh: current tree fails: REFUSAL found="engine/bin/worker-remote.py has 1 shortcut comments, baseline in tools/shortcut-baseline.txt is 0"
- `engine/bin/worker.test.sh`:
  > FAIL: zf-stop did not stop the remote run
- `engine/size-ratchet.test.sh`:
  > size-ratchet.test.sh: current tree fails: REFUSAL found="engine/bin/worker-remote.py has 812 lines, over the 800-line cap and not in the baseline"

## Fixes

- Removed the new shortcut comment while moving backend admission checks into `engine/bin/worker_remote_admission.py`.
- Ran the Luna admission call in the task's remote scope and recorded that scope before probing. The worker exits on a stop marker before it can fall back to a local run.
- `engine/bin/worker-remote.py` is now 790 lines; no ratchet baseline was raised.

## Local check

- `bash engine/bin/worker.test.sh` returned `rc=1` before reaching the remote stop case: `builtin-failure returned rc=124, expected rc=1` at the test's four second timeout. Retries with timeout overrides also returned `rc=1` in earlier lifecycle cases, so PR CI remains the receipt for the remote stop change.
