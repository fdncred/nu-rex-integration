# Nushell integration for the Rex terminal multiplexer.
#
#   use ~/src/nu-rex-integration/nurx.nu *
#   nurx enable status tint
#
# Commands return Rex's state as tables and run closures on other Rex hosts. Hooks are opt-in:
# `nurx enable` turns on only the features you name. Every command starts with `nurx`, so none
# of them hides a subcommand of the `rex` binary. `nurx` on its own shows its help and lists
# them. The picker, `VALUE | nurx`, also needs nurx.lua loaded from Rex's init.lua.

# This module's version. CHANGELOG.md has a section for each one, and test.nu checks they match.
const VERSION = "0.3.1"

const TERMINAL = "com.superlogical.terminal"
const FEATURES = [status last layout tint session]

# Rex API ----------------------------------------------------------------------------------------

# Call a server method with a record of arguments. --server picks another Rex host. A failed call
# raises rex's own message, such as a response over Rex's 1 MiB limit.
def api [method: string, args: record = {}, --server: list<string> = []]: nothing -> any {
    let call = ($args | to json -r | ^rex ...$server api call $method $in | complete)
    if $call.exit_code != 0 { error make {msg: ($call.stderr | str trim | str replace -r '^Error: ' '')} }
    $call.stdout | from json
}

# Call one of a terminal pane's methods, such as process, pwd, or program_status.
def "pane api" [
    session_id: string
    block_id: string
    method: string
    args: record = {}
    --server: list<string> = []
]: nothing -> any {
    api block.method {session_id: $session_id, block_id: $block_id, method: $method, args: $args} --server $server
}

# Rex state as tables ----------------------------------------------------------------------------

# Every terminal pane in every session, or in one session.
export def "nurx panes" [
    --session (-s): string # only this session, by ID or label
    --details (-d) # add each pane's foreground program, folder, and status records
]: nothing -> table {
    let sessions = (api session.list | get sessions | where {|s| $session == null or $s.session_id == $session or $s.label == $session })
    let panes = ($sessions | each {|s|
        let view = (api session.view {session_id: $s.session_id})
        $view.windows | each {|w|
            $w.layers | get blocks | flatten | where creator_name == $TERMINAL | each {|b| {
                session: $view.label
                tab: $w.label
                pane: $b.label
                focused: ($b.block_id == $w.focused_block_id)
                session_id: $s.session_id
                block_id: $b.block_id
            } }
        } | flatten
    } | flatten)
    if not $details { return $panes }
    $panes | par-each --keep-order {|p|
        let process = (try { pane api $p.session_id $p.block_id process } catch { {} })
        let pwd = (try { pane api $p.session_id $p.block_id pwd | get -o pwd } catch { null })
        let status = (try { pane api $p.session_id $p.block_id program_status | get records } catch { [] })
        $p
        | insert process ($process.foreground?.name?)
        | insert pwd ($pwd | default "" | str replace -r '^file://[^/]*' '')
        | insert status $status
    }
}

# Every OSC 7501 status record in every pane, newest first: what is running, blocked, failed, or done.
export def "nurx status" [--session (-s): string]: nothing -> table {
    nurx panes --details --session $session
    | where ($it.status | is-not-empty)
    | each {|p| $p.status | each {|r| {
        session: $p.session
        tab: $p.tab
        pane: $p.pane
        state: $r.state
        msg: $r.msg?
        app: $r.effective_app?
        at: ($r.updated_at | into datetime)
        session_id: $p.session_id
        block_id: $p.block_id
    } } }
    | flatten
    | sort-by at --reverse
}

# The server's events as a stream of flat records.
#
# They're named the way Rex's Lua `rex.on` names them (terminal.pwd_changed, window_created, ...).
# Every rex call connects a client, so client_* events are left out unless you pass --clients.
export def "nurx events" [
    --session (-s): string # one session's events, including its panes'; without it, only session-level changes
    --all (-a) # every server event
    --clients # keep client_* events
]: nothing -> list<record> {
    let flags = if $session != null { [-s $session] } else if $all { [--all] } else { [] }
    ^rex events --json ...$flags
    | lines
    | each {|line|
        let e = ($line | from json)
        if $e.type != "session_event" { return {type: $e.type, session_id: null, block_id: null, data: $e.payload?} }
        let inner = $e.payload.event
        if $inner.type == "block_event" {
            let creator = ($inner.payload.creator_name | split row "." | last)
            {type: $"($creator).($inner.payload.name)", session_id: $e.payload.session_id, block_id: $inner.payload.block_id, data: $inner.payload.payload?}
        } else {
            {type: $inner.type, session_id: $e.payload.session_id, block_id: null, data: $inner.payload?}
        }
    }
    | where {|e| $clients or not ($e.type | str starts-with "client_") }
}

# Closures on other hosts -----------------------------------------------------------------------

# The lines around a `nurx on` result on the host's screen. The result is base64, which has no @.
const ON_BEGIN = "@@nurx-on-begin@@"
const ON_END = "@@nurx-on-end@@"

# Run a closure in nu on each host's Rex server and collect the results.
#
# Each host gets a hidden session, which is killed afterwards. The closure's source travels as
# text, so variables it captured don't exist on the other host; pass data with --with. A host that
# can't be reached, or runs past --timeout, gets a row with the error, and the others still run.
export def "nurx on" [
    hosts: list<string> # host labels from `rex hosts`, server addresses, or "local" for this server
    code: closure
    --with: any # a value passed to the closure as its argument
    --timeout (-t): duration # stop waiting for the hosts after this long
]: nothing -> table {
    let argument = if $with == null { "" } else { $" ($with | to nuon)" }
    # The closure's input is null, so an external such as `pr` reads an empty stdin instead of
    # waiting for keys at the hidden terminal. The result is printed only once it's complete, so
    # whatever the closure prints along the way lands outside the marked lines. Base64 survives
    # the screen, which turns tabs into spaces, acts on escape codes, and wraps long lines.
    let script = $"let result = \(null | do (view source $code)($argument) | to nuon | encode base64\); print '($ON_BEGIN)' $result '($ON_END)'"
    let deadline = if $timeout == null { null } else { (date now) + $timeout }
    # Externals that par-each starts at once can leave the terminal to a process group that has
    # already exited, and then Ctrl-C reaches nothing. So the waits, which Ctrl-C has to stop, run
    # one at a time, and only the quick steps run in parallel. The hosts still run the closure at
    # the same time, since every session starts before the first wait.
    let runs = ($hosts | par-each --keep-order {|host| on start $host $script })
    let waits = ($runs | reduce --fold [] {|run, waits|
        # Once Ctrl-C stops one wait, the rest are skipped.
        let interrupted = ($waits | any {|w| $w.error? == "interrupted" })
        $waits | append (if $interrupted { {error: "interrupted"} } else { on wait $run $deadline $timeout })
    })
    $runs | zip $waits | par-each --keep-order {|pair| {host: $pair.0.host} | merge (on finish $pair.0 $pair.1) }
}

