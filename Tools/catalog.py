#!/usr/bin/env python3
"""Maintains XeBar's compatibility catalog. Standard library only.

  catalog.py pin COMPONENT TAG     record an upstream asset (ID and digest) in Catalog/source.json
  catalog.py detect [--write]      look for newer upstream releases and draft an unreviewed combination
  catalog.py build OUT             download every pinned asset, measure it, and write the catalog payload

Signing happens separately in `catalogtool`, so this script never sees a private key.
"""
import datetime
import gzip
import hashlib
import io
import json
import os
import plistlib
import re
import struct
import sys
import urllib.request
import xml.etree.ElementTree as ET
import zipfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "Catalog" / "source.json"
CACHE = Path(os.environ.get("CATALOG_CACHE", ROOT / "Catalog" / ".cache"))

COMPONENTS = {
    "whateverXe": ("b00t0x/WhateverXe", "{t}", "WhateverXe-{v}-RELEASE.zip"),
    "graphics": ("b00t0x/WhateverXe-Graphics", "v{v}", "WhateverXe-Graphics-{v}.pkg"),
    "lilu": ("acidanthera/Lilu", "{t}", "Lilu-{v}-RELEASE.zip"),
    "amfiAnchor": ("b00t0x/AMFIAnchor", "{t}", "AMFIAnchor-{v}-Release.zip"),
    "openCore": ("acidanthera/OpenCorePkg", "{t}", "OpenCore-{v}-RELEASE.zip"),
}
BUNDLES = {"whateverXe": "org.b00t0x.WhateverXe", "lilu": "as.vit9696.Lilu", "amfiAnchor": "org.b00t0x.AMFIAnchor",
           "amfiPass": "com.dhinakg.AMFIPass", "amfiAnchorInjector": "org.b00t0x.AMFIAnchorInjector"}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def fetch(url, accept="application/vnd.github+json"):
    request = urllib.request.Request(url, headers={"Accept": accept, "User-Agent": "XeBar-catalog"})
    token = os.environ.get("GITHUB_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        request.add_unredirected_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(request, timeout=300) as response:
        return response.read()


def version_key(text):
    match = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", text)
    return tuple(map(int, match.groups())) if match else None


def releases(repo):
    return [r for r in json.loads(fetch(f"https://api.github.com/repos/{repo}/releases?per_page=100"))
            if not r["draft"] and not r["prerelease"] and version_key(r["tag_name"])]


def asset(entry):
    """Returns the pinned bytes, or stops if they are not exactly what was reviewed."""
    CACHE.mkdir(parents=True, exist_ok=True)
    path = CACHE / entry["sha256"]
    if not path.exists() or sha(path.read_bytes()) != entry["sha256"]:
        if entry.get("assetID"):
            data = fetch(f"https://api.github.com/repos/{entry['repository']}/releases/assets/{entry['assetID']}", "application/octet-stream")
        else:
            data = fetch(entry["url"], "*/*")
        if sha(data) != entry["sha256"]:
            sys.exit(f"{entry['asset']}: upstream bytes no longer match the reviewed digest")
        path.write_bytes(data)
    return path.read_bytes()


# --- measuring ---------------------------------------------------------------

def macho_has_intel(data):
    if data[:4] == b"\xcf\xfa\xed\xfe":
        return struct.unpack("<I", data[4:8])[0] == 0x01000007
    if data[:4] == b"\xca\xfe\xba\xbe":
        return any(struct.unpack(">I", data[8 + i * 20:12 + i * 20])[0] == 0x01000007 for i in range(struct.unpack(">I", data[4:8])[0]))
    return False


def kext_files(data, component, version):
    archive = zipfile.ZipFile(io.BytesIO(data))
    name = {"amfiPass": "AMFIPass"}.get(component, component[0].upper() + component[1:]).replace("AmfiAnchor", "AMFIAnchor") + ".kext"
    infos = [n for n in archive.namelist() if n.endswith(f"{name}/Contents/Info.plist") and ".dSYM" not in n and "PlugIns" not in n]
    assert len(infos) == 1, (component, infos)
    folder = infos[0][:-len("/Contents/Info.plist")]
    files = {n[len(folder) + 1:]: sha(archive.read(n)) for n in archive.namelist() if n.startswith(folder + "/") and not n.endswith("/")}
    info = plistlib.loads(archive.read(infos[0]))
    assert info["CFBundleIdentifier"] == BUNDLES[component], info["CFBundleIdentifier"]
    assert info["CFBundleShortVersionString"] == version, info["CFBundleShortVersionString"]
    assert macho_has_intel(archive.read(f"{folder}/Contents/MacOS/{info['CFBundleExecutable']}")), "not an Intel kext"
    return folder, files


def xar_members(data):
    magic, header, _, compressed, _, _ = struct.unpack(">4sHHQQI", data[:28])
    assert magic == b"xar!"
    toc = ET.fromstring(zlib.decompress(data[header:header + compressed]))
    heap = header + compressed

    def walk(node, prefix):
        for item in node.findall("file"):
            path = prefix + item.findtext("name")
            body = item.find("data")
            if body is not None:
                raw = data[heap + int(body.findtext("offset")):][:int(body.findtext("length"))]
                if "gzip" in body.find("encoding").get("style"):
                    raw = zlib.decompress(raw)
                yield path, raw
            yield from walk(item, path + "/")
    return dict(walk(toc.find("toc"), ""))


def cpio_files(data):
    data, offset, files = gzip.decompress(data), 0, {}
    while True:
        assert data[offset:offset + 6] == b"070707", "unsupported payload format"
        mode = int(data[offset + 18:offset + 24], 8)
        name_size = int(data[offset + 59:offset + 65], 8)
        size = int(data[offset + 65:offset + 76], 8)
        name = data[offset + 76:offset + 76 + name_size - 1].decode()
        body = data[offset + 76 + name_size:][:size]
        if name == "TRAILER!!!":
            return files
        kind = mode & 0o170000
        assert kind in (0o040000, 0o100000), f"unexpected link in payload: {name}"
        if kind == 0o100000:
            files[name.removeprefix("./")] = sha(body)
        offset += 76 + name_size + size


def pkg_files(data, version, systems=("Common", "Tahoe")):
    members, files = xar_members(data), {}
    for system in systems:
        info = ET.fromstring(members[f"{system}.pkg/PackageInfo"])
        assert info.get("identifier") == f"org.b00t0x.WhateverXe.{system}" and info.get("version") == version
        for path, digest in cpio_files(members[f"{system}.pkg/Payload"]).items():
            assert path.startswith(("Library/Extensions/", "Library/GPUBundles/")), path
            files[path] = digest
    return files


def measured(entry):
    component, version = entry["component"], entry["version"]
    data = asset(entry)
    out = {k: entry[k] for k in ("component", "version", "repository", "tag", "sha256")}
    out.update(assetName=entry["asset"], size=len(data), files={})
    for key in ("assetID", "url", "variant", "notesURL"):
        if entry.get(key):
            out[key] = entry[key]
    if component == "graphics":
        out["files"] = pkg_files(data, version)
    elif component == "amfiAnchorInjector":
        info = plistlib.loads(data)
        assert info["CFBundleIdentifier"] == BUNDLES[component] and info["CFBundleShortVersionString"] == version and "CFBundleExecutable" not in info
        out["files"] = {"Contents/Info.plist": sha(data)}
    elif component != "openCore":
        out["archivePath"], out["files"] = kext_files(data, component, version)
    return out


# --- commands ----------------------------------------------------------------

def load():
    return json.loads(SOURCE.read_text())


def save(source):
    source["releases"].sort(key=lambda r: (r["component"], version_key(r["version"]), r.get("variant", "")))
    SOURCE.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n")


def pin(source, component, tag, upstream=None):
    repo, _, pattern = COMPONENTS[component]
    release = next(r for r in (upstream or releases(repo)) if r["tag_name"] == tag)
    version = tag.removeprefix("v")
    names = [pattern.format(v=version)] + ([f"OpenCore-{version}-DEBUG.zip"] if component == "openCore" else [])
    for name in names:
        found = next((a for a in release["assets"] if a["name"] == name), None)
        if not found:
            sys.exit(f"{repo} {tag} has no official asset named {name}")
        digest = (found.get("digest") or "").removeprefix("sha256:")
        if not digest:
            digest = sha(fetch(found["url"], "application/octet-stream"))
        source["releases"] = [r for r in source["releases"] if not (r["component"] == component and r["asset"] == name)]
        source["releases"].append({"component": component, "version": version, "repository": repo, "tag": tag, "asset": name,
                                   "assetID": found["id"], "sha256": digest, "notesURL": release["html_url"]})
        print(f"pinned {name} {digest}")


def detect(write):
    source, found = load(), []
    latest = {}
    for component, (repo, _, pattern) in COMPONENTS.items():
        upstream = releases(repo)
        newest = max(upstream, key=lambda r: version_key(r["tag_name"]))
        version = newest["tag_name"].removeprefix("v")
        latest[component] = version
        if not any(r["component"] == component and r["version"] == version for r in source["releases"]):
            found.append((component, version, newest))
            if write:
                pin(source, component, newest["tag_name"], upstream)
    reviewed = max((s for s in source["stacks"]), key=lambda s: (version_key(s["whateverXe"]), version_key(s["graphics"])))
    if any(c in ("whateverXe", "graphics", "amfiAnchor") for c, _, _ in found):
        draft = dict(reviewed, reviewed=False, whateverXe=latest["whateverXe"], graphics=latest["graphics"], amfiAnchor=latest["amfiAnchor"],
                     id=f"tahoe-{latest['whateverXe']}-{latest['graphics']}", evidence=[r["html_url"] for _, _, r in found])
        if write:
            source["stacks"].append(draft)
    if write and found:
        save(source)
    lines = ["Newer upstream releases were found. Nothing reaches users until a reviewer sets `reviewed` to `true` on the drafted combination.", ""]
    for component, version, release in found:
        lines += [f"### {component} {version}", release["html_url"], "", *["> " + l for l in (release["body"] or "").splitlines()[:40]], ""]
    lines += ["### Review checklist", "- [ ] Release notes name the versions that belong together", "- [ ] Lilu, SIP, startup argument and macOS requirements are unchanged or updated here",
              "- [ ] AMFIAnchorInjector and its signing key are unchanged", "- [ ] The combination started and rendered on supported hardware"]
    if found:
        (ROOT / "proposal.md").write_text("\n".join(lines) + "\n")
    print(json.dumps([{"component": c, "version": v} for c, v, _ in found]))


def build(output):
    source = load()
    result, open_core = [], []
    for entry in source["releases"]:
        if entry["component"] != "openCore":
            result.append(measured(entry))
            continue
        if entry["asset"].endswith("-DEBUG.zip"):
            continue
        debug = next(r for r in source["releases"] if r["asset"] == entry["asset"].replace("RELEASE", "DEBUG"))
        archive = zipfile.ZipFile(io.BytesIO(asset(entry)))
        loaders = [sha(zipfile.ZipFile(io.BytesIO(asset(e))).read("X64/EFI/OC/OpenCore.efi")) for e in (entry, debug)]
        tool = archive.read("Utilities/ocvalidate/ocvalidate")
        assert macho_has_intel(tool)
        open_core.append({"version": entry["version"], "efiSHA256": loaders, "archive": measured(entry),
                          "validatorPath": "Utilities/ocvalidate/ocvalidate", "validatorSHA256": sha(tool)})
    injector = plistlib.loads(asset(next(r for r in source["releases"] if r["component"] == "amfiAnchorInjector")))
    anchors = next(iter(injector["IOKitPersonalities"].values()))["AMFIAnchorConfig"]["Anchors"]
    assert list(anchors) == [source["trustAnchor"]["id"]]
    assert sha(anchors[source["trustAnchor"]["id"]]["SPKI"]) == source["trustAnchor"]["spkiSHA256"], "the trust anchor's key changed"
    issued = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
    stamp = lambda d: d.strftime("%Y-%m-%dT%H:%M:%SZ")
    catalog = {"schema": 1, "sequence": int(issued.timestamp()), "issuedAt": stamp(issued),
               "expiresAt": stamp(issued + datetime.timedelta(days=source["validityDays"])), "trustAnchor": source["trustAnchor"],
               "stacks": [{k: v for k, v in s.items() if k != "reviewed"} for s in source["stacks"] if s["reviewed"] is True],
               "releases": result, "openCore": open_core, "revokedSHA256": source["revokedSHA256"]}
    Path(output).write_text(json.dumps(catalog, sort_keys=True, separators=(",", ":")))
    print(f"{len(result)} releases, {len(catalog['stacks'])} reviewed combinations, sequence {catalog['sequence']}")


if __name__ == "__main__":
    match sys.argv[1:]:
        case ["pin", component, tag]:
            data = load()
            pin(data, component, tag)
            save(data)
        case ["detect"]:
            detect(False)
        case ["detect", "--write"]:
            detect(True)
        case ["build", output]:
            build(output)
        case _:
            sys.exit(__doc__)
