// Invoked by recovery-pages.cjs. The selected point returns through the real
// SearchPage -> pickerBroker -> ProfilePage lifecycle and the in-memory store.
const assert = require('node:assert/strict');

module.exports = async ({page, repo, tripService, load, frame, router, pushed, place, f}) => {
  const picker = load('components/PlacePicker').pickerBroker;
  const edit = page('ProfilePage');
  edit.aboutToAppear();
  edit.onPageShow(); await frame();
  assert.equal(edit.loaded,true,edit.errorText);
  const choose = async (open, point, beforeReturn) => {
    open();
    assert.equal(pushed.at(-1).url,'pages/SearchPage');
    assert.ok(picker.current(),edit.errorText);
    edit.onPageHide();
    const search=page('SearchPage');
    search.aboutToAppear();search.activePage=true;
    if (point) await search.pickPlace(place(point));
    else assert.equal(search.onBackPress(),false);
    assert.equal(picker.current(),null,search.errorText);
    search.onPageHide();
    if (beforeReturn) await beforeReturn();
    edit.onPageShow();
    await frame();
  };
  const saved = () => repo.loadProfile();
  await choose(()=>edit.addVehicle('ebike'),null);
  assert.equal(await saved(),null);
  await choose(()=>edit.addVehicle('ebike'),f.O);
  const bikeId=edit.vehicles[0].vehicleId;
  assert.equal((await saved()).vehicles[0].goalPlaceId,f.O.id);
  await choose(()=>edit.pickGoal(0),null);
  assert.equal((await saved()).vehicles[0].goalPlaceId,f.O.id);
  await choose(()=>edit.pickGoal(0),f.H,async()=>{
    // A different field can change while a picker is open.
    assert.ok((await tripService.saveShortcut('work',f.D.id)).ok);
  });
  assert.equal((await saved()).vehicles[0].goalPlaceId,f.H.id);
  assert.equal((await saved()).workPlaceId,f.D.id);
  assert.equal(edit.work.placeId,f.D.id);
  await choose(()=>edit.addVehicle('car'),null);
  assert.equal((await saved()).vehicles.length,1);
  await choose(()=>edit.addVehicle('car'),f.H);
  assert.equal((await saved()).vehicles.length,2);
  await choose(()=>edit.pickHome(),f.H);
  await choose(()=>edit.pickWork(),f.O);
  await choose(()=>edit.pickParking(),f.P);
  await choose(()=>edit.pickParking(),f.P);
  assert.equal((await saved()).homePlaceId,f.H.id);
  assert.equal((await saved()).workPlaceId,f.O.id);
  assert.deepEqual((await saved()).knownParkingPlaceIds,[f.P.id]);
  edit.showPlaces=true;
  assert.equal(edit.onBackPress(),false,'a swipe returns normally even with saved places expanded');
  console.log('PASS autosave on return, two vehicles, safe cancellation, latest profile, home/work and deduplicated parking');

  const before=await saved();
  const save=tripService.saveProfile,back=router.back;
  let backs=0;
  try {
    tripService.saveProfile=async()=>({ok:false,error:{message:'模拟写入失败'}});
    await choose(()=>edit.pickGoal(0),f.D);
    assert.match(edit.errorText,/写入失败/);
    assert.equal(edit.busy,false);
    assert.equal(edit.vehicles[0].goal.placeId,f.H.id);
    assert.deepEqual(await saved(),before);
    let finish, writes=0;
    tripService.saveProfile=async p=>{
      writes++;
      await new Promise(resolve=>{finish=resolve;});
      return save(p);
    };
    await choose(()=>edit.pickGoal(1),f.O);
    assert.equal(edit.busy,true);
    router.back=()=>{backs++;};
    assert.equal(edit.onBackPress(),true);
    assert.equal(backs,0);
    edit.pickGoal(0);
    assert.equal(picker.current(),null);
    await edit.refresh();
    finish();await frame();
    assert.equal(writes,1);
    assert.equal(backs,1,'a swipe during save returns once after a successful write');
    assert.equal(edit.busy,false);
    assert.equal(edit.vehicles[1].goal.placeId,f.O.id);
  } finally { tripService.saveProfile=save;router.back=back; }
  edit.pickGoal(1);edit.onPageHide();
  picker.resolve({...place(f.H),placeId:'expired-after-pick'});
  edit.onPageShow();await frame();
  assert.match(edit.errorText,/失效/);
  assert.equal((await saved()).vehicles[1].goalPlaceId,f.O.id);
  console.log('PASS autosave failure reloads committed data, expired selection is rejected and overlapping writes are blocked');

  const carId=edit.vehicles[1].vehicleId;
  edit.removing=carId;
  assert.equal(edit.onBackPress(),true);
  await edit.removeVehicle(carId);
  assert.equal((await saved()).vehicles.length,2);
  const live={revision:'profile-lock',state:'needsReview',task:'pending',reason:'test',missing:[],canPlan:true,
    vehicles:[{id:carId,kind:'car',status:'pendingPickup',note:'北门停车场'}]};
  edit.removing=carId;
  await repo.editRecords(data=>data.set('recovery.v3',JSON.stringify(live)));
  await edit.removeVehicle(carId);
  assert.ok(edit.protectedIds.includes(carId));
  assert.match(edit.errorText,/已变化/);
  assert.equal((await saved()).vehicles.length,2);
  await repo.editRecords(data=>data.delete('recovery.v3'));
  await edit.refresh();
  edit.removing=carId;
  await edit.removeVehicle(carId);
  assert.deepEqual((await saved()).vehicles.map(v=>v.vehicleId),[bikeId]);
  edit.removing=bikeId;
  await edit.removeVehicle(bikeId);
  assert.equal((await saved()).vehicles.length,1,'the final vehicle cannot be removed');
  edit.removingParking=f.P.id;
  assert.equal(edit.onBackPress(),true);
  assert.deepEqual((await saved()).knownParkingPlaceIds,[f.P.id]);
  edit.removingParking=f.P.id;
  await edit.removeParking(f.P.id);
  assert.deepEqual((await saved()).knownParkingPlaceIds,[]);
  await choose(()=>edit.addVehicle('car'),f.H);
  assert.equal(edit.errorText,'');
  edit.onPageHide();
  const reopened=page('ProfilePage');
  await reopened.refresh();
  assert.deepEqual(reopened.vehicles.map(v=>v.goal.placeId),[f.H.id,f.H.id]);
  assert.equal(reopened.home.placeId,f.H.id);
  assert.equal(reopened.work.placeId,f.O.id);
  assert.deepEqual(reopened.parkingPlaces,[]);
  console.log('PASS only confirmed removal persists, live and last cars are protected and reopening loads saved defaults');
  reopened.onPageHide();
  await require('./profile-resume.cjs')({page,repo,tripService,load,frame,router,place,f});
};
