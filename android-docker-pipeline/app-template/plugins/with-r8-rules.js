/**
 * Adds R8 rules to a release build, by appending them to `android/app/proguard-rules.pro` at
 * prebuild. Needed only when the app turns on minification and R8 gets a library wrong:
 *
 *   - "Missing classes detected" fails the build: a library refers to an optional class the app does
 *     not include. Add the `-dontwarn` rule R8 prints.
 *   - The release build installs and crashes at once although a debug build runs: R8 removed or
 *     renamed a class that is created by reflection. Add a `-keep` rule for it.
 *
 *   "plugins": [["./plugins/with-r8-rules", { "rules": [
 *     "-keep class * extends androidx.room.RoomDatabase { <init>(); }"
 *   ] }]]
 *
 * Uses `expo/config-plugins`, which ships with expo, so it adds no dependency.
 */
const { withDangerousMod } = require('expo/config-plugins');
const fs = require('fs');
const path = require('path');

const MARKER = '# with-r8-rules';

module.exports = function withR8Rules(config, { rules = [] } = {}) {
  if (rules.length === 0) return config;
  return withDangerousMod(config, [
    'android',
    (mod) => {
      const file = path.join(mod.modRequest.platformProjectRoot, 'app', 'proguard-rules.pro');
      const current = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '';
      if (!current.includes(MARKER)) {
        const gap = current.endsWith('\n') || !current ? '' : '\n';
        fs.writeFileSync(file, `${current}${gap}${MARKER}\n${rules.join('\n')}\n`);
      }
      return mod;
    },
  ]);
};
