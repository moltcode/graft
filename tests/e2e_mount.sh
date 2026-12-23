#!/bin/sh
set -eu

GRAFT=${1:-./bin/graft}
GRAFT=$(cd "$(dirname "$GRAFT")" && pwd)/$(basename "$GRAFT")

T=$(mktemp -d /tmp/graft-e2e.XXXXXX)
REPO="$T/repo"
MNT_A="$T/mnt-a"
MNT_B="$T/mnt-b"

cleanup() {
    cd /
    "$GRAFT" unmount agent-a --repo "$REPO" 2>/dev/null || true
    "$GRAFT" unmount agent-b --repo "$REPO" 2>/dev/null || true
    "$GRAFT" stop --repo "$REPO" 2>/dev/null || true
    /sbin/umount -f "$MNT_A" 2>/dev/null || true
    /sbin/umount -f "$MNT_B" 2>/dev/null || true
    rm -rf "$T"
}
trap cleanup EXIT

mkdir -p "$REPO"
cd "$REPO"
git init -q -b main
git config user.name "Graft Test"
git config user.email "graft@example.com"

cat > .gitignore <<'EOF'
_build/
*.tmp
EOF
echo "base hello" > hello.txt
echo "base foo" > foo.txt
echo "base bar" > bar.txt
echo "line 1" > shared.txt
mkdir -p sub
echo "nested 1" > sub/one.txt
printf '#!/bin/sh\necho ok\n' > run.sh
chmod 0755 run.sh
ln -s hello.txt link.txt
git add .
git commit -q -m "initial commit"

# Create ignored build cache (should be visible RO) and untracked draft (must be hidden)
mkdir -p _build
echo "cached artifact" > _build/cache.dat
echo "human secret draft" > human_draft.txt

