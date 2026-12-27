// Synthetic data only. Compare already audited plans without any additional map calls.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const core = require('../dist/index.js');
const { O, D, Q, input, FixturePort, gatewayPort, road, transit, audited } = require('./fixtures.cjs');

async function carJourney(pending = false) {
  const trip = input([{ id: 'car', kind: 'car', currentPointId: O.id, goalPointId: O.id }], O);
  const port = new FixturePort();
  port.quotes = [transit(O, D, 900), transit(D, O, 900),
    road('drive', O, Q, 1000, 10000), road('drive', Q, O, 1000, 10000),
    road('walk', Q, D, 300, 300), road('walk', D, Q, 300, 300)];
  port.parkingNear = async (point, kind) => point.id === D.id && kind === 'car'
    ? [{ point: Q, source: 'destination', stationIds: [],
      permissions: [{ kind, confirmed: !pending, evidence: pending ? 'candidate' : 'provider-car' }] }] : [];
  return core.planJourney(trip, port);
}

async function bikeJourney() {
  return core.planJourney(input([input().vehicles[0]]), gatewayPort());
}

function decisionCards(journey, representatives, plans = journey.result.plans) {
  return core.addDecisionChoices({ plans, representatives }, journey.input, journey.result.comparisonTimeBasis);
}

test('B11 单车往返同屏补齐两种走法，原卡和去回取舍不变，能开始并核对归位', async () => {
  for (const [journey, expected] of [[await bikeJourney(), ['bikeRoad', 'bikeTransfer']],
    [await carJourney(), ['noMoveTransit', 'carRoad']]]) {
    audited(journey);
    const { plans, comparisonTimeBasis: basis } = journey.result;
    const initial = core.selectRepresentatives(plans, basis);
    const priorities = core.addRoundTripTradeoff({ plans, representatives: initial }, journey.input, basis);
    const kind = plan => core.decisionKind(plan, journey.input);
    assert.equal(priorities.some(plan => kind(plan) === expected[1]), false);
    const cards = decisionCards(journey, priorities);
    assert.equal(cards.length, priorities.length + 1);
    assert.deepEqual(cards.slice(0, priorities.length), priorities);
    assert.deepEqual(cards.map(kind).filter(Boolean), expected);
    assert.deepEqual(journey.result.representatives, cards);
    assert.deepEqual(journey.presentations.map(view => view.planId), cards.map(plan => plan.id));
    assert.ok(core.validSavedJourney(JSON.parse(JSON.stringify(journey))));
    assert.deepEqual(decisionCards(journey, cards), cards);
    assert.deepEqual(decisionCards(journey, [cards.at(-1)]).map(kind), expected.slice().reverse());
    for (const plan of cards) {
      let execution = core.beginJourney(journey, plan.id);
      while (!execution.done) execution = core.completeCurrentInstruction(execution);
      assert.ok(core.validJourneyExecution(execution));
      assert.deepEqual(execution.state.vehiclePointIds, plan.vehicleFinalPointIds);
    }
    if (expected[1] === 'carRoad') {
      const ref = core.directDriveReference(plans, cards, journey.input, basis);
      assert.equal(ref.planId, cards[1].id);
      assert.deepEqual(journey.presentations[1].directDrive, ref);
      assert.equal(ref.drivingSec, 2000);
      assert.equal(ref.roundTripSec, 2780); // Two 300 s walks and four pickup/parking events.
    } else {
      assert.equal(cards.at(-1).totals.travelSec, 1510); // Faster of two transfers at the same stop.
      assert.ok(cards.some(plan => !kind(plan))); // Existing earlier-arrival tradeoff remains.
    }
  }
});

test('B11 不挤掉已有三张，不补单独一类，不把提前送车、事后取车当成直接往返', async () => {
  const journey = await bikeJourney();
  const { plans } = journey.result;
  const kind = plan => core.decisionKind(plan, journey.input);
  const moves = plans.filter(p => p.totals.vehicleOperations === 2);
  assert.equal(moves.length, 2);
  assert.ok(moves.every(p => kind(p) === ''));
  const direct = plans.find(p => kind(p) === 'bikeRoad');
  const full = [direct, ...moves];
  assert.deepEqual(decisionCards(journey, full), full);
  assert.deepEqual(decisionCards(journey, [moves[0]], full), [moves[0]]);
  assert.deepEqual(decisionCards(journey, []), []);
  assert.deepEqual(decisionCards(journey, [moves[0]]).map(kind).sort(), ['', 'bikeRoad', 'bikeTransfer']);
});

test('B11 余程、双车、停车待确认、超长步行和不完整时间不进首轮对比', async () => {
  const pending = await carJourney(true);
  audited(pending);
  const blocked = pending.result.plans.find(p => p.status === 'needsParkingConfirmation');
  assert.ok(blocked);
  assert.equal(core.decisionKind(blocked, pending.input), '');
  assert.equal(decisionCards(pending, pending.result.representatives).length, 1);
  const journey = await bikeJourney();
  const { plans } = journey.result;
  const direct = plans.find(p => core.decisionKind(p, journey.input) === 'bikeRoad');
  const transfer = plans.find(core.directBikeRoundTrip);
  for (const trip of [input(), { ...journey.input, resuming: true }, { ...journey.input, startPhase: 'return' }]) {
    assert.equal(core.decisionKind(direct, trip), '');
    assert.deepEqual(decisionCards({ ...journey, input: trip }, [direct]), [direct]);
  }
  for (const change of [{ longestWalkM: 5000 }, { walkingM: 10000 }, { travelSec: null }]) {
    const invalid = { ...transfer, totals: { ...transfer.totals, ...change } };
    assert.equal(core.decisionKind(invalid, journey.input), '');
    assert.deepEqual(decisionCards(journey, [direct], [direct, invalid]), [direct]);
  }
  const wrongStop = structuredClone(transfer);
  wrongStop.actions.filter(a => a.kind === 'pickup')[1].at = Q;
  assert.equal(core.decisionKind(wrongStop, journey.input), '');
});
