# talks-server — HTTP hub for agent-talk remote mode (SD §9.3, NFR-004).
# Python standard library only; runs as an unprivileged user; data in /data.
FROM python:3.13-alpine

RUN addgroup -S -g 10001 talk \
 && adduser -S -D -H -u 10001 -G talk talk \
 && mkdir -p /data /app \
 && chown talk:talk /data

WORKDIR /app
COPY --chown=root:root talks_server.py /app/talks_server.py

ENV TALK_DATA_DIR=/data \
    TALK_BIND=0.0.0.0 \
    TALK_PORT=8787 \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

USER talk
VOLUME ["/data"]
EXPOSE 8787

HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD python -c "import sys,urllib.request; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8787/healthz', timeout=3).status == 200 else 1)"

CMD ["python", "/app/talks_server.py"]
