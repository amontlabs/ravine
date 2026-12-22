# Runs `resolve.py`, given on standard input, as the resolve computer does when it is asked about
# the commits of a lock alone, with curl answered here. Prints a line once every case holds.
import contextlib, io, json, os, subprocess, sys, tempfile
source = sys.stdin.read()
A, B, C = "a" * 40, "b" * 40, "c" * 40

class Done:
    def __init__(self, code, out, err=""):
        self.returncode, self.stdout, self.stderr = code, out, err

def answer(code, body):
    return Done(0, body + "\n" + str(code))

def compared(status, ahead):
    return answer(200, json.dumps({"status": status, "ahead_by": ahead}))

def check(revs, github):
    asked = []
    with tempfile.TemporaryDirectory() as td:
        with open(os.path.join(td, "request.json"), "w") as f:
            json.dump({"branch": "nixpkgs-unstable", "check": revs}, f)
        def run(cmd, **kw):
            assert cmd[0] == "curl", cmd
            assert "/repos/NixOS/nixpkgs/compare/nixpkgs-unstable..." in cmd[-1], cmd
            asked.append(cmd[-1].split("...")[1].split("?")[0])
            return github[asked[-1]]
        real, subprocess.run = subprocess.run, run
        os.environ["NIX_BIN"] = ""
        code = None
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                exec(compile(source.replace("/var/lib/ravine/recipe", td), "resolve.py", "exec"), {"__name__": "__main__"})
        except SystemExit as e:
            code = e.code
        finally:
            subprocess.run = real
        assert code == 0, code
        with open(os.path.join(td, "resolved.json")) as f:
            return json.load(f)["checked_commits"], asked

got, asked = check([A, B], {A: compared("behind", 0), B: compared("identical", 0)})
assert asked == [A, B] and [(c["rev"], c["on_branch"], c["detail"]) for c in got] == [(A, True, ""), (B, True, "")], got
# In a fork alone, on a branch of its own beside this one, or nowhere.
for no in (compared("ahead", 1), compared("diverged", 3), compared("behind", 1), answer(404, "{}")):
    got, asked = check([A, B, C], {A: compared("behind", 0), B: no})
    assert asked == [A, B] and got[1] == {"rev": B, "on_branch": False, "detail": ""}, got
# No answer is never a yes, and says why; the others are not waited for.
for silent, why in ((Done(6, "", "curl: (6) Could not resolve host: api.github.com"), "Could not resolve"), (Done(28, "", ""), "28"), (answer(403, "{}"), "403"), (answer(500, "{}"), "500"), (answer(200, "<html>"), "could not be read"), (answer(200, "[]"), "could not be read"), (answer(200, ""), "could not be read")):
    got, asked = check([A, B], {A: silent})
    assert asked == [A] and got[0]["on_branch"] is False and why in got[0]["detail"], got
print("only-a-commit-github-says-is-on-the-branch-passes")
