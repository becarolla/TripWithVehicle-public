// The application defers this lookup until its result is committed. These
// fixtures never use the network or the application user's stored locations.
const {test} = require('node:test');
const assert = require('node:assert/strict');
const core = require('../dist');
const {O,D,H,FixturePort,input,transit,road,audited} = require('./fixtures.cjs');

function driveCase() {
  const trip = input([{id:'car',kind:'car',currentPointId:O.id,goalPointId:H.id}]);
  delete trip.returnDepartureSec;
  delete trip.pickupBufferSec;
  delete trip.parkBufferSec;
  const port = new FixturePort();
  port.quotes = [road('drive',O,H,900,4200),transit(H,D,1200),transit(D,H,1200),
    road('drive',O,D,1380,10000),road('drive',D,H,1260,7000)];
  return {trip,port};
}

test('B23: primary result before optional requests, asymmetric car legs end at person goal, one lookup per direction',async()=>{
  const {trip,port} = driveCase();
  let lookup, primary;
  const main = await core.planJourney(trip,port,{
    onPrimaryReady:j=>{primary=j;}, deferDrivingReference:fn=>{lookup=fn;}
  });
  audited(main);
  assert.equal(primary.presentations[0].planId,main.presentations[0].planId);
  assert.equal(main.result.directDrive,undefined);
  assert.equal(typeof lookup,'function');
  const n=port.calls.length;
  const original=JSON.stringify(main);
  const [first,second]=await Promise.all([lookup(),lookup()]);
  assert.deepEqual(first,second);
  assert.equal(first.drivingSec,2640);
  assert.equal(first.complete,false);
  assert.equal(first.parkingConfirmed,false);
  assert.equal(first.planId,undefined);
  assert.deepEqual(port.calls.slice(n).map(r=>[r.from.id,r.to.id,r.phase,r.departureTimeSec]),
    [[O.id,D.id,'outbound',trip.outboundDepartureSec],[D.id,H.id,'return',trip.outboundDepartureSec+1380]]);
  assert.equal(JSON.stringify(main),original);
});

test('B23: incomplete, malformed or late road estimates never become routes or change primary errors',async()=>{
  for (const fault of ['missing','invalid','failure','stale','time','zero','endpoint','provider']) {
    const {trip,port}=driveCase();
    const back=port.quotes.at(-1);
    const real=port.routes.bind(port);
    if (fault==='missing') port.quotes.pop();
    if (fault==='invalid') back.durationSec=null;
    if (fault==='zero') back.durationSec=0;
    if (fault==='endpoint') back.sections[0].to=O;
    if (fault==='provider') back.providerId='other';
    if (fault==='time') trip.returnDepartureSec=trip.outboundDepartureSec+2200;
    if (fault==='time') port.quotes.at(-2).durationSec=2400;
    port.routes=async r=>{
      if (r.from.id===D.id && r.mode==='drive') {
        if (fault==='failure') {port.providerIssue='quota';throw new Error('fixture lookup');}
        if (fault==='stale') return (await real(r)).map(q=>({...q,departureTimeSec:r.departureTimeSec-1}));
      }
      return real(r);
    };
    const result=await core.planJourney(trip,port);
    audited(result);
    assert.equal(result.result.directDrive,undefined,fault);
    assert.equal(result.result.providerIssue,undefined,fault);
    assert.ok(result.presentations.every(p=>p.canStart && !p.directDrive),fault);
  }
});

test('B23: no fallback on empty, remaining, absent car or additional vehicle movement',async()=>{
  for (const mode of ['empty','remaining','return','other','bike','away','differentGoal']) {
    const {trip,port}=driveCase();
    if (mode==='empty') port.quotes=port.quotes.slice(3);
    if (mode==='remaining') trip.resuming=true;
    if (mode==='return') trip.startPhase='return';
    if (mode==='other') trip.vehicles.push({id:'bike',kind:'ebike',currentPointId:O.id,goalPointId:H.id});
    if (mode==='bike') trip.vehicles[0].kind='ebike';
    if (mode==='away') trip.vehicles[0].currentPointId=H.id;
    if (mode==='differentGoal') trip.vehicles[0].goalPointId=O.id;
    let offered=false;
    const result=await core.planJourney(trip,port,{deferDrivingReference:()=>{offered=true;}});
    assert.equal(offered,false,mode);
    assert.equal(result.result.directDrive,undefined,mode);
  }
});

test('B23: late cancellation stops the return request; insufficient budget does not truncate the primary result',async()=>{
  const {trip,port}=driveCase();
  let lookup,cancel=false;
  const main=await core.planJourney(trip,port,{deferDrivingReference:fn=>{lookup=fn;},isCancelled:()=>cancel});
  const n=port.calls.length;
  const pending=lookup();
  cancel=true;
  assert.equal(await pending,undefined);
  assert.equal(port.calls.length,n+1);
  const {port:limited}=driveCase();
  const result=await core.planJourney(trip,limited,{queryBudget:{routes:main.queries.routes,nearby:110}});
  assert.equal(result.result.directDrive,undefined);
  assert.equal(result.queries.routes,n);
  assert.deepEqual(result.result.gaps,main.result.gaps);
  assert.equal(result.result.truncated,main.result.truncated);
  assert.deepEqual(result.presentations,main.presentations);
});
