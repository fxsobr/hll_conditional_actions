🧭 You are here : [Wiki home](https://github.com/fxsobr/hll_conditional_actions/wiki/Home) / [Administration](https://github.com/fxsobr/hll_conditional_actions/wiki/Administration) / [Configuration](https://github.com/fxsobr/hll_conditional_actions/wiki/Administration-%E2%80%90-Configuration)
***

# Configuration

See [`.env.example`](https://github.com/fxsobr/hll_conditional_actions/blob/main/.env.example) for the full list.

| Variable | Required | Default | Purpose |
| --- | --- | --- | --- |
| `DATABASE_URL` | prod | — | `ecto://user:pass@host/database` |
| `SECRET_KEY_BASE` | prod | — | Signs cookies and LiveView payloads. At least 64 characters (`openssl rand -base64 64 \| tr -d '
'`) |
| `ENCRYPTION_KEY` | prod | — | Encrypts CRCON API keys (`openssl rand -base64 32`) |
| `PHX_HOST` | prod | `example.com` | Public hostname |
| `PORT` | no | `4000` | HTTP port |
| `POOL_SIZE` | no | `10` | Database pool |
| `DEFAULT_LOCALE` | no | `en` | `en`, `pt_BR` or `es` |
| `ENGINE_ENABLED` | no | `true` | `false` serves the UI without connecting to CRCON |
| `SHOW_PLAYERS_ON_MAP` | no | `false` | `true` shows where the players are during a match — see [Who can see the players](https://github.com/fxsobr/hll_conditional_actions/wiki/User-Guide-%E2%80%90-Features-%E2%80%90-Map-areas#who-can-see-the-players) |
| `EXECUTION_RETENTION_DAYS` | no | `30` | How long the rule history is kept |
| `CONNECT_DELAY_MS` | no | `5000` | How long to wait after a connect before evaluating rules |
| `ALERT_WEBHOOK_URL` | no | — | A Discord webhook for alerts about the app itself: a CRCON stream down for five minutes (and its return), errors, pages slower than five seconds. Empty means no alerts |
| `BACKUP_HOUR` | no | `06` | The hour (UTC) of the daily database dump into `./backups` — see [Backups](https://github.com/fxsobr/hll_conditional_actions/wiki/Administration-%E2%80%90-Backups) |
| `BACKUP_KEEP_DAYS` | no | `14` | How many days of dumps `./backups` keeps |
| `POSTGRES_WORK_MEM` | no | `16MB` | Memory per sort in Postgres; enough for the Briefing's totals to sort in memory |
| `DATABASE_HOST` / `_PORT` / `_USER` / `_PASSWORD` / `_NAME` | no | localhost/postgres | Development and test only |

**Losing `ENCRYPTION_KEY` means every stored CRCON API key has to be entered
again.** Keep it with your other secrets.

---

## Development

None of the above applies to the development stack, which has working defaults
and needs no file at all. The handful of variables it does read are prefixed
`DEV_` and documented in
[`.env.dev.example`](https://github.com/fxsobr/hll_conditional_actions/blob/main/.env.dev.example)
— see
[Development environment](https://github.com/fxsobr/hll_conditional_actions/wiki/Developer-Guides-%E2%80%90-Development-environment#moving-a-port).

***

**←** [Production deployment](https://github.com/fxsobr/hll_conditional_actions/wiki/Administration-%E2%80%90-Production-deployment) · **↑** [Administration](https://github.com/fxsobr/hll_conditional_actions/wiki/Administration) · [Security](https://github.com/fxsobr/hll_conditional_actions/wiki/Administration-%E2%80%90-Security) **→**
