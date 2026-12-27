// Real page callbacks and injected in-memory repository. No device or provider access.
const assert = require('node:assert/strict');

module.exports = async function checkHome({page, repo, recovery, router, pushed, frame, broker}) {
  let saved;
  await repo.editRecords(data => { saved = new Map(data); });
  async function reset() {
    await repo.editRecords(data => {
      data.clear();
      saved.forEach((v,k) => data.set(k,v));
    });
  }
  const old = {back:router.back, getParams:router.getParams, pushUrl:router.pushUrl};
  const home = page('Index');
  const visit = async p => { p.onPageShow(); await frame(); };
  let showDialog;
  const toasts=[];
  home.getUIContext=()=>({getPromptAction:()=>({showDialog,showToast:({message})=>toasts.push(message)})});
  try {
    const before=await recovery.read();
    await visit(home);
    assert.equal(home.canEnd(),true);
    assert.equal(home.shortcutActive(),false);
    assert.match(home.mainLabel(),/核对/);
    let requests=0;
    const count=pushed.length;
    showDialog=async d=>{
      requests++;
      assert.match(d.title,/提前结束/);
      assert.match(d.message,/无法继续.*停车位置和备注.*清除/);
      assert.deepEqual(d.buttons.map(b=>b.text),['取消','确认结束']);
      return {index:0};
    };
    await home.askEnd();
    assert.equal(requests,1);
    assert.equal(pushed.length,count,'native dialog, no separate route');
    showDialog=async()=>{throw Error('system back');};
    await home.askEnd();
    assert.equal(home.busy,false);
    assert.deepEqual(await recovery.read(),before);
    let release;
    showDialog=()=>new Promise(resolve=>{release=resolve;requests++;});
    const pending=home.askEnd();
    await home.askEnd();
    assert.equal(requests,2,'double tap opens only one dialog');
    home.onPageHide();
    release({index:1});await pending;
    assert.deepEqual(await recovery.read(),before,'hidden page cannot submit');
    await visit(home);
    const stale=home.askEnd();
    await repo.editRecords(data=>data.set('recovery.v3',JSON.stringify({...before,revision:'different'})));
    release({index:1});await stale;
    assert.equal((await recovery.read()).revision,'different');
    assert.deepEqual(toasts,[]);
    home.onPageHide();
    await reset();await visit(home);
    showDialog=async()=>({index:1});
    const end=recovery.end;
    try {
      recovery.end=async()=>{throw Error('storage failed');};
      await home.askEnd();
      assert.match(home.errorText,/storage failed/);
      assert.equal(home.busy,false);
      assert.deepEqual(toasts,[]);
      assert.deepEqual(await recovery.read(),before);
    } finally {recovery.end=end;}
    await home.askEnd();await frame();
    assert.deepEqual(toasts,['行程已结束']);
    const ended=await recovery.read();
    assert.equal(ended.state,'ended');
    assert.equal(ended.completed,false);
    assert.deepEqual(ended.vehicles,[]);
    assert.equal(ended.task,before.task);
    assert.equal(home.canEnd(),false);
    assert.match(home.mainLabel(),/搜索/);
    assert.equal(pushed.length,count);
    home.onPageHide();
    console.log('PASS end dialog cancellation, double tap, page hide, stale revision, write failure, retry, clearing and new search');

    // A trip began elsewhere after the open page was rendered. Neither planning
    // entry may replace it. A fresh read must recover that trip instead.
    await visit(home);
    const n = pushed.length;
    await reset();
    await home.startPlanning(); await frame();
    assert.equal(pushed.length,n);
    assert.equal(home.canEnd(),true);
    assert.deepEqual(await recovery.read(),before);
    home.onPageHide();
    console.log('PASS stale Home cannot start a new search over unfinished progress');
  } finally {
    home.onPageHide();
    Object.assign(router,old);
    await reset();
  }
};
