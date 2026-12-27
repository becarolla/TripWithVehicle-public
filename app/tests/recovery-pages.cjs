// Exercise the real ArkTS page event handlers, retention repository and route planner.
// Declarative ArkUI rendering, phone permissions and native storage durability require device checks.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.TYPESCRIPT_PATH || require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
const core = require('../../planner-core/dist');
const f = require('../../planner-core/tests/fixtures.cjs');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const data = new Map(), preferences = new Map(), copied = [], pushed = [];
const parkingOpens = [];
let beforePrivacyRead;
const pilotUI = {links:[], clips:[], failLink:false, failCopy:false};
const stores = new Map([['tripdata',data],['tripprivacy',preferences]]);
function storeForName(name) { if(!stores.has(name)) stores.set(name,new Map()); return stores.get(name); }
let params = {}, fail = '', online = true, delayedSearch, failErase = false;
const router = { getParams: () => params, pushUrl: async p => { pushed.push(p); params = p.params || {}; }, back() {}, replaceUrl() {} };
global.Scroller = class { scrollTo() {} };
global.TextInputController = class { stopEditing() {} };
const appValues = new Map();
global.AppStorage = { setOrCreate:(k,v)=>appValues.set(k,v), get:k=>appValues.get(k), delete:k=>appValues.delete(k) };
function storage(map) {
  return {
    getAll: async () => Object.fromEntries(map),
    get: async (k, alt) => {
      if (map === preferences && beforePrivacyRead) await beforePrivacyRead();
      return map.has(k) ? map.get(k) : alt;
    },
    put: async (k, v) => { if (k === fail) { fail = ''; throw Error('simulated write failure'); } map.set(k, v); },
    delete: async k => map.delete(k), clear: async () => map.clear(), flush: async () => {}
  };
}
const tripService = {
  currentLocationPlace: async () => ({ok:false,error:{message:'定位已拒绝'}}),
  getActiveTrip: async () => ({ok:true, data:null}),
  loadProfile: async () => ({ok:true, data:await repo.loadProfile()}),
  loadPlaceById: id => repo.loadPlace(id),
  searchPlaces: () => delayedSearch
};
const privacyService = { state: async () => online ? 'accepted' : 'declined', needsRenewal: async () => false };
const original = Module._load;
Module._load = function(id, parent, main) {
  if (id==='BuildProfile') return {DEBUG:true, VERSION_CODE:1000016, VERSION_NAME:'1.0.16'};
  if (id==='@kit.ArkTS') return {util: {generateRandomUUID:()=>require('node:crypto').randomUUID()}};
  if (id.endsWith('/TripUI') || id.endsWith('/StagePath') || id.endsWith('/TripExample')) return {};
  if (id === '@trip/planner-core') return core;
  if (id === '@trip/planner-core/src/location') return require('../../planner-core/dist/location');
  if (id === '@trip/planner-core/harmony/HuaweiSdkGateway') return {createHuaweiJourneyPort:f.gatewayPort};
  if (id === '@kit.ArkData') return {preferences:{
    removePreferencesFromCache:async()=>{},
    getPreferences:async (_,o)=>storage(storeForName(o.name)),
    deletePreferences:async (_,name)=>{
      if (failErase) throw Error('simulated erase failure');
      storeForName(name).clear();
    }
  }};
  if (id === '@kit.ArkUI') return {router, KeyboardAvoidMode:{RESIZE:1}};
  if (id === '@kit.MapKit') return {mapCommon:{CoordinateType:{GCJ02:1}},
    petalMaps:{openMapPoiDetail:async (_,args)=>parkingOpens.push(args)}};
  if (id === '@kit.BasicServicesKit') return {deviceInfo:{sdkApiVersion:26}, pasteboard:{
    MIMETYPE_TEXT_PLAIN:'text/plain',createData:(_,s)=>s,getSystemPasteboard:()=>({setData:async s=>{
      if(pilotUI.failCopy) throw Error('clipboard unavailable');pilotUI.clips.push(s);copied.push(s);
    }})}};
  if (id.includes('BuildConfig')) throw Error('no private build configuration in tests');
  if (id.endsWith('/HuaweiMapKitAdapter') || id.endsWith('/SystemLocation')) return {};
  if (id === '@kit.PerformanceAnalysisKit') return {hilog:{error(){},info(){}}};
  if (id.endsWith('/TripService')) return {tripService,resetTripService() {}};
  if (id.endsWith('/PrivacyService') && !parent.filename.endsWith('PrivacyPage.ets')) return {privacyService};
  if (id.startsWith('@kit.')) return {};
  return original.call(this,id,parent,main);
};
require.extensions['.ets'] = (module,file) => {
  let source = fs.readFileSync(file,'utf8').replace(/\r\n/g,'\n');
  if (file.includes(path.sep+'pages'+path.sep)) {
    source = source.replace(/^  @Builder\n[\s\S]*?^  }\n/gm,'').replace(/^  build\(\) \{[\s\S]*?^  }\n/gm,'')
      .replace('@Entry\n@Component\nstruct ','export default class ').replace(/@State /g,'');
  }
  const result = ts.transpileModule(source,{fileName:file.replace(/\.ets$/,'.ts'),reportDiagnostics:true,
    compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}});
  assert.deepEqual(result.diagnostics.map(d=>d.messageText),[],file);
  module._compile(result.outputText,file);
};
const load = name => require(path.join(root,name+'.ets'));
load('config/AppContext').appContext.attach({startAbility:async want=>{
  if(pilotUI.failLink) throw Error('browser unavailable');pilotUI.links.push(want);
}});
const {recovery} = load('application/RecoveryService');
const {setPrivacyChoice} = load('application/PrivacyGate');
const {invalidateData} = load('storage/RetentionClock');
const repo = new (load('storage/PreferencesRepository').PreferencesRepository)({});
const page = name => new (load('pages/'+name).default)();
const place = p => ({placeId:p.id,label:p.name,coord:{lat:p.lat,lng:p.lng,system:'GCJ02'},roles:[],origin:'provider',
  source:'map',acquiredAtMs:Date.now()-1000,expiresAtMs:Date.now()+600000});
