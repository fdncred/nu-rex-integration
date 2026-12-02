# Tests for nurx.nu. Each test drives nu in a hidden Rex session, which no Rex window shows, and
# reads back what Rex recorded. It needs the rex CLI and a Rex server it can reach.
#
#   nu test.nu            # every test
#   nu test.nu layout     # only tests whose name contains "layout"
#
# The probe nu runs with -n and --no-history, and its cache and data folders point into a new
# temporary folder, so the tests leave your history, cache, and trusted layouts alone.

use std/assert
const MODULE = path self nurx.nu
const LUA = path self nurx.lua
const CHANGELOG = path self CHANGELOG.md
use $MODULE *

const LABEL = "nurx-test"

# Probe helpers ----------------------------------------------------------------------------------

# Start nu in a hidden Rex session, import the module, run SETUP, and wait for the prompt.
# VARS become environment variables of the probe, which typed commands can read.
def "probe start" [
    setup: string = ""
    --vars: record = {}
    --import: string = "*" # what `use nurx.nu` imports; "" imports the module by name
]: nothing -> record {
    let dir = $env.NURX_TEST_DIR
    let env_args = (
        {XDG_CACHE_HOME: ($dir | path join cache), XDG_DATA_HOME: ($dir | path join data)}
        | merge $vars
        | items {|k, v| $"($k)=($v)" }
    )
    # nu -n's right prompt is a clock, which `probe wait` would take for the end of the prompt
    # wherever the left prompt is short enough to leave room for it.
    let code = $"$env.PROMPT_COMMAND_RIGHT = ''\nuse ($MODULE) ($import)\n($setup)"
    let argv = [/usr/bin/env -u AWS_PROFILE ...$env_args $nu.current-exe -n --no-history -e $code]
    let r = (^rex new $LABEL --json --shell none -- ...$argv | from json)
    let p = {s: $r.session_id, b: $r.initial_windows.0.block_ids.0}
    probe wait $p
    $p
}

# A pane's screen and scrollback as text, with soft-wrapped lines joined. BLOCK defaults to the
# probe's own pane.
def "probe screen" [p: record, block?: string]: nothing -> string {
    ^rex capture -s $p.s -b ($block | default $p.b) --unwrap --trim
}

# Wait until the last line on the screen is a prompt, which ends with `>`.
def "probe wait" [p: record, --timeout: duration = 15sec]: nothing -> nothing {
    let deadline = (date now) + $timeout
    loop {
        let last = (probe screen $p | lines | where $it != "" | last 1 | get -o 0 | default "")
        if ($last | str ends-with ">") { break }
        if (date now) > $deadline { error make {msg: $"no prompt within ($timeout); last line: ($last)"} }
        sleep 200ms
    }
}

# Type CMD and press Enter, then wait for the next prompt unless --no-wait.
def "probe run" [p: record, cmd: string, --no-wait]: nothing -> nothing {
    # rex send refuses empty text, so an empty command is a bare Enter.
    if $cmd != "" { ^rex send -s $p.s -b $p.b $cmd }
    ^rex send-key -s $p.s -b $p.b enter
    if not $no_wait {
        sleep 300ms
        probe wait $p
    }
}

def "probe key" [p: record, ...keys: string]: nothing -> nothing {
    ^rex send-key -s $p.s -b $p.b ...$keys
}

# Run CODE at the probe's prompt and return its value, read back from the screen as nuon.
def "probe eval" [p: record, code: string]: nothing -> any {
    let mark = $"@@(random chars --length 8)@@"
    probe run $p $"\(($code)\) | to nuon --raw | '($mark)' + $in | print"
    probe screen $p | lines | where {|l| $l | str starts-with $mark } | last | str substring ($mark | str length).. | from nuon
}

# The OSC 7501 records Rex holds for the probe's pane.
def "probe status" [p: record]: nothing -> table {
    {session_id: $p.s, block_id: $p.b, method: program_status, args: {}}
    | to json -r
    | ^rex api call block.method $in
    | from json
    | get records
    | select -o id state msg
}

# The probe's last saved value, as nuon text, or null.
def "probe saved" [p: record]: nothing -> any {
    let file = ($env.NURX_TEST_DIR | path join cache nushell nurx last $"($p.b | str replace 'block:' '').nuon")
    if ($file | path exists) { open --raw $file } else { null }
}

# Where nurx keeps the session of the pane with Rex block BLOCK.
def "session path" [block: string, --suffix: string = ".nu"]: nothing -> path {
    $env.NURX_TEST_DIR | path join data nushell nurx sessions $"($block | str replace 'block:' '')($suffix)"
}

# The saved session of the probe's pane, or of the pane BLOCK, as text, or null.
def "probe session" [p: record, block?: string]: nothing -> any {
    let file = (session path ($block | default $p.b))
    if ($file | path exists) { open --raw $file } else { null }
}

# Make the saved session of the pane BLOCK older than the Rex server, which is how a pane Rex
# brought back after a restart looks to nurx. A minute before the server started is still newer
# than the 30 days after which nurx prunes a file, unless the server has run that long.
def "session from before restart" [block: string]: nothing -> nothing {
    let started = (^rex api call server.status | from json | get started_at | into datetime)
    touch -m -c -t ($started - 1min) (session path $block)
}

