// Synthetic routes only. Production planJourney and comparison helpers, no design-probe selector.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const core = require('../dist/index.js');
const { O, P, H, D, Q, C, G, E, pt, input, FixturePort, road, transit, audited } = require('./fixtures.cjs');

async function carJourney({ returnMin = 24, leave = false, walkM, pending, events, resuming, secondLot } = {}) {
  const trip = input([{ id: 'car', kind: 'car', currentPointId: O.id, goalPointId: leave ? O.id : H.id }]);
  const port = new FixturePort();
  port.quotes = [road('drive', O, H, 15 * 60, 4200), transit(O, D, 19 * 60), transit(D, O, returnMin * 60),
    transit(H, D, 20 * 60), transit(D, H, 20 * 60)];
  delete trip.returnDepartureSec;
  if (!events) {
    delete trip.pickupBufferSec;
    delete trip.parkBufferSec;
  }
  if (resuming) trip.resuming = true;
  if (walkM) {
    const lots = [{ point: Q, driveMin: 26 }];
    if (secondLot) lots.unshift({ point: pt('other-lot', 31.078), driveMin: 29 });
    for (const { point, driveMin } of lots) {
      port.quotes.push(road('drive', O, point, driveMin * 60, 10000), road('drive', point, H, 24 * 60, 7500),
        road('walk', point, D, 180, walkM), road('walk', D, point, 180, walkM));
    }
    port.parkingNear = async (p, kind) => p.id === D.id && kind === 'car' ? lots.map(({ point }) => ({
      point, source: 'destination', stationIds: [],
      permissions: [{ kind, confirmed: !pending, evidence: pending ? 'candidate' : 'provider-car' }]
    })) : [];
  }
  const journey = await core.planJourney(trip, port);
  audited(journey);
  return journey;
}

function minutes(journey) {
  return journey.presentations.map(({ roundTrip, comparedTimeSec }) => {
    assert.equal(roundTrip.outboundSec + roundTrip.returnSec, comparedTimeSec);
    return [roundTrip.outboundSec / 60, roundTrip.returnSec / 60, comparedTimeSec / 60];
  });
}

test('B22 汽车取停地点相同，办事前归位和办完取车都能补出，原卡仍在第一位', async () => {
  for (const [returnMin, expected] of [[24, [[35, 20, 55], [19, 39, 58]]], [18, [[19, 33, 52], [35, 20, 55]]]]) {
    const journey = await carJourney({ returnMin });
    const { plans, representatives, comparisonTimeBasis } = journey.result;
    assert.deepEqual(core.selectRepresentatives(plans, comparisonTimeBasis), [representatives[0]]);
    assert.deepEqual(minutes(journey), expected);
    for (const card of journey.presentations) {
      assert.equal(card.canStart, true);
      assert.ok(core.beginJourney(journey, card.planId).steps.length);
    }
    const highlights = journey.presentations.filter(p => p.roundTripDifference);
    assert.equal(highlights.length, 1);
    const other = journey.presentations.find(p => p !== highlights[0]);
    assert.deepEqual(highlights[0].roundTripDifference, { comparedPlanId: other.planId, outboundSec: -16 * 60,
      returnSec: (returnMin - 5) * 60, totalSec: (returnMin - 21) * 60 });
  }
  assert.deepEqual(minutes(await carJourney({ leave: true })), [[19, 20, 39]]);
});

// Pure selection tests vary seconds while retaining the production action ordering of each audited plan.
function timed(plan, id, out, back) {
  const copy = structuredClone(plan);
  copy.id = id;
  const remaining = [out, back];
  let phase = 0;
  for (const action of copy.actions) {
    if (action.kind === 'errand') phase = 1;
    if (action.kind === 'travel') {
      action.durationSec = remaining[phase];
      remaining[phase] = 0;
    }
  }
  copy.totals.travelSec = out + back;
  return copy;
}

function choose(trip, representatives, extra) {
  return core.addRoundTripTradeoff({ plans: [...representatives, ...extra], representatives }, trip, 'travelOnly').map(p => p.id);
}

