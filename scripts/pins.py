#!/usr/bin/env python3
"""
Writes pins.env's pins into the files that hold a copy because they can't read it: SwiftPM and Cargo take a
revision only from their own manifests, and the licence lists link the engine's commit.

    python3 scripts/pins.py            # after changing pins.env
    python3 scripts/pins.py --check    # changes nothing; fails and names each file that disagrees (the build runs it)
"""
import pathlib
import re
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
COMMIT = r"[0-9a-f]{40}"
FORMS = {
    "WEB_COMMIT": COMMIT,
    "ENGINE_TAG": r"v[0-9]+(\.[0-9]+)+\S*",
    "ENGINE_COMMIT": COMMIT,
    "AETHER_COMMIT": COMMIT,
    "RENDERER_RELEASE": r"\S+",
    "RENDERER_SHA256": r"[0-9a-f]{64}",
}
PACKAGE = (rf'(url: "https://github\.com/mickey2266/AetherEngine",\s*revision: ")[^"]*(")', "AETHER_COMMIT")
LICENCE = (r"(github\.com/mickey2266/AetherEngine/blob/)[^/]+(/LICENSE)", "AETHER_COMMIT")
COPIES = {
    "Packages/AetherEngineFeatures/Package.swift": PACKAGE,
    "Packages/AetherEngineHeights/Package.swift": PACKAGE,
    "AIOStreamsTVOS/Packages/AetherHost/Package.swift": PACKAGE,
    "AIOStreams/Sources/Support.swift": LICENCE,
    "AIOStreamsTVOS/App/Support/AppSupport.swift": LICENCE,
    "native/engine/Cargo.toml": (r'(git = "https://github\.com/AIOStreams/engine", tag = ")[^"]*(")', "ENGINE_TAG"),
}
LOCK = "native/engine/Cargo.lock"


def pins():
    found = {}
    for line in (ROOT / "pins.env").read_text().splitlines():
        if line.strip() and not line.startswith("#"):
            name, _, value = line.partition("=")
            found[name] = value
    wrong = [n for n, form in FORMS.items() if not re.fullmatch(form, found.get(n, ""))]
    wrong += [n for n in found if n not in FORMS]
    if wrong:
        sys.exit("pins.env: missing, misspelt or not in its form: " + ", ".join(wrong))
    return found


def locked(pin):
    """Whether native/engine's lockfile holds the engine's pinned release at its pinned commit, and no other."""
    sources = set(re.findall(r'"git\+https://github\.com/AIOStreams/engine\?([^"]*)"', (ROOT / LOCK).read_text()))
    return sources == {f"tag={pin['ENGINE_TAG']}#{pin['ENGINE_COMMIT']}"}


def main():
    check = sys.argv[1:] == ["--check"]
    if sys.argv[1:] and not check:
        sys.exit(__doc__.strip())
    pin = pins()
    differ = []
    for name, (pattern, key) in COPIES.items():
        path = ROOT / name
        text = path.read_text()
        new, count = re.subn(pattern, lambda m: m[1] + pin[key] + m[2], text)
        if count != 1:
            sys.exit(f"{name}: expected one place for {key}, found {count}; scripts/pins.py needs to follow it")
        if new != text:
            differ.append(name)
            if not check:
                path.write_text(new)
                print(f"{name}: {key} is now {pin[key]}")
    if check:
        if not locked(pin):
            differ.append(LOCK)
        if differ:
            sys.exit("These don't have pins.env's pins; run python3 scripts/pins.py:\n  " + "\n  ".join(differ))
        print("Every copy has pins.env's pins")
        return
    if not locked(pin):
        if not shutil.which("cargo"):
            sys.exit(f"{LOCK} needs cargo: run `cargo update -p host` in native/engine")
        subprocess.run(["cargo", "update", "-p", "host"], cwd=ROOT / "native/engine", check=True)
        if not locked(pin):
            sys.exit(f"{pin['ENGINE_TAG']} isn't at ENGINE_COMMIT {pin['ENGINE_COMMIT']}: see {LOCK}")
        print(f"{LOCK}: the engine is {pin['ENGINE_TAG']}")
    print("Every copy has pins.env's pins" if not differ else "Done")


if __name__ == "__main__":
    main()
