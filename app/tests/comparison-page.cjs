// node app/tests/comparison-page.cjs after building planner-core/dist.
// Run the production page callbacks and formatters over synthetic routes.
// ArkUI layout, font scaling and spoken output still need a device.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.TYPESCRIPT_PATH || require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
const core = require('../../planner-core/dist');
const { scenario } = require('../../research/car-decision.cjs');
const { pt, road, audited } = require('../../planner-core/tests/fixtures.cjs');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8').replace(/\r\n/g, '\n');
const pageSource = source('pages/JourneyPlanPage');
const calls = [], events = [], navigation = [];
let listener, latest;
const service = {
  active: async () => null, needsConfirmation: async () => false, displayLabels: async () => new Map(),
  subscribePlanning: fn => { listener = fn; return () => { listener = undefined; }; },
  planningState: () => latest, start: async (id, saved) => calls.push({ id, saved })
};
const modules = {
  '@trip/planner-core': core,
  '@kit.ArkUI': { router: { pushUrl: async target => navigation.push(target.url) } },
  JourneyServiceV2: { journeyServiceV2: service, roadsideStops: () => [] },
  PilotMetrics: { pilotMetrics: { record: (...args) => events.push(args) }, planMode: () => 'other' },
  PilotDiagnostic: { pilotDiagnostic: { summary: () => '', capture() {} } },
  PilotPlanning: { markVisible() {} },
  RecoveryService: { recovery: { guard: async () => {} } },
  TripService: { tripService: { getActiveTrip: async () => ({ ok: true, data: null }), loadProfile: async () => ({ ok: false }) } },
  PageAccess: { verifyPage: async () => {} }
};
function compile(name, input = source(name)) {
  const result = ts.transpileModule(input, { fileName: name + '.ts', reportDiagnostics: true,
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS } });
  assert.deepEqual(result.diagnostics.map(d => d.messageText), [], name);
  const mod = new Module(name);
  mod.require = request => {
    const dependency = modules[request] || modules[path.basename(request)];
    assert.ok(dependency, 'Unexpected import ' + request);
    return dependency;
  };
  mod._compile(result.outputText, name + '.ets');
  return mod.exports;
}
for (const name of ['PlaceNames', 'Format', 'JourneyText', 'DestinationStages']) modules[name] = compile('components/' + name);
const Page = compile('pages/JourneyPlanPage', 'class Scroller { scrollTo() {} }\n' + pageSource
  .replace(/^  @Builder\n[\s\S]*?^  }\n/gm, '').replace(/^  build\(\) \{[\s\S]*?^  }\n/gm, '')
  .replace('@Entry\n@Component\nstruct ', 'export default class ').replace(/@State /g, '')).default;
const page = () => Object.assign(new Page(), { targetTrip: 'current', runId: 5 });
const state = (saved, phase = 'complete') => ({ saved, phase, runId: 5, tripId: 'current', error: '' });

async function example(walking = 0) {
  const { trip, port } = scenario(24, false);
  const { origin, errand, personGoal } = trip;
  if (walking) {
    const lot = { ...pt('client-lot', errand.lat - 0.001), name: '客户旁停车场' };
    port.quotes.push(road('drive', origin, lot, 1560, 10000), road('drive', lot, personGoal, 1440, 7500),
      road('walk', lot, errand, 180, walking), road('walk', errand, lot, 180, walking));
    port.parkingNear = async (place, kind) => place.id === errand.id && kind === 'car' ? [{
      point: lot, source: 'destination', stationIds: [], permissions: [{ kind, confirmed: true, evidence: 'provider-car' }]
    }] : [];
  }
  port.quotes.push(road('drive', origin, errand, 1380, 9800), road('drive', errand, personGoal, 1260, 7400));
  const journey = await core.planJourney(trip, port);
  audited(journey);
  return { tripId: 'current', calculationId: 'current-5', journey };
}

