// Browser runtime tests: the `JS` module, `fola build --target web`, and the
// web playground.
//
//   node tests/web_runtime.mjs FOLA FOLA_WEB_WASM PLAYGROUND_DIR
//
// The first part runs fola-web.wasm through web/fola.mjs in Node, which has
// the same WebAssembly API as a browser: conversions, calls both ways,
// exceptions, callbacks after the program ends. The second drives headless
// Chrome (or Chromium; $CHROME_BIN picks one) over the DevTools protocol:
// real DOM interop, a page `fola build --target web` made, and the
// playground. Without a browser, that part is skipped.
import { spawn, execFileSync } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdtempSync, readFileSync, writeFileSync, existsSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve, extname, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';

const [folaBin, webWasm, playgroundDir] = process.argv.slice(2).map((p) => resolve(p));
if (!folaBin || !webWasm || !playgroundDir) {
  console.error('usage: node tests/web_runtime.mjs FOLA FOLA_WEB_WASM PLAYGROUND_DIR');
  process.exit(2);
}
const repo = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const { run, compile } = await import(join(repo, 'web/fola.mjs'));

let passed = 0;
const failures = [];
async function test(name, body) {
  try {
    await body();
    passed++;
  } catch (e) {
    failures.push(name);
    console.error(`FAIL ${name}\n${e?.stack ?? e}\n`);
  }
}

// ---------------------------------------------------------------------------
// The runtime in Node
// ---------------------------------------------------------------------------

const runtime = await compile(webWasm);

async function fola(code, options = {}) {
  let stdout = '';
  let stderr = '';
  const result = await run(runtime, {
    code,
    ...options,
    stdout: (t) => (stdout += t),
    stderr: (t) => (stderr += t),
  });
  return {
    ...result,
    get stdout() {
      return stdout;
    },
    get stderr() {
      return stderr;
    },
  };
}

async function expectOutput(code, expected, options) {
  const r = await fola(code, options);
  assert.equal(r.stderr, '', `stderr for:\n${code}`);
  assert.equal(r.exitCode, 0);
  assert.equal(r.stdout, expected);
  return r;
}

await test('runs Fola code with ARGV and ENV', async () => {
  await expectOutput('puts ARGV.join(","); puts ENV["GREETING"]; puts JS.available?', 'a,b\nhi\ntrue\n', { args: ['a', 'b'], env: { GREETING: 'hi' } });
});

await test('exit status and errors', async () => {
  const r = await fola('puts "before"; exit 3');
  assert.equal(r.exitCode, 3);
  assert.equal(r.stdout, 'before\n');
  const e = await fola('raise ArgumentError, "bad"');
  assert.equal(e.exitCode, 1);
  assert.match(e.stderr, /bad/);
});

await test('primitives convert both ways', async () => {
  globalThis.__probe = (...args) => args.map((a) => (a === null ? 'null' : typeof a)).join(' ');
  await expectOutput(
    `g = JS.global
puts g.__probe(1, 2.5, "s", :sym, true, nil, [1], { a: 1 })
puts JS.eval("40 + 2") + 1
puts JS.eval("0.5").class.name, JS.eval("7").class.name, JS.eval("'x'").class.name
puts JS.eval("null").nil?, JS.eval("undefined").nil?, JS.eval("true") == true
puts JS.eval("2 ** 60").class.name`,
    'number number string string boolean null object object\n43\nFloat\nInteger\nString\ntrue\ntrue\ntrue\nFloat\n',
  );
  delete globalThis.__probe;
});

await test('arrays and hashes become JavaScript arrays and objects', async () => {
  // (JavaScript lists integer-like keys first.)
  await expectOutput(
    'puts JS.global[:JSON].stringify({ "name" => "fola", list: [1, [2, nil], { "deep" => true }], 3 => :x })',
    '{"3":"x","name":"fola","list":[1,[2,null],{"deep":true}]}\n',
  );
});

