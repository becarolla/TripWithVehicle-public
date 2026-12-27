// Run with recovery-pages.cjs. The UI harness uses real page callbacks and
// the serial PreferencesRepository on a throwaway, in-memory backing store.
const assert = require('node:assert/strict');
module.exports = async ({page,repo,tripService,load,frame,router,place,f}) => {
  const initial = await repo.loadProfile();
  const broker = load('components/PlacePicker').pickerBroker;
  const save = tripService.saveProfile, shortcut = tripService.saveShortcut, back = router.back;
  const parent = page('Index'), edit = page('ProfilePage');
  const pick = async (open,p) => {
    open();
    assert.ok(broker.current());
    edit.onPageHide();
    const s=page('SearchPage');
    s.aboutToAppear();s.activePage=true;
    const savedBacks=backs;
    await s.pickPlace(place(p));
    backs=savedBacks; // SearchPage itself pops before ProfilePage is shown.
    assert.equal(broker.current(),null,s.errorText);
    s.onPageHide();
    edit.onPageShow();
  };
  let backs=0,writes=0;
  try {
    router.back=()=>{backs++};
    parent.settingsOpen=true;parent.onPageShow();await frame();
    parent.openProfile();parent.onPageHide();
    edit.aboutToAppear();edit.onPageShow();await frame();
    tripService.saveProfile=(...args)=>{writes++;return save(...args);};
    await pick(()=>edit.pickGoal(0),f.P);
    assert.ok(edit.busy);
    edit.onPageHide(); await frame(); edit.onPageShow();await frame();
    assert.equal((await repo.loadProfile()).vehicles[0].goalPlaceId,f.P.id,
      'picker return followed by hide before verify must not silently lose the new default');
    assert.equal(writes,1);
    for(const afterWrite of [false,true]) {
      const goal=afterWrite?f.C:f.O;
      let unblock;
      tripService.saveProfile=async (...args)=>{
        writes++;
        const result=afterWrite?await save(...args):null;
        await new Promise(resolve=>{unblock=resolve;});
        return result||save(...args);
      };
      const prior=writes;
      await pick(()=>edit.pickGoal(1),goal);await frame();
      assert.equal(typeof unblock,'function');
      edit.onPageHide();edit.onPageShow();await frame();
      assert.equal(edit.busy,true,'must wait on the same operation after foreground');
      assert.equal(edit.onBackPress(),true);
      assert.equal(backs,afterWrite?1:0);
      unblock();await frame();
      assert.equal(writes,prior+1);
      assert.equal(edit.vehicles[1].goal.placeId,goal.id);
      assert.equal(edit.errorText,'');
    }
    assert.equal(backs,2);
    tripService.saveProfile=save;
    await pick(()=>edit.pickParking(),f.G);await frame();
    edit.onPageHide();parent.onPageShow();await frame();
    assert.deepEqual(parent.vehicleDefaults.map(v=>v.name),[f.P.name,f.C.name]);
    assert.deepEqual(parent.parkingNames,[f.G.name]);
    assert.equal(parent.profile.homePlaceId,initial.homePlaceId);
    assert.equal(parent.profile.workPlaceId,initial.workPlaceId);
    const cold=page('ProfilePage');await cold.refresh();
    assert.deepEqual(cold.vehicles.map(v=>v.goal.placeId),[f.P.id,f.C.id]);
    const fresh=page('ConfirmPage');
    fresh.errand=place(f.D);
    await fresh.showVehicles(parent.profile.vehicles.map(load('application/Contracts').vehicleForTrip));
    await fresh.loadChoices(fresh.visit);
    assert.deepEqual(fresh.vehicles.map(v=>[v.currentPlaceId,v.goalPlaceId]),[[f.P.id,f.P.id],[f.C.id,f.C.id]]);
    assert.ok(fresh.vehicleChoices().some(o=>o.place.placeId===f.G.id));
    parent.onPageHide();edit.onPageShow();await frame();
    // A different writer commits between validation and storage.
    tripService.saveProfile=async (...args)=>{
      await repo.saveShortcut('home',f.Q.id);
      return save(...args);
    };
    await pick(()=>edit.pickGoal(0),f.D);await frame();
    assert.equal((await repo.loadProfile()).homePlaceId,f.Q.id);
    assert.equal(edit.vehicles[0].goal.placeId,f.P.id);
    assert.ok(edit.errorText);
    // A reported success without the requested value cannot pop the screen.
    tripService.saveProfile=async p=>({ok:true,data:p});
    await pick(()=>edit.pickGoal(1),f.O);assert.equal(edit.onBackPress(),true);await frame();
    assert.equal(backs,2);assert.ok(edit.errorText);
    assert.equal(edit.vehicles[1].goal.placeId,f.C.id);
    edit.onPageHide();
    tripService.saveProfile=save;
    parent.onPageShow();await frame();
    parent.editShortcut('work');parent.onPageHide();broker.resolve(place(f.E));
    let proceed,shortcutWrites=0;
    tripService.saveShortcut=async (...args)=>{
      shortcutWrites++;
      await new Promise(resolve=>{proceed=resolve;});
      return shortcut(...args);
    };
    parent.onPageShow();await frame();parent.onPageHide();parent.onPageShow();await frame();
    assert.equal(parent.onBackPress(),true);
    assert.equal(parent.settingsOpen,true);
    proceed();await frame();
    assert.equal(shortcutWrites,1);
    assert.equal(parent.settingsOpen,false);
    assert.equal(parent.profile.workPlaceId,f.E.id);
    parent.enterSettings();await frame();
    parent.editShortcut('work');parent.onPageHide();broker.resolve(place(f.P));
    await repo.saveShortcut('work',f.D.id);
    tripService.saveShortcut=shortcut;
    parent.onPageShow();await frame();
    assert.equal(parent.profile.workPlaceId,f.D.id,'do not overwrite a newer shortcut');
    assert.match(parent.errorText,/公司/);
    assert.equal(parent.shortcutNotice,'');
    assert.equal(parent.profile.homePlaceId,f.Q.id);
    assert.deepEqual(parent.profile.vehicles.map(v=>v.goalPlaceId),[f.P.id,f.C.id]);
    console.log('PASS interrupted picker, in-flight write and readback, defaults in settings and fresh trip, shortcut conflicts and false success');
  } finally {
    tripService.saveProfile=save;tripService.saveShortcut=shortcut;router.back=back;
    parent.onPageHide();edit.onPageHide();await repo.saveProfile(initial);
  }
};
