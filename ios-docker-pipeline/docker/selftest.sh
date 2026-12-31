#!/usr/bin/env bash
# Proves verify.sh, the code that judges every downloaded iOS build, without an Apple
# account, an EAS build or a Mac. It makes synthetic apps the way Xcode and EAS would: a Mach-O
# executable really signed (by rcodesign, with a throwaway certificate), a provisioning profile
# really wrapped in CMS (by openssl), a Hermes-headed bundle; then checks that verify.sh passes the
# good ones and rejects each kind of wrong one with its own message.
#
#   build.cmd -SelfTest -Yes
#
# The Mach-O comes from rcodesign's own macOS release, checked against its published SHA-256; it is
# only a signable executable here, never run. Needs network for that one download.
set -Euo pipefail
HELPERS=/opt/mobile-build
# shellcheck source=docker/lib.sh
source "$HELPERS/lib.sh"
# The harness checks outcomes itself: a failing command must not end it through lib.sh's trap.
trap - ERR
# shellcheck source=docker/verify.sh
source "$HELPERS/verify.sh"

T=/tmp/mb-selftest
rm -rf "$T" && mkdir -p "$T/out"
BUNDLE=com.example.selftest
TEAM=SELFTEST01
API=https://api.selftest.example

# --- a signable Mach-O --------------------------------------------------------------------------
MACHO_TGZ=apple-codesign-0.29.0-macos-universal.tar.gz
MACHO_SHA256=d98372d5524226ccf9dc0eda03d4e4f5826182dabb2fc3f2bd303ed9113a748d
curl -fsSL -o "$T/$MACHO_TGZ" \
  "https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign%2F0.29.0/$MACHO_TGZ"
echo "$MACHO_SHA256  $T/$MACHO_TGZ" | sha256sum -c - > /dev/null || { echo "selftest: Mach-O donor checksum mismatch" >&2; exit 2; }
tar -xzf "$T/$MACHO_TGZ" -C "$T"
MACHO=$T/apple-codesign-0.29.0-macos-universal/rcodesign

# --- two throwaway signing identities: the one the profile names, and an impostor ------------------
for who in good impostor; do
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 -keyout "$T/$who.key" -out "$T/$who.pem" \
    -subj "/CN=Apple Distribution: Pipeline Self-Test $who ($TEAM)/OU=$TEAM/O=Pipeline Self-Test" 2> /dev/null
done

# make_profile NAME KIND APPID EXPIRES_DAYS
make_profile() {
  python3 - "$T/$1.plist" "$2" "$3" "$4" "$T/good.pem" "$TEAM" << 'PY'
import datetime, plistlib, ssl, sys
out, kind, appid, days, cert, team = sys.argv[1:]
now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None, microsecond=0)
der = ssl.PEM_cert_to_DER_cert(open(cert).read())
p = {
    "Name": f"selftest {kind}", "UUID": "00000000-0000-0000-0000-000000000000", "TeamIdentifier": [team],
    "TeamName": "Pipeline Self-Test", "AppIDName": "SelfTest", "CreationDate": now,
    "ExpirationDate": now + datetime.timedelta(days=int(days)), "DeveloperCertificates": [der],
    "Entitlements": {"application-identifier": appid, "get-task-allow": False, "com.apple.developer.team-identifier": team},
}
if kind == "ad-hoc":
    p["ProvisionedDevices"] = ["00008110-000000000000001E"]
plistlib.dump(p, open(out, "wb"))
PY
  openssl cms -sign -in "$T/$1.plist" -signer "$T/good.pem" -inkey "$T/good.key" -outform DER -nodetach -binary \
    -out "$T/$1.mobileprovision"
}