function checkTimes(original) {
  const saved = structuredClone(original);
  const p = page();
  p.present(saved);
  assert.deepEqual(p.cards.map(c => [c.time, c.outboundTime, c.returnTime]), [
    ['约55分钟', '去程约35分钟', '回程约20分钟'], ['约58分钟', '去程约19分钟', '回程约39分钟']
  ]);
  const spoken = p.cardSpeech(p.cards[1], false);
  assert.match(spoken, /第2条方案.*去程约19分钟，回程约39分钟.*比第1条方案，去程少16分钟，回程多19分钟，往返多3分钟/);
  assert.match(spoken, /返程取汽车.*公司/);
  assert.equal(p.cards.filter(c => c.roundTripDifference).length, 1);
  assert.equal(p.cards[1].tradeoff, '');
  const [first, second] = saved.journey.presentations;
  const split = (view, out, back) => {
    view.roundTrip = { outboundSec: out, returnSec: back };
    view.comparedTimeSec = out + back;
  };
  for (let out = 0; out < 60; out++) for (let back = 0; back < 60; back++) {
    split(first, 2100 + out, 1200 + back);
    const text = modules.JourneyText.comparisonTimes(first, [first]);
    const minutes = label => Number(label.match(/(\d+)分钟/)[1]);
    assert.equal(minutes(text.outboundTime) + minutes(text.returnTime), Math.ceil(first.comparedTimeSec / 60));
  }
  split(first, 2101, 1210);
  split(second, 1147, 2164);
  second.roundTripDifference.totalSec = 0;
  p.present(saved);
  assert.deepEqual(p.cards.map(c => [c.time, c.outboundTime, c.returnTime]), [
    ['约56分钟', '去程约35分钟', '回程约21分钟'], ['约56分钟', '去程约20分钟', '回程约36分钟']
  ]);
  assert.match(p.cards[1].roundTripDifference, /去程少15分钟，回程多15分钟，往返用时相同/);
  split(second, 1147, 2165);
  second.roundTripDifference.totalSec = 1;
  p.present(saved);
  assert.match(p.cards[1].roundTripDifference, /往返用时相近/);
  delete first.roundTrip;
  second.roundTrip.returnSec = null;
  p.present(saved);
  assert.ok(p.cards.every(c => !c.outboundTime && !c.returnTime && !c.roundTripDifference), 'no invented zero for missing times');
  console.log('PASS actual card and speech labels, rounded totals and differences, ties and old records');
}

async function checkDrive() {
  const visible = await example(200), hidden = await example(300);
  const p = page();
  p.present(visible);
  const direct = p.cards.find(c => c.directDrive);
  assert.equal(p.cards.length, 3);
  assert.equal(p.drivingReference, '');
  assert.equal(direct.time, '约56分钟');
  assert.equal(direct.directDrive, '直接开车往返 · 其中开车约50分钟');
  const speech = p.cardSpeech(direct, false);
  assert.equal(speech.match(/56分钟/g).length, 1);
  assert.match(speech, /直接开车往返.*开车约50分钟.*客户旁停车场/);
  const view = visible.journey.presentations.find(v => v.planId === direct.id);
  view.canStart = false;
  view.directDrive.parkingConfirmed = false;
  const plan = visible.journey.result.plans.find(route => route.id === direct.id);
  plan.parkingClaims = [{ kind: 'car', point: plan.actions.find(action => action.kind === 'park').at }];
  p.present(visible);
  p.choose(p.cards.find(c => c.directDrive));
  assert.equal(p.selectionLabel(), '确认停车点后重算');
  assert.match(p.cardSpeech(p.cards.find(c => c.directDrive), true), /停车待确认/);
  p.actOnSelection();
  assert.match(p.question, /客户旁停车场/);
  assert.equal(calls.length, 0);
  p.present(hidden);
  assert.equal(p.cards.length, 2);
  assert.equal(p.drivingReference, '参考 · 直接开车往返约56分钟，其中开车约50分钟');
  const history = page();
  history.historical = true;
  history.present(hidden);
  assert.equal(history.drivingReference, '');
  for (const phase of [undefined, 'return']) {
    visible.recoveryRevision = 'review';
    visible.journey.input.startPhase = phase;
    p.present(visible);
    assert.ok(p.cards.every(c => !c.directDrive && !c.roundTripDifference && !c.outboundTime && !c.returnTime));
    assert.ok(p.cards.every(c => !p.cardSpeech(c, true).includes('往返')));
    assert.equal(p.drivingReference, '');
  }
  console.log('PASS listed and unlisted drive, unconfirmed parking, outbound and return recovery');
}

