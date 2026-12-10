#!/usr/bin/env python3
"""Fetch the Amp-only parts of Amp's orb image, without Docker, and record their layer digests.

    python3 -I fetch-upstream.py [--ref IMAGE] [--out DIR] [--check]

Reads the image from the registry anonymously and keeps only these layers, found by the build
step that made them (the image's history):

    install-tools   COPY arm64/install-tools.sh   -> upstream/install-tools.sh (pinned tool versions + sha256s)
    rootfs          COPY ./rootfs /                -> upstream/rootfs/  (amp-* units, helpers, user dotfiles)
    smoke-test      COPY arm64/smoke-test.sh       -> upstream/amp-arm64-smoke-test
    amp-wayland     COPY /opt/amp-wayland          -> upstream/amp-wayland.tar.gz (the Desktop stack, as the layer)

It also writes upstream/history.txt (every build step, in order), upstream/recipe.json (the apt packages,
npm globals, build arguments and Python version those steps install) and upstream/MANIFEST.json.

--check fetches nothing: it compares the live image's tracked layers, and its build steps and ENV, with
MANIFEST.json and exits 0 when they are unchanged, 10 when any changed (rebuild the golden VM),
so a daily job can call it. The image
digest itself changes with every Amp release because the image carries the amp binary; the tracked
layers change only when Amp changes the orb runtime.
"""
import argparse, gzip, hashlib, io, json, os, re, shutil, sys, tarfile, urllib.request

DEFAULT_REF = "us-central1-docker.pkg.dev/amp-prod-0/amp-orb/amp-orb-arm64:latest"
TRACKED = {  # name -> substring of the history step that created the layer
    "install-tools": "COPY arm64/install-tools.sh",
    "rootfs": "COPY ./rootfs /",
    "smoke-test": "COPY arm64/smoke-test.sh",
    "amp-wayland": "COPY /opt/amp-wayland",
}
ACCEPT = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])


def parse_ref(ref):
    host, _, rest = ref.partition("/")
    if "@" in rest:
        repo, _, tag = rest.partition("@")
    else:
        repo, _, tag = rest.rpartition(":") if ":" in rest else (rest, "", "latest")
    return host, repo, tag


class Registry:
    def __init__(self, host, repo):
        self.base = f"https://{host}/v2/{repo}"
        self.token = None
        try:
            with urllib.request.urlopen(
                f"https://{host}/v2/token?scope=repository:{repo}:pull&service={host}", timeout=30
            ) as r:
                self.token = json.load(r).get("token")
        except Exception:
            pass  # public registries also answer without a token

    def get(self, path, accept=None):
        req = urllib.request.Request(self.base + path)
        if self.token:
            req.add_header("Authorization", f"Bearer {self.token}")
        if accept:
            req.add_header("Accept", accept)
        return urllib.request.urlopen(req, timeout=600)

    def manifest(self, ref):
        with self.get(f"/manifests/{ref}", ACCEPT) as r:
            return json.load(r), r.headers.get("Docker-Content-Digest")

    def blob(self, digest):
        with self.get(f"/blobs/{digest}") as r:
            return r.read()


def resolve(reg, tag):
    m, digest = reg.manifest(tag)
    if "manifests" in m:  # an index: pick linux/arm64
        for d in m["manifests"]:
            p = d.get("platform", {})
            if p.get("os") == "linux" and p.get("architecture") == "arm64":
                m, _ = reg.manifest(d["digest"])
                break
        else:
            sys.exit("no linux/arm64 image in the index")
    return m, digest


def tracked_layers(reg, m):
    config = json.loads(reg.blob(m["config"]["digest"]))
    steps = [h for h in config["history"] if not h.get("empty_layer")]
    if len(steps) != len(m["layers"]):
        sys.exit(f"history has {len(steps)} layer steps but the manifest has {len(m['layers'])} layers")
    found = {}
    for step, layer in zip(steps, m["layers"]):
        for name, needle in TRACKED.items():
            if needle in step.get("created_by", ""):
                found[name] = {"digest": layer["digest"], "size": layer["size"], "step": step["created_by"][:120]}
    missing = set(TRACKED) - set(found)
    if missing:
        sys.exit(f"build steps not found in the image (Amp changed its Dockerfile?): {sorted(missing)}")
    return config, found


def recipe_from_history(config):
    """What the image's own build steps install, so the golden VM's lists follow Amp's image."""
    steps = [h.get("created_by", "") for h in config["history"]]
    apt, args, npm = [], {}, []
    for s in steps:
        for m in re.finditer(r"\bARG (\w+)=(\S+)", s):
            args[m.group(1)] = m.group(2)
        for m in re.finditer(r"\|\d+ ((?:\w+=\S+ )+)", s):  # RUN |3 A=1 B=2 /bin/sh -c ...
            for kv in m.group(1).split():
                k, _, v = kv.partition("=")
                args.setdefault(k, v)
        for m in re.finditer(r"npm install -g ([^&;]+)", s):
            npm += [t for t in m.group(1).split() if "@" in t and not t.startswith("-")]
        if "docker-ce" in s:
            continue  # the golden VM adds Docker's repo itself
        for seg in re.findall(r"apt-get install ([^&;]+)", s):
            for tok in seg.split("$(")[0].replace("\\", " ").split():  # stop at a $(...) choice
                if re.fullmatch(r"[a-z0-9][a-z0-9.+-]+", tok):
                    apt.append(tok)
        if "default-libmysqlclient-dev" in s:
            apt.append("default-libmysqlclient-dev")
    seen = []
    for t in apt:
        if t not in seen and t not in ("gh",):  # gh: install-tools.sh replaces Debian's with a pinned release
            seen.append(t)
    resolved_npm = []
    for spec in npm:  # pnpm@${PNPM_VERSION} -> pnpm@12.0.0
        resolved_npm.append(re.sub(r"\$\{(\w+)\}", lambda m: args.get(m.group(1), m.group(0)), spec))
    return {"apt": seen, "npm_global": resolved_npm, "build_args": args,
            "python_version": next((re.sub(r"^ENV PYTHON_VERSION=", "", s) for s in steps if s.startswith("ENV PYTHON_VERSION=")), None)}


