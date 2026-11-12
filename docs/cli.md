# Command line apps

`Fola::CLI` is a Thor-like framework for command line programs. Load it with
`require "fola/cli"`, subclass `Fola::CLI::Base`, and define one method per
command.

```ruby
require "fola/cli"

class App < Fola::CLI::Base
  class_option :verbose, type: :boolean, aliases: "-v", desc: "Print more"

  desc "greet NAME", "Greet someone"
  option :formal, type: :boolean, default: false
  option :times, type: :numeric, default: 1, aliases: "-t"
  def greet(name)
    greeting = options[:formal] ? "Good day" : "Hello"
    options[:times].times { puts greeting + ", " + name + "!" }
  end
end

App.start(ARGV)
```

```
$ fola run app.fola greet Ada --formal -t 2
Good day, Ada!
Good day, Ada!
```

## Commands

`desc usage, description` and `long_desc text` describe the next method the
class body defines. Every instance method of a CLI class is a command, except
`initialize` and methods defined inside a `no_commands do ... end` block.
A command without `desc` gets a usage made from its parameters, such as
`copy FROM [TO]`.

`start(argv = ARGV)` picks the command from the first argument:

- an exact command name,
- a `map` entry (`map "-V" => :version, "st" => :status`),
- a unique prefix (`gr` runs `greet`; an ambiguous prefix is an error),
- or, when there are no arguments or the first one is a switch, the
  `default_command` (which is `help` unless you set one; `default_task` is
  the same setting under Thor's name).

The remaining arguments are split into options and positional arguments.
The positional arguments are checked against the method's parameters, so a
command with `def copy(from, to = nil)` takes one or two of them. `start`
returns the command's return value.

Inside a command, `options` is a Hash with Symbol keys and `args` is the
Array of positional arguments. `help` (or `help "command"`) prints help
from inside a command.

## Options

`option name, ...` (also called `method_option`) adds an option to the next
command. `class_option` adds an option that every command in the class
(and its subclasses) takes.

| Key         | Meaning                                                        |
|-------------|----------------------------------------------------------------|
| `type:`     | `:boolean`, `:string`, `:numeric`, `:array`, or `:hash`        |
| `default:`  | the value when the switch is absent; it also sets the type     |
| `aliases:`  | `"-t"` or `["-t", "--count"]` (`"t"` means `-t`)               |
| `desc:`     | the help text                                                  |
| `required:` | `true` makes leaving the option out an error                   |
| `enum:`     | the values allowed                                             |
| `banner:`   | the placeholder in help (`--name=WHO`)                         |

Without `type:` or `default:`, an option is a `:string`. An option named
`dry_run` is the switch `--dry-run`; `--dry_run` works too, and the key is
always `:dry_run`. An option with no value and no default is absent from
`options`.

| Type       | Command line                         | Value             |
|------------|--------------------------------------|-------------------|
| `:boolean` | `--force`, `--no-force`, `--force=false` | `true` / `false` |
| `:string`  | `--name Ada`, `--name=Ada`           | `"Ada"`           |
| `:numeric` | `--times 3`, `--ratio=-0.5`          | `3`, `-0.5`       |
| `:array`   | `--tags a b c`                       | `["a", "b", "c"]` |
| `:hash`    | `--env k:v x:y`                      | `{"k"=>"v", "x"=>"y"}` |

Switches can appear anywhere among the arguments. An array or hash option
takes arguments until the next switch. After `--`, every argument is
positional. A lone `-` and negative numbers are values, not switches.

Unlike Thor, an unknown switch is always an error.

## Subcommands

```ruby
class Remote < Fola::CLI::Base
  desc "add NAME URL", "Add a remote"
  def add(name, url)
    # ...
  end
end

class Git < Fola::CLI::Base
  desc "remote SUBCOMMAND", "Manage remotes"
  subcommand "remote", Remote
end

Git.start(["remote", "add", "origin", "https://example.com/repo"])
```

`help remote` and `help remote add` describe the nested commands.

## Help

`help`, `--help`, and `-h` list the commands. `help COMMAND`, `COMMAND
--help`, and `COMMAND -h` show one command's usage, options, and long
description:

```
Commands:
  app greet NAME      # Greet someone
  app help [COMMAND]  # Describe available commands or one specific command

Options:
  -v, [--verbose], [--no-verbose]  # Print more
```

```
Usage:
  app greet NAME

Options:
  [--formal], [--no-formal]        # Default: false
  -t, [--times=N]                  # Default: 1
  -v, [--verbose], [--no-verbose]  # Print more

Greet someone
```

The program name comes from the script's file name. Set it with
`program_name "app"`.

## Errors

Problems with the command line raise subclasses of `Fola::CLI::Error`:

| Error                          | Cause                                         |
|--------------------------------|-----------------------------------------------|
| `UnknownCommandError`          | no command matches, or a prefix is ambiguous  |
| `UnknownArgumentError`         | an unknown switch                             |
| `RequiredArgumentMissingError` | a required option or a switch's value is missing |
| `MalformattedArgumentError`    | a bad number, boolean, `key:value`, or `enum:` value |
| `InvocationError`              | the wrong number of positional arguments      |

`start` prints any `Fola::CLI::Error` that reaches it (including one a
command raises) and returns `nil`. If the class defines
`self.exit_on_failure?` returning `true`, it exits with status 1 instead.

## Shell completion

`completion(shell)` returns a completion script for `:bash`, `:zsh`, or
`:fish` that lists the class's commands, subcommands, and switches (with
descriptions in zsh and fish, and `enum:` values in fish). `completion_command`
adds a builtin `completion SHELL` command that prints it, so users can load
completions straight from the app:

