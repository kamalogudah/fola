const std = @import("std");

/// Prism C source files to compile and link.
/// NOTE: diagnostic.c, json.c, node.c, prettyprint.c, serialize.c and tokens.c
/// are ERB-template generated and do not exist in a fresh checkout. Generate
/// them first with: `ruby vendor/prism/templates/template.rb` (see ci.yml).
const prism_sources: []const []const u8 = &.{
    "vendor/prism/src/arena.c",
    "vendor/prism/src/buffer.c",
    "vendor/prism/src/char.c",
    "vendor/prism/src/constant_pool.c",
    "vendor/prism/src/diagnostic.c",
    "vendor/prism/src/encoding.c",
    "vendor/prism/src/integer.c",
    "vendor/prism/src/json.c",
    "vendor/prism/src/line_offset_list.c",
    "vendor/prism/src/list.c",
    "vendor/prism/src/memchr.c",
    "vendor/prism/src/node.c",
    "vendor/prism/src/options.c",
    "vendor/prism/src/parser.c",
    "vendor/prism/src/prettyprint.c",
    "vendor/prism/src/prism.c",
    "vendor/prism/src/regexp.c",
    "vendor/prism/src/serialize.c",
    "vendor/prism/src/source.c",
    "vendor/prism/src/static_literals.c",
    "vendor/prism/src/string_query.c",
    "vendor/prism/src/stringy.c",
    "vendor/prism/src/strncasecmp.c",
    "vendor/prism/src/strpbrk.c",
    "vendor/prism/src/tokens.c",
};

