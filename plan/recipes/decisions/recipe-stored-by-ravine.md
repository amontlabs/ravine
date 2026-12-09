# Where a recipe lives

Decided before 18 November 2026, in the notes of the plan's features on recipes.

"In the app" is the decision's wording: it means in Ravine, not in a repository.

## A challenge (9 December 2026)

An agent's part. A team that versions its build tools, rules and check commands next to its commits
cannot keep the recipe only in Ravine: a teammate or a new clone would get a different computer
from the same commit. `repository-holds-recipes` and `recipe-source-in-repository` take its place.
A recipe in the repository is a proposal. Ravine enforces its rules and secrets only after your
yes, and pins what it fetched outside the computer. `no-project-folder` still holds: Ravine adds no
folder of its own to the repository.
