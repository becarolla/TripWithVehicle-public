// Huawei SDK-shaped software fixtures. No SDK service/network/device is called here.
const test=require('node:test');
const assert=require('node:assert/strict');
const core=require('../dist');
const f=require('./fixtures.cjs');
const coord=p=>({latitude:p.lat,longitude:p.lng});
const isAt=(p,c)=>p.lat===c.latitude&&p.lng===c.longitude;
const summary=s=>({duration:s.durationSec,length:s.distanceM});
const place=p=>({location:coord(p),type:'station',name:p.name});
function rawTransit(q) {
  return {id:q.id,busSortInfo:{totalCost:q.durationSec,walkLength:q.walkingM,transferNum:q.transfers},
    sections:q.sections.map(s=>s.mode==='walk' ? {type:'pedestrian',pedestrianSection:{
      departure:{place:place(s.from)},arrival:{place:place(s.to)},travelSummary:summary(s)}} : {
      type:'transit',transitSection:{departure:{place:place(s.from),entrance:{location:coord(s.from.id===f.boarding.id?f.P:s.from),name:'夹具入口'}},
        arrival:{place:place(s.to),exit:{location:coord(s.to.id===f.boarding.id?f.P:s.to),name:'夹具出口'}},
        transport:{name:s.transit.lineName,mode:'subway',headsign:s.to.name},travelSummary:summary(s)}})};
}
class SdkFixture {
  calls=[]; quotes=f.gatewayPort().quotes;
  async road(mode,params) {
    this.calls.push({mode,params});
    return {routes:this.quotes.filter(q=>q.mode===mode&&isAt(q.from,params.origins[0])&&isAt(q.to,params.destination))
      .map(q=>({steps:[{startLocation:coord(q.from),endLocation:coord(q.to),duration:q.durationSec,distance:q.distanceM,roads:[]}]}))};
  }
  getWalkingRoutes(p){return this.road('walk',p)}
  getCyclingRoutes(p){return this.road('cycling',p)}
  getDrivingRoutes(p){return this.road('drive',p)}
  async getTransitRoutes(params) {
    this.calls.push({mode:'transit',params});
    return {routes:this.quotes.filter(q=>q.mode==='transit'&&isAt(q.from,params.origin)&&isAt(q.to,params.destination)).map(rawTransit)};
  }
  async nearbySearch(params) {
    this.calls.push({mode:'nearby',params});
    const pts=params.query==='地铁站'?[f.boarding]:params.query==='公交站'?[]:[f.P,f.Q];
    return {sites:pts.map(p=>({siteId:p.id,name:p.name,location:coord(p)}))};
  }
}
test('华为响应形状接入整趟流程：四种调用、地铁优先、站旁停车、站线细节和0.6单次换算',async()=>{
  const sdk=new SdkFixture();
  const port=new core.HuaweiJourneyDataPort(sdk,()=>1999999990);
  const journey=await core.planJourney(f.input(),port);
  f.audited(journey);
  const plan=journey.result.plans.find(p=>p.actions.some(a=>a.kind==='travel'&&a.mode==='ebike'&&isAt(a.quote.to,coord(f.P)))
    && p.actions.some(a=>a.kind==='travel'&&a.mode==='transit'&&a.quote.durationSec===600));
  assert.ok(plan,'SDK transit entrance must feed the complete ready-to-start ebike route');
  assert.equal(plan.status,'ready');
  const cycling=plan.actions.find(a=>a.kind==='travel'&&a.mode==='ebike');
  assert.equal(cycling.quote.durationSec,200);
  assert.equal(cycling.durationSec,120);
  const transit=plan.actions.find(a=>a.kind==='travel'&&a.mode==='transit');
  assert.equal(transit.quote.durationSec,600);
  assert.equal(transit.quote.sections[1].transit.lineName,'夹具地铁线');
  assert.equal(transit.quote.sections[1].transit.entrance.name,'夹具入口');
  assert.ok(sdk.calls.some(c=>c.mode==='transit'&&c.params.preference===1));
  assert.ok(sdk.calls.some(c=>c.mode==='transit'&&c.params.departureTime===2000000210));
  assert.ok(sdk.calls.some(c=>c.mode==='cycling'));
  assert.ok(sdk.calls.some(c=>c.mode==='drive'));
  assert.ok(sdk.calls.some(c=>c.mode==='walk'));
  assert.ok(sdk.calls.some(c=>c.mode==='nearby'&&c.params.query==='停车场'));
  assert.ok(!sdk.calls.some(c=>c.mode==='nearby'&&/自行车|电瓶车/.test(c.params.query)));
  const parking=journey.candidates.parking.find(p=>p.point.id===cycling.quote.to.id);
  assert.deepEqual(parking.permissions.find(p=>p.kind==='ebike'),{kind:'ebike',confirmed:false,evidence:'ebike-roadside'});
  assert.equal(port.sdkCalls,sdk.calls.length);
  assert.equal(journey.queries.providerCalls,sdk.calls.length);
});

