#!/usr/bin/env bash
# TAP test: "guix shell" in this tree enters the goonix shell of flake.scm,
# and the shell has the host programs that the Makefile, toolchain/Makefile
# and scripts/ call. Skipped where guix has no "flake" command (goonix has
# it, GNU Guix has not). It builds the profile of the shell, which
# substitutes its packages, and nothing else.
#
#   bash tests/goonix-shell.t        (or: prove tests/goonix-shell.t)
#
# GUIX names the guix command (default: guix on PATH).
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
GUIX="${GUIX:-guix}"
if ! "$GUIX" flake --help >/dev/null 2>&1; then
    echo '1..0 # SKIP this guix has no flake command (goonix has)'
    exit 0
fi
command -v git >/dev/null 2>&1 || { echo '1..0 # SKIP git is required'; exit 0; }
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
# "guix shell" without arguments loads flake.scm only from a directory that
# the user authorized; this authorizes the checkout for this test alone.
mkdir -p "$TEST_DIR/config/guix"
echo "$REPO_ROOT" > "$TEST_DIR/config/guix/shell-authorized-directories"
export XDG_CONFIG_HOME="$TEST_DIR/config"
# Inside a Nix shell NIX_STORE names /nix/store, and Guix's linker wrapper
# then takes the libraries in /gnu/store for foreign ones and gives the
# programs no RUNPATH for them.
unset NIX_STORE
cd "$REPO_ROOT" || exit 1

failures=0
number=0
check() {
    local description="$1"; shift
    number=$((number + 1))
    if "$@" >"$TEST_DIR/out" 2>&1; then
        echo "ok $number - $description"
    else
        echo "not ok $number - $description"
        sed 's/^/# /' "$TEST_DIR/out" | tail -n 12
        failures=$((failures + 1))
    fi
}
skip() {
    number=$((number + 1))
    echo "ok $number - $1 # SKIP $2"
}
finish() {
    echo "1..$number"
    exit "$failures"
}

# The way direnv's "use guix" enters it: the variables of the profile.
check 'guix shell --search-paths gives the profile of flake.scm' bash -c '
    "$1" shell --search-paths >"$2" && grep -q "^export PATH=\"/.*-profile/bin" "$2"' _ \
    "$GUIX" "$TEST_DIR/search-paths"
