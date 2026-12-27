// Run via recovery-pages.cjs. These are isolated ArkTS callbacks with synthetic
// locations. No system permission, SDK call, real address or phone is required.
const assert = require('node:assert/strict');

module.exports = async function tripEntry({page,tripService,load,pushed,frame,router}) {
  const {pickerBroker: picker} = load('components/PlacePicker');
  const {placeDescription, placeHint, readablePlaceText} = load('components/Format');
  const savedService = {...tripService}, back = router.back, n = pushed.length;
  const point = (placeId,label,address) => ({placeId,label,address,source:'map',origin:'provider',
    roles:[],providerRef:{provider:'huaweimapkit'},coord:{lat:31.25,lng:121.5,system:'GCJ02'},
    acquiredAtMs:Date.now()-1000,expiresAtMs:Date.now()+600000});
  const home=point('h','松林小区'), west=point('w','青禾站西口'), office=point('o','青禾楼'),
    task=point('t','海棠园区'), a=point('a','停车场','东门'), b=point('b','停车场','西门'),
    gps={...point('loc','近青禾站西口'),source:'mixed',nearNameProvider:'huaweimapkit',origin:'user',
      coord:{lat:31.25,lng:121.5,system:'GCJ02',capturedAtMs:Date.now(),accuracyM:16.1}};
  const byId = new Map([home,west,office,task,a,b,gps].map(p=>[p.placeId,p]));
  const profile={homePlaceId:'h',workPlaceId:'o',knownParkingPlaceIds:['a','b','a','h'],vehicles:[
    {vehicleId:'bike',kind:'ebike',currentPlaceId:'w',goalPlaceId:'h',usableThisTrip:true,currentConfirmedAtSec:12},
    {vehicleId:'car',kind:'car',currentPlaceId:'h',goalPlaceId:'o',usableThisTrip:true}]};
  const original=JSON.stringify(profile);
  let draft, returns=0, network=0;
  const pickerPage=()=>{
    const s=page('SearchPage'); s.aboutToAppear(); s.activePage=true; s.online=true; s.available=true; return s;
  };
  try {
    router.back=()=>{returns++;};
    tripService.loadProfile=async()=>({ok:true,data:profile});
    tripService.loadPlaceById=async id=>byId.get(id)??null;
    tripService.prepareTrip=async input=>{
      draft=input;return {ok:true,data:{draftId:'one',vehicles:input.vehicles}};
    };
    tripService.searchPlaces=tripService.suggestPlaces=tripService.adoptPlace=()=>{network++;throw Error('unexpected lookup');};
    const f=page('ConfirmPage');
    Object.assign(f,{ready:true,online:true,profile,origin:office,goal:home,errand:task});
    await f.showVehicles(profile.vehicles);
    await f.loadChoices(f.visit);
    const choices=()=>f.vehicleChoices();
    const by=id=>choices().find(o=>o.place.placeId===id);
    assert.equal(choices().filter(o=>o.place.placeId==='h').length,1);
    assert.deepEqual(choices().slice(0,3).map(o=>o.label),['起点','办事点','终点']);
    assert.match(by('a').hint,/东门/);assert.match(by('b').hint,/西门/);
    assert.equal(f.goalPosition(f.vehicles[0]),'松林小区');
    assert.equal(f.vehicleHint('h'),'终点 · 家 · 电瓶车默认点');
    f.origin=a;
    assert.match(f.vehicleHint('a'),/东门/);
    f.origin=office;
    await f.chooseVehiclePlace('bike',by('o'));
    assert.equal(f.origin.placeId,'o');
    assert.equal(draft.vehicles[0].currentPlaceId,'o');
    assert.equal(draft.vehicles[0].currentConfirmedAtSec,undefined);
    assert.equal(draft.vehicles[0].goalPlaceId,'h');
    assert.equal(draft.vehicles[1].currentPlaceId,'h');
    assert.equal(draft.vehicles[1].goalPlaceId,'o');
    await f.chooseVehiclePlace('car',by('b'));
    assert.equal(draft.vehicles[1].currentPlaceId,'b');
    assert.equal(draft.vehicles[0].currentPlaceId,'o');
    f.toggleVehicle('car',false);await frame();
    await f.chooseVehiclePlace('car',by('a'));
    assert.equal(draft.vehicles[1].currentPlaceId,'b');
    assert.equal(draft.vehicles[1].usableThisTrip,false);
    f.toggleVehicle('car',true);await frame();
    assert.equal(draft.vehicles[1].currentPlaceId,'b');
    assert.equal(JSON.stringify(profile),original);
    console.log('PASS single-tap per-car point, stable-ID deduplication, same-name addresses, participation, independent endpoints and profile');

    // First visit, a single vehicle and no personal home/work preset.
    const first=page('ConfirmPage');
    const bare={vehicles:[profile.vehicles[0]],knownParkingPlaceIds:[]};
    tripService.loadProfile=async()=>({ok:true,data:bare});
    Object.assign(first,{ready:true,online:true,profile:bare,origin:west,errand:task});
    await first.showVehicles(bare.vehicles);
    await first.loadChoices(first.visit);
    assert.equal(first.goal,null);
    assert.equal(first.missingLabel(),'选择我的终点');
    const v=first.vehicles[0];
    assert.doesNotMatch(first.goalPosition(v),/可不动/);
    assert.match(first.goalPosition({...v,currentPlaceId:v.goalPlaceId}),/可不动/);
    assert.doesNotMatch(first.goalPosition({...v,currentPlaceId:'',goalPlaceId:''}),/可不动/);
    assert.deepEqual(first.goalChoices().map(o=>o.label),['我的终点也选松林小区']);
    first.fillMissing();assert.equal(picker.current().role,'personGoal');
    const chooseGoal=pickerPage();
    await chooseGoal.loadSavedChoices(chooseGoal.epoch);
    assert.deepEqual(chooseGoal.savedChoices.map(c=>c.place.placeId),['w','t','h']);
    picker.cancel();
    const before=pushed.length;
    const expires=home.expiresAtMs;
    home.expiresAtMs=1;
    await first.choosePersonGoal('h');
    assert.equal(first.goal,null);assert.match(first.errorText,/不可用/);
    home.expiresAtMs=expires;
    await first.choosePersonGoal('h');
    assert.equal(first.missingLabel(),'');
    assert.equal(first.goal.placeId,'h');assert.equal(draft.goalPlace.placeId,'h');
    assert.equal(draft.vehicles[0].goalPlaceId,'h');
    assert.equal(pushed.length,before,'the suggested personal destination is a single on-page choice');
    first.pickVehiclePlace(first.vehicles[0],false);picker.resolve(task);
    assert.equal(first.goal.placeId,'h','a later vehicle edit cannot silently move the person');
    assert.equal(first.vehicles[0].goalPlaceId,'t');
    first.vehicles[0].currentPlaceId='';
    assert.match(first.missingLabel(),/电瓶车.*位置/);
    first.fillMissing();assert.equal(picker.current().role,'vehicleAccess');picker.cancel();
    assert.equal(JSON.stringify(profile),original);

    {
      // First install, no home/work, one bike. Exercise the order in the AppTest notes.
      const review=page('ConfirmPage');
      const initial={vehicles:[{vehicleId:'bike',kind:'ebike',currentPlaceId:'h',goalPlaceId:'h',
        usableThisTrip:true}],knownParkingPlaceIds:[]};
      const start=point('review-start','模拟起点');
      start.coord={...start.coord,lng:121.51};
      const errand=point('review-errand','模拟办事点');
      errand.coord={...errand.coord,lng:121.59};
      byId.set(start.placeId,start);byId.set(errand.placeId,errand);
      tripService.loadProfile=async()=>({ok:true,data:initial});
      Object.assign(review,{online:true,profile:initial,errand,locatingOrigin:true});
      await review.loadInitialChoices(review.visit,initial.vehicles);
      review.stopOriginLookup();
      assert.equal(review.origin.placeId,'h');
      assert.match(review.goalPosition(review.vehicles[0]),/可不动/);
      review.pickOrigin();picker.resolve(start);
      assert.equal(review.origin.placeId,start.placeId);
      assert.equal(review.vehicles[0].currentPlaceId,'h','a manual person origin must not move a saved bike');
      await review.chooseVehiclePlace('bike',review.vehicleChoices().find(o=>o.label==='起点'));
      assert.equal(review.vehicles[0].currentPlaceId,start.placeId);
      assert.equal(review.missingLabel(),'选择我的终点');
      const suggested=review.goalChoices()[0];
      assert.equal(suggested.label,'我的终点也选松林小区');
      await review.choosePersonGoal(suggested.place.placeId);
      assert.equal(review.missingLabel(),'');
      assert.deepEqual([draft.originPlace.placeId,draft.errand.placeId,draft.goalPlace.placeId,
        draft.vehicles[0].currentPlaceId,draft.vehicles[0].goalPlaceId],
        [start.placeId,errand.placeId,'h',start.placeId,'h']);
      assert.equal(initial.vehicles[0].currentPlaceId,'h');
      byId.delete(start.placeId);byId.delete(errand.placeId);
      console.log('PASS AppTest first install: declined origin fallback, manual start, bike at start and explicit personal return');
    }
    tripService.loadProfile=async()=>({ok:true,data:profile});
    console.log('PASS first personal destination reuses the vehicle goal in one tap, rejects expiry, remains independent, missing field opens directly');

    f.pickOrigin();
    const fromCar=pickerPage();
    await fromCar.loadSavedChoices(fromCar.epoch);
    assert.equal(fromCar.vehicleRoute,'');
    const offer=fromCar.savedChoices.find(c=>c.fromTrip&&c.place.placeId==='b');
    assert.match(offer.label,/我从汽车旁出发/);
    await fromCar.finishPick(offer.place);await frame();
    assert.equal(f.origin.placeId,'b');
    assert.deepEqual(f.vehicles.map(v=>v.currentPlaceId),['o','b']);
    assert.equal(f.goal.placeId,'h');
    f.pickVehiclePlace(f.vehicles[0],false);
    const target=pickerPage();
    await target.loadSavedChoices(target.epoch);
    assert.match(target.vehicleRoute,/起点 停车场.*西门.*办事 海棠园区.*终点 松林小区/);
    let calls=0;
    tripService.currentLocationPlace=async(label,role)=>{
      calls++;assert.equal(label,'定位点');assert.equal(role,'vehicleHome');
      return {ok:true,data:gps};
    };
    await target.useCurrentLocation();
    assert.equal(calls,1);assert.equal(returns,2);
    assert.equal(f.vehicles[0].goalPlaceId,'loc');assert.equal(f.vehicles[0].currentPlaceId,'o');
    assert.equal(f.vehicles[0].goalLabel,'近青禾站西口');
    await f.loadChoices(f.visit);
    assert.match(f.spokenPosition(f.vehicles[0],false),/近青禾站西口.*精度约17米/);
    assert.ok(!placeDescription(gps).includes('31.25'));
    assert.equal(readablePlaceText('31.2500, 121.5000'),'');
    assert.match(placeHint({...gps,address:'已知入口'}),/已知入口/);
    assert.match(placeDescription({...gps,label:'当前位置',source:'location',nearNameProvider:undefined}),/定位点/);
    f.pickVehiclePlace(f.vehicles[0],false);
    picker.resolve(home);
    assert.equal(f.vehicles[0].goalPlaceId,'h');
    assert.equal(network,0);
    console.log('PASS opposite direction moves only the person, one location fix fills the requesting goal, editable readable time and precision, no extra lookup');

    {
      // Same nearby label and even the same coordinates do NOT establish the same record.
      const later={...gps,placeId:'later-fix',coord:{...gps.coord,capturedAtMs:gps.coord.capturedAtMs+60_000,accuracyM:20}};
      byId.set(later.placeId,later);
      const car={vehicleId:'v1',kind:'car',currentPlaceId:office.placeId,goalPlaceId:gps.placeId,usableThisTrip:true};
      const fixture={vehicles:[car],knownParkingPlaceIds:[]};
      const normal=tripService.loadProfile;
      tripService.loadProfile=async()=>({ok:true,data:fixture});
      try {
        const review=page('ConfirmPage');
        Object.assign(review,{ready:true,online:true,profile:fixture,origin:office,goal:later,errand:task});
        await review.showVehicles([car]);
        await review.loadChoices(review.visit);
        const v=review.vehicles[0], before=JSON.stringify(review.toVehicles());
        const opts=review.vehicleChoices();
        assert.deepEqual(opts.map(o=>o.label),['起点','办事点','终点','汽车默认点']);
        assert.ok(opts.every(o=>!o.ambiguous&&!o.hint));
        assert.equal(review.goalPosition(v),'近青禾站西口');
        assert.equal(review.vehicleHint(gps.placeId),'汽车默认点\n与终点分开定位');
        assert.equal(review.vehicleHint(office.placeId,false,true),'');
        assert.match(review.spokenPosition(v,false),/最后停到.*近青禾站西口.*汽车默认点.*精度约17米/);
        assert.match(review.spokenChoice(v,opts[0]),/^已选，汽车本次车位，起点/);
        assert.match(review.spokenChoice(v,opts[2]),/终点.*精度约20米/);
        assert.match(review.spokenChoice(v,opts[3]),/汽车默认点.*精度约17米/);
        review.pickVehiclePlace(v,false);
        const edit=pickerPage();
        await edit.loadSavedChoices(edit.epoch);
        assert.match(edit.title,/汽车.*最后/);
        assert.equal(edit.originalVehiclePlace,'近青禾站西口');
        assert.equal(edit.originalVehicleRole,'汽车默认停放点');
        assert.equal(edit.originalVehicleHint,placeHint(gps));
        assert.doesNotMatch(edit.vehicleRoute,/精度约|\d+:\d+/);
        assert.equal(edit.otherChoices().some(c=>c.place.placeId===gps.placeId),false);
        assert.equal(edit.otherChoices().some(c=>c.place.placeId===later.placeId),true);
        assert.equal(edit.onBackPress(),false);
        assert.equal(JSON.stringify(review.toVehicles()),before);
        edit.clearPage();
        assert.equal(edit.originalVehiclePlace+edit.originalVehicleHint+edit.originalVehicleRole,'');
        review.goal=gps;
        assert.deepEqual(review.vehicleChoices().map(o=>o.label),['起点','办事点','终点']);
        assert.equal(review.vehicleHint(gps.placeId),'终点 · 汽车默认点');
        review.goal=null;
        assert.equal(review.goalChoices()[0].label,'我的终点也选近青禾站西口');
        review.pickVehiclePlace(v,false);
        const expired=pickerPage();
        byId.set(gps.placeId,{...gps,expiresAtMs:1});
        await expired.loadSavedChoices(expired.epoch);
        assert.match(expired.originalVehiclePlace,/暂不可用/);
        assert.equal(expired.originalVehicleHint,'');
        assert.equal(calls,1,'review and cancellation never request an extra location fix');
        assert.equal(network,0);
      } finally {
        tripService.loadProfile=normal;byId.delete(later.placeId);byId.set(gps.placeId,gps);picker.cancel();
      }
      console.log('PASS vehicle roles, split fix metadata, exact-ID deduplication, accessible choices, original selection and expiry');
    }

    let filled=0, release;
    picker.open({title:'测试位置',role:'errand'},()=>filled++);
    const deny=pickerPage();
    deny.query='青禾';deny.results=[west];deny.submitted=true;
    deny.onQueryChange('青禾');
    assert.deepEqual(deny.results,[west],'an unchanged native input notification must not erase matches');
    tripService.currentLocationPlace=async()=>({ok:false,error:{message:'未获得位置权限，可手动搜索地点继续'}});
    deny.results=[a,b];
    assert.equal(deny.sameResult(a),false,'different readable addresses remain selectable');
    deny.results=[a,{...a,placeId:'different'}];
    assert.equal(deny.sameResult(a),true,'different IDs alone cannot help someone identify the right entrance');
    deny.suggestions=['one','two'].map(suggestionKey=>({suggestionKey,title:'示例门口',address:'同一条路',selectable:true}));
    assert.equal(deny.sameSuggestion(deny.suggestions[0]),true);
    deny.suggestions[1].address='另一条路';
    assert.equal(deny.sameSuggestion(deny.suggestions[0]),false);
    await deny.useCurrentLocation();
    assert.match(deny.errorText,/手动/);assert.equal(deny.locating,false);
    tripService.currentLocationPlace=async()=>({ok:true,data:{...gps,expiresAtMs:1}});
    await deny.useCurrentLocation();assert.match(deny.errorText,/失效/);
    tripService.currentLocationPlace=()=>new Promise(resolve=>release=resolve);
    const delayed=deny.useCurrentLocation();
    picker.open({title:'另一个字段',role:'vehicleHome'},()=>filled++);
    release({ok:true,data:gps});await delayed;
    assert.equal(filled,0);assert.equal(picker.current().role,'vehicleHome');
    const cancelled=pickerPage(), late=cancelled.useCurrentLocation();
    cancelled.onBackPress();
    release({ok:true,data:gps});await late;
    assert.equal(filled,0);assert.equal(returns,2);
    const errand=pickerPage();
    tripService.currentLocationPlace=async(_,role)=>{assert.equal(role,'errand');return {ok:true,data:gps};};
    await errand.useCurrentLocation();
    assert.equal(AppStorage.get('pendingErrandId'),'loc');
    assert.equal(pushed.at(-1).url,'pages/ConfirmPage');
    console.log('PASS denial and expiry keep manual choice, stale and cancelled fixes never cross fields, direct errand advances once');

    {
      const unknown={...gps,placeId:'missing-name',label:'近QingHeWest',address:'',source:'mixed'};
      byId.set(unknown.placeId,unknown);
      const review=page('ConfirmPage');
      Object.assign(review,{ready:true,online:true,profile,origin:unknown,goal:home,errand:task,
        vehicles:f.vehicles.map(v=>({...v})),rebuild:async()=>{}});
      assert.match(review.fieldHint(unknown),/可搜地址改选/);
      review.online=false;assert.doesNotMatch(review.fieldHint(unknown),/搜地址/);review.online=true;
      const visible=async()=>{
        const s=pickerPage();await s.loadSavedChoices(s.epoch);
        assert.equal(s.otherChoices().some(c=>c.place.placeId===s.currentPlaceId),false);
        return s;
      };
      review.pickOrigin();
      const change=await visible();assert.equal(change.currentPlaceId,unknown.placeId);
      assert.equal(change.onBackPress(),false);assert.equal(review.origin,unknown);
      review.pickCustomGoal();
      const goal=await visible();
      assert.equal(goal.canOffer(goal.home),false);
      assert.ok(goal.otherChoices().some(c=>c.place.placeId===unknown.placeId));
      goal.setting='work';assert.ok(goal.otherChoices().some(c=>c.place.placeId===home.placeId));
      picker.cancel();
      review.pickErrand();assert.equal((await visible()).currentPlaceId,task.placeId);picker.cancel();
      review.pickVehiclePlace(review.vehicles[0],true);
      const car=await visible();
      assert.ok(car.otherChoices().some(c=>c.place.placeId===unknown.placeId));
      picker.cancel();
      review.pickOrigin();
      const edit=await visible(), beforeVehicles=JSON.stringify(review.vehicles);
      const store=point('shop','KFC','青禾路88号');
      const previous=[tripService.suggestPlaces,tripService.adoptSuggestion,tripService.adoptPlace];
      try {
        tripService.suggestPlaces=async query=>{assert.equal(query,'青禾');return {ok:true,data:[
          {suggestionKey:'shop',title:store.label,address:store.address,selectable:true}]};};
        tripService.adoptSuggestion=tripService.adoptPlace=async()=>({ok:true,data:store});
        edit.query='青禾';await edit.loadSuggestions();await edit.pickSuggestion(edit.suggestions[0]);
        assert.equal(review.origin,store);assert.equal(picker.current(),null);
        assert.equal(review.goal,home);assert.equal(JSON.stringify(review.vehicles),beforeVehicles);
      } finally {
        [tripService.suggestPlaces,tripService.adoptSuggestion,tripService.adoptPlace]=previous;
        byId.delete(unknown.placeId);picker.cancel();
      }
      console.log('PASS replace unnamed origin by searching, omit current field, preserve cancel and reuse across other fields');
    }

    f.recovering=true;f.alreadyDone=true;
    assert.equal(by('t'),undefined);
    b.address='东门';f.origin=office;
    assert.equal(by('b').ambiguous,true);
    await f.chooseVehiclePlace('bike',by('b'));
    assert.equal(f.vehicles[0].currentPlaceId,'o');
    b.address='西门';
    byId.delete('a');
    await f.chooseVehiclePlace('bike',by('a'));
    assert.match(f.errorText,/不可用/);
    assert.equal(f.vehicles[0].currentPlaceId,'o');
    await f.chooseVehiclePlace('bike',by('b'));
    assert.equal(f.vehicles[0].currentPlaceId,'b');
    assert.equal(JSON.stringify(profile),original);
    const empty=page('JourneyPlanPage');
    empty.cards=[{id:'only',time:'约32分钟'}];
    assert.equal(empty.durationLabel(empty.cards[0]),'往返路上约32分钟');
    assert.equal(empty.durationLabel(empty.cards[0], true),'往返路上\n约32分钟');
    assert.equal(empty.durationLabel({time:'时间待定'}, true),'往返\n时间待定');
    empty.remaining=true;
    assert.equal(empty.durationLabel(empty.cards[0], true),'余程路上\n约32分钟');
    empty.remaining=false;
    const {noPlanMessage}=load('components/JourneyText');
    const gaps=[{kind:'budget'},{kind:'route'}];
    assert.match(noPlanMessage({gaps},2),/少选一辆/);
    assert.doesNotMatch(noPlanMessage({gaps},1),/少选一辆/);
    assert.match(noPlanMessage({gaps:[{kind:'parking',vehicleKind:'car'}]},1),/汽车停车点/);
    assert.equal(noPlanMessage({gaps,recommendationNotice:'步行太远'},2),'步行太远');
    assert.match(noPlanMessage({gaps:[{kind:'route'}]},1),/稍后重新计算/);
    const reveal=[];
    global.Edge={Bottom:1};
    empty.scroller.scrollEdge=edge=>reveal.push(edge);
    empty.toggleDetails();empty.revealExpandedContent();empty.revealExpandedContent();
    assert.deepEqual(reveal,[1],'expansion reveals the details once, after layout');
    empty.toggleDetails();empty.revealExpandedContent();
    assert.equal(empty.notesOpen,false);
    assert.deepEqual(reveal,[1],'folding does not force a scroll');
    console.log('PASS compare: one actionable empty result, deliberate expansion reveals details once');
    empty.selectedId='already-there';empty.replacing=true;
    assert.equal(empty.durationLabel(empty.cards[0]),'余程路上约32分钟');
    assert.equal(empty.durationLabel({time:'时间待定'}),'余程时间待定');
    assert.equal(empty.durationLabel(empty.cards[0], true),'余程路上\n约32分钟');
    assert.equal(empty.durationLabel({time:'时间待定'}, true),'余程\n时间待定');
    empty.cards=[{id:empty.selectedId,noSteps:true,canStart:false,conditions:[]}];
    empty.actOnSelection();
    assert.equal(empty.question,'');
    assert.equal(pushed.at(-1).url,'pages/RecoveryPage','no steps should return to the record without a parking prompt or automatic completion');
    console.log('PASS remaining journey excludes completed errand, lost or ambiguous points do not overwrite, no-step plan leads back to review');

    // Independent shortcuts work without changing a vehicle, even if home and work coincide.
    f.recovering=false;f.alreadyDone=false;f.origin=west;
    const positions=f.toVehicles();
    await f.choosePersonGoal('o','work');
    assert.equal(f.goal.placeId,'o');assert.deepEqual(f.toVehicles(),positions);
    f.profile={...profile,homePlaceId:'o'};
    assert.match(f.shortcutLabel('home'),/✓ 家/);
    assert.match(f.shortcutLabel('work'),/✓ 公司/);
    f.profile={...profile,homePlaceId:undefined};
    f.shortcut('home');
    const chooseHome=pickerPage();
    assert.equal(chooseHome.setting,'home');
    let saveCount=0;
    tripService.saveShortcut=async()=>{saveCount++;return {ok:false,error:{message:'地点已失效'}};};
    await chooseHome.finishPick(home);
    assert.equal(saveCount,1);assert.match(chooseHome.errorText,/失效/);
    assert.equal(f.goal.placeId,'o');assert.ok(picker.current());
    tripService.saveShortcut=async(role,id)=>{assert.equal(role,'home');assert.equal(id,'h');return {ok:true,data:profile};};
    await chooseHome.finishPick(home);
    assert.equal(f.goal.placeId,'h');assert.deepEqual(f.toVehicles(),positions);
    const setup=pickerPage();
    setup.home=a;setup.work=b;a.address='东门';b.address='西门';
    assert.match(setup.shortcutLabel('home'),/东门/);assert.match(setup.shortcutLabel('work'),/西门/);
    picker.open({title:'设置公司',role:'work',hideSetup:true},()=>{});
    const owner=pickerPage();
    assert.equal(owner.setting,'');assert.equal(owner.hideSetup,true);
    assert.equal(owner.editingShortcut,true);
    owner.home=home;owner.savedChoices=[{label:'家',place:home}];
    assert.equal(owner.otherChoices()[0].place.placeId,'h','the same address can still be reused when setting work');
    owner.onBackPress();
    console.log('PASS home and work shortcuts, same point, same-name addresses, missing setup, expired save and unchanged vehicle targets');

    const {describeDestination:stage,destinationProgressLabel}=load('components/DestinationStages');
    const start={id:'A',name:'青禾站西口',lat:31.21,lng:121.5,system:'GCJ02'};
    const end={...start,id:'B',name:'松林小区',lat:31.22};
    const step=(kind,props={})=>({kind,from:start,to:end,parentActionIndex:0,...props});
    const show=steps=>stage(steps,{start:0,end:steps.length,phase:'return'},
      {actions:[],vehicleFinalPointIds:{},personFinalPointId:'B'},new Map(),[]);
    const transit={lineName:'2号线',direction:'西城方向',boarding:start,alighting:end};
    const ride=show([step('walk'),step('board',{transit}),step('ride',{transit}),step('alight',{transit})]);
    const titles=value=>value.lines.map(row=>row.title);
    assert.deepEqual(titles(ride),['步行','青禾站西口','2号线','松林小区']);
    assert.deepEqual(ride.lines.map(row=>row.tag),['','上车','','下车']);
    assert.equal(ride.lines[2].note,'西城方向');
    assert.equal(ride.confirm,'下车后确认');
    assert.deepEqual(ride.navigation.map(n=>[n.label,n.step.kind]),[['步行导航','walk'],['查看线路','ride']]);
    const metro=(lineName,direction,nextStopName)=>{
      const line={...transit,mode:'subway',lineName,direction,nextStopName,stopCount:4};
      return show([step('board',{transit:line}),step('ride',{transit:line}),step('alight',{transit:line})]);
    };
    const signed=metro('2号线（青禾→西城）','东港方向','光明路');
    assert.equal(signed.lines[1].title,'2号线');
    assert.equal(signed.lines[1].note,'东港方向 · 4站');
    assert.doesNotMatch(signed.instruction,/西城|方向方向|光明路/);
    assert.equal(metro('2号线（青禾→西城）').lines[1].note,'西城方向 · 4站');
    assert.match(metro('2号线（青禾--西城）',undefined,'光明路').instruction,/上车后第一站 光明路 · 4站/);
    assert.equal(metro('2号线（青禾--西城）').lines[1].note,'方向未提供，请核对站台 · 4站');
    assert.equal(metro('4号线（内环）').lines[1].note,'内环 · 4站');
    assert.equal(metro('2号线（支线）','西城').lines[1].title,'2号线（支线）');
    for (const caption of ['（ 往南山 ）','( 南山方向 )','（  内环  ）']) {
      const transferLine=metro('4号线（支线）'+caption,'东港').lines[1];
      assert.equal(transferLine.title,'4号线（支线）');
      assert.equal(transferLine.note,'东港方向 · 4站');
    }
    assert.equal(metro('机场线（T1-T2快车）','东港').lines[1].title,'机场线（T1-T2快车）');
    assert.deepEqual(show([step('walk'),step('walk')]).navigation.map(n=>n.label),['步行导航']);
    const samePin={...start,id:'platform',name:'青禾站换乘口'};
    const inside=step('walk',{to:samePin,distanceM:0});
    const shortWalk=step('walk',{to:{...samePin,name:start.name,lat:start.lat+0.00002},distanceM:3});
    const sameStop=show([inside,step('board',{transit}),step('ride',{transit}),step('alight',{transit})]);
    assert.deepEqual(sameStop.navigation.map(n=>n.label),['查看线路']);
    assert.equal(sameStop.confirm,'下车后确认');
    assert.deepEqual(show([inside]).navigation,[]);
    assert.equal(show([inside]).confirm,'到达后确认');
    assert.deepEqual(show([shortWalk]).navigation.map(n=>n.label),['步行导航']);
    assert.deepEqual(show([inside,step('walk',{from:samePin})]).navigation.map(n=>n.label),['步行导航']);
    assert.doesNotMatch(ride.instruction,/进站|出口|换乘|米/);
    const named={...transit,entrance:{id:'gate-in',name:'北口'},exit:{id:'gate-out',name:'南口'},stopCount:3};
    const transfer={...transit,lineName:'4号线',boarding:end};
    const hops=[step('walk',{distanceM:80}),step('walk',{distanceM:65}),step('board',{transit:named}),
      step('ride',{transit:named}),step('alight',{transit:named}),step('walk',{distanceM:null}),step('board',{transit:transfer})];
    const range={start:0,end:5,phase:'outbound'};
    const model={actions:[],vehicleFinalPointIds:{}};
    const transferStage=stage(hops,range,model,new Map(),[]);
    assert.deepEqual(titles(transferStage),['步行约145米','青禾站西口','2号线','松林小区']);
    assert.equal(transferStage.lines[1].note,'北口进站');
    assert.match(transferStage.lines[2].note,/西城方向.*3站/);
    assert.equal(transferStage.lines[3].note,'换乘4号线','an intermediate transfer should not direct a rider out of the station');
    const branch={...transfer,lineName:'4号线（支线）（ 往东港 ）'};
    const branchHops=[...hops.slice(0,-1),step('board',{transit:branch})];
    assert.equal(stage(branchHops,range,model,new Map(),[]).lines[3].note,'换乘4号线（支线）');
    const unknownRide={...transit,mode:'other',lineName:'接驳线',exit:{id:'e',name:'南口'}};
    const unknownStage=show([step('board',{transit:unknownRide}),step('ride',{transit:unknownRide})]);
    assert.equal(unknownStage.lines[1].icon,'route');
    assert.equal(unknownStage.lines.at(-1).note,'地图标注出口 南口');
    hops[1].distanceM=null;
    assert.doesNotMatch(stage(hops,range,model,new Map(),[]).instruction,/米/);
    const aboard=stage(hops,range,model,new Map(),[],3);
    assert.doesNotMatch(aboard.instruction,/步行/);
    assert.equal(aboard.lines[0].tag,'已上车');
    assert.deepEqual(aboard.navigation.map(n=>n.label),['查看线路']);
    assert.doesNotMatch(aboard.instruction,/北口|3站/);
    const alight=stage(hops,range,model,new Map(),[],4);
    assert.deepEqual(titles(alight),['松林小区']);assert.equal(alight.lines[0].tag,'下车');
    const taskStage=stage([step('errand')],{start:0,end:1,phase:'errand'},model,new Map(),[]);
    assert.deepEqual(titles(taskStage),['松林小区']);assert.equal(taskStage.lines[0].tag,'办事');
    assert.equal(taskStage.confirm,'办完了，结束行程');
    assert.deepEqual(taskStage.navigation,[]);
    assert.deepEqual(alight.navigation,[]);
    const returningTask=stage([step('errand'),step('walk')],{start:0,end:1,phase:'errand'},model,new Map(),[]);
    assert.equal(returningTask.confirm,'办完了，开始返程');
    const park=show([step('park',{vehicleKind:'car'})]);
    assert.deepEqual(titles(park),['松林小区']);assert.equal(park.lines[0].tag,'停车');
    const direct=show([step('board',{transit}),step('ride',{transit}),step('alight',{transit})]);
    assert.deepEqual(titles(direct),['青禾站西口','2号线','松林小区']);
    const unknown={...transit,alighting:{...end,name:'未提供站名'}};
    assert.equal(show([step('board',{transit:unknown}),step('ride',{transit:unknown})]).lines.at(-1).title,'请核对下车处');
    const noBoardName={...transit,boarding:{...start,name:'未提供站名'}};
    const approach=show([step('walk'),step('board',{transit:noBoardName}),step('ride',{transit:noBoardName})]);
    assert.deepEqual(titles(approach),['步行','请核对上车处','2号线','松林小区']);
    const preview=page('JourneyPlanPage');
    const namePicker=page('SearchPage');
    assert.equal(namePicker.suggestionTitle({title:'QingHe Zhan',address:'青禾路88号'}),'青禾路88号 · QingHe Zhan');
    assert.equal(namePicker.suggestionTitle({title:'A_LONG_INTERNAL_ID_927',address:'QingHe Road'}),'暂无中文地名');
    assert.equal(namePicker.suggestionTitle({title:'K11海棠中心'}),'K11海棠中心');
    const firstCandidate={suggestionKey:'a',selectable:true,title:'QingHe',address:'青禾路88号'};
    namePicker.suggestions=[firstCandidate,{...firstCandidate,suggestionKey:'b',title:'Qing He'}];
    assert.equal(namePicker.sameSuggestion(firstCandidate),true);
    const refs=['KFC','MUJI','Blue Bottle Coffee','7-Eleven','M&S'].map((title,i)=>({...firstCandidate,title,suggestionKey:'brand'+i}));
    namePicker.suggestions=refs;
    namePicker.results=refs.map(o=>point(o.suggestionKey,o.title,o.address));
    for (const [i,suggestion] of refs.entries()) {
      const result=namePicker.results[i], expected='青禾路88号 · '+suggestion.title;
      assert.equal(namePicker.suggestionTitle(suggestion),expected);
      assert.equal(namePicker.suggestionTitle({...suggestion,address:''}),suggestion.title);
      assert.equal(namePicker.sameSuggestion(suggestion),false);
      assert.equal(namePicker.sameResult(result),false);
      assert.equal(placeDescription(result),expected);
      assert.equal(load('application/JourneyServiceV2').journeyServiceV2.point(result).name,expected);
    }
    namePicker.results.push({...namePicker.results[0],placeId:'duplicate'});
    assert.equal(namePicker.sameResult(namePicker.results[0]),true);
    console.log('PASS search suggestions, full results, adopted labels and route names distinguish same-address brands');
    const oldPoint={id:'p-hw-local',name:'KFC',lat:31.25,lng:121.5,system:'GCJ02'};
    const oldLocal={...point(oldPoint.id,oldPoint.name,'青禾路88号'),providerRef:{provider:'huaweimapkit',providerId:'local'}};
    const localService=load('application/JourneyServiceV2').journeyServiceV2;
    const localRepo=localService.repository;
    const labelsFor=async (pt,local)=>{
      localService.repository={loadPlaces:async()=>[local]};
      return localService.displayLabels([pt]);
    };
    try {
      const before=JSON.stringify([oldPoint,oldLocal]);
      const labels=await labelsFor(oldPoint,oldLocal);
      const {instructionPlaceName,journeyPlaceNames}=load('components/JourneyText');
      const names=journeyPlaceNames({actions:[]},[],[],undefined,undefined,labels);
      const expected='青禾路88号 · KFC';
      assert.equal(instructionPlaceName(oldPoint,names),expected);
      assert.equal(instructionPlaceName({...oldPoint,lng:121},names),'KFC');
      assert.equal(JSON.stringify([oldPoint,oldLocal]),before);
      const index=page('Index');index.localLabels=labels;
      const input={points:[oldPoint],origin:oldPoint,errand:oldPoint,personGoal:oldPoint};
      const snapshot={tripId:'old',journey:{input,presentations:[],result:{gaps:[]}}};
      index.showRecent(snapshot,0);assert.equal(index.recentErrand,expected);
      const oldPreview=page('JourneyPlanPage');oldPreview.localLabels=labels;oldPreview.present(snapshot);
      assert.equal(oldPreview.errandName,expected);
      const oldExec=page('JourneyExecutePage');oldExec.stationNames=names;
      const inTrip={execution:{steps:[{kind:'errand',from:oldPoint,to:oldPoint}]}};
      assert.equal(oldExec.errandLabel(inTrip),expected);
      index.activeV2=inTrip;assert.equal(index.errandLabel(),expected);
      for (const patch of [{placeId:'other'},{coord:{...oldLocal.coord,lng:121}},{coord:{...oldLocal.coord,system:'WGS84'}},
        {providerRef:{provider:'tencent',providerId:'local'}},{providerRef:{provider:'huaweimapkit',providerId:'wrong'}},
        {label:'MUJI'},{source:'mixed'},{expiresAtMs:Date.now()-1}]) {
        assert.equal((await labelsFor(oldPoint,{...oldLocal,...patch})).size,0);
      }
      const oldFix={...oldPoint,id:'p-loc-old',name:'近QingHeLu'};
      const localFix={...oldLocal,placeId:oldFix.id,label:oldFix.name,origin:'user',source:'mixed',
        nearNameProvider:'huaweimapkit',providerRef:undefined};
      assert.equal(instructionPlaceName(oldFix,await labelsFor(oldFix,localFix)),'近青禾路88号');
      const typed={...oldFix,id:'typed'};
      assert.equal(instructionPlaceName(typed,await labelsFor(typed,{...localFix,placeId:'typed',source:'manual',
        nearNameProvider:undefined})),typed.name);
      console.log('PASS old recent, comparison and active labels use exact live local identities only; no write or expiry renewal');
    } finally {localService.repository=localRepo;}
    const bikeQuote={mode:'cycling',detailComplete:true,includesAccessEgress:true,missingDetails:[],
      walkingM:0,longestWalkM:0,sections:[{mode:'cycling'}]};
    const onlyRide={kind:'travel',mode:'ebike',quote:bikeQuote};
    const walkLabel=(actions,walkingM=0,longestWalkM=0)=>preview.walkLabel({actions,totals:{walkingM,longestWalkM}});
    assert.equal(walkLabel([onlyRide,{kind:'park'},{kind:'errand'},onlyRide]),'无步行段');
    assert.equal(walkLabel([onlyRide],null,null),'步行待定');
    assert.equal(walkLabel([onlyRide],620,310),'共走620米');
    assert.equal(walkLabel([onlyRide],1250,500),'共走1.3公里');
    assert.notEqual(walkLabel([],0,0),'无步行段');
    assert.notEqual(walkLabel([onlyRide],0.2,0.2),'无步行段','rounding a distance must not remove a section');
    assert.notEqual(walkLabel([{...onlyRide,mode:'walk'}]),'无步行段');
    for(const patch of [{missingDetails:['unknown connection']},{detailComplete:false},{includesAccessEgress:false},{sections:[]},{walkingM:null},
      {sections:[{mode:'transit'},{mode:'walk',distanceM:0}]}]){
      assert.notEqual(walkLabel([onlyRide,{kind:'travel',mode:'transit',quote:{...bikeQuote,mode:'transit',...patch}}]),'无步行段');
    }
    assert.equal(preview.transferHint({hasTransit:false,transfers:'未提供'}),'');
    assert.equal(preview.transferHint({hasTransit:true,transfers:'0次'}),'');
    assert.equal(preview.transferHint({hasTransit:true,transfers:'未提供'}),'换乘次数待核对');
    assert.equal(preview.transferHint({hasTransit:true,transfers:'2次'}),'往返公共交通共换乘 2次');
    assert.deepEqual(preview.compactModes('骑电瓶车 → 地铁 → 公交 → 地铁'),['电瓶车','地铁','公交']);
    const selected={id:'full',canStart:true,outbound:[ride],returning:[direct]};
    preview.cards=[selected];preview.selectedId='full';preview.routeOpen=true;preview.returnSide=true;
    assert.equal(preview.selectionLabel(),'从去程开始');
    preview.returnSide=false;assert.equal(preview.selectionLabel(),'开始这趟行程');
    preview.returnSide=true;selected.outbound=[];
    assert.notEqual(preview.selectionLabel(),'从去程开始','starting at the errand has no outbound movement');
    selected.outbound=[ride];preview.replacing=true;
    assert.equal(preview.selectionLabel(),'采用这条余程');
    preview.remaining=true;
    assert.equal(preview.transferHint({hasTransit:true,transfers:'1次'}),'余程公共交通共换乘 1次');
    assert.equal(preview.selectionLabel(),'采用这条余程');
    selected.canStart=false;assert.equal(preview.selectionLabel(),'确认停车点后重算');
    selected.noSteps=true;assert.equal(preview.selectionLabel(),'核对行程记录');
    preview.recheckInputs=true;assert.equal(preview.selectionLabel(),'重新核对人和车的位置');
    preview.resumePage='active';assert.equal(preview.selectionLabel(),'继续进行中的行程');
    const walk=show([step('walk')]);
    assert.deepEqual(titles(walk),['步行','松林小区']);
    assert.equal(walk.confirm,'到达后确认');
    assert.equal(page('JourneyExecutePage').afterArrival(walk),'之后去  松林小区');
    assert.equal(destinationProgressLabel([step('board',{transit}),step('ride',{transit}),step('alight',{transit}),step('walk')],0),
      '返程 · 第 1 / 2 段');
    for (const kind of ['ebike','car']) {
      const vehicle={vehicleKind:kind,vehicleId:'v'};
      const st=show([step('pickup',vehicle),step(kind==='car'?'drive':'ebike',vehicle),step('park',vehicle)]);
      assert.deepEqual(titles(st),['青禾站西口',kind==='car'?'开汽车':'骑电瓶车','松林小区']);
      assert.equal(st.lines[0].tag,kind==='car'?'取汽车':'取电瓶车');
      assert.equal(page('JourneyExecutePage').afterArrival(st),kind==='car'?'接着到青禾站西口取汽车':'接着到青禾站西口取电瓶车');
      assert.equal(st.lines.at(-1).tag,'停车');
      assert.equal(st.destination,'松林小区');
    }
    console.log('PASS stage headings preserve walk, transit line and direction, pickup and vehicle mode alongside destination');
  } finally {
    for (const key of Object.keys(tripService)) if (!(key in savedService)) delete tripService[key];
    Object.assign(tripService,savedService);router.back=back;pushed.length=n;picker.cancel();AppStorage.delete('pendingErrandId');
  }
  await draftShortcuts({page,tripService,load,router});
};

