"""Administrator-only smoke check: explicitly collects after importing an OPML."""

import argparse
import json
import time
from pathlib import Path

import httpx


def wait(client, ident):
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        response = client.get(f"/api/v1/jobs/{ident}")
        response.raise_for_status()
        job = response.json()
        if job["status"] in {"succeeded", "partial_failed", "failed"}:
            if job["status"] != "succeeded":
                raise RuntimeError(f"Job {ident} ended as {job['status']}; inspect job items")
            return job
        time.sleep(2)
    raise RuntimeError("Worker did not finish within 120 seconds")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base-url", default="http://127.0.0.1:8000")
    parser.add_argument("--token-file", required=True)
    parser.add_argument("--opml", default="examples/subscriptions.opml")
    args = parser.parse_args()
    token = Path(args.token_file).read_text().strip()
    with httpx.Client(
        base_url=args.base_url,
        headers={"Authorization": "Bearer " + token},
        timeout=20,
        trust_env=False,
    ) as client:
        client.get("/health/ready").raise_for_status()
        with open(args.opml, "rb") as source:
            response = client.post("/api/v1/imports/opml", files={"file": source})
        response.raise_for_status()
        imported = wait(client, response.json()["id"])
        initial = client.post("/api/v1/refresh-jobs", json={})
        initial.raise_for_status()
        wait(client, initial.json()["id"])
        response = client.get("/api/v1/articles")
        response.raise_for_status()
        articles = response.json()["items"]
        if not articles:
            raise RuntimeError("No articles were collected")
        article = articles[0]
        client.get("/api/v1/articles/" + article["id"]).raise_for_status()
        route = "/api/v1/articles/" + article["id"] + "/state"
        # Restore the original state after checking a round trip.
        response = client.patch(route, json={"is_read": not article["is_read"]})
        response.raise_for_status()
        assert response.json()["is_read"] != article["is_read"]
        client.patch(route, json={"is_read": article["is_read"]}).raise_for_status()
        refreshed = client.post("/api/v1/refresh-jobs", json={})
        refreshed.raise_for_status()
        job = wait(client, refreshed.json()["id"])
        print(
            json.dumps(
                {
                    "status": "ok",
                    "import": imported["result"],
                    "articles_on_first_page": len(articles),
                    "refresh": job["result"],
                },
                ensure_ascii=False,
            )
        )


if __name__ == "__main__":
    main()
