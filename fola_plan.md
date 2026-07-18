# Fola Language - 1-Year Comprehensive Development Roadmap

A detailed, week-by-week plan for building Fola - a Ruby-like programming language implemented in Zig, leveraging Prism (a Ruby parser written in C) for parsing via Zig's C interoperability.

---

## Table of Contents

1. [Architecture Overview](#architecture-overview)
2. [Quarter 1: Core Language (Months 1-3)](#quarter-1-core-language-months-1-3)
3. [Quarter 2: Standard Library Foundation (Months 4-6)](#quarter-2-standard-library-foundation-months-4-6)
4. [Quarter 3: Advanced Features & Tooling (Months 7-9)](#quarter-3-advanced-features--tooling-months-7-9)
5. [Quarter 4: Ecosystem & Production (Months 10-12)](#quarter-4-ecosystem--production-months-10-12)
6. [Standard Library Specification](#standard-library-specification)
7. [Testing Strategy](#testing-strategy)
8. [Appendix: Complete File Structure](#appendix-complete-file-structure)

---

## Architecture Overview

```
+-------------------------------------------------------------+
|                    Fola Toolchain                            |
+-------------------------------------------------------------+
|  folac (compiler)  |  fola (interpreter/VM)  |  fola-test   |
+-------------------------------------------------------------+
|                    Standard Library                          |
|  Core | Collections | IO | Net | Crypto | JSON | Regex | ...|
+-------------------------------------------------------------+
|                    Runtime / VM                              |
|  GC | JIT | FFI | Threading | Error Handling                |
+-------------------------------------------------------------+
|                    Compiler Pipeline                         |
|  Prism Parser -> Fola AST -> Type Checker -> Bytecode -> VM  |
+-------------------------------------------------------------+
```

---

## Quarter 1: Core Language (Months 1-3)

### Month 1: Foundation & Parsing

#### Week 1: Project Setup & Prism Integration

**Goals:**
- Initialize Git repository with proper structure
- Set up build.zig with Prism C library compilation
- Create development environment (CI/CD with GitHub Actions)
- Write minimal C bindings for Prism core functions

**Prism Core API Functions to Bind:**
- pm_parser_init()
- pm_parser_parse()
- pm_node_destroy()
- pm_parser_free()
- pm_node_type() dispatcher
- pm_diagnostic_id_human()
- pm_node_id()

**Daily Tasks:**
- Day 1-2: Repository setup, build.zig configuration
- Day 3-4: Prism submodule integration, C compilation
- Day 5-7: Binding layer, first parse test (1 + 2)

**build.zig Configuration:**

Compile Prism as a static library, then link it with the main Fola executable. Prism requires specific C flags and include paths.

#### Week 2: AST Design & Memory Management

**Goals:**
- Design Fola's AST with arena allocation for efficient parsing
- Implement AST node types for literals, expressions, and statements
- Create AST printer/debugger
- Implement memory-safe node creation patterns

**Design Principles:**
1. Arena allocation - entire AST freed at once
2. Explicit ownership - no hidden references
3. Tagged unions - Zig's powerful union(enum) pattern
4. Immutable after construction

**Core AST Node Types:**

Literals: Integer (i64), Float (f64), String ([]const u8), Symbol ([]const u8), Boolean (bool), Nil

Expressions: Binary (op, left, right), Unary (op, operand), Call (receiver, method, args, block), Block (params, body), Assignment (name, value), Index (object, index), Range (start, end, inclusive)

Statements: If (condition, then, else, elsif), While (condition, body), For (vars, iterable, body), Return (value), Def (name, params, body), ClassDef (name, superclass, body), ModuleDef (name, body)

**AST Implementation (src/ast.zig):**

```zig
pub const Ast = struct {
    arena: std.heap.ArenaAllocator,
    root: *Expr,

    pub fn init(allocator: std.mem.Allocator) Ast {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .root = undefined,
        };
    }

    pub fn deinit(self: *Ast) void {
        self.arena.deinit();
    }

    pub fn allocator(self: *Ast) std.mem.Allocator {
        return self.arena.allocator();
    }
};

pub const BinOp = enum { add, sub, mul, div, mod, pow, eq, neq, lt, gt, leq, geq, and_, or_, bitwise_and, bitwise_or, bitwise_xor, lshift, rshift };

pub const UnOp = enum { neg, not, bitwise_not };

pub const Expr = union(enum) {
    integer: i64,
    float: f64,
    string: []const u8,
    symbol: []const u8,
    boolean: bool,
    nil,
    identifier: []const u8,
    binary: struct { op: BinOp, left: *Expr, right: *Expr },
    unary: struct { op: UnOp, operand: *Expr },
    call: struct { receiver: ?*Expr, method: []const u8, args: []*Expr, block: ?*Expr },
    block: struct { params: []Param, body: []*Expr },
    assign: struct { name: []const u8, value: *Expr },
    index: struct { object: *Expr, index: *Expr },
    range: struct { start: *Expr, end: *Expr, inclusive: bool },
    if_expr: struct {
        cond: *Expr,
        then_branch: []*Expr,
        elsif_branches: []ElsifBranch,
        else_branch: ?[]*Expr,
    },
    while_loop: struct { cond: *Expr, body: []*Expr },
    for_loop: struct { vars: []Param, iterable: *Expr, body: []*Expr },
    return_stmt: ?*Expr,
    def: struct { name: []const u8, params: []Param, body: []*Expr },
    class_def: struct { name: []const u8, superclass: ?[]const u8, body: []*Expr },
    module_def: struct { name: []const u8, body: []*Expr },
    array_literal: []*Expr,
    hash_literal: []HashPair,
};

pub const Param = struct { name: []const u8, default_value: ?*Expr };
pub const ElsifBranch = struct { cond: *Expr, body: []*Expr };
pub const HashPair = struct { key: *Expr, value: *Expr };
```

**Memory Strategy:**
- Arena allocator per compilation unit (entire file)
- All AST nodes allocated from arena
- Single deinit frees everything
- No individual node deallocation needed

**Daily Tasks:**
- Day 1-2: Design AST structure, define all node types
- Day 3-4: Implement AST creation helpers
- Day 5-6: Build AST printer for debugging
- Day 7: Memory stress tests, ensure no leaks

**Week 2 Milestone:**
```ruby
x = 1 + 2
```
Can be parsed into a clean AST and pretty-printed.

#### Week 3: Prism-to-Fola AST Translator

**Goals:**
- Implement recursive AST walker for Prism nodes
- Map Prism node types to Fola AST nodes
- Handle Ruby syntax subset that Fola supports
- Implement error reporting for unsupported features
- Build translation test suite

**Translation Strategy - Start with 15 core Prism node types:**
1. PM_INTEGER_NODE -> Integer literal
2. PM_FLOAT_NODE -> Float literal
3. PM_STRING_NODE -> String literal
4. PM_SYMBOL_NODE -> Symbol literal
5. PM_TRUE_NODE / PM_FALSE_NODE -> Boolean
6. PM_NIL_NODE -> Nil
7. PM_LOCAL_VARIABLE_READ_NODE -> Identifier
8. PM_LOCAL_VARIABLE_WRITE_NODE -> Assignment
9. PM_CALL_NODE -> Method call
10. PM_BINARY_NODE -> Binary expression
11. PM_UNARY_NODE -> Unary expression
12. PM_IF_NODE -> If statement
13. PM_WHILE_NODE -> While loop
14. PM_DEF_NODE -> Method definition
15. PM_PROGRAM_NODE -> Root node

**Translator Structure (src/translator.zig):**

```zig
pub const Translator = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    errors: std.ArrayList(TranslationError),

    pub fn translate(self: *Translator, prism_node: *c.pm_node_t) !*ast.Expr {
        const node_type = c.pm_node_type(prism_node);
        return switch (node_type) {
            .PM_INTEGER_NODE => self.translateInteger(prism_node),
            .PM_FLOAT_NODE => self.translateFloat(prism_node),
            .PM_STRING_NODE => self.translateString(prism_node),
            .PM_CALL_NODE => self.translateCall(prism_node),
            .PM_BINARY_NODE => self.translateBinary(prism_node),
            .PM_IF_NODE => self.translateIf(prism_node),
            .PM_DEF_NODE => self.translateDef(prism_node),
            .PM_PROGRAM_NODE => self.translateProgram(prism_node),
            else => {
                try self.errors.append(.{ .unsupported_node = node_type });
                return error.UnsupportedNode;
            },
        };
    }
};
```

**Daily Tasks:**
- Day 1-2: Set up translator skeleton, error types
- Day 3-4: Implement literal translations (int, float, string, bool, nil)
- Day 5-6: Implement expression translations (binary, unary, call)
- Day 7: Implement statement translations (if, while, def)

**Week 3 Milestone:**
```ruby
def greet(name)
  "hello, " + name
end

greet("world")
```
Successfully translates to Fola AST.

#### Week 4: Tree-Walking Interpreter - Part 1

**Goals:**
- Implement runtime value system
- Implement environment/scope management
- Implement expression evaluator
- Implement basic arithmetic and string operations
- Implement variable assignment and lookup

**Value System (src/value.zig):**

```zig
pub const Value = union(enum) {
    integer: i64,
    float: f64,
    string: []const u8,
    symbol: []const u8,
    boolean: bool,
    nil,
    array: std.ArrayList(Value),
    hash: std.StringHashMap(Value),
    object: *Object,
    function: *UserFunction,
    builtin: BuiltinFunction,

    pub fn isTruthy(self: Value) bool {
        return switch (self) {
            .boolean => |b| b,
            .nil => false,
            else => true,
        };
    }

    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .integer => "Integer",
            .float => "Float",
            .string => "String",
            .boolean => "Boolean",
            .nil => "NilClass",
            .array => "Array",
            .hash => "Hash",
            .object => |o| o.class.name,
            .function => "Proc",
            .builtin => "Builtin",
        };
    }
};
```

**Environment (src/env.zig):**

```zig
pub const Environment = struct {
    parent: ?*Environment,
    vars: std.StringHashMap(Value),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, parent: ?*Environment) Environment {
        return .{
            .parent = parent,
            .vars = std.StringHashMap(Value).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Environment) void {
        self.vars.deinit();
    }

    pub fn get(self: *Environment, name: []const u8) ?Value {
        if (self.vars.get(name)) |val| return val;
        if (self.parent) |parent| return parent.get(name);
        return null;
    }

    pub fn set(self: *Environment, name: []const u8, value: Value) !void {
        try self.vars.put(name, value);
    }
};
```

**Evaluator (src/eval.zig):**

```zig
pub fn eval(expr: *Expr, env: *Environment, allocator: std.mem.Allocator) !Value {
    return switch (expr.*) {
        .integer => |n| Value{ .integer = n },
        .float => |n| Value{ .float = n },
        .string => |s| Value{ .string = s },
        .boolean => |b| Value{ .boolean = b },
        .nil => Value.nil,
        .identifier => |name| env.get(name) orelse error.UndefinedVariable,
        .binary => |b| {
            const left = try eval(b.left, env, allocator);
            const right = try eval(b.right, env, allocator);
            return try evalBinary(b.op, left, right);
        },
        .assign => |a| {
            const val = try eval(a.value, env, allocator);
            try env.set(a.name, val);
            return val;
        },
        else => error.UnsupportedExpression,
    };
}
```

**Daily Tasks:**
- Day 1-2: Implement Value type and operations
- Day 3-4: Implement Environment with scope chain
- Day 5-6: Implement basic evaluator (literals, binary ops, variables)
- Day 7: Integration test - parse and evaluate simple arithmetic

**Week 4 Milestone:**
```ruby
x = 3
y = 4
puts x + y
```
Evaluates to 7 and prints it.

---

### Month 2: Interpreter Core

#### Week 5: Control Flow & Methods

**Goals:**
- Implement if/elsif/else control flow
- Implement while/until loops
- Implement method definitions and calls
- Implement return statements
- Implement blocks (basic closures)

**If Statement Semantics:**
Ruby-like truthiness: false and nil are falsy, everything else is truthy.

**Block Implementation:**
- Captured at definition site (lexical scoping)
- Parameters passed positionally
- Can access outer scope variables
- Return from block returns from enclosing method (non-local return)

**Method Call Resolution:**
1. Look up method in receiver's singleton class
2. Look up method in receiver's class
3. Walk up inheritance chain
4. Call method_missing if not found

**Week 5 Milestone:**
```ruby
def factorial(n)
  if n <= 1
    1
  else
    n * factorial(n - 1)
  end
end

puts factorial(5)
```
Evaluates to 120.

#### Week 6: Objects & Classes - Part 1

**Goals:**
- Implement class definitions
- Implement instance creation (new)
- Implement initialize method
- Implement instance variables (@var)
- Implement attr_reader, attr_writer, attr_accessor

**Object Model:**
Fola uses a simplified Ruby object model. Every value is an object with:
- A class pointer
- Instance variables (StringHashMap)
- Singleton methods (optional)

Classes are objects too:
- Class is an instance of Class
- Has superclass pointer
- Has method table (StringHashMap)

**Week 6 Milestone:**
```ruby
class Point
  attr_accessor :x, :y

  def initialize(x, y)
    @x = x
    @y = y
  end

  def distance(other)
    dx = @x - other.x
    dy = @y - other.y
    Math.sqrt(dx*dx + dy*dy)
  end
end

p1 = Point.new(0, 0)
p2 = Point.new(3, 4)
puts p1.distance(p2)
```
Evaluates to 5.0.

#### Week 7: Objects & Classes - Part 2

**Goals:**
- Implement inheritance (single inheritance)
- Implement method overriding
- Implement super calls
- Implement class methods (def self.method)
- Implement class instance variables
- Implement modules and include

**Inheritance Chain (MRO):**
1. Singleton class methods
2. Class methods
3. Included module methods (reverse include order)
4. Superclass methods
5. Continue up chain to BasicObject

**Week 7 Milestone:**
```ruby
class Animal
  def speak
    "some sound"
  end
end

class Dog < Animal
  def speak
    "woof"
  end
end

dog = Dog.new
puts dog.speak
```
Evaluates to "woof".

#### Week 8: Standard Types & Operations

**Goals:**
- Implement Array type with 20+ core methods
- Implement Hash type with 15+ core methods
- Implement String type with 20+ core methods
- Implement Range type
- Implement Symbol type

**Array Core Methods (25):**
[] (index), []= (assign), << (push), push, pop, shift, unshift, length, size, empty?, each, map, select, reject, include?, index, find, sort, reverse, uniq, join, split, first, last, sample, flatten, compact, reduce, inject

**Hash Core Methods (20):**
[] (key), []= (assign), keys, values, each, each_key, each_value, has_key?, has_value?, delete, clear, merge, merge!, to_a, to_h, length, size, empty?, fetch, dig

**String Core Methods (25):**
+ (concat), *, <<, length, size, empty?, [] (substring), []= (assign), upcase, downcase, capitalize, strip, lstrip, rstrip, split, join, include?, start_with?, end_with?, gsub, sub, tr, chomp, chop, reverse, to_i, to_f, to_s, inspect, intern

**Week 8 Milestone:**
```ruby
arr = [1, 2, 3, 4, 5]
result = arr.select { |n| n > 2 }.map { |n| n * n }.join(", ")
puts result
```
Evaluates to "9, 16, 25".

---

### Month 3: Bytecode VM & Performance

#### Week 9: Bytecode Design & Compiler

**Goals:**
- Design bytecode instruction set
- Implement AST-to-bytecode compiler
- Design constant pool
- Implement basic stack-based execution

**Bytecode Instruction Set (Initial 40 instructions):**

Stack Operations: PUSH_CONST (index), PUSH_LOCAL (index), PUSH_GLOBAL (index), PUSH_SELF, PUSH_NIL, PUSH_TRUE, PUSH_FALSE, POP, DUP, SWAP

Arithmetic: ADD, SUB, MUL, DIV, MOD, POW, NEGATE

Comparison: EQ, NEQ, LT, GT, LEQ, GEQ

Logical: AND, OR, NOT

Bitwise: BIT_AND, BIT_OR, BIT_XOR, LSHIFT, RSHIFT

Control Flow: JUMP (offset), JUMP_IF_FALSE (offset), JUMP_IF_TRUE (offset), RETURN

Variables: SET_LOCAL (index), SET_GLOBAL (index), GET_IVAR (index), SET_IVAR (index)

Calls: CALL (argc, has_block), CALL_METHOD (name_index, argc), YIELD (argc), RETURN_BLOCK

**Constant Pool:**
Stores immutable values referenced by index: Integers, Floats, Strings (interned), Symbols (interned), Method names, Class names

#### Week 10: VM Implementation - Part 1

**Goals:**
- Implement VM core loop
- Implement stack frame management
- Implement method call/return
- Implement local variable access

**VM Architecture:**
```
VM State:
- bytecode: []const u8
- constants: []Value
- stack: []Value (growable)
- frames: []CallFrame
- globals: StringHashMap(Value)
- ip: usize (instruction pointer)
- sp: usize (stack pointer)
```

**Call Frame:**
```
CallFrame:
- function: *UserFunction
- ip: usize (saved instruction pointer)
- bp: usize (base pointer - stack frame start)
- block: ?*Block
- self: Value
```

**Execution Loop:**
```zig
while (vm.ip < vm.bytecode.len) {
    const opcode = vm.readOp();
    switch (opcode) {
        .PUSH_CONST => vm.push(vm.constants[vm.readByte()]),
        .ADD => {
            const b = vm.pop();
            const a = vm.pop();
            vm.push(try Value.add(a, b));
        },
        .CALL => {
            const argc = vm.readByte();
            const args = vm.stack[vm.sp - argc .. vm.sp];
            const receiver = vm.stack[vm.sp - argc - 1];
            const result = try vm.callMethod(receiver, args);
            vm.sp -= argc + 1;
            vm.push(result);
        },
        .RETURN => return vm.pop(),
    }
}
```

#### Week 11: VM Implementation - Part 2

**Goals:**
- Implement class method dispatch
- Implement inheritance chain walking
- Implement block/yield mechanism
- Implement exception handling (begin/rescue/ensure)
- Implement garbage collection hooks

**Method Dispatch:**
```zig
pub fn dispatchMethod(vm: *VM, receiver: Value, method_name: []const u8, args: []Value) !Value {
    const class = receiver.getClass();
    var current_class = class;

    while (current_class) |cls| {
        if (cls.methods.get(method_name)) |method| {
            return try vm.callMethod(method, receiver, args);
        }
        // Check included modules
        for (cls.included_modules) |mod| {
            if (mod.methods.get(method_name)) |method| {
                return try vm.callMethod(method, receiver, args);
            }
        }
        current_class = cls.superclass;
    }

    // method_missing fallback
    if (class.methods.get("method_missing")) |method| {
        var extended_args = try vm.allocator.alloc(Value, args.len + 1);
        extended_args[0] = Value{ .symbol = method_name };
        @memcpy(extended_args[1..], args);
        return try vm.callMethod(method, receiver, extended_args);
    }

    return error.MethodNotFound;
}
```

#### Week 12: VM Optimization & GC Foundation

**Goals:**
- Implement mark-and-sweep garbage collector
- Implement object allocation tracking
- Implement string interning
- Implement inline caching for method calls
- Performance benchmarking against tree-walker

**Garbage Collector Design:**
```zig
pub const GC = struct {
    heap: std.ArrayList(*Object),
    gray_stack: std.ArrayList(*Object),
    bytes_allocated: usize,
    next_gc: usize,

    pub fn collect(self: *GC) void {
        // Mark roots (globals, stack, frames)
        self.markRoots();

        // Trace references
        while (self.gray_stack.items.len > 0) {
            const obj = self.gray_stack.pop();
            self.blackenObject(obj);
        }

        // Sweep unmarked objects
        self.sweep();

        // Adjust threshold
        self.next_gc = self.bytes_allocated * 2;
    }
};
```

**Week 12 Milestone:**
The factorial(20) benchmark runs 10x faster in bytecode VM than tree-walker.

---

## Quarter 2: Standard Library Foundation (Months 4-6)

### Month 4: Core Standard Library

#### Week 13: Kernel & Object Classes

**Goals:**
- Implement Kernel module with core methods
- Implement Object class with universal methods
- Implement Class class introspection
- Implement Method and UnboundMethod classes
- Implement Binding class

**Kernel Methods (30):**
puts, print, p, pp (pretty print), sprintf, format, raise, fail, exit, abort, at_exit, loop, open, rand, srand, sleep, exec, fork, spawn, system, backtick, eval, binding, caller, caller_locations, catch, throw, warn, puts, printf

**Object Methods (20):**
class, singleton_class, nil?, is_a?, kind_of?, instance_of?, tap, then, yield_self, dup, clone, freeze, frozen?, taint, untaint, tainted?, trust, untrust, untrusted?, methods, singleton_methods, instance_variables, instance_variable_get, instance_variable_set, instance_variable_defined?, remove_instance_variable, send, __send__, public_send, method, define_singleton_method, respond_to?, respond_to_missing?

**Class Methods (15):**
new, allocate, superclass, ancestors, included_modules, include?, name, to_s, inspect, constants, const_get, const_set, const_defined?, const_missing, class_variables, class_variable_get, class_variable_set, remove_class_variable, instance_methods, public_instance_methods, protected_instance_methods, private_instance_methods, define_method, undef_method, remove_method, alias_method, method_defined?, public_method_defined?, private_method_defined?, protected_method_defined?

#### Week 14: Numeric Types

**Goals:**
- Implement Integer class with full method set
- Implement Float class with full method set
- Implement Numeric abstract class
- Implement Math module
- Implement Random class
- Implement Complex and Rational (basic)

**Integer Methods (25):**
to_i, to_int, to_f, to_s, to_sym, chr, ord, ceil, floor, truncate, round, abs, magnitude, +@, -@, ~, **, +, -, *, /, %, div, divmod, fdiv, modulo, remainder, <=>, <<, >>, &, |, ^, ~, [], even?, odd?, zero?, nonzero?, finite?, infinite?, nan?, positive?, negative?, succ, next, pred, upto, downto, times, step, gcd, lcm, gcdlcm

**Float Methods (20):**
to_i, to_int, to_f, to_s, to_r, ceil, floor, truncate, round, abs, magnitude, +@, -@, **, +, -, *, /, %, <=>, finite?, infinite?, nan?, zero?, nonzero?, positive?, negative?

**Math Module (30 constants + functions):**
PI, E, constants
sqrt, cbrt, exp, log, log2, log10, sin, cos, tan, asin, acos, atan, atan2, sinh, cosh, tanh, asinh, acosh, atanh, hypot, erf, erfc, gamma, lgamma, frexp, ldexp

**Random Class:**
new, rand, bytes, seed, DEFAULT

#### Week 15: String & Symbol

**Goals:**
- Implement complete String class (50+ methods)
- Implement StringIO class
- Implement Symbol class
- Implement Encoding class (basic)
- Implement Regexp class (basic patterns)

**String Methods (50):**
Encoding-aware operations, Unicode support, grapheme cluster handling

Core: bytes, bytesize, length, size, empty?, +, *, <<, <=>, ==, =~, [], []=, capitalize, capitalize!, casecmp, casecmp?, center, chars, chomp, chomp!, chop, chop!, chr, clear, concat, count, crypt, delete, delete!, downcase, downcase!, dump, each_byte, each_char, each_codepoint, each_grapheme_cluster, each_line, encode, encoding, end_with?, eql?, force_encoding, getbyte, gsub, gsub!, hash, hex, include?, index, insert, inspect, intern, lines, ljust, lstrip, lstrip!, match, match?, next, next!, oct, ord, partition, prepend, replace, reverse, reverse!, rindex, rjust, rpartition, rstrip, rstrip!, scan, scrub, scrub!, setbyte, shellescape, shellsplit, squeeze, squeeze!, start_with?, strip, strip!, sub, sub!, succ, succ!, sum, swapcase, swapcase!, to_c, to_f, to_i, to_r, to_s, to_str, tr, tr!, tr_s, tr_s!, undump, unicode_normalize, unicode_normalize!, unicode_normalized?, unpack, unpack1, upcase, upcase!, upto, valid_encoding?

**Regexp Methods (20):**
new, compile, quote, escape, try_convert, match, match?, =~, ===, ~, source, options, named_captures, names, ~, casefold?, encoding, fixed_encoding?, inspect, to_s

#### Week 16: Array & Hash Collections

**Goals:**
- Implement complete Array class (60+ methods)
- Implement complete Hash class (40+ methods)
- Implement Set class (basic)
- Implement Enumerable module
- Implement Comparable module

**Array Methods (60):**
&, *, +, -, <<, <=>, ==, [], []=, all?, any?, append, assoc, at, bsearch, bsearch_index, clear, collect, collect!, combination, compact, compact!, concat, count, cycle, delete, delete_at, delete_if, difference, dig, drop, drop_while, each, each_index, empty?, eql?, fetch, fill, filter, filter!, find_index, first, flatten, flatten!, hash, include?, index, initialize_copy, insert, inspect, intersect?, intersection, join, keep_if, last, length, map, map!, max, min, minmax, none?, one?, pack, permutation, pop, prepend, product, push, rassoc, reject, reject!, repeated_combination, repeated_permutation, replace, reverse, reverse!, reverse_each, rindex, rotate, rotate!, sample, select, select!, shift, shuffle, shuffle!, size, slice, slice!, sort, sort!, sort_by!, sum, take, take_while, to_a, to_ary, to_h, to_s, transpose, union, uniq, uniq!, unshift, values_at, zip, |

**Hash Methods (40):**
==, [], []=, all?, any?, assoc, clear, compact, compact!, compare_by_identity, compare_by_identity?, default, default=, default_proc, default_proc=, delete, delete_if, dig, each, each_key, each_pair, each_value, empty?, eql?, except, fetch, fetch_values, filter, filter!, flatten, has_key?, has_value?, hash, include?, inspect, invert, keep_if, key, key?, keys, length, merge, merge!, rassoc, rehash, reject, reject!, replace, select, select!, shift, size, slice, store, to_a, to_h, to_hash, to_proc, to_s, transform_keys, transform_keys!, transform_values, transform_values!, update, value?, values, values_at

**Enumerable Module (30):**
all?, any?, chain, chunk, chunk_while, collect, collect_concat, count, cycle, detect, drop, drop_while, each_cons, each_entry, each_slice, each_with_index, each_with_object, entries, filter, filter_map, find, find_all, first, flat_map, grep, grep_v, group_by, include?, inject, lazy, map, max, max_by, member?, min, min_by, minmax, minmax_by, none?, one?, partition, reduce, reject, reverse_each, select, slice_after, slice_before, slice_when, sort, sort_by, sum, take, take_while, tally, tally_by, to_a, to_h, uniq

---

### Month 5: I/O & System

#### Week 17: File & Directory I/O

**Goals:**
- Implement File class
- Implement Dir class
- Implement FileTest module
- Implement FileUtils module (basic)
- Implement Pathname class (basic)
- Implement Tempfile class

**File Class Methods (40):**
atime, basename, binread, binwrite, birthtime, blockdev?, chardev?, chmod, chown, ctime, delete, directory?, dirname, empty?, executable?, executable_real?, exist?, exists?, expand_path, extname, file?, fnmatch, fnmatch?, ftype, grpowned?, identical?, join, lchmod, lchown, link, lstat, mtime, new, open, owned?, path, pipe?, readable?, readable_real?, readlink, realdirpath, realpath, rename, setgid?, setuid?, size, size?, socket?, split, stat, sticky?, symlink, symlink?, to_path, truncate, umask, unlink, utime, world_readable?, world_writable?, writable?, writable_real?, write, zero?

**Dir Class Methods (20):**
[], chdir, chroot, delete, each, empty?, entries, exist?, exists?, foreach, getwd, glob, home, mkdir, new, open, pwd, rmdir, unlink

#### Week 18: Network I/O

**Goals:**
- Implement Socket class (basic TCP/UDP)
- Implement TCPServer/TCPSocket
- Implement UDPSocket
- Implement URI class
- Implement Net::HTTP module (basic)
- Implement OpenSSL::SSL (basic wrapping)

**Socket API:**
```ruby
# TCP Client
socket = TCPSocket.new("example.com", 80)
socket.write("GET / HTTP/1.0

")
response = socket.read

# TCP Server
server = TCPServer.new(8080)
loop do
  client = server.accept
  client.puts "Hello!"
  client.close
end
```

**URI Class:**
parse, encode, decode, encode_www_form, decode_www_form, split, join, regexp

Components: scheme, userinfo, host, port, path, query, fragment

**Net::HTTP:**
get, post, put, delete, head, options, trace, request, start, new, get_response, post_form

#### Week 19: Time & Date

**Goals:**
- Implement Time class
- Implement Date class
- Implement DateTime class
- Implement Process class (basic)
- Implement ENV object

**Time Class (30 methods):**
at, now, new, local, gm, utc, mktime, to_i, to_f, to_s, inspect, year, month, day, wday, yday, hour, min, sec, usec, nsec, zone, utc?, gmt?, dst?, isdst, utc_offset, gmtime, localtime, ctime, asctime, strftime, +, -, <=>, eql?, hash, to_a, to_r, round, ceil, floor

**Date/DateTime:**
civil, commercial, gregorian, julian, new, ordinal, parse, strptime, valid?, ajd, amjd, cwday, cweek, cwyear, day, day_fraction, england, gregorian?, italy, julian?, ld, mday, mon, month, new_start, newsg, nth_kday, os?, start, step, wday, yday, year

#### Week 20: Process & System Integration

**Goals:**
- Implement Process class
- Implement Signal module
- Implement ENV (environment variables)
- Implement ARGV (command line arguments)
- Implement __END__ and DATA
- Implement require/load mechanism
- Implement $LOAD_PATH management

**Process Methods (25):**
abort, daemon, detach, egid, egid=, euid, euid=, exec, exit, exit!, fork, getpgid, getpgrp, getpriority, getsid, gid, gid=, groups, groups=, initgroups, kill, maxgroups, maxgroups=, pid, ppid, setpgid, setpgrp, setpriority, setsid, spawn, times, uid, uid=, wait, wait2, waitall, waitpid, waitpid2

**Signal Handling:**
trap, list, signame, signm, names

---

### Month 6: Advanced Collections & Data

#### Week 21: Advanced Array & Hash Operations

**Goals:**
- Implement lazy enumerators
- Implement sorted data structures
- Implement priority queues (Heap)
- Implement LRU cache
- Implement Trie data structure

**Lazy Enumerator:**
```ruby
(1..Float::INFINITY).lazy
  .map { |n| n * n }
  .select { |n| n > 100 }
  .first(5)
# => [121, 144, 169, 196, 225]
```

#### Week 22: JSON & YAML

**Goals:**
- Implement JSON parser and generator
- Implement YAML parser and generator (basic)
- Implement CSV parser and generator
- Implement INI/config file parser

**JSON API:**
```ruby
require 'json'

# Parse
obj = JSON.parse('{"name": "Fola", "version": 1.0}')

# Generate
json = JSON.generate({name: "Fola", version: 1.0})
json = {name: "Fola"}.to_json
```

**JSON Implementation:**
- Streaming parser for large documents
- Custom object serialization via to_json
- Pretty printing options
- Symbol/String key handling

#### Week 23: Regular Expressions

**Goals:**
- Complete Regexp engine implementation
- Implement MatchData class
- Implement String regex integration
- Implement named capture groups
- Implement lookahead/lookbehind

**Regexp Engine:**
- NFA-based matching (Thompson's construction)
- Backreference support
- Unicode property classes
- POSIX bracket expressions

#### Week 24: Database & Persistence

**Goals:**
- Implement DBM/SDBM key-value store
- Implement PStore (persistent object store)
- Implement Marshal (object serialization)
- Implement basic SQLite binding via FFI
- Implement Redis client (basic)

**Marshal:**
```ruby
data = {name: "Fola", features: ["fast", "ruby-like"]}
serialized = Marshal.dump(data)
restored = Marshal.load(serialized)
```

---

## Quarter 3: Advanced Features & Tooling (Months 7-9)

### Month 7: Type System & Safety

#### Week 25: Optional Type Checker

**Goals:**
- Design gradual type system
- Implement type inference engine
- Implement type annotations syntax
- Implement type checking pass
- Generate type error messages

**Type Syntax:**
```ruby
# Type annotations (optional, Ruby 3+ style)
def greet(name: String) -> String
  "Hello, #{name}"
end

# Variable types
x: Integer = 10
arr: Array[String] = ["a", "b"]

# Union types
def process(value: Integer | String)
  # ...
end

# Nilable types
def find_user(id: Integer) -> User | Nil
  # ...
end
```

#### Week 26: Pattern Matching

**Goals:**
- Implement case/in pattern matching (Ruby 2.7+)
- Implement array destructuring
- Implement hash destructuring
- Implement guard clauses
- Implement find pattern

**Pattern Matching:**
```ruby
case [0, 1]
in [a, b]
  puts "matched: #{a}, #{b}"
end

case {status: 200, body: "OK"}
in {status: 200, body:}
  puts "Success: #{body}"
in {status: 404}
  puts "Not found"
end
```

#### Week 27: Concurrency Primitives

**Goals:**
- Implement Thread class
- Implement Mutex class
- Implement ConditionVariable
- Implement Queue class
- Implement Fiber class (coroutines)
- Implement Ractor-like actor model (experimental)

**Thread API:**
```ruby
thread = Thread.new do
  puts "Running in parallel"
  sleep 1
  42
end

result = thread.value  # blocks until thread completes
puts result  # => 42
```

**Fiber API:**
```ruby
fiber = Fiber.new do
  puts "Start"
  Fiber.yield 1
  puts "Resume"
  Fiber.yield 2
  puts "End"
  3
end

puts fiber.resume  # => 1
puts fiber.resume  # => 2
puts fiber.resume  # => 3
```

#### Week 28: Error Handling & Debugging

**Goals:**
- Implement Exception hierarchy
- Implement begin/rescue/ensure/retry
- Implement $! and $@ special variables
- Implement caller backtraces
- Implement binding.irb equivalent
- Implement debugger hooks

**Exception Hierarchy:**
```
Exception
  NoMemoryError
  ScriptError
    LoadError
    NotImplementedError
    SyntaxError
  SecurityError
  SignalException
    Interrupt
  StandardError
    ArgumentError
    EncodingError
    FiberError
    IOError
      EOFError
    IndexError
    KeyError
    NameError
      NoMethodError
    RangeError
    RegexpError
    RuntimeError
    SystemCallError
    ThreadError
    TypeError
    ZeroDivisionError
  SystemExit
  SystemStackError
```

---

### Month 8: Developer Tooling

#### Week 29: REPL (Read-Eval-Print Loop)

**Goals:**
- Implement interactive fola shell
- Implement command history (readline)
- Implement syntax highlighting
- Implement auto-completion
- Implement multi-line input handling
- Implement help system

**REPL Features:**
- Tab completion for methods and variables
- History search (Ctrl+R)
- Colorized output
- Pretty printing
- Load and execute files
- Inspect object state

#### Week 30: Package Manager (Folagems)

**Goals:**
- Design package format (folagem)
- Implement folagem install/uninstall
- Implement dependency resolution
- Implement version constraint parsing
- Implement registry API
- Implement lockfile generation

**Folagem CLI:**
```bash
folagem init              # Create new package
folagem install           # Install dependencies
folagem install http      # Install specific package
folagem update            # Update dependencies
folagem publish           # Publish to registry
folagem search json       # Search packages
```

**Package Structure:**
```
my_package/
  fola.gemspec           # Package metadata
  lib/
    my_package.fola      # Main entry point
  test/
    test_my_package.fola
  README.md
  LICENSE
```

#### Week 31: Documentation Generator

**Goals:**
- Implement RDoc-style documentation extraction
- Implement YARD-style type annotations
- Generate HTML documentation
- Generate markdown documentation
- Cross-reference generation
- Search index generation

**Documentation Format:**
```ruby
# Calculates the factorial of a number
#
# @param n [Integer] the number to calculate factorial for
# @return [Integer] the factorial result
# @raise [ArgumentError] if n is negative
# @example
#   factorial(5) # => 120
def factorial(n)
  # ...
end
```

#### Week 32: Testing Framework (FolaSpec)

**Goals:**
- Implement RSpec-like testing DSL
- Implement Minitest-style assertions
- Implement test runner
- Implement mocking/stubbing
- Implement code coverage tracking
- Implement benchmark integration

**FolaSpec DSL:**
```ruby
require 'folaspec'

describe Calculator do
  let(:calc) { Calculator.new }

  describe "#add" do
    it "returns the sum of two numbers" do
      expect(calc.add(2, 3)).to eq(5)
    end

    it "handles negative numbers" do
      expect(calc.add(-1, -2)).to eq(-3)
    end
  end

  context "with floating point" do
    it "is approximately equal" do
      expect(calc.add(0.1, 0.2)).to be_within(0.001).of(0.3)
    end
  end
end
```

---

### Month 9: FFI & Native Integration

#### Week 33: C FFI Foundation

**Goals:**
- Implement FFI module using Zig's @cImport
- Implement function pointer calling
- Implement struct mapping
- Implement callback mechanisms
- Implement memory buffer sharing

**FFI API:**
```ruby
require 'ffi'

module LibC
  extend FFI::Library
  ffi_lib 'c'

  attach_function :getpid, [], :int
  attach_function :getenv, [:string], :string
  attach_function :malloc, [:size_t], :pointer
  attach_function :free, [:pointer], :void
end

puts LibC.getpid
```

#### Week 34: Zig Native Extensions

**Goals:**
- Implement native extension loading
- Implement Zig compilation pipeline
- Implement value marshalling between Fola and Zig
- Implement extension API for standard types
- Create example native extensions

**Extension Structure:**
```zig
// my_extension.zig
const fola = @import("fola_ext");

export fn init() void {
    const MyClass = fola.Class.define("MyExtension");
    MyClass.defineMethod("fastOperation", fastOperation);
}

fn fastOperation(self: fola.Value, args: []fola.Value) fola.Value {
    // Direct Zig implementation
    return fola.Value.integer(42);
}
```

#### Week 35: WebAssembly Target

**Goals:**
- Implement WASM compilation target
- Implement WASI runtime support
- Implement browser-compatible output
- Implement JS interop bindings
- Create web playground

**WASI API:**
```ruby
# Fola code compiled to WASM
require 'wasi'

file = WASI::File.open("/tmp/test.txt", "w")
file.puts "Hello from Fola WASM!"
file.close
```

#### Week 36: Performance Profiling

**Goals:**
- Implement built-in profiler
- Implement memory profiler
- Implement flame graph generation
- Implement allocation tracking
- Implement hotspot detection

**Profiler API:**
```ruby
require 'profile'

Profile.start
# ... code to profile ...
Profile.stop
Profile.print_report
```

---

## Quarter 4: Ecosystem & Production (Months 10-12)

### Month 10: Web Framework & Networking

#### Week 37: HTTP Server (Fola::Web)

**Goals:**
- Implement Rack-like interface
- Implement HTTP request/response parsing
- Implement routing DSL
- Implement middleware chain
- Implement template engine (ERB-like)
- Implement WebSocket support

**Web Framework:**
```ruby
require 'fola/web'

class MyApp < Fola::Web::Application
  get "/" do
    "Hello, World!"
  end

  get "/users/:id" do |params|
    user = User.find(params[:id])
    render "user/show", user: user
  end

  post "/users" do |params|
    user = User.create(params[:user])
    redirect "/users/#{user.id}"
  end
end

MyApp.run(port: 8080)
```

#### Week 38: Database ORM (Fola::DB)

**Goals:**
- Implement ActiveRecord-like ORM
- Implement query builder
- Implement migration system
- Implement association macros
- Implement validation framework
- Implement connection pooling

**ORM DSL:**
```ruby
require 'fola/db'

class User < Fola::DB::Model
  has_many :posts
  belongs_to :team, optional: true

  validates :email, presence: true, format: /@/
  validates :age, numericality: { greater_than: 0 }

  scope :active, -> { where(status: "active") }
  scope :recent, -> { where("created_at > ?", 7.days.ago) }
end

# Usage
user = User.create(email: "test@example.com", age: 25)
users = User.active.recent.limit(10).to_a
```

#### Week 39: CLI Framework

**Goals:**
- Implement Thor-like CLI framework
- Implement option parsing
- Implement subcommand support
- Implement shell completion generation
- Implement terminal UI components
- Implement progress bars and spinners

**CLI Framework:**
```ruby
require 'fola/cli'

class MyCLI < Fola::CLI::Base
  desc "greet NAME", "Greet someone"
  option :formal, type: :boolean, default: false
  option :times, type: :numeric, default: 1
  def greet(name)
    greeting = options[:formal] ? "Good day" : "Hello"
    options[:times].times do
      puts "#{greeting}, #{name}!"
    end
  end
end

MyCLI.start(ARGV)
```

#### Week 40: Background Jobs

**Goals:**
- Implement Sidekiq-like job processor
- Implement Redis-backed queues
- Implement job scheduling
- Implement retry logic with exponential backoff
- Implement dead letter queue
- Implement job monitoring dashboard

**Job System:**
```ruby
require 'fola/jobs'

class EmailJob < Fola::Jobs::Base
  queue_as :default

  def perform(user_id, template)
    user = User.find(user_id)
    EmailService.send(user, template)
  end
end

# Enqueue
EmailJob.perform_async(123, "welcome")
EmailJob.perform_in(1.hour, 123, "reminder")
```

---

### Month 11: Production Readiness

#### Week 41: Compilation & Distribution

**Goals:**
- Implement standalone executable compilation
- Implement static linking
- Implement cross-compilation support
- Implement binary stripping/optimization
- Implement UPX compression integration
- Create installer scripts

**Compilation:**
```bash
folac --target x86_64-linux --release --static -o myapp myapp.fola
folac --target aarch64-macos --release -o myapp-mac myapp.fola
folac --target wasm32-wasi -o myapp.wasm myapp.fola
```

#### Week 42: Logging & Observability

**Goals:**
- Implement structured logging framework
- Implement log level management
- Implement log rotation
- Implement OpenTelemetry integration
- Implement metrics collection
- Implement health check endpoints

**Logging:**
```ruby
require 'fola/logger'

logger = Fola::Logger.new("myapp")
logger.info "Starting up", version: "1.0.0", env: "production"

# Structured output:
# {"timestamp":"2024-01-15T10:30:00Z","level":"INFO","message":"Starting up","version":"1.0.0","env":"production"}
```

#### Week 43: Security Features

**Goals:**
- Implement sandbox mode
- Implement taint checking
- Implement safe level restrictions
- Implement cryptographic primitives
- Implement secure random generation
- Implement constant time comparison

**Crypto Module:**
```ruby
require 'fola/crypto'

# Hashing
digest = Fola::Crypto::SHA256.digest("hello")
hex = Fola::Crypto::SHA256.hexdigest("hello")

# HMAC
hmac = Fola::Crypto::HMAC.digest("sha256", key, message)

# Password hashing (Argon2)
hash = Fola::Crypto::Password.hash("password")
Fola::Crypto::Password.verify("password", hash) # => true
```

#### Week 44: Internationalization

**Goals:**
- Implement I18n framework
- Implement locale detection
- Implement pluralization rules
- Implement date/time localization
- Implement translation loading (YAML/JSON)
- Implement ICU integration

**I18n:**
```ruby
require 'fola/i18n'

I18n.locale = :de
I18n.load_path << "locales/de.yml"

I18n.t("hello")           # => "Hallo"
I18n.t("messages.count", count: 5)  # => "5 Nachrichten"
```

---

### Month 12: Ecosystem Launch

#### Week 45: Standard Library Polish

**Goals:**
- Complete documentation for all stdlib modules
- Achieve 90%+ test coverage
- Performance benchmark and optimize
- Memory leak testing
- API stability review
- Deprecation policy establishment

#### Week 46: Package Registry

**Goals:**
- Launch registry.fola.dev
- Implement package verification
- Implement semantic versioning enforcement
- Implement security scanning
- Implement download statistics
- Implement package search and discovery

#### Week 47: Documentation & Website

**Goals:**
- Launch fola.dev website
- Write language specification
- Write getting started guide
- Write standard library reference
- Create interactive tutorials
- Produce video content

#### Week 48: Community & Release

**Goals:**
- Fola 1.0 release
- Announce on Hacker News, Reddit, etc.
- Publish blog posts about implementation
- Create Discord/forum community
- Establish contribution guidelines
- Plan 1.1 roadmap

---

## Standard Library Specification

### Core Modules

| Module | Description | Methods/Classes |
|--------|-------------|---------------|
| Kernel | Core methods available everywhere | 30+ methods |
| Object | Base class for all objects | 20+ methods |
| Class | Class introspection and manipulation | 15+ methods |
| Module | Module functionality | 10+ methods |
| Method | Method objects | 5+ methods |
| Binding | Execution context capture | 3+ methods |

### Types

| Module | Description | Methods |
|--------|-------------|---------|
| Integer | Arbitrary precision integers | 25+ |
| Float | Double precision floats | 20+ |
| Numeric | Abstract numeric class | 15+ |
| String | Mutable UTF-8 strings | 50+ |
| Symbol | Immutable identifiers | 10+ |
| Array | Dynamic arrays | 60+ |
| Hash | Key-value maps | 40+ |
| Range | Interval representation | 15+ |
| Regexp | Pattern matching | 20+ |
| MatchData | Match results | 10+ |

### I/O

| Module | Description | Methods |
|--------|-------------|---------|
| IO | Base I/O class | 30+ |
| File | File operations | 40+ |
| Dir | Directory operations | 20+ |
| FileTest | File predicates | 15+ |
| FileUtils | File utilities | 20+ |
| Pathname | Path manipulation | 30+ |
| Tempfile | Temporary files | 5+ |
| StringIO | String as I/O | 15+ |

### Networking

| Module | Description | Methods |
|--------|-------------|---------|
| Socket | Base socket class | 20+ |
| TCPSocket | TCP client | 10+ |
| TCPServer | TCP server | 5+ |
| UDPSocket | UDP socket | 10+ |
| URI | URI parsing | 15+ |
| Net::HTTP | HTTP client | 20+ |

### Time

| Module | Description | Methods |
|--------|-------------|---------|
| Time | Wall clock time | 30+ |
| Date | Calendar date | 25+ |
| DateTime | Combined date/time | 20+ |

### Concurrency

| Module | Description | Methods |
|--------|-------------|---------|
| Thread | OS threads | 15+ |
| Mutex | Mutual exclusion | 5+ |
| ConditionVariable | Condition variables | 4+ |
| Queue | Thread-safe queue | 10+ |
| SizedQueue | Bounded queue | 5+ |
| Fiber | Coroutines | 5+ |

### Data Formats

| Module | Description | Methods |
|--------|-------------|---------|
| JSON | JSON parsing/generation | 10+ |
| YAML | YAML parsing (basic) | 8+ |
| CSV | CSV parsing/generation | 10+ |
| Marshal | Binary serialization | 4+ |

### Crypto

| Module | Description |
|--------|-------------|
| Digest | Hash functions (MD5, SHA1, SHA256, SHA512) |
| HMAC | HMAC authentication |
| Password | Argon2 password hashing |
| Random::Secure | Cryptographically secure random |

---

## Testing Strategy

### Unit Testing
- Every module has corresponding test file
- Aim for 90%+ code coverage
- Use FolaSpec for behavior-driven tests
- Use Minitest for simple unit tests

### Integration Testing
- End-to-end program execution tests
- Standard library integration tests
- FFI integration tests
- Cross-platform compilation tests

### Performance Testing
- Benchmark suite comparing to Ruby, Python
- Memory usage profiling
- GC pause time measurement
- Startup time measurement

### Compatibility Testing
- Prism parser compatibility tests
- Ruby syntax subset validation
- C extension compatibility (where applicable)

---

## Appendix: Complete File Structure

```
fola/
├── build.zig
├── build.zig.zon
├── LICENSE
├── README.md
├── CHANGELOG.md
├── CONTRIBUTING.md
│
├── src/
│   ├── main.zig                    # CLI entry point
│   ├── lib.zig                     # Library exports
│   │
│   ├── compiler/
│   │   ├── prism.zig               # C bindings
│   │   ├── ast.zig                 # AST definitions
│   │   ├── translator.zig          # Prism -> Fola AST
│   │   ├── type_checker.zig        # Optional type checking
│   │   ├── bytecode.zig            # Bytecode definitions
│   │   ├── compiler.zig            # AST -> Bytecode
│   │   └── optimizer.zig           # Bytecode optimization
│   │
│   ├── vm/
│   │   ├── vm.zig                  # Virtual machine
│   │   ├── value.zig               # Runtime values
│   │   ├── object.zig              # Object model
│   │   ├── gc.zig                  # Garbage collector
│   │   ├── frame.zig               # Stack frames
│   │   ├── instructions.zig        # Opcode definitions
│   │   └── builtins.zig            # Built-in functions
│   │
│   ├── stdlib/
│   │   ├── kernel.zig
│   │   ├── object.zig
│   │   ├── class.zig
│   │   ├── integer.zig
│   │   ├── float.zig
│   │   ├── numeric.zig
│   │   ├── string.zig
│   │   ├── symbol.zig
│   │   ├── array.zig
│   │   ├── hash.zig
│   │   ├── range.zig
│   │   ├── regexp.zig
│   │   ├── io.zig
│   │   ├── file.zig
│   │   ├── dir.zig
│   │   ├── socket.zig
│   │   ├── time.zig
│   │   ├── thread.zig
│   │   ├── fiber.zig
│   │   ├── json.zig
│   │   ├── marshal.zig
│   │   ├── math.zig
│   │   ├── random.zig
│   │   ├── process.zig
│   │   ├── env.zig
│   │   └── ffi.zig
│   │
│   ├── tools/
│   │   ├── repl.zig
│   │   ├── debugger.zig
│   │   └── profiler.zig
│   │
│   └── util/
│       ├── string_interner.zig
│       ├── error_reporter.zig
│       └── pretty_printer.zig
│
├── stdlib/                         # Fola source standard library
│   ├── folaspec/
│   │   ├── core.fola
│   │   ├── matchers.fola
│   │   ├── mocking.fola
│   │   └── reporting.fola
│   │
│   ├── folaweb/
│   │   ├── application.fola
│   │   ├── routing.fola
│   │   ├── middleware.fola
│   │   ├── request.fola
│   │   ├── response.fola
│   │   └── template.fola
│   │
│   ├── foladb/
│   │   ├── model.fola
│   │   ├── query.fola
│   │   ├── migration.fola
│   │   └── connection.fola
│   │
│   └── folacli/
│       ├── base.fola
│       ├── options.fola
│       └── shell.fola
│
├── test/
│   ├── unit/
│   ├── integration/
│   ├── benchmark/
│   └── fixtures/
│
├── docs/
│   ├── language/
│   ├── stdlib/
│   ├── guides/
│   └── examples/
│
├── tools/
│   └── folagem/                    # Package manager
│
└── vendor/
    └── prism/                      # Prism parser submodule
```

---

*This roadmap was created for the Fola programming language - a Ruby-like language implemented in Zig, leveraging Prism for parsing.*
