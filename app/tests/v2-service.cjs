// Native application-service checks against in-memory Preferences and a deterministic map port.
// No real user profile, device or network is accessed.
const assert=require('node:assert/strict');
const fs=require('node:fs');const path=require('node:path');const Module=require('node:module');
const ts=require(process.env.TYPESCRIPT_PATH || require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
const core=require('../../planner-core/dist');const f=require('../../planner-core/tests/fixtures.cjs');
let planWithPort=core.planJourney;
const serviceCore={...core,planJourney:(...args)=>planWithPort(...args)};
require.extensions['.ets']=(mod,filename)=>mod._compile(ts.transpileModule(fs.readFileSync(filename,'utf8'),{
  fileName:filename.replace(/\.ets$/,'.ts'),compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}
}).outputText,filename);
const values=new Map();const navigation=[];
const privacyValues=new Map();
const namedStores=new Map([['tripdata',values],['tripprivacy',privacyValues]]);
for (const name of ['cold-failure','cold-same-test-file','legacy-file','pre-103']) namedStores.set(name,values);
function storeByName(name){if(!namedStores.has(name))namedStores.set(name,new Map());return namedStores.get(name);}
const deviceInfo={sdkApiVersion:26};
const privacyManager={
  AppPrivacyType:{PRIVACY_AGREEMENT:1,USER_AGREEMENT:2},
  AppPrivacyResultType:{FULL_MODE_AGREED:1},statement:1,
  getAppPrivacyResult(){return [{type:1,result:this.statement},{type:2,result:1}];}
};
let failNextKey='';
let failNavigation=false;
function storeFor(entries) {
  return {
    getAll: async () => Object.fromEntries(entries),
    get: async (key, fallback) => entries.has(key) ? entries.get(key) : fallback,
    put: async (key, value) => {
      if(key===failNextKey) { failNextKey=''; throw new Error('fixture write failed'); }
      entries.set(key,value);
    },
    delete: async key => entries.delete(key),
    clear: async () => entries.clear(),
    flush: async () => {}
  };
}
let noRoutes=false;
const port=()=>{const p=f.gatewayPort();if(noRoutes){p.quotes=[];return p;}p.quotes=p.quotes.filter(q=>(q.from.id===f.O.id&&q.to.id===f.P.id)||
  (q.from.id===f.P.id&&[f.H.id,f.D.id].includes(q.to.id))||(q.from.id===f.D.id&&q.to.id===f.P.id));return p;};
const load=Module._load;
Module._load=function(request,parent,isMain){
  if (request==='BuildProfile') return {DEBUG:true, VERSION_CODE:1000018, VERSION_NAME:'1.0.18'};
  if (request==='@kit.ArkTS') return {util: {generateRandomUUID:()=>require('node:crypto').randomUUID()}};
  if(request==='@trip/planner-core') return serviceCore;
  if(request==='@trip/planner-core/src/location')return require('../../planner-core/dist/location');
  if(request==='@trip/planner-core/harmony/HuaweiSdkGateway') return {createHuaweiJourneyPort:port};
  if(request==='@kit.ArkData') return {preferences:{deletePreferences:async(_,name)=>storeByName(name).clear(),removePreferencesFromCache:async()=>{},getPreferences:async(_,options)=>storeFor(storeByName(options.name))}};
  if(request==='@kit.BasicServicesKit') return {deviceInfo};
  if(request==='@kit.AppGalleryKit')return {privacyManager};
  if(request==='@kit.AbilityKit')return {UIAbility:class{}};
  if(request==='@kit.PerformanceAnalysisKit')return {hilog:{error:()=>{},info:()=>{}}};
  if(request==='@kit.MapKit')return {petalMaps:{VehicleType:{DRIVING:0,WALKING:1,CYCLING:2,TRANSIT:3},
    openMapRoutePlan:async(ctx,args)=>{
      navigation.push(args);
      if(failNavigation) throw Object.assign(new Error('private destination'),{code:1002600002});
    },
    openMapTextSearch:async(ctx,args)=>navigation.push(args)}};
  if(request==='./TripService')return {tripService:{loadProfile:async()=>{}}};
  if(request.startsWith('@kit.'))return {};
  return load.call(this,request,parent,isMain);
};
const ets=path.resolve(__dirname,'../entry/src/main/ets');
const {appContext}=require(path.join(ets,'config/AppContext.ets'));appContext.attach({});
const {setPrivacyChoice}=require(path.join(ets,'application/PrivacyGate.ets'));
const {PreferencesRepository}=require(path.join(ets,'storage/PreferencesRepository.ets'));
const {journeyServiceV2:service,roadsideStops}=require(path.join(ets,'application/JourneyServiceV2.ets'));
const {bikeParkingGate,bikeReturnGate,bikePickupGate,returnParkingText}=require(path.join(ets,'application/BikeParkingGate.ets'));
const {journeyOverview,instructionDetail,journeyPlaceNames}=require(path.join(ets,'components/JourneyText.ets'));
const {destinationRanges,describeDestination,destinationProgressLabel}=require(path.join(ets,'components/DestinationStages.ets'));
const repo=new PreferencesRepository({});
const place=p=>({placeId:p.id,label:p.name,coord:{lat:p.lat,lng:p.lng,system:'GCJ02'},roles:[],origin:'user',source:'manual',acquiredAtMs:Date.now()});
let nextTrip=0;
let inputTemplate;
async function freshTripId() {
  const source=inputTemplate;
  const tripId='confirmed-fixture-'+(++nextTrip);
  await repo.saveTripContext({...source,tripId});
  return tripId;
}
async function freshCalculation() { return service.planTrip(await freshTripId()); }
async function openFailingMap(step,active) {
  failNavigation=true;
  try { return await service.openMap(step,active); } finally { failNavigation=false; }
}
async function storeUnusedCopy(saved) {
  const copy={...saved,tripId:await freshTripId()};
  await repo.saveJourneyV2(JSON.stringify(copy));
  return copy;
}
(async()=>{
  await setPrivacyChoice('accepted');
  const fi=f.input();const vehicles=fi.vehicles.map(v=>({vehicleId:v.id,kind:v.kind,currentPlaceId:v.currentPointId,goalPlaceId:v.goalPointId,usableThisTrip:true}));
  // This confirmed trip starts the bike at O and ends at H. Neither may
  // replace its independently configured default C.
  const defaults=vehicles.map(({vehicleId,kind,goalPlaceId})=>({vehicleId,kind,goalPlaceId:kind==='ebike'?f.C.id:goalPlaceId}));
  const profile={profileId:'fixture-only',vehicles:defaults,knownParkingPlaceIds:[],updatedAtSec:1};
  await repo.savePlaces(fi.points.map(place));await repo.saveProfile(profile);
  await repo.saveTripContext({tripId:'fixture-trip',sessionId:'fixture-session',providerId:'huaweimapkit',origin:place(f.O),errand:place(f.D),personGoal:place(f.H),
    vehicles,departureTimeSec:Date.now()/1000,returnDepartureTimeSec:2000007200,parkingConfirmations:[],places:fi.points.map(place),knownParkingPlaceIds:[]});
  inputTemplate=await repo.loadTripContext('fixture-trip');
  const profileBefore=values.get('profile.v1');
  const saved=await service.planTrip('fixture-trip');assert.ok(saved.journey.result.representatives.length>0);
  assert.equal(values.get('profile.v1'),profileBefore);
  const beforeReplan=values.get('journey.current.v2');
  noRoutes=true;
  await assert.rejects(service.replan(),/保留上次方案/);
  assert.equal(values.get('journey.current.v2'),beforeReplan);
  noRoutes=false;
  const plan=saved.journey.result.representatives.find(p=>f.hasMove(p,f.O,f.P,'ebike'));assert.ok(plan);
  assert.equal(plan.status,'ready');
  const roadside=roadsideStops(saved.journey,plan);
  const overview=journeyOverview(saved.journey,plan,roadside);
  assert.match(overview.outbound,/骑电瓶车.*夹具地铁线/);
  assert.match(overview.returning,new RegExp(f.P.name+'.*取回原电瓶车'));
  assert.match(overview.pickups.join('，'),new RegExp('返程取电瓶车 · .*'+f.P.name));
  assert.equal(overview.finalPositions,'人到'+f.H.name+'，电瓶车停在'+f.H.name+'，汽车全程停在'+f.H.name);
  assert.match(overview.scheduleNote,/最早可出发时刻/);
  assert.deepEqual(overview.arrivals,[{id:f.H.id,place:f.H.name,who:'我、电瓶车、汽车（不动）'}]);
  const section=(mode,lineName,boarding)=>({mode:'transit',transit:{mode,lineName,boarding}});
  const transit=(...sections)=>({kind:'travel',mode:'transit',quote:{sections}});
  const outbound=section('bus','8路',f.boarding), subway=section('subway','2号线',f.alighting);
  const summary=(out,back)=>journeyOverview(saved.journey,{...plan,actions:[out,{kind:'errand'},back]},[],new Map());
  const mixed=summary(transit(outbound,{mode:'walk'},subway),transit(outbound));
  assert.equal(mixed.outboundModes,'公交 → 地铁');
  assert.equal(mixed.returnModes,'公交');
  assert.match(mixed.outbound,/8路.*换乘2号线/);
  const sameType=summary(transit(outbound),transit(subway,section('subway','4号线',f.boarding)));
  assert.equal(sameType.returnModes,'地铁 → 地铁');
  assert.match(sameType.returning,/2号线.*换乘4号线/);
  assert.equal(sameType.returnLine,'2号线','first line must not be overwritten by a transfer');
  const unknownMode=summary(transit(section('other','接驳线',f.boarding)),transit({mode:'transit'}));
  assert.equal(unknownMode.outboundModes,'公共交通');assert.equal(unknownMode.returnModes,'公共交通');
  assert.match(unknownMode.returning,/待核对/);
  console.log('PASS mixed and same-mode transfers keep each line and first return ride; unknown transport stays generic');
  let earlyCard;
  const query = f.input([{id:'bike-1',kind:'ebike',currentPointId:f.O.id,goalPointId:f.H.id},
    {id:'car-1',kind:'car',currentPointId:f.C.id,goalPointId:f.C.id}],f.E);
  delete query.returnDepartureSec;
  const splitPort = f.gatewayPort();
  splitPort.quotes.push(f.road('walk',f.H,f.E,100,200));
  const splitJourney = await core.planJourney(query,splitPort,{onFirstReady:preview=>{
    const card = preview.result.representatives[0];
    earlyCard = journeyOverview(preview,card,roadsideStops(preview,card));
  }});
  assert.equal(earlyCard.finalPositions,'人到'+f.E.name+'，电瓶车停在'+f.H.name+'，汽车全程停在'+f.C.name);
  assert.match(earlyCard.pickups.join('，'),new RegExp('返程取电瓶车 · .*'+f.P.name));
  assert.match(earlyCard.returning,/取回原电瓶车/);
  assert.deepEqual(earlyCard.arrivals.map(s=>[s.place,s.who]),[[f.E.name,'我'],[f.H.name,'电瓶车'],[f.C.name,'汽车（不动）']]);
  assert.match(earlyCard.outboundModes,/电瓶车/);
  assert.match(earlyCard.returnModes,/电瓶车/);
  assert.match(earlyCard.scheduleNote,/办完后请核对返程班次/);
  const rideOnly = splitJourney.result.plans.find(p=>f.hasMove(p,f.O,f.D,'ebike') && f.hasMove(p,f.D,f.H,'ebike'));
  const directSummary = journeyOverview(splitJourney,rideOnly,[]);
  assert.match(directSummary.pickups.join('，'),new RegExp('返程取电瓶车 · .*'+f.D.name));
  assert.match(directSummary.returning,new RegExp(f.D.name+'取回原电瓶车'));
  assert.equal(directSummary.returnLine,'');
  assert.equal(directSummary.scheduleNote,'');
  const doneInput = f.input([{id:'car-1',kind:'car',currentPointId:f.C.id,goalPointId:f.C.id}],f.D);
  doneInput.origin = f.D;
  const atErrand = await core.planJourney(doneInput,new f.FixturePort());
  const noMove = journeyOverview(atErrand,atErrand.result.representatives[0],[]);
  assert.deepEqual(noMove.pickups,[]);
  assert.equal(noMove.outbound,'人已在办事地点');
  assert.equal(noMove.returning,'在办事点结束，车辆均已归位');
  assert.equal(noMove.finalPositions,'人到'+f.D.name+'，汽车全程停在'+f.C.name);
  // An outbound vehicle change can be at the same point as the eventual destination.
  // The history still contains the originally selected car park and bike/car actions.
  const gps={...f.H,name:'当前位置'};
  const lot={...f.P,name:'内部停车场'};
  const changePlan={...plan,actions:[
    {kind:'pickup',at:f.O,vehicleId:'bike-1'},
    {kind:'travel',mode:'ebike',vehicleId:'bike-1',quote:f.road('cycling',f.O,gps,400,2800)},
    {kind:'park',at:gps,vehicleId:'bike-1'},
    {kind:'pickup',at:gps,vehicleId:'car-1'},
    {kind:'travel',mode:'drive',vehicleId:'car-1',quote:f.road('drive',gps,lot,180,1000)},
    {kind:'park',at:lot,vehicleId:'car-1'},
    {kind:'travel',mode:'transit',quote:f.transit(lot,f.D,700)},
    {kind:'errand',at:f.D}
  ]};
  const changeSteps=core.expandJourney(changePlan), changeRanges=destinationRanges(changeSteps);
  const lotFacts=[{point:lot,stationIds:[f.boarding.id]}];
  const showChange=(i,facts,homeId)=>describeDestination(changeSteps,changeRanges[i],changePlan,
    journeyPlaceNames(changePlan,[],facts,homeId),[]);
  assert.equal(showChange(0,lotFacts,gps.id).destination,'家');
  assert.match(showChange(0,lotFacts,gps.id).lines.at(-1).note,/换汽车/);
  assert.equal(showChange(0,lotFacts).destination,'汽车停放处');
  assert.match(showChange(0,lotFacts).instruction,/换汽车/);
  const carStop=showChange(1,lotFacts);
  assert.equal(carStop.destination,f.boarding.name+'旁的内部停车场');
  assert.match(carStop.instruction,/核实/);
  assert.equal(carStop.navigation[0].step.to.id,lot.id);
  assert.equal(showChange(1,[]).destination,'内部停车场（换乘'+f.boarding.name+'）');
  await service.start(plan.id);
  const started=await service.active();
  assert.ok(started.execution.steps.some(s=>s.kind==='pickup'&&s.from.id===f.P.id));
  const stop=started.execution.steps.find(s=>s.kind==='park'&&s.to.id===f.P.id);
  assert.ok(instructionDetail(stop,roadside).includes('附近'));
  await service.abandon();
  // An already-saved V2 plan may still carry the old point-specific parking condition.
  const oldJourney=saved.journey;
  for(const p of oldJourney.candidates.parking.filter(p=>p.point.id===f.P.id)) {
    for(const permission of p.permissions.filter(r=>r.kind==='ebike')) {
      Object.assign(permission,{confirmed:false,evidence:'candidate'});
    }
  }
  for(const p of oldJourney.result.plans) {
    if(!p.actions.some(a=>a.kind==='park'&&a.vehicleId==='bike-1'&&a.at.id===f.P.id)) continue;
    p.parkingClaims=[{vehicleId:'bike-1',kind:'ebike',point:f.P}];
    p.status='needsParkingConfirmation';
  }
  oldJourney.result.representatives=oldJourney.result.representatives.map(r=>oldJourney.result.plans.find(p=>p.id===r.id));
  oldJourney.choiceVersion=2;
  delete oldJourney.result.directDrive;
  oldJourney.presentations=core.presentJourneys(oldJourney.result);
  for (const card of oldJourney.presentations) delete card.roundTrip;
  assert.ok(core.validSavedJourney(oldJourney));
  await storeUnusedCopy(saved);
  await service.confirmParking(plan.id);
  const refreshed=await service.replan();
  assert.ok(refreshed.journey.input.knownParking.some(p=>p.point.id===f.P.id&&p.permissions.some(r=>r.confirmed)),
    'manual replan retains explicit parking confirmation');
  const ready=refreshed.journey.result.plans.find(p=>p.status==='ready');assert.ok(ready);
  assert.equal(values.get('profile.v1'),profileBefore);
  await service.start(ready.id);
  await service.abandon();assert.equal(values.get('profile.v1'),profileBefore,'cancel before any steps leaves vehicle defaults unchanged');
  await assert.rejects(service.start(ready.id),/重新确认/);
  await service.clearFinished();
  assert.equal(await service.active(),null);
  assert.equal(await new service.constructor().needsConfirmation(refreshed),true,'clearing the finished record cannot revive an old trip');
  await assert.rejects(service.replan(),/重新确认/);
  await storeUnusedCopy(refreshed);
  await service.start(ready.id);
  let active=await service.active();
  const {steps}=active.execution;
  const stops=destinationRanges(steps);
  assert.deepEqual(stops.flatMap(s=>steps.slice(s.start,s.end)),steps);
  const first=stops[0];
  const describe=(s,index=s.start)=>describeDestination(steps,s,active.execution.plan,new Map(),active.roadsidePointIds||[],index);
  assert.equal(describe(first).destination,f.P.name);
  assert.equal(describe(first).confirm,'停好电瓶车后确认');
  const beforeBike=values.get('journey.active.v2');
  await service.openMap(describe(first).navigation[0].step,active);
  assert.equal(navigation[0].vehicleType,2);
  assert.equal(values.get('journey.active.v2'),beforeBike);
  // A pre-upgrade progress snapshot can have already ridden to the parking reference.
  await service.completeStep(); await service.completeStep(); active=await service.active();
  assert.equal(describe(first,active.execution.nextStepIndex).confirm,'停好电瓶车后确认');
  assert.deepEqual(describe(first,active.execution.nextStepIndex).navigation,[]);
  const advance=(index)=>service.completeDestination(active.tripId,active.execution.plan.id,index);
  const oldIndex=active.execution.nextStepIndex;
  active=await advance(oldIndex);
  await assert.rejects(advance(oldIndex),/进度已变化/);
  assert.equal(active.execution.nextStepIndex,first.end);
  assert.equal(active.execution.state.vehiclePointIds['bike-1'],f.P.id);
  const toTransit=stops[1], route=describe(toTransit);
  assert.deepEqual(route.navigation.map(n=>n.step.kind),['walk','ride']);
  assert.equal(route.navigation[0].step.from.id,f.P.id);
  assert.equal(route.navigation[1].step.from.id,f.boarding.id);
  assert.equal(route.navigation[1].step.to.id,f.alighting.id);
  const publicTransport=route.navigation[1].step;
  const beforeNavigation=values.get('journey.active.v2');
  await service.openMap(publicTransport,active);
  assert.equal(values.get('journey.active.v2'),beforeNavigation,'opening a map does not advance progress');
  assert.equal(navigation[1].vehicleType,3);
  await setPrivacyChoice('declined');
  const previousCalls=navigation.length;
  await assert.rejects(service.openMap(publicTransport,active),/隐私/);
  assert.equal(navigation.length,previousCalls);
  await setPrivacyChoice('accepted');
  deviceInfo.sdkApiVersion=20;
  assert.match(await service.openMap(publicTransport,active),/搜索/);
  assert.deepEqual(navigation.at(-1),{destinationName:publicTransport.to.name});
  assert.equal(values.get('journey.active.v2'),beforeNavigation);
  deviceInfo.sdkApiVersion=26;
  const transitPieces=steps.slice(toTransit.start,toTransit.end);
  const doubleRide=transitPieces.concat(transitPieces);
  assert.equal(destinationRanges(doubleRide).length,2,'each transfer station is a destination');
  while(active.status==='running'){
    const before=active.execution.nextStepIndex;
    const range=stops.find(s=>s.start<=before&&before<s.end);
    if(range.phase==='errand'){
      assert.equal(destinationProgressLabel(steps,before),'办事中');
      assert.equal(describe(range).confirm,'办完了，开始返程');
    }
    active=await advance(before);
    assert.equal(active.execution.nextStepIndex,range.end);
    if(range.phase==='errand') assert.equal(active.execution.state.phase,'return');
    if(active.status==='running') assert.equal(active.execution.nextStepIndex,JSON.parse(values.get('journey.active.v2')).execution.nextStepIndex);
    else {
      assert.equal(await service.active(),null);
      const ended=await repo.recoveryFacts();
      assert.deepEqual(ended.vehicles,[]);
      assert.equal(ended.completed,true);
      assert.equal(ended.stepIndex,range.end);
      assert.equal(service.planningState(),null);
    }
  }
  assert.equal(active.status,'completed');
  assert.equal(active.execution.state.vehiclePointIds['bike-1'],f.H.id);
  assert.deepEqual(await repo.loadProfile(),profile,'normal completion must not update the default or its timestamp');
  assert.equal(values.get('profile.v1'),profileBefore);
  console.log('PASS: actual O to H trip leaves the independently configured bike default at C');
  await assert.rejects(service.start(ready.id),/重新确认/);
  await assert.rejects(service.replan(),/重新确认/);
  await checkProfileChanges(profile);
  await storeUnusedCopy(refreshed);
  await checkEarlyDelivery(refreshed.journey);
  await checkProgressiveDelivery();
  await require('./walk-handoff.cjs')({service,repo,freshCalculation,destinationRanges,describeDestination,
    navigation,setPrivacyChoice,openFailingMap});
  const gateJourney=await checkBikeParkingGates();
  await checkRouteOffers(gateJourney);
  await checkExecutionMetrics(gateJourney);
  checkParkingUpgrade();
  await checkExpiryAndRecovery();
  await checkReturnedVehicles();
  await checkLegacyReplan();
  await checkReparkAfterReplan();
  await checkBothVehiclesMoving();
  await PreferencesRepository.eraseTripData({});
  assert.equal(values.size,0,'clear local data includes summaries and consumed-trip flags');
  await checkComparisonLifecycle(profile);
  await PreferencesRepository.eraseTripData({});
  await checkHostedReconsent(profile);
  console.log('PASS: V2 planning, safe switching, bike parking gates, navigation, restore and unchanged parking defaults (fixtures only)');
})().catch(e=>{console.error(e);process.exitCode=1});

