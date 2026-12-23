#!/bin/sh
set -eu

GRAFT=${1:-./bin/graft}
GRAFT=$(cd "$(dirname "$GRAFT")" && pwd)/$(basename "$GRAFT")

T=$(mktemp -d /tmp/graft-bench.XXXXXX)
REPO="$T/repo"
MNT="$T/mnt"

cleanup() {
    cd /
    "$GRAFT" unmount bench --repo "$REPO" --drop 2>/dev/null || true
    "$GRAFT" stop --repo "$REPO" 2>/dev/null || true
    /sbin/umount -f "$MNT" 2>/dev/null || true
    RUN=$(python3 -c 'import hashlib,os,sys; print(os.path.join(os.environ["HOME"],".graft","run",hashlib.sha256(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:12]))' "$REPO" 2>/dev/null || true)
    case "$RUN" in "$HOME"/.graft/run/?*) rm -rf "$RUN" ;; esac
    rm -rf "$T"
}
trap cleanup EXIT

echo "Generating 5,000-file repository..."
python3 - "$REPO" <<'PY'
import os, subprocess, sys
repo = sys.argv[1]
os.makedirs(repo, exist_ok=True)
subprocess.check_call(["git", "init", "-q", "-b", "main"], cwd=repo)
subprocess.check_call(["git", "config", "user.name", "Bench"], cwd=repo)
subprocess.check_call(["git", "config", "user.email", "bench@example.com"], cwd=repo)
for d in range(250):
    dp = os.path.join(repo, f"pkg_{d:03d}")
    os.makedirs(dp, exist_ok=True)
    for f in range(20):
        with open(os.path.join(dp, f"mod_{f:02d}.txt"), "w") as fp:
            fp.write(f"module {d}/{f}\n" * 4)
subprocess.check_call(["git", "add", "."], cwd=repo)
subprocess.check_call(["git", "commit", "-q", "-m", "5000 files"], cwd=repo)
PY

"$GRAFT" co bench --repo "$REPO" --mount "$MNT" >/dev/null

python3 - "$REPO" "$MNT" <<'PY'
import os, subprocess, sys, time
repo, mnt = sys.argv[1], sys.argv[2]

def walk_stat(root):
    n = 0
    for dp, dns, fns in os.walk(root):
        if ".git" in dns:
            dns.remove(".git")
        for fn in fns:
            if fn == ".git":      # the checkout's .git is a one-line file
                continue
            os.lstat(os.path.join(dp, fn))
            n += 1
    return n

# Warm local
walk_stat(repo)
t0 = time.perf_counter()
n_loc = walk_stat(repo)
t_loc = time.perf_counter() - t0

# Cold + warm mount
t_cold0 = time.perf_counter()
n_mnt_cold = walk_stat(mnt)
t_mnt_cold = time.perf_counter() - t_cold0

t1 = time.perf_counter()
n_mnt = walk_stat(mnt)
t_mnt = time.perf_counter() - t1

assert n_loc == n_mnt == 5000, (n_loc, n_mnt)
ratio = t_mnt / t_loc if t_loc > 0 else 0
print(f"5,000-file walk+stat: local={t_loc*1000:.1f}ms | mount_cold={t_mnt_cold*1000:.1f}ms | mount_warm={t_mnt*1000:.1f}ms | warm_ratio={ratio:.2f}x")
PY
