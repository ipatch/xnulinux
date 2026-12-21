#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Fedora (Asahi Remix, aarch64) counterpart of scripts/vm-xnu-build.sh: the DroidVM Linux toolchain (native compile,
# no Darling) and the xnu-12377 kernel tree, built on the host itself instead of in the Ubuntu VM.
#
#   JOBS     parallel jobs (default: nproc)
#   LLVM_VER the LLVM the upstream script pins (21); Fedora's versioned compat package is used when it exists,
#            the system LLVM otherwise
#
# The Ubuntu script names /usr/lib/llvm-21/bin (and vm-xnu-rebuild.sh puts it on PATH): a link of that name is made
# to whichever LLVM is used here, so neither script needs to change.
set -ex
POC=$(cd "$(dirname "$0")/.." && pwd)
JOBS=${JOBS:-$(nproc)}
LLVM_VER=${LLVM_VER:-21}

# DroidVM commits its patch series with `git am`: a user config that signs commits (commit.gpgsign) would ask
# pinentry for every one of them, and over ssh that times out. Off for this run only (the user's config is untouched).
export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=tag.gpgsign    GIT_CONFIG_VALUE_1=false

# --- packages ---------------------------------------------------------------------------------------------------
if rpm -q "clang${LLVM_VER}" >/dev/null 2>&1 || dnf -q list --available "clang${LLVM_VER}" >/dev/null 2>&1; then
  LLVM_PKGS="llvm${LLVM_VER} clang${LLVM_VER} lld${LLVM_VER}"
  LLVM_PREFIX=/usr/lib64/llvm${LLVM_VER}
else
  set +x
  echo "note: no clang${LLVM_VER} package in the repositories: using the system LLVM instead" >&2
  echo "      (upstream pins ${LLVM_VER}; a newer clang may warn or fail where ${LLVM_VER} did not)" >&2
  set -x
  LLVM_PKGS="llvm clang lld"
  LLVM_PREFIX=/usr
fi

# apt -> dnf:  build-essential=gcc,gcc-c++,make  pkg-config=pkgconf-pkg-config  python3-yaml=python3-pyyaml
#   libbsd-dev=libbsd-devel  uuid-dev=libuuid-devel  libssl-dev=openssl-devel  zlib1g-dev=zlib-devel
#   xz-utils=xz  libmd-dev=libmd-devel  linux-headers-$(uname -r)=kernel-headers (+ kernel-16k-devel)  7zip=7zip
sudo dnf install -y --skip-unavailable \
  gcc gcc-c++ make autoconf automake libtool pkgconf-pkg-config git python3 python3-pyyaml python3-packaging \
  cmake ninja-build meson bison flex m4 unifdef tcsh pax libbsd-devel libuuid-devel openssl-devel zlib-devel \
  cpio xz zstd libmd-devel kernel-headers 7zip $LLVM_PKGS

# --skip-unavailable keeps going past a package Fedora does not have: check the commands the build calls by name
set +x
missing=
for c in git make gcc g++ autoconf automake libtool pkg-config python3 cmake ninja meson bison flex m4 unifdef \
         tcsh pax cpio xz zstd 7z; do
  command -v "$c" >/dev/null || missing="$missing $c"
done
for c in clang clang++ ld.lld llvm-ar llvm-nm llvm-objcopy; do
  [ -x "$LLVM_PREFIX/bin/$c" ] || missing="$missing $LLVM_PREFIX/bin/$c"
done
python3 -c 'import yaml, packaging' 2>/dev/null || missing="$missing python3:yaml/packaging"
[ -z "$missing" ] || { echo "missing after dnf install:$missing" >&2; exit 1; }
set -x

