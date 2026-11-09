"""Low frequency unauthenticated HTTP recording; never invokes a browser."""

import argparse
import hashlib
import json
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "tests/fixtures/model_eval/raw"
SOURCES = [
    ("yahah-97", "https://www.zhihu.com/api/v4/members/yahah-97/activities?limit=5"),
    ("91-53-41-34", "https://www.zhihu.com/api/v4/members/91-53-41-34/activities?limit=5"),
    ("deepseek-75", "https://www.zhihu.com/api/v4/members/deepseek-75/activities?limit=5"),
    ("67079745", "https://api.bilibili.com/x/space/arc/search?mid=67079745&pn=1&ps=5"),
    ("38061207", "https://api.bilibili.com/x/space/arc/search?mid=38061207&pn=1&ps=5"),
]
if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--kind", choices=["api", "pages"], default="api")
    args = parser.parse_args()
    if args.kind == "pages":
        OUT = ROOT / "tests/fixtures/model_eval/pages"
        SOURCES = [
            (
                creator,
                f"https://www.zhihu.com/people/{creator}/activities"
                if index < 3
                else f"https://api.bilibili.com/x/polymer/web-dynamic/v1/feed/space?host_mid={creator}",
            )
            for index, (creator, _) in enumerate(SOURCES)
        ]
    OUT.mkdir(parents=True, exist_ok=True)
    records = []
    for creator, url in SOURCES:
        dest = OUT / f"{creator}.body"
        r = subprocess.run(
            [
                "curl",
                "--silent",
                "--show-error",
                "--location",
                "--max-time",
                "30",
                "--user-agent",
                "myrss-offline-eval/1.0",
                "--output",
                str(dest),
                "--write-out",
                "%{http_code}",
                url,
            ],
            capture_output=True,
            text=True,
        )
        records.append(
            dict(
                creator=creator,
                url=url,
                http_status=r.stdout,
                returncode=r.returncode,
                sha256=hashlib.sha256(dest.read_bytes()).hexdigest() if dest.exists() else None,
                captured_at=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            )
        )
        print(creator, r.stdout, dest.stat().st_size if dest.exists() else 0, flush=True)
        time.sleep(2)
    (OUT / "manifest.json").write_text(json.dumps(records, indent=2) + "\n")