// Exercise the actual native service and serialized Preferences, not a copy
// of the product experiment. No device, production data or live map requests.
async function checkComparisonLifecycle(profile) {
  const repo=new PreferencesRepository({});
  const planner=new service.constructor();
  const original=planWithPort;
  const settle=()=>new Promise(done=>setImmediate(done));
  try {
    await repo.savePlaces(inputTemplate.places);
    await repo.saveProfile(profile);
    planWithPort=async(input,source,options)=>{
      source.stationEntrances.push(f.pt('unused-station-entrance',31.013));
      const full=await core.planJourney(input,source,options);
      assert.ok(JSON.stringify(full.candidates).includes('unused-station-entrance'));
      full.result.gaps.push({kind:'route',detail:'没有路线'},
        {kind:'route',detail:'私有端点查询失败',fromPointId:'secret-branch'});
      return full;
    };
    const tripId='compact-fixture-'+(++nextTrip);
    await repo.saveTripContext({...inputTemplate,tripId});
    const saved=await planner.planTrip(tripId);
    const raw=values.get('journey.current.v2');
    const stored=JSON.parse(raw).journey;
    assert.ok(!raw.includes('unused-station-entrance'));
    assert.deepEqual(stored.candidates,JSON.parse(JSON.stringify(saved.journey.candidates)));
    assert.deepEqual(stored.candidates.gaps,[]);
    assert.deepEqual(stored.result.seedCoverage,[]);
    assert.deepEqual(stored.audit.rejected,[]);
    assert.ok(stored.result.gaps.every(g=>Object.keys(g).sort().join(',')==='detail,kind'));
    assert.deepEqual(stored.result.gaps.filter(g=>g.kind==='route'),[{kind:'route',detail:'查询失败'}]);
    assert.doesNotMatch(raw,/私有端点|secret-branch/);
    assert.ok(core.validSavedJourney(stored));
    console.log('PASS recent comparison excludes unused entrances and detailed rejected route endpoints');

    // Exercise the real core callbacks and service together, without timing assumptions.
    for (const kind of ['ebike','car']) {
      const before=values.get('journey.current.v2');
      const tripId='comparison-fixture-'+(++nextTrip);
      const goal=kind==='car'?inputTemplate.origin:inputTemplate.personGoal;
      const vehicle=inputTemplate.vehicles.find(v=>v.kind===kind);
      await repo.saveTripContext({...inputTemplate,tripId,personGoal:goal,
        vehicles:[{...vehicle,currentPlaceId:f.O.id,goalPlaceId:goal.placeId}]});
      const source=f.gatewayPort();
      if (kind==='car') {
        source.parkingNear=async point=>point.id===f.D.id?[{point:f.Q,source:'destination',stationIds:[],
          permissions:[{kind:'car',confirmed:true,evidence:'provider-car'}]}]:[];
        source.quotes.push(f.road('drive',f.O,f.Q,900,4200),f.road('walk',f.Q,f.D,100,80),
          f.road('walk',f.D,f.Q,100,80),f.road('drive',f.Q,f.O,910,4200));
      }
      planWithPort=(input,_,options)=>core.planJourney(input,source,options);
      const previews=[];
      const stop=planner.subscribePlanning(s=>{
        if(s.phase==='early') previews.push({saved:s.saved,stored:values.get('journey.current.v2')});
      });
      const final=await planner.planTrip(tripId);
      stop();
      assert.deepEqual(previews.map(r=>r.saved.journey.presentations.length),[1,2],kind);
      assert.ok(previews.every(r=>r.saved.calculationId===final.calculationId && r.stored===before));
      const pair=previews[1].saved;
      const [first,second]=pair.journey.presentations;
      assert.equal(first.planId,previews[0].saved.journey.presentations[0].planId);
      assert.ok(first.canStart && second.canStart);
      assert.equal(!!second.directDrive?.complete,kind==='car');
      assert.ok(core.validSavedJourney((await planner.load()).journey));
      await planner.start(second.planId,pair);
      const active=await planner.active();
      assert.equal(active.execution.plan.id,second.planId);
      assert.ok(f.hasMove(active.execution.plan,f.O,kind==='car'?f.Q:f.P,kind==='car'?'drive':'ebike'));
      await planner.abandon();
    }
    console.log('PASS native service receives both audited previews for bike and car from the real planner');

    {
      const before=values.get('journey.current.v2');
      const tripId='cancel-fixture-'+(++nextTrip);
      await repo.saveTripContext({...inputTemplate,tripId});
      const progress=()=>{}, joinedProgress=()=>{};
      let entered, release;
      const waiting=new Promise(resolve=>{entered=resolve;});
      const gate=new Promise(resolve=>{release=resolve;});
      const source=f.gatewayPort();
      const routes=source.routes.bind(source);
      let requests=0;
      source.routes=async request=>{requests++;entered();await gate;return routes(request);};
      planWithPort=(input,_,options)=>core.planJourney(input,source,options);
      const preparing=planner.planTrip(tripId,progress);
      const stopOld=planner.cancelWaitFor(progress);
      stopOld();
      await assert.rejects(preparing,/取消/);
      assert.equal(requests,0);
      const run=planner.planTrip(tripId,progress);
      const stop=planner.cancelWaitFor(progress);
      const joined=planner.planTrip(tripId,joinedProgress);
      const stopJoined=planner.cancelWaitFor(joinedProgress);
      await waiting;
      stopOld();
      assert.equal(planner.planningState().phase,'planning');
      stop();
      assert.equal(planner.planningState().phase,'planning','another observer still owns the wait');
      const sent=requests;
      stopJoined();
      assert.equal(planner.planningState().phase,'failed');
      assert.equal(planner.planningState().saved,null);
      const cancelled=Promise.all([assert.rejects(run,/取消/),assert.rejects(joined,/取消/)]);
      release();
      await cancelled;
      assert.equal(requests,sent,'no further queries after explicit stop');
      assert.equal(values.get('journey.current.v2'),before);
      console.log('PASS stop waiting cancels only that request, including before its first provider call');
    }

    const car=inputTemplate.vehicles.find(v=>v.kind==='car');
    const runs=[];
    const unlisten=planner.subscribePlanning(state=>{if(state.phase==='complete')runs.push(state.saved.calculationId);});
    async function launch() {
      const tripId='drive-fixture-'+(++nextTrip);
      await repo.saveTripContext({...inputTemplate,tripId,vehicles:[{...car,currentPlaceId:f.O.id,goalPlaceId:f.H.id}]});
      const source=new f.FixturePort();
      source.quotes=[f.road('drive',f.O,f.H,900,4200),f.transit(f.H,f.D,1200),f.transit(f.D,f.H,1200),
        f.road('drive',f.O,f.D,1380,10000),f.road('drive',f.D,f.H,1260,7000)];
      let release,entered=false;
      const gate=new Promise(resolve=>{release=resolve;});
      const routes=source.routes.bind(source);
      source.routes=async request=>{
        if(request.mode==='drive'&&request.to.id===f.D.id) {
          entered=true;
          assert.equal(planner.planningState().phase,'complete');
          assert.equal(JSON.parse(values.get('journey.current.v2')).tripId,tripId);
          await gate;
        }
        return routes(request);
      };
      planWithPort=(input,_,options)=>core.planJourney(input,source,options);
      const pending=planner.planTrip(tripId);
      let timer;
      const result=await Promise.race([pending,new Promise((_,reject)=>{
        timer=setTimeout(()=>reject(new Error('optional drive blocked primary')),3000);
      })]).finally(()=>clearTimeout(timer));
      assert.ok(entered);
      assert.equal(result.journey.result.directDrive,undefined);
      assert.ok(result.journey.presentations.some(p=>p.canStart));
      return {result,release,source};
    }
    const a=await launch();
    const before=values.get('journey.current.v2');
    a.release();await settle();
    assert.equal(planner.planningState().saved.journey.result.directDrive.drivingSec,2640);
    assert.equal(values.get('journey.current.v2'),before);
    assert.equal((await planner.load()).journey.result.directDrive,undefined);
    assert.deepEqual(runs,[a.result.calculationId,a.result.calculationId]);
    const b=await launch(), c=await launch();
    b.release();await settle();
    assert.equal(planner.planningState().saved.calculationId,c.result.calculationId);
    assert.equal(planner.planningState().saved.journey.result.directDrive,undefined);
    const selected=c.result.journey.presentations.find(p=>p.canStart);
    await planner.start(selected.planId,c.result);
    c.release();await settle();
    assert.equal((await planner.active()).execution.plan.id,selected.planId);
    assert.equal(c.result.journey.result.directDrive,undefined);
    assert.ok([b,c].every(run=>!run.source.calls.some(q=>q.mode==='drive'&&q.from.id===f.D.id)));
    assert.deepEqual(runs.slice(2),[b.result.calculationId,c.result.calculationId]);
    unlisten();
    await planner.abandon();
    console.log('PASS delayed car estimate cannot block start, change a newer trip, or persist after reopening');
  } finally {
    planWithPort=original;
    planner.retire();
  }
}

