"""Export deterministic JSON schemas from the versioned Python contracts."""

import json
from pathlib import Path

from myrss.agent_contract import BrowserResult, BrowserTask, FeedResult, FeedTask


def main():
    root = Path(__file__).resolve().parents[1] / "contracts"
    root.mkdir(exist_ok=True)
    for name, model in (
        ("browser-agent-task", BrowserTask),
        ("browser-agent-result", BrowserResult),
        ("browser-feed-task", FeedTask),
        ("browser-feed-result", FeedResult),
    ):
        schema = model.model_json_schema()
        schema["$schema"] = "https://json-schema.org/draft/2020-12/schema"
        (root / f"{name}.schema.json").write_text(
            json.dumps(schema, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )


if __name__ == "__main__":
    main()
