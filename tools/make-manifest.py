#!/usr/bin/env python3
"""Write native/manifest.json from the built modules in a directory.

usage: make-manifest.py DIR BASE-URL VERSION > native/manifest.json
Each file is named documents-module-vVERSION-PLATFORM.EXT (PLATFORM like linux-x86_64).
"""
import hashlib, json, os, re, sys

directory, base, version = sys.argv[1:4]
platforms = {}
for name in sorted(os.listdir(directory)):
    m = re.fullmatch(rf"documents-module-v{re.escape(version)}-(.+?)\.(so|dylib|dll)", name)
    if not m:
        continue
    path = os.path.join(directory, name)
    with open(path, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()
    platforms[m.group(1)] = {
        "file": name,
        "urls": [f"{base.rstrip('/')}/{name}"],
        "sha256": digest,
        "size": os.path.getsize(path),
    }
json.dump({"schema": 1, "package": "documents-emacs",
           "modules": [{"name": "documents-module", "version": version, "platforms": platforms}]},
          sys.stdout, indent=2)
print()