// A running planner outlives the page. Do not keep querying the provider after a
// foreground recheck finds that the hosted agreements are no longer accepted.
async function checkHostedReconsent(profile) {
  const db=new PreferencesRepository({});
  const planner=new service.constructor();
  const config=require(path.join(ets,'config/PrivacyPublication.ets'));
  const {hostedSession}=require(path.join(ets,'application/HostedPrivacy.ets'));
  const Entry=require(path.join(ets,'entryability/EntryAbility.ets')).default;
  const originalMode=config.HUAWEI_HOSTED, originalPlan=planWithPort;
  const ability=new Entry();
  ability.context={};
  config.HUAWEI_HOSTED=true;
  ability.onCreate({},{});
  ability.onWindowStageCreate({loadContent:(url,done)=>done({code:0})});
  ability.onForeground();
  try {
    assert.equal(hostedSession.ready(),true);
    await db.savePlaces(inputTemplate.places);
    await db.saveProfile(profile);
    const id='hosted-recheck';
    await db.saveTripContext({...inputTemplate,tripId:id});
    let started,release,queries=0;
    const entered=new Promise(done=>{started=done;});
    const hold=new Promise(done=>{release=done;});
    planWithPort=async(input,source,options)=>{
      started(options);
      await hold;
      const routes=source.routes.bind(source);
      source.routes=async(...args)=>{queries++;return routes(...args);};
      return originalPlan(input,source,options);
    };
    const pending=planner.planTrip(id);
    const options=await Promise.race([entered,pending]);
    ability.onBackground();
    ability.onForeground();
    assert.equal(options.isCancelled(),false,'unchanged consent keeps the current comparison');
    ability.onBackground();
    privacyManager.statement=2;
    ability.onForeground();
    assert.equal(hostedSession.ready(),false);
    release();
    await assert.rejects(pending,/取消|cancel/i);
    assert.equal(queries,0,'a pending comparison must not request new routes after consent lapses');
    assert.equal(values.has('journey.current.v2'),false,'late results are not persisted');
    assert.deepEqual(await db.loadProfile(),profile,'invalidation preserves independent user defaults');
    await assert.rejects(planner.planTrip(id),/协议|隐私/);
    assert.equal(queries,0,'a direct retry cannot start a planner while waiting for both agreements');
    ability.onBackground();
    privacyManager.statement=1;
    ability.onForeground();
    assert.equal(hostedSession.ready(),true);
    const fresh=await planner.planTrip(id);
    assert.ok(queries>0 && fresh.journey.presentations.length>0,'re-signing allows a fresh run for the same input');
    const before=queries;
    ability.onBackground();
    privacyManager.statement=2;
    ability.onForeground();
    // Replan reads a local snapshot before it queues work. An old tap must
    // not turn into a fresh request when consent returns during that read.
    const blocked=planner.replan(undefined,fresh);
    ability.onBackground();
    privacyManager.statement=1;
    ability.onForeground();
    await assert.rejects(blocked,/协议|隐私/);
    assert.equal(queries,before,'a tap from a blocked screen cannot reach the gateway after signing');
    await planner.replan(undefined,fresh);
    assert.ok(queries>before,'a new tap can replan');
    console.log('PASS hosted agreement changes cancel pending route work, preserve defaults and allow a clean retry');
  } finally {
    planWithPort=originalPlan;
    privacyManager.statement=1;
    config.HUAWEI_HOSTED=originalMode;
    ability.onDestroy();
    planner.retire();
    await PreferencesRepository.eraseTripData({}); // Stop simulated retention timers on assertion failure too.
  }
}

async function readMetrics() {
  const {pilotMetrics}=require(path.join(ets,'application/PilotMetrics.ets'));
  await pilotMetrics.enabled(); // Wait for earlier optional writes without creating a report.
  const state=JSON.parse(storeByName('twv_pilot_v2').get('local.v2'));
  const total=(name,bucket)=>state.days.flatMap(day=>day.counts).filter(c=>c.name===name&&
    (bucket===undefined||bucket===c.bucket)).reduce((sum,c)=>sum+c.count,0);
  return {state,total};
}

