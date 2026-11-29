FROM ubuntu:22.04
RUN apt-get update && apt-get install -y --no-install-recommends \
        wget unzip ca-certificates python3 libfontconfig1 libx11-6 libxcursor1 \
        libxinerama1 libxi6 libxrandr2 libgl1 && rm -rf /var/lib/apt/lists/*
RUN wget -q https://github.com/godotengine/godot/releases/download/4.3-stable/Godot_v4.3-stable_linux.x86_64.zip -O /tmp/g.zip \
 && unzip -q /tmp/g.zip -d /opt && mv /opt/Godot_v4.3-stable_linux.x86_64 /usr/local/bin/godot && rm /tmp/g.zip
WORKDIR /app
COPY . /app
RUN godot --headless --path /app --import || true
# Godot's WebSocket relay on 9081 + proxy.py on the platform's $PORT.
# proxy.py answers HTTP health checks with 200 and forwards WebSocket upgrades
# to Godot (a bare Godot WS server never answers a plain GET, so the platform
# replied 502 to every request).
ENV WS_PORT=9081
CMD ["sh", "-c", "godot --headless --path /app -- --server --port=${WS_PORT} & sleep 2; exec python3 /app/proxy.py"]
