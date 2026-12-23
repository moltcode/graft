#!/bin/sh
set -eu

INSTAR_DIR=${1:-../instar}
INSTAR_DIR=$(cd "$INSTAR_DIR" && pwd)
CC=${CC:-cc}
SDK=""
if [ -d /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk ]; then
    SDK="-isysroot /Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
fi
ARCH=$(uname -m)
case "$ARCH" in
    arm64|aarch64) ASM_SRC="$INSTAR_DIR/runtime/ctx_arm64.S" ;;
    *) ASM_SRC="$INSTAR_DIR/runtime/ctx_x86_64.S" ;;
esac

mkdir -p bin/asan-work/src
cp src/xdr.ins src/store.ins src/git.ins src/vfs.ins src/nfs3.ins bin/asan-work/src/
cat > bin/asan-work/src/main.ins <<'EOF'
import std::bytes
import std::crypto
import std::fs
import std::process
import std::sql

fn make_rpc_msg(xid: Int, prog: Int, vers: Int, proc: Int, body: Bytes) -> Bytes
  let b = bytes::builder()
  bytes::push_u32_be(b, xid)
  bytes::push_u32_be(b, 0)
  bytes::push_u32_be(b, 2)
  bytes::push_u32_be(b, prog)
  bytes::push_u32_be(b, vers)
  bytes::push_u32_be(b, proc)
  bytes::push_u32_be(b, 0)
  bytes::push_u32_be(b, 0)
  bytes::push_u32_be(b, 0)
  bytes::push_u32_be(b, 0)
  bytes::push(b, body)
  bytes::finish(b)

fn main() -> Unit
  let dir = match fs::temp_dir("graft-asan-")
    Ok(d) => d
    Err(e) => panic(e)
  let _ = process::run("git", ["init", "-q", "-b", "main"], dir)
  let _ = process::run("git", ["config", "user.name", "Asan"], dir)
  let _ = process::run("git", ["config", "user.email", "asan@example.com"], dir)
  let _ = fs::write_file(dir + "/a.txt", "hello asan\n")
  let _ = process::run("git", ["add", "."], dir)
  let _ = process::run("git", ["commit", "-q", "-m", "init"], dir)

  let repo = match git_discover_repo(dir)
    Ok(r) => r
    Err(e) => panic(e)
  let db = match store_open(repo.git_dir)
    Ok(d) => d
    Err(e) => panic(e)
  let eng0 = match vfs_init(repo, db)
    Ok(e) => e
    Err(e) => panic(e)
  var eng = match vfs_create_checkout(eng0, "asan", dir + "/mnt")
    Ok(e) => e
    Err(e) => panic(e)

  let mnt_body = bytes::builder()
  bytes::push_xdr_string(mnt_body, "/co/asan")
  let mnt_rep = dispatch_rpc(eng, make_rpc_msg(1, 100005, 3, 1, bytes::finish(mnt_body)))
  eng = mnt_rep.engine
  assert(mnt_rep.packet.len() > 32)

  300.times |i|
    let rlen = (i * 23) % 160
    let payload = match crypto::random_bytes(rlen)
      Ok(p) => p
      Err(_) => bytes::zeroes(rlen)
    let r1 = dispatch_rpc(eng, payload)
    eng = r1.engine
    assert(r1.packet.len() >= 28)
    let prog = if (i & 1) == 0 { 100003 } else { 100005 }
    let proc = i % 24
    let r2 = dispatch_rpc(eng, make_rpc_msg(i + 10, prog, 3, proc, payload))
    eng = r2.engine
    assert(r2.packet.len() >= 28)

  let _ = sql::close(db)
  let _ = fs::remove_all(dir)
  print("PASS asan_ubsan_xdr_nfs3_fuzz (600 packets)")
EOF

"$INSTAR_DIR/instar" emit bin/asan-work > bin/asan-work/fuzz.c

# Build ASan+UBSan objects once in bin/asan-objs
mkdir -p bin/asan-objs
ASAN_FLAGS="-fsanitize=address,undefined -fno-omit-frame-pointer -g -O1"
# Rebuild when any runtime source is newer than the archive, not only value.c.
STALE=1
if [ -f bin/asan-objs/libinstarrt_asan.a ]; then
    STALE=$(find "$INSTAR_DIR/value.c" "$INSTAR_DIR/value.h" "$INSTAR_DIR/runtime" -type f -newer bin/asan-objs/libinstarrt_asan.a 2>/dev/null | wc -l | tr -d ' ')
fi
if [ "$STALE" != "0" ]; then
    $CC $SDK -std=c11 $ASAN_FLAGS -I"$INSTAR_DIR" -c "$INSTAR_DIR/value.c" -o bin/asan-objs/value.o
    $CC $SDK -O1 -c "$ASM_SRC" -o bin/asan-objs/ctx.o
    OBJS="bin/asan-objs/ctx.o"
    for src in "$INSTAR_DIR/runtime/rt.c" "$INSTAR_DIR"/runtime/rt_*.c; do
        base=$(basename "$src" .c)
        $CC $SDK -std=c11 $ASAN_FLAGS -I"$INSTAR_DIR" -I"$INSTAR_DIR/runtime" -c "$src" -o "bin/asan-objs/${base}.o"
        OBJS="$OBJS bin/asan-objs/${base}.o"
    done
    ar rcs bin/asan-objs/libinstarrt_asan.a $OBJS
fi

$CC $SDK -std=c11 $ASAN_FLAGS -I"$INSTAR_DIR" bin/asan-work/fuzz.c bin/asan-objs/value.o bin/asan-objs/libinstarrt_asan.a -lpthread -lsqlite3 -o bin/asan-work/fuzz
ASAN_OPTIONS=detect_leaks=0:halt_on_error=1 UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1 ./bin/asan-work/fuzz
rm -rf bin/asan-work
