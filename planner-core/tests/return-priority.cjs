// Invented route quotes only. Four successful station seeds must not hide a
// useful return, and an early fan-out must not starve the fourth station.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const core = require('../dist');
const { O, H, D, pt, boarding, input, road, transit, FixturePort, audited, hasMove } = require('./fixtures.cjs');

function network(kind, end, withLots = true) {
  const trip = input([{ id: 'unit', kind, currentPointId: O.id, goalPointId: end.id }], end);
  delete trip.returnDepartureSec;
  delete trip.parkBufferSec;
  delete trip.pickupBufferSec;
  const port = new FixturePort();
  const stations = Array.from({ length: 4 }, (_, i) => pt('S' + i, 31.003 + i * 0.004));
  if (kind === 'ebike') stations[0] = boarding;
  const lots = withLots && kind === 'car'
    ? Array.from({ length: 3 }, (_, i) => pt('停车场' + i, 31.079 - i * 0.001)) : [];
  trip.points.push(...stations, ...lots);
  const offer = point => ({ point, source: 'station', stationIds: [],
    permissions: [{ kind: 'car', confirmed: true, evidence: 'provider-car' }] });
  port.stationsNear = async () => stations.map(point => ({
    id: point.id, point, mode: 'subway', entrances: [], source: 'nearby'
  }));
  port.parkingNear = async point => point.id === D.id ? lots.map(offer) :
    stations.some(s => s.id === point.id) ? [offer(point)] : [];
  for (const lot of lots) port.quotes.push(road('drive', O, lot, 1260, 6800),
    road('walk', lot, D, 270, 270), road('walk', D, lot, 280, 280), road('drive', lot, end, 1350, 7300));
  if (kind === 'ebike') port.quotes.push(road('cycling', O, D, 2600, 9000), road('cycling', D, end, 2700, 9500));
  return { trip, port, stations };
}

function fourTransfers(kind, end) {
  const { trip, port, stations } = network(kind, end);
  const mode = kind === 'ebike' ? 'cycling' : 'drive';
  for (const stop of stations) port.quotes.push(road(mode, O, stop, 450, 2500), transit(stop, D, 1050),
    transit(D, stop, 1060), road(mode, stop, end, 470, 2500));
  if (end === H) port.quotes.push(road(mode, O, H, 310, 1750));
  return { trip, port };
}

async function bestReady(trip, port) {
  const j = await core.planJourney(trip, port);
  audited(j);
  assert.ok(j.result.routeQueries <= core.INITIAL_SEARCH_POLICY.maxRouteQueries);
  assert.equal(j.result.seedCoverage.length, 4);
  const card = j.presentations.find(c => c.canStart);
  assert.ok(card);
  let run = core.beginJourney(j, card.planId);
  while (!run.done) run = core.completeCurrentInstruction(run);
  assert.ok(core.validJourneyExecution(run));
  assert.equal(run.state.vehiclePointIds.unit, trip.vehicles[0].goalPointId);
  assert.equal(run.state.personPointId, trip.personGoal.id);
  return { best: run.plan, coverage: j.result.seedCoverage };
}

test('B11 四站都能接驳时，去程稍晚的班次仍有机会接上更快的返程', async () => {
  for (const [kind, end] of [['car', O], ['car', H], ['ebike', H]]) {
    const { trip, port } = fourTransfers(kind, end);
    port.quotes.push(transit(O, D, 850, 920, 'early'), transit(O, D, 1010, 110, 'later'), transit(D, O, 1780, 320));
    if (end === H) port.quotes.push(transit(H, D, 1100), transit(D, H, 1100), transit(H, O, 620));
    const read = port.routes.bind(port);
    port.routes = async request => {
      const routes = await read(request);
      const express = request.mode === 'transit' && request.from.id === D.id && request.to.id === O.id &&
        request.departureTimeSec === trip.outboundDepartureSec + 1010;
      return express ? routes.map(q => ({ ...q, durationSec: 570 })) : routes;
    };
    const { best, coverage } = await bestReady(trip, port);
    assert.ok(coverage.every(s => s.completePlans > 0));
    const rideHome = end === O ? 0 : kind === 'ebike' ? 186 : 310;
    assert.equal(best.totals.travelSec, 1010 + 570 + rideHome);
    assert.deepEqual(best.actions.filter(a => a.mode === 'transit').map(a => a.durationSec), [1010, 570]);
  }
});

test('B11 四站与直驾都已算通，仍能经终点换乘、回取原车再归位', async () => {
  const { trip, port } = fourTransfers('car', H);
  port.quotes.push(transit(O, D, 850), transit(D, O, 3300, 1200), transit(H, D, 3550),
    transit(D, H, 600), transit(H, O, 640));
  const { best, coverage } = await bestReady(trip, port);
  assert.ok(coverage.every(s => s.completePlans > 0));
  assert.ok(hasMove(best, D, H, 'transit') && hasMove(best, H, O, 'transit') && hasMove(best, O, H, 'drive'));
  assert.equal(best.totals.travelSec, 850 + 600 + 640 + 310);
});

test('B11 车场和公交各有多组备选时，最后一站可以是最快或唯一能取车的走法', async () => {
  for (const end of [O, H]) for (const lastOnly of [false, true]) {
    const { trip, port, stations } = network('car', end, false);
    for (const [i, stop] of stations.entries()) for (const alt of [0, 1, 2]) {
      const drive = (a, b) => {
        const quote = road('drive', a, b, 450 + alt * 51, 2500);
        return { ...quote, id: quote.id + '/' + alt };
      };
      const line = (a, b) => transit(a, b, (i === 3 ? 600 : 1800) + alt * 237, 100, String(alt));
      port.quotes.push(drive(O, stop), line(stop, D), drive(stop, end));
      if (!lastOnly || i === 3) port.quotes.push(line(D, stop));
    }
    const read = port.routes.bind(port);
    port.routes = async request => {
      const routes = await read(request);
      return request.transitPreference === 'subway'
        ? routes.map(q => ({ ...q, id: q.id + '/metro', durationSec: q.durationSec + 60 })) : routes;
    };
    const { best, coverage } = await bestReady(trip, port);
    assert.ok(coverage.some(s => s.parkingPointId === stations[3].id && s.completePlans > 0));
    assert.equal(coverage.filter(s => s.completePlans > 0).length, lastOnly ? 1 : 4);
    assert.ok(hasMove(best, O, stations[3], 'drive') && hasMove(best, stations[3], end, 'drive'));
    assert.equal(best.totals.travelSec, 2100);
  }
});
