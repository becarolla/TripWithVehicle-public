// Run through node app/tests/privacy-data.cjs. Only the platform and storage are simulated.
// Probe the adapters directly so a hidden button cannot mask an SDK call before consent.
const assert = require('node:assert/strict');
const path = require('node:path');

module.exports = async ({ native, kits, deviceEvents }) => {
  const calls = [];
  const record = (name, response) => async () => {
    calls.push(name);
    return response;
  };
  const routes = ['getWalkingRoutes', 'getCyclingRoutes', 'getDrivingRoutes', 'getTransitRoutes'];
  kits['@kit.MapKit'] = {
    site: {
      searchByText: record('searchByText', { sites: [], totalCount: 0 }),
      queryAutoComplete: record('queryAutoComplete', { sites: [] }),
      nearbySearch: record('nearbySearch', { sites: [] }),
      reverseGeocode: record('reverseGeocode', { pois: [{ name: '示例地标', distance: 10 }] })
    },
    navi: Object.fromEntries(routes.map(name => [name, record(name, { routes: [] })])),
    mapCommon: { CoordinateType: { WGS84: 0, GCJ02: 1 } },
    map: { convertCoordinate: record('convertCoordinate', { latitude: 31, longitude: 121 }) },
    petalMaps: { openMapPoiDetail: record('openMapPoiDetail') }
  };
  const privacyManager = {
    AppPrivacyType: { PRIVACY_AGREEMENT: 1, USER_AGREEMENT: 2 },
    AppPrivacyResultType: { FULL_MODE_AGREED: 1 },
    signed: false,
    getAppPrivacyResult() {
      return [{ type: 1, result: this.signed ? 1 : 0 }, { type: 2, result: 1 }];
    }
  };
  kits['@kit.AppGalleryKit'] = { privacyManager };

  const load = name => require(path.join(native, name + '.ets'));
  function coldStart() {
    // Drop application singletons, preserving the simulated Preferences and OS choices.
    for (const id of Object.keys(require.cache)) {
      if (id.startsWith(native + path.sep) && id.endsWith('.ets')) delete require.cache[id];
    }
    load('config/PrivacyPublication').HUAWEI_HOSTED = true;
    const Entry = load('entryability/EntryAbility').default;
    const ability = new Entry();
    ability.context = {};
    ability.onCreate({}, {});
    ability.onForeground();
    return ability;
  }
  let ability = coldStart();
  function returnToApp(signed) {
    ability.onBackground();
    privacyManager.signed = signed;
    ability.onForeground();
  }

  async function probe(stage, enabled = false) {
    assert.equal(load('application/HostedPrivacy').hostedSession.ready(), privacyManager.signed, stage);
    const context = ability.context;
    const { HuaweiMapKitAdapter } = load('adapters/HuaweiMapKitAdapter');
    const { nearbyName } = load('adapters/NearbyName');
    const { viewBikeParkingSpot } = load('application/BikeGateLookup');
    const { SystemLocation } = load('adapters/SystemLocation');
    const map = new HuaweiMapKitAdapter(context);
    const from = { lat: 31, lng: 121, system: 'GCJ02', accuracyM: 20 };
    const to = { ...from, lat: 31.001 };
    const denied = { code: 'E_PERMISSION_DENIED' };
    const check = pending => enabled ? pending : assert.rejects(pending, denied, stage);
    await check(map.searchPlaces('示例'));
    await check(map.suggestPlaces('示例'));
    await check(map.nearby(from, 150, '示例'));
    // The label lookup deliberately falls back to an empty string on denial.
    assert.equal(await nearbyName(context, from, () => {}), enabled ? '示例地标' : '', stage);
    for (const mode of ['walk', 'ebike', 'drive', 'transit']) {
      // An empty SDK result is distinguishable from a request blocked at the privacy gate.
      await assert.rejects(map.routeLegs([{ mode, from, to }]),
        enabled ? { code: 'E_DATA_UNAVAILABLE' } : denied, stage + ' ' + mode);
    }
    await check(map.normalize({ ...from, system: 'WGS84' }, 'GCJ02'));
    await check(viewBikeParkingSpot(from));
    await check(SystemLocation.getCurrentLocation(context));
    // Include any calls made by lifecycle transitions since the preceding probe.
    assert.deepEqual(calls, enabled ? ['searchByText', 'queryAutoComplete', 'nearbySearch',
      'reverseGeocode', ...routes, 'convertCoordinate', 'openMapPoiDetail'] : [], stage);
    assert.deepEqual(deviceEvents, enabled ? ['disclosure', 'system-request', 'fix'] : [], stage);
    calls.length = 0;
    deviceEvents.length = 0;
  }

  try {
    const { privacyService } = load('application/PrivacyService');
    await probe('first launch with a refused agreement');
    returnToApp(true);
    await probe('signed without a network choice');
    await privacyService.decline();
    await probe('local only');
    await privacyService.accept();
    await probe('signed and online', true);
    returnToApp(false);
    await probe('re-signing required with a prior network opt-in');
    returnToApp(true);
    await privacyService.decline();
    await probe('withdrawn');
    ability.onBackground();
    ability.onDestroy();
    ability = coldStart();
    assert.equal(await load('application/PrivacyService').privacyService.state(), 'declined');
    await probe('cold restart after withdrawal');
    console.log('PASS hosted adapters: 6 blocked stages, 10 Map Kit calls and 1 location fix in the allowed control');
  } finally {
    ability.onBackground();
    ability.onDestroy();
  }
};
