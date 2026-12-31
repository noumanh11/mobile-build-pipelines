#!/usr/bin/env bash
# Shared by build.sh and the scripts beside it. Sourced, never executed.
#
# Contract with the host (build.ps1):
#
#   /src                   the app's repository, read-only bind mount. Never written.
#   /pipeline/config.json  pipeline.config.json, read-only.
#   /workspace             named volume: synced sources, Linux node_modules, the native project.
#   /output                the run folder. Artifacts, build.log and build-info.json land here.
#   /cache/*               named volumes for every tool cache.
#
# Everything the build writes goes to /workspace, /output or /cache, so the app's own checkout is
# never touched.

# ---------------------------------------------------------------------------------------------
# Logging
#
# The build never formats its own output. It emits events (mb_event: a stage started, a step,
# a warning, an artifact) and lets tool output through untouched; pretty.js turns that stream
# into the coloured console view and writes the complete, unfiltered stream to build.log.
# ---------------------------------------------------------------------------------------------

MB_PRETTY=/opt/mobile-build/pretty.js

# Re-executes the calling script with its combined output piped through the renderer. The
# renderer is the only consumer and it writes build.log itself, so the log is complete the
# moment the pipeline ends. If it cannot start, the build still runs, with plain output.
mb_start_logging() {
  if [[ "${MB_LOGGED:-0}" == 1 ]]; then
    return 0
  fi
  export MB_LOGGED=1
  mkdir -p /output
  : > /output/build.log

  # The child reports its own failures; this wrapper only hands back the exit code.
  trap - ERR
  set +e
  # Ctrl+C and docker stop reach the child too, and it decides what to do (the iOS build cancels
  # its cloud build). This wrapper waits for it rather than dying first, which would end the
  # container mid-cleanup. A trap, not an ignore: an ignored signal stays ignored in the children.
  trap ':' INT TERM
  local rc
  if node "$MB_PRETTY" --check 2> /dev/null; then
    "$0" "$@" 2>&1 | node "$MB_PRETTY"
    rc=${PIPESTATUS[0]}
  else
    echo "pretty.js is unavailable; plain output follows" >&2
    exec 3>&1
    "$0" "$@" 2>&1 | sed -u -E 's/^\x1e//; s/\t/  /g' | tee /dev/fd/3 |
      sed -u -E 's/\x1B\[[0-9;?]*[ -/]*[@-~]//g; s/\r$//' >> /output/build.log
    rc=${PIPESTATUS[0]}
  fi
  exit "$rc"
}

# mb_event <kind> [field...]: one line, \x1e<kind>\t<field>\t..., for pretty.js. Tabs and
# newlines inside a field would break the framing, so they become spaces.
mb_event() {
  local kind=$1 field
  shift
  printf '\x1e%s' "$kind"
  for field in "$@"; do
    field=${field//$'\t'/ }
    printf '\t%s' "${field//$'\n'/ }"
  done
  printf '\n'
}

info() { mb_event info "$*"; }
note() { mb_event note "$*"; }
warn() { mb_event warn "$*"; }
ok() { mb_event ok "$*"; }
step() { mb_event step "$*"; }
kv() { mb_event kv "$1" "$2"; }
die() {
  mb_event error "$*"
  mb_fail 1 "${BASH_LINENO[0]}" "die: $*" "${BASH_SOURCE[1]##*/}"
}

mb_fmt_secs() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }

# ---------------------------------------------------------------------------------------------
# Stages and failure reporting
# ---------------------------------------------------------------------------------------------

MB_BUILD_START=$SECONDS
MB_STAGE_NUM=0
MB_STAGE_TOTAL=0
MB_STAGE_NAME=''
MB_STAGE_START=0
MB_STAGES_FILE=/tmp/mb-stages.tsv
: > "$MB_STAGES_FILE"

mb_stage_total() { MB_STAGE_TOTAL=$1; }

mb_stage_end() {
  if [[ -n "$MB_STAGE_NAME" ]]; then
    local took=$((SECONDS - MB_STAGE_START))
    mb_event stage_end "$MB_STAGE_NUM" "$MB_STAGE_TOTAL" "$MB_STAGE_NAME" "$took"
    printf '%s\t%s\n' "$MB_STAGE_NAME" "$took" >> "$MB_STAGES_FILE"
    MB_STAGE_NAME=''
  fi
}

