#!/usr/bin/env bash
# Android build: an APK or AAB of an Expo app, built entirely inside the toolchain container.
# Driven by build.ps1; see README.md. The run's options arrive as MB_* environment variables, the
# project's settings from /pipeline/config.json.
set -Eeuo pipefail
# shellcheck source=docker/lib.sh
source /opt/mobile-build/lib.sh
mb_start_logging "$@"

export MB_TARGET=android MB_TOOLCHAIN=android

FORMAT=${MB_FORMAT:-apk}
ABIS=${MB_ABIS:-arm64-v8a}
CLEAN=${MB_CLEAN:-0}
MAX_WORKERS=${MB_MAX_WORKERS:-$(cfg gradle.maxWorkers 4)}
GRADLE_XMX=$(cfg gradle.heap 4g)
API_BASE_URL=${MB_API_BASE_URL:-}
KEYSTORE=${MB_KEYSTORE_FILE:-}
KEY_ALIAS=${MB_KEY_ALIAS:-}
SKIP_LINT=$(cfg skipReleaseLint true)

ANDROID_DIR=$MOBILE/android

# Installed versions of one SDK component, e.g. sdk_versions ndk -> "26.1.10909125".
sdk_versions() { find "$ANDROID_HOME/$1" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort -V | paste -sd ' '; }

mb_stage_total 7

# -----------------------------------------------------------------------------------------------
mb_stage "Toolchain and inputs"

case "$FORMAT" in
  apk) TASK=assembleRelease ;;
  aab) TASK=bundleRelease ;;
  *) die "MB_FORMAT must be apk or aab, got '$FORMAT'" ;;
