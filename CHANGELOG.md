# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- BinaryNode, UnaryNode, IndexNode, RangeNode expression node types
- BinOp and UnOp enums for binary/unary operators
- ElsifBranch helper struct for if/elsif chains
- Doc-comment documenting the full AST type hierarchy
- Builtin `Math` module with `Math.sqrt` (int and float arguments)
- Hash type with 20 core methods: `[]`, `[]=`, `keys`, `values`, `each`,
  `each_key`, `each_value`, `has_key?`, `has_value?`, `delete`, `clear`,
  `merge`, `merge!`, `to_a`, `to_h`, `length`, `size`, `empty?`, `fetch`,
  `dig` (see `src/vm/hash.zig` and the e2e tests in `src/root.zig`)
- Hash literal evaluation (`{a: 1, "b" => 2}`) and `puts`/`print` hash
  rendering in `inspect` form (e.g. `{:a=>1, "b"=>2}`)
- String type with 25 core methods: `+`, `*`, `<<`, `length`, `size`,
  `empty?`, `[]`, `[]=`, `upcase`, `downcase`, `capitalize`, `strip`,
  `lstrip`, `rstrip`, `split`, `include?`, `start_with?`, `end_with?`,
  `gsub`, `sub`, `reverse`, `to_i`, `to_f`, `to_s`, `inspect`, `intern`
  (see `src/vm/string.zig` and the e2e tests in `src/root.zig`)
- String literal binary operators: `"ab" * 2` repetition and `"a" << "b"`
  append (immutably, returning fresh buffers)
- `gsub`/`sub` accept a replacement string or a block (`s.gsub("x") { |m| … }`)
- `to_i`/`to_f` parse leading numbers with signs, bases (`to_i(base)`),
  exponents, and underscores
- `File` class (a subclass of `IO`) with 48 class methods: `new`, `open`
  (with an auto-closing block form), `read`, `binread`, `readlines`,
  `foreach`, `write`, `binwrite`, `exist?`, `exists?`, `file?`,
  `directory?`, `symlink?`, `readable?`, `writable?`, `executable?`,
  `zero?`, `empty?`, `size`, `size?`, `stat`, `lstat`, `mtime`, `atime`,
  `ctime`, `ftype`, `rename`, `delete`, `unlink`, `truncate`, `chmod`,
  `chown`, `symlink`, `link`, `readlink`, `realpath`, `expand_path`,
  `absolute_path`, `absolute_path?`, `basename`, `dirname`, `extname`,
  `split`, `join`, and the `SEPARATOR`/`Separator`/`ALT_SEPARATOR`/
  `PATH_SEPARATOR` constants (see `src/vm/file.zig` and the e2e tests in
  `src/root.zig`)
- `File` instances with `read`, `write`, `print`, `puts`, `<<`, `gets`,
  `readline`, `readlines`, `each_line`, `rewind`, `pos`/`pos=`, `seek`,
  `eof?`, `close`, `closed?`, `size`, `stat`, `mtime`, `truncate`,
  `chmod`, `flush`, `fsync`, `fileno`, `path`, and `inspect`, plus
  `File::Stat` snapshots (`size`, `mode`, `ftype`, `mtime`, `file?`,
  `directory?`, `symlink?`, ...)
- I/O failures raise Ruby-style exceptions: `Errno::ENOENT`,
  `Errno::EACCES`, ... for filesystem errors, and `IOError` for a closed
  stream or the wrong access mode

### Changed
- Renamed MethodCallNode to CallNode
- Renamed MethodDefNode to DefNode
- Renamed HashElement to HashPair
- IfNode now includes elsif_branches: []ElsifBranch field
- Updated translator.zig to use renamed node types

## [0.0.1] - 2024-09-27

## Added for new features.
## Changed for changes in existing functionality.
## Deprecated for soon-to-be removed features.
## Removed for now removed features.
## Fixed for any bug fixes.
## Security in case of vulnerabilities.