mb_stage() {
  mb_stage_end
  MB_STAGE_NUM=$((MB_STAGE_NUM + 1))
  MB_STAGE_NAME=$1
  MB_STAGE_START=$SECONDS
  mb_event stage "$MB_STAGE_NUM" "$MB_STAGE_TOTAL" "$1"
}

# Reports the failure as one event (pretty.js draws it, with the last tool output before it)
# and exits with the failing command's code.
mb_fail() {
  local rc=$1 line=$2 cmd=$3 file=${4:-build.sh}
  trap - ERR
  mb_event failed "$MB_STAGE_NUM" "$MB_STAGE_TOTAL" "${MB_STAGE_NAME:-startup}" "$rc" "$cmd" "$line" \
    "$((SECONDS - MB_STAGE_START))" "$((SECONDS - MB_BUILD_START))" "$file"
  exit "$rc"
}

# $4 is the file the failing line is in: build.sh, or lib.sh when a helper failed.
mb_on_error() { mb_fail "$1" "$2" "$3" "$4"; }
trap 'mb_on_error $? $LINENO "$BASH_COMMAND" "${BASH_SOURCE[0]##*/}"' ERR

# ---------------------------------------------------------------------------------------------
# Configuration: pipeline.config.json, and where the app is
# ---------------------------------------------------------------------------------------------

MB_CONFIG=/pipeline/config.json

# cfg <dotted.path> [default]: one value. An empty string counts as not set. Objects print as JSON.
cfg() {
  node -e '
    const [file, path, fallback = ""] = process.argv.slice(1);
    let v = JSON.parse(require("fs").readFileSync(file, "utf8").replace(/^\uFEFF/, ""));
    for (const k of path.split(".")) v = v == null ? undefined : v[k];
    process.stdout.write(v == null || v === "" ? fallback : typeof v === "object" ? JSON.stringify(v) : String(v));
  ' "$MB_CONFIG" "$1" "${2:-}"
}

# cfg_list <dotted.path>: the items of an array, one per line.
cfg_list() {
  node -e '
    const [file, path] = process.argv.slice(1);
    let v = JSON.parse(require("fs").readFileSync(file, "utf8").replace(/^\uFEFF/, ""));
    for (const k of path.split(".")) v = v == null ? undefined : v[k];
    for (const item of Array.isArray(v) ? v : v == null || v === "" ? [] : [v]) console.log(item);
  ' "$MB_CONFIG" "$1"
}

# The app's folder relative to the repository root ("." when it is the root), and the paths built
# from it. MB_PREFIX is "" or "apps/mobile/", for joining.
export MB_MOBILE_REL=${MB_MOBILE_REL:-.}
if [[ "$MB_MOBILE_REL" == . ]]; then
  MOBILE=/workspace MB_PREFIX=''
else
  MOBILE=/workspace/$MB_MOBILE_REL MB_PREFIX=$MB_MOBILE_REL/
fi

# The variable the app reads its API address from. EXPO_PUBLIC_* names are inlined by Metro.
MB_API_VAR=$(cfg apiUrlVariable EXPO_PUBLIC_API_BASE_URL)

# Exports "buildEnv" from the config, and the API address, for prebuild and Metro. .env files are
# never copied into a build, so this is how a value reaches the app.
mb_export_build_env() {
  local pair
  node -e '
    const env = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8").replace(/^\uFEFF/, "")).buildEnv || {};
    for (const [k, v] of Object.entries(env)) {
      if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(k)) { console.error("error: buildEnv has a bad variable name: " + k); process.exit(1); }
      process.stdout.write(k + "=" + v + "\0");
    }' "$MB_CONFIG" > /tmp/mb-build-env
  while IFS= read -r -d '' pair; do export "${pair?}"; done < /tmp/mb-build-env
  if [[ -n "${MB_API_BASE_URL:-}" ]]; then export "$MB_API_VAR=$MB_API_BASE_URL"; fi
}

