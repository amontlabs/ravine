# Properties and Checked on the public Workshop

## The choice

An agent's part, 7 December 2026. `workshop-status-words` labelled the property ledger "Guarantees"
with status "Validated" or "Not yet". Its notes weighed dropping `v0.1` release badges, not the
word "Guarantees".

Two problems followed:

- The home page and `README.md` both carry an explicit notice: "no security guarantees". Calling
  the Workshop ledger "Guarantees" and showing "Validated" / "verified" contradicted that notice
  one click away.
- `plan/` already calls these entries properties (`plan/properties.json`, `plan/<part>/properties.json`),
  and the home page closing already points to "the tests behind each property". "Checked" names
  what the link proves (a passing check file in the repository) without implying a security
  guarantee.

Options:
- **Keep "Guarantees" and "Validated".** Keeps the existing Workshop labels at the cost of
  contradicting "no security guarantees" and overstating automated checks.
- **Use "Properties" and "Checked" (or "Not yet") across the site and Workshop (recommended).**
  Matches `plan/` and the home page while staying accurate to what the linked tests and simulators
  check.

polarzero agreed on 7 December 2026 to replace "Guarantees" / "Validated" with "Properties" /
"Checked".
