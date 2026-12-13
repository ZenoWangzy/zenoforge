import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dashboard_payload

json.dump(dashboard_payload.read_dashboard_details(sys.argv[1]), sys.stdout, ensure_ascii=False, separators=(",", ":"))
sys.stdout.write("\n")
