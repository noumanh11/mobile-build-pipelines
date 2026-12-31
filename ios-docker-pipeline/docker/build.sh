#!/usr/bin/env bash
# iOS build: everything Linux can do for an iOS build of an Expo app, in the toolchain container,
# with the Xcode compile on an EAS macOS worker. Driven by build.ps1; see README.md. The run's
# options arrive as MB_* environment variables and secrets by name only; the project's settings come
# from /pipeline/config.json.
#
#   local    1-6  the iOS project and its Hermes bundle, built and checked here before any upload
#   cloud    7-9  reuse an identical finished build, or build on EAS; then download and prove it
#   extras   submit to TestFlight (-Submit), open a cloud simulator (-Run)
#
# -VerifyOnly stops after the local stages: no account, no upload, no quota.
set -Eeuo pipefail
# shellcheck source=docker/lib.sh
source /opt/mobile-build/lib.sh
mb_start_logging "$@"

export MB_TARGET=ios MB_TOOLCHAIN=ios

PROFILE=${MB_IOS_PROFILE:-simulator}
VERIFY_ONLY=${MB_VERIFY_ONLY:-0}
SUBMIT=${MB_SUBMIT:-0}
RUN_SIM=${MB_RUN:-0}
FORCE=${MB_FORCE:-0}
CLEAN=${MB_CLEAN:-0}
API_BASE_URL=${MB_API_BASE_URL:-}
WANT_FRAMEWORKS=$(cfg checks.frameworks)
WANT_FIREBASE=$(cfg checks.firebase false)

IOS_DIR=$MOBILE/ios
HELPERS=/opt/mobile-build
WORK=/tmp/mb-ios
mkdir -p "$WORK"
export MB_MOBILE_DIR=$MOBILE MB_PREFIX
SRC_MOBILE=/src/${MB_PREFIX%/}
EAS_JSON=${SRC_MOBILE%/}/eas.json

case "$PROFILE" in
  simulator) EAS_PROFILE=ios-simulator EAS_ENV=preview EXT=tar.gz PLATFORM=iphonesimulator ;;
  device) EAS_PROFILE=ios-device EAS_ENV=preview EXT=ipa PLATFORM=iphoneos PROFILE_KIND=ad-hoc ;;
  store) EAS_PROFILE=ios-store EAS_ENV=production EXT=ipa PLATFORM=iphoneos PROFILE_KIND=app-store ;;
  *) die "MB_IOS_PROFILE must be simulator, device or store; got '$PROFILE'" ;;
esac

if [[ "$VERIFY_ONLY" == 1 ]]; then
  TOTAL=8
else
  TOTAL=11
  [[ "$SUBMIT" == 1 ]] && TOTAL=$((TOTAL + 1))
  [[ "$RUN_SIM" == 1 ]] && TOTAL=$((TOTAL + 1))
fi
mb_stage_total "$TOTAL"

# A cloud build that is interrupted is cancelled on EAS, so it does not run on and use the quota.
# eas.js cancels the build it is waiting on; this covers a signal that lands between `eas build`
# returning an id and eas.js starting to wait.
on_signal() {
  trap - INT TERM
  if [[ -s /tmp/mb-eas-build-id && ! -e /tmp/mb-eas-wait-started ]]; then
    warn "interrupted: cancelling EAS build $(cat /tmp/mb-eas-build-id)"
    (cd "$MOBILE" && eas build:cancel "$(cat /tmp/mb-eas-build-id)" --non-interactive > /dev/null 2>&1) || true
  fi
  exit 130
}
trap on_signal INT TERM

# json_get, plist_get, is_hermes and ios_verify_app, shared with selftest.sh.
# shellcheck source=docker/verify.sh
source "$HELPERS/verify.sh"
url_host() { sed -E 's#^[a-z]+://([^/:]+).*#\1#' <<< "$1"; }
size_of() { if [[ -e "$1" ]]; then du -sb "$1" | cut -f1; else echo 0; fi; }
# Milliseconds in the build JSON, as whole seconds; 0 when EAS did not report the metric.
secs_of() { local v; v=$(json_get "$1" < "$WORK/build.json"); awk -v v="${v:-0}" 'BEGIN { printf "%d", v / 1000 }'; }

# -----------------------------------------------------------------------------------------------
mb_stage "Toolchain and inputs"

