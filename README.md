# GROK

[![Codacy Badge](https://app.codacy.com/project/badge/Grade/dde2c10db42548ffafaa8b1d1ceea8a9)](https://app.codacy.com/gh/aegoroff/grok/dashboard?utm_source=gh&utm_medium=referral&utm_content=&utm_campaign=Badge_grade)
[![CI Build](https://github.com/aegoroff/grok/actions/workflows/ci_build.yml/badge.svg)](https://github.com/aegoroff/grok/actions/workflows/ci_build.yml)

**GROK** is a powerful command-line tool like UNIX `grep` on steroids. It uses grok patterns (named regular expression macros) to simplify complex pattern matching tasks.

## Overview

Often, regular expressions become huge and hard to maintain. To resolve this, **grok patterns** (macros) can be applied. The term "grok" is borrowed from the Logstash project. Grok patterns are named references to regular expressions that can be rather complex. These regular expressions can contain references to other groks, allowing you to build complex patterns from simple, reusable components.

Instead of writing complex regular expressions, you can use a macro name defined in pattern files, making your pattern matching more readable and maintainable.

## Features

- 🚀 **Fast pattern matching** using PCRE2
- 📝 **Named pattern macros** for reusable regular expressions
- 🔗 **Pattern composition** - groks can reference other groks
- 📁 **Multiple input modes**: files, strings, and stdin
- 🎯 **Info mode** for detailed match information
- 🌐 **Multi-encoding support** - automatic BOM detection for UTF-8, UTF-16, and UTF-32 (file and stdin modes)
- 🌍 **Cross-platform** support (Linux, macOS, Windows)
- 📦 **Pre-built binaries** for easy installation
- 🔍 **Built-in pattern libraries** for common use cases

## Table of Contents

- [Installation](#installation)
- [Quick Start](#quick-start)
- [Usage](#usage)
- [Examples](#examples)
- [Building from Source](#building-from-source)
- [Pattern Files](#pattern-files)
- [License](#license)

## Installation

### Homebrew (macOS and Linux)

Add the tap (one-time setup):
```bash
brew tap aegoroff/tap
```

Install grok:
```bash
brew install aegoroff/tap/grok
```

Update grok:
```bash
brew upgrade aegoroff/tap/grok
```

### Scoop (Windows)

```bash
scoop bucket add aegoroff https://github.com/aegoroff/scoop-bucket.git
scoop install grok
```

### AUR (Arch Linux)

Install the binary package:
```bash
yay -S grok-tool-bin
```

If the package is not found, update repository information:
```bash
yay -Syyu grok-tool-bin
```

**deb (Debian / Ubuntu)**:

Download the `.deb` for your architecture (`amd64` or `arm64`) from the
[releases page](https://github.com/aegoroff/grok/releases), then:

```bash
sudo apt install ./grok_*_amd64.deb
# or: sudo apt install ./grok_*_arm64.deb
```

**rpm (Fedora / RHEL / Alma / Rocky)**:

Download the `.rpm` for your architecture (`x86_64` or `aarch64`) from the
[releases page](https://github.com/aegoroff/grok/releases), then:

```bash
sudo dnf install ./grok-*-1.x86_64.rpm
# or: sudo dnf install ./grok-*-1.aarch64.rpm
# openSUSE: sudo zypper install ./grok-*-1.x86_64.rpm
```

**apk (Alpine Linux)**:

Download the `.apk` for your architecture (`x86_64` or `aarch64`) from the
[releases page](https://github.com/aegoroff/grok/releases), then:

```bash
sudo apk add --allow-untrusted ./grok-*-r0.x86_64.apk
# or: sudo apk add --allow-untrusted ./grok-*-r0.aarch64.apk
```

### Manual Installation

1. Download pre-compiled binaries from the [releases page](https://github.com/aegoroff/grok/releases)
2. Extract and copy the executable to your desired location
3. **Linux**: Copy `*.patterns` files to `/usr/share/grok/patterns` (create the directory if it doesn't exist)
4. **Other platforms**: Place `*.patterns` files in the same directory as the executable

## Quick Start

List all available pattern macros:
```bash
grok macro
```

View the regular expression for a specific macro:
```bash
grok macro UNIXPATH
```

Match a string:
```bash
grok string -m EMAILADDRESS "user@example.com"
```

Search in a file:
```bash
grok file -m SYSLOGBASE /var/log/system.log
```

Pipe from stdin:
```bash
cat /var/log/system.log | grok stdin -m SYSLOGBASE
```

## Usage

### General Syntax

```bash
grok <COMMAND> [OPTIONS]
```

### Commands

| Command | Description |
|---------|-------------|
| `string` | Single string matching mode |
| `file` | File matching mode |
| `stdin` | Standard input (stdin) matching mode |
| `macro` | Macro information mode - display macro regexp or list all macros |

Run `grok <command> -h` or `grok <command> --help` for detailed help on any command.

### Common Options

- `-p, --patterns=<patterns>...` - One or more pattern files or directories. If not set, `/usr/share/grok/patterns` is searched on Linux, and the directory holding the `grok` executable on other platforms
- `-m, --macro=<STRING>` - Pattern macro to build regexp (required for `string`, `file`, and `stdin` commands)
- `-i, --info` - Print a record per input line: line number, whether it matched, the macro name and any captured groups. Unlike the default mode this is not a filter - non-matching lines are reported as well, and the line text itself is not printed
- `-j, --jsonl` - Print one JSON object per input line in JSONL (newline delimited JSON) format, non-matching lines included as `"matched": false`. Takes precedence over `-i` when both are given
- `-v, --invert-match` - Select non-matching lines (invert match)
- `-h, --help` - Print help and exit

Not every command accepts all of these: `-i`, `-j` and `-v` work with `string`, `file` and `stdin`; `-c` and `-n` with `file` and `stdin` only; `macro` takes just `-p` and `-h`.

### Exit Status

- `0` - the command ran to completion
- `1` - the command failed: unknown macro, unreadable file, malformed pattern file, missing `-m`, or output that could not be written

**Matching nothing is not a failure.** Unlike `grep`, `grok` does not report the match result through the exit status: `grok file -m YEAR log.txt` exits `0` whether every line matched or none did, so `grok ... || echo "no match"` never fires. Test the count instead:

```bash
[ "$(grok file -m YEAR -c log.txt)" -gt 0 ] || echo "no match"
```

Running `grok` with no command prints usage to stderr and also exits `0`.

### Command Details

#### `string` - Single String Matching

Match a single string against a grok pattern.

```bash
grok string [OPTIONS] <STRING>
```

**Arguments:**
- `STRING` - String to match

**Example:**
```bash
grok string -m EMAILADDRESS "user@example.com"
```

#### `file` - File Matching

Search for patterns in a file.

```bash
grok file [OPTIONS] <PATH>
```

**Arguments:**
- `PATH` - Full path to file to read data from

**Encoding:** UTF-8 is used by default. Files with a BOM are read as UTF-8, UTF-16 (LE/BE), or UTF-32 (LE/BE) automatically.

**Options:**
- `-c, --count` - Print only the number of matched lines
- `-n, --line-number` - Print line numbers with matching lines
- `-v, --invert-match` - Select non-matching lines (invert match)

**Example:**
```bash
grok file -m SYSLOGBASE /var/log/system.log
```

#### `stdin` - Standard Input Matching

Process input from standard input (pipes, redirects, etc.).

```bash
grok stdin [OPTIONS]
```

**Encoding:** UTF-8 is used by default. A BOM on any line switches decoding for subsequent input (useful when piping encoded log files).

**Example:**
```bash
cat /var/log/system.log | grok stdin -m SYSLOGBASE
```

**Options:**
- `-c, --count` - Print only the number of matched lines
- `-n, --line-number` - Print line numbers with matching lines
- `-v, --invert-match` - Select non-matching lines (invert match)

#### `macro` - Macro Information

Display macro information or list all available macros.

```bash
grok macro [OPTIONS] [MACRO]
```

**Arguments:**
- `MACRO` - (Optional) Macro name to expand to its real regular expression

**Examples:**
```bash
# List all available macros
grok macro

# Show the regexp for a specific macro
grok macro UNIXPATH
```
## Examples

### List Available Macros

Output all possible macro names (to pass as `-m` parameter):

```bash
grok macro
```

### View Macro Regular Expression

Output the regular expression that a macro will be expanded to:

```bash
grok macro UNIXPATH
```

**Output:**
```
(/([\w_%!$@:.,+~-]+|\\.)*)+
```

### Match a String

Match an email address:

```bash
grok string -m EMAILADDRESS "user@example.com"
```

With info mode to see captured groups:

```bash
grok string -m EMAILADDRESS -i "user@example.com"
```

### Search in a File

Search for syslog entries in a log file:

```bash
grok file -m SYSLOGBASE /var/log/system.log
```

With info mode to see line numbers and captured groups:

```bash
grok file -m SYSLOGBASE -i /var/log/system.log
```

### Process from Standard Input

Same as above but reading from stdin:

```bash
cat /var/log/system.log | grok stdin -m SYSLOGBASE
```

Or with a pipe:

```bash
tail -f /var/log/system.log | grok stdin -m SYSLOGBASE
```

### Using Custom Pattern Files

Specify custom pattern files:

```bash
grok file -p /path/to/custom.patterns -m MYCUSTOMPATTERN /path/to/file.log
```

Multiple pattern files:

```bash
grok file -p patterns/grok.patterns -p patterns/webservers.patterns -m COMBINEDAPACHELOG_LEVELED access.log
```

`webservers.patterns` builds on macros defined in `grok.patterns` (`IPORHOST`, `HTTPDATE`, `NUMBER` and others), so both files have to be listed. Passing the directory loads everything at once:

```bash
grok file -p patterns/ -m COMBINEDAPACHELOG_LEVELED access.log
```

### Invert Match

Select non-matching lines (like `grep -v`):

```bash
# Show lines that do NOT match the pattern
grok file -m SYSLOGBASE -v /var/log/system.log
```

Combine with other options:

```bash
# Show line numbers for non-matching lines
grok stdin -m SYSLOGBASE -n -v < logfile.txt
```

### JSONL Output

Output matched strings in JSONL (Newline delimited JSON) format:

```bash
grok stdin -m SYSLOGBASE -j < /var/log/system.log
```

This format is useful for further processing with tools like `jq`:

```bash
grok stdin -m SYSLOGBASE -j < /var/log/system.log | jq .
```

## Building from Source

### Prerequisites

- [Zig](https://ziglang.org/) compiler (minimum version 0.17.0)
- `flex` (or `win_flex` on Windows)
- `bison` (or `win_bison` on Windows)
- PCRE2 library (automatically handled by Zig package manager)
- Optional: [mise](https://mise.jdx.dev/) for managing Zig version and build tasks
- Optional: [just](https://github.com/casey/just) for running build commands

### Build Steps

1. Clone the repository:
```bash
git clone https://github.com/aegoroff/grok.git
cd grok
```

2. (Optional) Install the Zig version pinned in `mise.toml`:
```bash
mise install
```

3. Build the project:
```bash
mise exec -- zig build
```

Or using just:
```bash
just build ReleaseFast
```

The executable will be in `zig-out/bin/`.

4. Run tests (unit tests and fuzz tests):
```bash
mise exec -- zig build test
```

Or using just:
```bash
just test
```

5. Run fuzzing (optional, dedicated fuzz run):
```bash
mise exec -- zig build test --fuzz -Doptimize=ReleaseSafe
```

Or using just:
```bash
just fuzz
```

6. Create a release archive:
```bash
mise exec -- zig build archive -Dversion=0.6.0-dev
```

### Cross-Platform Building

The project supports cross-compilation. Use just to build for all platforms:

```bash
just build_all 0.6.0-dev
```

Or build manually for specific targets:
```bash
mise exec -- zig build archive -Dtarget=x86_64-linux-musl -Dversion=0.6.0-dev
mise exec -- zig build archive -Dtarget=aarch64-linux-musl -Dversion=0.6.0-dev
mise exec -- zig build archive -Dtarget=x86_64-macos-none -Dversion=0.6.0-dev
mise exec -- zig build archive -Dtarget=aarch64-macos-none -Dversion=0.6.0-dev
mise exec -- zig build archive -Dtarget=x86_64-windows-gnu -Dversion=0.6.0-dev
mise exec -- zig build archive -Dtarget=aarch64-windows-gnu -Dversion=0.6.0-dev
```

Archives are created in `zig-out/` as `grok-<version>-<arch>-<os>-<abi>.tar.gz` and include the binary, `LICENSE.txt`, and pattern files.

## Pattern Files

Grok uses pattern files (`.patterns`) that define named macros. The project includes several built-in pattern files:

- `grok.patterns` - Common patterns (numbers, strings, paths, etc.)
- `linuxsyslog.patterns` - Linux syslog patterns
- `webservers.patterns` - Web server log patterns
- `custom.patterns` - Custom patterns

Pattern files use a simple syntax:
```
MACRONAME regexp
```

Macros can reference other macros using `%{MACRONAME}` syntax. Named capture groups use `%{MACRONAME:fieldname}`.

PCRE2 directives that must appear at the start of the regex (such as `(*UCP)` or `(*LIMIT_MATCH=100)`) belong in the top-level definition. A direct, unnamed alias such as `ALIAS %{BASE}` preserves directives at the start of `BASE` when `ALIAS` is selected as the top-level pattern. In a composite definition, references are grouped, so `COMPOSITE %{BASE}!` cannot embed a start-only directive from `BASE`. Instead, define `BASE \w+` and put the directive on the composite: `COMPOSITE (*UCP)%{BASE}!`.

A type may follow the field name - `%{MACRONAME:fieldname:Type}`, where `Type` is one of `int`, `Int32`, `Int64`, `long`, `String`, `DateTime` or `LogLevel` - as may value mappings such as `%{NUMBER:response:'20'->LogLevel.Info,'50'->LogLevel.Fatal}`. Both forms are used by the bundled `custom.patterns` and `webservers.patterns`. The type is currently parsed and then discarded: every captured value is reported as a string.

You can also create your own pattern files and specify them with the `-p` option.

## License

Copyright (c) 2018-2026 Alexander Egorov

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
