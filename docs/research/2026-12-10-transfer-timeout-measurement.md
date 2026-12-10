# Transfer timeout measurement on both deploy paths (2026-12-10)

Goal: check whether a blob transfer that lasts about 900 seconds survives each
deployment path, before and after `config/deploy.yml` set
`proxy.response_timeout: 900` (review doc section 7.4, item 1).

## Environment

All local, on one Linux host with Docker 29.1.3; no production server and no paid
resources.

| Part | Version |
|---|---|
| App image | built from this repository (`Dockerfile`, commit `e8ebf48` tree) |
| Thruster | 0.1.17, `HTTP_READ_TIMEOUT=900`, `HTTP_WRITE_TIMEOUT=900` (image) |
| Puma | 7.2.4 |
| Kamal | 2.10.1 (`Gemfile.lock`) |
| kamal-proxy | `basecamp/kamal-proxy:v0.9.0` (Kamal 2.10.1 `MINIMUM_VERSION`, its default) |
| Caddy | `caddy:2` = v2.11.9 |
| Client | curl 8.18.0 on the host |

**Kamal path.** One app container and one kamal-proxy container on a shared
network, kamal-proxy publishing port 80 on loopback. kamal-proxy was deployed with
the exact arguments Kamal 2.10.1 generates from `config/deploy.yml`
(`Kamal::Configuration#role(:web).proxy.deploy_command_args`), run twice side by
side:

- before (`HEAD` deploy.yml, no `proxy:` block): `--deploy-timeout="30s"
  --drain-timeout="30s" --buffer-requests --buffer-responses --log-request-header=...`
- after: the same plus `--target-timeout="900s"`

**Compose path.** The repository's `docker-compose.yml` and `Caddyfile` unchanged,
with a test override that uses the prebuilt image and publishes Caddy on
`127.0.0.1:18443:443`. `REGISTRY_HOST=localhost` makes Caddy issue a certificate
from its internal CA (no ACME). The client speaks HTTP/2 to Caddy.

**Transfers.** Registry V2 API with a personal access token. Upload: `POST
/v2/<name>/blobs/uploads/`, one throttled `PATCH` with the whole blob, then `PUT
?digest=` and a `HEAD` check. Download: throttled `GET /v2/<name>/blobs/<digest>`,
then the received file's sha256 is compared. Throttling is `curl --limit-rate`
(KiB/s). Random blobs of 96 MiB, plus 256 MiB for the second Compose download run.

## Results

| Path | Direction | Size, rate | Planned | Result |
|---|---|---|---|---|
| Kamal before | upload | 96 MiB, 100K | 983 s | PATCH `202` at 983.4 s, PUT `201`, HEAD `200` |
| Kamal before | download | 96 MiB, 100K | 983 s | `200` at 983.5 s, sha256 matches |
| Kamal after | upload | 96 MiB, 100K | 983 s | PATCH `202` at 983.4 s, PUT `201`, HEAD `200` |
| Kamal after | download | 96 MiB, 100K | 983 s | `200` at 983.4 s, sha256 matches |
| Compose | upload | 96 MiB, 113K | 870 s | PATCH `202` at 869.7 s, PUT `201`, HEAD `200` |
| Compose | upload | 96 MiB, 100K | 983 s | **cut**: PATCH `502` at 901.0 s after 92,262,400 bytes; PUT `400`, HEAD `404` |
| Compose | download | 256 MiB, 300K | 874 s | `200` at 873.5 s, sha256 matches |
| Compose | download | 256 MiB, 270K | 971 s | **cut** at 907.5 s on the client (251,014,720 of 268,435,456 bytes) |
| Compose | download | 96 MiB, 113K | 870 s | **cut** at 68.1 s (7,924,774 bytes) |
| Compose | download | 96 MiB, 100K | 983 s | **cut** at 45.3 s (4,645,611 bytes) |

Header wait (kamal-proxy `target-timeout` only): a small server that answers `/up`
at once and any other path after 45 seconds, deployed on both kamal-proxy
containers with the same buffering flags.

| kamal-proxy | Result |
|---|---|
| before (default 30 s) | `504` at 30.0 s |
| after (`900s`) | `200` at 45.0 s |

Puma slow-reader probe: throttled `GET` from inside the Compose app container,
straight to Puma (`localhost:3000`) or to Thruster (`localhost:80`), 96 MiB blob.

