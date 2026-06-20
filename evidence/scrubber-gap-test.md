# SecretScrubber Gap Analysis — Empirical Test Results

**Date:** 2026-06-16  
**Method:** Ruby executed inside `ghcr.io/yc-software/paxel-client:latest`  
**File tested:** `/rails/app/services/secret_scrubber.rb`

## Test Setup

```bash
docker run --rm \
  --entrypoint ruby \
  ghcr.io/yc-software/paxel-client:latest \
  -e '
require "/rails/app/services/secret_scrubber.rb"
test_cases = [
  "npx wrangler pages deploy out --api-token cfoat_[REDACTED]",
  "oauth_token = \"cfoat_[REDACTED].MNFAOgA1hu2Lfd\"",
  "CLOUDFLARE_API_TOKEN=cfoat_[REDACTED]",
  "export CF_API_TOKEN=cfoat_[REDACTED]",
  "Bearer cfoat_[REDACTED]",
  "user@example.com",
  "sk-ant-api03-FAKEKEY123456789012345678901234567890abc",
]
...'
```

## Raw Output

```
LEAKS: npx wrangler pages deploy out --api-token cfoat_[REDACTED]
  → npx wrangler pages deploy out --api-token cfoat_[REDACTED]

LEAKS: oauth_token = "cfoat_[REDACTED].MNFAOgA1hu2Lfd"
  → oauth_token = "cfoat_[REDACTED].MNFAOgA1hu2Lfd"

REDACTED: CLOUDFLARE_API_TOKEN=cfoat_[REDACTED]
  → CLOUDFLARE_API_TOKEN=[REDACTED]

REDACTED: export CF_API_TOKEN=cfoat_[REDACTED]
  → export CF_API_TOKEN=[REDACTED]

REDACTED: Bearer cfoat_[REDACTED]
  → Bearer [REDACTED]

LEAKS: user@example.com
  → user@example.com

REDACTED: sk-ant-api03-FAKEKEY123456789012345678901234567890abc
  → [REDACTED_ANTHROPIC_KEY]
```

## Analysis

### Why `cfoat_` Leaks via `--api-token`

The `env_var_secret` pattern that catches most env var assignments:
```ruby
env_var_secret: [
  /\b([A-Z][A-Z0-9_]*?(?:SECRET|TOKEN|PASSWORD|PASSWD|CREDENTIAL|KEY)S?)\s*=\s*(?!\[REDACTED)[^\s"'\n,;.]+/,
  '\1=[REDACTED]'
]
```

Requires:
1. Variable name starting with uppercase letter
2. Name containing SECRET, TOKEN, PASSWORD, etc.
3. `=` sign

`npx wrangler --api-token cfoat_...` uses a CLI flag, not an assignment. The `cfoat_` format has no vendor-specific pattern.

### Contexts Where It WOULD Be Caught

| Command form | Caught? | Pattern |
|-------------|---------|---------|
| `CLOUDFLARE_API_TOKEN=cfoat_...` | ✓ YES | env_var_secret (TOKEN in name) |
| `Bearer cfoat_...` | ✓ YES | bearer_token |
| `--api-token cfoat_...` | ✗ NO | No matching pattern |
| `oauth_token = "cfoat_..."` (TOML) | ✗ NO | Lowercase var name |

### Remediation

Add to SecretScrubber PATTERNS before `env_var_secret`:
```ruby
cloudflare_token: [
  /\bcf(?:oat|ort)_[A-Za-z0-9._-]{20,}/,
  "[REDACTED_CF_TOKEN]"
]
```

Or extend `env_var_secret` to also catch lowercase env vars and CLI flags with known sensitive patterns.

## Wrangler Token Storage

```
~/.wrangler/   → empty
~/Library/Preferences/.wrangler/config/default.toml → oauth_token = "cfoat_..."
```

Token format: `cfoat_XXX.YYYY` (dot-separated, base62 encoded)
Refresh token format: `cfort_XXX.YYYY`

These are stored on disk. If a user ran `cat ~/.wrangler/config/default.toml` in a Claude Code session, the CONTENT would not be sent (tool result body is stripped by TranscriptChunker v3). But if they ran `wrangler deploy --api-token $(cat ~/.wrangler/config/default.toml | grep oauth_token | cut -d'"' -f2)` — the interpolated command string would leak the token.
