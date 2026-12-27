// Native workflow with a stubbed GPS and Map Kit. All positions are synthetic.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.TYPESCRIPT_PATH || require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
const native = path.resolve(__dirname, '../entry/src/main/ets');

require.extensions['.ets'] = (module, name) => {
  const js = ts.transpileModule(fs.readFileSync(name, 'utf8'), {
    fileName: name.replace(/\.ets$/, '.ts'),
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText;
  module._compile(js, name);
};
let gpsError, searchError, searchParams, opened;
let gpsReads = 0;
let textSites = [];
let textQueries = 0;
let normalized = { lat: 31, lng: 121, system: 'GCJ02' };
const station = { id: 's', name: '曲阳路(地铁站)', lat: 31, lng: 121, system: 'GCJ02' };
const ll = offset => ({ latitude: 31 + offset, longitude: 121 });
const results = [
  { name: '曲阳路地铁站(4号出入口)', location: ll(.0006) },
  { name: '曲阳路站-４号口', location: ll(.001) },
  { name: '邮电新村地铁站4号口', location: ll(.00001) },
  { name: '曲阳路东站4号口', location: ll(.00001) },
  { name: '2A口', location: ll(.00003) },
  { name: '曲阳路地铁站3号口便利店', location: ll(.00002) },
  { name: '曲阳路地铁站9号口', location: ll(.00003), poi: { poiTypes: ['BUS_STATION'] } },
  { name: '曲阳路站(8号线)', poi: { childNodes: [
    { name: 'A1出口', location: ll(.0001), poiTypes: ['SUBWAY_ENTRANCE'] },
    { name: '二号口', location: ll(.0003) },
    { name: '3号口', location: ll(.008) },
    { name: '隔壁站5号口', location: ll(.0003), poiTypes: ['SUBWAY_ENTRANCE'] },
    { name: '6号口', location: ll(.0003), poiTypes: ['PARKING_ENTRANCE'] }
  ] } }
];
const loader = Module._load;
Module._load = function(id, parent, isMain) {
  // Map consent is exercised independently in privacy-data.cjs.
  if (id === '@kit.BasicServicesKit') return {};
  if (id === './PrivacyGate') return { withOnlineAccess: run => run() };
  if (id === '@trip/planner-core/src/location') return require('../../planner-core/dist/location.js');
  if (id === '@kit.MapKit') return {
    site: { SortRule: { DISTANCE: 1 }, searchByText: async () => {
      textQueries++;
      return { sites: textSites };
    }, nearbySearch: async (_, params) => {
      searchParams = params;
      if (searchError) throw searchError;
      return { sites: results };
    } },
    mapCommon: { CoordinateType: { GCJ02: 1 } },
    petalMaps: { openMapPoiDetail: async (_, params) => { opened = params; } }
  };
  if (id === '../config/AppContext') return { appContext: { get: () => ({}) } };
  if (id === '../adapters/SystemLocation') return { SystemLocation: { getCurrentLocation: async () => {
    gpsReads++;
    if (gpsError) throw gpsError;
    return { lat: 30.9, lng: 120.9, system: 'WGS84' };
  } } };
  if (id === '../adapters/HuaweiMapKitAdapter') return { HuaweiMapKitAdapter: class {
    async normalize(point, target) {
      assert.equal(point.system, 'WGS84');
      assert.equal(target, 'GCJ02');
      return { output: normalized };
    }
  } };
  return loader.call(this, id, parent, isMain);
};

const { normalizeGateLabel, gateAtStation } = require(path.join(native, 'application/BikeGateNames.ets'));
const { markBikeParkingSpot, nearbyBikeGates, viewBikeParkingSpot } = require(path.join(native, 'application/BikeGateLookup.ets'));
(async () => {
  assert.equal(gpsReads, 0);
  assert.equal(normalizeGateLabel('二十一号出口'), '21号口');
  assert.equal(normalizeGateLabel('b１出入口'), 'B1口');
  assert.equal(normalizeGateLabel('2a'), '2A口');
  assert.equal(normalizeGateLabel('B'), 'B口');
  assert.equal(normalizeGateLabel('1号、2号口'), '');
  assert.equal(gateAtStation('邮电新村地铁站1号口', station.name), '');
  const mark = await markBikeParkingSpot(station);
  assert.equal(gpsReads, 1);
  assert.equal(mark.lookupFailed, false);
  assert.deepEqual(mark.options.map(o => o.label), ['A1口', '2号口', '4号口']);
  assert.deepEqual(searchParams.location, ll(0));
  assert.equal(searchParams.language,'zh-CN');
  assert.ok(searchParams.poiTypes.includes('SUBWAY_ENTRANCE'));
  assert.ok(mark.options[2].distanceM < 80, 'duplicates keep the closer same-station exit');
  await viewBikeParkingSpot(mark.spot);
  assert.deepEqual(opened.destinationPosition, ll(0));
  searchError = { code: 1002603001 };
  assert.equal(textQueries, 0);
  textSites = results;
  assert.deepEqual((await nearbyBikeGates(station, mark.spot)).map(o => o.label), ['A1口', '2号口', '4号口']);
  assert.equal(textQueries, 1);
  textSites = [];
  assert.deepEqual(await nearbyBikeGates(station, mark.spot), []);
  searchError = new Error('service unavailable');
  const onlySpot = await markBikeParkingSpot(station);
  assert.equal(onlySpot.lookupFailed, true);
  assert.deepEqual(onlySpot.options, []);
  assert.equal(onlySpot.spot.lat, 31);
  normalized = { lat: 31.3, lng: 121, system: 'GCJ02' };
  await assert.rejects(markBikeParkingSpot(station), /离这座车站较远/);
  gpsError = new Error('permission denied');
  await assert.rejects(markBikeParkingSpot(station), /permission denied/);
  console.log('PASS: explicit mark, GCJ02, same-station exit labels, position-only fallback, permission denial and viewing pin.');
})().catch(error => { console.error(error); process.exitCode = 1; });
