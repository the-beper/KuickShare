# Contributing

KuickShare targets KDE Plasma 6: the AppImage and the Flatpak any distribution, the tarball distributions with Qt 6.11 and KDE Frameworks 6. Issues and pull requests are welcome; for anything larger than a small fix, open an issue first to agree on the approach.

## Repository layout

| Path | Content |
|---|---|
| `Cargo.toml`, `Cargo.lock` | Rust project (root) |
| `REUSE.toml`, `LICENSES/` | The copyright and license of every file, and the text of each license ([Code style](#code-style)) |
| `src/core/` | Daemon `kuickshared`: Quick Share protocol (uses [`third_party/rqs_lib`](THIRD_PARTY.md#changes-to-rqs_lib), a modified copy of rquickshare), settings, D-Bus API (with its introspection XML, `io.github.the_beper.KuickShare1.xml`, and the keys of its signal payloads, `dbus-payloads.txt`). Its unit tests sit next to the code |
| `src/shell/` | C++ and QML app `kuickshare` (Qt 6, KF6, Kirigami), with its CMake project |
| `tests/core/` | Rust integration tests; they start the daemon on a private D-Bus |
| `tests/shell/` | Qt tests: `CoreBridge` against a fake core on a private D-Bus, transfer model, Dolphin menu entry, `Exec` quoting, Flatpak and AppImage launcher paths, first-launch integration |
| `tests/ci/` | Python tests of the CI tooling (`unittest`, no dependencies), run by the `lint` job: the job selection of `build/ci/changes.sh`, the links of the Markdown files, the rules of `release.yml`, the signing-environment check, that the cppcheck ids switched off in `build/check.sh` match the table of [Code style](#code-style), that `REUSE.toml` gives crQuickShare's license to exactly the `src/` files of the crQuickShare rows of [THIRD_PARTY.md](THIRD_PARTY.md), that no other tracked file carries a tag reuse would read, that `build/license-files.txt` names existing files with distinct names, how `build/crate_licenses.py` picks each crate's license and files, how `build/appimage/bundled_licenses.py` reads pacman's license fields and traces the AppImage's files, which ICU data items `build/appimage/shrink_icu_data.py` keeps, and that the D-Bus members the shell names are in the core's introspection XML, the payload keys the shell reads are in `src/core/dbus-payloads.txt`, and the two payload tables of `docs/dbus-api.md` list exactly the keys and types of that file |
| `data/` | Files installed on the host: `.desktop`, metainfo, icons, notification definitions, Dolphin service menu |
| `build/` | Build container (`build-env.sh`, `Containerfile`), all checks (`check.sh`), the license files every package carries (`license-files.txt`, with the crates' notices from `crate_licenses.py`; for the AppImage, also the notices of what it bundles, `appimage/bundled_licenses.py`), documentation screenshots (`screenshots.sh`, `screenshots/`: image and nested-KWin run), AppImage (`build-appimage.sh`, `appimage/`: Arch image, hook, test), tarball with its installer (`build-host-payload.sh`, `build-tarball.sh`, `appimage/install.sh`, `test-tarball.sh`) and Flatpak (`flatpak/`: manifest, build, test and repository scripts) |
| `scripts/` | Developer tools: hand tests with a RAM sandbox (`testing/`) and documentation screenshots (`screenshots/`) |
| `po/` | Translation catalogs |
| `docs/` | User and design documentation |
| `dist/` | Generated, not in git: the AppImage and its `.zsync`, the tarball, the Flatpak bundle and repository, and `tmp/` (CMake builds, staging) |

## Build

Dependencies live in a podman image defined by [`build/Containerfile`](build/Containerfile), so nothing is installed on the host. `build/build-env.sh` runs a command inside it (building the image on first use). Rust comes from rustup at the version pinned in [`rust-toolchain.toml`](rust-toolchain.toml): `build-env.sh` keeps rustup and the toolchain in the Podman volumes `kuickshare-rustup` and `kuickshare-cargo` (with the cargo registry), filled on first use. To start over: `podman volume rm kuickshare-rustup kuickshare-cargo`. A rustup on the host, for an editor, installs the same pinned toolchain the first time it runs in the checkout.

```sh
build/build-env.sh cargo build
build/build-env.sh sh -c 'cmake -S src/shell -B dist/tmp/cmake-dev -G Ninja && cmake --build dist/tmp/cmake-dev'
build/build-appimage.sh    # dist/KuickShare-x86_64.AppImage and .zsync (Fedora and Arch images; first run is long)
build/appimage/test-appimage.sh dist/KuickShare-x86_64.AppImage
build/build-tarball.sh && build/test-tarball.sh dist/KuickShare-x86_64.tar.gz
build/flatpak/build-flatpak.sh && build/flatpak/test-flatpak.sh dist/KuickShare-x86_64.flatpak
```

The Flatpak build runs in its own container image (`build/flatpak/Containerfile`), started by the scripts with rootless podman (they refuse a rootful one) and `--security-opt unmask=ALL --cap-add SYS_ADMIN --cap-add NET_ADMIN` (bwrap mounts its own `/proc` and creates namespaces; the capabilities hold inside the container's user namespace only); there is no `--privileged`. CI and the release job run the same scripts on the plain runner, not in a job container (that would be a rootful, privileged one). The KDE runtime, about 2 GB, and the build cache are kept in the podman volume `kuickshare-flatpak`; `podman volume rm kuickshare-flatpak` removes them. Nothing is installed on the host.

## Run from the build tree

```sh
dist/tmp/cmake-dev/kuickshare [files...]
```

`--background` starts hidden in the tray and `--page send|transfers|settings|help` opens a page (see `--help`). The binary starts the daemon it finds next to it (`dist/tmp/cmake-dev/kuickshared` links to `target/debug/kuickshared`).

The app also needs a few files from `data/` on the host:

| File | Destination |
|---|---|
| `kuickshare.notifyrc` | `~/.local/share/knotifications6/` |
| icons | `~/.local/share/icons/hicolor/` |
| `io.github.the_beper.KuickShare.desktop` | `~/.local/share/applications/`, with `Exec` pointing at the built binary |
| `kuickshare-send.desktop` (executable) | `~/.local/share/kio/servicemenus/`, with `Exec` pointing at the built binary |

## Checks

One script runs every automated check, locally and in CI: [`build/check.sh`](build/check.sh). Run it before opening a pull request.

```sh
build/build-env.sh build/check.sh [all|gates|build]
```

`gates` needs no build and no Rust; `build` is the build and the tests; `all` (the default) runs the gates first, so a mistake in the metainfo or the catalogs fails before the build starts. Any other argument prints the usage and exits 2.

| Phase | Step | Command |
|---|---|---|
| gates | C++ format | `clang-format --dry-run -Werror` on the `.cpp` and `.h` files of `src/shell` and `tests/shell` ([Code style](#code-style)) |
| gates | cppcheck | one `cppcheck --enable=style` run on `src/shell` and `tests/shell`, where any finding fails ([Code style](#code-style)) |
| gates | REUSE | `reuse lint`: every tracked file has a copyright and a license through `REUSE.toml`, and each license used has its text in `LICENSES/`, with no unused text |
| gates | Data | `xmllint` on the metainfo, `appstreamcli validate --pedantic --no-net` (a pedantic note fails the check, except the capital letters of the app id, which cannot change), `desktop-file-validate` on the app's `.desktop`, a structural check of the Dolphin service menu `kuickshare-send.desktop` (`desktop-file-validate` rejects its `Type=Service`) |
| gates | Catalogs | template and catalogs in step, no pending or fuzzy entry, `msgfmt -c` on every catalog ([Translations](#translations)) |
| gates | Flatpak pins | the SDK and runtime pinned in `build/flatpak/build-flatpak.sh` are the runtime version of the manifest, and every pinned commit, three per arch, is a full id; no workflow passes `rustup-init` a `--default-toolchain` other than `none`, so rustup installs the toolchain of `rust-toolchain.toml`, and there is no legacy `rust-toolchain` file; `release.yml` names each of the three build images by `@sha256:` digest, never by tag alone |
| build | Format | `cargo fmt --check`, also in `third_party/rqs_lib` |
| build | Lint | `cargo clippy --locked --all-targets --all-features -- -D warnings` |
| build | Rust tests | `cargo test --locked --all-features` (needs `dbus-daemon`), and `cargo test -p rqs_lib` for the vendored library, which is not a workspace member. Both are compiled first, then run under `timeout` (300 s each; a run that overruns is named in the output) |
| build | Crate licenses | `python3 build/crate_licenses.py --check` (after `cargo fetch --locked`): `third_party/LICENSE-crates.txt` (the notices of the linked crates, shipped in every package) matches `Cargo.lock`. After a change to `Cargo.lock`, a Dependabot pull request included, regenerate it with `build/build-env.sh sh -c 'cargo fetch --locked && python3 build/crate_licenses.py'` and commit it |
| build | Shell | CMake build with `-DBUILD_TESTING=ON` into `dist/tmp/cmake-dev` (the Qt tests are built only then; the AppImage, tarball and Flatpak builds pass `-DBUILD_TESTING=OFF`), `ctest --timeout 60` |
| build | qmllint | every `src/shell/qml/*.qml` must be listed in `src/shell/CMakeLists.txt`, then the `kuickshare_qmllint` target; `src/shell/.qmllint.ini` makes any warning fail it |

CI ([`ci.yml`](.github/workflows/ci.yml)) runs the same script as two jobs side by side, `gates` (`build/check.sh gates`, no Rust) and `check` (`build/check.sh build`), in the image built from [`build/Containerfile`](build/Containerfile) and published to `ghcr.io` by [`images.yml`](.github/workflows/images.yml) (which also publishes the Flatpak and the AppImage Arch images; the AppImage and tarball jobs run in parallel and cache the Rust build); a pull request that changes a Containerfile is checked with the previous image until it is merged. A separate job runs `cargo deny check` ([`deny.toml`](deny.toml): advisories, licenses, sources), and a `lint` job runs `shellcheck -x` on the `*.sh` and `*.hook` files of `build/`, `scripts/` and `po/` (it follows sourced files, so a `# shellcheck source=` directive gives the path from the repository root), the Python tests (`python3 -m unittest` on `tests/ci/` and on `scripts/test_*.py`), `build/release/simulate.sh` and `build/release/version-bump-test.sh`, and checks the workflows with `actionlint` and `zizmor --offline`, whose policy in [`.github/zizmor.yml`](.github/zizmor.yml) requires every `uses:` to be pinned to a full commit hash (also zizmor's default today). Run them locally from the repository root, where the `source=` paths resolve: `find build scripts po \( -name '*.sh' -o -name '*.hook' \) -print0 | xargs -0 shellcheck -x --severity=warning` and `python3 -m unittest discover -s tests/ci`. Dependabot proposes Cargo and action updates weekly, waits 7 days after a release before proposing it, keeps at most 3 action and 5 Cargo pull requests open, groups all action updates in one pull request and the patch updates of Cargo in another (a minor or major Cargo update is its own pull request).

CI runs on pull requests, on pushes to `main`, on manual runs and every Monday on `main` (a scheduled run is only `cargo deny`, for new advisories); a tag does not run it again. The `changes` job ([`build/ci/changes.sh`](build/ci/changes.sh)) skips what a pull request cannot affect: nothing but documentation runs only `lint`, and the AppImage, tarball and Flatpak jobs run only when the build scripts, workflows, `Cargo.*`, the shell's `CMakeLists.txt` or QML, `data/` or `po/LINGUAS` change; pushes to `main` and manual runs run everything, and a scheduled run runs only `deny` (`lint` and the rest are skipped on purpose). The final `required` job is green only when every job that had to run succeeded, so it is the one check to require.

### Hand tests with a phone (Wi-Fi upgrade and Bluetooth)

The feature needs a real adapter and phone and cannot run in CI. Build with `build/build-env.sh cargo build` and the GUI as above, then run the programs on the host:

- Receiving needs the `dnsmasq` package on the host: NetworkManager runs it to give the phone an address on the hotspot. Neither direction needs privileges.
- Write the daemon log to a file: `RUST_LOG=info,rqs_lib::hdl::ble_receiver=debug,rqs_lib::upgrade=debug target/debug/kuickshared > kuickshared.log 2>&1` (it logs to stdout), and capture Bluetooth with `sudo btmon -w capture.btsnoop`.
- The phone's side is in `adb logcat -s NearbyConnections NearbyMediums NearbySharing WifiP2pService` (USB debugging on).
- Individual steps have `#[ignore]` tests. Run `cargo test -p rqs_lib --no-run` (inside the container; the printed path is the test binary) and execute that binary on the host with `--ignored --nocapture <name>`.
- Quick Share must show the Receive screen on the phone. A Samsung phone may advertise only in short bursts.
- Scripts in `scripts/testing/` (settings, history and received files of the daemon and the shell stay in RAM under `/dev/shm`, deleted when the test ends; the host is not touched, but Bluetooth, Wi-Fi and NetworkManager are real):

| Script | Use |
|---|---|
| `run.sh` | Quick run: builds the daemon and the shell (incremental; `KUICKSHARE_NO_BUILD=1` skips it), then starts them, no sudo, no captures, with a synthetic transfer history (`demo-history.py`, `NO_DEMO=1` for an empty one) |
| `test-wifi.sh` | Desktop hand test with `btmon`, journal, `adb logcat` and NAT captures in `dist/logs/<timestamp>/` |
| `test-laptop.sh` | Same test on a laptop over ssh; copy it next to the binaries, state goes to `./state` |
| `sandbox.sh` | The RAM home, sourced by the others |

Quit any installed KuickShare first: the scripts need the session bus name.

| Test | What it does |
|---|---|
| `probe_nearby_phones` | Runs one Bluetooth LE scan window and prints what it sees |
| `send_small_file_to_phone` | Sends a small file over L2CAP (or GATT with `KS_TRANSPORT=gatt`) |
| `observe_upgrade_offer` | Sends a larger file and prints the phone's Wi-Fi upgrade offer, then declines it and stays on Bluetooth |
| `send_through_rqs_api` | Same through the public `RQS` API, without the app |
| `gatt_connection_confirm` | Checks the GATT connection to the phone |

| Variable | Used by | Meaning |
|---|---|---|
| `KS_ENDPOINT` | all but `probe_nearby_phones` | 4 character endpoint id of the phone to use |
| `KS_TRANSPORT` | `send_small_file_to_phone` | `gatt` sends over GATT even if the phone advertises a PSM |
| `KS_FILE` | `send_small_file_to_phone` | File to send instead of 8 KB of text |
| `KS_SIZE_KB` | `observe_upgrade_offer`, `send_through_rqs_api` | Size of the temporary file (default 3072) |

## Code style

- Rust: `rustfmt` defaults, Clippy clean, `Result` with context instead of `unwrap()` outside tests.
- C++: [`.clang-format`](.clang-format); format what you changed with `build/build-env.sh clang-format -i <files>` before committing. `.git-blame-ignore-revs` lists the one-time reformat commit; GitHub's blame skips it, and `git config blame.ignoreRevsFile .git-blame-ignore-revs` makes a local `git blame` skip it too.
- QML: match the surrounding code.
- D-Bus interface: `src/core/io.github.the_beper.KuickShare1.xml` must match the daemon; a test compares them. After changing a method, property or signal, rewrite it with `build/build-env.sh env KUICKSHARE_UPDATE_DBUS_XML=1 cargo test --test dbus_api the_interface_matches_its_committed_xml` and commit it (the test says which file it wrote; review it with `git diff`). `tests/ci/test_shell_dbus_contract.py` checks the shell's calls against the same file. `src/core/dbus-payloads.txt` lists the keys and types of the `a{sv}` of `TransferUpdated` and `DeviceFound`, and a test compares it with what the daemon builds: rewrite it with `build/build-env.sh env KUICKSHARE_UPDATE_PAYLOADS=1 cargo test --bin kuickshared the_payloads_match_their_committed_list`, and keep the two tables of `docs/dbus-api.md` equal to it (`tests/ci/test_shell_dbus_contract.py` checks them). A removed member or payload key, a changed signature, property type or payload type, or a narrowed property access is an incompatible change (major release, see [Making a release](#making-a-release)).
- Comments, docs and commit messages in English.
- Keep changes small and focused. Add a test for non-trivial logic.
- Update the docs in the same change as the code.
- A file copied or ported from another project gets an annotation in [`REUSE.toml`](REUSE.toml) with its copyright and license, and a row in [THIRD_PARTY.md](THIRD_PARTY.md). `reuse lint` cannot notice a missing annotation, because the `**` annotation already gives every file KuickShare's license. A new license's text goes in `LICENSES/` with `build/build-env.sh reuse download --all`.

cppcheck runs with `--enable=style`, which also covers the warning, performance and portability findings. A false positive gets an inline `// cppcheck-suppress <id> ; <reason>` on the line before it. Only these ids are switched off, for the whole tree or for `tests/`; a new one goes in this table and in `build/check.sh`, and [`test_cppcheck_gate.py`](tests/ci/test_cppcheck_gate.py) checks that the two match:

| Id | Where | Why it is off |
|---|---|---|
| `returnByReference` | everywhere | Qt's value getters return by value on purpose (implicit sharing) |
| `useStlAlgorithm` | everywhere | a plain loop reads as well as `std::find_if` or `std::any_of` |
| `shadowFunction` | everywhere | an argument or a local named like a member function (`direction` and `direction()`), as Qt names a setter's argument |
| `redundantAssignment` | `tests/` | a test sets a fake clock that the model reads through a captured reference; cppcheck does not see that read |

## Screenshots

`build/screenshots.sh` renders the images of `docs/screenshots/` (Breeze Light) and `docs/screenshots/dark/` (Breeze Dark) in a rootless podman container, in a nested KWin on a virtual output, so nothing opens on the host desktop and the result does not depend on its theme, fonts or other windows. It builds the shell in `dist/tmp/cmake-dev` (see [Build](#build)) and the image of [`build/screenshots/Containerfile`](build/screenshots/Containerfile) (the build image plus KWin, Breeze, spectacle and Mesa), then runs [`build/screenshots/shoot.sh`](build/screenshots/shoot.sh) twice in it. KWin composites with OpenGL, so the container gets the host GPU (`/dev/dri`) and the run fails without it.

The images come from the real shell running against a fake core, so they show made-up devices and never the data of the machine that takes them. [`scripts/screenshots/`](scripts/screenshots/) has the scripts the container runs:

| Script | Purpose |
|---|---|
| `all.sh` | Takes every screenshot that can be scripted |
| `shoot.sh <name> [options]` | Captures one window as `<name>.png` (`OUT` sets the folder, `WAIT` the seconds before the capture, `KUICKSHARE_THEME=dark` the dark colours) |
| `demo.sh [options]` | Opens the shell on its own private D-Bus bus, with settings in a temporary folder (`KUICKSHARE_THEME=light` or `dark`) |
| `fake_core.py` | The made-up devices, transfers and history; edit it to change what the screenshots show. It serves the interface from the committed introspection XML and stops at start if the XML declares a property it does not serve, or serves with another type |

The scripts also run on a host Plasma session, where they need `spectacle`, `dbus-daemon`, `gdbus` and Python with PyGObject: the window gets the decoration and fonts of that desktop, and spectacle captures the active window, so close the others first.

`pair.png` needs a click and is taken by hand, in the light theme only (Preferences, Pair a Device, then capture the dialog); it has no dark version.

## Translations

Texts in the shell are marked with `i18n()` (in QML `KI18n.i18n()` / `KI18n.i18np()`, with `import org.kde.ki18n`). After adding or changing any, regenerate the catalogs:

```sh
build/build-env.sh po/extract.sh
```

This rebuilds `po/kuickshare.pot` from the files in `po/POTFILES.in` and merges it into `po/<language>.po` for each code in `po/LINGUAS`. A new language is a new `po/<language>.po` plus its code in `po/LINGUAS`. The script stops if a file under `src/core` or `src/shell` has translatable strings but is not in `po/POTFILES.in`.

The `gates` phase of `build/check.sh` runs `po/extract.sh --check`, which extracts into a temporary directory, writes nothing under `po/` and fails if the extracted messages and those of `po/kuickshare.pot` or of a catalog differ (a missing or an extra message; the `#:` references are not compared). It also runs `python3 scripts/po.py status --strict`, which fails while any language has a pending or fuzzy entry: a pull request that adds a string stays red until the maintainer has pushed the translations to its branch.

The maintainer's Claude Code setup has a `translator` agent and an `/update-translations` skill that fill the new entries with `scripts/po.py` (see [Claude Code helpers](#claude-code-helpers)).

## Claude Code helpers

The maintainer's [Claude Code](https://claude.com/claude-code) setup is in `.claude/` (git-ignored) and in their global `~/.claude`, so none of it is in a clone and contributors can ignore it. Its translation tooling, `scripts/po.py`, is in the repository.

## Releases

### Making a release

1. Pick the version from the changes since the newest release tag `vX.Y.Z`. The largest bump that applies wins, so one new feature makes a minor release even if everything else is a fix.

   | Changes | Version |
   |---|---|
   | Fixes only: no new feature or setting, new text only where a fix needs it | patch, `X.Y.Z+1` |
   | At least one change a user notices: a feature, a setting, a package format, a changed behavior or default, a raised requirement (minimum Plasma or Qt) that drops no supported distribution, a D-Bus method, property or signal added | minor, `X.Y+1.0` |
   | Something a user must act on, or that breaks a client: a feature, package format or supported distribution dropped, settings or history not migrated, an incompatible change to the D-Bus interface `io.github.the_beper.KuickShare1` ([docs/dbus-api.md](docs/dbus-api.md)), a new Flatpak signing key | major, `X+1.0.0` |
2. Set the new version with `build/release/version-bump.sh X.Y.Z NOTES`, or `X.Y.Z-rc.N` for a release candidate ([Release candidates](#release-candidates)). It refuses a version that is not above the current one and the newest release tag of this clone (run `git fetch --tags` first) and uncommitted changes to the files it writes, writes nothing unless every check passed, and never commits. It writes `Cargo.toml` (and `Cargo.lock`), `src/shell/CMakeLists.txt` and a new first `<release>` of `data/io.github.the_beper.KuickShare.metainfo.xml`, dated today, with a `<url type="details">` to the release page of the tag and the notes of `NOTES`, a plain text file (no markup): the first line is the summary, every other line an item `- text`. In the metainfo the `<li>` items become the "What's Changed" list of the GitHub release (keep them short, one change each), followed by the "Full Changelog" link to the previous `<release>`'s tag. The introductory `<p>` is only for software centers. The bump also points the metainfo's screenshot URLs at the tag and refuses a screenshot that is not a file of `docs/screenshots/`, so a software center shows the screenshots of that version (Flathub accepts a tag or a commit, not a branch); update `docs/screenshots/` before the bump when the interface changed.
3. Commit (`Release X.Y.Z`) on a branch, open a pull request and merge it once its CI is green. Then wait until the CI run of the push of the merge commit to `main` is green (its `required` check): the release counts only that run.
4. After `git fetch --tags` and with `origin/main` checked out, run `RELEASE_TAG=vX.Y.Z GITHUB_SHA=$(git rev-parse origin/main) GITHUB_REPOSITORY=the-beper/KuickShare build/release/check-version.sh --pre-tag` (`gh` signed in: the promotion of a candidate asks GitHub about it): it fails, before anything is pushed, when HEAD is not that commit, that commit is not what `refs/heads/main` is on `origin` right now, a version file has uncommitted changes, the tag exists in the clone or on `origin`, the newest release tag of the clone or of `origin` is not below the version, or `origin` cannot be read. Then tag the merge commit as it is on `origin/main` (not the branch commit) `vX.Y.Z` (`vX.Y.Z-rc.N` for a candidate), matching the version, and push only the tag.
5. Approve the `release-signing` environment when the run asks for it (the `sign-flatpak` row below lists what must be green first). When the run ends, check that `post-publish` is green too ([When a run fails](#when-a-run-fails)).

Do not create the release in the GitHub UI or with `gh release create`: the release workflow creates a draft, uploads the files and publishes it last. A release you publish by hand is public without its files (the AppImage update link would point at nothing), and it cannot be repaired: the releases of this repository are immutable, so GitHub takes no new asset on a published one (see [When a run fails](#when-a-run-fails)).

#### Release candidates

A tag `vX.Y.Z-rc.N` (N from 1, no leading zero) runs the same jobs, key and approval as a release, on the Flatpak branch `beta`. The steps above are the same; only these differ:

- Step 1: the version is above every release tag; for the same `X.Y.Z`, N is above the earlier candidates'. Candidates of another version do not count, so a patch release stays possible while `1.2.0-rc.1` is out.
- Step 2: `version-bump.sh X.Y.Z-rc.N NOTES` moves the three files to `X.Y.Z` for the first candidate; later ones change only the metainfo, because Cargo and CMake never carry the suffix. The first `<release>` is `X.Y.Z-rc.N` with `type="development"`, and its `<url type="details">` points at the candidate tag.
- Promotion: with the sources at a candidate of `X.Y.Z`, `version-bump.sh X.Y.Z NOTES` drops the candidate entries and keeps Cargo and CMake. It refuses any release other than `X.Y.Z` while the sources are at a candidate of `X.Y.Z`. Then tag `vX.Y.Z` as usual. `check-version.sh` (`--pre-tag` and `validate`) refuses it when `.github/workflows/release.yml` or `build/` differ from the newest candidate tag of `X.Y.Z`, so the release scripts are the ones the last candidate ran, and when that candidate is not a published pre-release on GitHub, so its run finished.

What differs in the jobs:

| Job | For a candidate |
|---|---|
| `validate` | The tag is `vX.Y.Z-rc.N`, the branch output is `beta` |
| `build-flatpak`, `prepare-flatpak` | The ref is `.../beta`, built on an empty folder; the repository is created from scratch with the app refs of both arches alone: no read of `gh-pages` or of the published releases, no appstream data |
| `check-flatpak`, `sign-flatpak`, `finish-flatpak`, `check-bundle` | Every script takes the ref from `KUICKSHARE_FLATPAK_BRANCH` (unset is `stable`, `beta` for a candidate); the key signs the two app refs alone; no site archive |
| `publish` | A pre-release, never the latest, with the same assets; no `gh-pages` push and no Pages wait |
| `post-publish` | Downloads from `releases/download/<tag>`, because `releases/latest` stays on the latest release, and skips the Flatpak install from Pages |

A candidate has its own concurrency group (`release-candidate`), so it cannot replace a pending release run. The tag re-check before the `gh-pages` push and the remote install in `post-publish` run for the first time at the release. A candidate and the release both report version `X.Y.Z`. How users install a candidate: [usage.md](docs/usage.md#installing-a-release-candidate).

### Release jobs

The tag triggers [`release.yml`](.github/workflows/release.yml), one run for one commit (`github.sha`), one release at a time. The workflow grants no permission by default (`permissions: {}`); each job names its own. The scripts list their checks in their header comments.

| Job | What it does | Permissions | Script |
|---|---|---|---|
| `validate` | The tag is `vX.Y.Z`, matches the version files, is on `main` and is the newest `vX.Y.Z` tag | contents: read | [`check-version.sh`](build/release/check-version.sh) |
| `ci-gate` | Checks the protection of `release-signing`: it exists, has a required reviewer and deploys only from the tag rule `v*`. Then waits up to 20 minutes for the green CI run of the push of that commit to `main` (a pull request's run does not count) | contents, actions: read | [`check_signing_env.py`](build/release/check_signing_env.py), step in `release.yml` |
| `build-appimage` | Builds and smoke-tests the AppImage in the image pinned by digest ([Pinned tools](#pinned-tools)) | contents: read | [`build-appimage.sh`](build/build-appimage.sh), [`test-appimage.sh`](build/appimage/test-appimage.sh) |
| `build-tarball` | Builds and smoke-tests the tarball in the pinned Fedora image | contents: read | [`build-tarball.sh`](build/build-tarball.sh), [`test-tarball.sh`](build/test-tarball.sh) |
| `build-flatpak` | One matrix leg per arch in `release_arches` ([`flatpak-lib.sh`](build/release/flatpak-lib.sh); `x86_64` on `ubuntu-24.04`, `aarch64` on `ubuntu-24.04-arm`). Each leg builds and smoke-tests the Flatpak with the pinned SDK and runtime, then exports the commits of its arch unsigned onto an anonymous clone of `gh-pages`. Each leg reports `commits_sha256_<arch>` and `refs_sha256_<arch>` and uploads `flatpak-commits-<arch>` and `flatpak-refs-<arch>` | contents: read | [`build-flatpak.sh`](build/flatpak/build-flatpak.sh), [`test-flatpak.sh`](build/flatpak/test-flatpak.sh), [`export-flatpak-commits.sh`](build/release/export-flatpak-commits.sh) |
| `prepare-flatpak` | Keyless. Takes the artifact of every arch by its exact name (never by a pattern) into `<folder>/<arch>/`, puts the unsigned commits on a clone of `gh-pages`, finishes the repository unsigned and lists the refs to sign. Refuses a stale or missing `gh-pages` | contents: read (the token goes to `gh` alone); no secret | [`prepare-flatpak-repo.sh`](build/release/prepare-flatpak-repo.sh), [`publish-repo.sh`](build/flatpak/publish-repo.sh) |
| `check-flatpak` | Keyless, on a machine of its own: re-checks what `prepare-flatpak` made against an anonymous clone of `gh-pages`, then archives the repository the key will sign | contents: read; no secret | [`sign-flatpak-repo.sh`](build/release/sign-flatpak-repo.sh) `--check` |
| `sign-flatpak` | The only job with an environment and the signing key; tag push only. Needs `validate`, `ci-gate`, the three builds, `prepare-flatpak` and `check-flatpak`, so the approval of `release-signing` is asked for only when every check that can fail for an ordinary reason is green. Its first step repeats the protection check of `ci-gate`, before the key is loaded. Runs on the plain runner, not in a container | contents, actions: read; environment `release-signing`, secret `FLATPAK_GPG_PRIVATE_KEY` | [`check_signing_env.py`](build/release/check_signing_env.py), [`sign-flatpak-repo.sh`](build/release/sign-flatpak-repo.sh) `--unpack`, `--sign` |
| `finish-flatpak` | Another machine, no secret, trusts nothing `sign-flatpak` returned: checks the signed repository with a client that holds only the public key, writes the site archive and builds the released `KuickShare-<arch>.flatpak` bundle of every arch from the signed repository (`--gpg-keys` with the public key, `--runtime-repo` Flathub), then uploads each as `asset-flatpak-<arch>` and reports `flatpak_sha256_<arch>`. Its client installs (`--no-deploy`) only the app refs of the arches its host runs (`flatpak --supported-arches`: x86_64 and i386 on `ubuntu-24.04` *(inferred from flatpak 1.18)*), because Flatpak may refuse the ref of another arch *(inferred)*; every listed ref, aarch64 included, still gets the ostree pull with commit and summary signatures checked | contents: read | [`finish-flatpak-repo.sh`](build/release/finish-flatpak-repo.sh), [`write-site-files.sh`](build/flatpak/write-site-files.sh) |
| `check-bundle` | One matrix leg per release arch, on a runner of that arch (`ubuntu-24.04-arm` for aarch64): installs that arch's bundle as a user would, into a scratch user installation that has only the key embedded in the bundle, and requires the installed commit to be the app commit of that arch's `refs.txt` and signed by the pinned key. It refuses a host whose default arch differs: the bundle must be installed natively. It gets no secret and passes nothing on to later jobs, because Flatpak deploys a bundle even with `--no-deploy` and a deployed bundle can run host triggers | contents: read | [`check-flatpak-bundle.sh`](build/release/check-flatpak-bundle.sh) |
| `verify` | Checks the built files against the hashes of the build jobs (for each arch's bundle, the hash `finish-flatpak` reported) and writes `SHA256SUMS` | contents: read | [`verify-assets.sh`](build/release/verify-assets.sh) |
| `attest` | The only job that attests: one build attestation (Sigstore) for the release files, after checking them against `SHA256SUMS` and the hash `verify` reported | contents: read; id-token, attestations, artifact-metadata: write | `actions/attest` in `release.yml` |
| `publish` | Verifies the attestation of every release file and that the tag still points to the commit before it writes anything. Then creates the draft release, uploads the missing assets, pushes `gh-pages` (after checking the tag again), waits for Pages, and publishes the release as the latest (after checking the tag and the draft again). Only this job writes | contents: write; attestations: read | [`publish.sh`](build/release/publish.sh) |
| `post-publish` | One matrix leg per release arch. After the publication, on a clean runner: `gh release verify`, the release files downloaded through the `releases/latest/download` URLs and checked against `SHA256SUMS` and their attestation, and the Flatpak repository on Pages added to an empty user installation, the app of the leg's arch installed and its version compared with the tag. It writes nothing; a failure is an alarm, not a block | contents, attestations: read | [`post-publish.sh`](build/release/post-publish.sh) |

The anchor is the newest published release that has a Flatpak bundle; drafts, pre-releases and releases without files do not count. `prepare-flatpak` refuses a `gh-pages` whose signed app head is older than the anchor, and a missing `gh-pages` when an anchor exists.

The release builds and exports only the app ref of each arch (`app/io.github.the_beper.KuickShare/<arch>/stable`) and signs them and the appstream refs of both arches (`appstream/<arch>` and `appstream2/<arch>`). gh-pages holds x86_64 alone until the first release that has aarch64, which adds the aarch64 refs as new refs with no parent; from then on they fall under the rule that a release never drops a ref, so stopping aarch64 later means freezing its heads. The `runtime/io.github.the_beper.KuickShare.Locale/x86_64/stable` and `.Debug` heads of earlier releases stay on `gh-pages`, signed and unchanged (a release never drops a ref; the Debug head stays at the 1.11.1 commit). `flatpak-builder` still builds a Debug extension, which is no longer exported. The app no longer declares the Locale extension, and users of the repository can remove the orphaned extension with `flatpak uninstall --unused` *(inferred)*.

`sign-flatpak` runs in two steps. `--unpack` has no key and checks the archive against the hashes of the earlier jobs, so a compromised `check-flatpak` alone cannot change what is signed. `--sign` signs the listed commits and the summary, and the secret leaves the environment of the script before any other command runs.

After the approval `finish-flatpak`, `check-bundle`, `verify`, `attest`, `publish` and `post-publish` run, so the approval comes before the final cross-checks. The release and the Flatpak repository are not one transaction: Flatpak users get the new version some minutes before the release is public, while `publish` waits for Pages.

The jobs that prepare, check, sign and finish the repository run on `ubuntu-24.04` and use its flatpak and ostree. `build-flatpak` and the x86_64 leg of CI's `flatpak` job run on the same image, and `build-flatpak` also installs Ubuntu's ostree for the commit export, so podman, flatpak and ostree do not change between build, signing and the update test.

There are no static deltas, because the signed summary would have to list them (see the header of `publish-repo.sh`, which also deletes those of earlier releases). Bringing them back means a keyless job that makes them from the signed repository and a second signing step for the summary only.

### Manual run

A manual run builds, prepares and checks on the runners like a tag run and never signs or publishes, so a change to the release scripts or to `release.yml` can be tried on its branch before it is merged. Start it with `gh workflow run release.yml --ref <branch>` or from Actions, Release, Run workflow, on a branch. It takes no input.

| Job | On a manual run |
|---|---|
| `validate` | Runs `check-version.sh --current`: the version is the one in `Cargo.toml`, `src/shell/CMakeLists.txt` and the first `<release>` of the metainfo, which must agree, and HEAD must be the commit of the run. No tag, `main` or newest-tag check; the tag the later jobs see is `v<version>` |
| `ci-gate` | Runs the protection check of `release-signing`, but skips the wait for the CI run |
| `build-appimage`, `build-tarball`, `build-flatpak`, `prepare-flatpak`, `check-flatpak` | Run as for a tag |
| `sign-flatpak`, `finish-flatpak`, `check-bundle`, `verify`, `attest`, `publish`, `post-publish` | Skipped: `sign-flatpak` runs on a tag push only and the others need it |

It leaves only artifacts, unsigned and kept 14 days. It writes no release, no `gh-pages` and no tag, and no job gains a permission. It has its own concurrency group (`release-build-only`), because GitHub keeps one pending run per group and a pending manual run would cancel a pending tag run.

Dispatch a branch only after reading its `.github/` and `build/` diff. A dispatched branch runs its own `release.yml`, so the `if:` of `sign-flatpak` protects nothing. The signing key is protected only by the `release-signing` environment: its deployment rule must be of type Tag and match `v*`, and it has a required reviewer ([Signing key](#signing-key)). The check of the tag on the remote in `publish` stops a release, not the signing: a branch that also changes `publish.sh` gets past it.

GitHub offers the trigger only once a `release.yml` with `workflow_dispatch` is on `main`; after that any branch can be dispatched with its own copy *(not verified on a branch yet)*. A manual run that overlaps a release can fail with `stale base` when the release moves `gh-pages` between `prepare-flatpak` and `check-flatpak` *(not verified)*: run it again.

### When a run fails

"Re-run failed jobs" resumes at the failed job. `publish` is idempotent while the release is a draft: an asset with the same content is skipped, a different one stops the run, nothing is overwritten, and `gh-pages` is pushed only if it is not already the new site. "Re-run all jobs" rebuilds.

| Message or situation | Action |
|---|---|
| A transient error (network, API, runner) | "Re-run failed jobs" |
| `stale base` (exit 3 in `prepare-flatpak`, `check-flatpak` or `finish-flatpak`), `another release got there first` or `the push to gh-pages failed because another writer changed gh-pages or gh-pages-previous` (exit 3 in `publish`) | Another release changed `gh-pages` after the build: "Re-run all jobs" |
| `the <arch> build started from <commit>, the others from <commit>: they saw different gh-pages` (exit 3 in `prepare-flatpak`, `check-flatpak`, `sign-flatpak` or `finish-flatpak`) | The build legs of the arches cloned `gh-pages` at different moments: "Re-run all jobs" |
| `EXPECT_REFS_SHA256_<ARCH> must be the hash the earlier job reported`, `EXPECT_COMMITS_SHA256_<ARCH> ...` or `... holds '...', not exactly the release arches` (exit 2) | An output or an artifact of a build leg is missing or lost (the leg failed, or its output did not reach the job): the pins and folders are required for every release arch and for no other. Do not work around it. "Re-run all jobs" |
| `KUICKSHARE_FLATPAK_ARCH is not set`, `... not one of: ...` or `this host's default arch is ..., not ...` (exit 2) | A matrix job (export in build-flatpak, check-bundle, post-publish) lost its arch, or a leg ran on a runner of another arch: the matrix of the job in `release.yml` is wrong. Fix it there; `tests/ci/test_release_workflow.py` checks the matrices |
| A `build-flatpak` leg fails (the aarch64 one, say) | Nothing after `build-flatpak` runs and no approval is asked. "Re-run failed jobs" runs that leg again and the jobs after it *(inferred)*; if the cause is in the build, fix it on `main` and cut a new tag |
| The `check-bundle` leg of an arch fails (the aarch64 one runs on `ubuntu-24.04-arm`) | `verify`, `attest` and `publish` never run, so nothing is published. A transient error: "Re-run failed jobs", which needs no new approval. A bundle that does not install or is not the listed commit: do not work around it, find out why and cut the next version |
| `finish-flatpak` prints `<ref> is not installed here: this host does not run <arch>` | Not a failure: its client installs only the refs of the arches the host runs (the aarch64 ref on an x86_64 runner), and the signatures of that ref are still checked by the ostree pull that follows |
| `finish-flatpak` fails on the aarch64 install or bundle (`flatpak build-bundle failed for aarch64`) after the approval | Nothing was published. Fix the script, then cut a new version or candidate |
| `gh-pages` moved while the approval waited (`finish-flatpak` refuses) | "Re-run all jobs". `sign-flatpak` makes no network call, so it may already have signed a summary that omits the newer refs; the `flatpak-signed` artifact is never published |
| `the app of gh-pages is at X.Y.Z, but vA.B.C is published`, or `there is no gh-pages, but vA.B.C is published` (exit 1 in `prepare-flatpak`) | `gh-pages` was brought back to an older state or deleted, or the release was published without its Pages update: [Restore gh-pages](#restore-gh-pages) before the next release |
| `cannot list the releases of the-beper/KuickShare` (exit 2 in `prepare-flatpak`) | Usually a transient error of the API: "Re-run failed jobs" |
| `cannot read the version of the signed app head of gh-pages` (exit 1 in `prepare-flatpak`) | The signed app head has no readable metainfo while a release is published. A rerun fails again unless the cause was transient; then check `gh-pages` and the build |
| `the release was created but is not listed after 60s` (exit 1 in `publish`) | GitHub's list of releases lags behind a new draft. "Re-run failed jobs": it finds the draft and goes on |
| `the push to gh-pages failed and neither branch has moved` (exit 1 in `publish`) | A network or server error, or a ruleset refusing the push; nothing was pushed. Fix the cause, then "Re-run failed jobs" |
| `Pages does not serve the new ...` (exit 1 in `publish`) | The release stays a draft. "Re-run failed jobs" when Pages is up |
| `<file> is on the release vX.Y.Z with another content: refusing to overwrite it` (exit 1 in `publish`) | Find out why the content differs. Deleting an asset works only while the release is a draft: delete the wrong one by hand, then re-run `publish` |
| `the newest release tag is vX.Y.Z` (`validate`) | A newer release tag exists, so this tag cannot be released. If the newer tag was a mistake and has no release, delete it and re-run; otherwise cut the next version |
| `the newest release tag is vX.Y.Z, not below vA.B.C-rc.N: a candidate is for a version above every release`, or `the newest candidate of A.B.C is ..., not below ...` (`validate`) | Cut the next candidate (N above the newest of `A.B.C`) or a higher version |
| `vX.Y.Z promotes the candidate vX.Y.Z-rc.N, but .github/workflows/release.yml, build/ or rust-toolchain.toml differ from it` (`validate`, or `check-version.sh --pre-tag` before the push) | The release scripts or the toolchain changed since the last candidate. Cut another candidate (`version-bump.sh X.Y.Z-rc.N+1 NOTES`) and promote that one. `the candidate ... is not in the clone`: `git fetch --tags`. `the release vX.Y.Z-rc.N is not a published pre-release` or `cannot read the release vX.Y.Z-rc.N on GitHub`: the run of that candidate did not finish (or `gh` is not signed in, for `--pre-tag`); finish or re-run it, or cut another candidate |
| `refs.txt: '<ref>' is not <app ref>, the only ref a release exports for <arch>` (the ref of another arch included), or `KUICKSHARE_FLATPAK_BRANCH must be stable or beta` (exit 2) | The branch did not follow the tag, the branch output of `validate` did not reach the job: do not work around it by setting the variable. "Re-run all jobs" (re-running the failed jobs keeps the outputs `validate` gave); if it persists, the workflow is wrong |
| `the release vX.Y.Z-rc.N has prerelease=false, but ... needs prerelease=true` (exit 1 in `publish`) | The prerelease flag cannot be changed on a published release: delete it (`gh release delete <tag>`, the tag name is then not reusable) and cut the next candidate |
| `Cargo.toml says 'X', src/shell/CMakeLists.txt says 'Y'` or `Cargo.toml says 'X', the first <release> of the metainfo is 'Y'` (`validate`, manual run) | The three version files of the branch disagree (a bad merge, or a bump by hand): make them agree, push and dispatch again |
| `ci-gate` fails (`CI failed on this commit`, or no finished CI run after 20 minutes) | Fix on `main`, then tag the new commit; or push the tagged commit to `main`, wait for its CI and re-run the job. Do not move a tag that was pushed: delete it and push a new one only if no release exists for it |
| Three tags pushed in quick succession | The `release` concurrency group keeps one running and one pending run, so GitHub cancels the middle one, and `validate` refuses a tag below the newest: cut the next version |
| `release vX.Y.Z is already published without <file>` or `<file> is on the published release vX.Y.Z with other content` (exit 1 in `publish`), for example after a release published by hand | `publish` continues a published release only when every file is already on it with the same SHA-256. After the publication use "Re-run failed jobs", never "Re-run all jobs", which rebuilds the files (whether the rebuild gives the same bytes is *(not verified)*). It cannot be repaired: delete it (`gh release delete vX.Y.Z`; the tag name is then not reusable) and release the next version. A draft made by hand is still recoverable: `publish` adds the missing files |
| `the release is still a draft` or `the latest release is X, not Y` (exit 1 in `publish`, after the release was published) | Check the release by hand first. A rerun of `publish` runs `gh release edit --draft=false --latest` on an immutable release; whether that works is *(not verified)* |
| `release-signing lacks ...` or `release-signing or its deployment policies do not exist` (exit 1 in `ci-gate` or the first step of `sign-flatpak`) | The environment is missing or weakened: set it up as in [Set up the environment](#set-up-the-environment), then "Re-run failed jobs". `a repository or organization secret FLATPAK_GPG_PRIVATE_KEY exists` (`ci-gate`): remove that secret, the key belongs in the environment only. An API error in that step may be transient *(inferred)*: re-run the same way |
| `attest` fails, or `<file> has no valid attestation of the release workflow for <commit> and <tag>` (exit 1 in `publish`, step 1) | Nothing was written yet. A Sigstore or API outage: "Re-run failed jobs" when it is back. If a file has no attestation or one for another commit and a rerun does not change it, do not publish: find out why, and cut the next version if the files cannot be attested |
| `the tag vX.Y.Z on the remote points to ..., not to <commit>` (exit 1 in `publish`) | The tag moved after the checks, so the files are not the ones it names, and `publish` refuses. The tag rules block updates, so find out who moved it. Do not re-run. If the message came after the push to `gh-pages`, that branch already holds this build's site (the old head is `gh-pages-previous`): [Restore gh-pages](#restore-gh-pages) to it. Delete the draft and release the next version |
| `post-publish` fails (the release is public already) | An alarm, not a block. Read the log for the step. A download that differs from `SHA256SUMS`, a missing attestation or `gh release verify` failing means the published files are not the checked ones: [Roll back a bad release](#roll-back-a-bad-release). A Flatpak install or version failure may be Pages lagging: "Re-run failed jobs" (`post-publish` writes nothing), and if it fails again the repository is bad. A rerun after a newer release was published compares against that one, because the downloads use `releases/latest` *(inferred)* |
| A bad Flatpak repository is live | [Roll back a bad release](#roll-back-a-bad-release) |

#### Restore gh-pages

1. Take `<commit>` from the line `publish: gh-pages is now <commit>` in the log of the `publish` job of the run of vA.B.C (logs stay about 90 days), or the `commit` of the Pages build of that release in `gh api repos/the-beper/KuickShare/pages/builds` *(not verified)*.
2. `git fetch origin <commit> && git push --force origin <commit>:gh-pages` (a fresh clone does not have the commit).

Re-running the `publish` job of that run restores it too, but only while `gh-pages` is still the commit that run's build started from (else `publish` exits 3) and while its artifacts are kept (14 days; a run can be re-run for 30). A rerun after publication with immutable releases is *(not verified)*.

If none of this is left, make `vA.B.C` stop counting as the anchor. The next release then builds on the current `gh-pages` and accepts the rollback:

1. `gh release edit vA.B.C --prerelease`. A published release cannot lose its bundle or return to draft *(not verified, from third-party reports)*, and [`prepare-flatpak-repo.sh`](build/release/prepare-flatpak-repo.sh) skips drafts and pre-releases as anchors. This switches off the downgrade check for that version until the next release. Whether GitHub then moves "latest" by itself is *(not verified)*.
2. `gh release edit vPREV --latest`, with `vPREV` the previous release.
3. The anchor falls to the next older release that has a bundle, so this may have to be repeated.

#### Roll back a bad release

Clients that already updated keep the new commit, so the fix is a new version.

1. `git fetch origin gh-pages-previous && git push --force origin FETCH_HEAD:gh-pages`
2. `gh release edit vX.Y.Z --prerelease`. A published release cannot return to draft *(not verified, from third-party reports)* and its bundle cannot be deleted. This switches off the downgrade check for that version until the next release.
3. `gh release edit vPREV --latest`, with `vPREV` the previous release (see the caveat on "latest" in [Restore gh-pages](#restore-gh-pages), step 1).
4. Release the next version.

Never re-run the `publish` job of the bad run afterwards: `gh-pages` is again the base that run built on, so it would push the bad site again.

### Pinned tools

The release builds with fixed tool versions, bumped by hand in a pull request. Dependabot does not see them.

| Tool | Pin | Where | Re-check |
|---|---|---|---|
| Rust | `1.100.1`, the rustc of the Flatpak's extension | `rust-toolchain.toml`, which rustup installs for development, CI and the release's tarball; `build-flatpak.sh` stops when the pinned extension has another rustc | bump it in the same pull request as the extension's `rust_commit` (the Flatpak job of CI prints the extension's rustc on a mismatch), then run `build/build-env.sh build/check.sh` |
| `rustup-init` | `1.29.4`, checked by sha256 | `RUSTUP_VERSION` and `RUSTUP_SHA256` in `ci.yml` and in `release.yml` (the same values in both); the local build image has Fedora's `rustup` package instead, not pinned | the version is `version` in `https://static.rust-lang.org/rustup/release-stable.toml`, the hash is the file `https://static.rust-lang.org/rustup/archive/<version>/x86_64-unknown-linux-gnu/rustup-init.sha256` |
| Rust of the Flatpak | `org.freedesktop.Sdk.Extension.rust-stable//26.08` at `93b29358…0d72` on x86_64 (its rustc is the version of the Rust row) and `0002a008…421c` on aarch64, the same Flathub build | `rust_commit` in `build/flatpak/build-flatpak.sh`, one per arch | below |
| KDE SDK and runtime | `org.kde.Sdk//6.12` at `5cf4fed4…20d7` (x86_64) and `8d224b9b…29c5` (aarch64), `org.kde.Platform//6.12` at `03b61ebf…3dd7` (x86_64) and `775abeb5…6824` (aarch64) | `sdk_commit`, `platform_commit` in the same file, one per arch | below |
| Build images | `ghcr.io/the-beper/kuickshare-build:fedora45`, `…-flatpak:fedora45`, `…-appimage:arch`, each `@sha256:…` | the image references of the build jobs in `release.yml` (`check.sh` fails on one without a digest; the `podman pull` and `podman tag` lines of a job move in the same bump) | [Bump the images](#bump-the-build-images) |
| `tomlkit` of the Flatpak image | exact version and wheel hash (`--require-hashes`) | `build/flatpak/Containerfile` | the hash is `urls[].digests.sha256` of the wheel in `https://pypi.org/pypi/tomlkit/<version>/json`; after a change of the pin, the release uses it only once `images.yml` has rebuilt `kuickshare-flatpak` on `main` and its digest in `release.yml` is bumped |

The Flatpak build installs the three refs, moves each to its pinned commit (a pull that fails is tried once more with `--no-static-deltas`, as Flathub's CDN can answer 503 for a commit's static deltas while serving its objects) and stops if one is elsewhere, before and after `flatpak-builder`, which runs without `--install-deps-from` so it cannot update them. The extension branch (`26.08`) is the freedesktop version of the KDE SDK (`flatpak remote-info --show-metadata flathub org.kde.Sdk//6.12`, `[Extension org.freedesktop.Sdk.Extension]`). The freedesktop runtime and the other extensions the KDE runtime pulls in are not pinned, and neither is the AppImage's Rust (the Arch image has it, at whatever version the image was built with).

Re-check or bump a commit with a throwaway Flatpak directory, so nothing touches the real installation:

```sh
export FLATPAK_USER_DIR=$(mktemp -d)
flatpak --user remote-add flathub https://dl.flathub.org/repo/flathub.flatpakrepo
flatpak --user remote-info --arch=x86_64 --log flathub org.kde.Sdk//6.12
flatpak --user remote-info --arch=aarch64 --log flathub org.kde.Sdk//6.12
```

Repeat for `org.kde.Platform//6.12` and `org.freedesktop.Sdk.Extension.rust-stable//26.08`. Flathub builds each arch on its own: pin the two commits of the same build, whose dates in the two logs are a few minutes apart. After a bump run `build/flatpak/build-flatpak.sh` and `build/flatpak/test-flatpak.sh dist/KuickShare-x86_64.flatpak` (CI's `flatpak` job builds and tests both arches).

#### Bump the build images

`images.yml` rebuilds the three images weekly and on a change to a Containerfile, under the same tag (the Flatpak image per arch, as `fedora45-amd64` and `fedora45-arm64`, joined in the index `fedora45`); the release names an image by digest, so a rebuild changes nothing in a release until the digest is bumped by hand. Dependabot cannot do it: whether it reads the `container:` image of a workflow is *(not verified)*. Old digests stay pullable from `ghcr.io` *(not verified)*.

1. After `images.yml` has run on `main`, take the new `image:tag@sha256:…` lines from the `Digest` step of each job summary (Actions, Images); for `kuickshare-flatpak` take the line of the `flatpak-index` job summary, the index of the amd64 and arm64 images (podman pulls the one of its host's arch), not the digest of one leg. Or ask the registry, read-only and without credentials (`kuickshare-build` and `fedora45` are the image and tag): `curl -fsSI -H "Authorization: Bearer $(curl -fsS 'https://ghcr.io/token?scope=repository:the-beper/kuickshare-build:pull' | jq -r .token)" -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' https://ghcr.io/v2/the-beper/kuickshare-build/manifests/fedora45 | grep -i docker-content-digest`.
2. Replace the digests in `release.yml` (every occurrence of the three images) in a pull request, and run `build/build-env.sh build/check.sh`.

A change to a Containerfile therefore takes two pull requests: the change, then the digest bump after `images.yml` published it. Until then the release builds in the previous image.

### Signing key

The Flatpak commits and the summary are signed with a key whose public part is [`build/flatpak/signing-key.asc`](build/flatpak/signing-key.asc), fingerprint `716F76876E67220B72383C99D141D5EC71EE9E68`; the job refuses any other. The secret key, armored and without a passphrase, exists only as the secret `FLATPAK_GPG_PRIVATE_KEY` of the environment `release-signing` and in the maintainer's offline copy. A new key is a major version ([Making a release](#making-a-release)).

#### Set up the environment

Do this before the first run of the workflow.

1. Create the environment `release-signing` (Settings, Environments), deployment branches and tags limited to the tag rule `v*`, required reviewer `the-beper` (self-review allowed).
2. Put the key in it from the offline copy: `gh secret set FLATPAK_GPG_PRIVATE_KEY --env release-signing`.
3. Right after step 2, delete any repository-level secret of the same name (`gh secret delete FLATPAK_GPG_PRIVATE_KEY`), so the key lives only in the environment.

> [!WARNING]
> A job that names an environment that does not exist makes GitHub create it without protection, and the repository secret of the same name stays readable by every workflow until it is deleted.

#### Renew the key

A renewed key (same fingerprint, new bytes, for example a later expiry) is not a new key, but replacing `build/flatpak/signing-key.asc` alone stops every release: `prepare-flatpak` refuses a published `GPGKey` that is not the bytes of the file, and only a release writes `gh-pages`. Before the next tag, with no release in between:

1. Put the renewed secret key into the environment as in [Set up the environment](#set-up-the-environment), step 2 (the job compares the fingerprint only).
2. Merge the new `signing-key.asc`.
3. Commit the new bytes to `gh-pages` by hand: in `kuickshare.flatpakrepo` and `kuickshare.flatpakref` replace the value of `GPGKey=` with the output of `gpg --dearmor < build/flatpak/signing-key.asc | base64 -w0`, and change nothing else.

The next release then passes and keeps the bytes (`simulate.sh` runs these steps with fakes). Installed clients keep the key they imported; whether they take the new expiry from the `.flatpakrepo` is *(not verified)*.

#### Leaked key

No script does this, and the procedure is *(not verified)*.

1. Delete the secret `FLATPAK_GPG_PRIVATE_KEY` of the environment `release-signing` (Settings, Environments), and any repository-level copy.
2. Make a new key and put its secret part into the environment as in [Set up the environment](#set-up-the-environment), step 2. Re-sign every head of `gh-pages` and its summary with it, offline. The commands are *(not verified)*. Before the push, the result must pass the checks `finish-flatpak` runs ([`finish-flatpak-repo.sh`](build/release/finish-flatpak-repo.sh) has no standalone mode: it takes the prepared archive, the sign list and the signed archive). [`sign-flatpak-repo.sh`](build/release/sign-flatpak-repo.sh) `--sign` signs the commits of a prepared sign list and the summary, with the key from the environment secret; [`publish-repo.sh`](build/flatpak/publish-repo.sh) with `GPG_KEY_ID` signs the summary it makes. Neither is written to re-sign published history.
3. Commit the new key file to `main` and the new `GPGKey=` values (in `kuickshare.flatpakrepo` and `kuickshare.flatpakref`) to `gh-pages`, as in [Renew the key](#renew-the-key) step 3. Do both before the next tag: `prepare-flatpak` refuses a release while the published `.flatpakrepo` differs from the key file.
4. Tell the users to remove and re-add the remote (commands in [docs/usage.md](docs/usage.md)): an installed client keeps the key it imported, so it would still trust the leaked one. Whether `flatpak remote-modify --gpg-import` drops the old key is *(not verified)*.
5. Replace the fingerprint where this file names it (here and in How it is tested), then release a major version.

### One-time setup (needs a repository admin)

These are GitHub settings, and so is the environment of [Set up the environment](#set-up-the-environment); nothing in the workflows can do them. The environment and its key come first: [Set up the environment](#set-up-the-environment).

1. Ruleset for tags `v*`: block updates, deletions and non-fast-forward pushes; only admins may create them.
2. Ruleset for `main`: required status check `required` (source GitHub Actions), no force-push, no deletion (admin bypass if you keep pushing to `main`).
3. Settings, Actions: keep the default `GITHUB_TOKEN` read-only and the approval for first-time contributors; turn on "Require actions to be pinned to a full-length commit SHA", so a workflow that references an action by tag or branch fails (every `uses:` is pinned that way, and `zizmor` in the `lint` job checks it as well).
4. Settings, Pages: deploy from the `gh-pages` branch (root), after the first release.
5. Settings, Releases: turn on release immutability (published releases take no asset changes and their tags cannot move); `gh release verify vX.Y.Z` passes on a release published after that.

<details>
<summary>How it is tested</summary>

[`simulate.sh`](build/release/simulate.sh) runs the real release scripts against fakes of `gh`, `flatpak`, `ostree` and `curl` (in `build/release/testdata`) with ephemeral GnuPG keys; CI runs it in `lint`. [`test-repo-update.sh`](build/flatpak/test-repo-update.sh) (CI, `repo-update` job) drives a real Flatpak client with an ephemeral key on the same runner image and apt packages as the signing jobs (plus `librsvg2-common`, which only the test's re-export needs), on the repositories the `flatpak` job built for both arches. It makes the new site with the three repository scripts, with the aarch64 app added as a new ref on the x86_64 runner, so it tests the same scripts a release runs, and runs [`check-flatpak-bundle.sh`](build/release/check-flatpak-bundle.sh) on the bundle `finish-flatpak` made, installing it with the real client. The `repo-update-arm` job (`ubuntu-24.04-arm`, after `repo-update`) takes the aarch64 bundle and the signed site it left, runs `check-flatpak-bundle.sh` on the bundle natively and installs the aarch64 ref from the site served locally, which is the only proof that an aarch64 client installs from a signed two-arch site. `simulate.sh` also covers the refusals of the release: a bundle with the wrong commit or without a signature, a file without an attestation or with one for another commit, a tag that moves during the uploads or the wait for Pages, and a `post-publish` that finds no release attestation or a changed download. [`test_check_signing_env.py`](tests/ci/test_check_signing_env.py) feeds the signing-environment check canned API answers.

What they do not show:

- Whether real `gh`, `flatpak`, `ostree` and Pages behave like the fakes. The checks of `finish-flatpak-repo.sh` that name a file set (`summary*`, `summaries/*`, `*.commitmeta`), the metadata keys, subject and body of the appstream commits, the entries at the top of `repo/` and the file names below it are what Flatpak 1.14.6 and ostree 2024.5 produced when tried by hand. A runner image or package update can change them: `repo-update` going red is the warning.
- The app on ARM hardware. The aarch64 Flatpak is built, smoke-tested and installed on GitHub's ARM runners; by hand it was run on an ARM device (reported OK); whether it transferred anything, and over which of Wi-Fi Direct, the hotspot and Bluetooth, was not noted.
- `attest`, step 1 of `publish` and `post-publish` ran only against the fakes *(not verified)*; `--deny-self-hosted-runners` of `gh attestation verify` is untried.
- The real key and the real release. After the first real release, and after a release that changes the signing or finishing scripts, check by hand: the secret imports and has fingerprint `716F…9E68`; the `GPGKey` of the new `kuickshare.flatpakrepo` is byte-identical to the old one; an existing install updates (`flatpak remote-info --log kuickshare io.github.the_beper.KuickShare` shows the old commit as parent).

</details>

## Proposing changes

1. Fork, create a branch, make the change.
2. Make sure all checks pass.
3. Open a pull request describing what and why.

Everyone taking part follows the [code of conduct](CODE_OF_CONDUCT.md).

By contributing you agree that your work is licensed under [GPL-3.0-or-later](LICENSE).
