# Contributing to Ravine

Thank you for contributing to Ravine.

## Before you open a pull request

For a bug fix or small improvement, open a pull request directly. For a new feature or a change to Ravine's design, check the [Workshop](https://ravine.amontlabs.com/workshop) or open an issue first so your work fits the plan ([`plan/README.md`](plan/README.md)).

To report a security vulnerability, follow [`SECURITY.md`](SECURITY.md) instead of opening a public issue or pull request.

## Sign off every commit (DCO)

Every non-merge commit in a pull request must include a `Signed-off-by` line with your real name and email address:

```text
Signed-off-by: Your Name <you@example.com>
```

By adding that line, you certify the [Developer Certificate of Origin (DCO), Version 1.1](https://developercertificate.org/) — confirming that you wrote the contribution or have the right to submit it under this repository's open-source license.

Add it automatically with `-s`:

```sh
git commit -s -m "fix(engine): keep checkpoint head after interrupted write"
```

If you forgot to sign off existing commits on your branch:

```sh
# Last commit only
git commit --amend --no-edit -s

# Every commit on your branch since main
git rebase --signoff main
git push --force-with-lease
```

GitHub Actions enforces this check on every pull request (`.github/workflows/dco.yml`).

## Commit messages

Use [Conventional Commits](https://www.conventionalcommits.org/): `<type>(<scope>): <description>` or `<type>: <description>` with one of `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`, `build`, `ci`, `chore` or `revert`.

## License and trademarks

Contributions are submitted under the [Apache License, Version 2.0](LICENSE) (Section 5), with attribution notices in [`NOTICE`](NOTICE). Patch series under `vm/kernel/` follow the upstream Linux kernel's `GPL-2.0-only` license.

Using the Ravine name, logo or `Ravine.app` branding on redistributed or modified builds is governed by [`TRADEMARK.md`](TRADEMARK.md).