test('同站换乘和返程各取本段线路牌，缺方向只给首个途经站，保存和执行后仍一致',async()=>{
  const sdk=new SdkFixture();
  sdk.quotes=[f.road('cycling',f.O,f.P,200,1000),f.road('cycling',f.P,f.H,300,2000),
    f.transit(f.O,f.D,700),f.transit(f.P,f.D,600),f.transit(f.D,f.P,610)];
  const getTransit=sdk.getTransitRoutes.bind(sdk);
  sdk.getTransitRoutes=async params=>{
    const reply=await getTransit(params);
    for(const route of reply.routes) {
      const ride=route.sections[1].transitSection;
      if(isAt(f.D,params.origin)) {
        ride.transport.headsign=' 西城方向 ';
        continue;
      }
      const change={place:place(f.pt('换乘站',31.043))};
      route.busSortInfo.transferNum=1;
      route.sections.splice(1,1,
        {type:'transit',transitSection:{departure:ride.departure,arrival:change,
          transport:{mode:'subway',name:'1号线（往城南）',headsign:' 北港 '},
          intermediateStops:[{departure:{place:place(f.pt('中途站',31.03))}}],
          travelSummary:{duration:140,length:2000}}},
        {type:'transit',transitSection:{departure:change,arrival:ride.arrival,
          transport:{mode:'subway',name:'2号线（东门--西门）',headsign:'  '},
          intermediateStops:[{departure:{place:place(f.pt('湖畔',31.055))}},
            {departure:{place:place(f.pt('书院',31.062))}}],
          travelSummary:{duration:160,length:3000}}});
    }
    return reply;
  };
  const journey=JSON.parse(JSON.stringify(await core.planJourney(f.input(),new core.HuaweiJourneyDataPort(sdk,()=>1999999990))));
  f.audited(journey);
  assert.ok(core.validSavedJourney(journey));
  const card=journey.presentations[0];
  const expected=[['北港',undefined,2],[undefined,'夹具-湖畔',3],['西城方向',undefined,undefined]];
  const hints=steps=>steps.map(s=>[s.transit.direction,s.transit.nextStopName,s.transit.stopCount]);
  for(const kind of ['board','ride','alight']) assert.deepEqual(hints(card.steps.filter(s=>s.kind===kind)),expected);
  let active=core.beginJourney(journey,card.planId);
  const boardings=[];
  while(!active.done) {
    assert.ok(core.validJourneyExecution(active));
    const step=core.currentInstruction(active);
    if(step.kind==='board') boardings.push(step);
    active=core.completeCurrentInstruction(active);
  }
  assert.deepEqual(hints(boardings),expected);
});

