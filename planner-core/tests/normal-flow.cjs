// Software fixtures only. These coordinates, routes and durations are invented test inputs,
// not map evidence, real parking facts or a claim about travel-time savings.
const test = require('node:test');
const assert = require('node:assert/strict');
const core = require('../dist/index.js');
const { O,P,H,D,E,C,G,pt,boarding,input,FixturePort,gatewayPort,road,transit,hasMove,audited } = require('./fixtures.cjs');

test('办完后只从实况取原车再归位，查询、重放和执行都没有办事动作', async () => {
  const port = new FixturePort();
  const trip = input([{id:'car',kind:'car',currentPointId:C.id,goalPointId:G.id}], E);
  trip.startPhase = 'return';
  // A stale errand/time cannot send the recovering person back to school.
  port.quotes = [transit(O,C,480), road('drive',C,G,600,2400), road('walk',G,E,120,130)];
  const journey = await core.planJourney(trip, port);
  audited(journey);
  assert.equal(journey.input.errand.id,O.id);
  assert.deepEqual(port.parkingCalls,[]);
  assert.ok(port.calls.every(r=>r.phase==='return' && r.from.id!==D.id && r.to.id!==D.id));
  assert.ok(port.calls.some(r=>r.mode==='transit' && r.from.id===O.id && r.departureTimeSec===trip.outboundDepartureSec));
  const plan = journey.result.representatives[0];
  assert.deepEqual(plan.actions.map(a=>a.kind),['travel','pickup','travel','park','travel']);
  const bad = structuredClone(plan);
  bad.actions.unshift({kind:'errand',at:O});
  bad.actionStates.unshift({...plan.initialState,actionIndex:0});
  bad.actionStates.forEach((s,i)=>s.actionIndex=i);
  assert.equal(core.auditJourney(journey.input,journey.candidates,bad).passed,false);
  let run = core.beginJourney(journey,plan.id);
  assert.equal(run.state.phase,'return');
  while (!run.done) run=core.completeCurrentInstruction(run);
  assert.equal(run.state.personPointId,E.id);
  assert.equal(run.state.vehiclePointIds.car,G.id);
});

test('仅恢复允许零参与车，待办、已办和全部到位有不同终态', async () => {
  const port = new FixturePort();
  port.quotes = [road('walk',O,D,90,120),transit(D,H,600),transit(O,H,400)];
  const trip=input([]);
  await assert.rejects(core.planJourney(trip,port),/至少需要一辆/);
  const pending=await core.planJourney({...trip,resuming:true},port);
  audited(pending);
  assert.equal(pending.result.plans[0].actions.filter(a=>a.kind==='errand').length,1);
  const remaining=await core.planJourney({...trip,startPhase:'return'},port);
  audited(remaining);
  assert.deepEqual(remaining.result.plans[0].actions.map(a=>a.kind),['travel']);
  const done=await core.planJourney({...trip,personGoal:O,startPhase:'return'},new FixturePort());
  audited(done);
  assert.equal(done.queries.routes+done.queries.stations+done.queries.parking,0);
  assert.equal(done.presentations[0].canStart,false);
  const run=core.beginJourney(done,done.presentations[0].planId);
  assert.equal(run.done,true);
  assert.equal(core.currentInstruction(run),undefined);
});

test('起点或取车点与办事点同址时先办事，不提前展示离开再折返的接驳', async () => {
  const entrance = pt('办事点门口', D.lat + 0.00004);
  for (const [origin, bike] of [[D,D], [entrance,O], [O,D]]) {
    const trip = input([{id:'bike-1',kind:'ebike',currentPointId:bike.id,goalPointId:H.id}]);
    trip.origin = origin;
    const port = gatewayPort();
    port.quotes.push(road('cycling',D,P,1400,7000), transit(entrance,O,700));
    const previews = [];
    const journey = await core.planJourney(trip,port,{onFirstReady:early=>{previews.push(early);}});
    audited(journey);
    assert.equal(previews.length,0);
    for (const plan of journey.result.plans) {
      const before = plan.actions.slice(0,plan.actions.findIndex(a=>a.kind==='errand'));
      assert.deepEqual(before.map(a=>a.kind), origin === O ? ['travel'] : []);
    }
  }
});

