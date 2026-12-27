// Synthetic sites. The farthest reply is held by a promise, never a wall clock.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const core = require('../dist');
const { O, H, D, P, Q, C, input, FixturePort, pt, road, transit, audited } = require('./fixtures.cjs');

const policy = { ...core.INITIAL_CANDIDATE_POLICY, stationsPerAnchor: 6 };
const stops = [0.036, 0.009, 0.031, 0.013, 0.016, 0.029].map((dy,i) => pt('station-'+i,O.lat+dy));
const near = stops[1], far = stops[0];
const trip = () => input([{ id:'unit', kind:'car', currentPointId:O.id, goalPointId:H.id }]);
const lot = (point, allowed = true) => ({
  point, source:'station', stationIds:[],
  permissions:[{ kind:'car', confirmed:allowed, evidence:allowed ? 'provider-car' : 'candidate' }]
});
function network(reply = p => p.id === near.id ? [lot(P)] : []) {
  const port = new FixturePort();
  port.quotes = [road('drive',O,Q,810,4600), road('walk',Q,D,120,125),
    road('walk',D,Q,150,146), road('drive',Q,H,670,3900),
    road('drive',O,P,190,1080), transit(P,D,680), transit(D,P,690), road('drive',P,H,430,2470)];
  port.stationsNear = async p => p.id === O.id ? stops.map(point => ({
    point, id:point.id, entrances:[], source:'nearby', mode:'subway'
  })) : [];
  port.parkingNear = async (p,kind) => {
    port.parkingCalls.push(p.id);
    return p.id === D.id ? [lot(Q)] : reply(p,kind);
  };
  return port;
}
function staged(port, request = trip(), nearby = 110) {
  const session = new core.SessionDataPort(port,{routes:180,nearby});
  return core.discoverForPlanning(core.prepareJourneyInput(request),session,policy,nearby);
}

test('B11 a confirmed station and the driving pair are executable before far parking arrives',async()=>{
  let release, finished = false, pair;
  const waiting = new Promise(resolve => { release = resolve; });
  const port = network(async p => {
    if (p.id === far.id) await waiting;
    return p.id === near.id ? [lot(P)] : [];
  });
  const pending = core.planJourney(trip(),port,{candidatePolicy:policy,onComparisonReady:j=>{pair=j;}});
  pending.then(()=>{finished=true;},()=>{finished=true;});
  await new Promise(setImmediate);
  try {
    assert.equal(finished,false);
    assert.deepEqual(port.parkingCalls.slice(0,4),[D.id,near.id,stops[3].id,stops[4].id]);
    assert.ok(pair?.preview);
    assert.deepEqual(pair.result.representatives.map(p=>core.decisionKind(p,pair.input)),['carRoad','carTransfer']);
    assert.ok(core.validSavedJourney(pair));
    for (const card of pair.presentations) {
      assert.ok(card.canStart);
      let run = core.beginJourney(pair,card.planId);
      while (!run.done) run = core.completeCurrentInstruction(run);
      assert.ok(core.validJourneyExecution(run));
      assert.equal(run.state.vehiclePointIds.unit,H.id);
      assert.equal(run.state.personPointId,H.id);
    }
  } finally { release(); }
  const final = await pending;
  audited(final);
  assert.equal(final.result.seedCoverage.filter(s=>s.parkingPointId===P.id).length,1);
  assert.equal(port.parkingCalls.length,stops.length+1);
  assert.equal(new Set(port.parkingCalls).size,port.parkingCalls.length);
  const fast = await core.planJourney(trip(),network(),{candidatePolicy:policy});
  assert.deepEqual(final,fast);
});

test('B11 empty, failed or private first batch falls back to late stations, without an invented permission',async()=>{
  for (const mode of ['empty','failure','private','unknown','conflicting-pin']) {
    const reply = p => {
      if (p.id === far.id) return [lot(P)];
      if (p.id !== near.id) return [];
      if (mode === 'failure') throw Error('synthetic station failure');
      if (mode === 'private') return [lot(pt('内部专用停车场',P.lat))];
      if (mode === 'unknown') return [lot(P,false)];
      if (mode === 'conflicting-pin') return [lot(pt(C.id,P.lat))];
      return [];
    };
    const d = await staged(network(reply));
    assert.ok(d.stationBatch);
    assert.equal(await d.stationBatch,undefined,mode);
    const full = await d.remainingCandidates;
    assert.ok(full.parking.some(p=>p.point.id===P.id && p.stationIds.includes(far.id)),mode);
    assert.equal(full.gaps.some(g=>g.kind==='parking' && g.detail.includes('查询失败')),mode==='failure');
    const ref = await core.discoverCandidates(core.prepareJourneyInput(trip()),network(reply),policy);
    assert.deepEqual(full,ref,mode);
  }
});

test('B11 exact parking IDs, independent first batch, stable merge and endpoint counts',async()=>{
  const other = pt('same-coordinates',P.lat);
  const reply = p => p.id===near.id ? [lot(P,false),lot(other)] :
    p.id===far.id ? [lot(other),lot(other)] : [];
  const port = network(reply);
  const d = await staged(port);
  const early = await d.stationBatch;
  assert.ok(early);
  assert.equal(early.parking.some(p=>p.point.id===P.id && p.stationIds.length),false);
  const actual = early.parking.find(p=>p.point.id===other.id);
  assert.deepEqual(actual.stationIds,[near.id]);
  actual.point.name = 'mutated';
  actual.permissions.length = 0;
  early.stations[0].point.name = 'mutated';
  const full = await d.remainingCandidates;
  const reference = network(reply);
  assert.deepEqual(full,await core.discoverCandidates(core.prepareJourneyInput(trip()),reference,policy));
  assert.deepEqual(port.parkingCalls.slice().sort(),reference.parkingCalls.slice().sort());
  const merged=full.parking.find(p=>p.point.id===other.id);
  assert.deepEqual(merged.stationIds,[far.id,near.id]);
  assert.notEqual(merged.point.name,'mutated');
  assert.notEqual(full.stations[0].point.name,'mutated');
  assert.equal(merged.permissions[0].confirmed,true);
  assert.equal(full.parking.find(p=>p.point.id===P.id).permissions[0].confirmed,false);
});

test('B11 no early station slot for tight nearby budget, second vehicle, recovery or a car away from the origin',async()=>{
  const away = trip();
  away.vehicles[0].currentPointId=C.id;
  for (const [request,budget] of [[trip(),4],[input(),110],[{...trip(),resuming:true},110],
    [{...trip(),startPhase:'return'},110],[away,110]]) {
    const port=network(), d=await staged(port,request,budget);
    assert.equal(d.stationBatch,undefined);
    const full=await (d.remainingCandidates ?? d.carFacilities ?? d.available);
    const ref=network();
    const session=new core.SessionDataPort(ref,{routes:180,nearby:budget});
    assert.deepEqual(full,await core.discoverCandidates(core.prepareJourneyInput(request),session,policy));
    assert.deepEqual(port.parkingCalls,ref.parkingCalls);
  }
});

test('B11 cancelling during station discovery never dispatches a later parking read',async()=>{
  let cancelled=false;
  const port=network();
  const session=new core.SessionDataPort(port,core.INITIAL_QUERY_BUDGET,()=>cancelled);
  const d=await core.discoverForPlanning(core.prepareJourneyInput(trip()),session,policy,110);
  cancelled=true;
  assert.equal(await d.stationBatch,undefined);
  await d.remainingCandidates;
  assert.deepEqual(port.parkingCalls,[D.id]);
});
