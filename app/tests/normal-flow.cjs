// Three normal journeys and the regressions found while integrating them.
// Map responses and the device store are local fixtures. No network or device access.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const ts = require(process.env.TYPESCRIPT_PATH || require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
require.extensions['.ets'] = (module, filename) => {
  const source = fs.readFileSync(filename, 'utf8');
  const result = ts.transpileModule(source, {
    fileName: filename.replace(/\.ets$/, '.ts'),
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  });
  module._compile(result.outputText, filename);
};

const values = new Map();
const privacyValues = new Map();
const metricValues = new Map();
const navigationCalls = [];
const convertCalls = [];
function storeFor(entries) {
  return {
    getAll: async () => Object.fromEntries(entries),
    get: async (key, fallback) => entries.has(key) ? entries.get(key) : fallback,
    put: async (key, value) => { entries.set(key, value); },
    delete: async key => { entries.delete(key); },
    clear: async () => entries.clear(),
    flush: async () => {}
  };
}
const kits = {
  '@kit.AbilityKit': { UIAbility: class {} },
  '@kit.AppGalleryKit': { privacyManager: {
    AppPrivacyType: { PRIVACY_AGREEMENT: 1, USER_AGREEMENT: 2 },
    AppPrivacyResultType: { FULL_MODE_AGREED: 1 },
    agreed: true,
    getAppPrivacyResult() { return [{ type: 1, result: this.agreed ? 1 : 2 }, { type: 2, result: 1 }]; }
  } },
  '@kit.ArkData': { preferences: { deletePreferences:async()=>values.clear(),removePreferencesFromCache:async()=>{}, getPreferences: async (_, options) =>
    storeFor(options.name === 'tripprivacy' ? privacyValues : options.name === 'tripdata' ? values : metricValues) } },
  '@kit.ArkUI': { router: { pushUrl: async () => {}, back: () => {} }, promptAction: {} },
  '@kit.PerformanceAnalysisKit': { hilog: { error: () => {}, info: () => {} } },
  '@kit.MapKit': {
    navi: {},
    site: { searchByText: async () => ({ totalCount: 0, sites: [] }) },
    mapCommon: { CoordinateType: { WGS84: 0, GCJ02: 1 } },
    map: {
      convertCoordinate: async (from, to, location) => {
        convertCalls.push({ from, to, location });
        return { latitude: location.latitude + 0.001, longitude: location.longitude + 0.001 };
      }
    },
    petalMaps: {
      VehicleType: { DRIVING: 0, WALKING: 1, CYCLING: 2, TRANSIT: 3 },
      openMapRoutePlan: async (context, request) => { navigationCalls.push(request); },
      openMapTextSearch: async (context, request) => { navigationCalls.push(request); }
    }
  }
};
const originalLoad = Module._load;
Module._load = function (request, parent, isMain) {
  if (request==='BuildProfile') return {DEBUG:true, VERSION_CODE:1000016, VERSION_NAME:'1.0.16'};
  if (request==='@kit.ArkTS') return {util: {generateRandomUUID:()=>require('node:crypto').randomUUID()}};
  if (request === '@trip/planner-core') return require('../../planner-core/dist');
  if (request === '@trip/planner-core/src/location') return require('../../planner-core/dist/location');
  if (request.startsWith('@kit.')) return kits[request] || {};
  if (request.endsWith('/BuildConfig')) return { TENCENT_MAP_KEY: 'local-fixture-only' };
  return originalLoad.call(this, request, parent, isMain);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { TripService } = require(path.join(root, 'application/TripService.ets'));
const { setPrivacyChoice } = require(path.join(root, 'application/PrivacyGate.ets'));
const { actionForStep } = require(path.join(root, 'application/Contracts.ets'));
const { PreferencesRepository } = require(path.join(root, 'storage/PreferencesRepository.ets'));
const { appContext } = require(path.join(root, 'config/AppContext.ets'));
const { TencentLbsAdapter } = require(path.join(root, 'adapters/TencentLbsAdapter.ets'));
const { HuaweiMapKitAdapter } = require(path.join(root, 'adapters/HuaweiMapKitAdapter.ets'));
const fixtures = require(path.join(root, 'domain/NormalCaseFixtures.ets'));
const { straightLineMeters } = require(path.join(root, 'domain/Candidates.ets'));
const { simulatePlanActions } = require(path.join(root, 'domain/State.ets'));
const context = { startAbility: async () => {} };
appContext.attach(context);

const known = value => ({ state: 'known', value });
function mapPort(trip) {
  const publicParking = {
    placeId: 'p-discovered', label: '新发现的停车点', roles: ['parking'], origin: 'provider',
    coord: { lat: trip.errand.coord.lat + 0.001, lng: trip.errand.coord.lng, system: 'GCJ02' }
  };
  const schoolParking = trip.places.find(place => place.placeId === 'p-sch-park');
  return {
    getCapabilities: async () => ({ providerId: trip.providerId,
      byCapability: { ebike: { support: 'supported', availability: 'available' } } }),
    searchPlaces: async query => ({ query, places: [trip.errand], totalCount: 1 }),
    suggestPlaces: async () => [],
    nearby: async () => schoolParking ? [publicParking, schoolParking] : [publicParking],
    routeLegs: async requests => requests.map(request => {
      const meters = Math.round(straightLineMeters(request.from, request.to));
      const secondsPerMeter = { walk: 1, transit: 0.15, drive: 0.08, ebike: 0.18 };
      const isEbike = request.mode === 'ebike';
      const rawCyclingSec = Math.round(meters * 0.3);
      const durationSec = isEbike ? Math.round(rawCyclingSec * 0.6) : meters * secondsPerMeter[request.mode];
      const leg = {
        legId: [request.fromPlaceId, request.toPlaceId, request.mode].join(':'),
        fromPlaceId: request.fromPlaceId, toPlaceId: request.toPlaceId,
        mode: request.mode, vehicleId: request.vehicleId, distanceM: known(meters),
        walkingM: known(request.mode === 'walk' ? meters : (request.mode === 'transit' ? 200 : 0)),
        durationSec: known(durationSec), transfers: known(0),
        includedInParent: false, waitIncluded: 'unknown',
        provenance: { provider: trip.providerId, sessionId: trip.sessionId,
          source: isEbike ? 'navi.getCyclingRoutes' : 'local-fixture',
          queriedAtSec: 1, retention: 'session' }
      };
      if (isEbike) {
        leg.estimate = { policyVersion: 'huawei-cycling-x0.6-v1',
          source: 'navi.getCyclingRoutes', factor: 0.6, rawDurationSec: known(rawCyclingSec) };
      }
      return leg;
    })
  };
}

function serviceFor(trip) {
  const service = new TripService();
  service.repo = new PreferencesRepository(context);
  service.ports.set(trip.providerId, mapPort(trip));
  return service;
}

function unwrap(result) {
  assert.equal(result.ok, true, result.error?.message);
  return result.data;
}

async function normalJourney(makeTrip, template) {
  values.clear();
  const trip = makeTrip();
  const service = serviceFor(trip);
  await service.repo.savePlaces(trip.places);
  unwrap(await service.saveProfile({ profileId: 'fixture-profile', vehicles: trip.vehicles,
    knownParkingPlaceIds: trip.knownParkingPlaceIds, updatedAtSec: 1 }));
  const profileAtStart=await service.repo.loadProfile();
  assert.ok(profileAtStart.vehicles.every(v=>!('currentPlaceId' in v) && !('usableThisTrip' in v)));
  const session = unwrap(await service.startPlanningSession());
  trip.sessionId = session.sessionId;
  // The fixture represents the user's confirmed O/D/E and parking choices.
  await service.repo.saveTripContext(trip);
  const plans = unwrap(await service.planTrip(trip.tripId));
  assert.ok(plans.places.some(place => place.placeId === 'p-discovered'));
  const selected = plans.candidatePlans.find(plan => plan.template === template &&
    (template !== 'CONNECT' || plan.metrics.postErrandRetrievals.value === 0));
  assert.ok(selected, `Missing ${template} in the normal journey`);
  assert.equal(selected.metrics.modeChanges.value, template === 'CAR_BIKE' ? 2 : 0);
  if (template === 'DIRECT') {
    const errandIndex = selected.actions.findIndex(action => action.type === 'errand');
    const parking = selected.actions.find(action => action.type === 'park');
    assert.equal(selected.actions[errandIndex + 1].type, 'walk');
    assert.equal(selected.actions[errandIndex + 1].toPlaceId, parking.placeId);
  }
  if (template === 'CAR_BIKE') {
    assert.equal(selected.actions.some(action => action.type === 'transit'), false);
  }
  const simulation = simulatePlanActions(trip, selected.actions);
  assert.equal(simulation.feasible, true);

  if (!plans.visiblePlanIds.includes(selected.planId)) {
    const suggestion = plans.suggestions.find(item => item.candidatePlanId === selected.planId);
    assert.ok(suggestion, JSON.stringify({ selected: selected.planId,
      suggestions: plans.suggestions,
      plans: plans.candidatePlans.map(plan => ({ id: plan.planId, template: plan.template,
        time: plan.metrics.travelDurationSec, walk: plan.metrics.walkingM })) }));
    unwrap(await service.acceptSuggestion(trip.tripId, suggestion.suggestionId));
  }
  let progress = unwrap(await service.choosePlan(trip.tripId, selected.planId));
  // Recreate the service to exercise actual serialized Preferences data on every step.
  while (progress.state === 'running') {
    const restored = serviceFor(trip);
    const active = unwrap(await restored.getActiveTrip());
    const plan = active.plans.candidatePlans.find(item => item.planId === selected.planId);
    const step = progress.steps[progress.stepIndex];
    const action = actionForStep(plan, step);
    assert.ok(action);
    assert.equal(action.type, step.kind);
    if (step.kind !== 'errand') {
      const handoff = unwrap(await restored.openNavigation(trip.tripId, step.stepIndex));
      assert.notEqual(handoff.originLabel, '起点');
      assert.notEqual(handoff.destinationLabel, '终点');
      assert.equal(unwrap(await restored.getActiveTrip()).progress.stepIndex, step.stepIndex);
      // Handoff only: the plan provider and the step never change, and the last leg
      // of every template still opens the same way as the first.
      const call = navigationCalls[navigationCalls.length - 1];
      const places = active.trip.places.concat(active.plans.places || []);
      if (step.kind === 'drive' || step.kind === 'walk') {
        const from = places.find(place => place.placeId === action.fromPlaceId);
        const to = places.find(place => place.placeId === action.toPlaceId);
        assert.ok(from && to, `${template}: handoff places must exist`);
        assert.equal(handoff.method, 'system', `${template} ${step.kind}: Petal route plan must win`);
        assert.deepEqual(call.originPosition, { latitude: from.coord.lat, longitude: from.coord.lng });
        assert.deepEqual(call.destinationPosition, { latitude: to.coord.lat, longitude: to.coord.lng });
        assert.equal(call.vehicleType, step.kind === 'drive'
          ? kits['@kit.MapKit'].petalMaps.VehicleType.DRIVING
          : kits['@kit.MapKit'].petalMaps.VehicleType.WALKING);
      } else if (step.kind === 'ebike') {
        assert.equal(handoff.method, 'system',
          `${template}: estimated ebike opens the official cycling route`);
        assert.equal(call.vehicleType, kits['@kit.MapKit'].petalMaps.VehicleType.CYCLING);
        assert.ok(handoff.copyText.includes('自行车路线'));
      } else if (step.kind === 'transit') {
        assert.equal(handoff.method, 'manualText', `${template}: transit stays a text handoff`);
        assert.equal('vehicleType' in call, false, 'transit must not pass a vehicle type');
      }
    }
    progress = unwrap(await restored.completeLeg(trip.tripId, step.stepIndex));
  }
  assert.equal(progress.personAtPlaceId, trip.personGoal.placeId);
  for (const vehicle of trip.vehicles) {
    assert.equal(progress.vehiclesAt[vehicle.vehicleId], vehicle.goalPlaceId);
  }
  assert.deepEqual(await service.repo.loadProfile(),profileAtStart,'legacy completion does not change defaults');
  const ended=await service.repo.recoveryFacts();
  assert.equal(ended.completed,true);
  assert.deepEqual(ended.vehicles,[]);
  assert.equal(ended.legacyStep,progress.stepIndex);
  assert.equal(await service.repo.loadActiveTrip(),null);
  assert.equal(await service.repo.loadProgress(trip.tripId),null);
  assert.equal(await service.repo.loadTripContext(trip.tripId),null);
  assert.equal(await service.repo.loadPlanSet(trip.tripId),null);
  console.log(`PASS normal ${template}: persisted steps and final positions, independent defaults`);
}

async function main() {
  await setPrivacyChoice('accepted');
  values.clear();
  const car = fixtures.normalCaseCarDirect();
  const service = serviceFor(car);
  assert.equal(unwrap(await service.loadProfile()), null);
  const found = unwrap(await service.searchPlaces('办事地点'));
  assert.equal(found.places[0].placeId, car.errand.placeId);
  for (const place of car.places) unwrap(await service.adoptPlace(place, place.roles[0]));
  unwrap(await service.saveProfile({ profileId: '', vehicles: car.vehicles,
    knownParkingPlaceIds: [], updatedAtSec: 1 }));
  unwrap(await service.startPlanningSession());
  const draft = unwrap(await service.prepareTrip({ errand: car.errand,
    originKind: 'custom', originPlace: car.origin, goalKind: 'custom', goalPlace: car.personGoal }));
  const confirmed = unwrap(await service.confirmTrip(draft.draftId));
  assert.ok(confirmed.places.some(place => place.placeId === car.vehicles[0].currentPlaceId));
  console.log('PASS first-use place search, vehicle profile and trip confirmation');

  const adapter = new TencentLbsAdapter(context);
  adapter.requestText = async () => JSON.stringify({ status: 0,
    locations: [{ lat: 31.2, lng: 121.4 }] });
  const converted = await adapter.normalize({ lat: 31.1, lng: 121.3, system: 'WGS84' }, 'GCJ02');
  assert.equal(converted.output.lat, 31.2);
  const transit = adapter.toRouteLeg({ fromPlaceId: 'a', toPlaceId: 'b', mode: 'transit' }, {
    distance: 6000, duration: 20,
    steps: [{ mode: 'WALKING', distance: 120 }, { mode: 'TRANSIT', lines: [{}, {}] },
      { mode: 'WALKING', distance: 80 }, { mode: 'TRANSIT', lines: [{}] }]
  });
  assert.equal(transit.durationSec.value, 1200);
  assert.equal(transit.walkingM.value, 200);
  assert.equal(transit.transfers.value, 1);
  console.log('PASS coordinate and transit response mappings');

  // Parking discovery happens after confirmation. The SDK rejects past departure
  // timestamps; its documented value 0 means leave now.
  let drivingRequest;
  kits['@kit.MapKit'].navi.getDrivingRoutes = async (_, request) => {
    drivingRequest = request;
    return { routes: [{ steps: [{ distance: 1200, duration: 180 }] }] };
  };
  const huawei = new HuaweiMapKitAdapter(context);
  const driving = await huawei.routeLegs([{ fromPlaceId: 'a', toPlaceId: 'b',
    from: { lat: 31.2, lng: 121.4, system: 'GCJ02' },
    to: { lat: 31.21, lng: 121.41, system: 'GCJ02' }, mode: 'drive',
    departAtSec: Math.floor(Date.now() / 1000) - 10 }]);
  assert.equal(drivingRequest.departAt, 0);
  assert.equal(driving[0].durationSec.value, 180);
  console.log('PASS immediate Huawei driving request after parking discovery');

  // Ebike estimate: official cycling route, per-segment ×0.6 once, distance/geometry intact.
  let cyclingRequest;
  kits['@kit.MapKit'].navi.getCyclingRoutes = async (_, request) => {
    cyclingRequest = request;
    return { routes: [{ steps: [{ distance: 1200, duration: 100 }],
      overviewPolyline: [{ latitude: 31.2, longitude: 121.4 }, { latitude: 31.21, longitude: 121.41 }] }] };
  };
  const ebikeAdapter = new HuaweiMapKitAdapter(context);
  const ebikeCaps = await ebikeAdapter.getCapabilities();
  assert.equal(ebikeCaps.byCapability.ebike.support, 'supported');
  assert.equal(ebikeCaps.byCapability.ebike.availability, 'unknown');
  assert.equal(ebikeCaps.ebikeHandoff, 'system');
  assert.ok((ebikeCaps.byCapability.ebike.note || '').length > 0,
    'ebike capability is marked as an app estimate');
  const tencentCaps = await new TencentLbsAdapter(context).getCapabilities();
  assert.equal(tencentCaps.ebikeHandoff, 'manualText', 'legacy provider keeps manual ebike handoff');
  const ebikeLegs = await ebikeAdapter.routeLegs([{ fromPlaceId: 'a', toPlaceId: 'b',
    from: { lat: 31.2, lng: 121.4, system: 'GCJ02' }, to: { lat: 31.21, lng: 121.41, system: 'GCJ02' },
    mode: 'ebike', vehicleId: 'v-ebike' }]);
  assert.equal(cyclingRequest.origins.length, 1);
  assert.equal(ebikeLegs[0].durationSec.value, 60);
  assert.equal(ebikeLegs[0].distanceM.value, 1200);
  assert.equal(ebikeLegs[0].geometry.length, 2);
  assert.equal(ebikeLegs[0].estimate.rawDurationSec.value, 100);
  assert.equal(ebikeLegs[0].estimate.factor, 0.6);
  assert.equal(ebikeLegs[0].provenance.source, 'navi.getCyclingRoutes');
  console.log('PASS ebike estimate uses cycling duration x0.6 once');

  // Missing raw duration: the cycling basis is still recorded, time stays unknown (not 0).
  kits['@kit.MapKit'].navi.getCyclingRoutes = async () => ({
    routes: [{ steps: [{ distance: 800 }] }]
  });
  const unknownLegs = await ebikeAdapter.routeLegs([{ fromPlaceId: 'a', toPlaceId: 'b',
    from: { lat: 31.2, lng: 121.4, system: 'GCJ02' }, to: { lat: 31.21, lng: 121.41, system: 'GCJ02' },
    mode: 'ebike', vehicleId: 'v-ebike' }]);
  assert.equal(unknownLegs[0].durationSec.state, 'unknown');
  assert.equal(unknownLegs[0].estimate.rawDurationSec.state, 'unknown');
  assert.equal(unknownLegs[0].estimate.factor, 0.6);
  assert.equal(unknownLegs[0].provenance.source, 'navi.getCyclingRoutes');
  console.log('PASS missing cycling duration keeps route basis and unknown time');

  // Location normalization is platform infrastructure: it must go through Huawei even
  // for a Tencent session, without a planning session or vehicle profile and without
  // any Tencent request. Only WGS84 -> GCJ02 and same-system passthrough are promised.
  values.clear();
  const tencentSessionTrip = fixtures.normalCaseSchoolTwoVehicles();
  const platformService = serviceFor(tencentSessionTrip);
  let tencentRequests = 0;
  const originalRequestText = TencentLbsAdapter.prototype.requestText;
  TencentLbsAdapter.prototype.requestText = async () => {
    tencentRequests++;
    throw new Error('Tencent HTTP must not be used for location normalization');
  };
  try {
    convertCalls.length = 0;
    const normalized = unwrap(await platformService.normalize(
      { lat: 31.1, lng: 121.3, system: 'WGS84' }, 'GCJ02'));
    assert.equal(convertCalls.length, 1, 'Huawei map.convertCoordinate must be used');
    assert.deepEqual(convertCalls[0].location, { latitude: 31.1, longitude: 121.3 });
    assert.equal(convertCalls[0].from, kits['@kit.MapKit'].mapCommon.CoordinateType.WGS84);
    assert.equal(convertCalls[0].to, kits['@kit.MapKit'].mapCommon.CoordinateType.GCJ02);
    assert.equal(normalized.method, 'provider');
    assert.equal(normalized.input.lat, 31.1);
    assert.equal(normalized.input.system, 'WGS84');
    assert.ok(Math.abs(normalized.output.lat - 31.101) < 1e-9, 'converted latitude');
    assert.equal(normalized.output.system, 'GCJ02');
    const same = unwrap(await platformService.normalize(
      { lat: 31.2, lng: 121.4, system: 'GCJ02' }, 'GCJ02'));
    assert.equal(same.method, 'native');
    assert.equal(convertCalls.length, 1, 'same-system passthrough must not convert');
    const reversed = await platformService.normalize(
      { lat: 31.2, lng: 121.4, system: 'GCJ02' }, 'WGS84');
    assert.equal(reversed.ok, false, 'GCJ02 -> WGS84 is not promised');
    assert.equal(tencentRequests, 0, 'normalization must not send Tencent requests');
    console.log('PASS Tencent session locates and normalizes through Huawei only');
  } finally {
    TencentLbsAdapter.prototype.requestText = originalRequestText;
  }

  // A18 normal path used by the new parking UI: confirming the errand place itself
  // as the ebike parking point must yield the school two-vehicle plan with two changes.
  values.clear();
  const schoolTrip = fixtures.normalCaseSchoolTwoVehicles();
  const schoolService = serviceFor(schoolTrip);
  await schoolService.repo.savePlaces(schoolTrip.places);
  unwrap(await schoolService.saveProfile({ profileId: 'fixture-school',
    vehicles: schoolTrip.vehicles, knownParkingPlaceIds: [], updatedAtSec: 1 }));
  const schoolSession = unwrap(await schoolService.startPlanningSession());
  assert.equal(schoolSession.providerId, 'huaweimapkit', 'new sessions are Huawei');
  schoolTrip.sessionId = schoolSession.sessionId;
  schoolTrip.parkingConfirmations = [{ vehicleId: 'v-car', placeId: 'p-pd', confirmedAtSec: 1 }];
  await schoolService.repo.saveTripContext(schoolTrip);
  let tencentCalls = 0;
  const originalRequestTextA18 = TencentLbsAdapter.prototype.requestText;
  TencentLbsAdapter.prototype.requestText = async () => {
    tencentCalls++;
    throw new Error('Tencent must not be called for a new Huawei session');
  };
  let schoolPlans;
  try {
    unwrap(await schoolService.confirmParkingPlace(schoolTrip.tripId, 'v-ebike', schoolTrip.errand.placeId));
    schoolPlans = unwrap(await schoolService.planTrip(schoolTrip.tripId));
  } finally {
    TencentLbsAdapter.prototype.requestText = originalRequestTextA18;
  }
  assert.equal(tencentCalls, 0, 'no Tencent request for Huawei sessions');
  const carBike = schoolPlans.candidatePlans.find(plan => plan.template === 'CAR_BIKE');
  assert.ok(carBike, 'CAR_BIKE must exist after confirming the errand place as ebike parking');
  assert.equal(carBike.metrics.modeChanges.value, 2);
  // Estimate metadata survives planning and the saved plan set.
  assert.ok(carBike.estimate, 'CAR_BIKE carries plan-level estimate');
  assert.equal(carBike.estimate.policyVersion, 'huawei-cycling-x0.6-v1');
  assert.ok(carBike.estimate.segments >= 1);
  const knownSum = carBike.legs.reduce((sum, leg) =>
    leg.durationSec && leg.durationSec.state === 'known' ? sum + leg.durationSec.value : sum, 0);
  assert.equal(carBike.metrics.travelDurationSec.value, knownSum,
    'travel time only sums per-leg durations (ebike already scaled once)');
  const reloadedPlans = await schoolService.repo.loadPlanSet(schoolTrip.tripId);
  assert.equal(reloadedPlans.estimatePolicyVersion, 'huawei-cycling-x0.6-v1');
  const reloadedCarBike = reloadedPlans.candidatePlans.find(plan => plan.template === 'CAR_BIKE');
  assert.ok(reloadedCarBike.estimate, 'persisted plan keeps estimate metadata');
  const ebikeLegId = carBike.actions.find(action => action.type === 'ebike').legId;
  assert.ok(reloadedCarBike.legEstimates !== undefined &&
    reloadedCarBike.legEstimates.some(summary => summary.legId === ebikeLegId),
    'persisted per-leg estimate summary survives reload');
  assert.deepEqual(reloadedCarBike.legs, [], 'geometry/full legs are not persisted');
  const { planEstimateNote } = require(path.join(root, 'components/Format.ets'));
  assert.ok(planEstimateNote(carBike).includes('×0.6'), 'UI note states the estimate rule');
  const directPlan = schoolPlans.candidatePlans.find(plan => plan.template === 'DIRECT');
  assert.equal(planEstimateNote(directPlan), '', 'no estimate note without an ebike segment');

  // Legacy Tencent plan sets stay read-only; Huawei sets from an older policy recompute.
  const legacyCopy = JSON.parse(JSON.stringify(schoolPlans));
  delete legacyCopy.estimatePolicyVersion;
  legacyCopy.providerId = 'tencent';
  await schoolService.repo.savePlanSet(schoolTrip.tripId, legacyCopy);
  const reusedLegacy = unwrap(await schoolService.ensurePlanSet(schoolTrip.tripId));
  assert.equal(reusedLegacy.providerId, 'tencent', 'legacy plan set reused as-is');

  const staleCopy = JSON.parse(JSON.stringify(schoolPlans));
  delete staleCopy.estimatePolicyVersion;
  await schoolService.repo.savePlanSet(schoolTrip.tripId, staleCopy);
  const recomputed = unwrap(await schoolService.ensurePlanSet(schoolTrip.tripId));
  assert.equal(recomputed.estimatePolicyVersion, 'huawei-cycling-x0.6-v1',
    'older Huawei cache is recomputed under the new policy');

  // Handoff: only legs with the new cycling estimate use the official CYCLING route plan.
  const { ExternalNavigation } = require(path.join(root, 'adapters/ExternalNavigation.ets'));
  let ebikeActionIndex = -1;
  for (let i = 0; i < carBike.actions.length; i++) {
    if (carBike.actions[i].type === 'ebike') {
      ebikeActionIndex = i;
      break;
    }
  }
  assert.ok(ebikeActionIndex >= 0, 'CAR_BIKE has an ebike action');
  const ebikeStep = { stepIndex: ebikeActionIndex, fromActionIndex: ebikeActionIndex,
    toActionIndex: ebikeActionIndex, kind: 'ebike', done: false };
  await setPrivacyChoice('declined');
  const previousCalls = navigationCalls.length;
  await assert.rejects(ExternalNavigation.handoff(context, schoolTrip, carBike, ebikeStep), /隐私/);
  assert.equal(navigationCalls.length, previousCalls);
  await setPrivacyChoice('accepted');
  const handoff = await ExternalNavigation.handoff(context, schoolTrip, carBike, ebikeStep);
  const cyclingCall = navigationCalls[navigationCalls.length - 1];
  assert.equal(handoff.method, 'system');
  assert.equal(cyclingCall.vehicleType, kits['@kit.MapKit'].petalMaps.VehicleType.CYCLING);
  assert.ok(handoff.note.includes('自行车路线'), handoff.note);
  assert.ok(handoff.copyText.includes('自行车路线'), handoff.copyText);

  // Legacy ebike legs (no estimate) keep the old electric-bike text handoff.
  const legacyPlan = JSON.parse(JSON.stringify(carBike));
  for (const leg of legacyPlan.legs) {
    delete leg.estimate;
  }
  const legacyHandoff = await ExternalNavigation.handoff(context, schoolTrip, legacyPlan, ebikeStep);
  const legacyCall = navigationCalls[navigationCalls.length - 1];
  assert.equal(legacyHandoff.method, 'manualText');
  assert.equal('vehicleType' in legacyCall, false, 'legacy ebike handoff passes no vehicle type');
  assert.ok(legacyHandoff.note.includes('电动车'), legacyHandoff.note);
  assert.equal(legacyCall.destinationName, legacyHandoff.destinationLabel);
  // Reloaded (legs not persisted) still hands off with CYCLING via per-leg summaries.
  const reloadedHandoff = await ExternalNavigation.handoff(context, schoolTrip, reloadedCarBike, ebikeStep);
  const reloadedCall = navigationCalls[navigationCalls.length - 1];
  assert.equal(reloadedHandoff.method, 'system');
  assert.equal(reloadedCall.vehicleType, kits['@kit.MapKit'].petalMaps.VehicleType.CYCLING);
  console.log('PASS ebike handoff uses CYCLING only for estimated legs');

  // Migration: a pre-existing active Tencent session must not serve new selection/search.
  values.clear();
  const legacyProfileTrip = fixtures.normalCaseSchoolTwoVehicles();
  const migrationService = new TripService();
  migrationService.repo = new PreferencesRepository(context);
  await migrationService.repo.savePlaces(legacyProfileTrip.places);
  await migrationService.repo.saveSession({ sessionId: 's-legacy-tencent', providerId: 'tencent',
    vehicleKinds: ['car', 'ebike'], status: 'active', startedAtSec: 1 });
  let migrationTencentCalls = 0;
  const originalMigrationRequest = TencentLbsAdapter.prototype.requestText;
  TencentLbsAdapter.prototype.requestText = async () => {
    migrationTencentCalls++;
    throw new Error('Tencent must not serve new selection after migration');
  };
  let migratedSession;
  try {
    unwrap(await migrationService.saveProfile({ profileId: 'fixture-legacy',
      vehicles: legacyProfileTrip.vehicles, knownParkingPlaceIds: [], updatedAtSec: 1 }));
    const migratedCaps = unwrap(await migrationService.getCapabilities());
    assert.equal(migratedCaps.providerId, 'huaweimapkit');
    unwrap(await migrationService.searchPlaces('文治堂'));
    migratedSession = unwrap(await migrationService.startPlanningSession());
  } finally {
    TencentLbsAdapter.prototype.requestText = originalMigrationRequest;
  }
  assert.equal(migratedSession.providerId, 'huaweimapkit');
  assert.equal(migrationTencentCalls, 0, 'no Tencent request after migration');
  const persistedSession = await migrationService.repo.loadSession();
  assert.equal(persistedSession.providerId, 'huaweimapkit');
  console.log('PASS legacy Tencent session migrates to Huawei for select/search/profile');

  // Picker ownership: cancelling a picker must not let the next search fill it.
  const { pickerBroker } = require(path.join(root, 'components/PlacePicker.ets'));
  let pickedOld = null;
  let pickedNew = null;
  pickerBroker.open({ title: '旧选点', role: 'vehicleAccess' }, place => { pickedOld = place; });
  pickerBroker.cancelToken(pickerBroker.token());
  pickerBroker.open({ title: '办事点', role: 'errand' }, place => { pickedNew = place; });
  pickerBroker.resolve({ placeId: 'p-test', label: '测试点', coord: null, roles: [], origin: 'user' });
  pickerBroker.resolve({ placeId: 'p-test-2', label: '测试点2', coord: null, roles: [], origin: 'user' });
  assert.equal(pickedOld, null, 'cancelled picker receives nothing');
  assert.ok(pickedNew, 'active picker receives the selection');
  assert.equal(pickedNew.placeId, 'p-test', 'handler fires once');
  assert.equal(pickerBroker.current(), null, 'picker request cleared after resolve');
  pickerBroker.cancel();
  assert.equal(pickerBroker.current(), null, 'new errand search starts without a picker');
  console.log('PASS cancelled picker does not capture the next search');

  // M1 draft-level per-trip vehicle edits: places/switches survive origin change and reload,
  // never touch the profile, and confirm falls back to a usable primary.
  values.clear();
  const editTrip = fixtures.normalCaseSchoolTwoVehicles();
  const editService = serviceFor(editTrip);
  await editService.repo.savePlaces(editTrip.places);
  unwrap(await editService.saveProfile({ profileId: 'fixture-edit',
    vehicles: editTrip.vehicles, knownParkingPlaceIds: [], updatedAtSec: 1 }));
  unwrap(await editService.startPlanningSession());
  const profileBeforeDraftEdits = JSON.stringify(await editService.repo.loadProfile());
  const d1 = unwrap(await editService.prepareTrip({ errand: editTrip.errand, goalKind: 'custom',
    goalPlace: editTrip.personGoal, originKind: 'custom', originPlace: editTrip.origin }));
  const editedVehicles = d1.vehicles.map(vehicle => vehicle.kind === 'ebike'
    ? { vehicleId: vehicle.vehicleId, kind: vehicle.kind, currentPlaceId: 'p-sch-park',
        goalPlaceId: vehicle.goalPlaceId, usableThisTrip: true }
    : { vehicleId: vehicle.vehicleId, kind: vehicle.kind, currentPlaceId: vehicle.currentPlaceId,
        goalPlaceId: vehicle.goalPlaceId, usableThisTrip: false });
  const d2 = unwrap(await editService.prepareTrip({ errand: editTrip.errand, goalKind: 'custom',
    goalPlace: editTrip.personGoal, originKind: 'custom', originPlace: editTrip.personGoal,
    vehicles: editedVehicles, existingDraftId: d1.draftId }));
  assert.equal(d2.draftId, d1.draftId, 'same draft is updated in place');
  const ebikeEdited = d2.vehicles.find(vehicle => vehicle.kind === 'ebike');
  assert.equal(ebikeEdited.currentPlaceId, 'p-sch-park');
  assert.equal(d2.vehicles.find(vehicle => vehicle.kind === 'car').usableThisTrip, false);
  assert.equal(d2.originPlaceId, editTrip.personGoal.placeId, 'origin change applied');
  const draftReloaded = unwrap(await editService.loadDraft(d1.draftId));
  assert.equal(draftReloaded.vehicles.find(vehicle => vehicle.kind === 'ebike').currentPlaceId,
    'p-sch-park', 'vehicle edit persisted in draft');
  assert.equal(draftReloaded.vehicles.find(vehicle => vehicle.kind === 'car').usableThisTrip,
    false, 'switch state persisted in draft');
  assert.equal(JSON.stringify(await editService.repo.loadProfile()), profileBeforeDraftEdits,
    'profile untouched by per-trip vehicle edits');
  const tripFallback = unwrap(await editService.confirmTrip(d1.draftId));
  assert.equal(tripFallback.primaryVehicleId, ebikeEdited.vehicleId,
    'primary falls back to the remaining usable vehicle');
  const fallbackPlans = unwrap(await editService.planTrip(tripFallback.tripId));
  assert.ok(fallbackPlans.candidatePlans.length > 0, 'planning works after the original car is off');

  // A user can preview navigation and cancel before confirming any travel.
  // Per-trip vehicle edits must not become persistent vehicle positions on cancellation.
  const beforeCancel = JSON.stringify(await editService.repo.loadProfile());
  const notDeparted = unwrap(await editService.choosePlan(tripFallback.tripId, fallbackPlans.basePlanId));
  unwrap(await editService.openNavigation(tripFallback.tripId, notDeparted.stepIndex));
  const cancelled = unwrap(await editService.abandonTrip(tripFallback.tripId));
  assert.equal(cancelled.state, 'abandoned');
  assert.equal(cancelled.steps.some(step => step.done), false);
  assert.equal(JSON.stringify(await editService.repo.loadProfile()), beforeCancel,
    'cancelling before departure must preserve the entire saved profile');
  unwrap(await editService.clearActiveTrip());
  assert.equal(unwrap(await editService.getActiveTrip()), null);
  console.log('PASS cancel before departure preserves the saved vehicle profile');
  // Abandonment after a confirmed step used to write the last position into the profile.
  assert.equal(await editService.repo.loadTripContext(tripFallback.tripId),null);
  assert.equal((await editService.repo.recoveryFacts()).completed,false);
  const departing = {...tripFallback,tripId:'cancel-after-start'};
  await editService.repo.saveTripContext(departing);
  const rescheduled = unwrap(await editService.planTrip(departing.tripId));
  const activeAgain = unwrap(await editService.choosePlan(departing.tripId, rescheduled.basePlanId));
  const progressed = unwrap(await editService.completeLeg(departing.tripId, activeAgain.stepIndex));
  assert.equal(progressed.state,'running');
  unwrap(await editService.abandonTrip(departing.tripId));
  assert.equal(await editService.repo.loadProgress(departing.tripId),null);
  assert.deepEqual((await editService.repo.recoveryFacts()).vehicles,[]);
  assert.equal(JSON.stringify(await editService.repo.loadProfile()),beforeCancel);
  unwrap(await editService.clearActiveTrip());
  console.log('PASS cancelling a V1 trip after departure cannot overwrite a parking default');

  const d3 = unwrap(await editService.prepareTrip({ errand: editTrip.errand, goalKind: 'custom',
    goalPlace: editTrip.personGoal, originKind: 'custom', originPlace: editTrip.origin }));
  const bothUsable = d3.vehicles.map(vehicle =>
    ({ vehicleId: vehicle.vehicleId, kind: vehicle.kind, currentPlaceId: vehicle.currentPlaceId,
      goalPlaceId: vehicle.goalPlaceId, usableThisTrip: true }));
  unwrap(await editService.prepareTrip({ errand: editTrip.errand, goalKind: 'custom',
    goalPlace: editTrip.personGoal, originKind: 'custom', originPlace: editTrip.origin,
    vehicles: bothUsable, existingDraftId: d3.draftId }));
  const explicitEbikeId = d3.vehicles.find(vehicle => vehicle.kind === 'ebike').vehicleId;
  const tripExplicit = unwrap(await editService.confirmTrip(d3.draftId,
    { vehicles: bothUsable, primaryVehicleId: explicitEbikeId }));
  assert.equal(tripExplicit.primaryVehicleId, explicitEbikeId, 'explicit valid primary preserved');
  console.log('PASS draft vehicle edits persist without touching profile');

  // Primary is recomputed from the latest active vehicles + origin; stale automatic primary is ignored.
  values.clear();
  const primaryTrip = fixtures.normalCaseSchoolTwoVehicles();
  const primaryService = serviceFor(primaryTrip);
  await primaryService.repo.savePlaces(primaryTrip.places);
  unwrap(await primaryService.saveProfile({ profileId: 'fixture-primary',
    vehicles: primaryTrip.vehicles, knownParkingPlaceIds: [], updatedAtSec: 1 }));
  unwrap(await primaryService.startPlanningSession());
  const carVehicle = primaryTrip.vehicles.find(vehicle => vehicle.kind === 'car');
  const ebikeVehicle = primaryTrip.vehicles.find(vehicle => vehicle.kind === 'ebike');
  const schoolPlace = primaryTrip.places.find(place => place.placeId === 'p-school');
  const pCar = unwrap(await primaryService.prepareTrip({ errand: primaryTrip.errand,
    goalKind: 'custom', goalPlace: primaryTrip.personGoal, originKind: 'custom',
    originPlace: primaryTrip.origin }));
  assert.equal(pCar.primaryVehicleId, carVehicle.vehicleId, 'car is the default primary at car origin');
  const pBike = unwrap(await primaryService.prepareTrip({ errand: primaryTrip.errand,
    goalKind: 'custom', goalPlace: primaryTrip.personGoal, originKind: 'custom',
    originPlace: schoolPlace, existingDraftId: pCar.draftId }));
  assert.equal(pBike.draftId, pCar.draftId);
  assert.equal(pBike.primaryVehicleId, ebikeVehicle.vehicleId,
    'primary follows the new origin to the ebike');
  const tripBike = unwrap(await primaryService.confirmTrip(pBike.draftId));
  const confirmedDraftId = pBike.draftId;
  assert.equal(tripBike.primaryVehicleId, ebikeVehicle.vehicleId,
    'confirmTrip uses the same recomputed primary');
  const pCarAgain = unwrap(await primaryService.prepareTrip({ errand: primaryTrip.errand,
    goalKind: 'custom', goalPlace: primaryTrip.personGoal, originKind: 'custom',
    originPlace: primaryTrip.origin, existingDraftId: pBike.draftId }));
  assert.equal(pCarAgain.primaryVehicleId, carVehicle.vehicleId, 'primary returns to the car');
  const carMoved = pCarAgain.vehicles.map(vehicle => vehicle.kind === 'car'
    ? { vehicleId: vehicle.vehicleId, kind: vehicle.kind, currentPlaceId: 'p-school',
        goalPlaceId: vehicle.goalPlaceId, usableThisTrip: true }
    : vehicle);
  const pMoved = unwrap(await primaryService.prepareTrip({ errand: primaryTrip.errand,
    goalKind: 'custom', goalPlace: primaryTrip.personGoal, originKind: 'custom',
    originPlace: schoolPlace, vehicles: carMoved, existingDraftId: pCarAgain.draftId }));
  assert.equal(pMoved.primaryVehicleId, carVehicle.vehicleId,
    'per-trip position edit also recomputes the primary');

  // Superseded drafts are removed and never reused.
  const pConfirmed = unwrap(await primaryService.prepareTrip({ errand: primaryTrip.errand,
    goalKind: 'custom', goalPlace: primaryTrip.personGoal, originKind: 'custom',
    originPlace: primaryTrip.origin, existingDraftId: confirmedDraftId }));
  assert.notEqual(pConfirmed.draftId, confirmedDraftId, 'confirmed draft not reused');
  const confirmedAfter = unwrap(await primaryService.loadDraft(confirmedDraftId));
  assert.equal(confirmedAfter, null, 'superseded confirmed draft removed');
  const sessionNow = await primaryService.getSession();
  await primaryService.repo.saveDraft({ draftId: 'd-1796110000-foreign',
    originPlaceId: primaryTrip.origin.placeId, errandPlaceId: primaryTrip.errand.placeId,
    personGoalPlaceId: primaryTrip.personGoal.placeId, personGoalKind: 'custom',
    vehicles: primaryTrip.vehicles, confirmed: false, sessionId: sessionNow.sessionId,
    providerId: 'tencent' });
  const pForeign = unwrap(await primaryService.prepareTrip({ errand: primaryTrip.errand,
    goalKind: 'custom', goalPlace: primaryTrip.personGoal, originKind: 'custom',
    originPlace: primaryTrip.origin, existingDraftId: 'd-1796110000-foreign' }));
  assert.notEqual(pForeign.draftId, 'd-1796110000-foreign', 'foreign provider draft not reused');
  const foreignAfter = unwrap(await primaryService.loadDraft('d-1796110000-foreign'));
  assert.equal(foreignAfter, null, 'superseded foreign draft removed');
  console.log('PASS primary follows origin and drafts are not mis-reused');
  console.log('PASS confirm errand place as ebike parking yields CAR_BIKE');

  // Separate location selections can identify the same parking spot: repeated GPS
  // records have different IDs and the person's endpoint can be a few metres away.
  values.clear();
  const colocatedTrip = fixtures.normalCaseSchoolTwoVehicles();
  const parkedCar = colocatedTrip.vehicles.find(v => v.kind === 'car');
  const departingBike = colocatedTrip.vehicles.find(v => v.kind === 'ebike');
  const originalParking = colocatedTrip.places.find(p => p.placeId === parkedCar.currentPlaceId);
  const bikeStart = colocatedTrip.places.find(p => p.placeId === departingBike.currentPlaceId);
  const carGoalAlias = { ...originalParking, placeId: 'same-parking-car-goal' };
  const bikeGoalAlias = { ...originalParking, placeId: 'same-parking-bike-goal' };
  const personGoalAlias = { ...originalParking, placeId: 'same-parking-person-goal',
    coord: { ...originalParking.coord, lat: originalParking.coord.lat + 0.000017 } };
  colocatedTrip.places.push(carGoalAlias, bikeGoalAlias, personGoalAlias);
  parkedCar.goalPlaceId = carGoalAlias.placeId;
  departingBike.goalPlaceId = bikeGoalAlias.placeId;
  colocatedTrip.origin = bikeStart;
  colocatedTrip.personGoal = personGoalAlias;
  colocatedTrip.primaryVehicleId = departingBike.vehicleId;
  const colocatedService = serviceFor(colocatedTrip);
  await colocatedService.repo.savePlaces(colocatedTrip.places);
  unwrap(await colocatedService.saveProfile({ profileId: 'same-parking-profile',
    vehicles: colocatedTrip.vehicles, knownParkingPlaceIds: [], updatedAtSec: 1 }));
  colocatedTrip.sessionId = unwrap(await colocatedService.startPlanningSession()).sessionId;
  const originalRoutePort = mapPort(colocatedTrip);
  const requestPairs = [];
  originalRoutePort.routeLegs = async requests => {
    for (const req of requests) {
      requestPairs.push(req);
      if (straightLineMeters(req.from, req.to) < 8) {
        throw new Error('1002602006: input endpoints map to the same road point');
      }
    }
    return mapPort(colocatedTrip).routeLegs(requests);
  };
  colocatedService.ports.set(colocatedTrip.providerId, originalRoutePort);
  await colocatedService.repo.saveTripContext(colocatedTrip);
  const colocatedPlans = unwrap(await colocatedService.planTrip(colocatedTrip.tripId));
  assert.ok(colocatedPlans.candidatePlans.length > 0, 'co-located saved points must not block the trip');
  assert.ok(requestPairs.every(req => straightLineMeters(req.from, req.to) >= 8),
    'do not send fictitious within-parking movements to the map API');
  const colocatedBase = colocatedPlans.candidatePlans.find(p => p.planId === colocatedPlans.basePlanId);
  assert.ok(!colocatedBase.actions.some(a => a.vehicleId === parkedCar.vehicleId && a.type === 'drive'),
    'an already parked car must not be driven between two records of the same spot');
  assert.equal(simulatePlanActions(colocatedTrip, colocatedBase.actions).feasible, true);
  let colocatedProgress = unwrap(await colocatedService.choosePlan(colocatedTrip.tripId, colocatedPlans.basePlanId));
  while (colocatedProgress.state === 'running') {
    colocatedProgress = unwrap(await colocatedService.completeLeg(colocatedTrip.tripId, colocatedProgress.stepIndex));
  }
  assert.equal(colocatedProgress.vehiclesAt[parkedCar.vehicleId], parkedCar.currentPlaceId,
    'preserve the actual parked-car record instead of inventing movement to its alias');
  assert.equal(colocatedProgress.vehiclesAt[departingBike.vehicleId], bikeGoalAlias.placeId);
  console.log('PASS repeated location records at one parking spot do not block planning');

  await normalJourney(fixtures.normalCaseCarDirect, 'DIRECT');
  await normalJourney(fixtures.normalCaseSchoolTwoVehicles, 'CAR_BIKE');
  await normalJourney(fixtures.normalCaseSingleEbike, 'CONNECT');
  await require('./nearby-name.cjs')({root,kits,TripService,setPrivacyChoice});
  await require('./hosted-inflight.cjs')({root,kits,TripService,setPrivacyChoice,fixtures,context,navigationCalls});
}
main().catch(error => { console.error(error); process.exitCode = 1; });
