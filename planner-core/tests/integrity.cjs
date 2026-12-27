// Regression fixtures for damaged V2 comparisons and independent execution snapshots.
const test=require('node:test');
const assert=require('node:assert/strict');
const core=require('../dist');
const f=require('./fixtures.cjs');

const json=value=>JSON.parse(JSON.stringify(value));
const bikePlan=journey=>journey.result.plans.find(p=>f.hasMove(p,f.O,f.P,'ebike')&&
  p.actions.some(a=>a.mode==='transit'));
const transit=plan=>plan.actions.find(a=>a.mode==='transit').quote;
const line=plan=>transit(plan).sections.find(s=>s.mode==='transit');
const cycling=plan=>plan.actions.find(a=>a.mode==='ebike').quote;

test('独立回放拒绝错站、坐标、快照和缺失或非法数值，执行不能从受损方案开始',async()=>{
  const journey=await core.planJourney(f.input(),f.gatewayPort());
  const mutations=[
    p=>line(p).transit.boarding=f.G,
    p=>line(p).transit.alighting=f.H,
    p=>line(p).transit.boarding.lat+=0.2,
    p=>line(p).from.lng=181,
    p=>line(p).transit.lineName=' ',
    p=>line(p).transit.lineName=42,
    p=>line(p).transit.direction={},
    p=>line(p).transit.nextStopName=42,
    p=>line(p).transit.stopCount=-1,
    p=>delete line(p).distanceM,
    p=>delete transit(p).walkingM,
    p=>delete transit(p).longestWalkM,
    p=>cycling(p).to.lat+=0.2,
    p=>cycling(p).sections[0].from.lng=NaN,
    p=>cycling(p).durationSec=-1,
    p=>delete p.totals.travelSec,
    p=>p.totals.travelSec=String(p.totals.travelSec),
    p=>p.totals.walkingM=Infinity,
    p=>p.actions[0].at.lat=100,
    p=>p.actions[0].kind='invalid',
    p=>p.actionStates.find(s=>s.vehiclePointIds['bike-1']===f.P.id).vehiclePointIds['bike-1']='adjacent',
    p=>p.actionStates.find(s=>s.personPointId===f.P.id).personPointId='adjacent',
    p=>p.actionStates[0].vehiclePointIds.unexpected=f.H.id,
    p=>p.vehicleFinalPointIds['bike-1']='adjacent-home',
    p=>delete p.initialState
  ];
  for(const mutate of mutations) {
    const saved=json(journey);
    const plan=bikePlan(saved);
    saved.candidates.points.push({...f.P,id:'adjacent',lat:f.P.lat+0.000065},
      {...f.H,id:'adjacent-home',lat:f.H.lat+0.000065});
    assert.ok(core.auditJourney(saved.input,saved.candidates,plan).passed);
    mutate(plan);
    assert.equal(core.auditJourney(saved.input,saved.candidates,plan).passed,false,mutate.toString());
    assert.throws(()=>core.beginJourney(saved,plan.id),/审查/);
    assert.equal(core.validSavedJourney(saved),false);
  }
});

test('合法的华为路网入口偏移可回放，偏移证据错配、越界或丢失时拒绝',async()=>{
  const saved=json(await core.planJourney(f.input(),f.gatewayPort()));
  const plan=bikePlan(saved);
  const q=cycling(plan);
  const raw={steps:[{startLocation:{latitude:q.from.lat,longitude:q.from.lng},
    endLocation:{latitude:q.to.lat+0.0003,longitude:q.to.lng},distance:q.distanceM,duration:q.durationSec}]};
  Object.assign(q,core.normalizeHuaweiRoadRoute(raw,{mode:'cycling',from:q.from,to:q.to,
    phase:'outbound',departureTimeSec:q.departureTimeSec},q.queriedAtSec,0));
  assert.ok(q.endpointMatches[0].offsetM>8);
  assert.ok(core.auditJourney(saved.input,saved.candidates,plan).passed);
  const active=core.beginJourney(saved,plan.id);
  assert.ok(core.validJourneyExecution(active));
  for(const mutate of [q=>delete q.endpointMatches,q=>q.endpointMatches[0].offsetM=0,
    q=>q.endpointMatches[0].matched.lat+=0.2,q=>q.endpointMatches[0].requested.id='wrong',
    q=>q.sections[0].to.lat+=0.2]) {
    const broken=json(plan);
    mutate(cycling(broken));
    assert.equal(core.auditJourney(saved.input,saved.candidates,broken).passed,false,mutate.toString());
  }
});

