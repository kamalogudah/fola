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
  `default_command` (which is `help` unless you set one).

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

## Introspection

`commands` returns a Hash of the class's own `Fola::CLI::Command`s by name.
`all_commands` adds the inherited ones. `class_options` returns the
`Fola::CLI::Option`s. A command has `name`, `usage`, `description`,
`long_description`, `options`, and `subcommand`. An option has `name`,
`type`, `default`, `aliases`, `description`, `required?`, `enum`, `banner`,
`switch_name`, and `usage`.
