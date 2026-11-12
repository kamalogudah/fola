// Fola's browser loader: runs `fola-web.wasm`, and modules `fola build
// --target web` makes from it, in a web page (or in Node, which has the
// same WebAssembly API).
//
//   import { run } from './fola.mjs';
//   await run('app.wasm', { stdout: (text) => output.append(text) });
//   await run('fola-web.wasm', { code: 'puts JS.document.title' });
//
// It supplies the two import namespaces the runtime needs:
//
//   * `wasi_snapshot_preview1`: a small WASI preview 1 host. Arguments,
//     environment, clocks, randomness, and stdout and stderr to callbacks
//     (stdin is empty). There is no filesystem: no directory is
//     preopened, so opening a file fails with ENOENT.
//   * `fola_js`: the JavaScript bridge behind Fola's `JS` module (see
//     src/vm/js.zig). JavaScript values stay here, in a handle table; the
//     module only ever holds their integer handles.
//
// The instance outlives the program: once the script finishes, the event
// listeners and timers it registered keep calling into it.

const encoder = new TextEncoder();

/// Thrown by `proc_exit` to stop the module; `run` turns it into an exit code.
export class ExitStatus extends Error {
  constructor(code) {
    super(`exit(${code})`);
    this.name = 'ExitStatus';
    this.code = code;
  }
}

// Thrown through JavaScript frames when a Fola callback raised while Fola
// code further up the stack is waiting: the module re-raises its own error
// once the exception reaches the bridge call it made.
const UNWIND = Object.freeze(new Error('Fola exception unwinding through JavaScript'));

const isNode = typeof process !== 'undefined' && !!process.versions?.node;

/// Compile a Fola module from a URL or path, a `Response`, bytes, or an
/// already compiled `WebAssembly.Module`.
export async function compile(source) {
  if (source instanceof WebAssembly.Module) return source;
  if (source instanceof ArrayBuffer || ArrayBuffer.isView(source)) return WebAssembly.compile(source);
  if (typeof Response !== 'undefined' && source instanceof Response) {
    if (!source.ok) throw new Error(`can't load ${source.url}: HTTP ${source.status}`);
    // compileStreaming insists on `application/wasm`; fall back for servers
    // that don't send it.
    if (WebAssembly.compileStreaming && source.headers.get('content-type')?.startsWith('application/wasm')) {
      return WebAssembly.compileStreaming(source);
    }
    return WebAssembly.compile(await source.arrayBuffer());
  }
  const url = source instanceof URL ? source : String(source);
  if (isNode && !/^https?:/.test(String(url))) {
    const { readFile } = await import('node:fs/promises');
    return WebAssembly.compile(await readFile(url));
  }
  return compile(await fetch(url));
}

/// Run a Fola module to completion and resolve with `{ exitCode, instance }`.
///
/// Options:
///   code      Fola source to run (`fola-web.wasm -e CODE`). Leave it out
///             for a module `fola build` made, which carries its program.
///   args      Arguments; the script sees them as ARGV.
///   env       Environment variables, as an object.
///   stdout    Called with each piece of text the script writes to stdout
///             (default: lines to console.log).
///   stderr    The same for stderr (default: lines to console.error).
///   name      argv[0] (default: "fola").
export async function run(source, options = {}) {
  const module = await compile(source);
  const args = [options.name ?? 'fola'];
  if (options.code !== undefined) args.push('-e', String(options.code));
  args.push(...(options.args ?? []).map(String));
  const env = Object.entries(options.env ?? {}).map(([k, v]) => `${k}=${v}`);

  const state = { memory: null, exports: null };
  const out = [null, sink(options.stdout, console.log), sink(options.stderr, console.error)];
  const wasi = wasiImports(state, { args, env, out });
  const bridge = bridgeImports(state, out);
  const imports = { wasi_snapshot_preview1: wasi, fola_js: bridge };
  // Anything the module imports that isn't provided fails with ENOSYS
  // rather than at instantiation.
  for (const { module: ns, name, kind } of WebAssembly.Module.imports(module)) {
    imports[ns] ??= {};
    if (kind === 'function' && !(name in imports[ns])) imports[ns][name] = () => ERRNO.NOSYS;
  }
  const instance = await WebAssembly.instantiate(module, imports);
  state.memory = instance.exports.memory;
  state.exports = instance.exports;

  let exitCode = 0;
  try {
    instance.exports._start();
  } catch (e) {
    if (e instanceof ExitStatus) exitCode = e.code;
    else {
      out[2].write(`fola: the module crashed: ${e?.message ?? e}\n`);
      exitCode = 134;
    }
  }
  out[1].flush();
  out[2].flush();
  return { exitCode, instance };
}

