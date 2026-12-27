// Run by v2-service.cjs with in-memory Preferences and the Petal Maps recording stub.
const assert=require('node:assert/strict');
const core=require('../../planner-core/dist');
const f=require('../../planner-core/tests/fixtures.cjs');

const coord=p=>({latitude:p.lat,longitude:p.lng});
const endpoint=p=>({place:{type:'station',name:p.name,location:coord(p)}});
const walk=(from,to)=>({type:'pedestrian',pedestrianSection:{departure:endpoint(from),arrival:endpoint(to),
  travelSummary:{duration:60,length:80}}});
const train=(from,to)=>({type:'transit',transitSection:{departure:endpoint(from),arrival:endpoint(to),
  transport:{mode:'subway',name:'夹具地铁线'},travelSummary:{duration:300,length:5000}}});

module.exports=async({service,repo,freshCalculation,destinationRanges,describeDestination,
  navigation,setPrivacyChoice,openFailingMap})=>{
  const turn=f.pt('路口',31.011);
  const gate=f.pt('学校入口',f.D.lat-0.0003);
  const parkingGate=f.pt('停车入口',f.P.lat+0.0003);
  // The access walk has two real sections. Both egress points are ~33 m from the requested POI.
  const sdk=new core.HuaweiJourneyDataPort({
    async getCyclingRoutes({origins,destination}) {
      return {routes:[{steps:[{startLocation:origins[0],endLocation:destination,duration:200,distance:1000}]}]};
    },
    async getTransitRoutes({origin}) {
      const outbound=origin.latitude===f.P.lat;
      const sections=outbound
        ? [walk(f.P,turn),walk(turn,f.boarding),train(f.boarding,f.alighting),walk(f.alighting,gate)]
        : [walk(f.D,f.alighting),train(f.alighting,f.boarding),walk(f.boarding,parkingGate)];
      return {routes:[{id:outbound?'outbound':'return',sections,busSortInfo:{totalCost:600}}]};
    }
  });
  const data=new f.FixturePort();
  data.providerId=sdk.providerId;
  data.stationEntrances=[f.P];
  for (const [from,to] of [[f.O,f.P],[f.P,f.H]]) {
    data.quotes.push(...await sdk.routes({mode:'cycling',from,to}));
  }
  for (const [from,to] of [[f.P,f.D],[f.D,f.P]]) {
    const [quote]=await sdk.routes({mode:'transit',from,to});
    assert.ok(quote.detailComplete);
    assert.equal(Math.round(quote.endpointMatches[0].offsetM),33);
    data.quotes.push(quote);
  }
  const journey=await core.planJourney(f.input(),data);
  const plan=journey.result.representatives.find(core.directBikeRoundTrip);
  assert.ok(plan);
  await repo.saveJourneyV2(JSON.stringify({...await freshCalculation(),journey}));
  await service.start(plan.id);
  let active=await service.active();
  const advance=async()=>{active=await service.completeDestination(active.tripId,plan.id,active.execution.nextStepIndex);};
  const currentWalk=()=>{
    const {steps,nextStepIndex}=active.execution;
    const range=destinationRanges(steps).find(r=>r.start<=nextStepIndex && nextStepIndex<r.end);
    const stage=describeDestination(steps,range,active.execution.plan,new Map(),active.roadsidePointIds,nextStepIndex);
    assert.equal(stage.navigation[0]?.step.kind,'walk');
    return stage.navigation[0].step;
  };
  const open=async(from,to)=>{
    const before=navigation.length;
    const stored=await repo.loadExecutionV2();
    await service.openMap(currentWalk(),active);
    assert.equal(navigation.length,before+1);
    const call=navigation.at(-1);
    assert.equal(call.vehicleType,1);
    assert.deepEqual(call.originPosition,coord(from));
    assert.deepEqual(call.destinationPosition,coord(to));
    assert.equal(call.originName,from.name);
    assert.equal(call.destinationName,to.name);
    assert.equal(await repo.loadExecutionV2(),stored,'opening a walking route cannot confirm arrival');
  };
  await advance(); // Ride to P and park.
  await open(f.P,f.boarding);
  const first=active,merged=currentWalk();
  const changed=/行程进度已变化|路线已变化/;
  const before=navigation.length;
  let visible=true;
  const pending=service.openMap(merged,active,()=>visible);
  visible=false; // The user left during the authorization/progress checks.
  await assert.rejects(pending,changed);
  assert.equal(navigation.length,before,'a dismissed page cannot launch Maps');
  await assert.rejects(service.openMap({...merged,to:{...merged.to,lat:merged.to.lat+0.001}},active),changed);
  await assert.rejects(service.openMap({...merged,to:{...merged.to,name:'其他地点'}},active),changed);
  await assert.rejects(service.openMap(merged,{...active,tripId:'other'}),changed);
  const otherPlan=structuredClone(active);
  otherPlan.execution.plan.id='other';
  await assert.rejects(service.openMap(merged,otherPlan),changed);
  await assert.rejects(service.openMap(active.execution.steps[active.execution.nextStepIndex],active),changed);
  await assert.rejects(service.openMap(active.execution.steps.filter(s=>s.kind==='ride').at(-1),active),changed);
  active=await service.completeStep(); // A restored trip can be midway through the displayed walk.
  await assert.rejects(service.openMap(merged,first),changed);
  assert.equal(navigation.length,before,'wrong target, identity, future ride or stale page must not reach Maps');
  await open(turn,f.boarding);
  await advance();
  await open(f.alighting,f.D);
  await advance();
  await advance(); // Confirm the errand before the return trip.
  await open(f.D,f.alighting);
  await advance();
  await open(f.boarding,f.P); // Return to the original vehicle, not its matched road entrance.
  const pickup=currentWalk(),count=navigation.length;
  await setPrivacyChoice('declined');
  try {await assert.rejects(service.openMap(pickup,active),/隐私/);} finally {await setPrivacyChoice('accepted');}
  assert.equal(navigation.length,count);
  await assert.rejects(openFailingMap(pickup,active),error=>{
    assert.match(error.message,/暂未打开花瓣地图（1002600002）.*复制走法/);
    assert.doesNotMatch(error.message,/失效|private destination/);
    return true;
  });
  assert.equal(navigation.length,count+1);
  assert.deepEqual((await service.active()).execution,active.execution);
  await service.abandon(active);
  await assert.rejects(service.openMap(pickup,active),/失效/);
  assert.equal(navigation.length,count+1);
  console.log('PASS: walking handoff for merged, partial, matched and pickup steps with stale and failed calls guarded');
};
