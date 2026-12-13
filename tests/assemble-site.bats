#!/usr/bin/env bats
# lib/site-assemble.sh: the main site at the root, the repositories under <pages-path>/, and every
# archive or tree it must refuse. The hostile archives are built with GNU tar, and a device node
# member by hand.

load helpers

setup() {
    TMP="$(mktemp -d "${TMPDIR:-/tmp}/pkg-pages-test.XXXXXX")"
    export GITHUB_OUTPUT="$TMP/github_output" GITHUB_ENV="$TMP/github_env"
    : > "$GITHUB_OUTPUT"
    : > "$GITHUB_ENV"
    unset GITHUB_ACTIONS PKG_PAGES_ASSEMBLE_MAX_BYTES PKG_PAGES_ASSEMBLE_MAX_ENTRIES
    tar --version 2> /dev/null | head -n 1 | grep -q 'GNU tar' || skip "needs GNU tar"
    find / -maxdepth 0 -printf '' > /dev/null 2>&1 || skip "needs GNU find"
    mkdir -p "$TMP/work" "$TMP/outside"
    cd "$TMP/work" || return 1
    echo keep > sentinel
    PP=packages
    # The repositories site, as check-site leaves it.
    mkdir -p site/deb
    echo '<h1>packages</h1>' > site/index.html
    : > site/.nojekyll
    echo 'deb https://owner.github.io/repo/packages/deb stable main' > site/deb/hello.list
    # The main site's files: src/ is packed into main/artifact.tar as upload-pages-artifact does.
    mkdir -p src/docs src/.well-known main
    echo '<h1>docs</h1>' > src/index.html
    echo a > src/docs/a.html
    echo x > src/.well-known/x
}

teardown() {
    cd /
    chmod -R u+rwX "$TMP" 2> /dev/null || true
    rm -rf "$TMP"
}

# pack: main/artifact.tar from src/, the way upload-pages-artifact makes it.
pack() {
    tar -C src -cf main/artifact.tar .
}

assemble() {
    run "$LIB/site-assemble.sh" --site site --main-site main --pages-path "$PP" --out out
}

# refused [TEXT]: the run failed (mentioning TEXT), out is gone, and nothing outside changed.
refused() {
    assert_status 1
    [ -z "${1:-}" ] || assert_output_contains "$1"
    [ ! -e out ] && [ ! -L out ]
    [ "$(cat sentinel)" = keep ]
    [ -z "$(ls -A "$TMP/outside")" ]
    [ ! -e "$TMP/escaped" ] && [ ! -e "$TMP/work/escaped" ]
}

