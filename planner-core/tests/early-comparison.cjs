// Synthetic one-session networks. No device, location permission or live provider.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const core = require('../dist');
const { O, P, H, D, Q, input, FixturePort, gatewayPort, road, transit, audited, hasMove } = require('./fixtures.cjs');

const bike = () => input([input().vehicles[0]]);
function car(goal = O) {
  const trip = input([{id: 'unit', kind: 'car', currentPointId: O.id, goalPointId: goal.id}], goal);
  const port = new FixturePort();
  port.quotes = [transit(O,D,750), transit(D,goal,860), road('drive',O,Q,720,4500),
    road('walk',Q,D,190,200), road('walk',D,Q,210,220), road('drive',Q,goal,765,4880)];
  port.parkingNear = async (point,kind) => {
    port.parkingCalls.push({point,kind});
    return point.id === D.id ? [{point:Q,source:'destination',stationIds:[],
      permissions:[{kind,confirmed:true,evidence:'provider-car'}]}] : [];
  };
  return {trip,port};
}
function capture(events) {
  const observe = key => snapshot => {
    events.push({ key, snapshot: structuredClone(snapshot) });
    snapshot.result.plans[0].actions.length = 0;
    snapshot.input.origin.name = 'observer-only';
    return Promise.reject(new Error('observer cannot interrupt the planner'));
  };
  return { onFirstReady: observe('first'), onComparisonReady: observe('pair') };
}
const kinds = j => j.result.representatives.map(p=>core.decisionKind(p,j.input));
function verify(events, final, expected) {
  assert.deepEqual(events.map(e=>e.key),['first','pair']);
  const [first,pair] = events.map(e=>e.snapshot);
  assert.deepEqual(kinds(first),expected.slice(0,1));
  assert.deepEqual(kinds(pair),expected);
  assert.deepEqual(first.result.plans[0],pair.result.plans[0]);
  for (const j of [first,pair]) {
    assert.ok(j.preview && core.validSavedJourney(j));
    assert.equal(j.presentations.length,j.result.plans.length);
    for (const p of j.result.plans) {
      assert.deepEqual(p,JSON.parse(JSON.stringify(final.result.plans.find(q=>p.id===q.id))));
      let run=core.beginJourney(j,p.id);
      while (!run.done) run=core.completeCurrentInstruction(run);
      assert.ok(core.validJourneyExecution(run));
      assert.equal(run.state.personPointId,j.input.personGoal.id);
      assert.deepEqual(run.state.vehiclePointIds,p.vehicleFinalPointIds);
    }
  }
  audited(final);
}

test('B11 direct ride is ready before station lookup, then same-bike transfer, send-first and fetch-after all survive',async()=>{
  const port=gatewayPort(), events=[];
  let release;
  const waiting = new Promise(resolve=>{release=resolve;});
  const stations=port.stationsNear.bind(port);
  port.stationsNear=async (...args)=>{await waiting;return stations(...args);};
  const pending=core.planJourney(bike(),port,capture(events));
  await new Promise(setImmediate);
  try {
    assert.equal(events.length,1);
    assert.deepEqual(kinds(events[0].snapshot),['bikeRoad']);
    assert.equal(events[0].snapshot.result.routeQueries,2);
  } finally { release(); }
  const final=await pending;
  verify(events,final,['bikeRoad','bikeTransfer']);
  const plans=final.result.plans;
  assert.ok(plans.some(p=>hasMove(p,O,H,'ebike') && hasMove(p,H,D,'transit')));
  assert.ok(plans.some(p=>hasMove(p,O,H,'ebike') && hasMove(p,D,O,'transit')));
  const source=gatewayPort();
  assert.deepEqual(final,await core.planJourney(bike(),source));
  assert.deepEqual(port.calls,source.calls);
});

test('B11 car is compared with transit before slow station parking. A site and each directed leg are requested only once',async()=>{
  const {trip,port}=car(), events=[];
  let release;
  const waiting=new Promise(resolve=>{release=resolve;});
  const near=port.parkingNear;
  port.parkingNear=async(p,k)=>{if(p.id!==D.id) await waiting; return near(p,k);};
  const pending=core.planJourney(trip,port,capture(events));
  await new Promise(setImmediate);
  try {
    assert.deepEqual(events.map(e=>e.key),['first','pair']);
    assert.equal(events[1].snapshot.result.routeQueries,8);
    assert.equal(events[1].snapshot.result.directDrive.roundTripSec,720+190+210+765+180);
  } finally { release(); }
  const final=await pending;
  verify(events,final,['noMoveTransit','carRoad']);
  assert.equal(port.parkingCalls.filter(c=>c.point.id===D.id).length,1);
  const keys=port.calls.map(c=>[c.phase,c.mode,c.from.id,c.to.id,c.transitPreference,c.departureTimeSec].join('/'));
  assert.equal(new Set(keys).size,keys.length);
  const baseline=car();
  assert.deepEqual(await core.planJourney(baseline.trip,baseline.port),final);
  assert.deepEqual(port.calls,baseline.port.calls);
});