test('首个电瓶车地铁往返可先开始，原单次搜索继续完成相同的全部路线',async()=>{
  const referenceSource=gatewayPort(), source=gatewayPort();
  const reference=await core.planJourney(input(),referenceSource);
  let received=0, callsWhenReady, snapshot;
  const final=await core.planJourney(input(),source,{onFirstReady:early=>{
    received++;
    callsWhenReady=source.calls.length;
    snapshot=structuredClone(early);
    early.input.origin.name='界面侧改名';
    early.result.plans[0].actions.splice(0);
    return Promise.reject(new Error('模拟界面异步写入失败'));
  }});
  assert.equal(received,1);
  assert.equal(snapshot.preview,true);
  assert.equal(final.preview,undefined);
  assert.equal(snapshot.presentations.length,1);
  assert.ok(snapshot.presentations[0].canStart);
  const plan=snapshot.result.plans[0];
  assert.equal(snapshot.presentations[0].planId,plan.id);
  assert.equal(core.auditJourney(snapshot.input,snapshot.candidates,plan).passed,true);
  let execution=core.beginJourney(snapshot,plan.id);
  while (!execution.done) execution=core.completeCurrentInstruction(execution);
  assert.equal(execution.state.personPointId,H.id);
  assert.deepEqual(execution.state.vehiclePointIds,{'bike-1':H.id,'car-1':H.id});
  assert.ok(hasMove(plan,O,P,'ebike') && hasMove(plan,P,D,'transit') && hasMove(plan,D,P,'transit') && hasMove(plan,P,H,'ebike'));
  assert.ok(callsWhenReady<source.calls.length);
  assert.deepEqual(JSON.parse(JSON.stringify(final.result.plans.find(p=>p.id===plan.id))),plan);
  assert.deepEqual(final,reference);
  assert.deepEqual(source.calls,referenceSource.calls);
  assert.deepEqual(source.parkingCalls,referenceSource.parkingCalls);
});

test('汽车停车服务未返回时骑车往返仍可开始，放行后路线和请求与串行查找一致',async()=>{
  const trip=core.prepareJourneyInput(input());
  const serialSource=gatewayPort(), source=gatewayPort();
  // A real car facility contributes to the remaining search after the bike seed.
  const carLot={point:G,permissions:[{kind:'car',confirmed:true,evidence:'provider-car'}],
    stationIds:[],source:'station'};
  for (const data of [serialSource,source]) {
    const original=data.parkingNear.bind(data);
    data.parkingNear=async(point,kind)=>{
      await original(point,kind);
      return point.id===P.id ? [structuredClone(carLot)] : [];
    };
  }
  const serialPort=new core.SessionDataPort(serialSource);
  const serialCandidates=await core.discoverCandidates(trip,serialPort);
  const serial=await new core.JourneyPlanner().plan(trip,serialCandidates,serialPort,core.INITIAL_SEARCH_POLICY);

  let release, observed, completion=false;
  const carBlocked=new Promise(resolve=>{release=resolve;});
  const readParking=source.parkingNear.bind(source);
  source.parkingNear=async(point,kind)=>{ await carBlocked; return readParking(point,kind); };
  const pending=core.planJourney(trip,source,{onFirstReady:snapshot=>{observed=snapshot;}});
  pending.then(()=>{completion=true;},()=>{completion=true;});
  // All fixture map replies except for the car facilities settle in microtasks.
  await new Promise(resolve=>setImmediate(resolve));
  try {
    assert.ok(observed?.presentations[0].canStart);
    assert.equal(completion,false);
    const plan=observed.result.representatives[0];
    assert.equal(core.auditJourney(trip,observed.candidates,plan).passed,true);
    assert.ok(!observed.candidates.parking.some(p=>p.point.id===G.id));
    assert.ok(hasMove(plan,O,P,'ebike') && hasMove(plan,D,P,'transit') && hasMove(plan,P,H,'ebike'));
  } finally { release(); }
  const final=await pending;
  assert.deepEqual(final.candidates,serialCandidates);
  assert.deepEqual(final.result.plans,serial.plans);
  assert.deepEqual(final.result.seedCoverage,serial.seedCoverage);
  assert.deepEqual(final.result.representatives.map(p=>p.id),serial.representatives.map(p=>p.id));
  assert.deepEqual(final.result.routeQueries,serial.routeQueries);
  assert.deepEqual(source.calls,serialSource.calls);
  assert.deepEqual(source.parkingCalls,serialSource.parkingCalls);
});