await test('properties, methods, constructors and indexing', async () => {
  await expectOutput(
    `o = JS.eval("({ n: 1, add(x, y) { return this.n + x + y }, nested: { list: [10, 20, 30] } })")
puts o.n
o.n = 5
puts o.add(1, 2)
puts o.call(:add, 10, 20)
puts o[:nested][:list][1]
o[:dynamic] = "set"
puts o.dynamic
puts o.nested.list.length
d = JS.global[:Date].new(86400000)
puts d.toISOString
puts d.getTime.class.name
puts JS.global[:Math].max(1, 9, 4)
m = JS.global[:Map].new
m.set("k", 42)
puts m.get("k")
puts m.size`,
    '1\n8\n35\n20\nset\n3\n1970-01-02T00:00:00.000Z\nInteger\n9\n42\n1\n',
  );
});

await test('to_s, inspect, typeof, to_a, each, equality and instanceof', async () => {
  await expectOutput(
    `a = JS.eval("[3, 'x', null]")
puts a.to_s
puts a.inspect
puts JS.global.inspect
puts JS.eval("(function named() {})").inspect
puts a.typeof, JS.eval("() => 1").typeof
list = a.to_a
puts list.length, list[2].nil?
a.each { |x| puts x }
puts a == a, a == JS.eval("[3]"), a == 3
puts a.instanceof?(JS.global[:Array]), a.instanceof?(JS.global[:Map])
puts JS.eval("'12.7'").to_f, JS.eval("({ valueOf() { return 9.9 } })").to_i
puts a
puts JS.undefined.typeof, JS.null.inspect`,
    "3,x,\n#<JS::Object [3,\"x\",null]>\n#<JS::Object [global]>\n#<JS::Object function named>\nobject\nfunction\n3\ntrue\n3\nx\n\ntrue\nfalse\nfalse\ntrue\nfalse\n12.7\n9\n3,x,\nundefined\n#<JS::Object null>\n",
  );
});

await test('blocks become JavaScript functions', async () => {
  await expectOutput(
    `doubled = JS.eval("[1, 2, 3]").map { |x| x * 2 }
puts doubled.join("-")
sorted = JS.eval("[3, 1, 2]").sort { |a, b| a - b }
puts sorted.join(",")
total = 0
JS.eval("[5, 6]").forEach { |x, i| total += x * (i + 1) }
puts total
f = JS.function { |a, b| [a, b, { "sum" => a + b }] }
puts JS.global[:JSON].stringify(f.apply(1, 2))
puts JS.eval("(f) => f(7)").apply(JS.function { |x| x * x })`,
    '2-4-6\n1,2,3\n17\n[1,2,{"sum":3}]\n49\n',
  );
});

await test('JavaScript exceptions are JS::Error', async () => {
  await expectOutput(
    `begin
  JS.eval("null.x")
rescue JS::Error => e
  puts e.class.name
  puts e.message
end
begin
  JS.global.notAFunction(1)
rescue NoMethodError => e
  puts e.message
end
begin
  JS.eval("throw new RangeError('out')")
rescue StandardError => e
  puts e.message
end
puts JS::Error.superclass.name`,
    "JS::Error\nTypeError: Cannot read properties of null (reading 'x')\nundefined method 'notAFunction' for a JS::Object (its 'notAFunction' property is not a function)\nRangeError: out\nStandardError\n",
  );
});

await test('a Fola exception unwinds through JavaScript frames', async () => {
  await expectOutput(
    `begin
  JS.eval("[1, 2, 3]").map { |x| raise ArgumentError, "no " + x.to_s if x == 2; x }
rescue ArgumentError => e
  puts "rescued " + e.message
end
caught = JS.eval("(f) => { try { f(); return 'no' } catch (e) { return 'js saw it' } }").apply(JS.function { raise "x" })
puts caught`,
    'rescued no 2\njs saw it\n',
  );
});

await test('callbacks keep working after the program ends', async () => {
  const r = await fola(`count = 0
JS.global.__tick = JS.function { |n| count += n; puts "tick " + count.to_s; count }
JS.global.__boom = JS.function { raise "late failure" }
puts "done"`);
  assert.equal(r.exitCode, 0);
  assert.equal(r.stdout, 'done\n');
  assert.equal(globalThis.__tick(2), 2);
  assert.equal(globalThis.__tick(3), 5);
  assert.equal(r.stdout, 'done\ntick 2\ntick 5\n');
  assert.equal(globalThis.__boom(), undefined);
  assert.match(r.stderr, /late failure/);
  // The instance still works after reporting that.
  assert.equal(globalThis.__tick(1), 6);
  delete globalThis.__tick;
  delete globalThis.__boom;
});

