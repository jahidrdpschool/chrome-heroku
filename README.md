# Google Chrome with TigerVNC + noVNC (Low-RAM Heroku Edition)

[![Deploy to Heroku](https://www.herokucdn.com/deploy/button.svg)](https://dashboard.heroku.com/new?template=https://github.com/jahidrdpschool/chrome-heroku/tree/main)


> **Security warning:** Google Chrome runs with `--no-sandbox` inside the container (required in unprivileged Heroku containers). If you leave `VNC_PASS` blank, **there is no password** — anyone who has your Heroku URL can open Chrome, view your session, and read/write the clipboard. Avoid logging into sensitive accounts in passwordless mode, and turn the dyno OFF in **Resources** when not using it (or set `VNC_PASS` in Config Vars at any time to re-enable password protection).
>
> **Storage & architecture note:** Heroku's filesystem is ephemeral — tabs, bookmarks, sign-ins, and downloads are cleared whenever the dyno restarts or sleeps. Official `google-chrome-stable` is `amd64`/`x86_64` only (works on Heroku; not on ARM64 VMs).
>
> **Note for non-Heroku Docker hosts:** Heroku's router only exposes `$PORT`. If you run this container outside Heroku, publish only `$PORT` (never use `--network host` or expose ports `5900`/`6000`).

## What is included

- **Debian Bookworm + official `google-chrome-stable`** — installed from Google's GPG-signed `amd64` APT repository (verified via `apt` and `ldd` during build; `wget`/`gnupg` are retained because `google-chrome-stable` declares them as package dependencies), with MP4/H.264/AAC codecs, Widevine DRM, and real Chrome User-Agent.
- **Single-process TigerVNC (`Xtigervnc`)** — replaces both `Xvfb` and `x11vnc` with one process (saving `~15–25 MB` RAM and lowering display latency), running at `1024x576x24` and `20 fps` (`VNC_FRAMERATE`).
- **No `supervisord` or anti-sleep pinger** — managed by a single bash `/entrypoint.sh` (saves two idle Python processes). `openbox` is kept so Chrome dropdowns, menus, popups, and focus work reliably.
- **Google Chrome low-RAM tuning** — caps renderer processes (`CHROME_RENDERER_LIMIT=1`) and V8 JS heap (`CHROME_JS_MAX_MB=192`), disables GPU/compositing, audio, translation, and page preloading, caps disk/media cache to `10 MB` each, and enables **Memory Saver** via `/etc/opt/chrome/policies/recommended/low-ram.json`. Extensions (`CHROME_DISABLE_EXTENSIONS=1`) and Chrome Sync (`CHROME_ENABLE_SYNC=0`) are OFF by default to save RAM, while **Google Sign-in stays available** (uses no extra RAM while signed out).
- **Soft RAM watchdog (`MEMORY_LIMIT_MB=850`)** — monitors total dyno RSS+swap (excluding clean page cache, matching Heroku `R14`/`R15`). If usage stays at or above the limit for 2 consecutive checks (3s apart), it restarts **only Google Chrome** (keeping `Xtigervnc`, `noVNC`, and the dyno online) before Heroku's `~1024 MB` `R15` kill, and clears stale `Singleton*` locks before relaunching.
- **Seamless UTF-8 / Bangla auto copy-paste** — `/novnc-proxy.py` extends `websockify` (zero extra process) with an authenticated `/api/clipboard` bridge backed by `xclip -selection clipboard -t UTF8_STRING` (English, Bangla, emoji, max `256 KB`). `Xtigervnc` legacy clipboard flags (`-AcceptCutText=0 -SendCutText=0 -SendPrimary=0 -SetPrimary=0`) are disabled so mouse highlighting never wipes copied text and Bangla is never overwritten. `fonts-lohit-beng-bengali` is included so Bangla renders cleanly. `clipboard-sync.js` syncs `Ctrl+C` / `Ctrl+X` / `Ctrl+V` (including `KeyC`/`KeyV` on Bangla keyboard layouts), right-click → Paste, tab focus (once permission is granted), and provides the top **Clipboard** modal (**Send to Chrome** / **Copy to PC**) as a fallback for Firefox/mobile.
- **Optional password / auto-enter** — leave `VNC_PASS` blank for instant auto-login (`Xtigervnc -SecurityTypes None`, same-origin header + `Origin`/`Host` guard on `/api/clipboard`). Set `VNC_PASS` (4+ chars, no spaces) anytime in Heroku Config Vars to enable `VncAuth` + SHA-256 `/api/clipboard` auth + per-IP rate limiting (10 failures / 60s), with zero hardcoded defaults, stdin `vncpasswd -f`, immediately unlinked `/tmp/.clipauth` (`0600`), `file_only=True`, `--heartbeat 30`, and all runtime files under `/tmp` (compatible with Heroku's random non-root UID).

## Config Vars

| Variable | Default | Notes |
| --- | --- | --- |
| `VNC_PASS` | *(blank — no password)* | Optional. Leave blank to auto-enter Chrome without a password. Set 4+ chars (no spaces; first 8 chars used) to require login. |
| `VNC_RESOLUTION` | `1024x576` | `WxH` between `640x480` and `1920x1080`. Use `800x600` for lowest RAM. |
| `MEMORY_LIMIT_MB` | `850` | Auto-restart Chrome when dyno RSS+swap reaches this MB. Set `1700` on **Standard-2X**, or `0` to disable. |
| `VNC_TITLE` | `Chrome` | Title shown in the noVNC header and browser tab. |
| `CHROME_JS_MAX_MB` | `192` | Optional. V8 heap cap per renderer in MB (raise to `512` on Standard-2X). |
| `CHROME_RENDERER_LIMIT` | `1` | Optional. Max Chrome renderer processes (`1`–`8`; raise to `2`–`3` on Standard-2X). |
| `CHROME_DISABLE_EXTENSIONS` | `1` | Optional. Set `0` to enable extensions (e.g. **uBlock Origin Lite**). |
| `CHROME_ENABLE_SYNC` | `0` | Optional. Set `1` to enable Chrome Sync (uses slightly more RAM). |
| `CHROME_START_URL` | `about:blank` | Optional. Starting `http://`, `https://`, or `about:blank` URL. |
| `VNC_FRAMERATE` | `20` | Optional. TigerVNC max FPS (`5`–`60`). Lower saves CPU/bandwidth. |
| `VNC_SHARED` | `0` | Optional. Set `1` to allow multiple simultaneous noVNC viewers. |
| `TZ` | `UTC` | Optional. Container timezone (e.g. `Asia/Dhaka`). |

## Dyno Tips

- **512 MB (Eco / Basic):** Keep **1–2 light tabs** open at a time. Official Chrome uses slightly more RAM than Firefox ESR/Chromium, so avoid heavy video/multi-tab sessions. Use **Basic** if you need an always-on dyno without 30-minute idle sleep.
- **1 GB (Standard-2X):** Set `MEMORY_LIMIT_MB=1700`, `CHROME_JS_MAX_MB=512`, `CHROME_RENDERER_LIMIT=2`, and optionally `VNC_RESOLUTION=1280x720`. Turn the `web` dyno OFF in **Resources** when not browsing (Heroku bills second-by-second).
- **Note:** **Standard-1X** also has 512 MB RAM and does not add memory headroom over Basic.

## Deploy

1. Upload the contents of this repository to GitHub (keep `Dockerfile`, `heroku.yml`, `app.json`, and `rootfs/` at the repo root).
2. Connect your GitHub account in Heroku Account Settings if the repo is private.
3. Click the **Deploy to Heroku** button above (or open `https://dashboard.heroku.com/new?template=https://github.com/jahidrdpschool/chrome-heroku/tree/main`).
4. Leave `VNC_PASS` blank to auto-enter without a password (or set a password if you want login protection) and click **Deploy app**.
5. Click **Open app** (Chrome opens directly). Press `Ctrl+V` or right-click once and click **Allow** when Chrome/Edge requests clipboard permission.

## License

MIT — see [LICENSE](LICENSE).
