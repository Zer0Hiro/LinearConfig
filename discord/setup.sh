#!/usr/bin/env bash
# Connect GitHub and Linear to Discord. Idempotent: re-running only adds or re-syncs what is needed.
#   GitHub -> #github : native Discord GitHub webhook (<discord webhook>/github) for the general feed (GITHUB_EVENTS)
#                       + GitHub webhook -> Cloudflare Worker /github for events that @mention whoever must act
#                         (GITHUB_PING_EVENTS; GitHub logins -> Discord user IDs in DISCORD_USERS)
#   Linear -> #linear : Linear webhook -> Cloudflare Worker (worker.js) -> Discord
# Usage: discord/setup.sh <project>. Needs in projects/<project>/.env: LINEAR_API_KEY, DISCORD_GITHUB_WEBHOOK, DISCORD_LINEAR_WEBHOOK.
# Needs: curl, jq, gh (logged in, repo admin), openssl, npx + `npx wrangler@4.156.0 login` done once.
set -euo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$DIR/../lib.sh"
load_project "${1:-}"
: "${DISCORD_GITHUB_WEBHOOK:?missing in $ENV_FILE}" "${DISCORD_LINEAR_WEBHOOK:?missing in $ENV_FILE}"

wrangler() { (cd "$DIR" && npx --yes wrangler@4.156.0 "$@" --name "$WORKER_NAME"); }

ensure_secret() { # ensure_secret NAME: generate a random value into the project's .env once
  local name=$1
  if [[ -z "${!name:-}" ]]; then
    printf -v "$name" '%s' "$(openssl rand -hex 32)"
    [[ -z $(tail -c1 "$ENV_FILE") ]] || echo >> "$ENV_FILE"   # .env may lack a final newline
    printf '%s=%s\n' "$name" "${!name}" >> "$ENV_FILE"
    echo "Generated $name (saved in $ENV_FILE)"
  fi
}

ensure_hook() { # ensure_hook LABEL URL EVENTS_JSON [SECRET]: create the repo webhook, or re-sync its events/secret
  local label=$1 url=$2 events=$3 secret=${4:-} id cfg
  cfg=$(jq -n --arg u "$url" --arg s "$secret" '{url: $u, content_type: "json"} + (if $s != "" then {secret: $s} else {} end)')
  id=$(gh api "repos/$GITHUB_REPO/hooks" | jq -r --arg u "$url" 'map(select(.config.url == $u)) | .[0].id // empty')
  if [[ -n "$id" ]]; then
    jq -n --argjson e "$events" --argjson c "$cfg" '{active: true, events: $e, config: $c}' |
      gh api -X PATCH "repos/$GITHUB_REPO/hooks/$id" --input - >/dev/null
    echo "GitHub webhook ($label) exists, events re-synced (id $id)"
  else
    id=$(jq -n --argjson e "$events" --argjson c "$cfg" '{name: "web", active: true, events: $e, config: $c}' |
      gh api "repos/$GITHUB_REPO/hooks" --input - --jq '.id')
    echo "Created GitHub webhook ($label, id $id)"
  fi
}

# 1. GitHub -> Discord (#github), general feed through Discord's built-in GitHub endpoint
ensure_hook "feed" "$DISCORD_GITHUB_WEBHOOK/github" "$GITHUB_EVENTS"

# 2. Signing secrets shared with the worker (kept in .env)
ensure_secret LINEAR_WEBHOOK_SECRET
ensure_secret GITHUB_WEBHOOK_SECRET

# 3. Deploy the worker and give it its secrets (values via stdin, never on the command line)
deploy_out=$(wrangler deploy 2>&1) || { echo "$deploy_out" >&2; exit 1; }
worker_url=$(grep -oE 'https://[a-z0-9.-]+\.workers\.dev' <<<"$deploy_out" | head -1)
[[ -n "$worker_url" ]] || { echo "$deploy_out" >&2; echo "Could not find the worker URL in the deploy output" >&2; exit 1; }
printf %s "$DISCORD_LINEAR_WEBHOOK" | wrangler secret put DISCORD_WEBHOOK_URL >/dev/null
printf %s "$LINEAR_WEBHOOK_SECRET" | wrangler secret put LINEAR_WEBHOOK_SECRET >/dev/null
printf %s "$DISCORD_GITHUB_WEBHOOK" | wrangler secret put DISCORD_GITHUB_WEBHOOK_URL >/dev/null
printf %s "$GITHUB_WEBHOOK_SECRET" | wrangler secret put GITHUB_WEBHOOK_SECRET >/dev/null
printf %s "${DISCORD_USERS:-{\}}" | wrangler secret put DISCORD_USERS >/dev/null
echo "Worker deployed: $worker_url"

# 3b. GitHub -> worker /github: events that @mention people
ensure_hook "mentions" "$worker_url/github" "$GITHUB_PING_EVENTS" "$GITHUB_WEBHOOK_SECRET"

# 4. Linear -> worker (create, or re-sync the secret if the webhook already exists)
data=$(gql '{ teams { nodes { id key } } webhooks { nodes { id url } } }')
team_id=$(jq -r --arg k "$TEAM_KEY" '.teams.nodes[] | select(.key == $k) | .id' <<<"$data")
[[ -n "$team_id" ]] || { echo "No Linear team with key $TEAM_KEY - run linear/setup.sh first" >&2; exit 1; }
webhook_id=$(jq -r --arg u "$worker_url" '.webhooks.nodes[] | select(.url == $u) | .id' <<<"$data")
if [[ -n "$webhook_id" ]]; then
  gql 'mutation($id: String!, $input: WebhookUpdateInput!) { webhookUpdate(id: $id, input: $input) { success } }' \
    "$(jq -n --arg id "$webhook_id" --arg s "$LINEAR_WEBHOOK_SECRET" --argjson r "$LINEAR_RESOURCES" \
      '{id: $id, input: {secret: $s, resourceTypes: $r, enabled: true}}')" >/dev/null
  echo "Linear webhook already exists (secret and events re-synced)"
else
  gql 'mutation($input: WebhookCreateInput!) { webhookCreate(input: $input) { success } }' \
    "$(jq -n --arg u "$worker_url" --arg t "$team_id" --arg s "$LINEAR_WEBHOOK_SECRET" --argjson r "$LINEAR_RESOURCES" \
      '{input: {label: "Discord #linear", url: $u, teamId: $t, secret: $s, resourceTypes: $r, enabled: true}}')" >/dev/null
  echo "Created Linear webhook -> $worker_url"
fi
echo "Done. GitHub feed + @mentions go to #github, Linear issue/comment events go to #linear."
