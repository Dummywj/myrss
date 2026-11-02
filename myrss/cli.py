import argparse
import logging
import secrets

from sqlalchemy import select
from sqlalchemy.orm import Session

from myrss.auth import digest
from myrss.db import engine
from myrss.models import ApiToken, User, now


def main():
    parser = argparse.ArgumentParser(prog="myrss")
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("token-create")
    create.add_argument("--user", default="owner")
    create.add_argument("--name", default="client")
    commands.add_parser("token-list")
    revoke = commands.add_parser("token-revoke")
    revoke.add_argument("id")
    commands.add_parser("worker")
    commands.add_parser("status")
    commands.add_parser("cleanup")
    args = parser.parse_args()
    if args.command in {"status", "cleanup"}:
        import json

        from myrss.maintenance import cleanup, status

        if args.command == "cleanup":
            cleanup()
        else:
            print(json.dumps(status(), ensure_ascii=False))
        return
    if args.command == "worker":
        logging.basicConfig(level=logging.INFO)
        from myrss.worker import run

        run()
        return
    with Session(engine()) as db:
        if args.command == "token-create":
            user = db.scalar(select(User).where(User.name == args.user))
            if not user:
                user = User(name=args.user)
                db.add(user)
                db.flush()
            value = secrets.token_urlsafe(32)
            token = ApiToken(owner_id=user.id, name=args.name, digest=digest(value))
            db.add(token)
            db.commit()
            print(f"Token ID: {token.id}\nToken (shown once): {value}")
        elif args.command == "token-list":
            for token in db.scalars(select(ApiToken).order_by(ApiToken.created_at)):
                print(token.id, token.name, "revoked" if token.revoked_at else "active")
        else:
            token = db.get(ApiToken, args.id)
            if not token:
                parser.error("token not found")
            token.revoked_at = now()
            db.commit()
