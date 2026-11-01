const std = @import("std");
const fola = @import("root.zig");

fn countExamples(group: *fola.spec.Group) !usize {
    var count: usize = 0;
    for (group.entries.items) |entry| switch (entry) {
        .example => count += 1,
        .group => |child| {
            try std.testing.expect(child.parent == group);
            count += try countExamples(child);
        },
    };
    return count;
}

fn check(source: []const u8, examples: usize, failures: usize, output: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = fola.ast.Ast.init(a);
    defer tree.deinit();
    const pa = fola.prism.pm_arena_new();
    defer fola.prism.pm_arena_free(pa);
    var report = try fola.prism.parseChecked(pa, source, a);
    defer report.deinit(a);
    try std.testing.expect(report.success());
    var trans = fola.translator.Translator.init(a, &tree, source);
    defer trans.deinit();
    const node = fola.translator.translate(&trans, report.root);
    try std.testing.expect(!trans.hasErrors());
    var env = fola.env.Environment.init(a, null);
    defer env.deinit();
    env.io = std.testing.io;
    var out: std.Io.Writer.Allocating = .init(a);
    _ = try fola.eval.eval(node, &env, a, &out.writer);
    // Registering groups must never run an example or a hook.
    try std.testing.expectEqualStrings("", out.written());
    const registered = env.spec_state.?;
    try std.testing.expect(registered.current == null);
    try std.testing.expect(registered.example == null);
    try std.testing.expect(!registered.running);
    var registered_examples: usize = 0;
    for (registered.roots.items) |group| {
        try std.testing.expect(group.parent == null);
        registered_examples += try countExamples(group);
    }
    try std.testing.expectEqual(examples, registered_examples);
    const result = try fola.spec.run(&env, a, &out.writer, false);
    try std.testing.expectEqual(examples, result.examples);
    try std.testing.expectEqual(failures, result.failures);
    try std.testing.expectEqualStrings(output, out.written());
    const again = try fola.spec.run(&env, a, &out.writer, false);
    try std.testing.expectEqual(result, again);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ output, output }), out.written());
}

test "FolaSpec acceptance: describe class and it blocks" {
    try check(
        \\class Calculator
        \\end
        \\describe Calculator do
        \\  it "adds two numbers" do
        \\    expect(1 + 1).to eq(2)
        \\  end
        \\end
    , 1, 0, "Calculator\n  PASS adds two numbers\n1 examples, 0 failures\n");
}

test "FolaSpec nested groups inherit hooks and helpers with isolated examples" {
    try check(
        \\describe "outer" do
        \\  let(:number) { 3 }
        \\  before { @events = [number] }
        \\  after { puts @events.join(",") }
        \\  context "inner" do
        \\    before(:each) { @events.push(4) }
        \\    after(:each) { @events.push(6) }
        \\    let(:number) { 2 }
        \\    it "first" do
        \\      expect(@events.join(",")).to eq("2,4")
        \\      @events.push(5)
        \\    end
        \\    describe "deep" do
        \\      it "fresh" do
        \\        expect(@events.join(",")).to eq("2,4")
        \\      end
        \\    end
        \\  end
        \\  it("sibling") { expect(number).to eq(3) }
        \\end
    , 3, 0, "outer\ninner\n2,4,5,6\n  PASS first\ndeep\n2,4,6\n  PASS fresh\n3\n  PASS sibling\n3 examples, 0 failures\n");
}

test "FolaSpec let is lazy memoizes nil and false and resets per example" {
    try check(
        \\describe "helpers" do
        \\  before { @count = 0 }
        \\  let(:unused) { raise "must stay lazy" }
        \\  let(:nothing) { @count += 1; nil }
        \\  let(:negative) { @count += 1; false }
        \\  let(:total) { nothing; nothing; negative; negative; @count }
        \\  it("one") { expect(total).to eq(2); expect(total).to eq(2) }
        \\  it("two") { expect(total).to eq(2) }
        \\end
    , 2, 0, "helpers\n  PASS one\n  PASS two\n2 examples, 0 failures\n");
}

test "FolaSpec subject supports named aliases inheritance overrides and implicit classes" {
    try check(
        \\class Calculator
        \\end
        \\describe Calculator do
        \\  it("implicit") { expect(subject.class).to eq(Calculator); expect(subject).to eq(subject) }
        \\  context "named" do
        \\    subject(:answer) { @calls += 1; 42 }
        \\    before { @calls = 0 }
        \\    it("aliases") { expect(answer).to eq(subject); expect(@calls).to eq(1) }
        \\    context "override" do
        \\      subject { 7 }
        \\      it("overrides") { expect(subject).to eq(7); expect(answer).to eq(42) }
        \\    end
        \\  end
        \\  it("default") { expect(subject.class).to eq(described_class) }
        \\end
    , 4, 0, "Calculator\n  PASS implicit\nnamed\n  PASS aliases\noverride\n  PASS overrides\n  PASS default\n4 examples, 0 failures\n");
}

test "FolaSpec all teardown hooks run after setup body and teardown failures" {
    try check(
        \\describe "outer" do
        \\  after { puts "outer cleanup" }
        \\  context "setup failure" do
        \\    before { raise "setup" }
        \\    after { puts "inner cleanup"; raise "cleanup" }
        \\    it("skipped body") { puts "must not run" }
        \\  end
        \\  context "body failure" do
        \\    after { puts "first registered" }
        \\    after { puts "last registered"; raise "cleanup" }
        \\    it("failure") { expect(1).to eq(2) }
        \\    it("later example") { expect(1).to eq(1) }
        \\  end
        \\end
    , 3, 3, "outer\nsetup failure\ninner cleanup\nouter cleanup\n  FAIL skipped body\n    RaisedException\nbody failure\nlast registered\nfirst registered\nouter cleanup\n  FAIL failure\n    RaisedException\nlast registered\nfirst registered\nouter cleanup\n  FAIL later example\n    RaisedException\n3 examples, 3 failures\n");
}

test "FolaSpec invalid declaration recursive helpers and recovery" {
    try check(
        \\describe "validation" do
        \\  let(:recursive) { recursive }
        \\  it "recursive" do
        \\    recursive
        \\  end
        \\  it "cannot register during execution" do
        \\    it("bad") { 1 }
        \\  end
        \\  it("continues") { expect(2).to eq(2) }
        \\end
    , 3, 2, "validation\n  FAIL recursive\n    RaisedException\n  FAIL cannot register during execution\n    RaisedException\n  PASS continues\n3 examples, 2 failures\n");
}
