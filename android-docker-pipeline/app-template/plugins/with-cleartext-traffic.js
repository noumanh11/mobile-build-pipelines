/**
 * Lets a release build talk to an http:// API.
 *
 * Android blocks cleartext HTTP by default in release builds, so an APK pointed at
 * `http://localhost:3000` (USB, through `adb reverse`) or a LAN address fails every request, with
 * nothing on screen that says why.
 *
 * Conditional on purpose: it does nothing unless the API address starts with `http://` when
 * prebuild runs, so a build against an https:// host keeps Android's default, and leaving this in
 * app.json cannot weaken a production build.
 *
 *   "plugins": ["./plugins/with-cleartext-traffic"]
 *   "plugins": [["./plugins/with-cleartext-traffic", { "variable": "EXPO_PUBLIC_API_URL" }]]
 *
 * `variable` is the same name as "apiUrlVariable" in pipeline.config.json. Uses
 * `expo/config-plugins`, which ships with expo, so it adds no dependency.
 */
const { withAndroidManifest } = require('expo/config-plugins');

module.exports = function withCleartextTraffic(config, { variable = 'EXPO_PUBLIC_API_BASE_URL' } = {}) {
  const api = process.env[variable] ?? '';
  if (!api.startsWith('http://')) return config;

  return withAndroidManifest(config, (mod) => {
    const app = mod.modResults.manifest.application?.[0];
    if (app) app.$['android:usesCleartextTraffic'] = 'true';
    return mod;
  });
};