const frame = () => new Promise(resolve=>setImmediate(resolve));
async function parkingMapVisibility() {
  // Use the first (uncached) privacy read after the page has checked the saved route.
  preferences.set('online-map-policy-v3', 'accepted:' + (Date.now()-1000));
  const e=page('JourneyExecutePage');
  e.visible=true; e.pickupSpot=f.P;
  let release;
  beforePrivacyRead=()=>new Promise(done=>{release=done;});
  const opening=e.viewMarkedSpot();
  await frame();
  assert.equal(typeof release,'function','wait inside the map consent check');
  beforePrivacyRead=undefined;
  e.onPageHide();
  release();
  await opening;
  assert.equal(parkingOpens.length,0,'a hidden page must not open the saved parking coordinates');
  assert.equal(e.errorText,'','an obsolete request cannot change the hidden page');
  e.visible=true; e.pickupSpot=f.P;
  await e.viewMarkedSpot();
  assert.equal(parkingOpens.length,1,'a fresh tap on the visible page opens Maps once');
  assert.deepEqual(parkingOpens[0].destinationPosition,{latitude:f.P.lat,longitude:f.P.lng});
  e.onPageHide();
  console.log('PASS parking map waits for permission and skips a handoff from a hidden page');
}
async function pickupWalkingHandoff() {
  // Same return after alighting, with no clue, a manually entered exit, or an actual pin.
  const {roadsideStops,journeyServiceV2}=load('application/JourneyServiceV2');
  const {plannedBikeGateStops}=load('application/BikeParkingGate');
  const journey=await core.planJourney(f.input(),f.gatewayPort());
  const plan=journey.result.plans.find(core.directBikeRoundTrip);
  assert.ok(plan,'fixture must include a return pickup at the station');
  const execution=core.beginJourney(journey,plan.id);
  const roadsidePointIds=roadsideStops(journey,plan);
  const start={tripId:'pickup-test',status:'running',errandName:f.D.name,execution,roadsidePointIds,
    bikeGateStops:plannedBikeGateStops(journey,execution,roadsidePointIds),
    acquiredAtMs:Date.now()-1000,expiresAtMs:Date.now()+600000};
  const pin=f.pt('实际停车点',f.P.lat+0.0003);
  let plannedWalk;
  for (const choice of [undefined,{gate:'2号口'},{gate:'',position:pin}]) {
    await repo.saveExecutionV2(JSON.stringify(start));
    const e=page('JourneyExecutePage');
    e.visible=true;
    await e.load();
    assert.ok(e.parkingGate,e.errorText);
    await e.complete(choice);
    const egress=e.stops.filter(s=>s.range.phase==='outbound').at(-1);
    assert.equal(egress.navigation[0].step.to.id,f.D.id,'ordinary egress still navigates to the errand');
    while (e.current && !e.current.pickupHint) {
      const index=e.active.execution.nextStepIndex;
      await e.complete();
      assert.ok(e.active?.execution.nextStepIndex>index,e.errorText);
    }
    assert.equal(e.current?.range.phase,'return',e.errorText);
    assert.equal(e.active.execution.steps[e.active.execution.nextStepIndex].kind,'walk');
    assert.deepEqual(e.pickupSpot,choice?.position ?? null);
    if (!choice) {
      plannedWalk=e.current.navigation[0].step;
      assert.equal(plannedWalk.kind,'walk');
      assert.equal(plannedWalk.to.id,f.P.id);
    } else {
      assert.deepEqual(e.current.navigation,[],'never navigate to the planned parking point over a saved clue');
      assert.match(e.current.pickupHint,choice.gate ? /2号口/ : /标记的停车位置/);
      await assert.rejects(journeyServiceV2.openMap(plannedWalk,e.active),/进度已变化/);
      if (choice.position) {
        const before=parkingOpens.length;
        await e.viewMarkedSpot();
        assert.equal(parkingOpens.length,before+1);
        assert.deepEqual(parkingOpens.at(-1).destinationPosition,{latitude:pin.lat,longitude:pin.lng});
      }
    }
    e.onPageHide();
    await repo.editRecords(entries=>entries.clear());
  }
  console.log('PASS return pickup walking handoff with a planned point, a recorded exit or a marked spot');
}
async function homeVehicleLabels() {
  const h=page('Index');
  const vehicle={vehicleId:'home-bike',kind:'ebike',currentPlaceId:f.O.id,goalPlaceId:f.H.id};
  const fact={id:vehicle.vehicleId,kind:vehicle.kind,status:'atGoal'};
  const facts={state:'live',vehicles:[fact]};
  h.profile={vehicles:[vehicle]};
  await repo.savePlaces([place(f.O),place(f.H)]);
  assert.equal(h.vehicleKinds(),'电瓶车');
  fact.goal=place(f.P);
  fact.status='pendingPickup';fact.reference=place(f.P);
  h.facts=facts;
  assert.equal(h.vehicleKinds(),'电瓶车','home vehicle settings do not show a route reference as the parking place');
  assert.equal(h.waitingCars(),'电瓶车');
  facts.state='ended';
  assert.equal(h.waitingCars(),'','no retained information means no old parking prompt');
  vehicle.currentPlaceId=vehicle.goalPlaceId;
  h.profile.vehicles.push({vehicleId:'other',kind:'car',currentPlaceId:f.P.id,goalPlaceId:f.H.id});
  assert.equal(h.vehicleKinds(),'电瓶车、汽车','neither saved location appears on the home management row');
  const retained={...fact,status:'parked',parkingId:'retained',reference:place(f.P)};
  await repo.editRecords(entries=>entries.set('recovery.v3',JSON.stringify({
    ...facts,state:'needsReview',revision:'active-labels',task:'done',vehicles:[retained],missing:[],canPlan:false
  })));
  const profile=page('ProfilePage');
  await profile.refresh();
  assert.ok(profile.protectedIds.includes(fact.id),'an unfinished trip protects the vehicle');
  const r=page('RecoveryPage'), picker=load('components/PlacePicker').pickerBroker;
  const priorParams=params, priorLength=pushed.length;
  r.data=await recovery.read();
  r.pick({...retained,note:'synthetic-note'});
  r.onPageHide(); picker.resolve(place(f.H));
  assert.match(r.decisionText,/同一次停放.*保留本人线索/);
  assert.match(r.decisionText,/余程/);
  r.data=await recovery.read();
  r.pick({...retained,status:'atGoal'});
  r.onPageHide(); picker.resolve(place(f.O));
  assert.match(r.decisionText,/改为已停好/);
  r.data={state:'needsReview',vehicles:[{...retained,status:'unknown'}]};
  const before=pushed.length;
  await r.plan();
  assert.equal(pushed.length,before);
  assert.match(r.errorText,/请先核对电瓶车/);
  params=priorParams; pushed.length=priorLength;
  await repo.editRecords(entries=>entries.clear());
  console.log('PASS home trip and profile labels, in-trip vehicle protection and correction prompts');
}
async function run() {
  await parkingMapVisibility();
  await homeVehicleLabels();
  await setPrivacyChoice('accepted');
  await recovery.guard();
  await pickupWalkingHandoff();
  const facts = {revision:'review-A',tripId:'remaining-trip',state:'needsReview',reason:'synthetic',task:'done',
    vehicles:[{id:'bike-1',kind:'ebike',status:'pendingPickup',parkingId:'stop-A',point:place(f.P),goal:place(f.H)},
      {id:'car-1',kind:'car',status:'atGoal'}], origin:place(f.D),personGoal:place(f.H),missing:[],canPlan:true};
  await repo.editRecords(entries=>entries.set('recovery.v3',JSON.stringify(facts)));
  const r = page('RecoveryPage');
  online = false; r.onPageShow(); await frame();
  assert.equal(r.online,false);
  assert.equal(r.data.vehicles[0].status,'pendingPickup');
  r.ask({vehicleId:'bike-1',note:'独立线索 A'},'save');
  fail='recovery.v3'; await r.commit(false);
  assert.match(r.errorText,/未能确认/);
  assert.equal((await recovery.read()).vehicles[0].note,undefined);
  await r.commit(false);
  assert.equal(r.data.vehicles[0].note,'独立线索 A');
  assert.equal(r.data.vehicles[1].note,undefined);
  assert.equal(r.data.task,'done');
  const committedRevision = r.data.revision;
  await assert.rejects(()=>recovery.updateFact('review-A',{vehicleId:'bike-1',note:''}));
  console.log('PASS local access, failed save, retry, per-car note, stale edit rejected');
  online = true; await r.reload(); await r.plan();
  assert.equal(pushed.at(-1).url,'pages/ConfirmPage');
  assert.equal(params.recoveryRevision,committedRevision);
  r.onPageHide();
  const confirm = page('ConfirmPage');
  await confirm.refresh();
  assert.equal(confirm.alreadyDone,true,confirm.errorText);
  assert.equal(confirm.errand,null);
  assert.equal(confirm.vehicles.length,1);
  assert.deepEqual(confirm.vehiclesWithNotes,['bike-1']);
  assert.match(confirm.settled,/汽车已归位/);
  // A sub-picker can be dismissed. The valid facts are not necessarily in the shared places table.
  await confirm.refresh();
  assert.equal(confirm.origin.placeId,f.D.id);
  assert.equal(confirm.vehicles[0].currentPlaceId,f.P.id);
  await confirm.confirm();
  assert.equal(pushed.at(-1).url,'pages/JourneyPlanPage',confirm.errorText);
  const p = page('JourneyPlanPage');
  p.onPageShow(); await frame();
  assert.equal(p.remaining,true,p.errorText);
  assert.equal(p.replacing,true);
  assert.ok(p.cards.length>0,p.errorText);
  assert.equal(p.cards[0].outbound.length,0);
  assert.ok(p.cards[0].returning.length>0);
  assert.ok(!p.cards[0].overview.returning.includes('在办事点结束'));
  p.actOnSelection();
  assert.match(p.question,/替换/);
  assert.equal((await recovery.read()).revision,committedRevision);
  assert.equal(p.onBackPress(),true);
  assert.equal((await recovery.read()).vehicles[0].note,'独立线索 A');
  p.actOnSelection(); p.answer(); await frame();
  assert.equal(pushed.at(-1).url,'pages/JourneyExecutePage',p.errorText);
  assert.equal((await recovery.read()).task,'done');
  p.onPageHide();
  console.log('PASS replan only remaining destinations, leave settled car, cancel then accept replacement');
  const e = page('JourneyExecutePage');
  e.getUIContext=()=>({getKeyboardAvoidMode:()=>0,setKeyboardAvoidMode(){}});
  e.onPageShow(); await frame();
  assert.ok(e.current,e.errorText);
  assert.ok(e.active.execution.steps.every(s=>s.kind!=='errand'));
  const beforeMenu=JSON.stringify(e.active.execution);
  const rev=(await recovery.read()).revision;
  e.manage(true);assert.equal(e.managing,true);
  assert.equal(e.onBackPress(),true);assert.equal(e.managing,false);
  e.manage(true);e.showRoute(true);
  assert.equal(e.managing,false);assert.equal(e.routeOpen,true);assert.equal(e.returnSide,true);
  assert.equal(e.onBackPress(),true);assert.equal(e.routeOpen,false);
  assert.equal(e.managing,true,'system back returns one level to trip options');
  e.showRoute(true);e.leave();
  assert.equal(e.managing,true,'header back follows the same hierarchy');
  e.showRoute(true);e.showRoute(false);
  assert.equal(e.managing,false,'the explicit return-to-step button goes straight to execution');
  assert.equal(e.routeOpen,false);
  e.manage(true);
  await e.copy();
  assert.ok(copied.pop().startsWith(e.current.instruction),'copy follows visible travel order');
  const priorParams=params;
  const routeCount=pushed.length;
  const ui=e.getUIContext, dialogs=[];
  e.getUIContext=()=>({...ui(),getPromptAction:()=>({showDialog:async options=>{dialogs.push(options);return {index:0};}})});
  await e.abandon();
  assert.match(dialogs[0].title,/提前结束/);
  assert.equal(pushed.length,routeCount);
  assert.equal((await recovery.read()).revision,rev);
  e.getUIContext=ui;
  params=priorParams;
  assert.equal(e.onBackPress(),true);
  e.reviewChange(true);
  assert.equal(e.onBackPress(),true);assert.equal(e.comparingChange,false);
  e.openGateEditor();e.gateText='2号口';
  assert.equal(e.onBackPress(),true);
  assert.equal(e.editingGate,false);assert.equal(e.gateText,'');
  const svc=load('application/JourneyServiceV2').journeyServiceV2;
  const oldMap=svc.openMap, handed=[];
  try {
    svc.openMap=async (step,displayed,current)=>{
      assert.equal(displayed,e.active);
      assert.equal(current(),true);
      handed.push(step);
      return 'external map';
    };
    for (const option of e.current.navigation) {
      await Promise.all([e.navigate(option),e.navigate(option)]);
      assert.deepEqual(handed.at(-1),option.step);
      assert.equal(e.busy,false);
    }
    assert.ok(handed.length>0);
    assert.equal(handed.length,e.current.navigation.length,'rapid taps only hand off once');
    svc.openMap=async ()=>{throw Error('行程进度已变化，请重新核对当前路线。');};
    await e.navigate(e.current.navigation[0]);
    assert.match(e.errorText,/行程进度已变化/);
    assert.equal(e.note,'');
    svc.openMap=async (step,displayed,current)=>{
      e.loadRevision++;
      assert.equal(current(),false);
      throw Error('late handoff');
    };
    await e.navigate(e.current.navigation[0]);
    assert.equal(e.errorText,'');
    assert.equal(e.busy,false);
  } finally { svc.openMap=oldMap; }
  assert.equal(JSON.stringify(e.active.execution),beforeMenu);
  assert.equal((await recovery.read()).revision,rev);
  console.log('PASS execution management, route preview, copy, map handoff, cancelling parking and opening end review never advance a step');
  let release;
  const originalGuard = recovery.guard.bind(recovery);
  recovery.guard=()=>new Promise(done=>{release=done;});
  const pending=e.copy();
  recovery.guard=originalGuard;
  invalidateData();
  assert.equal(e.current,null);
  release(); await pending; await frame();
  assert.deepEqual(copied,[]);
  assert.ok(e.current,e.errorText);
  e.onPageHide();
  console.log('PASS invalidation clears the visible step and prevents a late clipboard write');
  const search = page('SearchPage');
  search.getUIContext=e.getUIContext;
  search.onPageShow(); await frame();
  search.query='synthetic';
  delayedSearch=new Promise(done=>{release=done;});
  const lookup=search.submitSearch();
  search.onPageHide();
  release({ok:true,data:{places:[place(f.D)]}}); await lookup;
  assert.deepEqual(search.results,[]);
  console.log('PASS late search cannot repopulate a dismissed picker');

  // Recreate the page from the repository offline. A separately tested device cold boot is still required.
  online=false;
  const restored=page('JourneyExecutePage');
  restored.getUIContext=e.getUIContext;
  restored.onPageShow(); await frame();
  assert.ok(restored.current,restored.errorText);
  assert.equal(restored.current.range.phase,'return');
  assert.match(restored.progressLabel,/返程/);
  assert.equal((await recovery.read()).vehicles.find(v=>v.kind==='ebike').note,'独立线索 A');
  const realNow=Date.now;
  const deadline=restored.active.expiresAtMs;
  Date.now=()=>deadline;
  await recovery.guard(); await frame();
  assert.equal(restored.current,null);
  assert.equal(restored.returnGate,null);
  assert.equal(restored.active,null);
  restored.onPageHide();
  const expired=page('RecoveryPage');
  expired.onPageShow(); await frame();
  assert.equal(expired.data.state,'needsReview');
  assert.equal(expired.data.task,'done');
  const bike=expired.data.vehicles.find(v=>v.kind==='ebike');
  assert.equal(bike.note,'独立线索 A');
  assert.equal(bike.point,undefined);
  assert.equal(bike.reference,undefined);
  console.log('PASS offline page reopen and exact expiry, no stale step or place, task and original bike note survive');

  let confirmExpired=false;
  expired.getUIContext=()=>({getPromptAction:()=>({showDialog:async()=>({index:confirmExpired?1:0})})});
  await expired.askEnd();
  assert.equal((await recovery.read()).vehicles.find(v=>v.kind==='ebike').note,'独立线索 A');
  confirmExpired=true;
  const ending=expired.askEnd();
  assert.equal(expired.onBackPress(),true,'system back is consumed during the write');
  await ending; await frame();
  assert.equal(expired.data.state,'ended',expired.errorText);
  assert.deepEqual(expired.data.vehicles,[]);
  assert.ok(!JSON.stringify([...data.values()]).includes('独立线索 A'));
  expired.onPageHide();
  const history=page('Index');
  history.onPageShow();await frame();
  assert.ok(history.endedRevision);
  history.clearing=true;await history.clearFinished();await frame();
  assert.equal(history.endedRevision,'');
  history.onPageHide();
  assert.equal((await recovery.read()).state,'empty');
  console.log('PASS cancel preserves the offline note, end removes it, clearing the summary leaves no records');

  online=true;
  const next={...facts,revision:'human-only',tripId:'human-only',origin:place(f.D),personGoal:place(f.H),
    vehicles:facts.vehicles.map(v=>({id:v.id,kind:v.kind,status:'atGoal'}))};
  await repo.editRecords(entries=>entries.set('recovery.v3',JSON.stringify(next)));
  params={recoveryRevision:'human-only'};
  const human=page('ConfirmPage');
  await human.refresh();
  assert.equal(human.vehicles.length,0);
  await human.confirm();
  assert.equal(pushed.at(-1).url,'pages/JourneyPlanPage',human.errorText);
  const only=page('JourneyPlanPage');
  only.onPageShow(); await frame();
  assert.ok(only.cards.length,only.errorText);
  assert.match(only.settled,/汽车已归位/);
  assert.match(only.settled,/电瓶车已归位/);
  assert.ok(only.cards.every(card=>card.outbound.length===0 && card.returning.length>0));
  only.onPageHide();
  console.log('PASS when all participating vehicles are settled the remaining trip moves only the person');

  // Independent synthetic new-trip fixture. Use the actual profile, session, draft and confirmation methods.
  await repo.editRecords(entries=>entries.clear());
  const realTrip = load('application/TripService').tripService;
  for (const name of ['saveProfile','saveShortcut','loadProfile','profilePlaces','loadPlaceById','getActiveTrip','getSession','loadDraft',
    'startPlanningSession','prepareTrip','confirmTrip','adoptPlace','getProfile','completeLeg','clearActiveTrip']) {
    if (typeof realTrip[name]==='function') tripService[name]=realTrip[name].bind(realTrip);
  }
  await require('./parking-defaults.cjs')({page,repo,load,f,place,recovery,tripService,setParams:p=>{params=p;}});
  await require('./moving-vehicles.cjs')({page,repo,load,f,place,recovery,pushed,frame,setParams:p=>{params=p;}});
  await repo.savePlaces(f.input().points.map(place));
  params={};
  await require('./profile-auto.cjs')({page,repo,tripService,load,frame,router,pushed,place,f});
  const h=page('Index');
  h.onPageShow();await frame();
  assert.ok(h.hasVehicles(),h.errorText);
  await h.startPlanning();
  assert.equal(pushed.at(-1).url,'pages/SearchPage',h.errorText);
  h.onPageHide();
  const pick=page('SearchPage');pick.getUIContext=e.getUIContext;
  pick.onPageShow();await frame();await pick.pickPlace(place(f.D));
  assert.equal(pushed.at(-1).url,'pages/ConfirmPage',pick.errorText);
  pick.onPageHide();
  const fresh=page('ConfirmPage');
  await fresh.refresh();
  assert.equal(fresh.vehicles.length,2,fresh.errorText);
  assert.ok(fresh.draftId,fresh.errorText);
  assert.ok(fresh.vehicles.every(car=>car.currentPlaceId===f.H.id && car.goalPlaceId===f.H.id));
  fresh.origin=place(f.O);
  fresh.setVehiclePlace(fresh.vehicles[0].vehicleId,place(f.O),true);
  await fresh.confirm();
  assert.equal(pushed.at(-1).url,'pages/JourneyPlanPage',fresh.errorText);
  const plan=page('JourneyPlanPage');
  plan.onPageShow();await frame();
  assert.ok(plan.cards.length,plan.errorText);
  assert.equal(plan.replacing,false);
  const review=page('JourneyPlanPage');
  const partial=structuredClone(plan.saved);
  partial.journey.preview=false;
  partial.journey.result.truncated=false;
  partial.journey.candidates.truncated=false;
  partial.journey.result.gaps=[{kind:'route',detail:'partial map response'}];
  partial.journey.presentations[0].reasons=['技术偏移数据','重复估时说明'];
  review.present(partial);
  assert.equal(review.coverageNote,'','an empty probe alone cannot establish a missing route');
  partial.journey.result.truncated=true;
  review.present(partial);
  assert.equal(review.coverageNote,'仅比较了部分走法');
  partial.journey.result.gaps.push({kind:'route',detail:'查询失败'});
  review.present(partial);
  assert.equal(review.coverageNote,'部分路段查询失败');
  assert.equal(review.errorText,'');
  assert.ok(review.cards.length && !('reasons' in review.cards[0]));
  assert.deepEqual(review.cards.map(c=>c.canStart),plan.cards.map(c=>c.canStart));
  assert.deepEqual(review.cards.map(c=>c.conditions),plan.cards.map(c=>c.conditions));
  partial.journey.presentations=[];
  review.present(partial);
  assert.equal(review.selectedId,'');assert.ok(review.errorText);
  review.present(plan.saved);
  assert.equal(review.errorText,'','a later valid result clears the no-plan message');
  console.log('PASS partial results hide raw diagnostics, preserve start conditions and clear stale errors');
  assert.equal(plan.remaining,false);
  assert.ok(plan.cards[0].outbound.length);
  // The first route survives the comparison, but its displayed snapshot changes while the guard is pending.
  // The real early bike route may have been displaced. Open its final alternatives
  // before deriving a preview so this exercise uses two versions of the same route.
  if (plan.moreChoices) plan.showAllChoices();
  assert.ok(!plan.saved.journey.preview, 'the final state must contain the saved comparison');
  const finalState={tripId:plan.targetTrip,runId:plan.runId+1,phase:'complete',saved:plan.saved};
  const preview=structuredClone(plan.saved);
  preview.journey.preview=true;
  plan.updatePlanning({...finalState,phase:'early',saved:preview});
  plan.actOnSelection();
  assert.equal(plan.busy,true);
  plan.updatePlanning(finalState);
  await frame();
  assert.equal(plan.busy,false);
  assert.match(plan.errorText,/方案已更新/);
  assert.equal(pushed.at(-1).url,'pages/JourneyPlanPage');
  assert.notEqual((await recovery.read()).state,'live');
  plan.actOnSelection();await frame();
  assert.equal(pushed.at(-1).url,'pages/JourneyExecutePage',plan.errorText);
  console.log('PASS a final comparison during start leaves the selection usable for a second tap');
  plan.onPageHide();
  const execute=page('JourneyExecutePage');execute.getUIContext=e.getUIContext;
  execute.onPageShow();await frame();
  let count=0,errands=0;
  while (execute.current && count++<40) {
    if (execute.current.range.phase==='errand') errands++;
    await execute.complete();
    assert.equal(execute.errorText,'');
  }
  assert.equal(errands,1);
  assert.equal((await recovery.read()).completed,true);
  execute.onPageHide();
  console.log('PASS new profile, home, chosen errand, draft, route selection, execution and one completed errand');
  await require('./end-and-shortcuts.cjs')({page,repo,tripService,load,pushed,frame,router,place,f,recovery});
  const oldPlaces=[place(f.D),place(f.H)];
  const legacyId='legacy-fixture';
  const actions=[{type:'errand',placeId:f.D.id},{type:'walk',fromPlaceId:f.D.id,toPlaceId:f.H.id}];
  const context={tripId:legacyId,origin:oldPlaces[0],errand:oldPlaces[0],personGoal:oldPlaces[1],places:oldPlaces,
    vehicles:[{vehicleId:'car-old',kind:'car',usableThisTrip:true,currentPlaceId:f.H.id,goalPlaceId:f.H.id}]};
  const plans={acquiredAtMs:Date.now()-1000,expiresAtMs:Date.now()+600000,basePlanId:'old',
    candidatePlans:[{planId:'old',actions,legs:[]}]};
  const progress={tripId:legacyId,planId:'old',stepIndex:0,state:'running',personAtPlaceId:f.D.id,
    vehiclesAt:{'car-old':f.H.id},startedAtSec:Math.floor(Date.now()/1000),updatedAtSec:Math.floor(Date.now()/1000),
    lastEvent:'started',steps:actions.map((a,i)=>({stepIndex:i,fromActionIndex:i,toActionIndex:i,kind:a.type,done:false}))};
  const seedLegacy=async oldPlans=>repo.editRecords(entries=>{
    entries.clear();
    entries.set('places.v1',JSON.stringify(oldPlaces));
    entries.set('activeTrip.v1',JSON.stringify({tripId:legacyId}));
    entries.set('trip.'+legacyId+'.context.v1',JSON.stringify(context));
    entries.set('trip.'+legacyId+'.plans.v1',JSON.stringify(oldPlans));
    entries.set('trip.'+legacyId+'.progress.v1',JSON.stringify(progress));
  });
  await seedLegacy(plans);
  // Give the default parking place its own profile reference before the legacy trip ends.
  await repo.saveProfile({profileId:'legacy-user',vehicles:context.vehicles,homePlaceId:f.H.id,
    workPlaceId:f.D.id,knownParkingPlaceIds:[],updatedAtSec:1});
  const home=page('Index');home.onPageShow();await frame();
  assert.equal(home.canEnd(),true,'valid legacy execution can end from Home');
  let confirmHome=false;
  home.getUIContext=()=>({getPromptAction:()=>({showDialog:async()=>({index:confirmHome?1:0})})});
  const legacyRevision=home.facts.revision;
  await home.askEnd();
  assert.equal((await recovery.read()).revision,legacyRevision);
  await home.startPlanning();
  assert.equal(pushed.at(-1).url,'pages/ExecutePage',home.errorText);
  home.onPageHide();
  const legacy=page('ExecutePage');legacy.onPageShow();await frame();
  assert.equal(legacy.isErrandStep(),true,legacy.errorText);
  legacy.getUIContext=home.getUIContext;
  await legacy.abandon();
  assert.equal((await recovery.read()).revision,legacyRevision,legacy.errorText);
  legacy.managing=true;
  legacy.showSteps=true;
  assert.equal(legacy.onBackPress(),true);
  assert.equal(legacy.managing,false);
  assert.equal(legacy.showSteps,false);
  assert.equal(legacy.progress.stepIndex,0,'leaving legacy management must not advance the trip');
  assert.equal(legacy.onBackPress(),false,'allow the system to leave the main legacy step');
  await legacy.completeStep();
  assert.equal(legacy.progress.stepIndex,1,legacy.errorText);
  assert.equal(legacy.currentStepLabel(),oldPlaces[0].label+'出发\n步行到'+oldPlaces[1].label);
  // An older location label may contain provider transliteration. Read-only
  // steps and copied directions must not echo it or manufacture a translation.
  const historic=page('ExecutePage');
  const fix={...legacy.trip.origin,label:'近QingHeWestExit_73477',source:'mixed',
    origin:'user',nearNameProvider:'huaweimapkit',address:undefined};
  historic.trip={...legacy.trip,origin:fix};
  historic.plan=legacy.plan;
  historic.progress=legacy.progress;
  const rendered=historic.currentStepLabel();
  assert.match(rendered,/无中文地名/);
  assert.doesNotMatch(rendered,/QingHe|改选/);
  await historic.copyCurrent();
  assert.match(copied.at(-1),/无中文地名/);
  assert.doesNotMatch(copied.at(-1),/QingHe|改选/);
  assert.equal(fix.label,'近QingHeWestExit_73477');
  assert.equal(legacy.progress.stepIndex,1);
  assert.equal((await recovery.read()).task,'done');
  legacy.onPageHide();
  legacy.onPageShow();await frame();
  assert.equal(legacy.progress.stepIndex,1);
  await legacy.completeStep();
  assert.equal((await recovery.read()).state,'ended',legacy.errorText);
  await frame();assert.equal(legacy.outcome,'行程已完成',legacy.errorText);
  legacy.onPageHide();
  console.log('PASS valid V1 opens the original execution directly, advances, resumes and finishes');
  home.onPageShow();await frame();
  assert.match(home.mainLabel(),/搜索/);
  await home.startPlanning();
  assert.equal(pushed.at(-1).url,'pages/SearchPage');
  await home.useShortcut('work');
  assert.equal(pushed.at(-1).url,'pages/ConfirmPage',home.errorText);
  home.onPageHide();
  const afterLegacy=page('ConfirmPage');
  await afterLegacy.refresh();await afterLegacy.confirm();
  assert.equal(pushed.at(-1).url,'pages/JourneyPlanPage',afterLegacy.errorText);
  const newService=load('application/JourneyServiceV2').journeyServiceV2;
  const afterLegacyPlan=newService.planningState().saved;
  await newService.start(afterLegacyPlan.journey.presentations.find(p=>p.canStart).planId,afterLegacyPlan);
  assert.equal((await recovery.read()).state,'live');
  home.onPageShow();await frame();
  assert.equal(home.canEnd(),true,'valid V2 execution can end from Home');
  confirmHome=true;
  await home.askEnd();home.onPageHide();
  assert.equal((await recovery.read()).state,'ended');
  home.onPageShow();await frame();
  assert.equal(home.canEnd(),false);
  assert.match(home.mainLabel(),/搜索/);
  home.onPageHide();
  console.log('PASS direct end from Home for live V1 and V2, cancelling V1 preserves the original step and ending V2 restores search');
  console.log('PASS finished V1 pointer allows fresh search, home shortcut and a new V2 execution');
  await seedLegacy({...plans,acquiredAtMs:undefined,expiresAtMs:undefined});
  home.onPageShow();await frame();
  await home.startPlanning();
  assert.equal(pushed.at(-1).url,'pages/RecoveryPage',home.errorText);
  home.onPageHide();
  legacy.onPageShow();await frame();
  assert.equal(legacy.trip,null);
  assert.equal(legacy.progress,null);
  legacy.onPageHide();
  console.log('PASS V1 without provenance routes to recovery and cannot expose the old steps');
  const originalChoice=privacyService.state;
  privacyService.state=async()=>'required';
  const locked=page('RecoveryPage');
  locked.onPageShow();await frame();
  assert.equal(locked.data,null);
  locked.onPageHide();
  const first=page('Index');
  first.onPageShow();await frame();
  assert.equal(first.privacyChoice,'required');
  privacyService.accept=async()=>{throw Error('fixture consent save failed');};
  await first.choosePrivacy(true);
  assert.equal(first.privacyChoice,'required');
  assert.match(first.errorText,/save failed/);
  privacyService.useLocalOnly=async()=>{invalidateData();online=false;privacyService.state=originalChoice;};
  await first.localAccess();await frame();
  assert.equal(first.privacyChoice,'declined');
  assert.equal(first.ready,true);
  assert.equal(first.needsReview,true);
  first.onPageHide();
  console.log('PASS consent save failure still permits a deliberate switch to the local recovery path');
  privacyService.state=originalChoice;
  Date.now=realNow;
  console.log('PASS undecided consent cannot expose quarantined data through direct recovery entry');
  await checkPrivacyPage();
}

