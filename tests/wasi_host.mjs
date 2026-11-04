// Runs a WASI preview 1 module on Node's built-in `node:wasi`, with
// wasmtime-style flags, so the WASI tests (and anyone without wasmtime)
// can run Fola modules:
//
//   node tests/wasi_host.mjs [--dir HOST[::GUEST]]... [--env NAME=VALUE]... MODULE.wasm [ARGS...]
//
// `--dir` grants a host directory, visible to the module as GUEST (default:
// HOST as given). The module's exit code becomes this process's.
import { WASI } from 'node:wasi';
import { readFileSync } from 'node:fs';
import { basename } from 'node:path';

const argv = process.argv.slice(2);
const preopens = {};
const env = {};
while (argv.length > 0 && argv[0].startsWith('--')) {
  const flag = argv.shift();
  const value = argv.shift();
  if (value === undefined) usage(`${flag} needs a value`);
  if (flag === '--dir') {
    const [host, guest] = value.split('::');
    preopens[guest ?? host] = host;
  } else if (flag === '--env') {
    const eq = value.indexOf('=');
    if (eq < 1) usage(`--env wants NAME=VALUE, got '${value}'`);
    env[value.slice(0, eq)] = value.slice(eq + 1);
  } else {
    usage(`unknown flag ${flag}`);
  }
}
const [modulePath, ...args] = argv;
if (!modulePath) usage('missing MODULE.wasm');

const wasi = new WASI({ version: 'preview1', args: [basename(modulePath), ...args], env, preopens, returnOnExit: true });
const module = await WebAssembly.compile(readFileSync(modulePath));
const instance = await WebAssembly.instantiate(module, wasi.getImportObject());
process.exitCode = wasi.start(instance);

function usage(message) {
  console.error(`wasi_host: ${message}\nusage: node wasi_host.mjs [--dir HOST[::GUEST]]... [--env NAME=VALUE]... MODULE.wasm [ARGS...]`);
  process.exit(2);
}
