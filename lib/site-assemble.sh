#!/bin/sh
# Assemble one Pages site from a project's main site and the repositories site: the main site at
# the root, the repositories under <pages-path>/. Holds no key and needs no token.
#
# Usage:
#   site-assemble.sh --site DIR --main-site DIR --pages-path PATH --out DIR
#
#   --site DIR        the repositories site, as check-site left it (dotfiles such as .nojekyll kept)
#   --main-site DIR   the directory download-artifact wrote the main site's Pages artifact to: it must
#                     hold exactly one entry, the regular file artifact.tar, an uncompressed tar
#                     (ustar or GNU) of at most 1 GiB
#   --pages-path PATH where the repositories go, such as packages or downloads/linux
#                     (check_pages_path)
#   --out DIR         the directory to create; it must not exist, and its parent must
#
# out, site and main-site may not be the same directory or contain one another. Then:
#   1. out is created and the archive is extracted into it with GNU tar (-k, --no-same-owner,
#      --no-same-permissions, never -P), from standard input, so tar can't decompress it, and
#      with TAR_OPTIONS unset. Any tar error is a refusal: a member with .., a member through a
#      symbolic link, a duplicate member.
#   2. The tree is checked, never the archive's names: only directories and regular files with one
#      link (no symbolic or hard links, devices, FIFOs or sockets), each readable by its owner (a
#      directory also searchable); at most 100,000 entries; at most 1 GiB in all, counted by
#      apparent size, so a sparse file counts in full.
#   3. Nothing may exist at <pages-path>, and creating its directories must succeed (no file where
#      one goes, no directory on the way that isn't writable).
#   4. index.html is a non-empty regular file.
#   5. site passes the same type, mode and count checks, and is copied to out/<pages-path>/;
#      <pages-path>/index.html must then be a non-empty regular file, and the whole of out must
#      still be within 1 GiB.
# When a step fails after out was created, out is removed, so nothing half-assembled is left to
# upload; an out that existed before is never touched.
#
# Tools: GNU tar and GNU find, awk, cp, mkdir. PKG_PAGES_ASSEMBLE_MAX_BYTES and
# PKG_PAGES_ASSEMBLE_MAX_ENTRIES lower the limits (for tests); they can't raise them.
# Progress goes to stderr; no outputs.
set -eu

lib="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=common.sh
. "$lib/common.sh"

usage() {
    die "usage: $0 --site DIR --main-site DIR --pages-path PATH --out DIR (see the header of $0)"
}

site='' main='' pp='' out=''
while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || usage
    case "$1" in
        --site) site="$2" ;;
        --main-site) main="$2" ;;
        --pages-path) pp="$2" ;;
        --out) out="$2" ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$site" ] && [ -n "$main" ] && [ -n "$out" ] || usage
check_pages_path pages-path "$pp"
# Environment that would change what tar, find or cp do: TAR_OPTIONS=-P would restore absolute
# names, for one.
unset TAR_OPTIONS TAPE POSIXLY_CORRECT VERSION_CONTROL SIMPLE_BACKUP_SUFFIX
require_tools tar find awk cp mkdir
tar --version 2> /dev/null | head -n 1 | grep -q 'GNU tar' || die "assemble-site needs GNU tar"
find / -maxdepth 0 -printf '' > /dev/null 2>&1 || die "assemble-site needs GNU find"

# limit LABEL VALUE DEFAULT: DEFAULT, or VALUE when it is a smaller number.
limit() {
    case "$2" in
        '') printf '%s\n' "$3" ;;
        *[!0-9]*) die "$1 must be a number, not '$2'" ;;
        *) if [ "$2" -lt "$3" ]; then printf '%s\n' "$2"; else printf '%s\n' "$3"; fi ;;
    esac
}
max_bytes="$(limit PKG_PAGES_ASSEMBLE_MAX_BYTES "${PKG_PAGES_ASSEMBLE_MAX_BYTES:-}" 1073741824)"
max_entries="$(limit PKG_PAGES_ASSEMBLE_MAX_ENTRIES "${PKG_PAGES_ASSEMBLE_MAX_ENTRIES:-}" 100000)"

