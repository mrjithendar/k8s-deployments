# Claude Code in VS Code through Contabo LiteLLM

Claude Code and its file/shell tools run on the Mac. Only model requests go to
`https://jithendar.com/llm`. Do not append `/v1` to `ANTHROPIC_BASE_URL`.
`https://jithendar.com/litellm` is unverified and is not the configured route.

## Review and ownership (2026-12-07)

Reviewed k8s-deployments `3669998` (master) and moks-rag `03de918`; the LiteLLM
files are unchanged in moks-rag origin/main `820ea84`. No AGENTS.md applies in
these repositories or their workspace ancestors. This is a runbook-only change:
no cluster apply, model creation, credential change, database write, or rollout.

| Owner | Source and responsibility |
| --- | --- |
| k8s-deployments | `.github/workflows/create-contabo-k3s.yml`: infrastructure job uses `minikube-infrastructure`, `vars/contabo-k3s.tfvars`, and state key `terraform/contabo-k3s-infrastructure.tfstate` |
| k8s-deployments | `minikube-infrastructure/vars/contabo-k3s.tfvars`: `ingressgateway.yaml` + `ingressgateway-nodeport.yaml`, Cloudflare proxy, PostgreSQL database/login for LiteLLM, Valkey database 8 |
| k8s-deployments | `minikube-infrastructure/istio.tf`: shared `deploy/minikube/istio/edge` chart plus Terraform Cloudflare values; the directory name does not mean this is a minikube deployment |
| k8s-deployments | `contabo-k3s/infrastructure-features.sh`: Access team/audiences from workflow environment; `contabo-k3s/ansible/edge.yml`: HAProxy in front of Istio NodePorts |
| k8s-deployments | `deploy/minikube/istio/edge/values.yaml` and `templates/`: `/llm` delegates to `rag/litellm`; Cloudflare JWT validation and missing-token DENY policy protect `/llm` including API, UI and management |
| moks-rag | `deploy/argocd/litellm-app.yaml`: `moks-rag-litellm`, tracks main, path `deploy/k8s/litellm`, automated prune/self-heal |
| moks-rag | `deploy/k8s/litellm/litellm.yaml`: Deployment, Service, configuration and service account; `routing.yaml`: delegated VirtualService and caller policy |

The deployed image is `ghcr.io/berriai/litellm:main-latest@sha256:a6306e48c148a33b564a0837a987a5d7f37b976b1562b16b8f4accd3b08db26a`,
reporting **1.112.0.dev2**. PostgreSQL stores models, encrypted provider credentials,
users and virtual keys. `STORE_MODEL_IN_DB=True`; no Git `model_list` is needed.
`LITELLM_SALT_KEY` must not be rotated casually. `disable_env_credential_login=true`:
UI users sign in by email/password, not the old `UI_USERNAME`/`UI_PASSWORD` Secret.
`disable_spend_logs=true` suppresses per-request DB logs; budget totals still work.

### Request path and protection

`POST /llm/v1/messages` → Cloudflare Access → worker HAProxy (PROXY protocol) →
Istio ingress → root VirtualService `istio-ingress/jithendar-com` → delegate
`rag/litellm` → `litellm.rag.svc.cluster.local:4000` → LiteLLM provider adapter.
Neither VirtualService rewrites `/llm`. The pinned server passes
`SERVER_ROOT_PATH=/llm` into FastAPI's `root_path`; prefixed and unprefixed API
paths both reach authentication. `PROXY_BASE_URL=https://jithendar.com/llm` keeps
UI URLs correct. The delegate has no request timeout, preserves streaming and
sets `Cache-Control: no-store, no-transform` on API/UI responses. Hashed static
assets have their existing separate rule. No route change is justified by the
observed failures.

