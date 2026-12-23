#!/bin/sh
# Live macOS test: real mounts, real git, one daemon per throwaway repository.
set -eu

GRAFT=${1:-./bin/graft}
GRAFT=$(cd "$(dirname "$GRAFT")" && pwd)/$(basename "$GRAFT")

T=$(mktemp -d /tmp/graft-e2e.XXXXXX)
REPO="$T/repo"
MNT_A="$T/mnt-a"
MNT_B="$T/mnt-b"

cleanup() {
    cd /
    "$GRAFT" stop --repo "$REPO" >/dev/null 2>&1 || true
    /sbin/umount -f "$MNT_A" 2>/dev/null || true
    /sbin/umount -f "$MNT_B" 2>/dev/null || true
    sleep 0.5
    # The daemon's socket directory for this throwaway repository.
    RUN=$(run_dir 2>/dev/null || true)
    case "$RUN" in "$HOME"/.graft/run/?*) rm -rf "$RUN" ;; esac
    chmod -R u+w "$T" 2>/dev/null || true
    rm -rf "$T"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
g() { "$GRAFT" "$@" --repo "$REPO"; }
run_dir() {
    python3 -c 'import hashlib,os,sys; h=hashlib.sha256(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:12]; print(os.path.join(os.environ["HOME"],".graft","run",h))' "$REPO"
}
mounts_at() { /sbin/mount | grep -c " on $(cd "$1" && pwd -P) (" || true; }
upper_tracked() {
    # Files left in a checkout's delta that git does not ignore.
    ( cd "$REPO/.git/graft/co/$1/upper" && find . -type f -o -type l ) | sed 's|^\./||' |
        git -C "$REPO" check-ignore -v -n --stdin --no-index | awk -F'\t' '$1 == "::" {print $2}'
}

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
mkdir -p sub/deep
echo "nested 1" > sub/one.txt
echo "nested 2" > sub/deep/two.txt
printf '#!/bin/sh\necho ok\n' > run.sh
chmod 0755 run.sh
ln -s hello.txt link.txt
printf 'tab name\n' > "$(printf 'ta\tb.txt')"
git add .
git commit -q -m "initial commit"

# Ignored build output (visible, read-only until written) and a person's
# untracked draft (must stay hidden).
mkdir -p _build
echo "cached artifact" > _build/cache.dat
echo "human secret draft" > human_draft.txt
cd /

echo "=== 1. Mount; sockets are 0600 inside a 0700 directory ==="
[ "$(g co agent-a --mount "$MNT_A")" = "$MNT_A" ]
python3 - "$(run_dir)" <<'PY'
import os, stat, sys
rdir = sys.argv[1]
assert (os.stat(rdir).st_mode & 0o777) == 0o700, oct(os.stat(rdir).st_mode)
for name in ("n.sock", "c.sock"):
    st = os.lstat(os.path.join(rdir, name))
    assert stat.S_ISSOCK(st.st_mode) and (st.st_mode & 0o777) == 0o600, name
PY
echo "PASS sockets"

echo "=== 2. Base reads, ignored cache, hidden drafts, and the .git guard ==="
[ "$(cat "$MNT_A/hello.txt")" = "base hello" ]
[ "$(cat "$MNT_A/_build/cache.dat")" = "cached artifact" ]
[ "$(readlink "$MNT_A/link.txt")" = "hello.txt" ]
[ "$(cat "$MNT_A/$(printf 'ta\tb.txt')")" = "tab name" ]
[ ! -e "$MNT_A/ta" ] || fail "a tab in a file name split the path"
[ ! -e "$MNT_A/human_draft.txt" ]
# .git is a read-only file the daemon makes up; nothing can change it.
[ -f "$MNT_A/.git" ]
grep -q "^gitdir: $REPO/.git/worktrees/graft-agent-a$" "$MNT_A/.git" || grep -q "^gitdir: .*/.git/worktrees/graft-agent-a$" "$MNT_A/.git"
if echo "gitdir: /tmp/evil" > "$MNT_A/.git" 2>/dev/null; then fail "wrote .git"; fi
if rm -f "$MNT_A/.git" 2>/dev/null && [ ! -e "$MNT_A/.git" ]; then fail "removed .git"; fi
if mv "$MNT_A/.git" "$MNT_A/dotgit" 2>/dev/null; then fail "renamed .git"; fi
if mv "$MNT_A/hello.txt" "$MNT_A/.git" 2>/dev/null; then fail "replaced .git"; fi
if mkdir "$MNT_A/.GIT" 2>/dev/null; then fail "created .GIT"; fi
if mkdir "$MNT_A/sub/.git" 2>/dev/null; then fail "created nested .git"; fi
[ ! -e "$REPO/.git/graft/co/agent-a/upper/.git" ]
echo "PASS reads and .git guard"

