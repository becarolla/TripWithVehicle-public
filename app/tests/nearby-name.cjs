// Invoked by normal-flow.cjs with the real application adapter and a private
// in-memory preferences fixture. Only the device fix and Huawei response are synthetic.
const assert = require('node:assert/strict');
const path = require('node:path');
module.exports = async ({root, kits, TripService, setPrivacyChoice}) => {
  const load = name => require(path.join(root, name+'.ets'));
  const {SystemLocation}=load('adapters/SystemLocation');
  const {nearestName}=load('adapters/NearbyName');
  const {invalidateData,LIMIT_MS}=load('storage/RetentionClock');
  const {placeDescription}=load('components/Format');
  const old=SystemLocation.getCurrentLocation, site=kits['@kit.MapKit'].site;
  const service=new TripService();
  const sample={lat:31,lng:121,system:'WGS84',accuracyM:20,capturedAtMs:Date.now()-1200};
  const fix={...sample,lat:31.001,lng:121.001,system:'GCJ02'};
  const lookup=(wanted=()=>true)=>service.currentLocationPlace('定位点','vehicleAccess',wanted);
  const request=[];
  const near={name:'青禾站西口',distance:30,location:{latitude:31.0012,longitude:121.001}};
  const roads=[{name:'松林路',distance:18}];
  const bad=[{name:'太远',distance:131},{name:'无距离'},{name:'停车场',distance:1},
    {name:'31.0020,121.0030',distance:1},{...near,name:'距离矛盾',distance:1,location:{latitude:33,longitude:121}}];
  try {
    await setPrivacyChoice('accepted');
    SystemLocation.getCurrentLocation=async()=>sample;
    const {HuaweiMapKitAdapter}=load('adapters/HuaweiMapKitAdapter');
    const adapter=new HuaweiMapKitAdapter({});
    const languages=[];
    const methods=['searchByText','queryAutoComplete','nearbySearch'];
    const previous=methods.map(key=>site[key]);
    try {
      for (const key of methods) site[key]=async(_,p)=>{languages.push([key,p.language]);return {sites:[],totalCount:0};};
      await adapter.searchPlaces('青禾');await adapter.suggestPlaces('青禾');await adapter.nearby(fix,100,'青禾');
      assert.deepEqual(languages,methods.map(key=>[key,'zh-CN']));
    } finally {methods.forEach((key,i)=>{site[key]=previous[i];});}
    site.reverseGeocode=async(_,params)=>{request.push(params);return {pois:[...bad,near],roads};};
    assert.equal(nearestName(fix,{pois:bad,roads}),'松林路');
    assert.equal(nearestName(fix,{aois:[{name:'松林小区',distance:22}],roads}),'松林小区');
    assert.equal(nearestName(fix,{aois:[{name:'松林小区',distance:131}],roads}),'松林路');
    assert.equal(nearestName(fix,{intersections:[{name:'青禾路与松林路交叉口',distance:5}]}),'青禾路与松林路交叉口');
    assert.equal(nearestName(fix,{pois:bad,addressDescription:'仅有城市'}),'');
    assert.equal(nearestName(fix,{pois:[{name:'较远',distance:85},near],roads}),'青禾站西口');
    assert.equal(nearestName({...fix,accuracyM:undefined},{pois:[near]}),'');
    assert.equal(nearestName(fix,{addressComponent:{streetNumber:{streetNumber:'18号',distance:2}}}),'');
    const english={name:'Qing He Station',distance:2};
    const opaque={name:'POI_ID_123457890',distance:3};
    assert.equal(nearestName(fix,{pois:[english,opaque,near],roads}),'青禾站西口');
    assert.equal(nearestName(fix,{pois:[english,opaque],roads}),'松林路');
    assert.equal(nearestName(fix,{pois:[english,opaque]}),'');
    assert.equal(nearestName(fix,{pois:[{...english,address:'青禾路88弄2号'}]}),'青禾路88弄2号');
    assert.equal(nearestName(fix,{pois:[{...english,address:'上海市'}]}),'');
    assert.equal(nearestName(fix,{pois:[{...near,name:'K11海棠中心'}]}),'K11海棠中心');
    assert.equal(nearestName(fix,{addressComponent:{streetNumber:{distance:48,streetName:'海棠路',streetNumber:'18号'}}}),'海棠路18号');
    assert.equal(nearestName(fix,{addressComponent:{streetNumber:{distance:200,formatAddress:'海棠路18号'}}}),'');
    const {savedPlaceLabel}=load('components/Format');
    const {routePlaceText,providerPlaceName,UNNAMED_SITE}=load('components/PlaceNames');
    for (const name of ['KFC','MUJI','Blue Bottle Coffee','QingHeWestExit 88号','上海市浦东新区QingHeLu88号','上海市浦东新区QingHeLu88号2层',
      '中国上海市浦东新区 Qing He West Exit 88号','QingHe Road 18号楼','上海市QingHeZhan']) {
      assert.equal(nearestName(fix,{pois:[{name,distance:4}]}),'',name);
      assert.equal(nearestName(fix,{pois:[{name,distance:4}],roads}),'松林路',name);
      assert.equal(routePlaceText('近'+name),'定位点（无中文地名）',name);
    }
    for (const name of ['POI_ID_1234567890','A_LONG_INTERNAL_ID_927','31.125,121.75','aabbcc44eecdd234ef32',
      '%E4%B8%AD','***','��','abc_12_xzy_920']) {
      assert.equal(providerPlaceName(name),UNNAMED_SITE,name);
      assert.equal(providerPlaceName(name,'青禾路88号'),'青禾路88号',name);
    }
    assert.equal(providerPlaceName('2号楼','青禾路88号'),'青禾路88号 · 2号楼');
    const manual={placeId:'m',origin:'user',source:'manual',label:'My office',coord:fix,roles:[]};
    assert.equal(savedPlaceLabel(manual),'My office');
    const provider={...manual,origin:'provider',source:'map',label:'QingHe Road',address:'青禾路88号'};
    assert.equal(savedPlaceLabel(provider),'青禾路88号 · QingHe Road');
    assert.equal(placeDescription({...provider,label:'B2-18'}),'青禾路88号 · B2-18');
    const legacy={...manual,source:'mixed',nearNameProvider:'huaweimapkit',label:'近QingHeStation'};
    assert.match(savedPlaceLabel(legacy),/无中文地名/);
    assert.equal(legacy.label,'近QingHeStation');
    assert.equal(savedPlaceLabel({...legacy,address:'青禾路88号'}),'近青禾路88号');
    for (const label of ['定位点（无中文地名）','定位点（无中文名称）','当前位置','定位点']) {
      assert.equal(savedPlaceLabel({...legacy,label,address:'青禾路88号'}),'近青禾路88号');
    }
    assert.equal(savedPlaceLabel({...legacy,label:'松林小区'}),'近松林小区');
    assert.match(routePlaceText(legacy.label),/无中文地名/);
    assert.equal(routePlaceText('近K11海棠中心'),'近K11海棠中心');
    console.log('PASS Chinese landmarks, roads and measured addresses, old English fix fallback, mixed names, manual text and door numbers');
    const result=await lookup();assert.equal(result.ok,true,result.error?.message);
    const point=result.data;
    assert.equal(request.length,1);assert.equal(request[0].language,'zh-CN');
    assert.deepEqual(request[0].location,{latitude:fix.lat,longitude:fix.lng});
    assert.equal(request[0].radius,150);assert.equal(request[0].isExtension,true);
    assert.deepEqual(point.coord,fix,'never snap the device fix to a nearby landmark');
    assert.equal(point.label,'近青禾站西口');
    assert.equal(point.source,'mixed');assert.equal(point.nearNameProvider,'huaweimapkit');
    assert.equal(point.providerRef,undefined,'the fix is not a provider POI');
    assert.equal(point.expiresAtMs,sample.capturedAtMs+LIMIT_MS);
    assert.match(placeDescription(point),/^近青禾站西口 · .*精度约20米$/);
    const adopted=await service.adoptPlace(point,'home');
    assert.equal(adopted.ok,true);
    const reopened=await service.loadPlaceById(point.placeId);
    assert.equal(reopened.expiresAtMs,point.expiresAtMs);
    assert.equal(reopened.nearNameProvider,'huaweimapkit');
    assert.deepEqual(reopened.coord,fix);
    console.log('PASS nearby name, road fallback, original device fix, independent identity and unchanged expiry after reuse');

    site.reverseGeocode=async()=>{throw Error('unavailable');};
    const unnamed=await lookup();
    assert.equal(unnamed.ok,true,unnamed.error?.message);
    assert.match(unnamed.data.label,/无中文地名/);
    assert.deepEqual(unnamed.data.coord,fix);
    const originalNearby=site.nearbySearch;
    try {
      const before=unnamed.data;
      const second=await lookup();
      assert.ok(second.ok);
      const home=before.placeId,work=second.data.placeId;
      await service.saveShortcut('home',home);
      await service.saveShortcut('work',work);
      let fallback=0;
      site.reverseGeocode=async(_,p)=>{
        assert.equal(p.isNearbyAoi,true);
        assert.deepEqual(p.location,{latitude:before.coord.lat,longitude:before.coord.lng});
        return {addressDescription:'上海市'};
      };
      site.nearbySearch=async(_,params)=>{
        fallback++;
        assert.equal(params.language,'zh-CN');
        assert.equal(params.radius,150);
        return {sites:[{name:'太远',distance:140},{name:'旧号码',distance:NaN},{name:'青禾公寓',distance:26}]};
      };
      SystemLocation.getCurrentLocation=async()=>{throw Error('must not read GPS to name an old shortcut');};
      assert.equal((await service.nameShortcut('home',work,()=>true)).ok,false);
      assert.equal((await service.nameShortcut('work',work,()=>false)).ok,false);
      assert.equal(fallback,0);
      const corrected=await service.nameShortcut('home',home,()=>true);
      assert.ok(corrected.ok,corrected.error?.message);
      assert.equal(fallback,1);
      const reopenedHome=await service.loadPlaceById(home);
      assert.deepEqual(reopenedHome,{...before,label:'近青禾公寓',source:'mixed',nearNameProvider:'huaweimapkit'});
      assert.deepEqual(await service.loadPlaceById(work),second.data);
      assert.equal((await service.nameShortcut('home',home,()=>true)).ok,false);
      site.reverseGeocode=async()=>{await service.saveShortcut('work',home);return {pois:[near]};};
      assert.equal((await service.nameShortcut('work',work,()=>true)).ok,false);
      assert.deepEqual(await service.loadPlaceById(work),second.data);
      await service.saveShortcut('work',work);
      site.reverseGeocode=async()=>({aois:[{name:'海棠园区',distance:14}]});
      const office=await service.nameShortcut('work',work,()=>true);
      assert.equal(office.data.label,'近海棠园区');
      assert.deepEqual(await service.loadPlaceById(home),reopenedHome);
      assert.equal(fallback,1);
      SystemLocation.getCurrentLocation=async()=>sample;
      site.reverseGeocode=async()=>({pois:[]});
      assert.equal((await service.currentLocationPlace('定位点','work')).data.label,'近青禾公寓');
      assert.equal(fallback,2);
      console.log('PASS home/work labels on fresh and saved fixes, original coordinates and expiry, no silent GPS or stale writes');
    } finally {
      site.nearbySearch=originalNearby;
      SystemLocation.getCurrentLocation=async()=>sample;
    }
    const later=()=>new Promise(resolve=>setImmediate(resolve));
    let written=0, release;
    service.repo={savePlaces:async(_,validate)=>{validate();written++;}};
    site.reverseGeocode=()=>new Promise(resolve=>{release=resolve;});
    let wanted=true;
    const cancelled=lookup(()=>wanted);await later();wanted=false;release({pois:[near]});
    assert.equal((await cancelled).ok,false);
    const expired=lookup();await later();invalidateData();release({pois:[near]});
    assert.equal((await expired).ok,false);
    const withdrawn=lookup();await later();await setPrivacyChoice('declined');release({pois:[near]});
    assert.equal((await withdrawn).ok,false);
    await setPrivacyChoice('accepted');
    site.reverseGeocode=async()=>({pois:[near]});
    wanted=true;
    service.repo={savePlaces:async(_,validate)=>{wanted=false;validate();written++;}};
    assert.equal((await lookup(()=>wanted)).ok,false);
    assert.equal(written,0);
    console.log('PASS unavailable lookup falls back, cancelled, expired, withdrawn and queued writes are rejected');

    // A valid fix can age while conversion or reverse geocoding is pending.
    // Advance the local clock only inside the isolated calls, without sleeping.
    const clock=Date.now, converter=service.platformCoordPort;
    let now=clock(), sent=0;
    try {
      Date.now=()=>now;
      site.reverseGeocode=async()=>{sent++;return {pois:[near]};};
      service.platformCoordPort={normalize:async()=>{now=sample.capturedAtMs+60001;return {output:{...fix}};}};
      assert.equal((await lookup()).ok,false);
      assert.equal(sent,0,'expiry during conversion must prevent the reverse-geocoding request');
      now=clock();
      service.platformCoordPort={normalize:async()=>({output:{...fix}})};
      site.reverseGeocode=async()=>{sent++;now=sample.capturedAtMs+60001;return {pois:[near]};};
      assert.equal((await lookup()).ok,false);
      assert.equal(sent,1);assert.equal(written,0);
    } finally {
      Date.now=clock;
      service.platformCoordPort=converter;
    }
    console.log('PASS expired fix blocked before reverse lookup and rechecked on return');

    let late;
    site.reverseGeocode=()=>new Promise(resolve=>{late=resolve;});
    service.repo={savePlaces:async(_,validate)=>{validate();written++;}};
    const timed=await lookup();
    assert.equal(timed.ok,true);assert.match(timed.data.label,/无中文地名/);
    late({pois:[near]});await later();
    assert.equal(written,1);assert.match(timed.data.label,/无中文地名/);
    console.log('PASS timed-out lookup cannot rename the saved fix later');
  } finally {
    SystemLocation.getCurrentLocation=old;
    delete site.reverseGeocode;
  }
};
