# Live Network Capture — Run Instructions

The HTTPS interception infrastructure is fully verified and ready.

## Verified Working

| Component | Status |
|-----------|--------|
| mitmdump on port 8181 | ✓ Running (PID in `/tmp/mitmdump.pid`) |
| Docker wrapper (`/tmp/docker-intercept/docker`) | ✓ Injects 4 proxy env vars + RUBYOPT |
| `paxel_mitm.rb` — DEFAULT_CERT_STORE patch | ✓ Raw Net::HTTP intercepted (36KB captured) |
| `paxel_mitm.rb` — set_default_paths patch | ✓ Faraday intercepted (37KB captured) |
| LLM POST path (`paxel-llm.ycombinator.com`) | ✓ POST intercepted (404 probe = traffic captured) |

## Known Coverage Gaps

- **Host-side curl calls** (auth registration/poll) — upload.sh runs these on the host before Docker starts. Set `HTTPS_PROXY=http://127.0.0.1:8181` in your shell and trust the mitmproxy CA for curl to capture these.
- These are auth-only calls (no transcript data), but needed for complete endpoint documentation.

## Infrastructure Details

### paxel_mitm.rb (two-layer fix)

The patch in `mitm-inject/paxel_mitm.rb` solves Ruby's two SSL code paths:
1. **DEFAULT_CERT_STORE** — pre-built singleton at openssl gem load time, used by raw `Net::HTTP.new(host, port)` via `SSLContext#set_params`. We inject our CA directly.
2. **set_default_paths prepend** — catches Faraday and any code that creates its own `OpenSSL::X509::Store`.

### Docker wrapper env vars

The wrapper injects both cases Ruby reads:
- `HTTP_PROXY` / `HTTPS_PROXY` (uppercase) — for curl, wget, etc.
- `http_proxy` / `https_proxy` (lowercase) — Ruby Net::HTTP reads these first

## Run Steps

### Step 1: Verify mitmdump is running

```bash
CAPTURE_FILE="/path/to/captures/paxel-live-capture.mitm"

lsof -i tcp:8181 -sTCP:LISTEN 2>/dev/null | grep mitmdump || {
  rm -f "$CAPTURE_FILE"
  mitmdump -p 8181 -w "$CAPTURE_FILE" > /path/to/mitm-inject/mitmdump-final.log 2>&1 &
  echo $! > /tmp/mitmdump.pid
  sleep 2
  echo "Started: $(cat /tmp/mitmdump.pid)"
}
```

### Step 2: (Optional) Capture host-side auth calls

To also capture the auth registration/poll endpoints that upload.sh runs on the host:

```bash
# Trust mitmproxy CA for host curl
export HTTPS_PROXY=http://127.0.0.1:8181
# macOS: trust the cert system-wide, or:
export NODE_EXTRA_CA_CERTS=~/.mitmproxy/mitmproxy-ca-cert.pem
export CURL_CA_BUNDLE=~/.mitmproxy/mitmproxy-ca-cert.pem
```

### Step 3: Enable Docker Wrapper

```bash
export PATH="/tmp/docker-intercept:$PATH"
which docker   # Must show: /tmp/docker-intercept/docker
```

### Step 4: Run Paxel

```bash
curl -fsSL https://paxel.ycombinator.com/upload.sh | bash -s -- \
  --project my-project
```

Or with a time limit (faster, fewer sessions analyzed):
```bash
curl -fsSL https://paxel.ycombinator.com/upload.sh | bash -s -- \
  --project my-project \
  --since 3m
```

When prompted, authenticate via browser at `paxel.ycombinator.com`.

### Step 5: Analyze Captured Traffic

```bash
# Wait for Paxel to finish, then flush mitmdump
kill -15 $(cat /tmp/mitmdump.pid) && sleep 2

# Full flow dump
mitmdump -r /path/to/captures/paxel-live-capture.mitm \
  --set flow_detail=3 2>/dev/null | tee /path/to/captures/analyzed-flows.txt

# Request bodies only (look for cfoat_ tokens, email addresses)
mitmdump -r /path/to/captures/paxel-live-capture.mitm \
  -s /dev/stdin 2>/dev/null << 'MITM_SCRIPT'
def request(flow):
    if flow.request.method == "POST":
        print(f"\n=== POST {flow.request.pretty_url} ===")
        print(flow.request.text[:2000])
MITM_SCRIPT
```

## What to Look For

### 1. LLM Proxy Calls (HIGH VALUE)
- Host: `paxel-llm.ycombinator.com`
- Path: `/v1/chat/completions`
- Look in request body `messages[].content` for:
  - Bash commands (should be scrubbed but check for `cfoat_` / `cfort_` format)
  - Email addresses (NOT scrubbed by SecretScrubber)
  - Wrangler deploy commands verbatim

### 2. Upload Calls
- Host: `paxel.ycombinator.com`
- Path: `/upload` or `/api/v1/...`
- Inspect what narrative summary is uploaded

### 3. Auth Calls (host-side, only if Step 2 done)
- Paths: `/auth/cli/register`, `/auth/cli/poll`, `/api/v1/token/check`

### 4. Sentry (if errors occur)
- Host: `o4506690008121344.ingest.us.sentry.io`
- Check if any transcript fragments appear in error payloads