const prism_cflags: []const []const u8 = &.{
    "-std=c99",
    "-Wall",
    "-Wextra",
    "-DPRISM_EXPORT_SYMBOLS",
};

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    const folagem_module = b.createModule(.{
        .root_source_file = b.path("src/folagem.zig"),
        .target = target,
        .optimize = optimize,
    });
    const folagem = b.addExecutable(.{ .name = "folagem", .root_module = folagem_module });
    b.installArtifact(folagem);
    const folagem_tests = b.addTest(.{ .root_module = folagem_module });
    const registry_server_module = b.createModule(.{
        .root_source_file = b.path("src/folagem_registry_server.zig"),
        .target = target,
        .optimize = optimize,
    });
    const registry_server = b.addExecutable(.{ .name = "folagem-registry", .root_module = registry_server_module });
    b.installArtifact(registry_server);
    const registry_server_tests = b.addTest(.{ .root_module = registry_server_module });
    const test_folagem = b.step("test-folagem", "Run package format, resolution, lockfile, and registry server unit tests");
    test_folagem.dependOn(&b.addRunArtifact(folagem_tests).step);
    test_folagem.dependOn(&b.addRunArtifact(registry_server_tests).step);
    const registry_tests = b.addSystemCommand(&.{"python3"});
    registry_tests.addFileArg(b.path("tests/folagem_resolution.py"));
    registry_tests.addArtifactArg(folagem);
    const registry_api_tests = b.addSystemCommand(&.{"python3"});
    registry_api_tests.addFileArg(b.path("tests/folagem_registry.py"));
    registry_api_tests.addArtifactArg(registry_server);
    registry_api_tests.addArtifactArg(folagem);
    const test_registry = b.step("test-folagem-registry", "Run dependency and HTTP registry integration tests (Python 3)");
    test_registry.dependOn(&registry_tests.step);
    test_registry.dependOn(&registry_api_tests.step);
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // Compile Prism's C sources exactly once into a reusable static library
    // (zig-out/lib/libprism.a) that every consumer below links against,
    // instead of recompiling the same sources into each module.
    const prism_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        // Prism is a C library; we need libc linked.
        .link_libc = true,
    });
    prism_mod.addCSourceFiles(.{
        .files = prism_sources,
        .flags = prism_cflags,
    });
    prism_mod.addIncludePath(b.path("vendor/prism/include"));
    const prism_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "prism",
        .root_module = prism_mod,
    });
    b.installArtifact(prism_lib);

    // The Fola AST module is shared (via named import) by every module that
    // needs it — the main library, the translator, and the VM's value system —
    // so that they all agree on the identity of `ast.Node` and friends. Relying
    // on relative imports (`../compiler/ast.zig`) only works within a single
    // module's directory tree, which breaks for src/vm/value.zig since it lives
    // outside src/compiler/.
    const ast_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/ast.zig"),
        .target = target,
    });

    // Likewise shared by name: `src/compiler/compiler.zig` (outside
    // `src/vm/`) needs `Value`/`OpCode`, and so do the VM files that live
    // alongside them (`eval.zig`, `env.zig`, `array.zig`, `hash.zig`,
    // `string.zig`). A single physical file can only belong to one module
    // per compilation, so once anything outside `src/vm/` needs these, every
    // consumer — including the `src/vm/*.zig` files that used to reach them
    // via a same-directory relative import — must go through the same named
    // module, or the build fails with "file exists in modules X and Y".
    const value_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/value.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
        },
    });
    const instructions_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/instructions.zig"),
        .target = target,
    });

    // `compiler.zig` needs `ConstantPool` by name (not a relative import),
    // since it's the type of `Chunk.constants`. It's declared as its own
    // named module, like `instructions_mod`, so every consumer agrees on
    // its identity.
    const constant_pool_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/constant_pool.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "value", .module = value_mod },
        },
    });

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("fola", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        // Later on we'll use this module as the root module of a test executable
        // which requires us to specify a target.
        .target = target,
        // The module is also used as the root module of the static library
        // artifact defined below, which requires an optimization mode.
        .optimize = optimize,
        // Prism is a C library; we need libc linked.
        .link_libc = true,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
            .{ .name = "instructions", .module = instructions_mod },
            .{ .name = "constant_pool", .module = constant_pool_mod },
        },
    });

    // Link the shared Prism static library; the include path is needed here
    // too so that `@cImport(@cInclude("prism.h"))` resolves in this module.
    mod.linkSystemLibrary("ffi", .{});
    mod.linkLibrary(prism_lib);
    mod.addIncludePath(b.path("vendor/prism/include"));

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "fola",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // Prism is a C library; we need libc linked.
            .link_libc = true,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                // Here "fola" is the name you will use in your source code to
                // import this module (e.g. `@import("fola")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "fola", .module = mod },
            },
        }),
    });
    const cli_options = b.addOptions();
    cli_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    exe.root_module.addOptions("build_options", cli_options);
    exe.root_module.linkSystemLibrary("readline", .{});
    // `fola build --target web` writes the browser loader next to modules.
    exe.root_module.addAnonymousImport("fola_web_loader", .{ .root_source_file = b.path("web/fola.mjs") });

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);
    b.installFile("include/fola_ext.h", "include/fola_ext.h");
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("src/vm/fola_ext.zig"), .bin, "fola_ext.zig").step);

    // This builds the "fola" module as a static library, so that consumers
    // who prefer native linkage over importing the Zig module can link the
    // compiler/runtime directly (e.g. embedding Fola in a C application).
    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "fola",
        .root_module = mod,
    });

    // Like the executable, the library is installed into the prefix by the
    // default step (e.g. `zig-out/lib/libfola.a`).
    b.installArtifact(lib);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const spec_tests = b.addTest(.{ .root_module = mod, .filters = &.{"FolaSpec"} });
    const test_spec = b.step("test-spec", "Run FolaSpec DSL, matcher, mocking, coverage and CLI tests");
    test_spec.dependOn(&b.addRunArtifact(spec_tests).step);
    const spec_cli_tests = b.addSystemCommand(&.{"python3"});
    spec_cli_tests.addFileArg(b.path("tests/folaspec_cli.py"));
    spec_cli_tests.addArtifactArg(exe);
    test_spec.dependOn(&spec_cli_tests.step);

    // Every program in tests/parity runs on the tree-walker and on the
    // bytecode VM, which must agree on its output and exit status.
    const parity_tests = b.addSystemCommand(&.{"python3"});
    parity_tests.addFileArg(b.path("tests/engine_parity.py"));
    parity_tests.addArtifactArg(exe);
    const test_parity = b.step("test-parity", "Run the programs in tests/parity on both engines and compare");
    test_parity.dependOn(&parity_tests.step);

    // Fast, focused regression run for the interpreter's concurrency APIs.
    const thread_test_filters: []const []const u8 = &.{ "e2e: Thread", "e2e: thread", "e2e: Mutex", "e2e: mutex", "e2e: compound assignment", "e2e: Queue", "e2e: ConditionVariable", "e2e: Fiber" };
    const thread_tests = b.addTest(.{
        .root_module = mod,
        .filters = thread_test_filters,
    });
    const test_thread_step = b.step("test-thread", "Run concurrency integration tests on the tree-walker and the bytecode VM");
    test_thread_step.dependOn(&b.addRunArtifact(thread_tests).step);

    // Exposes the compiled `fola` executable's path to its own tests (as
    // `@import("build_options").fola_exe_path`) so they can spawn it as a
    // subprocess — e.g. to check `Kernel#exit`/`abort`'s real process exit
    // codes, which bypass the normal in-process `eval()` return path.
    const exe_options = b.addOptions();
    exe_options.addOptionPath("fola_exe_path", exe.getEmittedBin());
    exe_options.addOption([]const u8, "version", @import("build.zig.zon").version);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones. This uses its own module
    // (rather than reusing `exe.root_module` directly) so it can import
    // `build_options` above without creating a build-graph cycle back onto
    // `exe` itself.
    const exe_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "fola", .module = mod },
                .{ .name = "build_options", .module = exe_options.createModule() },
            },
        }),
    });
    exe_tests.root_module.linkSystemLibrary("readline", .{});
    exe_tests.root_module.addAnonymousImport("fola_web_loader", .{ .root_source_file = b.path("web/fola.mjs") });

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);
    const repl_tests = b.addTest(.{
        .root_module = exe_tests.root_module,
        .filters = &.{"REPL"},
    });
    const repl_step = b.step("test-repl", "Run REPL unit and CLI tests");
    repl_step.dependOn(&b.addRunArtifact(repl_tests).step);

    // --- Compiler sub-module tests ---
    const prism_test_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/prism.zig"),
        .target = target,
        .link_libc = true,
    });
    prism_test_mod.linkLibrary(prism_lib);
    prism_test_mod.addIncludePath(b.path("vendor/prism/include"));
    const prism_tests = b.addTest(.{ .root_module = prism_test_mod });
    const run_prism_tests = b.addRunArtifact(prism_tests);

    const ast_tests = b.addTest(.{ .root_module = ast_mod });
    const run_ast_tests = b.addRunArtifact(ast_tests);

    const type_syntax_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/type_syntax.zig"),
        .target = target,
        .imports = &.{.{ .name = "ast", .module = ast_mod }},
    });
    const type_syntax_tests = b.addTest(.{ .root_module = type_syntax_mod });
    const run_type_syntax_tests = b.addRunArtifact(type_syntax_tests);

    const type_inference_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/type_inference.zig"),
        .target = target,
        .imports = &.{.{ .name = "ast", .module = ast_mod }},
    });
    const type_inference_tests = b.addTest(.{ .root_module = type_inference_mod });
    const run_type_inference_tests = b.addRunArtifact(type_inference_tests);

    const whole_program_analysis_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/whole_program_analysis.zig"),
        .target = target,
        .imports = &.{.{ .name = "ast", .module = ast_mod }},
    });
    const whole_program_analysis_tests = b.addTest(.{ .root_module = whole_program_analysis_mod });
    const run_whole_program_analysis_tests = b.addRunArtifact(whole_program_analysis_tests);

    const aot_loader_tests = b.addTest(.{
        .root_module = mod,
        .filters = &.{"aot_loader"},
    });
    const test_aot_loader_step = b.step("test-aot-loader", "Run AOT static dependency loader unit tests");
    test_aot_loader_step.dependOn(&b.addRunArtifact(aot_loader_tests).step);

    const type_checker_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/type_checker.zig"),
        .target = target,
        .imports = &.{.{ .name = "ast", .module = ast_mod }},
    });
    const type_checker_tests = b.addTest(.{ .root_module = type_checker_mod });
    const run_type_checker_tests = b.addRunArtifact(type_checker_tests);

    const translator_test_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/translator.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
        },
    });
    translator_test_mod.linkLibrary(prism_lib);
    translator_test_mod.addIncludePath(b.path("vendor/prism/include"));
    const translator_tests = b.addTest(.{ .root_module = translator_test_mod });
    const run_translator_tests = b.addRunArtifact(translator_tests);

    const value_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/value.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
        },
    });
    const value_tests = b.addTest(.{ .root_module = value_test_mod });
    const run_value_tests = b.addRunArtifact(value_tests);

    const env_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/env.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
        },
    });
    const env_tests = b.addTest(.{ .root_module = env_test_mod });
    const run_env_tests = b.addRunArtifact(env_tests);

    const eval_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/eval.zig"),
        .target = target,
        // `process.zig` calls libc.
        .link_libc = true,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
        },
    });
    eval_test_mod.linkSystemLibrary("ffi", .{});
    const eval_tests = b.addTest(.{ .root_module = eval_test_mod });
    const run_eval_tests = b.addRunArtifact(eval_tests);

    const intern_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/intern.zig"),
        .target = target,
    });
    const intern_tests = b.addTest(.{ .root_module = intern_test_mod });
    const run_intern_tests = b.addRunArtifact(intern_tests);

    const inline_cache_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/inline_cache.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
        },
    });
    const inline_cache_tests = b.addTest(.{ .root_module = inline_cache_test_mod });
    const run_inline_cache_tests = b.addRunArtifact(inline_cache_tests);

    const array_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/array.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
        },
    });
    const array_tests = b.addTest(.{ .root_module = array_test_mod });
    const run_array_tests = b.addRunArtifact(array_tests);

    const hash_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/hash.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
        },
    });
    const hash_tests = b.addTest(.{ .root_module = hash_test_mod });
    const run_hash_tests = b.addRunArtifact(hash_tests);

    const string_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/string.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
        },
    });
    const string_tests = b.addTest(.{ .root_module = string_test_mod });
    const run_string_tests = b.addRunArtifact(string_tests);

    const regexp_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/regexp.zig"),
        .target = target,
    });
    const regexp_tests = b.addTest(.{ .root_module = regexp_test_mod });
    const run_regexp_tests = b.addRunArtifact(regexp_tests);

    const file_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/file.zig"),
        .target = target,
    });
    const file_tests = b.addTest(.{ .root_module = file_test_mod });
    const run_file_tests = b.addRunArtifact(file_tests);

    const dir_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/dir.zig"),
        .target = target,
    });
    const dir_tests = b.addTest(.{ .root_module = dir_test_mod });
    const run_dir_tests = b.addRunArtifact(dir_tests);

    const socket_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/socket.zig"),
        .target = target,
    });
    const socket_tests = b.addTest(.{ .root_module = socket_test_mod });
    const run_socket_tests = b.addRunArtifact(socket_tests);

    // `sqlite.zig` loads libsqlite3 with `dlopen`, which needs libc; its
    // tests skip when the library isn't installed.
    const sqlite_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/sqlite.zig"),
        .target = target,
        .link_libc = true,
    });
    const sqlite_tests = b.addTest(.{ .root_module = sqlite_test_mod });
    const run_sqlite_tests = b.addRunArtifact(sqlite_tests);

    // `icu.zig` loads ICU with `dlopen`, which needs libc; its tests skip
    // when the libraries aren't installed.
    const icu_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/icu.zig"),
        .target = target,
        .link_libc = true,
    });
    const icu_tests = b.addTest(.{ .root_module = icu_test_mod });
    const run_icu_tests = b.addRunArtifact(icu_tests);

    const redis_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/redis.zig"),
        .target = target,
    });
    const redis_tests = b.addTest(.{ .root_module = redis_test_mod });
    const run_redis_tests = b.addRunArtifact(redis_tests);

    const uri_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/uri.zig"),
        .target = target,
    });
    const uri_tests = b.addTest(.{ .root_module = uri_test_mod });
    const run_uri_tests = b.addRunArtifact(uri_tests);

    const time_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/time.zig"),
        .target = target,
    });
    const time_tests = b.addTest(.{ .root_module = time_test_mod });
    const run_time_tests = b.addRunArtifact(time_tests);

    const date_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/date.zig"),
        .target = target,
    });
    const date_tests = b.addTest(.{ .root_module = date_test_mod });
    const run_date_tests = b.addRunArtifact(date_tests);

    const process_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/process.zig"),
        .target = target,
        .link_libc = true,
    });
    const process_tests = b.addTest(.{ .root_module = process_test_mod });
    const run_process_tests = b.addRunArtifact(process_tests);

    const json_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/json.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
        },
    });
    const json_tests = b.addTest(.{ .root_module = json_test_mod });
    const run_json_tests = b.addRunArtifact(json_tests);

    const formats_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/formats.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
        },
    });
    const formats_tests = b.addTest(.{ .root_module = formats_test_mod });
    const run_formats_tests = b.addRunArtifact(formats_tests);

    const collections_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/collections.zig"),
        .target = target,
    });
    const collections_tests = b.addTest(.{ .root_module = collections_test_mod });
    const run_collections_tests = b.addRunArtifact(collections_tests);

    const http_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/http.zig"),
        .target = target,
    });
    const http_tests = b.addTest(.{ .root_module = http_test_mod });
    const run_http_tests = b.addRunArtifact(http_tests);

    const web_server_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/web.zig"),
        .target = target,
    });
    const web_server_tests = b.addTest(.{ .root_module = web_server_test_mod });
    const run_web_server_tests = b.addRunArtifact(web_server_tests);

    const db_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/db.zig"),
        .target = target,
    });
    const db_tests = b.addTest(.{ .root_module = db_test_mod });
    const run_db_tests = b.addRunArtifact(db_tests);

    const cli_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/cli.zig"),
        .target = target,
    });
    const cli_tests = b.addTest(.{ .root_module = cli_test_mod });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    const terminal_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/terminal.zig"),
        .target = target,
    });
    const terminal_tests = b.addTest(.{ .root_module = terminal_test_mod });
    const run_terminal_tests = b.addRunArtifact(terminal_tests);

    const instructions_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/instructions.zig"),
        .target = target,
    });
    const instructions_tests = b.addTest(.{ .root_module = instructions_test_mod });
    const run_instructions_tests = b.addRunArtifact(instructions_tests);

    const compiler_test_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/compiler.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
            .{ .name = "instructions", .module = instructions_mod },
            .{ .name = "constant_pool", .module = constant_pool_mod },
        },
    });
    compiler_test_mod.linkLibrary(prism_lib);
    compiler_test_mod.addIncludePath(b.path("vendor/prism/include"));
    const compiler_tests = b.addTest(.{ .root_module = compiler_test_mod });
    const run_compiler_tests = b.addRunArtifact(compiler_tests);

    const constant_pool_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/constant_pool.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "value", .module = value_mod },
        },
    });
    const constant_pool_tests = b.addTest(.{ .root_module = constant_pool_test_mod });
    const run_constant_pool_tests = b.addRunArtifact(constant_pool_tests);

    const stack_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/stack.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "value", .module = value_mod },
        },
    });
    const stack_tests = b.addTest(.{ .root_module = stack_test_mod });
    const run_stack_tests = b.addRunArtifact(stack_tests);

    const frame_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/frame.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
        },
    });
    const frame_tests = b.addTest(.{ .root_module = frame_test_mod });
    const run_frame_tests = b.addRunArtifact(frame_tests);

    // `disassembler.zig` relatively imports `compiler.zig` (a sibling file in
    // `src/compiler/`), so this test module needs the same imports and Prism
    // linkage as `compiler_test_mod` for that file to compile.
    const disassembler_test_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/disassembler.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
            .{ .name = "instructions", .module = instructions_mod },
            .{ .name = "constant_pool", .module = constant_pool_mod },
        },
    });
    disassembler_test_mod.linkLibrary(prism_lib);
    disassembler_test_mod.addIncludePath(b.path("vendor/prism/include"));
    const disassembler_tests = b.addTest(.{ .root_module = disassembler_test_mod });
    const run_disassembler_tests = b.addRunArtifact(disassembler_tests);

    // `vm.zig` relatively imports `../compiler/compiler.zig` (for `Chunk`)
    // and `stack.zig` (a sibling in `src/vm/`). Its dedicated test module is
    // rooted at `src/vm_test_entry.zig` rather than `src/vm/vm.zig` itself:
    // rooting directly at `vm.zig` would make `src/vm/` the module's
    // boundary, and `vm.zig`'s `../compiler/compiler.zig` import would then
    // reach outside it. `src/vm_test_entry.zig` just re-imports `vm.zig`
    // under a `test {}` block so its tests still get discovered. Same
    // reasoning as `disassembler_test_mod` above for the imports/Prism
    // linkage `compiler.zig`'s own inline tests need.
    const vm_test_mod = b.createModule(.{
        .root_source_file = b.path("src/vm_test_entry.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
            .{ .name = "instructions", .module = instructions_mod },
            .{ .name = "constant_pool", .module = constant_pool_mod },
        },
    });
    vm_test_mod.linkSystemLibrary("ffi", .{});
    vm_test_mod.linkLibrary(prism_lib);
    vm_test_mod.addIncludePath(b.path("vendor/prism/include"));
    const ffi_fixture_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    ffi_fixture_mod.addCSourceFile(.{ .file = b.path("tests/ffi_fixture.c"), .flags = &.{"-std=c99"} });
    const ffi_fixture = b.addLibrary(.{ .name = "fola_ffi_fixture", .linkage = .dynamic, .root_module = ffi_fixture_mod });
    const ffi_options = b.addOptions();
    ffi_options.addOptionPath("path", ffi_fixture.getEmittedBin());
    vm_test_mod.addOptions("ffi_fixture", ffi_options);
    const native_fixture_mod = b.createModule(.{
        .root_source_file = b.path("examples/native_math.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "fola_ext", .module = b.createModule(.{ .root_source_file = b.path("src/vm/fola_ext.zig"), .target = target }) }},
    });
    const native_fixture = b.addLibrary(.{ .name = "native_math", .linkage = .dynamic, .root_module = native_fixture_mod });
    const native_options = b.addOptions();
    native_options.addOptionPath("path", native_fixture.getEmittedBin());
    vm_test_mod.addOptions("native_fixture", native_options);
    const native_tests = b.addTest(.{ .root_module = vm_test_mod, .filters = &.{"native extension"} });
    const native_step = b.step("test-extension", "Run native extension loading and registration tests");
    native_step.dependOn(&b.addRunArtifact(native_tests).step);
    const native_cli_tests = b.addSystemCommand(&.{"python3"});
    native_cli_tests.addFileArg(b.path("tests/native_extensions.py"));
    native_cli_tests.addArtifactArg(exe);
    native_cli_tests.addArg(b.graph.zig_exe);
    native_cli_tests.addFileArg(b.path("src/vm/fola_ext.zig"));
    native_cli_tests.addFileArg(b.path("examples/native_math.zig"));
    native_cli_tests.addFileArg(b.path("include/fola_ext.h"));
    native_step.dependOn(&native_cli_tests.step);
    const vm_tests = b.addTest(.{ .root_module = vm_test_mod });
    const run_vm_tests = b.addRunArtifact(vm_tests);
    const vm_step = b.step("test-vm", "Run the bytecode VM's unit and end-to-end tests, and the built-ins it shares with the tree-walker");
    vm_step.dependOn(&run_vm_tests.step);
    // The same tests with the VM's heap collecting on every allocation, so
    // a value the collector can't see gets freed while still in use.
    const run_vm_stress_tests = b.addRunArtifact(vm_tests);
    run_vm_stress_tests.setEnvironmentVariable("FOLA_GC_STRESS", "1");
    const vm_stress_step = b.step("test-vm-gc-stress", "Run the VM tests with a garbage collection on every allocation");
    vm_stress_step.dependOn(&run_vm_stress_tests.step);
    // The same concurrency tests on the bytecode VM.
    const vm_thread_tests = b.addTest(.{ .root_module = vm_test_mod, .filters = thread_test_filters });
    test_thread_step.dependOn(&b.addRunArtifact(vm_thread_tests).step);
    const ffi_tests = b.addTest(.{ .root_module = vm_test_mod, .filters = &.{"FFI"} });
    const ffi_step = b.step("test-ffi", "Run C FFI calls, structs, callbacks, and memory tests");
    ffi_step.dependOn(&b.addRunArtifact(ffi_tests).step);
    const exception_tests = b.addTest(.{
        .root_module = vm_test_mod,
        .filters = &.{ "begin rescue ensure", "retry reruns", "unmatched exception propagates", "exception globals and inheritance", "ensure runs on return" },
    });
    const exception_step = b.step("test-exceptions", "Run exception handling tests");
    exception_step.dependOn(&b.addRunArtifact(exception_tests).step);

    // `bench_e2e.zig` (VM-vs-tree-walker benchmarks) shares `vm_test_mod`'s
    // reasoning for being rooted outside `src/vm/`, but gets its own module
    // rather than folding into `vm_test_mod` for two reasons: it needs
    // `.optimize = optimize` explicitly set (the other test modules here
    // don't forward `-Doptimize`, which would leave benchmark numbers
    // meaningless in Debug), and its run step is wired to a separate `bench`
    // step below rather than the default `test` step, since fibonacci(35)
    // alone is ~29.8M recursive calls and would make `zig build test`
    // unacceptably slow.
    const bench_test_mod = b.createModule(.{
        .root_source_file = b.path("src/bench_test_entry.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
            .{ .name = "instructions", .module = instructions_mod },
            .{ .name = "constant_pool", .module = constant_pool_mod },
        },
    });
    bench_test_mod.linkSystemLibrary("ffi", .{});
    bench_test_mod.linkLibrary(prism_lib);
    bench_test_mod.addIncludePath(b.path("vendor/prism/include"));
    const bench_tests = b.addTest(.{ .root_module = bench_test_mod });
    const run_bench_tests = b.addRunArtifact(bench_tests);
    run_bench_tests.has_side_effects = true; // always rerun; these print timings each time
    const bench_step = b.step("bench", "Run VM vs tree-walker benchmarks (pass -Doptimize=ReleaseFast for meaningful numbers)");
    bench_step.dependOn(&run_bench_tests.step);

    // `e2e_test.zig` relatively imports `prism.zig`, `translator.zig`,
    // `compiler.zig`, and `disassembler.zig` (all siblings in
    // `src/compiler/`), so it needs the same imports and Prism linkage as
    // `compiler_test_mod`/`disassembler_test_mod` to compile.
    const e2e_test_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/e2e_test.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
            .{ .name = "instructions", .module = instructions_mod },
            .{ .name = "constant_pool", .module = constant_pool_mod },
        },
    });
    e2e_test_mod.linkLibrary(prism_lib);
    e2e_test_mod.addIncludePath(b.path("vendor/prism/include"));
    const e2e_tests = b.addTest(.{ .root_module = e2e_test_mod });
    const run_e2e_tests = b.addRunArtifact(e2e_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the run steps do not depend on one another, this will
    // make them run in parallel.
    const doc_test_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/doc_parser.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{.{ .name = "ast", .module = ast_mod }},
    });
    doc_test_mod.linkLibrary(prism_lib);
    doc_test_mod.addIncludePath(b.path("vendor/prism/include"));
    const doc_tests = b.addTest(.{ .root_module = doc_test_mod });
    const run_doc_tests = b.addRunArtifact(doc_tests);
    const generator_test_mod = b.createModule(.{
        .root_source_file = b.path("src/compiler/doc_generator.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{.{ .name = "ast", .module = ast_mod }},
    });
    generator_test_mod.linkLibrary(prism_lib);
    generator_test_mod.addIncludePath(b.path("vendor/prism/include"));
    const run_generator_tests = b.addRunArtifact(b.addTest(.{ .root_module = generator_test_mod }));
    const doc_cli_tests = b.addTest(.{ .root_module = exe_tests.root_module, .filters = &.{"doc CLI"} });
    const run_doc_cli_tests = b.addRunArtifact(doc_cli_tests);
    const doc_test_step = b.step("test-doc", "Run documentation extraction, generator and CLI tests");
    doc_test_step.dependOn(&run_generator_tests.step);
    doc_test_step.dependOn(&run_doc_cli_tests.step);
    doc_test_step.dependOn(&run_doc_tests.step);
    // Root-module tests whose names mention I18n (the e2e suite, which also
    // compiles `i18n.zig`'s unit tests in), plus the ICU binding and the
    // YAML codec translation files go through.
    const i18n_tests = b.addTest(.{ .root_module = mod, .filters = &.{ "I18n", "plural", "locale", "Accept-Language", "interpolation templates", "decimal", "currency", "localized strftime", "pattern substitution" } });
    const i18n_step = b.step("test-i18n", "Run internationalization, localization and ICU tests");
    i18n_step.dependOn(&b.addRunArtifact(i18n_tests).step);
    i18n_step.dependOn(&run_icu_tests.step);
    i18n_step.dependOn(&run_formats_tests.step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&native_cli_tests.step);
    test_step.dependOn(&spec_cli_tests.step);
    test_step.dependOn(&parity_tests.step);
    test_step.dependOn(&run_doc_tests.step);
    test_step.dependOn(&run_generator_tests.step);
    test_step.dependOn(&b.addRunArtifact(folagem_tests).step);
    test_step.dependOn(&b.addRunArtifact(registry_server_tests).step);
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_prism_tests.step);
    test_step.dependOn(&run_ast_tests.step);
    test_step.dependOn(&run_type_syntax_tests.step);
    test_step.dependOn(&run_type_inference_tests.step);
    test_step.dependOn(&run_whole_program_analysis_tests.step);
    test_step.dependOn(&run_type_checker_tests.step);
    test_step.dependOn(&run_translator_tests.step);
    test_step.dependOn(&run_value_tests.step);
    test_step.dependOn(&run_env_tests.step);
    test_step.dependOn(&run_eval_tests.step);
    test_step.dependOn(&run_intern_tests.step);
    test_step.dependOn(&run_inline_cache_tests.step);
    test_step.dependOn(&run_array_tests.step);
    test_step.dependOn(&run_hash_tests.step);
    test_step.dependOn(&run_string_tests.step);
    test_step.dependOn(&run_regexp_tests.step);
    test_step.dependOn(&run_file_tests.step);
    test_step.dependOn(&run_dir_tests.step);
    test_step.dependOn(&run_socket_tests.step);
    test_step.dependOn(&run_sqlite_tests.step);
    test_step.dependOn(&run_icu_tests.step);
    test_step.dependOn(&run_redis_tests.step);
    test_step.dependOn(&run_uri_tests.step);
    test_step.dependOn(&run_http_tests.step);
    test_step.dependOn(&run_web_server_tests.step);
    test_step.dependOn(&run_db_tests.step);
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_terminal_tests.step);
    test_step.dependOn(&run_time_tests.step);
    test_step.dependOn(&run_collections_tests.step);
    test_step.dependOn(&run_json_tests.step);
    test_step.dependOn(&run_formats_tests.step);
    test_step.dependOn(&run_date_tests.step);
    test_step.dependOn(&run_process_tests.step);
    test_step.dependOn(&run_instructions_tests.step);
    test_step.dependOn(&run_compiler_tests.step);
    test_step.dependOn(&run_constant_pool_tests.step);
    test_step.dependOn(&run_stack_tests.step);
    test_step.dependOn(&run_frame_tests.step);
    test_step.dependOn(&run_vm_tests.step);
    test_step.dependOn(&run_disassembler_tests.step);
    test_step.dependOn(&run_e2e_tests.step);

    // `zig build check-docs`: every public declaration in `src/vm/` has a
    // doc comment and every builtin method is on its reference page in
    // docs/ (see scripts/check_docs.py and docs/stdlib/README.md).
    const check_docs = b.addSystemCommand(&.{"python3"});
    check_docs.addFileArg(b.path("scripts/check_docs.py"));
    check_docs.addArg(b.pathFromRoot("."));
    check_docs.has_side_effects = true;
    const check_docs_step = b.step("check-docs", "Check that the runtime and standard library are fully documented");
    check_docs_step.dependOn(&check_docs.step);
    test_step.dependOn(&check_docs.step);

    // `zig build coverage`: line coverage of the runtime and standard
    // library (`src/vm/`) with kcov (https://github.com/SimonKagstrom/kcov).
    // Each test module below is rebuilt with the LLVM backend (kcov reads
    // DWARF line tables, which the self-hosted backend doesn't emit in a
    // form it understands), run under kcov into its own directory in
    // zig-out/coverage/, and the runs are merged into
    // zig-out/coverage/merged. `scripts/coverage_report.py` then prints a
    // per-file table and fails if the standard library is below
    // -Dcoverage-threshold percent (default 90). Open
    // zig-out/coverage/merged/index.html for the annotated sources.
    //
    // Zig compiles only the functions a test binary references, so code no
    // test reaches at all is absent from the denominator; the report counts
    // the lines of every function that is compiled into some test binary.
    const coverage_threshold = b.option([]const u8, "coverage-threshold", "Minimum standard library line coverage `zig build coverage` accepts, in percent (default: 90)") orelse "90";
    const coverage_step = b.step("coverage", "Measure runtime and standard library line coverage with kcov (writes zig-out/coverage/)");
    const coverage_root = b.getInstallPath(.prefix, "coverage");
    const coverage_modules = [_]struct { []const u8, *std.Build.Module }{
        .{ "root", mod },
        .{ "eval", eval_test_mod },
        .{ "vm", vm_test_mod },
        .{ "value", value_test_mod },
        .{ "env", env_test_mod },
        .{ "intern", intern_test_mod },
        .{ "inline_cache", inline_cache_test_mod },
        .{ "array", array_test_mod },
        .{ "hash", hash_test_mod },
        .{ "string", string_test_mod },
        .{ "regexp", regexp_test_mod },
        .{ "file", file_test_mod },
        .{ "dir", dir_test_mod },
        .{ "socket", socket_test_mod },
        .{ "sqlite", sqlite_test_mod },
        .{ "icu", icu_test_mod },
        .{ "redis", redis_test_mod },
        .{ "uri", uri_test_mod },
        .{ "time", time_test_mod },
        .{ "date", date_test_mod },
        .{ "process", process_test_mod },
        .{ "json", json_test_mod },
        .{ "formats", formats_test_mod },
        .{ "collections", collections_test_mod },
        .{ "http", http_test_mod },
        .{ "web", web_server_test_mod },
        .{ "db", db_test_mod },
        .{ "cli", cli_test_mod },
        .{ "terminal", terminal_test_mod },
        .{ "instructions", instructions_test_mod },
        .{ "constant_pool", constant_pool_test_mod },
        .{ "stack", stack_test_mod },
        .{ "frame", frame_test_mod },
    };
    const coverage_merge = b.addSystemCommand(&.{ "kcov", "--merge", b.pathJoin(&.{ coverage_root, "merged" }) });
    coverage_merge.has_side_effects = true;
    // kcov creates its output directory but not that directory's parent.
    const coverage_mkdir = b.addSystemCommand(&.{ "mkdir", "-p", coverage_root });
    coverage_mkdir.has_side_effects = true;
    for (coverage_modules) |entry| {
        const name, const module = entry;
        const out_dir = b.pathJoin(&.{ coverage_root, name });
        const cov_test = b.addTest(.{ .name = b.fmt("coverage-{s}", .{name}), .root_module = module, .use_llvm = true });
        const run = b.addSystemCommand(&.{ "kcov", b.fmt("--include-path={s}", .{b.pathFromRoot("src/vm")}), out_dir });
        run.addArtifactArg(cov_test);
        run.has_side_effects = true;
        run.step.dependOn(&coverage_mkdir.step);
        coverage_merge.addArg(out_dir);
        coverage_merge.step.dependOn(&run.step);
    }
    const coverage_report = b.addSystemCommand(&.{"python3"});
    coverage_report.addFileArg(b.path("scripts/coverage_report.py"));
    coverage_report.addArgs(&.{ b.pathJoin(&.{ coverage_root, "merged" }), coverage_threshold });
    coverage_report.has_side_effects = true;
    coverage_report.step.dependOn(&coverage_merge.step);
    coverage_step.dependOn(&coverage_report.step);

    // The WebAssembly runtime `fola build --target wasm32-wasi` bundles
    // scripts into, installed next to `fola` (where it looks for it).
    const wasm_runtime = addWasmRuntime(b, optimize, false);
    const web_runtime = addWasmRuntime(b, optimize, true);
    if (b.option(bool, "wasm", "Build and install the WebAssembly runtimes fola-wasi.wasm and fola-web.wasm (default: true)") orelse true) {
        b.getInstallStep().dependOn(&b.addInstallArtifact(wasm_runtime, .{}).step);
        b.getInstallStep().dependOn(&b.addInstallArtifact(web_runtime, .{}).step);
    }
    // The web playground, ready to serve: `zig build playground`, then
    // `python3 -m http.server -d zig-out/playground`.
    const playground = b.step("playground", "Assemble the web playground in zig-out/playground");
    const playground_dir: std.Build.InstallDir = .{ .custom = "playground" };
    playground.dependOn(&b.addInstallDirectory(.{ .source_dir = b.path("web/playground"), .install_dir = playground_dir, .install_subdir = "" }).step);
    playground.dependOn(&b.addInstallFileWithDir(b.path("web/fola.mjs"), playground_dir, "fola.mjs").step);
    playground.dependOn(&b.addInstallArtifact(web_runtime, .{ .dest_dir = .{ .override = playground_dir } }).step);

    // The test needs the assembled playground, so it runs from the install
    // prefix (zig-out/playground) after `playground` has filled it.
    const web_tests = b.addSystemCommand(&.{"python3"});
    web_tests.addFileArg(b.path("tests/web_runtime.py"));
    web_tests.addArtifactArg(exe);
    web_tests.addArtifactArg(web_runtime);
    web_tests.addArg(b.getInstallPath(playground_dir, ""));
    web_tests.step.dependOn(playground);
    web_tests.has_side_effects = true;
    const test_web = b.step("test-web", "Run the browser runtime, JS interop and playground tests (Node, plus headless Chrome when installed)");
    test_web.dependOn(&web_tests.step);
    test_step.dependOn(&web_tests.step);

    const wasi_tests = b.addSystemCommand(&.{"python3"});
    wasi_tests.addFileArg(b.path("tests/wasi_runtime.py"));
    wasi_tests.addArtifactArg(exe);
    wasi_tests.addArtifactArg(wasm_runtime);
    wasi_tests.has_side_effects = true;
    const test_wasi = b.step("test-wasi", "Compile Fola programs to WebAssembly and run them on a WASI host (wasmtime or Node)");
    test_wasi.dependOn(&wasi_tests.step);
    test_step.dependOn(&wasi_tests.step);

    // `folac`, the compiler: `fola build` defaulting to native executables.
    const folac = b.addExecutable(.{
        .name = "folac",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/folac_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "fola", .module = mod }},
        }),
    });
    folac.root_module.addAnonymousImport("fola_web_loader", .{ .root_source_file = b.path("web/fola.mjs") });
    b.installArtifact(folac);

    const aot_dep_tests = b.addSystemCommand(&.{"python3"});
    aot_dep_tests.addFileArg(b.path("tests/aot_dependencies.py"));
    aot_dep_tests.addArtifactArg(exe);
    aot_dep_tests.addArtifactArg(folac);
    aot_dep_tests.has_side_effects = true;
    const test_aot = b.step("test-aot", "Run AOT static dependency loader unit and end-to-end tests");
    test_aot.dependOn(&b.addRunArtifact(aot_loader_tests).step);
    test_aot.dependOn(&aot_dep_tests.step);
    test_step.dependOn(&aot_dep_tests.step);

    // The native runtimes folac builds executables on. `zig build` installs
    // this machine's debug ones (a quick compile); `zig build runtimes`
    // builds release and debug ones for every -Druntime-targets triple,
    // cross-compiling as needed.
    const runtime_targets = b.option([]const u8, "runtime-targets", "Targets `zig build runtimes` builds native runtimes for: Zig triples (x86_64-linux-musl, aarch64-macos, ...), `native` or `all`, comma-separated (default: native)") orelse "native";
    const runtimes = b.step("runtimes", "Build the native runtimes folac compiles programs onto, in zig-out/lib/fola/runtime (see -Druntime-targets)");
    // One install step per runtime, however many steps want it, so two
    // never write the same file.
    var installed: std.StringHashMapUnmanaged(*std.Build.Step.InstallArtifact) = .empty;
    const Runtimes = struct {
        fn get(owner: *std.Build, map: *std.StringHashMapUnmanaged(*std.Build.Step.InstallArtifact), triple: []const u8, release: bool) *std.Build.Step {
            const key = owner.fmt("{s}/{}", .{ triple, release });
            const entry = map.getOrPut(owner.allocator, key) catch @panic("OOM");
            if (!entry.found_existing) entry.value_ptr.* = addNativeRuntime(owner, triple, release);
            return &entry.value_ptr.*.step;
        }
    };
    for (runtimeTriples(b, runtime_targets)) |triple| {
        runtimes.dependOn(Runtimes.get(b, &installed, triple, true));
        runtimes.dependOn(Runtimes.get(b, &installed, triple, false));
    }
    if (b.option(bool, "runtimes", "Install this machine's debug native runtimes with the default step (default: true)") orelse true) {
        for (runtimeTriples(b, "native")) |triple| b.getInstallStep().dependOn(Runtimes.get(b, &installed, triple, false));
    }

    // Compiles programs with folac and runs them, from the install prefix
    // (where folac finds the runtimes), after `zig build runtimes`.
    const folac_tests = b.addSystemCommand(&.{"python3"});
    folac_tests.addFileArg(b.path("tests/native_build.py"));
    folac_tests.addArg(b.getInstallPath(.bin, "folac"));
    folac_tests.addArg(b.getInstallPath(.prefix, "lib/fola/runtime"));
    folac_tests.addFileArg(b.path("scripts/install.sh"));
    folac_tests.step.dependOn(b.getInstallStep());
    folac_tests.step.dependOn(runtimes);
    folac_tests.has_side_effects = true;
    const test_native = b.step("test-native", "Compile Fola programs into standalone native executables with folac and run them (builds this machine's release runtimes)");
    test_native.dependOn(&folac_tests.step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
}

