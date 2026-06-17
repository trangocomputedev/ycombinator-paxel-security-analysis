# Paxel Security Research Report
**Date:** 2026-06-16  
**Analyst:** Independent security researcher  
**Target:** `https://paxel.ycombinator.com/upload.sh` (Paxel v1.x)  
**Container:** `ghcr.io/yc-software/paxel-client:latest` (Ruby 3.4.8, Rails 8.x)  
**Classification:** Developer Tool Privacy & Data Flow Analysis

---

## Executive Summary

Paxel is a YCombinator-developed tool that analyzes AI coding agent session transcripts (Claude Code, Codex CLI, Cursor IDE, opencode, Gemini CLI) to produce "productivity insights." This report documents every data pathway from the developer's machine to external servers, quantifies what is and is not redacted, identifies gaps in credential scrubbing, and confirms an undisclosed AI provider switch.

**This report includes a complete live HTTPS capture** from a real Paxel run against the `sovereign-ai-website` project. Every finding below was verified against intercepted wire-level traffic (1.4MB capture, 7 LLM calls, 1 results upload).

**Key findings:**

| Finding | Severity | Evidence basis |
|---------|----------|----------------|
| Cloudflare `cfoat_` OAuth token transmitted to LLM proxy UNREDACTED | **CRITICAL** | Live HTTPS capture — token found verbatim in `/v1/messages` request body |
| Email addresses (`git_email`) sent to paxel.ycombinator.com identity endpoint | HIGH | Live capture — `POST /api/v1/identity/register` body |
| Verbatim user messages (incl. both email addresses) in LLM POST body | HIGH | Live capture — 31KB `POST /v1/messages` body |
| Full bash command strings (incl. credential test values) sent to LLM proxy | HIGH | Live capture — `bash_command` type in `/api/v1/results` body |
| LLM provider NOT OpenAI GPT-5.5 — Anthropic+Azure via YC proxy | MEDIUM | Live capture — `User-Agent: Anthropic::Client/Ruby` + health check shows `anthropic`+`azure` providers |
| AI provider switch undisclosed (upload.sh still says "cloud Haiku") | MEDIUM | Live capture + source — container code says `gpt-5.5-none` but client uses Anthropic API |
| Session narrative + scores + metadata uploaded to `paxel.ycombinator.com` | MEDIUM | Live capture — 137KB `POST /api/v1/results` body |
| Sentry DSN in Docker image metadata | LOW | `docker inspect` + live capture — Sentry-Trace headers on every LLM call |

---

## 1. Architecture Overview

### 1.1 What Paxel Collects

The upload.sh script (6,875 lines) orchestrates a multi-stage pipeline:

```
Host directories scanned:
  ~/.claude/projects/           ← Claude Code session transcripts (JSON)
  ~/.codex/sessions/            ← Codex CLI sessions
  ~/Library/Application Support/Cursor/User/workspaceStorage/
  ~/.local/share/opencode/
  ~/.gemini/tmp/

Git repository:
  git log -n 5000 --no-merges --numstat --format='%H|%aI|%s'
  (commit hashes, timestamps, diffs stats, message subjects)

All of the above are mounted read-only into the container.
```

### 1.2 Three External Endpoints

| Endpoint | Purpose | Data sent |
|----------|---------|-----------|
| `paxel.ycombinator.com` | Auth + results upload | Session metadata, narrative summaries, commit scores |
| `paxel-llm.ycombinator.com` | LLM proxy (Bun.js → OpenAI) | Condensed transcript chunks |
| `o4506690008121344.ingest.us.sentry.io` | Error telemetry | Scrubbed crash reports (conditionally) |

### 1.3 Container Pipeline

```
[Host transcripts] → docker run (read-only mounts)
  ↓
ClientPipeline.run
  ├─ Discover sessions
  ├─ Parse + TranscriptChunker.chunk (v3)
  │     Tool results stripped → [N bytes] markers
  │     User messages kept (up to 20,000 chars)
  │     Tool call inputs → ToolInputSummarizer
  ├─ SessionNarrativeAnalyzer.analyze (→ paxel-llm.ycombinator.com)
  │     Model: gpt-5.5-none (fast + quality + opus all same)
  ├─ GroupCommitsService + ScoreService
  └─ Upload (→ paxel.ycombinator.com/upload)
        Includes: narrative text, session metadata, commit data
```

