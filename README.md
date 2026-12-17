# postgres-workflow skill

A Claude Code skill for working with PostgreSQL databases from the terminal. Each project
keeps its own connections in its `.envrc` (loaded by [direnv](https://direnv.net)).

## Install

```bash
ln -s "$PWD" ~/.claude/skills/postgres-workflow
```

Then, in a project:

```bash
~/.claude/skills/postgres-workflow/scripts/pg.sh setup    # asks each field, saves to ./.envrc, tests it
```

`setup` asks for the host, port, user, password (hidden, or an `op://` 1Password reference), database,
SSL mode, SSH bastion, Docker container and read-only flag. It saves them to `./.envrc`, offers to add
`.envrc` to `.gitignore`, runs `direnv allow` and tests the connection. Run it again to change a value:
Enter keeps the current one. `-c staging setup` sets up a named connection. You can also copy
`templates/envrc.example` by hand.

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
