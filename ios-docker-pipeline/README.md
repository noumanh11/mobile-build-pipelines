# iOS Docker pipeline

Checks an Expo app's iOS build in a Linux container, compiles it on a Mac in Expo's cloud (EAS Build),
downloads the result and proves what it is.

![iOS pipeline in three lanes. The Windows PC starts the run. The Docker container performs seven checks, then asks whether the same build is already finished. If not, a Mac in Expo's cloud compiles and signs the app. The container then downloads and verifies the result and saves it to the output folder on the PC.](docs/ios-pipeline.png)

The eleven steps are described in [How it works](#how-it-works).

**It cannot compile the app on a Windows PC, and nothing can.** Only Xcode compiles an iOS app, Xcode runs
only on macOS, and Apple allows macOS only on Apple hardware. So the work is split:

| Where | What |
|---|---|
| Here, in Docker | Generates and checks the iOS project, builds the JavaScript bundle, lists the upload, then verifies the finished `.app` or `.ipa`, signature included |
| On an EAS Mac | `pod install` and `xcodebuild` |

`-VerifyOnly` does only the first half. It needs no account, uploads nothing and costs nothing, and
it catches most mistakes that would otherwise waste a cloud build.

## Table of contents

- [What it can build](#what-it-can-build)
- [Set up once](#set-up-once)
- [Build](#build)
- [pipeline.config.json](#pipelineconfigjson)
- [The API address](#the-api-address)
- [Firebase](#firebase)
- [Moving to another Expo SDK](#moving-to-another-expo-sdk)
- [When something goes wrong](#when-something-goes-wrong)
- [Disk space](#disk-space)
- [How it works](#how-it-works)
- [Licence](#licence)

## What it can build

- An **Expo** app whose native project is generated (`expo prebuild`), with **npm** or **pnpm**.
- A single-app repository or a monorepo.
- The EAS image and versions are for **Expo SDK 58**.

## Set up once

**For any run**

1. Install Docker Desktop (WSL 2 backend, Linux containers). 4 GB of memory is enough.
2. In `pipeline.config.json`, set `projectRoot`. In a monorepo, set `mobileDir` too.
3. The app config needs `ios.bundleIdentifier` (for example `com.example.myapp`).

**Prepare the app.** Copy from `app-template\` into the app's repository, and commit:

| File | Goes to |
|---|---|
| `eas.json` | Beside `app.json`. If you already have one, merge the three `ios-*` profiles and `cli.version` |
| `.easignore` | The **repository root**. In a monorepo, edit the two lines its header names |

**For a cloud build**

4. Sign up at expo.dev, create an access token (Account settings, Access tokens) and store it, then
   open a new window:

   ```cmd
   setx EXPO_TOKEN your-token
   ```

5. Link the app once, in the app's folder: `npx eas-cli@27.11.0 init`. Commit the `owner` and
   `extra.eas.projectId` it gives you in `app.json`.

**For device and store builds**, which are signed and need a paid Apple Developer account

6. In App Store Connect (Users and Access, Integrations) create an API key with the App Manager role.
   Keep the `.p8` file outside the repository, and store its details:

   ```cmd
   setx EXPO_ASC_KEY_ID XXXXXXXXXX
   setx EXPO_ASC_ISSUER_ID xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
   setx EXPO_APPLE_TEAM_ID XXXXXXXXXX
   ```

   EAS creates the certificate and profiles through that key.
7. Device builds: register each iPhone once with `npx eas-cli@27.11.0 device:create`.
8. `-Submit`: `setx ASC_APP_ID <number>`, the Apple ID under App Information in App Store Connect.

## Build

| I want to | Command |
|---|---|
| Choose from a menu | `build.cmd` |
| Check everything here, no account | `build.cmd -VerifyOnly -Yes` |
| A build for the iOS Simulator | `build.cmd -Profile simulator -Yes` |
| An `.ipa` for registered iPhones | `build.cmd -Profile device -AscKey C:\secrets\AuthKey_XXXX.p8 -Yes` |
| An App Store build, sent to TestFlight | `build.cmd -Profile store -AscKey C:\secrets\AuthKey_XXXX.p8 -Submit -Yes` |
| Point the app at an API | add `-ApiBaseUrl https://api.example.com` |
| Build another project | add `-Project C:\code\other-app` |
| Test the pipeline itself | `build.cmd -SelfTest -Yes` |

- **Identical inputs are not built twice.** If a finished build has exactly these files and settings, it
  is downloaded instead. `-Force` builds anyway; use it after changing a secret on EAS, because a
  secret's value cannot be read.
- **Ctrl+C cancels the cloud build**, so it stops using your quota.
- `-Run` opens a simulator build in a cloud simulator, if your EAS account has that feature.

Results are in `output\`: one folder per run with the artifact, `build.log`, `build-info.json` and
`eas-upload.txt` (every file sent to Expo). A failed cloud build adds the worker's logs in `eas-logs\`.
`output\latest\` is the newest success.

Other options: `-Clean`, `-RebuildImage`, `-Shell`, `-OutputRoot`, `-KeepRuns`, `-Verbose`.

## pipeline.config.json

| Key | Meaning |
|---|---|
| `projectRoot` | The repository, the folder that holds the lockfile. Absolute, or relative to this folder. If you copy the pipeline into a repository as `tools\ios`, use `..\..` |
| `mobileDir` | The Expo app's folder inside it: `.`, or for example `apps/mobile` |
| `slug` | Names the containers, volumes and files. Empty: `expo.slug` from `app.json` |
| `outputRoot` | Where results go. Empty: `output\` here |
| `apiUrlVariable` | The variable your code reads its API address from |
| `apiBaseUrl` | The default address. Empty: none is set. If set, the build fails unless the address is really in the app |
| `buildEnv` | Other values to build in, such as `{ "EXPO_PUBLIC_ENV": "staging" }`. Sent to EAS with the build. Not for secrets: this file is committed |
| `passEnv` | Names of variables to copy from this PC for the **local** checks. The cloud build reads its own: add each with `eas env:create`. The run warns about any that are missing there |
| `preBuildCommands` | Run at the repository root after the install, **here only**. If the app needs them, add an `eas-build-post-install` script to its `package.json` so the Mac does the same |
| `syncExclude` | More rsync patterns to leave out, such as `["/design/"]` |
| `checks.frameworks` | `dynamic` or `static`: fail unless `ios.useFrameworks` is that. Empty: do not check |
| `checks.entitlements` | Entitlements the app must have, such as `["com.apple.developer.applesignin"]` |
| `checks.firebase` | `true` if the app uses React Native Firebase (see below) |
| `docker.memory` | A limit for the container, such as `3g` |
| `docker.buildArgs` | Overrides for any `ARG` in `docker\Dockerfile` |

**`.env` files are never copied into a build.** Use `buildEnv`, `apiBaseUrl` or EAS environment variables.

## The API address

A cloud build refuses `localhost`: the app runs on a phone or in a cloud simulator, not on this PC. Use a
test server, a tunnel, or this PC's LAN address for a phone on the same Wi-Fi. For an `http://` address,
copy `app-template\plugins\with-ios-local-api.js` into the app's `plugins\` folder and add it to
`app.json`. It allows that one host, in that build only. A store build must use https.

## Firebase

With `"checks": { "firebase": true }` the run also checks that `GoogleService-Info.plist` belongs to this
bundle id and that the app starts Firebase. Either put the file beside `app.json` and git-ignore it, or
store it on EAS as the file variable `GOOGLE_SERVICES_INFO_PLIST` (environments `preview` and
`production`), and point `ios.googleServicesFile` at whichever exists, in `app.config.js`:

```js
const fs = require('fs');
const path = require('path');

module.exports = ({ config }) => {
  const local = path.join(__dirname, 'GoogleService-Info.plist');
  const googleServicesFile = process.env.GOOGLE_SERVICES_INFO_PLIST ?? (fs.existsSync(local) ? local : undefined);
  return { ...config, ios: { ...config.ios, ...(googleServicesFile && { googleServicesFile }) } };
};
```

React Native Firebase 26 also needs `checks.frameworks` set to `dynamic` with `expo-build-properties`
configured to match, and on Expo SDK 58 `app-template\plugins\with-firebase-ios-configure.js`.

## Moving to another Expo SDK

- `build.base.ios.image` in the app's `eas.json`: the EAS image for that SDK (docs.expo.dev, Build server
  infrastructure).
- `build.base.node` in `eas.json`, and `NODE_IMAGE` in `docker.buildArgs`: keep them the same.
- eas-cli is pinned in `docker\tools\`. To change it, run `npm install eas-cli@<version> --package-lock-only`
  in that folder, set `cli.version` in the app's `eas.json` to match, then run `-SelfTest`: the upload check
  uses eas-cli's own code, which can move between versions.

## When something goes wrong

| Message or symptom | Fix |
|---|---|
| `eas.json is missing`, `.easignore is missing` | *Prepare the app*, above |
| `not linked to an EAS project` | Step 5 |
| `the upload would include secrets` | Add the file to `.easignore`; do not weaken the check |
| `lets the generated native project into the upload` | In a monorepo, `.easignore` must list `/apps/mobile/ios/` and `/apps/mobile/android/` |
| `the bundle does not contain the API URL` | The code reads another variable: set `apiUrlVariable` |
| `App Transport Security would block` | Add `with-ios-local-api.js`, or use https |
| `the EAS build failed` | Read `eas-logs\` in the run folder |
| The build passes here and fails on EAS at a workspace package | Add `eas-build-post-install` (see `preBuildCommands`) |
| `provisioning profile is ad-hoc, but this build needs app-store`, or expired | `npx eas-cli@27.11.0 credentials` in the app's folder, then `-Force` |
| An iPhone will not install a device build | It was registered after the profile was made: build with `-Force` |

## Disk space

Each project has two Docker volumes, `<slug>-ios-workspace` and `<slug>-ios-packages`, and the image
`<slug>-build-ios`. Delete them to reclaim space; the next run recreates them.

## How it works

`build.ps1` runs on the PC. It checks the inputs, builds the image from `docker\Dockerfile` if needed,
and runs `docker\build.sh` in a container. The image is tagged with a hash of `docker\` and the build
arguments, so it is rebuilt only when they change.

| Step | Where | What it does |
|---|---|---|
| 1. Toolchain and inputs | Docker | Prints the tool versions and checks the settings and `eas.json` |
| 2. Sync sources | Docker | Copies the read-only repository into a Docker volume, without `.env` files |
| 3. Dependencies | Docker | Installs from the lockfile. Skipped if nothing relevant changed |
| 4. Pre-build commands | Docker | Runs `preBuildCommands`, if there are any |
| 5. Native project | Docker | Runs `expo prebuild`, unless nothing it depends on changed, and checks the iOS project |
| 6. JavaScript bundle | Docker | Runs `expo export` and checks the bundle, including the API address |
| 7. Upload contents | Docker | Lists every file that would be sent, and stops if one is a secret |
| 8. Reuse check | Docker | Looks for a finished build with the same inputs. If there is one, step 9 is skipped |
| 9. Cloud build | EAS Mac | Runs `pod install` and `xcodebuild`, and signs device and store builds |
| 10. Download and verify | Docker | Checks the app id, platform, bundle and API address, and for an `.ipa` its signature and provisioning profile |
| 11. Artifacts | Docker | Saves the result with its log |

`-VerifyOnly` stops after step 7 and saves its report. `-Submit` and `-Run` each add a step before the last.

| File | Role |
|---|---|
| `build.cmd`, `build.ps1` | The command and its options |
| `lib\host.ps1` | The Windows side. The same file as in the Android pipeline |
| `docker\build.sh` | The steps |
| `docker\eas.js` | Everything said to EAS |
| `docker\verify.sh`, `docker\plist.py` | Judge a finished app |
| `docker\selftest.sh`, `docker\fake-eas` | `-SelfTest`: prove that judgement on good and bad signed apps, then run the cloud steps against a stand-in EAS, with no account and no quota |
| `docker\lib.sh`, `docker\pretty.js` | Shared container code and the log display. The same files as in the Android pipeline |
| `app-template\` | Files to copy into an app |

## Licence

No licence has been chosen yet, so all rights are reserved.
