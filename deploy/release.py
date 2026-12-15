"""Build the five application images from Git objects and record their identity."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
CONTEXTS = {
    "hospital-web": "hospital-web",
    "hospital-gateway-api": "springboot-gateway-api",
    "hospital-user-api": "springboot-user-api",
    "hospital-api": ".",
    "hospital-jwks-api": "springboot-jwks-api",
}
CHILDREN = ("hospital-web", "springboot-user-api", "springboot-hospital-api", "springboot-jwks-api")
DIGEST = r"sha256:[0-9a-f]{64}"


def output(*args, cwd=ROOT):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def run(*args, cwd=ROOT, **kwargs):
    subprocess.run(args, cwd=cwd, check=True, **kwargs)


def provenance(revision, verify_checkout=False):
    if not re.fullmatch(r"[0-9a-f]{40}", revision):
        raise SystemExit("Supply the complete root commit SHA")
    if output("git", "rev-parse", revision + "^{commit}") != revision:
        raise SystemExit("Unknown root commit")
    submodules = {}
    for child in CHILDREN:
        entry = output("git", "ls-tree", revision, "--", child).split()
        if len(entry) != 4 or entry[:2] != ["160000", "commit"]:
            raise SystemExit(f"Missing gitlink: {child}")
        submodules[child] = entry[2]
        if verify_checkout and output("git", "-C", child, "rev-parse", "HEAD") != entry[2]:
            raise SystemExit(f"Checkout does not match recorded gitlink: {child}")
    return {"root": revision, "submodules": submodules}


def migrations(tree):
    result = {}
    for engine, service in (("postgres", "hospital"), ("mysql", "user")):
        files = {}
        for path in (tree / "db" / "migration" / service).glob("V*__*.sql"):
            version = re.fullmatch(r"V(\d+)__.+\.sql", path.name)
            if not version or version[1] in files:
                raise SystemExit(f"Unsupported or duplicate migration: {path.name}")
            files[version[1]] = {"file": path.name, "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}
        result[engine] = {"latest": str(max(map(int, files))), "files": files}
    return result


def export(repo, revision, destination, archive):
    destination.mkdir(parents=True, exist_ok=True)
    run("git", "-C", str(repo), "archive", "--format=tar", "-o", str(archive), revision)
    run("tar", "-xf", str(archive), "-C", str(destination))
    archive.unlink()


def write(path, data):
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")


def build(args):
    meta = provenance(args.revision)
    if args.jwks_candidate:
        if not re.fullmatch(r"[0-9a-f]{40}", args.jwks_candidate) or args.registry:
            raise SystemExit("A JWKS candidate requires a full SHA and a local-only build")
        meta["jwksCandidate"] = args.jwks_candidate
    folder = args.destination.resolve()
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,45}", folder.name):
        raise SystemExit("Use a lowercase alphanumeric release directory name")
    if args.registry and not re.fullmatch(r"[a-z0-9.:-]+(?:/[a-z0-9._-]+)+", args.registry):
        raise SystemExit("Use an explicit authorized registry and namespace")
    folder.mkdir(parents=True)
    tree = folder / "source"
    export(ROOT, args.revision, tree, folder / "source.tar")
    for child, pin in meta["submodules"].items():
        effective = meta.get("jwksCandidate", pin) if child == "springboot-jwks-api" else pin
        export(ROOT / child, effective, tree / child, folder / "source.tar")
    meta.update(format=1, platform="linux/amd64", migrations=migrations(tree), images={})
    # Export exact app and database inputs. The integration workflows are allowed
    # to exercise an older revision while using the current deployment tooling.
    for service, context in CONTEXTS.items():
        tag = f"{args.registry or 'hospital-release'}/{service}:{args.revision}"
        if not args.registry:
            tag += "-" + folder.name
        metadata = folder / (service + "-build.json")
        command = ["docker", "build", "--metadata-file", str(metadata),
                   "--platform", meta["platform"], "--tag", tag]
        if service == "hospital-api":
            command += ["-f", "springboot-hospital-api/Dockerfile"]
        run(*command, context, cwd=tree)
        image_id = output("docker", "image", "inspect", "--format", "{{.Id}}", tag)
        build_digest = json.loads(metadata.read_text(encoding="utf-8"))["containerimage.digest"]
        if not re.fullmatch(DIGEST, build_digest):
            raise SystemExit(f"Invalid BuildKit manifest digest for {service}")
        entry = {"localImage": tag, "imageId": image_id, "buildManifestDigest": build_digest}
        if args.registry:
            pushed = output("docker", "push", tag)
            matches = re.findall(r"digest: (" + DIGEST + r")", pushed)
            if len(matches) != 1:
                raise SystemExit(f"Could not read pushed digest for {service}")
            entry["registryImage"] = tag.rsplit(":", 1)[0] + "@" + matches[0]
            run("docker", "pull", "--platform", meta["platform"], entry["registryImage"])
            if output("docker", "image", "inspect", "--format", "{{.Id}}", entry["registryImage"]) != image_id:
                raise SystemExit(f"Published config digest mismatch for {service}")
        meta["images"][service] = entry
    write(folder / "release.json", meta)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("revision")
    parser.add_argument("--verify-checkout", action="store_true")
    parser.add_argument("--destination", type=Path)
    parser.add_argument("--registry", help="Publish explicitly to this authorized registry namespace")
    parser.add_argument("--jwks-candidate")
    args = parser.parse_args()
    if args.destination:
        build(args)
    else:
        print(json.dumps(provenance(args.revision, args.verify_checkout), indent=2))


if __name__ == "__main__":
    main()
