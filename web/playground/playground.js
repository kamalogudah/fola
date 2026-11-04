// The Fola playground: an editor, the program's output, and a page area
// the program can build with the `JS` module. Each run instantiates a fresh
// copy of the browser runtime (fola-web.wasm, compiled once) with
// `-e SOURCE`, so runs don't share state.
import { compile, run } from './fola.mjs';

const EXAMPLES = [
  {
    name: 'Hello, Fola',
    code: `# Fola is a Ruby-like language. This program runs in your browser,
# inside the Fola interpreter compiled to WebAssembly.

class Greeter
  def initialize(name)
    @name = name
  end

  def greet
    "Hello, " + @name + "!"
  end
end

puts Greeter.new("WebAssembly").greet

squares = [1, 2, 3, 4, 5].map { |n| n * n }
puts "Squares: " + squares.join(", ")

langs = { fola: "Ruby-like", zig: "systems" }
langs.each do |name, kind|
  puts name.to_s + " is " + kind
end
`,
  },
  {
    name: 'JavaScript interop',
    code: `require 'js'

# JS.global is JavaScript's globalThis. Numbers, strings, booleans and
# null/undefined convert to Fola values; everything else is a JS::Object.
math = JS.global[:Math]
puts math.sqrt(2)
puts math.max(3, 14, 7)

# Methods and properties are reached by name.
data = JS.global[:JSON].parse('{"name": "Fola", "tags": ["wasm", "zig"]}')
puts data[:name]
data[:tags].each { |tag| puts "tag: " + tag }

# Arrays and hashes convert to JavaScript arrays and objects.
puts JS.global[:JSON].stringify({ lang: "fola", version: 1, wasm: true })

# A JavaScript function, called from Fola...
shout = JS.eval("(s) => s.toUpperCase() + '!'")
puts shout.apply("hello from fola")

# ...and a Fola block, called from JavaScript.
doubled = JS.eval("[1, 2, 3]").map { |n| n * 2 }
puts doubled.join(" ")

# JavaScript exceptions are JS::Error.
begin
  JS.eval("notDefinedAnywhere()")
rescue JS::Error => e
  puts "JS error: " + e.message
end
`,
  },
  {
    name: 'DOM: click counter',
    code: `require 'js'

document = JS.document
app = document.getElementById("app")

title = document.createElement("h2")
title.textContent = "Clicks: 0"
app.appendChild(title)

count = 0
button = document.createElement("button")
button.textContent = "Click me"
# A block becomes a JavaScript function: an event listener here.
button.addEventListener("click") do |event|
  count += 1
  title.textContent = "Clicks: " + count.to_s
  puts event.type + " number " + count.to_s
end
app.appendChild(button)

puts "Click the button in the page area below."
`,
  },
  {
    name: 'DOM: todo list',
    code: `require 'js'

# A small app as a class: the listeners are blocks inside its methods, so
# they keep using its instance variables when the page calls them later.
class TodoApp
  def initialize(document, root)
    @document = document
    @todos = ["Compile Fola to WebAssembly", "Call the DOM from Fola"]
    form = element("form")
    @input = element("input")
    @input.placeholder = "Something to do"
    form.appendChild(@input)
    form.appendChild(element("button", "Add"))
    @list = element("ul")
    root.appendChild(form)
    root.appendChild(@list)

    form.addEventListener("submit") do |event|
      event.preventDefault
      text = @input.value.strip
      if text != ""
        @todos.push(text)
        @input.value = ""
        render
      end
    end
    render
  end

  def element(tag, text = nil)
    node = @document.createElement(tag)
    node.textContent = text if text
    node
  end

  def render
    @list.replaceChildren
    @todos.each do |todo|
      item = element("li", todo + " ")
      done = element("button", "done")
      done.addEventListener("click") do
        @todos = @todos.reject { |t| t == todo }
        puts "Done: " + todo
        render
      end
      item.appendChild(done)
      @list.appendChild(item)
    end
  end
end

document = JS.document
TodoApp.new(document, document.getElementById("app"))
puts "Add and finish todos in the page area."
`,
  },
  {
    name: 'Canvas drawing',
    code: `require 'js'

document = JS.document
canvas = document.createElement("canvas")
canvas.width = 320
canvas.height = 200
document.getElementById("app").appendChild(canvas)

ctx = canvas.getContext("2d")
math = JS.global[:Math]

36.times do |i|
  angle = i * math[:PI] / 18
  radius = 20 + i * 2.2
  x = 160 + math.cos(angle) * radius
  y = 100 + math.sin(angle) * radius * 0.8
  ctx.fillStyle = "hsl(" + (i * 10).to_s + ", 70%, 55%)"
  ctx.beginPath
  ctx.arc(x, y, 4 + i / 6, 0, math[:PI] * 2)
  ctx.fill
end

puts "Drew 36 circles."
`,
  },
  {
    name: 'Timers: live clock',
    code: `require 'js'

document = JS.document
clock = document.createElement("p")
clock.style.font = "600 2rem ui-monospace, monospace"
document.getElementById("app").appendChild(clock)

ticks = 0
# JS.function turns a block into a JavaScript function you can keep.
tick = JS.function do
  clock.textContent = JS.global[:Date].new.toLocaleTimeString
  ticks += 1
end

tick.apply
JS.global.setInterval(tick, 1000)
puts "The clock keeps running after the program ends:"
puts "its block is called from JavaScript's event loop."
`,
  },
];