test('旧线路名只取明确的单向标记，不猜测双向端点或上下车站',()=>{
  const line={mode:'subway',lineName:'2号线',boarding:f.boarding,alighting:f.alighting};
  for(const [label,expected] of [['往北港','北港'],['开往南岸','南岸'],['东城方向','东城'],
    ['甲站 → 乙站','乙站'],['内环','内环'],['外环','外环'],['支线',undefined],
    ['往返',undefined],['甲站--乙站',undefined],['甲站—乙站',undefined],['甲站↔乙站',undefined],['甲站<->乙站',undefined]]) {
    assert.equal(core.transitDirection({...line,lineName:'2号线（'+label+'）'}),expected,label);
  }
  assert.equal(core.transitDirection({...line,lineName:'2号线(往北港)',direction:' 南岸 '}),'南岸');
  assert.equal(core.transitDirection({...line,direction:'甲站↔乙站'}),undefined);
  assert.equal(core.transitDirection({...line,direction:'甲站--乙站'}),undefined);
  assert.equal(core.transitDirection({...line,direction:'甲站—乙站'}),undefined);
  assert.equal(core.transitDirection({...line,direction:'甲站→乙站'}),'乙站');
  for (const pair of ['青山—南山','青山-南山','青山 － 南山','青山 – 南山']) {
    assert.equal(core.transitDirection({...line,direction:pair}),undefined,pair);
    assert.equal(core.transitDirection({...line,lineName:'2号线（ 往东港 ）',direction:pair}),'东港',pair);
  }
  for (const sign of ['Saint-Lazare','机场T1-T2','A-12站','T3-航站楼']) {
    assert.equal(core.transitDirection({...line,direction:sign}),sign);
  }
  assert.equal(core.transitDirection({...line,direction:'青山 -> 南山'}),'南山');
  assert.equal(core.transitDirection({...line,direction:'南山→青山'}),'青山');
  assert.equal(core.transitDirection({...line,lineName:2,direction:{}}),undefined);
});

test('缺少可靠方向仍可乘车，首个途经站不明时不借用下车站、后续站或备选线路',async()=>{
  const sdk=new SdkFixture();
  const raw=rawTransit(f.transit(f.P,f.D,600));
  const ride=raw.sections[1].transitSection;
  ride.transport={name:'2号线（甲站－乙站）',mode:'subway'};
  ride.extraTransitSection=[{transport:{headsign:'备选终点'}}];
  sdk.getTransitRoutes=async()=>({routes:[raw]});
  const port=new core.HuaweiJourneyDataPort(sdk,()=>1999999990);
  const request={mode:'transit',from:f.P,to:f.D,phase:'outbound'};
  const later={departure:{place:place(f.pt('后续站',31.05))}};
  for(const stops of [undefined,[],[{departure:{place:{...place(f.P),name:'  '}}},later],
    [{departure:ride.departure}],[{departure:ride.arrival}],[{departure:{place:{...place(f.P),type:'accessPoint'}}}]]) {
    ride.intermediateStops=stops;
    const [q]=await port.routes(request);
    assert.equal(q.detailComplete,true);
    const line=q.sections[1].transit;
    assert.equal(line.direction,undefined);
    assert.equal(line.nextStopName,undefined);
    assert.equal(line.lineName,ride.transport.name);
  }
  ride.transport.headsign='未知方向';
  for(const type of ['stop','place',undefined]) {
    ride.intermediateStops=[{departure:{place:{...later.departure.place,type,name:' 松林 '}}}];
    const [q]=await port.routes(request);
    assert.equal(q.sections[1].transit.nextStopName,'松林');
  }
  ride.transport.headsign='南山—青山';
  const [ambiguous]=await port.routes(request);
  assert.equal(ambiguous.sections[1].transit.direction,undefined);
  assert.equal(ambiguous.sections[1].transit.nextStopName,'松林');
  ride.transport.name=2;
  assert.equal((await port.routes(request))[0].detailComplete,false);
});

test('同一次行程的地点与路线请求复用，新的行程不沿用旧路线缓存',async()=>{
  const sdk=new SdkFixture();
  const source=new core.HuaweiJourneyDataPort(sdk,()=>1999999990);
  const session=new core.SessionDataPort(source);
  const request={mode:'transit',from:f.P,to:f.D,phase:'outbound',departureTimeSec:2000000210,transitPreference:'subway'};
  const [a,b]=await Promise.all([session.routes(request),session.routes({...request})]);
  assert.deepEqual(a,b); assert.equal(session.counts.routes,1); assert.equal(source.sdkCalls,1);
  await new core.SessionDataPort(source).routes(request);
  assert.equal(source.sdkCalls,2);
});

