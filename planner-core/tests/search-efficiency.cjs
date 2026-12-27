// A round drains exactly the in-flight fixture responses; it is not a clock.
// These are guardrails for this fixed matrix, not production service limits.
const assert = require('node:assert/strict');
const { test } = require('node:test');
const core = require('../dist');
const { measure } = require('../scripts/bench-coverage.cjs');

for (const [kind,goal] of [['ebike','away'],['car','same'],['car','away']]) {
  test('B11 efficiency and route families: '+kind+' / '+goal,async()=>{
    const bike = kind === 'ebike';
    const direct = bike ? 'ride' : 'drive';
    const other = goal === 'same' ? 'stayTransit' : 'transfer';
    let rounds=0, calls=0;
    for (const density of [1,4]) for (const alternatives of [1,3]) {
      for (const gap of ['none','noDirectReturn','noFirstStation','noTransit']) {
        const config={kind,goal,density,alternatives,gap};
        const row=await measure(core,config,false);
        const reverse=await measure(core,config,true);
        // Dispatcher occupancy at the exact callback can differ within a round.
        for (const field of ['callsAtFirst','callsAtComparison']) {
          delete row[field];
          delete reverse[field];
        }
        const detail=JSON.stringify(config);
        assert.deepEqual(row,reverse,detail);
        assert.ok(row.firstPreserved && row.firstCallback>0 && row.firstCallback<row.main,detail);
        assert.ok(row.peak<=4 && row.logical<=160 && row.sessionRoutes<=180,detail);
        if (gap==='noDirectReturn') {
          assert.equal(row.practicalByKind[direct],undefined,detail);
          assert.deepEqual(row.firstKinds,[other],detail);
        } else {
          assert.ok(row.practicalByKind[direct]>0,detail);
          assert.ok(row.firstCallback<=6,detail);
        }
        if (gap==='none' || gap==='noFirstStation') {
          assert.deepEqual(row.comparisonKinds.slice().sort(),[direct,other].sort(),detail);
          assert.ok(row.comparisonCallback<row.main,detail);
          if (bike) assert.ok(row.practicalByKind.sendFirst && row.practicalByKind.fetchAfter,detail);
          if (gap==='none' && density===4) {
            // Only the fully connected networks have four valid pickup sites
            // and both core choices. Finish them without opening the BFS tail.
            assert.equal(row.transfers.length,4,detail);
            assert.ok(row.truncated && row.logical<160 && row.expansions===0,detail);
          }
        } else assert.equal(row.comparisonCallback,null,detail);
        if (gap!=='none' || density===1) assert.ok(row.expansions>0,detail);
        rounds+=row.main;
        calls+=row.sdkFull;
      }
    }
    // First 1.0.18 build, same sixteen inputs, including optional driving lookups.
    const [baseRounds,baseCalls]=bike ? [722,1886] : goal==='same' ? [839,2378] : [949,2586];
    assert.ok(rounds<baseRounds && calls<=baseCalls,JSON.stringify({rounds,calls}));
  });
}
