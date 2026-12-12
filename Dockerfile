FROM python:3.12-slim
WORKDIR /app
COPY requirements.lock ./
RUN pip install --no-cache-dir -r requirements.lock
COPY pyproject.toml alembic.ini ./
COPY myrss ./myrss
COPY migrations ./migrations
COPY scripts/check_runtime_imports.py scripts/anthropic-sources.json ./scripts/
RUN pip install --no-deps . && pip check && python scripts/check_runtime_imports.py \
    && useradd --create-home app \
    && mkdir -p /data/images /data/claude-chat && chown app:app /data/images /data/claude-chat
USER app
EXPOSE 8000
CMD ["uvicorn", "myrss.api:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"]