# --- the Ubuntu LLVM layout the scripts name --------------------------------------------------------------------
# /usr/lib/llvm-21 -> the LLVM used here (vm-xnu-rebuild.sh: PATH=$PATH:/usr/lib/llvm-21/bin)
if [ -L /usr/lib/llvm-21 ]; then
  [ "$(readlink /usr/lib/llvm-21)" = "$LLVM_PREFIX" ] || sudo ln -sfn "$LLVM_PREFIX" /usr/lib/llvm-21
elif [ ! -e /usr/lib/llvm-21 ]; then
  sudo ln -s "$LLVM_PREFIX" /usr/lib/llvm-21
fi
# A directory of our own, first on PATH: Debian's suffixed names (clang-21, ld.lld-21, ...) and the plain ones too.
# On Ubuntu with only llvm-21 there is no /usr/bin/clang, so the upstream scripts' bare `clang` is 21 by way of
# /usr/lib/llvm-21/bin at the end of PATH; on Fedora /usr/bin/clang is the system LLVM and would come first.
SHIM=$HOME/w/llvm-shim/bin; mkdir -p "$SHIM"
for t in clang clang++ clang-cpp ld.lld lld llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-ranlib llvm-strip \
         llvm-readelf llvm-readobj llvm-config llvm-lipo llvm-otool llvm-install-name-tool; do
  if [ -x "$LLVM_PREFIX/bin/$t" ]; then
    ln -sfn "$LLVM_PREFIX/bin/$t" "$SHIM/$t-21"
    ln -sfn "$LLVM_PREFIX/bin/$t" "$SHIM/$t"
  fi
done
export PATH=$SHIM:$PATH:/usr/lib/llvm-21/bin
clang --version | head -1
case "$(clang --version | head -1)" in
  *" ${LLVM_VER}."*) ;;
  *) [ "$LLVM_PREFIX" = /usr ] || { echo "clang on PATH is not LLVM ${LLVM_VER}: $(command -v clang)" >&2; exit 1; } ;;
esac

# --- DroidVM's tree and its environment script (as upstream) ------------------------------------------------------
mkdir -p ~/w && cd ~/w
[ -d dvm ] || git clone -q https://github.com/Droid-VM/macOS-DroidVM dvm
cd dvm

# where DroidVM names Ubuntu's LLVM or multiarch paths: reported, for the first failure that points there
set +x
echo "== DroidVM references to Ubuntu's LLVM / multiarch layout (for review):"
grep -rnE 'llvm-21|clang-21|lld-21|x86_64-linux-gnu|aarch64-linux-gnu|apt-get' scripts compat 2>/dev/null | head -40 || true
set -x

python3 - <<'PY'
p='scripts/setup-env.py'; s=open(p).read()
a=s.find("    apple = linux / 'appleclang'"); b=s.find("    # bin26: the kernel's adapters")
if a>0 and b>a:
    s=s[:a]+"    # (xnupoc) no Darling/AppleClang: native_compile builds the kernel with host LLVM\n"+s[b:]
    open(p,'w').write(s)
s=open(p).read()
# arm64 host: the committed gunyah-linux.mk names x86_64 multiarch paths
k="    (X / 'gunyah-linux.mk').write_text('\\n'.join(lines) + '\\n')"
if k in s and 'aarch64-linux-gnu' not in s:
    s=s.replace(k, k.replace("'\\n'.join(lines)", "'\\n'.join(lines).replace('x86_64-linux-gnu', 'aarch64-linux-gnu')"))
    open(p,'w').write(s)