test('无直骑时单车地铁接驳能提前开始，缺返程、仅公交或步行过长的接驳不提前展示',async()=>{
  async function previewWith(adjust) {
    const source=gatewayPort(), seen=[];
    source.quotes=source.quotes.filter(q=>!(q.mode==='cycling' && q.from.id===D.id && q.to.id===H.id));
    adjust(source);
    const final=await core.planJourney(input([input().vehicles[0]]),source,{onFirstReady:early=>{
      seen.push(early);
      throw new Error('模拟界面同步异常');
    }});
    assert.ok(final.result.plans.length>0);
    return seen;
  }
  assert.equal((await previewWith(()=>{})).length,1);
  assert.deepEqual(await previewWith(source=>{
    source.quotes=source.quotes.filter(q=>!(q.mode==='transit' && q.from.id===D.id && q.to.id===P.id));
  }),[]);
  assert.deepEqual(await previewWith(source=>{
    for (const quote of source.quotes) for (const section of quote.sections) if (section.transit) section.transit.mode='bus';
  }),[]);
  assert.deepEqual(await previewWith(source=>{
    for (const quote of source.quotes) if (quote.mode==='transit') quote.walkingM=12000;
  }),[]);
});

test('取消首条方案后旧任务停止发起后续搜索请求',async()=>{
  const source=gatewayPort();
  let cancelled=false, callsWhenReady;
  await assert.rejects(core.planJourney(input(),source,{
    isCancelled:()=>cancelled,
    onFirstReady:()=>{callsWhenReady=source.calls.length;cancelled=true;}
  }),/规划已取消/);
  assert.equal(source.calls.length,callsWhenReady);
});

test('各路段以不同顺序返回，预算、完整方案、车站往返覆盖和展示结果一致',async()=>{
  const expected=await core.planJourney(input(),gatewayPort());
  const delayed=gatewayPort();
  const original=delayed.routes.bind(delayed);
  let active=0,peak=0;
  delayed.routes=async request=>{
    active++;
    peak=Math.max(peak,active);
    try {
      await new Promise(resolve=>setTimeout(resolve,request.transitPreference==='recommended'?3:0));
      return await original(request);
    } finally {active--;}
  };
  const actual=await core.planJourney(input(),delayed);
  assert.ok(peak>1);
  assert.deepEqual(actual,expected);
});

