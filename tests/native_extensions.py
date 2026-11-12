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
    fixtures["v1"] = template.replace("VERSION", "1").replace("NAME", '"Other"').replace("COUNT", "0")
    fixtures["version"] = template.replace("VERSION", "99").replace("NAME", '"Other"').replace("COUNT", "0")
    fixtures["invalid"] = template.replace("VERSION", "e.abi_version").replace("NAME", '"Other"').replace("COUNT", "1")
    fixtures["builtin"] = template.replace("VERSION", "e.abi_version").replace("NAME", '"String"').replace("COUNT", "0")
    fixtures["name"] = template.replace("VERSION", "e.abi_version").replace("NAME", '"lowercase"').replace("COUNT", "0")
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
    c_source.write_text(r'''#include "fola_ext.h"
#include <string.h>
static fola_ext_bytes text(const char *s) {
    fola_ext_bytes b = {(const uint8_t *)s, strlen(s)}; return b;
}
static int twice(const fola_ext_context *ctx, fola_ext_value self, const fola_ext_value *args, size_t argc, fola_ext_value *result) {
    (void)ctx; (void)self;
    if (argc != 1 || args[0].tag != FOLA_EXT_INTEGER) return 1;
    result->tag = FOLA_EXT_INTEGER; result->payload.integer = args[0].payload.integer * 2; return 0;
}
static int echo(const fola_ext_context *ctx, fola_ext_value self, const fola_ext_value *args, size_t argc, fola_ext_value *result) {
    (void)ctx; (void)self; (void)argc; *result = args[0]; return 0;
}
static int initialize(const fola_ext_context *ctx, fola_ext_value self, const fola_ext_value *args, size_t argc, fola_ext_value *result) {
    (void)argc; (void)result; return ctx->set_ivar(ctx->data, self, text("@value"), args[0]);
}
static int value(const fola_ext_context *ctx, fola_ext_value self, const fola_ext_value *args, size_t argc, fola_ext_value *result) {
    (void)args; (void)argc; return ctx->get_ivar(ctx->data, self, text("@value"), result);
}
static int identity(const fola_ext_context *ctx, fola_ext_value self, const fola_ext_value *args, size_t argc, fola_ext_value *result) {
    (void)ctx; (void)args; (void)argc; *result = self; return 0;
}
static int generated(const fola_ext_context *ctx, fola_ext_value self, const fola_ext_value *args, size_t argc, fola_ext_value *result) {
    (void)self; (void)args; (void)argc;
    fola_ext_value *items = (fola_ext_value *)ctx->alloc(ctx->data, 2 * sizeof(*items));
    uint8_t *s = ctx->alloc(ctx->data, 3);
    if (!items || !s) return 1;
    s[0] = 'a'; s[1] = 0; s[2] = 'b';
    items[0].tag = FOLA_EXT_STRING;
    items[0].payload.bytes.data = s; items[0].payload.bytes.len = 3;
    items[1].tag = FOLA_EXT_FLOAT; items[1].payload.floating = 2.5;
    result->tag = FOLA_EXT_ARRAY; result->payload.array.data = items; result->payload.array.len = 2;
    return 0;
}
static int raises(const fola_ext_context *ctx, fola_ext_value self, const fola_ext_value *args, size_t argc, fola_ext_value *result) {
    (void)self; (void)argc; (void)result;
    char message[] = "native failure";
    ctx->raise(ctx->data, args[0].payload.bytes, text(message));
    memset(message, 'x', sizeof(message) - 1);
    return 0; /* A raised exception wins even when status is zero. */
}
static int invalid(const fola_ext_context *ctx, fola_ext_value self, const fola_ext_value *args, size_t argc, fola_ext_value *result) {
    (void)ctx; (void)self; (void)argc; result->tag = (uint32_t)args[0].payload.integer;
    memset(&result->payload, 0, sizeof(result->payload));
    if (result->tag == FOLA_EXT_ARRAY) result->payload.array.len = 1;
    return 0;
}
static const fola_ext_method methods[] = {
    {"twice", 1, twice, 0}, {"echo", 1, echo, 0}, {"generated", 0, generated, 0},
    {"raises", 1, raises, 0}, {"invalid", 1, invalid, 0}
};
static const fola_ext_method box_methods[] = {
    {"initialize", 1, initialize, 1}, {"value", 0, value, 1}, {"identity", 0, identity, 1},
    {"echo", 1, echo, 0}
};
static const fola_ext_class classes[] = {{"NativeBox", box_methods, 4}};
static const fola_ext_extension descriptor = {FOLA_EXT_ABI_VERSION, "NativeC", methods, 5, classes, 1};
FOLA_EXT_EXPORT const fola_ext_extension *fola_ext_init(uint32_t version) {
    return version == FOLA_EXT_ABI_VERSION ? &descriptor : NULL;
}
''')
    run(zig, "cc", "-shared", "-fPIC", "-I", Path(header).parent,
        c_source, "-o", root / ("native_c" + suffix))
    assert evaluate(f"require './native_c{suffix}'\nputs NativeC.twice(21)").strip() == "42"

    mixed = evaluate(f"""require './native_c{suffix}'
require './math{suffix}'
values = [nil, false, true, -42, 1.25, '', "a\\0b", :key, 123456789012345678901234567890, [1, [2]], {{:key => 1, 'key' => false}}]
puts NativeC.echo(values) == values
box = NativeBox.new(values)
puts box.value == values
puts box.identity == box
puts NativeC.echo(box) == box
puts NativeC.echo(NativeBox) == NativeBox
puts NativeBox.echo(42)
class ChildBox < NativeBox
end
child = ChildBox.new(42)
puts child.value
class OverrideBox < NativeBox
  def value
    99
  end
end
puts OverrideBox.new(42).value
result = NativeC.generated
puts result[0].length
puts result[1]
NativeC.generated
puts result[0].length
puts NativeMath.sqrt(9)
puts NativeMath.dot([1, 2.5], [3, 4])
""").splitlines()
    assert mixed == ["true", "true", "true", "true", "true", "42", "42", "99", "3", "2.5", "3", "3", "13"], mixed
    assert evaluate(f"""require './native_c{suffix}'
class CustomError < StandardError
end
begin
  NativeC.raises('ArgumentError')
rescue ArgumentError => e
  puts e.message
end
begin
  NativeC.raises('CustomError')
rescue CustomError => e
  puts e.message
end
begin
  NativeC.raises('String')
rescue TypeError
  puts 'invalid exception'
end
begin
  NativeC.raises('NotAnException')
rescue TypeError
  puts 'unknown exception'
end
[999, 6, 8, 9].each do |tag|
  begin
    NativeC.invalid(tag)
  rescue TypeError
    puts 'invalid value'
  end
end
""").splitlines() == ["native failure", "native failure", "invalid exception", "unknown exception"] + ["invalid value"] * 4

    invalid = root / "broken.zig"
    invalid.write_text("this is not Zig source")
    result = build(invalid, root / ("broken" + suffix), ok=False)
    assert "error" in result.stderr.lower(), result.stderr
    assert "Usage:" in run(fola, "extension", "--help").stdout

print("native extension compilation and loading tests passed")
