#!/usr/bin/env bash
# Desktop passwords live in Contabo's secrets management (Customer Control Panel > Secrets), as secrets of
# type "password": the workflow makes them and keeps them there, and nobody has to make a hash by hand.
#
#   lab-password.sh get <name> <file>     the secret's value, or nothing (exit 3) if there is no such secret
#   lab-password.sh ensure <name> <file>  the secret's value; a new password, saved first, if there is none
#   lab-password.sh rotate <name> <file>  a new password, saved in the secret (created if missing)
#   lab-password.sh new <file>            a new password, saved nowhere (check mode)
#
# The value goes to <file> (mode 0600) and nowhere else: never to stdout, a log or a command line. stdout says only
# what happened ("found", "created", "updated", "generated"). Needs curl, jq, uuidgen, python3 and the CNTB_*
# credentials (contabo-api.sh).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=contabo-api.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/contabo-api.sh"

# 24 characters: letters, at least three digits and two of !@#$^&*?~ (what Contabo asks of a password secret),
# shuffled with the system's secure random source. No "_": Contabo's check counts only non-word characters as
# special, so a password whose specials were both "_" would be refused.
new_password() {
  python3 -I -c '
import secrets, string
special = "!@#$^&*?~"
picks = [secrets.choice(string.ascii_uppercase) for _ in range(2)] \
    + [secrets.choice(string.ascii_lowercase) for _ in range(2)] \
    + [secrets.choice(string.digits) for _ in range(3)] \
    + [secrets.choice(special) for _ in range(2)] \
    + [secrets.choice(string.ascii_letters + string.digits) for _ in range(15)]
secrets.SystemRandom().shuffle(picks)
print("".join(picks), end="")'
}

write_value() {  # <file>: the value from stdin, readable by this user only
  (umask 077; cat > "$1")
  [[ -s "$1" ]] || { echo "No value written." >&2; return 1; }
}

valid_name() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9-]{1,62}$ ]] || { echo "Secret name must be lower case letters, digits and -." >&2; exit 2; }
}

# The id of the one secret of type password with exactly this name, or nothing.
secret_id() {
  local token="$1" name="$2" ids
  ids="$(contabo_get "$token" /v1/secrets "name=$name" type=password size=100 \
    | jq -r --arg name "$name" '[.data[]? | select(.name == $name and .type == "password") | .secretId] | .[]')"
  if [[ "$(grep -c . <<< "$ids" || true)" -gt 1 ]]; then
    echo "More than one Contabo secret is named $name: delete the extra ones in the Customer Control Panel." >&2
    exit 1
  fi
  printf '%s' "$ids"
}

mode="${1:-}"
case "$mode" in
  new)
    [[ $# -eq 2 ]] || { echo "usage: lab-password.sh new <file>" >&2; exit 2; }
    new_password | write_value "$2"
    echo generated
    exit 0 ;;
  get|ensure|rotate)
    [[ $# -eq 3 ]] || { echo "usage: lab-password.sh $mode <name> <file>" >&2; exit 2; } ;;
  *) echo "usage: lab-password.sh get|ensure|rotate <name> <file> | new <file>" >&2; exit 2 ;;
esac
name="$2" file="$3"
valid_name "$name"
contabo_require
token="$(contabo_token)"
id="$(secret_id "$token" "$name")"

if [[ -n "$id" && "$mode" != rotate ]]; then
  contabo_get "$token" "/v1/secrets/$id" | jq -j '.data[0].value // empty' | write_value "$file"
  echo found
  exit 0
fi
if [[ -z "$id" && "$mode" == get ]]; then
  echo missing
  exit 3
fi

new_password | write_value "$file"
# In a GitHub Actions job, hide the value from the log before it goes to Contabo, in case an error answer repeats it.
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
  echo "::add-mask::$(cat "$file")" >&2
fi
if [[ -n "$id" ]]; then
  jq -n --rawfile value "$file" '{value: $value}' | contabo_send "$token" PATCH "/v1/secrets/$id" > /dev/null
  echo updated
else
  jq -n --arg name "$name" --rawfile value "$file" '{name: $name, value: $value, type: "password"}' \
    | contabo_send "$token" POST /v1/secrets > /dev/null
  echo created
fi
