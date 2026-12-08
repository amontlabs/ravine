# Named host groups and shared-CDN disclosure

## The choice

An agent's part, 8 December 2026, split out of MVP after the contract audit (`research/2026-12-08-mvp-contract-audit/README.md`). You want a limited computer to install Python packages or clone from GitHub without typing four separate domains by hand, and you want to know when allowing a single hostname on a shared CDN effectively permits reaching that shared front.

The options:

- Add named host groups and shared-CDN disclosure after MVP (recommended). MVP keeps exact hostname allowlists in `limited` mode; after MVP Ravine ships named host groups that expand transparently into concrete hosts and annotates shared-CDN entries in the CLI and app. It costs curating and maintaining group definitions and CDN metadata.
- Keep manual per-host allowlists with no CDN warning. It costs repeated manual host entry and hides domain-fronting caveats from users.

Recommended: build it after MVP once core `open`, `limited`, and `closed` enforcement is proven on real VMs.