# Call CHECK until it returns something other than null or false, and return that.
def "wait for" [check: closure, --timeout: duration = 10sec]: nothing -> any {
    let deadline = (date now) + $timeout
    loop {
        let got = (do $check)
        if $got != null and $got != false { return $got }
        if (date now) > $deadline { error make {msg: $"timed out after ($timeout): (view source $check)"} }
        sleep 200ms
    }
}

# Kill every session the tests started.
def cleanup []: nothing -> nothing {
    ^rex ls --json | from json | get sessions | where label == $LABEL | each {|s| ^rex kill $s.session_id } | ignore
}

# Run CODE with the rex CLI pointed at a Rex server of its own, which no Rex app connects to, so a
# question for the apps never shows up on your screen. Returns what CODE returned.
def "with private server" [
    code: closure
    --init: string = "" # the server's init.lua
]: nothing -> any {
    let dir = ($env.NURX_TEST_DIR | path join $"server-(random chars --length 4)")
    mkdir $dir
    $init | save -f ($dir | path join init.lua)
    let address = $"unix://($dir)/rex.sock"
    job spawn {
        ^rex server run --listen $address --state-dir ($dir | path join state) --restore=false --config ($dir | path join init.lua) o+e> ($dir | path join server.log)
    } | ignore
    let outcome = (try {
        wait for {|| ($dir | path join rex.sock | path exists) }
        {value: (with-env {REX_SERVER: $address} { hide-env -i REX_SESSION REX_BLOCK; do $code })}
    } catch {|e| {error: ($e.rendered? | default $e.msg)} })
    ^rex --autostart=false -S $address server stop | complete | ignore
    if $outcome.error? != null { error make {msg: $outcome.error} }
    $outcome.value
}

# Tests ------------------------------------------------------------------------------------------

def "test isolation" [] {
    let p = (probe start)
    let got = (probe eval $p '{cache: $nu.cache-dir, data: $nu.data-dir, history: $nu.history-enabled}')
    assert ($got.cache | str starts-with $env.NURX_TEST_DIR) $"cache dir is ($got.cache)"
    assert ($got.data | str starts-with $env.NURX_TEST_DIR) $"data dir is ($got.data)"
    assert equal $got.history false
}

def "test enable checks its arguments" [] {
    assert error {|| nurx enable }
    assert error {|| nurx enable status bogus }
}

# The module's commands share a prefix with none of the rex binary's subcommands.
def "test no command hides a rex subcommand" [] {
    let names = (^$nu.current-exe -n --no-history -c $"use ($MODULE) *; scope modules | where name == nurx | get 0.commands.name | to nuon" | from nuon)
    assert ($names | is-not-empty)
    assert equal ($names | where {|n| $n == "rex" or ($n | str starts-with "rex ") }) []
    assert equal ($names | where {|n| $n != "nurx" and not ($n | str starts-with "nurx ") }) []
}

# `nurx version` matches the newest section of CHANGELOG.md.
def "test version matches the changelog" [] {
    let got = (nurx version)
    assert ($got.nurx =~ '^\d+\.\d+\.\d+$') $"($got.nurx) isn't a semantic version"
    let newest = (open --raw $CHANGELOG | lines | parse --regex '^## (?<version>\d+\.\d+\.\d+)' | get -o 0.version)
    assert equal $got.nurx $newest
    assert equal $got.nushell (version | get version)
    assert ($got.rex != null) "the Rex server should report its version"
}

def "test picker checks its input" [] {
    for bad in [null 42 [] (0x[01])] {
        assert error {|| $bad | nurx "Pick one" } $"($bad | describe) should be refused"
    }
    let too_many = (try { 1.. | nurx; "no error" } catch {|e| $e.msg })
    assert str contains $too_many "at most 2000 items"
}

# Typed alone, nurx shows its help with a Subcommands section between Usage and Flags, the way
# `help str` does, under the names the import gave the commands.
def "test nurx alone shows its help and subcommands" [] {
    let names = (scope modules | where name == nurx | get 0.commands.name | where $it != nurx | sort)
    let descriptions = (scope commands | where name in $names | sort-by name | get description)
    let not_one_line = ($descriptions | where {|d| $d == "" or ($d | str contains "\n") })
    assert equal $not_one_line [] "each command needs a one-line description"
    let section = '(?s)\nUsage:\n  > nurx [^\n]*\n\nSubcommands:\n(?<entries>.*?)\n\nFlags:'
    let entries = {|text|
        $text | ansi strip | parse -r $section | get -o 0.entries | default "" | lines
        | parse '  {name} (custom) - {description}'
    }
    let shown = (do $entries (nurx))
    assert equal $shown.name $names
    # help drops the backticks around the code it highlights.
    assert equal $shown.description ($descriptions | str replace -a '`' '')
    let plain = (do $entries (^$nu.current-exe -n --no-history -c $"use ($MODULE); nurx"))
    assert equal $plain.name ($names | each {|n| $"nurx ($n)" })
}

