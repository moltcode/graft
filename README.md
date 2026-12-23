# Graft

A Git overlay filesystem written in [Instar](https://github.com/moltcode/instar).

Each agent gets its own mounted checkout of a repository in under a second. The
checkout is a real git worktree on its own branch, so plain `git` works inside
it. Untouched files are read from the one shared main workdir; only the files an
agent changes are stored. Landing puts the agent's commits on the main checkout
without touching a person's unsaved edits there.

## How it works

1. **Checkout (`graft co <name>`).** Pins the base at the main checkout's `HEAD`,
   registers a locked linked worktree (`.git/worktrees/graft-<name>`, branch
   `graft/<name>`), and mounts a view of it. No files are copied. The mount is
   NFSv3 served by the Graft daemon on a mode-`0600` Unix socket inside a `0700`
   directory, so no sudo, kernel extension or macFUSE is needed on macOS.
2. **Base is a commit.** An untouched file is read from the shared main workdir
   while it still matches the base commit, and from `.git/objects` once a person
   edits it or another agent lands. A person's unsaved edit is never shown in a
   checkout and never ends up in an agent's commit.
3. **Only changes are stored.** Edits, new files and deletes live under
   `.git/graft/co/<name>/upper/`, with deletions recorded in
   `.git/graft/graft.db`. macOS `._*` twins and `.nfs.*` files go to a separate
   side store and never reach a commit. Ignored build output in the main
   workdir (`node_modules`, `_build`, ...) is visible read-only and is copied on
   first write.
4. **Plain git inside the checkout.** `git status`, `add`, `commit`, `log`,
   `diff`, `merge` and hooks all work as in any worktree. The checkout's `.git`
   is a one-line read-only file pointing at the worktree's admin directory;
   nothing in the mount can replace it.
5. **Land (`graft land <name>`).** One landing at a time per repository. A
   single commit is replayed on top of the main branch with its author and
   message kept; several commits land as a fast-forward when possible, or as
   one merge commit. The main checkout is updated with `git merge --ff-only`,
   which refuses to overwrite a conflicting unsaved edit and leaves ref, index
   and files untouched when it refuses. A real conflict lands nothing: merge
   the main branch inside the checkout, resolve, commit and land again.

## Usage

```sh
# Make and mount a checkout (prints the mount path)
MNT=$(graft co agent-a)
cd "$MNT"

# Work with plain git
echo "hello" > new.txt
git add new.txt
git commit -m "Add new.txt"

# Land the checkout's commits on the main checkout
graft land agent-a

# Or in one step: git add -A, git commit, land
graft commit agent-a -m "Add new.txt"

# Move a clean checkout up to the main branch after others have landed
graft sync agent-a

# Commits to land, commits behind, uncommitted changes
graft status agent-a
graft ls

# Unmount. --drop also removes the checkout; it refuses when there are
# uncommitted changes (add --force) and keeps the branch when it holds
# commits that have not landed.
graft unmount agent-a --drop

# Stop the repository's daemon (unmounts its checkouts)
graft stop
```

Checkout names may use letters, digits, `.`, `_` and `-`, up to 64 characters.

## Limits

- **macOS only today.** The mount uses `mount_nfs` over a Unix socket, which
  macOS allows without root. Linux needs root for NFS mounts and has no
  Unix-socket transport for them, so Linux needs a FUSE backend on top of the
  same overlay engine. That backend is not written; `graft co` reports this
  on systems without `/sbin/mount_nfs`.
- **Graft separates work. It is not a sandbox.** Every agent runs as the same
  OS user and can still write the main workdir directly. The socket permissions
  keep other local users out; file handles are random 128-bit values, RPC
  records are capped at 1 MiB, and `.git` is blocked in any letter case at
  every depth.
- **First reads are slower than local disk.** The first full-tree search of a
  14,000-file repository took about 6 s through a mount against 0.3 s on disk;
  later ones about 0.6 s. `graft co` lists the tracked directories in the
  background so the first `git status` is fast after one or two seconds.
- **Requests are served one at a time**, so several checkouts doing cold
  full-tree reads at once slow each other down.
- **Listings of ignored build output from the main workdir can lag** by up to
  30 minutes inside a checkout, because the mount caches attributes for that
  long. Tracked files are refreshed when the checkout's base moves.
- **No named pipes, sockets or device files** inside a checkout.
- **`graft land` and `graft sync` need a clean checkout.** Commit or stash
  first.
- **Not handled:** Git LFS and other clean/smudge filters in base reads, and
  submodule contents.
- **The daemon is not supervised.** Any `graft` command starts it again and
  remounts are safe, but until then a mount whose daemon is gone hangs and is
  dropped by macOS after 60 s. The mount point itself is read-only, so writes
  cannot land on local disk by mistake.

## Building and testing

Requires a sibling `../instar` checkout (or `INSTAR=/path/to/instar`):

```sh
make build        # Release binary at bin/graft
make test-unit    # Unit tests and the XDR/NFSv3 decoder fuzz test
make test-asan    # Decoders and the Instar C runtime under ASan + UBSan
make test-e2e     # Live macOS mount suite (14 sections)
make test         # All three
sh tests/bench.sh # 5,000-file walk timing, local against mounted
```