esac
ABI_RE='(arm64-v8a|armeabi-v7a|x86|x86_64)'
[[ "$ABIS" =~ ^$ABI_RE(,$ABI_RE)*$ ]] || die "MB_ABIS must be a comma-separated list of arm64-v8a, armeabi-v7a, x86, x86_64; got '$ABIS'"
[[ -z "$API_BASE_URL" || "$API_BASE_URL" =~ ^https?://[^[:space:]]+$ ]] || die "MB_API_BASE_URL must be an http:// or https:// URL, got '$API_BASE_URL'"
[[ "$MAX_WORKERS" =~ ^[1-9][0-9]*$ ]] || die "gradle.maxWorkers must be a positive integer, got '$MAX_WORKERS'"
[[ "$GRADLE_XMX" =~ ^[1-9][0-9]*[gm]$ ]] || die "gradle.heap must look like 4g or 3072m, got '$GRADLE_XMX'"

if [[ -n "$KEYSTORE" ]]; then
  [[ -f "$KEYSTORE" ]] || die "keystore $KEYSTORE is not mounted"
  [[ -n "$KEY_ALIAS" ]] || die "a release keystore needs MB_KEY_ALIAS"
  [[ -n "${ANDROID_KEYSTORE_PASSWORD:-}" ]] || die "a release keystore needs ANDROID_KEYSTORE_PASSWORD in the host environment"
  SIGNING=release
else
  SIGNING=debug
fi

mb_detect_package_manager
kv "project" "$MB_SLUG${MB_PREFIX:+, app in ${MB_PREFIX%/}}"
kv "output" "$FORMAT, built by Gradle $TASK"
kv "ABIs" "${ABIS//,/, }"
kv "API base URL" "${API_BASE_URL:-none set}${API_BASE_URL:+ (frozen into the JS bundle as $MB_API_VAR)}"
kv "signing" "$([[ "$SIGNING" == release ]] && echo "release keystore, alias $KEY_ALIAS" || echo "debug keystore from expo prebuild")"
kv "Gradle" "$MAX_WORKERS workers, $GRADLE_XMX heap, Kotlin in-process, no daemon"
kv "java" "$(java -version 2>&1 | head -1)"
kv "node, $MB_PM" "$(node --version), $MB_PM $MB_PM_VERSION"
kv "Android SDK" "NDK $(sdk_versions ndk), CMake $(sdk_versions cmake), build-tools $(sdk_versions build-tools)"
if [[ "$SIGNING" == debug ]]; then
  warn "debug-signed: it installs and runs, and Google Play rejects it"
fi
if [[ "$CLEAN" == 1 ]]; then
  info "clean build: the native project is regenerated and every native build output is deleted"
fi
ccache -z > /dev/null

# -----------------------------------------------------------------------------------------------
mb_stage "Sync sources"
mb_sync_sources
cd /workspace

# -----------------------------------------------------------------------------------------------
mb_stage "Dependencies"
mb_install_deps

# -----------------------------------------------------------------------------------------------
mb_stage "Pre-build commands"
mb_pre_build

# -----------------------------------------------------------------------------------------------
mb_stage "Native project (expo prebuild)"

# Read by app.config and config plugins at prebuild, and inlined by Metro at bundle time.
mb_export_build_env
mb_report_pass_env

# Everything prebuild usually reads. A config plugin or a file kept anywhere else is not seen here:
# after changing one, build with -Clean.
PREBUILD_HASH=$({
  mb_hash_paths "${MB_PREFIX}app.json" "${MB_PREFIX}app.config.js" "${MB_PREFIX}app.config.ts" \
    "${MB_PREFIX}package.json" "$MB_LOCKFILE" "${MB_PREFIX}react-native.config.js" \
    "${MB_PREFIX}google-services.json" "${MB_PREFIX}plugins" "${MB_PREFIX}modules" "${MB_PREFIX}assets"
  mb_env_fingerprint
} | mb_sha)

if [[ "$CLEAN" == 1 ]]; then
  info "deleting android/ and the native build output of every library"
  rm -rf "$ANDROID_DIR"
  find /workspace -regextype posix-extended -type d \
    -regex '.*/node_modules/(@[^/]+/)?[^/]+/android/(build|\.cxx)' -prune -exec rm -rf {} +
  mb_marker_clear prebuild
fi

if [[ -x "$ANDROID_DIR/gradlew" ]] && mb_marker_matches prebuild "$PREBUILD_HASH"; then
  info "app config, plugins, assets and lockfile unchanged: reusing android/ so Gradle builds incrementally"
  PREBUILD_STATUS=skipped
else
  mb_marker_clear prebuild
  info "expo prebuild --platform android --clean"
  # prebuild rewrites the scripts in the app's package.json. That is the /workspace copy; the next
  # sync restores it from /src, and the hash above is taken before prebuild runs.
  mb_exec expo prebuild --platform android --clean --no-install
  mb_marker_write prebuild "$PREBUILD_HASH"
  PREBUILD_STATUS=ran
fi

# Android blocks plain http in release builds, and the app would then fail every request with
# nothing on screen to say why.
if [[ "$API_BASE_URL" == http://* ]]; then
  if grep -qE 'usesCleartextTraffic="true"|networkSecurityConfig' "$ANDROID_DIR/app/src/main/AndroidManifest.xml"; then
    ok "the manifest lets the app reach the http:// API"
  else
    warn "the API is http:// but the manifest does not allow cleartext traffic, so a release build cannot reach it. Add app-template/plugins/with-cleartext-traffic.js to the app (README.md)."
  fi
fi

# -----------------------------------------------------------------------------------------------
mb_stage "Gradle $TASK"
cd "$ANDROID_DIR"

# The JS bundle task's Gradle inputs are files in the app's folder only. It cannot see workspace
# packages Metro also bundles, nor EXPO_PUBLIC_* values, so Gradle could call it up to date and
# package a stale bundle. Deleting its outputs makes it run every time; native work stays
# incremental.
rm -rf app/build/generated/assets/createBundleReleaseJsAndAssets \
  app/build/generated/res/createBundleReleaseJsAndAssets

GRADLE_ARGS=(
  "$TASK"
  --no-daemon
  --build-cache
  --console=plain
  "--max-workers=$MAX_WORKERS"
  "-Dorg.gradle.jvmargs=-Xmx$GRADLE_XMX -XX:MaxMetaspaceSize=1g -XX:+HeapDumpOnOutOfMemoryError -Dfile.encoding=UTF-8"
  -Porg.gradle.java.installations.auto-download=false
  -Pkotlin.compiler.execution.strategy=in-process
  -Pandroid.builder.sdkDownload=false
  "-PreactNativeArchitectures=$ABIS"
)
# Release lint is not part of producing the artifact, it is slow, and it can break the build: it
# resolves compileOnly dependencies, and some libraries declare ones that are on no public Maven
# repository. Lint stays available in Android Studio. "skipReleaseLint": false runs it.
if [[ "$SKIP_LINT" == true ]]; then
  GRADLE_ARGS+=(-x lintVitalAnalyzeRelease -x lintVitalReportRelease -x lintVitalRelease)
fi
info "./gradlew $TASK for ${ABIS//,/, }"
note "${GRADLE_ARGS[*]}"

# Release signing goes through AGP's injected-signing properties, the ones Android Studio's
# "Generate Signed Bundle" uses, so no generated file is edited. They have to be -P flags:
# Gradle silently ignores ORG_GRADLE_PROJECT_* variables whose names contain dots, which every one
# of these does, and the build would sign with the debug key instead.
# The flags exist only inside this container and are never printed: the info line above shows
# GRADLE_ARGS alone, and the ERR trap reports the unexpanded command text. The artifact's signer
# is checked against the keystore afterwards, so a silently ignored key fails the build.
SIGNING_ARGS=()
if [[ "$SIGNING" == release ]]; then
  SIGNING_ARGS=(
    "-Pandroid.injected.signing.store.file=$KEYSTORE"
    "-Pandroid.injected.signing.store.password=$ANDROID_KEYSTORE_PASSWORD"
    "-Pandroid.injected.signing.key.alias=$KEY_ALIAS"
    "-Pandroid.injected.signing.key.password=${ANDROID_KEY_PASSWORD:-$ANDROID_KEYSTORE_PASSWORD}"
  )
  info "signing with the mounted keystore, alias $KEY_ALIAS"
fi

# NODE_ENV=production for the Gradle run only, which is where Metro bundles. Setting it for
# pnpm install would skip devDependencies.
NODE_ENV=production ./gradlew "${GRADLE_ARGS[@]}" "${SIGNING_ARGS[@]}"

# -----------------------------------------------------------------------------------------------
mb_stage "Artifacts"

BT="$ANDROID_HOME/build-tools/$(sdk_versions build-tools | awk '{ print $NF }')"
if [[ "$FORMAT" == apk ]]; then
  RAW=app/build/outputs/apk/release/app-release.apk
else
  RAW=app/build/outputs/bundle/release/app-release.aab
fi
[[ -f "$RAW" ]] || die "Gradle succeeded but $RAW does not exist"

if [[ "$FORMAT" == apk ]]; then
  BADGING=$("$BT/aapt2" dump badging "$RAW")
  APP_ID=$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" <<< "$BADGING")
  VERSION_NAME=$(sed -n "s/.*versionName='\([^']*\)'.*/\1/p" <<< "$BADGING" | head -1)
  VERSION_CODE=$(sed -n "s/.*versionCode='\([^']*\)'.*/\1/p" <<< "$BADGING" | head -1)
  NATIVE=$(sed -n "s/^native-code: //p" <<< "$BADGING" | tr -d "'")
  CERTS=$("$BT/apksigner" verify --print-certs "$RAW")
  # build-tools 37 prints "V2 Signer: certificate ..." where earlier versions printed
  # "Signer #1 certificate ..."; accept both, first match.
  CERT_SHA256=$(sed -n -E 's/^(Signer #1|V[0-9]+ Signer:?) certificate SHA-256 digest: //p' <<< "$CERTS" | head -1)
  CERT_DN=$(sed -n -E 's/^(Signer #1|V[0-9]+ Signer:?) certificate DN: //p' <<< "$CERTS" | head -1)
else
  APP_ID=$(sed -n "s/^\s*applicationId '\(.*\)'/\1/p" app/build.gradle | head -1)
  VERSION_NAME=$(sed -n 's/^\s*versionName "\(.*\)"/\1/p' app/build.gradle | head -1)
  VERSION_CODE=$(sed -n 's/^\s*versionCode \([0-9]*\)/\1/p' app/build.gradle | head -1)
  NATIVE=$(unzip -Z1 "$RAW" 'base/lib/*' 2>/dev/null | cut -d/ -f3 | sort -u | tr '\n' ' ' || true)
  CERTS=$(keytool -printcert -jarfile "$RAW")
  CERT_SHA256=$(sed -n 's/^\s*SHA256: //p' <<< "$CERTS" | head -1 | tr -d ':' | tr 'A-F' 'a-f')
  CERT_DN=$(sed -n 's/^Owner: //p' <<< "$CERTS" | head -1)
fi
export MB_APP_VERSION=$VERSION_NAME
kv "application id" "$APP_ID"
kv "version" "$VERSION_NAME (versionCode $VERSION_CODE)"
kv "native code" "$NATIVE"
kv "signed by" "$CERT_DN"
kv "certificate" "SHA-256 $CERT_SHA256"

# The name and build-info.json say how the artifact is signed, so prove it rather than trust the
# flags: an upload that is quietly debug-signed is the failure this exists to stop.
if [[ "$SIGNING" == release ]]; then
  WANT_SHA256=$(keytool -exportcert -keystore "$KEYSTORE" -alias "$KEY_ALIAS" -storepass:env ANDROID_KEYSTORE_PASSWORD | sha256sum | cut -c1-64)
  [[ "$CERT_SHA256" == "$WANT_SHA256" ]] ||
    die "the $FORMAT is signed by '$CERT_DN' ($CERT_SHA256), not by '$KEY_ALIAS' from the keystore ($WANT_SHA256)"
  ok "signature verified against the keystore's certificate"
elif [[ "$CERT_DN" != *"CN=Android Debug"* ]]; then
  die "no keystore was given, yet the $FORMAT is signed by '$CERT_DN'"
fi

ALL_ABIS=$(tr ',' '\n' <<< "$ABIS" | sort -u | tr '\n' ',')
if [[ "$ALL_ABIS" == "arm64-v8a,armeabi-v7a,x86,x86_64," ]]; then
  ABI_TAG=universal
else
  ABI_TAG=${ABIS//,/+}
fi
if [[ "$SIGNING" == debug ]]; then KEY_TAG=-debugkey; else KEY_TAG=''; fi
VARIANT="release${KEY_TAG}-${ABI_TAG}"
mb_add_artifact "$RAW" "${MB_SLUG}-${MB_APP_VERSION}-$(mb_sha_tag)-${VARIANT}.${FORMAT}"

# build-info.json
WRAPPER_URL=$(sed -n 's/^distributionUrl=//p' gradle/wrapper/gradle-wrapper.properties)
RN_DIR=$(dirname "$(node -p "require.resolve('react-native/package.json', { paths: ['$MOBILE'] })")")
RN_TOML="$RN_DIR/gradle/libs.versions.toml"
# The value an ext property in the generated android/build.gradle resolves to: the last quoted
# string on its line, which is the default after `findProperty(...) ?:`.
ext_value() { sed -nE "s/^\s*$1 = .*'([^']+)'[^']*$/\1/p; s/^\s*$1 = \"([^\"]+)\".*/\1/p" build.gradle | head -1; }
# version_of <gradle name> <catalog name>: the generated build.gradle where the template still sets it,
# then gradle.properties (expo-build-properties writes there), then React Native's own catalog.
version_of() {
  local v
  v=$(ext_value "$1")
  if [[ -z "$v" ]]; then v=$(sed -n "s/^android\.$1=//p" gradle.properties | head -1); fi
  if [[ -z "$v" ]]; then v=$(sed -nE "s/^$2 = \"(.*)\"/\1/p" "$RN_TOML" | head -1); fi
  printf '%s' "$v"
}

mb_info applicationId "$APP_ID"
mb_info versionName "$VERSION_NAME"
mb_info versionCode "$VERSION_CODE"
mb_info format "$FORMAT"
mb_info variant "$VARIANT"
mb_info abis "$(node -p "JSON.stringify('$ABIS'.split(','))")"
mb_info apiBaseUrl "$API_BASE_URL"
mb_info clean "$([[ "$CLEAN" == 1 ]] && echo true || echo false)"
mb_info signing.keystore "$SIGNING"
mb_info signing.certificateDn "$CERT_DN"
mb_info signing.certificateSha256 "$CERT_SHA256"
if [[ "$SIGNING" == release ]]; then mb_info signing.keyAlias "$KEY_ALIAS"; fi
mb_info steps.dependencyInstall "$MB_DEPS_STATUS"
mb_info steps.prebuild "$PREBUILD_STATUS"
mb_info toolchain.node "$(node --version)"
mb_info toolchain.packageManager "$MB_PM $MB_PM_VERSION"
mb_info toolchain.java "$(java -version 2>&1 | head -1)"
mb_info toolchain.gradle "$(sed -n 's/.*gradle-\(.*\)-\(all\|bin\)\.zip/\1/p' <<< "$WRAPPER_URL")"
mb_info toolchain.androidGradlePlugin "$(sed -n 's/^agp = "\(.*\)"/\1/p' "$RN_TOML")"
mb_info toolchain.kotlin "$(version_of kotlinVersion kotlin)"
mb_info toolchain.compileSdk "$(version_of compileSdkVersion compileSdk)"
mb_info toolchain.targetSdk "$(version_of targetSdkVersion targetSdk)"
mb_info toolchain.minSdk "$(version_of minSdkVersion minSdk)"
mb_info toolchain.buildTools "$(version_of buildToolsVersion buildTools)"
mb_info toolchain.ndk "$(version_of ndkVersion ndkVersion)"
mb_info toolchain.cmake "$(sdk_versions cmake)"
mb_info toolchain.expo "$(node -p "require(require.resolve('expo/package.json', { paths: ['$MOBILE'] })).version")"
mb_info toolchain.reactNative "$(node -p "require('$RN_DIR/package.json').version")"
mb_info toolchain.ccache "$(ccache --version | head -1)"

# What makes up the file, by compressed size: the answer to "why is the APK this big".
# An AAB keeps the same entries under base/, so the prefix is dropped before grouping.
unzip -v "$RAW" | awk '
  $1 ~ /^[0-9]+$/ && NF >= 8 {
    name = $NF; size = $3; sub(/^base\//, "", name)
    if (name ~ /^lib\//)                         { split(name, p, "/"); group = "native code " p[2] }
    else if (name ~ /(^|\/)classes[0-9]*\.dex$/)  group = "Java and Kotlin (DEX)"
    else if (name ~ /index\.android\.bundle$/)   group = "JavaScript (Hermes bytecode)"
    else if (name ~ /^assets\//)                 group = "assets: images and fonts"
    else if (name ~ /^res\// || name ~ /^resources\.(arsc|pb)$/) group = "Android resources"
    else                                          group = "manifests, signatures, other"
    total[group] += size
  }
  END { for (g in total) printf "%s\t%d\n", g, total[g] }' > /tmp/mb-parts.tsv
while IFS=$'\t' read -r label bytes; do mb_part "$label" "$bytes"; done < /tmp/mb-parts.tsv

# ccache: how much of this run's C++ was served from the cache.
CC_STATS=$(ccache --print-stats)
cc_stat() { awk -v k="$1" '$1 == k { v = $2 } END { print v + 0 }' <<< "$CC_STATS"; }
CC_HITS=$(($(cc_stat direct_cache_hit) + $(cc_stat preprocessed_cache_hit)))
CC_MISSES=$(cc_stat cache_miss)
CC_CALLS=$((CC_HITS + CC_MISSES))
if ((CC_CALLS > 0)); then
  mb_stat "ccache" "$CC_CALLS C++ compiles, $CC_HITS from the cache ($((100 * CC_HITS / CC_CALLS))%)"
else
  mb_stat "ccache" "no C++ compiled this run: the native build was up to date"
fi
mb_stat "steps" "$MB_PM install $MB_DEPS_STATUS, expo prebuild $PREBUILD_STATUS"
mb_stat "signing" "$([[ "$SIGNING" == release ]] && echo "release key $KEY_ALIAS, verified" || echo "debug key (not for Google Play)")"
mb_stat "API base URL" "${API_BASE_URL:-none set}"
mb_info ccache.compiles "$CC_CALLS"
mb_info ccache.hits "$CC_HITS"

mb_write_build_info
mb_print_summary "android ${FORMAT} · ${ABIS//,/ + } · $([[ "$SIGNING" == release ]] && echo release-signed || echo debug-signed)"
