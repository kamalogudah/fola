# Files and directories

`File`, `File::Stat`, `Dir`, `FileTest`, `FileUtils`, `Pathname` and
`Tempfile` are built in; `require 'fileutils'`, `'pathname'` and
`'tempfile'` are accepted but not needed. (`StringIO` isn't available
yet.) Paths follow
POSIX rules. A relative path is resolved against the current directory
(`Dir.pwd`).

A failing call raises the matching `Errno` exception, as in Ruby:
`Errno::ENOENT` ("No such file or directory - path"), `Errno::EACCES`,
`Errno::EEXIST`, `Errno::EISDIR`, `Errno::ENOTDIR`, `Errno::ENOTEMPTY`; an
error with no `Errno` equivalent raises `IOError`. In [sandbox
mode](../security.md) a refused operation raises `SecurityError`.

```ruby
File.write("notes.txt", "one\ntwo\n")
File.read("notes.txt")            # => "one\ntwo\n"
File.readlines("notes.txt")       # => ["one\n", "two\n"]
File.open("notes.txt", "a") { |f| f.puts "three" }
File.foreach("notes.txt") { |line| print line }
File.basename("/srv/app/main.rb", ".rb")   # => "main"
File.join("lib", "fola", "web.rb")         # => "lib/fola/web.rb"
Dir.glob("lib/**/*.rb")
FileUtils.mkdir_p("tmp/cache")
Pathname.new("/usr/lib") / "fola"          # => #<Pathname:/usr/lib/fola>
```

File timestamps (`mtime`, `atime`, `ctime`, and the same `File::Stat`
methods) are Integer seconds since the Unix epoch, not `Time` objects:
`Time.at(File.mtime(path))` converts one.

## File (class methods)

### Reading and writing whole files

| Method | Description |
|---|---|
| `read(path)` | The whole file as a String. |
| `binread(path)` | The same; Strings are bytes in Fola. |
| `readlines(path)` | The lines, each with its `"\n"`. |
| `foreach(path) { \|line\| }` | Yield each line. |
| `write(path, data)` | Replace the file's contents (creating it); returns the bytes written. |
| `binwrite(path, data)` | The same. |
| `open(path, mode = "r")`, `new(path, mode = "r")` | A `File` object. Modes: `"r"`, `"w"` (truncate or create), `"a"` (append or create), `"r+"`, `"w+"`, `"a+"`, each optionally with `b`. With a block, `open` yields the File, closes it afterwards, and returns the block's value. |

### Paths

These only compute; they don't touch the filesystem.

| Method | Description |
|---|---|
| `basename(path, suffix = nil)` | The last component, without `suffix` if it ends with it (`".*"` strips any extension). |
| `dirname(path)` | Everything but the last component (`"."` for a bare name). |
| `extname(path)` | The last extension, with its dot: `File.extname("a.tar.gz") # => ".gz"`. |
| `split(path)` | `[dirname, basename]`. |
| `join(*parts)` | The parts joined with single `/` separators. |
| `expand_path(path, dir = Dir.pwd)` | An absolute, normalized path; `~` expands to the home directory. |
| `absolute_path(path, dir = Dir.pwd)` | Like `expand_path`, without `~` expansion (`~` is an ordinary name). |
| `absolute_path?(path)` | Whether `path` starts with `/`. |

Constants: `File::SEPARATOR` and `File::Separator` (`"/"`),
`File::PATH_SEPARATOR` (`":"`), `File::ALT_SEPARATOR` (`nil`),
`File::FNM_DOTMATCH` (a flag for `Dir.glob`).

### Information and predicates

| Method | Description |
|---|---|
| `exist?(path)`, `exists?(path)` | Whether anything exists at `path`. |
| `file?(path)`, `directory?(path)`, `symlink?(path)` | Whether it is a regular file, a directory, a symbolic link. |
| `readable?(path)`, `writable?(path)`, `executable?(path)` | Whether this process may read, write or execute it. |
| `size(path)` | Its size in bytes. |
| `size?(path)` | Its size, or `nil` when it is missing or empty. |
| `zero?(path)`, `empty?(path)` | Whether it exists and is empty. |
| `ftype(path)` | `"file"`, `"directory"`, `"link"`, `"characterSpecial"`, `"blockSpecial"`, `"fifo"`, `"socket"` or `"unknown"`. |
| `stat(path)`, `lstat(path)` | A `File::Stat`; `lstat` describes a symlink itself rather than its target. |
| `mtime(path)`, `atime(path)`, `ctime(path)` | Modification, access and status-change times, in epoch seconds. |
| `readlink(path)` | The target of a symbolic link. |
| `realpath(path)` | The absolute path with every symlink resolved; it must exist. |