# No Rex app connects to the private server, so every question ends in `no_client`. Getting that
# far means rex.ui.pick accepted the items, since it checks them before it asks the apps.
def "test picker asks rex" [] {
    let inputs = [
        {|| ls $env.NURX_TEST_DIR | nurx }
        {|| ls $env.NURX_TEST_DIR | nurx --multi "Files" }
        {|| [a b c] | nurx }
        {|| 1..10 | nurx --index }
        {|| {a: 1, b: "two\nlines", c: [1 2], d: (date now)} | nurx }
        {|| "one\ntwo]]three]=]four" | nurx }
        {|| [[n v]; [x 1] [y 2]] | nurx --display {|r| $"($r.n)=($r.v)" } }
        {|| [[n v]; [x 1] [y 2]] | nurx --display v }
        {|| [{a: null, b: {|| 1 }, c: 0x[0102], d: 1.5, e: 3sec, f: 2kb, g: true, type: dir}] | nurx }
    ]
    let errors = (with private server --init $"dofile\(($LUA | to json)\)" {||
        $inputs | each {|code| try { do $code; "no error" } catch {|e| $e.msg } }
    })
    for e in ($errors | enumerate) {
        assert str contains $e.item "no Rex app is connected" $"input ($e.index)"
    }
}

# Without nurx.lua in init.lua, nurx says which line to add.
def "test picker needs nurx.lua" [] {
    let got = (with private server {|| try { [a b] | nurx; "no error" } catch {|e| $e.msg } })
    assert str contains $got "Rex has no nurx_pick action"
    assert str contains $got $"dofile\(($LUA | to json)\)"
}

def "test keeps your hooks" [] {
    let setup = '
        $env.config.hooks.pre_execution = [{|| $env.MINE_EXEC = ($env.MINE_EXEC? | default 0) + 1 }]
        $env.config.hooks.pre_prompt = [{|| $env.MINE_PROMPT = ($env.MINE_PROMPT? | default 0) + 1 }]
        $env.config.hooks.env_change.PWD = [{|_, after| $env.MINE_PWD = $after }]
        $env.config.hooks.display_output = {|| to json -r }
        nurx enable status last layout tint
        nurx enable status last layout tint
    '
    let p = (probe start $setup --vars {TEST_DIR: $env.NURX_TEST_DIR})
    probe run $p 'cd $env.TEST_DIR'
    probe run $p '^false'
    let status = (probe status $p)
    assert equal ($status | get state) [error]
    assert ($status.0.msg | str starts-with '^false · exit 1 · ')
    probe run $p '{a: [1 2]}'
    assert str contains (probe screen $p) '{"a":[1,2]}'
    assert equal (probe saved $p) '{a: [1, 2]}'
    let got = (probe eval $p '{
        exec: $env.MINE_EXEC
        prompt: $env.MINE_PROMPT
        pwd: $env.MINE_PWD
        pre_execution: ($env.config.hooks.pre_execution | length)
        pre_prompt: ($env.config.hooks.pre_prompt | length)
        pwd_hooks: ($env.config.hooks.env_change.PWD | length)
        display: (view source $env.config.hooks.display_output)
    }')
    # Yours plus status; yours plus status and tint; yours plus layout.
    assert equal [$got.pre_execution $got.pre_prompt $got.pwd_hooks] [2 3 2]
    # Your hooks ran for cd, ^false, the value, and this command.
    assert equal $got.exec 4
    assert equal $got.prompt 4
    assert equal ($got.pwd | path basename) ($env.NURX_TEST_DIR | path basename)
    # Enabling `last` twice wrapped your display hook once.
    assert equal ($got.display | split row NURX_LAST_STASH | length) 2
}

def "test last keeps your display hook" [] {
    let cases = [
        [import setup expect];
        ["*" '$env.config.hooks.display_output = {|| to json -r }' '{"a":[1,2]}']
        ["*" '$env.config.hooks.display_output = "to json -r"' '{"a":[1,2]}']
        ["*" '$env.config.hooks.display_output = "table -e"' '│ 0 │ 1 │']
        ["*" '' '[list 2 items]']
        ["*" '$env.config.hooks.display_output = null' '[list 2 items]']
        ["" '$env.config.hooks.display_output = "to json -r"' '{"a":[1,2]}']
    ]
    for c in $cases {
        let enable = if $c.import == "*" { "nurx enable last" } else { "nurx nurx enable last" }
        let p = (probe start $"($c.setup)\n($enable)" --import $c.import)
        probe run $p '{a: [1 2]}'
        assert str contains (probe screen $p) $c.expect $"import '($c.import)', setup: ($c.setup)"
        assert equal (probe saved $p) '{a: [1, 2]}' $"import '($c.import)', setup: ($c.setup)"
        ^rex kill $p.s
    }
}

# Your display hook runs inside nurx's wrapper, and what it sets in $env still reaches the prompt.
def "test last keeps what your display hook sets" [] {
    for setup in ['{|| $env.NURX_SEEN = true; table }' '"$env.NURX_SEEN = true; table"'] {
        let p = (probe start $"$env.config.hooks.display_output = ($setup)\nnurx enable last")
        probe run $p '{a: [1 2]}'
        assert equal (probe eval $p '$env.NURX_SEEN?') true $"display_output = ($setup)"
        ^rex kill $p.s
    }
}

def "test last opens explore" [] {
    let p = (probe start 'nurx enable last')
    probe run $p '[[name size]; [a 1] [b 2]]'
    let saved = (probe saved $p)
    probe run $p '^echo external'
    probe run $p '{|| 1 }'
    assert equal (probe saved $p) $saved "external output and closures keep the saved value"
    probe run $p 'nurx last'
    let layer = (wait for {|| nurx panes -s $p.s | where block_id != $p.b | get -o 0.block_id })
    wait for {|| probe screen $p $layer | str contains 'size' }
    ^rex send-key -s $p.s -b $layer q
    wait for {|| nurx panes -s $p.s | where block_id != $p.b | is-empty }
}