# make_app DIR PLATFORM BUNDLE_ID URL [hermes|text]
make_app() {
  local dir=$1/SelfTest.app
  mkdir -p "$dir"
  python3 - "$dir/Info.plist" "$2" "$3" << 'PY'
import plistlib, sys
plistlib.dump({
    "CFBundleIdentifier": sys.argv[3], "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "7",
    "CFBundleExecutable": "SelfTest", "DTPlatformName": sys.argv[2], "MinimumOSVersion": "16.4",
    "DTXcode": "2710", "DTXcodeBuild": "27A9275", "DTSDKName": sys.argv[2] + "27.1",
}, open(sys.argv[1], "wb"))
PY
  if [[ "${5:-hermes}" == hermes ]]; then printf '\xc6\x1f\xbc\x03\xc1\x03\x19\x1f' > "$dir/main.jsbundle"; fi
  printf 'strings %s more' "$4" >> "$dir/main.jsbundle"
  cp "$MACHO" "$dir/SelfTest"
}

# No time stamp: rcodesign asks Apple's server for one by default, so a dropped connection left the
# app with its donor's signature and the case failed as if verify.sh were wrong.
sign_as() {
  rcodesign sign --timestamp-url none --pem-file "$T/$2.key" --pem-file "$T/$2.pem" \
    "$1/SelfTest.app/SelfTest" > "$T/sign.log" 2>&1 || {
    cat "$T/sign.log" >&2
    echo "selftest: could not sign the synthetic app" >&2
    exit 2
  }
}

pack_ipa() {
  python3 - "$1" "$2" << 'PY'
import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for root, _, files in os.walk(src):
        for f in files:
            full = os.path.join(root, f)
            z.write(full, os.path.join("Payload", os.path.relpath(full, src)))
PY
}

# ipa_case NAME KIND APPID DAYS SIGNER [APP_BUNDLE] [URL] [tamper]
ipa_case() {
  local d=$T/$1
  mkdir -p "$d"
  make_profile "$1" "$2" "$3" "$4"
  make_app "$d" iphoneos "${6:-$BUNDLE}" "${7:-$API}"
  cp "$T/$1.mobileprovision" "$d/SelfTest.app/embedded.mobileprovision"
  sign_as "$d" "$5"
  if [[ "${8:-}" == tamper ]]; then
    # One byte in __TEXT, after signing: the code hashes no longer match.
    printf '\x00' | dd of="$d/SelfTest.app/SelfTest" bs=1 seek=16384 conv=notrunc status=none
  fi
  pack_ipa "$d" "$T/$1.ipa"
}

sim_case() {
  local d=$T/$1
  mkdir -p "$d"
  make_app "$d" iphonesimulator "${2:-$BUNDLE}" "${3:-$API}" "${4:-hermes}"
  tar -C "$d" -czf "$T/$1.tar.gz" SelfTest.app
}

# --- the cases ------------------------------------------------------------------------------------
ipa_case adhoc ad-hoc "$TEAM.$BUNDLE" 30 good
ipa_case store app-store "$TEAM.$BUNDLE" 30 good
ipa_case impostor ad-hoc "$TEAM.$BUNDLE" 30 impostor
ipa_case expired ad-hoc "$TEAM.$BUNDLE" -1 good
ipa_case otherapp ad-hoc "$TEAM.com.example.someone.else" 30 good
ipa_case tampered ad-hoc "$TEAM.$BUNDLE" 30 good "" "" tamper
sim_case sim
sim_case wrongid com.example.someone.else
sim_case nourl "$BUNDLE" https://elsewhere.example
sim_case nothermes "$BUNDLE" "$API" text

PASS=0
FAIL=0
# expect NAME ARCHIVE EXT PLATFORM KIND  ok|<message the failure must contain>
expect() {
  local name=$1 archive=$2 ext=$3 platform=$4 kind=$5 want=$6 out rc
  out=$( (ios_verify_app "$archive" "$ext" "$platform" "$kind" "$BUNDLE" "$API" 0.1.0 "$T/work-$name" "$T/out") 2>&1)
  rc=$?
  if [[ "$want" == ok && $rc == 0 ]] || [[ "$want" != ok && $rc != 0 && "$out" == *"$want"* ]]; then
    PASS=$((PASS + 1))
    printf '  pass  %-11s %s\n' "$name" "$([[ "$want" == ok ]] && echo accepted || echo "rejected: $want")"
  else
    FAIL=$((FAIL + 1))
    printf '  FAIL  %-11s wanted %s, got exit %s:\n' "$name" "$want" "$rc"
    tr -d '\036' <<< "$out" | sed 's/^/          /' | tail -8
  fi
}
mkdir -p "$T"/work-{adhoc,store,impostor,expired,otherapp,tampered,wrongkind,sim,wrongid,nourl,nothermes,wrongplat}

