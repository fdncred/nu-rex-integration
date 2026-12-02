# Changelog

Each version of nurx has a section here, newest first. `nurx version` prints the version you have.

Versions follow [semantic versioning](https://semver.org). Renaming or removing a command, flag, environment variable or file location breaks someone's `config.nu`, so it bumps the major version, or the minor version while nurx is at 0.x.

## 0.3.1 - 2026-12-02

### Fixed

- `nurx enable session` restores a pane's session only after Rex restarts. A nu started in a pane Rex kept open, such as after leaving the last one with `exit`, used to go to the folder the last nu ended in and bring back its variables and commands. It now starts where you started it, and its session replaces the old one.

## 0.3.0 - 2026-11-30

### Added

- `nurx on --timeout` (`-t`) stops waiting for the hosts after a duration, and each host still running gets a `timed out` error.
- `nurx enable session` saves a pane's folder, environment changes, variables, commands, aliases and module imports to `$nu.data-dir/nurx/sessions/<block>.nu`, and restores them after Rex brings the pane back: the folder and environment at the first prompt, the rest just before the first command.

### Fixed

- With `nurx enable last`, your own `display_output` hook's changes to `$env` are kept again, as they are without nurx. That includes `$env.LAST_EXIT_CODE`, so a failure your hook catches still reaches the prompt and the `status` report.
- `nurx on` no longer hangs on a closure such as `{|| pr }`, whose external reads stdin. The closure's input is null, so the external reads nothing and ends.
- `nurx on` returns a row for every host. A host it can't reach gets an `error`, where it used to stop the whole command, and a name that isn't a label from `rex hosts` says so instead of printing Rex's connection log.
- `nurx on` results keep their tabs, escape codes and carriage returns, and what the closure prints before it returns no longer turns its result into null.
- Ctrl-C stops `nurx on` and kills its sessions. With more than one host, it could miss Ctrl-C and leave the sessions running.
- A failed Rex API call reports Rex's own message, where it used to say only "External command had a non-zero exit code".

## 0.2.0 - 2026-11-18

### Added

- Typing `nurx` on its own shows its help with a Subcommands section that lists the other commands, the way `str` does. nushell's own `help nurx` and `nurx --help` still leave that section out. With no prompt or flags, `null | nurx` shows this help too, where it used to raise an error.

### Changed

- The help for `nurx events`, `nurx on`, `nurx status send`, `nurx layout allow`, `nurx layout open`, `nurx version` and `nurx enable` starts with a one-line summary, and the details follow in their own paragraph. The Subcommands section shows that summary.

## 0.1.0 - 2026-11-18

The first version.

### Added

- `VALUE | nurx` shows a list, table, range, record or text in Rex's command palette and returns what you pick. `--multi`, `--index` and `--display` work like they do for `input list`, and Escape or Ctrl-C returns nothing. It goes through the `nurx_pick` action in `nurx.lua`, which Rex's `init.lua` loads.
- `nurx panes`, `nurx status` and `nurx events` return Rex's panes, status records and server events as tables.
- `nurx on` runs a closure in nu on other Rex hosts and returns each host's result.
- `nurx status send` reports a state for the current pane with OSC 7501.
- `nurx enable` turns on four hooks. It keeps your own hooks, and enabling a feature twice doesn't add it twice.
  - `status` reports each command to Rex as working, then done, error or idle.
  - `last` saves each displayed value, and `nurx last` opens it in `explore` in a floating pane.
  - `layout` opens a project's `.nurx/layout.nuon` as a tab once you trust it with `nurx layout allow`. `nurx layout open` opens one by hand.
  - `tint` sets the pane's background while a rule in `NURX_TINT_RULES` matches.
- `nurx version` returns the versions of nurx, nushell and the Rex server.