async function checkExecutionMetrics(template) {
  const {pilotMetrics}=require(path.join(ets,'application/PilotMetrics.ets'));
  const {adoption}=require(path.join(ets,'application/PilotExecution.ets'));
  const {recovery}=require(path.join(ets,'application/RecoveryService.ets'));
  const {pilotDiagnostic}=require(path.join(ets,'application/PilotDiagnostic.ets'));
  const choose=(times,walks)=>{
    const plans=times.map((time,i)=>({id:String(i),totals:{walkingM:walks[i]}}));
    const views=times.map((time,i)=>({planId:String(i),canStart:true,comparedTimeSec:time,timeBasis:'travelOnly'}));
    return adoption({presentations:views,result:{plans}},plans.at(-1));
  };
  assert.equal(choose([100],[null]).preference,'only');
  assert.equal(choose([100,null],[200,20]).preference,'unknown');
  assert.equal(choose([100,100],[200,200]).preference,'both');
  assert.equal(choose([100,100],[200,300]).preference,'fastest');
  assert.deepEqual(choose([100,400],[600,400]),{rank:2,preference:'leastWalk',tradeoff:'le5.le200'});
  assert.deepEqual(choose([100,150,1000],[600,50,100]),{rank:3,preference:'other',tradeoff:'le15.le500'});
  assert.equal(choose([100,1001],[600,50]).tradeoff,'gt15.gt500');
  await pilotMetrics.clear();
  pilotMetrics.record('home_view','idle.empty');
  pilotMetrics.record('planning_entry','home');
  pilotMetrics.record('confirm_view','new');
  const selected={...await freshCalculation(),journey:template};
  await repo.saveJourneyV2(JSON.stringify(selected));
  pilotMetrics.record('plan_view','many.final');
  const plan=template.result.representatives.find(core.directBikeRoundTrip);
  failNextKey='journey.active.v2';
  await assert.rejects(service.start(plan.id,selected),/fixture write failed/);
  assert.equal((await readMetrics()).total('trip_started'),0);
  await service.start(plan.id,selected);
  let active=await service.active();
  const mark={...f.P,id:'private-marker',name:'private marker label'};
  const progress=(gate)=>service.completeDestination(active.tripId,active.execution.plan.id,
    active.execution.nextStepIndex,gate);
  failNextKey='journey.active.v2';
  await assert.rejects(progress({gate:'2号口',position:mark}),/fixture write failed/);
  assert.equal((await readMetrics()).total('stage_completed'),0);
  active=await progress({gate:'2号口',position:mark});
  const ride=active.execution.steps.find(s=>s.kind==='ride');
  await assert.rejects(openFailingMap(ride,active),/暂未打开花瓣地图（1002600002）.*行程选项/);
  assert.match(pilotDiagnostic.summary('navigation'),/1002600002/);
  assert.doesNotMatch(pilotDiagnostic.summary('navigation'),/private destination/);
  await service.openMap(ride,active);
  const editNote=async()=>recovery.updateFact((await recovery.read()).revision,{vehicleId:'bike-1',note:'private note'});
  failNextKey='recovery.v3';
  await assert.rejects(editNote(),/fixture write failed/);
  await editNote();
  await editNote();
  await assert.rejects(recovery.updateFact('stale',{vehicleId:'bike-1',note:'ignored'}),/已变/);
  while(active.status==='running') active=await progress();
  const {state,total}=await readMetrics();
  for (const area of ['start','progress','recovery']) assert.equal(total('storage_failed',area),1,area);
  for (const metric of ['first_trip_started','first_trip_finished','trip_started','plan_adopted','adopt_preference',
    'trip_finished','navigation_opened','navigation_failed','vehicle_pickup_confirmed']) assert.equal(total(metric),1,metric);
  assert.equal(total('parking_recorded','note'),1);
  assert.equal(total('parking_recorded','both'),1);
  assert.equal(total('stage_completed'),active.execution.steps.length);
  assert.equal(total('stage_completed','errand.errand'),1);
  assert.equal(total('vehicle_pickup_confirmed','bike'),1,'ignore the initial pickup at the origin');
  for (const part of ['start','park','errand','return','pickup','finish']) assert.equal(total('pickup_flow',part),1,part);
  for (const part of ['adopted','start']) assert.equal(total('intention',part),1,part);
  for (const part of ['start','finish']) assert.equal(total('activation',part),1,part);
  assert.equal(total('quality','new.twoOther.adopted'),1);
  assert.equal(state.running,undefined);
  assert.equal(state.pickup,undefined);
  const raw=JSON.stringify(state);
  for (const forbidden of ['private','2号口',f.P.name,plan.id,selected.tripId,selected.calculationId]) {
    assert.ok(!raw.includes(forbidden),'metrics cannot store '+forbidden);
  }
  const next=await freshCalculation();
  await service.start(next.journey.presentations[0].planId,next);
  active=await service.active();
  active=await progress();
  await service.abandon(active);
  const manual=await freshCalculation();
  await service.start(manual.journey.presentations[0].planId,manual);
  await recovery.updateFact((await recovery.read()).revision,{vehicleId:'bike-1',task:'done',status:'atGoal'});
  await recovery.end((await recovery.read()).revision,true);
  const final=await readMetrics();
  assert.equal(final.total('trip_ended_early','outbound.pending'),1);
  assert.equal(final.total('trip_finished'),1);
  assert.equal(final.total('trip_manual_finish'),1);
  assert.equal(final.total('first_trip_started'),1);
  assert.equal(final.total('first_trip_finished'),1);
  assert.equal(final.state.running,undefined);
  assert.equal(final.state.pickup,undefined);
  console.log('PASS: execution counters follow successful commits, temporary retrieval, navigation and each end type');
}

async function checkBothVehiclesMoving() {
  await PreferencesRepository.eraseTripData({});
  const db=new PreferencesRepository({});
  const planner=new service.constructor();
  const defaults=[{vehicleId:'bike',kind:'ebike',goalPlaceId:f.H.id},{vehicleId:'car',kind:'car',goalPlaceId:f.G.id}];
  const profile={profileId:'two-moving',vehicles:defaults,knownParkingPlaceIds:[],updatedAtSec:1};
  const places=f.input().points.map(place);
  await db.savePlaces(places);
  await db.saveProfile(profile);
  await db.saveTripContext({tripId:'both',sessionId:'local',providerId:'huaweimapkit',places,
    origin:place(f.O),errand:place(f.D),personGoal:place(f.E),departureTimeSec:Date.now()/1000,
    parkingConfirmations:[],knownParkingPlaceIds:[],vehicles:defaults.map(v=>({...v,
      currentPlaceId:v.kind==='car'?f.C.id:f.O.id,usableThisTrip:true}))});
  const original=planWithPort;
  planWithPort=(input,_port,options)=>{
    const roads=new f.FixturePort();
    roads.routes=async ({mode,from,to,departureTimeSec})=>{
      if (mode==='transit') return [];
      const meters=Math.round(Math.abs(from.lat-to.lat)*111000);
      const speed=mode==='drive'?15:mode==='cycling'?5:1.3;
      return [{...f.road(mode,from,to,Math.ceil(meters/speed),meters),departureTimeSec}];
    };
    return core.planJourney(input,roads,options);
  };
  try {
    const saved=await planner.planTrip('both');
    const choice=saved.journey.presentations.find(card=>card.canStart);
    assert.ok(choice,'a complete two-vehicle option must survive into the application');
    await planner.start(choice.planId,saved);
    let active=await planner.active();
    const beforeWalk=navigation.length;
    while (active.status==='running') {
      const before=active.execution.nextStepIndex;
      if (before===active.execution.steps.length-1) {
        const lastWalk=active.execution.steps[before];
        assert.equal(lastWalk.kind,'walk');
        await planner.openMap(lastWalk,active);
      }
      active=await planner.completeDestination(active.tripId,choice.planId,before);
      assert.ok(active.execution.nextStepIndex>before);
    }
    assert.equal(navigation.length,beforeWalk+1);
    assert.equal(navigation.at(-1).vehicleType,1);
    assert.deepEqual(navigation.at(-1).destinationPosition,{latitude:f.E.lat,longitude:f.E.lng});
    assert.equal(active.status,'completed');
    assert.deepEqual(active.execution.state,{phase:'return',personPointId:f.E.id,vehiclePointIds:{bike:f.H.id,car:f.G.id}});
    assert.equal(await planner.active(),null);
    assert.deepEqual((await db.recoveryFacts()).vehicles,[]);
    assert.deepEqual(await db.loadProfile(),profile);
    console.log('PASS: two moving vehicles, separate goals, final walk, cleared progress and unchanged defaults');
  } finally { planWithPort=original; }
}

function checkParkingUpgrade() {
  const {sweep}=require(path.join(ets,'storage/RetainedData.ets'));
  const at=Date.now();
  const location=p=>({...place(p),acquiredAtMs:at-1000,expiresAtMs:at+600000});
  const shared=location(f.H),old=location(f.P),current=location(f.C);
  const profile={profileId:'fixture',vehicles:[{vehicleId:'bike-1',kind:'ebike',goalPlaceId:shared.placeId}],
    homePlaceId:shared.placeId,knownParkingPlaceIds:[],updatedAtSec:2};
  const vehicle={id:'bike-1',kind:'ebike',status:'parked',point:old,reference:shared,gate:'旧口',
    note:'旧备注',noteAtMs:at-1000,parkingId:'old-stop',writtenPlaceId:old.placeId};
  const ended={state:'ended',tripId:'expired-trip',completed:false,revision:'old',task:'pending',
    vehicles:[vehicle],origin:old,canPlan:false,missing:[],stepIndex:4,confirmedAtMs:at-1000};
  for (const mode of ['summary','notes-only','in-progress','bad-history']) {
    const valid=mode==='in-progress';
    const facts=valid?{...ended,state:'needsReview',origin:current,vehicles:[
      {id:'bike-1',kind:'ebike',status:'pendingPickup',point:current,gate:'新口',reference:current,note:'本趟备注'}]}:
      mode==='notes-only'?{...ended,onlyNotes:true}:ended;
    const entries=new Map([['retention.version',3],['profile.v1',JSON.stringify(profile)],
      ['places.v1',JSON.stringify([shared,current,old])],['recovery.v3',JSON.stringify(facts)],
      ['parking.kept.v1',mode==='bad-history'?'{bad':JSON.stringify([{key:'history',vehicle}])]]);
    const result=sweep(entries,at,true,false);
    assert.equal(result.changed,true);
    assert.equal(entries.has('parking.kept.v1'),false);
    assert.deepEqual(JSON.parse(entries.get('profile.v1')),profile);
    assert.deepEqual(JSON.parse(entries.get('places.v1')).map(p=>p.placeId),valid?[f.H.id,f.C.id]:[f.H.id]);
    assert.doesNotMatch(JSON.stringify([...entries]),/旧备注|旧口|old-stop/);
    if(mode==='notes-only') assert.equal(entries.has('recovery.v3'),false);
    else {
      const after=JSON.parse(entries.get('recovery.v3'));
      if(valid) {
        assert.equal(after.vehicles[0].note,'本趟备注');
        assert.equal(after.vehicles[0].point.placeId,f.C.id);
        assert.equal(after.vehicles[0].gate,'新口');
      } else {
        assert.deepEqual(after.vehicles,[]);
        assert.equal(after.state,'ended');
        assert.equal(after.confirmedAtMs,ended.confirmedAtMs);
        assert.equal(after.stepIndex,4);
        assert.equal(after.origin,undefined);
      }
    }
    const clean=Array.from(entries);
    assert.equal(sweep(entries,at,true,false).changed,false);
    assert.deepEqual(Array.from(entries),clean);
  }
  console.log('PASS: 1.0.11 upgrade purges retained and malformed history, protects live parking and shared defaults');
}

