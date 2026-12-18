#!/usr/bin/env bash
set -uo pipefail

# Configurable cgroup/proc paths (overridable for tests)
CGROUP_V2_STAT="${CGROUP_V2_STAT:-/sys/fs/cgroup/memory.stat}"
CGROUP_V2_CUR="${CGROUP_V2_CUR:-/sys/fs/cgroup/memory.current}"
CGROUP_V2_SWAP="${CGROUP_V2_SWAP:-/sys/fs/cgroup/memory.swap.current}"
CGROUP_V1_STAT="${CGROUP_V1_STAT:-/sys/fs/cgroup/memory/memory.stat}"
PROC_ROOT="${PROC_ROOT:-/proc}"

render_novnc_title() {
  local html_path="$1" title="$2"
  python3 -c '
import html, pathlib, sys
p = pathlib.Path(sys.argv[1])
safe = html.escape(sys.argv[2], quote=True)
p.write_text(p.read_text(encoding="utf-8").replace("$DESKTOP", safe), encoding="utf-8")
' "$html_path" "$title"
}

clamp_int() {
  local val="$1" def="$2" min="$3" max="$4" name="$5"
  if [[ ! "$val" =~ ^[0-9]+$ ]]; then
    echo "[entrypoint] Warning: invalid ${name}='${val}'; using ${def}." >&2
    printf '%s' "$def"
    return
  fi
  val=$((10#$val))
  if (( val < min )); then
    echo "[entrypoint] Warning: ${name}=${val} below ${min}; clamping to ${min}." >&2
    printf '%s' "$min"
  elif (( val > max )); then
    echo "[entrypoint] Warning: ${name}=${val} above ${max}; clamping to ${max}." >&2
    printf '%s' "$max"
  else
    printf '%s' "$val"
  fi
}

parse_resolution() {
  local raw="$1"
  if [[ ! "$raw" =~ ^([0-9]{3,4})x([0-9]{3,4})$ ]]; then
    echo "[entrypoint] Warning: invalid VNC_RESOLUTION='${raw}'; using 1024x576." >&2
    printf '1024x576'
    return
  fi
  local w h
  w="$(clamp_int "${BASH_REMATCH[1]}" 1024 640 1920 "VNC_RESOLUTION width")"
  h="$(clamp_int "${BASH_REMATCH[2]}" 576 480 1080 "VNC_RESOLUTION height")"
  printf '%sx%s' "$w" "$h"
}

get_dyno_mem_mb() {
  # cgroup v2: anon RSS + swap (excludes clean page cache, matching Heroku R14/R15)
  if [[ -r "$CGROUP_V2_STAT" && -r "$CGROUP_V2_CUR" ]]; then
    local anon=0 swap=0
    anon="$(awk '/^anon / { print $2; exit }' "$CGROUP_V2_STAT" 2>/dev/null || echo 0)"
    if [[ -r "$CGROUP_V2_SWAP" ]]; then
      swap="$(cat "$CGROUP_V2_SWAP" 2>/dev/null || echo 0)"
    fi
    [[ "$anon" =~ ^[0-9]+$ ]] || anon=0
    [[ "$swap" =~ ^[0-9]+$ ]] || swap=0
    printf '%d\n' $(( (anon + swap) / 1048576 ))
    return
  fi

  # cgroup v1: total_rss + total_swap (excludes page cache)
  if [[ -r "$CGROUP_V1_STAT" ]]; then
    awk '
      /^total_rss /  { tr = $2; has_tr = 1 }
      /^total_swap / { ts = $2; has_ts = 1 }
      /^rss /        { r = $2 }
      /^swap /       { s = $2 }
      END {
        rss = has_tr ? tr : r
        swp = has_ts ? ts : s
        printf "%d\n", int((rss + swp) / 1048576)
      }
    ' "$CGROUP_V1_STAT" 2>/dev/null || printf '0\n'
    return
  fi

  # Fallback: sum Pss + SwapPss across readable processes (avoids double-counting shared libs)
  local files=() f
  for f in "${PROC_ROOT}"/[0-9]*/smaps_rollup; do
    [[ -r "$f" ]] && files+=("$f")
  done
  if (( ${#files[@]} > 0 )); then
    awk '
      /^(Pss|SwapPss):/ { kb += $2 }
      END { printf "%d\n", int(kb / 1024) }
    ' "${files[@]}" 2>/dev/null || printf '0\n'
  else
    printf '0\n'
  fi
}

wait_for_port() {
  local name="$1" pid="$2" hex_port="$3" tries=24
  while (( tries > 0 )); do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "[entrypoint] FATAL: ${name} exited during startup." >&2
      return 1
    fi
    if grep -qiE ":${hex_port} [0-9a-f]+:[0-9a-f]+ 0A " "${PROC_ROOT}/net/tcp" "${PROC_ROOT}/net/tcp6" 2>/dev/null; then
      return 0
    fi
    sleep 0.5
    tries=$((tries - 1))
  done
  if ! grep -qiE ":${hex_port} [0-9a-f]+:[0-9a-f]+ 0A " "${PROC_ROOT}/net/tcp" "${PROC_ROOT}/net/tcp6" 2>/dev/null; then
    echo "[entrypoint] Warning: ${name} port 0x${hex_port} not visible in /proc/net/tcp; continuing (pid=${pid})."
  fi
  return 0
}

BROWSER_PID=""
XVNC_PID=""
OPENBOX_PID=""
WS_PID=""
DISP_NUM="0"

start_browser() {
  rm -f "${CHROME_PROFILE}"/Singleton* 2>/dev/null || true
  rm -rf "${CHROME_CACHE:?}"/* 2>/dev/null || true
  setsid google-chrome-stable "${CHROME_FLAGS[@]}" -- "${CHROME_START_URL}" >/tmp/chrome.log 2>&1 &
  BROWSER_PID=$!
  echo "[entrypoint] Started Google Chrome (pid=${BROWSER_PID}, renderer_limit=${CHROME_RENDERER_LIMIT}, js_max=${CHROME_JS_MAX_MB}MB)."
}

stop_browser() {
  local pid="${BROWSER_PID:-}"
  [[ -z "$pid" ]] && return 0
  BROWSER_PID=""
  kill -TERM -- -"$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  local i=0
  while (( i < 8 )); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
    i=$((i + 1))
  done
  kill -KILL -- -"$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

cleanup() {
  trap - EXIT INT TERM
  echo "[entrypoint] Shutting down..."
  stop_browser
  local p
  for p in "${WS_PID:-}" "${OPENBOX_PID:-}" "${XVNC_PID:-}"; do
    [[ -n "$p" ]] && kill -TERM "$p" 2>/dev/null || true
  done
  wait 2>/dev/null || true
  rm -f /tmp/.vncpass /tmp/.clipauth /tmp/.clip_rl.json "/tmp/.X${DISP_NUM}-lock"
}

main() {
  export HOME="${HOME:-/tmp}"
  export TMPDIR="${TMPDIR:-/tmp}"
  export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-/tmp/.config}"
  export XDG_CACHE_HOME="${XDG_CACHE_HOME:-/tmp/.cache}"
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/tmp/.run}"

  trap cleanup EXIT INT TERM

  local xvnc_bin vncpasswd_bin auth_enabled=0
  xvnc_bin="$(command -v Xtigervnc || command -v Xvnc || true)"
  if [[ -z "$xvnc_bin" ]]; then
    echo "[entrypoint] FATAL: TigerVNC binary (Xtigervnc / Xvnc) not found." >&2
    exit 1
  fi

  rm -f /tmp/.vncpass /tmp/.clipauth /tmp/.clip_rl.json
  if [[ -n "${VNC_PASS:-}" ]]; then
    if (( ${#VNC_PASS} < 4 )); then
      echo "[entrypoint] FATAL: VNC_PASS must be at least 4 characters long (or leave it blank for no password)." >&2
      exit 1
    fi
    if [[ "$VNC_PASS" =~ [[:space:]] ]]; then
      echo "[entrypoint] FATAL: VNC_PASS cannot contain spaces." >&2
      exit 1
    fi
    if (( ${#VNC_PASS} > 8 )); then
      echo "[entrypoint] Note: standard VNC auth checks only the first 8 characters of VNC_PASS."
    fi
    vncpasswd_bin="$(command -v vncpasswd || command -v tigervncpasswd || true)"
    if [[ -z "$vncpasswd_bin" ]]; then
      echo "[entrypoint] FATAL: vncpasswd binary not found." >&2
      exit 1
    fi
    # Feed password via stdin so it never appears in process argv
    ( umask 077 && printf '%s\n' "$VNC_PASS" | "$vncpasswd_bin" -f > /tmp/.vncpass ) || {
      echo "[entrypoint] FATAL: failed to create VNC password file." >&2
      exit 1
    }
    ( umask 077 && printf '%s' "$VNC_PASS" > /tmp/.clipauth ) || {
      echo "[entrypoint] FATAL: failed to create clipboard auth file." >&2
      exit 1
    }
    auth_enabled=1
  else
    echo "[entrypoint] WARNING: VNC_PASS is blank — starting WITHOUT VNC authentication (anyone with the URL can access Chrome and its clipboard)." >&2
  fi
  unset VNC_PASS

  PORT="$(clamp_int "${PORT:-8080}" 8080 1 65535 "PORT")"
  VNC_RESOLUTION="$(parse_resolution "${VNC_RESOLUTION:-1024x576}")"
  WIN_W="${VNC_RESOLUTION%x*}"
  WIN_H="${VNC_RESOLUTION#*x}"
  VNC_FRAMERATE="$(clamp_int "${VNC_FRAMERATE:-20}" 20 5 60 "VNC_FRAMERATE")"
  MEMORY_LIMIT_MB="$(clamp_int "${MEMORY_LIMIT_MB:-850}" 850 0 16384 "MEMORY_LIMIT_MB")"
  CHROME_JS_MAX_MB="$(clamp_int "${CHROME_JS_MAX_MB:-192}" 192 64 2048 "CHROME_JS_MAX_MB")"
  CHROME_RENDERER_LIMIT="$(clamp_int "${CHROME_RENDERER_LIMIT:-1}" 1 1 8 "CHROME_RENDERER_LIMIT")"
  CHROME_DISABLE_EXTENSIONS="${CHROME_DISABLE_EXTENSIONS:-1}"
  CHROME_ENABLE_SYNC="${CHROME_ENABLE_SYNC:-0}"
  VNC_SHARED="${VNC_SHARED:-0}"
  VNC_TITLE="${VNC_TITLE:-Chrome}"
  CHROME_START_URL="${CHROME_START_URL:-about:blank}"

  case "$CHROME_START_URL" in
    about:blank|http://*|https://*) ;;
    *)
      echo "[entrypoint] Warning: invalid CHROME_START_URL; defaulting to about:blank." >&2
      CHROME_START_URL="about:blank"
      ;;
  esac

  local raw_disp="${DISPLAY:-:0}"
  raw_disp="${raw_disp##*:}"
  raw_disp="${raw_disp%%.*}"
  DISP_NUM="$(clamp_int "${raw_disp:-0}" 0 0 99 "DISPLAY")"
  local display_arg=":${DISP_NUM}"
  local x11_hex_port
  x11_hex_port="$(printf '%04X' $((6000 + DISP_NUM)))"
  # Force IPv4 loopback so X11 clients connect directly without /tmp/.X11-unix
  export DISPLAY="127.0.0.1:${DISP_NUM}"

  CHROME_PROFILE="/tmp/chrome-profile"
  CHROME_CACHE="/tmp/chrome-cache"
  mkdir -p "$CHROME_PROFILE" "$CHROME_CACHE" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" || {
    echo "[entrypoint] FATAL: failed to create runtime directories in /tmp." >&2
    exit 1
  }
  mkdir -p -m 700 "$XDG_RUNTIME_DIR" || true

  # Copy noVNC assets to /tmp so updating index.html works under random non-root UIDs
  rm -rf /tmp/novnc && cp -a /opt/novnc /tmp/novnc || {
    echo "[entrypoint] FATAL: failed to prepare /tmp/novnc." >&2
    exit 1
  }
  render_novnc_title /tmp/novnc/index.html "$VNC_TITLE" || {
    echo "[entrypoint] FATAL: failed to render noVNC title." >&2
    exit 1
  }

  # 1. Start TigerVNC Xtigervnc (single process replaces both Xvfb and x11vnc)
  rm -f "/tmp/.X${DISP_NUM}-lock" 2>/dev/null || true
  local xvnc_args=(
    "$display_arg"
    -geometry "$VNC_RESOLUTION"
    -depth 24
    -dpi 96
    -rfbport 5900
    -localhost=1
    -nolisten unix
    -listen tcp
    -ac
    -AcceptCutText=0
    -SendCutText=0
    -SendPrimary=0
    -SetPrimary=0
    -AcceptSetDesktopSize=0
    -FrameRate="$VNC_FRAMERATE"
    -desktop "$VNC_TITLE"
  )
  if (( auth_enabled == 1 )); then
    xvnc_args+=(-SecurityTypes VncAuth -rfbauth /tmp/.vncpass)
  else
    xvnc_args+=(-SecurityTypes None)
  fi
  if [[ "$VNC_SHARED" == "1" ]]; then
    xvnc_args+=(-AlwaysShared=1 -DisconnectClients=0)
  else
    xvnc_args+=(-NeverShared=1 -DisconnectClients=1)
  fi
  "$xvnc_bin" "${xvnc_args[@]}" >/tmp/xvnc.log 2>&1 &
  XVNC_PID=$!
  if ! wait_for_port "Xtigervnc-X11" "$XVNC_PID" "$x11_hex_port"; then
    tail -n 40 /tmp/xvnc.log >&2 2>/dev/null || true
    exit 1
  fi
  if ! wait_for_port "Xtigervnc-RFB" "$XVNC_PID" "170C"; then
    tail -n 40 /tmp/xvnc.log >&2 2>/dev/null || true
    exit 1
  fi

  # 2. Start Openbox (keeps Chrome dropdowns, menus, popups, and focus working)
  openbox >/tmp/openbox.log 2>&1 &
  OPENBOX_PID=$!
  sleep 0.5

  # 3. Start websockify + authenticated UTF-8 clipboard proxy on Heroku's $PORT (Heroku terminates TLS)
  local port_hex
  port_hex="$(printf '%04X' "$PORT")"
  local proxy_args=(
    --listen-host 0.0.0.0
    --listen-port "$PORT"
    --target-host 127.0.0.1
    --target-port 5900
    --web /tmp/novnc
    --heartbeat 30
    --display "$DISPLAY"
    --rate-limit-file /tmp/.clip_rl.json
  )
  if (( auth_enabled == 1 )); then
    proxy_args+=(--auth-file /tmp/.clipauth)
  else
    proxy_args+=(--no-auth)
  fi
  python3 /novnc-proxy.py "${proxy_args[@]}" >/tmp/proxy.log 2>&1 &
  WS_PID=$!
  if ! wait_for_port "novnc-proxy" "$WS_PID" "$port_hex"; then
    tail -n 40 /tmp/proxy.log >&2 2>/dev/null || true
    exit 1
  fi

  # 4. Build Google Chrome low-RAM flags
  CHROME_FLAGS=(
    "--no-sandbox"
    "--test-type"
    "--disable-dev-shm-usage"
    "--user-data-dir=${CHROME_PROFILE}"
    "--disk-cache-dir=${CHROME_CACHE}"
    "--disk-cache-size=10485760"
    "--media-cache-size=10485760"
    "--start-maximized"
    "--window-position=0,0"
    "--window-size=${WIN_W},${WIN_H}"
    "--no-first-run"
    "--no-default-browser-check"
    "--disable-gpu"
    "--disable-gpu-compositing"
    "--enable-low-end-device-mode"
    "--renderer-process-limit=${CHROME_RENDERER_LIMIT}"
    "--js-flags=--max-old-space-size=${CHROME_JS_MAX_MB}"
    "--mute-audio"
    "--disable-translate"
    "--disable-default-apps"
    "--disable-component-update"
    "--disable-domain-reliability"
    "--disable-print-preview"
    "--disable-speech-api"
    "--disable-breakpad"
    "--disable-crash-reporter"
    "--metrics-recording-only"
    "--no-pings"
    "--password-store=basic"
    "--use-mock-keychain"
    "--log-level=3"
    "--disable-features=Translate,BackForwardCache,MediaRouter,OptimizationHints,DialMediaRouteProvider"
  )
  if [[ "$CHROME_DISABLE_EXTENSIONS" == "1" ]]; then
    CHROME_FLAGS+=("--disable-extensions")
  fi
  if [[ "$CHROME_ENABLE_SYNC" != "1" ]]; then
    CHROME_FLAGS+=("--disable-sync" "--disable-background-networking")
  fi

  echo "[entrypoint] Ready: TigerVNC ${VNC_RESOLUTION}x24 (${VNC_FRAMERATE}fps) on port ${PORT} (auth=${auth_enabled}, watchdog=${MEMORY_LIMIT_MB}MB, shared=${VNC_SHARED})."
  start_browser

  local over_count=0 last_restart="$SECONDS" used_mb=0
  while true; do
    sleep 3

    if ! kill -0 "$XVNC_PID" 2>/dev/null; then
      echo "[entrypoint] FATAL: Xtigervnc stopped unexpectedly." >&2
      tail -n 40 /tmp/xvnc.log >&2 2>/dev/null || true
      exit 1
    fi
    if ! kill -0 "$WS_PID" 2>/dev/null; then
      echo "[entrypoint] FATAL: novnc-proxy stopped unexpectedly." >&2
      tail -n 40 /tmp/proxy.log >&2 2>/dev/null || true
      exit 1
    fi
    if ! kill -0 "$OPENBOX_PID" 2>/dev/null; then
      echo "[entrypoint] Openbox exited; restarting."
      wait "$OPENBOX_PID" 2>/dev/null || true
      openbox >/tmp/openbox.log 2>&1 &
      OPENBOX_PID=$!
    fi
    if [[ -z "${BROWSER_PID:-}" ]] || ! kill -0 "$BROWSER_PID" 2>/dev/null; then
      echo "[entrypoint] Google Chrome exited; restarting in 2s..."
      tail -n 20 /tmp/chrome.log >&2 2>/dev/null || true
      stop_browser
      sleep 2
      start_browser
      over_count=0
      last_restart="$SECONDS"
      continue
    fi

    if (( MEMORY_LIMIT_MB > 0 )) && (( SECONDS - last_restart >= 20 )); then
      used_mb="$(get_dyno_mem_mb)"
      [[ "$used_mb" =~ ^[0-9]+$ ]] || used_mb=0
      if (( used_mb >= MEMORY_LIMIT_MB )); then
        over_count=$((over_count + 1))
        if (( over_count >= 2 )); then
          echo "[watchdog] Dyno RSS+swap ${used_mb}MB >= ${MEMORY_LIMIT_MB}MB — restarting Google Chrome to prevent Heroku R15."
          stop_browser
          sleep 1
          start_browser
          over_count=0
          last_restart="$SECONDS"
        fi
      else
        over_count=0
      fi
    fi
  done
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
