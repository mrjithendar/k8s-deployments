# Kubernetes MCP server for Claude and ChatGPT

A read-only [kubernetes-mcp-server](https://github.com/containers/kubernetes-mcp-server) at
**https://jithendar.com/k3s-mcp**, so Claude and ChatGPT can look at the Contabo k3s cluster: pods, logs, events,
deployments, nodes. It cannot change anything, and it never sees a Secret or a ConfigMap.

## How a request gets in

1. Claude or ChatGPT calls `https://jithendar.com/k3s-mcp`. Cloudflare Access answers 401, and its
   `WWW-Authenticate` header points the client at Cloudflare's own metadata
   (`https://jithendar.com/cdn-cgi/access/.well-known/oauth-protected-resource`, served by Cloudflare's edge, never
   by the cluster). Managed OAuth does the rest: the client registers itself, you sign in at Cloudflare Access, the
   client gets an opaque token.
2. With the token, Cloudflare passes the request on with its signed `Cf-Access-Jwt-Assertion` header.
3. The Istio gateway checks that header (`deploy/minikube/istio/edge`, `cloudflare.access.apps`): it must be this
   application's token. No token, or the admin tools' token, gets a 403. A token for this application never opens the
   admin paths either. Without an AUD tag set, `/k3s-mcp` is refused to everyone.
4. The route (`deploy/minikube/k8s-mcp`, delegate of the jithendar.com routing table) drops the client's
   `Authorization` header, the Access token it has just checked and any cookies, and rewrites the path to the
   server's `/mcp`.
5. The server (namespace `k8s-mcp`, meshed; only the gateway may call it) answers with its own ServiceAccount:
   get, list and watch in the namespaces in `minikube-infrastructure/k8s-mcp.tf`, plus nodes, namespaces and
   storage. `read_only = true` hides every write tool; Secrets, ConfigMaps and RBAC objects are denied in its config
   and absent from its RBAC. It never gets `nodes/proxy` (the kubelet API, which also reaches exec), so the two node
   tools that need it are hidden. Its `server_instructions` name the namespaces it can read, so Claude and ChatGPT ask
   for those and not for cluster-wide lists, which RBAC refuses. It runs `stateless`: a pod restart does not break a
   connected client.

## Turning it on (your steps)

Order matters only in one place: until step 2 is applied, the gateway refuses `/k3s-mcp` to everyone, so nothing is
exposed while you set it up.

1. **Cloudflare Zero Trust → Access controls → Applications → Add an application → Self-hosted.**
   - Name: `k3s MCP`. Destination (public hostname): domain `jithendar.com`, path `k3s-mcp`.
   - Policy: **Allow**, include **Emails**: your own address only. Your usual identity provider for sign-in.
   - **Advanced settings → Managed OAuth: on**, dynamic client registration on, and:
     - Allowed redirect URIs: `https://claude.ai/*`, `https://claude.com/*` (Claude's connector callback is
       `https://claude.ai/api/mcp/auth_callback`) and `https://chatgpt.com/*` (ChatGPT's is
       `https://chatgpt.com/connector_platform_oauth_redirect`).
     - Allow localhost clients and Allow loopback clients: on, for Claude Code and the MCP Inspector.
     - Access token lifetime short (5 minutes to an hour), session longer (24 hours), as Cloudflare suggests.
   - Save. Cloudflare's rule for Managed OAuth is that the origin must check the Access JWT: the gateway does
     (step 3 above), so this setup meets it.
2. Copy the application's **Application Audience (AUD) tag** (Overview tab, 64 hex digits) into GitHub →
   `mrjithendar/k8s-deployments` → Settings → Environments → `contabo-k3s` → Variables as **`K8S_MCP_ACCESS_AUD`**.
   It is an identifier, not a secret (the workflow still masks it in logs). Cloudflare Access itself
   (`CLOUDFLARE_ACCESS_TEAM_DOMAIN`, `CLOUDFLARE_ACCESS_AUDIENCES`) must already be on
   (`docs/cloudflare-access-and-db-backups.md`).
3. Run **Create Contabo k3s** with scope "infrastructure only", action `plan`, then `apply`. The plan should add
   namespace `k8s-mcp`, release `k8s-mcp`, a RoleBinding `k8s-mcp-read` in each listed namespace the cluster has
   (ten by default; one it does not have yet is skipped), and change release `istio-edge`. It touches no node.

## Checks after the apply

```bash
# Cloudflare's sign-in, not the cluster: 401 with a WWW-Authenticate header naming resource_metadata
# (/cdn-cgi/access/.well-known/oauth-protected-resource).
curl -si https://jithendar.com/k3s-mcp -X POST -H 'Accept: application/json, text/event-stream' | head -20
# Straight to a worker (skipping Cloudflare) is refused by the gateway: 403.
# The server's view of itself:
kubectl --context contabo-k3s -n k8s-mcp logs deploy/k8s-mcp -c server
kubectl --context contabo-k3s auth can-i get secrets -n rag --as system:serviceaccount:k8s-mcp:k8s-mcp     # no
kubectl --context contabo-k3s auth can-i list pods -n rag --as system:serviceaccount:k8s-mcp:k8s-mcp       # yes
```

Then try it with the MCP Inspector (`npx @modelcontextprotocol/inspector`, transport Streamable HTTP, URL above)
before adding it to a client.

## Adding it to the clients

- **Claude** (claude.ai; the connector then also works in the desktop and mobile apps): Settings → Connectors →
  Add custom connector, name `k3s`, URL `https://jithendar.com/k3s-mcp`, no client ID or secret (Cloudflare
  registers Claude itself). Select Connect, sign in at Cloudflare Access, and the connector lists the read tools
  (`pods_list_in_namespace`, `pods_log`, `events_list`, `resources_list`, `nodes_top`, …). Turn it on in a chat
  from the tools menu. Claude Code: `claude mcp add --transport http k3s https://jithendar.com/k3s-mcp`, then
  `/mcp` to sign in.
- **ChatGPT**: Settings → Apps / connectors → add a custom MCP server with the same URL, authentication OAuth.
  OpenAI documents this for Business, Enterprise and Edu workspaces; on a personal plan it needs Developer mode,
  where OpenAI offers it.

## If connecting fails

- **Discovery on a path.** Cloudflare's 401 points at its own `/cdn-cgi/access/...` metadata, which a path does not
  affect. A client that ignores that header and guesses
  `https://jithendar.com/.well-known/oauth-protected-resource/k3s-mcp` instead would reach the site, not Access. If
  Claude or ChatGPT fails at sign-in, add `jithendar.com/.well-known/oauth-protected-resource/k3s-mcp` as a second
  destination of the same Access application, or move the server to a hostname of its own.
- **"Connected" but no tools.** Cloudflare requires the RFC 8707 `resource` parameter; Claude has had a report of
  `invalid_target` from that. Remove and add the connector again; if it persists, the hostname fallback above is the
  way round.
- **Server side.** `kubectl -n k8s-mcp logs deploy/k8s-mcp -c server` shows each tool call; `403` from the gateway
  (with Cloudflare passed) means the AUD tag in `K8S_MCP_ACCESS_AUD` is not this application's.

## Turning it off

Delete `K8S_MCP_ACCESS_AUD` and apply again: Terraform removes the release, the namespace and the RoleBindings, and
the gateway refuses `/k3s-mcp`. Deleting the Access application alone has the same effect for clients.
