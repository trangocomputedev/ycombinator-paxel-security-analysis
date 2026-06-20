# AI Provider Switch — Evidence

**Finding:** Paxel documentation claims "Claude Haiku" but container source uses GPT-5.5.

## Source Code Evidence

### `/rails/app/models/concerns/anthropic_client.rb`

```ruby
MODELS = {
  fast:    "gpt-5.5-none",
  quality: "gpt-5.5-none",
  opus:    "gpt-5.5-none"
}.freeze

# Previous Claude mapping:
#   fast:    "claude-haiku-4-5"
#   quality: "claude-sonnet-4-6"
#   opus:    "claude-opus-4-7"
```

### LLM Proxy Configuration

```ruby
# Connection established to:
YC_LLM_PROXY_URL = "https://paxel-llm.ycombinator.com"

# Every request tagged with:
headers = {
  "Authorization"           => "Bearer #{ENV["YC_API_KEY"]}",
  "x-paxel-client-release" => CLIENT_RELEASE,
  "x-paxel-session-id"     => session_id
}
```

### `SessionNarrativeAnalyzer` (PROMPT_VERSION = "v5")

The SYSTEM_PROMPT in `session_narrative_analyzer.rb` contains the model-agnostic instruction block and references `PROMPT_VERSION = "v5"` — suggesting this is the GPT-specific refresh from the migration.

## What This Means Operationally

1. The ruby-openai gem is used (not the anthropic gem) for all LLM calls
2. The OpenAI-compatible API is called at `paxel-llm.ycombinator.com` (a Bun.js proxy)
3. The proxy holds a `YC_API_KEY` to authenticate with OpenAI
4. The Paxel user is identified only by `x-paxel-session-id`

## Data Processing Chain

```
User transcript
  → TranscriptChunker v3 (local, no network)
  → ToolInputSummarizer + SecretScrubber (local, no network)
  → POST paxel-llm.ycombinator.com/v1/chat/completions
    → YC proxy forwards to OpenAI GPT-5.5
    → OpenAI processes transcript data
    → Returns narrative analysis
  → Narrative stored + uploaded to paxel.ycombinator.com
```

## Timeline Reconstruction from Code Comments

| Version | Model |
|---------|-------|
| Original | `claude-haiku-4-5` (fast), `claude-sonnet-4-6` (quality), `claude-opus-4-7` (opus) |
| Migration | All three → `gpt-5.5-none` |
| Current (PROMPT_VERSION v5) | `gpt-5.5-none` for all tiers |

The migration is deliberate and documented in the source code. The marketing materials and upload.sh header comment have not been updated.
