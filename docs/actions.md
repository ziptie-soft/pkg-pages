# Actions and the reusable workflow

What each part does, in which order, and when it fails. Input and output names, defaults and
one-line descriptions are in each `action.yml` and in `publish.yml`, which are the source of
truth.

Conventions shared by every part:

- **Paths** are relative to the working directory, the caller's checkout. Absolute paths and `..`
  are refused. `packages` takes newline-separated paths or globs, and each line must match at
  least one file.
- **Booleans** are the strings `'true'` and `'false'`; anything else is an error.
- **`runner-mode: docker`** (the default) runs the tools with `docker run` in the image from
  `images.env` at the pinned commit. It needs Docker on the runner, which every GitHub-hosted
  Ubuntu runner has. The tools are installed in a throwaway container that sees neither the
  checkout nor the key, and it is committed as a local image `pkg-pages-tools:<hash>`, which the
  later steps of the job reuse. The command then runs in that image without network and with
  fewer capabilities, on a read-only root filesystem (`install-test` keeps all three). Self-hosted
  runners keep these images: list them with `docker image ls pkg-pages-tools`, and remove them
  with `docker image rm`. The checkout is mounted at the same path (read-only for `check-rpm`, a
  separate setting from the read-only root), and files written in the container are handed back
  to the runner user. A checkout whose path contains `:` can't be mounted; use `host`
  there. **`host`** runs the tools from `PATH` and fails early, naming any that are missing. Use
  it in a job with its own `container:` (docker mode can't mount that job's paths), or when the
  tools are already installed. `ubuntu-slim` runners have no Docker, so run docker-mode actions
  and `install-test` on `ubuntu-24.04` (or `-arm`); `fetch-history` runs anywhere.
- **Errors** are `::error::` annotations and a non-zero exit. Nothing is retried. A `::notice::`
  marks an intentionally unsigned run.
- **Signing outputs** (`signed`, `fingerprint`) are also written to `GITHUB_ENV` as
  `PKG_PAGES_SIGNED` and `PKG_PAGES_FINGERPRINT`, for later `if:` conditions in the same job.

## build-repo

`uses: ziptie-soft/pkg-pages@<sha>` (root `action.yml`; `lib/action.sh`, which runs the stages).