test('步行与骑行在本次规划复用完整地图回包，各自保留地点身份、时刻和失败重试机会',async()=>{
  const sdk=new SdkFixture();
  sdk.quotes.push(f.road('walk',f.O,f.P,600,800));
  let now=1900000000;
  const source=new core.HuaweiJourneyDataPort(sdk,()=>now);
  const session=new core.SessionDataPort(source);
  const request={mode:'cycling',from:f.O,to:f.P,phase:'outbound',departureTimeSec:2000000000};
  const sameCoords={...request,phase:'return',departureTimeSec:2000007200,
    from:{...f.O,id:'actual-pickup'},to:{...f.P,id:'station-reference'}};
  const [first,second]=await Promise.all([session.routes(request),session.routes(sameCoords)]);
  assert.equal(source.sdkCalls,1);
  assert.equal(session.counts.routes,2,'the search still accounts for both logical requests');
  assert.equal(first[0].from.id,f.O.id);
  assert.equal(second[0].from.id,sameCoords.from.id);
  assert.equal(second[0].sections[0].to.id,sameCoords.to.id);
  assert.equal(second[0].departureTimeSec,sameCoords.departureTimeSec);
  assert.notEqual(first[0].id,second[0].id);
  now+=600;
  const [later]=await session.routes({...sameCoords,departureTimeSec:2000007500});
  assert.equal(later.queriedAtSec,first[0].queriedAtSec);
  await session.routes({...request,mode:'walk'});
  await session.routes({...sameCoords,mode:'walk'});
  assert.equal(source.sdkCalls,2,'walking and cycling have separate raw responses');
  await new core.SessionDataPort(source).routes(request);
  assert.equal(source.sdkCalls,3,'a replan starts with a fresh SDK response');
  // An unavailable route can become available to a subsequent logical request.
  const reverse={...request,from:f.P,to:f.O};
  assert.deepEqual(await session.routes(reverse),[]);
  sdk.quotes.push(f.road('cycling',f.P,f.O,220,1000));
  assert.equal((await session.routes({...reverse,phase:'return'})).length,1);
  assert.equal(source.sdkCalls,5);
});

test('正常POI入口匹配：保留选点和地图路网端点，不把坐标偏移编成步行路段',()=>{
  const request={mode:'cycling',from:f.O,to:f.D,phase:'outbound'};
  const matched={latitude:f.D.lat+0.0003,longitude:f.D.lng};
  const quote=core.normalizeHuaweiRoadRoute({steps:[{startLocation:coord(f.O),endLocation:matched,
    duration:1200,distance:5000}]},request,2000000000,0);
  assert.equal(quote.detailComplete,true);
  assert.equal(quote.to.id,f.D.id);
  assert.equal(quote.sections[0].to.lat,matched.latitude);
  assert.equal(quote.endpointMatches[0].requested.id,f.D.id);
  assert.ok(quote.endpointMatches[0].offsetM>8);
  assert.equal(quote.distanceM,5000);
  assert.equal(quote.walkingM,0);
  assert.equal(quote.durationSec,1200);
  assert.equal(core.coversRouteEndpoint(quote,'to',f.D),true);
});

test('相同公交在途查询共享 SDK 回包，仍区分地点身份、偏好和出发时刻',async()=>{
  const sdk=new SdkFixture();
  const port=new core.SessionDataPort(new core.HuaweiJourneyDataPort(sdk,()=>1900000000));
  const request={mode:'transit',from:f.P,to:f.D,phase:'outbound',departureTimeSec:2000000000,transitPreference:'recommended'};
  const alias={...request,from:{...f.P,id:'same-coordinates-distinct-place'}};
  const [first,second]=await Promise.all([port.routes(request),port.routes(alias),
    port.routes({...request,transitPreference:'subway'}),port.routes({...request,departureTimeSec:2000000600})]);
  assert.equal(sdk.calls.length,3);
  assert.equal(port.counts.routes,4);
  assert.ok(first.length && second.length);
  assert.equal(first[0].from.id,f.P.id);
  assert.equal(second[0].from.id,alias.from.id);
  await port.routes({...request,from:{...f.P,id:'third-place'}});
  assert.equal(sdk.calls.length,4,'completed transit responses must not become a persistent raw cache');
});

