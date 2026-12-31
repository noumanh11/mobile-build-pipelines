/**
 * Lets an iOS test build talk to an http:// API.
 *
 * App Transport Security refuses plain HTTP, so a build pointed at a development API over `http://`
 * fails every request, with nothing on screen that says why.
 *
 * Conditional on purpose: it does nothing unless the API address starts with `http://` when prebuild
 * runs, so a build against an https:// host keeps Apple's defaults, and it refuses to prebuild the
 * App Store profile (`ios-store` in eas.json) with an http:// API at all.
 *
 *   an IP address, a .local name or a bare name   NSAllowsLocalNetworking, plus the text of the Local
 *                                                  Network prompt iOS shows the first time
 *   any other host                                 an exception for that host alone
 *
 *   "plugins": ["./plugins/with-ios-local-api"]
 *   "plugins": [["./plugins/with-ios-local-api", { "variable": "EXPO_PUBLIC_API_URL" }]]
 *
 * `variable` is the same name as "apiUrlVariable" in pipeline.config.json. Uses
 * `expo/config-plugins`, which ships with expo, so it adds no dependency.
 */
const { withInfoPlist } = require('expo/config-plugins');

const STORE_PROFILE = 'ios-store';
const isLocal = (host) => /^(\d{1,3}\.){3}\d{1,3}$/.test(host) || host.endsWith('.local') || !host.includes('.');

module.exports = function withIosLocalApi(config, { variable = 'EXPO_PUBLIC_API_BASE_URL' } = {}) {
  const api = process.env[variable] ?? '';
  if (!api.startsWith('http://')) return config;
  if (process.env.EAS_BUILD_PROFILE === STORE_PROFILE) {
    throw new Error(
      `with-ios-local-api: an App Store build cannot use an http:// API (${api}). Use an https:// address.`,
    );
  }
  const host = new URL(api).hostname;

  return withInfoPlist(config, (mod) => {
    const plist = mod.modResults;
    const ats = { ...(plist.NSAppTransportSecurity ?? {}) };
    if (isLocal(host)) {
      ats.NSAllowsLocalNetworking = true;
      plist.NSLocalNetworkUsageDescription ??=
        'This test build connects to a development server on your local network.';
    } else {
      ats.NSExceptionDomains = {
        ...(ats.NSExceptionDomains ?? {}),
        [host]: { NSExceptionAllowsInsecureHTTPLoads: true, NSIncludesSubdomains: false },
      };
    }
    plist.NSAppTransportSecurity = ats;
    return mod;
  });
};