# A hash of every value the config feeds into the app: buildEnv, passEnv and the API address. It
# goes into the prebuild marker, so changing a value regenerates the native project. Only the hash
# is ever stored, never a value.
mb_env_fingerprint() {
  node -e '
    const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8").replace(/^\uFEFF/, ""));
    const names = [...new Set([...Object.keys(c.buildEnv || {}), ...(c.passEnv || []), process.argv[2]])].sort();
    const h = require("crypto").createHash("sha256");
    for (const n of names) h.update(n + "=" + (process.env[n] ?? "") + "\0");
    process.stdout.write(h.digest("hex"));' "$MB_CONFIG" "$MB_API_VAR"
}

# Says which "passEnv" values arrived, by name only.
mb_report_pass_env() {
  local name set='' unset=''
  while IFS= read -r name; do
    if [[ -n "${!name:-}" ]]; then set+=" $name"; else unset+=" $name"; fi
  done < <(cfg_list passEnv)
  if [[ -n "$set" ]]; then kv "from this PC" "${set# }"; fi
  if [[ -n "$unset" ]]; then warn "listed in passEnv but not set on this PC:$unset"; fi
}

# ---------------------------------------------------------------------------------------------
# Sources, hashes and step markers
# ---------------------------------------------------------------------------------------------

MB_STATE_DIR=/workspace/.build-state

# Copies the repository into /workspace. Excluded paths are also protected from --delete, which is
# what keeps the container's node_modules, its generated android/ and its build output alive
# between runs. .env files are excluded so a developer's local settings never leak into a build:
# every input the build needs arrives as an explicit environment variable from the host.
mb_sync_sources() {
  mkdir -p /workspace "$MB_STATE_DIR"
  local extra=() item
  while IFS= read -r item; do extra+=("--exclude=$item"); done < <(cfg_list syncExclude)
  if [[ -n "${MB_SYNC_EXCLUDE:-}" ]]; then extra+=("--exclude=$MB_SYNC_EXCLUDE"); fi
  rsync -a --delete --stats \
    --exclude='/.build-state/' \
    --exclude='.git' \
    --exclude='node_modules/' \
    --exclude='/.pnpm-store/' \
    --exclude='.turbo/' \
    --exclude='.next/' \
    --exclude='dist/' \
    --exclude='build/' \
    --exclude='out/' \
    --exclude='coverage/' \
    --exclude='playwright-report/' \
    --exclude='test-results/' \
    --exclude='*.tsbuildinfo' \
    --exclude='.expo/' \
    --exclude='.expo-shared/' \
    --exclude="/${MB_PREFIX}android/" \
    --exclude="/${MB_PREFIX}ios/" \
    --exclude='.idea/' \
    --exclude='.vscode/' \
    --exclude='/.claude/' \
    --exclude='.DS_Store' \
    --exclude='Thumbs.db' \
    --exclude='*.log' \
    --include='.env.example' \
    --include='.env.*.example' \
    --exclude='.env' \
    --exclude='.env.*' \
    "${extra[@]}" \
    /src/ /workspace/ > /tmp/mb-rsync.txt
  local copied deleted bytes
  copied=$(sed -n 's/^Number of regular files transferred: //p' /tmp/mb-rsync.txt)
  deleted=$(sed -n 's/^Number of deleted files: \([0-9,]*\).*/\1/p' /tmp/mb-rsync.txt)
  bytes=$(sed -n 's/^Total transferred file size: \([0-9,]*\).*/\1/p' /tmp/mb-rsync.txt | tr -d ,)
  kv "changed files" "${copied:-0} copied, ${deleted:-0} deleted, $(awk -v b="${bytes:-0}" 'BEGIN { printf "%.1f MB", b / 1048576 }')"
}

# sha256 lines for the given files and directories under /workspace. Missing paths hash as
# "missing" rather than failing, so an optional input can be listed. No subshell, so a failure
# reports once through the ERR trap rather than twice.
mb_hash_paths() {
  local p
  for p in "$@"; do
    if [[ -d "/workspace/$p" ]]; then
      find "/workspace/$p" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
    elif [[ -f "/workspace/$p" ]]; then
      sha256sum "/workspace/$p"
    else
      printf 'missing %s\n' "$p"
    fi
  done
}

mb_sha() { sha256sum | cut -c1-64; }