def "test status" [] {
    let p = (probe start "nurx enable status\n$env.NURX_STATUS_DONE_AFTER = 1sec")
    probe run $p ''
    assert equal (probe status $p) []

    probe run $p 'sleep 2sec' --no-wait
    let working = (wait for {|| probe status $p | where state == working | get -o 0 })
    assert equal $working.msg 'sleep 2sec'
    probe wait $p
    let done = (probe status $p)
    assert equal ($done | get state) [done]
    assert ($done.0.msg | str starts-with 'sleep 2sec · exit 0 · ')

    probe run $p 'ls | length'
    assert equal (probe status $p) [] "a quick success clears the record"

    probe run $p '^false'
    assert equal (probe status $p | get state) [error]

    # Enter after an open brace continues the command on a new line.
    probe run $p 'if true {' --no-wait
    probe run $p 'sleep 2sec }' --no-wait
    let multi = (wait for {|| probe status $p | where state == working | get -o 0 })
    assert equal ($multi.msg | str replace -ar ' +' ' ') 'if true { sleep 2sec }'
    probe wait $p

    probe run $p '^sleep 10' --no-wait
    wait for {|| probe status $p | where state == working | is-not-empty }
    probe key $p ctrl+c
    probe wait $p
    let idle = (probe status $p)
    assert equal ($idle | get state) [idle]
    assert str contains $idle.0.msg 'exit -2'
}

def "test status in a nested nu" [] {
    let p = (probe start 'nurx enable status')
    probe run $p $"^$nu.current-exe -n --no-history -e '$env.PROMPT_COMMAND_RIGHT = \"\"; use ($MODULE) *; nurx enable status'"
    probe run $p ''
    probe run $p '^false'
    assert not (probe screen $p | str contains 'Error:') "the inner nu's hooks failed"
    assert equal (probe status $p | get state) [error]
    probe run $p 'exit'
}

def "test status send" [] {
    let p = (probe start)
    probe run $p 'nurx status send error --msg "line one\nline two"'
    let got = (probe status $p)
    assert equal ($got | get state) [error]
    assert equal $got.0.msg 'line one line two'
}

def "test layout" [] {
    let proj = ($env.NURX_TEST_DIR | path join proj)
    let file = ($proj | path join .nurx layout.nuon)
    mkdir ($file | path dirname)
    let label = $"nurx-test-(random chars --length 6)"
    {
        label: $label
        layout: {right: ["print left-pane-ran", {below: [{run: "print top-ran", label: top}, {label: shell}]}], ratio: 0.6}
    } | to nuon | save -f $file
    let setup = "nurx enable layout\n$env.NURX_LAYOUT_COMMAND = [$nu.current-exe -n --no-history]"
    let p = (probe start $setup --vars {TEST_PROJ: $proj})
    let hint = 'run `nurx layout allow` to trust it'

    probe run $p 'cd $env.TEST_PROJ'
    assert str contains (probe screen $p) $hint
    assert equal (nurx panes -s $p.s | get tab | uniq | length) 1 "an untrusted layout opens nothing"

    probe run $p 'nurx layout allow'
    assert ($env.NURX_TEST_DIR | path join data nushell nurx layouts-allowed.nuon | path exists)
    probe run $p 'cd ..'
    probe run $p 'cd $env.TEST_PROJ'
    assert str contains (probe screen $p) $"opened the ($label) tab"
    let panes = (nurx panes -s $p.s | where tab == $label)
    assert equal ($panes | get pane) ['print left-pane-ran' top shell]
    let left = ($panes | where pane == 'print left-pane-ran' | get 0.block_id)
    wait for {|| probe screen $p $left | lines | any {|l| $l == 'left-pane-ran' } }

    probe run $p 'cd ..'
    probe run $p 'cd $env.TEST_PROJ'
    assert equal (nurx panes -s $p.s | where tab == $label | length) 3 "entering again opens no second tab"

    "\n# edited\n" | save --append $file
    probe run $p 'cd ..'
    probe run $p 'cd $env.TEST_PROJ'
    assert equal (probe screen $p | split row $hint | length) 3 "an edited layout is untrusted again"
}

def "test tint" [] {
    let prod = ($env.NURX_TEST_DIR | path join prod)
    mkdir $prod
    let p = (probe start 'nurx enable tint' --vars {TEST_PROD: $prod})
    let query = 'term query "\e]11;?\e\\" --prefix "\e]11;" --terminator "\e\\"'
    probe run $p 'cd $env.TEST_PROD'
    assert equal (probe eval $p $"($query) | decode") 'rgb:3a3a/0000/0000'
    probe run $p 'cd ..'
    # Rex answers the query only while a program-set background is in place, so after the reset
    # the query waits until ctrl+c.
    probe run $p $query --no-wait
    sleep 1.5sec
    let last = (probe screen $p | lines | where $it != "" | last)
    assert not ($last | str ends-with ">") "the background should be reset"
    probe key $p ctrl+c
    probe wait $p
}