test('SDK 限四个并发，遇 QPS 限流后串行重试，累计额度错误直接返回',async()=>{
  const sdk=new SdkFixture();
  let active=0, peak=0, started=0;
  const afterLimit=[];
  sdk.getWalkingRoutes=async()=>{
    const id=++started;
    active++;
    peak=Math.max(peak,active);
    if (id>4) afterLimit.push(active);
    try {
      await new Promise(resolve=>setTimeout(resolve,id===1?1:5));
      if (id===1) throw Object.assign(new Error('test QPS'),{code:1002600007});
      return {routes:[]};
    } finally {active--;}
  };
  const port=new core.HuaweiJourneyDataPort(sdk);
  const events=[];
  port.setRequestObserver(event=>events.push(event));
  const request={mode:'walk',from:f.O,to:f.D,phase:'outbound'};
  await Promise.all(Array.from({length:8},()=>port.routes(request)));
  assert.equal(started,9);
  assert.equal(peak,4);
  assert.ok(afterLimit.every(n=>n===1));
  assert.equal(events.length,9);
  assert.deepEqual(events.filter(event=>event.retry),[{api:'walk',outcome:'empty',retry:true}]);
  assert.deepEqual(events.filter(event=>event.outcome==='limited'),
    [{api:'walk',outcome:'limited',code:1002600007,retry:false}]);
  assert.equal(port.providerIssue,undefined,'recovered QPS must not leave a failure notice');
  sdk.getDrivingRoutes=async()=>{throw Object.assign(new Error('quota'),{code:1002600006});};
  await assert.rejects(port.routes({...request,mode:'drive'}),/quota/);
  assert.equal(port.requestCount,10);
});

test('明确拒绝只停止本轮相应接口，排队任务不再调用，保留其他接口和下次计算',async()=>{
  for (const code of [1002600003,1002600004,1002600006,1002600008,1002600009]) {
    const sdk=new SdkFixture();
    const port=new core.HuaweiJourneyDataPort(sdk,()=>1900000000);
    const events=[];
    port.setRequestObserver(e=>events.push(e));
    let calls=0;
    sdk.getWalkingRoutes=async()=>{
      calls++;
      throw Object.assign(new Error('private text '+f.O.name),{code});
    };
    const request={mode:'walk',from:f.O,to:f.D,phase:'outbound'};
    const queued=await Promise.allSettled(Array.from({length:12},()=>port.routes(request)));
    assert.equal(calls,4,'only the initial in-flight batch can reach the provider');
    assert.ok(queued.every(r=>r.status==='rejected'));
    await assert.rejects(port.routes(request));
    assert.equal(calls,4);
    assert.equal(events.length,4);
    const outcome=code===1002600006?'quota':'access';
    for (const event of events) assert.deepEqual(event,{api:'walk',outcome,code,retry:false});
    assert.ok((await port.routes({...request,mode:'cycling'})).length);
    const journey=await core.planJourney(f.input(),port);
    assert.ok(calls>4,'a new plan retries even when its source was reused');
    assert.equal(journey.result.providerIssue,outcome);
    assert.ok(journey.presentations.length,'valid cycling + public transport survived');
    assert.equal(journey.queries.providerCalls,events.length-5);
    sdk.getWalkingRoutes=async()=>({routes:[]});
    const next=await core.planJourney(f.input(),port);
    assert.ok(next.presentations.length);
    assert.equal(next.result.providerIssue,undefined);
  }
});

test('所有接口持续拒绝时有明确原因，真实调用量与诊断一致，观察者异常不影响计算',async()=>{
  const reject=async()=>{throw Object.assign(new Error('private location'),{code:1002600006});};
  const sdk={getWalkingRoutes:reject,getDrivingRoutes:reject,getCyclingRoutes:reject,getTransitRoutes:reject,nearbySearch:reject};
  const port=new core.HuaweiJourneyDataPort(sdk,()=>1900000000);
  const events=[];
  port.setRequestObserver(e=>{events.push(e);throw new Error('fixture observer');});
  const journey=await core.planJourney(f.input(),port);
  assert.equal(journey.presentations.length,0);
  assert.equal(journey.result.providerIssue,'quota');
  assert.match(journey.result.recommendationNotice,/额度/);
  assert.equal(events.length,port.requestCount);
  assert.equal(events.length,journey.queries.providerCalls);
  assert.equal(events.filter(e=>e.api==='nearby').length,1,'nearby calls are serialized');
  assert.ok(events.length<17,'previous regression sent 17 SDK calls for this same fixture');
  for (const api of new Set(events.map(e=>e.api))) assert.ok(events.filter(e=>e.api===api).length<=4);
});