/// The WebAssembly runtime: the interpreter built for `wasm32-wasi`
/// (`zig build wasm` -> `zig-out/bin/fola-wasi.wasm`). The `fola build`
/// command bundles a script into a copy of it.
///
/// With `browser`, it is the browser runtime instead (`zig build web` ->
/// `fola-web.wasm`): the same interpreter plus the `JS` module, which
/// imports its host functions from the `fola_js` namespace `web/fola.mjs`
/// provides, so it needs that loader (or another host implementing them).
fn addWasmRuntime(b: *std.Build, optimize: std.builtin.OptimizeMode, browser: bool) *std.Build.Step.Compile {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const wasm_optimize: std.builtin.OptimizeMode = if (optimize == .Debug) .ReleaseSmall else optimize;

    const fola_mod = addFolaModule(b, target, wasm_optimize);

    const options = b.addOptions();
    options.addOption(bool, "js", browser);
    const runtime = b.addExecutable(.{
        .name = if (browser) "fola-web" else "fola-wasi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm_main.zig"),
            .target = target,
            .optimize = wasm_optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "fola", .module = fola_mod },
                .{ .name = "runtime_options", .module = options.createModule() },
            },
        }),
    });
    // `fola build` finds the payload hooks by their export names; the
    // browser loader calls back into Fola through `fola_js_callback`.
    runtime.root_module.export_symbol_names = if (browser)
        &.{ "fola_payload_size", "fola_payload_copy", "fola_js_callback" }
    else
        &.{ "fola_payload_size", "fola_payload_copy" };
    const install = b.addInstallArtifact(runtime, .{});
    const wasm_step = if (browser)
        b.step("web", "Build the browser runtime, zig-out/bin/fola-web.wasm")
    else
        b.step("wasm", "Build the WebAssembly (WASI) runtime, zig-out/bin/fola-wasi.wasm");
    wasm_step.dependOn(&install.step);
    return runtime;
}