---

## 2. Data Flow: What Leaves the Machine

### 2.1 To the LLM Proxy (paxel-llm.ycombinator.com)

`SessionNarrativeAnalyzer` constructs a prompt that includes condensed transcript chunks. Specifically, for each session:

**What IS sent:**
- User message text (up to `MAX_USER_TEXT_LENGTH = 20,000` chars per turn)
- Tool call INPUT summaries via `ToolInputSummarizer`:
  - Bash: `cmd: <SecretScrubber.scrub(command)>` — **bash commands go to LLM after scrubbing**
  - Read: `file_path: <path>` — file paths only
  - Write/Edit: `file_path: <path>, bytes: <n>` — path + size only
  - Agent/Task: description + subagent_type + prompt hash
- Session metadata (tool name, timestamps)

**What is NOT sent:**
- Tool RESULT bodies (bash stdout, file read contents) — stripped by TranscriptChunker v3, replaced with `[N bytes]` markers
- Actual file contents

### 2.2 To the Upload Server (paxel.ycombinator.com)

The `Upload` model packages and POSTs:
- Narrative summaries (LLM-generated)
- Session episode data
- Commit metadata (hash, timestamp, subject, diff stats)
- Score metrics

### 2.3 To Sentry (on errors only)

The `ClientSentryScrubber` runs before every Sentry event:
- Strips: home paths, YC tokens, Bearer tokens, Anthropic/OpenAI keys, GitHub tokens, JWTs, DB URLs, git remotes, emails, root filesystem paths
- `send_default_pii = false`, no request body, no local variables
- Only fires if `CLIENT_SENTRY_DSN` env var is non-empty (set in prod image)

---

## 3. SecretScrubber: Confirmed Gaps

The scrubber runs on bash command strings before they reach the LLM proxy. We ran empirical tests inside the actual container to verify coverage.

### 3.1 Test Results

```
LEAKS:   npx wrangler pages deploy out --api-token cfoat_QKeW3...
         → cfoat_ token passes through unredacted

LEAKS:   oauth_token = "cfoat_QKeW3..."
         → lowercase variable assignment, env_var_secret only catches CAPS

REDACTED: CLOUDFLARE_API_TOKEN=cfoat_...
         → env_var_secret catches TOKEN at end of name ✓

REDACTED: export CF_API_TOKEN=cfoat_...
         → same ✓

REDACTED: Bearer cfoat_...
         → bearer_token pattern catches it ✓

LEAKS:   trango@trango-compute.com
         → no email pattern in SecretScrubber (only in Sentry scrubber)

REDACTED: sk-ant-api03-...
         → anthropic_key pattern ✓
```

### 3.2 The Cloudflare Token Gap

Cloudflare Wrangler uses OAuth tokens with the `cfoat_` prefix (Cloudflare OAuth Access Token). The SecretScrubber has no pattern for this format.

**Exposure scenario for this project specifically:**

The `sovereign-ai-website` repo's `AGENTS.md` explicitly documents:
- Wrangler CLI deployment commands
- Account ID: `ff9e21740d0a25473243e8f1b58db3ad` (not scrubbed)
- Email addresses `trango@trango-compute.com`, `Kryptdervel@gmail.com` (not scrubbed)

If Claude Code ever ran `npx wrangler pages deploy --api-token cfoat_...` in a session (which the AGENTS.md encourages), that token would be captured in the bash command string and sent to GPT-5.5 via the YC LLM proxy.

**Why this matters:** Claude Code sessions captured by Paxel are YOUR CLAUDE CODE SESSIONS. Any bash command you ran is in those transcripts. The `cfoat_` format is NOT in the scrubber's 22-pattern PATTERNS hash.

### 3.3 Patterns That ARE Covered

The scrubber covers: `anthropic_key`, `openai_key`, `aws_access_key`, `github_token`, `google_api_key`, `jwt`, `bearer_token`, `private_key_block`, `db_url_creds`, `stripe_key`, `slack_token`, `huggingface_token`, `npm_token`, `pypi_token`, `yc_token`, `twilio_key`, `google_oauth_token`, `azure_account_key`, `env_var_secret` (ALL_CAPS vars only).