# --- The paths -------------------------------------------------------------------------------
# A relative path gets ./ in front, so one that starts with - is never read as an option; every
# later command gets the resolved absolute paths.
case "$site" in /*) ;; *) site="./$site" ;; esac
case "$main" in /*) ;; *) main="./$main" ;; esac
case "$out" in /*) ;; *) out="./$out" ;; esac
[ ! -e "$out" ] && [ ! -L "$out" ] || die "out $out already exists"
out_base="$(basename "$out")"
case "$out_base" in . | .. | /) die "out must name a new directory, not '$out'" ;; esac
out_parent="$(dirname "$out")"
[ -d "$out_parent" ] || die "the parent of out, $out_parent, is not a directory"
real_out="$(cd "$out_parent" && pwd -P)"
real_out="${real_out%/}/$out_base"
[ -d "$site" ] || die "site $site is not a directory"
real_site="$(cd "$site" && pwd -P)"
[ -d "$main" ] || die "main-site $main is not a directory"
real_main="$(cd "$main" && pwd -P)"

# overlap A B: A and B are the same directory, or one contains the other.
overlap() {
    case "$1/" in "$2/"*) return 0 ;; esac
    case "$2/" in "$1/"*) return 0 ;; esac
    return 1
}
! overlap "$real_out" "$real_site" || die "out and site must not be or contain each other"
! overlap "$real_out" "$real_main" || die "out and main-site must not be or contain each other"
! overlap "$real_site" "$real_main" || die "site and main-site must not be or contain each other"

work=''
make_tmpdir work
tarball="$real_main/artifact.tar"
find "$real_main" -mindepth 1 -maxdepth 1 -printf x > "$work/main" || die "main-site: find failed"
[ "$(wc -c < "$work/main")" -eq 1 ] && [ -f "$tarball" ] && [ ! -L "$tarball" ] ||
    die "main-site must hold exactly one entry, the regular file artifact.tar (an upload-pages-artifact tarball)"
[ "$(wc -c < "$tarball")" -le "$max_bytes" ] || die "main-site: artifact.tar is over $max_bytes bytes"
# An uncompressed tar has "ustar" at byte 257 (ustar\0 for POSIX, ustar and a space for GNU). tar
# would decompress anything else that it recognises, writing more than the size limit allows.
case "$(od -An -tx1 -j257 -N6 "$tarball" | tr -d ' \n')" in
    757374617200 | 757374617220) ;;
    *) die "main-site: artifact.tar is not an uncompressed tar (ustar or GNU format)" ;;
esac

# --- Extract, then check the tree --------------------------------------------------------------
# From here on, any failure removes out. chmod first: rm can't empty a directory of mode 000. This
# trap replaces common.sh's, so it runs common.sh's cleanup too.
created=false
on_exit() {
    if [ "$created" = true ]; then
        chmod -R u+rwX "$real_out" 2> /dev/null || true
        rm -rf "$real_out"
    fi
    _cleanup
}
trap on_exit EXIT

mkdir "$real_out"
created=true
tar -xf - -C "$real_out" -k --no-same-owner --no-same-permissions < "$tarball" ||
    die "main-site: tar could not extract artifact.tar into a fresh directory (above); nothing is assembled"

# check_tree LABEL DIR: DIR holds only directories and regular files with one link, each readable
# by its owner (a directory also searchable), and at most max_entries entries. A failing find is a
# refusal too (as the runner's user, an unreadable directory makes it fail; root reads anything,
# hence the explicit mode test).
check_tree() {
    _bad="$(find "$2" ! \( -type d -o \( -type f -links 1 \) \) -print -quit)" || die "$1: find failed (above)"
    [ -z "$_bad" ] || die "$1: ${_bad#"$2"/} is not a regular file or a directory, or is a link"
    _bad="$(find "$2" \( \( -type d ! -perm -u=rx \) -o \( -type f ! -perm -u=r \) \) -print -quit)" ||
        die "$1: find failed (above)"
    [ -z "$_bad" ] || die "$1: its owner can't read ${_bad#"$2"/} (a directory needs u=rx, a file u=r)"
    find "$2" -mindepth 1 -printf x > "$work/count" || die "$1: find failed (above)"
    [ "$(wc -c < "$work/count")" -le "$max_entries" ] || die "$1 holds more than $max_entries entries"
}

# check_size LABEL DIR: the files under DIR hold at most max_bytes, by apparent size.
check_size() {
    find "$2" -type f -printf '%s\n' > "$work/sizes" || die "$1: find failed (above)"
    awk -v max="$max_bytes" '{ s += $1 } END { exit !(s <= max) }' "$work/sizes" ||
        die "$1: its files hold more than $max_bytes bytes"
}

check_tree "main site" "$real_out"
check_size "main site" "$real_out"

# --- Ownership, the root index, the repositories ----------------------------------------------
[ ! -e "$real_out/$pp" ] && [ ! -L "$real_out/$pp" ] ||
    die "the main site has $pp, which belongs to the repositories (pages-path)"
mkdir -p "$real_out/$pp" 2> /dev/null ||
    die "can't create pages-path $pp in the main site: a file stands where one of its directories goes, or a directory on the way isn't writable"
[ -f "$real_out/index.html" ] && [ -s "$real_out/index.html" ] ||
    die "the main site has no index.html, or an empty one"

check_tree site "$real_site"
cp -R "$real_site/." "$real_out/$pp/"
[ -f "$real_out/$pp/index.html" ] && [ -s "$real_out/$pp/index.html" ] ||
    die "site has no index.html, or an empty one"
check_size "the assembled site" "$real_out"

created=false
log "assembled $out: the main site at the root, site under $pp/"