echo "verify.sh self-test"
expect adhoc "$T/adhoc.ipa" ipa iphoneos ad-hoc ok
expect store "$T/store.ipa" ipa iphoneos app-store ok
expect sim "$T/sim.tar.gz" tar.gz iphonesimulator '' ok
expect impostor "$T/impostor.ipa" ipa iphoneos ad-hoc 'signed by a certificate its provisioning profile does not list'
expect wrongkind "$T/adhoc.ipa" ipa iphoneos app-store 'the provisioning profile is ad-hoc, but this build needs app-store'
expect expired "$T/expired.ipa" ipa iphoneos ad-hoc 'the provisioning profile expired'
expect otherapp "$T/otherapp.ipa" ipa iphoneos ad-hoc "the provisioning profile is for $TEAM.com.example.someone.else"
expect tampered "$T/tampered.ipa" ipa iphoneos ad-hoc 'the code signature does not verify'
expect wrongid "$T/wrongid.tar.gz" tar.gz iphonesimulator '' 'the app is com.example.someone.else, not'
expect wrongplat "$T/sim.tar.gz" tar.gz iphoneos '' 'the app is built for iphonesimulator, not iphoneos'
expect nourl "$T/nourl.tar.gz" tar.gz iphonesimulator '' 'does not contain the API URL'
expect nothermes "$T/nothermes.tar.gz" tar.gz iphonesimulator '' 'main.jsbundle is not Hermes bytecode'

echo "verify.sh: $PASS passed, $FAIL failed"

