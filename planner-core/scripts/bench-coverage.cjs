'use strict';

// Offline comparison of two already compiled planners. No credentials, device, network or timers.
// node planner-core/scripts/bench-coverage.cjs <baseline-dist> [candidate-dist] [--json] [--reverse]
// A round resolves all currently dispatched fake SDK requests. It is NOT a unit of real time.
// --reverse reverses just the delivery order inside each simulated round.
const assert = require('node:assert/strict');
const path = require('node:path');
const { isDeepStrictEqual } = require('node:util');
const { O, D, H, pt, input } = require('../tests/fixtures.cjs');
const reverse = process.argv.includes('--reverse');

const coord = p => ({ latitude: p.lat, longitude: p.lng });
const distance = (a, b) => Math.round(Math.hypot((a.lat - b.lat) * 111195, (a.lng - b.lng) * 95000));
const distinct = xs => [...new Set(xs)].sort();
const minus = (xs, ys) => xs.filter(x => !ys.includes(x));
const total = xs => xs.reduce((a, b) => a + b, 0);
const counted = xs => xs.reduce((r, k) => { r[k] = (r[k] ?? 0) + 1; return r; }, {});
const location = p => ({ place: { location: coord(p), type: 'station', name: p.name } });
const segment = (a, b, duration) => ({ departure: location(a), arrival: location(b),
  travelSummary: { duration, length: distance(a, b) } });

// Coordinates and all travel times are invented. Use real session caching, route normalizers,
// request throttling, candidate discovery and replay validation on both sides of the comparison.
function network({ kind, goal, density, alternatives, gap }) {
  const end = goal === 'same' ? O : H;
  const trip = input([{ id: 'vehicle', kind, currentPointId: O.id, goalPointId: end.id }], end);
  const anchors = end === O ? [O, D] : [O, D, end];
  trip.points = anchors;
  delete trip.pickupBufferSec;
  delete trip.parkBufferSec;
  delete trip.returnDepartureSec;
  const stops = anchors.flatMap((p, k) => Array.from({ length: density }, (_, i) =>
    ({ ...pt('S' + k + i, p.lat), lng: p.lng + 0.012 + i * 0.005 })));
  const lots = new Map([...stops, D].map(p => [p.id, Array.from({ length: p === D ? 3 : 2 },
    (_, i) => ({ ...pt('停车场' + p.id + i, p.lat + 0.001 * (i + 1)), lng: p.lng }))]));
  const points = [...anchors, ...stops, ...[...lots.values()].flat()];
  const find = c => {
    const p = points.find(x => x.lat === c.latitude && x.lng === c.longitude);
    if (!p) throw new Error('Unknown synthetic endpoint');
    return p;
  };
  const closest = p => stops.slice().sort((a, b) => distance(a, p) - distance(b, p))[0];
  const queue = [], calls = [], errors = [];
  let peak = 0;
  function respond(api, build) {
    // The adapter intentionally catches provider errors. Preserve a fixture error for the runner.
    let response;
    try { response = build(); } catch (error) { errors.push(error); throw error; }
    calls.push(api);
    peak = Math.max(peak, queue.length + 1);
    return new Promise(resolve => queue.push(() => resolve(response)));
  }
  function road(p, api, speed) {
    return respond(api, () => {
      const a = find(p.origins[0]), b = find(p.destination);
      if (gap === 'noDirectReturn' && a === D && ((api === 'cycling' && b === end) ||
        (api === 'walk' && lots.get(D.id).includes(b)))) return { routes: [] };
      const duration = Math.ceil(distance(a, b) / speed) + (api === 'drive' ? 200 : 0);
      return { routes: Array.from({ length: api === 'drive' ? alternatives : 1 }, (_, i) => ({
        steps: [{ startLocation: coord(a), endLocation: coord(b), duration: duration + 51 * i,
          distance: distance(a, b) }]
      })) };
    });
  }
  const sdk = {
    getWalkingRoutes: p => road(p, 'walk', 1.4),
    getCyclingRoutes: p => road(p, 'cycling', 4),
    getDrivingRoutes: p => road(p, 'drive', 10),
    nearbySearch: p => respond('nearby', () => {
      const a = find(p.location);
      const found = p.query === '停车场' ? (lots.get(a.id) ?? []) :
        stops.filter(s => distance(s, a) <= p.radius && Number(s.id.at(-1)) % 2 === (p.query === '地铁站' ? 0 : 1));
      return { sites: found.map(s => ({ siteId: s.id, name: s.name, location: coord(s) })) };
    }),
    getTransitRoutes: p => respond('transit', () => {
      const a = find(p.origin), b = find(p.destination), s = closest(a), t = closest(b);
      if (s === t || gap === 'noTransit' || (gap === 'noFirstStation' && a !== O && s === stops[0])) {
        return { routes: [] };
      }
      const enter = Math.ceil(distance(a, s) / 1.4), exit = Math.ceil(distance(t, b) / 1.4);
      return { routes: Array.from({ length: alternatives }, (_, i) => {
        const ride = 600 + 237 * i + 60 * p.preference;
        return { id: [a.id, b.id, p.preference, i].join('-'),
          busSortInfo: { totalCost: enter + ride + exit, walkLength: distance(a, s) + distance(t, b), transferNum: 0 },
          sections: [
            { type: 'pedestrian', pedestrianSection: segment(a, s, enter) },
            { type: 'transit', transitSection: { ...segment(s, t, ride),
              transport: { name: '模拟线', mode: 'subway', headsign: t.name } } },
            { type: 'pedestrian', pedestrianSection: segment(t, b, exit) }
          ] };
      }) };
    })
  };
  return { trip, queue, calls, errors, sdk, peak: () => peak };
}