# Start SCRIPT in nu in a hidden session on HOST. A run that couldn't start has no session_id.
def "on start" [host: string, script: string]: nothing -> record {
    let server = if $host == "local" { [] } else { [-S $host] }
    let created = (^rex ...$server new nurx-on --keep-open --json -- nu -n -c $script | complete)
    if $created.exit_code != 0 {
        return {host: $host, server: $server, session_id: null, block_id: null, error: (on unreachable $host $created.stderr)}
    }
    let session = ($created.stdout | from json)
    {host: $host, server: $server, session_id: $session.session_id, block_id: $session.initial_windows.0.block_ids.0, error: null}
}

# Wait until RUN's nu exits or DEADLINE passes. Returns its exit code, or why there's none.
def "on wait" [run: record, deadline: any, timeout: any]: nothing -> record {
    if $run.session_id == null { return {} }
    # rex takes Go durations, which count nanoseconds as `ns`. --for doesn't count connecting, so
    # a nu that already exited is still reported once the deadline has passed.
    let limit = if $deadline == null { [] } else { [--for $"([($deadline - (date now)) 1ms] | math max | into int)ns"] }
    let waited = (^rex ...$run.server wait -s $run.session_id $run.block_id ...$limit --json | complete)
    # wait prints the exit as JSON, and nothing when it times out, is interrupted, or loses the server.
    if ($waited.stdout | str trim) != "" { return {exit_code: ($waited.stdout | from json | get exit_code)} }
    let why = ($waited.stderr | str trim | str replace -r '^Error: ' '')
    {error: (if ($why | str starts-with "wait timed out") { $"timed out after ($timeout)" } else { $why })}
}

# RUN's exit code, result, and error, given how its wait ENDED. Its session is killed afterwards.
def "on finish" [run: record, ended: record]: nothing -> record {
    if $run.session_id == null { return {exit_code: null, result: null, error: $run.error} }
    try {
        on read $run $ended
    } catch {|e|
        {exit_code: null, result: null, error: $e.msg}
    } finally {
        ^rex ...$run.server kill $run.session_id | complete | ignore
    }
}

# Read RUN's result off its screen.
def "on read" [run: record, ended: record]: nothing -> record {
    let text = (pane api $run.session_id $run.block_id format {format: text, unwrap: true} --server $run.server | get content)
    let screen = ($text | str trim)
    if $ended.error? != null {
        return {exit_code: null, result: null, error: ([$ended.error $screen] | where $it != "" | str join "\n")}
    }
    let body = ($text | str replace -ar '\s+' '' | parse -r $"($ON_BEGIN)\(?<data>[A-Za-z0-9+/=]*\)($ON_END)" | last 1 | get -o 0.data)
    if $body == null {
        let why = if $screen == "" { $"nu exited with code ($ended.exit_code) before printing a result" } else { $screen }
        return {exit_code: $ended.exit_code, result: null, error: $why}
    }
    {exit_code: $ended.exit_code, result: ($body | decode base64 | decode utf-8 | from nuon), error: null}
}

# Why rex couldn't open a session on HOST. A name that isn't a label from `rex hosts` is tried
# as a server address, so rex's error lists every address it probed.
def "on unreachable" [host: string, stderr: string]: nothing -> string {
    if not ($stderr | str contains "connecting to Rex server") { return ($stderr | str trim | str replace -r '^Error: ' '') }
    let labels = (try { ^rex hosts --json | from json | get hosts.host.label } catch { [] })
    if $host in $labels {
        return $"can't reach Rex host ($host): ($stderr | lines | first | str replace -r '^Error: ' '')"
    }
    $"($host) isn't a host label from `rex hosts` \(($labels | str join ', ')\), and no Rex server answers at it as an address"
}

# Picking from a value ----------------------------------------------------------------------------

# Rex's palette lists at most this many items.
const PICK_LIMIT = 2000

# The Lua half of the picker, which init.lua loads.
const PICK_LUA = path self nurx.lua

# Item icons for the `type` column that `ls` gives each row.
const PICK_ICONS = {dir: folder, file: document, symlink: link}

# VALUE as one line of text: dates as "3 days ago", nested values as nuon, control characters as
# spaces, cut at WIDTH characters.
def "pick text" [value: any, width: int = 120]: nothing -> string {
    let text = match ($value | describe -d | get type) {
        "string" => $value
        "nothing" => ""
        "datetime" => ($value | date humanize)
        "list" | "record" => ($value | to nuon --raw)
        "binary" => $"($value | bytes length) bytes"
        _ => (try { $value | into string } catch { $value | describe })
    }
    let flat = ($text | str replace -ar '[\x00-\x1f\x7f]+' ' ' | str trim)
    if ($flat | str length) > $width { $"($flat | str substring 0..<($width - 1))…" } else { $flat }
}

# What there is to pick from: a list's items, a range's numbers, a record's fields as
# {key, value} rows, or a string's lines.
def "pick rows" [input: any]: nothing -> list<any> {
    match ($input | describe -d | get type) {
        "list" => $input
        "range" => ($input | take ($PICK_LIMIT + 1))
        "record" => ($input | transpose key value)
        "string" => ($input | lines)
        _ => (error make {msg: $"pipe a list, table, range, record, or text into nurx, not ($input | describe)"})
    }
}

# One palette item for ROW. A record shows DISPLAY, or its first text column, as the title, and
# its other columns underneath.
def "pick item" [row: any, index: int, display: any]: nothing -> record {
    let shown = if $display == null { null } else if ($display | describe) == "closure" { do $display $row } else { $row | get $display }
    if ($row | describe -d | get type) != "record" {
        return {id: ($index | into string), title: (pick text ($shown | default $row))}
    }
    let fields = ($row | items {|key, value| {key: $key, value: $value} })
    let title_key = if $display == null {
        $fields | where {|f| ($f.value | describe -d | get type) == "string" } | get -o 0.key | default ($fields | get -o 0.key)
    } else if ($display | describe) == "cell-path" {
        $display | split cell-path | get -o 0.value
    }
    let title = if $display == null { pick text ($fields | where key == $title_key | get -o 0.value) } else { pick text $shown }
    let subtitle = ($fields | where key != $title_key | each {|f| $"($f.key): (pick text $f.value 40)" } | str join " · ")
    let type = ($fields | where key == type | get -o 0.value)
    let icon = ($PICK_ICONS | transpose type icon | where type == $type | get -o 0.icon)
    {id: ($index | into string), title: $title}
    | if $subtitle == "" { $in } else { insert subtitle (pick text $subtitle 200) }
    | if $icon == null { $in } else { insert icon $icon }
}