await test('JS values that have no Fola form are rejected cleanly', async () => {
  const r = await fola('JS.global.x = Object.new');
  assert.equal(r.exitCode, 1);
  assert.match(r.stderr, /can't convert Object into a JavaScript value/);
});

await test('the WASI runtime has no JavaScript imports', async () => {
  const wasi = join(dirname(webWasm), 'fola-wasi.wasm');
  if (!existsSync(wasi)) return;
  const imports = WebAssembly.Module.imports(await WebAssembly.compile(readFileSync(wasi)));
  assert.deepEqual([...new Set(imports.map((i) => i.module))], ['wasi_snapshot_preview1']);
});

// ---------------------------------------------------------------------------
// fola build --target web
// ---------------------------------------------------------------------------

const work = mkdtempSync(join(tmpdir(), 'fola-web-'));
process.on('exit', () => rmSync(work, { recursive: true, force: true }));
const env = { ...process.env, FOLA_WEB_RUNTIME: webWasm };

writeFileSync(
  join(work, 'app.fola'),
  `require 'js'
puts "args: " + ARGV.join(" ")
doc = JS.document
if doc
  heading = doc.createElement("h1")
  heading.id = "made-by-fola"
  heading.textContent = "Built with fola build"
  doc.getElementById("app").appendChild(heading)
  heading.addEventListener("click") { heading.textContent = "clicked"; puts "clicked" }
end
`,
);

await test('fola build --target web writes a module, the loader and a page', async () => {
  const out = execFileSync(folaBin, ['build', '--target', 'web', '-o', join(work, 'site/index.html'), join(work, 'app.fola')], { env, encoding: 'utf8' });
  assert.match(out, /Built .*index\.wasm/);
  for (const f of ['index.html', 'index.wasm', 'fola.mjs']) assert.ok(existsSync(join(work, 'site', f)), f);
  assert.equal(readFileSync(join(work, 'site/fola.mjs'), 'utf8'), readFileSync(join(repo, 'web/fola.mjs'), 'utf8'));
  // The bundled module runs on its own, outside a page too.
  let stdout = '';
  const r = await run(join(work, 'site/index.wasm'), { args: ['x', 'y'], stdout: (t) => (stdout += t) });
  assert.equal(r.exitCode, 0);
  assert.equal(stdout, 'args: x y\n');
  // A .wasm output gets the loader but no page.
  execFileSync(folaBin, ['build', '--target', 'wasm32-web', '-o', join(work, 'bare/app.wasm'), join(work, 'app.fola')], { env });
  assert.ok(existsSync(join(work, 'bare/fola.mjs')));
  assert.ok(!existsSync(join(work, 'bare/app.html')));
});

await test('fola build rejects unknown targets', async () => {
  assert.throws(() => execFileSync(folaBin, ['build', '--target', 'wasm64', join(work, 'app.fola')], { env, stdio: 'pipe' }), /unsupported target 'wasm64' \(supported: .*wasm32-wasi, web\)/);
});

// ---------------------------------------------------------------------------
// In a real browser
// ---------------------------------------------------------------------------

function findChrome() {
  const candidates = [
    process.env.CHROME_BIN,
    'google-chrome',
    'google-chrome-stable',
    'chromium',
    'chromium-browser',
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
  ].filter(Boolean);
  for (const c of candidates) {
    try {
      if (c.includes('/')) {
        if (statSync(c).isFile()) return c;
      } else {
        return execFileSync('which', [c], { encoding: 'utf8' }).trim();
      }
    } catch {
      // Not this one.
    }
  }
  return null;
}

const TYPES = { '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript', '.css': 'text/css', '.wasm': 'application/wasm' };

function serve(routes) {
  const server = createServer((req, res) => {
    const path = decodeURIComponent(new URL(req.url, 'http://x').pathname);
    for (const [prefix, dir] of Object.entries(routes)) {
      if (!path.startsWith(prefix)) continue;
      let file = join(dir, path.slice(prefix.length));
      if (!file.startsWith(dir)) break;
      if (existsSync(file) && statSync(file).isDirectory()) file = join(file, 'index.html');
      if (!existsSync(file)) break;
      res.writeHead(200, { 'content-type': TYPES[extname(file)] ?? 'application/octet-stream' });
      res.end(readFileSync(file));
      return;
    }
    res.writeHead(404).end('not found');
  });
  return new Promise((ok) => server.listen(0, '127.0.0.1', () => ok(server)));
}

class Browser {
  static async launch(bin) {
    const profile = mkdtempSync(join(tmpdir(), 'fola-chrome-'));
    const proc = spawn(bin, ['--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-gpu', '--no-sandbox', `--user-data-dir=${profile}`, '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
    const wsUrl = await new Promise((ok, fail) => {
      let err = '';
      const timer = setTimeout(() => fail(new Error(`Chrome didn't start:\n${err}`)), 20000);
      proc.stderr.on('data', (d) => {
        err += d;
        const m = err.match(/DevTools listening on (ws:\/\/\S+)/);
        if (m) {
          clearTimeout(timer);
          ok(m[1]);
        }
      });
      proc.on('exit', () => fail(new Error(`Chrome exited:\n${err}`)));
    });
    const b = new Browser(proc, profile, new WebSocket(wsUrl));
    await new Promise((ok, fail) => {
      b.ws.onopen = ok;
      b.ws.onerror = fail;
    });
    return b;
  }

  constructor(proc, profile, ws) {
    this.proc = proc;
    this.profile = profile;
    this.ws = ws;
    this.id = 0;
    this.pending = new Map();
    this.listeners = [];
    ws.onmessage = (event) => {
      const msg = JSON.parse(event.data);
      if (msg.id && this.pending.has(msg.id)) {
        const { ok, fail } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        msg.error ? fail(new Error(`${msg.error.message} ${msg.error.data ?? ''}`)) : ok(msg.result);
      } else if (msg.method) {
        for (const l of this.listeners) l(msg);
      }
    };
  }

  send(method, params = {}, sessionId) {
    const id = ++this.id;
    this.ws.send(JSON.stringify({ id, method, params, sessionId }));
    return new Promise((ok, fail) => this.pending.set(id, { ok, fail }));
  }

  async page(url) {
    const { targetId } = await this.send('Target.createTarget', { url: 'about:blank' });
    const { sessionId } = await this.send('Target.attachToTarget', { targetId, flatten: true });
    const page = new Page(this, sessionId);
    await page.send('Page.enable');
    await page.send('Runtime.enable');
    await page.goto(url);
    return page;
  }

  close() {
    this.ws.close();
    this.proc.kill();
    try {
      rmSync(this.profile, { recursive: true, force: true });
    } catch {
      // Chrome may still hold files; the OS cleans tmp.
    }
  }
}

class Page {
  constructor(browser, sessionId) {
    this.browser = browser;
    this.sessionId = sessionId;
    this.errors = [];
    browser.listeners.push((msg) => {
      if (msg.sessionId !== sessionId) return;
      if (msg.method === 'Runtime.exceptionThrown') this.errors.push(msg.params.exceptionDetails.exception?.description ?? msg.params.exceptionDetails.text);
    });
  }

  send(method, params) {
    return this.browser.send(method, params, this.sessionId);
  }

  async goto(url) {
    const loaded = new Promise((ok) => {
      const l = (msg) => {
        if (msg.sessionId === this.sessionId && msg.method === 'Page.loadEventFired') {
          this.browser.listeners.splice(this.browser.listeners.indexOf(l), 1);
          ok();
        }
      };
      this.browser.listeners.push(l);
    });
    await this.send('Page.navigate', { url });
    await loaded;
  }

  /// Evaluate `expression` (awaiting a promise) and return its JSON value.
  async eval(expression) {
    const r = await this.send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true });
    if (r.exceptionDetails) throw new Error(`in page: ${r.exceptionDetails.exception?.description ?? r.exceptionDetails.text}`);
    return r.result.value;
  }

  async waitFor(expression, timeout = 10000) {
    const end = Date.now() + timeout;
    while (Date.now() < end) {
      if (await this.eval(expression)) return;
      await new Promise((ok) => setTimeout(ok, 50));
    }
    throw new Error(`timed out waiting for ${expression}`);
  }
}

const chrome = findChrome();
if (!chrome) {
  console.log('SKIP: browser tests (no Chrome or Chromium; set $CHROME_BIN)');
} else {
  writeFileSync(
    join(work, 'interop.html'),
    `<!doctype html><meta charset="utf-8"><title>interop</title><div id="app"></div>
<script type="module">
import { run } from '/web/fola.mjs';
window.fola = async (code) => {
  let out = '', err = '';
  const r = await run('/bin/fola-web.wasm', { code, stdout: (t) => (out += t), stderr: (t) => (err += t) });
  return { exitCode: r.exitCode, get stdout() { return out; }, get stderr() { return err; } };
};
window.lastRun = null;
window.runFola = async (code) => { window.lastRun = await window.fola(code); return { exitCode: lastRun.exitCode, stdout: lastRun.stdout, stderr: lastRun.stderr }; };
window.ready = true;
</script>`,
  );
  const server = await serve({ '/web/': join(repo, 'web'), '/bin/': dirname(webWasm), '/work/': work, '/playground/': playgroundDir });
  const base = `http://127.0.0.1:${server.address().port}`;
  let browser;
  try {
    browser = await Browser.launch(chrome);

    const page = await browser.page(`${base}/work/interop.html`);
    await page.waitFor('window.ready === true');
    const runFola = async (code) => {
      const r = await page.eval(`runFola(${JSON.stringify(code)})`);
      return r;
    };

    await test('browser: Fola builds DOM nodes and reads them back', async () => {
      const r = await runFola(`require 'js'
doc = JS.document
app = doc.getElementById("app")
list = doc.createElement("ul")
list.className = "fruits"
["apple", "pear", "fig"].each do |name|
  item = doc.createElement("li")
  item.textContent = name
  item.dataset.name = name
  list.appendChild(item)
end
app.appendChild(list)
puts doc.querySelectorAll("li").length
puts doc.querySelector("li:last-child").textContent
puts list.inspect
puts doc.body.contains(list)
doc.title = "set from Fola"
puts JS.window.location.pathname`);
      assert.equal(r.stderr, '');
      assert.equal(r.stdout, '3\nfig\n#<JS::Object <ul.fruits>>\ntrue\n/work/interop.html\n');
      assert.equal(await page.eval('document.title'), 'set from Fola');
      assert.equal(await page.eval('[...document.querySelectorAll("#app li")].map(li => li.dataset.name).join()'), 'apple,pear,fig');
    });

    await test('browser: event listeners call Fola blocks after the program ends', async () => {
      const r = await runFola(`require 'js'
doc = JS.document
clicks = 0
button = doc.createElement("button")
button.id = "fola-button"
button.textContent = "0"
button.addEventListener("click") do |event|
  clicks += 1
  button.textContent = clicks.to_s
  puts event.type + " " + event.target.id + " " + clicks.to_s
end
doc.getElementById("app").appendChild(button)
puts "ready"`);
      assert.equal(r.stdout, 'ready\n');
      await page.eval('document.getElementById("fola-button").click(); document.getElementById("fola-button").click()');
      assert.equal(await page.eval('document.getElementById("fola-button").textContent'), '2');
      assert.equal(await page.eval('lastRun.stdout'), 'ready\nclick fola-button 1\nclick fola-button 2\n');
    });

    await test('browser: an exception in a listener is reported and the page carries on', async () => {
      await runFola(`require 'js'
b = JS.document.createElement("button")
b.id = "bad"
n = 0
b.addEventListener("click") { n += 1; raise "listener failed " + n.to_s if n == 1; puts "ok " + n.to_s }
JS.document.body.appendChild(b)`);
      await page.eval('document.getElementById("bad").click(); document.getElementById("bad").click()');
      assert.match(await page.eval('lastRun.stderr'), /listener failed 1/);
      assert.equal(await page.eval('lastRun.stdout'), 'ok 2\n');
    });

    await test('browser: timers and promises call back into Fola', async () => {
      await runFola(`require 'js'
JS.global.setTimeout(JS.function { puts "timeout fired" }, 10)
JS.global[:Promise].resolve(21).call(:then) { |v| puts "promise " + (v * 2).to_s }
puts "scheduled"`);
      await page.waitFor('lastRun.stdout.includes("timeout fired")');
      assert.equal(await page.eval('lastRun.stdout'), 'scheduled\npromise 42\ntimeout fired\n');
    });

    await test('browser: canvas drawing through the 2D context', async () => {
      const r = await runFola(`require 'js'
canvas = JS.document.createElement("canvas")
canvas.id = "c"
canvas.width = 20
canvas.height = 20
JS.document.body.appendChild(canvas)
ctx = canvas.getContext("2d")
ctx.fillStyle = "rgb(255, 0, 0)"
ctx.fillRect(0, 0, 10, 10)
pixel = ctx.getImageData(5, 5, 1, 1).data
puts pixel[0], pixel[1], pixel[3]`);
      assert.equal(r.stdout, '255\n0\n255\n');
    });

    await test('browser: a page from fola build --target web', async () => {
      const app = await browser.page(`${base}/work/site/index.html`);
      await app.waitFor('!!document.getElementById("made-by-fola")');
      assert.equal(await app.eval('document.getElementById("output").textContent'), 'args: \n');
      await app.eval('document.getElementById("made-by-fola").click()');
      assert.equal(await app.eval('document.getElementById("made-by-fola").textContent'), 'clicked');
      assert.equal(await app.eval('document.getElementById("output").textContent'), 'args: \nclicked\n');
      assert.deepEqual(app.errors, []);
    });

    // The playground.
    const pg = await browser.page(`${base}/playground/index.html`);
    await pg.waitFor('!!window.folaPlayground');
    await pg.eval('folaPlayground.ready.then(() => true)');
    await pg.waitFor('!document.getElementById("run").disabled');

    await test('playground: loads, with the editor and examples', async () => {
      assert.equal(await pg.eval('document.getElementById("run").textContent'), 'Run');
      assert.ok((await pg.eval('document.getElementById("examples").options.length')) > 5);
      assert.ok((await pg.eval('document.querySelectorAll("#lines div").length')) > 5);
      assert.match(await pg.eval('document.getElementById("highlight").innerHTML'), /tok-keyword/);
      const html = await pg.eval(`folaPlayground.highlight('def greet(name) # hi\\n  puts "a#b", :sym, @x, 42, Foo')`);
      for (const cls of ['def', 'comment', 'string', 'symbol', 'ivar', 'number', 'constant', 'keyword']) assert.match(html, new RegExp(`tok-${cls}`), cls);
      assert.match(html, /<span class="tok-string">"a#b"<\/span>/);
    });

    await test('playground: every example runs cleanly', async () => {
      const count = await pg.eval('folaPlayground.examples.length');
      for (let i = 0; i < count; i++) {
        const r = await pg.eval(`folaPlayground.run(folaPlayground.examples[${i}].code).then(({ exitCode, stdout, stderr }) => ({ exitCode, stdout, stderr }))`);
        const name = await pg.eval(`folaPlayground.examples[${i}].name`);
        assert.equal(r.stderr, '', name);
        assert.equal(r.exitCode, 0, name);
        assert.notEqual(r.stdout, '', name);
      }
    });

    await test('playground: output, status and the page area', async () => {
      await pg.eval(`folaPlayground.run(folaPlayground.examples.find(e => e.name.includes('counter')).code)`);
      assert.match(await pg.eval('document.getElementById("status").textContent'), /^Finished in \d+ ms$/);
      await pg.eval('document.querySelector("#app button").click(); document.querySelector("#app button").click()');
      assert.equal(await pg.eval('document.querySelector("#app h2").textContent'), 'Clicks: 2');
      assert.match(await pg.eval('document.getElementById("output").textContent'), /click number 2\n$/);

      // The todo example: submit the form.
      await pg.eval(`folaPlayground.run(folaPlayground.examples.find(e => e.name.includes('todo')).code)`);
      assert.equal(await pg.eval('document.querySelectorAll("#app li").length'), 2);
      await pg.eval(`(() => { const i = document.querySelector("#app input"); i.value = "Write tests"; document.querySelector("#app form").requestSubmit(); })()`);
      assert.equal(await pg.eval('document.querySelectorAll("#app li").length'), 3);
      await pg.eval('document.querySelector("#app li button").click()');
      assert.equal(await pg.eval('[...document.querySelectorAll("#app li")].map(li => li.firstChild.textContent.trim()).join("|")'), 'Call the DOM from Fola|Write tests');

      // Canvas: something was drawn.
      await pg.eval(`folaPlayground.run(folaPlayground.examples.find(e => e.name.includes('Canvas')).code)`);
      const painted = await pg.eval(`(() => { const c = document.querySelector("#app canvas"); const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data; let n = 0; for (let i = 3; i < d.length; i += 4) if (d[i]) n++; return n; })()`);
      assert.ok(painted > 500, `painted ${painted} pixels`);
    });

    await test('playground: errors go to stderr and a new run stops the last one', async () => {
      await pg.eval(`folaPlayground.run(folaPlayground.examples.find(e => e.name.includes('clock')).code)`);
      await pg.waitFor('/\\d/.test(document.querySelector("#app p").textContent)');
      const r = await pg.eval('folaPlayground.run("puts 1\\nraise \\"broken\\"").then(({ exitCode, stdout, stderr }) => ({ exitCode, stdout, stderr }))');
      assert.equal(r.exitCode, 1);
      assert.equal(r.stdout, '1\n');
      assert.match(r.stderr, /broken/);
      assert.match(await pg.eval('document.getElementById("status").textContent'), /^Exited with status 1/);
      assert.equal(await pg.eval('document.querySelector("#output .stderr").textContent.includes("broken")'), true);
      // The clock's page and interval are gone.
      assert.equal(await pg.eval('document.getElementById("app").childElementCount'), 0);
      const syntax = await pg.eval('folaPlayground.run("def (").then(({ exitCode, stderr }) => ({ exitCode, stderr }))');
      assert.notEqual(syntax.exitCode, 0);
      assert.match(syntax.stderr, /^-e:1:/);
    });

    await test('playground: the editor indents, runs on Ctrl+Enter and shares links', async () => {
      await pg.eval('folaPlayground.setSource(""); document.getElementById("source").focus()');
      await pg.send('Input.insertText', { text: 'def hi' });
      await pg.send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13 });
      await pg.send('Input.insertText', { text: 'puts "indented"' });
      await pg.send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13 });
      await pg.send('Input.insertText', { text: 'end' });
      await pg.send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13 });
      await pg.send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Tab', code: 'Tab', windowsVirtualKeyCode: 9 });
      const text = await pg.eval('document.getElementById("source").value');
      assert.equal(text, 'def hi\n  puts "indented"\n  end\n    ');
      await pg.eval('folaPlayground.setSource("puts 6 * 7")');
      await pg.send('Input.dispatchKeyEvent', { type: 'keyDown', key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13, modifiers: 2 });
      await pg.waitFor('document.getElementById("output").textContent === "42\\n"');
      assert.equal(await pg.eval('document.getElementById("cursor").textContent.startsWith("Ln ")'), true);

      await pg.eval('document.getElementById("share").click()');
      await pg.waitFor('location.hash.startsWith("#code=")');
      const shared = await pg.eval('location.href');
      const again = await browser.page(shared);
      await again.waitFor('!!window.folaPlayground');
      assert.equal(await again.eval('document.getElementById("source").value'), 'puts 6 * 7');
    });

    await test('playground: no uncaught page errors', async () => {
      assert.deepEqual(pg.errors, []);
      assert.deepEqual(page.errors, []);
    });
  } finally {
    browser?.close();
    server.close();
  }
}

console.log(`${passed} passed, ${failures.length} failed`);
if (failures.length) {
  console.error(`failed: ${failures.join(', ')}`);
  process.exitCode = 1;
}
process.exit();
