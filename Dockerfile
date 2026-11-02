FROM python:3.12-slim
WORKDIR /app
COPY requirements.lock ./
RUN pip install --no-cache-dir -r requirements.lock
COPY pyproject.toml alembic.ini ./
COPY myrss ./myrss
COPY migrations ./migrations
RUN pip install --no-deps . && useradd --create-home app
USER app
EXPOSE 8000
CMD ["uvicorn", "myrss.api:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"]
