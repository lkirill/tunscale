"""Bundle dependency notices from the exact Cargo resolution for this Mac."""
import json
import subprocess
from collections import defaultdict
from pathlib import Path

target = next(line.split()[1] for line in subprocess.check_output(
    ["rustc", "-vV"], text=True).splitlines() if line.startswith("host:"))
packages = json.loads(subprocess.check_output([
    "cargo", "metadata", "--locked", "--format-version", "1",
    "--manifest-path", "tunscaled/Cargo.toml", "--filter-platform", target
]))["packages"]
texts = defaultdict(list)
prefixes = ("license", "licence", "copyright", "copying", "notice", "unlicense", "patents")
for package in sorted(packages, key=lambda p: (p["name"], p["version"])):
    name = package["name"]
    if name == "tunscaled":
        continue
    root = Path(package["manifest_path"]).parent
    if not package["source"]:
        root = next(d for d in [root, *root.parents] if d.name in ("tailscale-rs", "omnitun"))
    files = sorted(p for p in root.iterdir() if p.is_file() and p.name.lower().startswith(prefixes))
    if not files:
        if name in {"asn1-rs-impl", "etherparse", "kameo", "kameo_macros", "kameo_actors"} and "Apache-2.0" in package["license"]:
            files = [Path("LICENSE")]
        elif package["license"] == "Unlicense":
            files = [Path("licenses/UNLICENSE")]
        else:
            raise SystemExit(f"Review missing license for {name}")
    for path in files:
        text = path.read_text().strip()
        if not text:
            raise SystemExit(f"Empty notice for {name}")
        label = f"{name} {package['version']} ({package['license']})"
        if label not in texts[text]:
            texts[text].append(label)
print(Path("NOTICE").read_text())
for content, dependencies in texts.items():
    print("=" * 72, *dependencies, "", content, "", sep="\n")