### Changing files

| Method | Description |
|---|---|
| `rename(old, new)` | Move `old` to `new`, replacing anything there. |
| `delete(*paths)`, `unlink(*paths)` | Remove files (not directories); returns how many. |
| `truncate(path, length)` | Cut or extend the file to `length` bytes. |
| `chmod(mode, *paths)` | Set the permission bits (`0644`). |
| `chown(owner, group, *paths)` | Set the owning user and group ids; `nil` or `-1` leaves one alone. |
| `symlink(target, link)` | Create `link` pointing at `target`. |
| `link(existing, new)` | Create a hard link. |

## File (instances)

| Method | Description |
|---|---|
| `read(length = nil)` | The rest of the file, or up to `length` bytes (`nil` at end of file). |
| `gets`, `readline` | The next line with its `"\n"`; `gets` returns `nil` at end of file, `readline` raises `EOFError`. |
| `readlines` | The remaining lines. |
| `each`, `each_line { \|line\| }` | Yield each remaining line. |
| `write(*strings)` | Write each argument's `to_s`; returns the bytes written. |
| `print(*objects)`, `puts(*objects)`, `<<(object)` | As `Kernel#print`/`puts`, to the file; `<<` returns the File so calls chain. |
| `flush`, `fsync` | Push buffered data to the OS, or to the disk. |
| `pos`, `tell`, `pos=`, `seek(offset)`, `rewind` | Read or move the byte position. |
| `eof`, `eof?` | Whether the position is at the end. |
| `size` | The file's current size. |
| `truncate(length)` | Cut or extend the file. |
| `chmod(mode)` | Set its permission bits. |
| `stat`, `mtime`, `atime`, `ctime` | As the class methods, for this file. |
| `path`, `to_path` | The path it was opened with. |
| `fileno` | The OS file descriptor. |
| `close`, `closed?` | Close it; whether it is closed. |
| `inspect` | `#<File:path>`. |

## File::Stat

What `File.stat`, `File.lstat` and `File#stat` return.

| Method | Description |
|---|---|
| `size`, `size?` | Size in bytes; `size?` is `nil` for an empty file. |
| `zero?` | Whether the size is 0. |
| `file?`, `directory?`, `symlink?` | The file's type. |
| `ftype` | The type as a String, as `File.ftype`. |
| `mode` | The permission and type bits, as an Integer. |
| `ino`, `nlink` | The inode number and the number of hard links. |
| `mtime`, `atime`, `ctime` | Times in epoch seconds. |

## FileTest

Module functions with the same meaning as the `File` methods of the same
name: `exist?`, `file?`, `directory?`, `symlink?`, `readable?`,
`writable?`, `executable?`, `size`, `size?`, `zero?`, `empty?`.

## Dir

| Method | Description |
|---|---|
| `pwd`, `getwd` | The current directory. |
| `chdir(path = Dir.home)`, `chdir(path) { }` | Change the current directory; with a block, only while it runs. |
| `home` | The user's home directory (`$HOME`). |
| `tmpdir` | The directory for temporary files (`$TMPDIR`, else `/tmp`). |
| `mktmpdir(prefix = "d")`, `mktmpdir { \|dir\| }` | Create a new, empty temporary directory; with a block, remove it (and its contents) afterwards. |
| `exist?(path)` | Whether `path` is a directory. |
| `empty?(path)` | Whether the directory has no entries. |
| `mkdir(path)` | Create one directory; its parent must exist. |
| `rmdir(path)`, `delete(path)`, `unlink(path)` | Remove an empty directory. |
| `children(path)` | Entry names, without `.` and `..`. |
| `entries(path)` | Entry names, including `.` and `..`. |
| `each_child(path) { \|name\| }`, `foreach(path) { \|name\| }` | Yield each entry name (`foreach` includes `.` and `..`). |
| `glob(pattern, flags = 0)`, `[](pattern)` | Paths matching a shell pattern: `*`, `?`, `[abc]`, `{a,b}` and `**` (any depth). The result isn't sorted; call `sort` when order matters. Hidden files match only with `File::FNM_DOTMATCH`. |

