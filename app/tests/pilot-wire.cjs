// node app/tests/pilot-wire.cjs  (DevEco TypeScript, Python 3 + server/requirements.txt)
// Real ArkTS store/uploader and Flask receiver. NetworkKit is confined to one local HTTP socket.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const http = require('node:http');
const { randomUUID, randomBytes } = require('node:crypto');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { createInterface } = require('node:readline');
const ts = require(process.env.TYPESCRIPT_PATH ||
  require.resolve('typescript', { paths: [require('node:path').resolve(__dirname, '../../planner-core')] }));
const root = path.resolve(__dirname, '../..');
const source = path.join(root, 'app/entry/src/main/ets');
const fakeUrl = 'https://pilot.invalid/v1/metrics';
const token = randomBytes(32).toString('hex');

// Ephemeral port selected by the OS. Closing stdin also stops the child if the runner exits.
async function withReceiver(run) {
  const temp = path.join(root, '.local/v115/receiver');
  fs.mkdirSync(temp, { recursive: true });
  assert.equal(fs.realpathSync.native(temp).toLowerCase(), temp.toLowerCase());
  const dir = fs.mkdtempSync(path.join(temp, 'wire-'));
  const env = { ...process.env, TWV_METRICS_TOKEN: token, TWV_METRICS_DB: path.join(dir, 'reports.sqlite'),
    TWV_METRICS_TRACKING: path.join(root, 'releases/pilot/spec/tracking.json') };
  const child = spawn(process.env.PYTHON || 'python', ['-B', '-u', '-c', [
    'import sys, threading',
    'from werkzeug.serving import make_server',
    'from receiver import create_app, NoAccessLog, Store, configured_db',
    'with make_server("127.0.0.1", 0, create_app(), request_handler=NoAccessLog) as server:',
    '    threading.Thread(target=server.serve_forever,daemon=True).start()',
    '    print(server.server_port)',
    '    sys.stdin.read()',
    '    server.shutdown()',
    '    Store(configured_db()).export(sys.stdout, "json")'
  ].join('\n')], { env, cwd: path.join(root, 'server'), windowsHide: true, stdio: ['pipe', 'pipe', 'inherit'] });
  const exit = once(child, 'close');
  const output = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  let result, rows = '';
  try {
    const port = Number((await output.next()).value);
    assert(Number.isInteger(port) && port > 0 && port <= 65535, 'receiver failed to bind');
    result = await run(port);
  } finally {
    child.stdin.end();
    for await (const line of output) rows += line;
    assert.equal((await exit)[0], 0);
  }
  assert.deepEqual(JSON.parse(rows), result);
}

// No proxy, DNS, redirects, or connection to the URL supplied by the app.
function post(port, body, headers) {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, path: '/v1/metrics', method: 'POST',
      headers, agent: false, timeout: 5000 }, res => {
      let result = '';
      res.setEncoding('utf8');
      res.on('data', chunk => { result += chunk; });
      res.on('error', reject);
      res.on('end', () => resolve({ responseCode: res.statusCode, result }));
    });
    req.on('timeout', () => req.destroy(new Error('loopback timeout')));
    req.on('error', reject);
    req.end(body);
  });
}

function arkModules(httpMock, privacy, deviceInfo) {
  const data = new Map();
  const modules = new Map([
    ['BuildProfile', { DEBUG: true, VERSION_CODE: 1000016, VERSION_NAME: '1.0.16' }],
    ['@kit.ArkData', { preferences: { getPreferences: async () => ({
      get: async (key, fallback) => data.get(key) ?? fallback,
      put: async (key, value) => data.set(key, value), flush: async () => {}
    }) } }],
    ['@kit.ArkTS', { util: { generateRandomUUID: randomUUID } }],
    ['@kit.BasicServicesKit', { deviceInfo }], ['@kit.NetworkKit', { http: httpMock }],
    ['config/AppContext', { appContext: { get: () => ({}) } }], ['application/PrivacyGate', privacy]
  ]);
  function load(id) {
    if (modules.has(id)) return modules.get(id);
    assert(['config/PilotConfig', 'application/PilotStore', 'application/PilotUpload',
      'application/PilotCatalog'].includes(id), 'unexpected app import');
    const code = fs.readFileSync(path.join(source, id + '.ets'), 'utf8');
    const js = ts.transpileModule(code, { compilerOptions: {
      target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
    }}).outputText;
    const exports = {};
    modules.set(id, exports);
    const local = name => load(name.startsWith('.') ? path.posix.join(path.posix.dirname(id), name) : name);
    new Function('require', 'exports', js)(local, exports);
    return exports;
  }
  return load;
}