test('人在健身房且电瓶车在身边：无停车场也能骑到站；换家里的车要有整趟优势',async()=>{
  const lot=pt('车站汽车停车场（内部专用）',31.011);
  async function compare(carTransitSec,phoneCase=false) {
    const port=new FixturePort();
    const busStops=[1,2,3,4].map(i=>{
      const point=pt('附近公交站'+i,O.lat+0.001*i);
      return {id:point.id,point,entrances:[],source:'nearby',mode:'bus'};
    });
    port.stationsNear=async anchor=>anchor.id===O.id?busStops:
      [{id:boarding.id,point:boarding,entrances:[P],source:'nearby',mode:'subway'}];
    port.parkingNear=async (anchor,kind)=>{
      port.parkingCalls.push({point:anchor,kind});
      if (kind!=='car' || anchor.id===D.id) return [];
      return [{point:lot,permissions:[{kind:'car',confirmed:true,evidence:'provider-car'}],
        stationIds:[boarding.id],source:'station'}];
    };
    const rides=[transit(P,D,phoneCase?6788:900,phoneCase?990:100),transit(D,P,phoneCase?6789:900,phoneCase?900:100),
      transit(lot,D,carTransitSec,phoneCase?527:100),transit(D,lot,carTransitSec+(phoneCase?1:0),phoneCase?500:100)];
    if(phoneCase) {
      // Only aggregate metrics from the reported phone cards. Every coordinate and map response is synthetic.
      [1325,1300,1040,1057].forEach((meters,i)=>{rides[i].walkingM=meters;rides[i].transfers=2;});
    }
    port.quotes=[road('cycling',O,P,200,1200),road('cycling',P,H,300,1600),
      road('cycling',O,H,350,1800),road('drive',H,lot,180,1017),road('drive',lot,H,180,1577),...rides];
    const trip=input();
    trip.vehicles.reverse(); // The stored first vehicle happens to be the car.
    delete trip.pickupBufferSec; delete trip.parkBufferSec; // Same defaults as the phone.
    const journey=await core.planJourney(trip,port);
    audited(journey);
    assert.ok(journey.result.seedCoverage.some(s=>s.vehicleId==='bike-1'&&s.parkingPointId===P.id&&s.outcome==='complete'),
      'the metro connection gets a search slot despite four closer bus stops');
    assert.ok(port.parkingCalls.length && port.parkingCalls.every(q=>q.kind==='car'));
    const direct=p=>hasMove(p,O,P,'ebike') && hasMove(p,P,D,'transit') && hasMove(p,D,P,'transit') &&
      hasMove(p,P,H,'ebike') && p.actions.every(a=>a.vehicleId!=='car-1');
    const detour=p=>hasMove(p,O,H,'ebike') && hasMove(p,H,lot,'drive') && hasMove(p,lot,H,'drive');
    assert.ok(journey.result.plans.some(detour),'the input offers a complete home/car alternative');
    const selected=journey.result.representatives.find(direct);
    assert.ok(selected && selected.status==='ready');
    assert.ok(core.beginJourney(journey,selected.id).steps.some(s=>s.kind==='pickup' && s.from.id===P.id));
    return {cards:journey.result.representatives,direct,detour,journey};
  }
  const equalTrain=await compare(900);
  assert.ok(equalTrain.direct(equalTrain.cards[0]));
  assert.ok(!equalTrain.cards.some(equalTrain.detour),'a dominated car detour must not take a card');
  const marginal=await compare(6596,true);
  const bikeOnly=marginal.cards.find(marginal.direct);
  const carPlan=marginal.journey.result.plans.find(marginal.detour);
  const metrics=p=>[p.totals.travelSec,p.totals.walkingM,p.totals.longestWalkM,p.totals.vehicleOperations];
  assert.deepEqual(metrics(bikeOnly),[13877,2625,990,4]);
  assert.deepEqual(metrics(carPlan),[13763,2097,527,6]);
  assert.ok(!marginal.cards.some(marginal.detour),'114 seconds and 528 m do not justify fetching a second vehicle for this short drive');
  const express=await compare(300);
  assert.ok(express.direct(express.cards[0]),'the ready bike transfer is visible ahead of a two-vehicle itinerary');
  assert.ok(express.cards.some(express.detour),'a materially faster car connection remains an alternative');
  const fasterCar=express.cards.find(express.detour);
  assert.equal(fasterCar.status,'needsParkingConfirmation','an internal lot needs actual permission');
  assert.ok(fasterCar.parkingClaims.some(c=>c.point.id===lot.id&&c.kind==='car'));
  const approvedInput=core.confirmPlanParking(express.journey,fasterCar.id);
  assert.ok(approvedInput.knownParking.find(p=>p.point.id===lot.id).permissions.some(p=>p.kind==='car'&&p.confirmed));

  // The old phone format stored its cards, including the auto-approved facility, and sometimes a separate reference.
  function legacySnapshot(result) {
    const saved=structuredClone(result.journey);
    delete saved.choiceVersion;
    const bike=saved.result.plans.find(result.direct), car=saved.result.plans.find(result.detour);
    const stop=saved.candidates.parking.find(p=>p.point.id===lot.id);
    stop.permissions=[{kind:'car',confirmed:true,evidence:'provider-car'}];
    car.status='ready'; car.parkingClaims=[];
    saved.result.plans=[bike,car];
    saved.result.representatives=[bike,car];
    saved.presentations=core.presentJourneys(saved.result);
    return saved;
  }
  const saved=legacySnapshot(marginal), before=JSON.stringify(saved);
  const updated=core.refreshJourneyChoices(saved);
  assert.equal(JSON.stringify(saved),before);
  assert.equal(core.refreshJourneyChoices(updated),updated);
  assert.deepEqual(updated.result.representatives.map(p=>p.id),[bikeOnly.id]);
  assert.ok(updated.presentations.every(p=>p.referencePlanId===bikeOnly.id));
  const oldExpress=legacySnapshot(express);
  const updatedExpress=core.refreshJourneyChoices(oldExpress);
  const guarded=updatedExpress.result.representatives.find(express.detour);
  assert.equal(guarded.status,'needsParkingConfirmation');
  assert.ok(core.auditJourney(updatedExpress.input,updatedExpress.candidates,guarded).passed);
  oldExpress.input.knownParking=approvedInput.knownParking;
  assert.equal(core.refreshJourneyChoices(oldExpress).result.representatives.find(express.detour).status,'ready');
});