const $ = (id) => document.getElementById(id);
const source = $('source');
const highlight = $('highlight');
const lines = $('lines');
const output = $('output');
const statusEl = $('status');
const runButton = $('run');
const STORAGE_KEY = 'fola-playground-source';

// ---------------------------------------------------------------------------
// Editor
// ---------------------------------------------------------------------------

const KEYWORDS = new Set(
  ('alias and begin break case class def defined? do else elsif end ensure false for if in lambda loop module next ' +
    'nil not or proc raise redo require require_relative rescue retry return self super then true undef unless until ' +
    'when while yield attr_accessor attr_reader attr_writer include extend puts print p').split(' '),
);
const TOKEN =
  /(#[^\n]*)|("(?:[^"\\\n]|\\.)*"?|'(?:[^'\\\n]|\\.)*'?)|(:[A-Za-z_]\w*[?!=]?|\b[A-Za-z_]\w*:(?!:))|(\b\d[\d_]*(?:\.\d+)?(?:e[+-]?\d+)?\b)|(@@?\w+|\$\w+)|(\b[A-Z]\w*)|(\b[a-z_]\w*[?!]?)/g;

const escapeHtml = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

/// Fola source as highlighted HTML.
export function highlightFola(text) {
  let html = '';
  let last = 0;
  let afterDef = false;
  for (const m of text.matchAll(TOKEN)) {
    html += escapeHtml(text.slice(last, m.index));
    last = m.index + m[0].length;
    const [word, comment, string, symbol, number, ivar, constant, ident] = m;
    let cls = null;
    if (comment) cls = 'comment';
    else if (string) cls = 'string';
    else if (symbol) cls = 'symbol';
    else if (number) cls = 'number';
    else if (ivar) cls = 'ivar';
    else if (constant) cls = afterDef ? 'def' : 'constant';
    else if (ident) cls = afterDef ? 'def' : KEYWORDS.has(ident) ? 'keyword' : null;
    afterDef = ident === 'def' || ident === 'class' || ident === 'module';
    html += cls ? `<span class="tok-${cls}">${escapeHtml(word)}</span>` : escapeHtml(word);
  }
  return html + escapeHtml(text.slice(last));
}

function renderEditor() {
  const text = source.value;
  // A trailing newline needs a line after it to take up space.
  highlight.innerHTML = highlightFola(text) + (text.endsWith('\n') || text === '' ? ' ' : '');
  const count = text.split('\n').length;
  if (lines.childElementCount !== count) {
    lines.replaceChildren(...Array.from({ length: count }, (_, i) => {
      const div = document.createElement('div');
      div.textContent = i + 1;
      return div;
    }));
  }
  updateCursor();
}

function updateCursor() {
  const before = source.value.slice(0, source.selectionStart);
  const line = before.split('\n').length;
  const col = before.length - before.lastIndexOf('\n');
  $('cursor').textContent = `Ln ${line}, Col ${col}`;
  for (const div of lines.querySelectorAll('.current')) div.classList.remove('current');
  lines.children[line - 1]?.classList.add('current');
}

function setSource(text) {
  source.value = text;
  renderEditor();
}

// Edits go through `insertText` where the browser has it, so undo works.
function insert(text, start = source.selectionStart, end = source.selectionEnd) {
  source.setSelectionRange(start, end);
  if (!document.execCommand?.('insertText', false, text)) {
    source.setRangeText(text, start, end, 'end');
    source.dispatchEvent(new Event('input'));
  }
}

const OPENS_BLOCK = /^\s*(def|class|module|if|unless|while|until|case|begin|for|else|elsif|when|rescue|ensure)\b|\bdo(\s*\|[^|]*\|)?\s*$|\{\s*(\|[^|]*\|)?\s*$/;

function onKeyDown(e) {
  if ((e.ctrlKey || e.metaKey) && e.key === 'Enter') {
    e.preventDefault();
    runCurrent();
    return;
  }
  const { selectionStart: start, selectionEnd: end, value } = source;
  if (e.key === 'Tab') {
    e.preventDefault();
    const lineStart = value.lastIndexOf('\n', start - 1) + 1;
    if (start === end && !e.shiftKey) {
      insert('  ');
      return;
    }
    // Indent or dedent every selected line.
    const block = value.slice(lineStart, end);
    const changed = e.shiftKey ? block.replace(/^ {1,2}/gm, '') : block.replace(/^/gm, '  ');
    insert(changed, lineStart, end);
    source.setSelectionRange(lineStart, lineStart + changed.length);
  } else if (e.key === 'Enter' && !e.shiftKey && !e.altKey) {
    e.preventDefault();
    const lineStart = value.lastIndexOf('\n', start - 1) + 1;
    const line = value.slice(lineStart, start);
    let indent = line.match(/^\s*/)[0];
    if (OPENS_BLOCK.test(line) && !/\bend\s*$/.test(line)) indent += '  ';
    insert(`\n${indent}`);
  }
}

source.addEventListener('input', () => {
  renderEditor();
  try {
    localStorage.setItem(STORAGE_KEY, source.value);
  } catch {
    // Storage may be unavailable (private mode); the draft just isn't kept.
  }
});
source.addEventListener('keydown', onKeyDown);
for (const type of ['keyup', 'click', 'select']) source.addEventListener(type, updateCursor);

// ---------------------------------------------------------------------------
// Output
// ---------------------------------------------------------------------------

function append(kind, text) {
  const last = output.lastElementChild;
  if (last?.className === kind) last.append(text);
  else {
    const span = document.createElement('span');
    span.className = kind;
    span.textContent = text;
    output.append(span);
  }
  output.scrollTop = output.scrollHeight;
}

function setStatus(text, kind = '') {
  statusEl.textContent = text;
  statusEl.className = `muted ${kind}`;
}

// Timers a program starts keep calling its instance after it finishes;
// the next run cancels them, along with the page it built.
const timers = { timeout: new Set(), interval: new Set(), frame: new Set() };
const original = {
  setTimeout: window.setTimeout.bind(window),
  setInterval: window.setInterval.bind(window),
  clearTimeout: window.clearTimeout.bind(window),
  clearInterval: window.clearInterval.bind(window),
  requestAnimationFrame: window.requestAnimationFrame.bind(window),
  cancelAnimationFrame: window.cancelAnimationFrame.bind(window),
};
window.setTimeout = (...args) => {
  const id = original.setTimeout(...args);
  timers.timeout.add(id);
  return id;
};
window.setInterval = (...args) => {
  const id = original.setInterval(...args);
  timers.interval.add(id);
  return id;
};
window.requestAnimationFrame = (cb) => {
  const id = original.requestAnimationFrame(cb);
  timers.frame.add(id);
  return id;
};

function resetPage() {
  for (const id of timers.timeout) original.clearTimeout(id);
  for (const id of timers.interval) original.clearInterval(id);
  for (const id of timers.frame) original.cancelAnimationFrame(id);
  for (const set of Object.values(timers)) set.clear();
  // A fresh element drops the listeners the last program attached.
  const app = $('app');
  app.replaceWith(app.cloneNode(false));
}

// ---------------------------------------------------------------------------
// Running
// ---------------------------------------------------------------------------

const runtimeUrl = new URL('fola-web.wasm', import.meta.url);
const ready = compile(runtimeUrl);
let running = false;

/// Run `code` and resolve with its exit code and what it printed.
async function runProgram(code) {
  const module = await ready;
  resetPage();
  output.replaceChildren();
  setStatus('Running…');
  // Let the browser paint the cleared output before the (synchronous) run.
  await new Promise((resolve) => original.setTimeout(resolve, 0));
  const printed = { stdout: '', stderr: '' };
  const started = performance.now();
  const { exitCode } = await run(module, {
    code,
    stdout: (text) => {
      printed.stdout += text;
      append('stdout', text);
    },
    stderr: (text) => {
      printed.stderr += text;
      append('stderr', text);
    },
  });
  const ms = Math.round(performance.now() - started);
  if (!output.childElementCount) append('note', '(no output)');
  setStatus(exitCode === 0 ? `Finished in ${ms} ms` : `Exited with status ${exitCode} after ${ms} ms`, exitCode === 0 ? 'ok' : 'fail');
  return { exitCode, ...printed, ms };
}

async function runCurrent() {
  if (running) return;
  running = true;
  runButton.disabled = true;
  try {
    await runProgram(source.value);
  } catch (e) {
    append('stderr', `playground: ${e?.message ?? e}\n`);
    setStatus('Failed', 'fail');
  } finally {
    running = false;
    runButton.disabled = false;
  }
}

// ---------------------------------------------------------------------------
// Examples, sharing, startup
// ---------------------------------------------------------------------------

const examples = $('examples');
examples.append(new Option('Examples…', ''));
EXAMPLES.forEach((ex, i) => examples.append(new Option(ex.name, String(i))));
examples.addEventListener('change', () => {
  const ex = EXAMPLES[Number(examples.value)];
  if (ex) {
    setSource(ex.code);
    source.dispatchEvent(new Event('input'));
    runCurrent();
  }
  examples.value = '';
});

const toBase64Url = (text) => {
  const bytes = new TextEncoder().encode(text);
  let binary = '';
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
};
const fromBase64Url = (data) => {
  const binary = atob(data.replace(/-/g, '+').replace(/_/g, '/'));
  return new TextDecoder().decode(Uint8Array.from(binary, (c) => c.charCodeAt(0)));
};

$('share').addEventListener('click', async () => {
  const url = new URL(location.href);
  url.hash = `code=${toBase64Url(source.value)}`;
  history.replaceState(null, '', url);
  const button = $('share');
  try {
    await navigator.clipboard.writeText(url.href);
    button.textContent = 'Link copied';
  } catch {
    button.textContent = 'Link in address bar';
  }
  original.setTimeout(() => (button.textContent = 'Share'), 2000);
});

$('clear').addEventListener('click', () => {
  output.replaceChildren();
  setStatus('');
});
runButton.addEventListener('click', runCurrent);

function initialSource() {
  const shared = new URLSearchParams(location.hash.slice(1)).get('code');
  if (shared) {
    try {
      return fromBase64Url(shared);
    } catch {
      // A damaged link: fall back to the draft.
    }
  }
  try {
    const saved = localStorage.getItem(STORAGE_KEY);
    if (saved) return saved;
  } catch {
    // No storage.
  }
  return EXAMPLES[0].code;
}

setSource(initialSource());
ready.then(
  () => {
    runButton.disabled = false;
    runButton.textContent = 'Run';
    setStatus('Ready. Press Run or Ctrl+Enter.');
  },
  (e) => {
    runButton.textContent = 'Unavailable';
    setStatus('The runtime failed to load', 'fail');
    append('stderr', `Couldn't load fola-web.wasm: ${e?.message ?? e}\n`);
  },
);

// For tests and the console.
window.folaPlayground = { ready, run: runProgram, setSource, examples: EXAMPLES, highlight: highlightFola };