// A structural path ignores provider preference, quote order and departure time. Report best
// practical time and walking separately. A partial driving reference never counts as a car route.
function classify(plan) {
  const legs = plan.actions.filter(a => a.kind === 'travel');
  const modes = legs.map(a => a.mode).join('-');
  const moves = legs.filter(a => a.mode === 'drive' || a.mode === 'ebike');
  const split = plan.actions.findIndex(a => a.kind === 'errand');
  const transit = a => a.kind === 'travel' && a.mode === 'transit';
  const roundTripTransit = plan.actions.slice(0, split).some(transit) && plan.actions.slice(split + 1).some(transit);
  if (!moves.length) return roundTripTransit ? 'stayTransit' : modes.includes('transit') ? 'mixed' : 'walk';
  if (modes === 'drive-walk-walk-drive') return 'drive';
  if (modes === 'ebike-ebike') return 'ride';
  if (moves.length === 1) return plan.actions.indexOf(moves[0]) < split ? 'sendFirst' : 'fetchAfter';
  return roundTripTransit && moves.length === 2 && moves[0].quote.to.id === moves[1].quote.from.id &&
    plan.actions.indexOf(moves[0]) < split && plan.actions.indexOf(moves[1]) > split ? 'transfer' : 'other';
}
function signature(plan) {
  return plan.actions.filter(a => a.kind === 'travel' || a.kind === 'errand')
    .map(a => a.kind === 'errand' ? '*' : [a.mode, a.quote.from.id, a.quote.to.id].join(':')).join('/');
}
function cards(core, j) {
  assert.deepEqual(j.audit.rejected, []);
  const usable = j.presentations.filter(c => c.canStart);
  return usable.map(c => {
    const execution = core.beginJourney(j, c.planId);
    assert.ok(core.validJourneyExecution(execution));
    return { kind: classify(execution.plan), path: signature(execution.plan), plan: execution.plan };
  });
}

