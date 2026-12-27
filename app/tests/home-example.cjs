// Exercise the actual first-use gate and help entry with an empty in-memory profile.
const assert = require('node:assert/strict');

module.exports = async ({page,privacyService,data,pushed,frame,load,tripService}) => {
  const old={...privacyService};
  const beforeService={...tripService};
  // The preceding erase test retired its repository. Re-bind the empty installation.
  const current=new (load('application/TripService').TripService)();
  for (const name of ['loadProfile','loadDraft','getActiveTrip','getSession']) tripService[name]=current[name].bind(current);
  const before=pushed.length;
  try {
    for (const accept of [true,false]) {
      let state='required';
      privacyService.state=async()=>state;
      privacyService.accept=async()=>{state='accepted';};
      privacyService.decline=async()=>{state='declined';};
      const h=page('Index');
      h.onPageShow();await frame();
      h.openExample();
      assert.equal(h.exampleOpen,false);
      await h.choosePrivacy(accept);await frame();
      assert.equal(h.ready,true,h.errorText);
      assert.equal(h.showExampleOffer,true,JSON.stringify([h.facts?.state,!!h.profile,!!h.recentErrand,h.errorText,!!h.draftErrandId,h.renewing]));
      assert.match(h.guidance(),/电瓶车.*汽车/);
      const stored=[...data];
      h.openExample();
      assert.equal(h.exampleOpen,true);
      assert.equal(h.showExampleOffer,false);
      assert.equal(h.onBackPress(),true);
      assert.equal(h.exampleOpen,false);
      h.enterSettings();h.openExample();h.closeExample();
      assert.equal(h.settingsOpen,true);
      assert.equal(h.onBackPress(),true);
      assert.deepEqual([...data],stored);
      assert.equal(pushed.length,before);
      h.onPageHide();
      const again=page('Index');again.onPageShow();await frame();
      assert.equal(again.showExampleOffer,false);
      again.openExample();assert.equal(again.exampleOpen,true);
      again.onPageHide();
    }
    const normal=page('Index');
    Object.assign(normal,{ready:true,privacyChoice:'accepted',showExampleOffer:true});
    await normal.startPlanning();
    assert.equal(normal.showExampleOffer,false);
    assert.equal(pushed.at(-1).url,'pages/ProfilePage');
    for(const values of [{draftErrandId:'pending'},{facts:{state:'live'}},{profile:{vehicles:[]}},
      {recentErrand:'pending'},{endedRevision:'finished'}]){
      const view=page('Index');
      Object.assign(view,{showExampleOffer:true,...values});
      view.homeReady();assert.equal(view.showExampleOffer,false);
    }
    console.log('PASS first-use sample, offline choice, back and replay, no route writes or compulsory detours');
  } finally {
    Object.assign(privacyService,old);
    Object.assign(tripService,beforeService);
    pushed.length=before;
  }
};
