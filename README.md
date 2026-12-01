# LinearConfig

Reusable setup for a team's **Linear** workspace and **Discord** notifications. One folder per project under `projects/` holds its preset; the scripts are generic.

| Script | What it configures |
|---|---|
| `linear/setup.sh <project>` | Linear team name/key, weekly cycles (sprints), auto-archive, an extra review state, an area label group |
| `discord/setup.sh <project>` | GitHub → Discord: general feed via the native `/github` webhook, plus @mentions via the worker's `/github` route; Linear → Discord via the worker (`discord/worker.js`) |

Both are idempotent: re-running only creates what is missing. Needs `bash`, `curl`, `jq`, `gh` (logged in, admin on the repo) and `npx`.

```
projects/example/config.env     # template, the only preset in git
projects/<project>/config.env   # your project's preset (team, repo, Discord user IDs) - local only, gitignored
projects/<project>/.env         # secrets - local only, gitignored (template: .env.example)
```
Everything under `projects/` except `example/` stays on your machine, so team details and Discord IDs never reach GitHub. Back up that folder yourself if you need it on another computer.

## New project
1. **Linear (UI):** create the workspace, invite the team, connect GitHub (Settings → Integrations → GitHub, give access to the repo). Create a personal API key (Settings → Security & access → Personal API keys, Full access).
2. **Discord (UI):** create `#github` and `#linear`; in each, Edit Channel → Integrations → Webhooks → New Webhook → copy the URL.
3. **Preset:** `cp -r projects/example projects/<name>` and edit `config.env`. Fill `DISCORD_USERS` with each person's GitHub login → Discord user ID (Discord: Settings → Advanced → Developer Mode, then right-click the member → Copy User ID); people without an ID are shown by name without a ping.
4. **Secrets:** `cp .env.example projects/<name>/.env && chmod 600 projects/<name>/.env`, fill in the API key and both webhook URLs (paste from the clipboard, e.g. `wl-paste -n`, so they never land in shell history).
5. **Cloudflare (once per machine):** free account, then `npx wrangler@4.156.0 login`. The account needs a workers.dev subdomain (Workers & Pages → onboarding).
6. Run `bash linear/setup.sh <name>` then `bash discord/setup.sh <name>`.

Not scripted (do in the Linear UI if wanted): projects, issues, views, cycle names. Linear's GitHub integration links PRs to issues by the issue ID in the branch name, PR title or description (`Fixes MP-12` closes on merge, `Part of MP-12` only links).

## Worker
`/github` (GitHub webhook, signed with `GITHUB_WEBHOOK_SECRET`) posts to `#github` and @mentions whoever has to act: requested reviewers on *review requested*; the PR author when a review is submitted or someone comments on the PR; and anyone `@mentioned` in that review or comment. Nobody is pinged for their own action, and `@everyone` never pings.

`/` (Linear webhook): `discord/worker.js` accepts only Linear deliveries signed with the webhook secret (`Linear-Signature`, HMAC-SHA256), rejects deliveries older than 60 s, posts issue created / status changed / comment added as Discord embeds, and never pings `@everyone`. Debug with `cd discord && npx wrangler@4.156.0 tail --name <WORKER_NAME>`.