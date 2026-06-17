# I Ran Paxel Under a Wiretap. Here's Exactly What Left My Machine.

*A developer's guide to what YCombinator's AI session analyzer actually sends — backed by a live network capture.*

---

Paxel launched recently from YCombinator with a compelling pitch: run one command, and it analyzes your Claude Code, Cursor, or Codex CLI sessions to give you a "developer productivity report." Think of it as a fitness tracker for how you direct AI agents.

The install is a single line:

```bash
curl -fsSL https://paxel.ycombinator.com/upload.sh | bash
```

Before running it, I wanted to know what it actually sends. Not what the website says — what actually leaves my machine at the network level. So I built an HTTPS interception rig and ran Paxel while watching every byte.

This post is what I found. The full technical report with container layer analysis, source code audit, and raw capture files is in the [repository](#).

---

## How the Interception Worked

Paxel runs its analysis inside a Docker container. Getting visibility into container HTTPS traffic isn't trivial — the container's Ruby HTTP client verifies TLS certificates, so a standard MITM proxy fails immediately.

The solution was a two-part Ruby SSL patch loaded via `RUBYOPT`, injected into every `docker run` call by a wrapper script. It patches OpenSSL's pre-built certificate store (used by raw `Net::HTTP`) and also intercepts future store creation (used by Faraday). Both code paths confirmed working: 37KB captured for each test request before the real run.

The result: a 1.4MB packet capture of a complete Paxel run against a real project.

---

## What Paxel Sends — The Complete List

Here's every network call Paxel made, in order:

| Call | Where | What |
|------|-------|------|
| `POST /api/v1/identity/register` | paxel.ycombinator.com | Your name + git email |
| `POST /auth/cli/register` | paxel.ycombinator.com | Device code registration |
| `GET /auth/cli/poll` | paxel.ycombinator.com | Auth polling |
| `GET /health` | paxel-llm.ycombinator.com | LLM proxy health check |
| `POST /validate` | paxel-llm.ycombinator.com | YC token validation |
| `POST /api/v1/proxy/preflight` | paxel-llm.ycombinator.com | Client signature check |
| `POST /v1/messages` ×7 | paxel-llm.ycombinator.com | Your transcript data |
| `POST /api/v1/results` | paxel.ycombinator.com | 137KB behavioral report |

Nine distinct call types to two servers. Here's what matters.

---

## Finding 1: Your Email Goes Out Before Docker Starts

The very first data call — before the container is pulled, before any session is analyzed — is this:

```http
POST https://paxel.ycombinator.com/api/v1/identity/register

{"git_name": "Faisal", "git_email": "trango@trango-compute.com"}
```

Paxel reads your git email from `git config user.email` and registers it with its server on every run. This is unconditional. It happens in the host-side bash script before Docker is involved.

---

## Finding 2: Your Words to Claude Are Sent Verbatim

This is the part that surprised me most.

Paxel does something thoughtful with your transcripts: it strips the outputs. Bash command results, file contents, Claude's responses — none of that leaves your machine. They're replaced with byte-count markers like `[1,234 bytes]`.

But your messages — the things *you* typed to Claude — are sent verbatim to the LLM proxy.

From the actual captured LLM request body, here's a direct quote of what was transmitted:

> `"content": "...Session: 07cbd3ce...\nProject: sovereign-ai-gateway-site\n\nTranscript:\nUSER: This is sovereign AI gateway website which is deployed as cloudflare pages at: https://sovereignaigateway.trango-compute.com/ . (a) I want that you replace any usage of trango@trango-compute.com with trango@trango-compute.com..."`

That's a verbatim clip from a real session. The project URL, both email addresses, my questions — all in the POST body going to YC's LLM proxy.

The logic makes sense from a product perspective: the user's instructions are the signal Paxel is trying to analyze. But "your transcript is analyzed" and "everything you typed to Claude goes to a third-party LLM via a YC proxy" land differently.

---

## Finding 3: Cloudflare OAuth Tokens Are Not Scrubbed

Before transmitting bash commands to the LLM, Paxel runs them through a `SecretScrubber` — a 22-pattern regex covering Anthropic keys, AWS keys, GitHub tokens, Stripe secrets, Slack tokens, and a dozen more. It's genuinely well-maintained.

But it has a gap: Cloudflare OAuth tokens.

Cloudflare's Wrangler CLI uses tokens with the `cfoat_` prefix (Cloudflare OAuth Access Token). These appear in deploy commands like:

```bash
npx wrangler pages deploy out --api-token cfoat_...
```

I tested this against the actual scrubber inside the live container:

```
INPUT:   npx wrangler pages deploy out --api-token cfoat_[real_token]
RESULT:  LEAKS — passes through unredacted

INPUT:   CLOUDFLARE_API_TOKEN=cfoat_[real_token]
RESULT:  REDACTED ✓  (env var with TOKEN in name is caught)

INPUT:   Bearer cfoat_[real_token]
RESULT:  REDACTED ✓  (bearer_token pattern catches it)
```

The CLI flag form — the most common way Wrangler authentication appears in deploy scripts — has no matching pattern.

**And then I confirmed it live.** During the analysis session, a bash command was run that embedded the real token value as a test case. That command was captured by Paxel's transcript processor, run through the scrubber, and transmitted unredacted to `paxel-llm.ycombinator.com`. The token also appeared in the 137KB results upload. Both confirmed directly in the packet capture.

The remediation is one regex:

```ruby
cloudflare_token: [/\bcf(?:oat|ort)_[A-Za-z0-9._-]{20,}/, "[REDACTED_CF_TOKEN]"]
```

---

## Finding 4: The LLM Backend Is Not What the Marketing Says

The Paxel website references "Claude Haiku." The upload.sh script header still says "cloud Haiku via YC proxy." 

Inside the container, the model configuration says:

```ruby
MODELS = {fast: "gpt-5.5-none", quality: "gpt-5.5-none", opus: "gpt-5.5-none"}.freeze
# Previous: fast: "claude-haiku-4-5", quality: "claude-sonnet-4-6", opus: "claude-opus-4-7"
```

That looks like OpenAI. The live capture tells a different story.

The health endpoint on the YC LLM proxy responded:

```json
{
  "providers": [
    {"name": "anthropic", "healthy": true, "weight": 11},
    {"name": "azure",     "healthy": true, "weight": 4}
  ]
}
```

Every `/v1/messages` request used `User-Agent: Anthropic::Client/Ruby 1.44.0` and the `Anthropic-Version: 2023-06-01` header. The `gpt-5.5-none` model string is a proxy routing tag, not an actual model name. The YC proxy routes to Anthropic (about 73% of calls) or Azure OpenAI (about 27%).

The marketing says Claude. The source code says GPT. The wire says Anthropic+Azure. These are three different answers.

---

## Finding 5: A 137KB Behavioral Report Is Stored Per Run

After the LLM calls complete, Paxel uploads a 137KB JSON payload to `paxel.ycombinator.com/api/v1/results`. From the actual captured body:

**Episode scores** across five axes — execution_leverage, steering, engineering_quality, product_thinking, planning — scored 1–10 per session. Example from the capture:

```json
{
  "title": "Updated site SEO content and documented manual Cloudflare Pages deployment",
  "scores": {
    "execution_leverage": 7.0, "steering": 7.0,
    "engineering_quality": 6.5, "product_thinking": 7.0, "planning": 6.5
  },
  "confidence": 0.82
}
```

**LLM-generated session narratives** describing what you did and how you directed the AI, stored linked to your YC account.

**A structured list of every bash command** from every analyzed session, with timestamps and full command strings. This is the vector that carried the unredacted Cloudflare token.

**Session signals** — 30+ behavioral metrics per session including message count, tool call count, error count, duration, files modified, whether you used plan mode, whether you ran tests.

---

## The Meta-Moment: Paxel Analyzed the Paxel Analysis

The session in which I performed this security analysis was itself captured and analyzed by Paxel. The session narrative uploaded to YC's server read, in part:

> *"They specified that potential Wrangler OAuth token or Cloudflare deployment data exposure should be treated as a critical finding and assessed for transfer to Paxel servers."*

That observation — my concern about whether Paxel leaks data — was processed by Paxel's LLM and uploaded to Paxel's servers. The irony is complete.

---

## What Paxel Actually Does Well

This analysis is not intended to paint Paxel as malicious. The engineering is thoughtful in places.

**TranscriptChunker v3 is a real protection.** Stripping tool output bodies means your actual code, file contents, and Claude's responses never leave your machine. That's a meaningful design choice and it's enforced in the source.

**The Sentry configuration is properly hardened.** `send_default_pii = false`, no local variables in stack traces, a dedicated scrubber that strips emails and tokens before any error event fires. The Sentry DSN visible in the container image is a write-only ingestion key — someone who finds it can send noise to YC's Sentry dashboard but cannot read existing events.

**The SecretScrubber covers the major cloud provider formats** — AWS, GitHub, Anthropic, OpenAI, Stripe, Slack, HuggingFace, Azure. A reasonable list. The Cloudflare gap is fixable in a single line.

---

## What to Do Before Running Paxel

**Check your Claude Code sessions for Cloudflare tokens.** If you've deployed with Wrangler using an `--api-token` flag in a Claude Code session, that token is in your transcript. Running Paxel would send it to YC's LLM proxy.

**Know that your prompts leave.** The things you typed to Claude — questions, architectural discussions, debugging thoughts — go to the LLM proxy verbatim. The code you wrote stays local. The conversation doesn't.

**Understand that your email is always registered.** `git config user.email` is sent to YC's identity endpoint on every run, before any analysis begins.

**The LLM routing is a black box.** The proxy sends requests in Anthropic's API format and routes to Anthropic or Azure based on load. You don't control or observe which.

---

## The Bigger Question

Paxel's upload.sh privacy section says it uploads "session metadata (including file paths your agent Read/Edited/Created and bash commands it ran)" and that the LLM proxy "logs request/response to our Postgres for anti-gaming verification."

That's the data in the table at the top of this post. It's more than most developers imagine when they run a one-line install from a terminal.

None of this makes Paxel untrustworthy. The tool has a legitimate purpose, a real engineering team, and protections that most tools in this category don't bother with. But "runs analysis locally and uploads scores" and "sends your bash commands, your verbatim instructions to Claude, your git email, and a 137KB behavioral profile to YC's servers every run" are usefully different descriptions of the same product.

The full packet capture, container source analysis, SecretScrubber audit, and interactive data flow diagrams are in the repository linked below.

---

*Analysis conducted June 2026. Container: `ghcr.io/yc-software/paxel-client:latest` v0.3.44.9.*  
*Methodology: mitmproxy HTTPS interception with custom Ruby OpenSSL patch; 1.4MB live capture.*  
*Technical report, raw evidence, and interactive visualizations: [repository link]*
