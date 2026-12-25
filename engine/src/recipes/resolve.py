import fnmatch, hashlib, json, os, re, subprocess, sys, tempfile, urllib.parse

NIX = os.environ["NIX_BIN"]
NIX_FLAGS = ["--extra-experimental-features", "nix-command flakes"]
DIR = "/var/lib/ravine/recipe"

def run(cmd, check=True):
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace")
    if check and p.returncode != 0:
        # The log is all a person sees of a resolve that ends here.
        print(f"ravine-resolve: {' '.join(cmd[:1] + cmd[3:])} failed: {p.stderr.strip()[-600:]}", flush=True)
        sys.exit(1)
    return p

def github(path):
    """GitHub's answer to `path` of its API: the status, 0 when none came, and the body or why."""
    p = run(["curl", "--proto", "=https", "--tlsv1.2", "-sSL", "-w", "\n%{http_code}", "-H", "Accept: application/vnd.github+json", "https://api.github.com/" + path], check=False)
    if p.returncode != 0:
        return 0, p.stderr.strip()[-300:] or f"curl ended with {p.returncode}"
    body, _, code = p.stdout.rpartition("\n")
    return int(code), body

def no_answer(code, body):
    """Why an answer of GitHub that is neither the thing asked nor its absence is none."""
    if code in (403, 429):
        return f"GitHub answered {code}: it takes a limited number of requests an hour from one address, so try again later"
    return f"GitHub answered {code}" if code else f"GitHub did not answer: {body}"

def flake_meta(ref):
    p = run([NIX, *NIX_FLAGS, "flake", "metadata", "--json", ref])
    d = json.loads(p.stdout)
    locked = d.get("locked", {})
    return locked["rev"], locked["narHash"]

def check_on_branch(rev, branch):
    """Whether commit `rev` is on `branch`, and why that could not be told when it could not."""
    code, body = github(f"repos/NixOS/nixpkgs/compare/{branch}...{rev}?per_page=1")
    if code == 404:
        return False, ""
    if code != 200:
        return False, no_answer(code, body)
    data = json.loads(body)
    return data.get("status") in ("behind", "identical") and data.get("ahead_by") == 0, ""

def nix_error(stderr):
    """What Nix says went wrong, without its trace."""
    lines = [ln.strip() for ln in stderr.splitlines() if ln.strip() and not set(ln.strip()) <= {"^", "~"}]
    at = max((i for i, ln in enumerate(lines) if ln.startswith("error:") and ln != "error:"), default=0)
    return " | ".join(lines[at:])[:400]