# main_part: out without <pages-path> and the directories made only for it, to diff against src.
main_part() {
    rm -rf "out/$PP"
    case "$PP" in */*) (cd out && rmdir -p --ignore-fail-on-non-empty "$(dirname "$PP")") ;; esac
}

# --- Correct output --------------------------------------------------------------------------

@test "the main site at the root and the site under packages, each byte for byte, dotfiles kept" {
    mkdir -p 'src/a b'
    echo u > 'src/a b/ü.html'
    echo n > "src/new
line.html"
    pack
    assemble
    assert_status 0
    diff -r site out/packages
    test -e out/packages/.nojekyll
    test -s out/.well-known/x
    main_part
    diff -r src out
}

@test "a nested pages-path, under a directory the main site owns and under one it doesn't" {
    mkdir -p src/downloads
    echo d > src/downloads/index.html
    pack
    PP=downloads/linux
    assemble
    assert_status 0
    diff -r site out/downloads/linux
    main_part
    diff -r src out
    rm -rf out src/downloads main/artifact.tar
    pack
    assemble
    assert_status 0
    diff -r site out/downloads/linux
    main_part
    diff -r src out
}

@test "an archive with implicit directories (no directory members) is accepted" {
    mkdir -p src/docs/deep
    echo d > src/docs/deep/a.html
    tar -C src -cf main/artifact.tar index.html docs/deep/a.html
    assemble
    assert_status 0
    cmp src/docs/deep/a.html out/docs/deep/a.html
    cmp src/index.html out/index.html
    diff -r site out/packages
}

@test "a member with a leading / lands inside out" {
    tar -C src -cf main/artifact.tar -P --transform 's,^,/,' index.html docs/a.html
    assemble
    assert_status 0
    cmp src/index.html out/index.html
    cmp src/docs/a.html out/docs/a.html
    [ "$(cat sentinel)" = keep ]
}

@test "the limits can be lowered, never raised: 1 GiB and 100,000 entries hold whatever is asked" {
    pack
    export PKG_PAGES_ASSEMBLE_MAX_BYTES=99999999999999 PKG_PAGES_ASSEMBLE_MAX_ENTRIES=99999999
    assemble
    assert_status 0
    rm -rf out main/artifact.tar
    # One byte over 1 GiB, in a sparse file: a small archive, no disk used.
    truncate -s 1073741825 src/sparse.bin
    tar -C src -cf main/artifact.tar --sparse .
    assemble
    refused "more than 1073741824 bytes"
    rm -f src/sparse.bin main/artifact.tar
    # 100,001 entries and more.
    mkdir src/many
    (cd src/many && seq 1 100001 | xargs touch)
    pack
    assemble
    refused "more than 100000 entries"
    export PKG_PAGES_ASSEMBLE_MAX_BYTES=1G
    assemble
    refused "must be a number"
}

# --- Refusals: types -------------------------------------------------------------------------

@test "a symbolic link is refused, in the tree or out of it" {
    ln -s index.html src/link.html
    pack
    assemble
    refused "is not a regular file or a directory"
    rm src/link.html main/artifact.tar
    ln -s "$TMP/outside" src/esc
    pack
    assemble
    refused "is not a regular file or a directory"
}

@test "a member through a symbolic link is refused, and nothing is written outside" {
    ln -s "$TMP/outside" src/esc
    tar -C src -cf main/artifact.tar index.html esc
    mkdir -p "$TMP/through/esc"
    echo pwned > "$TMP/through/esc/pwned"
    tar -C "$TMP/through" -rf main/artifact.tar esc/pwned
    assemble
    refused
}

@test "hard links are refused, inside the archive and to an outside path" {
    ln src/index.html src/hard.html
    pack
    assemble
    refused "is not a regular file or a directory"
    rm src/hard.html
    echo outside > "$TMP/target"
    ln "$TMP/target" "$TMP/work/src/hl"
    tar -cf main/artifact.tar -P "$TMP/target" -C src index.html hl
    tar --delete -P -f main/artifact.tar "$TMP/target"
    assemble
    refused
    [ "$(cat "$TMP/target")" = outside ]
}

@test "a FIFO is refused" {
    mkfifo src/fifo
    pack
    assemble
    refused "is not a regular file or a directory"
}

# field TEXT WIDTH: TEXT padded with NULs to WIDTH bytes.
field() {
    printf '%s' "$1"
    head -c $(($2 - ${#1})) /dev/zero
}

# device_header NAME TYPE: a ustar header for a device node member (TYPE 3 char, 4 block; 1,3),
# so the test needs no mknod. tar refuses to create it without the right, and with it (root in
# docker) the tree check refuses it.
device_header() {
    _h() {
        field "$2" 100; field 0000644 8; field 0000000 8; field 0000000 8
        field 00000000000 12; field 00000000000 12
        if [ -z "$1" ]; then printf '        '; else printf '%06o\0 ' "$1"; fi
        printf '%s' "$3"
        field '' 100; printf 'ustar\0'; printf '00'; field root 32; field root 32
        field 0000001 8; field 0000003 8; field '' 155; field '' 12
    }
    _sum="$(_h '' "$1" "$2" | od -An -v -tu1 | awk '{ for (i = 1; i <= NF; i++) s += $i } END { print s }')"
    _h "$_sum" "$1" "$2"
}

@test "device nodes are refused" {
    for t in 3 4; do
        { device_header dev "$t"; tar -C src -cf - .; } > main/artifact.tar
        tar -tvf main/artifact.tar | grep -q '^[cb].* dev$'
        assemble
        refused
    done
}

# --- Refusals: names and members -------------------------------------------------------------

@test "a member with .. is refused, and nothing is written outside" {
    echo x > src/escaped
    tar -C src -cf main/artifact.tar -P --transform 's,^,../,' index.html escaped
    assemble
    refused
    tar -C src -cf main/artifact.tar -P --transform 's,^escaped$,a/../../escaped,' index.html escaped
    assemble
    refused
}

@test "a duplicate member is refused, with the same bytes or other ones" {
    tar -C src -cf main/artifact.tar --hard-dereference index.html docs/a.html docs/a.html
    assemble
    refused
    mkdir "$TMP/other"
    echo other > "$TMP/other/a.html"
    tar -C src -cf main/artifact.tar index.html docs/a.html \
        -C "$TMP/other" --transform 's,^a\.html$,docs/a.html,' a.html
    assemble
    refused
}

@test "a read-only directory (0555) of the main site is accepted" {
    mkdir -p "$TMP/ro/ro"
    echo r > "$TMP/ro/ro/f.html"
    pack
    tar -C "$TMP/ro" -rf main/artifact.tar --mode=0555 ro
    assemble
    assert_status 0
    cmp "$TMP/ro/ro/f.html" out/ro/f.html
    diff -r site out/packages
}

@test "a read-only directory on the way to pages-path: root can write it, the runner's user can't" {
    mkdir -p "$TMP/ro/downloads"
    echo r > "$TMP/ro/downloads/index.html"
    pack
    tar -C "$TMP/ro" -rf main/artifact.tar --mode=0555 downloads
    PP=downloads/linux
    assemble
    if [ "$(id -u)" -eq 0 ]; then
        assert_status 0
        diff -r site out/downloads/linux
    else
        refused "isn't writable"
    fi
}

@test "a directory of mode 000 is refused, and out is still removed" {
    mkdir -p "$TMP/locked/locked"
    echo l > "$TMP/locked/locked/f"
    pack
    tar -C "$TMP/locked" -rf main/artifact.tar --mode=0000 locked
    assemble
    refused
}

@test "a sparse file is counted by its apparent size" {
    truncate -s 3M src/sparse.bin
    tar -C src -cf main/artifact.tar --sparse .
    [ "$(wc -c < main/artifact.tar)" -lt 2097152 ]
    export PKG_PAGES_ASSEMBLE_MAX_BYTES=2097152
    assemble
    refused "more than 2097152 bytes"
}

@test "the archive's size and the entry count are limited" {
    pack
    export PKG_PAGES_ASSEMBLE_MAX_BYTES=1000
    assemble
    refused "artifact.tar is over 1000 bytes"
    unset PKG_PAGES_ASSEMBLE_MAX_BYTES
    export PKG_PAGES_ASSEMBLE_MAX_ENTRIES=4
    assemble
    refused "more than 4 entries"
}

@test "not a tar is refused" {
    echo 'not a tar' > main/artifact.tar
    assemble
    refused "not an uncompressed tar"
}

@test "a compressed archive is refused before anything is extracted" {
    tar -C src -cf - . | gzip -c > main/artifact.tar
    assemble
    refused "not an uncompressed tar"
    if command -v zstd > /dev/null; then
        tar -C src -cf - . | zstd -q -c > main/artifact.tar
        assemble
        refused "not an uncompressed tar"
    fi
    # Compressed, yet with the tar magic at byte 257: tar reads standard input, and won't
    # decompress it.
    { printf '\037\213\010\000'; head -c 253 /dev/zero; printf 'ustar  \000'; head -c 1000 /dev/zero; } \
        > main/artifact.tar
    assemble
    refused
}

@test "TAR_OPTIONS can't change the extraction" {
    echo planted > "$TMP/planted"
    tar -C src -cf main/artifact.tar index.html -P "$TMP/planted"
    rm "$TMP/planted"
    export TAR_OPTIONS=-P
    assemble
    assert_status 0
    [ ! -e "$TMP/planted" ]
    test -s "out${TMP}/planted"
    rm -rf out
    echo x > src/escaped
    tar -C src -cf main/artifact.tar -P --transform 's,^,../,' index.html escaped
    assemble
    refused
}

@test "paths that start with - are paths" {
    pack
    mv site ./-site
    mv main ./-main
    run "$LIB/site-assemble.sh" --site -site --main-site -main --pages-path packages --out -out
    assert_status 0
    diff -r ./-site ./-out/packages
    cmp src/index.html ./-out/index.html
}

# bytes DIR: the apparent size of the files under DIR.
bytes() {
    find "$1" -type f -printf '%s\n' | awk '{ s += $1 } END { print s + 0 }'
}

@test "the assembled site as a whole is held to the size limit" {
    # Each part is under the limit, the archive too; only their sum is over it.
    head -c 18000 /dev/zero > src/big.bin
    head -c 25000 /dev/zero > site/big.bin
    pack
    export PKG_PAGES_ASSEMBLE_MAX_BYTES=40000
    [ "$(wc -c < main/artifact.tar)" -le 40000 ]
    [ "$(bytes src)" -le 40000 ]
    [ "$(bytes site)" -le 40000 ]
    [ "$(($(bytes src) + $(bytes site)))" -gt 40000 ]
    assemble
    refused "the assembled site: its files hold more than 40000 bytes"
    # With either big file gone, the same limit lets it through.
    rm site/big.bin
    assemble
    assert_status 0
}

# --- Refusals: ownership and the indexes -----------------------------------------------------

@test "the main site may put nothing at or under pages-path" {
    mkdir -p src/packages
    echo x > src/packages/x
    pack
    assemble
    refused "belongs to the repositories"
    rm -rf src/packages main/artifact.tar
    mkdir src/packages
    pack
    assemble
    refused "belongs to the repositories"
    rm -rf src/packages main/artifact.tar
    echo f > src/packages
    pack
    assemble
    refused "belongs to the repositories"
}

@test "a file at an ancestor of a nested pages-path is refused" {
    echo f > src/downloads
    pack
    PP=downloads/linux
    assemble
    refused "a file stands where one of its directories goes"
}

@test "the main site's index.html must be a non-empty file" {
    rm src/index.html
    pack
    assemble
    refused "no index.html"
    : > src/index.html
    rm main/artifact.tar
    pack
    assemble
    refused "no index.html"
    rm src/index.html main/artifact.tar
    mkdir -p src/index.html
    echo x > src/index.html/x
    pack
    assemble
    refused "no index.html"
}

# --- Refusals: the inputs --------------------------------------------------------------------

@test "main-site must hold exactly one entry, the regular file artifact.tar" {
    assemble
    refused "exactly one entry"
    pack
    echo x > main/other
    assemble
    refused "exactly one entry"
    rm main/other
    mv main/artifact.tar main/other.tar
    assemble
    refused "exactly one entry"
    mv main/other.tar "$TMP/artifact.tar"
    ln -s "$TMP/artifact.tar" main/artifact.tar
    assemble
    refused "exactly one entry"
}

@test "out, site and main-site may not be or contain one another, and an existing out is left alone" {
    pack
    run "$LIB/site-assemble.sh" --site site --main-site main --pages-path packages --out site/pages
    assert_status 1
    assert_output_contains "out and site"
    [ ! -e site/pages ]
    run "$LIB/site-assemble.sh" --site site --main-site main --pages-path packages --out main/pages
    assert_status 1
    assert_output_contains "out and main-site"
    [ ! -e main/pages ]
    run "$LIB/site-assemble.sh" --site main --main-site main --pages-path packages --out out
    assert_status 1
    assert_output_contains "site and main-site"
    [ ! -e out ]
    # site inside out: out exists already, and is not touched.
    mkdir -p o/site
    cp -R site/. o/site/
    run "$LIB/site-assemble.sh" --site o/site --main-site main --pages-path packages --out o
    assert_status 1
    assert_output_contains "already exists"
    diff -r site o/site
    run "$LIB/site-assemble.sh" --site site --main-site main --pages-path packages --out missing/out
    assert_status 1
    assert_output_contains "not a directory"
}

@test "the site may hold only regular files and directories, and a non-empty index.html" {
    pack
    ln -s index.html site/link.html
    assemble
    refused "site: link.html is not a regular file or a directory"
    rm site/link.html
    : > site/index.html
    assemble
    refused "site has no index.html"
}

@test "pages-path is checked" {
    pack
    for p in '' /p p/ a//b .p .. a/../b $'packages\n'; do
        PP="$p"
        assemble
        refused
    done
}