async function checkExpiryAndRecovery() {
  await PreferencesRepository.eraseTripData({});
  const {recovery}=require(path.join(ets,'application/RecoveryService.ets'));
  const database=new PreferencesRepository({});
  const planner=new service.constructor();
  const realNow=Date.now;
  let now=realNow();
  Date.now=()=>now;
  try {
    const leaseEnd=now+40000;
    const current=p=>({...place(p),origin:'provider',source:'map',acquiredAtMs:now,
      expiresAtMs:now<leaseEnd && (p.id===f.O.id || p.id===f.P.id)?leaseEnd:now+86400000});
    const input=f.input();
    const vehicles=input.vehicles.map(v=>({vehicleId:v.id,kind:v.kind,currentPlaceId:v.currentPointId,
      goalPlaceId:v.goalPointId,usableThisTrip:true}));
    const places=input.points.map(current);
    await database.savePlaces(places);
    await database.saveProfile({profileId:'only-local',vehicles,knownParkingPlaceIds:[],updatedAtSec:now/1000});
    await database.saveTripContext({tripId:'expires',sessionId:'only-local',providerId:'huaweimapkit',
      origin:current(f.O),errand:current(f.D),personGoal:current(f.H),vehicles,places,
      departureTimeSec:now/1000,parkingConfirmations:[],knownParkingPlaceIds:[]});
    const saved=await planner.planTrip('expires');
    assert.equal(saved.expiresAtMs,leaseEnd,'an older/shorter input bounds the whole route');
    const plan=saved.journey.result.representatives.find(core.directBikeRoundTrip);
    await planner.start(plan.id,saved);
    let executing=await planner.active();
    while(executing.execution.state.phase!=='return') {
      executing=await planner.completeDestination(executing.tripId,executing.execution.plan.id,
        executing.execution.nextStepIndex,bikeParkingGate(executing)?{gate:'2号口'}:undefined);
    }
    const previousStep=executing.execution.steps[executing.execution.nextStepIndex];
    const parked=await recovery.read();
    assert.equal(parked.task,'done');
    assert.equal(parked.vehicles.find(v=>v.kind==='car').status,'atGoal');
    assert.equal(parked.vehicles.find(v=>v.kind==='ebike').status,'pendingPickup');
    const note='虚构蓝柱附近';
    await recovery.updateFact(parked.revision,{vehicleId:'bike-1',note});
    await assert.rejects(recovery.updateFact(parked.revision,{vehicleId:'bike-1',note:''}),/已变/);
    now=leaseEnd-1;
    // A 1.0.2 install could leave a finished V1 pointer alongside the current V2 execution.
    for (const state of ['completed','abandoned']) {
      values.set('activeTrip.v1',JSON.stringify({tripId:'older'}));
      values.set('trip.older.progress.v1',JSON.stringify({state,tripId:'older'}));
      const stillCurrent=await recovery.read();
      assert.equal(stillCurrent.task,'done');
      assert.equal(stillCurrent.state,'live');
      assert.equal(stillCurrent.vehicles.find(v=>v.kind==='ebike').status,'pendingPickup');
      assert.equal(values.has('activeTrip.v1'),false);
    }
    // Verify an actual pre-expiry V2 shape, without the new recovery projection or group clock.
    const backup=new Map(values);
    const oldActive=JSON.parse(values.get('journey.active.v2'));
    delete oldActive.acquiredAtMs;
    delete oldActive.expiresAtMs;
    delete oldActive.goals;
    values.delete('recovery.v3');
    values.delete('retention.version');
    values.set('journey.active.v2',JSON.stringify(oldActive));
    values.set('activeTrip.v1',JSON.stringify({tripId:'history-only'}));
    values.set('trip.history-only.progress.v1',JSON.stringify({state:'completed'}));
    const migrated=await new PreferencesRepository({},'pre-103').recoveryFacts();
    assert.equal(migrated.state,'needsReview');
    assert.equal(migrated.task,'done');
    assert.equal(migrated.vehicles.find(v=>v.kind==='ebike').status,'pendingPickup');
    values.clear();
    for (const [key,value] of backup) values.set(key,value);
    const cold=new PreferencesRepository({},'cold-same-test-file');
    assert.equal((await cold.currentExecution()).execution.nextStepIndex,executing.execution.nextStepIndex);
    assert.equal((await cold.recoveryFacts()).vehicles.find(v=>v.kind==='ebike').note,note);
    assert.ok(!((await recovery.summary()).includes(note)),'summary cannot export the note');
    now=leaseEnd;
    const expired=await recovery.read();
    assert.equal(expired.state,'needsReview');
    assert.equal(expired.task,'done');
    const bike=expired.vehicles.find(v=>v.kind==='ebike');
    assert.equal(bike.note,note);
    assert.equal(bike.gate,undefined);
    assert.equal(bike.reference,undefined);
    assert.equal(expired.personGoal.placeId,f.H.id,'an independently valid destination remains usable');
    assert.equal(await planner.active(),null);
    assert.equal(await planner.load(),null);
    assert.equal(await database.loadPlace(f.O.id),null);
    assert.deepEqual((await database.loadProfile()).vehicles.find(v=>v.kind==='ebike'),
      {vehicleId:'bike-1',kind:'ebike',goalPlaceId:f.H.id},'an expired old current location cannot replace or erase an independent default');
    assert.equal(JSON.stringify([...values]).includes(f.O.name),false,'no stale label or copied source ID in persistent data');
    await assert.rejects(planner.openMap(previousStep,executing),/失效/);
    await assert.rejects(planner.start(plan.id,saved));
    await assert.rejects(database.saveExecutionV2(JSON.stringify(executing)),/失效/);
    await database.savePlaces([current(f.P),current(f.D),current(f.H)]);
    const resumeInput={originId:f.D.id,personGoalId:f.H.id,vehicles:[{vehicleId:'bike-1',kind:'ebike',
      currentPlaceId:f.P.id,goalPlaceId:f.H.id,usableThisTrip:true}]};
    const next=await planner.planRemaining(expired.revision,resumeInput);
    const choice=next.journey.result.representatives.find(p=>p.status==='ready');
    assert.ok(choice,'can plan a real return starting at the confirmed person position');
    assert.ok(!choice.actions.some(a=>a.kind==='errand'));
    assert.deepEqual(next.settledVehicles.map(v=>v.id),['car-1']);
    await planner.start(choice.id,next);
    assert.equal((await recovery.read()).vehicles.find(v=>v.id==='bike-1').note,note);
    let currentTrip=await planner.active();
    while(currentTrip.status==='running') currentTrip=await planner.completeStep();
    const finished=await recovery.read();
    assert.equal(finished.state,'ended');
    assert.deepEqual(finished.vehicles,[]);
    assert.equal(await planner.active(),null);
    assert.equal(await planner.load(),null,'the completed remaining-route cache is discarded');
    assert.equal(planner.planningState(),null);
    assert.equal(await database.loadPlace(f.P.id),null,'actual parking-only point is no longer needed');
    assert.ok(!JSON.stringify([...values]).includes(note),'pickup consumes the independent note');
    await recovery.withdrawMapData();
    assert.equal((await recovery.read()).task,'done');
    assert.ok(!JSON.stringify([...values]).includes(f.P.name));
    await assert.rejects(database.savePlaces([current(f.P)]),/已更新/);
    const reopened=new PreferencesRepository({});
    await reopened.savePlaces([current(f.P)]);
    now-=10000;
    assert.equal(await reopened.loadPlace(f.P.id),null,'a backwards clock cannot extend an old result');
    now+=10000;
    assert.equal(await reopened.loadPlace(f.P.id),null,'restoring the clock does not revive an old result');
    const observed=current(f.P);
    await reopened.savePlaces([observed]);
    await reopened.observePlaces([{...observed,expiresAtMs:now+1000}]);
    assert.equal(await reopened.loadPlace(f.P.id),null,'a newly known shorter limit invalidates the older copy immediately');
    const afterUpdate={...current(f.P),label:'old-site-label'};
    await reopened.savePlaces([afterUpdate]);
    await reopened.observePlaces([{...afterUpdate,label:'corrected-site-label'}]);
    assert.equal(await reopened.loadPlace(f.P.id),null,'an updated provider place cannot inherit the prior selection');
    assert.ok(!JSON.stringify([...values]).includes('old-site-label'));
    await assert.rejects(reopened.savePlaces([{...observed,acquiredAtMs:undefined}]),/失效/);
    await PreferencesRepository.eraseTripData({});
    values.set('places.v1',JSON.stringify([{...place(f.P),source:undefined,acquiredAtMs:undefined,placeId:'parking-note-old',label:'mixed-old-secret'}]));
    values.set('trip.old.context.v1','mixed-old-secret');
    values.set('draft.old.v1','mixed-old-secret');
    values.set('journey.active.v2','{bad');
    const legacy=new PreferencesRepository({},'legacy-file');
    assert.equal((await legacy.recoveryFacts()).state,'needsReview');
    assert.ok(!JSON.stringify([...values]).includes('mixed-old-secret'));
    console.log('PASS: cold restart, cutoff, same-bike note, return-only recovery, withdrawal, rollback and damaged migration');
  } finally { Date.now=realNow; }
}

async function checkReturnedVehicles() {
  await PreferencesRepository.eraseTripData({});
  const {recovery}=require(path.join(ets,'application/RecoveryService.ets'));
  const db=new PreferencesRepository({});
  await db.guard(); // Recheck after the preceding fixture restored the system clock.
  const planner=new service.constructor();
  const now=Date.now();
  const location=p=>({...place(p),expiresAtMs:now+86400000});
  const vehicle={vehicleId:'bike-1',kind:'ebike',currentPlaceId:f.O.id,goalPlaceId:f.H.id,usableThisTrip:true};
  const profile={profileId:'only-local',vehicles:[{vehicleId:'bike-1',kind:'ebike',goalPlaceId:f.O.id}],
    knownParkingPlaceIds:[],updatedAtSec:now/1000};
  const facts={revision:'confirmed',tripId:'same-trip',state:'needsReview',reason:'',task:'done',stepIndex:5,
    confirmedAtMs:now,missing:[],canPlan:true,origin:location(f.H),personGoal:location(f.E),vehicles:[
      {id:'bike-1',kind:'ebike',status:'atGoal',goal:location(f.H),confirmedAtMs:now}]};
  async function seed() {
    await db.savePlaces([location(f.O),location(f.H),location(f.E)]);
    await db.saveProfile(structuredClone(profile));
    await db.editRecords(data=>{
      data.delete('journey.active.v2');
      data.set('recovery.v3',JSON.stringify(facts));
    });
  }
  const originalPort=planWithPort;
  planWithPort=async(input,_port,options)=>{
    const p=new f.FixturePort();
    p.quotes=[f.road('walk',f.H,f.E,120,160),f.road('cycling',f.D,f.E,100,200)];
    return core.planJourney(input,p,options);
  };
  try {
    for (const [stopEarly,knownGoal] of [[false,true],[true,true],[false,false],[true,false]]) {
      await seed();
      if (!knownGoal) {
        const missing=structuredClone(facts);
        delete missing.vehicles[0].goal;
        await db.editRecords(data=>data.set('recovery.v3',JSON.stringify(missing)));
      }
      const saved=await planner.planRemaining((await recovery.read()).revision,
        {originId:f.H.id,personGoalId:f.E.id,vehicles:[]});
      await planner.start(saved.journey.result.representatives[0].id,saved);
      const start=await recovery.read();
      assert.equal(start.vehicles[0].goal?.placeId,knownGoal?f.H.id:undefined);
      if(stopEarly) await recovery.end(start.revision);
      else await planner.completeStep();
      assert.deepEqual(await db.loadProfile(),profile,'neither a verified nor a missing settled vehicle goal changes its default');
      assert.equal(await planner.active(),null);
      assert.deepEqual((await recovery.read()).vehicles,[]);
      assert.equal(await planner.load(),null);
    }
    for (const action of ['pickup','discard','different-profile']) {
      await seed();
      await db.savePlaces([location(f.P)]);
      await recovery.updateFact((await recovery.read()).revision,{vehicleId:'bike-1',placeId:f.P.id});
      const parked=await recovery.read();
      assert.equal(parked.vehicles[0].status,'parked');
      assert.ok(parked.vehicles[0].parkingId);
      await recovery.updateFact(parked.revision,{vehicleId:'bike-1',note:'小树林'});
      await assert.rejects(recovery.end(parked.revision),/已变/);
      assert.equal((await recovery.read()).vehicles[0].note,'小树林');
      if(action==='pickup') {
        await recovery.updateFact((await recovery.read()).revision,{vehicleId:'bike-1',status:'withPerson'});
        assert.equal((await recovery.read()).vehicles[0].note,undefined);
      }
      if(action==='different-profile') {
        const edited=await db.loadProfile();
        edited.vehicles[0].goalPlaceId=f.E.id;
        await db.saveProfile(edited);
      }
      await assert.rejects(recovery.end((await recovery.read()).revision,true),/核对/);
      await recovery.end((await recovery.read()).revision);
      const summary=await recovery.read();
      assert.equal(summary.state,'ended');
      assert.deepEqual(summary.vehicles,[]);
      assert.equal(summary.completed,false);
      assert.ok(!JSON.stringify([...values]).includes('小树林'));
      assert.equal((await db.loadProfile()).vehicles[0].goalPlaceId,action==='different-profile'?f.E.id:f.O.id);
      assert.equal(await db.loadPlace(f.P.id),null,'unreferenced parking copies are released');
      await assert.rejects(recovery.updateFact(summary.revision,{task:'pending'}),/没有可调整/);
      await assert.rejects(recovery.end(summary.revision),/没有需要结束/);
      await recovery.clearEnded(summary.revision);
      assert.equal((await recovery.read()).state,'empty');
    }
    await seed();
    await db.savePlaces([location(f.P),location(f.D)]);
    const changed=structuredClone(facts);
    changed.vehicles=[{id:'bike-1',kind:'ebike',status:'pendingPickup',point:location(f.P),reference:location(f.P),
      goal:location(f.E),parkingId:'original-parking',gate:'旧口',note:'本人写的柱号'}];
    await db.editRecords(data=>data.set('recovery.v3',JSON.stringify(changed)));
    const replanned=await planner.planRemaining((await recovery.read()).revision,
      {originId:f.D.id,personGoalId:f.E.id,vehicles:[{...vehicle,currentPlaceId:f.D.id,goalPlaceId:f.E.id}]});
    await planner.start(replanned.journey.result.representatives[0].id,replanned);
    const corrected=await recovery.read();
    assert.equal(corrected.vehicles[0].point.placeId,f.D.id);
    assert.equal(corrected.vehicles[0].gate,undefined);
    assert.equal(corrected.vehicles[0].note,'本人写的柱号');
    assert.equal(await db.loadPlace(f.P.id),null,'adopting a correction drops the old parking copy');
    await recovery.end(corrected.revision);
    assert.deepEqual((await recovery.read()).vehicles,[]);
    assert.equal(await planner.load(),null);
    assert.equal(await db.loadPlace(f.D.id),null,'a restored route cannot retain the corrected point');
    assert.deepEqual(await db.loadProfile(),profile);
    await seed();
    await db.savePlaces([location(f.P),location(f.D)]);
    const two=structuredClone(facts);
    two.vehicles=[{id:'bike-1',kind:'ebike',status:'parked',point:location(f.D),goal:location(f.E),note:'本人备注'},
      {id:'car-1',kind:'car',status:'parked',point:location(f.P),goal:location(f.O),note:'待排除车位'}];
    await db.editRecords(data=>data.set('recovery.v3',JSON.stringify(two)));
    const displayed=await recovery.read();
    const one=await planner.planRemaining(displayed.revision,{originId:f.D.id,personGoalId:f.E.id,
      vehicles:[{...vehicle,currentPlaceId:f.D.id,goalPlaceId:f.E.id},
        {vehicleId:'car-1',kind:'car',currentPlaceId:f.P.id,goalPlaceId:f.O.id,usableThisTrip:false}]});
    assert.deepEqual(await recovery.read(),displayed);
    const chosen=one.journey.result.representatives[0].id;
    failNextKey='recovery.v3';
    await assert.rejects(planner.start(chosen,one),/fixture write failed/);
    assert.deepEqual(await recovery.read(),displayed,'failed adoption must not drop either vehicle');
    assert.ok(await db.loadPlace(f.P.id));
    await planner.start(chosen,one);
    assert.equal((await recovery.read()).vehicles[0].note,'本人备注');
    assert.equal(await db.loadPlace(f.P.id),null,'omitted vehicle has no separate parking copy');
    assert.equal(values.has('parking.kept.v1'),false);
    assert.ok(!JSON.stringify([...values]).includes('待排除车位'));
    await recovery.end((await recovery.read()).revision);
    assert.ok(!JSON.stringify([...values]).includes('本人备注'));
    console.log('PASS: completion, early end and replan remove parking copies without changing independent defaults');
  } finally { planWithPort=originalPort; }
}

