#!/usr/bin/env python3
"""Reads Apple property lists and provisioning profiles for build.sh.

  plist.py get FILE KEY[:KEY...]   one value: a string or number as text, anything else as JSON.
                                   Exit 3 when the key is absent. Nested keys are joined with ':',
                                   as PlistBuddy does, because Apple's own keys contain dots
                                   (com.apple.developer.applesignin).
  plist.py json FILE               the whole property list as JSON.
  plist.py profile FILE            an embedded.mobileprovision, summarised as JSON: name, team,
                                   kind (development, ad-hoc, app-store, enterprise), expiry,
                                   device count, entitlements, and the SHA-256 of every
                                   certificate the profile allows to sign.

plistlib reads binary and XML lists alike. A provisioning profile is a property list inside a CMS
envelope; openssl unwraps it without checking Apple's chain (no Apple root ships in the image), so
this reads what the profile says and the build proves it against the binary's own signature.
"""
import base64
import datetime
import hashlib
import json
import plistlib
import subprocess
import sys


def jsonable(value):
    if isinstance(value, dict):
        return {k: jsonable(v) for k, v in value.items()}
    if isinstance(value, list):
        return [jsonable(v) for v in value]
    if isinstance(value, bytes):
        return {"base64": base64.b64encode(value).decode()}
    if isinstance(value, datetime.datetime):
        if value.tzinfo is None:
            value = value.replace(tzinfo=datetime.timezone.utc)
        return value.isoformat().replace("+00:00", "Z")
    return value


def load(path):
    with open(path, "rb") as f:
        return plistlib.load(f)


def get(path, keys):
    node = load(path)
    for part in keys.split(":"):
        if not isinstance(node, dict) or part not in node:
            sys.exit(3)
        node = node[part]
    if isinstance(node, bool):
        print("true" if node else "false")
    elif isinstance(node, (str, int, float)):
        print(node)
    else:
        print(json.dumps(jsonable(node)))


def profile(path):
    xml = subprocess.run(
        ["openssl", "cms", "-inform", "DER", "-verify", "-noverify", "-in", path],
        check=True,
        capture_output=True,
    ).stdout
    p = plistlib.loads(xml)
    ent = p.get("Entitlements", {})
    if ent.get("get-task-allow"):
        kind = "development"
    elif p.get("ProvisionsAllDevices"):
        kind = "enterprise"
    elif p.get("ProvisionedDevices"):
        kind = "ad-hoc"
    else:
        kind = "app-store"
    expires = p.get("ExpirationDate")
    print(
        json.dumps(
            {
                "name": p.get("Name"),
                "uuid": p.get("UUID"),
                "teamId": (p.get("TeamIdentifier") or [None])[0],
                "teamName": p.get("TeamName"),
                "appIdName": p.get("AppIDName"),
                "kind": kind,
                "createdAt": jsonable(p.get("CreationDate")),
                "expiresAt": jsonable(expires),
                "expired": bool(expires and expires.replace(tzinfo=datetime.timezone.utc) < datetime.datetime.now(datetime.timezone.utc)),
                "deviceCount": len(p.get("ProvisionedDevices", [])),
                "entitlements": jsonable(ent),
                "certificateSha256": [hashlib.sha256(c).hexdigest() for c in p.get("DeveloperCertificates", [])],
            },
            indent=2,
        )
    )


def main(argv):
    if len(argv) == 3 and argv[0] == "get":
        get(argv[1], argv[2])
    elif len(argv) == 2 and argv[0] == "json":
        print(json.dumps(jsonable(load(argv[1])), indent=2))
    elif len(argv) == 2 and argv[0] == "profile":
        profile(argv[1])
    else:
        print(__doc__, file=sys.stderr)
        sys.exit(64)


if __name__ == "__main__":
    main(sys.argv[1:])