echo "=== 1. Mount agent-a & check Unix socket mode 0600 inside 0700 dir ==="
"$GRAFT" co agent-a --repo "$REPO" --mount "$MNT_A" >/dev/null
SOCK_DIR=$(ls -d "$HOME/.graft/run"/* 2>/dev/null | xargs -I{} sh -c 'grep -q "" "{}/daemon.pid" 2>/dev/null && echo "{}"' | tail -n 1 || true)
# Verify socket perms for our repo specifically via python
python3 - "$REPO" <<'PY'
import hashlib, os, stat, sys
repo = os.path.realpath(sys.argv[1])
h = hashlib.sha256(repo.encode()).hexdigest()[:12]
rdir = os.path.join(os.environ["HOME"], ".graft", "run", h)
assert (os.stat(rdir).st_mode & 0o777) == 0o700, f"run dir mode {oct(os.stat(rdir).st_mode)}"
for name in ("n.sock", "c.sock"):
    p = os.path.join(rdir, name)
    st = os.lstat(p)
    assert stat.S_ISSOCK(st.st_mode), f"{p} not socket"
    assert (st.st_mode & 0o777) == 0o600, f"{p} mode {oct(st.st_mode)}"
print("PASS socket 0600 in 0700 dir")
PY

echo "=== 2. Base reads, ignored cache visible, untracked hidden, .git/.GIT blocked ==="
[ "$(cat "$MNT_A/hello.txt")" = "base hello" ]
[ "$(cat "$MNT_A/_build/cache.dat")" = "cached artifact" ]
[ "$(readlink "$MNT_A/link.txt")" = "hello.txt" ]
[ ! -e "$MNT_A/human_draft.txt" ]
[ ! -e "$MNT_A/.git" ]
[ ! -e "$MNT_A/.GIT" ]
if mkdir "$MNT_A/.GIT" 2>/dev/null; then
    echo "FAIL: created .GIT inside mount!" >&2; exit 1
fi
echo "PASS isolation, ignored cache, hidden untracked, and .GIT guard"

echo "=== 3. Locks (flock, fcntl.lockf) & SQLite inside mount ==="
python3 - "$MNT_A" <<'PY'
import fcntl, os, sqlite3, sys
mnt = sys.argv[1]
lf = os.path.join(mnt, "locktest.tmp")
with open(lf, "w+") as f:
    fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    fcntl.flock(f.fileno(), fcntl.LOCK_UN)
    fcntl.lockf(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    fcntl.lockf(f.fileno(), fcntl.LOCK_UN)
dbp = os.path.join(mnt, "test.db.tmp")
conn = sqlite3.connect(dbp)
conn.execute("CREATE TABLE t(x INT)")
conn.execute("INSERT INTO t VALUES (42)")
conn.commit()
assert conn.execute("SELECT x FROM t").fetchone() == (42,)
conn.close()
print("PASS flock, fcntl.lockf, and sqlite3 inside mount")
PY

echo "=== 4. AppleDouble ._ files stay in side store, never in upper or status ==="
echo "xattr test" > "$MNT_A/xattr_file.txt"
xattr -w com.example.test val "$MNT_A/xattr_file.txt" 2>/dev/null || true
if ls -A "$MNT_A" | grep -q '^\._'; then
    echo "FAIL: ._ file visible in ls" >&2; exit 1
fi
if find "$REPO/.git/graft/co/agent-a/upper" -name '._*' | grep -q .; then
    echo "FAIL: ._ file leaked into upper/" >&2; exit 1
fi
echo "PASS ._ AppleDouble files kept out of upper and listings"

echo "=== 5. Owner write on 0444 read-only file ==="
python3 - "$MNT_A/ro.tmp" <<'PY'
import os, sys
p = sys.argv[1]
fd = os.open(p, os.O_CREAT | os.O_WRONLY, 0o444)
os.write(fd, b"written-to-0444")
os.close(fd)
with open(p, "rb") as f:
    assert f.read() == b"written-to-0444"
print("PASS owner write to 0444 file")
PY

echo "=== 6. Base-is-a-commit + human dirty edit never lands as agent's work ==="
echo "HUMAN UNSAVED EDIT" > "$REPO/hello.txt"
sleep 0.3
# Agent must STILL see base_oid bytes, NOT human's unsaved edit
[ "$(cat "$MNT_A/hello.txt")" = "base hello" ]
# Agent edits unrelated file + deletes xattr_file.txt? Keep xattr_file.txt to commit it
echo "agent-a edit" > "$MNT_A/foo.txt"
"$GRAFT" commit agent-a -m "agent-a edits foo and adds xattr_file" --repo "$REPO" >/dev/null
# Main must have agent-a's edits AND human's unsaved hello.txt intact!
[ "$(cat "$REPO/foo.txt")" = "agent-a edit" ]
[ "$(cat "$REPO/xattr_file.txt")" = "xattr test" ]
[ "$(cat "$REPO/hello.txt")" = "HUMAN UNSAVED EDIT" ]
# Ignored .tmp files must NOT be committed!
if git -C "$REPO" ls-files --error-unmatch locktest.tmp 2>/dev/null; then
    echo "FAIL: ignored .tmp file was committed!" >&2; exit 1
fi
echo "PASS unrelated human dirty edit kept and ignored files excluded"

# Now agent-a edits hello.txt (dirty in main!):
# 1) Verify COW used base_oid ("base hello"), NOT "HUMAN UNSAVED EDIT"
echo "agent append" >> "$MNT_A/hello.txt"
if grep -q "HUMAN UNSAVED EDIT" "$MNT_A/hello.txt"; then
    echo "FAIL: human dirty bytes leaked into agent COW!" >&2; exit 1
fi
# 2) Verify commit is refused by git merge --ff-only and main ref/index/file untouched!
HEAD_BEFORE=$(git -C "$REPO" rev-parse HEAD)
if "$GRAFT" commit agent-a -m "touch dirty hello" --repo "$REPO" 2>/dev/null; then
    echo "FAIL: commit overwrote dirty human file!" >&2; exit 1
fi
[ "$(git -C "$REPO" rev-parse HEAD)" = "$HEAD_BEFORE" ]
[ "$(cat "$REPO/hello.txt")" = "HUMAN UNSAVED EDIT" ]
echo "PASS dirty human file never leaked into COW and never overwritten on land"

# Clean human edit and drop agent-a for clean 2-agent test
git -C "$REPO" checkout -- hello.txt
"$GRAFT" unmount agent-a --repo "$REPO" --drop >/dev/null

echo "=== 7. Two parallel agents: disjoint auto-merge + true conflict off main ==="
"$GRAFT" co agent-a --repo "$REPO" --mount "$MNT_A" >/dev/null
"$GRAFT" co agent-b --repo "$REPO" --mount "$MNT_B" >/dev/null

echo "a only" > "$MNT_A/a_new.txt"
echo "a edited foo" > "$MNT_A/foo.txt"
echo "b only" > "$MNT_B/b_new.txt"
echo "b edited bar" > "$MNT_B/bar.txt"
rm "$MNT_B/sub/one.txt"

"$GRAFT" commit agent-a -m "agent-a disjoint" --repo "$REPO" >/dev/null
"$GRAFT" commit agent-b -m "agent-b disjoint" --repo "$REPO" >/dev/null

[ "$(cat "$REPO/a_new.txt")" = "a only" ]
[ "$(cat "$REPO/foo.txt")" = "a edited foo" ]
[ "$(cat "$REPO/b_new.txt")" = "b only" ]
[ "$(cat "$REPO/bar.txt")" = "b edited bar" ]
[ ! -e "$REPO/sub/one.txt" ]
echo "PASS two parallel agents disjoint edits auto-merged and landed cleanly"

# Conflict test: both edit shared.txt on line 1 from same base
"$GRAFT" unmount agent-a --repo "$REPO" --drop >/dev/null
"$GRAFT" unmount agent-b --repo "$REPO" --drop >/dev/null
"$GRAFT" co agent-a --repo "$REPO" --mount "$MNT_A" >/dev/null
"$GRAFT" co agent-b --repo "$REPO" --mount "$MNT_B" >/dev/null
echo "agent-a line 1" > "$MNT_A/shared.txt"
echo "agent-b line 1" > "$MNT_B/shared.txt"
"$GRAFT" commit agent-a -m "agent-a shared" --repo "$REPO" >/dev/null
HEAD_AFTER_A=$(git -C "$REPO" rev-parse HEAD)
if "$GRAFT" commit agent-b -m "agent-b conflicting shared" --repo "$REPO" 2>/dev/null; then
    echo "FAIL: conflicting edit landed on main!" >&2; exit 1
fi
[ "$(git -C "$REPO" rev-parse HEAD)" = "$HEAD_AFTER_A" ]
[ "$(cat "$REPO/shared.txt")" = "agent-a line 1" ]
git -C "$REPO" rev-parse --verify refs/graft/conflicts/agent-b >/dev/null
echo "PASS true conflict kept off main at refs/graft/conflicts/agent-b"

echo "=== 8. Crash recovery (kill -9 daemon while mounted) ==="
PID_FILE=$(python3 -c 'import hashlib,os,sys; h=hashlib.sha256(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:12]; print(os.path.join(os.environ["HOME"],".graft","run",h,"daemon.pid"))' "$REPO")
DPID=$(cat "$PID_FILE")
kill -9 "$DPID"
sleep 0.2
# Relaunch daemon via CLI status/ls — reloads stable 128-bit handles from SQLite!
"$GRAFT" status agent-a --repo "$REPO" >/dev/null
# Read through existing mount without hanging!
[ "$(cat "$MNT_A/foo.txt")" = "a edited foo" ]
echo "PASS kill -9 daemon recovery with stable handles and zero hang"

echo "ALL E2E GRAFT TESTS PASSED!"