test('日常推荐不把几十公里步行推为少换乘；短途步行仍可开始',async()=>{
  const trip=input([{id:'car-1',kind:'car',currentPointId:H.id,goalPointId:H.id}]);
  delete trip.returnDepartureSec;
  const port=new FixturePort();
  port.quotes=[road('walk',O,D,41100,43878),road('walk',D,H,1146,780)];
  const long=await core.planJourney(trip,port);
  audited(long);
  assert.equal(long.result.plans[0].totals.walkingM,44658);
  assert.equal(long.result.plans[0].totals.longestWalkM,43878);
  assert.deepEqual(long.result.representatives,[]);
  assert.match(long.result.recommendationNotice,/步行/);
  port.quotes=[road('walk',O,D,240,260),road('walk',D,H,140,160)];
  const short=await core.planJourney(trip,port);
  audited(short);
  assert.ok(short.presentations.some(p=>p.canStart));
  assert.equal(short.result.recommendationNotice,undefined);
});

test('不会为了少走57米推荐多用22分钟且多换乘的路线，仍保留真正少走或少换乘的备选',async()=>{
  const journey=await core.planJourney(input(),gatewayPort());
  const faster=structuredClone(journey.result.representatives[0]), slower=structuredClone(faster);
  faster.id='quicker'; slower.id='slower';
  Object.assign(faster.totals,{travelSec:13002,walkingM:1711,longestWalkM:527,transitTransfers:4,vehicleOperations:4});
  Object.assign(slower.totals,{travelSec:14303,walkingM:1654,longestWalkM:527,transitTransfers:5,vehicleOperations:4});
  const chosen=()=>core.selectRepresentatives([slower,faster],'travelOnly').map(p=>p.id);
  assert.deepEqual(chosen(),['quicker']);
  slower.totals.walkingM=407; slower.totals.longestWalkM=200;
  assert.ok(chosen().includes('slower'),'a 1,304 m walking saving remains a separate option');
  Object.assign(slower.totals,{walkingM:1654,longestWalkM:527,transitTransfers:3});
  assert.ok(chosen().includes('slower'),'genuinely fewer transfers remain visible');
  slower.totals.transitTransfers=5;
  faster.status='needsParkingConfirmation'; faster.parkingClaims=[{vehicleId:'bike-1',kind:'ebike',point:P}];
  slower.status='needsParkingConfirmation'; slower.parkingClaims=[{vehicleId:'bike-1',kind:'ebike',point:D}];
  assert.ok(chosen().includes('slower'),'different as-yet-unconfirmed parking does not replace this option');
});

test('两个站旁停车位置分别计算完整往返，输出时间与步行之间的取舍',async()=>{
  const second={...P,id:'站旁另一停车点',name:'夹具-站旁另一停车点',lat:31.0095};
  const port=new FixturePort(); port.stationEntrances=[P,second];
  port.quotes=[road('cycling',O,P,200,1000),road('cycling',P,H,300,2000),
    transit(P,D,600,100),transit(D,P,610,100),
    road('cycling',O,second,170,1300),road('cycling',second,H,340,2100),
    transit(second,D,580,200),transit(D,second,600,200)];
  const journey=await core.planJourney(input([{id:'bike-1',kind:'ebike',currentPointId:O.id,goalPointId:H.id}]),port);
  audited(journey);
  const one=journey.result.plans.find(p=>hasMove(p,O,P,'ebike'));
  const two=journey.result.plans.find(p=>hasMove(p,O,second,'ebike'));
  assert.ok(one&&two);
  assert.ok(two.totals.travelSec<one.totals.travelSec);
  assert.ok(two.totals.walkingM>one.totals.walkingM);
  assert.ok(journey.result.representatives.some(p=>p.id===one.id));
  assert.ok(journey.result.representatives.some(p=>p.id===two.id));
  assert.ok(two.actions.some(a=>a.kind==='pickup'&&a.at.id===second.id));
});