| Target, rate | Result |
|---|---|
| Puma, 100K | cut at 62.4 s (6,392,553 bytes) |
| Thruster, 100K | cut at 53.7 s (5,499,855 bytes) |
| Puma, 200K / 400K | no cut within the 150 s cap |
| Puma, 700K / 1M | completed in 140.3 s / 95.9 s |

## Why

- **kamal-proxy `target-timeout`** is Go's `Transport.ResponseHeaderTimeout`
  (`internal/server/target.go`): the wait for response headers after the request,
  body included, has been written to the app. kamal-proxy's HTTP server sets no
  read or write timeout (`internal/server/server.go`). So the 30-second default
  never cut a slow transfer; it only answers `504` when the app takes over 30
  seconds to start its response.
- **Kamal buffering.** Kamal passes `--buffer-requests --buffer-responses` unless
  `proxy.buffering` turns them off, and no body size limit unless
  `max_request_body` / `max_response_body` is set (kamal-proxy v0.9.0 default 0 =
  unlimited). kamal-proxy reads the whole upload before forwarding it and the whole
  download before sending it (`response_buffer_middleware.go`), spilling bodies over
  1 MB to `os.CreateTemp` files in its container. Thruster therefore saw each
  transfer in under half a second.
- **Compose** streams end to end, so Thruster's 900-second read timeout (uploads)
  and write timeout (downloads) are the limit.
- **Puma's write limit.** Puma 7.2.4 waits at most `WRITE_TIMEOUT = 10` seconds
  (`lib/puma/const.rb`, used in `Request#fast_write_str`) for a socket to become
  writable, then drops the connection. On the Compose path Puma's socket drains at
  the client's pace; a slow enough client leaves it unwritable for over 10 seconds.

## Key log lines

kamal-proxy (Kamal before; after shows the same pattern):

```text
2026-12-10T00:14:20.008Z PATCH /v2/tt/up/blobs/uploads/9d4f878c-... status=202 duration_ns=983378238989 req_len=100663296
2026-12-10T00:12:55.461Z GET /v2/tt/dl/blobs/sha256:7615de4f... status=200 duration_ns=898920027121 resp_len=100663296
```

Thruster in the same app (the request reached it only after kamal-proxy had the
whole body; the download left it at once):

```text
2026-12-10T00:14:20.008Z PATCH /v2/tt/up/blobs/uploads/9d4f878c-... status=202 dur_ms=408
2026-12-09T23:57:57.027Z GET /v2/tt/dl/blobs/sha256:7615de4f... status=200 dur_ms=482
```

kamal-proxy header wait, before:

```text
{"msg":"Request","host":"slow.test","path":"/slow","status":504,"duration":30001161535,...}
```

Compose, 983-second upload (Thruster, then Caddy):

```text
{"time":"2026-12-10T00:12:56.960Z","msg":"Unable to proxy request","path":"/v2/tt/up960/blobs/uploads/025a09ef-...","error":"context canceled"}
{"time":"2026-12-10T00:12:56.960Z","msg":"Request","path":"/v2/tt/up960/blobs/uploads/025a09ef-...","status":502,"dur":900001,"method":"PATCH",...}
{"level":"error","logger":"http.log.error","msg":"readfrom tcp ...->...:80: write tcp ...: use of closed network connection","duration":900.466727084,"status":502,...}
```

Compose, 874-second download completed (Thruster):

```text
{"time":"2026-12-10T00:18:26.199Z","msg":"Request","path":"/v2/tt/dl2/blobs/sha256:54dbcf46...","status":200,"dur":866555,"method":"GET",...}
```

Compose, 971-second download (Caddy at 00:19:07.2, about 908 s after the request):

```text
{"level":"warn","logger":"http.handlers.reverse_proxy","msg":"aborting with incomplete response","upstream":"app:80","error":"reading: unexpected EOF"}
```

Compose, 100-113 KiB/s downloads (Thruster reading from Puma, 34 s and 54 s in):

```text
{"time":"2026-12-09T23:58:30.266Z","msg":"httputil: ReverseProxy read error during body copy: unexpected EOF"}
{"time":"2026-12-09T23:58:50.088Z","msg":"httputil: ReverseProxy read error during body copy: unexpected EOF"}
```

## Not covered

- A real `docker push` / `docker pull`, TLS on kamal-proxy (`proxy.ssl`), and a
  real network link; throttling was on the client over loopback.
- The kamal-proxy disk use for buffered multi-GB layers.
- The Puma cut-off rate on a real link: it depends on socket buffer sizes, so the
  100-270 KiB/s boundary measured here is only indicative.