# Ask the connected Rex apps QUESTION, a rex.ui.pick table, and wait for an answer. Returns the
# picked ids, or null when the person closed the palette or pressed ctrl+c in the shell, which
# stops the action and closes the palette. rex.ui asks only from an action the server runs, so
# the question goes to the nurx_pick action that nurx.lua adds to init.lua.
def "pick ask" [question: record]: nothing -> any {
    let run = ($question | to json -r | ^rex do nurx_pick --args - | complete)
    if $run.exit_code != 0 {
        if ($run.stderr | str trim) == "Error: interrupted" { return null }
        if ($run.stderr | str contains 'no action named "nurx_pick"') {
            error make {msg: $"Rex has no nurx_pick action. Add this line to your Rex init.lua, then run `rex config reload`:\n  dofile\(($PICK_LUA | to json)\)"}
        }
        error make {msg: $"rex do nurx_pick failed: ($run.stderr | str trim)"}
    }
    let answer = ($run.stdout | from json)
    if $answer.ids? != null {
        # Lua writes an empty list as {}.
        return (if ($answer.ids | describe -d | get type) == "record" { [] } else { $answer.ids })
    }
    let reason = ($answer.reason? | default "failed")
    if $reason == "cancelled" { return null }
    let why = match $reason {
        "no_ui" => "this Rex has no rex.ui. The picker needs Rex 0.1.0-preview.21 or newer"
        "unsupported" => "no connected Rex app can show it. The apps may be older than the server"
        "no_client" => "no Rex app is connected"
        "busy" => "every Rex app is already showing a question"
        "timeout" => "nobody answered within 5 minutes"
        _ => ($answer.detail? | default $reason)
    }
    error make {msg: $"Rex couldn't show the picker: ($why)"}
}

# What the person picked, as INPUT's own values: list items, record fields, or lines. --index
# gives the positions instead.
def "pick result" [input: any, rows: list<any>, ids: list<any>, multi: bool, index: bool]: nothing -> any {
    let positions = ($ids | each {|id| $id | into int })
    if $index { return (if $multi { $positions } else { $positions.0 }) }
    let picked = ($positions | each {|i| $rows | get $i })
    if ($input | describe -d | get type) == "record" {
        return ($picked | reduce --fold {} {|f, acc| $acc | merge {($f.key): $f.value} })
    }
    if $multi { $picked } else { $picked.0 }
}

# `help nurx` with a Subcommands section after Usage, the way `str` shows its help. nushell looks
# for a module main's subcommands under the name `main`, so `help nurx` lists none. scope gives
# the names the caller imported, so a plain `use nurx.nu` lists `nurx nurx panes` and so on. The
# section borrows its colors from the help text, the heading's from Usage and the names' from
# --help, so it follows the color config and use_ansi_coloring.
def "pick help" []: nothing -> string {
    let help = (help nurx)
    let code = '(?<code>(?:\x1b\[[0-9;]*m)?)'
    let heading = ($help | parse -r $"($code)Usage" | get 0.code)
    let name = ($help | parse -r $"($code)--help" | get 0.code)
    let reset = if $heading == "" { "" } else { ansi reset }
    let entries = (
        scope commands
        | where name starts-with "nurx "
        # The first line of a command's help is its description, with backticked code highlighted.
        | each {|c| $"  ($name)($c.name) ($heading)\(custom\)($reset) - (help $c.name | lines | first)\n" }
        | str join
    )
    let parts = ($help | parse -r '(?s)^(?<usage>.*?\n  > [^\n]*\n)(?<rest>.*)$' | first)
    $"($parts.usage)\n($heading)Subcommands($reset):\n($entries)($parts.rest)"
}

# Pick from any value in Rex's command palette and get back what you picked.
#
# A table shows one item per row: its first text column as the title, the other columns
# underneath, and an icon for `ls` rows. A list shows its items, a record its fields, and text its
# lines. Escape, or ctrl+c in the shell, returns nothing. Every connected Rex app is asked, and the
# first answer wins.
#
# Typed alone, with nothing piped in and no arguments, nurx shows this help with its subcommands.
@example "pick a file" { ls | nurx }
@example "pick several branches" { ^git branch | nurx --multi "Branches to delete" }
@example "pick environment variables" { $env | nurx --multi }
export def main [
    prompt?: string # the question at the top of the palette
    --multi (-m) # tick any number of items and get a list back
    --index (-i) # return positions instead of the items
    --display (-d): oneof<cell-path, closure> # the column, or a closure, whose text titles each item
]: any -> any {
    let input = $in
    if $input == null and $prompt == null and $display == null and not ($multi or $index) {
        return (pick help)
    }
    let rows = (pick rows $input)
    if ($rows | is-empty) { error make {msg: "there is nothing to pick from"} }
    if ($rows | length) > $PICK_LIMIT {
        error make {msg: $"Rex's palette lists at most ($PICK_LIMIT) items. Narrow the input first, for example with `first ($PICK_LIMIT)` or `where`"}
    }
    let ids = (pick ask {
        title: ($prompt | default (if $multi { "Pick items" } else { "Pick an item" }))
        items: ($rows | enumerate | each {|r| pick item $r.item $r.index $display })
        multiple: $multi
    })
    if $ids == null { return null }
    pick result $input $rows $ids $multi $index
}

# Command status ---------------------------------------------------------------------------------

