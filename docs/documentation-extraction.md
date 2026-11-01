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

## Generate documentation

```sh
zig build
zig-out/bin/fola doc -o doc --title "Shop API" lib/shop.fola lib/service.fola
zig-out/bin/fola doc --format markdown -o doc-markdown lib/shop.fola lib/service.fola
zig build test-doc
```

Supply one or more source files (shell globs work). The default format is HTML
and the default output directory is `doc`. Use `--help` for usage, and `--` before
filenames beginning with a dash. Files are parsed and translated without
executing their code. Invalid source or unsupported syntax stops generation
before output is written.

Open `doc/index.html` directly in a browser. The page contains a symbol navigation
list, signatures, source filenames and lines, comments, YARD annotations, and
examples. Templates embed styles and a search UI; no server or external assets
are needed. Search matches symbol names and comment text. The same index is
exported as `search-index.json` with `name`, `kind`, `summary`, and `url` fields.
Markdown output writes `index.md` and a search index whose URLs target that file.

References use qualified names (`Shop::Service`, `Shop::Service#fetch`,
`Shop::Service.build`) across all input files. YARD references such as
`{Shop::Service#fetch}` and `{#fetch fetch a record}` become links; known bare
symbols in prose and tag types are also linked. Relative names resolve in the
current lexical namespace before global lookup. Unknown references remain text.
Each occurrence gets a unique anchor, including reopened classes; references
select the first matching definition in input order.

Comment markup is retained as escaped text rather than interpreted as arbitrary
HTML. HTML preserves whitespace, and examples preserve indentation in both
formats. Markdown uses explicit HTML anchors and preformatted example blocks,
so a renderer supporting inline HTML is needed for those features.

The public `fola.doc_generator` API accepts a slice of `Entry` values pairing
extracted definitions with source filenames. `generate(writer, entries, title,
format)` renders a page, and `searchIndex(writer, entries, format)` writes JSON.
The caller owns the input entries and writer; rendering does not take ownership.

`zig build test-doc` runs extraction, generator, and executable CLI tests.