[[ -z "$API_BASE_URL" || "$API_BASE_URL" =~ ^https?://[^[:space:]]+$ ]] || die "MB_API_BASE_URL must be an http:// or https:// URL, got '$API_BASE_URL'"
API_HOST=$(url_host "$API_BASE_URL")
[[ -f "$EAS_JSON" ]] || die "${MB_PREFIX}eas.json is missing. Copy app-template/eas.json there (README.md, Prepare the app)."
[[ -f /src/.easignore ]] || die ".easignore is missing at the repository root. Copy app-template/.easignore there (README.md, Prepare the app): it decides what is uploaded."
EAS_VERSION=$(eas --version | sed -n 's#^eas-cli/\([^ ]*\).*#\1#p')
PINNED_EAS=$(node -p "require('$EAS_JSON').cli?.version ?? ''")
[[ "$PINNED_EAS" == "$EAS_VERSION" ]] ||
  die "${MB_PREFIX}eas.json has cli.version '$PINNED_EAS' but the image has eas-cli $EAS_VERSION. Make docker/tools/package.json and cli.version agree."
[[ "$(node -p "Boolean(require('$EAS_JSON').build?.['$EAS_PROFILE'])")" == true ]] ||
  die "${MB_PREFIX}eas.json has no build profile '$EAS_PROFILE'. app-template/eas.json has all three."
EAS_IMAGE=$(node -p "require('$EAS_JSON').build['$EAS_PROFILE']?.ios?.image ?? require('$EAS_JSON').build.base?.ios?.image ?? 'auto'")

if [[ "$VERIFY_ONLY" != 1 ]]; then
  [[ -n "${EXPO_TOKEN:-}" ]] || die "a cloud build needs EXPO_TOKEN (an Expo access token) in the host environment. README.md, One-time setup."
  # An address on this PC means nothing to a Mac in a data centre, a cloud simulator or a phone.
  if [[ "$API_HOST" =~ ^(localhost|127\.[0-9.]+|0\.0\.0\.0|10\.0\.2\.2|\[::1\])$ ]]; then
    die "the API URL $API_BASE_URL points at this PC, which no iPhone, simulator or EAS worker can reach. Pass -ApiBaseUrl with an address the device can reach (a test server, a tunnel, or this PC's LAN address for a phone on the same Wi-Fi), or use -VerifyOnly."
  fi
  if [[ "$PROFILE" == store && "$API_BASE_URL" == http://* ]]; then
    die "a store build must use an https:// API; $API_BASE_URL would be refused by App Transport Security and by App Review."
  fi
  if [[ "$PROFILE" != simulator ]]; then
    [[ -n "${EXPO_ASC_API_KEY_PATH:-}" && -f "${EXPO_ASC_API_KEY_PATH:-}" ]] ||
      die "a $PROFILE build signs with your Apple Developer account: pass -AscKey <AuthKey_XXXX.p8> (an App Store Connect API key)."
    [[ -n "${EXPO_ASC_KEY_ID:-}" && -n "${EXPO_ASC_ISSUER_ID:-}" ]] ||
      die "-AscKey needs EXPO_ASC_KEY_ID and EXPO_ASC_ISSUER_ID in the host environment."
    [[ -n "${EXPO_APPLE_TEAM_ID:-}" ]] || warn "EXPO_APPLE_TEAM_ID is not set; EAS picks the key's team"
  fi
  [[ "$SUBMIT" != 1 || -n "${ASC_APP_ID:-}" ]] ||
    die "-Submit needs ASC_APP_ID: the app's Apple ID from App Store Connect (App Information)."
fi

mb_detect_package_manager
kv "project" "$MB_SLUG${MB_PREFIX:+, app in ${MB_PREFIX%/}}"
kv "profile" "$PROFILE: EAS profile $EAS_PROFILE, environment $EAS_ENV, artifact .$EXT"
kv "mode" "$([[ "$VERIFY_ONLY" == 1 ]] && echo "verify only: local checks, nothing uploaded" || echo "local checks, then a cloud build on EAS")"
kv "API base URL" "${API_BASE_URL:-none set}${API_BASE_URL:+ (frozen into the JS bundle as $MB_API_VAR)}"
kv "EAS" "eas-cli $EAS_VERSION, worker image $EAS_IMAGE"
kv "node, $MB_PM" "$(node --version), $MB_PM $MB_PM_VERSION"
kv "tools" "$(rcodesign --version), $(python3 --version), $(openssl version | cut -d' ' -f1-2)"
if [[ "$CLEAN" == 1 ]]; then
  info "clean build: the iOS project is regenerated"
fi

# -----------------------------------------------------------------------------------------------
mb_stage "Sync sources"
mb_sync_sources
cd /workspace
rm -f /tmp/mb-eas-build-id /tmp/mb-eas-wait-started

# -----------------------------------------------------------------------------------------------
mb_stage "Dependencies"
mb_install_deps

# -----------------------------------------------------------------------------------------------
mb_stage "Pre-build commands"
# These run here only. If the app needs them, the EAS worker needs them too: give the app's
# package.json an "eas-build-post-install" script that does the same.
mb_pre_build

# -----------------------------------------------------------------------------------------------
mb_stage "iOS native project (expo prebuild)"

# The same inputs the EAS worker's prebuild sees: the profile for plugins that read it, and the
# values from the config for app.config, plugins and Metro.
export EAS_BUILD_PROFILE="$EAS_PROFILE"
mb_export_build_env
mb_report_pass_env

CONFIG=$(mb_exec expo config --type public --json)
MB_APP_VERSION=$(json_get version <<< "$CONFIG")
export MB_APP_VERSION=${MB_APP_VERSION:-0.0.0}
BUNDLE_ID=$(json_get ios.bundleIdentifier <<< "$CONFIG")
PROJECT_ID=$(json_get extra.eas.projectId <<< "$CONFIG")
OWNER=$(json_get owner <<< "$CONFIG")
[[ -n "$BUNDLE_ID" ]] || die "the app config has no ios.bundleIdentifier"
kv "version" "$MB_APP_VERSION"
kv "bundle id" "$BUNDLE_ID"
kv "EAS project" "${PROJECT_ID:-not linked}${OWNER:+, owner $OWNER}"
if [[ "$VERIFY_ONLY" != 1 && -z "$PROJECT_ID" ]]; then
  die "the app is not linked to an EAS project: app.json needs \"owner\" and \"extra\": { \"eas\": { \"projectId\" } }. Create the project once (README.md, One-time setup) and commit both."
fi

# Firebase for iOS ("checks.firebase" in the config): the RNFB config plugin refuses to prebuild without a GoogleService-Info.plist.
# The real one comes from the Firebase console and is never committed: as a local file (uploaded
# with the project, .easignore keeps it) or as the EAS file variable GOOGLE_SERVICES_INFO_PLIST.
# -VerifyOnly without either uses a labelled stand-in, so the other checks still run.
FIREBASE_SOURCE=''
if [[ "$WANT_FIREBASE" != true ]]; then
  FIREBASE_SOURCE='not used'
elif [[ -f "$MOBILE/GoogleService-Info.plist" ]]; then
  FIREBASE_SOURCE='local file'
elif [[ "$VERIFY_ONLY" != 1 ]] && node "$HELPERS/eas.js" env-has --environment "$EAS_ENV" --name GOOGLE_SERVICES_INFO_PLIST; then
  FIREBASE_SOURCE="EAS file variable ($EAS_ENV)"
elif [[ "$VERIFY_ONLY" != 1 ]]; then
  die "no GoogleService-Info.plist: put the one for $BUNDLE_ID from the Firebase console beside app.json (git-ignored), or upload it as the EAS file variable GOOGLE_SERVICES_INFO_PLIST in the $EAS_ENV environment. README.md, Firebase."
else
  FIREBASE_SOURCE='stand-in'
fi
if [[ "$WANT_FIREBASE" == true && "$FIREBASE_SOURCE" != 'local file' ]]; then
  # The real file is on EAS, or there is none: prebuild here against a stand-in. Its values are
  # visibly fake and it never reaches a binary.
  STANDIN=$WORK/firebase-standin/GoogleService-Info.plist
  mkdir -p "$(dirname "$STANDIN")"
  python3 - "$STANDIN" "$BUNDLE_ID" << 'PY'
import plistlib, sys
plistlib.dump({
    "API_KEY": "stand-in-not-a-key", "BUNDLE_ID": sys.argv[2], "CLIENT_ID": "000000000000-standin.apps.googleusercontent.com",
    "REVERSED_CLIENT_ID": "com.googleusercontent.apps.000000000000-standin", "GCM_SENDER_ID": "000000000000",
    "GOOGLE_APP_ID": "1:000000000000:ios:0000000000000000", "PLIST_VERSION": "1", "PROJECT_ID": "stand-in-project",
    "STORAGE_BUCKET": "stand-in-project.appspot.com", "IS_GCM_ENABLED": True, "IS_SIGNIN_ENABLED": True,
}, open(sys.argv[1], "wb"))
PY
  export GOOGLE_SERVICES_INFO_PLIST="$STANDIN"
  [[ "$FIREBASE_SOURCE" == stand-in ]] && warn "no GoogleService-Info.plist: checking against a stand-in. A cloud build needs the real one."
fi
kv "Firebase plist" "$FIREBASE_SOURCE"

# Everything prebuild usually reads. A config plugin or a file kept anywhere else is not seen here:
# after changing one, build with -Clean.
PREBUILD_HASH=$({
  mb_hash_paths "${MB_PREFIX}app.json" "${MB_PREFIX}app.config.js" "${MB_PREFIX}app.config.ts" \
    "${MB_PREFIX}package.json" "$MB_LOCKFILE" "${MB_PREFIX}react-native.config.js" \
    "${MB_PREFIX}GoogleService-Info.plist" "${MB_PREFIX}plugins" "${MB_PREFIX}modules" "${MB_PREFIX}assets"
  printf 'profile=%s firebase=%s\n' "$EAS_PROFILE" "$FIREBASE_SOURCE"
  mb_env_fingerprint
} | mb_sha)

if [[ "$CLEAN" == 1 ]]; then
  rm -rf "$IOS_DIR"
  mb_marker_clear prebuild-ios
fi
if [[ -d "$IOS_DIR" ]] && mb_marker_matches prebuild-ios "$PREBUILD_HASH"; then
  info "app config, plugins, assets and lockfile unchanged: reusing ios/"
  PREBUILD_STATUS=skipped
else
  mb_marker_clear prebuild-ios
  info "expo prebuild --platform ios --clean --no-install"
  # pod install needs macOS; --no-install leaves it to the worker. Everything up to the Podfile
  # and the Xcode project is generated and checked here.
  # prebuild also rewrites the scripts in package.json. The original is put back, so what is hashed
  # and uploaded is the app as it is in the repository, whether or not prebuild ran this time;
  # otherwise the reuse check would miss an identical build and pay for another.
  cp -p "$MOBILE/package.json" "$WORK/package.json"
  mb_exec expo prebuild --platform ios --clean --no-install
  cp -p "$WORK/package.json" "$MOBILE/package.json"
  mb_marker_write prebuild-ios "$PREBUILD_HASH"
  PREBUILD_STATUS=ran
fi

# What the generated project must say, checked before the worker spends twenty minutes on it.
PBXPROJ=$(find "$IOS_DIR" -maxdepth 2 -name project.pbxproj -path '*.xcodeproj/*' | head -1)
[[ -n "$PBXPROJ" ]] || die "prebuild produced no Xcode project under ios/"
APP_DIR=$(dirname "$(dirname "$PBXPROJ")")/$(basename "$(dirname "$PBXPROJ")" .xcodeproj)
INFO_PLIST=$APP_DIR/Info.plist
ENTITLEMENTS=$(find "$APP_DIR" -maxdepth 1 -name '*.entitlements' | head -1)
[[ -f "$INFO_PLIST" ]] || die "no Info.plist at $INFO_PLIST"

grep -q "PRODUCT_BUNDLE_IDENTIFIER = \"\?$BUNDLE_ID\"\?;" "$PBXPROJ" || die "the Xcode project does not build $BUNDLE_ID"
DEPLOYMENT_TARGET=$(sed -n 's/.*IPHONEOS_DEPLOYMENT_TARGET = \([0-9.]*\);.*/\1/p' "$PBXPROJ" | sort -V | tail -1)
LINKAGE=$(node -p "require('$IOS_DIR/Podfile.properties.json')['ios.useFrameworks'] || 'none set'")
# Some native SDKs only link one way (React Native Firebase 26 needs dynamic frameworks), and the
# wrong setting fails in pod install, minutes into a cloud build.
if [[ -n "$WANT_FRAMEWORKS" && "$LINKAGE" != "$WANT_FRAMEWORKS" ]]; then
  die "ios.useFrameworks is '$LINKAGE' but checks.frameworks asks for '$WANT_FRAMEWORKS'. Set it with the expo-build-properties plugin in app.json."
fi
ok "Xcode project builds $BUNDLE_ID, iOS $DEPLOYMENT_TARGET and later, frameworks: $LINKAGE"

while IFS= read -r entitlement; do
  [[ -n "$ENTITLEMENTS" ]] || die "checks.entitlements asks for $entitlement, but prebuild wrote no .entitlements file"
  plist_get "$ENTITLEMENTS" "$entitlement" > /dev/null || die "the entitlements lack $entitlement, which checks.entitlements asks for"
  ok "entitlement $entitlement"
done < <(cfg_list checks.entitlements)

# Firebase must be started natively before React Native, or it fails on every iPhone at run time
# while the build itself succeeds.
if [[ "$WANT_FIREBASE" == true ]]; then
  grep -q 'FirebaseApp.configure()' "$APP_DIR/AppDelegate.swift" ||
    die "AppDelegate.swift never calls FirebaseApp.configure(): Firebase would not start on iOS. app-template/plugins/with-firebase-ios-configure.js adds it."
  ok "AppDelegate.swift starts Firebase"
fi

ATS=$(plist_get "$INFO_PLIST" NSAppTransportSecurity 2> /dev/null || echo '{}')
if [[ "$API_BASE_URL" == http://* ]]; then
  node -e '
    const ats = JSON.parse(process.argv[1]); const host = process.argv[2];
    const ok = ats.NSAllowsArbitraryLoads === true || ats.NSAllowsLocalNetworking === true && /^(\d+\.){3}\d+$|\.local$|^[^.]+$/.test(host)
      || ats.NSExceptionDomains?.[host]?.NSExceptionAllowsInsecureHTTPLoads === true;
    process.exit(ok ? 0 : 1);' "$ATS" "$API_HOST" ||
    die "App Transport Security would block http://$API_HOST: Info.plist allows neither local networking for it nor an exception domain ($ATS). Add app-template/plugins/with-ios-local-api.js to the app (README.md)."
  ok "App Transport Security lets the app reach http://$API_HOST"
fi

if [[ "$WANT_FIREBASE" == true ]]; then
  FIREBASE_COPY=$APP_DIR/GoogleService-Info.plist
  [[ -f "$FIREBASE_COPY" ]] || die "prebuild did not copy GoogleService-Info.plist into the app: set ios.googleServicesFile in the app config (README.md, Firebase)"
  PLIST_BUNDLE=$(plist_get "$FIREBASE_COPY" BUNDLE_ID)
  [[ "$PLIST_BUNDLE" == "$BUNDLE_ID" ]] ||
    die "GoogleService-Info.plist is for $PLIST_BUNDLE, not $BUNDLE_ID: download the one for the iOS app $BUNDLE_ID"
  ok "GoogleService-Info.plist ($FIREBASE_SOURCE) is for $BUNDLE_ID"
fi

# -----------------------------------------------------------------------------------------------
mb_stage "iOS JS bundle (expo export)"
# The bundle the worker will embed, built here with the same Metro, Babel and Hermes compiler, so a
# JavaScript error fails in a minute and the URL inside is checked. NODE_ENV=production as Xcode's
# bundle phase sets it.
rm -rf "$WORK/export"
# Metro's transform cache lives in the OS temp folder, which a container loses on exit. It is kept
# in the workspace volume instead, one per set of values and profile: Metro inlines EXPO_PUBLIC_*
# variables, so a cache shared across values could hand back an old one. Older caches are dropped.
METRO_KEY=$(printf '%s|%s' "$(mb_env_fingerprint)" "$EAS_PROFILE" | mb_sha | cut -c1-12)
METRO_TMP=$MB_STATE_DIR/metro-ios/$METRO_KEY
mkdir -p "$METRO_TMP"
find "$MB_STATE_DIR/metro-ios" -mindepth 1 -maxdepth 1 -type d ! -name "$METRO_KEY" -exec rm -rf {} +
TMPDIR=$METRO_TMP NODE_ENV=production mb_exec expo export --platform ios --output-dir "$WORK/export"
HBC=$(find "$WORK/export/_expo/static/js/ios" -name '*.hbc' | head -1)
[[ -n "$HBC" ]] || die "expo export produced no Hermes bundle"
is_hermes "$HBC" || die "$(basename "$HBC") is not Hermes bytecode"
if [[ -n "$API_BASE_URL" ]]; then
  grep -qaF "$API_BASE_URL" "$HBC" || die "the bundle does not contain the API URL $API_BASE_URL. The app must read it from process.env.$MB_API_VAR; change apiUrlVariable if it uses another name."
fi
BUNDLE_BYTES=$(stat -c %s "$HBC")
# An app that bundles no images or fonts has no assets folder at all.
ASSET_COUNT=0
if [[ -d "$WORK/export/assets" ]]; then ASSET_COUNT=$(find "$WORK/export/assets" -type f | wc -l); fi
ok "Hermes bytecode, $(awk -v b="$BUNDLE_BYTES" 'BEGIN { printf "%.1f MB", b / 1048576 }'), $ASSET_COUNT assets${API_BASE_URL:+, API URL inside}"

mb_info bundleIdentifier "$BUNDLE_ID"
mb_info profile "$PROFILE"
mb_info easProfile "$EAS_PROFILE"
mb_info apiBaseUrl "$API_BASE_URL"
mb_info clean "$([[ "$CLEAN" == 1 ]] && echo true || echo false)"
mb_info firebasePlist "$FIREBASE_SOURCE"
mb_info nativeProject.deploymentTarget "$DEPLOYMENT_TARGET"
mb_info nativeProject.useFrameworks "$LINKAGE"
mb_info steps.dependencyInstall "$MB_DEPS_STATUS"
mb_info steps.prebuild "$PREBUILD_STATUS"
mb_info toolchain.node "$(node --version)"
mb_info toolchain.packageManager "$MB_PM $MB_PM_VERSION"
mb_info toolchain.easCli "$EAS_VERSION"
mb_info toolchain.easImage "$EAS_IMAGE"
mb_info toolchain.expo "$(node -p "require(require.resolve('expo/package.json', { paths: ['$MOBILE'] })).version")"
mb_info toolchain.reactNative "$(node -p "require(require.resolve('react-native/package.json', { paths: ['$MOBILE'] })).version")"
mb_info toolchain.rcodesign "$(rcodesign --version | awk '{ print $2 }')"
mb_stat "steps" "$MB_PM install $MB_DEPS_STATUS, expo prebuild $PREBUILD_STATUS"
mb_stat "API base URL" "${API_BASE_URL:-none set}"
if [[ "$WANT_FIREBASE" == true ]]; then mb_stat "Firebase plist" "$FIREBASE_SOURCE"; fi

# -----------------------------------------------------------------------------------------------
mb_stage "Upload contents (.easignore)"
# Exactly what `eas build` would send to Expo, worked out with eas-cli's own ignore logic, listed
# in eas-upload.txt in the run folder. A secret in it fails the build here, before any upload.
AUDIT_RC=0
node "$HELPERS/eas.js" audit --root /workspace --list /output/eas-upload.txt > "$WORK/audit.json" || AUDIT_RC=$?
if [[ "$AUDIT_RC" == 5 ]]; then
  die "the upload would include secrets: $(json_get secrets < "$WORK/audit.json"). Add them to .easignore."
fi
[[ "$AUDIT_RC" == 0 ]] || die "could not work out the upload's contents"
UPLOAD_FILES=$(json_get files < "$WORK/audit.json")
UPLOAD_BYTES=$(json_get bytes < "$WORK/audit.json")
UPLOAD_MB=$(awk -v b="$UPLOAD_BYTES" 'BEGIN { printf "%.1f MB", b / 1048576 }')
node -e 'for (const [k, v] of JSON.parse(process.argv[1]).sections.slice(0, 6)) console.log(`${k}\t${v}`)' \
  "$(cat "$WORK/audit.json")" > "$WORK/sections.tsv"
while IFS=$'\t' read -r section bytes; do
  note "$(printf '%-28s %8s' "$section" "$(awk -v b="$bytes" 'BEGIN { printf "%.1f MB", b / 1048576 }')")"
done < "$WORK/sections.tsv"
# The iOS project generated above must stay here: uploaded, it would switch EAS to the bare workflow,
# which skips the worker's own prebuild and builds this copy instead.
! grep -qE "^ *[0-9]+  ${MB_PREFIX}(ios|android)/" /output/eas-upload.txt ||
  die ".easignore lets the generated native project into the upload, which would make EAS skip its prebuild. It must list /${MB_PREFIX}ios/ and /${MB_PREFIX}android/."
! grep -qE '^ *[0-9]+  \.build-state/' /output/eas-upload.txt ||
  die ".easignore lets .build-state/, the pipeline's own cache, into the upload. app-template/.easignore lists it."
[[ "$(json_get firebasePlist < "$WORK/audit.json")" == true || "$FIREBASE_SOURCE" != 'local file' ]] ||
  die "${MB_PREFIX}GoogleService-Info.plist exists but .easignore keeps it out of the upload"
ok "$UPLOAD_FILES files, $UPLOAD_MB before compression, no secrets; the list is eas-upload.txt"
mb_info upload.files "$UPLOAD_FILES"
mb_info upload.bytes "$UPLOAD_BYTES"
mb_stat "upload" "$UPLOAD_FILES files, $UPLOAD_MB before compression"

if [[ "$VERIFY_ONLY" == 1 ]]; then
  mb_stage "Artifacts"
  NAME="${MB_SLUG}-${MB_APP_VERSION}-$(mb_sha_tag)-ios-bundle.tar.gz"
  tar -C "$WORK/export" -czf "$WORK/$NAME" .
  mb_add_artifact "$WORK/$NAME" "$NAME"
  mb_info format bundle
  mb_info variant verify-only
  mb_part "JavaScript (Hermes bytecode)" "$BUNDLE_BYTES"
  mb_part "assets: images and fonts" "$(size_of "$WORK/export/assets")"
  mb_stat "verified" "iOS project, App Transport Security, Hermes bundle, upload contents; no binary (that needs a Mac)"
  mb_write_build_info
  mb_print_summary "ios verify · $PROFILE profile · no binary"
  exit 0
fi

# -----------------------------------------------------------------------------------------------
mb_stage "Reuse check"
# The inputs of the binary are the files EAS would be sent, so a change .easignore keeps out does not
# cost a cloud build. The visible values of the EAS environment count too; a secret's value cannot be
# read, so after changing one, pass -Force.
ENV_LISTING=$(cd "$MOBILE" && eas env:list --environment "$EAS_ENV" --format short 2> /dev/null || true)
INPUT_HASH=$({
  json_get contentHash < "$WORK/audit.json"
  printf '\nprofile=%s api=%s=%s image=%s eas=%s env=%s\n' "$EAS_PROFILE" "$MB_API_VAR" "$API_BASE_URL" \
    "$EAS_IMAGE" "$EAS_VERSION" "$(cfg buildEnv '{}')"
  printf '%s\n' "$ENV_LISTING"
} | mb_sha | cut -c1-16)
kv "input hash" "$INPUT_HASH"
# passEnv reaches this container only. The worker reads its values from the EAS environment.
while IFS= read -r name; do
  grep -q "^$name=" <<< "$ENV_LISTING" ||
    warn "$name is in passEnv but not in the EAS '$EAS_ENV' environment, so the cloud build will not have it: eas env:create"
done < <(cfg_list passEnv)
REUSED=false
if [[ "$FORCE" == 1 ]]; then
  info "-Force: building even if an identical build exists"
else
  node "$HELPERS/eas.js" find --profile "$EAS_PROFILE" --hash "$INPUT_HASH" > "$WORK/build.json"
  if [[ -s "$WORK/build.json" ]]; then
    REUSED=true
    BUILD_ID=$(json_get id < "$WORK/build.json")
    ok "build $BUILD_ID from $(json_get completedAt < "$WORK/build.json") has these exact inputs: downloading it instead of building again"
  else
    info "no finished $EAS_PROFILE build has these inputs"
  fi
fi

# -----------------------------------------------------------------------------------------------
mb_stage "Cloud build (EAS macOS worker)"
if [[ "$REUSED" == true ]]; then
  info "skipped: reusing $BUILD_ID"
else
  # buildEnv and the run's API address reach the worker through the profile's env in the workspace
  # copy of eas.json; the next sync restores the file from the repository.
  node -e '
    const fs = require("fs"); const f = process.argv[1]; const j = JSON.parse(fs.readFileSync(f, "utf8"));
    const p = j.build[process.argv[2]];
    p.env = { ...(p.env || {}), ...JSON.parse(process.argv[3]), ...(process.argv[5] ? { [process.argv[4]]: process.argv[5] } : {}) };
    fs.writeFileSync(f, JSON.stringify(j, null, 2) + "\n");' "$MOBILE/eas.json" "$EAS_PROFILE" "$(cfg buildEnv '{}')" "$MB_API_VAR" "$API_BASE_URL"
  MESSAGE="kw:$INPUT_HASH $(mb_sha_tag) $PROFILE"
  info "eas build --platform ios --profile $EAS_PROFILE (uploads /workspace filtered by .easignore)"
  BUILD_ID=$(node "$HELPERS/eas.js" start --profile "$EAS_PROFILE" --message "$MESSAGE")
  kv "build" "$BUILD_ID"
  WAIT_RC=0
  node "$HELPERS/eas.js" wait --id "$BUILD_ID" --out "$WORK/build.json" --logs /output/eas-logs || WAIT_RC=$?
  case "$WAIT_RC" in
    0) ok "EAS build $BUILD_ID finished" ;;
    2) die "the EAS build failed. The worker's logs are in eas-logs/ in the run folder; the lines above are from the failing phase." ;;
    3) die "the EAS build was cancelled" ;;
    130) exit 130 ;;
    *) die "waiting for EAS build $BUILD_ID failed (exit $WAIT_RC)" ;;
  esac
fi

# The build's page on expo.dev: its logs, and for an ad hoc build the install link for a registered
# iPhone. Named from the build itself, so it is right for a reused build too.
BUILD_PAGE="https://expo.dev/accounts/$(json_get app.ownerAccount.name < "$WORK/build.json")/projects/$(json_get app.slug < "$WORK/build.json")/builds/$BUILD_ID"
kv "on expo.dev" "$BUILD_PAGE"

# -----------------------------------------------------------------------------------------------
mb_stage "Download and verify"
ARCHIVE_URL=$(json_get artifacts.applicationArchiveUrl < "$WORK/build.json")
[[ -n "$ARCHIVE_URL" ]] || ARCHIVE_URL=$(json_get artifacts.buildUrl < "$WORK/build.json")
[[ -n "$ARCHIVE_URL" ]] || die "build $BUILD_ID has no application archive"
RAW=$WORK/app.$EXT
rm -f "$RAW"
info "downloading the $EXT"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 -o "$RAW" "$ARCHIVE_URL"
kv "downloaded" "$(awk -v b="$(stat -c %s "$RAW")" 'BEGIN { printf "%.1f MB", b / 1048576 }')"

# What the archive is and who signed it: verify.sh, the same code selftest.sh exercises.
ios_verify_app "$RAW" "$EXT" "$PLATFORM" "${PROFILE_KIND:-}" "$BUNDLE_ID" "$API_BASE_URL" "$MB_APP_VERSION" "$WORK" /output

# -----------------------------------------------------------------------------------------------
if [[ "$SUBMIT" == 1 ]]; then
  mb_stage "Submit to TestFlight"
  if [[ "$PROFILE" != store ]]; then
    warn "-Submit applies to the store profile only; skipped"
  else
    node -e '
      const fs = require("fs"); const f = process.argv[1]; const j = JSON.parse(fs.readFileSync(f, "utf8"));
      j.submit = j.submit || {}; const s = (j.submit["ios-store"] = j.submit["ios-store"] || {});
      s.ios = { ...(s.ios || {}), ascAppId: process.argv[2] };
      fs.writeFileSync(f, JSON.stringify(j, null, 2) + "\n");' "$MOBILE/eas.json" "$ASC_APP_ID"
    info "eas submit --platform ios --id $BUILD_ID (EAS uploads its copy; nothing is re-sent from here)"
    (cd "$MOBILE" && eas submit --platform ios --profile ios-store --id "$BUILD_ID" --non-interactive --wait)
    ok "submitted to App Store Connect; TestFlight processing takes a few minutes more"
    mb_stat "TestFlight" "build $BUILD_NUMBER submitted"
  fi
fi

# -----------------------------------------------------------------------------------------------
if [[ "$RUN_SIM" == 1 ]]; then
  mb_stage "Cloud simulator"
  if [[ "$PROFILE" != simulator ]]; then
    warn "-Run applies to the simulator profile only; skipped"
  else
    SIM_RC=0
    node "$HELPERS/eas.js" simulator --id "$BUILD_ID" --name "${MB_SLUG}-$(mb_sha_tag)" > "$WORK/sim.json" || SIM_RC=$?
    if [[ "$SIM_RC" == 0 ]]; then
      SIM_URL=$(json_get url < "$WORK/sim.json")
      ok "the app is running in an iOS Simulator on EAS; open it in a browser:"
      kv "session" "$SIM_URL"
      note "it stops after 15 idle minutes, or now with: eas simulator:stop $(json_get id < "$WORK/sim.json")"
      mb_stat "cloud simulator" "$SIM_URL"
    elif [[ "$SIM_RC" == 4 ]]; then
      warn "EAS Simulator is not enabled for this account, so nothing was started. The build is still here."
    else
      die "eas simulator:start failed"
    fi
  fi
fi

# -----------------------------------------------------------------------------------------------
mb_stage "Artifacts"
NAME="${MB_SLUG}-${MB_APP_VERSION}-$(mb_sha_tag)-ios-${PROFILE}-b${BUILD_NUMBER}.${EXT}"
mb_add_artifact "$RAW" "$NAME"

mb_info format "$EXT"
mb_info variant "$PROFILE"
mb_info versionName "$VERSION"
mb_info buildNumber "$BUILD_NUMBER"
mb_info platform "$GOT_PLATFORM"
mb_info minimumOs "$MIN_OS"
mb_info architectures "$ARCHS"
mb_info eas.buildId "$BUILD_ID"
mb_info eas.url "$BUILD_PAGE"
mb_info eas.reused "$REUSED"
mb_info eas.inputHash "$INPUT_HASH"
mb_info eas.message "$(json_get message < "$WORK/build.json")"
mb_info eas.queueSeconds "$(secs_of metrics.buildQueueTime)"
mb_info eas.buildSeconds "$(secs_of metrics.buildDuration)"
mb_info eas.expiresAt "$(json_get expirationDate < "$WORK/build.json")"
mb_info toolchain.xcode "$XCODE ($XCODE_BUILD)"
mb_info toolchain.iosSdk "$SDK"
[[ -z "${SIM_URL:-}" ]] || mb_info simulatorSession "$SIM_URL"

# What makes up the app, by size on disk: the answer to "why is the download this big".
EXE_BYTES=$(stat -c %s "$EXECUTABLE")
JS_BYTES=$(stat -c %s "$JSBUNDLE")
FW_BYTES=$(size_of "$APP/Frameworks")
{
  printf 'executable (%s)\t%s\n' "${ARCHS:-?}" "$EXE_BYTES"
  printf 'JavaScript (Hermes bytecode)\t%s\n' "$JS_BYTES"
  printf 'frameworks\t%s\n' "$FW_BYTES"
  printf 'assets and resources\t%s\n' "$(($(size_of "$APP") - EXE_BYTES - JS_BYTES - FW_BYTES))"
} > "$WORK/parts.tsv"
while IFS=$'\t' read -r label bytes; do mb_part "$label" "$bytes"; done < "$WORK/parts.tsv"

mb_stat "EAS build" "$BUILD_ID$([[ "$REUSED" == true ]] && echo " (reused: same inputs)")"
mb_stat "signing" "$SIGNING_DESC"
mb_stat "built with" "Xcode $XCODE, $SDK"
mb_write_build_info
mb_print_summary "ios $PROFILE · $GOT_PLATFORM · build $BUILD_NUMBER$([[ "$REUSED" == true ]] && echo ' · reused')"