# Report a state for this pane with OSC 7501.
#
# Rex drops a report whose msg or title holds a control character, a newline included, so those
# become spaces, and text is cut at 200 characters.
export def "nurx status send" [
    state: string # idle, working, done, blocked, error, or clear
    --msg: string
    --id: string # slash-separated record path, such as job/3
    --title: string
    --progress: int # 0-100, only with working or blocked
    --kind: string # permission, question, or auth, only with blocked
    --app: string = "nu"
]: nothing -> nothing {
    let line = {|text|
        let flat = ($text | str replace -ar '[\x00-\x1f\x7f]+' ' ')
        let cut = if ($flat | str length) > 200 { $"($flat | str substring 0..<199)…" } else { $flat }
        $cut | encode base64
    }
    mut pairs = [$"state=($state)" $"app=($app)"]
    if $id != null { $pairs ++= [$"id=($id)"] }
    if $kind != null { $pairs ++= [$"kind=($kind)"] }
    if $progress != null { $pairs ++= [$"progress=($progress)"] }
    if $title != null { $pairs ++= [$"title=(do $line $title)"] }
    if $msg != null { $pairs ++= [$"msg=(do $line $msg)"] }
    print -n $"\e]7501;($pairs | str join ':')\e\\"
}

# pre_execution: report the command line as working. Rex drops working records at the prompt
# mark, which reedline sends after pre_prompt, so working has to be sent from here. The running
# command is kept as a record, which nu doesn't pass to child processes, so a nu started from
# this one doesn't inherit it.
def --env "status started" []: nothing -> nothing {
    let cmd = (commandline)
    if ($cmd | str trim) == "" { return }
    $env.NURX_STATUS_RUNNING = {cmd: $cmd, start: (date now)}
    nurx status send working --msg $cmd
}

# pre_prompt: report how the command ended. A quick success clears the record, so tabs don't
# collect a done mark from every `ls`.
def --env "status finished" []: nothing -> nothing {
    let running = $env.NURX_STATUS_RUNNING?
    if ($running | describe) !~ '^record' { return }
    $env.NURX_STATUS_RUNNING = null
    let took = ((date now) - $running.start)
    let code = $env.LAST_EXIT_CODE
    let msg = $"($running.cmd) · exit ($code) · ($took | format duration sec)"
    if $code < 0 {
        # Killed by a signal, usually ctrl+c. The spec asks a cancelled program to report idle.
        nurx status send idle --msg $msg
    } else if $code != 0 {
        nurx status send error --msg $msg
    } else if $took >= ($env.NURX_STATUS_DONE_AFTER? | default 3sec) {
        nurx status send done --msg $msg
    } else {
        nurx status send clear
    }
}

# Last value -------------------------------------------------------------------------------------

# Where this pane's last displayed value is kept, as nuon.
def "stash path" []: nothing -> path {
    $nu.cache-dir | path join nurx last $"($env.REX_BLOCK | str replace 'block:' '').nuon"
}

# Save the value for this pane and pass it through unchanged. Outside Rex there's no pane to
# save it for. Values `to nuon` can't write, such as closures, keep the previous file.
def "stash value" []: any -> any {
    tee {
        let value = $in
        if $value != null and ($env.REX_BLOCK? | is-not-empty) {
            try {
                let path = (stash path)
                mkdir ($path | path dirname)
                $value | to nuon | save -f $path
            }
        }
    }
}

# Open this pane's last displayed value in `explore`, in a floating layer over the tab. `q` closes it.
export def "nurx last" [
    --full (-f) # cover the whole tab instead of 90% of it
]: nothing -> nothing {
    if ($env.REX_BLOCK? | is-empty) { error make {msg: "nurx last works only in a Rex pane"} }
    let path = (stash path)
    if not ($path | path exists) {
        error make {msg: "no value saved for this pane yet. Run `nurx enable last`, then show a value"}
    }
    let window = (api session.describe_block {session_id: $env.REX_SESSION, block_id: $env.REX_BLOCK} | get block.window_id)
    let command = [$nu.current-exe "-n" "--no-history" "-c" $"open ($path | to nuon) | explore"]
    api session.new_layer {
        session_id: $env.REX_SESSION
        window_id: $window
        bounds: (if $full { [0 0 1 1] } else { [0.05 0.05 0.9 0.9] })
        focus: true
        layout: {block: {flavor: "com.superlogical.terminal.shell", label: "last value", options: {command: $command, shell: "none"}}}
    }
    | ignore
}

# display_output holds one hook, not a list, so wrap the one already there: save the value, then
# let that hook render it. A string hook is code, so the wrapper stays a string and reaches the
# stash through $env, which works however this module was imported. No hook means `table`. Your
# hook runs with `do --env`, so what it sets in $env, such as $env.LAST_EXIT_CODE, still counts.
def --env "enable last" []: nothing -> nothing {
    $env.NURX_LAST_STASH = {|| stash value }
    let current = $env.config.hooks.display_output?
    let kind = ($current | describe)
    if $kind == "string" and ($current | str contains "NURX_LAST_STASH") { return }
    if $kind == "closure" and (view source $current | str contains "NURX_LAST_STASH") { return }
    $env.config.hooks.display_output = if $kind == "closure" {
        {|| do $env.NURX_LAST_STASH | do --env $current }
    } else {
        $"do $env.NURX_LAST_STASH | do --env {|| ($current | default 'table') }"
    }
}

# Project layouts ---------------------------------------------------------------------------------

# The trusted layout files and their hashes.
def "layout trust store" []: nothing -> path {
    $nu.data-dir | path join nurx layouts-allowed.nuon
}

def "layout path" [dir: path]: nothing -> path {
    $dir | path expand | path join .nurx layout.nuon
}

# Whether this exact layout file, path and content, was trusted with `nurx layout allow`.
def "layout trusted" [file: path]: nothing -> bool {
    let hash = (open --raw $file | hash sha256)
    try { open (layout trust store) } catch { [] }
    | any {|a| $a.path == $file and $a.hash == $hash }
}

# Trust the layout file in DIR, which defaults to the current folder.
#
# Editing the file makes it untrusted again.
export def "nurx layout allow" [dir?: path]: nothing -> nothing {
    let file = (layout path ($dir | default $env.PWD))
    if not ($file | path exists) { error make {msg: $"no layout file at ($file)"} }
    let store = (layout trust store)
    mkdir ($store | path dirname)
    try { open $store } catch { [] }
    | where path != $file
    | append {path: $file, hash: (open --raw $file | hash sha256)}
    | save -f $store
}

