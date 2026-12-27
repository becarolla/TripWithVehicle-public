// JSON round trips over synthetic map inputs. No device, saved user data or network.
const test = require('node:test');
const assert = require('node:assert/strict');
const core = require('../dist');
const {road, transit, audited, input, O, D, H, Q, FixturePort} = require('./fixtures.cjs');

const json = value => JSON.parse(JSON.stringify(value));
const drivingCard = journey => journey.presentations.find(card => card.directDrive);
const differenceCard = journey => journey.presentations.find(card => card.roundTripDifference);

async function comparison(confirmed = true) {
  const trip = input([{id: 'car', kind: 'car', currentPointId: O.id, goalPointId: H.id}]);
  delete trip.pickupBufferSec;
  delete trip.parkBufferSec;
  const port = new FixturePort();
  port.quotes = [road('drive', O, H, 900, 4200), transit(O, D, 1140), transit(D, O, 1440),
    transit(H, D, 1200), transit(D, H, 1200), road('drive', O, Q, 1560, 10000),
    road('drive', Q, H, 1440, 7500), road('walk', Q, D, 180, 200), road('walk', D, Q, 180, 200)];
  port.parkingNear = async (point, kind) => point.id === D.id && kind === 'car' ? [{
    point: Q, source: 'destination', stationIds: [],
    permissions: [{kind: 'car', confirmed, evidence: confirmed ? 'provider-car' : 'candidate'}]
  }] : [];
  const journey = json(await core.planJourney(trip, port));
  audited(journey);
  assert.ok(drivingCard(journey));
  assert.ok(core.validSavedJourney(journey));
  return journey;
}

function rejectChanges(saved, mutations) {
  for (const mutate of mutations) {
    const broken = json(saved);
    mutate(broken);
    assert.equal(core.validSavedJourney(broken), false, mutate.toString());
  }
}

test('新版比较按原始动作核对去回时间与差异，缺失、错位或伪造均拒绝', async () => {
  const saved = await comparison();
  assert.ok(differenceCard(saved));
  assert.deepEqual(drivingCard(saved).roundTrip, {outboundSec: 1740, returnSec: 1620});
  rejectChanges(saved, [
    j => delete j.presentations[0].roundTrip,
    j => j.presentations.forEach(card => { delete card.roundTrip; }),
    j => j.presentations[0].roundTrip = null,
    j => j.presentations[0].roundTrip = {outboundSec: null, returnSec: null},
    j => j.presentations[0].roundTrip.returnSec = String(j.presentations[0].roundTrip.returnSec),
    j => { const time = drivingCard(j).roundTrip; time.outboundSec++; time.returnSec--; },
    j => delete differenceCard(j).roundTripDifference,
    j => differenceCard(j).roundTripDifference.comparedPlanId = differenceCard(j).planId,
    j => differenceCard(j).roundTripDifference.outboundSec++,
    j => differenceCard(j).roundTripDifference.returnSec++,
    j => differenceCard(j).roundTripDifference.totalSec++,
    j => { delete j.choiceVersion; differenceCard(j).roundTripDifference.totalSec++; }
  ]);
});

test('两段时长确实未知的新版卡仍有效，不能擅自补零或丢掉整个字段', async () => {
  const trip = input([{id: 'bike', kind: 'ebike', currentPointId: O.id, goalPointId: H.id}]);
  const port = new FixturePort();
  port.quotes = [road('cycling', O, D, null, 2400), road('cycling', D, H, null, 3500)];
  const saved = json(await core.planJourney(trip, port));
  assert.deepEqual(saved.presentations[0].roundTrip, {outboundSec: null, returnSec: null});
  assert.ok(core.validSavedJourney(saved));
  rejectChanges(saved, [
    j => j.presentations[0].roundTrip.returnSec = 0,
    j => delete j.presentations[0].roundTrip
  ]);
});