# Fedora: no multiarch directories, and no static libbsd/libmd. gunyah-linux.mk (what XNU's SETUP host tools are
# linked with) names /usr/lib/<triple>/libbsd.a and libmd.a: link the shared ones instead (-lbsd -lmd), and map the
# multiarch include/lib directories to Fedora's. Done on the text the mk is written from, every time it is written.
import re
s=open(p).read()
if '_fedora_mk' not in s:
    helper = '''
def _fedora_mk(text):
    """(fedora-xnu-build.sh) Debian multiarch paths -> Fedora's, static libbsd/libmd -> the shared ones."""
    import re as _re
    text = _re.sub(r'/usr/lib/(?:x86_64|aarch64)-linux-gnu/lib(bsd|md)\\.a', r'-l\\1', text)
    text = _re.sub(r'/usr/include/(?:x86_64|aarch64)-linux-gnu', '/usr/include', text)
    text = _re.sub(r'/usr/lib/(?:x86_64|aarch64)-linux-gnu', '/usr/lib64', text)
    return text

'''
    i = s.find('\ndef ')
    s = s[:i+1] + helper.lstrip('\n') + s[i+1:]
    s, n = re.subn(r"^(\s*)\(X / 'gunyah-linux\.mk'\)\.write_text\((.*)\)\s*$",
                   r"\1(X / 'gunyah-linux.mk').write_text(_fedora_mk(\2))", s, flags=re.M)
    if n != 1:
        raise SystemExit("setup-env.py: no single gunyah-linux.mk write_text line to wrap (found %d)" % n)
    open(p,'w').write(s)
    print("setup-env.py: gunyah-linux.mk now written through _fedora_mk()")
PY
python3 -c "import ast,sys; ast.parse(open('scripts/setup-env.py').read())"

# cctools' foreign mach/machine headers know x86 only; host tools (kextsymboltool, ...) only need LP64 types.
patch_cctools() {
  local d f T
  for d in $(find toolchains -type d -path '*/cctools/include/foreign' 2>/dev/null); do
    for f in $(grep -rl -E 'defined *\(__x86_64__\)' "$d"); do
      grep -q __aarch64__ "$f" || sed -i 's/defined *(__x86_64__)/defined(__x86_64__) || defined(__aarch64__)/g' "$f"
    done
    T=$d/mach/thread_status.h
    grep -q 'xnupoc' "$T" || sed -i 's|^typedef\tnatural_t\tthread_state_data_t\[THREAD_STATE_MAX\];|#ifndef THREAD_STATE_MAX /* xnupoc: aarch64 host */\n#define THREAD_STATE_MAX 144\n#endif\n&|' "$T"
    grep -n -B3 'thread_state_data_t\[' "$T"
  done
}
# The toolchain step is made to run once: its fetch insists on clean pinned sources, and patch_cctools edits them
# (toolchains/linux-sources/cctools-port-linux as well as the work copy). A stamp marks a finished toolchain so a
# second run of this script goes past it; FORCE_TOOLCHAIN=1 builds it again from the pinned sources.
STAMP=toolchains/.fedora-toolchain-done
if [ -e "$STAMP" ] && [ -z "${FORCE_TOOLCHAIN:-}" ]; then
  set +x; echo "toolchain: already built ($STAMP); FORCE_TOOLCHAIN=1 to build it again"; set -x
  patch_cctools	# idempotent: makes sure the headers carry the aarch64 fix
else
  # pinned sources back to their commit, so the fetch's check passes after an earlier run patched them
  for g in toolchains/linux-sources/*/; do
    [ -d "$g/.git" ] || continue
    git -C "$g" checkout -q -- . && git -C "$g" clean -fdq
  done
  python3 scripts/setup-env.py toolchain --jobs "$JOBS"
  patch_cctools
  touch "$STAMP"
fi

# Fedora has no multiarch directories (/usr/lib64, /usr/include): show what gunyah-linux.mk ended up naming
set +x
for mk in $(find toolchains out -name gunyah-linux.mk 2>/dev/null); do
  echo "== $mk: multiarch paths (do not exist on Fedora; fix here if the build trips on them)"
  grep -n 'linux-gnu' "$mk" || echo "   (none)"
done
set -x

# libclang_rt.cc_kext comes from the CLTools package (unpacked only; Darling is not needed for it)
A=toolchains/linux/appleclang; mkdir -p $A
python3 compat/xnu-linux/scripts/setup-appleclang.py fetch --directory $A
[ -d $A/apple-tools ] || python3 compat/xnu-linux/scripts/setup-appleclang.py extract --directory $A
ls $A/apple-tools/Library/Developer/CommandLineTools/usr/lib/clang/*/lib/darwin/ | grep cc_kext

