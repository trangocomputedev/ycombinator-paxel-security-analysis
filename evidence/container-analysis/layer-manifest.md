# Paxel Container Image Layer Analysis

**Image:** `ghcr.io/yc-software/paxel-client:latest`  
**Pulled:** 2026-06-16  
**Total size:** ~400MB compressed

## Image Metadata

```json
{
  "Architecture": "linux/arm64",
  "Os": "linux",
  "Created": "2026-02-23T00:00:00Z",
  "Config": {
    "Env": [
      "RAILS_ENV=production",
      "CLIENT_MODE=1",
      "CLIENT_SENTRY_DSN=https://68a510bcb38fa29dd7148f1cf0849aaf@o4506690008121344.ingest.us.sentry.io/4511260138733568",
      "BUNDLE_DEPLOYMENT=1",
      "BUNDLE_WITHOUT=development:test"
    ]
  }
}
```

## Layer Summary

| Layer hash (short) | Size | Contents |
|-------------------|------|----------|
| base | ~130MB | Debian slim base + Ruby 3.4.8 runtime |
| a91be04f | 82MB | `/usr/local/bundle/` — Ruby gems |
| a9615ddb | 22MB | `/rails/` — Rails application source |
| remaining | <5MB | Config, scripts |

## Rails Application Structure (`/rails/`)

```
/rails/
├── app/
│   ├── models/
│   │   ├── concerns/
│   │   │   └── anthropic_client.rb    ← LLM client (GPT-5.5 via proxy)
│   │   └── upload.rb                  ← Upload model
│   └── services/
│       ├── client_pipeline.rb         ← Main analysis pipeline
│       ├── secret_scrubber.rb         ← Credential redaction (22 patterns)
│       ├── transcript_chunker.rb      ← Data minimization (v3)
│       ├── tool_input_summarizer.rb   ← Tool call input processing
│       ├── session_narrative_analyzer.rb  ← GPT-5.5 prompt + analysis
│       ├── decision_text_redactor.rb  ← Decision text redaction
│       └── ... (40+ service classes)
└── config/
    └── initializers/
        └── sentry_client.rb           ← Error telemetry config
```

## Sensitive Findings in Image Layers

### 1. Sentry DSN (Hardcoded in ENV)

```
CLIENT_SENTRY_DSN=https://68a510bcb38fa29dd7148f1cf0849aaf@o4506690008121344.ingest.us.sentry.io/4511260138733568
```

Visible via `docker inspect`. This is a write-only ingestion key — anyone can send events to YC's Sentry project but cannot read existing events. Risk: low.

### 2. LLM Model Constants (GPT-5.5, undisclosed)

```ruby
# /rails/app/models/concerns/anthropic_client.rb
MODELS = {
  fast:    "gpt-5.5-none",
  quality: "gpt-5.5-none",
  opus:    "gpt-5.5-none"
}.freeze
```

All analysis uses GPT-5.5 via `paxel-llm.ycombinator.com`, not Claude as documented.

### 3. SecretScrubber Pattern Coverage

22 patterns found. Missing: Cloudflare `cfoat_`/`cfort_` tokens, email addresses (only in Sentry scrubber).

## Verification Commands

```bash
# Pull image
docker pull ghcr.io/yc-software/paxel-client:latest

# Inspect ENV variables
docker inspect ghcr.io/yc-software/paxel-client:latest | jq '.[0].Config.Env'

# Read key source files
docker run --rm --entrypoint cat ghcr.io/yc-software/paxel-client:latest \
  /rails/app/models/concerns/anthropic_client.rb

docker run --rm --entrypoint cat ghcr.io/yc-software/paxel-client:latest \
  /rails/app/services/secret_scrubber.rb

docker run --rm --entrypoint cat ghcr.io/yc-software/paxel-client:latest \
  /rails/app/services/transcript_chunker.rb
```
