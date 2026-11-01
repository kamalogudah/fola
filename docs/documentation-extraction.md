# Documentation extraction

`fola.doc_parser.extract(allocator, source, root)` takes the original source and
its translated Fola AST and returns an owned `Document`. Call `deinit()` when
finished. The document's strings remain valid after freeing the source and AST.

Definitions include classes, modules, and methods, including undocumented ones.
Each has a source location, name, qualified name, comment, and (for methods)
parameter spellings and instance/singleton kind. Names use `Shop::Service`,
`Shop::Service#fetch`, and `Shop::Service.build` for cross-reference consumers.

Only contiguous standalone `#` lines immediately before a definition attach.
Blank source lines, shebangs, and intervening code break association. Prism's
comment locations distinguish actual comments from string or heredoc content.
RDoc markup is preserved as text for a later renderer.

YARD `@param`, `@return`, `@raise`, and `@example` annotations are extracted into
structured tags. Both `@param [Type] name` and `@param name [Type]` are supported.
Type expressions are preserved verbatim, including unions and nested brackets.
Continuation lines retain their indentation; examples retain their title and
code. Unknown tags are retained with their annotation name. Malformed tags are
preserved without failing extraction.

Run `zig build test-doc` for the parser and extraction tests. HTML/Markdown
rendering and the `fola doc` CLI are separate work under issue #144.