test('直驾摘要和卡片须各自符合保留的直驾方案，同时篡改两处也无法通过', async () => {
  const saved = await comparison();
  assert.equal(saved.result.directDrive.drivingSec, 3000);
  assert.equal(saved.result.directDrive.roundTripSec, 3360);
  rejectChanges(saved, [
    j => delete j.result.directDrive,
    j => delete drivingCard(j).directDrive,
    j => { delete j.result.directDrive; delete drivingCard(j).directDrive; },
    j => drivingCard(j).directDrive.roundTripSec++,
    j => { j.result.directDrive.drivingSec++; drivingCard(j).directDrive.drivingSec++; },
    j => { j.result.directDrive.walkingM = 0; drivingCard(j).directDrive.walkingM = 0; },
    j => {
      j.result.directDrive.planId = j.presentations.find(card => !card.directDrive).planId;
      j.presentations = core.presentJourneys(j.result, j.input);
    }
  ]);
  const pending = await comparison(false);
  assert.equal(drivingCard(pending).canStart, false);
  rejectChanges(pending, [
    j => { j.result.directDrive.parkingConfirmed = true; drivingCard(j).directDrive.parkingConfirmed = true; }
  ]);
});

test('缺少原方案的直驾和纯驾驶参考不能落盘，保留卡片照常开始和恢复', async () => {
  const saved = await comparison();
  const {result} = saved;
  const keep = plan => plan.id !== result.directDrive.planId;
  result.representatives = result.representatives.filter(keep);
  result.plans = result.plans.filter(keep);
  delete result.directDrive.planId;
  saved.presentations = core.presentJourneys(result, saved.input);
  const execution = core.beginJourney(saved, saved.presentations[0].planId);
  assert.equal(core.validSavedJourney(saved), false);
  result.directDrive = {roundTripSec: 2640, drivingSec: 2640, walkingM: 0, complete: false, parkingConfirmed: false};
  assert.equal(core.validSavedJourney(saved), false);
  delete result.directDrive;
  assert.ok(core.validSavedJourney(json(saved)));
  assert.ok(core.validJourneyExecution(json(execution)));
});

test('1.0.15/16 整批旧卡缺比较字段时可离线恢复，新版不能退回旧卡校验', async () => {
  const legacy = await comparison();
  const {result} = legacy;
  legacy.choiceVersion = 2;
  result.representatives = core.selectRepresentatives(result.plans, result.comparisonTimeBasis);
  result.plans = result.plans.filter(p => result.representatives.some(rep => rep.id === p.id));
  delete result.directDrive;
  legacy.presentations = core.presentJourneys(result).map(({roundTrip, roundTripDifference, directDrive, ...base}) => base);
  legacy.presentations[0].reasons = ['旧版说明'];
  const before = json(legacy);
  assert.ok(core.validSavedJourney(legacy));
  const restored = core.refreshJourneyChoices(legacy);
  assert.deepEqual(json(legacy), before);
  assert.ok(restored.presentations.every(card => card.roundTrip));
  assert.ok(drivingCard(restored));
  assert.ok(core.validSavedJourney(json(restored)));
  rejectChanges(legacy, [
    j => j.choiceVersion = 3,
    j => j.choiceVersion = '2',
    j => j.presentations[0].roundTrip = {outboundSec: 1, returnSec: 2},
    j => j.presentations[0].roundTripDifference = {comparedPlanId: 'fake'},
    j => j.presentations[0].directDrive = restored.result.directDrive,
    j => j.result.directDrive = restored.result.directDrive
  ]);
  delete legacy.choiceVersion;
  assert.ok(core.validSavedJourney(legacy));
});

test('旧版人车都已归位的余程可恢复，原卡以自身为对照但不能再次开始', async () => {
  const trip = input([{id: 'car', kind: 'car', currentPointId: H.id, goalPointId: H.id}]);
  Object.assign(trip, {origin: H, startPhase: 'return', resuming: true});
  const saved = json(await core.planJourney(trip, new FixturePort()));
  saved.choiceVersion = 2;
  const [card] = saved.presentations;
  assert.deepEqual(card.steps, []);
  delete card.roundTrip;
  card.referencePlanId = card.planId;
  card.difference = {timeSec: 0, walkingM: 0, transfers: 0, vehicleOperations: 0};
  assert.ok(core.validSavedJourney(saved));
  const restored = core.refreshJourneyChoices(saved);
  assert.equal(restored.presentations[0].canStart, false);
  assert.deepEqual(restored.presentations[0].roundTrip, {outboundSec: null, returnSec: 0});
  assert.ok(core.validSavedJourney(json(restored)));
});
