// Called by recovery-pages.cjs using real application services, synthetic routes and in-memory storage.
const assert = require('node:assert/strict');

module.exports = async function check({page,repo,tripService,load,pushed,frame,router,place,f,recovery}) {
  const broker=load('components/PlacePicker').pickerBroker;
  const service=load('application/JourneyServiceV2').journeyServiceV2;
  const original=await repo.loadProfile();
  const previousParams=router.getParams;
  const previousReplace=router.replaceUrl;
  router.replaceUrl=async p=>{pushed.push(p);};
  router.getParams=()=>({});
  try {
    const h=page('Index');
    h.onPageShow();await frame();
    assert.equal(h.facts.completed,true);
    assert.equal(h.canEnd(),false);
    assert.match(h.mainLabel(),/搜索/);
    await h.startPlanning();
    assert.equal(pushed.at(-1).url,'pages/SearchPage');
    h.onPageHide();
    console.log('PASS normal completion leaves the next search immediately accessible');

    await repo.editRecords(entries=>entries.clear());
    await repo.savePlaces(f.input().points.map(place));
    h.onPageShow();await frame();
    h.settingsOpen=true;
    h.editShortcut('home');
    assert.equal(broker.current().role,'home');
    h.onPageHide();broker.resolve(place(f.H));
    h.onPageShow();await frame();
    assert.equal(h.profile.homePlaceId,f.H.id);assert.equal(h.profile.vehicles.length,0);
    assert.equal(h.settingsOpen,true);
    assert.match(h.shortcutNotice,/已保存/);
    assert.equal(h.onBackPress(),true);
    assert.equal(h.settingsOpen,false);
    await h.useShortcut('home');
    assert.equal(pushed.at(-1).url,'pages/ProfilePage');
    assert.equal(pushed.at(-1).params.shortcutId,f.H.id);
    h.onPageHide();
    await repo.saveProfile({...original,homePlaceId:f.H.id,knownParkingPlaceIds:[f.P.id]});
    h.onPageShow();await frame();
    h.settingsOpen=true;
    h.editShortcut('work');h.onPageHide();broker.resolve(place(f.O));
    h.onPageShow();await frame();
    assert.equal(h.profile.workPlaceId,f.O.id);
    h.editShortcut('work');h.onPageHide();broker.resolve(place(f.D));
    h.onPageShow();await frame();
    assert.equal(h.profile.workPlaceId,f.D.id);
    assert.equal(h.profile.homePlaceId,f.H.id);
    assert.equal((await tripService.saveShortcut('home','missing-id')).ok,false);
    assert.equal((await repo.loadProfile()).homePlaceId,f.H.id);
    h.leaveSettings();
    await h.useShortcut('work');
    assert.equal(pushed.at(-1).url,'pages/ConfirmPage',h.errorText);
    assert.equal(AppStorage.get('pendingErrandId'),f.D.id);
    h.onPageHide();
    console.log('PASS set home without a car, edit work independently, reject missing location, use as errand');
    const profile=await repo.loadProfile();
    const now=Date.now();
    const id=profile.vehicles.find(v=>v.kind==='ebike').vehicleId;
    const facts={revision:'stop',tripId:'stop-id',state:'needsReview',reason:'fixture',task:'pending',hasProgress:true,
      vehicles:[{id,kind:'ebike',status:'pendingPickup',parkingId:'stop-1',
        note:'蓝柱旁第二排',point:place(f.P),reference:place(f.P),confirmedAtMs:now}],missing:[],canPlan:true};
    const seed=async()=>repo.editRecords(entries=>{
      entries.delete('journey.active.v2');
      entries.set('recovery.v3',JSON.stringify(facts));
    });
    await seed();
    // A real stop can differ from both the saved vehicle setting and the plan.
    const actual=place({...f.P,id:'only-this-stop',name:'本趟独有的实停点'});
    await repo.savePlaces([actual]);
    await repo.editRecords(entries=>{
      const current=JSON.parse(entries.get('recovery.v3'));
      current.vehicles[0].point=actual;
      current.vehicles[0].gate='专用于本次验证的东侧站口';
      entries.set('recovery.v3',JSON.stringify(current));
    });
    await require('./home-priority.cjs')({page,repo,recovery,router,pushed,frame,broker});
    const r=page('RecoveryPage');
    const messages=[];
    let confirm=false;
    r.getUIContext=()=>({getPromptAction:()=>({showDialog:async()=>({index:confirm?1:0}),showToast:({message})=>messages.push(message)})});
    r.onPageShow();await frame();
    await r.askEnd();
    assert.deepEqual(messages,[]);
    assert.equal((await recovery.read()).vehicles[0].note,'蓝柱旁第二排');
    confirm=true;
    const end=recovery.end;
    try {
      recovery.end=async()=>{throw Error('模拟写入未完成');};
      const routes=pushed.length;
      await r.askEnd();
      assert.deepEqual(messages,[]);
      assert.equal(pushed.length,routes);
      assert.match(r.errorText,/模拟写入未完成/);
    } finally { recovery.end=end; }
    await r.askEnd();await frame();
    assert.deepEqual(messages,['行程已结束']);
    assert.equal(pushed.at(-1).url,'pages/Index');
    r.onPageHide();
    const ended=await recovery.read();
    assert.equal(ended.completed,false);
    assert.deepEqual(ended.vehicles,[]);
    assert.deepEqual(await repo.loadProfile(),profile);
    assert.equal(await repo.loadPlace(actual.placeId),null,'discard the unused actual stop, even in the local place index');
    assert.equal((await repo.loadPlace(f.P.id)).label,f.P.name,'keep the independent favorite');
    await repo.editRecords(entries=>{
      const stored=JSON.stringify([...entries.values()]);
      assert.ok(!stored.includes(actual.label) && !stored.includes('蓝柱旁第二排'));
    });
    const edit=page('ProfilePage');
    await edit.refresh();
    assert.ok(!edit.protectedIds.includes(id),'a past pickup flag without kept data must not block editing');
    edit.removing=id;
    assert.equal(edit.onBackPress(),true);
    assert.deepEqual(await repo.loadProfile(),profile,'cancelling removal keeps the car');
    h.onPageShow();await frame();
    assert.match(h.mainLabel(),/搜索/);
    assert.equal(h.waitingCars(),'');
    assert.doesNotMatch(h.vehicleKinds(),new RegExp(f.P.name+'|'+f.H.name+'|'+f.O.name));
    await h.startPlanning();
    assert.equal(pushed.at(-1).url,'pages/SearchPage');
    h.onPageHide();
    console.log('PASS one confirmation, default discard, cancel safe, no invented arrival, profile and favorites intact');

    await repo.editRecords(entries=>entries.set('recovery.v3',JSON.stringify({...facts,vehicles:[]})));
    r.onPageShow();await frame();
    r.getUIContext=()=>({getPromptAction:()=>({showDialog:async()=>({index:1}),showToast:()=>{throw Error('toast failed');}})});
    await r.askEnd();await frame();
    assert.equal((await recovery.read()).state,'ended');
    assert.equal(pushed.at(-1).url,'pages/Index');
    r.onPageHide();
    console.log('PASS toast failure after confirmed end does not block home');

    for (const legacy of [false,true]) {
      await seed();
      await recovery.end((await recovery.read()).revision);
      if(legacy) await repo.editRecords(entries=>{
        const ended=JSON.parse(entries.get('recovery.v3'));
        ended.legacy=true;
        entries.set('recovery.v3',JSON.stringify(ended));
      });
      h.onPageShow();await frame();
      assert.match(h.mainLabel(),/搜索/);
      await h.startPlanning();
      assert.equal(pushed.at(-1).url,'pages/SearchPage');
      await h.useShortcut('work');
      assert.equal(pushed.at(-1).url,'pages/ConfirmPage',h.errorText);
      h.onPageHide();
      const c=page('ConfirmPage');await c.refresh();
      await c.confirm();
      assert.equal(pushed.at(-1).url,'pages/JourneyPlanPage',c.errorText);
      const saved=service.planningState().saved;
      const candidate=saved.journey.presentations.find(p=>p.canStart);
      await service.start(candidate.planId,saved);
      assert.equal((await recovery.read()).state,'live');
      assert.ok((await recovery.read()).vehicles.every(v=>!v.note));
      const active=await recovery.read();
      await repo.editRecords(entries=>{
        assert.equal(entries.has('parking.kept.v1'),false);
        assert.ok(!JSON.stringify([...entries.values()]).includes('蓝柱旁第二排'));
      });
      assert.deepEqual(await repo.loadProfile(),profile);
      await recovery.end(active.revision);
      console.log('PASS '+(legacy?'legacy':'current')+' no previous parking on new search or start');
    }
  } finally {
    router.getParams=previousParams;
    router.replaceUrl=previousReplace;
    broker.cancel();
  }
};
