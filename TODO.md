# TODO

## Not checked yet

Most tests read Rex's state from the server in hidden sessions, which no Rex window shows. In the Rex app, the tint, the tab spinner and the picker's palette work. Nobody has checked these yet:

- picking an item in the Rex app and getting it back in nu
- the session picker's mark for a session with a finished command
- whether an `error` record marks the tab
- the tint over ssh, which needs nurx loaded in the remote nu
- a session restored by a real Rex restart. The tests start a second nu with the first one's `REX_BLOCK`, which is what Rex does, and make the file older than the server, which is how nurx detects a restart, but no test restarts Rex

The screenshots in the README come from the Rex app, and Ctrl-C closed both palettes. Nobody has picked an item through one yet.

## Known gaps

- In a `nurx on` closure, only the first pipeline's input is null. An external that reads stdin in a later pipeline waits for keys at the hidden terminal until `--timeout` runs out or you press Ctrl-C.
- `nurx on` waits for its hosts one at a time. When nushell's `par-each` runs externals at once, it can hand the terminal to a process group that has already exited, and then Ctrl-C reaches nothing. `[0.1 0.3] | par-each {|d| ^sleep $d; ^sleep 30 }` hangs on Ctrl-C in about one run in four. The hosts still run their closures at the same time, so it costs little. Once nushell fixes the race, the waits can move back into `par-each`.
- A session doesn't save `$env.config` changes, overlays, externs, modules typed at the prompt, closures, or `@example` attributes. An `overlay use` comes back as a plain `use` of the module's commands.
- A session file that fails part way through restores what came before the failure. The next prompt saves that, so the rest is lost.
