# Optional type annotations (issue #129)

This document defines the source syntax and static rules for Fola's gradual
type system. It is the contract for the annotation frontend and the later
inference and checking passes (#130 and #131).

**Implementation status:** `src/compiler/type_syntax.zig` parses and validates
type expressions, and the Fola AST has optional annotation fields.
`src/compiler/type_inference.zig` infers local bindings, expressions, selected
built-in method calls, block parameters, and method return types from calls.
Unknown calls yield `Any`. `src/compiler/type_checker.zig` checks annotated
ASTs for assignment, method argument, default value, and return mismatches and
reports source locations. `fola run` invokes the checker before evaluation.
The CLI still sends whole programs directly to Prism, so the declaration forms
below are not yet accepted as source programs; the annotation frontend must
attach types to the AST before source-level type errors can be reported.

## Declaration syntax

```ruby
def greet(name: String) -> String
  "Hello, #{name}"
end

count: Integer = 10
names: Array[String] = ["Ada", "Lin"]

def label(value: Integer | String) -> String
  value.to_s
end

def find_user(id: Integer) -> User | Nil
  # ...
end
```

Annotations are optional. A local declaration needs an initializer; a later
`count = 11` is an assignment to the same binding and keeps its declared
type. Parameter annotations attach to positional parameters; a return type
follows the closing `)` and `->`. An omitted parameter or return annotation
leaves that boundary gradual. A parameter with a default uses
`name: Type = expression`.

The first implementation covers local variables and positional method
parameters, including optional positional parameters. It does not define
annotations for instance variables, keyword/rest/block parameters, blocks,
or class type parameters. Existing unannotated Ruby forms retain their
behavior. In particular `def f(name:)` remains a required keyword parameter.
Within a method parameter list, `name: Type` is reserved for an annotated
positional parameter. This conflicts with a Ruby optional keyword parameter
whose default is a constant (such as `name: String`). A parenthesized default
expression, such as `name: (String)`, retains the Ruby keyword meaning; the
declaration parser must choose that meaning before parsing a type fragment.
Types themselves may still use parentheses inside a union or generic argument.

## Type grammar

```ebnf
typed_local = identifier, ":", type, "=", expression ;
typed_parameter = identifier, ":", type, [ "=", expression ] ;
typed_signature = "def", method_name, "(", parameters, ")",
                  [ "->", type ] ;

type        = primary, { "|", primary } ;
primary     = qualified_name, [ "[", type, { ",", type }, "]" ]
            | "(", type, ")" ;
qualified_name = constant, { "::", constant } ;
constant    = uppercase, { letter | digit | "_" } ;
```

Spaces or tabs may surround punctuation. Newlines are outside a type
expression. `|` has the lowest precedence; thus `Array[String | Nil]` is an
array of nilable strings, while `Array[String] | Nil` is a nilable array.
Parentheses override grouping. Empty generic argument lists, trailing
commas, and expression operators such as `+` are invalid types. The parser
accepts syntactically valid names; the checker resolves them and validates
generic arity.

`T | Nil` is the sole nilable form; `T?` is not an alias. Unions are
associative, commutative, and idempotent for checking (`A | A` means `A`).
`Any` absorbs other members (`Any | T` means `Any`). These equivalences are
semantic; the syntax parser preserves source order for diagnostics.

## Static rules

| Form | Rule |
| --- | --- |
| `Integer`, `String`, `User` | Nominal types; a value of a subclass is assignable to a superclass type. A name must resolve to a class or a built-in type. |
| `Nil` | Type of `nil` only. `nil` requires `T | Nil` where `T` is otherwise non-nilable. |
| `Any` | Dynamic unknown type. It is consistent with every type in either direction, but gives no static guarantee. |
| `T | U` | A value of `T` or `U` fits the union. A union source fits a destination only when every member fits. |
| `Array[T]`, `Hash[K, V]` | Built-in generic collection types. Their type arguments are invariant. Bare `Array` or `Hash` is treated as the corresponding collection with `Any` arguments. |
| Annotated local | The initializer and each later assignment must be consistent with the declared type. The annotation fixes the binding type. |
| Annotated parameter | A statically known caller argument and a default value must be consistent with the parameter type. |
| Annotated return | Every explicit `return` and the final expression on each reachable path must be consistent with the return type; an empty body or bare `return` has type `Nil`. |
| Unannotated binding | The inference pass may infer a type from local expressions, but no annotation is required and unresolved operations may remain `Any`. |

Static consistency involving `Any` permits compilation; it does not imply a
runtime check or make the value safe to use as a narrower type. Where both
sides have known types, incompatible assignments, arguments, and returns are
compile-time errors. Flow narrowing (for example after `x != nil`) and
inference across method bodies belong to #130/#131, not this syntax design.

## Parser boundary

Prism implements Ruby grammar. It treats `name: String` in a method as a
keyword default and does not parse `-> String` after a method signature or
`x: Integer = 10` as local declaration syntax. The Fola frontend therefore
needs a source-aware annotation layer before or alongside Prism. It must
preserve byte offsets so annotation diagnostics and existing AST locations
point into the original source. It should parse type fragments with
`type_syntax.parse` and attach the resulting `TypeExpr` to the declaration's
`type_annotation` or `return_type` field. It must not remove annotation text
without an offset map, nor reinterpret Ruby labels in ordinary expressions.