test('完整接驳：原车取回、已在家汽车不必移动、全部步行与父级时间计入', async()=>{
  const original = input(), before = structuredClone(original), port = gatewayPort();
  const stages=[];
  const journey=await core.planJourney(original,port,{onStage:s=>stages.push(s)});
  audited(journey);
  assert.deepEqual(original,before);
  assert.deepEqual(stages,['input','discovery','search','audit','presentation']);
  const plan=journey.result.plans.find(p=>hasMove(p,O,P,'ebike')&&hasMove(p,P,H,'ebike')&&
    p.actions.some(a=>a.kind==='travel'&&a.quote.id.endsWith('/fast')));
  assert.ok(plan,'must explicitly discover and complete bike-station-return-bike route');
  assert.equal(plan.totals.travelSec,1510); // 120 + 600 + 610 + 180, parent totals counted once.
  assert.equal(plan.totals.eventSec,180);
  assert.equal(plan.totals.walkingM,500);
  assert.equal(plan.totals.cyclingM,3000);
  assert.equal(plan.totals.vehicleOperations,4);
  assert.equal(plan.totals.transitTransfers,0);
  assert.equal(plan.status,'ready');
  assert.equal(plan.parkingClaims.length,0);
  assert.ok(port.parkingCalls.every(call=>call.kind==='car'));
  assert.ok(plan.actions.every(a=>!a.vehicleId || a.vehicleId==='bike-1'));
  const pickup=plan.actions.filter(a=>a.kind==='pickup');
  assert.deepEqual(pickup.map(a=>[a.vehicleId,a.at.id]),[['bike-1',O.id],['bike-1',P.id]]);
  const steps=core.expandJourney(plan);
  assert.deepEqual(steps.filter(s=>s.parentActionIndex===3).map(s=>s.kind),['walk','board','ride','alight','walk']);
  assert.ok(steps.some(s=>s.kind==='walk'&&s.from.id===P.id));
  assert.ok(steps.some(s=>s.kind==='walk'&&s.to.id===P.id));
  const outbound=port.calls.find(r=>r.from.id===P.id&&r.to.id===D.id);
  assert.equal(outbound.departureTimeSec,2000000210); // pickup30 + cycle120 + park60.
  assert.ok(port.calls.some(r=>r.phase==='return'&&r.from.id===D.id&&r.to.id===P.id&&r.departureTimeSec===2000007200));
  assert.equal(journey.result.comparisonTimeBasis,'travelWithEvents');
});

test('正常四种走法进入整趟候选，去程快和少走路两种组合都保留', async()=>{
  const journey=await core.planJourney(input(),gatewayPort()); audited(journey);
  const plans=journey.result.plans;
  assert.ok(plans.some(p=>hasMove(p,O,D,'transit')&&hasMove(p,D,O,'transit')&&hasMove(p,O,H,'ebike')),'walk access then return for bike');
  assert.ok(plans.some(p=>hasMove(p,O,H,'ebike')&&hasMove(p,H,D,'transit')),'put bike home before errand');
  assert.ok(plans.some(p=>hasMove(p,O,D,'ebike')&&hasMove(p,D,H,'ebike')&&p.status==='ready'),'ride directly to the errand and collect the same bike');
  assert.ok(plans.some(p=>hasMove(p,O,P,'ebike')&&p.actions.some(a=>a.kind==='travel'&&a.quote.id.endsWith('/less-walk'))),'keep nonfastest outbound alternative');
});