// A stream's text, decoded as it arrives (a UTF-8 sequence may span two
// writes). With no callback, whole lines go to `fallback`.
function sink(callback, fallback) {
  const decoder = new TextDecoder();
  let pending = '';
  const emit = callback ?? ((text) => {
    pending += text;
    let nl;
    while ((nl = pending.indexOf('\n')) >= 0) {
      fallback(pending.slice(0, nl));
      pending = pending.slice(nl + 1);
    }
  });
  return {
    bytes(chunk) {
      const text = decoder.decode(chunk, { stream: true });
      if (text) emit(text);
    },
    write(text) {
      emit(text);
    },
    flush() {
      const text = decoder.decode();
      if (text) emit(text);
      if (!callback && pending) {
        fallback(pending);
        pending = '';
      }
    },
  };
}

const ERRNO = { SUCCESS: 0, BADF: 8, INVAL: 28, NOENT: 44, NOSYS: 52, SPIPE: 70 };

function wasiImports(state, { args, env, out }) {
  const view = () => new DataView(state.memory.buffer);
  const bytes = () => new Uint8Array(state.memory.buffer);

  const strings = (list) => list.map((s) => encoder.encode(`${s}\0`));
  const sizes = (list) => (countPtr, sizePtr) => {
    const encoded = strings(list);
    view().setUint32(countPtr, encoded.length, true);
    view().setUint32(sizePtr, encoded.reduce((n, s) => n + s.length, 0), true);
    return ERRNO.SUCCESS;
  };
  const fill = (list) => (ptrs, buf) => {
    for (const s of strings(list)) {
      view().setUint32(ptrs, buf, true);
      bytes().set(s, buf);
      ptrs += 4;
      buf += s.length;
    }
    return ERRNO.SUCCESS;
  };
  const iovecs = (iovs, count) => {
    const list = [];
    for (let i = 0; i < count; i++) {
      list.push([view().getUint32(iovs + i * 8, true), view().getUint32(iovs + i * 8 + 4, true)]);
    }
    return list;
  };
  const now = (clock) => {
    if (clock === 0) {
      // Realtime: milliseconds since the epoch, refined by the
      // high-resolution clock where there is one.
      const t = performance.timeOrigin + performance.now();
      return BigInt(Math.floor(t)) * 1000000n + BigInt(Math.floor((t % 1) * 1e6));
    }
    return BigInt(Math.floor(performance.now() * 1e6));
  };
  const stdio = (fd) => fd >= 0 && fd <= 2;
  const badf = () => ERRNO.BADF;

  return {
    args_sizes_get: sizes(args),
    args_get: fill(args),
    environ_sizes_get: sizes(env),
    environ_get: fill(env),
    clock_res_get(_clock, ptr) {
      view().setBigUint64(ptr, 1000n, true);
      return ERRNO.SUCCESS;
    },
    clock_time_get(clock, _precision, ptr) {
      if (clock > 3) return ERRNO.INVAL;
      view().setBigUint64(ptr, now(clock), true);
      return ERRNO.SUCCESS;
    },
    fd_write(fd, iovs, count, writtenPtr) {
      if (fd !== 1 && fd !== 2) return ERRNO.BADF;
      let written = 0;
      for (const [ptr, len] of iovecs(iovs, count)) {
        // Copy: the decoder may hold on to a partial character.
        out[fd].bytes(bytes().slice(ptr, ptr + len));
        written += len;
      }
      view().setUint32(writtenPtr, written, true);
      return ERRNO.SUCCESS;
    },
    fd_read(fd, _iovs, _count, readPtr) {
      // Stdin is at its end from the start.
      if (fd !== 0) return ERRNO.BADF;
      view().setUint32(readPtr, 0, true);
      return ERRNO.SUCCESS;
    },
    fd_close: (fd) => (stdio(fd) ? ERRNO.SUCCESS : ERRNO.BADF),
    fd_fdstat_get(fd, ptr) {
      if (!stdio(fd)) return ERRNO.BADF;
      const v = view();
      v.setUint8(ptr, 2); // character device
      v.setUint16(ptr + 2, 0, true);
      v.setBigUint64(ptr + 8, 0xffffffffffffffffn, true);
      v.setBigUint64(ptr + 16, 0xffffffffffffffffn, true);
      return ERRNO.SUCCESS;
    },
    fd_filestat_get(fd, ptr) {
      if (!stdio(fd)) return ERRNO.BADF;
      bytes().fill(0, ptr, ptr + 64);
      view().setUint8(ptr + 16, 2);
      view().setBigUint64(ptr + 24, 1n, true);
      return ERRNO.SUCCESS;
    },
    fd_seek: (fd) => (stdio(fd) ? ERRNO.SPIPE : ERRNO.BADF),
    fd_sync: badf,
    fd_pread: badf,
    fd_pwrite: badf,
    fd_readdir: badf,
    fd_filestat_set_size: badf,
    fd_filestat_set_times: badf,
    // No preopens: the enumeration starting at fd 3 ends at once.
    fd_prestat_get: badf,
    fd_prestat_dir_name: badf,
    path_open: () => ERRNO.NOENT,
    path_create_directory: () => ERRNO.NOENT,
    path_filestat_get: () => ERRNO.NOENT,
    path_filestat_set_times: () => ERRNO.NOENT,
    path_link: () => ERRNO.NOENT,
    path_readlink: () => ERRNO.NOENT,
    path_remove_directory: () => ERRNO.NOENT,
    path_rename: () => ERRNO.NOENT,
    path_symlink: () => ERRNO.NOENT,
    path_unlink_file: () => ERRNO.NOENT,
    poll_oneoff(inPtr, outPtr, count, eventsPtr) {
      // Only clock subscriptions (`sleep`) can be waited on. A page can't
      // block, so this spins; keep sleeps short in the browser.
      const v = view();
      let deadline = Infinity;
      let events = 0;
      for (let i = 0; i < count; i++) {
        const sub = inPtr + i * 48;
        const userdata = v.getBigUint64(sub, true);
        const tag = v.getUint8(sub + 8);
        const ev = outPtr + events * 32;
        v.setBigUint64(ev, userdata, true);
        v.setUint8(ev + 10, tag);
        if (tag === 0) {
          const clock = v.getUint32(sub + 16, true);
          const timeout = v.getBigUint64(sub + 24, true);
          const absolute = (v.getUint16(sub + 40, true) & 1) !== 0;
          const end = absolute ? timeout : now(clock) + timeout;
          deadline = Math.min(deadline, performance.now() + Number(end - now(clock)) / 1e6);
          v.setUint16(ev + 8, ERRNO.SUCCESS, true);
        } else {
          v.setUint16(ev + 8, ERRNO.BADF, true);
          deadline = performance.now();
        }
        events++;
      }
      while (performance.now() < deadline);
      view().setUint32(eventsPtr, events, true);
      return ERRNO.SUCCESS;
    },
    proc_exit(code) {
      throw new ExitStatus(code);
    },
    random_get(ptr, len) {
      for (let off = 0; off < len; off += 65536) {
        crypto.getRandomValues(bytes().subarray(ptr + off, ptr + Math.min(len, off + 65536)));
      }
      return ERRNO.SUCCESS;
    },
    sched_yield: () => ERRNO.SUCCESS,
  };
}

