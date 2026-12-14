# Pinned versions above known fixes

## The choice

An agent's part, 14 December 2026. You add a rented server that was installed two years ago. Its
kernel has a published KVM bug that lets a guest write into the host's memory. Ravine starts
twenty forks on it and says nothing: it checked that `/dev/kvm` opens, not which kernel is behind
it. The same goes for Ravine's own pins: libkrun stays at the version a feature was built with
until someone reads its release notes.

One entry of the file:

```json
{ "component": "server-kernel", "id": "CVE-…", "fixed_in": ["<first fixed version on each kernel line>"], "breaks": "a computer reaches the server's memory" }
```

The options:

- **A file of floors, checked (recommended).** `tools/ci/check.sh` compares Ravine's pins with the
  file and refuses a build below a floor. `ravine` compares a server's kernel when you add the
  server and at each start, and macOS on a Mac, and warns with the version to move to. It costs
  someone reading the advisories of each program and adding entries; a floor nobody added protects
  nothing, and the file says the date it was last reviewed.
- **A general scanner on the dependencies.** It reports every advisory, most of them about code a
  computer cannot reach. It costs the reading, done at each run and not once.
- **Nothing.** A pin moves when a feature needs it.

Recommended: the file of floors. It keeps only the fixes that matter to a computer's edge, and it
turns each into a check.

## Notes

An agent's part, 14 December 2026.

- **A warning, not a refusal, on your machines.** Ravine does not stop a server you own from
  running computers. The warning is a fact shown with the server, and a rule of yours may act on
  it.
- **Distribution kernels carry fixes under an older version number**, so a floor names the fixed
  version for each line it knows, and a kernel Ravine cannot place is reported as unknown, never as
  fine.
- **Where it comes from.** `AlexanderMattTurner/agent-glovebox` (commit `da77411`, read on 14
  December 2026) keeps `config/security-floors.json` and checks the host kernel against it at
  launch (`launcher/preflight.py`).
