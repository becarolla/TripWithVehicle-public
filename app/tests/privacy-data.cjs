// Exercise separate trip, privacy and metrics stores; all requests are local fixtures.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.TYPESCRIPT_PATH || require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    fileName: filename.replace(/\.ets$/, '.ts'),
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};

function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}
const stores = new Map();
let blockPut, blockEntered, failChoiceFlush = false;
function storeFor(name) {
  if (!stores.has(name)) stores.set(name, new Map());
  const entries = stores.get(name);
  return {
    getAll: async () => Object.fromEntries(entries),
    get: async (key, fallback) => entries.has(key) ? entries.get(key) : fallback,
    put: async (key, value) => {
      if (blockPut && name === 'tripdata') {
        blockEntered.resolve();
        await blockPut.promise;
      }
      entries.set(key, value);
    },
    clear: async () => entries.clear(), delete: async key => entries.delete(key), flush: async () => {
      if (name === 'tripprivacy' && failChoiceFlush) {
        failChoiceFlush = false;
        throw new Error('模拟授权存储失败');
      }
    }
  };
}
const core = require('../../planner-core/dist');
let solving, releaseSolver;
let disclosure = 0, osGranted = false, allowSystemRequest = false, osDenied = false, approximateOnly = false;
const freshFix = () => ({ latitude:31, longitude:121, timeStamp:Date.now(), accuracy:20 });
let fix = freshFix;
const deviceEvents = [];
const kits = {};
const originalLoad = Module._load;
Module._load = function(id, parent, isMain) {
  if (Object.hasOwn(kits,id)) return kits[id];
  if (id==='BuildProfile') return {DEBUG:true, VERSION_CODE:1000016, VERSION_NAME:'1.0.16'};
  if (id==='@kit.ArkTS') return {util: {generateRandomUUID:()=>require('node:crypto').randomUUID()}};
  if (id === '@kit.ArkUI') return { promptAction: { showDialog: async () => {
    deviceEvents.push('disclosure'); return { index: disclosure };
  } } };
  if (id === '@kit.AbilityKit') return { UIAbility: class {}, abilityAccessCtrl: { PermissionStatus: {
    GRANTED: 0, DENIED: -1, NOT_DETERMINED: 1, INVALID: 2, RESTRICTED: 3 },
    createAtManager: () => ({
      getSelfPermissionStatus: p => {
        if (osDenied) return -1;
        if (approximateOnly) return p==='ohos.permission.LOCATION' ? -1 : 0;
        if (osGranted) return 0;
        return p==='ohos.permission.LOCATION' ? 2 : 1;
      },
      requestPermissionsFromUser: async (_,permissions) => {
        assert.deepEqual(permissions,['ohos.permission.APPROXIMATELY_LOCATION','ohos.permission.LOCATION']);
        deviceEvents.push('system-request'); osGranted=allowSystemRequest;
      }
    }) } };
  if (id === '@kit.LocationKit') return { geoLocationManager: {
    LocationRequestPriority: { FIRST_FIX: 1 }, LocationRequestScenario: { UNSET: 0 },
    getCurrentLocation: async options => { assert.ok(options.timeoutMs>0);deviceEvents.push('fix'); return fix(); }
  } };
  if (id === '@kit.ArkData') return { preferences: {
    getPreferences: async (_,opts) => storeFor(opts.name),
    deletePreferences: async (_,name) => storeFor(typeof name === 'string' ? name : name.name).clear(),
    removePreferencesFromCache: async () => {}
  } };
  if (id === '@kit.PerformanceAnalysisKit') return { hilog: { info:()=>{}, error:()=>{} } };
  if (id === '@trip/planner-core/harmony/HuaweiSdkGateway') return { createHuaweiJourneyPort: () => ({}) };
  if (id === '@trip/planner-core') return { ...core, planJourney: async () => {
    solving.resolve();
    await releaseSolver.promise;
    throw new Error('test provider returned after erasure');
  } };
  if (id === '@trip/planner-core/src/location') return require('../../planner-core/dist/location');
  if (id.startsWith('@kit.')) return {};
  return originalLoad.call(this,id,parent,isMain);
};
global.AppStorage = new Map([['pendingErrandId','old'],['activeTripId','old']]);
const native = path.resolve(__dirname,'../entry/src/main/ets');
const { appContext } = require(path.join(native,'config/AppContext.ets'));
appContext.attach({});
const { privacyService } = require(path.join(native,'application/PrivacyService.ets'));
const { pilotMetrics } = require(path.join(native,'application/PilotMetrics.ets'));
const { requireOnline, withOnlineAccess, choiceTime } = require(path.join(native,'application/PrivacyGate.ets'));
const v2 = require(path.join(native,'application/JourneyServiceV2.ets'));
const v1 = require(path.join(native,'application/TripService.ets'));
const { PreferencesRepository } = require(path.join(native,'storage/PreferencesRepository.ets'));
const { recovery } = require(path.join(native,'application/RecoveryService.ets'));
const planInput = require('../../planner-core/tests/fixtures.cjs').input();