test('B11 incomplete, unverified or impossible car legs cannot enter the executable pair',async()=>{
  for(const mode of ['return walk','return drive','permission','time','malformed','budget','no stations budget']){
    const {trip,port}=car(), events=[];
    if(mode==='return walk')port.quotes.splice(4,1);
    if(mode==='return drive')port.quotes.pop();
    if(mode==='permission'){
      const read=port.parkingNear;
      port.parkingNear=async(p,k)=>(await read(p,k)).map(lot=>({...lot,permissions:[{kind:k,confirmed:false,evidence:'candidate'}]}));
    }
    if(mode==='time')trip.returnDepartureSec=trip.outboundDepartureSec+820;
    if(mode==='malformed')port.quotes[5].detailComplete=false;
    const opts=capture(events);
    if(mode==='budget')opts.searchPolicy={...core.INITIAL_SEARCH_POLICY,maxRouteQueries:6};
    if(mode==='no stations budget')opts.queryBudget={routes:180,nearby:0};
    const result=await core.planJourney(trip,port,opts);
    assert.deepEqual(events.map(e=>kinds(e.snapshot)),[['noMoveTransit']],mode);
    assert.ok(!kinds(result).includes('carRoad'),mode);
    if(mode==='budget')assert.ok(result.result.truncated && result.result.routeQueries<=6);
    if(mode==='no stations budget')assert.equal(port.parkingCalls.length,0);
  }
});

test('B11 a car that must move never generates a leave-it preview. Recovery uses the original path',async()=>{
  for(const resuming of [false,true]){
    const {trip,port}=car(H), events=[];
    trip.resuming=resuming;
    const result=await core.planJourney(trip,port,capture(events));
    audited(result);
    assert.deepEqual(events.map(e=>kinds(e.snapshot)),resuming?[]:[['carRoad']]);
    assert.ok(result.result.plans.every(p=>p.vehicleFinalPointIds.unit===H.id));
  }
});

test('B11 cancelling the first choice or pair stops issuing station and route requests',async()=>{
  for(const trigger of ['onFirstReady','onComparisonReady']){
    const port=gatewayPort();
    let at=-1;
    const count=()=>port.calls.length+port.parkingCalls.length;
    await assert.rejects(core.planJourney(bike(),port,{ isCancelled:()=>at>=0,
      [trigger]:()=>{at=count();} }),/取消/);
    await new Promise(setImmediate);
    assert.ok(at>0);
    assert.equal(count(),at);
  }
});

test('B11 a missing direct return leaves a valid transfer; missing both cannot produce a preview',async()=>{
  for(const both of [false,true]){
    const port=gatewayPort(), events=[];
    port.quotes=port.quotes.filter(q=>!(q.from.id===D.id && (q.to.id===H.id || (both&&q.to.id===P.id))));
    const result=await core.planJourney(bike(),port,capture(events));
    assert.deepEqual(events.map(e=>kinds(e.snapshot)),both?[]:[['bikeTransfer']]);
    assert.ok(!kinds(result).includes('bikeRoad'));
  }
});

test('B11 keep transfers via the person goal if the original bike is elsewhere',async()=>{
  const port=new FixturePort();
  port.quotes=[transit(O,D,900),transit(D,O,3300,1200),transit(D,H,600),transit(H,O,610),
    road('cycling',O,H,500,3000)];
  const final=await core.planJourney(bike(),port);
  audited(final);
  const best=final.result.representatives[0];
  assert.ok(hasMove(best,D,H,'transit') && hasMove(best,H,O,'transit') && hasMove(best,O,H,'ebike'));
  assert.equal(best.totals.travelSec,2410);
  assert.ok(final.result.plans.some(p=>p.totals.travelSec===4500));
});

test('B11 car must move: compare driving with leaving it at a station and retrieving that car',async()=>{
  const {trip,port}=car(H), events=[];
  const read=port.parkingNear;
  port.parkingNear=async(p,k)=>p.id===D.id ? read(p,k) :
    [{point:P,source:'station',stationIds:[],permissions:[{kind:k,confirmed:true,evidence:'provider-car'}]}];
  port.quotes.push(road('drive',O,P,180,1000),transit(P,D,650),transit(D,P,670),road('drive',P,H,440,2200));
  const final=await core.planJourney(trip,port,capture(events));
  verify(events,final,['carRoad','carTransfer']);
  assert.ok(kinds(final).includes('carTransfer'));
  assert.ok(!kinds(final).includes('noMoveTransit'));
  port.quotes=port.quotes.filter(q=>q.from.id!==Q.id);
  const next=[];
  await core.planJourney(trip,port,capture(next));
  assert.deepEqual(next.map(e=>kinds(e.snapshot)),[['carTransfer']]);
});
