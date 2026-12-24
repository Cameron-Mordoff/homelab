FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    DEALMON_CONFIG=/config/watchlist.yaml \
    DEALMON_DB_PATH=/data/dealmon.db \
    HEALTH_PORT=8080

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY dealmon ./dealmon

# nobody:users, same as the rest of the Unraid containers
USER 99:100
VOLUME ["/data", "/config"]
EXPOSE 8080

HEALTHCHECK --interval=5m --timeout=10s --start-period=2m --retries=2 \
    CMD ["python", "-m", "dealmon", "--healthcheck"]

CMD ["python", "-m", "dealmon"]
