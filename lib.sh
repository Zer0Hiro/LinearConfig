# Shared helpers for linear/setup.sh and discord/setup.sh. Source it, then call: load_project <name>
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

load_project() { # loads projects/<name>/config.env (committed) and projects/<name>/.env (secrets, gitignored)
  local name=${1:-}
  PROJECT_DIR="$ROOT/projects/$name"
  if [[ -z "$name" || ! -f "$PROJECT_DIR/config.env" ]]; then
    echo "Usage: $0 <project>   (one of: $(ls "$ROOT/projects" | grep -vx example | tr '\n' ' '))" >&2
    exit 2
  fi
  ENV_FILE="$PROJECT_DIR/.env"
  set -a; source "$PROJECT_DIR/config.env"; [[ -f "$ENV_FILE" ]] && source "$ENV_FILE"; set +a
}

gql() { # gql QUERY [VARIABLES_JSON] -> prints .data of a Linear GraphQL call, exits on API errors
  : "${LINEAR_API_KEY:?LINEAR_API_KEY is empty - put your personal API key in $ENV_FILE (see README.md)}"
  local resp vars=${2:-}
  [[ -n "$vars" ]] || vars='{}'
  resp=$(jq -n --arg q "$1" --argjson v "$vars" '{query: $q, variables: $v}' |
    curl -sS https://api.linear.app/graphql \
      -H "Content-Type: application/json" -H "Authorization: $LINEAR_API_KEY" --data @-)
  if jq -e '.errors' <<<"$resp" >/dev/null; then
    echo "Linear API error:" >&2; jq '.errors' <<<"$resp" >&2; exit 1
  fi
  jq '.data' <<<"$resp"
}
