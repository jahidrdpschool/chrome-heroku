FROM debian:bookworm-slim

LABEL description="Low-RAM Google Chrome with TigerVNC (Xtigervnc) and noVNC for Heroku Container Stack"

ARG DEBIAN_FRONTEND=noninteractive

ENV DISPLAY=:0 \
    PORT=8080 \
    HOME=/tmp \
    TMPDIR=/tmp \
    XDG_CONFIG_HOME=/tmp/.config \
    XDG_CACHE_HOME=/tmp/.cache \
    XDG_RUNTIME_DIR=/tmp/.run \
    NO_AT_BRIDGE=1 \
    VNC_TITLE="Chrome" \
    VNC_RESOLUTION="1024x576" \
    VNC_SHARED=0 \
    VNC_FRAMERATE=20 \
    MEMORY_LIMIT_MB=850 \
    CHROME_JS_MAX_MB=192 \
    CHROME_RENDERER_LIMIT=1 \
    CHROME_DISABLE_EXTENSIONS=1 \
    CHROME_ENABLE_SYNC=0 \
    CHROME_START_URL="about:blank" \
    LC_ALL=C.UTF-8 \
    LANG=C.UTF-8 \
    TZ=UTC

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      bash \
      ca-certificates \
      tzdata \
      wget \
      gnupg \
      tigervnc-standalone-server \
      tigervnc-tools \
      openbox \
      xclip \
      python3-websockify \
      xfonts-base \
      x11-xkb-utils \
      xkb-data \
      libatomic1 \
      libu2f-udev \
      xdg-utils \
      fonts-liberation \
      fonts-dejavu-core \
      fonts-lohit-beng-bengali && \
    mkdir -p /usr/share/keyrings && \
    wget -qO- https://dl.google.com/linux/linux_signing_key.pub | \
      gpg --batch --yes --dearmor -o /usr/share/keyrings/google-chrome.gpg && \
    echo "deb [arch=amd64 signed-by=/usr/share/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" \
      > /etc/apt/sources.list.d/google-chrome.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends google-chrome-stable && \
    rm -f /etc/apt/sources.list.d/google-chrome.list /usr/share/keyrings/google-chrome.gpg && \
    apt-get purge -y --auto-remove wget gnupg && \
    ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime && \
    echo "${TZ}" > /etc/timezone && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* && \
    (command -v Xtigervnc >/dev/null || command -v Xvnc >/dev/null) && \
    (command -v vncpasswd >/dev/null || command -v tigervncpasswd >/dev/null) && \
    command -v google-chrome-stable >/dev/null && \
    google-chrome-stable --version && \
    if ldd /opt/google/chrome/chrome | grep "not found"; then \
      echo "ERROR: Missing shared libraries for Google Chrome." >&2; \
      exit 1; \
    fi && \
    command -v xclip >/dev/null && \
    command -v openbox >/dev/null && \
    useradd -m -u 1001 -s /bin/bash appuser

COPY rootfs/ /

RUN sed -i 's/\r$//' /entrypoint.sh /novnc-proxy.py && \
    chmod 0755 /entrypoint.sh /novnc-proxy.py && \
    chmod -R a+rX /opt/novnc /etc/opt/chrome && \
    python3 -m py_compile /novnc-proxy.py && \
    rm -rf /__pycache__ && \
    python3 -c "from websockify.websocketproxy import ProxyRequestHandler, WebSocketProxy"

USER 1001

ENTRYPOINT ["/entrypoint.sh"]
