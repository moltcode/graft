# Graft

A Git overlay filesystem written in [Instar](https://github.com/moltcode/instar).

One shared workdir for untouched reads, tiny per-checkout overlays that store only changed files, and atomic commits that land cleanly in the main checkout via `git`.

## How It Works

1. **Instant checkout (`graft co <name>`):** Pins `base_oid = HEAD`, starts `graftd` on a mode-`0600` Unix-domain socket inside a `0700` directory, and mounts an unprivileged NFSv3 view (`locallocks,intr,deadtimeout=30,nobrowse`) with zero file duplication.
2. **Base is a commit:** Untouched reads serve directly from the shared main workdir whenever the file matches `base_oid`, and fall back to `.git/objects` if a human edits the workdir or another agent lands. Copy-on-write uses `clonefile` on APFS with a Git blob hash verification so unsaved human edits can never leak into an agent's commit.
3. **Only changed files in the delta:** Edits, new files, and deletes live strictly under `.git/graft/co/<name>/upper/` (and whiteouts in `.git/graft/graft.db`). macOS `._*` AppleDouble twins and `.nfs.*` files are diverted into a separate `side/` store and never enter deltas or commits. Ignored build caches pass through read-only and copy on write; non-ignored untracked human drafts stay hidden.
4. **Land with `git` (`graft commit <name> -m "..."`):** Serialized behind a per-repo lock file, `graftd` filters `.gitignore` via `git check-ignore`, builds a commit on a private index (`read-tree`, `update-index`, `write-tree`, `commit-tree`), auto-merges disjoint edits in memory (`git merge-tree --write-tree`), and lands with `git merge --ff-only` on the checked-out branch. True conflicts stay safely off the main branch under `refs/graft/conflicts/<name>`.

## Usage

```sh
# Create and mount an isolated checkout (prints the mount path)
MNT=$(graft co agent-a)

# Work normally inside $MNT (shared main workdir stays untouched)
echo "hello" > "$MNT/new.txt"

# Inspect tracked delta for this checkout
graft status agent-a

# List active checkouts
graft ls

# Atomically commit & land into the main checkout
graft commit agent-a -m "Add new.txt"

# Unmount (add --drop to remove checkout metadata and delta)
graft unmount agent-a --drop

# Stop the repo daemon cleanly (unmounts active checkouts)
graft stop
```

## Security & Scope Notes

- **Graft separates work. It is not a sandbox.** Every agent runs as the same OS user and can still access the main workdir directly. Graft's daemon binds a `0600` Unix-domain socket inside a `0700` directory to keep other local users out, uses random 128-bit stable file handles, caps RPC records at 1 MiB, rejects `/` and NUL bytes in names, and blocks `.git` in any letter case at every depth.
- **Hooks and commit signing:** v1 builds commits with `git commit-tree` and lands with `git merge-tree --write-tree` + `git merge --ff-only`, so pre-commit hooks and GPG/SSH signing do not run automatically on `graft commit`.
- **Platform:** Unprivileged NFSv3 mounts over a Unix socket work natively on macOS without sudo, kexts, or macFUSE. On Linux, NFS mounts require root; the overlay layer is transport-independent so a FUSE backend can be added for Linux.

## Building & Testing

Requires a sibling `../instar` checkout (or `INSTAR=/path/to/instar`):

```sh
make build        # Build release binary at bin/graft
make test-unit    # Instar unit + XDR/NFSv3 fuzz tests
make test-asan    # XDR/NFSv3 decoders + Instar C runtime under ASan+UBSan
make test-e2e     # Live macOS NFSv3 mount, locking, dirty-edit, 2-agent, and kill -9 recovery suite
make test         # Run all three suites
```