((failures)) && finish
profile="$(sed -n 's|^export PATH="\(/[^"$]*-profile\)/bin.*|\1|p' "$TEST_DIR/search-paths")"
# The way a user enters it: "guix shell" with no arguments.
check 'guix shell enters the same profile' bash -c '
    echo "echo \"\$GUIX_ENVIRONMENT\"" | SHELL=/bin/sh "$1" shell >"$2" &&
        test "$(tail -n 1 "$2")" = "$3"' _ "$GUIX" "$TEST_DIR/entered" "$profile"
((failures)) && finish
# From here on this script runs in the shell. Guix writes the definitions as
# PATH="...${PATH:+:}$PATH", which an unset variable stops under "set -u";
# direnv evaluates them without it too.
set +u
eval "$(cat "$TEST_DIR/search-paths")"
set -u

# The programs called by name, by their callers.
commands=(
    # Makefile: the image pipeline and the entry points of the toolchain
    make bash flock wget tar xz md5sum mktemp find gzip git ssh ssh-keygen
    qemu-system-x86_64 qemu-img
    # scripts/
    python3 qemu-nbd nbdfuse debugfs e2fsck fuse2fs partx mountpoint openssl
    scp file jq ss awk sed grep timeout
    # toolchain/Makefile and the configure scripts it runs
    gcc g++ ld as ar nm ranlib nproc autoreconf autoconf automake aclocal
    libtoolize m4 perl bison flex gperf makeinfo pkg-config meson ninja
    gawk cmp diff
    # ./bootstrap of 3p/parted (toolchain/Makefile, target parted)
    autopoint gettext bc rsync
)
# The programs that scripts/*.sh look for before they start, read from them,
# so that a new one is checked too. fusermount is the host's, checked below.
mapfile -t declared < <(sed -n -e 's/^ *for tool in \(.*\); do$/\1/p' \
    -e 's/.*command -v \([[:alnum:]._+-]*\).*/\1/p' scripts/*.sh |
    tr ' ' '\n' | grep -v -x -e '' -e 'fusermount3*' | sort -u)
check 'the preflight checks of scripts/ were found' test "${#declared[@]}" -gt 0
declare -A seen
for command in "${commands[@]}" "${declared[@]}"; do
    [[ -n "${seen[$command]:-}" ]] && continue
    seen[$command]=1
    check "$command comes from the shell" bash -c '
        path="$(command -v "$1")" || { echo "$1: not found"; exit 1; }
        [[ "$path" == "$2"/bin/* || "$path" == "$2"/sbin/* ]] ||
            { echo "$1: $path"; exit 1; }' _ "$command" "$profile"
done

# The shell has no fusermount: nbdfuse and the scripts find the host's
# setuid one in PATH (/run/privileged/bin on Guix System, /run/wrappers/bin
# on NixOS), as "make provision" needs.
for command in fusermount3 fusermount; do
    if path="$(command -v "$command")"; then
        check "$command is the host's setuid program" bash -c '
            [[ "$1" != /gnu/store/* && -u "$(readlink -f "$1")" ]] ||
                { ls -lL "$1"; exit 1; }' _ "$path"
    else
        skip "$command is the host's setuid program" "the host has no $command"
    fi
done

check 'qemu-system-x86_64 runs' qemu-system-x86_64 --version
check 'qemu-img runs' qemu-img --version
check 'nbdfuse runs' nbdfuse --version
check 'debugfs runs' debugfs -V
check 'ssh runs' ssh -V
check 'python3 of the shell imports pexpect' python3 -c 'import pexpect'
# The devices that the Makefile and scripts/ give QEMU.
qemu-system-x86_64 -device help >"$TEST_DIR/devices" 2>&1
for device in e1000 virtio-9p-pci virtio-blk-pci virtio-net-pci \
              virtio-balloon-pci; do
    check "qemu has the $device device" grep -q "\"$device\"" "$TEST_DIR/devices"
done

# The x86_64-gnu cross compiler reads these as the host compiler does: set
# to the profile, they would put the host's Linux headers before the Hurd
# ones in every cross build.
for variable in CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH; do
    check "the shell does not set $variable" bash -c '
        ! grep -q "^export $1=" "$2"' _ "$variable" "$TEST_DIR/search-paths"
done
# 3p/parted's configure.ac requires Autoconf 2.71 or later, and aclocal
# runs the autom4te it finds in PATH.
check 'autoconf and autom4te are 2.71 or later' bash -c '
    for program in autoconf autom4te; do
        "$program" --version | head -n 1 | grep -Eq " 2\.(7[1-9]|[89][0-9])" ||
            { "$program" --version | head -n 1; exit 1; }
    done'
# configure scripts check that the preprocessor gets through <limits.h>,
# which includes the kernel's <linux/limits.h>.
check 'the host preprocessor finds the kernel headers' bash -c '
    printf "#include <limits.h>\n#include <linux/limits.h>\n" | gcc -E - >/dev/null &&
        printf "#include <limits.h>\n" | cpp >/dev/null'
# The C library of the shell finds the UTF-8 locales.
check 'the shell has the en_US.UTF-8 locale' bash -c '
    test -z "$(LC_ALL=en_US.UTF-8 bash -c : 2>&1)"'
# GCC is built with the host compiler against GMP, MPFR and MPC, which the
# host compiler of the shell finds without search paths.
cat >"$TEST_DIR/mpc.c" <<'EOF'
#include <mpc.h>
int main (void) { mpc_t z; mpc_init2 (z, 64); mpc_clear (z); return 0; }
EOF
check 'the host compiler links GMP, MPFR and MPC' bash -c '
    gcc -o "$1/mpc" "$1/mpc.c" -lmpc -lmpfr -lgmp && "$1/mpc"' _ "$TEST_DIR"
check 'the host C++ compiler links a program' bash -c '
    printf "#include <string>\nint main () { return std::string (\"a\").size () - 1; }\n" |
        g++ -x c++ -o "$1/cxx" - && "$1/cxx"' _ "$TEST_DIR"

finish
