/**
 * Starts Firebase on iOS: `FirebaseApp.configure()` in the AppDelegate. Only for an app that uses
 * @react-native-firebase 26 on Expo SDK 58.
 *
 * The @react-native-firebase/app plugin (26.x) inserts that call above `factory.startReactNative(`
 * in AppDelegate.swift. Expo SDK 58 moved that line to SceneDelegate.swift, so the plugin finds no
 * anchor, prints a warning and adds only the import. The build then succeeds, and Firebase is never
 * configured: it fails on every iPhone, at run time.
 *
 * This puts the call first in `didFinishLaunchingWithOptions`, before React Native starts. It does
 * nothing if the call is already there, and it fails the prebuild if the AppDelegate no longer has
 * the line it anchors on, rather than letting a build ship without Firebase. List it after
 * "@react-native-firebase/app" in app.json, and remove it once React Native Firebase handles SDK 58.
 *
 * Uses `expo/config-plugins`, which ships with expo, so it adds no dependency.
 */
const { withAppDelegate } = require('expo/config-plugins');

const CALL = 'FirebaseApp.configure()';
const ANCHOR = /^([ \t]*)return super\.application\(application, didFinishLaunchingWithOptions: launchOptions\)/m;

function addConfigure(source) {
  if (source.includes(CALL)) return source;
  const match = ANCHOR.exec(source);
  if (!match) {
    throw new Error(
      'with-firebase-ios-configure: AppDelegate.swift has no `return super.application(application, didFinishLaunchingWithOptions: launchOptions)` to put FirebaseApp.configure() before. Check what React Native Firebase and the Expo template now generate.',
    );
  }
  let out = source;
  if (!/^[ \t]*import\s+FirebaseCore\b/m.test(out)) out = `import FirebaseCore\n${out}`;
  const indent = match[1];
  return out.replace(ANCHOR, `${indent}// plugins/with-firebase-ios-configure.js\n${indent}${CALL}\n\n${match[0]}`);
}

module.exports = function withFirebaseIosConfigure(config) {
  return withAppDelegate(config, (mod) => {
    if (mod.modResults.language !== 'swift') {
      throw new Error(`with-firebase-ios-configure: expected a Swift AppDelegate, found ${mod.modResults.language}`);
    }
    mod.modResults.contents = addConfigure(mod.modResults.contents);
    return mod;
  });
};
