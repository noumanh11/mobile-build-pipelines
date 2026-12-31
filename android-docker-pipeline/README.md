# Android Docker pipeline

Builds an Expo app's APK or AAB in a Linux container. Java, Gradle, the Android SDK and the NDK are in
the image, so the PC needs only Docker Desktop. The app's repository is mounted read-only: nothing is
ever written to it, including its `android/` folder.

![Android pipeline in three parts. On the Windows PC, preflight checks run and the toolchain image is built once. In the Docker container, seven steps turn the app into a signed build. The results are saved to the output folder on the PC, and an APK can then be installed on a device.](docs/android-pipeline.png)

The seven container steps are described in [How it works](#how-it-works).

## Table of contents

- [What it can build](#what-it-can-build)
- [Set up once](#set-up-once)
- [Build](#build)
- [pipeline.config.json](#pipelineconfigjson)
- [An http:// API](#an-http-api)
- [Release signing](#release-signing)
- [Moving to another Expo SDK](#moving-to-another-expo-sdk)
- [Disk space](#disk-space)
- [When something goes wrong](#when-something-goes-wrong)
- [How it works](#how-it-works)
- [Licence](#licence)

## What it can build

- An **Expo** app whose native project is generated (`expo prebuild`). If you maintain a hand-edited
  `android/` folder, this pipeline ignores it and generates a new one.
- **npm** or **pnpm**, installed from the lockfile. Yarn and Bun are not supported.
- A single-app repository or a monorepo.
- The pinned versions are for **Expo SDK 58**. For another SDK see
  [Moving to another Expo SDK](#moving-to-another-expo-sdk).

## Set up once

1. Install Docker Desktop (WSL 2 backend, Linux containers).
2. Give Docker memory in `%USERPROFILE%\.wslconfig`, then run `wsl --shutdown` and restart Docker.
   8 GB is comfortable. With less, lower `gradle.heap` and `gradle.maxWorkers` (see below).

   ```ini
   [wsl2]
   memory=8GB
   ```

3. Allow about 20 GB of free disk for the image and caches.
4. In `pipeline.config.json`, set `projectRoot`. In a monorepo, set `mobileDir` too.
5. The app config needs `android.package` (for example `com.example.myapp`).
6. Only for `-Install`: `adb` on the PC. It is part of Android SDK Platform-Tools and of Android Studio.

## Build

From cmd or PowerShell, in this folder:

| I want to | Command |
|---|---|
| Choose from a menu | `build.cmd` |
| Build an APK, no questions | `build.cmd -Yes` |
| Build, install on a **phone** and launch | `build.cmd -Install -Yes` |
| Build, install on an **emulator** and launch | `build.cmd -Abis arm64-v8a,x86_64 -Install -Yes` |
| Build another project with these settings | `build.cmd -Project C:\code\other-app -Yes` |
| Point the app at an API | `build.cmd -ApiBaseUrl https://api.example.com -Yes` |
| An AAB for Google Play | see [Release signing](#release-signing) |
| Rebuild everything native | `build.cmd -Clean -Yes` |
| See every tool line | add `-Verbose` |
| Open a shell in the container | `build.cmd -Shell`, then `mb-build` |

In PowerShell, start the command with `.\` and quote a list: `.\build.cmd -Abis 'arm64-v8a,x86_64' -Yes`.

The first run builds the image and downloads Gradle and its dependencies, so it is by far the
slowest. Later runs reuse both and compile only what changed.

Results are in `output\`: one folder per run with the APK or AAB, `build.log` (every line) and
`build-info.json` (versions, signer, SHA-256, timings). `output\latest\` is the newest success.

Other options: `-Format apk|aab`, `-Device <adb serial>`, `-MaxWorkers`, `-OutputRoot`, `-KeepRuns`
(default 5), `-RebuildImage`.

## pipeline.config.json

| Key | Meaning |
|---|---|
| `projectRoot` | The repository, the folder that holds the lockfile. Absolute, or relative to this folder. If you copy the pipeline into a repository as `tools\android`, use `..\..` |
| `mobileDir` | The Expo app's folder inside it: `.`, or for example `apps/mobile` |
| `slug` | Names the containers, volumes and files. Empty: `expo.slug` from `app.json` |
| `outputRoot` | Where results go. Empty: `output\` here |
| `apiUrlVariable` | The variable your code reads its API address from |
| `apiBaseUrl` | The default address. Empty: none is set |
| `buildEnv` | Other values to build in, such as `{ "EXPO_PUBLIC_ENV": "staging" }`. Not for secrets: this file is committed |
| `passEnv` | Names of variables to copy from this PC, such as `["GOOGLE_MAPS_ANDROID_API_KEY"]`. Values never appear on a command line or in a log |
| `preBuildCommands` | Run at the repository root after the install, such as `["pnpm --filter @acme/shared build"]` for a workspace package the app imports compiled |
| `syncExclude` | More rsync patterns to leave out of the build, such as `["/design/"]` |
| `skipReleaseLint` | `true` skips Android's release lint, which is slow and fails on some libraries |
| `gradle.maxWorkers`, `gradle.heap` | Lower to `2` and `2g` on a PC with little memory |
| `docker.memory` | A limit for the build container, such as `6g`, so it cannot starve other containers |
| `docker.buildArgs` | Overrides for any `ARG` in `docker\Dockerfile` |

**`.env` files are never copied into a build.** Use `buildEnv`, `passEnv` or `apiBaseUrl`, or the app
will be built without those values.

## An http:// API

Android blocks plain http in release builds. For a local API, copy
`app-template\plugins\with-cleartext-traffic.js` into the app's `plugins\` folder and add it to
`app.json`:

```json
"plugins": ["./plugins/with-cleartext-traffic"]
```

It does nothing for an https address. With `-Install` and `http://localhost:<port>`, the build also runs
`adb reverse`, so `localhost` on the device means this PC. Run it again after reconnecting:
`adb reverse tcp:3000 tcp:3000`.

`app-template\plugins\with-r8-rules.js` is for apps that turn on minification. Its header says when you
need it.

## Release signing

Without a keystore the app is debug-signed: it installs anywhere, and Google Play rejects it. With your
upload key, in cmd:

```cmd
set ANDROID_KEYSTORE_PASSWORD=...
set ANDROID_KEY_PASSWORD=...
build.cmd -Format aab -Keystore C:\secrets\upload.jks -KeyAlias upload -Yes
```

Skip `ANDROID_KEY_PASSWORD` if it is the same. The build checks the result really is signed by that
key and fails if not. Keep the keystore outside the repository.

## Moving to another Expo SDK

Gradle is not allowed to download SDK parts during a build, so the image must hold the exact versions
the project asks for. After upgrading, compare these and set what differs in `docker.buildArgs`:

| `buildArgs` key | Default | Where the project says it |
|---|---|---|
| `NDK_VERSION` | `27.1.12297006` | `ndkVersion` in `node_modules/react-native/gradle/libs.versions.toml` |
| `PLATFORM` | `android-37.0` | `compileSdk` in the same file |
| `BUILD_TOOLS` | `37.0.0 36.0.0` | `buildTools` in the same file; keep any version a library asks for |
| `CMAKE_VERSION` | `3.30.5` | `cmakeVersion` in `node_modules/react-native/ReactAndroid/build.gradle.kts` |
| `JDK_IMAGE` | `eclipse-temurin:17.0.20_8-jdk-noble` | `jvmToolchain` in React Native's Gradle plugin |
| `NODE_IMAGE` | `node:22.23.3-bookworm-slim` | The SDK's minimum Node version |
| `PNPM_VERSION` | the project's `packageManager` | Set it only to override that |

A changed value builds a new image and removes the old one. For example, React Native 0.86 (Expo SDK 57)
asks for SDK 36 instead of 37, so it would need (not tested):

```json
"buildArgs": { "PLATFORM": "android-36", "BUILD_TOOLS": "36.0.0 35.0.0" }
```

## Disk space

Each project has four Docker volumes, named after its slug: `<slug>-android-workspace`, `-gradle`,
`-ccache` and `-packages`. The image is `<slug>-build-android`. Delete them to reclaim space or to
start fresh; the next build recreates them.

```cmd
docker volume ls --filter name=-android-
docker volume rm my-app-android-workspace
```

## When something goes wrong

Read the red box at the end, then `build.log` in the run folder it names.

| Message or symptom | Fix |
|---|---|
| `The Docker engine is not reachable` | Start Docker Desktop and wait for *Engine running* |
| `runs x86_64 ... but the build would contain only arm64-v8a` | Add `-Abis arm64-v8a,x86_64`. React Native cannot load its libraries through the emulator's translation |
| Gradle dies, exit code 137, or `Metaspace` | Out of memory. Lower `gradle.heap` and `gradle.maxWorkers`, or give Docker more |
| `Failed to find Build Tools revision`, `target with hash string`, `NDK not configured` | The image lacks a version the project wants: [Moving to another Expo SDK](#moving-to-another-expo-sdk) |
| `ERR_PNPM_OUTDATED_LOCKFILE`, or `npm ci` says the lockfile is out of sync | Run the install in the app's repository and commit the lockfile |
| `INSTALL_FAILED_UPDATE_INCOMPATIBLE` | The installed app has another signature. `adb uninstall <package>` removes it, with its data |
| `INSTALL_FAILED_USER_RESTRICTED` (Xiaomi) | Turn on *Install via USB* in Developer options |
| The app opens but no request succeeds | An http address without the plugin, or `adb reverse` was lost |
| A changed config plugin has no effect | It is outside `plugins/`: build with `-Clean` |
| `/usr/bin/env: 'bash\r'` | A script got Windows line endings: `git add --renormalize .` |

## How it works

`build.ps1` runs on the PC. It checks the inputs, builds the image from `docker\Dockerfile` if needed,
and runs `docker\build.sh` in a container. The image is tagged with a hash of `docker\` and the build
arguments, so it is rebuilt only when they change.

| Step | What it does |
|---|---|
| 1. Toolchain and inputs | Prints the tool versions and checks the build and signing settings |
| 2. Sync sources | Copies the read-only repository into a Docker volume, without `.env` files |
| 3. Dependencies | Installs from the lockfile. Skipped if nothing relevant changed |
| 4. Pre-build commands | Runs `preBuildCommands`, if there are any |
| 5. Native project | Runs `expo prebuild` to generate `android/`. Skipped if the app config, plugins, assets and lockfile are unchanged |
| 6. Gradle | Compiles, bundles and signs the app |
| 7. Artifacts | Reads the result back (id, version, signer and contents), then saves it with its log |

| File | Role |
|---|---|
| `build.cmd`, `build.ps1` | The command and its options |
| `lib\host.ps1` | The Windows side. The same file as in the iOS pipeline |
| `docker\build.sh` | The seven steps |
| `docker\lib.sh`, `docker\pretty.js` | Shared container code and the log display. The same files as in the iOS pipeline |
| `app-template\` | Optional config plugins to copy into an app |

## Licence

No licence has been chosen yet, so all rights are reserved.
