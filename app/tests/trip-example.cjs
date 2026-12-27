// Run with node app/tests/trip-example.cjs. Isolated ArkTS state and callbacks;
// layout and system back still require native preview / device checks.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_PATH ||
  require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/components/TripExample.ets'), 'utf8')
  .replaceAll('\r\n', '\n');
assert.deepEqual([...source.matchAll(/\bfrom\s+['"]([^'"]+)['"]/g)].map(m => m[1]), ['./TripUI']);
assert.doesNotMatch(source, /\b(?:AppStorage|PersistentStorage|router|fetch|tripService|pilotMetrics)\b/);
assert.match(source, /TripHeader\(\{ title: '虚构示例'/);
assert.match(source, /extraAction: \(\) => this\.onExit\(\)/);
assert.match(source, /label: '结束示例', action: \(\) => this\.onExit\(\)/);
assert.match(source, /action: \(\) => this\.answer\(0\)/);
assert.match(source, /action: \(\) => this\.answer\(1\)/);
const model = source.replace(/^  @Builder\n[\s\S]*?^  }\n/gm, '')
  .replace(/^  build\(\) \{[\s\S]*?^  }\n/gm, '')
  .replace('@Component\nexport struct TripExample', 'export class TripExample')
  .replaceAll('@State ', '').replace('enum ExampleStep', 'export enum ExampleStep');
const code = ts.transpileModule(model, {
  reportDiagnostics: true,
  compilerOptions: {target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS}
});
assert.deepEqual(code.diagnostics.map(d => d.messageText), []);
const api = {};
class Scroller {
  scrollTo(pos) { assert.deepEqual(pos, {xOffset: 0, yOffset: 0}); }
}
Function('exports', 'require', 'Scroller', code.outputText)(api, id => {
  assert.equal(id, './TripUI');
  return {};
}, Scroller);
const {TripExample, ExampleStep} = api;

for (const car of [false, true]) {
  const stops = car ? ['办事点附近停车场', '站旁停车场'] : ['健身站西口', '回家站北口'];
  const totals = car ? [[46, 200], [33, 600]] : [[49, 520], [45, 680]];
  const delta = car ? [13, 400] : [4, 160];
  for (const start of [0, 1]) {
    const example = new TripExample();
    assert.equal(example.step, ExampleStep.Park);
    example.changeVehicle(car);
    assert.equal(example.heading(), example.story().question);
    assert.deepEqual(example.story().stops.map(o => o.name), stops);
    assert.deepEqual(example.story().stops.map(o => [o.minutes, o.walk]), totals);
    example.choose(start);
    assert.equal(example.step, ExampleStep.Compare);
    assert.equal(example.chosen, start);
    for (const index of [start, 1 - start]) {
      const other = 1 - index;
      example.choose(index);
      assert.equal(example.chosen, index);
      assert.equal(example.totals(index), '往返' + totals[index][0] + '分钟 · 步行' + totals[index][1] + '米');
      assert.equal(example.difference(), '往返' + (index ? '快 ' : '多花 ') + delta[0] +
        ' 分钟，' + (index ? '多走 ' : '少走 ') + delta[1] + ' 米。');
      example.moveTo(ExampleStep.Return);
      example.answer(other);
      assert.equal(example.step, ExampleStep.Return);
      assert.equal(example.wrong, true);
      assert.equal(example.stop(example.chosen).name, stops[index]);
      example.answer(index);
      assert.equal(example.step, ExampleStep.Home);
      assert.equal(example.wrong, false);
      const destination = example.stop(example.chosen);
      assert.match(destination.returnRoute, /取回.*回家/);
      assert.ok(destination.returnRoute.includes(car ? stops[index] : stops[index].slice(0, 3)));
      assert.ok(destination.pickup.includes(car ? stops[index] : stops[index].slice(-2)));
      example.choose(other);
      assert.equal(example.step, ExampleStep.Compare);
      assert.equal(example.chosen, other);
    }
    example.moveTo(ExampleStep.Return);
    example.answer(1 - example.chosen);
    example.changeVehicle(!car);
    assert.equal(example.step, ExampleStep.Park);
    assert.equal(example.heading(), example.story().question);
    assert.equal(example.wrong, false);
    assert.equal(example.chosen, 0);
    assert.notEqual(example.stop(0).name, stops[0]);
  }
}
console.log('PASS two offline examples: original and changed parking choices, totals, return, wrong-stop retry, new vehicle and restart');
