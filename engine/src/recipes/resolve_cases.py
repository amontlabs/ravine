# Runs `resolve.py`, given on standard input, as the resolve computer does, with Nix and curl
# answered here. Prints one line for each group of cases that holds.
import io, json, os, subprocess, sys, tempfile, contextlib
source = sys.stdin.read()
A, B = "a" * 40, "b" * 40
HASH = "sha256-" + "A" * 43 + "="

class Done:
    def __init__(self, code=0, out="", err=""):
        self.returncode, self.stdout, self.stderr = code, out, err

def http(cmd, code, body):
    # What curl prints: the body, and the status after it when it is asked for one.
    if any("%{http_code}" in a for a in cmd):
        return Done(0, body + "\n" + str(code), "")
    if code >= 400:
        return Done(22, "", "curl: (22) The requested URL returned error: %d" % code)
    return Done(0, body, "")

def resolve(packages, github, nix):
    with tempfile.TemporaryDirectory() as td:
        with open(os.path.join(td, "request.json"), "w") as f:
            json.dump({"branch": "nixpkgs-unstable", "packages": packages}, f)
        def run(cmd, **kw):
            r = github(cmd) if cmd[0] == "curl" else nix(cmd)
            if kw.get("check") and r.returncode:
                raise subprocess.CalledProcessError(r.returncode, cmd, r.stdout, r.stderr)
            return r
        real, subprocess.run = subprocess.run, run
        os.environ["NIX_BIN"] = "nix"
        said = io.StringIO()
        code = 0
        try:
            with contextlib.redirect_stdout(said):
                exec(compile(source.replace("/var/lib/ravine/recipe", td), "resolve.py", "exec"), {"__name__": "__main__"})
        except SystemExit as e:
            code = e.code
        except subprocess.CalledProcessError as e:
            code, _ = 1, said.write(str(e))
        finally:
            subprocess.run = real
        path = os.path.join(td, "resolved.json")
        out = json.load(open(path)) if os.path.exists(path) else None
        return out, said.getvalue(), code

GONE = {"old-tool": "error: 'old-tool' has been removed; use 'new-tool'"}

def attrs_of(cmd):
    expr = cmd[-1]
    return json.loads(expr[expr.rindex("[") : expr.rindex("]") + 1].replace('" "', '","'))

def nix_with(bad=(), broken=False, meta_fails=False, cache_silent=False, built=()):
    evals, looked_at = [], []
    def nix(cmd):
        if "metadata" in cmd:
            if meta_fails:
                return Done(1, "", "error: unable to download: Could not resolve host: api.github.com")
            ref = cmd[-1].rsplit("/", 1)[1]
            return Done(0, json.dumps({"locked": {"rev": ref if len(ref) == 40 else A, "narHash": HASH}}))
        if "eval" in cmd:
            for name, why in GONE.items():
                if cmd[-1].endswith('."' + name + '".drvPath'):
                    return Done(1, "", "error:\n  … while evaluating\n   at x:1\n\n       " + why)
            names = attrs_of(cmd)
            evals.append(names)
            if broken or any(n in bad for n in names):
                return Done(1, "", "error: attribute 'drvPath' missing")
            return Done(0, json.dumps({n: {"found": False, "refused": True} if n in GONE else {"found": False, "other": True} if n == "setPackages" else {"found": True, "version": "1.0", "unfree": False, "unfree_names": [], "drv": "/nix/store/" + n + ".drv", "out": "/nix/store/" + n} for n in names}))
        if "path-info" in cmd:
            if cache_silent:
                return Done(1, "", "error: unable to download 'https://cache.nixos.org/nix-cache-info'")
            return Done(0, json.dumps({p: None if os.path.basename(p) in built else {} for p in cmd if p.startswith("/nix/store/")}))
        if "--dry-run" in cmd:
            drv = cmd[-1].removesuffix("^*")
            looked_at.append(os.path.basename(drv).removesuffix(".drv"))
            if looked_at[-1] in built:
                return Done(0, "", "this derivation will be built:\n  " + drv + "\n")
            return Done(0, "", "this path will be fetched (0.10 MiB download, 0.40 MiB unpacked):\n  " + drv.removesuffix(".drv") + "\n")
        if "show" in cmd:
            return Done(0, json.dumps({cmd[-1]: {"outputs": {"out": {"hash": "00"}}, "env": {"url": "https://example.com/src.tar.gz"}}}))
        raise AssertionError(cmd)
    nix.evals, nix.looked_at = evals, looked_at
    return nix

def no_github(cmd):
    raise AssertionError(cmd)