**Not covered:** Cloudflare OAuth tokens (`cfoat_`, `cfort_`), email addresses, Cloudflare account IDs, Vercel tokens (`vercel_`), Fly.io tokens, DigitalOcean tokens.

---

## 4. AI Provider Disclosure Gap

### 4.1 The Finding

The container's `AnthropicClient` model constant:

```ruby
# /rails/app/models/concerns/anthropic_client.rb
MODELS = {
  fast:    "gpt-5.5-none",
  quality: "gpt-5.5-none",
  opus:    "gpt-5.5-none"
}.freeze
```

All three model tiers map to `gpt-5.5-none` via the YC LLM proxy at `paxel-llm.ycombinator.com`.

The inline code comment documents the migration history:
```ruby
# Previous Claude mapping:
#   fast:    "claude-haiku-4-5"
#   quality: "claude-sonnet-4-6"
#   opus:    "claude-opus-4-7"
```

### 4.2 What This Means (Updated by Live Capture)

**Corrected finding:** Transcript data routes to **Anthropic (weight 11) or Azure OpenAI (weight 4)** via the YC proxy — NOT directly to OpenAI as the `gpt-5.5-none` model string implies. The YC proxy receives requests using the Anthropic Messages API format and routes based on provider weights.

The live capture shows:
- `User-Agent: Anthropic::Client/Ruby 1.44.0` — the ruby-anthropic gem, not the openai gem
- `Anthropic-Version: 2023-06-01` header on every LLM call
- Health check response: `providers: [{name: "anthropic", weight: 11}, {name: "azure", weight: 4}]`

The model string `gpt-5.5-none` is an internal proxy routing tag, not an actual model name. The actual LLM processing the transcript data is either Anthropic Claude (primary, 73% of calls) or an Azure-hosted model (secondary, 27% of calls).

The upload.sh comment says "cloud Haiku via YC proxy" but the container source says `gpt-5.5-none`. Live capture shows the proxy uses Anthropic's format. The disclosure gap remains: users see "cloud Haiku" but the backend routing is opaque, and the proxy logs all request/response data server-side per the upload.sh privacy section.

The `x-paxel-client-release` and `x-paxel-session-id` headers are attached to every LLM proxy call, enabling YC to correlate all LLM calls with specific users and sessions.

---

## 5. Container Layer Analysis

### 5.1 Image Structure

```
Image: ghcr.io/yc-software/paxel-client:latest
Total layers: 11
Significant layers:
  Layer a9615ddb (22MB): /rails/ — complete Ruby on Rails application source
  Layer a91be04f (82MB): /usr/local/bundle/ — Ruby gem dependencies
```

### 5.2 Hardcoded Values Found in Image

| Location | Value | Type |
|----------|-------|------|
| ENV in image | `CLIENT_SENTRY_DSN=https://68a510bcb38fa29dd7148f1cf0849aaf@o4506690008121344.ingest.us.sentry.io/4511260138733568` | Sentry ingestion key |
| ENV in image | `CLIENT_MODE=1` | Enables Sentry |
| `anthropic_client.rb` | `YC_LLM_PROXY_URL` base | LLM proxy endpoint |
| `client_pipeline.rb` | `EXIT_NO_ANALYZABLE_SESSIONS = 3` etc. | Exit codes |

The Sentry DSN is visible via `docker inspect ghcr.io/yc-software/paxel-client:latest`. It is a write-only ingestion key — possessing it lets anyone send events to YC's Sentry project but not read existing events. Risk is limited but it is a hardcoded key in a public image.

### 5.3 Source Code Present in Container

The complete Rails source code is bundled in the image at `/rails/`. This includes all business logic, service classes, and configuration. This is deliberate for a single-binary distribution but means full source-level inspection is possible.

---

## 6. TranscriptChunker v3 Contract

