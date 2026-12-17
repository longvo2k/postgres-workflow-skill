# postgres-workflow skill

A Claude Code skill for working with PostgreSQL databases from the terminal. Each project
keeps its own connections in its `.envrc` (loaded by [direnv](https://direnv.net)).

## Install

```bash
ln -s "$PWD" ~/.claude/skills/postgres-workflow
```

Then, in a project:

```bash
cat ~/.claude/skills/postgres-workflow/templates/envrc.example >> .envrc   # edit the values
direnv allow
~/.claude/skills/postgres-workflow/scripts/pg.sh doctor
```

## What it does

- `scripts/pg.sh` runs psql / pg_dump with the project's connection: `conns`, `doctor`, `databases`,
  `tables`, `describe`, `query`, `explain`, `write`, `schema-dump`.
- Several connections per project (`PG_HOST` for the default, `PG_STAGING_HOST` for `-c staging`, ...),
  given as separate variables or as one URL.
- Optional SSH tunnel through a bastion (`PG_<NAME>_SSH`) and Docker mode (`PG_<NAME>_DOCKER`), which
  runs the client inside the database container.
- Everything is read-only unless the command is `write`, and the server enforces it
  (`default_transaction_read_only`). `PG_<NAME>_READONLY=1` blocks `write` entirely.
- Passwords go through the environment (`PGPASSWORD`), never the command line, so they don't show in `ps`.