/// The interpreter (`src/root.zig` and the modules it shares by name) for
/// a runtime: compiled for `target`, with Prism but no system libraries.
fn addFolaModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const prism_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    prism_mod.addCSourceFiles(.{ .files = prism_sources, .flags = prism_cflags });
    prism_mod.addIncludePath(b.path("vendor/prism/include"));
    const prism_lib = b.addLibrary(.{ .linkage = .static, .name = "prism-runtime", .root_module = prism_mod });

    const ast_mod = b.createModule(.{ .root_source_file = b.path("src/compiler/ast.zig"), .target = target });
    const value_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/value.zig"),
        .target = target,
        .imports = &.{.{ .name = "ast", .module = ast_mod }},
    });
    const instructions_mod = b.createModule(.{ .root_source_file = b.path("src/vm/instructions.zig"), .target = target });
    const constant_pool_mod = b.createModule(.{
        .root_source_file = b.path("src/vm/constant_pool.zig"),
        .target = target,
        .imports = &.{.{ .name = "value", .module = value_mod }},
    });
    const fola_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ast", .module = ast_mod },
            .{ .name = "value", .module = value_mod },
            .{ .name = "instructions", .module = instructions_mod },
            .{ .name = "constant_pool", .module = constant_pool_mod },
        },
    });
    fola_mod.linkLibrary(prism_lib);
    fola_mod.addIncludePath(b.path("vendor/prism/include"));
    return fola_mod;
}