pinned = [{"name": "tool", "asks": "1.0", "origin": "nixpkgs", "rev": B}]
for code, on, said in ((403, False, "403"), (404, False, ""), (500, False, "500")):
    out, _, _ = resolve(pinned, lambda cmd: http(cmd, code, "{}"), nix_with())
    ec = out["explicit_commits"][0]
    assert ec["on_branch"] is on
    assert bool(ec.get("detail")) == bool(said) and said in ec.get("detail", ""), (code, ec)
out, _, _ = resolve(pinned, lambda cmd: http(cmd, 200, json.dumps({"status": "behind", "ahead_by": 0})), nix_with())
assert out["explicit_commits"][0]["on_branch"] is True
print("branch-check-says-what-failed")

asset = "tool-linux-arm64.tar.gz"
releases = [{"tag_name": "v2.0.0-alpha.%d" % i, "assets": []} for i in range(230)] + [{"tag_name": "v1.4.0", "assets": []}]
asked = []
def github(cmd):
    url = cmd[-1]
    asked.append(url)
    q = dict(p.split("=") for p in url.split("?")[1].split("&"))
    n, page = int(q["per_page"]), int(q.get("page", 1))
    return http(cmd, 200, json.dumps(releases[(page - 1) * n : page * n]))
pkg = [{"name": "tool", "asks": "1.4.0", "origin": "github", "repo": "o/r"}]
out, _, _ = resolve(pkg, github, nix_with())
assert "no Linux release assets found in o/r@1.4.0" in out["packages"][0]["detail"], out["packages"][0]
asked.clear()
pkg[0]["asks"] = "9.9.9"
out, _, _ = resolve(pkg, github, nix_with())
assert out["packages"][0]["status"] == "not_found" and len(asked) <= 10, (out["packages"][0], len(asked))
for asks in ("1.4.0", "latest"):
    pkg[0]["asks"] = asks
    out, _, _ = resolve(pkg, lambda cmd: http(cmd, 403, "{}"), nix_with())
    assert out["packages"][0]["status"] == "download_failed" and "403" in out["packages"][0]["detail"], out["packages"][0]
    out, _, _ = resolve(pkg, lambda cmd: http(cmd, 404, "{}"), nix_with())
    assert out["packages"][0]["status"] == "not_found", out["packages"][0]
print("old-releases-are-found")

names = ["aa", "bb", "sets", "zz"]
pkgs = [{"name": n, "asks": "latest", "origin": "nixpkgs"} for n in names]
out, _, _ = resolve(pkgs, no_github, nix_with(bad=("sets",)))
got = {p["name"]: p["status"] for p in out["packages"]}
assert got == {"aa": "ok", "bb": "ok", "sets": "download_failed", "zz": "ok"}, got
out, _, _ = resolve([dict(pkgs[0], name=n) for n in ("aa", "old-tool", "setPackages")], no_github, nix_with())
got = {p["name"]: (p["status"], p.get("detail", "")) for p in out["packages"]}
assert got["aa"][0] == "ok" and got["old-tool"][0] == "not_found", got
assert "use 'new-tool'" in got["old-tool"][1] and "not a package" in got["setPackages"][1], got
# Nothing evaluates: every package is not tried one by one.
nix = nix_with(broken=True)
out, _, _ = resolve(pkgs, no_github, nix)
assert all(p["status"] == "download_failed" for p in out["packages"])
assert len(nix.evals) <= 4, len(nix.evals)
print("one-bad-package-is-named")

# What the cache holds is prebuilt, whether or not it answered when it was asked for all at once.
# When it did, only what it lacks is looked at alone.
for silent, alone in ((False, {"bb"}), (True, {"aa", "bb"})):
    nix = nix_with(cache_silent=silent, built=("bb",))
    out, _, _ = resolve([dict(pkgs[0], name=n) for n in ("aa", "bb")], no_github, nix)
    assert set(nix.looked_at) == alone, (silent, nix.looked_at)
    got = {p["name"]: p["arm64"] for p in out["packages"]}
    assert got["aa"] == {"prebuilt": True, "downloads": []}, (silent, got)
    assert got["bb"] == {"prebuilt": False, "downloads": ["https://example.com/src.tar.gz"]}, (silent, got)
print("a-silent-cache-changes-no-lock")

out, said, code = resolve([{"name": "tool", "asks": "latest", "origin": "nixpkgs"}], no_github, nix_with(meta_fails=True))
assert out is None and code == 1, (out, code)
assert "Could not resolve host" in said, said
print("a-failed-command-says-why")