```ruby
class App < Fola::CLI::Base
  program_name "app"
  completion_command          # or completion_command "completions"
  # ...
end
```

```
$ source <(app completion bash)       # bash, in ~/.bashrc
$ source <(app completion zsh)        # zsh, in ~/.zshrc
$ app completion fish | source        # fish, in config.fish
```

For zsh you can also save the script as `_app` in a directory on `$fpath`.
The scripts are static: regenerate them when the commands change. An
unknown shell raises `ArgumentError` from `completion`, and is a
`MalformattedArgumentError` from the command.

## Terminal output

### Colors

`Fola::CLI::Color.colorize(text, *styles)` wraps text in ANSI escapes, and
`Color.red(text)` (any style name) is shorthand for it. Styles are `bold`,
`dim`, `italic`, `underline`, `blink`, `reverse`, the colors `black`, `red`,
`green`, `yellow`, `blue`, `magenta`, `cyan`, and `white`, their `bright_`
forms, and `on_` backgrounds. `Color.styles` lists them; an unknown one
raises `ArgumentError`.

Color is on when stdout is a terminal and `NO_COLOR` is unset, or when
`FORCE_COLOR` or `CLICOLOR_FORCE` is set; with color off, `colorize`
returns the text unchanged. `Color.enabled = true` or `false` overrides
that, and `nil` restores it. `Color.enabled?` reports it, `Color.strip(text)`
removes escapes, and `Color.width(text)` counts the columns text fills
(ignoring escapes, counting wide characters as two).

Inside a command, Thor's helpers work too:

```ruby
say "Saved", :green                 # puts, colored
say "Name: "                        # ends in a space: stays on the line
say set_color("warning", :yellow, :bold)
```

### Tables

```ruby
table = Fola::CLI::Table.new([["Ada", 36], ["Grace", 112]],
                             headers: ["Name", "Age"], style: :ascii)
table << ["Linus", 54]
puts table
```

```
+-------+-----+
| Name  | Age |
+-------+-----+
| Ada   |  36 |
| Grace | 112 |
| Linus |  54 |
+-------+-----+
```

`style:` is `:plain` (the default: columns separated by two spaces),
`:ascii`, `:unicode` (box-drawing lines), or `:markdown`. Columns of numbers
are right-aligned; `align:` takes an Array (`[:left, :right, :center]`) or a
Hash by column index or header (`{"Age" => :center}`). `indent:` indents
every line. A table has `<<` (and `add_row`), `rows`, `headers`, `size`, and
`to_s`. Cells are shown with `to_s`; colored and wide text lines up.

`print_table(rows, indent: 0)` in a command prints a plain table, as in
Thor.

### Progress bars

```ruby
bar = Fola::CLI::ProgressBar.new(total: files.size, title: "Copying")
files.each do |f|
  copy(f)
  bar.advance
end
```

```
Copying [===============>              ]  50% (5/10)
```

The bar redraws its line (with a carriage return) on each change and moves
to a new line once it reaches its total. `new` takes `total:` (or a first
argument), `title:`, `width:` (30), `complete:` (`"="`), `incomplete:`
(`" "`), `head:` (`">"`), and `format:`, a String with `:title`, `:bar`,
`:percent`, `:current`, and `:total` in it.

| Method               | Does                                                   |
|----------------------|--------------------------------------------------------|
| `advance(step = 1)`  | moves forward and redraws                              |
| `progress = n`       | sets the position and redraws                          |
| `start`              | draws the bar where it is                              |
| `finish`             | jumps to the total and ends the line                   |
| `log(message)`       | prints a line above the bar                            |
| `iterate(items) { }` | runs the block per item of an Array or Range, a step each, with the total set to the item count |

`current` (or `progress`), `total`, `total=`, `title`, `title=`, `percent`,
`finished?`, and `to_s` (the line) read it.

### Spinners

```ruby
spinner = Fola::CLI::Spinner.new("Fetching", style: :dots)
spinner.run("Fetched") do |s|
  pages.each { |page| fetch(page); s.spin }
end
```

`spin` draws the next frame. `update(message)` (or `message = text`) changes
the message.
`success(message = nil)` ends with `✔` (green), `error(message = nil)` with
`✖` (red), and `stop(message = nil)` with just the message, or clears the
line without one. `run(message = nil) { |spinner| }` draws a frame, runs
the block, and ends with `success`, or with `error` if the block raises
(the exception still propagates); it returns the block's value. Styles are
`:line` (the default), `:dots`, `:arrow`, `:bounce`, and `:circle`;
`frames: [...]` gives your own. `frame`, `frames`, `message`, `done?`, and
`to_s` read it. Spinners don't animate on their own: call `spin` as work
progresses.

Progress bars and spinners write to stdout and redraw whether or not it is
a terminal.

## Introspection

`commands` returns a Hash of the class's own `Fola::CLI::Command`s by name.
`all_commands` adds the inherited ones. `class_options` returns the
`Fola::CLI::Option`s. A command has `name`, `usage`, `description`,
`long_description`, `options`, and `subcommand`. An option has `name`,
`type`, `default`, `aliases`, `description`, `required?`, `enum`, `banner`,
`switch_name`, and `usage`.
