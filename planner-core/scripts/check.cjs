const path = require('node:path');
const { spawnSync } = require('node:child_process');
const root = path.resolve(__dirname, '..');
// Use an existing local compiler with TYPESCRIPT_PATH, or npm install the pinned dev dependency.
const typescript = process.env.TYPESCRIPT_PATH || require.resolve('typescript');
const tsc = path.join(path.dirname(typescript), 'tsc.js');
function run(args) {
  const result = spawnSync(process.execPath, args, { cwd: root, stdio: 'inherit' });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status || 1);
}
run([tsc, '-p', 'tsconfig.json']);
if (!process.argv.includes('--build-only')) {
  run(['--test', 'tests/normal-flow.cjs', 'tests/huawei-flow.cjs', 'tests/two-vehicle-order.cjs',
    'tests/integrity.cjs','tests/round-trip-choices.cjs','tests/saved-comparison.cjs','tests/driving-reference.cjs',
    'tests/decision-choices.cjs','tests/early-comparison.cjs','tests/search-efficiency.cjs',
    'tests/station-batch.cjs','tests/return-priority.cjs']);
}
