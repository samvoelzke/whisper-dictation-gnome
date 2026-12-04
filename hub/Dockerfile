FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1 HUB_DATA=/data
RUN apt-get update && apt-get install -y --no-install-recommends ffmpeg && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app/hub.py /app/hub.py
RUN printf '#!/bin/sh\nexec python /app/hub.py "$@"\n' > /usr/local/bin/hub && chmod +x /usr/local/bin/hub
EXPOSE 8765
CMD ["hub", "serve"]