// The `fola_js` namespace (src/vm/js.zig declares the other side).
function bridgeImports(state, out) {
  // Handles 0-4 are fixed; `put` returns them for these values, so the
  // module can recognize booleans by handle.
  const FIXED = [undefined, null, true, false, globalThis];
  const FREE = Symbol('free');
  const table = [...FIXED];
  const free = [];
  let exception;
  let encoded = new Uint8Array();

  const put = (v) => {
    const fixed = FIXED.indexOf(v);
    if (fixed >= 0) return fixed;
    const h = free.length ? free.pop() : table.length;
    table[h] = v;
    return h;
  };
  const release = (h) => {
    if (h >= FIXED.length && table[h] !== FREE) {
      table[h] = FREE;
      free.push(h);
    }
  };
  const take = (h) => {
    const v = table[h];
    release(h);
    return v;
  };
  const text = (ptr, len) => new TextDecoder().decode(new Uint8Array(state.memory.buffer, ptr, len));
  // Run `f`, which returns a handle; a JavaScript exception becomes -1 (the
  // module then asks for it), a Fola one passing through becomes -2.
  const guard = (f) => {
    try {
      return f();
    } catch (e) {
      if (e === UNWIND) return -2;
      exception = e;
      return -1;
    }
  };

  const callback = (id) =>
    function (...args) {
      const list = put(args);
      let result;
      try {
        result = state.exports.fola_js_callback(id, list);
      } catch (e) {
        if (!(e instanceof ExitStatus)) throw e;
        // `exit` in a listener ends the program's output, not the page.
        out[1].flush();
        out[2].flush();
        return undefined;
      } finally {
        release(list);
      }
      if (result === -2) throw UNWIND;
      return result === -1 ? undefined : take(result);
    };

  return {
    eval: (ptr, len) => guard(() => put((0, eval)(text(ptr, len)))),
    string: (ptr, len) => put(text(ptr, len)),
    number: (x) => put(x),
    array_new: () => put([]),
    array_push: (a, v) => void table[a].push(table[v]),
    array_length: (a) => table[a].length,
    array_get: (a, i) => guard(() => put(table[a][i])),
    object_new: () => put({}),
    get: (o, k) => guard(() => put(table[o][table[k]])),
    set: (o, k, v) =>
      guard(() => {
        table[o][table[k]] = table[v];
        return 0;
      }),
    call: (f, self, args) => guard(() => put(Reflect.apply(table[f], table[self], table[args]))),
    method: (o, k, args) =>
      guard(() => {
        const object = table[o];
        const fn = object[table[k]];
        if (typeof fn !== 'function') throw new TypeError(`${String(table[k])} is not a function`);
        return put(Reflect.apply(fn, object, table[args]));
      }),
    construct: (c, args) => guard(() => put(Reflect.construct(table[c], table[args]))),
    function: (id) => put(callback(id)),
    kind(h) {
      const v = table[h];
      if (v === undefined) return 0;
      if (v === null) return 1;
      switch (typeof v) {
        case 'boolean':
          return 2;
        case 'number':
          return 3;
        case 'string':
          return 4;
        default:
          return 5;
      }
    },
    type_of: (h) => put(typeof table[h]),
    to_number(h) {
      try {
        return Number(table[h]);
      } catch {
        return NaN;
      }
    },
    to_string: (h) => guard(() => put(String(table[h]))),
    describe: (h) => put(describe(table[h])),
    string_length(h) {
      encoded = encoder.encode(String(table[h]));
      return encoded.length;
    },
    string_copy(ptr) {
      new Uint8Array(state.memory.buffer).set(encoded, ptr);
    },
    strict_equal: (a, b) => (table[a] === table[b] ? 1 : 0),
    instance_of: (h, c) => guard(() => (table[h] instanceof table[c] ? 1 : 0)),
    to_array: (h) => guard(() => put(Array.from(table[h]))),
    take_exception() {
      const e = exception;
      exception = undefined;
      return put(e);
    },
    release,
  };
}

/// A short description of a JavaScript value, for Fola's `inspect`.
function describe(v) {
  switch (typeof v) {
    case 'function':
      return `function ${v.name || '(anonymous)'}`;
    case 'symbol':
      return v.toString();
    case 'bigint':
      return `${v}n`;
    case 'undefined':
      return 'undefined';
  }
  if (v === null) return 'null';
  if (typeof Element !== 'undefined' && v instanceof Element) {
    const id = v.id ? `#${v.id}` : '';
    const classes = [...v.classList].map((c) => `.${c}`).join('');
    return `<${v.tagName.toLowerCase()}${id}${classes}>`;
  }
  if (v === globalThis) return '[global]';
  try {
    const json = JSON.stringify(v);
    if (json !== undefined && json.length <= 120 && (Array.isArray(v) || typeof v !== 'object' || Object.getPrototypeOf(v) === Object.prototype)) return json;
  } catch {
    // Cyclic or otherwise unserializable: fall through.
  }
  return Object.prototype.toString.call(v);
}
