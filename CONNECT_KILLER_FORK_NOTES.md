# connect-killer (Konik) — Self-Host Fork Notes

Everything required to build and run **MoreTore/connect-killer** from a clean clone and
have a real comma device upload, pair, and play back drives. Each item lists the
**symptom**, **root cause**, the **deploy workaround** we used, and the **recommended
upstream fix** for a fork.

Target setup we proved out: single host, **plain HTTP over a private network (Tailscale/headscale)**,
**SQLite** (no Postgres/Redis), behind an external reverse proxy (Caddy). Device is a comma
running sunnypilot with an **ECDSA (ES256)** identity key.

> TL;DR for the fork: commit a `Cargo.lock`, fix `install_deps.sh`, vendor/pin the cereal
> capnp schemas, make the SQLite migrations idempotent, send `redirect_uri` in the GitHub
> token exchange, stop hard-muting the video player, make `seed_from_mkv` also reprocess
> qcameras, and fix minikeyvalue volume addressing for multi-container deploys. Details below.

---

## 0. Architecture you need to understand first

The single Rust binary `connect-cli` runs as **two Loco "environments"** that share one DB
(`src/app.rs::routes()` branches on `ctx.environment`):

| LOCO_ENV     | Port | Serves                                                        | Caddy host (ours)   |
|--------------|------|--------------------------------------------------------------|---------------------|
| `connect`    | 3111 | **frontend SPA only** (Loco static `frontend/dist`)          | `konik.bam`         |
| `useradmin`  | 3112 | **ALL the API** — v1/v2/ws(athena)/pilotauth/maps/connectdata/connectincoming, **and the workers** | `konik-api.bam` |

Counterintuitive: the **API + background workers live in the `useradmin` env**, not
`connect`. `routes()` early-returns `with_default_routes()` (no controllers) when
`environment == "connect"`. `connect_workers()` likewise registers workers only for the
non-`connect` env.

Run both: `connect-cli start -e useradmin &` and `connect-cli start -e connect &`.

The frontend (SPA) and API are therefore **different origins** in this split → see CORS (§7).
*(Upstream fork idea: optionally serve the frontend from the API env too, to collapse to a
single origin and avoid CORS + the two-host dance entirely.)*

---

## 1. Build: missing `Cargo.lock`

- **Symptom:** Docker build fails at `COPY Cargo.toml Cargo.lock ./` — `"/Cargo.lock": not found`.
- **Root cause:** `.gitignore` ignores `Cargo.lock` (a `!Cargo.lock` un-ignore is overridden by
  a later `Cargo.lock` rule), so a fresh clone has no lockfile, but the `Dockerfile` copies it.
- **Worse:** dropping the lock and letting cargo resolve fresh pulls **newer transitive deps**
  that don't compile — specifically `hyper-util` drifts and breaks `axum-server 0.6.0`:
  `error[E0277] ... UpgradeableConnection ... SendService ... BodyData: Buf`.
- **Deploy workaround:** restored a `Cargo.lock` from git history, then pinned in `Cargo.toml`:
  ```toml
  hyper       = "=1.3.1"
  axum-server = { version = "=0.6.0", features = ["tls-rustls"] }
  ```
  (Pinning `hyper=1.3.1` pulls `hyper-util 0.1.5`, which compiles `axum-server 0.6.0`.)
- **✅ Upstream fix:** **commit `Cargo.lock`** (remove it from `.gitignore`). That alone fixes
  the build determinism. Keep the version pins above as belt-and-suspenders.

## 2. Build: `install_deps.sh` pnpm install fails

- **Symptom:** `RUN ./install_deps.sh` exits 1 — `There was a problem adding pnpm to the PATH`.
- **Root cause:** it installs pnpm via `get.pnpm.io/install.sh`, whose PATH setup doesn't
  survive in the container build env.
- **Fix (used + recommended upstream):** install pnpm via npm after Node:
  ```bash
  curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.7/install.sh | bash
  export NVM_DIR="$HOME/.nvm"; . "$NVM_DIR/nvm.sh"
  nvm install 20 && nvm use 20
  npm install -g pnpm
  cd frontend && pnpm install && pnpm build:production
  ```