Cloudflare intercepts API traffic **before** LiteLLM authentication. The existing
mechanism is a **Service Auth** policy admitting a service token (documented as
`moks-ci` in [Cloudflare setup](cloudflare-access-and-db-backups.md)). Send both
`CF-Access-Client-Id` and `CF-Access-Client-Secret` on every request, alongside
`Authorization: Bearer <LiteLLM virtual key>`. Do not replace Authorization with
Cloudflare credentials, reuse a browser cookie, or add an Access bypass for `/llm`.
A machine token must be authorized for the existing Access application. Its
current availability/expiry must be checked in Cloudflare; Actions secrets cannot
be read back. Do not repurpose CI credentials without the owner's authorization.

## Server-side model setup: pending prerequisites

Use the existing [Admin UI](https://jithendar.com/llm/ui/), Models and Credentials
pages. Create one explicit deployment per alias, with no fallback or wildcard
routing during qualification. Keep every provider secret on the server.

| Proposed alias | Verified existing integration | Exact model choice / availability |
| --- | --- | --- |
| `coding-gpt` | OpenAI API; credential `openai-api-key`; existing `ops-gpt-prompt-review` maps to `openai/gpt-6.2-sol` | That ID is configured, **not invocation-verified**. Qualify it before assigning the alias. |
| `coding-gemini` | Gemini API; credential `gemini-api-key`; existing image model `gemini/gemini-3.1-flash-image` | No coding text model verified. Select a tool-capable text model returned for this account; do not use the image model or assume the Mac's old `gemini-4-neon` exists. |
| `coding-bedrock-claude` | No Bedrock model or credential configured | Model ID, region and inference profile **pending account verification**. Do not call direct Anthropic Claude a Bedrock result. |

All three aliases are absent in the inspected gateway. None is currently qualified
or enabled as a client option. Once Bedrock passes the entire matrix below, use it
as the initial default. Add GPT and Gemini to the picker only after the same tests
pass. Anthropic does not support non-Claude models in Claude Code; LiteLLM provides
translation, which still needs testing with the installed extension.

For each alias, record provider, full `litellm_params.model`, credential reference,
region/profile if applicable, pinned LiteLLM digest, extension version, test date,
request ID and outcome. Listing a model or finding it in a pricing catalog proves
neither account permission nor Messages/tool compatibility.

1. In Credentials, use the existing OpenAI/Gemini credential references. Gemini
   API uses `gemini/<model-id>` and an API key. Vertex AI is a different path:
   `vertex_ai/<model-id>`, project, location and Google service-account/ADC
   credentials. No Vertex integration was observed; do not switch paths silently.
2. For Bedrock, establish a server-side AWS identity first. This is **non-EKS K3s**:
   an EKS IRSA annotation does not supply credentials. The deployed LiteLLM pod
   has no AWS environment credentials, projected AWS token or credential volume;
   its service account disables token automount. No AWS credential exists in the
   inspected LiteLLM credential store. The Mac's AWS Toolkit identity is not the
   pod identity. Use a dedicated, least-privilege AWS credential in LiteLLM's
   encrypted credential store, or separately design a renewable workload identity.
   Temporary credentials require `aws_session_token` and a renewal mechanism.
3. With that exact identity/region, inspect `aws bedrock list-foundation-models`
   and `aws bedrock list-inference-profiles --region REGION`; select a Claude
   model/profile supported by the pinned adapter and the account. Record the full
   ID/ARN and region. The current LiteLLM guide recommends
   `bedrock/invoke/<model-or-profile-id>` for Claude Code; validate that syntax
   against **1.112.0.dev2**, not only today's online documentation.
4. Grant `bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream` on the
   selected resources. Cross-region inference profiles also need the destination
   foundation-model resources permitted by IAM/SCPs. Read-only discovery actions
   are separate. Check model entitlement/Marketplace requirements and quotas in
   that AWS account; a successful list operation is insufficient.
5. Add Models with names exactly `coding-gpt`, `coding-gemini`,
   `coding-bedrock-claude`. Attach the relevant credential, explicit provider model
   and region/profile. Use the UI test and then the full Messages matrix below.
6. In Virtual Keys, create a dedicated `claude-code-mac` key restricted to these
   three aliases (initially only the aliases ready for validation). Set e.g.
   `max_budget=10`, `budget_duration=30d`, `rpm_limit=10`, and an expiry. Confirm
   limits in Key Info. Do not use `*`, an all-model team, a UI session token or the
   gateway master key. Do not print, commit, or place the key in workspace settings.

No required moks-rag manifest fix is established. If credential renewal requires
an injected file/helper, the dependency belongs in
`moks-rag/deploy/k8s/litellm/litellm.yaml` (credential volume/env and service account
configuration, plus its rollout annotation), reviewed separately. Do not duplicate
its Deployment, Service or VirtualService in k8s-deployments.

## macOS setup

Inspected official extension: `Anthropic.claude-code` **2.1.337**, darwin-arm64.
Its installed `package.json` supports machine-scoped `claudeCode.claudeProcessWrapper`
and `claudeCode.environmentVariables`. The wrapper receives the bundled Claude
binary as argument one. Shared Claude settings are `~/.claude/settings.json`.

The current Mac settings point to `http://127.0.0.1:4000`, select
`gemini-4-neon` for all model tiers/subagents, and set top-level `model=haiku`.
These conflict with the proposed gateway. Back up settings privately before editing;
existing settings/backups can contain secrets. Do not attach them to a PR.

### Keychain and launcher

Using **Keychain Access**, create three generic password items in the login keychain,
all with Account equal to your macOS username (`id -un`):

- Service/name `claude-litellm-virtual-key`: the dedicated restricted virtual key.
- Service/name `claude-litellm-cf-id`: the authorized Cloudflare service Client ID.
- Service/name `claude-litellm-cf-secret`: its Client Secret.

Enter passwords through the Keychain UI. Avoid `security ... -w SECRET`, terminal
history, clipboard dumps and shell tracing. Approve Keychain access deliberately
when the launcher reads the items. Locked/unavailable Keychain must fail closed.

Create this secret-free launcher (all tools and the child process stay local):

```sh
mkdir -p "$HOME/.local/bin"
chmod 700 "$HOME/.local/bin"
cat > "$HOME/.local/bin/claude-litellm" <<'SH'
#!/bin/bash
set -euo pipefail
set +x
account=$(/usr/bin/id -un)
read_secret() {
  /usr/bin/security find-generic-password -a "$account" -s "$1" -w
}
export ANTHROPIC_AUTH_TOKEN="$(read_secret claude-litellm-virtual-key)"
cf_id="$(read_secret claude-litellm-cf-id)"
cf_secret="$(read_secret claude-litellm-cf-secret)"
[[ -n "$ANTHROPIC_AUTH_TOKEN" && -n "$cf_id" && -n "$cf_secret" ]] || exit 1
for value in "$ANTHROPIC_AUTH_TOKEN" "$cf_id" "$cf_secret"; do
  [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] || exit 1
done
export ANTHROPIC_CUSTOM_HEADERS="CF-Access-Client-Id: $cf_id
CF-Access-Client-Secret: $cf_secret"
unset cf_id cf_secret value
unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN
unset CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY
export ANTHROPIC_BASE_URL=https://jithendar.com/llm
# The caller supplies the executable; VS Code passes its bundled binary here.
[[ $# -gt 0 && -x "$1" ]] || { echo 'Claude executable required' >&2; exit 1; }
exec "$@"
SH
chmod 700 "$HOME/.local/bin/claude-litellm"
```

Do not enable this launcher until the three Keychain items exist. It intentionally
has no plaintext or master-key fallback. A supported `apiKeyHelper` can alternatively
read the virtual key from Keychain, but it cannot by itself supply the two Cloudflare
headers. The wrapper supplies `ANTHROPIC_AUTH_TOKEN` and newline-separated
`ANTHROPIC_CUSTOM_HEADERS` at process launch, including launches from the Dock.
No secret is written to VS Code settings. Child shell tools inherit the environment;
keep normal approvals and never ask tools to dump it.

After Bedrock validation, merge these non-secret values into Claude **user** settings
(remove the old top-level `model`, `apiKeyHelper`, token/API key, custom headers,
provider mode switches and stale model overrides first):

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "https://jithendar.com/llm",
    "ANTHROPIC_MODEL": "coding-bedrock-claude",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "coding-bedrock-claude",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "coding-bedrock-claude",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "coding-bedrock-claude",
    "CLAUDE_CODE_SUBAGENT_MODEL": "coding-bedrock-claude"
  }
}
```

Do not overwrite unrelated settings. Inspect project `.claude/settings.json`,
`.claude/settings.local.json`, managed settings and VS Code environment overrides
for the same names. Environment values in settings are literal: `$(security ...)`
is not evaluated there. Use a new conversation to avoid a persisted session model.

Merge into **VS Code User settings**, substituting your absolute home path:

```json
{
  "claudeCode.claudeProcessWrapper": "/Users/YOUR_USER/.local/bin/claude-litellm",
  "claudeCode.disableLoginPrompt": true,
  "claudeCode.initialPermissionMode": "manual",
  "claudeCode.allowDangerouslySkipPermissions": false
}
```

Remove conflicting `claudeCode.environmentVariables` entries. Do not set
`CLAUDE_CODE_USE_BEDROCK`: the Mac uses Messages through LiteLLM, not AWS directly.
Fully quit/reopen VS Code after changing launch configuration. When started from a
terminal, `code .` can inherit that terminal's environment; an already-running Code
process may be reused with its old environment. Exports made in an integrated
terminal cannot alter its parent extension host. Dock launches are covered by the
Keychain wrapper without shell profile secrets. Actual Dock/terminal inheritance
verification remains pending in this environment; do not confuse documentation and
installed configuration-schema inspection with a successful authenticated session.

## Qualification and model switching

Run each alias separately: basic Messages → SSE → tool round trip → actual VS Code
session. No fallbacks, routing groups or substitute provider. Keep output limited to
status, event types and non-secret provider/request metadata. Never `curl -v` or log
request headers. Cloudflare credentials and virtual key must come from Keychain.

A reproducible Python smoke test is below. Save it outside the repository as
`/tmp/claude-gateway-smoke.py`, then run it through the wrapper:

```sh
~/.local/bin/claude-litellm "$(command -v python3)" /tmp/claude-gateway-smoke.py coding-bedrock-claude
# Repeat for coding-gpt and coding-gemini after creating their aliases.
```

```python
import json, os, sys, urllib.request, urllib.error
base = "https://jithendar.com/llm"
alias = sys.argv[1]
assert alias in {"coding-bedrock-claude", "coding-gpt", "coding-gemini"}
headers = {"Content-Type": "application/json", "anthropic-version": "2023-06-01",
           "Authorization": "Bearer " + os.environ["ANTHROPIC_AUTH_TOKEN"]}