async function checkDelivery(primary, estimate) {
  const saved = structuredClone(primary);
  latest = state(saved);
  const p = page();
  await p.load(p.visit);
  assert.equal(p.errorText, '');
  assert.equal(p.comparing, false);
  assert.equal(p.drivingReference, '');
  assert.equal(p.selectionLabel(), '开始这趟行程');
  p.visibleResult();
  p.choose(p.cards[1]);
  p.toggleDetails();
  p.showDirection(true, true);
  const { selectedId, revision, cards } = p, eventCount = events.length;
  p.errorText = '保留原提示';
  p.question = '保留原确认';
  const obsolete = structuredClone(saved);
  obsolete.journey.result.directDrive = estimate;
  listener({ ...state(obsolete), runId: 4 });
  listener(state({ ...obsolete, calculationId: 'old' }));
  listener({ ...state(obsolete), tripId: 'other' });
  assert.equal(p.drivingReference, '');
  saved.journey.result.directDrive = estimate;
  listener(state(saved));
  assert.equal(p.drivingReference, '参考 · 直接开车往返约44分钟，仅计行车，停车未核实，按最早返程估算');
  assert.equal(p.cards, cards);
  assert.equal(p.saved, saved);
  assert.equal(p.revision, revision);
  assert.equal(p.selectedId, selectedId);
  assert.ok(p.routeOpen && p.returnSide && p.notesOpen);
  assert.equal(p.errorText, '保留原提示');
  assert.equal(p.question, '保留原确认');
  assert.equal(events.length, eventCount);
  const late = listener;
  p.onPageHide();
  late(state(saved));
  assert.equal(p.cards.length, 0);
  assert.equal(p.drivingReference, '');
  const history = page();
  history.historical = true;
  history.updatePlanning(state(saved));
  assert.equal(history.drivingReference, '');
  const replaced = page();
  replaced.updatePlanning(state(primary));
  const invalidated = replaced.start(replaced.selectedId);
  replaced.updatePlanning(state(structuredClone(primary)));
  await invalidated;
  assert.match(replaced.errorText, /方案已更新/);
  assert.equal(calls.length, 0);
  const starting = page(), duringStart = structuredClone(primary);
  starting.updatePlanning(state(duringStart));
  const start = starting.start(starting.selectedId);
  duringStart.journey.result.directDrive = estimate;
  starting.updatePlanning(state(duringStart));
  await start;
  assert.equal(calls.length, 1);
  assert.equal(calls[0].saved, duringStart);
  assert.equal(starting.errorText, '');
  assert.deepEqual(navigation, ['pages/JourneyExecutePage']);
  starting.updatePlanning(state(duringStart));
  assert.equal(starting.drivingReference, '');
  console.log('PASS late reference leaves selection, details, errors, start and stale visits untouched');
}

function checkPreview(primary, estimate) {
  for (const retained of [true, false]) {
    const p = page(), early = structuredClone(primary), full = structuredClone(primary);
    early.journey.preview = true;
    early.journey.presentations = [early.journey.presentations[1]];
    if (!retained) full.journey.presentations.pop();
    p.updatePlanning(state(early, 'early'));
    assert.ok(p.early && p.comparing && !p.moreChoices);
    p.updatePlanning(state(early));
    assert.ok(p.early && p.comparing, 'a preview cannot become final through a phase flag');
    const id = p.selectedId;
    p.showDirection(true, true);
    p.updatePlanning(state(full));
    assert.ok(!p.early && !p.comparing && p.routeOpen && p.returnSide);
    assert.equal(p.moreChoices, !retained);
    assert.equal(p.selectedId, id);
    assert.equal(p.saved, retained ? full : early);
    full.journey.result.directDrive = estimate;
    p.updatePlanning(state(full));
    assert.equal(p.selectedId, id);
    if (!retained) {
      assert.equal(p.drivingReference, '');
      assert.equal(p.saved, early);
      p.showAllChoices();
    }
    assert.equal(p.saved, full);
    assert.match(p.drivingReference, /仅计行车/);
  }
  console.log('PASS retained and displaced early choices stay distinct from complete results');
}

