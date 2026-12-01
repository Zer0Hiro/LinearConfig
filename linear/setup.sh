#!/usr/bin/env bash
# Configure a Linear team from projects/<project>/config.env: name/key, cycles, auto-archive, estimates, review state, area labels.
# Usage: linear/setup.sh <project>. Idempotent: re-running only changes what is missing. Needs curl + jq.
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
load_project "${1:-}"

TEAM_FIELDS='id name key cyclesEnabled cycleDuration cycleStartDay autoArchivePeriod issueEstimationType
  states { nodes { id name type position } }
  labels(first: 100) { nodes { id name isGroup parent { id } } }'

load_team() { TEAM=$(gql "query(\$id: String!) { team(id: \$id) { $TEAM_FIELDS } }" "$(jq -n --arg id "$TEAM_ID" '{id: $id}')" | jq '.team'); }

# 1. Find the team: one already keyed CS, otherwise the single default team created at signup.
teams=$(gql "{ viewer { name } organization { name } teams { nodes { id key name } } }")
echo "Signed in as $(jq -r '.viewer.name' <<<"$teams") in workspace $(jq -r '.organization.name' <<<"$teams")"
TEAM_ID=$(jq -r --arg k "$TEAM_KEY" '.teams.nodes[] | select(.key == $k) | .id' <<<"$teams")
if [[ -z "$TEAM_ID" ]]; then
  if [[ $(jq '.teams.nodes | length' <<<"$teams") -ne 1 ]]; then
    echo "No team with key $TEAM_KEY and not exactly one team to adopt:" >&2
    jq -r '.teams.nodes[] | "  \(.key)  \(.name)"' <<<"$teams" >&2; exit 1
  fi
  TEAM_ID=$(jq -r '.teams.nodes[0].id' <<<"$teams")
fi
load_team

# 2. Team name, key, cycles, auto-archive, estimate scale.
want=$(jq -n --arg name "$TEAM_NAME" --arg key "$TEAM_KEY" \
  --argjson weeks $CYCLE_WEEKS --argjson day $CYCLE_START_DAY --argjson archive $AUTO_ARCHIVE_MONTHS --arg est "$ESTIMATE_TYPE" \
  '{name: $name, key: $key, cyclesEnabled: true, cycleDuration: $weeks, cycleStartDay: $day, autoArchivePeriod: $archive,
    issueEstimationType: $est}')
diff=$(jq -n --argjson t "$TEAM" --argjson w "$want" '$w | with_entries(select(.value != $t[.key]))')
if [[ "$diff" != "{}" ]]; then
  echo "Updating team: $(jq -c . <<<"$diff")"
  gql 'mutation($id: String!, $input: TeamUpdateInput!) { teamUpdate(id: $id, input: $input) { success } }' \
    "$(jq -n --arg id "$TEAM_ID" --argjson input "$diff" '{id: $id, input: $input}')" >/dev/null
else
  echo "Team settings already correct"
fi

# 3. "In Review" workflow state between In Progress and Done.
if jq -e --arg n "$REVIEW_STATE" '.states.nodes[] | select(.name == $n)' <<<"$TEAM" >/dev/null; then
  echo "State '$REVIEW_STATE' already exists"
else
  pos=$(jq '(.states.nodes | map(select(.type == "started")) | max_by(.position).position) as $a
          | (.states.nodes | map(select(.type == "completed")) | min_by(.position).position) as $b
          | if $a != null and $b != null then ($a + $b) / 2 else ($a // 0) + 1 end' <<<"$TEAM")
  echo "Creating state '$REVIEW_STATE'"
  gql 'mutation($input: WorkflowStateCreateInput!) { workflowStateCreate(input: $input) { success } }' \
    "$(jq -n --arg t "$TEAM_ID" --arg n "$REVIEW_STATE" --argjson p "$pos" \
      '{input: {teamId: $t, name: $n, type: "started", color: "#f2c94c", position: $p}}')" >/dev/null
fi

# 4. Area label group (one label per issue) and its children.
group_id=$(jq -r --arg n "$LABEL_GROUP" '.labels.nodes[] | select(.name == $n and .isGroup) | .id' <<<"$TEAM")
if [[ -z "$group_id" ]]; then
  echo "Creating label group '$LABEL_GROUP'"
  group_id=$(gql 'mutation($input: IssueLabelCreateInput!) { issueLabelCreate(input: $input) { issueLabel { id } } }' \
    "$(jq -n --arg t "$TEAM_ID" --arg n "$LABEL_GROUP" '{input: {teamId: $t, name: $n, isGroup: true, color: "#5e6ad2"}}')" |
    jq -r '.issueLabelCreate.issueLabel.id')
fi
for label in "${AREA_LABELS[@]}"; do
  if jq -e --arg n "$label" --arg g "$group_id" '.labels.nodes[] | select(.name == $n and .parent.id == $g)' <<<"$TEAM" >/dev/null; then
    continue
  fi
  echo "Creating label '$LABEL_GROUP/$label'"
  gql 'mutation($input: IssueLabelCreateInput!) { issueLabelCreate(input: $input) { success } }' \
    "$(jq -n --arg t "$TEAM_ID" --arg n "$label" --arg g "$group_id" '{input: {teamId: $t, name: $n, parentId: $g}}')" >/dev/null
done

# Summary
load_team
jq -r '"\nTeam: \(.name) (\(.key)) | cycles: \(.cyclesEnabled), \(.cycleDuration)w, start day \(.cycleStartDay) | auto-archive: \(.autoArchivePeriod) mo | estimates: \(.issueEstimationType)",
  "States: " + (.states.nodes | sort_by(.position) | map(.name) | join(" -> ")),
  "Labels: " + (.labels.nodes | map(select(.isGroup | not)) | map(.name) | sort | join(", "))' <<<"$TEAM"