# the k27 tree (setup-env's x12377 step makes it and runs its installhdrs), then decomment's getc() fix for
# aarch64's unsigned char (same on Fedora as on Ubuntu).
# A run that stopped inside kernel_tree() leaves a half-made tree (an unfinished `git am`): start that part over.
if [ -d out/k27/xnu ] && { ! git -C out/k27/xnu rev-parse -q --verify HEAD >/dev/null 2>&1 ||
     [ -d "$(git -C out/k27/xnu rev-parse --path-format=absolute --git-path rebase-apply 2>/dev/null)" ]; }; then
  set +x; echo "out/k27/xnu is from an unfinished run: removing it and out/x12377/xnu-m to make them again"; set -x
  git -C out/x12377/xnu-m worktree remove --force "$PWD/out/k27/xnu" 2>/dev/null || true
  rm -rf out/k27/xnu out/x12377/xnu-m
fi
# a finished tree (patches applied, nothing pending) is kept: kernel_tree() is for making it, not for a second run
if git -C out/k27/xnu rev-parse -q --verify HEAD >/dev/null 2>&1 && git -C out/k27/xnu log -1 --format=%s | grep -q .; then
  set +x; echo "out/k27/xnu: already made ($(git -C out/k27/xnu log --oneline | wc -l) commits), kept"; set -x
else
  python3 -c "import importlib.util as u; s = u.spec_from_file_location('setup_env', 'scripts/setup-env.py'); m = u.module_from_spec(s); s.loader.exec_module(m); m.kernel_tree()"
fi
D=out/k27/xnu/SETUP/decomment/decomment.c
sed -i -E 's/^([[:space:]]*)char([[:space:]]+bufchar;)/\1int\2/' $D
grep -qE '^[[:space:]]*int[[:space:]]+bufchar;' $D || { echo "decomment.c: no int bufchar after the patch" >&2; exit 1; }
rm -f out/x12377/build/xnu/hdrs-obj/SETUP/decomment/decomment
if ! python3 scripts/setup-env.py x12377 --jobs "$JOBS"; then
  set +x
  for mk in $(find out -name gunyah-linux.mk 2>/dev/null); do echo "== $mk:"; grep -nE 'linux-gnu|lbsd|lmd|\.a\b' "$mk"; done
  L=$(find out -name installhdrs.log 2>/dev/null | head -1)
  [ -z "$L" ] || { echo "== first errors in $L:"; grep -nE 'error:|\*\*\*' "$L" | head -15; }
  exit 1
fi

# --- the first kernel build is the rebuild's ---------------------------------------------------------------------
# On a 16K host, vm-xnu-rebuild.sh needs Apple's macOS 27.2 kernelcache (out/kc/kc27.bin, or KERNELCACHE_FOR_KIT):
# without it there is no 16K collection, so stop here with the toolchain and tree ready rather than fail inside it.
XNU_PAGE=${XNU_PAGE:-$(getconf PAGESIZE)}
KC=${KERNELCACHE_FOR_KIT:-out/kc/kc27.bin}
if [ "$XNU_PAGE" != 4096 ] && [ ! -e "$KC" ]; then
  set +x
  echo
  echo "toolchain and k27 tree are ready in ~/w/dvm."
  echo "next: put Apple's macOS 27.2 kernelcache at ~/w/dvm/$KC, then run:"
  echo "  PATH=$SHIM:\$PATH XNU_PAGE=$XNU_PAGE AMFI_PLATFORM=15 JOBS=$JOBS bash $POC/scripts/vm-xnu-rebuild.sh"
  exit 0
fi
XNU_PAGE=$XNU_PAGE bash "$POC"/scripts/vm-xnu-rebuild.sh