async function checkPrivacyPage() {
  const { PreferencesRepository } = load('storage/PreferencesRepository');
  await PreferencesRepository.eraseTripData({});
  await setPrivacyChoice('accepted');
  const fresh = new PreferencesRepository({});
  await fresh.guard(); // A previous scenario advanced the device clock and then restored it.
  const note = '只在找车页可见的合成线索';
  const facts = {revision:'privacy-A',tripId:'privacy-trip',state:'needsReview',reason:'synthetic',task:'done',
    vehicles:[{id:'bike-1',kind:'ebike',status:'pendingPickup',parkingId:'stop-A',note,noteAtMs:Date.now()}],
    missing:[],canPlan:true};
  await fresh.editRecords(entries=>entries.set('recovery.v3',JSON.stringify(facts)));
  params={};
  const d=page('PrivacyPage');
  d.aboutToAppear();
  d.onPageShow();
  await frame();
  assert.equal(d.choice,'accepted');
  d.show('summary');
  await frame();
  assert.ok(d.hasRecovery);
  assert.ok(d.summary.length>0&&!d.summary.includes(note));
  await d.copySummary();
  assert.equal(copied.at(-1),d.summary);
  d.show('withdraw');
  await frame();
  assert.match(d.warning,/电瓶车/);
  await d.confirm();
  assert.equal(d.choice,'declined');
  d.show('accept');
  await frame();
  assert.equal(d.onBackPress(),true,'leaving the consent review must not enable networking');
  await frame();
  assert.equal(d.section,'settings');
  assert.equal(d.choice,'declined');
  await d.confirm(); // A queued tap after the confirmation closes cannot turn access back on.
  assert.equal(await load('application/PrivacyGate').privacyChoice(),'declined');
  assert.equal((await recovery.read()).vehicles[0].note,note);
  d.show('erase');
  await frame();
  assert.match(d.warning,/电瓶车/);
  assert.equal(d.onBackPress(),true);
  await frame();
  assert.equal((await recovery.read()).vehicles[0].note,note);
  d.show('erase');
  await frame();
  failErase=true;
  await d.confirm();
  assert.match(d.note,/清除未完成/);
  assert.equal(d.section,'erase');
  failErase=false;
  await d.confirm();
  assert.equal(d.section,'settings',d.note+' '+d.warning);
  assert.equal(d.choice,'declined');
  assert.deepEqual((await recovery.read()).vehicles,[]);
  d.onPageHide();
  console.log('PASS privacy callbacks: summary copy, withdrawal, per-vehicle warning, cancel, failed erase and retry');
}
run().then(async () => {
  const harness = {page,repo,tripService,load,pushed,frame,router};
  const publication=load('config/PrivacyPublication');
  const hosted=load('application/HostedPrivacy');
  const originalMode=publication.HUAWEI_HOSTED;
  const originalOpen=hosted.openAgreement;
  const home=page('Index'), settings=page('PrivacyPage');
  const documents=[];
  let reads=0;
  try {
    publication.HUAWEI_HOSTED=true;
    hosted.hostedSession.pause();
    home.loadHome=async()=>{reads++;};
    home.onPageShow();
    assert.equal(home.waitingForAgreement,true);
    home.openExample();
    assert.equal(home.exampleOpen,false,'a sample must not bypass the system agreement');
    assert.equal(reads,0,'no trip data or map choices before system consent');
    await home.retryAgreement();
    assert.equal(reads,0);
    assert.ok(home.errorText);
    hosted.openAgreement=async terms=>{documents.push(terms);return '';};
    const before=pushed.length;
    home.openPrivacy('privacy');
    home.openPrivacy('terms');
    await settings.viewDocument('terms');
    await settings.viewDocument('privacy');
    assert.deepEqual(documents,[false,true,true,false]);
    assert.equal(before,pushed.length,'hosted mode does not open a second self-hosted policy');
    assert.equal(settings.busy,false);
    console.log('PASS hosted home blocks early reads and both pages use the hosted privacy and terms URLs');
  } finally {
    home.onPageHide();
    publication.HUAWEI_HOSTED=originalMode;
    hosted.openAgreement=originalOpen;
  }
  await require('./home-example.cjs')({...harness,privacyService,data});
  await require('./home-entry.cjs')(harness);
  online = true; // Simulated accepted choice for the independent location callbacks.
  await require('./trip-entry.cjs')(harness);
  await require('./pilot-ui.cjs')({...harness,pilotUI});
}).catch(error=>{console.error(error);process.exitCode=1;});