# Turn one pane or split from layout.nuon into a node of Rex's layout tree.
def "layout tree" [node: any, dir: path]: nothing -> record {
    if ($node | describe -d | get type) == "string" { return (layout tree {run: $node} $dir) }
    let side = (["right" "below"] | where $it in $node | get -o 0)
    if $side != null {
        let pair = ($node | get $side)
        return {split: {
            direction: (if $side == "right" { "horizontal" } else { "vertical" })
            ratio: ($node.ratio? | default 0.5)
            before: (layout tree $pair.0 $dir)
            after: (layout tree $pair.1 $dir)
        }}
    }
    let cwd = if $node.cwd? == null { $dir } else { $dir | path join $node.cwd | path expand }
    let options = {command: ($env.NURX_LAYOUT_COMMAND? | default [$nu.current-exe]), shell: "none", cwd: $cwd}
    {block: {
        flavor: "com.superlogical.terminal.shell"
        label: ($node.label? | default ($node.run? | default "nu"))
        options: (if $node.run? == null { $options } else { $options | insert initial_input $"($node.run)\n" })
    }}
}

# Open DIR's .nurx/layout.nuon as a new tab in this session, unless a tab with its label is open.
#
# DIR defaults to the current folder. This doesn't check trust, since you asked for it.
export def "nurx layout open" [dir?: path]: nothing -> nothing {
    let dir = ($dir | default $env.PWD | path expand)
    let spec = (open (layout path $dir))
    let label = ($spec.label? | default ($dir | path basename))
    let view = (api session.view {session_id: $env.REX_SESSION})
    if ($view.windows | any {|w| $w.label == $label }) { return }
    api session.new_window {session_id: $env.REX_SESSION, window_label: $label, focus: false, layout: (layout tree $spec.layout $dir)}
    | ignore
    print $"opened the ($label) tab from ($dir | path join .nurx layout.nuon)"
}

# env_change.PWD: open a trusted layout, or say how to trust an untrusted one.
def "layout entered" [dir: path]: nothing -> nothing {
    let file = (layout path $dir)
    if ($env.REX_SESSION? | is-empty) or not ($file | path exists) { return }
    if (layout trusted $file) {
        nurx layout open $dir
    } else {
        print $"($file) wants to open a tab; run `nurx layout allow` to trust it"
    }
}

# Pane tint -------------------------------------------------------------------------------------

def "tint rules" []: nothing -> list<record> {
    $env.NURX_TINT_RULES? | default [
        {when: {|| $env.PWD =~ '/prod(/|$)' }, bg: "#3a0000"}
        {when: {|| ($env.AWS_PROFILE? | default "") =~ 'prod' }, bg: "#3a0000"}
        {when: {|| is-admin }, bg: "#3a2a00"}
    ]
}

# pre_prompt: set the background for the first matching rule, or reset it. It keeps no state, so
# returning from an ssh session that tinted the pane resets it.
def "tint apply" []: nothing -> nothing {
    let bg = (tint rules | where {|rule| do $rule.when } | get -o 0.bg)
    if $bg == null { print -n "\e]111\e\\" } else { print -n $"\e]11;($bg)\e\\" }
}

# Session ----------------------------------------------------------------------------------------
#
# Rex keeps a pane's block ID when it brings the pane back after a restart, and starts a fresh
# shell in it. nu saves what its commands changed to a file named after that ID, and the first nu
# in the pane after Rex restarts restores it at its first prompt.

# A variable whose value takes more memory than this isn't saved, so a big table doesn't slow
# down every prompt. The file names the ones it left out.
const SESSION_VALUE_LIMIT = 1mb

# Environment variables a session doesn't save: the ones nu, Rex or nurx set in every shell or at
# every prompt. Rex's OSC 7577 token is new each time Rex starts, and must not be written down.
const SESSION_SKIP_ENV = [PWD OLDPWD config LAST_EXIT_CODE CMD_DURATION_MS FILE_PWD CURRENT_FILE SHLVL OSC7577_TOKEN]
const SESSION_SKIP_PREFIXES = [NURX_ REX_ PROMPT_ TRANSIENT_PROMPT_]

# A pane's file is rewritten at least this often, so its age shows whether the pane still exists.
const SESSION_REFRESH = 1day

# Session files this old belong to panes that are gone, and go to the trash.
const SESSION_KEEP = 30day

# The names nurx gives session files: the block's UUID, plus .failed.nu for one that didn't
# parse, or .tmp while it's being written. Pruning deletes only these.
const SESSION_NAMES = '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(\.nu|\.failed\.nu|\.tmp)$'

const SESSION_HEADER = "# This Rex pane's nushell session, saved by `nurx enable session`, which restores it after Rex
# brings the pane back. nurx rewrites it whenever the session changes."

def "session dir" []: nothing -> path {
    $nu.data-dir | path join nurx sessions
}

# This pane's session file, named after its Rex block.
def "session file" []: nothing -> path {
    session dir | path join $"($env.REX_BLOCK | str replace 'block:' '').nu"
}

# Move the session files of panes that are gone to the trash: files nurx named, untouched for
# SESSION_KEEP. A system without a trash keeps them.
def "session prune" [dir: path]: nothing -> nothing {
    ls $dir
    | where {|f| $f.type == file and ($f.name | path basename) =~ $SESSION_NAMES and $f.modified < ((date now) - $SESSION_KEEP) }
    | each {|f| try { rm --trash $f.name } }
    | ignore
}

# When the Rex server this pane runs in started, or null if that can't be found. A server makes
# its Unix socket as it starts, so the socket's modified time says when, and reading it takes
# microseconds where asking the server takes about 20 ms.
def "server started" []: nothing -> any {
    let url = ($env.REX_SERVER? | default "")
    if ($url | str starts-with "unix://") {
        let socket = ($url | str replace -r '^unix://' '' | url decode)
        let made = (try { ls -D $socket | get 0.modified } catch { null })
        if $made != null { return $made }
    }
    try { api server.status | get started_at | into datetime } catch { null }
}

# Whether FILE holds a session to restore. A file saved before this Rex server started belongs to
# a pane Rex brought back after a restart. A newer one was saved by an earlier nu in a pane that
# stayed open, such as a nu you left with `exit`, so a nu started there now begins where you
# started it and saves over the file. If the server's start can't be found, nurx restores nothing.
def "session restorable" [file: path]: nothing -> bool {
    if not ($file | path exists) { return false }
    let started = (server started)
    $started != null and (ls -D $file | get 0.modified) < $started
}

# Whether another nu in this pane already keeps its session, so this one was started from it.
# NURX_SESSION_OWNER is a string, which nu passes on to the programs it starts, holding the
# owner's process ID and block. One left over from a nu that has exited doesn't count.
def "session nested" []: nothing -> bool {
    let owner = ($env.NURX_SESSION_OWNER? | default "" | split row " ")
    if ($owner | length) != 2 or $owner.1 != $env.REX_BLOCK or $owner.0 == ($nu.pid | into string) { return false }
    if $nu.os-info.family != unix { return true }
    (^kill -0 $owner.0 | complete | get exit_code) == 0
}

