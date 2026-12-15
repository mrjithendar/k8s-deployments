# Kubernetes MCP server for Claude and ChatGPT

A read-only [kubernetes-mcp-server](https://github.com/containers/kubernetes-mcp-server) at
**https://jithendar.com/k3s-mcp**, so Claude and ChatGPT can look at the Contabo k3s cluster: pods, logs, events,
deployments, nodes. It cannot change anything, and it never sees a Secret or a ConfigMap.

## How a request gets in

1. Claude or ChatGPT calls `https://jithendar.com/k3s-mcp`. Cloudflare Access answers 401 and points the client at
   its sign-in (Managed OAuth: the client registers itself, you sign in at Cloudflare Access, the client gets a token).
2. With the token, Cloudflare passes the request on with its signed `Cf-Access-Jwt-Assertion` header.
3. The Istio gateway checks that header (`deploy/minikube/istio/edge`, `cloudflare.access.apps`): it must be this
   application's token. No token, or the admin tools' token, gets a 403. A token for this application never opens the
   admin paths either. Without an AUD tag set, `/k3s-mcp` is refused to everyone.
4. The route (`deploy/minikube/k8s-mcp`, delegate of the jithendar.com routing table) drops the client's
   `Authorization` header and rewrites the path to the server's `/mcp`.
5. The server (namespace `k8s-mcp`, meshed; only the gateway may call it) answers with its own ServiceAccount:
   get, list and watch in the namespaces in `minikube-infrastructure/k8s-mcp.tf`, plus nodes, namespaces and
   storage. `read_only = true` hides every write tool; Secrets, ConfigMaps and RBAC objects are denied in its config
   and absent from its RBAC.

## Turning it on (your steps)

1. **Cloudflare Zero Trust → Access → Applications → Add an application → Self-hosted.**
   - Destination: `jithendar.com/k3s-mcp`.
   - Policy: Allow, your own email only.
   - Advanced settings: turn on **Managed OAuth** (dynamic client registration on). Allowed redirect URLs:
     `https://claude.ai/api/mcp/auth_callback`, ChatGPT's connector callback, and `http://localhost` /
     `http://127.0.0.1` for Claude Code.
   - Access token lifetime short (an hour or so), session longer, as Cloudflare recommends.
2. Copy the application's **AUD tag** (Overview tab, 64 hex digits) into environment `contabo-k3s` as variable
   **`K8S_MCP_ACCESS_AUD`**. Cloudflare Access itself (`CLOUDFLARE_ACCESS_TEAM_DOMAIN`,
   `CLOUDFLARE_ACCESS_AUDIENCES`) must already be on (`docs/cloudflare-access-and-db-backups.md`).
3. Run **Create Contabo k3s** with scope "infrastructure only", action `plan`, then `apply`. The plan should add
   namespace `k8s-mcp`, release `k8s-mcp`, ten RoleBindings `k8s-mcp-read` and change release `istio-edge`.

## Checks after the apply

```bash
# Cloudflare's sign-in, not the cluster: 401 with a WWW-Authenticate header naming resource_metadata.
curl -si https://jithendar.com/k3s-mcp -X POST | head -20
# Straight to a worker (skipping Cloudflare) is refused by the gateway: 403.
# The server's view of itself:
kubectl --context contabo-k3s -n k8s-mcp logs deploy/k8s-mcp -c server
kubectl --context contabo-k3s auth can-i get secrets -n rag --as system:serviceaccount:k8s-mcp:k8s-mcp     # no
kubectl --context contabo-k3s auth can-i list pods -n rag --as system:serviceaccount:k8s-mcp:k8s-mcp       # yes
```

Then try it with the MCP Inspector (`npx @modelcontextprotocol/inspector`, transport Streamable HTTP, URL above)
before adding it to a client.

## Adding it to the clients

- **Claude** (claude.ai, desktop, mobile): Settings → Connectors → Add custom connector, URL
  `https://jithendar.com/k3s-mcp`, then Connect and sign in at Cloudflare. Claude Code:
  `claude mcp add --transport http k3s https://jithendar.com/k3s-mcp`.
- **ChatGPT**: Settings → Apps / connectors → add a custom MCP server with the same URL, authentication OAuth.
  OpenAI documents this for Business, Enterprise and Edu workspaces; on a personal plan it needs Developer mode,
  where OpenAI offers it.

## Open questions

- **Discovery on a path.** The MCP authorization spec puts the resource's metadata at
  `https://jithendar.com/.well-known/oauth-protected-resource/k3s-mcp`, outside the application's path. Cloudflare's
  401 names the metadata URL, so clients that follow it should work, but this is not tested. If a client fails at
  sign-in, add `jithendar.com/.well-known/oauth-protected-resource/k3s-mcp` as a second destination of the same Access
  application, or move the server to its own hostname (`k8s-mcp.jithendar.com`), where nothing else on jithendar.com
  can collide with its `/.well-known` paths.
- **Managed OAuth** is new: Cloudflare does not say which clients it was tested with, or whether every plan has it.
- **Image tag** `v0.2.0` (`deploy/minikube/k8s-mcp/values.yaml`) was not checked on quay.io from here: check it
  before the apply.
- A namespace in the list that does not exist makes its RoleBinding fail: trim the list with
  `k8s_mcp.namespaces` if one is not on this cluster.

## Turning it off

Delete `K8S_MCP_ACCESS_AUD` and apply again: Terraform removes the release, the namespace and the RoleBindings, and
the gateway refuses `/k3s-mcp`. Deleting the Access application alone has the same effect for clients.