## 3. Build: missing `openpilot/cereal` capnp schemas

- **Symptom:** `build.rs` panics: `Directory not found: openpilot/cereal`. Then, with the wrong
  schema version: `'Car' has no member named 'CarParams'/'RadarData'`, or `car.capnp:1: Parse error`.
- **Root cause:** `src/build.rs` compiles `openpilot/cereal/{log,car,custom,legacy}.capnp`, but:
  - the `openpilot` git submodule is **declared in `.gitmodules` but never actually committed**
    (no gitlink in the tree → no pinned commit), and
  - upstream openpilot's cereal has **structurally drifted**: `car.capnp` is now a *symlink* into
    a separate `opendbc` repo, `legacy.capnp` was renamed to `deprecated.capnp`, and
    `controlsState` → `selfdriveState`. No single upstream tag has both `selfdriveState` **and**
    a real (non-symlink) `car.capnp` with `RadarData`/`OnroadEventDEPRECATED` in the `Car`
    namespace — those changed in the same release jump (v0.9.7→v0.9.8).
- **Deploy workaround:** copy the **consistent cereal set off a running comma device**
  (`/data/openpilot/cereal/`, resolving the `car.capnp` symlink with `tar -h`), then bridge the
  rename for this repo's `build.rs`:
  ```bash
  mkdir -p openpilot/cereal/include
  # from device: tar -czhf cereal.tgz log.capnp car.capnp custom.capnp deprecated.capnp include/c++.capnp
  tar -xzf cereal.tgz -C openpilot/cereal
  mv openpilot/cereal/deprecated.capnp openpilot/cereal/legacy.capnp
  sed -i 's#import "deprecated.capnp"#import "legacy.capnp"#g' openpilot/cereal/*.capnp
  ```
- **✅ Upstream fix:** **vendor the exact cereal schemas into the repo** (commit them under
  `openpilot/cereal/` or a real pinned submodule), and either rename `legacy.capnp`→`deprecated.capnp`
  in `build.rs` to match current openpilot, or keep the vendored copy as the source of truth.
  Don't rely on a phantom submodule + a moving upstream.

## 4. Build heaviness (informational)

Ubuntu 20.04 base + Rust 1.88 + ffmpeg dev libs + capnproto + Node/pnpm frontend + the
`minikeyvalue` Go service. Cold build ≈ 8–15 min (LTO). The `cargo install loco-cli
cargo-insta sea-orm-cli` step is slow and not strictly needed at runtime. A cargo cache mount
(`RUN --mount=type=cache,target=/usr/local/cargo`) would speed iteration a lot.

---

## 5. Runtime: SQLite migration incompatibilities

- **Symptom:** boot crashes — `SqliteError: duplicate column name: server_storage`.
- **Root cause:** `migration/src/m20240826_..._add_devices_storage.rs` (and
  `m20240831_..._add_devices_locations.rs`) use `add_column_if_not_exists`, but those columns
  (`server_storage`, `locations`) are **already in the `m20240424_..._devices.rs` CREATE**.
  `add_column_if_not_exists` is a no-op only on **Postgres**; on **SQLite** it issues a plain
  `ADD COLUMN` and errors as a duplicate.
- **Deploy workaround:** comment those two (redundant) migrations out in `migration/src/lib.rs`.
- **✅ Upstream fix:** make these migrations SQLite-safe — either drop them (columns already in
  CREATE) or guard with a real "column exists?" check via the connection backend, not
  `add_column_if_not_exists`. Audit all `add_column_if_not_exists` uses (there are ~6).
- **Also for SQLite single-user:** `DATABASE_URL=sqlite:///path/connect.sqlite?mode=rwc`, set
  `workers.mode: ForegroundBlocking` (or `BackgroundAsync`) so **Redis is not required**, and
  confirm no migration uses pgvector/`vector` types (the disabled locations feature does; keep
  it disabled). Postgres + Redis are then both unnecessary.

---

