"""Browser runtime tests: runs tests/web_runtime.mjs on Node, which tests
the `JS` module through web/fola.mjs, `fola build --target web`, and (when
Chrome or Chromium is installed) the DOM and the playground in a headless
browser.

    python3 tests/web_runtime.py FOLA FOLA_WEB_WASM PLAYGROUND_DIR

Skipped without Node.js >= 22 (for its built-in WebSocket client).
"""
from pathlib import Path
import shutil
import subprocess
import sys

here = Path(__file__).resolve().parent
node = shutil.which("node")
if node is None:
    print("SKIP: web runtime tests (no Node.js)")
    sys.exit(0)
major = int(subprocess.run([node, "--version"], capture_output=True, text=True).stdout.strip().lstrip("v").split(".")[0])
if major < 22:
    print(f"SKIP: web runtime tests (Node.js {major} is too old; they need 22+)")
    sys.exit(0)
sys.exit(subprocess.run([node, str(here / "web_runtime.mjs"), *sys.argv[1:4]]).returncode)
