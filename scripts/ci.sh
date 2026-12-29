#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
export PYTHONPATH="$PWD${PYTHONPATH:+:$PYTHONPATH}"

python=python3
for environment in .venv venv; do
    if [[ -x "$environment/bin/python" ]]; then
        python="$environment/bin/python"
        break
    fi
done

if ! "$python" -c 'import sys; sys.exit(sys.version_info < (3, 12))' ||
   ! "$python" -c 'import alembic, pytest, ruff' 2>/dev/null; then
    echo 'CI requires Python 3.12+ and the dependencies in requirements.lock.' >&2
    exit 1
fi

echo 'Running Ruff'
"$python" -m ruff check myrss tests migrations scripts

echo 'Checking installed dependencies'
"$python" -m pip check
"$python" scripts/check_runtime_imports.py

if [[ -z "${MYRSS_TEST_DATABASE_URL:-}" ]]; then
    if ! command -v docker >/dev/null; then
        echo 'Start Docker or set MYRSS_TEST_DATABASE_URL to a dedicated PostgreSQL test database.' >&2
        exit 1
    fi

    echo 'Starting temporary PostgreSQL'
    postgres_container=$(docker run --detach --rm --publish 127.0.0.1::5432 \
        --env POSTGRES_USER=myrss --env POSTGRES_PASSWORD=myrss_ci \
        --env POSTGRES_DB=myrss_test postgres:18-alpine)
    trap 'docker rm -f "$postgres_container" >/dev/null 2>&1 || true' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    attempts=0
    until docker exec "$postgres_container" pg_isready -h 127.0.0.1 -U myrss -d myrss_test >/dev/null; do
        attempts=$((attempts + 1))
        if [[ "$attempts" -ge 30 ]]; then
            echo 'Temporary PostgreSQL did not become ready.' >&2
            exit 1
        fi
        sleep 1
    done

    address=$(docker port "$postgres_container" 5432/tcp)
    export MYRSS_TEST_DATABASE_URL="postgresql+psycopg://myrss:myrss_ci@$address/myrss_test"
fi

# pytest truncates tables. Validate the URL before either pytest or Alembic uses it.
if ! "$python" -c '
import os
import sys
from sqlalchemy.engine import make_url
from sqlalchemy.exc import ArgumentError

try:
    url = make_url(os.environ["MYRSS_TEST_DATABASE_URL"])
    valid = (
        url.get_backend_name() == "postgresql"
        and (url.database or "").endswith("_test")
        and "dbname" not in url.query
    )
except (ArgumentError, ValueError):
    valid = False
sys.exit(0 if valid else 1)
'; then
    echo 'MYRSS_TEST_DATABASE_URL must be a PostgreSQL URL with a database name ending in _test.' >&2
    exit 1
fi
export MYRSS_DATABASE_URL="$MYRSS_TEST_DATABASE_URL"

echo 'Running pytest'
# The session fixture upgrades the test database to head before running tests.
PYTEST_ADDOPTS='' PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 "$python" -m pytest -q

echo 'Checking Alembic for schema drift'
"$python" -m alembic check