def eval_nixpkgs_batch(rev, nar_hash, attrs, nix_sys, probed=False):
    """What nixpkgs holds for each of `attrs`. A name whose value fails alone says so for itself:
    the others are evaluated without it."""
    if not attrs:
        return {}
    ref = f"github:NixOS/nixpkgs/{rev}?narHash={nar_hash}"
    nix_attrs = "[" + " ".join(json.dumps(a) for a in attrs) + "]"
    expr = (
        'let pkgs = import (builtins.getFlake ' + json.dumps(ref) + ') '
        '{ system = ' + json.dumps(nix_sys) + '; config.allowUnfree = true; }; '
        'isPkgUnfree = p: let meta = p.meta or {}; lic = meta.license or {}; in '
        '  (meta.unfree or false) || (if builtins.isList lic then builtins.any (x: !(x.free or true)) lic else if builtins.isAttrs lic then !(lic.free or true) else false); '
        'collectUnfree = depth: p: if depth <= 0 || !(builtins.isAttrs p) then [] else '
        '  let self = if isPkgUnfree p then [ (pkgs.lib.getName p) ] else []; '
        '      inputs = (p.buildInputs or []) ++ (p.propagatedBuildInputs or []) ++ (p.nativeBuildInputs or []) ++ (p.depsTargetTarget or []); '
        '      sub = builtins.concatMap (x: if builtins.isAttrs x && (x ? drvPath) then collectUnfree (depth - 1) x else []) inputs; '
        '  in self ++ sub; '
        'evalOne = attr: let '
        '  parts = builtins.filter builtins.isString (builtins.split "\\\\." attr); '
        # A name nixpkgs retired throws what took its place as soon as it is looked at.
        '  at = builtins.tryEval (builtins.foldl\' (acc: k: if acc != null && builtins.isAttrs acc && builtins.hasAttr k acc then acc.${k} else null) pkgs parts); '
        '  val = at.value; '
        'in if !at.success then { found = false; refused = true; } else if val == null then { found = false; } else '
        'if !(builtins.isAttrs val && val ? drvPath) then { found = false; other = true; } else '
        'let res = builtins.tryEval ( '
        '  let unfree_names = pkgs.lib.unique (collectUnfree 4 val); '
        '      isUnfree = (builtins.length unfree_names) > 0; '
        '      drv = builtins.unsafeDiscardStringContext val.drvPath; '
        '      out = builtins.unsafeDiscardStringContext val.outPath; '
        '      ver = val.version or (builtins.parseDrvName (val.name or "")).version; '
        '  in builtins.seq drv (builtins.seq out { found = true; version = ver; unfree = isUnfree; inherit unfree_names drv out; }) '
        '); in if res.success then res.value else { found = false; refused = true; }; '
        'in builtins.listToAttrs (map (a: { name = a; value = evalOne a; }) ' + nix_attrs + ')'
    )
    p = run([NIX, *NIX_FLAGS, "eval", "--impure", "--json", "--expr", expr], check=False)
    if p.returncode != 0:
        err = nix_error(p.stderr)
        print(f"ravine-resolve: nix eval failed ({nix_sys}): {err}", flush=True)
        # When not even the package every other is made with evaluates, the fault is no one name's.
        if len(attrs) > 1 and not probed and "err" in eval_nixpkgs_batch(rev, nar_hash, ["stdenv"], nix_sys).get("stdenv", {}):
            return {a: {"found": False, "err": err} for a in attrs}
        if len(attrs) > 1:
            half = len(attrs) // 2
            return {
                **eval_nixpkgs_batch(rev, nar_hash, attrs[:half], nix_sys, True),
                **eval_nixpkgs_batch(rev, nar_hash, attrs[half:], nix_sys, True),
            }
        return {a: {"found": False, "err": err} for a in attrs}
    out = json.loads(p.stdout)
    for name, info in out.items():
        if info.get("refused"):
            info["err"] = why_refused(rev, nar_hash, name, nix_sys)
    return out

def why_refused(rev, nar_hash, attr, nix_sys):
    """What nixpkgs says of a package it does not evaluate: retired, insecure, broken, or not for
    this system."""
    ref = f"github:NixOS/nixpkgs/{rev}?narHash={nar_hash}"
    path = ".".join(json.dumps(k) for k in attr.split("."))
    expr = "(import (builtins.getFlake " + json.dumps(ref) + ") { system = " + json.dumps(nix_sys) + "; config.allowUnfree = true; })." + path + ".drvPath"
    p = run([NIX, *NIX_FLAGS, "eval", "--impure", "--json", "--expr", expr], check=False)
    return nix_error(p.stderr) or "nixpkgs does not evaluate it"

def batch_cached(out_paths):
    if not out_paths:
        return set()
    p = run([NIX, *NIX_FLAGS, "path-info", "--store", "https://cache.nixos.org", "--json", *out_paths], check=False)
    if not p.stdout.strip():
        return set()
    try:
        data = json.loads(p.stdout)
    except Exception:
        return set()
    if isinstance(data, dict):
        return {k for k, v in data.items() if v is not None}
    if isinstance(data, list):
        return {x["path"] for x in data if isinstance(x, dict) and x.get("path")}
    return set()

