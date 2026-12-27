// Local-only ArkTS tests. The virtual clocks exercise time boundaries without waiting in real time.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {randomUUID} = require('node:crypto');
const ts = require(process.env.TYPESCRIPT_PATH ||
  require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
const root = path.resolve(__dirname,'../entry/src/main/ets');
let wall = new Date(2026,11,16,17).getTime(), monotonic = 5000;
let policy = 'accepted', writes = true, posts = 0;
const data = new Map(), timers = new Map();
let next = 0;
const mock = {
  'BuildProfile': {DEBUG:true, VERSION_CODE:1000016, VERSION_NAME:'1.0.16'},
  'config/AppContext':{appContext:{get:()=>({})}},
  'application/PrivacyGate': {privacyChoice:async()=>policy,privacyEpoch:()=>0},
  '@kit.ArkData': {preferences:{getPreferences:async(_,o)=>{
    assert.equal(o.name,'twv_pilot_v2');
    return {get:async(k,f)=>data.get(k)??f, put:async(k,v)=>{
      if (!writes) throw Error('preferences failed'); data.set(k,v);
    },flush:async()=>{}};
  }}},
  '@kit.ArkTS':{util:{generateRandomUUID:randomUUID}},
  '@kit.BasicServicesKit':{deviceInfo:{sdkApiVersion:26},systemDateTime:{TimeType:{STARTUP:0},getUptime:()=>monotonic}},
  '@trip/planner-core/src/location':require('../../planner-core/dist/location'),
  '@kit.NetworkKit':{http:{RequestMethod:{POST:'POST'},HttpDataType:{STRING:'STRING'},createHttp:()=>({
    request:async()=>{posts++;throw Error('offline')},destroy(){}
  })}}
};
const VirtualDate = class extends Date { static now() {return wall;} };
function load(id) {
  if (mock[id]) return mock[id];
  const source = fs.readFileSync(path.join(root,id+'.ets'),'utf8');
  const js = ts.transpileModule(source,{compilerOptions:{
    module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText;
  const module = mock[id] = {};
  const req = s=>load(s.startsWith('.') ? path.posix.join(path.posix.dirname(id),s) : s);
  new Function('require','exports','Date','setTimeout','clearTimeout',js)(req,module,VirtualDate,
    (fn,delay)=>{timers.set(++next,{fn,delay});return next},id=>timers.delete(id));
  return module;
}
const {pilotMetrics:m,planMode} = load('application/PilotMetrics');
const {pilotDiagnostic:diag} = load('application/PilotDiagnostic');
const {PilotStore,page,increase,localDate,snapshot} = load('application/PilotStore');
const {PilotPlanning:Round,fleetGroup,recordAdoption,markVisible} = load('application/PilotPlanning');
const {PilotUpload} = load('application/PilotUpload');
const config = load('config/PilotConfig');
const input={points:[],vehicles:[{id:'PRIVATE_CAR'}]};
const plan={id:'PRIVATE_PLAN',actions:[{kind:'travel',mode:'ebike'},{kind:'travel',mode:'transit'}]};
const card={planId:plan.id,canStart:true,steps:[{}]};
const journey=(cards=[card],issue)=>({input,result:{representatives:[plan],truncated:true,providerIssue:issue},
  candidates:{truncated:false},audit:{rejected:[]},queries:{providerCalls:2},presentations:cards});
const state=async()=>{await m.enabled(); return JSON.parse(data.get('local.v2'));};
function total(s,name,bucket) {
  return s.days.flatMap(r=>r.counts).filter(c=>c.name===name && (!bucket||c.bucket===bucket))
    .reduce((n,x)=>n+x.count,0);
}
const tick=()=>new Promise(done=>setImmediate(done));
async function run() {
  assert.equal(config.PILOT_UPLOAD_CONFIGURED,false);
  assert.equal(config.PILOT_TOKEN,'');
  assert.equal(config.PILOT_ENDPOINT,'');
  m.foreground();
  m.record('app_open','cold');
  m.record('privacy_decision','accepted');
  m.record('home_view','idle.empty');
  m.record('home_view','idle.empty');
  m.record('profile_created','created.bike');
  m.record('profile_created','created.bike');
  m.record('planning_entry','home');
  m.record('confirm_view','new');
  m.record('confirm_view','new');
  m.record('search_selected','PRIVATE_SEARCH');
  const r=new Round('PRIVATE_CALC','new',input);
  r.observe({api:'walk',retry:false,outcome:'network',code:1002600001});
  r.observe({api:'walk',retry:true,outcome:'ok'});
  monotonic+=3000;
  r.preview(journey());r.preview(journey());
  m.record('plan_view','one.early');
  markVisible('PRIVATE_CALC');
  m.write(s=>{recordAdoption(s,'PRIVATE_CALC',true);recordAdoption(s,'PRIVATE_CALC',false)});
  monotonic+=7001;
  r.complete(journey([card,{...card,planId:'alt'}]),5);
  r.fail('search',false);
  m.record('plan_view','many.final');
  let s=await state();
  for (const b of ['open','consent','profile','plan','ready']) assert.equal(total(s,'activation',b),1,b);
  for (const b of ['entry','place','confirm','plan','ready','visible']) assert.equal(total(s,'intention',b),1,b);
  for (const b of ['start','ready','adopted','earlyStart','final','multiple']) assert.equal(total(s,'quality','new.one.'+b),1,b);
  for (const n of ['first_open','profile_created','active_day','first_plan_ready','plan_start','plan_first_ready','plan_outcome']) {
    assert.equal(total(s,n),1,n);
  }
  assert.equal(total(s,'plan_first_ready','new.one.le3'),1);
  assert.equal(total(s,'plan_complete','new.one.gt10le30'),1);
  assert.equal(total(s,'plan_outcome','new.one.finalMany'),1);
  assert.equal(total(s,'map_usage','walk'),2);
  assert.equal(total(s,'map_error','walk.network.first'),1);
  assert.equal(total(s,'map_retry','walk'),1);
  assert.equal(total(s,'sdk_calls','new.one'),2);
  assert.equal(total(s,'search_selected'),0);
  assert.equal(planMode(plan),'bikeTransit');
  assert.equal(planMode({...plan,actions:[...plan.actions,{kind:'travel',mode:'drive'}]}),'mixed');
  assert.equal(fleetGroup({points:[],vehicles:[{currentPointId:'1',goalPointId:'2'},
    {currentPointId:'2',goalPointId:'1'}]}),'twoMoveBoth');
  assert.equal(fleetGroup({points:[{id:'a',lat:31,lng:121},{id:'b',lat:31.00001,lng:121}],
    vehicles:[{currentPointId:'a',goalPointId:'b'},{currentPointId:'2',goalPointId:'1'}]}),'twoOther');
  assert.doesNotMatch(JSON.stringify(s),/PRIVATE|1002600001/);
  assert.equal(timers.size,0);
  console.log('PASS first-use, intention, comparable plans, preview adoption, deduplication and call accounting');

  const originalDay=localDate();
  for(const [expected,cards,n] of [['noPlan',[],0],['noOffer',[],3],['parkingOnly',[{...card,canStart:false}],1],
    ['finalOne',[card,card],1]]) {
    const run=new Round('X','parking',input);
    run.complete(journey(cards),n);
    assert.equal(total(await state(),'plan_outcome','parking.one.'+expected),1);
  }
  const reroute=new Round('Y','replan',{...input,vehicles:[],resuming:true,startPhase:'return'});
  reroute.complete(journey([{...card,steps:[],canStart:false}]),1);
  const failed=new Round('Z','new',input);
  failed.preview(journey());failed.fail('storage',false);failed.fail('search',false);
  const quota=new Round('Z','new',input);
  quota.observe({api:'transit',retry:false,outcome:'quota',code:1002600001});
  quota.complete(journey([],'quota'),0);
  assert.match(diag.summary('compare'),/额度不足/);
  assert.doesNotMatch(diag.summary('compare'),/PRIVATE/);
  const early=new Round('E','new',input);
  early.preview(journey());early.complete(journey([]),0);
  const cancelled=new Round('K','replan',input);
  cancelled.fail('search',true); cancelled.complete(journey(),1);
  const cross=new Round('N','new',input);
  wall+=86400000; monotonic+=30001;
  cross.complete(journey(),1);
  m.record('app_open','cold');
  s=await state();
  assert.equal(total(s,'remaining_replanned','after'),1);
  assert.equal(total(s,'plan_outcome','remaining.none.noSteps'),1);
  assert.equal(total(s,'sdk_measured','remaining.none'),0);
  assert.equal(total(s,'plan_outcome','new.one.earlyError'),1);
  assert.equal(total(s,'plan_failed','storage.storage'),1);
  assert.equal(total(s,'plan_outcome','new.one.earlyOnly'),1);
  assert.equal(total(s,'plan_outcome','replan.one.cancelled'),1);
  assert.equal(total(s,'plan_start'),total(s,'plan_outcome'));
  assert.equal(s.days[0].day,originalDay);
  assert.equal(s.days[0].counts.find(c=>c.bucket==='new.one.gt30'&&c.name==='plan_first_ready').count,1);
  assert.notEqual(s.days[0].reportId,s.days[1].reportId);
  for(let i=0;i<2;i++) new Round('next','new',input).complete(journey(),1);
  wall+=14*86400000;
  m.record('app_open','cold');
  s=await state();
  for(const b of ['d7','d14','observed7','observed14']) assert.equal(total({days:[s.days[0]]},'return_usage',b),1,b);
  wall+=13*86400000;
  assert.equal((await state()).days.some(d=>d.day===originalDay),false);
  wall-=86400000*14;
  assert.equal((await state()).days.some(d=>d.day>localDate()),false);
  console.log('PASS zero-result reasons, cancellation, early failure, no steps, midnight, reuse and expiry');

  writes=false;
  await assert.rejects(m.setEnabled(false),/preferences failed/);
  await assert.rejects(m.enabled(),/preferences failed/);
  writes=true;
  assert.equal(await m.enabled(),false);
  await m.setEnabled(true);
  const obsolete=new Round('late','new',input);
  await m.setEnabled(false);
  m.record('app_open','cold');
  await m.setEnabled(true);
  obsolete.complete(journey(),1);
  assert.deepEqual((await state()).days,[]);
  writes=false;m.record('home_view','idle.empty');await tick();writes=true;
  assert.deepEqual((await state()).days,[]);
  const lost=new Round('interrupted','new',input);
  lost.preview(journey());
  assert.equal((await state()).pending.ready,true);
  const recovered=await new PilotStore().inspect();
  assert.equal(total(recovered,'plan_outcome','new.one.earlyInterrupted'),1);
  assert.equal(total(await new PilotStore().inspect(),'plan_outcome'),1);
  assert.equal(recovered.pending,undefined);
  await m.clear();
  assert.equal((await state()).enabled,true);
  assert.equal(diag.summary(),'');
  assert.equal(posts,0);
  console.log('PASS pending recovery, disabled generations, write failure isolation and manual clear');

  m.record('planning_entry','home');
  m.record('confirm_view','new');
  const previous=new Round('previous','new',input);
  m.record('planning_entry','workShortcut');
  m.record('confirm_view','new');
  previous.complete(journey(),1,1);
  markVisible('previous');
  m.write(s=>recordAdoption(s,'previous',false));
  s=await state();
  assert.equal(total(s,'integrity_failed','computed'),1);
  assert.deepEqual(s.intent.steps,['entry','place','confirm']);
  assert.equal(total(s,'intention','adopted'),0);
  await m.clear();
  m.record('app_open','cold');
  const opened=localDate();
  assert.equal(total(await state(),'first_open','unknown'),1);
  wall+=86400000;
  m.record('app_open','cold');
  m.record('first_open','fresh');
  m.record('home_view','idle.empty');
  s=await state();
  assert.equal(total(s,'first_open'),1);
  assert.equal(total(s,'first_open','fresh'),1);
  assert.equal(s.firstDay,opened);
  assert.equal(s.days[0].counts.find(c=>c.name==='activation').bucket,'open');
  assert.equal(snapshot(s.days[0]),undefined);
  await m.clear();
  console.log('PASS earlier request cannot claim a new intention, first day stays attached to cold launch');

  config.PILOT_UPLOAD_CONFIGURED=true;
  const store=new PilotStore(), uploader=new PilotUpload(store);
  await store.record(s=>increase(page(s,localDate()),'app_open','cold'));
  assert(snapshot((await store.inspect()).days[0]));
  uploader.foreground();
  for(const delay of [2000,5000,30000,120000]) {
    assert.equal(timers.size,1);
    const event=timers.values().next().value;
    assert.equal(event.delay,delay);
    timers.clear(); wall+=delay;
    event.fn();await tick();
  }
  assert.equal(posts,4);
  assert.equal(timers.size,0);
  assert.equal((await store.inspect()).failures,4);
  assert.equal((await store.inspect()).days[0].revision,1);
  uploader.stop(); uploader.foreground();
  assert.equal(timers.size,1); uploader.stop(); assert.equal(timers.size,0);
  uploader.foreground();policy='declined';await uploader.flush();assert.equal(posts,4);uploader.stop();
  policy='accepted';
  let code=429;
  mock['@kit.NetworkKit'].http.createHttp=()=>({
    request:async()=>({responseCode:code,header:{'Retry-After':'90'}}),destroy(){}
  });
  uploader.foreground();
  await uploader.flush();
  assert.equal(timers.values().next().value.delay,90000);
  code=401;
  await uploader.flush();
  assert.equal(timers.size,0);
  uploader.stop();
  config.PILOT_PERSONAL=false;
  assert.equal((await new PilotStore().inspect()).enabled,false);
  data.set('local.v2','broken');
  assert.equal((await new PilotStore().inspect()).enabled,false);
  data.clear();
  config.PILOT_PERSONAL=false;
  assert.equal((await new PilotStore().inspect()).enabled,false);
  console.log('PASS foreground timer, finite offline retries, no recursion, unreadable state and public default');
}
run().catch(e=>{console.error(e);process.exitCode=1});