test('未知取停车和办事耗时保留最早接驳时刻，过早班次不能形成骑车方案', async()=>{
  const trip = input();
  delete trip.pickupBufferSec;
  delete trip.parkBufferSec;
  delete trip.returnDepartureSec;
  const port = gatewayPort();
  const start = trip.outboundDepartureSec;
  const journey = await core.planJourney(trip, port);
  const plan = journey.result.plans.find(p => hasMove(p,O,P,'ebike') &&
    p.actions.some(a => a.kind==='travel' && a.quote.id.endsWith('/fast')));
  assert.ok(plan);
  const buses = plan.actions.filter(a => a.kind === 'travel' && a.mode === 'transit');
  assert.deepEqual(buses.map(a => [a.quote.departureTimeSec,a.earliestDepartureOnly]),
    [[start+120,true],[start+120+600,true]]);
  assert.equal(plan.totals.eventSec,null);
  assert.equal(plan.totals.travelSec,1510);
  assert.equal(journey.result.comparisonTimeBasis,'travelOnly');
  assert.ok(core.auditJourney(journey.input,journey.candidates,plan).passed);
  const early = structuredClone(plan);
  early.actions.find(a=>a.earliestDepartureOnly && a.mode==='transit').quote.departureTimeSec = start;
  assert.equal(core.auditJourney(journey.input,journey.candidates,early).passed,false);

  // This fixture's last departure is one second before the rider could arrive.
  const lastBus = gatewayPort();
  const read = lastBus.routes.bind(lastBus);
  lastBus.routes = async request => {
    const quotes = await read(request);
    return request.mode === 'transit' && request.from.id === P.id && request.to.id === D.id &&
      request.departureTimeSec > start+119 ? [] : quotes;
  };
  const missed = await core.planJourney(trip,lastBus);
  assert.ok(!missed.result.plans.some(p => hasMove(p,O,P,'ebike') && hasMove(p,P,D,'transit')));
  assert.ok(missed.result.plans.some(p => hasMove(p,O,D,'ebike')));
  const mixed = {...trip,pickupBufferSec:25,returnDepartureSec:start+3000};
  const withReturn = await core.planJourney(mixed,gatewayPort());
  const ride = withReturn.result.plans.find(p=>hasMove(p,O,P,'ebike') && hasMove(p,P,D,'transit'));
  const legs = ride.actions.filter(a=>a.kind==='travel' && a.mode==='transit');
  assert.deepEqual(legs.map(a=>[a.quote.departureTimeSec,!!a.earliestDepartureOnly]),[[start+145,true],[start+3000,false]]);
  const impossible = await core.planJourney({...trip,returnDepartureSec:start+700},gatewayPort());
  assert.ok(!impossible.result.plans.some(p=>hasMove(p,O,P,'ebike') && hasMove(p,P,D,'transit')));
  assert.ok(!core.auditJourney({...trip,returnDepartureSec:start+700},journey.candidates,plan).passed);
  const stale = gatewayPort();
  const readStale = stale.routes.bind(stale);
  stale.routes = async request => {
    const quotes = await readStale(request);
    return request.mode === 'transit' && request.from.id === P.id
      ? quotes.map(q=>({...q,departureTimeSec:undefined,queriedAtSec:start})) : quotes;
  };
  const staleResult = await core.planJourney(trip,stale);
  assert.ok(!staleResult.result.plans.some(p => hasMove(p,O,P,'ebike') && hasMove(p,P,D,'transit')));
  assert.ok(staleResult.result.gaps.some(g=>g.kind==='time' && g.fromPointId===P.id && g.toPointId===D.id));
});

test('双车各归其处、人的终点不同，按实际位置衔接两辆车', async()=>{
  const port=new FixturePort();
  port.quotes=[road('cycling',O,H,400,3000),transit(H,D,800),transit(D,C,600),
    road('drive',C,G,300,3000),road('walk',G,E,500,600)];
  const journey=await core.planJourney(input([{id:'bike-1',kind:'ebike',currentPointId:O.id,goalPointId:H.id},{id:'car-1',kind:'car',currentPointId:C.id,goalPointId:G.id}],E),port);
  audited(journey);
  const plan=journey.result.plans.find(p=>hasMove(p,O,H,'ebike')&&hasMove(p,C,G,'drive'));
  assert.ok(plan);
  assert.equal(plan.vehicleFinalPointIds['bike-1'],H.id);
  assert.equal(plan.vehicleFinalPointIds['car-1'],G.id);
  assert.equal(plan.personFinalPointId,E.id);

  // With the errand already complete, transfer between the two vehicles directly.
  port.quotes.push(transit(H,C,600));
  const remaining=await core.planJourney({...journey.input,startPhase:'return'},port);
  audited(remaining);
  const continued=remaining.result.representatives[0];
  assert.ok(hasMove(continued,H,C,'transit'));
  assert.equal(continued.actions.some(a=>a.kind==='errand'),false);
  assert.deepEqual(continued.vehicleFinalPointIds,plan.vehicleFinalPointIds);
  assert.equal(continued.personFinalPointId,E.id);
});