test('损坏的低耗时路段不占用有效候选名额，合法未知值照常保留',async()=>{
  const port=new f.FixturePort();
  const short=f.road('cycling',f.O,f.D,60,240);
  const actual=f.road('cycling',f.O,f.D,600,2400);
  const missing=f.road('cycling',f.D,f.H,null,3500);
  delete short.sections[0].durationSec;
  port.quotes=[short,actual,missing];
  const trip=f.input([{id:'bike-1',kind:'ebike',currentPointId:f.O.id,goalPointId:f.H.id}]);
  const journey=await core.planJourney(trip,port,{searchPolicy:{...core.INITIAL_SEARCH_POLICY,maxRouteAlternatives:1}});
  assert.ok(journey.result.plans.length);
  assert.equal(cycling(journey.result.plans[0]).durationSec,600);
  assert.equal(journey.result.plans[0].totals.travelSec,null);
  assert.ok(core.validSavedJourney(json(journey)));
});

test('比较卡和代表方案必须与原始方案及展开的步骤一致，旧版说明文字可保留',async()=>{
  const journey=json(await core.planJourney(f.input(),f.gatewayPort()));
  assert.ok(core.validSavedJourney(journey));
  delete journey.choiceVersion;
  journey.presentations[0].reasons=['旧版说明'];
  assert.ok(core.validSavedJourney(journey));
  for(const mutate of [j=>j.presentations[0].steps[0].from.lng+=0.02,
    j=>j.presentations[0].steps.reverse(),
    j=>j.presentations[0].planId='missing',
    j=>j.presentations[0].canStart=false,
    j=>delete j.presentations[0].comparedTimeSec,
    j=>j.result.representatives[0].totals.travelSec++,
    j=>j.result.plans.push(j.result.plans[0]),
    j=>j.input.points[0].lat=95,j=>j.input.vehicles[0].currentPointId='unknown']) {
    const broken=json(journey);
    mutate(broken);
    assert.equal(core.validSavedJourney(broken),false,mutate.toString());
  }
  assert.equal(core.validSavedJourney(null),false);
  const empty=await core.planJourney(f.input(),new f.FixturePort());
  assert.ok(core.validSavedJourney(json(empty)));
});

test('在途存档任何一步都可恢复，拒绝与独立重放不一致的线路、进度、车辆和完成标识',async()=>{
  const journey=await core.planJourney(f.input(),f.gatewayPort());
  const plan=bikePlan(journey);
  let execution=core.beginJourney(journey,plan.id);
  const anchors={personGoal:f.H,errand:f.D,vehicles:[{id:'bike-1',kind:'ebike',reference:f.O,goal:f.H},
    {id:'car-1',kind:'car',reference:f.H,goal:f.H}]};
  assert.equal(core.validJourneyExecution(execution,{...anchors,errand:f.G}),false);
  assert.equal(core.validJourneyExecution(execution,{...anchors,personGoal:f.E}),false);
  while(!execution.done) {
    assert.ok(core.validJourneyExecution(json(execution),anchors));
    assert.ok(core.validJourneyExecution(json(execution)),'legacy snapshot without goal metadata');
    execution=core.completeCurrentInstruction(execution);
  }
  assert.ok(core.validJourneyExecution(json(execution),anchors));
  for(const mutate of [e=>e.steps.splice(0,1),e=>e.steps[0].parentActionIndex++,
    e=>e.steps.find(s=>s.kind==='board').transit.boarding=f.G,
    e=>delete e.plan.totals.eventSec,e=>delete e.plan.totals.travelSec,
    e=>e.plan.actionStates[0].personPointId=f.D.id,
    e=>e.state.vehiclePointIds['bike-1']=f.P.id,e=>e.state.phase='outbound',
    e=>e.nextStepIndex=-1,e=>e.nextStepIndex++,e=>e.done=false]) {
    const broken=json(execution);
    mutate(broken);
    assert.equal(core.validJourneyExecution(broken),false,mutate.toString());
  }
});