## FileUtils

| Method | Description |
|---|---|
| `pwd`, `cd(dir)`, `chdir(dir)` | As `Dir.pwd` and `Dir.chdir`. |
| `mkdir(dirs)` | Create each directory. |
| `mkdir_p(dirs)`, `makedirs`, `mkpath` | Create directories and any missing parents; existing ones are fine. |
| `touch(files)` | Create empty files, or update existing files' times. |
| `cp(src, dest)`, `copy`, `copy_file` | Copy a file; `dest` may be a directory. |
| `cp_r(src, dest)` | Copy a directory tree. |
| `mv(src, dest)`, `move` | Move or rename. |
| `rm(files)`, `remove`, `safe_unlink` | Remove files. |
| `rm_f(files)` | Remove files, ignoring missing ones. |
| `rm_r(paths)`, `remove_entry` | Remove files and directory trees. |
| `rm_rf(paths)`, `rmtree`, `remove_dir` | Remove trees, ignoring missing ones. |
| `rmdir(dirs)` | Remove empty directories. |
| `ln(src, dest)`, `link` | Create a hard link. |
| `ln_s(src, dest)`, `symlink` | Create a symbolic link. |
| `ln_sf(src, dest)` | Create a symbolic link, replacing `dest`. |
| `compare_file(a, b)`, `cmp`, `identical?` | Whether two files have the same contents. |

Arguments taking several paths accept a String or an Array of Strings.

## Pathname

An immutable path. `Pathname.new(path)` or `Pathname(path)` makes one;
`Pathname.pwd`/`getwd` is the current directory and
`Pathname.glob(pattern)` returns Pathnames.

| Method | Description |
|---|---|
| `to_s`, `to_path` | The path as a String. |
| `inspect` | `#<Pathname:path>`. |
| `+(other)`, `/(other)`, `join(*parts)` | Append components; an absolute `other` replaces the path. |
| `basename`, `dirname`, `extname`, `split` | As the `File` methods, returning Pathnames where `File` returns Strings. |
| `parent` | The containing directory. |
| `sub_ext(ext)` | The path with its extension replaced: `Pathname("a.rb").sub_ext(".py")`. |
| `cleanpath` | Normalized: `.` removed, `..` folded, without touching the filesystem. |
| `expand_path`, `realpath` | As the `File` methods. |
| `absolute?`, `relative?`, `root?` | Whether it starts with `/`, doesn't, or is exactly `/`. |
| `each_filename { \|name\| }` | Yield each component. |
| `==`, `===`, `eql?` | Equal paths (compared as Strings). |
| `exist?`, `file?`, `directory?`, `symlink?`, `readable?`, `writable?`, `executable?`, `zero?`, `empty?`, `size`, `size?`, `ftype`, `stat`, `lstat`, `mtime`, `atime`, `ctime`, `readlink` | As the `File`/`FileTest` methods on this path. |
| `read`, `binread`, `readlines`, `each_line { }`, `write(data)`, `binwrite(data)`, `open(mode) { }` | As the `File` methods on this path. |
| `children`, `entries`, `each_child { }`, `glob(pattern)` | Directory listings, as Pathnames. |
| `mkdir`, `mkpath`, `rmdir`, `rmtree`, `delete`, `unlink`, `rename(new)`, `truncate(length)`, `chmod(mode)` | Change the filesystem, as `Dir`, `FileUtils` and `File` do. |

## Tempfile

A uniquely named file in `Dir.tmpdir`, opened for reading and writing.

| Method | Description |
|---|---|
| `Tempfile.new(basename = "")`, `Tempfile.open(...)` | Create one; `open` with a block yields it and closes it afterwards. |
| `Tempfile.create(basename = "") { \|file\| }` | Create one, yield it, and delete it when the block ends. |
| `path` | Its path; `nil` once unlinked. |
| `size`, `length` | Its size in bytes. |
| `open` | Reopen it after `close`. |
| `close`, `close!` | Close it; `close!` also deletes it. |
| `unlink`, `delete` | Delete the file. |
| `inspect` | `#<Tempfile:path>`. |

A Tempfile also answers the `File` instance methods (`write`, `read`,
`rewind`, `puts`, ...).
