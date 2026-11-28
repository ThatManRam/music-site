FROM python:3.12-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg curl ca-certificates unzip \
    && rm -rf /var/lib/apt/lists/*

# deno is used by yt-dlp to solve YouTube JS challenges
ENV DENO_INSTALL=/usr/local
RUN curl -fsSL https://deno.land/install.sh | sh -s -- -y

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py ./
COPY templates ./templates
COPY static ./static

ENV MUSIC_STATE_DIR=/data/state \
    MUSIC_PATHS=/music \
    MUSIC_DENO_PATH=/usr/local/bin/deno \
    MUSIC_BIND=0.0.0.0 \
    MUSIC_PORT=5000 \
    PYTHONUNBUFFERED=1

VOLUME ["/data/state", "/music"]
EXPOSE 5000

CMD ["gunicorn", "--workers", "1", "--threads", "4", "--bind", "0.0.0.0:5000", \
     "--access-logfile", "-", "--error-logfile", "-", "app:app"]