async function checkProgressiveCards(primary) {
  const full=structuredClone(primary);
  const pair=structuredClone(full);
  pair.journey.preview=true;
  const first=structuredClone(pair);
  first.journey.presentations=[first.journey.presentations[1]];
  const p=page();
  p.updatePlanning(state(first,'early'));
  p.visibleResult();
  const visible=events.filter(([kind])=>kind==='plan_view').length;
  const original=p.selectedId;
  p.showDirection(true,true);
  p.updatePlanning(state(pair,'early'));
  p.showDirection(false,false);
  p.visibleResult();
  assert.equal(events.filter(([kind])=>kind==='plan_view').length,visible,'one view per preview phase');
  assert.equal(p.saved,pair);
  assert.equal(p.selectedId,original);
  assert.equal(p.cards[0].id,original);
  assert.equal(p.cards.length,2);
  assert.ok(p.early && !p.moreChoices && p.comparing);
  assert.match(p.cards[0].roundTripDifference,/比第2条方案/);
  assert.equal(pair.journey.presentations[1].planId,original,'keep the core snapshot order intact');
  p.choose(p.cards[1]);
  const next=p.selectedId;
  assert.notEqual(next,original);
  p.updatePlanning(state(first,'early'));
  assert.equal(p.saved,pair);
  p.updatePlanning(state(full));
  assert.equal(p.selectedId,next);
  assert.equal(p.cards[1].id,next);
  assert.equal(p.saved,full);
  assert.ok(!p.comparing && !p.moreChoices);
  p.updatePlanning(state(pair,'early'));
  assert.equal(p.saved,full,'late comparison cannot reopen preview mode');
  const jump=page();
  jump.updatePlanning(state(first,'early'));
  const start=jump.start(original);
  jump.updatePlanning(state(pair,'early'));
  await start;
  assert.equal(calls.at(-1).saved,first,'tap uses the snapshot visible before the additional card');
  assert.equal(calls.at(-1).id,original);
  const car=await example(200);
  car.journey.preview=true;
  const reopened=page();
  latest=state(car,'early');
  await reopened.load(reopened.visit);
  assert.ok(reopened.early && reopened.cards.length>1);
  assert.ok(reopened.cards.some(card=>card.directDrive && card.canStart));
  assert.equal(reopened.drivingReference,'');
  console.log('PASS progressive, selectable alternatives stay in place, retain selection and reopen with direct-drive details');
}

(async () => {
  const primary = await example();
  const estimate = primary.journey.result.directDrive;
  assert.equal(estimate.complete, false);
  delete primary.journey.result.directDrive;
  checkTimes(primary);
  await checkDrive();
  await checkDelivery(primary, estimate);
  checkPreview(primary, estimate);
  await checkProgressiveCards(primary);
  assert.match(pageSource, /\.accessibilityText\(this.cardSpeech\(card, picked\)\)/);
  assert.equal(pageSource.match(/Text\(card\.directDrive\)/g).length, 1);
  assert.match(pageSource, /Flex\(\{ wrap: FlexWrap.Wrap \}\) \{\s*Text\(card\.outboundTime\)[^\n]*\n\s*Text\(card\.returnTime\)/);
  const footer = pageSource.slice(pageSource.indexOf('Text(this.drivingReference)'), pageSource.indexOf('.onAreaChange('));
  assert.ok(footer && pageSource.indexOf('Text(this.drivingReference)') > pageSource.indexOf('this.detail(card)'));
  assert.doesNotMatch(footer, /onClick|TripButton|\.height\(|\.maxLines\(/);
  console.log('PASS static wrapping, speech binding and passive footer placement');
})().catch(error => { console.error(error); process.exitCode = 1; });
