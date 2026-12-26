# Ravine's interface in Blood

This folder is a [Blood](https://github.com/anomalyco/blood) package. Blood is a programming
language, and its `ui` packages draw native windows.

Ravine builds those packages from its own fork,
[`amontlabs/blood`](https://github.com/amontlabs/blood). Its `ravine` branch is an upstream release
plus Ravine's commits. [`RAVINE.md`](https://github.com/amontlabs/blood/blob/ravine/RAVINE.md) in
the fork lists each change and where it stands upstream.

| File | Holds | Edited by hand? |
|---|---|---|
| `PIN` | The fork's tag, the commit that tag points to and the version of the compiler | No, `bump.sh` writes it |
| `package.blood` | The package and what it depends on | Yes, except `toolchain`, `url` and `rev`, which `bump.sh` writes |
| `package.lock` | The commit and the hash of each package | No, `blood pkg lock` writes it |
| `src/theme.blood` | Colors, sizes, geometry and interface text | Yes. No tool writes it: change a value here and in `app/Sources/RavineAppUI/DesignSystem/DesignConstants.swift` together |
| `src/main.blood` | The three windows: what each shows, and one turn of them | Yes |
| `src/app.blood`, `src/reads.blood`, `src/jobs.blood` | What the windows show: what is read of the engine, and what is asked of it, of this Mac and of its servers | Yes |
| `mac/` | What only macOS can draw or answer, in Objective-C. `ravine_mac.h` says what each function does | Yes |
| `lib/` | The engine's client library and its header, copied from `app/.zig-out`. Git ignores it | No, `Scripts/build-blood-app.sh` fills it |
| `dist/` | The app. Git ignores it | No, `Scripts/build-blood-app.sh` makes it |

## Check and test

The package links the engine's client library, so put it in `lib/` first, and again each time the engine
changes:

```sh
ui-blood/Scripts/build-blood-app.sh --stage-only
```

That builds the engine when `app/.zig-out` has none, and takes the debug symbols out of the library: Blood
runs a test again each time when it links more than 16 MiB.

Run `blood` from this folder. It looks for `package.blood` in the current folder and the ones above
it, not at the path you give it.

```sh
cd ui-blood
blood check .
blood lint src/
blood test src/state_tests.blood
sh refusals/check.sh
```

Each `src/*_tests.blood` is a suite, and several can run at once. `src/live_tests.blood` starts the
`ravine-engine` of `app/.zig-out` on a folder of its own under `/tmp`, with its secrets in memory, and
opens windows that are not shown.

`refusals/check.sh` holds what `blood check` must refuse of a secret's bytes, one mistake in each file of
`refusals/`: to drop them, use them twice, print them or read them outside `src/secret.blood`. Then it searches
the sources for ways to those bytes that the compiler accepts, such as `std.hot`. It takes the compiler as its
argument, from `BLOOD` or from your `PATH`. `tools/ci/check.sh` does not run it, because a machine that runs that
may have no `blood`: run it yourself after a change to `src/`.

`mac/shim_tests.m` judges `mac/` alone. Its first lines say how to build and run it.

If you name a store with `--db`, use one that no other checkout uses. `blood` works on the project
the store was created for, and only warns when you are in another one.

## Build the app

```sh
ui-blood/Scripts/build-blood-app.sh
```

The script makes `ui-blood/dist/RavineBlood.app` with the engine inside, signs it for this Mac alone,
and checks the signature and that the app links nothing but macOS's own libraries. It runs the `blood`
on your `PATH`; set `BLOOD` to use another one. `--engine` builds the engine again first.

The app is named `com.ravine.RavineBlood`, so its settings are not those of `Ravine.app`. The engine's
data is the same folder for both: set `RAVINE_DATA` to try the app on another. Without the VM runtime in
`app/.vm-out`, which `vm/stage.sh` puts there, the app opens and sets up no computer.

## The pinned version

To move to another tag of the fork:

```sh
ui-blood/bump.sh ravine-v0.0.22-r1
```

The script finds the tag's commit, rewrites `PIN` and `package.blood`, and has Blood fetch the
packages and write `package.lock`. The version in the tag's name is both the upstream release the
fork starts from and the compiler that builds it. If a step fails, the script puts the three files
back as they were. It runs the `blood` on your `PATH`; set `BLOOD` to use another one.

`ui-blood/bump.sh --check` refuses a manifest or a lock that differs from `PIN`, or that names a
folder of your computer. It needs neither Blood nor the network.

## Working on the fork

With a checkout of the fork next to this repository:

```sh
ui-blood/bump.sh --local-blood ../blood      # again after each commit in the checkout
export BLOOD_PKG_ALLOW_LOCAL=1
```

`package.blood` and `package.lock` then name the checkout's last commit, so commit your change there
first. Every `blood` command needs the variable, because the `ui` packages depend on other packages
of the same checkout. `package.blood` starts with a `LOCAL BLOOD` line, and `--check` refuses it.

To go back to the pinned commit:

```sh
ui-blood/bump.sh --reset
```

## The license notice

Blood is under the MIT License, Copyright (c) 2026 Anomaly. An app built from this folder contains
code of Blood, so `app/Resources/THIRD_PARTY_NOTICES.txt` needs an entry for it before such an app
ships. The entry gives:

- the upstream repository, the fork, and the tag and commit from `PIN`;
- the text of Blood's [`LICENSE`](https://github.com/amontlabs/blood/blob/ravine/LICENSE);
- each part of Blood's
  [`THIRD-PARTY-NOTICES.md`](https://github.com/amontlabs/blood/blob/ravine/THIRD-PARTY-NOTICES.md)
  whose files the app contains, for example the Unicode data in `std/unicode.blood`.

The entry is not there yet. That file counts in the `vm/` tree hash, so any change to it needs a new
VM runtime. Add the entry in the change that first ships this interface. Until then
`Scripts/build-blood-app.sh` writes it in the copy that `RavineBlood.app` holds.
