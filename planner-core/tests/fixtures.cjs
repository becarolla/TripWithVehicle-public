// Software fixtures only. These coordinates, routes and durations are invented test inputs,
// not map evidence, real parking facts or a claim about travel-time savings.
const assert = require('node:assert/strict');
const pt = (id, lat) => ({ id, name: '夹具-' + id, lat, lng: 121, system: 'GCJ02' });
const O = pt('健身房', 31), P = pt('站旁停车点', 31.01), H = pt('家', 31.04);
const D = pt('学校', 31.08), Q = pt('学校停车点', 31.079), E = pt('人的终点', 31.11);
const C = pt('汽车当前位置', 31.06), G = pt('汽车归处', 31.10);
const boarding = pt('接驳上车站', 31.012), alighting = pt('学校下车站', 31.075);
const bike = { id: 'bike-1', kind: 'ebike', currentPointId: O.id, goalPointId: H.id };
const carHome = { id: 'car-1', kind: 'car', currentPointId: H.id, goalPointId: H.id };

function input(vehicles = [bike, carHome], personGoal = H) {
  return { origin: O, errand: D, personGoal, points: [O,P,H,D,Q,C,G,E], vehicles,
    knownParking: [], pickupBufferSec: 30, parkBufferSec: 60,
    outboundDepartureSec: 2000000000, returnDepartureSec: 2000007200 };
}
function road(mode, from, to, seconds, meters) {
  return { id: [mode,from.id,to.id].join('/'), mode, from, to, durationSec: seconds,
    distanceM: meters, walkingM: mode === 'walk' ? meters : 0,
    longestWalkM: mode === 'walk' ? meters : 0, transfers: 0,
    sections: [{mode, from, to, durationSec: seconds, distanceM: meters}],
    detailComplete: true, missingDetails: [], includesAccessEgress: true,
    providerId: 'fixture-only', queriedAtSec: 2000000000 };
}
function transit(from, to, seconds, access = 100, suffix = '') {
  const going = to.id === D.id;
  const board = going ? boarding : alighting, alight = going ? alighting : boarding;
  return { id: ['transit',from.id,to.id,suffix].join('/'), mode: 'transit', from, to,
    durationSec: seconds, distanceM: 5000 + access + 150, walkingM: access + 150,
    longestWalkM: Math.max(access,150), transfers: 0,
    sections: [
      {mode:'walk',from,to:board,durationSec:100,distanceM:access},
      {mode:'transit',from:board,to:alight,durationSec:300,distanceM:5000,
        transit:{mode:'subway',lineName:'夹具地铁线',direction:alight.name,boarding:board,alighting:alight}},
      {mode:'walk',from:alight,to,durationSec:150,distanceM:150}
    ], detailComplete:true,missingDetails:[],includesAccessEgress:true,
    providerId:'fixture-only',queriedAtSec:2000000000 };
}
class FixturePort {
  providerId = 'fixture-only'; calls = []; quotes = []; stationEntrances = []; parkingCalls = [];
  async routes(request) {
    this.calls.push(structuredClone(request));
    return this.quotes.filter(q => q.mode === request.mode && q.from.id === request.from.id && q.to.id === request.to.id)
      .map(q => ({...structuredClone(q), departureTimeSec: request.departureTimeSec}));
  }
  async stationsNear() { return this.stationEntrances.length ? [{id:boarding.id, point:boarding, entrances:this.stationEntrances, source:'nearby'}] : []; }
  async parkingNear(point, kind) {
    this.parkingCalls.push({point, kind});
    return [];
  }
}
function gatewayPort() {
  const port = new FixturePort(); port.stationEntrances = [P];
  port.quotes = [road('cycling',O,P,200,1000),road('cycling',P,H,300,2000),
    road('cycling',O,H,400,3000),road('cycling',O,D,800,6000),road('cycling',D,H,900,6500),
    transit(P,D,600,100,'fast'),transit(P,D,720,40,'less-walk'),transit(D,P,610,100),
    transit(O,D,700,1000),transit(D,O,700,1000),transit(H,D,800),transit(D,H,850)];
  return port;
}
function hasMove(plan, from, to, mode) { return plan.actions.some(a=>a.kind==='travel' && a.mode===mode && a.quote.from.id===from.id && a.quote.to.id===to.id); }
function audited(journey) {
  assert.ok(journey.result.plans.length > 0,'must produce complete plans');
  assert.deepEqual(journey.audit.rejected,[],'all produced plans must pass independent replay');
  for(const plan of journey.result.plans) {
    assert.equal(plan.personFinalPointId, journey.input.personGoal.id);
    for(const vehicle of journey.input.vehicles) assert.equal(plan.vehicleFinalPointIds[vehicle.id],vehicle.goalPointId);
  }
}


module.exports={pt,O,P,H,D,Q,E,C,G,boarding,alighting,input,FixturePort,gatewayPort,road,transit,hasMove,audited};