echo "=== 3. Locks and SQLite inside the mount ==="
python3 - "$MNT_A" <<'PY'
import fcntl, os, sqlite3, sys
mnt = sys.argv[1]
with open(os.path.join(mnt, "locktest.tmp"), "w+") as f:
    fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    fcntl.flock(f.fileno(), fcntl.LOCK_UN)
    fcntl.lockf(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    fcntl.lockf(f.fileno(), fcntl.LOCK_UN)
conn = sqlite3.connect(os.path.join(mnt, "test.db.tmp"))
conn.execute("CREATE TABLE t(x INT)")
conn.execute("INSERT INTO t VALUES (42)")
conn.commit()
assert conn.execute("SELECT x FROM t").fetchone() == (42,)
conn.close()
PY
echo "PASS locks and sqlite"

echo "=== 4. Open files survive rename and unlink; directory rename; hard link ==="
python3 - "$MNT_A" <<'PY'
import os, sys
m = sys.argv[1]
# write through a descriptor after the file was renamed
f = open(m + "/r1.txt", "w"); f.write("one\n"); f.flush(); os.fsync(f.fileno())
os.rename(m + "/r1.txt", m + "/r2.txt")
f.write("two\n"); f.flush(); os.fsync(f.fileno()); f.close()
assert open(m + "/r2.txt").read() == "one\ntwo\n"
assert not os.path.exists(m + "/r1.txt")
# read a tracked file through a descriptor after it was renamed
f = open(m + "/bar.txt")
os.rename(m + "/bar.txt", m + "/bar-moved.txt")
assert f.read() == "base bar\n"; f.close()
os.rename(m + "/bar-moved.txt", m + "/bar.txt")
assert open(m + "/bar.txt").read() == "base bar\n"
# unlink while open
f = open(m + "/u1.txt", "w+"); f.write("hello"); f.flush()
os.unlink(m + "/u1.txt")
f.write(" world"); f.flush(); f.seek(0)
assert f.read() == "hello world"; f.close()
assert not os.path.exists(m + "/u1.txt")
assert not [n for n in os.listdir(m) if n.startswith(".nfs")]
# editor-style atomic save over a tracked file
open(m + "/foo.txt.swp", "w").write("base foo\nsaved\n")
os.replace(m + "/foo.txt.swp", m + "/foo.txt")
assert open(m + "/foo.txt").read() == "base foo\nsaved\n"
# directory rename is visible at once, both ways
os.rename(m + "/sub", m + "/sub2")
assert open(m + "/sub2/deep/two.txt").read() == "nested 2\n"
assert not os.path.exists(m + "/sub")
os.rename(m + "/sub2", m + "/sub")
assert sorted(os.listdir(m + "/sub")) == ["deep", "one.txt"]
# hard link shares the file
os.link(m + "/r2.txt", m + "/r2-hard.txt")
a, b = os.stat(m + "/r2.txt"), os.stat(m + "/r2-hard.txt")
assert a.st_ino == b.st_ino and a.st_nlink == 2, (a.st_ino, b.st_ino, a.st_nlink)
with open(m + "/r2-hard.txt", "a") as h: h.write("three\n")
assert open(m + "/r2.txt").read() == "one\ntwo\nthree\n"
os.unlink(m + "/r2-hard.txt")
PY
echo "PASS open-file rename, unlink, directory rename, hard link"

echo "=== 5. AppleDouble ._ files stay out of the delta and out of listings ==="
echo "xattr test" > "$MNT_A/xattr_file.txt"
xattr -w com.example.test val "$MNT_A/xattr_file.txt" 2>/dev/null || true
if ls -A "$MNT_A" | grep -q '^\._'; then fail "._ file listed"; fi
if find "$REPO/.git/graft/co/agent-a/upper" -name '._*' | grep -q .; then fail "._ file in the delta"; fi
echo "PASS AppleDouble"

echo "=== 6. Owner can write a 0444 file ==="
python3 - "$MNT_A/ro.tmp" <<'PY'
import os, sys
p = sys.argv[1]
fd = os.open(p, os.O_CREAT | os.O_WRONLY, 0o444)
os.write(fd, b"written-to-0444")
os.close(fd)
assert open(p, "rb").read() == b"written-to-0444"
PY
echo "PASS 0444"

echo "=== 7. Plain git inside the checkout, then land ==="
cd "$MNT_A"
[ "$(git rev-parse --show-toplevel)" = "$(pwd -P)" ]
[ "$(git branch --show-current)" = "graft/agent-a" ]
git status --porcelain > "$T/st.txt"
grep -q '^ M foo.txt$' "$T/st.txt" && grep -q '^?? r2.txt$' "$T/st.txt" && grep -q '^?? xattr_file.txt$' "$T/st.txt"
if grep -q -e 'locktest.tmp' -e '_build' -e '\._' -e 'human_draft' "$T/st.txt"; then fail "status lists ignored or hidden files"; fi
git diff --stat | grep -q 'foo.txt'
git add -A
git -c user.name="Agent A" -c user.email="a@example.com" commit -q -m "agent-a: first change

Molt-Post: test-trailer"
[ -z "$(git status --porcelain)" ]
cd /
g status agent-a | grep -q "1 to land, 0 behind"
[ "$(git -C "$REPO" rev-parse HEAD)" != "$(git -C "$MNT_A" rev-parse HEAD)" ]
g land agent-a >/dev/null
[ "$(git -C "$REPO" rev-parse HEAD)" = "$(git -C "$MNT_A" rev-parse HEAD)" ]
[ "$(git -C "$REPO" log -1 --format='%an|%s')" = "Agent A|agent-a: first change" ]
git -C "$REPO" log -1 --format=%B | grep -q '^Molt-Post: test-trailer$'
[ "$(cat "$REPO/foo.txt")" = "base foo
saved" ]
[ "$(cat "$REPO/r2.txt")" = "one
two
three" ]
[ -z "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]
[ -z "$(git -C "$MNT_A" status --porcelain)" ]
[ -z "$(upper_tracked agent-a)" ] || fail "landed files still in the delta: $(upper_tracked agent-a)"
if git -C "$REPO" ls-files --error-unmatch locktest.tmp 2>/dev/null; then fail "ignored file committed"; fi
[ "$(cat "$MNT_A/locktest.tmp" | wc -c | tr -d ' ')" = "0" ]
[ "$(g land agent-a)" = "nothing to land" ]
[ "$(g commit agent-a -m nothing)" = "nothing to commit" ]
echo "PASS git inside the checkout and land"

echo "=== 8. A person's unsaved edit is never read and never overwritten ==="
echo "HUMAN UNSAVED EDIT" > "$REPO/hello.txt"
sleep 0.5
[ "$(cat "$MNT_A/hello.txt")" = "base hello" ]
echo "agent append" >> "$MNT_A/hello.txt"
if grep -q "HUMAN UNSAVED EDIT" "$MNT_A/hello.txt"; then fail "unsaved bytes leaked into the checkout"; fi
echo "agent edits bar" > "$MNT_A/bar.txt"
HEAD_BEFORE=$(git -C "$REPO" rev-parse HEAD)
if g commit agent-a -m "touch dirty hello" 2>"$T/err.txt"; then fail "landed over an unsaved edit"; fi
grep -q "refused" "$T/err.txt"
[ "$(git -C "$REPO" rev-parse HEAD)" = "$HEAD_BEFORE" ]
[ "$(cat "$REPO/hello.txt")" = "HUMAN UNSAVED EDIT" ]
# The work is not lost: it sits committed on the checkout's branch.
[ "$(git -C "$REPO" log -1 --format=%s graft/agent-a)" = "touch dirty hello" ]
[ "$(cat "$MNT_A/hello.txt")" = "base hello
agent append" ]
# Once the person puts the file back, the same commits land.
git -C "$REPO" checkout -q -- hello.txt
g land agent-a >/dev/null
[ "$(cat "$REPO/hello.txt")" = "base hello
agent append" ]
[ "$(cat "$REPO/bar.txt")" = "agent edits bar" ]
echo "PASS unsaved edit kept"

echo "=== 9. Two checkouts: separate edits both land; a real conflict stays off main ==="
[ "$(g co agent-b --mount "$MNT_B")" = "$MNT_B" ]
echo "a only" > "$MNT_A/a_new.txt"
echo "a edited foo" > "$MNT_A/foo.txt"
echo "b only" > "$MNT_B/b_new.txt"
echo "b edited bar" > "$MNT_B/bar.txt"
rm "$MNT_B/sub/one.txt"
[ ! -e "$MNT_B/a_new.txt" ]
g commit agent-a -m "agent-a separate" >/dev/null
# b still sees its own base, not what a just landed
[ "$(cat "$MNT_B/foo.txt")" = "base foo
saved" ]
[ ! -e "$MNT_B/a_new.txt" ]
g commit agent-b -m "agent-b separate" >/dev/null
[ "$(cat "$REPO/a_new.txt")" = "a only" ]
[ "$(cat "$REPO/foo.txt")" = "a edited foo" ]
[ "$(cat "$REPO/b_new.txt")" = "b only" ]
[ "$(cat "$REPO/bar.txt")" = "b edited bar" ]
[ ! -e "$REPO/sub/one.txt" ]
[ "$(git -C "$REPO" log -1 --format='%s|%P' | awk -F'|' '{print $1 "|" split($2, a, " ")}')" = "agent-b separate|1" ]
# after landing, b has caught up with a's work
[ "$(cat "$MNT_B/a_new.txt")" = "a only" ]
[ -z "$(git -C "$MNT_B" status --porcelain)" ]
# a is behind now; sync moves it up without copying anything into its delta
g status agent-a | grep -q "0 to land, 1 behind"
g sync agent-a >/dev/null
[ "$(cat "$MNT_A/b_new.txt")" = "b only" ]
[ -z "$(upper_tracked agent-a)" ]

echo "agent-a line 1" > "$MNT_A/shared.txt"
echo "agent-b line 1" > "$MNT_B/shared.txt"
g commit agent-a -m "agent-a shared" >/dev/null
HEAD_AFTER_A=$(git -C "$REPO" rev-parse HEAD)
if g commit agent-b -m "agent-b conflicting shared" 2>"$T/err.txt"; then fail "conflict landed"; fi
grep -q "conflict with the main branch in: shared.txt" "$T/err.txt"
[ "$(git -C "$REPO" rev-parse HEAD)" = "$HEAD_AFTER_A" ]
[ "$(cat "$REPO/shared.txt")" = "agent-a line 1" ]
[ "$(cat "$MNT_B/shared.txt")" = "agent-b line 1" ]
# resolve the ordinary git way, inside the checkout
cd "$MNT_B"
if git merge -q main 2>/dev/null; then fail "merge should conflict"; fi
grep -q '<<<<<<<' shared.txt
echo "agent-a and agent-b line 1" > shared.txt
git add shared.txt
git commit -q --no-edit
cd /
g land agent-b >/dev/null
[ "$(cat "$REPO/shared.txt")" = "agent-a and agent-b line 1" ]
[ -z "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]
[ -z "$(upper_tracked agent-b)" ]
echo "PASS two checkouts"

echo "=== 10. A 2,000-file commit lands fast and no mount is lost ==="
python3 - "$MNT_A" <<'PY'
import os, sys
m = sys.argv[1]
for d in range(20):
    os.makedirs(f"{m}/gen/d{d:02d}")
    for i in range(100):
        with open(f"{m}/gen/d{d:02d}/f{i:03d}.txt", "w") as f:
            f.write(f"{d}/{i}\n" * 5)
PY
START=$(date +%s)
g commit agent-a -m "2000 generated files" >/dev/null
TOOK=$(( $(date +%s) - START ))
[ "$TOOK" -le 20 ] || fail "2,000-file commit took ${TOOK}s"
[ "$(git -C "$REPO" ls-files gen | wc -l | tr -d ' ')" = "2000" ]
[ "$(mounts_at "$MNT_A")" = "1" ] && [ "$(mounts_at "$MNT_B")" = "1" ]
[ "$(cat "$MNT_A/gen/d19/f099.txt" | head -1)" = "19/99" ]
echo "PASS large commit in ${TOOK}s"

echo "=== 11. One mount per checkout, one daemon per repository ==="
[ "$(g co agent-a --mount "$MNT_A")" = "$MNT_A" ]
[ "$(g co agent-a)" = "$MNT_A" ]
[ "$(mounts_at "$MNT_A")" = "1" ] || fail "checkout mounted $(mounts_at "$MNT_A") times"
if "$GRAFT" daemon --repo "$REPO" 2>"$T/err.txt"; then fail "second daemon started"; fi
grep -q "already serves" "$T/err.txt"
[ "$(cat "$MNT_A/hello.txt" | head -1)" = "base hello" ]
if g co "bad name" 2>/dev/null; then fail "accepted a bad checkout name"; fi
if g co "../x" 2>/dev/null; then fail "accepted a path as a checkout name"; fi
echo "PASS single mount and daemon"

echo "=== 12. Main moves while no daemon runs: the checkout keeps its base ==="
DPID=$(cat "$(run_dir)/daemon.pid")
kill -9 "$DPID"
sleep 0.3
echo "committed by a person while graft was down" > "$REPO/hello.txt"
git -C "$REPO" commit -q -am "person edits hello"
g status agent-b >/dev/null
[ "$(cat "$MNT_B/hello.txt")" = "base hello
agent append" ] || fail "checkout read a newer commit's file: $(cat "$MNT_B/hello.txt")"
[ -z "$(git -C "$MNT_B" status --porcelain)" ]
g sync agent-b >/dev/null
[ "$(cat "$MNT_B/hello.txt")" = "committed by a person while graft was down" ]
echo "PASS base held across a daemon outage, and kill -9 recovery"

echo "=== 13. Dropping a checkout does not throw work away by accident ==="
echo "not committed" > "$MNT_B/wip.txt"
if g unmount agent-b --drop 2>"$T/err.txt"; then fail "dropped uncommitted work"; fi
grep -q "uncommitted changes" "$T/err.txt"
[ "$(cat "$MNT_B/wip.txt")" = "not committed" ]
git -C "$MNT_B" add -A && git -C "$MNT_B" commit -q -m "b: unlanded"
g unmount agent-b --drop | grep -q "kept branch graft/agent-b"
[ "$(git -C "$REPO" log -1 --format=%s graft/agent-b)" = "b: unlanded" ]
[ ! -e "$REPO/.git/worktrees/graft-agent-b" ]
[ ! -e "$REPO/.git/graft/co/agent-b" ]
if g co agent-b --mount "$MNT_B" 2>"$T/err.txt"; then fail "reused a name with unlanded commits"; fi
grep -q "already holds commits" "$T/err.txt"
g unmount agent-a --drop >/dev/null
[ -z "$(git -C "$REPO" branch --list graft/agent-a)" ]
[ ! -e "$MNT_A" ]
echo "PASS drop"

echo "=== 14. A lost mount leaves a read-only mount point ==="
[ "$(g co agent-c --mount "$MNT_A")" = "$MNT_A" ]
echo x > "$MNT_A/c.txt"
/sbin/umount -f "$MNT_A"
if echo y > "$MNT_A/stray.txt" 2>/dev/null; then fail "wrote into an unmounted mount point"; fi
[ "$(g co agent-c)" = "$MNT_A" ]
[ "$(cat "$MNT_A/c.txt")" = "x" ]
g unmount agent-c --drop --force >/dev/null
echo "PASS lost mount"

echo "ALL E2E GRAFT TESTS PASSED!"
