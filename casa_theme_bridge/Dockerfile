FROM python:3.15-slim
RUN pip install --no-cache-dir yt-dlp && \
    apt-get update && apt-get install -y --no-install-recommends curl unzip ffmpeg && \
    DENO_INSTALL=/usr/local sh -c "curl -fsSL https://deno.land/install.sh | sh" && \
    apt-get purge -y curl unzip && rm -rf /var/lib/apt/lists/*