## 6. Runtime: `minikeyvalue` volume addressing (the big multi-container bug)

- **Symptom:** uploads succeed and create DB rows, but the dashboard is **empty**; the
  log-parser worker logs `ERROR log_parser: GET request failed ... url (http://localhost:3005/...qlog.zst)`.
  Routes/segments exist but `start_time=0`, `segment_numbers='[]'`, all `*_url` empty.
- **Root cause:** `minikeyvalue/tools/bringup.sh` starts the master with
  `-volumes localhost:3001,...,localhost:3005`. The master **redirects reads to `localhost:300X`**,
  which is unreachable from the *separate* connect container (the volume servers live in the mkv
  container). Uploads (PUT through the master) worked; reads (the worker following the redirect)
  failed. You **cannot** just rename to `minikeyvalue:300X` because `key2volume()` hashes
  `md5(key + volume_name)` → renaming orphans already-stored blobs.
- **Deploy workaround (preserves existing blobs):** put the connect container in the **same
  network namespace** as minikeyvalue so `localhost:300X` resolves, and publish the connect
  ports on the mkv service (the netns owner):
  ```yaml
  services:
    minikeyvalue:
      build: ./src/minikeyvalue
      volumes: [ "/data/storage/konik/mkv:/tmp" ]
      ports:                      # connect's ports, published on the netns owner
        - "127.0.0.1:8092:3111"
        - "127.0.0.1:8093:3112"
    connect:
      build: ./src
      network_mode: "service:minikeyvalue"   # share mkv's netns → localhost:3001-3005 work
      depends_on: [minikeyvalue]
      environment:
        MKV_ENDPOINT: "http://localhost:3000"
        # ...
  ```
- **✅ Upstream fix:** make the advertised volume hostnames configurable (env var) so a
  multi-container deploy can use the service DNS name (and have the volume servers bind 0.0.0.0).
  Since `key2volume` hashes the name, decide on a stable canonical name up front and document it.
  Better: ship a single docker-compose that runs mkv + connect in the same network reliably.

---

## 7. Runtime: CORS (frontend ↔ API are different origins)

- **Symptom:** login round-trips through GitHub fine but **never completes** (loops back); the
  browser makes no successful call to the API. Same for any SPA→API call.
- **Root cause:** the SPA (`konik.bam`) calls the API (`konik-api.bam`) cross-origin, but CORS is
  `enable: false` in `config/useradmin.yaml` (only allows `useradmin.konik.ai`).
- **Fix:** in `config/useradmin.yaml`:
  ```yaml
  cors:
    enable: true
    allow_origins:
      - http://konik.bam          # your frontend origin(s)
      - http://konik-api.bam
    allow_headers: [Authorization, Content-Type, X-Requested-With]
    allow_methods: [GET, POST, OPTIONS]
  ```
  (We bind-mounted the patched yaml so it applies without a rebuild.)
- **✅ Upstream fix:** make `allow_origins` env-driven, and document it. Or collapse to a single
  origin (see §0) so CORS is unnecessary.

## 8. Runtime: GitHub OAuth token exchange omits `redirect_uri`

- **Symptom:** login reaches the code exchange but **500s** / `bad_verification_code`.
- **Root cause:** `src/controllers/v2.rs` `post_auth` (and `get_auth`) POST to GitHub's
  `access_token` endpoint with `client_id`, `client_secret`, `code` but **no `redirect_uri`**.
  GitHub binds the auth code to the `redirect_uri` used at `authorize`; omitting it makes GitHub
  validate against the app's default callback → `bad_verification_code`. Also the result is
  `.unwrap()`-ed (`response.json().await.map_err(...).unwrap()`), so a non-token JSON body
  **panics** (500) instead of erroring usefully.
- **Fix (both functions):**
  ```rust
  .form(&[
      ("client_id", env::var("GITHUB_CLIENT")...),
      ("client_secret", env::var("GITHUB_SECRET")...),
      ("code", params.code),
      ("redirect_uri", env::var("GITHUB_REDIRECT_URI")
          .unwrap_or_else(|_| "http://konik-api.bam/v2/auth/h/redirect/".to_string())),
  ])
  // and replace the panicking unwrap with: read .text(), serde_json::from_str, log body on error.
  ```
