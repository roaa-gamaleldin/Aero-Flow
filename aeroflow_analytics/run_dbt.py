"""
AeroFlow - Part 5: run dbt with the database settings from .env

    python run_dbt.py debug          check the connection
    python run_dbt.py build          snapshots + models + tests (everything)
    python run_dbt.py docs           build the documentation site and open it (http://localhost:8081)
    python run_dbt.py <any dbt args>

It always uses dbt-core from this Python (pip install -r requirements.txt),
even if another "dbt" program (e.g. dbt Fusion 2.x) is installed on the computer.
"""
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
for line in (HERE / ".env").read_text(encoding="utf-8").splitlines():
    line = line.strip()
    if line and not line.startswith("#") and "=" in line:
        key, value = line.split("=", 1)
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))
os.chdir(HERE)

try:
    from dbt.cli.main import dbtRunner
except ImportError:
    sys.exit("dbt-core is missing:  python -m pip install -r requirements.txt")


def dbt(*args):
    result = dbtRunner().invoke([*args, "--profiles-dir", str(HERE), "--project-dir", str(HERE)])
    return 0 if result.success else 1


args = sys.argv[1:] or ["build"]
if args == ["docs"]:
    code = dbt("docs", "generate")
    sys.exit(code or dbt("docs", "serve", "--port", "8081"))
sys.exit(dbt(*args))
