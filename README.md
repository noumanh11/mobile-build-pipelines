# Mobile build pipelines

Two independent projects for building Expo (React Native) apps from Windows, with the toolchains in
Linux containers. Neither needs the other: copy either folder out and use it alone.

| Folder | Produces | Compiles where |
|---|---|---|
| [android-docker-pipeline](android-docker-pipeline/README.md) | APK to install, AAB for Google Play | Entirely in Docker on this PC |
| [ios-docker-pipeline](ios-docker-pipeline/README.md) | `.app` for the iOS Simulator, `.ipa` for iPhones and the App Store | Checked in Docker; compiled on an EAS Build Mac |

**There is no iOS equivalent of an APK built in Docker.** Only Xcode compiles an iOS app, Xcode runs
only on macOS, and Apple allows macOS only on Apple hardware. The iOS pipeline does everything around
that one step here, and sends the compile to Expo's cloud Macs.

To start: open a pipeline's `pipeline.config.json`, set `projectRoot` to your app's repository, and
run its `build.cmd`.
