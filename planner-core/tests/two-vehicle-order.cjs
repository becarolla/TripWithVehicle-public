// Synthetic roads only. Keep the same departure time and road quotes as more edges become available.
const test = require('node:test');
const assert = require('node:assert/strict');
const { isDeepStrictEqual } = require('node:util');
const core = require('../dist/index.js');
const { O, H, D, C, G, E, input, FixturePort, road, transit, audited } = require('./fixtures.cjs');

const bike = { id: 'bike', kind: 'ebike', currentPointId: O.id, goalPointId: H.id };
const car = { id: 'car', kind: 'car', currentPointId: C.id, goalPointId: G.id };
const speeds = { cycling: 5, drive: 15, walk: 1.3 };
function leg(mode, from, to) {
  const meters = Math.round(Math.abs(from.lat - to.lat) * 111000);
  if (mode === 'transit') return transit(from, to, 600 + Math.round(meters / 7));
  return road(mode, from, to, Math.ceil(meters / speeds[mode]), meters);
}

// AUDIT-1.0.8: the last walk G → E went unqueried when unrelated roads were added.
const bikeFirst = {
  name: '先骑后开', pickups: [bike.id, car.id],
  roads: [leg('cycling', O, H), leg('walk', H, D), leg('walk', D, C), leg('drive', C, G), leg('walk', G, E)]
};
const carFirst = {
  name: '先开后骑', pickups: [car.id, bike.id],
  roads: [leg('walk', O, C), leg('drive', C, G), leg('walk', G, D),
    leg('walk', D, O), leg('cycling', O, H), leg('walk', H, E)]
};
function network(modes) {
  const points = [O, H, D, C, G, E];
  return points.flatMap(from => points.filter(to => to !== from)
    .flatMap(to => modes.map(mode => leg(mode, from, to))));
}
const allRoads = network(Object.keys(speeds));

async function plan(vehicles, roads, { origin = O, startPhase, delay, ...options } = {}) {
  const trip = input(vehicles, E);
  trip.origin = origin;
  if (startPhase) trip.startPhase = startPhase;
  delete trip.pickupBufferSec;
  delete trip.parkBufferSec;
  delete trip.returnDepartureSec;
  const port = new FixturePort();
  port.quotes = roads;
  if (delay) {
    const read = port.routes.bind(port);
    port.routes = async request => {
      if (delay(request)) await new Promise(resolve => setImmediate(resolve));
      return read(request);
    };
  }
  const journey = await core.planJourney(trip, port, options);
  const { result, queries } = journey;
  assert.ok(result.routeQueries <= (options.searchPolicy?.maxRouteQueries ?? 160));
  assert.equal(queries.routes, port.calls.length);
  assert.ok(queries.routes <= (options.queryBudget?.routes ?? 180));
  assert.ok(queries.stations + queries.parking <= 110);
  if (result.truncated) assert.ok(result.gaps.some(g => g.kind === 'budget'));
  return journey;
}

function checkRoute(journey, { roads, pickups }) {
  // Check complete candidates, not the ranking. The car-first walk is too long for a recommendation.
  const expected = roads.map(q => q.id);
  const route = journey.result.plans.find(p => isDeepStrictEqual(
    p.actions.filter(a => a.kind === 'travel').map(a => a.quote.id), expected));
  assert.ok(route, '未保留完整路线 ' + expected.join(' → '));
  const run = core.beginJourney(journey, route.id);
  assert.deepEqual(run.steps.filter(s => s.kind === 'errand').map(s => s.to.id), [D.id]);
  assert.deepEqual(run.steps.filter(s => s.kind === 'pickup').map(s => s.vehicleId), pickups);
  assert.deepEqual(run.steps.filter(s => s.kind === 'park').map(s => s.vehicleId), pickups);
}

for (const order of [bikeFirst, carFirst]) {
  test('双车归位，只提供' + order.name + '所需的路段也能完成全程', async () => {
    const journey = await plan([bike, car], order.roads);
    audited(journey);
    checkRoute(journey, order);
  });
}