test('旧存档中的停车确认仍绑定实际使用的点和车型，并保留到重算',async()=>{
  const initial=await core.planJourney(input(),gatewayPort());
  const selected=initial.result.plans.find(p=>hasMove(p,O,P,'ebike'));
  // Recreate the parking condition carried by a V2 plan saved before roadside planning.
  selected.status='needsParkingConfirmation';
  selected.parkingClaims=[{vehicleId:'bike-1',kind:'ebike',point:P}];
  initial.candidates.parking.find(p=>p.point.id===P.id).permissions=[{kind:'ebike',confirmed:false,evidence:'candidate'}];
  const confirmed=core.confirmPlanParking(initial,selected.id);
  assert.equal(initial.input.knownParking.length,0);
  assert.deepEqual(confirmed.knownParking.map(p=>p.point.id),[P.id]);
  assert.ok(confirmed.knownParking[0].stationIds.length>0,'confirmation retains the selected station-parking association');
  const journey=await core.planJourney(confirmed,gatewayPort()); audited(journey);
  const plans=journey.result.plans.filter(p=>hasMove(p,O,P,'ebike')&&hasMove(p,P,H,'ebike'));
  assert.ok(plans.length>0 && plans.every(p=>p.status==='ready'));
  assert.equal(journey.result.seedCoverage[0].parkingPointId,P.id,'confirmed parking is planned before new discoveries');
  assert.ok(journey.presentations.some(p=>p.canStart));
  assert.ok(journey.presentations.every(p=>p.steps.length>0 && p.departure.mode!=='none'));
  const restored=JSON.parse(JSON.stringify(journey));
  assert.equal(JSON.stringify(restored),JSON.stringify(journey));
  assert.ok(restored.result.plans.every(p=>core.auditJourney(restored.input,restored.candidates,p).passed));
});

test('整趟指标比较保留实际取舍，时间比较包含已提供的取停车耗时',async()=>{
  const journey=await core.planJourney(input(),gatewayPort());
  const plans=journey.result.representatives;
  assert.ok(plans.length>0&&plans.length<=3);
  const reference=journey.result.plans.find(p=>p.status==='ready');
  const slower=structuredClone(reference);
  slower.id='aaa-lexically-first'; slower.totals.travelSec+=3600; slower.totals.walkingM+=5000;
  slower.timingNotes.push('另一处地图匹配入口说明');
  assert.ok(!core.selectRepresentatives([slower,reference]).some(p=>p.id===slower.id),
    'descriptive endpoint notes and plan IDs must not promote a slower, longer walk');
  for(const presentation of journey.presentations) {
    const plan=journey.result.plans.find(p=>p.id===presentation.planId);
    assert.equal(presentation.comparedTimeSec,plan.totals.travelSec+plan.totals.eventSec);
    assert.equal(presentation.canStart,plan.parkingClaims.length===0);
    assert.equal(presentation.steps.filter(s=>s.kind==='errand').length,1);
  }
  const plain=input([{id:'bike-1',kind:'ebike',currentPointId:O.id,goalPointId:H.id}]); delete plain.pickupBufferSec; delete plain.parkBufferSec;
  const estimated=await core.planJourney(plain,gatewayPort()); audited(estimated);
  assert.equal(estimated.result.comparisonTimeBasis,'travelOnly');
  assert.ok(estimated.result.plans.every(p=>p.totals.eventSec===null));
});

test('正常执行：明确完成才前进一步，序列化恢复保留原车位置和当前步骤',async()=>{
  const confirmed=await core.planJourney(input(),gatewayPort());
  const plan=confirmed.result.plans.find(p=>hasMove(p,O,P,'ebike')&&hasMove(p,P,H,'ebike'));
  let progress=core.beginJourney(confirmed,plan.id);
  const before=JSON.stringify(confirmed.input);
  const steps=[];
  while(!progress.done) {
    const step=core.currentInstruction(progress);
    const old=JSON.stringify(progress);
    const advanced=core.completeCurrentInstruction(progress);
    assert.equal(JSON.stringify(progress),old,'progress is immutable until caller saves the next snapshot');
    assert.equal(advanced.nextStepIndex,progress.nextStepIndex+1);
    if(step.kind==='ride') assert.equal(advanced.state.vehiclePointIds['bike-1'],P.id);
    steps.push(step.kind);
    progress=JSON.parse(JSON.stringify(advanced));
    assert.equal(core.currentInstruction(progress)?.kind,progress.steps[progress.nextStepIndex]?.kind);
  }
  assert.equal(progress.state.personPointId,H.id);
  assert.equal(progress.state.vehiclePointIds['bike-1'],H.id);
  assert.equal(progress.state.vehiclePointIds['car-1'],H.id);
  assert.equal(steps.filter(s=>s==='pickup').length,2);
  assert.equal(JSON.stringify(confirmed.input),before);
});