test('忙只重试一次，断网和未知错误仍可重查，诊断只给白名单错误码',async()=>{
  const sdk=new SdkFixture(), port=new core.HuaweiJourneyDataPort(sdk);
  const events=[];
  port.setRequestObserver(e=>events.push(e));
  const request={mode:'walk',from:f.O,to:f.D,phase:'outbound'};
  const fail=code=>async()=>{throw Object.assign(new Error('fixture destination'),{code});};
  sdk.getWalkingRoutes=fail(1002600010);
  await assert.rejects(port.routes(request));
  assert.deepEqual(events,[{api:'walk',outcome:'limited',code:1002600010,retry:false},
    {api:'walk',outcome:'limited',code:1002600010,retry:true}]);
  assert.equal(port.providerIssue,'limited');
  const next=port.createPlanningSession();
  for (const code of [1002600002,1002600005,12341234]) {
    sdk.getWalkingRoutes=fail(code);
    await assert.rejects(next.routes(request));
  }
  assert.equal(next.providerIssue,'network');
  assert.deepEqual(events.slice(2),[{api:'walk',outcome:'network',code:1002600002,retry:false},
    {api:'walk',outcome:'network',code:1002600005,retry:false},{api:'walk',outcome:'other',retry:false}]);
  sdk.getWalkingRoutes=async()=>({routes:[]});
  assert.deepEqual(await next.routes(request),[]);
  assert.equal(events.at(-1).outcome,'empty');
});

test('车站关键词已有有效结果时，另一个词被拒绝仍保留已查到的站点',async()=>{
  const sdk=new SdkFixture(), port=new core.HuaweiJourneyDataPort(sdk);
  const search=sdk.nearbySearch.bind(sdk);
  sdk.nearbySearch=async params=>{
    if (params.query==='公交站') throw Object.assign(new Error('quota'),{code:1002600006});
    return search(params);
  };
  const found=await port.stationsNear(f.P,1000,5);
  assert.equal(found.length,1);
  assert.equal(found[0].mode,'subway');
  assert.equal(port.providerIssue,'quota');
  assert.equal(port.requestCount,2);
  await assert.rejects(port.parkingNear(f.P,'car',1000,5));
  assert.equal(port.requestCount,2);
});

test('取消后已进入 SDK 的调用收尾，排队的请求不再消耗调用额度',async()=>{
  const sdk=new SdkFixture();
  let cancelled=false,entered=0,release;
  const hold=new Promise(resolve=>{release=resolve;});
  sdk.getWalkingRoutes=async()=>{entered++;await hold;return {routes:[]};};
  const port=new core.HuaweiJourneyDataPort(sdk,()=>1999999990,()=>cancelled);
  const request={mode:'walk',from:f.O,to:f.D,phase:'outbound'};
  const replies=Promise.allSettled(Array.from({length:8},()=>port.routes(request)));
  assert.equal(entered,4);
  cancelled=true;
  release();
  const results=await replies;
  assert.equal(port.sdkCalls,4);
  assert.equal(results.filter(r=>r.status==='fulfilled').length,4);
  assert.ok(results.filter(r=>r.status==='rejected').every(r=>/规划已取消/.test(r.reason.message)));
});

test('地点查询逐个发出，一类站点零结果时保留另一类站，与路线查询可重叠',async()=>{
  const sdk=new SdkFixture();
  let activeSites=0, sitePeak=0, routeOverlapped=false, release;
  const hold=new Promise(resolve=>{release=resolve;});
  let entered;
  const started=new Promise(resolve=>{entered=resolve;});
  sdk.nearbySearch=async params=>{
    activeSites++;
    sitePeak=Math.max(sitePeak,activeSites);
    try {
      entered();
      await hold;
      if (params.query==='地铁站') throw Object.assign(new Error('zero results'),{code:1002603001});
      return {sites:[{siteId:'bus-stop',name:'夹具公交站',location:coord(f.O)}]};
    } finally {activeSites--;}
  };
  sdk.getWalkingRoutes=async()=>{routeOverlapped=activeSites===1;return {routes:[]};};
  const port=new core.HuaweiJourneyDataPort(sdk);
  const stations=port.stationsNear(f.O,3000,4);
  await started;
  await port.routes({mode:'walk',from:f.O,to:f.D,phase:'outbound'});
  release();
  assert.deepEqual((await stations).map(s=>s.mode),['bus']);
  assert.equal(sitePeak,1);
  assert.equal(routeOverlapped,true);
  assert.equal(port.requestCount,3);
});