async function draftShortcuts({page,tripService,load,router}) {
  const repo=new (load('storage/PreferencesRepository').PreferencesRepository)({});
  const {TripService}=load('application/TripService');
  const {setPrivacyChoice}=load('application/PrivacyGate');
  const original={...tripService}, get=router.getParams;
  const unwrap=r=>{assert.ok(r.ok,r.error?.message);return r.data;};
  const place=(id,lat)=>({placeId:id,label:'地点'+id,roles:[],origin:'user',source:'manual',
    coord:{lat,lng:121,system:'GCJ02'},acquiredAtMs:Date.now()-100,expiresAtMs:Date.now()+300000});
  const a=place('A',31),b=place('B',31.01),o=place('O',31.02),d=place('D',31.03);
  try {
    await setPrivacyChoice('accepted');
    for (const role of ['home','work']) {
      await repo.editRecords(data=>data.clear());
      const real=new TripService();
      for(const key of ['loadPlaceById','loadProfile','loadDraft','getSession','prepareTrip','saveShortcut','adoptPlace']) {
        tripService[key]=real[key].bind(real);
      }
      const params={};router.getParams=()=>params;
      await repo.savePlaces([a,b,o,d]);
      const profile={profileId:'draft-test',knownParkingPlaceIds:[],vehicles:[{
        vehicleId:'v',kind:'ebike',currentPlaceId:'O',goalPlaceId:'O',usableThisTrip:true
      }]};
      profile[role+'PlaceId']='A';
      unwrap(await real.saveProfile(profile));
      unwrap(await real.startPlanningSession());
      AppStorage.setOrCreate('pendingErrandId','D');
      const first=page('ConfirmPage');await first.refresh();
      assert.equal(first.goal?.placeId,'A',first.errorText);
      assert.equal((await repo.loadDraft()).personGoalKind,role);
      first.onPageHide();
      unwrap(await real.saveShortcut(role,'B'));
      params.resumeDraftId=first.draftId;
      const reopened=page('ConfirmPage');await reopened.refresh();
      assert.equal(reopened.goal?.placeId,'A',reopened.errorText);
      assert.doesNotMatch(reopened.shortcutLabel(role),/✓/);
      const draft=await repo.loadDraft();
      assert.equal(draft.personGoalPlaceId,'A');
      assert.equal(draft.personGoalKind,'custom');
      const confirmed=unwrap(await real.confirmTrip(draft.draftId));
      assert.equal(confirmed.personGoal.placeId,'A');
      assert.deepEqual(confirmed.personGoal.coord,a.coord);
      assert.equal((await real.getProfile())[role+'PlaceId'],'B');

      // Re-checking a recent result must also keep its concrete goal.
      delete params.resumeDraftId;
      Object.assign(params,{recentErrandId:'D',goalKind:role,goalId:'A',vehicleIds:['v']});
      const recent=page('ConfirmPage');await recent.refresh();
      assert.equal(recent.goal?.placeId,'A',recent.errorText);
      delete params.recentErrandId;
      // Explicitly setting the other shortcut from a picker changes the trip
      // only after the user actually selects it, with matching check marks.
      const other=role==='home'?'work':'home';
      reopened.shortcut(other);reopened.onPageHide();
      const search=page('SearchPage');search.aboutToAppear();search.activePage=true;
      assert.equal(search.setting,other);
      await search.finishPick(o);await reopened.refresh();
      assert.equal(reopened.goal?.placeId,'O',search.errorText);
      assert.match(reopened.shortcutLabel(other),/✓/);
      assert.doesNotMatch(reopened.shortcutLabel(role),/✓/);
      assert.equal((await repo.loadDraft()).personGoalPlaceId,'O');
      // Simulate the actual post-sweep draft shape. The obsolete destination
      // no longer has an ID; the current shortcut must not silently replace it.
      const expired=await repo.loadDraft();
      delete expired.personGoalPlaceId;expired.personGoalKind=role;
      await repo.saveDraft(expired);
      params.resumeDraftId=expired.draftId;
      const missing=page('ConfirmPage');await missing.refresh();
      assert.equal(missing.origin?.placeId,'O',missing.errorText);
      assert.equal(missing.goal,null);
      assert.match(missing.missingLabel(),/终点/);
      assert.match(missing.errorText,/重新选择/);
    }
    console.log('PASS real home/work draft reopen and trip confirmation keep the displayed place; picker return, recent result and expired goal');

    // Old profiles may carry a different last position. Only the goal seeds a new trip.
    await repo.editRecords(data=>data.clear());
    const real=new TripService();
    for(const key of ['loadPlaceById','loadProfile','loadDraft','getSession','startPlanningSession','prepareTrip','adoptPlace']) {
      tripService[key]=real[key].bind(real);
    }
    const {recovery}=load('application/RecoveryService');
    const {pickerBroker}=load('components/PlacePicker');
    router.getParams=()=>({});
    await repo.savePlaces([a,b,o,d]);
    const profile={profileId:'fresh',homePlaceId:'A',workPlaceId:'D',knownParkingPlaceIds:[],vehicles:[
      {vehicleId:'bike',kind:'ebike',currentPlaceId:'O',goalPlaceId:'A',usableThisTrip:true},
      {vehicleId:'car',kind:'car',currentPlaceId:'A',goalPlaceId:'A',usableThisTrip:true}]};
    unwrap(await real.saveProfile(profile));
    const facts={revision:'end-old',tripId:'prior',state:'needsReview',reason:'',task:'done',missing:[],canPlan:true,
      vehicles:[{id:'bike',kind:'ebike',status:'pendingPickup',parkingId:'old',point:o,note:'old note',noteAtMs:Date.now()}]};
    await repo.editRecords(data=>data.set('recovery.v3',JSON.stringify(facts)));
    await recovery.end((await recovery.read()).revision);
    assert.deepEqual((await recovery.read()).vehicles,[]);
    const h=page('Index');h.profile=await real.getProfile();h.privacyChoice='accepted';
    await h.useShortcut('work');
    assert.equal(AppStorage.get('pendingErrandId'),'D',h.errorText);
    const next=page('ConfirmPage');await next.refresh();
    assert.equal(next.origin?.placeId,'A',next.errorText);
    assert.match(next.positionField(next.vehicles[0]),/本次车位.*地点A/);
    assert.match(next.originFallback,/未定位/);
    next.pickOrigin();next.onPageHide();pickerBroker.resolve(d);await next.refresh();
    assert.equal(next.origin.placeId,'D');
    assert.equal(next.originFallback,'');
    assert.deepEqual(next.vehicles.map(v=>v.currentPlaceId),['A','A'],'moving the person does not change either vehicle');
    const firstSelected=next.vehicleChoices().find(c=>c.place.placeId===next.vehicles[0].currentPlaceId);
    assert.equal(firstSelected.place.placeId,'A');
    assert.notEqual(firstSelected.label,'起点');
    await next.chooseVehiclePlace('bike',next.vehicleChoices().find(c=>c.place.placeId==='D'));
    assert.match(next.positionField(next.vehicles[0]),/本次车位.*地点D/);
    assert.equal(next.vehicleChoices().find(c=>c.place.placeId===next.vehicles[0].currentPlaceId).label,'起点');
    assert.match(next.positionField(next.vehicles[1]),/本次车位/);
    await next.chooseVehiclePlace('car',next.vehicleChoices().find(c=>c.place.placeId==='A'));
    assert.deepEqual((await real.getProfile()).vehicles[0],{vehicleId:'bike',kind:'ebike',goalPlaceId:'A'});
    assert.ok(next.draftId);
    console.log('PASS discarded parking, Home → Work → fresh trip uses defaults and keeps per-trip edits independent');
  } finally {
    Object.assign(tripService,original);router.getParams=get;
    AppStorage.delete('pendingErrandId');
  }
}
