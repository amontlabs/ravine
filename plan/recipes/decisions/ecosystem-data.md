# Data about ecosystems

A proposal. The two other kinds of data are the list of agent programs Ravine offers and the data
file of each agent program, both in `agent-programs`.

## Managed stores beyond plain folders

An agent's part, 9 December 2026. Disk growth inside a computer often comes from tool-managed
stores that cannot be cleared by deleting a directory path without taking stateful data with them.
Container runtimes keep build caches and unused image layers beside stateful volumes and active
containers; Nix keeps unreferenced `/nix/store` generations beside active profiles.

Extending the ecosystem data format to declare managed stores lets Purge
(`purge-of-rebuildable-files`) measure and clear them through the same data-driven contract without
naming tools in Ravine's code. Each managed store entry declares a read-only size query and a
scoped prune operation that leaves stateful volumes and active generations untouched. Any store
without a verified split between rebuildable caches and stateful data counts as `only here`
(`what-would-bring-it-back`) and is never offered to Purge.