for line in os.environ["ANTHROPIC_CUSTOM_HEADERS"].splitlines():
    name, value = line.split(":", 1)
    headers[name.strip()] = value.strip()
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args): return None
client = urllib.request.build_opener(NoRedirect)
def call(body, suffix="/v1/messages", auth=True, stream=False):
    h = dict(headers)
    if not auth: h.pop("Authorization")  # Keep Access auth: exercise LiteLLM's gate.
    req = urllib.request.Request(base + suffix, json.dumps(body).encode(), h)
    try:
        with client.open(req, timeout=150) as r:
            if not auth: raise SystemExit("FAIL: LiteLLM accepted request without virtual key")
            print(suffix, r.status, r.headers.get("Content-Type"),
                  r.headers.get("Cache-Control"))
            for name in ("x-litellm-model-id", "x-litellm-call-id"):
                if r.headers.get(name): print(name, r.headers[name])
            if stream:
                events = []
                for line in r:
                    if line.startswith(b"event:"):
                        event = line.decode().strip().split(":", 1)[1].strip()
                        events.append(event)
                        print("event", event, flush=True)
                assert "message_start" in events and "message_stop" in events
                return None
            return json.load(r)
    except urllib.error.HTTPError as e:
        print(suffix, "HTTP", e.code)  # Never dump a login page or echoed credentials.
        if not auth and e.code in (401, 403): return None
        raise SystemExit(1)