Builds the site described in [design.md#published-layout](design.md#published-layout) from
`packages` (this release's files) and `history` (earlier releases'), and uploads it as a Pages
artifact.

It runs the stage of each action below, one after the other, each as its own `run.sh` call (its own
container in docker mode), in `<out>.work/`, which it removes at the end with `<out>.to-sign`:

1. [`build-keyring`](#build-keyring), with `keyring-package` (a signed site with `.deb` files).
2. [`sign-rpm`](#sign-rpm), on copies of this release's `.rpm` files, then on the history's.
3. [`build-site`](#build-site), from the copies.
4. [`seal-site`](#seal-site).
5. [`check-site`](#check-site).

The key reaches only the signing stage (2) and the seal (4), never a container that parses
packages for the layout. An unsigned site (no pin and no key) skips 1, 2 and 4. A pin without a
key, or a key without a pin, is an error before any stage runs. The caller's `packages`, `history`
and `history-map` are never modified.

The numbered points below describe the result.

1. Defaults: `name` is the repository name, lowercased, with `_` turned into `-`. `base-url` is
   `https://<owner, lowercased>.github.io/<repo>`, or `https://<owner>.github.io` for a
   `<owner>.github.io` repository. `homepage` is the repository URL. `packslip-project` and
   `packslip-pin` default to empty; a non-empty project adds the CLI-only packslip and mise card,
   and a pin is allowed only with a project. `pages-path` (default empty, the Pages root) serves
   the repositories under a sub-path, such as `packages`, when another site owns the root
   ([`assemble-site`](#assemble-site)). It is segments of `[A-Za-z0-9][A-Za-z0-9._-]*` joined by
   `/`, and is appended to the default `base-url`. An explicit `base-url` must then end in
   `/<pages-path>` (one trailing `/` allowed, no `//`).
2. Every file under `packages` and under `history`, recursively, must be a `.deb` or a binary
   `.rpm`. Symbolic links and
   other files that aren't regular files are errors too. Name, version and architecture come from
   `dpkg-deb -f` and `rpm -qp`; file names don't matter. The same package twice is fine if the
   bytes match and an error if they don't.
3. The release must be there. Each architecture listed in `deb-architectures` and
   `rpm-architectures` needs a package of `version` built for exactly that architecture; with
   both empty, any package of `version` will do. An `all` or `noarch` package counts only if you
   list `all` or `noarch` itself. Debian versions match `version` or `version-<revision>`,
   ignoring the epoch (cargo-deb writes `1.2.3-1`). RPM versions match `%{VERSION}`, with any
   release; `1.2.3-rc.1` also matches `1.2.3~rc.1`.
4. Each stage that holds the key imports it, failing closed
   ([signing.md](signing.md#fail-closed-matrix)).
5. APT: the `.deb` files go to `pool/<component>/<p>/<package>/`, where `<p>` is the first letter,
   or `lib` plus the fourth letter for `lib*` packages. File names leave out the epoch, as
   Debian's do, so two `.deb` files that differ only in the epoch are an error. Then
   `apt-ftparchive packages` runs for each architecture, followed by `apt-ftparchive release`.
   When signed, `InRelease` is clearsigned and `Release.gpg` detach-signed.
6. DNF: there is one repository per architecture, and `noarch` packages are copied into each.
   When signed, `sign-rpm` signs this release's `.rpm` files first (a file that already verifies
   against the pin stays byte-identical), then the history's: an earlier `.rpm` that the current
   subkey didn't sign is signed again if its bytes are proven, and an unproven one (see
   [`sign-rpm`](#sign-rpm)) is an error unless `resign-history` is `'true'`, which signs it with a
   warning. Then `createrepo_c --compatibility` runs, and `repomd.xml` is detach-signed.
7. The architectures published are those of the packages plus the required ones. With only
   `all`/`noarch` packages they are `amd64 arm64` and `x86_64 aarch64`.
8. It writes `<name>.asc` (the pin itself, revocations included), `deb/<name>.list`,
   `rpm/<name>.repo`, and, for a signed site with `.rpm` files, `rpm/RPM-GPG-KEY-<name>` (the pin
   without revoked or expired subkeys, which dnf imports through the `.repo`'s `gpgkey=`, because
   rpm 4.16 can't import a pin that holds a revoked subkey), the landing page (`apt install`
   names the `.deb` packages of `version` and `dnf install` the `.rpm` ones that every published
   architecture has, or a format's earlier packages when it has none of `version`; a package
   that only some architectures have gets an "On <arch> also" line with its own command; the
   keyring package has its own step; every caller string HTML-escaped), `.nojekyll`, directory
   listings (`noindex, follow`) and, by default, a footer linking to pkg-pages and its version
   (`footer: false` opts out; `footer-version` overrides the version, which defaults to the
   action's `version.txt`). The landing page's head has a meta description (`description`, or a
   sentence naming the packages, `version` and the systems), keywords, Open Graph tags and JSON-LD
   (schema.org `SoftwareApplication`: `name`, `softwareVersion`, `operatingSystem`, `url`: an
   `https://` `homepage`, else the page, and then `installUrl`: the page, unless that is the
   `homepage`). The canonical URL,
   `og:url` and the page's own URL appear only for an `https://` `base-url`, and nothing depends
   on the date or the run. Then it merges `extra-site`, which may not overwrite a file of the site
   or contain symbolic links. `packslip-project` adds commands for the caller-published release
   bundle; `packslip-pin` adds its optional signer pin.
9. Self-check: the required files exist, each required Debian architecture's `Packages` lists
   `version`, and, when signed, `InRelease`, `Release.gpg`, every `repomd.xml.asc`, every `.rpm`
   and `pkg-pages.tsv.asc` verify against the pin, and every `.rpm` and `repomd.xml.asc` also
   verifies against `rpm/RPM-GPG-KEY-<name>` alone.
10. With `upload: 'true'`, it runs `actions/upload-pages-artifact` and outputs `artifact-id`.

`tag`, `history`, `history-map` and `keyring-package` are the inputs of the staged build:

- **`tag`** (required) is this release's tag. The site lists its packages in `pkg-pages.tsv`,
  tab-separated, each under its release tag, signed as `pkg-pages.tsv.asc` when the site is
  ([design.md#published-layout](design.md#published-layout)).
- **`history`** and **`history-map`** (`fetch-history`'s `dir` and `map`; set both or neither) hold
  earlier releases. `packages` is this release's files only. Each history file is listed under the
  tag the map gives it, found by its SHA-256, and an `.rpm` that is signed again keeps its tag.
- **`resign-history`** (default `'false'`) is for a history `.rpm` that nothing proves. A file from
  `fetch-history`'s `site` mode is proven by the live site's signed manifest, and one from
  `releases` is proven when it verifies against the pin; both are signed again with the current
  subkey whenever it didn't sign them, with no permission needed. Any other `releases` file is an
  error (the build stops before it makes a site), unless `resign-history` is `'true'`: that signs
  it again with a warning, once, to bootstrap a site that predates signing or is lost. This
  release's packages are always signed.
- **`keyring-package`** (default `'true'`; `'false'` opts out) also publishes
  `<name>-keyring_<version>_all.deb`, the same package `build-keyring` builds. The `.list` then
  names it as the APT key (`signed-by=/usr/share/keyrings/<name>-keyring.asc`) and the landing page
  installs it first. It builds a `.deb` only, and only for a signed site with `.deb` files
  (otherwise a notice). A package of the caller's named `<name>-keyring` is refused.

The optional Nix inputs are `nix-archives` (newline-separated `SYSTEM=PATH` entries relative to
the checkout), `nix-binaries` (space-separated paths inside each archive), and `nix-url-base`
(the URL prefix where those archives are served). Leave all three empty to omit Nix. When set,
the action validates and hashes the tarballs, then publishes `nix/flake.tar.gz`, `flake.nix` and
`flake.lock`; archives are not extracted or executed by the action.

It fails when `out`, `<out>.work` or `<out>.to-sign` exists, when the inputs are invalid (a
missing `tag`, a `history` without its map), when a tool is missing in host mode, on any signing
mismatch, on an unproven earlier `.rpm`, or when the self-check fails. On failure nothing is
uploaded.

```yaml
- uses: ziptie-soft/pkg-pages@<sha> # vX.Y.Z
  with:
    packages: assets
    history: history
    history-map: ${{ steps.history.outputs.map }}
    version: ${{ needs.release.outputs.version }}
    tag: ${{ github.ref_name }}
    deb-architectures: amd64 arm64
    rpm-architectures: x86_64 aarch64
    signing-key: ${{ secrets.REPO_SIGNING_KEY }}
    description: Cached statusline badges for starship, tmux and other prompts
    retention-days: '30'
```

## build-keyring

`uses: ziptie-soft/pkg-pages/build-keyring@<sha>` (`lib/build-keyring.sh`; Debian image).

It builds `<name>-keyring_<version>_all.deb` in `out`: one file, which installs the pin as
`/usr/share/keyrings/<name>-keyring.asc`. APT clients that install it get key rotations and
revocations with `apt upgrade`. The version is `YYYYMMDD.HHMMSS` (UTC), taken from the newest
signature in the pin, so a new subkey or a revocation gives a higher version, and the same pin
gives a byte-identical package. A notice says when the pin lists fewer than two usable signing
subkeys, because a rotation then has no standby to move to.

There is no `.rpm`: rpm can't import a key from a package scriptlet, because the transaction
holds the rpm database lock. DNF takes its key from `rpm/RPM-GPG-KEY-<name>` through `gpgkey=`
([signing.md](signing.md)). It needs no secret. It fails when the pin is missing, holds secret key
material or more than one key, or `name` is not `[a-z0-9][a-z0-9.+-]*`. Outputs: `deb`, `version`.

## build-site

`uses: ziptie-soft/pkg-pages/build-site@<sha>` (`lib/site-build.sh`; Debian image).

It lays out the site of [design.md#published-layout](design.md#published-layout) like
`build-repo`, but holds no key and signs nothing, so the job that parses untrusted packages never
has one: `seal-site` signs, `check-site` checks. `packages` is this release's files, and
`history` and `history-map` (from `fetch-history`) hold earlier releases'.

1. The defaults, and the rules for the packages, the release, the architectures and `extra-site`,
   are `build-repo`'s (steps 1 to 3 and 5 to 8 above, except that point 2 here replaces the
   signing of step 6). `tag` is required.
2. With a pin that exists, the site is laid out signed, and every `.rpm` must already verify
   against the pin ([`sign-rpm`](#sign-rpm) first). Without one it is unsigned.
3. `history` and `history-map` go together. Every file in `history` must be in the map; its
   release tag is found by its SHA-256, and a file the map doesn't list is an error.
4. `pkg-pages.tsv` lists every package file under its release tag: this release's, then the
   history tags in map order, then the keyring package.
5. `keyring` holds exactly one `<name>-keyring_<version>_all.deb` (`build-keyring`). It is
   published with the packages, the `.list` uses it as `signed-by`, and the landing page installs
   it first. A copy of the same version in `history` is kept instead of the fresh build. A caller
   package named `<name>-keyring` is refused, `.deb` and `.rpm` alike. A pin is required.
6. The files to sign are listed in `<out>.to-sign`, beside the site, and never published. It is
   empty for an unsigned site.

Outputs: `site-path`, `to-sign` (the list's path) and `signed` (whether the layout is signed; the
signatures come from `seal-site`). It fails when `out` or the list exists, when the inputs are
invalid, or when a tool is missing in host mode.

## seal-site

`uses: ziptie-soft/pkg-pages/seal-site@<sha>` (`lib/site-seal.sh`; Debian image, `gpg` only).

It is the one step of a site build that holds the key. It imports the key, failing closed against
`public-key` ([signing.md](signing.md#fail-closed-matrix)), and signs the files of the `to-sign`
list: `deb/dists/<suite>/Release` (to `InRelease` and `Release.gpg`),
`rpm/<arch>/repodata/repomd.xml` (to `repomd.xml.asc`) and `pkg-pages.tsv` (to
`pkg-pages.tsv.asc`). Each signature is verified against the pin after it is made.

It refuses the whole list, before the first signature, for a path of any other form, a symbolic
link (the file or a directory above it), a file that isn't regular and a file over 16 MiB. It
writes only the signature files. With no pin and no key it changes nothing, notices it and outputs
`signed=false`; a pin without a key, or a key without a pin, is an error. Outputs: `signed`,
`fingerprint`.

## check-site

`uses: ziptie-soft/pkg-pages/check-site@<sha>` (`lib/site-check.sh`; Debian image).

It checks the site as a client will see it, and needs no secret: the required files exist, each
`deb-architectures` index lists `version`, and `pkg-pages.tsv` agrees with the package files (the
header, every listed path with its SHA-256, and every `.deb` and `.rpm` listed). With a pin that
exists, the site must be signed: `<name>.asc` is the pin, byte for byte, and `InRelease`,
`Release.gpg`, every `repomd.xml.asc` and `pkg-pages.tsv.asc` verify against it. With no pin, the
site must be unsigned.

With `upload: 'true'` (the default), it then runs `actions/upload-pages-artifact` on `site` and
outputs `artifact-id`. It fails on the first problem it finds; nothing is uploaded then.

```yaml
- uses: ziptie-soft/pkg-pages/build-site@<sha> # vX.Y.Z
  id: build
  with: { packages: dist, tag: v1.2.3, version: 1.2.3 }
- uses: ziptie-soft/pkg-pages/seal-site@<sha> # vX.Y.Z
  with:
    site: site
    to-sign: ${{ steps.build.outputs.to-sign }}
    signing-key: ${{ secrets.REPO_SIGNING_KEY }}
- uses: ziptie-soft/pkg-pages/check-site@<sha> # vX.Y.Z
  with: { site: site, version: 1.2.3 }
```

In a real workflow `seal-site` runs in a job with the key and the others in jobs without one; the
site passes between them as an artifact.

## assemble-site

`uses: ziptie-soft/pkg-pages/assemble-site@<sha>` (`lib/site-assemble.sh`; runs on the runner and
needs GNU tar and GNU find, as `ubuntu-24.04` has).

It makes one Pages site from a project's main site and the repositories: the main site at the
root, `site` under `<pages-path>/`. Build `site` with the same `pages-path`, so that its URLs point
there. It needs no secret.

`main-site` is the directory `actions/download-artifact` put the main site's Pages artifact in. It
must hold exactly one entry, the regular file `artifact.tar`: an uncompressed tar (ustar or GNU
format, as `upload-pages-artifact` makes it) of at most 1 GiB. `out`, `site` and `main-site` may
not be the same directory or contain one another, and `out` must not exist.

1. `out` is created, and `artifact.tar` is extracted into it with GNU tar (`-k`,
   `--no-same-owner`, `--no-same-permissions`, never `-P`), from standard input so that it can't
   decompress, and with `TAR_OPTIONS` unset. Any tar error is a refusal: a member with `..`, a
   member through a symbolic link, a duplicate member. A leading `/` is stripped, so such a member
   lands inside `out`.
2. The extracted tree is checked, not the archive's names. It may hold only directories and
   regular files with one link: no symbolic or hard links, devices, FIFOs or sockets. Each must be
   readable by its owner (a directory also searchable; a read-only one is fine). It may hold at
   most 100,000 entries and 1 GiB, counted by apparent size, so a sparse file counts in full.
3. The main site may have nothing at `<pages-path>` or under it. Creating `<pages-path>`'s
   directories must succeed: a file where one goes fails, and so does a read-only directory on the
   way, for a runner user that isn't root.
4. The main site's `index.html` must be a non-empty file.
5. `site` must pass the same type, mode and count checks. It is copied to `<out>/<pages-path>/`,
   dotfiles included, and its `index.html` must be non-empty. The whole of `out` must still be
   within 1 GiB.

If the assembly fails after it created `out`, `out` is removed; an `out` that existed before is
never touched. Nothing is uploaded after a failure. With `upload: 'true'` (the default), it then
runs `actions/upload-pages-artifact` on the `out` it assembled, with `include-hidden-files:
'true'`, so `.nojekyll` and `.well-known/` are kept, and outputs `artifact-id`. An empty `out` or
`upload` means the default, for the assembly and the upload alike. An artifact name can't be
reused within a run: add `${{ github.run_attempt }}` to `artifact-name` if a re-run may upload
again.

```yaml
- uses: actions/download-artifact@<sha> # vX
  with:
    artifact-ids: ${{ needs.docs.outputs.artifact-id }}
    path: main-site
- uses: ziptie-soft/pkg-pages/assemble-site@<sha> # vX.Y.Z
  id: assemble
  with:
    site: site
    main-site: main-site
    pages-path: packages
    artifact-name: pages-${{ github.run_attempt }}
```

## sign-rpm

`uses: ziptie-soft/pkg-pages/sign-rpm@<sha>` (`lib/linux-signing.sh sign-rpm`; Fedora image).

It imports the key, failing closed against `public-key`, then signs each file in place with
`rpmsign --addsign`. A file that already verifies is left as it is, and a foreign signature is
replaced. Afterwards it checks every file as `check-rpm` does. With no pin and no key, it
changes nothing and outputs `signed=false`.

**Earlier releases** (`history` and `history-map`, from [`fetch-history`](#fetch-history)): the
history's `.rpm` files follow the current subkey, so a subkey that was revoked or has expired
doesn't leave old packages that clients refuse. After this release's files (`packages` may be
empty when `history` is set), every `.rpm` in `history` that a held subkey did not sign is signed
again in place, but only when its bytes are proven:

- a `site` file was checked by `fetch-history` against the live site's signed manifest, so
  whoever signed it, the bytes are the ones published;
- a `release` file (from `from: releases`) must verify against the pin. One that doesn't is
  unproven: an error, unless `resign-history: 'true'`, which signs it again with a warning. That
  is a one-run bootstrap tool (a site that predates signing, or a lost site), never a default.

Files a held subkey signed stay byte-identical. Every `.rpm` under `history` must be in the map
and match its SHA-256, or it fails. The map is rewritten with the new SHA-256 values, and its path
is the `history-map` output, for `build-site`. With no pin and no key, nothing is changed.

It doesn't upload anything; the caller re-uploads the signed files:

```yaml
sign-linux:
  needs: build
  runs-on: ubuntu-24.04
  environment: linux-signing
  permissions:
    contents: read
  steps:
    - uses: actions/checkout@<sha> # vX
      with: { persist-credentials: false }
    - uses: actions/download-artifact@<sha> # vX
      with: { pattern: pkg-rpm-*, path: dist }
    - id: sign
      uses: ziptie-soft/pkg-pages/sign-rpm@<sha> # vX.Y.Z
      with:
        packages: dist/*/*.rpm
        signing-key: ${{ secrets.REPO_SIGNING_KEY }}
    - if: ${{ steps.sign.outputs.signed == 'true' }}
      uses: actions/upload-artifact@<sha> # vX
      with: { name: pkg-rpm-signed, path: dist/*/*.rpm }
```

## check-rpm

`uses: ziptie-soft/pkg-pages/check-rpm@<sha>` (`lib/linux-signing.sh check-rpm`; Fedora image).

It runs `rpmkeys --import` of the pin without its revoked or expired subkeys (the key dnf gets
through `gpgkey=`; rpm before 4.20 can't import a revoked subkey) into a temporary database, then
`rpmkeys --define '_pkgverify_level signature' --checksig` on each file. Without the signature
level, unsigned files would pass on their digests. It needs no secret. When the pin is absent,
it passes with a notice if `allow-unsigned` is `'true'` and fails otherwise.

## fetch-history

`uses: ziptie-soft/pkg-pages/fetch-history@<sha>` (`lib/fetch-history.sh`; runs on the runner).

`from` says where earlier releases' files come from: the live site (the default) or the GitHub
releases. In both modes the GitHub releases decide which releases are kept, unless `tags` lists
them.

**`from: releases`** lists the newest non-draft releases with `gh release list`
(non-prerelease unless `include-prereleases`), skips `exclude-tag` and takes the first `keep`.
Then `gh release download` fetches their assets matching `patterns` into `dir`. Existing files are
kept: an asset identical to a file of that name is skipped, and one that differs is stored as
`<tag>_<name>` (characters of the tag other than `A-Za-z0-9._-` become `_`), so no release's
packages are dropped. A release without matching assets is skipped with a notice. Any other
failure is an error, because a silently shorter history would remove versions from the site. It
needs `contents: read` on `repository`. The assets are republished as the releases hold them, so
whoever can publish or edit a release can add packages to the signed site
([design.md](design.md#security-model)).

**`from: site`** (the default) takes the files from the live site, and needs `curl`, `gpgv`, `gpg`
and `sha256sum` on the runner (and `gh`, unless `tags` is set).

1. `url` defaults to `build-repo`'s `base-url` default, `pages-path` included (an explicit `url`
   is used as given); `name` to the repository name; and
   `public-key` to `build-repo`'s, `packaging/signing/repo.asc`: pass the same pin you build with,
   or set `from: releases`.
2. It downloads `<url>/pkg-pages.tsv` and its `.asc`. With a pin that exists, the manifest must
   carry a valid signature of the pin's key and name that key in its header. An expired subkey is
   accepted, because expiry is not a compromise; a revoked one is not. Without a pin, the site
   must not be signed.
3. The header must name the site and the pin's key (`-` without a pin). Every other line is a
   `release` or `keyring` line with a SHA-256 and a path of the form the build writes
   (`deb/pool/...` or `rpm/<arch>/...`, no `..`), and every line is checked, selected or not,
   because the signature covers the whole file.
4. The files of the selected tags, and the newest `<name>-keyring` package, are downloaded once
   each, checked against their SHA-256 and copied to `dir/<path>`. A selected tag the manifest
   lacks is skipped with a notice.
5. `curl` retries a transient error three times: the one exception to "nothing is retried".

Site mode fails when the site has no `pkg-pages.tsv` (a site built before the manifest: run once
with `from: releases`, and `resign-history: 'true'` in `build-repo` if its `.rpm` files are
unsigned), when the pin exists but the site has no signature, and when the site is
signed but no pin exists. With `keep: 0` it fetches nothing.

`map` is where the history map is written, one line per file in `dir`: the tag, the SHA-256, the
path relative to `dir`, and `site` or `release` (`-` as the tag for the keyring package). It
defaults to `<dir>.map.tsv`, beside `dir` and never in it. `build-repo` and `build-site` find each
file's release tag in it, and `sign-rpm` reads which files are proven. Outputs: `tags` and `map`.
Pass `dir` and `map` on as `build-repo`'s `history` and `history-map`.

`build-repo` signs earlier `.rpm` files again with the current subkey, so those differ from their
release-page copies by the signature. One from a release that doesn't verify against the pin is
refused, unless `resign-history` is `'true'`.

## install-test

`uses: ziptie-soft/pkg-pages/install-test@<sha>` (`lib/install-test.sh`; the distro's image).

It runs `docker run --rm` on the distribution image: `fedora`, `debian` and `ubuntu` map to
`images.env`, and any other image must be pinned by digest. The packages are copied inside the
container, because APT's `_apt` user can't read some mounts. An `.rpm` is checked against the
pin first, when the pin exists. Then it runs `dnf install -y` or `apt-get install -y` on the
files, and `smoke` with `sh -eu -c`. The smoke command reaches the container through the
environment, not the command line. The architecture is the runner's, so run an `aarch64` test
on an arm runner.

## package-rust

`uses: ziptie-soft/pkg-pages/package-rust@<sha>` (`lib/package-rust.sh`; runs on the runner).

It builds a crate's `.deb` and `.rpm` with cargo-deb and cargo-generate-rpm, and checks their
versions against the crate. See [building.md](building.md). Its output paths are relative to
`working-directory`.

## publish (reusable workflow)

`uses: ziptie-soft/pkg-pages/.github/workflows/publish.yml@<sha>`: every step above, as eight jobs
([design.md#jobs-of-the-reusable-workflow](design.md#jobs-of-the-reusable-workflow)). The key
exists in `sign` and `seal` only, and the job that parses the packages (`build`) has none.

1. **prepare**: checks the inputs and checks out only `public-key`. It keeps the `.deb`, `.rpm` and
   Nix files of `deb-artifacts`, `rpm-artifacts` and `nix-artifacts` (build artifacts may also hold
   tarballs or checksums) and builds the keyring package (`build-keyring`; signed sites only, unless
   `keyring-package` is false). It uploads them as `<artifact-prefix>-deb`, `-rpm-unsigned`,
   `-keyring`, `-nix` and `-public-key`.
2. **history**: `fetch-history` with `from: history-from`, `keep-releases`, `history-patterns` and
   `exclude-tag: tag`. `history-from: site` (the default) takes earlier releases from the live site
   (`history-url`, else `base-url`, else this repository's Pages URL with `/<pages-path>`) and
   checks them against its signed `pkg-pages.tsv`; `releases` takes the assets of the GitHub
   releases. It uploads `<artifact-prefix>-history` (the files and their map), unless nothing was
   fetched.
3. **sign** (in `signing-environment`): signs this release's `.rpm` files, and every earlier
   release's `.rpm` that the current subkey didn't sign, when its bytes are proven by the manifest
   or verify against the pin. An unproven one fails unless `resign-history` is true. It uploads
   `<artifact-prefix>-rpm` and `-history-resigned`. It checks out nothing.
4. **verify** (a matrix from `install-tests`): `install-test` on each distribution, with `smoke`.
   `kind` defaults to `rpm` for `fedora` and `deb` otherwise, and `arch: aarch64` runs on
   `ubuntu-24.04-arm`. A `.deb` test also installs the keyring package. Each test installs only
   the packages for its own architecture. This job runs the caller's `smoke` command, so it holds
   no secret and checks out nothing. `install-tests: '[]'` skips the job.
5. **build**: `build-site` over every package, the history (with the re-signed `.rpm` files laid
   over it) and the keyring package. It has no key. It uploads `<artifact-prefix>-site-unsealed`
   and `-to-sign`: the list of metadata files to sign and those text files only. The `footer` input
   controls the small pkg-pages footer (default true). `packslip` opts in to the install card for
   `github.com/<caller repository>`; `packslip-pin` optionally pins its signer. Optional
   `nix-artifacts` are this run's prebuilt archives; `nix-archives` maps systems to file names,
   `nix-binaries` names the binaries within them, and `nix-url-base` overrides the default release
   download URL.
6. **seal** (in `signing-environment`): `seal-site` signs `Release`, `repomd.xml` and
   `pkg-pages.tsv`, and uploads `<artifact-prefix>-signatures`. It always runs: with no pin and no
   key it signs nothing, and a pin without a key (or a key without a pin) fails.
7. **check**: puts the signatures on the site and runs `check-site` against the pin. It uploads
   `<artifact-prefix>-site`. With `pages-path` and `main-site-artifact-id` it also runs
   `assemble-site` ([below](#a-main-site-at-the-root-pages-path)).
8. **deploy** (in `pages-environment`), when `deploy` is true: skips a re-run of an older release
   (`skip-if-newer`, comparing `tag` with the newest published release, `sort -V`). Keep every
   release tag in one scheme: `sort -V` puts `v1.0` above `2.0`, so a tag of another scheme can
   stop every later deploy. Merges
   `extra-artifact-ids` into the site root, refusing to overwrite a site file, and deploys. With
   `pages-path` it deploys the assembled site instead.

Artifacts move between the jobs by ID, so an artifact of the caller's with the same name can't
replace them. An empty `signing-environment` runs `sign` and `seal` without an environment.
Without one, `signing-key` resolves only from a repository secret, so keep the key in an
environment; one with required reviewers asks for approval in both jobs. `ref` picks the commit
that `public-key` is read from: the released tag, say, when the calling run's commit is not the
release.

`tag` must contain only letters, digits and `. _ + / -`. `keyring-package` (default true) adds the
`<name>-keyring` `.deb` and makes `deb/<name>.list` use it as the APT key; `false` opts out.
`resign-history` (default false) is for the one-run bootstraps of
[upgrading.md](upgrading.md) and [signing.md](signing.md#bootstrapping).

The calling job grants the maximum permissions ([C4](design.md#c4-permissions-only-go-down)). It
must grant all three, even with `deploy: false`, because GitHub checks every job's permissions
when the run starts:

```yaml
permissions:
  contents: read     # checkout, fetch-history, skip-if-newer
  pages: write       # deploy
  id-token: write    # deploy
```

It takes one secret, `signing-key`, which the caller maps from whatever its own secret is called
([C1](design.md#c1-environment-secrets-in-a-reusable-workflow)):

```yaml
secrets:
  signing-key: ${{ secrets.REPO_SIGNING_KEY }}
```

A full call:

```yaml
packages:
  needs: [release, build]
  if: ${{ needs.release.outputs.released == 'true' }}
  permissions:
    contents: read
    pages: write
    id-token: write
  uses: ziptie-soft/pkg-pages/.github/workflows/publish.yml@<sha> # vX.Y.Z
  with:
    version: ${{ needs.release.outputs.version }}
    tag: ${{ needs.release.outputs.tag_name }}
    ref: ${{ needs.release.outputs.tag_name }}
    deb-artifacts: release-linux-deb-*
    rpm-artifacts: release-linux-rpm-*
    deb-architectures: amd64 arm64
    rpm-architectures: x86_64 aarch64
    description: What these packages are, in one line
    footer: true
    packslip: false # opt in to commands for github.com/<this repository>
    packslip-pin: '' # optional ps1_ signer pin
    install-tests: >-
      [{"distro":"fedora","arch":"x86_64"},{"distro":"debian","arch":"x86_64"},
       {"distro":"ubuntu","arch":"x86_64"},{"distro":"fedora","arch":"aarch64"},
       {"distro":"debian","arch":"aarch64"}]
    smoke: mytool --version
    history-from: site # releases: only for the one-run bootstrap (docs/upgrading.md)
    keyring-package: true
  secrets:
    signing-key: ${{ secrets.REPO_SIGNING_KEY }}
```

- Attach the `.rpm` files from `signed-rpm-artifact-id` to your GitHub release, not the build's
  unsigned copies, so the release page and the DNF repository serve the same bytes.
- Outputs: `signed`, `fingerprint`, `signed-rpm-artifact-id`, `deb-artifact-id`,
  `keyring-artifact-id` (empty when unsigned or `keyring-package` is false), `site-artifact-id`,
  `pages-artifact-id` (empty without `pages-path` and `main-site-artifact-id`) and `page-url`.
- `deploy: false` only builds and uploads the site (`site-artifact-id`), for a caller that
  deploys later, after its own post-publish checks say.
- Calling it twice in one run needs a different `artifact-prefix` for each call.

### A main site at the root: `pages-path`

`pages-path` (default empty) puts the repositories under `<pages-path>/` of the Pages site, such
as `packages` or `downloads/linux`, and `main-site-artifact-id` puts the project's main site at the
root. That ID is of an `actions/upload-pages-artifact` artifact of the calling run. The recipe is
in [recipes.md](recipes.md#a-project-site-that-owns-the-root).

- **URLs.** `build` and `history` get `pages-path`: the default `base-url` and history URL end in
  `/<pages-path>`, and an explicit `base-url` must end in `/<pages-path>`. An explicit
  `history-url` is used as given.
- **Assembly.** `check` downloads the main site by ID and runs `assemble-site` on it and on the
  checked site ([assemble-site](#assemble-site)). `deploy` deploys the result, with
  `skip-if-newer`, its concurrency group, `pages-environment` and permissions unchanged.
- **Ownership.** The repositories own `<pages-path>/`, the main site everything else. A main site
  with anything at or under `<pages-path>`, or a file where one of its directories goes, fails the
  run.
- **Dotfiles.** The repositories keep `.nojekyll`. The main site keeps its dotfiles
  (`.well-known/`) only if its artifact was uploaded with `include-hidden-files: true`.
- **Artifacts.** `check` uploads `<artifact-prefix>-site-<attempt>` (`site-artifact-id`) and
  `<artifact-prefix>-site-assembled-<attempt>` (`pages-artifact-id`), with `retention-days`.
- **Re-runs.** "Re-run failed jobs" reuses an earlier attempt's artifacts by ID while they are
  kept. "Re-run all jobs" is safe with `pages-path`: the plain artifacts keep their fixed names
  and are replaced (`overwrite: true`), and every Pages artifact, which `upload-pages-artifact`
  can't replace, has the attempt in its name. Name the main site's artifact with the attempt too,
  and keep it at least `retention-days`. Without `pages-path`, the Pages artifact
  `<artifact-prefix>-site` keeps its fixed name, as before.

| `pages-path` | `deploy` | `main-site-artifact-id` | Result |
|---|---|---|---|
| empty | any | empty | as before; `pages-artifact-id` is empty |
| empty | any | set | prepare fails |
| set | `true` | empty | prepare fails: the deploy would replace the main site |
| set | any | any, with `extra-artifact-ids` | prepare fails: put those files in the main site |
| set | `true` | set | check assembles, deploy deploys the assembled site |
| set | `false` | set | check assembles; deploy `pages-artifact-id` yourself |
| set | `false` | empty | nothing is assembled; `site-artifact-id` has the sub-path URLs, for a caller that nests it |

Every deploy replaces the whole Pages site. With `pages-path`, no other workflow may deploy Pages:
a docs-only deploy deletes the repositories.

## Versioning

From v1.0.0 every part follows semantic versioning: renaming or removing an input or
output, changing a default, or changing the published layout is a major version
([releasing.md](releasing.md)). This covers `publish.yml` too.