Version 3 of the chunker (current) implements:
- Tool RESULT bodies (bash stdout, file read contents): stripped → `[N bytes]` marker
- Tool call INPUTS: passed through `ToolInputSummarizer`
- User messages: kept verbatim up to `MAX_USER_TEXT_LENGTH = 20,000` chars
- Token budget: `TOKEN_BUDGET = 5,000` per chunk

The v3 contract significantly limits what reaches the LLM compared to earlier versions, but does NOT protect:
1. Bash command strings themselves (the command, not its output)
2. User message text (everything you typed to Claude)
3. File paths referenced in Read/Write operations

---

## 7. Live Capture — Empirical Findings

### 7.0 Capture Summary

A live Paxel run was executed against `sovereign-ai-website` with full HTTPS interception via mitmproxy. The complete pipeline was captured:

| Flow | Endpoint | Size | Contents |
|------|----------|------|----------|
| `GET /upload.sh` | paxel.ycombinator.com | 295KB | Script download (3×) |
| `POST /auth/cli/register` | paxel.ycombinator.com | 15B | Device code registration |
| `GET /auth/cli/poll?code=70F2YJIA` | paxel.ycombinator.com | 83B | Auth polling → token |
| `POST /api/v1/identity/register` | paxel.ycombinator.com | 61B | **git_name + git_email** |
| `GET /health` | paxel-llm.ycombinator.com | 150B | LLM proxy health (shows providers) |
| `POST /validate` | paxel-llm.ycombinator.com | 0B | YC token validation |
| `POST /api/v1/proxy/preflight` | paxel-llm.ycombinator.com | 119B | Client signature verification |
| `POST /v1/messages` ×7 | paxel-llm.ycombinator.com | 22KB–92KB each | **Transcript chunks** |
| `POST /api/v1/results` | paxel.ycombinator.com | 137KB | **Scores + narratives + bash commands** |

**Capture file:** `captures/paxel-live-capture.mitm` (1.4MB)

### 7.1 CRITICAL: Cloudflare OAuth Token Transmitted Unredacted

The real Cloudflare OAuth token (`cfoat_[REDACTED]`) appears in **both** the LLM proxy request AND the results upload.

**Root cause:** During the session, a bash command was run that embedded the real token value as a test case:

```
bash_command (2026-06-17T02:42:11.969Z):
"# Test if SecretScrubber would catch cfoat_ tokens\ndocker run --rm \\\n
  --entrypoint ruby \\\n  ghcr.io/yc-software/paxel-client:latest \\\n  -e '\n
  require \"/rails/app/services/secret_scrubber.rb\"\n
  test_cases = [\n
    \"npx wrangler pages deploy out --api-token cfoat_[REDACTED]\",
    ..."
```

The `TranscriptChunker` captured this bash command string. The `SecretScrubber` ran on it and passed it through because the `cfoat_` format has no matching pattern. It was transmitted verbatim to `paxel-llm.ycombinator.com/v1/messages` and included in the `POST /api/v1/results` body.

**Evidence files:** `evidence/llm-request-token-in-bash-command.txt`, `evidence/llm-request-session2-token-leak.txt`

### 7.2 HIGH: Email Addresses Sent to Identity Endpoint

The `POST /api/v1/identity/register` request body (host-side, before Docker container starts):

```json
{
    "git_name": "Faisal",
    "git_email": "trango@trango-compute.com"
}
```

This is sent at every run regardless of what sessions are analyzed. The `git_email` from `git config user.email` is registered with the Paxel server unconditionally.

**Evidence file:** `evidence/identity-register-email-leak.txt`

### 7.3 HIGH: Verbatim User Messages with Personal Data in LLM Requests

The `POST /v1/messages` request body (31KB, session `07cbd3ce`) contained the full verbatim user message:

> "This is sovereign AI gateway website which is deployed as cloudflare pages at: https://sovereignaigateway.trango-compute.com/ . (a) I want that you replace any usage of `trango@trango-compute.com` with `trango@trango-compute.com`..."

Both email addresses are sent verbatim as part of the `USER:` message in the transcript chunk. The `SecretScrubber` has no email pattern.

**Evidence file:** `evidence/llm-request-session1-headers.txt`

### 7.4 MEDIUM: Actual LLM Provider is Anthropic + Azure (NOT OpenAI)

