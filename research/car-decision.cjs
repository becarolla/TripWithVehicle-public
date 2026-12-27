// Offline product probe, not a test that locks in today's card ordering.
// node research/car-decision.cjs   (build planner-core/dist first if necessary)
'use strict';
const assert = require('node:assert/strict');
const {planJourney} = require('../planner-core/dist');
const {O, D, H, FixturePort, input, road, transit, audited} = require('../planner-core/tests/fixtures.cjs');

// Synthetic office, appointment and home. No live maps, passenger data or fares.
const office = {...O, id:'office', name:'公司'};
const appointment = {...D, id:'appointment', name:'见面地点'};
const home = {...H, id:'home', name:'家'};
function rail(from, to, minutes) {
  // Use the fixture's stop ordering, keeping access, transit and egress additive.
  const out = to.id === appointment.id;
  const q = transit(out ? from : D, out ? D : to, minutes * 60);
  q.from = from;
  q.to = to;
  q.sections[0].from = from;
  q.sections[2].to = to;
  q.sections[1].durationSec = q.durationSec - q.sections[0].durationSec - q.sections[2].durationSec;
  return q;
}

function scenario(returnMinutes, leaveAtOffice) {
  const vehicle = {id:'car', kind:'car', currentPointId:office.id,
    goalPointId:leaveAtOffice ? office.id : home.id};
  const trip = input([vehicle],home);
  trip.origin = office;
  trip.errand = appointment;
  trip.points = [office,appointment,home];
  delete trip.parkBufferSec;
  delete trip.pickupBufferSec;
  delete trip.returnDepartureSec;
  const port = new FixturePort();
  port.quotes = [road('drive',office,home,15*60,4200),rail(office,appointment,19),
    rail(appointment,office,returnMinutes),rail(home,appointment,20),rail(appointment,home,20)];
  return {trip,port};
}

async function compare(returnMinutes, leaveAtOffice) {
  const {trip,port} = scenario(returnMinutes,leaveAtOffice);
  const journey = await planJourney(trip,port);
  audited(journey);
  assert.equal(journey.result.truncated,false);
  // Without vehicle operations the event component is known to be zero.
  if (journey.result.comparisonTimeBasis === 'travelWithEvents') {
    assert.ok(journey.result.plans.every(p=>p.totals.eventSec===0));
  }
  const plans = journey.result.plans.filter(p => p.status==='ready').map(p => {
    const idx = p.actions.findIndex(a=>a.kind==='errand');
    assert.ok(idx>=0);
    const minutes = actions => actions.reduce((s,a)=>s+(a.kind==='travel'?a.durationSec:0),0)/60;
    const before = minutes(p.actions.slice(0,idx));
    const after = minutes(p.actions.slice(idx+1));
    assert.equal(before+after,p.totals.travelSec/60);
    const pickup = p.actions.findIndex(a=>a.kind==='pickup' && a.vehicleId==='car');
    return {choice:pickup<0?'车留公司':pickup<idx?'先送车回家':'先去见面，事后取车',
      before,after,total:before+after,walk:p.totals.walkingM,operations:p.totals.vehicleOperations,
      visible:journey.presentations.some(row=>row.planId===p.id&&row.canStart)};
  });
  assert.ok(plans.some(p=>p.visible));
  return {carEndsAt:trip.vehicles[0].goalPointId,returnToOfficeMin:returnMinutes,plans};
}

module.exports = {scenario};
if (require.main === module) (async()=>{
  const cases = [await compare(24,false),await compare(18,false),await compare(24,true)];
  console.log(JSON.stringify({synthetic:true,minutes:'行进估算，取停、办事和实际班次均未建模',cases},null,2));
})().catch(e=>{console.error(e);process.exitCode=1;});