async function checkLegacyReplan() {
  await PreferencesRepository.eraseTripData({});
  const {recovery}=require(path.join(ets,'application/RecoveryService.ets'));
  const db=new PreferencesRepository({});
  const planner=new service.constructor();
  const tripId='legacy-return', vehicleId='bike-1', planId='old';
  const now=Date.now(), updatedAtSec=Math.floor(now/1000);
  const places=[f.O,f.P,f.D,f.H].map(p=>({...place(p),expiresAtMs:now+600000}));
  const vehicle={vehicleId,kind:'ebike',currentPlaceId:f.O.id,goalPlaceId:f.H.id,usableThisTrip:true};
  const actions=[
    {type:'pickup',vehicleId,placeId:f.O.id},
    {type:'ebike',vehicleId,fromPlaceId:f.O.id,toPlaceId:f.P.id},
    {type:'park',vehicleId,placeId:f.P.id},
    {type:'transit',fromPlaceId:f.P.id,toPlaceId:f.D.id},
    {type:'errand',placeId:f.D.id},
    {type:'transit',fromPlaceId:f.D.id,toPlaceId:f.P.id},
    {type:'pickup',vehicleId,placeId:f.P.id},
    {type:'ebike',vehicleId,fromPlaceId:f.P.id,toPlaceId:f.H.id},
    {type:'park',vehicleId,placeId:f.H.id}
  ];
  const steps=[['ebike',0,2],['transit',3,3],['errand',4,4],['transit',5,5],['ebike',6,8]]
    .map(([kind,fromActionIndex,toActionIndex],stepIndex)=>({kind,fromActionIndex,toActionIndex,stepIndex,done:stepIndex<3}));
  await db.editRecords(data=>{
    data.set('places.v1',JSON.stringify(places));
    data.set('activeTrip.v1',JSON.stringify({tripId}));
    data.set('trip.'+tripId+'.context.v1',JSON.stringify({tripId,origin:places[0],errand:places[2],
      personGoal:places[3],places,vehicles:[vehicle]}));
    data.set('trip.'+tripId+'.plans.v1',JSON.stringify({acquiredAtMs:now,expiresAtMs:now+600000,
      basePlanId:planId,candidatePlans:[{planId,actions,legs:[]}]}));
    data.set('trip.'+tripId+'.progress.v1',JSON.stringify({tripId,planId,stepIndex:3,state:'running',
      personAtPlaceId:f.D.id,vehiclesAt:{[vehicleId]:f.P.id},updatedAtSec,steps}));
  });
  const original=await db.loadActiveTrip();
  assert.equal(original.progress.stepIndex,3);
  const note='夹具西门蓝柱';
  await recovery.updateFact((await recovery.read()).revision,{vehicleId,note});
  const before=await recovery.read();
  assert.equal(before.task,'done');
  const saved=await planner.planRemaining(before.revision,{originId:f.D.id,personGoalId:f.H.id,
    vehicles:[{...vehicle,currentPlaceId:f.P.id}]});
  const plan=saved.journey.result.representatives.find(p=>p.status==='ready');
  assert.ok(plan);
  assert.deepEqual(await db.loadActiveTrip(),original,'comparison alone must leave V1 resumable');
  assert.deepEqual(await recovery.read(),before);
  assert.equal(await planner.needsConfirmation(saved),false);
  failNextKey='journey.active.v2';
  await assert.rejects(planner.start(plan.id,saved),/fixture write failed/);
  assert.deepEqual(await db.loadActiveTrip(),original,'a failed switch must restore the original execution');
  await planner.start(plan.id,saved);
  assert.equal(await db.loadActiveTrip(),null);
  assert.equal((await planner.active()).execution.state.phase,'return');
  assert.equal((await recovery.read()).vehicles[0].note,note);
  console.log('PASS: comparing a V1 remainder keeps old progress and parking until a successful V2 start');
}

async function checkReparkAfterReplan() {
  await PreferencesRepository.eraseTripData({});
  const {recovery}=require(path.join(ets,'application/RecoveryService.ets'));
  const db=new PreferencesRepository({});
  const planner=new service.constructor();
  const {tripId,vehicles,places}=structuredClone(inputTemplate);
  const bike=vehicles.find(v=>v.kind==='ebike'),vehicleId=bike.vehicleId;
  await db.savePlaces(places);
  await db.saveProfile({profileId:'repark',vehicles,knownParkingPlaceIds:[],updatedAtSec:1});
  await db.saveTripContext(inputTemplate);
  const first=await planner.planTrip(tripId);
  const plan=first.journey.result.representatives.find(core.directBikeRoundTrip);
  await planner.start(plan.id,first);
  await planner.completeDestination(tripId,plan.id,0,{gate:'2号口'});
  const oldId=tripId+'/'+vehicleId+'/2';
  const note='旧站口的蓝柱';
  await recovery.updateFact((await recovery.read()).revision,{vehicleId,note});
  const parked=await recovery.read();
  assert.equal(parked.vehicles.find(v=>v.id===vehicleId).parkingId,oldId);
  // Both routes start with pickup, ride and park (action 2), but use different stations.
  const nextStation=f.pt('新停车站',31.018);
  const originalPort=planWithPort;
  planWithPort=async(input,_port,options)=>{
    const p=new f.FixturePort();
    p.stationEntrances=[nextStation];
    p.quotes=[f.road('cycling',f.P,nextStation,200,1000),f.road('cycling',nextStation,f.H,300,2000),
      f.transit(nextStation,f.D,600),f.transit(f.D,nextStation,610)];
    return core.planJourney(input,p,options);
  };
  try {
    const next=await planner.planRemaining(parked.revision,{originId:f.P.id,personGoalId:f.H.id,
      errandId:f.D.id,vehicles:[{...bike,currentPlaceId:f.P.id}]});
    const choice=next.journey.result.representatives.find(p=>p.status==='ready');
    await planner.start(choice.id,next);
    const readBike=async()=> (await recovery.read()).vehicles.find(v=>v.id===vehicleId);
    const waiting=await readBike();
    assert.equal(waiting.parkingId,oldId);
    assert.equal(waiting.point.placeId,f.P.id);
    assert.equal(waiting.gate,'2号口');
    assert.equal(waiting.note,note);
    const resumed=new service.constructor();
    await resumed.completeDestination(tripId,choice.id,0);
    const moved=await readBike();
    assert.equal(moved.reference.placeId,nextStation.id);
    assert.notEqual(moved.parkingId,oldId);
    assert.equal(moved.point,undefined);
    assert.equal(moved.gate,undefined);
    assert.equal(moved.note,undefined);
    await recovery.updateFact((await recovery.read()).revision,{vehicleId,note:'新站口的红柱'});
    await resumed.completeStep();
    const stillParked=await readBike();
    assert.equal(stillParked.parkingId,moved.parkingId);
    assert.equal(stillParked.note,'新站口的红柱');
    console.log('PASS: replanning preserves the existing parking until pickup and isolates the next parking');
  } finally { planWithPort=originalPort; }
}

async function checkProfileChanges(profile) {
  // Long-term parking is at H, but the user explicitly confirmed O for just this trip.
  const original=structuredClone(profile);
  original.homePlaceId=f.O.id;
  original.vehicles.find(v=>v.kind==='ebike').goalPlaceId=f.H.id;
  await repo.saveProfile(original);
  const saved=await freshCalculation();
  const id=saved.journey.presentations.find(p=>p.canStart).planId;
  assert.equal(await service.needsConfirmation(saved),false,'one-trip overrides are independent of the underlying profile');
  assert.deepEqual(saved.profileBasis.vehicles,original.vehicles);
  // A pre-upgrade snapshot with a previous trip's current position must not
  // feed a replan, even if the saved default still matches.
  const legacy=structuredClone(saved);
  legacy.profileBasis.vehicles=original.vehicles.map(v=>({id:v.vehicleId,kind:v.kind,
    currentPointId:v.kind==='ebike'?f.O.id:f.H.id,goalPointId:v.goalPlaceId}));
  await repo.saveJourneyV2(JSON.stringify(legacy));
  assert.deepEqual(JSON.parse(await repo.loadJourneyV2()).profileBasis.vehicles,[]);
  assert.equal(await service.needsConfirmation(legacy),true);
  await assert.rejects(service.start(id,legacy),/重新确认/);
  await assert.rejects(service.replan(undefined,legacy),/重新确认/);
  await assert.rejects(service.confirmParking(id,undefined,legacy),/重新确认/);
  await repo.saveJourneyV2(JSON.stringify(saved));
  await repo.saveProfile({...original,vehicles:original.vehicles.map(v=>({...v,currentPlaceId:f.P.id,
    currentConfirmedAtSec:123,currentParkingId:'old-parking',usableThisTrip:false}))});
  assert.deepEqual(await repo.loadProfile(),original);
  assert.equal(await service.needsConfirmation(saved),false,'discarded old vehicle positions do not change the configured defaults');
  await repo.saveProfile({...original,updatedAtSec:1234});
  assert.equal(await service.needsConfirmation(saved),false,'an unrelated profile save cannot invalidate this trip');
  for(const change of [
    {...original,homePlaceId:f.P.id},
    {...original,vehicles:original.vehicles.filter(v=>v.kind!=='ebike')},
    {...original,vehicles:original.vehicles.map(v=>v.kind==='ebike'?{...v,goalPlaceId:f.P.id}:v)}
  ]) {
    await repo.saveProfile(change);
    assert.equal(await service.needsConfirmation(saved),true);
    await assert.rejects(service.start(id,saved),/重新确认/);
    await assert.rejects(service.replan(undefined,saved),/重新确认/);
    await assert.rejects(service.confirmParking(id,undefined,saved),/重新确认/);
  }
  await repo.saveProfile(original);
  await service.start(id,saved);
  assert.equal((await service.active()).execution.state.vehiclePointIds['bike-1'],f.O.id);
  await service.abandon();
  await repo.saveProfile(profile);
  const old=await storeUnusedCopy({journey:saved.journey,acquiredAtMs:saved.acquiredAtMs,expiresAtMs:saved.expiresAtMs});
  await service.clearFinished();
  assert.equal(await service.needsConfirmation(old),true,'an old package could clear execution without a marker even if every vehicle is back home');
  await assert.rejects(service.start(id,old),/重新确认/);
}

