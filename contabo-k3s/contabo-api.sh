# shellcheck shell=bash
# Sourced by discover-nodes.sh and restart-instance.sh: calls to the Contabo API with the CNTB_* credentials
# (CNTB_OAUTH2_CLIENT_ID, CNTB_OAUTH2_CLIENT_SECRET, CNTB_OAUTH2_USER, CNTB_OAUTH2_PASS: the values of the workflow's
# CONTABO_* secrets). Credentials and the token travel on stdin and in a header file, never on a command line another
# user of the machine could read. Needs curl, jq and uuidgen.

contabo_require() {
  local v tool
  for v in CNTB_OAUTH2_CLIENT_ID CNTB_OAUTH2_CLIENT_SECRET CNTB_OAUTH2_USER CNTB_OAUTH2_PASS; do
    [[ -n "${!v:-}" ]] || { echo "Set $v (Contabo Customer Control Panel, Account → Security / API)." >&2; return 1; }
  done
  for tool in curl jq uuidgen; do
    command -v "$tool" >/dev/null || { echo "Missing $tool on PATH." >&2; return 1; }
  done
}

# Prints an access token.
contabo_token() {
  local token
  token="$(jq -rn '"grant_type=password&client_id=\(env.CNTB_OAUTH2_CLIENT_ID | @uri)"
    + "&client_secret=\(env.CNTB_OAUTH2_CLIENT_SECRET | @uri)&username=\(env.CNTB_OAUTH2_USER | @uri)"
    + "&password=\(env.CNTB_OAUTH2_PASS | @uri)"' \
    | curl -fsS --data @- "${CNTB_OAUTH2_TOKEN_URL:-https://auth.contabo.com/auth/realms/contabo/protocol/openid-connect/token}" \
    | jq -r '.access_token // empty')"
  [[ -n "$token" ]] || { echo "Contabo refused the credentials." >&2; return 1; }
  printf '%s\n' "$token"
}

# contabo_get <token> <path> [name=value ...]: prints the JSON answer.
contabo_get() {
  local token="$1" path="$2" arg args=()
  shift 2
  for arg in "$@"; do args+=(--data-urlencode "$arg"); done
  curl -fsS -G "${CNTB_API:-https://api.contabo.com}$path" ${args[@]+"${args[@]}"} \
    -H @<(printf 'Authorization: Bearer %s\nx-request-id: %s\n' "$token" "$(uuidgen)")
}

# contabo_post <token> <path>: an action without a body; prints the JSON answer.
contabo_post() {
  local token="$1" path="$2"
  curl -fsS -X POST "${CNTB_API:-https://api.contabo.com}$path" -H 'Content-Type: application/json' --data '{}' \
    -H @<(printf 'Authorization: Bearer %s\nx-request-id: %s\n' "$token" "$(uuidgen)")
}

# contabo_send <token> <method> <path>: a request with a JSON body read from stdin (so a secret's value is never on a
# command line); prints the JSON answer. When Contabo refuses the request, its reason goes to stderr (status code,
# error and message, never the request body) and it returns 22, as curl -f would.
contabo_send() {
  local token="$1" method="$2" path="$3" answer code
  answer="$(mktemp)"
  code="$(curl -sS -o "$answer" -w '%{http_code}' -X "$method" "${CNTB_API:-https://api.contabo.com}$path" \
    -H 'Content-Type: application/json' --data @- \
    -H @<(printf 'Authorization: Bearer %s\nx-request-id: %s\n' "$token" "$(uuidgen)"))" || { rm -f "$answer"; return 1; }
  if [[ "$code" != 2?? ]]; then
    echo "Contabo refused $method $path: HTTP $code: $(jq -c '{statusCode, error, message}' "$answer" 2>/dev/null \
      || echo 'no JSON answer')" >&2
    rm -f "$answer"
    return 22
  fi
  cat "$answer"
  rm -f "$answer"
}
