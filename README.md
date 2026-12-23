# Graft

A Git overlay filesystem written in [Instar](https://github.com/moltcode/instar).

One shared workdir for untouched reads, tiny per-checkout overlays that store only changed files, and atomic commits that land cleanly in the main checkout via `git`.

## Security & Scope Notes

- **Graft separates work. It is not a sandbox.** Every agent runs as the same OS user and can still access the main workdir directly. Graft's daemon binds a `0600` Unix-domain socket inside a `0700` directory to keep other local users and processes out, and protects the main checkout from corrupt paths or overlapping writes.
- **Hooks and commit signing:** v1 builds commits with `git commit-tree` and lands with `git merge-tree --write-tree` + `git merge --ff-only`, so pre-commit hooks and GPG/SSH signing do not run automatically on `graft commit`.
- **Platform:** Unprivileged NFSv3 mounts over a Unix socket work natively on macOS without sudo, kexts, or macFUSE. On Linux, NFS mounts require root; keep the overlay independent of the transport (FUSE is planned for Linux).

## Building & Testing

Requires a sibling `../instar` checkout (or `INSTAR=/path/to/instar`):

```sh
make test
make build
```