test('B22 按秒含 300 和 600 边界，排除同向、同取停、单段不足、长步行和待确认', async () => {
  const { input: trip, result: { representatives: [a, b] } } = await carJourney();
  const edge = timed(b, 'edge', 1800, 2100); // -300 / +900, total +600
  assert.deepEqual(choose(trip, [a], [edge]), [a.id, edge.id]);
  assert.deepEqual(choose(trip, [], [edge]), []);
  for (const invalid of [
    timed(b, 'out-299', 1801, 2099), timed(b, 'back-299', 1800, 1499), timed(b, 'gap-601', 1800, 2101),
    timed(b, 'same-direction', 1800, 900), timed(a, 'same-events', 1800, 1500),
    { ...edge, totals: { ...edge.totals, walkingM: 10000 } }, { ...edge, totals: { ...edge.totals, longestWalkM: 5000 } },
    { ...edge, status: 'needsParkingConfirmation', parkingClaims: [{ vehicleId: 'car', kind: 'car', point: trip.personGoal }] }
  ]) assert.deepEqual(choose(trip, [a], [invalid]), [a.id], invalid.id);
  const pending = { ...a, status: 'needsParkingConfirmation', parkingClaims: [{ vehicleId: 'car', kind: 'car', point: trip.personGoal }] };
  assert.deepEqual(choose(trip, [pending], [edge]), [a.id]);
  assert.equal(core.roundTripTradeoff(pending, [edge], 'travelOnly', trip), undefined);
  assert.equal(core.roundTripTradeoff(edge, [pending], 'travelOnly', trip), undefined);
});

test('B22 对任一可出发卡达到门槛，还要比已显示的最短单程再少 300 秒', async () => {
  const { input: trip, result: { representatives: [a, b] } } = await carJourney();
  const first = timed(a, 'first', 2160, 780);
  const second = timed(a, 'second', 1740, 1620);
  const extra = timed(b, 'extra', 1020, 2580);
  assert.deepEqual(choose(trip, [first], [extra]), ['first']);
  assert.deepEqual(choose(trip, [first, second], [extra]), ['first', 'second', 'extra']);
  const marginal = timed(b, 'marginal', 1441, 1859);
  assert.deepEqual(choose(trip, [first], [marginal]), ['first', 'marginal']);
  assert.deepEqual(choose(trip, [first, second], [marginal]), ['first', 'second']);
});

test('B22 优先实际改善，再选往返更短者，平手按稳定 ID，满三张保持原顺序', async () => {
  const { input: trip, result: { representatives: [a, b] } } = await carJourney();
  const best = timed(b, 'best', 1500, 1600);
  const others = [timed(b, 'big-delay', 1800, 2100), timed(b, 'longer', 1500, 1800), timed(b, 'tie', 1500, 1600)];
  for (const options of [[...others, best], [best, ...others]]) {
    assert.deepEqual(choose(trip, [a], options), [a.id, 'best']);
  }
  const full = [a, timed(a, 'second', 2230, 1150), timed(a, 'third', 2150, 1200)];
  assert.deepEqual(choose(trip, full, [best]), full.map(p => p.id));
});

test('B22 未知时长保留已知侧，合计不符时不比较；纯返程只计实际剩余路段与取停', async () => {
  const { input: trip, result: { representatives: [a, b] } } = await carJourney();
  const bad = structuredClone(b);
  bad.totals.travelSec++;
  assert.deepEqual(core.roundTripTimes(bad, trip, 'travelOnly'), { outboundSec: null, returnSec: null });
  bad.totals.travelSec = null;
  bad.actions[0].durationSec = null;
  assert.deepEqual(core.roundTripTimes(bad, trip, 'travelOnly'), { outboundSec: null, returnSec: 39 * 60 });
  assert.deepEqual(choose(trip, [a], [bad]), [a.id]);
  const resumed = await carJourney({ walkM: 200, resuming: true });
  assert.deepEqual(minutes(resumed), [[35, 20, 55], [29, 27, 56]]);
  assert.ok(resumed.presentations.every(c => !c.roundTripDifference && !c.directDrive));
  assert.equal(resumed.result.directDrive, undefined);
  const port = new FixturePort();
  port.quotes = [road('drive', O, H, 600, 3000)];
  const returning = await core.planJourney({ ...input([{ id: 'car', kind: 'car', currentPointId: O.id, goalPointId: H.id }]),
    startPhase: 'return', resuming: true }, port);
  audited(returning);
  assert.deepEqual(returning.presentations[0].roundTrip, { outboundSec: null, returnSec: 690 });
});