def inspect_uncached(drv_path):
    p = run([NIX, *NIX_FLAGS, "build", "--dry-run", "--option", "extra-platforms", "aarch64-linux x86_64-linux", f"{drv_path}^*"], check=False)
    if p.returncode != 0:
        lines = [ln.strip() for ln in p.stderr.splitlines() if ln.strip()]
        err = " | ".join(lines)[:300] or f"exit {p.returncode}"
        return False, [], f"dry-run failed for {drv_path}: {err}"
    to_build = []
    in_build = False
    for line in (p.stderr + "\n" + p.stdout).splitlines():
        if "will be built:" in line:
            in_build = True
            continue
        if in_build:
            s = line.strip()
            if s.startswith("/nix/store/") and s.endswith(".drv"):
                to_build.append(s)
            else:
                in_build = False
    if not to_build:
        return True, [], ""
    downloads = []
    non_fod = 0
    for drv in to_build:
        sp = run([NIX, *NIX_FLAGS, "derivation", "show", drv], check=False)
        if sp.returncode != 0:
            return False, [], f"could not inspect derivation {drv}"
        shown = json.loads(sp.stdout)
        for _, body in shown.items():
            outs = body.get("outputs", {})
            env = body.get("env", {})
            sa = {}
            if isinstance(body.get("structuredAttrs"), dict):
                sa = body["structuredAttrs"]
            elif isinstance(env.get("__json"), str) and env["__json"]:
                try:
                    parsed_sa = json.loads(env["__json"])
                    if isinstance(parsed_sa, dict):
                        sa = parsed_sa
                except Exception:
                    pass
            is_fod = any(isinstance(v, dict) and v.get("hash") for v in outs.values())
            if is_fod:
                urls = []
                raw_urls = sa.get("urls") if "urls" in sa else env.get("urls")
                if isinstance(raw_urls, list):
                    urls.extend(u for u in raw_urls if isinstance(u, str))
                elif isinstance(raw_urls, str) and raw_urls.strip():
                    urls.extend(raw_urls.split())
                raw_url = sa.get("url") if "url" in sa else env.get("url")
                if not urls and isinstance(raw_url, str) and raw_url.strip():
                    urls.append(raw_url.strip())
                if not urls:
                    return False, [], f"uncached fetch derivation {drv} states no download URL (env={sorted(env.keys())[:8]}, sa={sorted(sa.keys())[:8]})"
                first_https = next((u for u in urls if u.startswith("https://")), None)
                if not first_https:
                    return False, [], f"uncached fetch derivation {drv} has no https URL"
                if first_https not in downloads:
                    downloads.append(first_https)
            else:
                non_fod += 1
    if non_fod > 4 or not downloads:
        return False, [], f"requires building {non_fod} uncached derivation(s) from source"
    return True, downloads, ""

