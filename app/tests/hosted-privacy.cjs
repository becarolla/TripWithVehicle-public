// Run with node app/tests/hosted-privacy.cjs. Real production lifecycle, simulated platform and no network.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_PATH ||
  require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
const root = path.resolve(__dirname, '../entry/src/main/ets');
function load(name, modules) {
  const source = fs.readFileSync(path.join(root,name+'.ets'),'utf8');
  const code = ts.transpileModule(source, {compilerOptions:{
    target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS
  }}).outputText;
  const result={};
  Function('exports','require',code)(result,id=>{
    assert.ok(Object.hasOwn(modules,id),'unmocked '+id);
    return modules[id];
  });
  return result;
}
const stateEvent='usual.event.PRIVACY_STATE_CHANGED';
const acceptedEvent={event:stateEvent,data:JSON.stringify({resultType:1,appIndex:0})};
const nextTurn=()=>new Promise(resolve=>setImmediate(resolve));
function commonEvents() {
  const active=new Map();
  return {
    active, created:0,
    createSubscriberSync(info) {
      this.created++;
      if(this.fail==='create')throw Error('create failed');
      return info;
    },
    async subscribeToEvent(subscriber,callback) {
      if(this.fail==='subscribe')throw Error('registration failed');
      if(this.wait)await this.wait;
      active.set(subscriber,callback);
    },
    unsubscribe(subscriber) {
      if(this.fail==='unsubscribe')throw Error('unsubscribe failed');
      active.delete(subscriber);
    },
    emit(data=acceptedEvent) {
      for(const [sub,callback] of [...active])if(sub.events.includes(data.event))callback(data);
    }
  };
}
function setup(hosted) {
  const calls=[], visits=[], opened=[], invalidated=[];
  const events=commonEvents();
  const config={HUAWEI_HOSTED:hosted};
  const mock={
    status:[], requests:0, reads:0,
    info:{type:1,privacyInfo:[]},
    AppPrivacyType:{PRIVACY_AGREEMENT:1,USER_AGREEMENT:2},
    AppPrivacyResultType:{FULL_MODE_AGREED:1},AppPrivacyMgmtType:{FULL_MODE:1},
    AppPrivacyLinkType:{PRIVACY_STATEMENT_LINK:1,USER_AGREEMENT_LINK:2},
    getAppPrivacyResult(){ this.reads++;if(this.status instanceof Error)throw this.status;return this.status; },
    getAppPrivacyMgmtInfo(){ this.reads++;return this.info; },
    async requestAppPrivacyConsent(){ this.requests++;if(this.request)await this.request(); }
  };
  const appContext={attach(){},get:()=>({startAbility:async want=>opened.push(want)})};
  const shared={
    '../config/PrivacyPublication':config,'../config/AppContext':{appContext},
    '@kit.AppGalleryKit':{privacyManager:mock},
    '@kit.BasicServicesKit':{commonEventManager:events}
  };
  const bridge=load('application/HostedPrivacy',shared);
  const Entry=load('entryability/EntryAbility',{
    ...shared,'@kit.AbilityKit':{UIAbility:class{context={applicationInfo:{appIndex:0}}}},'@kit.PerformanceAnalysisKit':{hilog:{info(){},error(){}}},
    '../application/HostedPrivacy':bridge,
    '../application/PrivacyGate':{invalidatePrivacyRequests:()=>invalidated.push('requests')},
    '../storage/RetentionClock':{invalidateData:()=>invalidated.push('memory')},
    '../application/RecoveryService':{recovery:{visibility:v=>calls.push('visible '+v)}},
    '../application/PilotMetrics':{pilotMetrics:{
      foreground:()=>calls.push('start'), background:()=>calls.push('stop'),
      record:(name,phase)=>calls.push([name,phase].join(' '))
    }},
    '../application/PilotDiagnostic':{pilotDiagnostic:{clear(){}}},
    '../storage/RetainedData':{setIntegrityObserver:fn=>{if(fn)calls.push('observer');}}
  }).default;
  const ability=new Entry();
  ability.onCreate({},{});
  ability.onWindowStageCreate({loadContent:(route,done)=>{visits.push(route);done({code:0});}});
  return {ability,mock,calls,opened,visits,events,invalidated,...bridge};
}
const both=[{type:1,result:1},{type:2,result:1}];
const activated=['observer','app_open cold','visible true','start'];
async function systemConsent() {
  const s=setup(true);
  s.ability.onForeground();
  await nextTurn();
  // A signed broadcast is only a wake-up signal. It cannot replace the SDK's current results.
  for(const status of [[],[both[0]],[both[0],{type:2,result:2}],new Error('not ready')]) {
    s.mock.status=status;
    s.events.emit();
    await nextTurn();
    assert.equal(s.hostedSession.ready(),false);
    assert.deepEqual(s.calls,[]);
  }
  const queued=[...s.events.active.values()];
  s.mock.status=both;
  s.events.emit();
  await nextTurn();
  assert.equal(s.hostedSession.ready(),true,'native first-run consent must unlock without another foreground or tap');
  assert.deepEqual(s.calls,activated);
  assert.equal(s.mock.requests,0);
  assert.equal(s.events.active.size,0);
  for(const cb of queued)cb(acceptedEvent);
  await nextTurn();
  assert.deepEqual(s.calls,activated,'queued duplicate cannot activate twice');

  // A signature can arrive before the async listener is registered.
  const between=setup(true);
  let release;
  between.events.wait=new Promise(done=>{release=done;});
  between.ability.onForeground();
  await nextTurn();
  assert.equal(between.events.created,1);
  between.mock.status=both;
  release();
  await nextTurn();
  assert.deepEqual(between.calls,activated,'registration completion must recheck the SDK');
  assert.equal(between.events.active.size,0);
  console.log('PASS system consent while foreground, delayed registration, transient lookup errors and duplicate events');
}
async function pendingSession() {
  for(const stop of ['onBackground','onDestroy']) {
    const waiting=setup(true);
    waiting.ability.onForeground();
    await nextTurn();
    assert.equal(waiting.events.active.size,1);
    const [queued]=waiting.events.active.values();
    waiting.ability[stop]();
    waiting.mock.status=both;
    queued(acceptedEvent);
    await nextTurn();
    assert.equal(waiting.events.active.size,0);
    assert.deepEqual(waiting.calls,[]);
    assert.equal(waiting.hostedSession.ready(),false);
    if(stop==='onBackground') {
      waiting.ability.onForeground();
      assert.deepEqual(waiting.calls,activated);
    }

    const late=setup(true);
    let release;
    late.events.wait=new Promise(done=>{release=done;});
    late.ability.onForeground();
    await nextTurn();
    assert.equal(late.events.created,1);
    late.ability[stop]();
    late.mock.status=both;
    release();
    await nextTurn();
    assert.equal(late.events.active.size,0,'late registration must be cancelled after '+stop);
    assert.deepEqual(late.calls,[]);
  }
  console.log('PASS background and destroy discard queued events and late registration');
  for(const fail of ['create','subscribe','unsubscribe']) {
    const s=setup(true);
    s.events.fail=fail;
    s.ability.onForeground();
    await nextTurn();
    assert.deepEqual(s.calls,[]);
    s.mock.status=both;
    await s.hostedSession.retry();
    assert.deepEqual(s.calls,activated);
    s.ability.onBackground();
    s.events.emit();
    await nextTurn();
    assert.equal(s.hostedSession.ready(),false);
    assert.equal(s.mock.requests,0);
  }
  console.log('PASS event API failures keep manual verification available and stale callbacks inert');
  // A synchronous create failure may coincide with the native dialog completing. The
  // callback and check() must not both tell EntryAbility to activate the same session.
  const simultaneous=setup(true);
  simultaneous.events.fail='create';
  simultaneous.mock.getAppPrivacyResult=()=>simultaneous.mock.reads++ ? both : [];
  simultaneous.ability.onForeground();
  await nextTurn();
  assert.deepEqual(simultaneous.calls,activated,'an immediate failure and a successful recheck must activate once');
  console.log('PASS consent racing with synchronous registration failure activates exactly once');
}
(async()=>{
  const local=setup(false);
  local.ability.onForeground();
  assert.equal(local.hostedSession.ready(),true);
  assert.deepEqual(local.calls,['observer','app_open cold','visible true','start']);
  assert.equal(local.mock.reads,0);
  assert.equal(local.events.created,0);
  local.ability.onBackground();local.ability.onDestroy();
  assert.deepEqual(local.invalidated,[]);
  console.log('PASS private and independent builds do not query platform consent');
  for(const status of [[],[both[0]],[both[1]],[both[0],{type:2,result:0}],
    [both[1],{type:1,result:2}],new Error('not linked')]) {
    const s=setup(true);
    s.mock.status=status;
    s.ability.onForeground();
    assert.equal(s.hostedSession.ready(),false);
    assert.equal(s.mock.requests,0);
    s.ability.onBackground();s.ability.onDestroy();
    assert.deepEqual(s.calls,[]);
    assert.deepEqual(s.invalidated,[],'never touch existing data on unconfirmed first launch');
  }
  console.log('PASS missing, rejected, changed, unsupported or incomplete agreements block startup');
  await systemConsent();
  await pendingSession();
  const s=setup(true);
  s.ability.onForeground();
  s.mock.request=async()=>{s.mock.status=both;};
  await s.hostedSession.retry();
  assert.equal(s.mock.requests,1);
  assert.deepEqual(s.calls,['observer','app_open cold','visible true','start']);
  await s.hostedSession.retry();
  assert.equal(s.mock.requests,1);
  s.ability.onBackground();
  s.ability.onForeground();
  assert.deepEqual(s.invalidated,[],'ordinary foreground transitions preserve pending work');
  s.ability.onBackground();
  s.mock.status=[both[0],{type:2,result:2}];
  s.ability.onForeground();
  assert.equal(s.hostedSession.ready(),false);
  assert.deepEqual(s.visits,['pages/Index','pages/Index']);
  assert.equal(s.calls.at(-1),'visible false');
  assert.deepEqual(s.invalidated.slice().sort(),['memory','requests']);
  s.mock.status=both;s.ability.onForeground();
  assert.equal(s.hostedSession.ready(),true);
  assert.equal(s.calls.filter(x=>x==='app_open cold').length,1);
  const late=setup(true);
  late.ability.onForeground();
  late.mock.request=async()=>{late.ability.onBackground();late.mock.status=both;};
  await late.hostedSession.retry();
  assert.equal(late.hostedSession.ready(),false);
  assert.deepEqual(late.calls,[]);
  console.log('PASS deliberate retry, resumption and background changes preserve consent boundaries');
  s.mock.info.privacyInfo=[{type:1,url:'https://example.invalid/policy?v=1'},{type:2,url:'https://example.invalid/terms'}];
  assert.equal(await s.openAgreement(false),'');
  assert.equal(await s.openAgreement(true),'');
  s.mock.info.privacyInfo[0].url='https://example.invalid/policy?v=2';
  assert.equal(await s.openAgreement(false),'');
  assert.deepEqual(s.opened.map(x=>x.uri),['https://example.invalid/policy?v=1','https://example.invalid/terms','https://example.invalid/policy?v=2']);
  for(const url of ['http://example.invalid/', 'file:///private', 'https://user@example.invalid', '']) {
    s.mock.info.privacyInfo=[{type:1,url}];
    assert.ok(await s.openAgreement(false));
    assert.ok(await s.openAgreement(true));
  }
  s.mock.info={type:0,privacyInfo:[{type:1,url:'https://example.invalid/'}]};
  assert.ok(await s.openAgreement(false));
  assert.equal(s.opened.length,3);
  console.log('PASS policy and agreement resolve independently on every tap, unsupported links stay closed');
})().catch(error=>{console.error(error);process.exitCode=1;});