def "test panes status events" [] {
    let p = (probe start 'nurx enable status')
    probe run $p '^false'
    assert equal (nurx panes -s $p.s | get block_id) [$p.b]
    let status = (nurx status -s $p.s)
    assert equal ($status | get state) [error]
    assert equal $status.0.block_id $p.b
    let details = (nurx panes -s $p.s --details | get 0)
    assert equal ($details.status | get state) [error]
    assert str contains (probe screen $p) '^false'
    assert equal $details.pwd (probe eval $p '$env.PWD')

    let job = (job spawn { nurx events -s $p.s | where type == terminal.pwd_changed | first | job send 0 })
    sleep 1sec
    probe run $p 'cd /'
    let event = (try { job recv --timeout 10sec } catch {|e| job kill $job; error make {msg: "no pwd_changed event"} })
    assert equal [$event.session_id $event.block_id] [$p.s $p.b]
}

# A pane's session comes back in a new nu that has the same REX_BLOCK and a file from before the
# server started, the way Rex starts a fresh shell in a pane it brings back. The new nu inherits
# nothing from the first, so the environment, variables, commands and folder can only come from
# the file. Saving the restored session again gives the same file, so a second restart loses
# nothing.
def "test session restores" [] {
    let proj = ($env.NURX_TEST_DIR | path join session-proj)
    mkdir $proj
    [
        "export def hello [] { 'hello from tools' }"
        "export def sub [] { 'sub' }"
        "export-env { $env.TOOLS_LOADED = true }"
    ] | str join "\n" | save -f ($proj | path join tools.nu)
    let setup = "$env.TO_HIDE = 1\nnurx enable session"
    let a = (probe start $setup --vars {TEST_PROJ: $proj})
    for cmd in [
        'cd $env.TEST_PROJ'
        '$env.FOO = "bar"'
        'hide-env TO_HIDE'
        'let l = {a: 1, b: [x y]}'
        'mut m = 1'
        '$m += 1'
        'const c = 5'
        'def --env greet [n: string] { $env.GREETED = $n; $"hi ($n)" }'
        'alias hi = greet nu'
        'use tools.nu hello'
        'use tools.nu'
        'let f = {|| 1 }'
        '$env.OSC7577_TOKEN = "changed"'
        '$env.NURX_STATUS_DONE_AFTER = 1sec'
    ] { probe run $a $cmd }
    let pwd = (probe eval $a '$env.PWD')
    let saved = (probe session $a)
    assert equal (ls -D -l (session path $a.b | path dirname) | get 0.mode) "rwx------" "only you can read the sessions folder"
    assert str contains $saved "# not saved: $f, a closure"
    for secret in [OSC7577_TOKEN NURX_ REX_] {
        assert not ($saved | str contains $secret) $"the file holds ($secret)"
    }
    ^rex kill $a.s
    session from before restart $a.b

    let b = (probe start $setup --vars {REX_BLOCK: $a.b})
    let screen = (probe screen $b)
    assert str contains $screen "nurx restored this pane's folder and environment"
    assert ($screen | lines | where $it != "" | last | str contains session-proj) "the first prompt is in the restored folder"
    # The commands and variables come back with the first command.
    probe run $b 'print first'
    let restorable = ($saved | lines | where {|l| not ($l | str starts-with "# not saved:") })
    assert equal (probe session $b $a.b | lines) $restorable "saving the restored session gives the same file"
    probe run $b '$m += 1'
    probe run $b 'greet x'
    let got = (probe eval $b '{
        pwd: $env.PWD
        foo: $env.FOO
        hidden: ("TO_HIDE" not-in $env)
        l: $l
        m: $m
        c: $c
        greeted: $env.GREETED
        hi: (hi)
        hello: (hello)
        sub: (tools sub)
        loaded: $env.TOOLS_LOADED
        captured: ([1] | each {|_| $l.a } | first)
        f: ("$f" in (scope variables | get name))
    }')
    assert equal $got {
        pwd: $pwd
        foo: bar
        hidden: true
        l: {a: 1, b: [x y]}
        m: 3
        c: 5
        greeted: x
        hi: "hi nu"
        hello: "hello from tools"
        sub: sub
        loaded: true
        captured: 1
        f: false
    }
}

# A pane Rex didn't restart can get a new nu, as when you leave one with `exit` and start another.
# The new nu starts in its own folder without the old one's commands, and saves over the file.
def "test session not restored without a restart" [] {
    let a = (probe start 'nurx enable session')
    let start = (probe eval $a '$env.PWD')
    probe run $a $"cd ($env.NURX_TEST_DIR | to nuon)"
    probe run $a 'def old [] {}'
    assert str contains (probe session $a) 'def old'
    ^rex kill $a.s

    let b = (probe start 'nurx enable session' --vars {REX_BLOCK: $a.b})
    assert not (probe screen $b | str contains "nurx restored") "a nu in a pane Rex didn't restart restored it"
    assert equal (probe eval $b '[$env.PWD ("old" in (scope commands | get name))]') [$start false]
    let saved = (probe session $b $a.b)
    assert not ($saved | str contains 'def old') "the old nu's command is still in the file"
    assert str contains $saved $"cd ($start | to nuon)"
}