test('B22 两个站旁停车点能补出电瓶车接驳，双车时保留原车往返和第一张卡', async () => {
  const second = pt('another-gate', 31.0095);
  for (const vehicles of [input().vehicles.slice(0, 1), input().vehicles]) {
    const port = new FixturePort();
    port.stationEntrances = [P, second];
    for (const [gate, out, back] of [[P, 1200, 600], [second, 600, 1320]]) {
      port.quotes.push(road('cycling', O, gate, 200, 1000), road('cycling', gate, H, 300, 2000),
        transit(gate, D, out), transit(D, gate, back));
    }
    const journey = await core.planJourney(input(vehicles), port);
    audited(journey);
    const { plans, representatives, comparisonTimeBasis } = journey.result;
    assert.deepEqual(core.selectRepresentatives(plans, comparisonTimeBasis), [representatives[0]]);
    assert.deepEqual(representatives.map(p => p.actions[2].at.id), [P.id, second.id]);
    assert.ok(representatives.every(core.directBikeRoundTrip));
    assert.deepEqual(journey.presentations.map(p => p.roundTrip), [
      { outboundSec: 1410, returnSec: 870 }, { outboundSec: 810, returnSec: 1590 }
    ]);
    assert.equal(journey.result.directDrive, undefined);
  }
});

test('B22 双车先骑后短途开车换地铁，纵使去程快 450 秒也不绕过原有实用性限制', async () => {
  const lot = pt('garage', 31.011);
  const port = new FixturePort();
  port.stationEntrances = [P];
  port.parkingNear = async p => p.id === P.id ? [{ point: lot, permissions: [
    { kind: 'car', confirmed: true, evidence: 'provider-car' }], stationIds: [], source: 'station' }] : [];
  port.quotes = [road('cycling', O, P, 200, 1200), road('cycling', P, H, 300, 1600),
    road('cycling', O, H, 350, 1800), road('drive', H, lot, 180, 1017), road('drive', lot, H, 180, 1577),
    transit(P, D, 1400), transit(D, P, 800), transit(lot, D, 680), transit(D, lot, 1350)];
  const trip = input();
  delete trip.pickupBufferSec;
  delete trip.parkBufferSec;
  const journey = await core.planJourney(trip, port);
  audited(journey);
  const { plans, representatives, directDrive } = journey.result;
  assert.equal(plans.length, 2);
  assert.equal(representatives.length, 1);
  assert.ok(core.directBikeRoundTrip(representatives[0]));
  const detour = plans.find(p => p.id !== representatives[0].id);
  assert.equal(core.roundTripTimes(detour, trip, 'travelOnly').outboundSec, 1070);
  assert.equal(directDrive, undefined);
});

