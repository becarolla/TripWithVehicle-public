// Real service and page callbacks, synthetic map records only.
const assert = require('node:assert/strict');

module.exports = async ({page, repo, load, f, place, recovery, tripService: pageService, setParams}) => {
  const {sweep}=load('storage/RetainedData');
  const {tripService}=load('application/TripService');
  const vehicle={vehicleId:'bike',kind:'ebike',goalPlaceId:f.H.id};
  const archived={...vehicle,currentPlaceId:f.P.id,currentParkingId:'prior-stop',currentConfirmedAtSec:135,usableThisTrip:false};
  const old={profileId:'profile',vehicles:[archived,{...archived,vehicleId:'car',kind:'car',goalPlaceId:'missing'}],
    updatedAtSec:112,homePlaceId:f.H.id,workPlaceId:f.D.id,knownParkingPlaceIds:[f.C.id]};
  const data=new Map([['profile.v1',JSON.stringify(old)],['places.v1',JSON.stringify(f.input().points.map(place))]]);
  const now=Date.now();
  sweep(data,now,true,false);
  const clean=JSON.parse(data.get('profile.v1'));
  assert.deepEqual(clean,{...old,vehicles:[vehicle,{vehicleId:'car',kind:'car',goalPlaceId:''}]});
  assert.ok(!JSON.parse(data.get('places.v1')).some(p=>p.placeId===f.P.id),'unreferenced old fix is released');
  const cleanRows=[...data];
  sweep(data,now,true,false);
  assert.deepEqual([...data],cleanRows,'migration is idempotent');
  console.log('PASS old profile migrates goal only, no fallback to stale position, independent home/work and parking unchanged');

  await repo.editRecords(entries=>entries.clear());
  await repo.savePlaces(f.input().points.map(place));
  await repo.saveProfile({...old,vehicles:[archived]});
  const before=await repo.loadProfile();
  assert.deepEqual(before.vehicles,[vehicle]);
  await tripService.startPlanningSession();
  AppStorage.setOrCreate('pendingErrandId',f.D.id);
  setParams({});
  const manual=pageService.currentLocationPlace;
  const calls=[];
  const fix={...place(f.O),placeId:'current-fix',label:'近青禾站西口',source:'mixed',origin:'user',
    coord:{...place(f.O).coord,accuracyM:18,capturedAtMs:Date.now()},nearNameProvider:'huaweimapkit'};
  await repo.savePlaces([fix]);
  // Let the form become visible before the first fix. Delayed updates are
  // also checked in the native preview because this harness omits ArkUI rendering.
  let authorize;
  const permission=new Promise(resolve=>{authorize=resolve;});
  pageService.currentLocationPlace=async(_,role,current,automatic)=>{
    calls.push([role,automatic,current()]);
    if(calls.length===1) await permission;
    return {ok:true,data:fix};
  };
  const c=page('ConfirmPage'), first=c.refresh();
  await new Promise(resolve=>setImmediate(resolve));
  assert.ok(c.ready && c.locatingOrigin);
  assert.equal(c.originText(),'正在定位…');
  assert.equal(c.originHint(),'');
  assert.match(c.shortRoute(),/起点 正在定位/);
  authorize();await first;
  assert.equal(c.originText(),fix.label);
  assert.match(c.originHint(),/18米/);
  assert.match(c.shortRoute(),/起点 近青禾站西口/);
  assert.equal(c.missingLabel(),'');
  assert.ok(c.draftId,c.errorText);
  assert.deepEqual(calls,[['vehicleAccess',true,true]]);
  assert.equal(c.origin.placeId,fix.placeId);
  assert.equal((await repo.loadDraft()).originPlaceId,fix.placeId);
  assert.equal(c.originFallback,'');
  await c.refresh();
  assert.equal(calls.length,1,'revisiting a form leaves the chosen origin intact');
  assert.deepEqual(c.vehicles.map(v=>[v.currentPlaceId,v.goalPlaceId]),[[f.H.id,f.H.id]]);
  c.setVehiclePlace('bike',place(f.O),true);
  c.setVehiclePlace('bike',place(f.G),false);
  await c.rebuild();
  assert.deepEqual(await repo.loadProfile(),before);
  const draftId=c.draftId;
  c.onPageHide();

  setParams({resumeDraftId:draftId});
  const resume=page('ConfirmPage');await resume.refresh();
  assert.equal(resume.origin.placeId,fix.placeId);
  assert.equal(calls.length,1,'resuming the same draft must not issue a new location request');
  assert.deepEqual(resume.vehicles.map(v=>[v.currentPlaceId,v.goalPlaceId]),[[f.O.id,f.G.id]]);
  assert.equal(resume.draftId,draftId);resume.onPageHide();

  setParams({});
  const fresh=page('ConfirmPage');await fresh.refresh();
  assert.equal(calls.length,2);
  assert.equal(fresh.originText(),fix.label);
  assert.match(fresh.originHint(),/18米/);
  assert.notEqual(fresh.draftId,draftId);
  assert.deepEqual(fresh.vehicles.map(v=>[v.currentPlaceId,v.goalPlaceId]),[[f.H.id,f.H.id]]);
  assert.ok(!fresh.commonPlaces.some(p=>[f.P.id,f.O.id,f.G.id].includes(p.placeId)));
  fresh.onPageHide();
  setParams({resumeDraftId:draftId});
  const stale=page('ConfirmPage');await stale.refresh();
  assert.equal(stale.ready,false);
  assert.match(stale.errorText,/草稿已变化/);
  stale.onPageHide();
  setParams({recentErrandId:f.D.id,goalId:f.H.id,vehicleIds:['bike']});
  const recent=page('ConfirmPage');await recent.refresh();
  assert.equal(calls.length,3);
  assert.equal(recent.origin.placeId,fix.placeId);
  assert.deepEqual(recent.vehicles.map(v=>[v.currentPlaceId,v.goalPlaceId]),[[f.H.id,f.H.id]]);
  recent.onPageHide();
  setParams({});
  console.log('PASS same errand starts fresh, explicit resume alone restores both edits, stale drafts rejected');

  // The first vehicle parks away from home. A failed or denied fix must never
  // silently switch to home or to the second car's default.
  const different={...before,vehicles:[{...vehicle,goalPlaceId:f.C.id},{...vehicle,vehicleId:'car',kind:'car'}]};
  await repo.saveProfile(different);
  pageService.currentLocationPlace=manual;
  const refused=page('ConfirmPage');await refused.refresh();
  assert.equal(refused.origin.placeId,f.C.id);
  assert.equal(refused.goal.placeId,f.H.id);
  assert.match(refused.originHint(),/电瓶车默认停放点/);
  assert.equal(refused.originText(),refused.displayPlace(place(f.C)));
  refused.onPageHide();
  const picker=load('components/PlacePicker').pickerBroker;
  let resolveFix, wanted;
  pageService.currentLocationPlace=(_,role,current)=>new Promise(done=>{wanted=current;resolveFix=done;});
  const pending=page('ConfirmPage'), waiting=pending.refresh();
  await new Promise(resolve=>setImmediate(resolve));
  assert.ok(wanted() && pending.locatingOrigin);
  assert.equal(pending.missingLabel(),'手动选择起点');
  pending.pickOrigin();
  assert.equal(wanted(),false);
  pending.onPageHide();
  picker.resolve(place(f.G));
  await pending.refresh();
  resolveFix({ok:true,data:fix});await waiting;
  assert.equal(pending.origin.placeId,f.G.id);
  assert.deepEqual(pending.vehicles.map(v=>v.currentPlaceId),[f.C.id,f.H.id]);
  assert.equal(pending.originFallback,'');
  assert.equal(pending.originText(),pending.displayPlace(place(f.G)));
  pending.onPageHide();
  pageService.currentLocationPlace=async()=>{throw Error('timeout');};
  await repo.saveProfile({...different,vehicles:[{...vehicle,goalPlaceId:''},different.vehicles[1]]});
  const expired=page('ConfirmPage');await expired.refresh();
  assert.equal(expired.origin,null);
  assert.equal(expired.originText(),'选择起点');
  assert.equal(expired.originHint(),'');
  assert.equal(expired.missingLabel(),'选择我的起点');
  expired.onPageHide();
  pageService.currentLocationPlace=manual;
  await repo.saveProfile(before);
  console.log('PASS delayed and immediate origin label, hint and short summary before and after a fix');
  console.log('PASS new origin per trip, first-vehicle fallback distinct from home, manual override and late fix discarded');

  // Foreground revalidation can happen after vehicles load but before the
  // suggested places are ready. Only the new visit should start positioning.
  const interrupted=page('ConfirmPage');
  let releaseChoices, requests=0;
  const choices=interrupted.loadChoices.bind(interrupted);
  interrupted.loadChoices=async tick=>{
    if (!releaseChoices) await new Promise(resolve=>{releaseChoices=resolve;});
    await choices(tick);
  };
  pageService.currentLocationPlace=async()=>{requests++;return {ok:true,data:fix};};
  const earlier=interrupted.refresh();
  await new Promise(resolve=>setImmediate(resolve));
  assert.ok(releaseChoices);
  await interrupted.refresh();
  releaseChoices();await earlier;
  assert.equal(requests,1,'a refresh during initial loading must not skip the origin');
  assert.equal(interrupted.originText(),fix.label);
  assert.equal((await repo.loadDraft()).originPlaceId,fix.placeId);
  pageService.currentLocationPlace=manual;
  interrupted.onPageHide();
  console.log('PASS interrupted initial choices still yield a single fresh origin');

  const facts={revision:'manual-done',tripId:'manual',state:'needsReview',task:'done',canPlan:true,missing:[],
    vehicles:[{id:'bike',kind:'ebike',status:'atGoal',goal:place(f.G)}]};
  await repo.editRecords(entries=>entries.set('recovery.v3',JSON.stringify(facts)));
  await recovery.end((await recovery.read()).revision,true);
  assert.deepEqual(await repo.loadProfile(),before,'manual finish at G must not overwrite H');
  await repo.editRecords(entries=>entries.clear());
  console.log('PASS explicit completion in recovery keeps the default and the original profile timestamp');
};
