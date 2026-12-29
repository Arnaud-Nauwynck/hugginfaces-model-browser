# Project to browse Huggins Faces LLM Models

this project will scrap huggin face model description, and use springboot on the backend

this project will use Angular and ag-grid on frontend

## Beads issue sync without an SSH key

`.beads/config.yaml` sets the Dolt sync remote to `git+ssh://git@github.com/Arnaud-Nauwynck/hugginfaces-model-browser.git`.
If you cloned over HTTPS and have no GitHub SSH key, `bd dolt pull` / `bd dolt push` will fail to authenticate.

A fresh clone has no beads database yet, because `.beads/embeddeddolt/` is gitignored. `bd bootstrap` creates the database, but it clones from the configured sync remote, so the remote must be changed first (option 1: HTTPS remote; option 2: no sync remote and local-only mode). Option 1 works in a fresh clone without an SSH key. Option 2 needs the sync remote removed before bootstrap, because bootstrap fails with the SSH URL when no key is available.

The agent session hooks (`.claude/settings.json`, `.codex/hooks.json`, `.cursor/hooks.json`) only run `bd` when `.beads/embeddeddolt/` exists, so opening a fresh clone in an agent does not create an empty database. An unguarded `bd prime` hook in your user-level `~/.claude/settings.json` still creates one; see below for the command to use there. If you already have an empty database from an earlier session (`bd dolt remote list` shows no remote and `bd bootstrap` says "Nothing to do"), delete `.beads/embeddeddolt/` and run `bd bootstrap --non-interactive` again.

The committed hook commands differ from the ones `bd setup` generates, because they are guarded so that they do nothing on a machine without `bd` or in a clone without a beads database. This has two consequences:

- Claude Code runs a hook found in several settings files only once, and only when the command text is identical. If your user-level `~/.claude/settings.json` has a `bd prime --hook-json` SessionStart hook, replace its command with the one from `.claude/settings.json`, otherwise the beads context is loaded twice in this repository:

  ```json
  "command": "command -v bd >/dev/null 2>&1 || exit 0; r=$(git rev-parse --show-toplevel 2>/dev/null) && { [ -d \"$r/.beads/embeddeddolt\" ] || { c=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && [ -d \"$(dirname \"$c\")/.beads/embeddeddolt\" ]; }; } || exit 0; bd prime --hook-json"
  ```

- Do not run `bd setup` again in this repository. `bd setup codex --check` and `bd setup cursor --check` report the guarded hooks as missing, and running the setup adds a second, unguarded copy of each hook.

Options:

- Sync over HTTPS. Bootstrap clones from `sync.remote`, so first point `sync.remote` at HTTPS. This changes the tracked `sync.remote` line in `.beads/config.yaml`, so restore it to the SSH URL shown above before any commit (do not commit the HTTPS change):

  ```bash
  bd config set sync.remote git+https://github.com/Arnaud-Nauwynck/hugginfaces-model-browser.git
  bd bootstrap --non-interactive
  bd ready
  ```

  `bootstrap` also sets the local Dolt remote `origin` to HTTPS, so later `bd dolt pull` / `bd dolt push` use HTTPS too. Until someone has pushed beads data to the remote, `bootstrap` creates an empty database, `bd ready` shows no issues, and `bd dolt pull` reports `no branches found in remote 'origin'`. This is expected, but such a database has its own history: once someone else has pushed, it can neither pull nor push. See "Recovering from `no common ancestor`" below.

- Or skip the Dolt sync remote and keep issues local only:

  ```bash
  bd config unset sync.remote
  bd config set dolt.local-only true
  bd bootstrap --non-interactive
  bd ready
  ```

  `bd config unset sync.remote` and `bd config set dolt.local-only true` both write to the tracked `.beads/config.yaml`, so they are not purely local changes.

Do not commit a change to `.beads/config.yaml`, such as the `sync.remote` change (HTTPS or unset) or the one made by `bd config set dolt.local-only true`, unless the whole team agrees: it disables or redirects Dolt sync for everyone who pulls. If you made such a change by mistake, revert it in `.beads/config.yaml` before committing.

### Recovering from `no common ancestor`

`bd dolt pull` and `bd dolt push` fail with `no common ancestor` when your database was created before the first beads push to the remote. Replace it with a clone of the remote, and import your local issues into that clone. Run this from the repository root:

```bash
bd export --all -o ../beads-local.jsonl        # issues, labels, dependencies, comments, memories
mv .beads/embeddeddolt ../beads-old-db         # keep the old database until the result is checked
bd bootstrap --non-interactive                 # must print "clone from remote"
bd memories                                    # compare with the memories in beads-local.jsonl, see below
bd import ../beads-local.jsonl
bd list --status=all                           # your issues and those of the remote
bd dolt pull && bd dolt push
```

- Without an SSH key, `sync.remote` must still point at HTTPS when you run `bd bootstrap` (first option above).
- The import replaces a memory of the remote that has the same key as one of yours. To keep the remote's version, delete that `"_type":"memory"` line from `beads-local.jsonl` before the import.
- Delete `../beads-local.jsonl` and `../beads-old-db` once everything is there.
- Do not follow the recovery options that `bd` prints with the error. `bd dolt push --force` overwrites the issues of everyone else, `bd bootstrap` alone does nothing while the old database exists, and `.beads/dolt` is not the database directory used here.

