# libkrun

libkrun is the virtual machine monitor of a Linux computer: it runs the guest kernel on
Hypervisor.framework on a Mac and on KVM on x86_64 Linux, and gives it its disk, its network link,
its consoles and its vsock connections to the host.

Ravine runs its own fork, [`amontlabs/libkrun`](https://github.com/amontlabs/libkrun). Its `ravine`
branch is an upstream release plus Ravine's commits.
[`RAVINE.md`](https://github.com/amontlabs/libkrun/blob/ravine/RAVINE.md) in the fork lists each
change and where it stands upstream.

## The pinned version

[`PIN`](PIN) names the fork's tag, the commit that tag points to, and the SHA-256 of the library the
fork's release holds for each target. CI downloads that library and checks it against `PIN`. While
the SHA-256 is empty, CI builds libkrun from the commit instead.

To move to another tag:

```sh
vm/libkrun/bump.sh ravine-v2.0.0-r2
```

The script finds the tag's commit, reads the SHA-256s from the fork's release, and rewrites `PIN`
and the version cited in `app/Resources/THIRD_PARTY_NOTICES.txt`. It refuses a tag whose release is
not published yet. `--allow-unreleased` pins such a tag with empty SHA-256s; run the script again
once the release is out.

The script takes the upstream version from the tag's name: `ravine-v2.0.0-r2` starts from upstream's
`v2.0.0`. For a tag named any other way, give the version with `--upstream-tag v2.0.0`.

`PIN` counts in the `vm/` tree hash, so a new pin needs a new runtime. The `vm-runtime` workflow
builds and publishes it when the change reaches `main`.

## Working on libkrun

With a checkout of the fork next to this repository:

```sh
vm/stage.sh                                 # once, for gvproxy and the kernel
vm/stage.sh --local-libkrun ../libkrun      # after each change to libkrun
```

The second command builds the checkout and replaces only libkrun in the staged runtime. It also
takes the path of a library that is already built. It refuses a staged runtime that is damaged or
comes from another version of `vm/`; run `vm/stage.sh` again in that case.

`MANIFEST.json` in the staged runtime then says `"libkrun_source": "local"`. `vm/stage.sh --check`,
`vm/stage.sh --package` and `app/Scripts/bundle-app.sh release` refuse such a runtime.
`vm/stage.sh --check --allow-local` accepts it. To go back to the pinned libkrun, run `vm/stage.sh`.
