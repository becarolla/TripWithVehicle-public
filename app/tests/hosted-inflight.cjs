// Called by normal-flow.cjs. Exercise the real lifecycle, storage, privacy checks,
// HuaweiMapKitAdapter and V1 navigation. No network or device is involved.
const assert = require('node:assert/strict');
const path = require('node:path');

// Pause after reading a record, without blocking the Preferences write queue.
function suspendRead(repo, method, occurrence = 1) {
  let entered, release;
  const paused = new Promise(resolve => { entered = resolve; });
  const resumed = new Promise(resolve => { release = resolve; });
  const read = repo[method].bind(repo);
  repo[method] = async (...args) => {
    const result = await read(...args);
    if (--occurrence === 0) {
      entered('paused');
      await resumed;
    }
    return result;
  };
  return { paused, release };
}

module.exports = async ({ root, kits, TripService, setPrivacyChoice, fixtures, context, navigationCalls }) => {
  const load = name => require(path.join(root, name + '.ets'));
  const { PreferencesRepository } = load('storage/PreferencesRepository');
  const { requireOnline } = load('application/PrivacyGate');
  const { ExternalNavigation } = load('adapters/ExternalNavigation');
  const config = load('config/PrivacyPublication');
  const { hostedSession } = load('application/HostedPrivacy');
  const Entry = load('entryability/EntryAbility').default;
  const ability = new Entry();
  ability.context = context;
  const { privacyManager } = kits['@kit.AppGalleryKit'];
  const { site, petalMaps } = kits['@kit.MapKit'];
  const savedSite = { ...site }, originalMode = config.HUAWEI_HOSTED;
  const requests = [];
  const trip = fixtures.normalCaseCarDirect();
  const id = trip.tripId, now = Date.now();
  const actions = [{ type: 'errand', placeId: trip.errand.placeId },
    { type: 'walk', fromPlaceId: trip.errand.placeId, toPlaceId: trip.personGoal.placeId }];
  const plans = { acquiredAtMs: now, basePlanId: 'old', candidatePlans: [{ planId: 'old', actions, legs: [] }] };
  const progress = { tripId: id, planId: 'old', stepIndex: 1, state: 'running', personAtPlaceId: trip.errand.placeId,
    vehiclesAt: { 'v-car': trip.origin.placeId }, startedAtSec: Math.floor(now / 1000), updatedAtSec: Math.floor(now / 1000),
    lastEvent: 'stepCompleted', steps: actions.map((a, i) =>
      ({ stepIndex: i, fromActionIndex: i, toActionIndex: i, kind: a.type, done: i === 0 })) };

  const transition = signed => {
    ability.onBackground();
    privacyManager.agreed = signed;
    ability.onForeground();
    assert.equal(hostedSession.ready(), signed);
  };
  const queries = [
    ['searchByText', svc => svc.searchPlaces('示例')],
    ['queryAutoComplete', svc => svc.suggestPlaces('示例')],
    ['nearbySearch', svc => svc.nearby(trip.origin.coord, 150, '示例')]
  ];
  const walk = (svc, visible) => svc.openNavigation(id, 1, visible);
  const priorCalls = navigationCalls.length;
  const calls = () => [...requests, ...navigationCalls.slice(priorCalls).map(() => 'petalMaps')];
  async function interrupted(request, timing, navigation = false) {
    const svc = new TripService();
    svc.repo = new PreferencesRepository(context);
    const wait = navigation ? suspendRead(svc.repo, 'loadProgress', 2) : suspendRead(svc.repo, 'loadSession');
    let visible = true;
    const pending = request(svc, () => visible);
    try {
      assert.equal(await Promise.race([wait.paused, pending]), 'paused', 'expected a pending repository read');
      if (timing === 'hidden') visible = false;
      else {
        transition(false);
        if (timing === 'signed-again') transition(true);
      }
    } finally { wait.release(); }
    const result = await pending;
    assert.deepEqual(calls(), [], timing + ': stale action reached an SDK');
    assert.equal(result.ok, false, timing + ': stale result escaped');
    if (!hostedSession.ready()) transition(true);
  }

  try {
    for (const [method] of queries) {
      site[method] = async () => {
        requests.push(method);
        return { sites: [], totalCount: 0 };
      };
    }
    await setPrivacyChoice('accepted');
    const db = new PreferencesRepository(context);
    await db.editRecords(entries => {
      entries.clear();
      entries.set('session.v1', JSON.stringify({ providerId: trip.providerId, status: 'active', sessionId: trip.sessionId }));
      entries.set('places.v1', JSON.stringify(trip.places));
      entries.set('activeTrip.v1', JSON.stringify({ tripId: id }));
      entries.set('trip.' + id + '.context.v1', JSON.stringify(trip));
      entries.set('trip.' + id + '.plans.v1', JSON.stringify(plans));
      entries.set('trip.' + id + '.progress.v1', JSON.stringify(progress));
    });
    config.HUAWEI_HOSTED = true;
    ability.onCreate({}, {});
    await assert.rejects(requireOnline(), /协议/, 'a stored opt-in cannot authorize a cold launch before SDK verification');
    ability.onForeground();
    assert.equal(hostedSession.ready(), true);
    for (const timing of ['blocked', 'signed-again']) {
      for (const [, request] of queries) await interrupted(request, timing);
      await interrupted(walk, timing, true);
    }
    await interrupted(walk, 'hidden', true);

    // The adapter itself yields once between the last progress check and the SDK.
    let visible = true;
    const opening = ExternalNavigation.handoff(context, trip, plans.candidatePlans[0], progress.steps[1], () => {
      if (!visible) throw Error('hidden page');
    });
    visible = false;
    await assert.rejects(opening, /hidden page/);
    assert.deepEqual(calls(), [], 'visibility must be checked again at the final handoff');

    const checking = requireOnline();
    transition(false);
    transition(true);
    await assert.rejects(checking, 'signing again must not revive a suspended authorization check');
    console.log('PASS stale searches, suggestions, nearby lookups and V1 handoffs stop at re-signing, even across re-acceptance; hidden pages cannot navigate');

    transition(false);
    await assert.rejects(requireOnline(), 'an earlier local opt-in cannot override a pending signature');
    const service = new TripService();
    for (const [, request] of queries) assert.equal((await request(service)).ok, false);
    assert.equal((await walk(service, () => true)).ok, false);
    assert.deepEqual(calls(), [], 'no direct SDK calls while signature is required');

    transition(true);
    await requireOnline();
    for (const [, request] of queries) assert.equal((await request(service)).ok, true);
    const result = await walk(service, () => true);
    assert.equal(result.ok, true, result.error?.message);
    assert.equal(result.data.canOpenExternalMap, true);
    assert.deepEqual(calls(), ['searchByText', 'queryAutoComplete', 'nearbySearch', 'petalMaps']);
    assert.equal(navigationCalls.at(-1).vehicleType, petalMaps.VehicleType.WALKING);
    assert.equal((await db.loadProgress(id)).stepIndex, 1);
    console.log('PASS hosted re-signing blocks direct calls, then permits new searches and one explicit V1 walk without advancing');

    // A request already dispatched before withdrawal cannot be unsent.
    // Its late SDK reply must never update saved places or become a usable result.
    const requestedBefore = requests.length;
    const navigationBefore = navigationCalls.length;
    let observed = 0;
    const pendingService = new TripService();
    pendingService.repo = new PreferencesRepository(context);
    pendingService.repo.observePlaces = async () => { observed++; };
    const outstanding = suspendRead(site, 'searchByText');
    const late = pendingService.searchPlaces('旧搜索');
    try {
      assert.equal(await Promise.race([outstanding.paused, late]), 'paused');
      transition(false);
      transition(true);
    } finally { outstanding.release(); }
    assert.equal((await late).ok, false);
    assert.equal(observed, 0);
    assert.equal((await pendingService.searchPlaces('重新搜索')).ok, true);
    assert.equal(observed, 1);
    assert.deepEqual(requests.slice(requestedBefore), ['searchByText', 'searchByText']);
    assert.equal(navigationCalls.length, navigationBefore);
    console.log('PASS cold-start gate and late SDK result rejected after re-signing, fresh result accepted');
  } finally {
    ability.onDestroy();
    privacyManager.agreed = true;
    config.HUAWEI_HOSTED = originalMode;
    for (const [method] of queries) delete site[method];
    Object.assign(site, savedSite);
    await PreferencesRepository.eraseTripData(context);
  }
};