# --- part 2: build.sh's cloud stages, end to end, against fake-eas ---------------------------------
# Needs the app's repository at /repo, app-template at /app-template, the workspace and package
# volumes, and /output: `build.cmd -SelfTest` mounts them. Each case runs the real mb-build; only
# `eas` is the stand-in.
if [[ "${MB_SELFTEST_CLOUD:-0}" == 1 ]]; then
  echo
  echo "build.sh cloud stages against a fake EAS"
  [[ -f "/repo/${MB_PREFIX}app.json" ]] || { echo "selftest: the app has no app.json to add a stand-in EAS project to" >&2; exit 2; }
  # The repository as build.sh will read it, with a stand-in EAS project: the cloud stages refuse to
  # run without one, and the real one is an account away. An app not prepared for EAS yet borrows
  # eas.json and .easignore from app-template.
  mkdir -p /src
  SELFTEST_EXCLUDE=()
  if [[ -n "${MB_SYNC_EXCLUDE:-}" ]]; then SELFTEST_EXCLUDE+=("--exclude=$MB_SYNC_EXCLUDE"); fi
  while IFS= read -r item; do SELFTEST_EXCLUDE+=("--exclude=$item"); done < <(cfg_list syncExclude)
  rsync -a --delete --exclude='.git' --exclude='node_modules/' \
    --exclude="/${MB_PREFIX}android/" --exclude="/${MB_PREFIX}ios/" --exclude='.env' --exclude='.env.*' \
    --exclude="/${MB_PREFIX}GoogleService-Info.plist" "${SELFTEST_EXCLUDE[@]}" /repo/ /src/
  [[ -f "/src/${MB_PREFIX}eas.json" ]] || cp /app-template/eas.json "/src/${MB_PREFIX}eas.json"
  if [[ ! -f /src/.easignore ]]; then
    cp /app-template/.easignore /src/.easignore
    printf '/%s\n' "${MB_PREFIX}ios/" "${MB_PREFIX}android/" >> /src/.easignore
  fi
  # The stand-in build must be the app build.sh expects, so it carries the project's own bundle id.
  PROJECT_BUNDLE=$(node -e '
    const fs = require("fs"); const f = process.argv[1]; const j = JSON.parse(fs.readFileSync(f, "utf8"));
    j.expo.owner = "selftest";
    j.expo.extra = { ...j.expo.extra, eas: { projectId: "00000000-0000-4000-8000-000000000000" } };
    j.expo.ios = { bundleIdentifier: "com.example.selftest", ...j.expo.ios };
    fs.writeFileSync(f, JSON.stringify(j, null, 2));
    process.stdout.write(j.expo.ios.bundleIdentifier);' "/src/${MB_PREFIX}app.json")
  sim_case project "$PROJECT_BUNDLE"

  export PATH=/opt/mobile-build/fake-eas:$PATH FAKE_EAS_STATE=/tmp/fake-eas FAKE_EAS_ARCHIVE="file://$T/project.tar.gz"
  export MB_EAS_POLL_MS=300 EXPO_TOKEN=selftest-token MB_API_BASE_URL='' MB_IOS_PROFILE=simulator \
    MB_VERIFY_ONLY=0 MB_GIT_SHA=selftest MB_GIT_DIRTY=false MB_CLEAN=0 MB_SUBMIT=0 MB_RUN=0
  rm -rf "$FAKE_EAS_STATE"
  info_of() { node -p "const i = require('/output/build-info.json'); String($1)"; }
  builds() { grep -c '^build --platform ios' "$FAKE_EAS_STATE/calls.log" || true; }
  check() { # check NAME CONDITION-TEXT RESULT(0|1)
    if [[ $3 == 0 ]]; then PASS=$((PASS + 1)); printf '  pass  %-11s %s\n' "$1" "$2"
    else FAIL=$((FAIL + 1)); printf '  FAIL  %-11s %s; the run log:\n' "$1" "$2"; tr -d '\036' < "$T/$1.log" | tail -15 | sed 's/^/          /'; fi
  }

  MB_FORCE=0 mb-build > "$T/fresh.log" 2>&1
  rc=$?
  [[ $rc == 0 && "$(info_of 'i.eas.reused')" == false && $(builds) == 1 && -f "/output/$(info_of 'i.artifacts[0].name')" ]]
  check fresh "uploads once, waits, downloads, verifies, writes the artifact" $?

  MB_FORCE=0 mb-build > "$T/reuse.log" 2>&1
  rc=$?
  [[ $rc == 0 && "$(info_of 'i.eas.reused')" == true && $(builds) == 1 ]]
  check reuse "same inputs: downloads the finished build, starts none" $?

  FAKE_EAS_MODE=fail MB_FORCE=1 mb-build > "$T/failed.log" 2>&1
  rc=$?
  [[ $rc != 0 && $(builds) == 2 && -s /output/eas-logs/eas-build-1.log ]] &&
    grep -q 'cannot find FirebaseApp in scope' "$T/failed.log" && grep -q 'the EAS build failed' "$T/failed.log"
  check failed "-Force builds again; a failed build saves the worker's logs and prints its errors" $?

  rm -f "$FAKE_EAS_STATE/cancelled"
  FAKE_EAS_MODE=hang MB_FORCE=1 setsid mb-build > "$T/cancel.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 600); do grep -q '^build:view' "$FAKE_EAS_STATE/calls.log" 2> /dev/null && [[ $(builds) == 3 ]] && break; sleep 0.5; done
  sleep 1
  kill -INT -- "-$pid"
  wait "$pid"
  rc=$?
  [[ $rc == 130 && -f "$FAKE_EAS_STATE/cancelled" ]] && grep -q 'cancelled selftest-build-1' "$T/cancel.log"
  check cancel "Ctrl+C while queued cancels the build on EAS and exits 130 (got $rc)" $?

  echo "all parts: $PASS passed, $FAIL failed"
fi
[[ $FAIL == 0 ]]