(async () => {
  await storeFor('tripprivacy').put('online-map-policy-v1','accepted');
  const choices = storeFor('tripprivacy');
  const old = 'online-map-policy-v2', current = 'online-map-policy-v3';
  assert.equal(await privacyService.needsRenewal(),true,'v1 quarantine still supported');
  for (const [raw,preserve] of [['renew',true],['pending',false],['declined:'+Date.now(),false],
    ['accepted:0',false],['accepted:'+(Date.now()+60000),false],['accepted:1:2',false]]) {
    await choices.put(old,raw);
    assert.equal(await privacyService.needsRenewal(),preserve,'an older decision never overrides v2');
    await assert.rejects(requireOnline(),/隐私/);
  }
  await choices.put(old,'accepted:'+Date.now());
  assert.equal(await privacyService.needsRenewal(),true);
  await assert.rejects(requireOnline(),/隐私/);
  const acquired = Math.floor(Date.now()/1000)-3600;
  const legacyPlace = {placeId:'p-hw-test',label:'夹具-可核旧点',coord:{lat:31,lng:121,system:'GCJ02'},roles:[],
    providerRef:{provider:'huaweimapkit',queriedAtSec:acquired}};
  await storeFor('tripdata').put('profile.v1',JSON.stringify({
    profileId:'legacy',vehicles:[{vehicleId:'ebike',kind:'ebike',currentPlaceId:legacyPlace.placeId,
      goalPlaceId:legacyPlace.placeId,usableThisTrip:true}],knownParkingPlaceIds:[],
    homePlaceId:legacyPlace.placeId,workPlaceId:'missing'
  }));
  await storeFor('tripdata').put('places.v1',JSON.stringify([legacyPlace,
    {...legacyPlace,placeId:'missing',label:'夹具-来源不明',providerRef:undefined}]));
  await storeFor('tripdata').put('parking.kept.v1',JSON.stringify([{key:'test',vehicle:{id:'bike',note:'old-marker'}}]));
  assert.equal(await privacyService.state(),'required','legacy records are not consent');
  assert.equal(stores.get('tripdata').has('parking.kept.v1'),false,'upgrade purges retired parking history');
  assert.equal(await privacyService.needsRenewal(),true);
  assert.equal(choiceTime(),0);
  assert.equal(JSON.parse(stores.get('tripdata').get('profile.v1')).homePlaceId,legacyPlace.placeId);
  await assert.rejects(privacyService.localSummary(),/先选择/);
  const quarantined = JSON.parse(stores.get('tripdata').get('places.v1'));
  assert.deepEqual(quarantined.map(p=>p.placeId),[legacyPlace.placeId]);
  assert.equal(quarantined[0].acquiredAtMs,acquired*1000);
  let networkCalls = 0;
  await assert.rejects(withOnlineAccess(async () => { networkCalls++; }), /隐私/);
  assert.equal(networkCalls,0);
  const { SystemLocation } = require(path.join(native,'adapters/SystemLocation.ets'));
  const device = { applicationInfo: { accessTokenId: 1 } };
  await assert.rejects(SystemLocation.getCurrentLocation(device), /隐私/);
  assert.deepEqual(deviceEvents, []);
  failChoiceFlush=true;
  await assert.rejects(privacyService.accept(),/未能保存同意/);
  assert.equal(await privacyService.state(),'required');
  assert.equal(await privacyService.needsRenewal(),true,'failed renewal keeps valid data quarantined');
  await assert.rejects(requireOnline(),/隐私/);
  await privacyService.accept();
  assert.match(await choices.get(current,''),/^accepted:\d+$/);
  assert.equal(await choices.get(old,''),'');
  assert.equal(await choices.get('online-map-policy-v1',''),'');
  assert.ok(choiceTime()>0);
  assert.equal(await privacyService.needsRenewal(),false);
  assert.doesNotMatch(await privacyService.eraseWarning(true),/以前|历史|保留/);
  assert.doesNotMatch(await privacyService.eraseWarning(),/以前|历史|保留/);
  const savedChoiceTime = choiceTime();
  for (let i=0;i<3;i++) assert.equal(await privacyService.state(),'accepted','home revisit keeps the new choice');
  assert.equal(choiceTime(),savedChoiceTime);
  const upgraded = await new PreferencesRepository({}).loadProfile();
  assert.equal(upgraded.homePlaceId,legacyPlace.placeId);
  assert.deepEqual(upgraded.vehicles[0],{vehicleId:'ebike',kind:'ebike',goalPlaceId:legacyPlace.placeId});
  assert.equal(upgraded.vehicles[0].goalPlaceId,legacyPlace.placeId);
  assert.equal((await new PreferencesRepository({}).loadPlaces([legacyPlace.placeId])).length,1);
  assert.doesNotMatch(await privacyService.localSummary(),/夹具-|p-hw-test/);
  await assert.rejects(SystemLocation.getCurrentLocation(device,true), /跳过定位/);
  await assert.rejects(SystemLocation.getCurrentLocation(device,true), /跳过自动定位/);
  assert.deepEqual(deviceEvents, ['disclosure']);
  disclosure = 1;
  await assert.rejects(SystemLocation.getCurrentLocation(device), /位置权限/);
  assert.deepEqual(deviceEvents, ['disclosure','disclosure','system-request']);
  osDenied=true;
  await assert.rejects(SystemLocation.getCurrentLocation(device,true), /位置权限/);
  osDenied=false;approximateOnly=true;
  await assert.rejects(SystemLocation.getCurrentLocation(device,true), /位置权限/);
  approximateOnly=false;
  assert.deepEqual(deviceEvents, ['disclosure','disclosure','system-request'],'denial and approximate-only do not re-prompt or read GPS');
  allowSystemRequest = true;
  await SystemLocation.getCurrentLocation(device,true);
  const adapterFile=require.resolve(path.join(native,'adapters/SystemLocation.ets'));
  delete require.cache[adapterFile];
  const freshAdapter=require(adapterFile).SystemLocation;
  await freshAdapter.getCurrentLocation(device,true);
  assert.deepEqual(deviceEvents.slice(3),['system-request','fix','fix'],'valid in-use grant needs a new fix, no dialogs');
  osGranted=false; // One-time grant has expired. System returns to asking.
  await SystemLocation.getCurrentLocation(device,true);
  assert.deepEqual(deviceEvents.slice(3),['system-request','fix','fix','system-request','fix']);
  osGranted=false;osDenied=true;allowSystemRequest=false;
  await assert.rejects(SystemLocation.getCurrentLocation(device,true), /位置权限/);
  assert.equal(deviceEvents.filter(x => x === 'fix').length,3);
  osDenied=false;
  osGranted=true;
  console.log('PASS opted out, OS denial and approximate-only, valid in-use grant and expired one-time grant');
  const clock=Date.now;
  const received=clock();
  try {
    Date.now=()=>received;
    const edge={latitude:31,longitude:121,timeStamp:received-60000,accuracy:100};
    fix=()=>edge;
    assert.deepEqual(await SystemLocation.getCurrentLocation(device),
      {lat:31,lng:121,system:'WGS84',capturedAtMs:received-60000,accuracyM:100});
    for (const invalid of [{timeStamp:undefined},{timeStamp:received-60001},{timeStamp:received+1},
      {accuracy:undefined},{accuracy:0},{accuracy:100.01},{latitude:91},{longitude:NaN}]) {
      fix=()=>({...edge,...invalid});
      await assert.rejects(SystemLocation.getCurrentLocation(device),/手动选点/);
    }
  } finally { Date.now=clock; }
  const started = deferred(), lateResponse = deferred();
  const late = withOnlineAccess(async () => { started.resolve(); await lateResponse.promise; return 'old'; });
  await started.promise;
  const pages=[];
  const stop=recovery.subscribe(()=>{pages.push(privacyService.state());});
  await privacyService.decline();
  stop();
  assert.equal(await choices.get('precise-location-v1',''),'','withdrawal removes the separate location consent');
  assert.ok(pages.length>0);
  for (const page of pages) assert.equal(await page,'declined');
  assert.equal(await privacyService.state(),'declined');
  const gatePath=require.resolve(path.join(native,'application/PrivacyGate.ets'));
  delete require.cache[gatePath];
  assert.equal(await require(gatePath).privacyChoice(),'declined','cold restart after refusal');
  await assert.rejects(requireOnline(),/隐私/);
  assert.doesNotMatch(await privacyService.localSummary(),/夹具-|31\.0/);
  await privacyService.accept();
  assert.deepEqual(await new PreferencesRepository({}).loadPlaces([legacyPlace.placeId]),[]);
  disclosure=0;
  await assert.rejects(SystemLocation.getCurrentLocation(device,true), /跳过定位/);
  assert.equal(deviceEvents.at(-1),'disclosure','renewing network does not authorize GPS');
  lateResponse.resolve();
  await assert.rejects(late,/重新操作/,'a pre-revocation result cannot be used after re-consent');

  failChoiceFlush=true;
  await assert.rejects(privacyService.decline(),/未能可靠保存/);
  await assert.rejects(requireOnline(),/隐私/);
  await privacyService.useLocalOnly();
  assert.equal(await privacyService.state(),'declined');
  assert.equal(choiceTime(),0);
  await privacyService.accept();
  const oldRepo = new PreferencesRepository({});
  const tripData = stores.get('tripdata');
  const now = Date.now();
  const place = p => ({placeId:p.id,label:p.name,coord:{lat:p.lat,lng:p.lng,system:'GCJ02'},roles:[],
    origin:'user',source:'map',acquiredAtMs:now,expiresAtMs:now+86400000});
  const places = planInput.points.map(place);
  const vehicles = planInput.vehicles.map(v => ({vehicleId:v.id,kind:v.kind,currentPlaceId:v.currentPointId,
    goalPlaceId:v.goalPointId,usableThisTrip:true}));
  const profile = {profileId:'test',vehicles,knownParkingPlaceIds:[],updatedAtSec:now/1000};
  await oldRepo.saveProfile(profile);
  await oldRepo.savePlaces(places);
  await oldRepo.saveTripContext({tripId:'demo',sessionId:'demo',providerId:'huaweimapkit',
    origin:place(planInput.origin),errand:place(planInput.errand),personGoal:place(planInput.personGoal),
    vehicles,departureTimeSec:now/1000,parkingConfirmations:[],places,knownParkingPlaceIds:[],
    acquiredAtMs:now,expiresAtMs:now+86400000});
  const oldPlanner=v2.journeyServiceV2, oldProfileService=v1.tripService;
  solving=deferred(); releaseSolver=deferred();
  const planning=oldPlanner.planTrip('demo');
  await Promise.race([solving.promise,planning]);
  blockPut=deferred(); blockEntered=deferred();
  const oldWrite=oldRepo.saveProfile({...profile,updatedAtSec:now/1000+1});
  await blockEntered.promise;
  const pilotState=async()=>{await pilotMetrics.enabled();return JSON.parse(stores.get('twv_pilot_v2').get('local.v2'));};
  assert.ok((await pilotState()).days.length>0);
  const clearing=privacyService.clearTripData();
  const racingWrite=oldRepo.saveJourneyV2('stale');
  blockPut.resolve();
  await assert.rejects(oldWrite,/资料已更新/);
  await clearing;
  await assert.rejects(racingWrite,/资料已更新/);
  releaseSolver.resolve();
  await assert.rejects(planning);
  assert.equal(v2.journeyServiceV2.planningState(),null);
  assert.equal(tripData.size,0,'queued writes cannot survive clearing');
  assert.deepEqual((await pilotState()).days,[],'erasing also clears metrics and late callbacks');
  assert.equal((await pilotState()).enabled,true,'clearing preserves the statistics choice');
  assert.equal(global.AppStorage.size,0);
  assert.notEqual(v1.tripService,oldProfileService);
  assert.equal((await oldProfileService.loadProfile()).ok,false);
  assert.equal(await privacyService.state(),'accepted','deleting travel data preserves privacy settings');
  const freshRepo=new PreferencesRepository({});
  assert.equal(await freshRepo.loadJourneyV2(),null);
  assert.doesNotMatch(await privacyService.localSummary(),/夹具-/);
  const reloadedPath=path.join(native,'application/PrivacyGate.ets');
  delete require.cache[require.resolve(reloadedPath)];
  assert.equal(await require(reloadedPath).privacyChoice(),'accepted','decision survives cold start');
  console.log('PASS: legacy opt-in, revocation/reacceptance, local access, erasure, stale writes/plans and cold restart.');

  // Fresh simulated install. Keep the same Preferences and permission fixtures across its restarts.
  stores.clear();
  deviceEvents.length = 0;
  fix = freshFix;
  disclosure = 1;
  osGranted = false;
  allowSystemRequest = true;
  await require('./hosted-map-access.cjs')({ native, kits, deviceEvents });
})().catch(error => {console.error(error); process.exitCode=1;});