body = {"model": alias, "max_tokens": 128,
        "messages": [{"role": "user", "content": "Reply with OK."}]}
call(body, auth=False)
result = call(body)
assert result.get("type") == "message"
call(dict(body, stream=True), stream=True)
tool_body = dict(body, tools=[{"name": "echo_probe", "description": "Return a fixed test string",
    "input_schema": {"type": "object", "properties": {}, "additionalProperties": False}}],
    tool_choice={"type": "tool", "name": "echo_probe"})
result = call(tool_body)
tool = next(x for x in result["content"] if x["type"] == "tool_use")
assert tool["name"] == "echo_probe"
follow = dict(tool_body)
follow.pop("tool_choice")
follow["messages"] = body["messages"] + [
    {"role": "assistant", "content": result["content"]},
    {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool["id"],
                                  "content": "local-probe-ok"}]}]
assert call(follow).get("type") == "message"
# Diagnostic secondary operation; record unsupported results separately.
call({"model": alias, "messages": body["messages"]}, "/v1/messages/count_tokens")
```

Also send the same public POST with **neither** authentication layer (expect Access
redirect/denial), with invalid Access credentials (deny), and with valid Access plus
an invalid/expired virtual key (LiteLLM 401/403). Do not follow redirects carrying
credentials. Confirm an authenticated API response has `no-store, no-transform`;
Cloudflare's own redirect headers are not evidence of origin cache policy.

In a new disposable local directory, create `probe.txt` containing
`local-probe-ok`, open that directory in a new VS Code window, and open the official
Claude Code panel. Choose manual permissions. Ask: “Read probe.txt, then ask for
approval to run pwd. Report the string and working directory. Do nothing else.”
Approve only that harmless action. Verify the path is the Mac directory, the file
text matches, and the model selector has the intended alias. Repeat with each
qualified alias using `/model coding-gpt` or `/model coding-gemini`; use a fresh
conversation for each. Do not turn on automatic model discovery before qualifying
models, because it can expose unrelated gateway aliases in the picker.

Confirm provider identity by matching returned `x-litellm-model-id` to the Admin
UI model deployment and provider/region, plus provider-side request telemetry if
available. Response model strings alone may be rewritten. Existing per-request DB
spend logging is off; don't claim it supplied evidence or enable it silently.
Observe sanitized access-log request paths during the extension test and test any
secondary operation it actually uses (e.g. `/v1/messages/count_tokens`). None has
yet been observed from a gateway-configured extension session here. The synthetic
tool test above doesn't replace the real local-file/shell test.

## Validation record

| Check | Result on 2026-12-07 |
| --- | --- |
| Installed extension/schema | 2.1.337 darwin-arm64; wrapper, env and manual permission settings present |
| Existing actual extension session | UI shows `gemini-4-neon` and ECONNREFUSED; consistent with stale localhost config |
| Live deployment/source | Image digest/version and prefix-preserving delegate confirmed; no AWS credential configured |
| Pod-local POST `/v1/messages` and `/llm/v1/messages` without key | Both 401 JSON, demonstrating prefixed route reaches authentication |
| Pod-local `/llm/v1/messages/count_tokens` without key | 401 JSON; authenticated operation still pending |
| Pod-local `/llm/ui/` | 200 HTML |
| Public POST without credentials | 302 HTML from Access |
| Public POST with existing local LiteLLM token only | 302 HTML from Access; token validity cannot be inferred |
| Public machine-auth test | Pending authorized Access service token; none supplied locally |
| `coding-bedrock-claude` | Missing alias/AWS credential; model, region/profile, basic/SSE/tool/extension tests pending |
| `coding-gpt` | Alias absent; configured provider ID above, account invocation/basic/SSE/tool/extension tests pending |
| `coding-gemini` | Alias absent; coding model selection/basic/SSE/tool/extension tests pending |
| Dock/terminal and local tool test | Pending credentials and qualified default; existing UI inspection is not a pass |

Repository verification: `ROBOSHOP_AI_DIR=/path/to/roboshop-ai-app python -m pytest
-q -p no:cacheprovider -rs tests deploy/minikube` → **251 passed, 4 skipped**.
Skips: one collector binary check and three Vault render checks requiring external
inputs. Existing edge tests render the chart, including Access enforcement. No
manifest changes require a new deployment render. `git diff --check`, extracted
launcher `bash -n`, and smoke-test Python compilation pass. A launcher was staged
on the Mac at `~/.local/bin/claude-litellm` (mode 700), but not activated; user
settings and Keychain credentials were not changed.

## Troubleshooting, rotation and rollback

- **ECONNREFUSED**: check stale localhost URL, wrapper path and executable permission;
  no local LiteLLM daemon or port-forward should be needed for this public URL.
- **302/login HTML**: Cloudflare credentials missing, expired or not admitted by the
  Service Auth policy. Browser login alone does not authenticate Claude Code.
- **401/403**: distinguish Cloudflare/Istio denial from LiteLLM JSON authentication
  failure; check virtual-key expiry, alias allowlist, budget/rate limits, then upstream
  provider IAM/entitlement. Do not solve it with a master key or disabled Access.
- **404**: base is `/llm`, not `/llm/v1` or `/litellm`; confirm both delegate and
  pinned server root path. Inspect response type to distinguish site fallback.
- **Stalled streams**: require `text/event-stream` and incremental event arrival;
  inspect Cloudflare limits, connection idle time, Istio routing and provider timeout.
  The delegate has no timeout, but LiteLLM has `request_timeout: 120`; that is separate.
  Do not add response caching, buffering or broad retry/fallback workarounds.
- **Wrong model**: new session, inspect tier/subagent aliases, project settings,
  VS Code environment overrides and provider metadata; avoid resuming an old model.
- **Rotation**: create replacement restricted virtual key in the UI, update only its
  Keychain item, restart sessions, smoke-test, then revoke the old key in the UI.
  Rotate Cloudflare token separately with the same policy and retest both layers.
- **Rollback**: remove the wrapper setting and restore the private user-settings
  backup, then restart VS Code. Keep the launcher/Keychain items until you decide
  whether to remove them. Restoring the old localhost URL requires its old daemon.
  No manifests change in this PR, so there is no cluster rollback or deployment step.
  A future moks-rag manifest fix must be reverted there and reconciled by its Argo
  application; do not patch a duplicate resource from this repository.

## References

- [Anthropic: VS Code](https://code.claude.com/docs/en/vs-code)
- [Anthropic: gateway connection, headers and helpers](https://code.claude.com/docs/en/llm-gateway-connect)
- [Anthropic: gateway protocol and optional count_tokens](https://code.claude.com/docs/en/llm-gateway-protocol)
- [Anthropic: settings precedence](https://code.claude.com/docs/en/settings)
- [LiteLLM: Claude Code](https://docs.litellm.ai/docs/tutorials/claude_responses_api)
- [LiteLLM: Bedrock](https://docs.litellm.ai/docs/providers/bedrock)
- [LiteLLM: Gemini API](https://docs.litellm.ai/docs/providers/gemini)
- [LiteLLM: OpenAI](https://docs.litellm.ai/docs/providers/openai)
- [Cloudflare: service tokens](https://developers.cloudflare.com/cloudflare-one/access-controls/service-credentials/service-tokens/)

Docs were checked on the review date. Their latest examples are not evidence that
an account or the pinned release accepts a particular model.