mb_marker_matches() { [[ -f "$MB_STATE_DIR/$1" && "$(cat "$MB_STATE_DIR/$1")" == "$2" ]]; }
mb_marker_write() { printf '%s' "$2" > "$MB_STATE_DIR/$1"; }
mb_marker_clear() { rm -f "$MB_STATE_DIR/$1"; }

# The package manager is whichever lockfile the repository holds. For pnpm, the version baked into
# the image must be the one package.json pins: Corepack has no network access in the image, so a
# mismatch fails here, by name, rather than as a silent download of an unpinned toolchain.
mb_detect_package_manager() {
  local want
  if [[ -f /src/pnpm-lock.yaml ]]; then
    MB_PM=pnpm MB_LOCKFILE=pnpm-lock.yaml MB_PM_VERSION=$(pnpm --version)
    want=$(sed -n 's/.*"packageManager": *"pnpm@\([^"+]*\).*/\1/p' /src/package.json | head -1)
    if [[ -n "$want" && "$want" != "$MB_PM_VERSION" ]]; then
      die "package.json pins pnpm@$want but the image has pnpm@$MB_PM_VERSION. Remove PNPM_VERSION from docker.buildArgs so the pin is used."
    fi
  elif [[ -f /src/package-lock.json ]]; then
    MB_PM=npm MB_LOCKFILE=package-lock.json MB_PM_VERSION=$(npm --version)
  else
    die "no pnpm-lock.yaml or package-lock.json at the repository root"
  fi
  export MB_PM MB_LOCKFILE MB_PM_VERSION
}

# Runs a package's command (expo) in the app's folder, without ever fetching it from the network.
mb_exec() {
  if [[ "$MB_PM" == pnpm ]]; then
    pnpm -C "$MOBILE" exec "$@"
  else
    pushd "$MOBILE" > /dev/null
    npx --no -- "$@"
    popd > /dev/null
  fi
}

# The install, skipped when nothing that decides it has changed. In a pnpm monorepo only the app and
# the workspace packages it depends on are installed. The marker is written only after a successful
# install, so an interrupted one reruns.
export MB_DEPS_STATUS=skipped  # read by build.sh for build-info.json
mb_install_deps() {
  local filter=() name hash manifests
  cd /workspace || die "cannot enter /workspace"
  if [[ "$MB_PM" == pnpm && "$MB_MOBILE_REL" != . ]]; then
    name=$(node -p "require('$MOBILE/package.json').name || ''")
    [[ -n "$name" ]] || die "${MB_PREFIX}package.json has no name, which pnpm needs to install only the app"
    filter=(--filter "$name...")
  fi
  mapfile -t manifests < <(find . -name package.json -not -path '*/node_modules/*' -printf '%P\n' | LC_ALL=C sort)
  hash=$({
    mb_hash_paths "$MB_LOCKFILE" pnpm-workspace.yaml .npmrc patches "${manifests[@]}"
    printf 'filter=%s %s=%s node=%s\n' "${filter[*]-}" "$MB_PM" "$MB_PM_VERSION" "$(node --version)"
  } | mb_sha)

  if mb_marker_matches "deps-$MB_TOOLCHAIN" "$hash" && [[ -d /workspace/node_modules ]]; then
    info "lockfile and manifests unchanged since the last install: skipping $MB_PM install"
    MB_DEPS_STATUS=skipped
    return 0
  fi

  mb_marker_clear "deps-$MB_TOOLCHAIN"
  if [[ "$MB_PM" == pnpm ]]; then
    info "pnpm install --frozen-lockfile ${filter[*]-}"
    pnpm -C /workspace install --frozen-lockfile "${filter[@]}" --store-dir /cache/packages/pnpm --reporter=append-only
  else
    info "npm ci"
    npm ci --cache /cache/packages/npm --no-audit --no-fund
  fi
  mb_marker_write "deps-$MB_TOOLCHAIN" "$hash"
  MB_DEPS_STATUS=ran
}