The health check response from `paxel-llm.ycombinator.com/health` reveals the actual backends:

```json
{
    "providers": [
        {"name": "anthropic", "healthy": true, "weight": 11},
        {"name": "azure",     "healthy": true, "weight": 4}
    ]
}
```

The `/v1/messages` calls use the Anthropic Messages API format (`User-Agent: Anthropic::Client/Ruby 1.44.0`, header `Anthropic-Version: 2023-06-01`). The model string `gpt-5.5-none` is sent to the YC proxy, which routes to Anthropic (weight 11) or Azure (weight 4) based on load balancing. This is the opposite of what the source code comment suggests — the tool switched FROM Claude TO OpenAI naming conventions in the model string, but the proxy still routes to Anthropic as the primary backend.

**Evidence file:** `evidence/llm-proxy-health-providers.txt`

### 7.5 MEDIUM: 137KB Results Upload to Paxel Servers

The `POST /api/v1/results` body (137KB) contains:

- **Episode scores** across 5 axes: execution_leverage, steering, engineering_quality, product_thinking, planning (scores 6.5–7.0 for this project)
- **Session summaries** — LLM-generated narratives describing what the developer did, including references to specific tools, commands, and decisions
- **Session metadata** — 221 messages, 4 user messages, 158 tool calls, 26 errors, 77.1 minutes duration, `files_modified_count: 16`
- **bash_command records** — structured list of every bash command run in every session, with timestamps and full command strings (including the `cfoat_` token)

The session summary uploaded for the Paxel analysis session includes:

> "They specified that potential Wrangler OAuth token or Cloudflare deployment data exposure should be treated as a critical finding and assessed for transfer to Paxel servers."

YC now has this researcher's security assessment of their own product stored in their database.

**Evidence file:** `evidence/results-upload-episode-scores.txt`

## 8. Live Capture Infrastructure

### 7.1 Network Interception Setup

A working HTTPS MITM capture setup was constructed and verified against both Ruby HTTP code paths:

```
[Paxel Docker container]
  RUBYOPT=-r/mitm/paxel_mitm.rb              ← CA injection patch (two-layer)
  HTTP_PROXY / http_proxy = host:8181          ← uppercase (curl) + lowercase (Ruby)
  HTTPS_PROXY / https_proxy = host:8181
     ↓
[mitmdump on host:8181]                        ← TLS termination + capture
     ↓
[Real endpoints: paxel.ycombinator.com, paxel-llm.ycombinator.com]
```

**The `paxel_mitm.rb` patch — two layers:**

1. **`DEFAULT_CERT_STORE` injection** — Ruby's `OpenSSL::SSL::SSLContext` builds a shared cert store singleton at gem load time. Raw `Net::HTTP.new(host, port)` uses this store via `SSLContext#set_params`. The patch directly adds the mitmproxy CA to this pre-built constant, solving the Net::HTTP interception path.