- **✅ Upstream fix:** send `redirect_uri` (env-configurable, defaulting to
  `{API_ENDPOINT}/v2/auth/h/redirect/`) and never `.unwrap()` an upstream HTTP body.

## 9. Runtime: post-OAuth redirect + auth cookie are hardcoded `https` / `.konik.ai`

- **Symptom (plain-http deploy):** after GitHub auth the browser is sent to `https://...` (refused),
  and the session cookie is `Secure` (won't set over http) with `Domain=.konik.ai`.
- **Root cause:** `src/controllers/v2.rs::github_redirect_handler` builds
  `format!("https://{}/v2/auth/?provider=h&code={}", service_url, ...)`; the cookie line is
  `jwt={}; Path=/; HttpOnly; Secure; Domain=.konik.ai;` (and the logout clear in
  `src/controllers/useradmin.rs`).
- **Fix:** make the scheme http (or scheme-aware), drop `Secure` for http, and drop the hardcoded
  `Domain=.konik.ai`:
  ```rust
  // redirect: http://{}/v2/auth/?provider=h&code={}
  // cookie:   jwt={}; Path=/; HttpOnly; SameSite=Lax;
  ```
  *(Auth still works because the token is also returned in the response body and stored client-side;
  the cookie is mainly for useradmin.)*
- **✅ Upstream fix:** derive scheme/domain from config (`API_ENDPOINT`/an `EXTERNAL_SCHEME` flag)
  rather than hardcoding `https` + `.konik.ai`. Caddy can downgrade `Location` as a stopgap:
  `header_down Location https://host http://host`.

## 10. Runtime: `API_ENDPOINT` must point at the API host

- **Symptom:** device told to upload to `http://konik.bam/connectincoming/...` (the **frontend**
  host → 404), so nothing stores.
- **Root cause:** upload URLs and `connectdata` URLs are built from `API_ENDPOINT`.
- **Fix:** `API_ENDPOINT=http://konik-api.bam` (the env that actually serves `connectincoming`/`v1`).

---

## 11. Frontend: built with `base: /connect/` but served at root

- **Symptom:** SPA loads blank; HTML requests `/connect/config.js` + `/connect/assets/*` → 404
  (Loco serves the build at `/`).
- **Root cause:** `frontend/vite.config.*` sets `base: mode === 'production' ? '/connect/' : '/'`.
  The React Router has **no basename** (only asset URLs use `/connect/`).
- **Deploy workaround:** strip the prefix at the proxy — Caddy `konik.bam` site:
  `uri strip_prefix /connect` then `reverse_proxy <frontend>`.
- **✅ Upstream fix:** set vite `base: '/'` for self-host (or make it configurable), or serve the
  SPA under `/connect/` consistently and document it.

## 12. Frontend: OAuth client ID + redirect are baked into the bundle

- **Symptom:** even with a correct backend, the "Sign in with GitHub" link uses MoreTore/Konik's
  GitHub app + `api.konik.ai`.
- **Root cause:** `frontend` (a comma-connect fork) bakes `GITHUB_CLIENT_ID` (`Ov23liy0AI1YCd15pypf`)
  and `GITHUB_REDIRECT_URI` (`https://api.konik.ai/v2/auth/h/redirect/`) into the JS at build time
  (via the auth config / `@commaai/my-comma-auth`-style constants), not `config.js`.
- **Deploy workaround:** runtime sed on the built bundle (in the entrypoint):
  ```bash
  sed -i -e 's#Ov23liy0AI1YCd15pypf#<YOUR_GITHUB_CLIENT_ID>#g' \
         -e 's#https://api.konik.ai/v2/auth/h/redirect/#http://<YOUR_API_HOST>/v2/auth/h/redirect/#g' \
         frontend/dist/assets/*.js
  ```
- **✅ Upstream fix:** read the GitHub client id + redirect (and the API/athena/billing roots) from
  the runtime **`config.js`** (`window.*`), like the data endpoints already are — so a self-hoster
  configures everything without rebuilding.

## 13. Frontend: video player is hard-muted

- **Symptom:** "is there audio?" — the qcamera actually **has** an AAC mic track
  (`RecordAudio=1` on the device muxes 16 kHz mono audio into `qcamera.ts`), but it's silent on
  playback.
- **Root cause:** `frontend/src/components/DriveVideo/index.jsx` renders `<ReactPlayer ... muted />`
  (hardcoded), since qcameras historically had no audio.
- **Deploy workaround:** unmute that one player (runtime sed; unique pattern in the minified bundle
  is `playsinline:!0,muted:!0,width:"100%"` → `muted:!1`).
- **✅ Upstream fix:** drop the hardcoded `muted` (or add a mute/volume toggle). Note browsers block
  *unmuted autoplay*, so pair it with a user-gesture play or start muted + expose an unmute button.

---

## 14. Worker: `seed_from_mkv` only reprocesses qlogs (videos never re-link)

- **Symptom:** after fixing §6, drives show with maps/mileage, but **video won't play** — the
  `qcamera.m3u8` playlist is empty; `segments.qcam_url` is blank.
- **Root cause:** the qcamera processing job (which sets `qcam_url`) failed originally under the §6
  bug, and the reprocess task **skips qcameras**: `src/tasks/seed_from_mkv.rs` does
  `if file_type != "qlog.bz2" && file_type != "qlog.zst" { continue; }` — it enqueues
  `LogSegmentWorker` **only for qlogs**. So route/map metadata gets rebuilt, but `qcam_url`/
  `fcam_url`/`dcam_url` never do.
- **Important:** `qcam_url` is just a deterministic link
  `{API_ENDPOINT}/connectdata/qcam/{dongle}/{route_ts}/{segnum}/qcamera.ts` to an endpoint that
  streams from mkv on demand — **no ffmpeg needed for playback**. The worker only calls ffmpeg
  (`get_qcam_duration` via `ffmpeg_next`) to fill `qcam_duration`, and it sets `qcam_url`
  *regardless* of that result.
- **Deploy workaround (re-link existing drives without re-upload):** set the URL + duration
  directly (stop the app first to avoid SQLite "readonly database"/lock contention):
  ```bash
  docker compose stop connect
  docker run --rm -v /data/storage/konik/db:/data/db <image> python3 - <<'PY'
  import sqlite3
  c=sqlite3.connect('/data/db/connect.sqlite', timeout=30); api='http://konik-api.bam'
  for crn,num in list(c.execute('select canonical_route_name, number from segments')):
      d,ts=crn.split('|',1)
      c.execute('update segments set qcam_url=?, qcam_duration=? where canonical_route_name=? and number=?',
                (f'{api}/connectdata/qcam/{d}/{ts}/{num}/qcamera.ts',60.0,crn,num))
  c.execute('update routes set maxqcamera=(select max(number) from segments s where s.canonical_route_name=routes.fullname)')
  c.commit()
  PY
  docker compose start connect
  ```
- **✅ Upstream fix:** make `seed_from_mkv` enqueue **all** media file types (qcamera/fcamera/
  ecamera/bootlog), not just qlogs; and add a `--throttle_ms 0` fast path. Also guard
  `get_qcam_duration` with a timeout so a bad `.ts` can't hang the worker (it processes in the
  task's own runtime when run as `connect-cli task`, so a hang stalls the whole reprocess).

---

## 15. Device side (sunnypilot/openpilot) — not a repo issue, but required to test

- **ECDSA keys:** modern comma devices use an **ECDSA** identity (`/persist/comma/id_ecdsa`,
  ES256). connect-killer already accepts ES256 in `src/middleware/{auth,jwt}.rs` and
  `decode_pair_token` — **good** (rtz-server, by contrast, is RSA-only and cannot auth these
  devices). Keep ES256 support; don't regress it.
- **Point the device at the server:** SSH in (enable SSH + GitHub username on device), and in a
  boot hook outside `/data/openpilot` (comma runs `/data/continue.sh` before openpilot, survives
  openpilot updates):
  ```bash
  export API_HOST="http://<API_HOST>"      # e.g. http://konik-api.bam
  export ATHENA_HOST="ws://<API_HOST>"
  export MAPS_HOST="http://<API_HOST>"
  cd /data/openpilot && exec ./launch_openpilot.sh
  ```
- **Registration when `/persist` is read-only:** `registration.py` only re-registers when
  `DongleId` is None, but it falls back to the read-only `/persist/comma/dongle_id`, so the usual
  "delete DongleId + reboot" doesn't force re-registration. Instead call `v2/pilotauth/` directly
  with the device key and write the returned dongle id into `/data/params/d/DongleId`:
  ```python
  # run with the device's venv: /usr/local/venv/bin/python, PYTHONPATH=/data/openpilot, API_HOST set
  import jwt, time, json
  from openpilot.common.api import api_get, get_key_pair
  from openpilot.system.hardware import HARDWARE
  algo, priv, pub = get_key_pair()
  tok = jwt.encode({'register': True, 'exp': int(time.time())+3600}, priv, algorithm=algo)
  imei1, imei2 = HARDWARE.get_imei(0), HARDWARE.get_imei(1)
  r = api_get('v2/pilotauth/', method='POST', timeout=15, imei=imei1, imei2=imei2,
              serial=HARDWARE.get_serial(), public_key=pub, register_token=tok)
  print(r.status_code, r.text)   # -> {"dongle_id": "...", "access_token": ""}
  # then: Params().put('DongleId', <dongle_id>) and restart comma.service
  ```
- **Camera-free pairing (plain http):** `getUserMedia` (QR scan) needs a secure context, so over
  http the camera is blocked. Use the `?pair=` URL flow instead — generate a device-signed pair
  JWT and open it while logged in:
  ```python
  # device venv, as above:
  tok = jwt.encode({"identity": "<dongle_id>", "pair": True, "exp": int(time.time())+3600},
                   priv, algorithm=algo)   # ES256
  # open:  http://<FRONTEND_HOST>/?pair=<tok>   -> explorer.jsx reads it and calls pilotPair
  ```
  (Backend `pilotpair` expects `{identity:<dongle>, pair:true}` signed by the device key; it does
  validate `exp`, so include it.)
- **What auto-uploads:** only `qlog` + `qcamera` (the H.264-in-TS preview, which carries the
  audio) upload over Wi-Fi. Full-res `fcamera/ecamera/dcamera.hevc` upload on demand and are
  **HEVC** (won't decode in Firefox/Android).

---

## Quick checklist for the fork (the upstream fixes)

1. **Commit `Cargo.lock`** (and keep `hyper="=1.3.1"`, `axum-server="=0.6.0"` pins).
2. **Fix `install_deps.sh`** to install pnpm via npm.
3. **Vendor/pin the cereal capnp schemas**; align `build.rs` with `deprecated.capnp` naming.
4. **Make SQLite migrations idempotent** (drop/guard the redundant `add_column_if_not_exists`).
5. **minikeyvalue:** make volume hostnames configurable for multi-container; ship a working compose.
6. **CORS `allow_origins` env-driven** (or single-origin serving).
7. **GitHub exchange:** send `redirect_uri`; stop `.unwrap()`-ing the response body.
8. **De-hardcode `https`/`.konik.ai`/`Secure`** in the redirect + cookie (config-driven scheme/domain).
9. **Frontend:** vite `base` configurable; OAuth client id + redirect from runtime `config.js`;
   remove the hardcoded `muted` (or add a volume control).
10. **`seed_from_mkv`:** reprocess all media types (not just qlogs); timeout-guard `get_qcam_duration`.
11. **Provide a SQLite-first, no-Redis, plain-http example** deployment (most self-hosters want it).

---

*Generated from a working single-host deployment: connect-killer (Rust/Loco) + minikeyvalue,
SQLite, plain HTTP behind Caddy, on a Tailscale/headscale tailnet, with a sunnypilot comma
(ECDSA key) uploading, paired, and playing back drives with audio.*