# "preBuildCommands" from the config, in order, at the repository root: for a monorepo whose app
# imports a workspace package through its compiled output.
mb_pre_build() {
  local command commands
  mapfile -t commands < <(cfg_list preBuildCommands)
  if ((${#commands[@]} == 0)); then
    note "no preBuildCommands in pipeline.config.json"
    return 0
  fi
  cd /workspace || die "cannot enter /workspace"
  for command in "${commands[@]}"; do
    info "$command"
    bash -euo pipefail -c "$command"
  done
}

# ---------------------------------------------------------------------------------------------
# Artifacts and build-info.json
# ---------------------------------------------------------------------------------------------

MB_ARTIFACTS_FILE=/tmp/mb-artifacts.tsv
MB_INFO_FILE=/tmp/mb-info.tsv
: > "$MB_ARTIFACTS_FILE"
: > "$MB_INFO_FILE"

# mb_info <dotted.key> <value>. Values that look like JSON (numbers, true/false, [..], {..})
# are written as JSON; everything else as a string.
mb_info() { printf '%s\t%s\n' "$1" "$2" >> "$MB_INFO_FILE"; }

# The git short sha, with -dirty appended when the host saw uncommitted tracked changes.
mb_sha_tag() {
  if [[ "${MB_GIT_DIRTY:-false}" == true ]]; then
    printf '%s-dirty' "${MB_GIT_SHA:-unknown}"
  else
    printf '%s' "${MB_GIT_SHA:-unknown}"
  fi
}

mb_add_artifact() {
  local src=$1 name=$2 sha size
  cp "$src" "/output/$name"
  sha=$(sha256sum "/output/$name" | cut -c1-64)
  size=$(stat -c %s "/output/$name")
  printf '%s\t%s\t%s\n' "$name" "$sha" "$size" >> "$MB_ARTIFACTS_FILE"
}

mb_write_build_info() {
  mb_stage_end
  MB_DURATION=$((SECONDS - MB_BUILD_START)) node - <<'JS'
const fs = require('fs');
const readTsv = (f) => fs.readFileSync(f, 'utf8').split('\n').filter(Boolean).map((l) => l.split('\t'));
const typed = (v) => {
  if (/^-?\d+(\.\d+)?$/.test(v) || v === 'true' || v === 'false' || v === 'null' || /^[\[{]/.test(v)) {
    try { return JSON.parse(v); } catch { return v; }
  }
  return v;
};
const info = {
  project: process.env.MB_SLUG,
  target: process.env.MB_TARGET,
  version: process.env.MB_APP_VERSION,
  git: { sha: process.env.MB_GIT_SHA || 'unknown', dirty: process.env.MB_GIT_DIRTY === 'true' },
};
for (const [key, value] of readTsv('/tmp/mb-info.tsv')) {
  const parts = key.split('.');
  let node = info;
  for (const p of parts.slice(0, -1)) node = node[p] = node[p] || {};
  node[parts.at(-1)] = typed(value ?? '');
}
info.artifacts = readTsv('/tmp/mb-artifacts.tsv').map(([name, sha256, size]) => ({ name, sha256, sizeBytes: Number(size) }));
info.image = {
  tag: process.env.MB_IMAGE_TAG || null,
  builtThisRun: process.env.MB_IMAGE_BUILT === 'true',
  buildSeconds: Number(process.env.MB_IMAGE_BUILD_SECONDS || 0),
};
info.stages = readTsv('/tmp/mb-stages.tsv').map(([name, seconds]) => ({ name, seconds: Number(seconds) }));
info.durationSeconds = Number(process.env.MB_DURATION);
const finished = new Date();
info.startedAtUtc = new Date(finished.getTime() - info.durationSeconds * 1000).toISOString();
info.finishedAtUtc = finished.toISOString();
fs.writeFileSync('/output/build-info.json', JSON.stringify(info, null, 2) + '\n');
JS
}

# What the artifact is made of, and other facts worth a line in the summary. pretty.js collects
# them and draws them when the build finishes.
mb_part() { mb_event part "$1" "$2"; }
mb_stat() { mb_event stat "$1" "$2"; }

# The closing summary: pretty.js already has the stage timings, so this sends the artifacts
# and the headline. $1 is a one-line description, e.g. "android apk · arm64-v8a".
mb_print_summary() {
  local name sha size
  while IFS=$'\t' read -r name sha size; do
    mb_event artifact "$name" "$size" "$sha"
  done < "$MB_ARTIFACTS_FILE"
  mb_event 'done' "$((SECONDS - MB_BUILD_START))" "${1:-}"
}