# What hooks make is setup, as in a config that loads its modules on the first command or a
# prompt that keeps a cache in $env, and only what the commands themselves make is saved.
def "test session leaves out what hooks make" [] {
    let tools = ($env.NURX_TEST_DIR | path join lazy-tools.nu)
    "export def hello [] { 'hello' }" | save -f $tools
    let setup = $"
        $env.config.hooks.pre_execution = [
            {|| $env.LAZY_RUNS = \($env.LAZY_RUNS? | default 0\) + 1 }
            {condition: {|| $env.LAZY_RUNS == 1 }, code: \"use ($tools) hello; def lazydef [] {}; let lazyvar = 1; $env.LAZY_ENV = 1\"}
        ]
        $env.config.hooks.pre_prompt = [{|| $env.EACH_PROMPT = \(random int\) }]
        nurx enable session
    "
    let p = (probe start $setup)
    probe run $p 'let mine = (hello)'
    probe run $p '$env.MINE = 1'
    let saved = (probe session $p)
    assert str contains $saved 'let mine = "hello"'
    assert str contains $saved 'load-env {"MINE": 1}'
    for setup_made in [lazy-tools lazydef lazyvar LAZY_ENV LAZY_RUNS EACH_PROMPT] {
        assert not ($saved | str contains $setup_made) $"($setup_made) came from a hook, and was saved"
    }
}

# A file that doesn't parse is renamed and never run. One that fails part way runs once. Either
# way the other prompt hooks, here status, keep working from the next prompt on.
def "test session bad file" [] {
    let cases = [
        [content failed];
        ["def broken [ {\n" true]
        ["let ok = 1\nerror make {msg: 'nurx-boom'}\n" false]
    ]
    for c in $cases {
        let block = $"block:(random uuid)"
        mkdir (session path $block | path dirname)
        $c.content | save -f (session path $block)
        session from before restart $block
        let p = (probe start "nurx enable session status" --vars {REX_BLOCK: $block})
        probe run $p 'print first'
        if $c.failed {
            assert str contains (probe screen $p) "couldn't restore this pane's commands and variables"
            assert (session path $block --suffix .failed.nu | path exists) "the broken file is kept as .failed.nu"
        }
        let booms = (probe screen $p | split row "nurx-boom" | length)
        probe run $p ''
        probe run $p '^false'
        assert equal (probe status $p | get state) [error] "status runs after the restore"
        assert equal (probe screen $p | split row "nurx-boom" | length) $booms "the restore runs once"
        if not $c.failed {
            assert str contains (probe session $p $block) "let ok = 1" "what the restore made before it failed is kept"
        }
        ^rex kill $p.s
    }
}

# A config that loads nurx from a hook on the first command still saves that command. The
# folder and $env come back at the prompt after it, and the rest with the second command.
def "test session enabled from a hook" [] {
    let setup = "$env.config.hooks.pre_execution = [{condition: {|| ($env.NURX_SESSION? | describe) !~ '^record' }, code: 'nurx enable session; $env.AFTER_ENABLE = 1'}]"
    let a = (probe start $setup)
    probe run $a 'let first = 1; $env.FIRST = 1'
    probe run $a 'let second = 2'
    let saved = (probe session $a)
    assert str contains $saved 'let first = 1'
    # What the hook does after `nurx enable` counts as the first command's, as the README says.
    assert str contains $saved 'load-env {"AFTER_ENABLE": 1, "FIRST": 1}'
    assert str contains $saved 'let second = 2'
    ^rex kill $a.s
    session from before restart $a.b
    let b = (probe start $setup --vars {REX_BLOCK: $a.b})
    probe run $b 'let third = 3'
    assert str contains (probe screen $b) "nurx restored this pane's folder and environment"
    assert equal (probe eval $b '[$first $second $third $env.FIRST]') [1 2 3 1]
}

# The restored commands are made after the modules a hook loads on the first command, so a
# restored command or alias that calls one of them works instead of calling an external.
def "test session commands come after hooks" [] {
    let tools = ($env.NURX_TEST_DIR | path join hooked-tools.nu)
    "export def hello [] { 'hello from tools' }\nexport const GREETING = 'hi there'" | save -f $tools
    let setup = $"
        $env.config.hooks.pre_execution = [{condition: {|| \($env.LOADED? | default false\) == false }, code: \"use ($tools) [hello GREETING]; $env.LOADED = true\"}]
        nurx enable session
    "
    let a = (probe start $setup)
    probe run $a 'def callhello [] { hello }'
    probe run $a 'alias hi = hello'
    # $GREETING has to exist when nu parses the def, so this file only parses after the hook.
    probe run $a 'def greet [] { $GREETING }'
    ^rex kill $a.s
    session from before restart $a.b
    let b = (probe start $setup --vars {REX_BLOCK: $a.b})
    assert equal (probe eval $b '[(callhello) (hi) (greet)]') ["hello from tools" "hello from tools" "hi there"]
    assert not (probe screen $b | str contains "couldn't restore") "the file was checked before the hook loaded hello"
}

# Importing from a module nu already loaded makes no new commands, only new names for them. The
# session keeps that import, and keeps it again after a restore.
def "test session keeps an import of a loaded module" [] {
    let tools = ($env.NURX_TEST_DIR | path join loaded-tools.nu)
    "export def hello [] { 'hello again' }" | save -f $tools
    let setup = $"use ($tools)\nnurx enable session"
    let a = (probe start $setup)
    probe run $a $"use ($tools) hello"
    let saved = (probe session $a)
    assert str contains $saved $"use ($tools | to nuon) [hello]"
    ^rex kill $a.s
    session from before restart $a.b
    let b = (probe start $setup --vars {REX_BLOCK: $a.b})
    probe run $b 'print first'
    assert equal (probe eval $b 'hello') 'hello again'
    assert equal (probe session $b $a.b) $saved "the restored import is saved again"
}

# Sourcing config.nu again replaces the hook lists. `nurx enable session` puts its hooks back and
# keeps what the session had.
def "test session enabled again" [] {
    let p = (probe start 'nurx enable session')
    probe run $p 'let early = 1'
    probe run $p '$env.config.hooks.pre_prompt = []; $env.config.hooks.pre_execution = []'
    probe run $p 'nurx enable session'
    probe run $p 'let late = 2'
    let saved = (probe session $p)
    assert str contains $saved 'let early = 1'
    assert str contains $saved 'let late = 2'
}

# One of your pre_prompt hooks failing skips the save at that prompt, and the next one saves it.
def "test session survives a failing hook" [] {
    let p = (probe start "$env.config.hooks.pre_prompt = [{|| if ($env.BREAK? | default false) { error make {msg: 'hook broke'} } }]\nnurx enable session")
    probe run $p '$env.BREAK = true; let kept = 1'
    probe run $p '$env.BREAK = false'
    assert str contains (probe session $p) 'let kept = 1'
}

# A script or `nu -c` never prompts, so a session there would only make folders and prune.
def "test session only in an interactive nu" [] {
    let data = ($env.NURX_TEST_DIR | path join not-interactive)
    let vars = {XDG_DATA_HOME: $data, REX_BLOCK: $"block:(random uuid)"}
    let got = (with-env $vars { ^$nu.current-exe -n --no-history -c $"use ($MODULE) *; nurx enable session; $env.NURX_SESSION? | describe" })
    assert equal ($got | str trim) nothing
    assert not ($data | path exists) "it made the data folder"
}

# Starting a session moves the files of panes untouched for 30 days to the trash, and leaves
# newer files and files nurx didn't name alone. The old file lands in your Trash.
def "test session prune" [] {
    let dir = (session path "block:x" | path dirname)
    mkdir $dir
    let old = ($dir | path join $"(random uuid).nu")
    let recent = ($dir | path join $"(random uuid).nu")
    let other = ($dir | path join "notes.nu")
    for f in [$old $recent $other] { "# prune test\n" | save -f $f }
    ^touch -t 202001010000 $old $other
    let p = (probe start 'nurx enable session')
    assert not ($old | path exists) "an old session file stays"
    assert ($recent | path exists) "a recent session file is gone"
    assert ($other | path exists) "a file nurx didn't name is gone"
}

# A prompt where nothing changed leaves the file alone, even though nu, nurx and your own prompt
# hooks update variables at every prompt.
def "test session idle prompt keeps the file" [] {
    let setup = "$env.config.hooks.pre_prompt = [{|| $env.EACH_PROMPT = (random int) }]\nnurx enable session status\n$env.NURX_STATUS_DONE_AFTER = 1sec"
    let p = (probe start $setup)
    probe run $p '$env.X = 1'
    let before = (ls (session path $p.b) | get 0.modified)
    probe run $p ''
    probe run $p 'ls | length'
    probe run $p 'sleep 1100ms'
    probe run $p '^false'
    assert equal (ls (session path $p.b) | get 0.modified) $before
}

# A nu started inside the pane's nu shares its REX_BLOCK, and must leave the pane's file alone.
def "test session in a nested nu" [] {
    let p = (probe start 'nurx enable session')
    probe run $p 'def outer [] {}'
    let before = (probe session $p)
    probe run $p $"^$nu.current-exe -n --no-history -e '$env.PROMPT_COMMAND_RIGHT = \"\"; use ($MODULE) *; nurx enable session'"
    probe run $p 'def inner [] {}'
    probe run $p ''
    assert equal (probe session $p) $before "the nested nu changed the pane's file"
    probe run $p 'exit'
    probe run $p 'def after [] {}'
    let saved = (probe session $p)
    assert str contains $saved 'def after'
    assert not ($saved | str contains 'inner') "the inner nu's command was saved"
}

# The hosts the nurx on tests run on: this server, and the comma-separated host labels in
# NURX_TEST_HOSTS, such as `windows`.
def "on hosts" []: nothing -> list<string> {
    ["local" ...($env.NURX_TEST_HOSTS? | default "" | split row "," | str trim | where $it != "")]
}

def "assert no sessions left" [hosts: list<string>]: nothing -> nothing {
    for host in $hosts {
        let server = if $host == "local" { [] } else { [-S $host] }
        let left = (^rex ...$server ls --json | from json | get sessions | where label == nurx-on)
        assert equal $left [] $"nurx on kills its sessions on ($host)"
    }
}

def "test nurx on" [] {
    let hosts = (on hosts)
    let got = (nurx on $hosts {|| 1 + 1 })
    assert equal ($got | select host exit_code result) ($hosts | each {|h| {host: $h, exit_code: 0, result: 2} })
    let doubled = (nurx on $hosts {|a| 1..$a.n | each {|i| $i * 2 } } --with {n: 3})
    assert equal ($doubled | get result | uniq) [[2 4 6]]
    let failed = (nurx on $hosts {|| error make {msg: 'remote boom'} })
    assert equal ($failed | get exit_code | uniq) [1]
    assert ($failed | all {|r| $r.error | str contains 'remote boom' }) "each host reports the closure's error"
    assert no sessions left $hosts
}

# The screen turns a tab into spaces and acts on escape codes, and the closure can print anything,
# the end marker included, before it returns.
def "test nurx on carries any text" [] {
    let hosts = (on hosts)
    let text = {tab: "a\tb", escape: "\e[31mred\e[0m", crlf: "a\r\nb", wide: "日本語 😀", quotes: "'\"` %PATH% $env:X", marker: "@@nurx-on-end@@"}
    let got = (nurx on $hosts {|a| print $a.marker; print "noise"; $a } --with $text)
    assert equal ($got | get result) ($hosts | each { $text })
}

# Without input, an external that reads stdin would wait for keys at the hidden terminal.
def "test nurx on gives externals no input" [] {
    let hosts = (on hosts)
    let got = (nurx on $hosts {|| ^nu --stdin -n -c '$in | describe' } --timeout 30sec)
    assert equal ($got | get result | str trim | uniq) [string] ($got | to nuon)
    assert no sessions left $hosts
}

def "test nurx on timeout" [] {
    let hosts = (on hosts)
    let start = (date now)
    let got = (nurx on $hosts {|| sleep 1min } --timeout 2sec)
    assert (((date now) - $start) < 30sec) "the timeout covers every host at once"
    assert equal ($got | get exit_code | uniq) [null]
    assert ($got | all {|r| $r.error | str starts-with "timed out after 2sec" }) ($got | to nuon)
    assert no sessions left $hosts
}

def "test nurx on reports an unreachable host" [] {
    let got = (nurx on [nurx-no-such-host.invalid local] {|| 1 })
    assert str contains $got.0.error "isn't a host label from `rex hosts`"
    assert equal [$got.1.exit_code $got.1.result] [0 1] "the other hosts still run"
}

# Runner -----------------------------------------------------------------------------------------

def main [filter: string = ""] {
    if (which rex | is-empty) { error make {msg: "the rex CLI isn't on PATH"} }
    $env.NURX_TEST_DIR = (mktemp -d -t nurx-test.XXXXXX)
    let tests = [
        [name code];
        [isolation {|| test isolation }]
        ["enable checks its arguments" {|| test enable checks its arguments }]
        ["no command hides a rex subcommand" {|| test no command hides a rex subcommand }]
        ["version matches the changelog" {|| test version matches the changelog }]
        ["picker checks its input" {|| test picker checks its input }]
        ["nurx alone shows its help" {|| test nurx alone shows its help and subcommands }]
        ["picker asks rex" {|| test picker asks rex }]
        ["picker needs nurx.lua" {|| test picker needs nurx.lua }]
        ["keeps your hooks" {|| test keeps your hooks }]
        ["last keeps your display hook" {|| test last keeps your display hook }]
        ["last keeps what your display hook sets" {|| test last keeps what your display hook sets }]
        ["last opens explore" {|| test last opens explore }]
        [status {|| test status }]
        ["status in a nested nu" {|| test status in a nested nu }]
        ["status send" {|| test status send }]
        [layout {|| test layout }]
        [tint {|| test tint }]
        ["panes status events" {|| test panes status events }]
        ["session restores" {|| test session restores }]
        ["session not restored without a restart" {|| test session not restored without a restart }]
        ["session leaves out what hooks make" {|| test session leaves out what hooks make }]
        ["session bad file" {|| test session bad file }]
        ["session enabled from a hook" {|| test session enabled from a hook }]
        ["session commands come after hooks" {|| test session commands come after hooks }]
        ["session keeps an import of a loaded module" {|| test session keeps an import of a loaded module }]
        ["session enabled again" {|| test session enabled again }]
        ["session survives a failing hook" {|| test session survives a failing hook }]
        ["session prune" {|| test session prune }]
        ["session only in an interactive nu" {|| test session only in an interactive nu }]
        ["session idle prompt keeps the file" {|| test session idle prompt keeps the file }]
        ["session in a nested nu" {|| test session in a nested nu }]
        ["nurx on" {|| test nurx on }]
        ["nurx on carries any text" {|| test nurx on carries any text }]
        ["nurx on gives externals no input" {|| test nurx on gives externals no input }]
        ["nurx on timeout" {|| test nurx on timeout }]
        ["nurx on reports an unreachable host" {|| test nurx on reports an unreachable host }]
    ]
    let results = ($tests | where ($it.name | str contains $filter) | each {|t|
        let start = (date now)
        let error = (try { do $t.code; null } catch {|e| $e.rendered? | default $e.msg })
        cleanup
        let took = ((date now) - $start | format duration sec)
        print $"(if $error == null { 'PASS' } else { 'FAIL' }) ($t.name) \(($took)\)"
        if $error != null { print $error }
        {name: $t.name, ok: ($error == null)}
    })
    let failed = ($results | where not ok)
    if ($failed | is-empty) {
        rm --recursive $env.NURX_TEST_DIR
        print $"\n($results | length) tests passed."
    } else {
        print $"\n($results | length) tests, ($failed | length) failed. Test files: ($env.NURX_TEST_DIR)"
        exit 1
    }
}