# Whether nu can parse FILE where the restore runs it. If not, it's renamed to <name>.failed.nu,
# so it's still there to look at, and the next save doesn't overwrite it.
def "session check" [file: path]: nothing -> bool {
    if (try { nu-check $file } catch { false }) { return true }
    let failed = ($file | str replace -r '\.nu$' '.failed.nu')
    mv -f $file $failed
    print -e $"nurx couldn't restore this pane's commands and variables, because ($failed) has errors"
    false
}

# Commands that can change which commands are in scope without making new ones, which
# engine-stats would show: they import or hide what already exists. Only a statement that starts
# with one counts, so `open source.txt` doesn't.
const SESSION_SCOPE_WORDS = '(?:^|[;({\n])\s*(?:use|hide|source|overlay)\b'

# The folder and $env changes FILE holds. `session save` writes them as the file's last lines,
# in this order: `load-env`, `hide-env`, then the `cd`.
def "session saved env" [file: path]: nothing -> record {
    let tail = (open --raw $file | lines | last 3 | reverse)
    let cwd = ($tail | first 1 | parse -r '^if \((?<dir>".*") \| path exists\) \{ cd ' | get -o 0.dir)
    let load = ($tail | skip 1 | where {|l| $l | str starts-with "load-env {" } | get -o 0)
    let hide = ($tail | skip 1 | where {|l| $l | str starts-with "hide-env -i " } | get -o 0)
    {
        cwd: (if $cwd == null { null } else { $cwd | from nuon })
        set: (if $load == null { {} } else { $load | str substring 9.. | from nuon })
        hidden: (if $hide == null { [] } else { $"[($hide | str substring 12..)]" | from nuon })
    }
}

# pre_prompt, after `session after`, at the first prompt: bring back the folder and $env, so the
# prompt shows them. The commands and variables come back with the first command, in `session
# restore`, after the hooks that load modules on the first command, so they can call those.
def --env "session restore env" []: nothing -> nothing {
    let file = $env.NURX_SESSION.restore_env
    if $file == null { return }
    $env.NURX_SESSION.restore_env = null
    let saved = (try { session saved env $file } catch { null })
    if $saved != null {
        load-env $saved.set
        if ($saved.hidden | is-not-empty) { hide-env -i ...$saved.hidden }
        if $saved.cwd != null and ($saved.cwd | path exists) { cd $saved.cwd }
        let changes = $env.NURX_SESSION.changes
        $env.NURX_SESSION.changes = {
            set: ($changes.set | reject -o ...$saved.hidden | merge $saved.set)
            hidden: ($changes.hidden | where $it not-in ($saved.set | columns) | append $saved.hidden | uniq)
        }
    }
    let date = (ls $file | get 0.modified | format date "%Y-%m-%d %H:%M")
    print $"nurx restored this pane's folder and environment from ($date). Its commands and variables come back with your first command."
}

# $env without the variables a session doesn't save.
def "session env" []: nothing -> record {
    let skip = ($env | columns | where {|k| $k in $SESSION_SKIP_ENV or ($SESSION_SKIP_PREFIXES | any {|p| $k | str starts-with $p }) })
    $env | reject ...$skip
}

# The custom commands and aliases in scope.
def "session names" []: nothing -> list<any> {
    [...(scope commands | where type == custom | select name decl_id) ...(scope aliases | select name decl_id)]
}

# The engine before a command runs. nu numbers commands and variables in the order it makes them,
# so the ones at or past these counts are the command's. With NAMES it also lists the commands in
# scope, for a command that imports or hides ones that already exist.
def "session mark" [names: bool]: nothing -> record {
    let stats = (scope engine-stats)
    {decls: $stats.num_decls, vars: $stats.num_vars, names: (if $names { session names } else { null }), env: (session env)}
}

# Last pre_execution hook: mark the engine before the command, after the other hooks have run.
# What they make, such as the modules a config loads on the first command, counts as setup.
def --env "session before" []: nothing -> nothing {
    let line = (commandline)
    $env.NURX_SESSION.line = $line
    $env.NURX_SESSION.mark = (session mark ($line =~ $SESSION_SCOPE_WORDS))
}

# First pre_prompt hook: add what the command made since the mark to the session. It runs before
# your own pre_prompt hooks, so what they set at every prompt, such as a prompt cache, isn't
# saved, and one of them failing doesn't lose the command. A variable is mut when the command
# that made it declared it with `mut`, since nu doesn't say. SCOPE is `scope variables` as the
# prompt sees it.
def --env "session after" [scope: list<any>]: nothing -> nothing {
    let state = $env.NURX_SESSION
    let mark = $state.mark
    if $mark == null { return }
    let declared = ($state.line | parse -r '(?:^|[\s;({|])mut\s+(?<name>[A-Za-z_][\w-]*)' | get name)
    let vars = ($scope | where {|v| $v.var_id >= $mark.vars and $v.var_id not-in $state.made.vars } | sort-by var_id)
    let names = if (scope engine-stats).num_decls > $mark.decls or $mark.names != null {
        let before = ($mark.names | default [] | each {|n| $"($n.decl_id) ($n.name)" })
        let made = ($state.made.names | each {|n| $"($n.decl_id) ($n.name)" })
        session names | where {|n|
            let key = $"($n.decl_id) ($n.name)"
            ($n.decl_id >= $mark.decls or ($mark.names != null and $key not-in $before)) and $key not-in $made
        }
    } else {
        []
    }
    let now = (session env)
    let set = ($now | items {|k, v| if $k in $mark.env and ($mark.env | get $k) == $v { null } else { {key: $k, value: $v} } } | compact)
    let removed = ($mark.env | columns | where $it not-in $now)
    $env.NURX_SESSION = ($state | merge {
        mark: null
        made: {names: ($state.made.names | append $names), vars: ($state.made.vars | append $vars.var_id)}
        mutable: ($state.mutable | append ($vars | where {|v| ($v.name | str substring 1..) in $declared } | get var_id))
        changes: {
            set: ($set | reduce --fold ($state.changes.set | reject -o ...$removed) {|e, acc| $acc | upsert $e.key $e.value })
            hidden: ($state.changes.hidden | where $it not-in $set.key | append $removed | uniq)
        }
        defs_dirty: ($state.defs_dirty or ($names | is-not-empty) or $state.line =~ $SESSION_SCOPE_WORDS)
    })
}