async function exercise(port) {
  const sent = [], status = [];
  let consent = 'accepted', epoch = 0, hook, wireError, clients = 0;
  const privacy = { privacyChoice: async () => consent, privacyEpoch: () => epoch };
  const device = { sdkApiVersion: 26 };
  const network = { RequestMethod: { POST: 'POST' }, HttpDataType: { STRING: 'string' }, createHttp() {
    clients++;
    let destroyed = false;
    return {
      destroy() { if (!destroyed) clients--; destroyed = true; },
      async request(url, opts) {
        let response;
        try {
          assert(url === fakeUrl && opts.method === 'POST' && !destroyed);
          assert.equal(opts.maxRedirects, 0);
          assert.equal(opts.usingCache, false);
          assert.deepEqual(Object.keys(opts.header).sort(), ['Authorization', 'Content-Type']);
          assert(opts.header.Authorization === 'Bearer ' + token, 'wrong test credential');
          assert.equal(opts.header['Content-Type'], 'application/json');
          const body = JSON.parse(opts.extraData);
          assert.deepEqual(Object.keys(body).sort(), ['buildCode', 'counts', 'day', 'reportId', 'revision', 'schema']);
          for (const c of body.counts) assert.deepEqual(Object.keys(c).sort(), ['bucket', 'count', 'name']);
          sent.push(body);
          response = await post(port, opts.extraData, opts.header);
          assert.equal(response.responseCode, 200);
          status.push(JSON.parse(response.result).status);
        } catch (error) {
          // PilotUpload deliberately swallows transport faults. Keep assertion failures observable.
          wireError = error;
          throw error;
        }
        const action = hook;
        hook = undefined;
        return action ? action(response) : response;
      }
    };
  }};
  const load = arkModules(network, privacy, device);
  const config = load('config/PilotConfig');
  const { PilotStore, page, increase, localDate, snapshot } = load('application/PilotStore');
  const { PilotUpload, canUpload } = load('application/PilotUpload');
  const store = new PilotStore(), uploader = new PilotUpload(store);
  const day = localDate();
  const add = () => store.record(s => {
    const r = page(s, day);
    increase(r, 'app_open', 'cold');
    increase(r, 'app_open', 'a free-form place');
    increase(r, 'unknown', 'all');
    increase(r, 'app_open', 'cold', 1.5);
    increase(r, 'app_open', 'cold', true);
    r.notes = 'never transmit';
    r.counts[0].coordinates = 'never transmit';
  });
  const row = async () => (await store.inspect()).days.find(d=>d.uploadable);
  async function flush(n) {
    await uploader.flush();
    if (wireError) throw wireError;
    assert.equal(sent.length, n);
    assert.equal(clients, 0);
  }
  try {
    // No usable configuration in the checked-in source. The URL and token live in this process only.
    assert(config.PILOT_PERSONAL && !config.PILOT_ENDPOINT && !config.PILOT_TOKEN && !canUpload());
    await add();
    uploader.foreground();
    await flush(0);
    Object.assign(config, { PILOT_ENDPOINT: fakeUrl, PILOT_TOKEN: token, PILOT_UPLOAD_CONFIGURED: true });
    device.sdkApiVersion = 22;
    await flush(0);
    device.sdkApiVersion = 23;
    assert(canUpload());
    await flush(0); // A local-only day can never be sent by an upgraded client.
    await add();
    assert.equal((await store.inspect()).days.length,2);
    consent = 'declined';
    await flush(0);
    consent = 'accepted';
    uploader.stop();
    await flush(0);
    uploader.foreground();

    // A committed write with a lost response must retry the identical snapshot, then become quiet.
    hook = () => { throw new Error('simulated lost receipt'); };
    await flush(1);
    assert.equal((await row()).acknowledged, 0);
    assert.equal((await store.inspect()).failures, 1);
    const original = sent[0];
    assert.equal(original.schema, 'twv.report.v1');
    assert.equal(original.buildCode, 1000016);
    assert.equal(original.day, day);
    assert.match(original.reportId, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
    assert.deepEqual(original.counts, [{ name: 'app_open', bucket: 'cold', count: 1 }]);
    await flush(2);
    assert.deepEqual(sent[1], original);
    assert.equal((await row()).acknowledged, 1);
    await flush(2);

    // A new count arriving during upload must survive the preceding revision's receipt.
    await add();
    hook = async response => { await add(); return response; };
    await flush(3);
    assert.equal((await row()).acknowledged, 2);
    assert.equal((await row()).revision, 3);
    await flush(4);
    assert.deepEqual(sent[3], { ...original, revision: 3, counts: [{ ...original.counts[0], count: 3 }] });
    assert.deepEqual(status, ['created', 'duplicate', 'updated', 'updated']);

    // Both client and receiver reject ill-typed or non-allowlisted fields. No foreign fields in export.
    const send = report => post(port, JSON.stringify(report),
      { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' });
    for (const change of [{ reportId: 'my-device' }, { reportId: [original.reportId] },
      { revision: true }, { day: 'not-a-date' }, { day: [day] },
      { buildCode: '1000016' }, { buildCode: 2147483648 }, { counts: [{ ...original.counts[0], count: '1' }] },
      { counts: [{ ...original.counts[0], bucket: 'private' }] }, { counts: [...original.counts, ...original.counts] }]) {
      const bad = { ...original, ...change };
      assert.equal(snapshot({ ...bad, acknowledged: 0, uploadable: true }), undefined);
      assert.equal((await send(bad)).responseCode, 400);
    }
    assert.equal((await send({ ...original, location: 'forbidden' })).responseCode, 400);
    assert.equal((await send({ ...sent[3], counts: original.counts })).responseCode, 409);
    assert.equal(JSON.parse((await send(original)).result).status, 'stale');

    // Revoke after the receiver commits. Ignore the late receipt and never initiate a new request.
    await add();
    hook = response => { consent = 'declined'; epoch++; return response; };
    await flush(5);
    assert.equal((await row()).acknowledged, 3);
    await flush(5);
    uploader.stop();
    await store.reset(false);
    consent = 'accepted';
    epoch++;
    uploader.foreground();
    await add();
    await flush(5);
    assert.deepEqual((await store.inspect()).days, []);
    assert.equal((await store.inspect()).enabled, false);

    // Re-enabling starts with a fresh ID. Old in-memory work cannot revive a cleared day.
    const prior = store.generation();
    await store.reset(true);
    await store.record(s => increase(page(s, day), 'app_open', 'cold'), prior);
    assert.deepEqual((await store.inspect()).days, []);
    await add();
    assert.notEqual((await row()).reportId, original.reportId);
    uploader.stop();
    await flush(5);
    return [{ day, buildCode: 1000016, reportId: original.reportId, revision: 4,
      table: 'event_counts', name: 'app_open', bucket: 'cold', count: 4 }];
  } finally {
    uploader.stop();
  }
}

withReceiver(exercise).then(() => {
  console.log('PASS pilot-wire: loopback snapshots, retries, revision rules, allowlist, consent and export');
}).catch(error => {
  console.error(String(error.stack || error).replaceAll(token, '[redacted]'));
  process.exitCode = 1;
});
