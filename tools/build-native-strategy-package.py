"""Build and sign one native_book_pair ReleaseArtifact for the existing Web installer."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "python"))

import release_lifecycle
import strategy_package as package


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--native-inventory", type=Path, required=True)
    parser.add_argument("--signing-key", type=Path, required=True)
    parser.add_argument("--definition-identity", required=True)
    parser.add_argument("--artifact-id", required=True)
    parser.add_argument("--release-root", type=Path, required=True)
    args = parser.parse_args()
    package.identity(args.definition_identity)
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", args.artifact_id) or args.artifact_id.lower() == "current":
        parser.error("invalid artifact ID")
    build = json.loads(args.native_inventory.read_bytes())
    pinned = (ROOT / ".zig-version").read_text(encoding="ascii").strip()
    version = subprocess.check_output([args.zig, "version"], text=True).strip()
    if version != pinned:
        parser.error(f"expected Zig {pinned}, got {version}")
    if build["zig_version"] != pinned:
        parser.error("the approved native inventory must use the project's pinned Zig")
    signing_key = args.signing_key.read_bytes()
    if len(signing_key) != 32:
        parser.error("release signing key must be 32 bytes")

    source = "src/native_strategy_library.zig"
    build_args = ["build-lib", source, "-dynamic", "-target", package.NATIVE_LIBRARY_TARGET,
                  "-O", "ReleaseSafe", "-fstrip"]
    with tempfile.TemporaryDirectory(prefix="ringwin-strategy-") as directory:
        library = Path(directory) / Path(package.NATIVE_LIBRARY_PATH).name
        subprocess.run([args.zig, *build_args, f"-femit-bin={library}"], cwd=ROOT, check=True)
        library_bytes = library.read_bytes()
    definition = next(d for d in build["definitions"] if d["name"] == "native_book_pair")
    manifest = dict(format_version=1, runtime="native_dynamic", name="native_book_pair",
                    definition_identity=args.definition_identity, abi_version=1, zig_version=version,
                    target=package.NATIVE_LIBRARY_TARGET, compatibility=definition["compatibility"],
                    config_schema=definition["config_schema"], state_schema=definition["state_schema"],
                    library_path=package.NATIVE_LIBRARY_PATH, library_sha256=hashlib.sha256(library_bytes).hexdigest())
    files = {package.NATIVE_LIBRARY_MANIFEST: package.canonical(manifest),
             package.NATIVE_LIBRARY_PATH: library_bytes}
    for kind in ("config_schema", "state_schema"):
        name = manifest[kind]["path"]
        files[name] = (ROOT / "src" / "strategy" / Path(name).name).read_bytes()
    package.validate_native_library(files, build)

    payload = io.BytesIO()
    with tarfile.open(fileobj=payload, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for name, data in sorted(files.items()):
            member = tarfile.TarInfo(name)
            member.size = len(data)
            archive.addfile(member, io.BytesIO(data))
    payload_bytes = payload.getvalue()
    source_revision = subprocess.check_output(["git", "describe", "--always", "--dirty"],
                                              cwd=ROOT, text=True).strip()
    release = dict(artifact_id=args.artifact_id, source_revision=source_revision,
                   zig_version=version, dependencies=[], build_args=build_args, test_results={},
                   schema_registry=definition["compatibility"]["schema_registry"],
                   payload_format=package.NATIVE_LIBRARY_FORMAT, payload_path="strategy-package.tar",
                   payload_sha256=hashlib.sha256(payload_bytes).hexdigest())
    release["signature"] = release_lifecycle.sign_manifest(release, signing_key)
    release_bytes = package.canonical(release)
    output = args.release_root.resolve() / args.artifact_id
    output.mkdir(parents=True, exist_ok=False)
    (output / release["payload_path"]).write_bytes(payload_bytes)
    manifest_path = output / "release-manifest.json"
    manifest_path.write_bytes(release_bytes)
    print(json.dumps(dict(manifest_path=str(manifest_path),
                          manifest_sha256=hashlib.sha256(release_bytes).hexdigest())))


if __name__ == "__main__":
    main()