# How a module file is named in a `use`: its path, or for the standard library, which has no
# file on disk, its name, such as std/clip. Null for a module made at the prompt.
def "session module path" [file: any]: nothing -> any {
    if $file == null { return null }
    if $file =~ '^std(-rfc)?(/.*)?/mod\.nu$' { return ($file | str replace -r '/mod\.nu$' '' | to nuon) }
    if ($file | path type) == file { return ($file | to nuon) }
    null
}

# `use` lines for the commands and aliases in IMPORTED, which came from modules. A name that
# starts with its module's name came from `use FILE`, and the others from `use FILE [members]`.
def "session imports" [imported: list<any>, members: list<any>]: nothing -> list<string> {
    let rows = ($imported | each {|c| $members | where decl_id == $c.decl_id | first | insert name $c.name })
    $rows | get module | uniq | each {|module|
        let from = ($rows | where module == $module)
        let path = (session module path $from.0.file)
        if $path == null { return [$"# not saved: commands from module ($module), which has no file"] }
        let whole = ($from | any {|r| $r.name | str starts-with $"($module) " })
        let picked = ($from | where {|r| not ($r.name | str starts-with $"($module) ") } | get member)
        [
            ...(if $whole { [$"use ($path)"] } else { [] })
            ...(if ($picked | is-empty) { [] } else { [$"use ($path) ($picked | to nuon --raw)"] })
        ]
    } | flatten
}

# The lines that bring back one command or alias made at the prompt. A command gets its
# description as a comment, then its source, after an empty line: nu would take any comment
# right above a `def` as its description.
def "session definition" [c: record]: nothing -> list<string> {
    if $c.expansion? != null { return [$"alias ($c.name | to nuon) = ($c.expansion)"] }
    let source = (try { view source $c.name } catch { null })
    if $source == null { return [$"# not saved: ($c.name), which has no source"] }
    let help = ([$c.description $c.extra_description] | where $it != "" | str join "\n\n")
    ["" ...($help | lines | each {|l| $"# ($l)" | str trim }) $source]
}

# The lines for the commands and aliases in MADE that are still in scope, oldest first: a `use`
# for the ones imported from a module, and the source of the rest.
def "session definitions" [made: list<any>]: nothing -> record {
    let keys = ($made | each {|n| $"($n.decl_id) ($n.name)" })
    let members = (scope modules | each {|m|
        [...$m.commands ...$m.aliases] | each {|c| {decl_id: $c.decl_id, member: $c.name, module: $m.name, file: $m.file} }
    } | flatten)
    let commands = (scope commands | where type == custom | select name decl_id description extra_description)
    let aliases = (scope aliases | select name decl_id expansion)
    let ours = ([...$commands ...$aliases] | where {|c| $"($c.decl_id) ($c.name)" in $keys } | sort-by decl_id)
    {
        imports: (session imports ($ours | where decl_id in $members.decl_id) $members)
        own: ($ours | where decl_id not-in $members.decl_id | each {|c| session definition $c } | flatten)
    }
}

# One variable's line. The value is saved as nuon, which closures and plugin values can't be
# written as, and one too big for SESSION_VALUE_LIMIT is left out.
def "session variable" [v: record, mutable: bool]: nothing -> string {
    let size = ($v.mem_size | into filesize)
    if $size > $SESSION_VALUE_LIMIT { return $"# not saved: ($v.name), which takes ($size) of memory" }
    let nuon = (try { $v.value | to nuon --raw } catch { null })
    if $nuon == null { return $"# not saved: ($v.name), a ($v.value | describe)" }
    let keyword = if $v.is_const { "const" } else if $mutable { "mut" } else { "let" }
    $"($keyword) ($v.name | str substring 1..) = ($nuon)"
}

# load-env and hide-env lines for CHANGES, what the session's commands set and hid in $env.
def "session env lines" [changes: record]: nothing -> list<string> {
    let changed = ($changes.set | items {|k, v| {key: $k, value: $v, nuon: (try { $v | to nuon --raw } catch { null })} } | sort-by key)
    let loads = ($changed | where nuon != null)
    let hidden = ($changes.hidden | sort)
    [
        ...($changed | where nuon == null | each {|e| $"# not saved: $env.($e.key), a ($e.value | describe)" })
        ...(if ($loads | is-empty) { [] } else { [$"load-env {($loads | each {|e| $"($e.key | to nuon): ($e.nuon)" } | str join ', ')}"] })
        ...(if ($hidden | is-empty) { [] } else { [$"hide-env -i ($hidden | each { to nuon } | str join ' ')"] })
    ]
}

# Write TEXT to FILE through a temporary file, so a save that's cut short leaves the old file.
def "session write" [file: path, text: string]: nothing -> nothing {
    mkdir ($file | path dirname)
    let tmp = ($file | str replace -r '\.nu$' '.tmp')
    $text | save -f $tmp
    mv -f $tmp $file
}

# Last pre_prompt hook: write the session to this pane's file when it changed, once the saved
# one is restored. Listing commands
# takes milliseconds, so their lines are made again only when the session's commands may have
# changed. SCOPE is `scope variables` as the prompt sees it, which also gives the variables'
# current values.
def --env "session save" [scope: list<any>]: nothing -> nothing {
    let state = $env.NURX_SESSION
    # Until the restore has run, the file holds more than this shell does.
    if $state.restore != null { return }
    let defs = if $state.defs_dirty { session definitions $state.made.names } else { $state.defs }
    let vars = ($scope | where {|v| $v.var_id in $state.made.vars } | sort-by var_id | each {|v| session variable $v ($v.var_id in $state.mutable) })
    let cwd = ($env.PWD | to nuon)
    let body = ([...$defs.imports ...$vars ...$defs.own ...(session env lines $state.changes) $"if \(($cwd) | path exists\) { cd ($cwd) }"] | str join "\n")
    let hash = ($body | hash md5)
    let due = $hash != $state.hash or $state.saved_at == null or ((date now) - $state.saved_at) > $SESSION_REFRESH
    # A save that fails, say on a full disk, is tried again at the next prompt without a message
    # at every one.
    let saved = $due and (try { session write $state.file $"($SESSION_HEADER)\n($body)\n"; true } catch { false })
    $env.NURX_SESSION = ($state | merge {
        defs: $defs
        defs_dirty: false
        hash: (if $saved { $hash } else { $state.hash })
        saved_at: (if $saved { date now } else { $state.saved_at })
    })
}

