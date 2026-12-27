// Verifies the native binding against the actual local SDK declaration files.
// This is TypeScript signature checking, not an ArkTS/HAP build or device test.
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_PATH || 'typescript');
const sdk = process.env.HUAWEI_SDK_DEFAULT;
if (!sdk) throw new Error('Set HUAWEI_SDK_DEFAULT to the local SDK default directory');
const root = path.resolve(__dirname, '..');
const source = path.join(root, 'harmony', 'HuaweiSdkGateway.ets');
const virtual = source + '.ts';
const options = { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS,
  strict: true, noEmit: true, skipLibCheck: true,
  baseUrl: sdk, paths: {
    '@kit.MapKit': ['hms/ets/kits/@kit.MapKit.d.ts'],
    '@kit.AbilityKit': ['openharmony/ets/kits/@kit.AbilityKit.d.ts'],
    '@hms.*': ['hms/ets/api/@hms.*.d.ts'],
    '@ohos.*': ['openharmony/ets/api/@ohos.*.d.ts']
  }
};
const host = ts.createCompilerHost(options);
const originalRead = host.readFile.bind(host), originalExists = host.fileExists.bind(host);
host.readFile = name => path.resolve(name) === virtual ? fs.readFileSync(source, 'utf8') : originalRead(name);
host.fileExists = name => path.resolve(name) === virtual || originalExists(name);
const program = ts.createProgram([virtual], options, host);
const errors = ts.getPreEmitDiagnostics(program);
if (errors.length) {
  process.stderr.write(ts.formatDiagnosticsWithColorAndContext(errors, {
    getCanonicalFileName: f => f, getCurrentDirectory: () => root, getNewLine: () => '\n'
  }));
  process.exit(1);
}
console.log('SDK 26 native binding signatures: PASS (not an ArkTS/HAP build)');
