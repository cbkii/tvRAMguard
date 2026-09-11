#!/usr/bin/env python3
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
VERSION_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
REPO_SLUG = "cbkii/tvRAMguard"
UPDATE_JSON_URL = f"https://raw.githubusercontent.com/{REPO_SLUG}/main/update.json"


def parse(v: str):
    m = VERSION_RE.fullmatch(v)
    if not m:
        raise SystemExit(f"version must be MAJOR.MINOR.PATCH, got {v!r}")
    return tuple(map(int, m.groups()))


def code(v: str) -> int:
    major, minor, patch = parse(v)
    if minor > 99 or patch > 99:
        raise SystemExit("minor/patch must be <=99")
    return major * 10000 + minor * 100 + patch


def read_prop():
    vals = {}
    for line in (ROOT / "module.prop").read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            vals[k.strip()] = v.strip()
    return vals


def current():
    vals = read_prop()
    v = vals.get("version", "")
    c = int(vals.get("versionCode", "0"))
    mid = vals.get("id", "")
    if not v or not mid or c != code(v):
        raise SystemExit(f"inconsistent module.prop version metadata: {v}/{c}")
    return mid, v, c


def next_version(v: str, part: str):
    major, minor, patch = parse(v)
    if part == "major":
        major, minor, patch = major + 1, 0, 0
    elif part == "minor":
        minor, patch = minor + 1, 0
    elif part == "patch":
        patch += 1
    else:
        raise SystemExit("increment must be patch, minor or major")
    if patch > 99:
        minor, patch = minor + 1, 0
    if minor > 99:
        major, minor = major + 1, 0
    return f"{major}.{minor}.{patch}"


def replace_line(path: pathlib.Path, key: str, value: str):
    text = path.read_text()
    new, n = re.subn(
        rf"^{re.escape(key)}=.*$", f"{key}={value}", text, count=1, flags=re.M
    )
    if n != 1:
        raise SystemExit(f"could not update {key} in {path}")
    path.write_text(new)


def set_version(v: str):
    c = code(v)
    replace_line(ROOT / "module.prop", "version", v)
    replace_line(ROOT / "module.prop", "versionCode", str(c))

    data = json.loads((ROOT / "update.json").read_text())
    data["version"] = v
    data["versionCode"] = c
    data["zipUrl"] = (
        f"https://github.com/{REPO_SLUG}/releases/download/{c}/"
        f"a4_media_rm_compat-{v}.zip"
    )
    data["changelog"] = f"https://github.com/{REPO_SLUG}/releases/tag/{c}"
    (ROOT / "update.json").write_text(json.dumps(data, indent=2) + "\n")

    for name in ["a4-ram-guard.sh", "a4rg-daemon.sh"]:
        p = ROOT / name
        text = p.read_text()
        text, n = re.subn(
            r'^VERSION="[0-9]+\.[0-9]+\.[0-9]+"$',
            f'VERSION="{v}"',
            text,
            count=1,
            flags=re.M,
        )
        if n != 1:
            raise SystemExit(f"could not update VERSION in {name}")
        p.write_text(text)

    for name in ["customize.sh", "service.sh", "action.sh"]:
        p = ROOT / name
        text = p.read_text()
        if name == "action.sh":
            text = re.sub(
                r'(?<=RAM Guard )v?[0-9]+\.[0-9]+\.[0-9]+', f"v{v}", text
            )
        else:
            text = re.sub(r'v[0-9]+\.[0-9]+\.[0-9]+', f"v{v}", text)
        if name == "service.sh":
            text = re.sub(
                r'echo "version=[0-9]+\.[0-9]+\.[0-9]+"',
                f'echo "version={v}"',
                text,
            )
        p.write_text(text)

    return c


def check():
    mid, v, c = current()
    prop = read_prop()
    if prop.get("updateJson") != UPDATE_JSON_URL:
        raise SystemExit(
            "module.prop updateJson does not point to this repository: "
            f"{prop.get('updateJson')!r} != {UPDATE_JSON_URL!r}"
        )

    data = json.loads((ROOT / "update.json").read_text())
    expected_zip = (
        f"https://github.com/{REPO_SLUG}/releases/download/{c}/"
        f"{mid}-{v}.zip"
    )
    expected_changelog = f"https://github.com/{REPO_SLUG}/releases/tag/{c}"
    if data.get("version") != v or data.get("versionCode") != c:
        raise SystemExit("update.json does not match module.prop")
    if data.get("zipUrl") != expected_zip:
        raise SystemExit(
            f"update.json zipUrl mismatch: {data.get('zipUrl')!r} != {expected_zip!r}"
        )
    if data.get("changelog") != expected_changelog:
        raise SystemExit(
            "update.json changelog mismatch: "
            f"{data.get('changelog')!r} != {expected_changelog!r}"
        )

    for name in ["a4-ram-guard.sh", "a4rg-daemon.sh"]:
        text = (ROOT / name).read_text()
        if not re.search(rf'^VERSION="{re.escape(v)}"$', text, re.M):
            raise SystemExit(f"{name} VERSION does not match module.prop")
    service = (ROOT / "service.sh").read_text()
    if not re.search(rf'echo "version={re.escape(v)}"', service):
        raise SystemExit("service.sh boot-status version does not match module.prop")
    print(f"id={mid}\nversion={v}\nversionCode={c}")


def main():
    args = sys.argv[1:]
    if args == ["--check"] or args == ["--current"]:
        check()
        return
    mid, v, c = current()
    if len(args) == 2 and args[0] == "--next":
        nv = next_version(v, args[1])
        print(f"id={mid}\nversion={nv}\nversionCode={code(nv)}")
        return
    if len(args) == 2 and args[0] == "--bump":
        nv = next_version(v, args[1])
        nc = set_version(nv)
        print(f"id={mid}\nversion={nv}\nversionCode={nc}")
        return
    if len(args) == 1 and VERSION_RE.fullmatch(args[0]):
        nc = set_version(args[0])
        print(f"version={args[0]}\nversionCode={nc}")
        return
    raise SystemExit(
        "usage: sync-version-metadata.py --check|--current|--next PART|--bump PART|VERSION"
    )


if __name__ == '__main__':
    main()
