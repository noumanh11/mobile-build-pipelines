#!/usr/bin/env bash
# Reads an iOS app archive and proves what it is. Sourced, never executed: by build.sh
# for every downloaded build, and by selftest.sh against synthetic apps, so the code
# that guards a real build is the code the self-test exercises. Uses lib.sh's events (kv, ok,
# warn, die, mb_info) and HELPERS.

json_get() { node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{let v=JSON.parse(s);for(const k of process.argv[1].split("."))v=v==null?v:v[k];process.stdout.write(v==null?"":typeof v=="object"?JSON.stringify(v):String(v))})' "$1"; }
plist_get() { python3 "$HELPERS/plist.py" get "$1" "$2"; }

# The first eight bytes of Hermes bytecode: the magic number 0x1F1903C103BC1FC6, little-endian.
HERMES_MAGIC=c61fbc03c103191f
is_hermes() { [[ "$(od -An -tx1 -N8 "$1" | tr -d ' \n')" == "$HERMES_MAGIC" ]]; }

# ios_verify_app ARCHIVE EXT PLATFORM KIND BUNDLE_ID API_URL APP_VERSION WORK OUT
#
#   EXT       tar.gz (a simulator .app) or ipa
#   PLATFORM  iphonesimulator or iphoneos, as DTPlatformName must say
#   KIND      for an ipa, the provisioning profile it must carry: ad-hoc or app-store
#   API_URL   must be inside the JavaScript bundle; empty skips that check
#   WORK      scratch folder; OUT  where the profile and signature reports are written
#
# Fails the build, through die, on anything that is not the app it should be. On success it sets
# APP, EXECUTABLE, JSBUNDLE, VERSION, BUILD_NUMBER, GOT_PLATFORM, MIN_OS, XCODE, XCODE_BUILD, SDK,
# ARCHS and SIGNING_DESC for the caller.
ios_verify_app() {
  local raw=$1 ext=$2 platform=$3 kind=$4 bundle_id=$5 api=$6 app_version=$7 work=$8 out=$9
  local app_plist got_id

  rm -rf "$work/unpacked"
  mkdir -p "$work/unpacked"
  if [[ "$ext" == tar.gz ]]; then
    tar -xzf "$raw" -C "$work/unpacked"
    APP=$(find "$work/unpacked" -maxdepth 2 -type d -name '*.app' | head -1)
  else
    unzip -q "$raw" -d "$work/unpacked"
    APP=$(find "$work/unpacked/Payload" -maxdepth 1 -type d -name '*.app' 2> /dev/null | head -1)
  fi
  [[ -n "$APP" ]] || die "the archive holds no .app"

  app_plist=$APP/Info.plist
  got_id=$(plist_get "$app_plist" CFBundleIdentifier)
  VERSION=$(plist_get "$app_plist" CFBundleShortVersionString)
  BUILD_NUMBER=$(plist_get "$app_plist" CFBundleVersion)
  GOT_PLATFORM=$(plist_get "$app_plist" DTPlatformName)
  MIN_OS=$(plist_get "$app_plist" MinimumOSVersion)
  XCODE=$(plist_get "$app_plist" DTXcode 2> /dev/null || echo '')
  XCODE_BUILD=$(plist_get "$app_plist" DTXcodeBuild 2> /dev/null || echo '')
  SDK=$(plist_get "$app_plist" DTSDKName 2> /dev/null || echo '')
  EXECUTABLE=$APP/$(plist_get "$app_plist" CFBundleExecutable)
  [[ "$got_id" == "$bundle_id" ]] || die "the app is $got_id, not $bundle_id"
  [[ "$GOT_PLATFORM" == "$platform" ]] || die "the app is built for $GOT_PLATFORM, not $platform"
  [[ -f "$EXECUTABLE" ]] || die "the app has no executable at $(basename "$EXECUTABLE")"
  [[ "$VERSION" == "$app_version" ]] || warn "the app's version $VERSION differs from the app config's $app_version"
  ARCHS=$(file -b "$EXECUTABLE" | grep -oE '\b(arm64e?|x86_64)\b' | sort -u | paste -sd, - || true)
  kv "application" "$got_id $VERSION ($BUILD_NUMBER), $GOT_PLATFORM, iOS $MIN_OS and later"
  kv "built with" "Xcode ${XCODE:-?} ($XCODE_BUILD), $SDK"
  kv "executable" "$(file -b "$EXECUTABLE" | cut -c1-90)"

  JSBUNDLE=$APP/main.jsbundle
  [[ -f "$JSBUNDLE" ]] || die "the app has no main.jsbundle"
  is_hermes "$JSBUNDLE" || die "main.jsbundle is not Hermes bytecode"
  if [[ -n "$api" ]]; then
    grep -qaF "$api" "$JSBUNDLE" || die "the app's bundle does not contain the API URL $api"
  fi
  ok "main.jsbundle is Hermes bytecode${api:+ and contains $api}"

  SIGNING_DESC='unsigned (simulator)'
  [[ "$ext" == ipa ]] || return 0

  # The provisioning profile, then the signature, then the one against the other: the binary must be
  # signed by a certificate this profile names, for this app, for the expected distribution.
  local profile=$work/profile.json p_kind p_team p_name p_expires p_appid signed_by='' cert_subject='' pem sha
  [[ -f "$APP/embedded.mobileprovision" ]] || die "the app carries no embedded.mobileprovision"
  python3 "$HELPERS/plist.py" profile "$APP/embedded.mobileprovision" > "$profile"
  p_kind=$(json_get kind < "$profile")
  p_team=$(json_get teamId < "$profile")
  p_name=$(json_get name < "$profile")
  p_expires=$(json_get expiresAt < "$profile")
  p_appid=$(json_get 'entitlements.application-identifier' < "$profile")
  [[ "$p_kind" == "$kind" ]] || die "the provisioning profile is $p_kind, but this build needs $kind"
  [[ "$(json_get expired < "$profile")" == false ]] || die "the provisioning profile expired on $p_expires"
  [[ "$p_appid" == "$p_team.$bundle_id" ]] || die "the provisioning profile is for $p_appid, not $p_team.$bundle_id"

  rcodesign verify "$EXECUTABLE" > "$work/verify.txt" 2>&1 || {
    cat "$work/verify.txt"
    die "the code signature does not verify"
  }
  rcodesign extract cms-raw "$EXECUTABLE" > "$work/signature.cms"
  openssl pkcs7 -inform DER -in "$work/signature.cms" -print_certs -out "$work/certs.pem"
  while IFS= read -r -d '' pem; do
    sha=$(openssl x509 -outform DER <<< "$pem" | sha256sum | cut -c1-64)
    if grep -q "\"$sha\"" "$profile"; then
      signed_by=$sha
      cert_subject=$(openssl x509 -noout -subject -nameopt oneline <<< "$pem" | sed 's/^subject= *//')
    fi
  done < <(awk '/BEGIN CERT/{buf=""} {buf=buf $0 "\n"} /END CERT/{printf "%s%c", buf, 0}' "$work/certs.pem")
  [[ -n "$signed_by" ]] || die "the app is signed by a certificate its provisioning profile does not list"
  ok "signature verified, by a certificate the $p_kind profile lists"
  kv "signed by" "$cert_subject"
  kv "profile" "$p_name, team $p_team, $p_kind, $(json_get deviceCount < "$profile") devices, expires $p_expires"
  SIGNING_DESC="$p_kind, team $p_team"
  rcodesign print-signature-info "$APP" > "$out/signature-info.yaml" 2> /dev/null || true
  cp "$profile" "$out/provisioning-profile.json"
  mb_info signing.certificateSubject "$cert_subject"
  mb_info signing.certificateSha256 "$signed_by"
  mb_info provisioning.name "$p_name"
  mb_info provisioning.kind "$p_kind"
  mb_info provisioning.teamId "$p_team"
  mb_info provisioning.expiresAt "$p_expires"
  mb_info provisioning.deviceCount "$(json_get deviceCount < "$profile")"
}