async function measure(core, config, reverseDelivery = reverse) {
  const net = network(config);
  let round = 0, deferred;
  const events = [];
  // Capture only in callbacks. Run assertions afterwards so the planner cannot swallow failures.
  const capture = name => j => { events.push({ name, round, sdkCalls: net.calls.length, snapshot: structuredClone(j) }); };
  async function settle(promise) {
    let done = false;
    promise.then(() => { done = true; }, () => { done = true; });
    while (!done) {
      await new Promise(setImmediate);
      assert.equal(net.errors.length, 0, net.errors[0]?.message);
      if (!net.queue.length) { assert.ok(done, 'simulation stalled without requests'); break; }
      assert.ok(++round < 500, 'excessive waiting rounds');
      const pending = net.queue.splice(0);
      if (reverseDelivery) pending.reverse();
      pending.forEach(send => send());
    }
    return promise;
  }
  const port = new core.HuaweiJourneyDataPort(net.sdk, () => 1999999990);
  const j = await settle(core.planJourney(net.trip, port, {
    onFirstReady: capture('first'), onComparisonReady: capture('comparison'),
    deferDrivingReference: lookup => { deferred = lookup; }
  }));
  const main = round;
  assert.equal(j.queries.providerCalls, net.calls.length);
  assert.ok(j.result.routeQueries <= 160 && j.queries.routes <= 180);
  assert.ok(j.queries.stations + j.queries.parking <= 110);
  const previews = events.map(e => ({ name: e.name, round: e.round, sdkCalls: e.sdkCalls,
    choices: cards(core, e.snapshot) }));
  assert.ok(previews.every(e => e.choices.length > 0));
  assert.equal(distinct(previews.map(e => e.name)).length, previews.length, 'duplicate preview');
  const shown = cards(core, j);
  const first = previews.find(e => e.name === 'first');
  const comparison = previews.find(e => e.name === 'comparison');
  const ready = j.result.plans.filter(p => p.status === 'ready');
  for (const p of j.result.plans) {
    assert.equal(p.personFinalPointId, net.trip.personGoal.id);
    assert.equal(p.vehicleFinalPointIds.vehicle, net.trip.vehicles[0].goalPointId);
    assert.ok(core.auditJourney(j.input, j.candidates, p).passed);
  }
  // For a car that must move the in-place alternative is impossible. The secondary
  // pairing in that control group compares two ways to move the car instead.
  const expected = config.kind === 'ebike' ? ['ride', 'transfer'] :
    ['drive', config.goal === 'same' ? 'stayTransit' : 'transfer'];
  const paired = choices => expected.every(k => choices.some(c => c.kind === k));
  const practical = ready.filter(p => !core.excessiveWalking(p));
  const best = key => practical.length ? Math.min(...practical.map(p => p.totals[key])) : null;
  const byKind = counted(ready.map(classify));
  const stops = family => distinct(practical.filter(p => classify(p) === family).map(p =>
    p.actions.find(a => a.kind === 'park').at.id));
  if (deferred) await settle(deferred());
  assert.ok(net.peak() <= 4);
  assert.equal(port.requestCount, net.calls.length);
  return {
    firstCallback: first?.round ?? null, comparisonCallback: comparison?.round ?? null,
    callsAtFirst: first?.sdkCalls ?? null, callsAtComparison: comparison?.sdkCalls ?? null,
    firstUsable: first?.round ?? (shown.length ? main : null),
    paired: previews.find(e => paired(e.choices))?.round ?? (paired(shown) ? main : null),
    main, full: round, logical: j.result.routeQueries, sessionRoutes: j.queries.routes,
    sdkMain: j.queries.providerCalls, sdkFull: net.calls.length, byApi: counted(net.calls), peak: net.peak(),
    expansions: j.result.expansions, all: j.result.plans.length, ready: ready.length, byKind,
    practicalByKind: counted(practical.map(classify)),
    transfers: stops('transfer'), directLots: stops('drive'), truncated: j.result.truncated,
    firstKinds: first?.choices.map(c => c.kind) ?? [], comparisonKinds: comparison?.choices.map(c => c.kind) ?? [],
    finalKinds: shown.map(c => c.kind), firstPreserved: !first || !comparison ||
      first.choices.every(c => comparison.choices.some(d => isDeepStrictEqual(d.plan, c.plan))),
    time: best('travelSec'), walk: best('walkingM'), paths: distinct(ready.map(signature)),
    practicalPaths: distinct(practical.map(signature)), visiblePaths: shown.map(c => c.path)
  };
}

function compare(before, after) {
  const worse = key => before[key] !== null && (after[key] === null || before[key] < after[key]);
  return {
    lostFamilies: minus(Object.keys(before.byKind), Object.keys(after.byKind)),
    lostPracticalFamilies: minus(Object.keys(before.practicalByKind), Object.keys(after.practicalByKind)),
    lostStops: minus(before.transfers, after.transfers), lostLots: minus(before.directLots, after.directLots),
    lostPaths: minus(before.paths, after.paths), lostPractical: minus(before.practicalPaths, after.paths),
    lostShownFromSearch: minus(before.visiblePaths, after.paths),
    slowerBest: worse('time'), moreWalking: worse('walk'), laterFirst: worse('firstUsable'), laterPair: worse('paired')
  };
}

