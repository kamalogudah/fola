"""Compile extensions through the real CLI and exercise require registration."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

fola, zig, sdk, example, header = [str(Path(p).resolve()) for p in sys.argv[1:]]
suffix = ".dll" if sys.platform == "win32" else ".dylib" if sys.platform == "darwin" else ".so"


def run(*args, cwd=None, ok=True):
    result = subprocess.run([str(x) for x in args], cwd=cwd, capture_output=True, text=True)
    if ok:
        assert result.returncode == 0, (args, result.stdout, result.stderr)
    else:
        assert result.returncode != 0, (args, result.stdout, result.stderr)
    return result


with tempfile.TemporaryDirectory(prefix="fola extensions ") as temp:
    root = Path(temp)
    source = root / "native math.zig"
    shutil.copyfile(example, source)
    library = root / ("math" + suffix)

    def build(src, output, ok=True):
        return run(fola, "extension", "build", src, "-o", output,
                   "--zig", zig, "--sdk", sdk, ok=ok)

    def evaluate(text, *options):
        script = root / "main.fola"
        script.write_text(text)
        return run(fola, "run", *options, script, cwd=root).stdout

    build(source, library)
    assert evaluate("puts require 'math'\nputs require './math" + suffix + "'\nputs NativeMath.add(19, 23)",
                    "-I", root).splitlines() == ["true", "false", "42"]
    if sys.platform != "win32":
        alias = root / ("alias" + suffix)
        alias.symlink_to(library)
        assert evaluate(f"require './math{suffix}'\nputs require './alias{suffix}'").strip() == "false"
    assert evaluate(f"""require './math{suffix}'
begin
  NativeMath.add(1)
rescue ArgumentError
  puts 'arity'
end
begin
  NativeMath.add('wrong', 2)
rescue TypeError
  puts 'type'
end
""").splitlines() == ["arity", "type"]
    # A second library cannot take over an existing module.
    copy = root / ("copy" + suffix)
    shutil.copyfile(library, copy)
    assert evaluate(f"""require './math{suffix}'
begin
  require './copy{suffix}'
rescue LoadError
  puts NativeMath.add(2, 3)
end
""").strip() == "5"

    # Init failures, descriptor validation, and missing entry points must all
    # raise LoadError twice: failed loads must never be cached as successful.
    fixtures = {
        "missing": "export fn other() callconv(.c) void {}",
        "failed": "const e = @import(\"fola_ext\"); export fn fola_ext_init(_: u32) callconv(.c) ?*const e.Extension { return null; }",
    }
    template = '''const e = @import("fola_ext");
const descriptor: e.Extension = .{ .version = VERSION, .name = NAME, .methods = null, .method_count = COUNT };
export fn fola_ext_init(_: u32) callconv(.c) ?*const e.Extension { return &descriptor; }
'''
    fixtures["version"] = template.replace("VERSION", "99").replace("NAME", '"Other"').replace("COUNT", "0")
    fixtures["invalid"] = template.replace("VERSION", "1").replace("NAME", '"Other"').replace("COUNT", "1")
    fixtures["builtin"] = template.replace("VERSION", "1").replace("NAME", '"String"').replace("COUNT", "0")
    fixtures["name"] = template.replace("VERSION", "1").replace("NAME", '"lowercase"').replace("COUNT", "0")
    for name, contents in fixtures.items():
        src = root / (name + ".zig")
        src.write_text(contents)
        build(src, root / (name + suffix))
        assert evaluate(f"""begin
  require './{name}{suffix}'
rescue LoadError
  puts 'failed'
end
begin
  require './{name}{suffix}'
rescue LoadError
  puts 'retried'
end
""").splitlines() == ["failed", "retried"]

    # Compile against the public C header too, verifying its layout and calling
    # convention agree with the runtime's Zig SDK declarations.
    c_source = root / "c_extension.c"
    c_source.write_text('''#include "fola_ext.h"
static int twice(const int64_t *args, size_t argc, int64_t *result) {
    if (argc != 1) return 1;
    *result = args[0] * 2; return 0;
}
static const fola_ext_method methods[] = {{"twice", 1, twice}};
static const fola_ext_extension descriptor = {FOLA_EXT_ABI_VERSION, "NativeC", methods, 1};
FOLA_EXT_EXPORT const fola_ext_extension *fola_ext_init(uint32_t version) {
    return version == FOLA_EXT_ABI_VERSION ? &descriptor : NULL;
}
''')
    run(zig, "cc", "-shared", "-fPIC", "-I", Path(header).parent,
        c_source, "-o", root / ("native_c" + suffix))
    assert evaluate(f"require './native_c{suffix}'\nputs NativeC.twice(21)").strip() == "42"

    invalid = root / "broken.zig"
    invalid.write_text("this is not Zig source")
    result = build(invalid, root / ("broken" + suffix), ok=False)
    assert "error" in result.stderr.lower(), result.stderr
    assert "Usage:" in run(fola, "extension", "--help").stdout

print("native extension compilation and loading tests passed")