# This shell's session state, made the first time `nurx enable session` runs in it.
def --env "session init" []: nothing -> nothing {
    $env.NURX_SESSION_OWNER = $"($nu.pid) ($env.REX_BLOCK)"
    let dir = (session dir)
    if not ($dir | path exists) {
        mkdir $dir
        # The files hold environment variables, which can be secrets. chmod is an external
        # command, which takes a couple of milliseconds, so it runs only when the folder is new.
        if $nu.os-info.family == unix { ^chmod 700 $dir }
    }
    session prune $dir
    let file = (session file)
    let line = (commandline)
    let restore = if (session restorable $file) { $file } else { null }
    $env.NURX_SESSION = {
        file: $file
        restore: $restore
        restore_env: $restore
        line: $line
        # Turned on from a hook before the first command, as in a config that loads its modules
        # on the first command, that command is part of the session.
        mark: (if $line == "" { null } else { session mark false })
        made: {names: [], vars: []}
        mutable: []
        changes: {set: {}, hidden: []}
        defs: {imports: [], own: []}
        defs_dirty: false
        hash: null
        saved_at: null
        after: {|scope| session after $scope }
        save: {|scope| session save $scope }
    }
}

# Keep this pane's session: restore the one saved before Rex restarted, if there is one, its
# folder and $env at the first prompt and the rest with the first command, then save it whenever
# it changes. A nu started from this one leaves the pane's file alone. Running it again, as after
# sourcing config.nu, puts the hooks back and keeps the session.
def --env "enable session" []: nothing -> nothing {
    if not $nu.is-interactive or ($env.REX_BLOCK? | is-empty) or (session nested) { return }
    if ($env.NURX_SESSION? | describe) !~ '^record' { session init }
    $env.config.hooks.pre_execution = (hooks with $env.config.hooks.pre_execution? session {|| session before })
    let restore = $env.NURX_SESSION.restore
    if $restore != null {
        # Restoring defines commands, so it's code in a string, which defines them in the shell's
        # own scope. It runs on the first command, after `session before` has marked the engine,
        # so what the file makes counts as that command's. The condition runs before nu parses
        # the code, after the hooks that load modules on the first command, so it checks the
        # file in the scope the code will see. It turns the restore off, so a file that fails is
        # tried only once.
        let once = {||
            if $env.NURX_SESSION.restore == null { return false }
            $env.NURX_SESSION.restore = null
            if not (session check $restore) { return false }
            $env.NURX_SESSION.line = $"($env.NURX_SESSION.line)\n(open --raw $restore)"
            if $env.NURX_SESSION.mark == null {
                $env.NURX_SESSION.mark = (session mark true)
            } else if $env.NURX_SESSION.mark.names == null {
                $env.NURX_SESSION.mark.names = (session names)
            }
            true
        }
        let hook = {condition: $once, code: $"source ($restore | to nuon)"}
        $env.config.hooks.pre_execution = (hooks with $env.config.hooks.pre_execution? "session restore" $hook)
        $env.config.hooks.pre_prompt = (hooks with --first $env.config.hooks.pre_prompt? "session restore env" {|| session restore env })
    }
    # Inside a command, `scope variables` also lists that command's own variables, so these hooks
    # are strings, which run at the prompt's level, and hand the list over.
    $env.config.hooks.pre_prompt = (hooks with --first $env.config.hooks.pre_prompt? "session after" {code: "do --env $env.NURX_SESSION.after (scope variables)"})
    $env.config.hooks.pre_prompt = (hooks with $env.config.hooks.pre_prompt? session {code: "do --env $env.NURX_SESSION.save (scope variables)"})
}

# Version ------------------------------------------------------------------------------------------

# This module's version, with the versions of nushell and the Rex server, for bug reports.
#
# `rex` is null when the server can't be reached.
export def "nurx version" []: nothing -> record {
    {
        nurx: $VERSION
        nushell: (version | get version)
        rex: (try { api server.version | get rex_version } catch { null })
    }
}

# Turning features on -----------------------------------------------------------------------------

def features [] { $FEATURES }

# HOOKS with HOOK appended, or put first with --first, tagged with FEATURE. HOOK is a closure, or
# a record with `code` and an optional `condition`. An earlier hook with the same tag is removed
# first, so enabling a feature twice doesn't run it twice. Your own hooks are kept.
def "hooks with" [hooks: any, feature: string, hook: any, --first]: nothing -> list<any> {
    let tagged = if ($hook | describe) =~ '^record' { $hook | insert nurx $feature } else { {code: $hook, nurx: $feature} }
    let rest = ($hooks | default [] | where {|h| ($h | describe) !~ '^record' or $h.nurx? != $feature })
    if $first { $rest | prepend $tagged } else { $rest | append $tagged }
}

# Turn on the hooks for the features you name.
#
# Your own hooks are kept, and running it again doesn't add a feature twice. Call it at the end of
# config.nu, because a later `$env.config.hooks.pre_prompt = [...]` replaces the whole list.
#
# status   report each command's state to Rex with OSC 7501
# last     save each displayed value for `nurx last`
# layout   open a trusted .nurx/layout.nuon tab when you cd into its folder
# tint     tint the pane's background while a rule in $env.NURX_TINT_RULES matches
# session  save the pane's folder, environment, variables, commands and aliases when they change,
#          and restore them when Rex brings the pane back after a restart
export def --env "nurx enable" [
    ...features: string@features
]: nothing -> nothing {
    let unknown = ($features | where $it not-in $FEATURES)
    if ($unknown | is-not-empty) {
        error make {msg: $"unknown feature ($unknown | str join ', '). Choose from ($FEATURES | str join ', ')"}
    }
    if ($features | is-empty) {
        error make {msg: $"name one or more features: ($FEATURES | str join ', ')"}
    }
    for feature in $features {
        match $feature {
            "status" => {
                $env.config.hooks.pre_execution = (hooks with $env.config.hooks.pre_execution? status {|| status started })
                $env.config.hooks.pre_prompt = (hooks with $env.config.hooks.pre_prompt? status {|| status finished })
            }
            "last" => { enable last }
            "layout" => {
                $env.config.hooks.env_change.PWD = (hooks with $env.config.hooks.env_change.PWD? layout {|_, after| layout entered $after })
            }
            "tint" => {
                $env.config.hooks.pre_prompt = (hooks with $env.config.hooks.pre_prompt? tint {|| tint apply })
            }
            "session" => { enable session }
        }
    }
}