test('B23 直驾入卡只标一次，未入卡保留只读参考，去回步行和取停分侧计入', async () => {
  const visible = await carJourney({ walkM: 200 });
  const hidden = await carJourney({ walkM: 300, secondLot: true });
  assert.deepEqual(hidden.result.plans.filter(p => p.totals.vehicleOperations === 4)
    .map(p => p.totals.travelSec / 60).sort(), [56, 59]);
  assert.deepEqual(minutes(visible), [[35, 20, 55], [29, 27, 56], [19, 39, 58]]);
  assert.equal(visible.presentations.filter(p => p.roundTripDifference).length, 1);
  assert.equal(visible.presentations[2].roundTripDifference.comparedPlanId, visible.presentations[0].planId);
  assert.equal(visible.presentations.filter(p => p.directDrive).length, 1);
  assert.equal(visible.result.directDrive.planId, visible.presentations[1].planId);
  assert.deepEqual(minutes(hidden), [[35, 20, 55], [19, 39, 58]]);
  assert.ok(hidden.presentations.every(p => !p.directDrive));
  assert.equal(hidden.result.directDrive.planId, undefined);
  for (const journey of [visible, hidden]) {
    const ref = journey.result.directDrive;
    assert.equal(ref.complete && ref.parkingConfirmed, true);
    assert.equal(ref.roundTripSec, 56 * 60);
    assert.equal(ref.drivingSec, 50 * 60);
  }
  const buffered = await carJourney({ walkM: 200, events: true });
  assert.deepEqual(minutes(buffered), [[36.5, 20, 56.5], [30.5, 28.5, 59], [19, 40.5, 59.5]]);
  assert.equal(buffered.result.directDrive.drivingSec, 50 * 60);
});

test('B23 待确认直驾只在原卡保留条件，隐藏时不冒充可用直驾，合格直驾优先', async () => {
  const journey = await carJourney({ walkM: 200, pending: true });
  const { plans, directDrive, comparisonTimeBasis } = journey.result;
  const pending = plans.find(p => p.id === directDrive.planId);
  const card = journey.presentations.find(p => p.planId === pending.id);
  assert.equal(card.canStart, false);
  assert.equal(card.directDrive.parkingConfirmed, false);
  assert.equal(card.roundTripDifference, undefined);
  assert.throws(() => core.beginJourney(journey, pending.id), /停车/);
  assert.equal(core.directDriveReference(plans, [], journey.input, comparisonTimeBasis), undefined);
  const ready = { ...pending, id: 'confirmed', status: 'ready', parkingClaims: [] };
  const ref = core.directDriveReference([...plans, ready], [pending], journey.input, comparisonTimeBasis);
  assert.equal(ref.parkingConfirmed, true);
  assert.equal(ref.planId, undefined);
});

test('B23 人车起终点不同，完整直驾计入四段必要步行；排除换车、缺段、终态不符与过长步行', async () => {
  const trip = input([{ id: 'car', kind: 'car', currentPointId: C.id, goalPointId: G.id }], E);
  const port = new FixturePort();
  port.parkingNear = async p => p.id === D.id ? [{ point: Q, permissions: [
    { kind: 'car', confirmed: true, evidence: 'provider-car' }], stationIds: [], source: 'destination' }] : [];
  port.quotes = [road('walk', O, C, 200, 160), road('drive', C, Q, 600, 3000), road('walk', Q, D, 100, 120),
    road('walk', D, Q, 100, 120), road('drive', Q, G, 500, 2000), road('walk', G, E, 300, 250)];
  const journey = await core.planJourney(trip, port);
  audited(journey);
  const { directDrive, representatives: [plan], comparisonTimeBasis } = journey.result;
  assert.deepEqual(directDrive, { planId: plan.id, roundTripSec: 1980, drivingSec: 1100, walkingM: 650,
    complete: true, parkingConfirmed: true });
  for (const mutate of [
    p => { p.actions[8].vehicleId = 'other'; },
    p => { p.actions[4].mode = 'transit'; },
    p => { p.actions.pop(); p.totals.travelSec -= 300; },
    p => { p.actions.unshift(...p.actions.slice(1, 4)); p.totals.travelSec += 600; },
    p => { p.personFinalPointId = G.id; },
    p => { p.vehicleFinalPointIds.car = H.id; },
    p => { p.totals.longestWalkM = 5000; },
    p => { p.actions[2].durationSec = null; }
  ]) {
    const invalid = structuredClone(plan);
    mutate(invalid);
    assert.equal(core.directDriveReference([invalid], [invalid], journey.input, comparisonTimeBasis), undefined);
  }
});