function checkDamagedV2(saved,mark) {
  const {sweep,setIntegrityObserver}=require(path.join(ets,'storage/RetainedData.ets'));
  const {ACTIVE,RECENT,FACTS}=require(path.join(ets,'storage/RecoveryFacts.ets'));
  const before=new Map(values);
  before.set(RECENT,JSON.stringify(saved));
  const now=Date.now();
  const events=[];
  setIntegrityObserver(source=>{events.push(source); throw new Error('diagnostics unavailable');});
  try {
    const onlyRecent=new Map(before);
    const recent=JSON.parse(onlyRecent.get(RECENT));
    recent.journey.presentations[0].steps[0].to.lat+=0.2;
    onlyRecent.set(RECENT,JSON.stringify(recent));
    for(let i=0;i<2;i++) sweep(onlyRecent,now,i===0,false);
    assert.deepEqual(events,['recent']);
    assert.equal(onlyRecent.has(RECENT),false);
    assert.equal(onlyRecent.get(ACTIVE),before.get(ACTIVE));
    assert.equal(JSON.parse(onlyRecent.get(FACTS)).state,'live');
    for(const damage of [
      a=>a.execution.steps.find(s=>s.kind==='alight').transit.alighting=f.G,
      a=>delete a.execution.plan.totals.travelSec,
      a=>a.execution.state.vehiclePointIds['bike-1']=f.H.id,
      a=>a.execution.steps[0].to.lat+=0.2,
      a=>a.goals[0].goal.coord.lng+=0.2,
      a=>a.settledVehicles=[null]
    ]) {
      events.length=0;
      const copy=new Map(before);
      const active=JSON.parse(copy.get(ACTIVE));
      damage(active);
      copy.set(ACTIVE,JSON.stringify(active));
      for(let i=0;i<2;i++) sweep(copy,now,i===0,false);
      assert.deepEqual(events,['active']);
      assert.equal(copy.has(ACTIVE),false);
      assert.ok(copy.has(RECENT));
      const facts=JSON.parse(copy.get(FACTS));
      assert.equal(facts.state,'needsReview');
      const bike=facts.vehicles.find(v=>v.kind==='ebike');
      assert.equal(bike.note,'蓝色雨棚');
      assert.equal(bike.point.placeId,mark.id);
      assert.equal(bike.gate,'2号口');
      assert.equal(bike.status,'pendingPickup');
      assert.equal(copy.get('profile.v1'),before.get('profile.v1'));
    }
    events.length=0;
    const broken=new Map(before);
    broken.set(ACTIVE,'{bad');
    broken.set(RECENT,'{bad');
    sweep(broken,now,true,false);
    sweep(broken,now,false,false);
    assert.deepEqual(events.sort(),['active','recent']);
    events.length=0;
    const expired=new Map(before);
    for(const key of [RECENT,ACTIVE]) expired.set(key,JSON.stringify({...JSON.parse(expired.get(key)),expiresAtMs:now}));
    sweep(expired,now,true,false);
    assert.deepEqual(events,[],'normal expiry is not an integrity failure');
    assert.equal(JSON.parse(expired.get(FACTS)).vehicles.find(v=>v.kind==='ebike').gate,undefined);
  } finally { setIntegrityObserver(); }
  console.log('PASS: corrupt V2 snapshots are isolated once, independent valid parking evidence survives');
}

async function checkBikeParkingGates() {
  const data=port();
  for(const q of data.quotes.filter(q=>q.mode==='transit')){
    const t=q.sections.find(s=>s.transit).transit;
    if(q.from.id===f.P.id)t.entrance={...f.P,id:'outbound-gate',name:'4号口'};
    if(q.to.id===f.P.id)t.exit={...f.P,id:'return-gate',name:'1号口'};
  }
  const journey=await core.planJourney(f.input(),data);
  const p=journey.result.representatives.find(core.directBikeRoundTrip);
  assert.ok(p);
  const confirmed=await freshCalculation();
  await repo.saveJourneyV2(JSON.stringify({...confirmed,journey}));
  await service.start(p.id);
  const start=await service.active();
  const prompt=bikeParkingGate(start);
  assert.equal(prompt.plannedGate,'4号口');
  assert.equal(prompt.station.id,f.boarding.id);
  assert.equal(bikeReturnGate(start),null);
  const legacy=structuredClone(start);
  delete legacy.bikeGateStops;
  assert.equal(bikeParkingGate(legacy).plannedGate,'4号口','old execution can use the actual entrance in the transit quote');
  assert.equal(bikeParkingGate({...legacy,roadsidePointIds:[]}),null,'car parking / non-roadside has no curbside interaction');
  const advance=(a,choice)=>service.completeDestination(a.tripId,p.id,a.execution.nextStepIndex,choice);
  await assert.rejects(advance(start,{gate:'2号口/4号口'}),/一个站口/);
  assert.equal((await service.active()).execution.nextStepIndex,0);
  const mark={...f.P,id:'bike-mark',name:'手动标记',lat:f.P.lat+0.0003};
  let active=await advance(start,{gate:'二号口',position:mark});
  assert.equal(active.execution.state.vehiclePointIds['bike-1'],f.P.id,'marking does not relocate the logical vehicle');
  const reopened=new service.constructor();
  active=await reopened.active();
  assert.deepEqual(active.bikeGateRecords[0].position,mark);
  const ranges=destinationRanges(active.execution.steps);
  const pickupRange=ranges.find(range=>range.phase==='return'&&active.execution.steps.slice(range.start,range.end).some(s=>s.kind==='pickup'));
  assert.equal(bikePickupGate(active,pickupRange).gate,'2号口','the next stop and route overview can refer to the actual parking side');
  while(active.status==='running' && !bikeReturnGate(active))active=await advance(active);
  assert.equal(active.status,'running');
  const reminder=bikeReturnGate(active);
  assert.deepEqual([reminder.gate,reminder.sameStation,reminder.mapExit,reminder.confirmed],['2号口',true,'1号口',true]);
  const rangeBeforePickup=ranges.find(r=>r.start===active.execution.nextStepIndex);
  const text=returnParkingText(reminder);
  assert.match(text,/车位.*2号口.*地图建议出口为1号口.*核对/);
  assert.doesNotMatch(text,/从1号口出站|从2号口出站/);
  const screen=(a,range)=>describeDestination(a.execution.steps,range,a.execution.plan,new Map(),[],range.start,
    undefined,returnParkingText(bikeReturnGate(a,range)));
  const current=screen(active,rangeBeforePickup);
  assert.equal(current.lines.at(-1).note,text);
  assert.ok(current.instruction.includes(text),'copy uses the same recorded side and map attribution');
  const before=structuredClone(active);
  before.execution.nextStepIndex=0;
  assert.equal(bikeReturnGate(before),null);
  assert.equal(screen(before,rangeBeforePickup).lines.at(-1).note,text,'the full route resolves the actual return range');
  assert.doesNotMatch(returnParkingText({...reminder,mapExit:'二号口'}),/地图建议出口/);
  const skipped={...active,bikeGateRecords:undefined};
  assert.equal(bikeReturnGate(skipped).confirmed,false);
  assert.equal(bikeReturnGate(skipped).gate,'4号口','skipping preserves a clearly identified planned gate');
  assert.match(returnParkingText(bikeReturnGate(skipped)),/预计.*未确认/);
  const justPosition=structuredClone(active);
  justPosition.bikeGateRecords[0].gate='';
  assert.equal(bikeReturnGate(justPosition).gate,'','a location mark alone cannot confirm the suggested number');
  assert.equal(bikeReturnGate(justPosition).position.id,mark.id);
  assert.doesNotMatch(returnParkingText(bikeReturnGate(justPosition)),/号口/);
  const alight=ranges.find(range=>range.start===active.execution.nextStepIndex).end-1;
  const wrongStation=structuredClone(active);
  wrongStation.execution.steps[alight].transit.alighting={...f.H,name:'异站'};
  assert.equal(bikeReturnGate(wrongStation).sameStation,false);
  assert.doesNotMatch(returnParkingText(bikeReturnGate(wrongStation)),/1号口|出站/);
  const transfer=structuredClone(active);
  transfer.execution.steps.splice(alight+1,0,{...transfer.execution.steps[alight],kind:'board'});
  assert.equal(bikeReturnGate(transfer),null,'no exit reminder at an intermediate transfer');
  assert.doesNotMatch(screen(transfer,rangeBeforePickup).instruction,/1号口|2号口|出站/);
  console.log('PASS recorded parking side precedes conflicting map exit in active, overview and copied directions');
  const wrongBike=structuredClone(active);
  wrongBike.execution.steps.find((s,i)=>i>alight&&s.kind==='pickup').vehicleId='other-bike';
  assert.equal(bikeReturnGate(wrongBike),null);
  const originalProfile=await repo.loadProfile();
  await service.abandon();
  assert.equal(await service.active(),null,'early end removes execution including temporary marks');
  assert.deepEqual(await repo.loadProfile(),originalProfile);
  assert.deepEqual((await repo.recoveryFacts()).vehicles,[]);
  assert.equal(await repo.loadPlace(mark.id),null);
  // A failed write leaves the in-trip location, gate and note together, including after a restart.
  await repo.saveExecutionV2(JSON.stringify(active));
  const {recovery}=require(path.join(ets,'application/RecoveryService.ets'));
  await recovery.updateFact((await recovery.read()).revision,{vehicleId:'bike-1',note:'蓝色雨棚'});
  checkDamagedV2({...confirmed,journey},mark);
  const beforeDamage=new Map(values);
  const invalidActive=structuredClone(active);
  invalidActive.execution.steps[0].to.lat+=0.2;
  await assert.rejects(repo.saveExecutionV2(JSON.stringify(invalidActive)),/保留原记录/);
  const invalidRecent=structuredClone(confirmed);
  invalidRecent.journey.presentations[0].steps.reverse();
  await assert.rejects(repo.saveJourneyV2(JSON.stringify(invalidRecent)),/保留原记录/);
  for (const key of ['journey.active.v2','journey.current.v2','recovery.v3']) {
    assert.equal(values.get(key),beforeDamage.get(key),'a broken write cannot clobber '+key);
  }
  failNextKey='recovery.v3';
  await assert.rejects(service.abandon(active),/fixture write failed/);
  assert.equal((await service.active()).status,'running');
  const exact=(await new PreferencesRepository({},'cold-failure').recoveryFacts()).vehicles.find(v=>v.kind==='ebike');
  assert.equal(exact.note,'蓝色雨棚');
  assert.equal(exact.point.placeId,mark.id);
  assert.equal(exact.point.coord.lat,mark.lat);
  assert.equal(exact.gate,'2号口');
  await service.abandon(active);
  assert.deepEqual((await repo.recoveryFacts()).vehicles,[]);
  assert.equal(JSON.stringify([...values]).includes(mark.id),false);
  assert.equal(JSON.stringify([...values]).includes('蓝色雨棚'),false);
  assert.deepEqual(await repo.loadProfile(),originalProfile);
  const textOnly=structuredClone(active);
  delete textOnly.bikeGateRecords[0].position;
  await repo.saveExecutionV2(JSON.stringify(textOnly));
  const reference=(await repo.recoveryFacts()).vehicles.find(v=>v.kind==='ebike');
  assert.equal(reference.point,undefined);
  assert.equal(reference.reference.coord.lat,f.P.lat);
  assert.equal(reference.gate,'2号口');
  await service.abandon(textOnly);
  assert.deepEqual((await repo.recoveryFacts()).vehicles,[]);
  await repo.saveExecutionV2(JSON.stringify(skipped));
  await service.abandon(skipped);
  await repo.saveExecutionV2(JSON.stringify(active));
  let picked=active;
  while(picked.execution.nextStepIndex < pickupRange.start) picked=await service.completeStep();
  const plannedWalk=picked.execution.steps[pickupRange.start];
  assert.equal(plannedWalk.kind,'walk');
  const beforeMap=navigation.length;
  await assert.rejects(service.openMap(plannedWalk,picked),/行程进度已变化|路线已变化/);
  assert.equal(navigation.length,beforeMap,'recorded parking supersedes the old walking target');
  while(picked.execution.steps[picked.execution.nextStepIndex-1]?.kind!=='pickup') picked=await service.completeStep();
  assert.equal(picked.bikeGateRecords,undefined,'a pickup consumes the old mark even while still at the same reference point');
  await service.abandon();
  return journey;
}