def layer_tar(data):
    return tarfile.open(fileobj=io.BytesIO(data), mode="r:*")  # gzip or zstd-less tar


def layer_contents(data):
    """SHA-256 of what a layer holds: each entry's name, type, mode, owner, size, link and file hash.
    Leaves out timestamps, which Amp's build stamps anew each time, so an unchanged layer keeps it."""
    entries, t = [], layer_tar(data)
    for m in t.getmembers():
        h = hashlib.sha256(t.extractfile(m).read()).hexdigest() if m.isfile() else ""
        entries.append([m.name, m.type.decode(), m.mode, m.uid, m.gid, m.size, m.linkname, h])
    return hashlib.sha256(json.dumps(sorted(entries)).encode()).hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ref", default=DEFAULT_REF)
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "upstream"))
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()

    host, repo, tag = parse_ref(a.ref)
    reg = Registry(host, repo)
    m, image_digest = resolve(reg, tag)
    config, found = tracked_layers(reg, m)

    # Every build step but the base image's ADD (Debian's own updates), plus the image's ENV: any change to
    # Amp's Dockerfile, not just its package lists. Unchanged across Amp releases that only move the binary.
    build = [h.get("created_by", "") for h in config["history"]][1:] + (config.get("config", {}).get("Env") or [])
    recipe_hash = hashlib.sha256(json.dumps(build).encode()).hexdigest()
    manifest_path = os.path.join(a.out, "MANIFEST.json")
    if a.check:
        saved = json.load(open(manifest_path))
        old = saved["layers"]
        # A new layer digest alone isn't a change: compare what the layers hold. A manifest from before
        # "contents" was recorded has only the digest, so fetch that layer too.
        changed = []
        for n in TRACKED:
            if old.get(n, {}).get("digest") == found[n]["digest"]:
                continue
            was = old.get(n, {}).get("contents") or (n in old and layer_contents(reg.blob(old[n]["digest"])))
            if was != layer_contents(reg.blob(found[n]["digest"])):
                changed.append(n)
        if saved.get("build_steps_sha256") != recipe_hash:
            changed.append("build-steps")  # Amp changed its Dockerfile (a step or an ENV)
        print(json.dumps({"image": image_digest, "changed": changed}))
        sys.exit(10 if changed else 0)

    os.makedirs(a.out, exist_ok=True)
    tmp = a.out + ".tmp"
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)

    blobs = {n: reg.blob(found[n]["digest"]) for n in TRACKED}
    for n in TRACKED:
        found[n]["contents"] = layer_contents(blobs[n])

    t = layer_tar(blobs["install-tools"])
    with open(os.path.join(tmp, "install-tools.sh"), "wb") as f:
        f.write(t.extractfile("tmp/install-tools.sh").read())

    t = layer_tar(blobs["smoke-test"])
    with open(os.path.join(tmp, "amp-arm64-smoke-test"), "wb") as f:
        f.write(t.extractfile("usr/local/bin/amp-arm64-smoke-test").read())

    t = layer_tar(blobs["rootfs"])
    for member in t.getmembers():  # small, known layer; refuse anything odd
        if member.name.startswith("/") or ".." in member.name.split("/") or not (member.isfile() or member.isdir()):
            sys.exit(f"unexpected entry in the rootfs layer: {member.name}")
    t.extractall(os.path.join(tmp, "rootfs"), filter="data")

    data = blobs["amp-wayland"]
    names = layer_tar(data).getnames()
    if not names or any(not (n.rstrip("/") == "opt" or n.startswith("opt/amp-wayland")) for n in names):
        sys.exit("the amp-wayland layer holds more than /opt/amp-wayland")
    with open(os.path.join(tmp, "amp-wayland.tar.gz"), "wb") as f:
        f.write(data if data[:2] == b"\x1f\x8b" else gzip.compress(data))

    with open(os.path.join(tmp, "history.txt"), "w") as f:
        for h in config["history"]:
            f.write(h.get("created_by", "") + "\n")
    with open(os.path.join(tmp, "recipe.json"), "w") as f:
        json.dump(recipe_from_history(config), f, indent=2)
        f.write("\n")
    labels = config.get("config", {}).get("Labels") or {}
    with open(os.path.join(tmp, "MANIFEST.json"), "w") as f:
        json.dump({"ref": a.ref, "image": image_digest, "labels": labels, "build_steps_sha256": recipe_hash,
                   "layers": found}, f, indent=2)
        f.write("\n")

    os.chmod(os.path.join(tmp, "install-tools.sh"), 0o755)
    os.chmod(os.path.join(tmp, "amp-arm64-smoke-test"), 0o755)
    shutil.rmtree(a.out, ignore_errors=True)
    os.rename(tmp, a.out)
    print(f"{image_digest}  ->  {a.out}")
    for n, l in found.items():
        print(f"  {n:13} {l['digest'][:19]}  {l['size']:>10}")


if __name__ == "__main__":
    main()