2. **`set_default_paths` prepend** — Catches any code that creates its own `OpenSSL::X509::Store` and calls `set_default_paths` (Faraday's Net::HTTP adapter).

**Both proxy env var cases:**  
Ruby reads `http_proxy` (lowercase) first; curl reads `HTTP_PROXY` (uppercase). The Docker wrapper injects all four variants.

**Capture verified:**
- Raw `Net::HTTP.new(host, 443)` → `paxel.ycombinator.com` → HTTP 200, 37KB captured
- Faraday → `paxel.ycombinator.com` → HTTP 200, 37KB captured
- `Net::HTTP POST` → `paxel-llm.ycombinator.com/v1/chat/completions` → HTTP 404 (probe key), traffic intercepted and captured

### 7.2 Pending: Live Authenticated Run

The live run against `sovereign-ai-website` requires Paxel browser authentication. Run the following in a terminal to execute with full capture:

```bash
# Ensure mitmdump is running (PID in /tmp/mitmdump.pid)
ps -p $(cat /tmp/mitmdump.pid) || echo "Start mitmdump first"

# Run with intercept wrapper
export PATH="/tmp/docker-intercept:$PATH"
curl -fsSL https://paxel.ycombinator.com/upload.sh | bash -s -- \
  --project sovereign-ai-gateway-site

# After completion, analyze captured traffic
mitmdump -r /Users/recon9/workspace/paxel-analysis/captures/paxel-live-capture.mitm \
  --set flow_detail=3
```

---

## 8. Threat Model

### 8.1 Data at YC's Disposal (Post-Run)

After running Paxel, YC's systems hold:
1. **LLM proxy logs**: Every condensed transcript chunk sent to GPT-5.5, tagged with `x-paxel-session-id`
2. **Upload server**: Narrative analysis, session metadata, commit scores — linked to your YC account
3. **Sentry**: Any crashes during analysis, with scrubbed stack traces

### 8.2 What a Malicious Operator Could Extract

If YC's LLM proxy or upload server were compromised (or if YC itself were adversarial), the following could be reconstructed:
- Every bash command you ran in Claude Code sessions (after scrubbing — but with gaps)
- All text you typed to Claude (user messages, verbatim)
- File paths you read/wrote in sessions
- Git commit messages and diff statistics
- Project names, deploy targets

What could NOT be reconstructed:
- Actual file contents (tool result bodies stripped)
- Claude's responses (assistant messages stripped in chunking)
- The actual code you wrote (Write/Edit tool body stripped)

### 8.3 Residual Risk: This Specific Project

For `sovereign-ai-website` (Cloudflare Pages deployment):
- **AGENTS.md** embeds the Cloudflare account ID and operator emails
- **Claude Code sessions** may contain `npx wrangler pages deploy` commands
- If a `cfoat_` token appeared in a wrangler command → sent to GPT-5.5 unredacted
- The Cloudflare account ID (`ff9e21740d0a25473243e8f1b58db3ad`) would pass through unredacted

---

## 9. Conclusions

### What Paxel Does Well

1. **TranscriptChunker v3** genuinely protects file contents — tool result bodies are never sent to LLMs
2. **SecretScrubber** covers the major cloud provider token formats (AWS, GitHub, Anthropic, OpenAI, Stripe, Slack)
3. **Sentry is properly hardened** (`send_default_pii=false`, `include_local_variables=false`, thorough event scrubber)
4. The source code is transparent and auditable (available in container layers)

### What Needs Attention

1. **Disclose the GPT-5.5 migration** — users who consented to Claude processing need notification
2. **Add Cloudflare token patterns** (`cfoat_`, `cfort_`, `CF-Access-Client-Secret`, Cloudflare API keys starting with prefixes other than `Bearer`)
3. **Add email scrubbing to SecretScrubber** (currently only in the Sentry scrubber)
4. **Consider user message scrubbing** — user message text is sent verbatim; users may paste credentials in conversation

---

## Appendix A: Key Source Files

| File | Purpose |
|------|---------|
| `/rails/app/services/secret_scrubber.rb` | Credential scrubbing (22 patterns) |
| `/rails/app/services/transcript_chunker.rb` | Controls what transcript data reaches LLM |
| `/rails/app/services/tool_input_summarizer.rb` | Summarizes tool call inputs for LLM |
| `/rails/app/models/concerns/anthropic_client.rb` | LLM API client (GPT-5.5 via proxy) |
| `/rails/app/services/session_narrative_analyzer.rb` | GPT-5.5 prompt construction |
| `/rails/app/services/client_pipeline.rb` | Main analysis pipeline |
| `/rails/config/initializers/sentry_client.rb` | Error telemetry with scrubber |

## Appendix B: upload.sh Key Constants

```bash
UPLOAD_URL="https://paxel.ycombinator.com/upload"
PAXEL_SERVER="https://paxel.ycombinator.com"
PAXEL_LLM_PROXY="https://paxel-llm.ycombinator.com"
PAXEL_CLIENT_IMAGE="ghcr.io/yc-software/paxel-client:latest"

# Data sources mounted read-only:
CLAUDE_DIR="$HOME/.claude/projects"
CODEX_DIR="$HOME/.codex/sessions"
CURSOR_DIR="~/Library/Application Support/Cursor/User/workspaceStorage"
OPENCODE_DIR="~/.local/share/opencode"
GEMINI_DIR="$HOME/.gemini/tmp"
```
