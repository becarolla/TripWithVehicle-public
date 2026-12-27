// Run from recovery-pages.cjs. Exercises native page callbacks with synthetic inputs.
// Button visibility, readability and tap geometry are checked separately on rendered screens.
const assert = require('node:assert/strict');

module.exports = async function homeEntry({page, tripService, load, pushed, router}) {
  const prior = {
    save: tripService.saveProfile, session: tripService.startPlanningSession,
    get: router.getParams, replace: router.replaceUrl, back: router.back,
    length: pushed.length
  };
  const picker = load('components/PlacePicker').pickerBroker;
  const place = {placeId:'sample-west', label:'青禾站西口', roles:[], origin:'user', coord:null};
  const bike = {id:'bike',kind:'ebike',status:'pendingPickup',note:'西口便利店旁'};
  const car = {id:'car',kind:'car',status:'atGoal'};
  const live = {revision:'a',state:'live',task:'done',vehicles:[car,bike],reason:'',missing:[],canPlan:true};
  try {
    let options = {}, returned = 0, starts = 0, saved;
    router.getParams = () => options;
    router.back = () => { returned++; };
    router.replaceUrl = async value => { pushed.push(value); };
    tripService.saveProfile = async value => {
      saved={...value,profileId:value.profileId || 'test',
        vehicles:value.vehicles.map(({vehicleId,kind,goalPlaceId})=>({vehicleId,kind,goalPlaceId}))};
      return {ok:true,data:saved};
    };
    tripService.startPlanningSession = async () => { starts++; return {ok:true,data:{}}; };

    const h=page('Index');
    h.privacyChoice='accepted'; h.ready=true;
    assert.match(h.mainLabel(),/添加.*车/);
    assert.equal(h.mainIcon(),'plus');
    assert.equal(h.shortcutActive(),true);
    const view=page('Index');
    Object.assign(view,{ready:true,privacyChoice:'accepted',settingsOpen:true,unnamedHome:true,unnamedWork:true,
      homeLabel:'定位点（无中文地名）',workLabel:'原公司',profile:{homePlaceId:'h',workPlaceId:'w',vehicles:[]}});
    const oldName=tripService.nameShortcut;
    try {
      tripService.nameShortcut=async(role,id,valid)=>{
        assert.ok(valid()); assert.equal(role,'home'); assert.equal(id,'h');
        return {ok:true,data:{...place,placeId:'h',source:'mixed',nearNameProvider:'huaweimapkit',label:'近松林小区'}};
      };
      await view.nameShortcut('home');
      assert.equal(view.homeLabel,'近松林小区');assert.equal(view.unnamedHome,false);
      assert.equal(view.workLabel,'原公司');assert.equal(view.unnamedWork,true);
      tripService.nameShortcut=async()=>({ok:false,error:{message:'原位置未变'}});
      await view.nameShortcut('work');
      assert.equal(view.workLabel,'原公司');assert.equal(view.busy,false);assert.match(view.errorText,/未变/);
      console.log('PASS shortcut name recovery updates only its own display and keeps the old fix on failure');
    } finally { tripService.nameShortcut=oldName; }
    h.profile={vehicles:[{kind:'ebike'}]};
    assert.equal(h.mainIcon(),'search');
    h.needsReview=true;
    assert.equal(h.mainIcon(),'route');
    assert.equal(h.shortcutActive(),false);
    h.needsReview=false;h.profile=null;h.privacyChoice='declined';
    assert.equal(h.mainIcon(),'privacy');
    assert.equal(h.shortcutActive(),false);
    h.privacyChoice='accepted';
    h.toggleHistory();h.clearing=true;
    assert.equal(h.onBackPress(),true);
    assert.equal(h.clearing,false);
    assert.equal(h.historyOpen,true);
    h.clearing=true;
    h.toggleHistory();h.toggleHistory();
    assert.equal(h.clearing,false,'reopening history must not return directly to destructive confirmation');
    h.toggleHistory();
    console.log('PASS home prioritizes add, search or review, collapsing history cancels stale delete confirmation');
    await h.startPlanning();
    assert.equal(pushed.at(-1).url,'pages/ProfilePage');
    options=pushed.at(-1).params;
    const priorProfile=tripService.loadProfile, priorPlace=tripService.loadPlaceById;
    const points=new Map([place,{...place,placeId:'home'},{...place,placeId:'office'}].map(p=>[p.placeId,p]));
    const requested=[];
    tripService.loadProfile=async()=>({ok:true,data:structuredClone(saved??null)});
    tripService.loadPlaceById=async id=>{requested.push(id);return points.get(id)??null;};
    try {
      const v=page('ProfilePage'); v.aboutToAppear(); await v.refresh();
      assert.equal(v.thenPlan,true);
      const push=router.pushUrl;
      try {
        router.pushUrl=async()=>{throw Error('synthetic navigation failure');};
        v.addVehicle('ebike');await Promise.resolve();
        assert.match(v.errorText,/再选/);
        assert.equal(picker.current(),null);
        assert.equal(v.vehicles.length,0);
      } finally { router.pushUrl=push; }
      const first=pushed.length;
      v.addVehicle('car');v.addVehicle('car');
      assert.equal(pushed.length,first+1);
      assert.equal(pushed.at(-1).url,'pages/SearchPage');
      const cancel=page('SearchPage');cancel.aboutToAppear();
      assert.equal(cancel.chooseKindOnBack,true);
      assert.equal(cancel.title,'选择汽车默认停放点');
      assert.equal(cancel.onBackPress(),false);
      assert.equal(picker.current(),null);
      assert.equal(v.vehicles.length,0);
      assert.equal(saved,undefined);
      v.addVehicle('ebike');
      const switchKind=page('SearchPage');switchKind.aboutToAppear();
      assert.equal(switchKind.title,'选择电瓶车默认停放点');
      switchKind.backOut();
      assert.equal(returned,1);returned=0;
      assert.equal(v.vehicles.length,0);
      assert.equal(picker.current(),null);
      assert.equal(saved,undefined);
      v.addVehicle('ebike');
      assert.equal(picker.current().role,'vehicleHome');
      picker.resolve(place);
      await v.refresh();
      assert.equal(v.vehicles.length,1,v.errorText);
      assert.equal(v.vehicles[0].goal.placeId,place.placeId);
      assert.deepEqual(saved.vehicles,[{vehicleId:v.vehicles[0].vehicleId,kind:'ebike',goalPlaceId:place.placeId}]);
      assert.equal(saved.homePlaceId,undefined);
      assert.equal(saved.workPlaceId,undefined);
      const firstSave=saved;
      assert.equal(starts,0);
      await v.continuePlanning();
      assert.equal(saved,firstSave,'continuing does not save twice');
      assert.equal(starts,1);
      assert.equal(pushed.at(-1).url,'pages/SearchPage');
      assert.equal(picker.current(),null);
      console.log('PASS first default persists before continuing, picker cancel is safe and optional addresses stay optional');

      const before=pushed.length;
      tripService.startPlanningSession = async () => ({ok:false,error:{message:'synthetic failure'}});
      await v.continuePlanning();
      assert.match(v.errorText,/已保存/);
      assert.equal(v.busy,false);
      assert.equal(pushed.length,before);
      assert.equal(saved,firstSave);
      const edit=page('ProfilePage');
      saved={profileId:'existing',vehicles:[],knownParkingPlaceIds:[],homePlaceId:'home'};
      options={thenPlan:false};edit.aboutToAppear();await edit.refresh();edit.addVehicle('car');
      assert.equal(picker.current().role,'vehicleHome','a home-only profile can add its first vehicle');
      picker.resolve(place);await edit.refresh();
      assert.equal(returned,0,'automatic saving does not pop the settings page');
      assert.equal(pushed.length,before+1);
      assert.equal(saved.vehicles[0].goalPlaceId,place.placeId);
      assert.equal(saved.homePlaceId,'home');
      console.log('PASS planning failure leaves saved profile, ordinary editing stays on the profile page');

      const profile=page('ProfilePage');
      saved={profileId:'old',vehicles:[{vehicleId:'old-car',kind:'car',goalPlaceId:'expired',currentPlaceId:'old-actual'}],
        knownParkingPlaceIds:[],homePlaceId:'home',workPlaceId:'office'};
      await profile.refresh();
      assert.equal(profile.vehicles[0].goal,null);
      assert.ok(!requested.includes('old-actual'),'never fall back to a previous current position');
      profile.pickGoal(0);picker.cancel();
      assert.equal(profile.vehicles[0].goal,null);
      profile.pickGoal(0);picker.resolve(points.get('home'));await profile.refresh();
      profile.pickGoal(0);
      assert.equal(picker.current().currentPlaceId,'home','omit the existing default from the replacement list');
      picker.cancel();
      assert.equal(profile.vehicles[0].goal.placeId,'home');
      const unchanged=saved;
      profile.addVehicle('ebike');picker.cancel();await profile.refresh();
      assert.equal(saved,unchanged);
      assert.equal(profile.vehicles.length,1);
      profile.addVehicle('ebike');picker.resolve(points.get('office'));await profile.refresh();
      assert.equal(profile.errorText,'');
      assert.deepEqual(saved.vehicles,[
        {vehicleId:'old-car',kind:'car',goalPlaceId:'home'},
        {vehicleId:profile.vehicles[1].vehicleId,kind:'ebike',goalPlaceId:'office'}
      ]);
      assert.equal(saved.homePlaceId,'home');assert.equal(saved.workPlaceId,'office');
      profile.pickGoal(0);saved.vehicles.shift();picker.resolve(place);await profile.refresh();
      assert.match(profile.errorText,/已变化/);
      assert.equal(profile.vehicles[0].goal.placeId,'office','late selection cannot edit the other car');
      console.log('PASS replace expired defaults, preserve cancellation and independent home/work, avoid stale edits');
    } finally {
      tripService.loadProfile=priorProfile;
      tripService.loadPlaceById=priorPlace;
    }

    h.facts=live; h.activeV2={status:'running',errandName:'青禾站'};
    assert.equal(h.shortcutActive(),false);
    assert.equal(h.waitingCars(),'电瓶车');
    assert.equal(h.tripTitle(),'继续返程','unknown personal goal never uses the completed errand as return destination');
    h.facts={...live,personGoal:{...place,label:'松林小区'}};
    assert.equal(h.tripTitle(),'返程到松林小区');
    assert.equal(h.errandLabel(),'青禾站');
    h.facts=live;
    assert.match(h.mainLabel(),/继续/);
    const r=page('RecoveryPage');
    const year=new Date().getFullYear();
    assert.equal(r.when(new Date(year,5,9,8,7,59).getTime()),'6月9日 08:07');
    assert.equal(r.when(new Date(year-1,5,9,18,7,59).getTime()),(year-1)+'年6月9日 18:07');
    assert.equal(r.when(), '时间待核对');
    r.data=live;
    assert.equal(r.ordered(live)[0].id,'bike');
    assert.equal(h.parkingLabel(),'查看电瓶车停车记录');
    assert.equal(r.pageTitle(),'停车记录');
    assert.equal(r.routeWarning(live),'');
    assert.equal(r.ordered({...live,vehicles:[{...car,status:'unknown'},bike]})[0].note,bike.note);
    assert.equal(r.missingLocation(bike),'');
    assert.match(r.missingLocation({...bike,note:undefined}),/没有可用的停车位置/);
    assert.match(r.missingLocation({...bike,note:undefined,reference:place}),/没有记下实际停车位置/);
    assert.match(r.missingLocation({...car,status:'unknown'}),/没有可用的停车记录/);
    assert.match(r.nextAction(live),/继续/);
    r.proceed(live);
    assert.equal(pushed.at(-1).url,'pages/JourneyExecutePage');
    const stale={...live,state:'needsReview'};
    r.data=stale;
    assert.equal(r.pageTitle(),'停车记录','expiry does not turn a parking lookup into a different destination');
    assert.match(r.routeWarning(stale),/不能直接继续/);
    assert.equal(r.routeWarning({...stale,reason:'原路线已过期'}),'原路线已过期');
    assert.equal(r.ordered(stale)[0].note,bike.note);
    r.data={...live,state:'empty',vehicles:[]};
    assert.equal(r.pageTitle(),'停车记录');
    assert.equal(r.nextAction(r.data),'');
    r.data=stale;
    console.log('PASS parking lookup keeps its title, prioritizes the waiting car and separates missing places from route expiry');
    assert.match(r.nextAction(stale),/安排/);
    r.proceed({...stale,task:'unknown'});
    assert.equal(r.correcting,'task');
    r.onBackPress();
    r.proceed({...stale,vehicles:[{...car,status:'unknown'},bike]});
    assert.equal(r.correcting,'car');
    r.onBackPress();
    r.openNote(bike);
    assert.match(r.pageTitle(),/停车备注/);
    assert.equal(r.noteText,'','do not copy a previous note or provider text into a new independent note');
    r.noteText='新写的线索';
    await r.saveNote(bike);
    assert.match(r.decisionText,/替换/);
    r.onBackPress();
    assert.equal(bike.note,'西口便利店旁');
    r.openNote(bike);
    assert.match(r.pageTitle(),/修改停车备注/);
    r.askDeleteNote(bike);
    assert.equal(r.discard,true);
    assert.match(r.decisionText,/电瓶车.*删除后无法找回/);
    r.onBackPress();
    assert.equal(r.pendingEdit,null);
    assert.equal(bike.note,'西口便利店旁');
    r.details=true;
    assert.match(r.pageTitle(),/调整或结束/);
    r.visible=true;
    r.getUIContext=()=>({getPromptAction:()=>({showDialog:async()=>({index:0})})});
    await r.askEnd();
    assert.equal(r.details,true,'cancel early end returns to management');
    assert.equal(r.onBackPress(),true);
    assert.equal(r.details,false);
    console.log('PASS editing keeps the source note separate, deleting asks about the correct vehicle, back cancels and closes details');
    assert.equal(r.nextAction({...live,state:'ended'}),'');
    console.log('PASS waiting car first, resume or replan, resolve unknown facts, cancel replacement without changing note');
  } finally {
    tripService.saveProfile=prior.save; tripService.startPlanningSession=prior.session;
    router.getParams=prior.get; router.replaceUrl=prior.replace; router.back=prior.back;
    pushed.length=prior.length; picker.cancel();
  }
};