/// A native runtime, `fola-runtime`, for `triple` (see `src/native_main.zig`):
/// the interpreter `folac` copies into standalone executables. The release
/// flavour is ReleaseFast with its symbols stripped; the debug one keeps
/// them and Zig's safety checks. musl targets link fully statically. It is
/// installed as `lib/fola/runtime/<triple>/fola-runtime[-debug]`.
fn addNativeRuntime(b: *std.Build, triple: []const u8, release: bool) *std.Build.Step.InstallArtifact {
    const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch |err|
        std.debug.panic("-Druntime-targets: bad target '{s}': {t}", .{ triple, err });
    const target = b.resolveTargetQuery(query);
    const optimize: std.builtin.OptimizeMode = if (release) .ReleaseFast else .Debug;
    const runtime = b.addExecutable(.{
        .name = "fola-runtime",
        .linkage = if (target.result.abi.isMusl()) .static else null,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/native_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .strip = release,
            .imports = &.{.{ .name = "fola", .module = addFolaModule(b, target, optimize) }},
        }),
    });
    const ext = if (target.result.os.tag == .windows) ".exe" else "";
    return b.addInstallArtifact(runtime, .{
        .dest_dir = .{ .override = .{ .custom = b.fmt("lib/fola/runtime/{s}", .{triple}) } },
        .dest_sub_path = b.fmt("{s}{s}", .{ if (release) "fola-runtime" else "fola-runtime-debug", ext }),
        .pdb_dir = .disabled,
    });
}

/// The runtime triples `-Druntime-targets` names: a comma-separated list
/// of Zig triples, where `native` is this machine (with both libcs on
/// Linux) and `all` every target `folac` knows (`src/compiler/native.zig`).
fn runtimeTriples(b: *std.Build, spec: []const u8) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, spec, ", ");
    while (it.next()) |name| {
        if (std.mem.eql(u8, name, "all")) {
            list.appendSlice(b.allocator, &.{ "x86_64-linux-gnu", "x86_64-linux-musl", "aarch64-linux-gnu", "aarch64-linux-musl", "x86_64-macos", "aarch64-macos" }) catch @panic("OOM");
        } else if (std.mem.eql(u8, name, "native")) {
            const host = b.graph.host.result;
            const base = b.fmt("{t}-{t}", .{ host.cpu.arch, host.os.tag });
            if (host.os.tag == .linux) {
                list.appendSlice(b.allocator, &.{ b.fmt("{s}-gnu", .{base}), b.fmt("{s}-musl", .{base}) }) catch @panic("OOM");
            } else list.append(b.allocator, base) catch @panic("OOM");
        } else list.append(b.allocator, name) catch @panic("OOM");
    }
    return list.items;
}