function aggregate(rows) {
  const count = f => rows.filter(f).length;
  const keys = ['firstCallback', 'comparisonCallback', 'firstUsable', 'paired', 'main', 'full',
    'expansions', 'logical', 'sessionRoutes', 'sdkMain', 'sdkFull'];
  const stats = side => {
    const family = counted(rows.flatMap(r => Object.keys(r[side].byKind)));
    const practicalFamily = counted(rows.flatMap(r => Object.keys(r[side].practicalByKind)));
    const metrics = Object.fromEntries(keys.map(k => {
      const values = rows.map(row => row[side][k]).filter(x => x !== null);
      return [k, { cases: values.length, sum: total(values) }];
    }));
    return { family, practicalFamily, ...metrics };
  };
  return { cases: rows.length, before: stats('before'), after: stats('after'),
    fewerRounds: count(r => r.before.main > r.after.main), moreRounds: count(r => r.before.main < r.after.main),
    moreCalls: count(r => r.before.sdkFull < r.after.sdkFull), lostSelection: count(r => !r.after.firstPreserved),
    ...Object.fromEntries(Object.keys(rows[0].delta).map(k =>
      [k, count(r => Array.isArray(r.delta[k]) ? r.delta[k].length : r.delta[k])])) };
}

async function run() {
  const [baseline, candidate] = process.argv.slice(2).filter(s => s !== '--json' && s !== '--reverse');
  assert.ok(baseline, 'Supply the baseline compiled dist directory. See the usage comment.');
  const original = require(path.resolve(baseline));
  const updated = require(candidate ? path.resolve(candidate) : '../dist');
  const rows = [], summaries = {};
  for (const [kind, goal] of [['ebike', 'away'], ['car', 'same'], ['car', 'away']]) {
    const start = rows.length;
    for (const density of [4, 1]) for (const alternatives of [1, 3]) {
      for (const gap of ['none', 'noDirectReturn', 'noTransit', 'noFirstStation']) {
        const config = { kind, goal, density, alternatives, gap };
        const before = await measure(original, config), after = await measure(updated, config);
        rows.push({ config, before, after, delta: compare(before, after) });
      }
    }
    summaries[kind + '-' + goal] = aggregate(rows.slice(start));
  }
  summaries.total = aggregate(rows);
  if (process.argv.includes('--json')) console.log(JSON.stringify({ unit: 'simulated SDK rounds', reverse, summaries, rows }));
  else {
    console.log('Synthetic SDK rounds only. Pair = ride/transfer, stayTransit/drive, or drive/transfer for car-away.');
    console.table(Object.entries(summaries).map(([group, s]) => ({ group, cases: s.cases,
      first: s.after.firstCallback.cases, compare: s.after.comparisonCallback.cases,
      paired: s.before.paired.cases + ' -> ' + s.after.paired.cases,
      mainRounds: s.before.main.sum + ' -> ' + s.after.main.sum,
      fullCalls: s.before.sdkFull.sum + ' -> ' + s.after.sdkFull.sum, faster: s.fewerRounds,
      slower: s.moreRounds, lostStops: s.lostStops, lostShown: s.lostShownFromSearch,
      slowerBest: s.slowerBest, moreWalking: s.moreWalking })));
    console.log('Cases with practical choices, excluding plans above the walking limits:');
    const kinds = ['ride', 'transfer', 'sendFirst', 'fetchAfter', 'stayTransit', 'drive'];
    console.table(Object.entries(summaries).map(([group, s]) => ({ group, ...Object.fromEntries(kinds.map(k =>
      [k, (s.before.practicalFamily[k] ?? 0) + ' -> ' + (s.after.practicalFamily[k] ?? 0)])) })));
    console.log('For individual path differences, per-stage counts and longer walks use --json.');
  }
}
module.exports = { measure };
if (require.main === module) run().catch(error => { console.error(error); process.exitCode = 1; });