for (const vehicles of [[bike, car], [car, bike]]) {
  test('双车归位，增加道路后仍保留两种归位顺序，车辆列表首项为 ' + vehicles[0].id, async () => {
    const journey = await plan(vehicles, allRoads);
    audited(journey);
    checkRoute(journey, bikeFirst);
    checkRoute(journey, carFirst);
    assert.ok(journey.presentations.some(p => p.canStart));
  });
}

test('双车归位，人在办事点且只能靠公交接驳，增加路线后仍能先办事再取车', async () => {
  const order = {
    pickups: [bike.id, car.id],
    roads: [leg('transit', D, O), leg('cycling', O, H), leg('transit', H, C),
      leg('drive', C, G), leg('transit', G, E)]
  };
  for (const roads of [order.roads, network(['cycling', 'drive', 'transit'])]) {
    const journey = await plan([bike, car], roads, { origin: D });
    audited(journey);
    checkRoute(journey, order);
    assert.ok(journey.result.plans.every(p => p.actions[0].kind === 'errand'));
    assert.ok(journey.presentations.some(p => p.canStart));
  }
});

test('双车归位，返程重算保留两种取车顺序且不再插入办事', async () => {
  const journey = await plan([bike, car], network(['cycling', 'drive', 'walk', 'transit']), {
    origin: D, startPhase: 'return'
  });
  audited(journey);
  const orders = new Set();
  for (const p of journey.result.plans) {
    assert.ok(p.actions.every(a => a.kind !== 'errand'));
    orders.add(p.actions.filter(a => a.kind === 'pickup').map(a => a.vehicleId).join('/'));
  }
  assert.ok(orders.has('bike/car') && orders.has('car/bike'));
  assert.ok(journey.presentations.some(p => p.canStart));
});

test('双车归位，可先办事或先归位两辆车，最后仍须到人的终点', async () => {
  const journey = await plan([bike, car], allRoads);
  audited(journey);
  const counts = new Set();
  for (const p of journey.result.plans) {
    const errand = p.actions.findIndex(a => a.kind === 'errand');
    assert.notEqual(errand, -1);
    counts.add(p.actions.slice(0, errand).filter(a => a.kind === 'park').length);
  }
  assert.deepEqual(counts, new Set([0, 1, 2]));
});

test('双车归位，接驳预算有限时公交与道路回包的先后不影响结果', async () => {
  const searchPolicy = { ...core.INITIAL_SEARCH_POLICY, maxSeedRouteQueries: 32 };
  const slowTransit = await plan([bike, car], allRoads, { searchPolicy, delay: r => r.mode === 'transit' });
  const slowRoads = await plan([bike, car], allRoads, { searchPolicy, delay: r => r.mode !== 'transit' });
  audited(slowTransit);
  audited(slowRoads);
  assert.deepEqual(slowRoads, slowTransit);
});

test('双车归位，取消后不再请求下一段', async () => {
  const port = new FixturePort();
  port.quotes = allRoads;
  let cancelled = false;
  let stoppedAt = -1;
  const read = port.routes.bind(port);
  port.routes = async request => {
    const result = await read(request);
    if (request.mode === 'cycling' && request.to.id === H.id) {
      cancelled = true;
      stoppedAt = port.calls.length;
    }
    return result;
  };
  await assert.rejects(core.planJourney(input([bike, car], E), port, {
    isCancelled: () => cancelled
  }), /规划已取消/);
  assert.ok(stoppedAt > 0);
  assert.equal(port.calls.length, stoppedAt);
});

test('双车归位，预算不足时明确截断，不把缺段路线当作完整方案', async () => {
  for (const options of [
    { searchPolicy: { ...core.INITIAL_SEARCH_POLICY, maxRouteQueries: 4 } },
    { queryBudget: { ...core.INITIAL_QUERY_BUDGET, routes: 4 } }
  ]) {
    const journey = await plan([bike, car], bikeFirst.roads, options);
    assert.equal(journey.result.truncated, true);
    assert.deepEqual(journey.result.plans, []);
    assert.deepEqual(journey.presentations, []);
  }
});
