# nu-rex-integration

Nushell commands and hooks for [Rex](https://www.superlogical.com/rex/docs), the terminal multiplexer. Rex keeps its sessions, tabs and panes behind a JSON API, which suits a shell that works on tables. With this module you can filter Rex's panes and events like any other table, pick from any nushell value in Rex's command palette, and run a closure on another Rex host. It also has five hooks, each off until you turn it on:

- `status` reports each command's state to Rex, so a tab in the background shows a spinner while its command runs.
- `last` keeps the last value nu displayed, and `nurx last` opens it in `explore` in a floating pane.
- `layout` opens a project's tabs from `.nurx/layout.nuon` when you `cd` into the project.
- `tint` turns the pane's background dark red in a `prod` folder.
- `session` saves a pane's folder, environment, variables and commands, and brings them back when Rex restores the pane after a restart.

It's one nushell file and a short Lua file for the picker, with no other dependencies. I've tested it with nushell 0.117.1 and Rex 0.1.0-preview.21, on macOS only.

## Install

Clone this repository. The examples here assume you cloned it to `~/src/nu-rex-integration`. Add two lines to the end of `config.nu`:

```nushell
use ~/src/nu-rex-integration/nurx.nu *
nurx enable status last layout tint session
```

Name only the features you want in `nurx enable`. Without it, you get the commands and no hooks.

Every command is `nurx` or starts with `nurx`, so none of them hides a subcommand of the `rex` binary. Import with `*`. A plain `use nurx.nu` names them `nurx nurx panes` and so on.

The picker also needs one line in Rex's `init.lua`, usually `~/.config/rex/init.lua`. Run `rex config reload` after adding it:

```lua
dofile(os.getenv("HOME") .. "/src/nu-rex-integration/nurx.lua")
```

## Commands

The flags are ordinary nushell flags, so `nurx panes --details` and `nurx panes -d` do the same thing. `help nurx panes` shows a command's flags, and so does `nurx panes --help`.

| Command             | What it does                                                                                                                                                                                                                                                                                                    |
| ------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `nurx`              | Shows the value piped into it in Rex's command palette and returns what you pick. An optional argument sets the question at the top. `--multi` (`-m`) returns a list, `--index` (`-i`) returns positions instead of items, and `--display` (`-d`) takes a column or a closure for each item's title. Typed on its own, `nurx` shows its help with the other commands listed, the way `str` does. |
| `nurx panes`        | Lists every terminal pane with its session, tab, label, focus and IDs. `--session` (`-s`) takes a session label or ID from `rex ls`, or `$env.REX_SESSION` for the session you're in. `--details` (`-d`) adds the foreground program, the folder and the status records.                                                                                                       |
| `nurx status`       | Lists every status record in every pane, newest first. `--session` (`-s`) keeps one session.                                                                                                                                                                                                                    |
| `nurx status send`  | Reports a state for this pane: `idle`, `working`, `done`, `blocked`, `error`, or `clear` to remove it. `--msg` and `--title` take text, `--progress` takes 0 to 100, `--kind` takes `permission`, `question` or `auth` for `blocked`, `--id` takes a record path such as `job/3`, and `--app` defaults to `nu`. |
| `nurx events`       | Streams the server's events as records until you press Ctrl-C. `--session` (`-s`) adds that session's pane events, `--all` (`-a`) gives every event, and `--clients` keeps the client connect and disconnect events.                                                                                            |
| `nurx on`           | Runs a closure in nu on a list of Rex hosts and returns one row per host. `--with` passes a value to the closure as its argument, and `--timeout` (`-t`) stops waiting for the hosts after a duration.                                                                                                          |
| `nurx last`         | Opens this pane's last displayed value in `explore`. `--full` (`-f`) covers the whole tab.                                                                                                                                                                                                                      |
| `nurx layout allow` | Trusts the layout file in a folder, the current one if you don't name one.                                                                                                                                                                                                                                      |
| `nurx layout open`  | Opens a folder's layout as a tab now, trusted or not.                                                                                                                                                                                                                                                           |
| `nurx enable`       | Turns on the hooks for the features you name: `status`, `last`, `layout`, `tint` or `session`.                                                                                                                                                                                                                  |
| `nurx version`      | Returns the versions of nurx, nushell and the Rex server.                                                                                                                                                                                                                                                       |

```nushell
# Pick from a value in Rex's command palette
ls | nurx
ls | nurx "Pick a file"
[nushell rex helix] | nurx --multi
[low medium high] | nurx --index
ps | nurx --display name | get pid

# Rex state as tables. $env.REX_SESSION is the session this pane is in.
nurx panes
nurx panes --session $env.REX_SESSION --details
nurx status --session $env.REX_SESSION
nurx events --session $env.REX_SESSION    # streams until Ctrl-C
nurx events --all --clients

# Report a state for this pane
nurx status send working --msg "uploading" --progress 40
nurx status send working --id job/3 --msg "building"
nurx status send blocked --kind question --msg "approve the deploy?"
nurx status send done --msg "deploy finished"
nurx status send clear

# Run a closure on Rex hosts. local is the server you're connected to.
nurx on [local] {|| sys host | get hostname }
# build and windows stand for host labels from `rex hosts`
nurx on [build windows] {|a| ls $a.dir | length } --with {dir: src}

# The last value, layouts, hooks and the version
nurx last --full
nurx layout allow    # trusts .nurx/layout.nuon in the current folder
nurx layout open ~/src/api    # any folder with a .nurx/layout.nuon
nurx enable status tint
nurx version
```

To read a pane's screen, use Rex's own `rex capture`. For a pane in another session it needs both IDs, `-s` and `-b`, and `nurx panes` lists them.

## Rex state as tables

```nushell
nurx panes --details | where process == cargo
nurx status | where state == error

# Waits for the next prompt in another pane of this session
nurx events -s $env.REX_SESSION | where type == terminal.pwd_changed | first

# The last 5 lines of another pane in this session
let pane = (nurx panes -s $env.REX_SESSION | where block_id != $env.REX_BLOCK | first)
rex capture -s $pane.session_id -b $pane.block_id --unwrap | lines | last 5
```

`nurx panes` asks the server for each session's view and keeps the terminal panes. With seven panes it took 76 ms. `--details` makes three API calls per pane in parallel and took 176 ms.

`nurx events` names each event the way Rex's Lua `rex.on` does, such as `terminal.pwd_changed` or `window_created`. Each record has `type`, `session_id`, `block_id` and `data`.

Pane events such as `terminal.pwd_changed` come only with `--session` or `--all`. Without either, you get session-level changes, such as a session starting or ending. Rex sends `terminal.pwd_changed` at every prompt, not only after a `cd`. Every `rex` call connects to the server as a client, the module's own calls included, so `nurx events` drops `client_connected` and `client_disconnected` unless you pass `--clients`.

## Pick from any value

```nushell
ls | nurx
ls | nurx --multi "Files to stage" | get name
^git branch | nurx | str trim -c '*' | str trim
$env | nurx --multi
```

![ls | nurx "Pick a file" in a Rex pane, with Rex's palette listing the files, each with a document icon and its type, size and age](images/pick-files.png)

![a list of five tool names piped into nurx --multi, with Rex's palette listing them and a Done row that reads None selected](images/pick-list.png)

`nurx` shows what you pipe into it in Rex's command palette, through [`rex.ui.pick`](https://www.superlogical.com/rex/docs/customize/custom-ui), and returns what you picked:

- A table shows one item per row. The first text column is the title and the other columns go underneath, so `ls` shows the name, then the type, size and age. `ls` rows also get a folder or document icon.
- A list shows its items and text shows its lines. You get back the item or the line.
- A record shows its fields, and you get back a record with the fields you picked.

The flags work like those of `input list`. Escape in the palette, or Ctrl-C in the shell, closes it and returns nothing.

Every Rex app connected to the server shows the question, including on your other devices, and the first answer wins. The palette lists at most 2,000 items. A longer input stops with an error before anything shows up, so narrow it with `where` or `first`.

The Lua file exists because Rex only asks the apps from an action the server runs. A script run by `rex do` can't ask, so the question goes through the `nurx_pick` action in `nurx.lua`. Without the `dofile` line in `init.lua`, `nurx` stops and prints the line to add. The action also appears in the command palette, and running it from there fails with "title is required". The server needs `rex.ui`, which Rex 0.1.0-preview.21 has and preview.20 doesn't.

## Run a closure on other hosts

```nushell
nurx on [local] {|a| 1..$a.n | each {|i| $i * 2 } } --with {n: 3}
nurx on [build-box mac-mini] {|| sys host | get hostname }    # labels from `rex hosts`
nurx on [windows] {|| ps | where name =~ nu } --timeout 30sec
```

`nurx on` returns one row per host with `host`, `exit_code`, `result` and `error`. Host names come from `rex hosts`, a server address works too, and `local` means the server you're connected to. For each host it opens a hidden session that runs `nu -n -c` with the closure's source, waits for nu to exit, reads the result off the pane's screen, and kills the session. Passing the result through screen text is a bit of a hack, but it needs nothing on the host except nu. The result crosses the screen as base64-encoded nuon, so tabs, escape codes and long lines arrive intact, and whatever the closure prints along the way stays out of it.

The hosts run the closure at the same time. When rex can't reach a host, or its closure fails, or it's still running when `--timeout` runs out, its row has `error` set. The other hosts keep their rows. `--timeout` counts from the start, for all the hosts together. Ctrl-C stops the wait, gives each unfinished host an `interrupted` error, and kills the sessions.

Some limits:

- Only the closure's source travels. Variables it captured don't exist on the other host, so pass data with `--with`, which becomes the closure's argument.
- The host needs `nu` on its login shell's PATH. With `-n`, nu doesn't load the host's config, so the host's own commands and aliases don't exist there.
- The closure's input is null, so an external that reads stdin, such as `pr` without a file, reads nothing and ends: `{|| pr }` returns `""`. Only the closure's first pipeline gets that input. A later one, as in `{|| 1; pr }`, waits for keys nobody types, until `--timeout` runs out or you press Ctrl-C.
- The closure's source and `--with` travel on nu's command line. Windows caps that at about 32,000 characters, so a bigger `--with` gets "The filename or extension is too long" there. Send a file path instead.
- Rex reads at most 1 MiB of screen, and base64 makes a result a third bigger, so a result over about 750 KiB of nuon fails with Rex's `too_large` error. Have the closure write a file instead.
- It has run against a Windows host over ssh, and against the local server both as `local` and through `-S` with the server's address.

## Hooks

`nurx enable` keeps the hooks you already have. It appends to `pre_execution`, `pre_prompt` and `env_change.PWD`, except for one `session` hook that goes first in `pre_prompt`, and tags each hook it adds with `nurx: <feature>`. Running it again replaces its own hooks instead of adding copies, so sourcing `config.nu` twice is safe.

`display_output` holds one hook, not a list, so `last` wraps the one you have. A closure stays a closure, a string stays a string, and no hook at all becomes `table`.

Call `nurx enable` at the end of `config.nu`. A later `$env.config.hooks.pre_prompt = [...]` replaces the whole list, including the hooks `nurx enable` added.

### status

Each command reports its state to Rex with OSC 7501, the [program status protocol](https://www.superlogical.com/rex/docs/build/program-status). These are the records Rex holds:

| You run                                    | Rex records                              |
| ------------------------------------------ | ---------------------------------------- |
| `sleep 4sec`, while it runs                | `working`, `sleep 4sec`                  |
| `sleep 4sec`, after it ends                | `done`, `sleep 4sec · exit 0 · 4.01 sec` |
| a command that succeeds in under 3 seconds | none, the hook clears it                 |
| `^false`                                   | `error`, `^false · exit 1 · 0.01 sec`    |
| an external command stopped with Ctrl-C    | `idle`, with exit -2                     |

In Rex 0.1.0-preview.20, a tab you aren't looking at shows a spinner while its command is `working`, and the spinner goes away when the command ends. A `done` record doesn't mark the tab. Rex's docs say the session picker marks sessions with finished or blocked work. `nurx status` lists the records whatever Rex draws.

A quick success clears the record. Otherwise every `ls` would leave a done record behind. `$env.NURX_STATUS_DONE_AFTER` sets the cutoff, 3sec by default.

The report carries your command line, and Rex shows it in its interface. A token you type on the command line shows up there too.

Rex drops a whole report when its message holds a newline or another control character, so the hook flattens a multi-line command onto one line. It also cuts messages at 200 characters.

An internal command stopped with Ctrl-C exits with 1, the same as a real failure, so it reports `error`. A hook can't tell the two apart.

Scripts can send their own reports:

```nushell
nurx status send done --msg "deploy finished"
nurx status send error --msg $"tests failed: ($failures | length)"
```

### last

```nushell
ls | sort-by size --reverse
nurx last
```

`nurx last` opens the value in `explore` in a floating pane that covers 90% of the tab, or all of it with `--full`. `q` closes it, and the scrollback underneath doesn't move.

The `display_output` hook saves every value nu displays to `$nu.cache-dir/nurx/last/<pane>.nuon`, one file per pane, and passes it on unchanged. External commands write straight to the terminal and never reach the hook, so `^echo` leaves the previous value in place. So do values `to nuon` can't write, such as closures.

A string hook can't call the module's private commands. So `nurx enable last` puts the save step in `$env.NURX_LAST_STASH` as a closure, and the wrapped string calls it, which works however you imported the module. Setting the variable yourself does nothing, because `nurx enable last` replaces it.

Two things to know before turning it on:

- It writes every displayed value to disk, secrets included. `open .env` or a printed token ends up in the cache folder.
- It saves the whole value after every display, so `open huge.csv` writes the whole table again. Nothing deletes the files of closed panes.

### layout

A project can ship `.nurx/layout.nuon`:

```nushellon
{
    label: "api"
    layout: {right: ["hx .", {below: ["cargo watch -x check", {label: "shell"}]}], ratio: 0.6}
}
```

When nu enters the folder, the hook opens a tab with that layout in the background of the current session. If a tab with the layout's label is already open, it opens nothing.

A pane is a string, a command that Rex types into a fresh nu, or a record `{run?, label?, cwd?}`. A split is `{right: [a b]}` for side by side or `{below: [a b]}` for stacked, with an optional `ratio` for the first side. `cwd` is relative to the project folder.

A layout runs commands, so the hook only opens trusted ones. Until you trust a layout, entering the folder prints a hint. Run `nurx layout allow` in the folder to trust it. That stores the file's path and SHA-256 in `$nu.data-dir/nurx/layouts-allowed.nuon`. Any edit to the file makes it untrusted again, the same as `direnv allow`. `nurx layout open` skips the trust check, because you're asking for the tab by hand.

Each pane starts `$env.NURX_LAYOUT_COMMAND`, which is `[$nu.current-exe]` by default. Rex can't set environment variables for a pane, so this is how you change what the panes run:

```nushell
$env.NURX_LAYOUT_COMMAND = [$nu.current-exe --login]
$env.NURX_LAYOUT_COMMAND = [$nu.current-exe --no-history -e "print 'started by NURX_LAYOUT_COMMAND'"]
```

The hook runs when PWD differs from what it was at the last prompt, so `cd ..; cd api` on one line doesn't open anything.

### tint

The default rules turn the background dark red in a folder named `prod` or under an `AWS_PROFILE` containing `prod`, and amber when nu runs as admin. Set your own rules in `config.nu`. The first match wins:

```nushell
$env.NURX_TINT_RULES = [
    {when: {|| $env.PWD =~ '/prod(/|$)' }, bg: "#3a0000"}
    {when: {|| ($env.KUBECONFIG? | default "") =~ 'prod' }, bg: "#3a0000"}
]
```

Before each prompt, the hook sends `OSC 11` with the matching color, or `OSC 111` to reset it. It keeps no state, so returning from an ssh session that tinted the pane resets it at the next prompt. It also overrides a background another program set with OSC 11.

It uses OSC 11 instead of Rex's `set_theme` method, because `set_theme` doesn't take effect on a pane the Rex app is showing. OSC 11 is plain output, so a nu on a remote host with this hook should tint your local pane too. Nobody has tried that yet.

Nushell has no exit hook, so leaving a tinted nu with `exit` keeps the tint. The parent shell resets it at its next prompt if it runs this hook too.

### session

When Rex brings a pane back after a restart, it keeps the pane's block ID but starts a fresh shell in it. Your variables, commands and `cd` are gone. With `session` on, nu saves what you changed in the pane whenever it changes. The first nu in that pane after the restart brings back the folder and environment at its first prompt, so the prompt shows them, and the variables and commands just before your first command runs. macOS Terminal does the same for zsh, keyed on `TERM_SESSION_ID`. I've checked that Rex 0.1.0-preview.25 keeps the block ID across a server restart.

A nu you start in a pane Rex didn't restart, such as after leaving the last one with `exit`, starts where you started it, and its session replaces the old one in the file. nurx tells the two apart by the file's age. A file saved before the Rex server started comes from a pane Rex brought back.

#### Turning it on

Add `session` to `nurx enable` at the end of `config.nu`, after the code that sets up your own hooks:

```nushell
use ~/src/nu-rex-integration/nurx.nu *
nurx enable status last layout tint session
```

New panes pick it up. In a pane that's already open, `exec nu` starts a nu with the new config in its place.

Keep both lines in `config.nu` itself, not in a hook that loads modules on the first command. Loaded on the first command, the restore comes one command late: the folder and environment come back at the prompt after the first command, replacing what it changed, and the commands with the second. A `config.nu` that loads other modules on the first command is fine. The restored commands are made after those modules load, so a restored alias of one of their commands calls it, not an external of the same name.

Importing nurx.nu and turning on its hooks adds about 7 ms to startup.

nurx writes each pane's session to `$nu.data-dir/nurx/sessions/<block>.nu`, which is `~/Library/Application Support/nushell/nurx/sessions/` on macOS. It never writes to the folder you're in or to this repository. Its state while nu runs lives in `$env.NURX_SESSION`, a record that child processes don't inherit, and `$env.NURX_SESSION_OWNER`, which they do (see the end of this section).

#### Trying it out

A quick check without restarting Rex. `touch` makes the pane's file older than the server, the way a restart leaves it. `exec nu` then replaces the shell with a fresh nu in the same pane, which restores the session as if Rex had restarted:

```nushell
cd ~/src
let x = 1
def hi [] { "hi" }
let started = (rex api call server.status | from json | get started_at | into datetime)
touch -m -t ($started - 1min) ($nu.data-dir | path join nurx sessions $"($env.REX_BLOCK | str replace 'block:' '').nu")
exec nu
```

The new nu prints `nurx restored this pane's folder and environment from <date>`, and its prompt is in `~/src`. Run `hi` and `$x`. Environment variables don't prove much this way, because `exec` passes them on to the new nu anyway.

The full check restarts Rex, which ends every program running in it:

1. In a new pane, run `cd ~/src`, `let x = 1`, `def hi [] { "hi" }` and `$env.FOO = "bar"`.
2. Look at what nurx saved: `open --raw ($nu.data-dir | path join nurx sessions $"($env.REX_BLOCK | str replace 'block:' '').nu")`.
3. Run `rex server stop`. Open the Rex app again if it doesn't reconnect by itself. It starts the server and brings back your sessions.
4. In the restored pane, the prompt is in `~/src` and nurx says it restored the session. Run `hi`, `$x` and `$env.FOO`.

`nu test.nu session` runs the automated tests. They use hidden sessions and a temporary data folder, so they leave your saved sessions alone.

To start a pane over, leave nu and start it again, or run `exec nu`. Before Rex restarts, deleting the pane's file, as in step 2, does the same. To stop saving sessions, take `session` out of `nurx enable`. Old files go to the trash after 30 days.

#### What comes back

| You ran                                      | The file has                                    |
| -------------------------------------------- | ----------------------------------------------- |
| `cd ~/src/api`                               | a `cd` back there, if the folder still exists   |
| `$env.FOO = "bar"`, `hide-env TOKEN`         | `load-env {...}` and `hide-env -i ...`          |
| `let rows = ...`, `mut n = 1`, `const c = 5` | the same lines, with the values as nuon         |
| `def`, `def --env`, `alias`                  | their source, with a def's description above it |
| `use tools.nu`, `use tools.nu [hello]`       | the same `use`, with the module's full path     |

These don't come back:

- Closures and plugin values such as dataframes, which `to nuon` can't write, and variables over 1 MB. The file lists them in `# not saved:` comments.
- Changes to `$env.config`, overlays, externs, modules you typed at the prompt, `@example` attributes, and a parameter's completer, such as `string@branches`. `view source` leaves those last two out.
- History, jobs and whatever program was running. Rex restores a program that reports itself with OSC 7577, such as Neovim, on its own.

nu doesn't record whether a variable is `mut`, so nurx calls it `mut` when the command that made it said `mut`.

#### How it decides what to save

Only what your commands do is saved. Whatever `config.nu`, `-e` or your hooks make is setup, such as modules a hook loads on the first command or a prompt cache a `pre_prompt` hook keeps in `$env`. nu numbers commands and variables in the order it makes them, so nurx notes the counts in a hook that runs last in `pre_execution` and collects what's new in one that runs first in `pre_prompt`. That's why `nurx enable` goes after your own hooks. A failing `pre_prompt` hook of yours doesn't lose a command, because the collecting hook runs before it.

With a thousand commands in scope, the hooks add about 1 ms to a plain command. A command that defines something adds about 25 ms, and one that starts with `use`, `hide`, `source` or `overlay` about 37 ms, because nurx lists the commands in scope again. These are medians from one session.

The file holds your environment variables, secrets included. On macOS and Linux only you can read its folder. nurx never saves `OSC7577_TOKEN`, `REX_*`, `NURX_*` or the prompt variables. A file that doesn't parse becomes `<block>.failed.nu` and doesn't run. When nu starts, it moves the files of panes untouched for 30 days to the trash.

A nu you start inside the pane's nu leaves the file alone. `$env.NURX_SESSION_OWNER` holds the process ID and block of the nu that owns it, and nested nus see it because it's a string.

## Versions

`nurx version` returns the versions of nurx, nushell and the Rex server. Include it in bug reports.

The version lives in `VERSION` at the top of `nurx.nu`, and [CHANGELOG.md](CHANGELOG.md) has a section for each version, newest first. The newest section always matches `VERSION`, and `nu test.nu` checks that. A section reads "Unreleased" until you tag its version.

To release a version:

1. Replace "Unreleased" in the newest section with the date, such as `## 0.1.0 - 2026-11-18`.
2. Commit, then tag the commit: `git tag v0.1.0`.

To start the next version, set `VERSION` to it and add a new `## X.Y.Z - Unreleased` section at the top of the changelog. Versions follow [semantic versioning](https://semver.org). Renaming or removing a command, flag, environment variable or file location bumps the major version, or the minor version while nurx is at 0.x.

## License

MIT. See [LICENSE](LICENSE).