def download_and_hash(url):
    with tempfile.TemporaryDirectory() as td:
        hdr = os.path.join(td, "headers.txt")
        proc = subprocess.Popen(
            ["curl", "--proto", "=https", "--tlsv1.2", "-fsSL", "-D", hdr, url],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        h = hashlib.sha256()
        assert proc.stdout is not None
        for chunk in iter(lambda: proc.stdout.read(256 * 1024), b""):
            h.update(chunk)
        proc.stdout.close()
        stderr_bytes = proc.stderr.read() if proc.stderr is not None else b""
        if proc.stderr is not None:
            proc.stderr.close()
        if proc.wait() != 0:
            return None, [], stderr_bytes.decode("utf-8", errors="replace").strip()[-300:]
        hosts = []
        u_host = urllib.parse.urlparse(url).hostname
        if u_host:
            hosts.append(u_host.lower())
        with open(hdr, "r", errors="replace") as f:
            for line in f:
                if line.lower().startswith("location:"):
                    loc = line.split(":", 1)[1].strip()
                    lh = urllib.parse.urlparse(loc).hostname
                    if lh and lh.lower() not in hosts:
                        hosts.append(lh.lower())
        return h.hexdigest(), hosts, ""

def strip_tag_version(tag):
    m = re.search(r"(\d+\.\d[\w.+-]*)$", tag)
    return m.group(1) if m else tag.lstrip("v")

def match_github_asset(assets, arch, pattern):
    bad_ext = (".sha256", ".sha256sum", ".sig", ".asc", ".sbom", ".deb", ".rpm", ".apk", ".dmg", ".pkg", ".msi", ".exe", ".appimage", ".zsync", ".txt", ".json")
    bad_os = ("darwin", "macos", "osx", "apple", "windows", "win32", "win64", "freebsd", "openbsd", "netbsd")
    arch_tokens = ("aarch64", "arm64") if arch == "arm64" else ("x86_64", "amd64", "x64")
    other_arch = ("x86_64", "amd64", "x64", "i386", "i686", "armv7", "armhf") if arch == "arm64" else ("aarch64", "arm64", "armv7", "armhf", "i386", "i686")
    matched = []
    for a in assets:
        name = a.get("name", "")
        low = name.lower()
        if any(low.endswith(e) for e in bad_ext):
            continue
        if any(o in low for o in bad_os):
            continue
        if pattern:
            if "{arch}" in pattern:
                if not any(fnmatch.fnmatchcase(name, pattern.replace("{arch}", t)) for t in arch_tokens):
                    continue
            elif not fnmatch.fnmatchcase(name, pattern):
                continue
        if "linux" not in low:
            continue
        if not any(t in low for t in arch_tokens):
            continue
        if any(t in low for t in other_arch):
            continue
        matched.append(a)
    return matched

def resolve_github(pkg):
    repo = pkg["repo"]
    asks = pkg["asks"]
    pat = pkg.get("asset")
    def refused(code, body, absent):
        if code == 404:
            return {"name": pkg["name"], "status": "not_found", "detail": absent}
        return {"name": pkg["name"], "status": "download_failed", "detail": no_answer(code, body)}
    if asks == "latest":
        code, body = github(f"repos/{repo}/releases/latest")
        if code != 200:
            return refused(code, body, f"{repo} has no latest release on GitHub")
        rel = json.loads(body)
    else:
        rel = None
        # GitHub lists the newest first, a thousand at most.
        for page in range(1, 11):
            code, body = github(f"repos/{repo}/releases?per_page=100&page={page}")
            if code != 200:
                return refused(code, body, f"{repo} is not a repository GitHub shows")
            listed = json.loads(body)
            rel = next((r for r in listed if strip_tag_version(r.get("tag_name", "")) == asks), None)
            if rel is not None or len(listed) < 100:
                break
        if rel is None:
            return {"name": pkg["name"], "status": "not_found", "detail": f"no GitHub release matching {asks} in {repo}"}
    ver = strip_tag_version(rel.get("tag_name", ""))
    assets = rel.get("assets", [])
    res = {"name": pkg["name"], "status": "ok", "version": ver}
    any_arch = False
    for arch in ("arm64", "x86_64"):
        cands = match_github_asset(assets, arch, pat)
        if len(cands) > 1:
            names = ", ".join(c["name"] for c in cands[:6])
            return {"name": pkg["name"], "status": "ambiguous_asset", "detail": f"multiple {arch} assets matched: {names}"}
        if len(cands) == 1:
            dl_url = cands[0]["browser_download_url"]
            sha, hosts, err = download_and_hash(dl_url)
            if not sha:
                return {"name": pkg["name"], "status": "download_failed", "detail": err or f"failed to download {dl_url}"}
            res[arch] = {"url": dl_url, "sha256": sha, "hosts": hosts}
            any_arch = True
    if not any_arch:
        return {"name": pkg["name"], "status": "not_found", "detail": f"no Linux release assets found in {repo}@{ver}"}
    return res

with open(os.path.join(DIR, "request.json")) as f:
    req = json.load(f)

branch = req["branch"]

def write_out(out):
    tmp = os.path.join(DIR, "resolved.json.tmp")
    with open(tmp, "w") as f:
        json.dump(out, f, indent=2)
        f.write("\n")
    os.replace(tmp, os.path.join(DIR, "resolved.json"))
    print("ravine-resolve: done")

if "check" in req:
    # A lock from elsewhere: only whether its commits are on the branch is asked. The first
    # GitHub does not answer ends it, as each of the others would be waited for in turn.
    answers = []
    for rev in req["check"]:
        try:
            on_branch, unknown = check_on_branch(rev, branch)
        except (ValueError, AttributeError):
            on_branch, unknown = False, "GitHub's answer could not be read"
        answers.append({"rev": rev, "on_branch": on_branch, "detail": unknown})
        if not on_branch:
            break
    write_out({"checked_commits": answers})
    sys.exit(0)

head_rev, head_hash = flake_meta(f"github:NixOS/nixpkgs/{branch}")
explicit_map = {}
explicit_out = []
branch_rejected = False
for pkg in req["packages"]:
    if pkg["origin"] == "nixpkgs" and pkg.get("rev"):
        r = pkg["rev"]
        if r not in explicit_map:
            ok_branch, unknown = check_on_branch(r, branch)
            if not ok_branch:
                explicit_map[r] = (r, "", False)
                explicit_out.append({"rev": r, "nar_hash": "", "on_branch": False, "detail": unknown})
                branch_rejected = True
            else:
                er, eh = flake_meta(f"github:NixOS/nixpkgs/{r}")
                explicit_map[r] = (er, eh, True)
                explicit_out.append({"rev": er, "nar_hash": eh, "on_branch": True})

# Batch-evaluate all nixpkgs packages per (commit, arch) so nixpkgs is imported at most twice per commit.
eval_cache = {}
if not branch_rejected:
    by_commit = {}
    for pkg in req["packages"]:
        if pkg["origin"] == "nixpkgs":
            if pkg.get("rev"):
                rev, nar_hash, _ = explicit_map[pkg["rev"]]
            else:
                rev, nar_hash = head_rev, head_hash
            by_commit.setdefault((rev, nar_hash), []).append(pkg["name"])
    for (rev, nar_hash), attrs in by_commit.items():
        for arch, nix_sys in (("arm64", "aarch64-linux"), ("x86_64", "x86_64-linux")):
            eval_cache[(rev, arch)] = eval_nixpkgs_batch(rev, nar_hash, attrs, nix_sys)

cached_outs = set()
if eval_cache:
    all_outs = list(dict.fromkeys(
        info["out"]
        for per_pkg in eval_cache.values()
        for info in per_pkg.values()
        if info.get("found") and info.get("out")
    ))
    cached_outs = batch_cached(all_outs)

pkg_out = []
for pkg in ([] if branch_rejected else req["packages"]):
    origin = pkg["origin"]
    if origin == "nixpkgs":
        if pkg.get("rev"):
            rev, nar_hash, _ = explicit_map[pkg["rev"]]
        else:
            rev, nar_hash = head_rev, head_hash
        entry = {"name": pkg["name"], "status": "ok", "rev": rev, "unfree": False, "unfree_names": []}
        unfree_seen = set()
        found_any = False
        failed = None
        for arch, nix_sys in (("arm64", "aarch64-linux"), ("x86_64", "x86_64-linux")):
            info = eval_cache.get((rev, arch), {}).get(pkg["name"], {"found": False})
            if not info.get("found"):
                continue
            found_any = True
            entry["version"] = info["version"]
            if info.get("unfree"):
                entry["unfree"] = True
                for un in info.get("unfree_names", []):
                    if isinstance(un, str) and un and un not in unfree_seen:
                        unfree_seen.add(un)
                        entry["unfree_names"].append(un)
            if info["out"] in cached_outs:
                entry[arch] = {"prebuilt": True, "downloads": []}
            else:
                ok_dl, dls, reason = inspect_uncached(info["drv"])
                if not ok_dl:
                    failed = {"name": pkg["name"], "status": "unstated_downloads", "detail": reason}
                    break
                # With no download there is nothing to build: the cache holds it, and did not say so
                # when it was asked for all of them at once.
                entry[arch] = {"prebuilt": not dls, "downloads": dls}
        if failed:
            pkg_out.append(failed)
        elif not found_any:
            err = eval_cache.get((rev, "arm64"), {}).get(pkg["name"], {}).get("err") or eval_cache.get((rev, "x86_64"), {}).get(pkg["name"], {}).get("err") or ""
            infos = [eval_cache.get((rev, arch), {}).get(pkg["name"], {}) for arch in ("arm64", "x86_64")]
            if any(i.get("refused") for i in infos):
                pkg_out.append({"name": pkg["name"], "status": "not_found", "detail": f"nixpkgs does not give {pkg['name']}: {err}"})
            elif err:
                pkg_out.append({"name": pkg["name"], "status": "download_failed", "detail": f"nix eval failed: {err}"})
            elif any(i.get("other") for i in infos):
                pkg_out.append({"name": pkg["name"], "status": "not_found", "detail": f"{pkg['name']} is in nixpkgs, but is not a package: it is a set of them, or a function"})
            else:
                pkg_out.append({"name": pkg["name"], "status": "not_found", "detail": f"attribute {pkg['name']} not found in nixpkgs"})
        else:
            pkg_out.append(entry)
    elif origin == "github":
        pkg_out.append(resolve_github(pkg))
    elif origin == "url":
        entry = {"name": pkg["name"], "status": "ok", "version": pkg["asks"] or "direct"}
        err_entry = None
        for arch in ("arm64", "x86_64"):
            u = pkg.get(arch)
            if not u:
                continue
            sha, hosts, err = download_and_hash(u)
            if not sha:
                err_entry = {"name": pkg["name"], "status": "download_failed", "detail": err or f"failed to download {u}"}
                break
            entry[arch] = {"url": u, "sha256": sha, "hosts": hosts}
        pkg_out.append(err_entry or entry)

out = {"nixpkgs_head": {"rev": head_rev, "nar_hash": head_hash}, "explicit_commits": explicit_out, "packages": pkg_out}
write_out(out)
