"""Export the HTTP contract without starting a server or connecting to the database."""

import json
from pathlib import Path

from myrss.api import app


def main():
    destination = Path(__file__).resolve().parents[1] / "contracts/http-api.openapi.json"
    destination.write_text(
        json.dumps(app.openapi(), ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    print(destination.relative_to(destination.parents[1]))


if __name__ == "__main__":
    main()