async function checkRouteOffers(template) {
  const final = structuredClone(template);
  const fast = final.result.representatives.find(p => p.status === 'ready' && core.directBikeRoundTrip(p));
  assert.ok(fast);
  final.result.plans = [fast];
  final.result.representatives = [fast];
  final.presentations = core.presentJourneys(final.result,final.input);

  // The first route uses a slower line after the same bike station. Both versions pass the real audit.
  const early = structuredClone(final);
  early.preview = true;
  const old = early.result.plans[0];
  old.id += '-early';
  const outbound = old.actions.find(a => a.kind === 'travel' && a.mode === 'transit');
  outbound.quote.sections.find(s => s.transit).transit.lineName = '绕行慢线';
  outbound.quote.durationSec += 900;
  outbound.durationSec += 900;
  old.totals.travelSec += 900;
  early.result.representatives = [old];
  early.presentations = core.presentJourneys(early.result,early.input);
  assert.deepEqual(core.auditJourney(early.input,early.candidates,old).reasons,[]);

  let preview;
  planWithPort = async (_input,_port,options) => {
    options.onFirstReady(structuredClone(early));
    preview = service.planningState().saved;
    return structuredClone(final);
  };
  try {
    const recent = await freshCalculation();
    await service.start(old.id,preview);
    const original = await service.active();
    const first = await service.routeOffer(original);
    assert.equal(first.savedSeconds,900);
    assert.equal(first.mainGain,'time');
    assert.equal(first.checkpoint.id,template.input.origin.id);
    const reopened = new service.constructor();
    assert.equal((await reopened.routeOffer(await reopened.active())).planId,fast.id);
    await repo.saveJourneyV2(JSON.stringify({...recent,calculationId:'another-run'}));
    assert.equal(await service.routeOffer(original),null,'another calculation reusing the same plan IDs cannot offer a switch');
    await repo.saveJourneyV2(JSON.stringify({...recent,comparedAtMs:Date.now()-16*60*1000}));
    assert.equal(await service.routeOffer(original),null,'stale schedule estimates do not trigger offers');
    await repo.saveJourneyV2(JSON.stringify(recent));
    const progress = service.completeDestination(original.tripId,old.id,0,{gate:'2号口'});
    const stale = assert.rejects(service.acceptRouteOffer(first),/进度已变化/);
    const atStation = await progress;
    await stale;
    assert.equal(atStation.execution.state.vehiclePointIds['bike-1'],f.P.id);
    const available = await service.routeOffer(atStation);
    assert.equal(available.checkpoint.id,f.P.id);
    assert.equal(available.stepIndex,atStation.execution.nextStepIndex);
    const otherParking = structuredClone(atStation);
    otherParking.execution.state.vehiclePointIds['bike-1'] = f.O.id;
    assert.equal(await service.routeOffer(otherParking),null,'person at station but bike at another place is incompatible');
    const prefix = atStation.execution.steps.slice(0,available.stepIndex);
    // Trust the stored, re-audited route. A delayed page cannot supply a replacement execution snapshot.
    available.execution.nextStepIndex = 0;
    const switched = await service.acceptRouteOffer(available);
    assert.equal(switched.execution.plan.id,fast.id);
    assert.equal(switched.execution.nextStepIndex,atStation.execution.nextStepIndex);
    assert.deepEqual(switched.execution.steps.slice(0,available.stepIndex),prefix);
    assert.deepEqual(switched.execution.state,atStation.execution.state);
    assert.deepEqual(switched.bikeGateRecords,atStation.bikeGateRecords);
    const pickupRange=destinationRanges(switched.execution.steps).find(r=>r.phase==='return'&&switched.execution.steps.slice(r.start,r.end).some(s=>s.kind==='pickup'));
    assert.equal(bikePickupGate(switched,pickupRange).gate,'2号口','switching at the station preserves the actually confirmed pickup gate');
    assert.deepEqual(await reopened.active(),JSON.parse(JSON.stringify(switched)));
    assert.equal(await service.routeOffer(switched),null);
    await assert.rejects(service.completeDestination(original.tripId,old.id,available.stepIndex),/进度已变化/);
    await service.abandon();

    await freshCalculation();
    await service.start(old.id,preview);
    const restarted = await service.active();
    await assert.rejects(service.acceptRouteOffer(first),/进度已变化/,'old alert cannot affect a restarted execution');
    const second = await service.routeOffer(restarted);
    await service.dismissRouteOffer(second);
    assert.equal(await reopened.routeOffer(await reopened.active()),null);
    assert.equal((await service.active()).execution.plan.id,old.id);
    await service.abandon();

    await freshCalculation();
    await service.start(old.id,preview);
    const third = await service.active();
    let active = await service.completeDestination(third.tripId,old.id,0);
    active = await service.completeDestination(third.tripId,old.id,active.execution.nextStepIndex);
    assert.equal(await service.routeOffer(active),null,'a change before the confirmed stop cannot be offered later');
    await service.abandon();
  } finally { planWithPort = core.planJourney; }
}

// Use two different, audited routes from the same search. Only the final
// comparison is durable, but either displayed snapshot may still be started.
async function checkProgressiveDelivery() {
  const original=planWithPort;
  try {
    for (const mode of ['first','second','failure']) {
      const before=values.get('journey.current.v2');
      let first, pair, alternative, late;
      planWithPort=async(input,source,options)=>{
        const full=await core.planJourney(input,f.gatewayPort());
        f.audited(full);
        const station=full.result.plans.find(p=>f.hasMove(p,f.O,f.P,'ebike'));
        const direct=full.result.plans.find(p=>f.hasMove(p,f.O,f.D,'ebike') && f.hasMove(p,f.D,f.H,'ebike'));
        assert.ok(station && direct);
        const preview=plans=>{
          const result={...full.result,plans,representatives:plans};
          return structuredClone({...full,preview:true,result,presentations:core.presentJourneys(result,input)});
        };
        const one=preview([station]), both=preview([direct,station]);
        alternative=direct.id;
        late=()=>options.onComparisonReady(structuredClone(both));
        late();
        assert.equal(service.planningState().phase,'planning','ignore an expansion without a first route');
        options.onFirstReady(one);
        first=service.planningState().saved;
        assert.equal(first.journey,one);
        options.onComparisonReady(both);
        pair=service.planningState().saved;
        assert.equal(pair.journey,both);
        assert.equal(first.calculationId,pair.calculationId);
        assert.ok(!pair.comparedAtMs);
        assert.equal(first.journey.presentations.length,1);
        assert.equal(pair.journey.presentations.length,2);
        late();options.onFirstReady(one);
        assert.equal(service.planningState().saved,pair);
        assert.equal(values.get('journey.current.v2'),before);
        if (mode==='failure') throw new Error('补算失败');
        return full;
      };
      if (mode==='failure') {
        await assert.rejects(freshCalculation(),/补算失败/);
        assert.equal(service.planningState().phase,'failed');
        assert.equal(service.planningState().saved,pair);
        assert.equal(values.get('journey.current.v2'),before);
      } else {
        const final=await freshCalculation();
        assert.equal(service.planningState().saved,final);
        assert.ok(!JSON.parse(values.get('journey.current.v2')).journey.preview);
      }
      const terminal=service.planningState();
      late();
      assert.equal(service.planningState(),terminal);
      await assert.rejects(service.start(alternative,first),/已更新/);
      await assert.rejects(service.start(alternative,structuredClone(pair)),/已更新/);
      const chosen=mode==='first'?first:pair;
      const id=chosen.journey.presentations[0].planId;
      await service.start(id,chosen);
      const active=await service.active();
      assert.equal(active.execution.plan.id,id);
      assert.equal(active.previewCalculationId,chosen.calculationId);
      assert.equal(f.hasMove(active.execution.plan,f.O,f.D,'ebike'),mode!=='first');
      await service.abandon();
    }
    console.log('PASS both route snapshots can start, stale callbacks are ignored and failed expansion preserves the pair');
  } finally { planWithPort=original; }
}

// Pause final comparison to exercise user clicks and fresh requests at exact boundaries.
async function checkEarlyDelivery(template) {
  function deferred() {
    let resolve,reject;
    const promise=new Promise((yes,no)=>{resolve=yes;reject=no;});
    return {promise,resolve,reject};
  }
  let next=deferred();
  let calls=0;
  let originLabel='';
  let emitPreview=true;
  planWithPort=(input,_source,options)=>{
    calls++;
    const gate=deferred();
    const preview=structuredClone(template);
    preview.preview=true;
    if (originLabel) preview.input.origin.name=originLabel;
    if (emitPreview) options.onFirstReady(preview);
    next.resolve({gate,options,input,early:service.planningState()});
    next=deferred();
    return gate.promise;
  };
  const states=[];
  const unsubscribe=service.subscribePlanning(s=>states.push([s.runId,s.phase]));
  try {
    const original=values.get('journey.current.v2');
    const firstGate=next.promise;
    const task=service.replan();
    const duplicate=service.replan();
    const first=await firstGate;
    const selected=first.early.saved;
    const id=selected.journey.presentations[0].planId;
    assert.equal(first.early.phase,'early');
    assert.equal(calls,1,'joining the run must not query the provider twice');
    assert.equal(values.get('journey.current.v2'),original,'the previous recent plan survives an unselected preview');
    await service.start(id,selected);
    const executing=values.get('journey.active.v2');
    const full=structuredClone(template);
    // The eventual recommendation list may replace the provisional plan entirely.
    const other=structuredClone(template.result.representatives[0]);
    other.id='final-variant';
    full.result.plans=[other];full.result.representatives=[other];
    full.presentations=[{...structuredClone(template.presentations[0]),planId:other.id,referencePlanId:other.id}];
    first.gate.resolve(full);
    const [complete,joined]=await Promise.all([task,duplicate]);
    assert.equal(complete.calculationId,selected.calculationId);
    assert.equal(joined.calculationId,complete.calculationId);
    assert.deepEqual(states.map(s=>s[1]),['planning','early','complete']);
    assert.equal(values.get('journey.active.v2'),executing,'finishing comparison must not replace an active selection');
    await service.abandon();
    await assert.rejects(service.start(id,selected),/重新确认|方案已更新/,'a consumed early result cannot restart the old execution');
    const heldGate=next.promise;
    const heldRound=freshCalculation();
    const held=await heldGate;
    held.gate.resolve(structuredClone(full));
    await heldRound;
    await service.start(id,held.early.saved);
    assert.equal((await service.active()).execution.plan.id,id,'an unused preview can start even when final cards replaced it');
    await service.abandon();
    await storeUnusedCopy(complete);

    const olderGate=next.promise;
    const older=service.replan();
    const rejected=assert.rejects(older,/取消/);
    const old=await olderGate;
    const newerGate=next.promise;
    const newer=freshCalculation();
    const fresh=await newerGate;
    assert.equal(old.options.isCancelled(),true);
    assert.equal(fresh.options.isCancelled(),false);
    assert.notEqual(old.early.saved.calculationId,fresh.early.saved.calculationId);
    await assert.rejects(service.start(id,old.early.saved),/已更新/);
    fresh.gate.resolve(structuredClone(template));
    const latest=await newer;
    const latestText=values.get('journey.current.v2');
    old.gate.resolve(structuredClone(template));
    await rejected;
    assert.equal(values.get('journey.current.v2'),latestText,'a superseded response cannot overwrite the new round');
    await assert.rejects(service.start(complete.journey.presentations[0].planId,complete),/已更新/);

    const failGate=next.promise;
    originLabel='这趟临时行程的起点';
    const failing=service.replan();
    const failure=assert.rejects(failing,/网络/);
    const partial=await failGate;
    partial.gate.reject(new Error('网络暂时不可用'));
    await failure;
    assert.equal(service.planningState().phase,'failed');
    assert.equal(service.planningState().saved.calculationId,partial.early.saved.calculationId);
    assert.equal((await service.load()).calculationId,latest.calculationId,'failed comparison retains the last durable result');
    emitPreview=false;
    const retryGate=next.promise;
    const retry=service.replan(undefined,partial.early.saved);
    const retryFailed=assert.rejects(retry,/网络/);
    const repeated=await retryGate;
    assert.equal(repeated.input.origin.name,originLabel,'retry uses the trip visible on the card');
    repeated.gate.reject(new Error('网络仍不可用'));
    await retryFailed;
    assert.equal(service.planningState().saved.calculationId,partial.early.saved.calculationId);
    assert.equal(values.get('journey.current.v2'),latestText);
    await service.start(id,partial.early.saved);
    await service.abandon();
  } finally {
    unsubscribe();planWithPort=core.planJourney;
  }
}
