# Session bookkeeping: find the binary, name a session, start one, tag it, list
# them. All one-shot `tmux` commands; the long-lived client is `control.jl`.
#
# A multiplexer session is what makes an embedded program possible at all. It
# holds a program that outlives the view of it, it can be looked at again later,
# and - the part everything above depends on - its screen can be read back as
# text without the reader having to understand a single escape sequence.

"""The environment variable that names the multiplexer binary.

A host with a name of its own sets this once, so that the variable a user is
told to export is spelled after the program they are running.
"""
const MUX_ENV = Ref("TERMIFRAME_TMUX")

"""
    bundled_tmux() -> String | Nothing

The binary `tmux_jll` ships, or `nothing` on a platform it has no build for.

A dependency rather than a line in a README, because a package whose whole
subject is running a program in a tmux session should not be the thing that
cannot find one - and, since [`mux_bin`](@ref) does not consult `PATH`, this is
what it normally runs. Windows is the platform with no build, and there this is
`nothing` - which is an answer the rest of this handles, the same as any other
machine with no tmux on it.
"""
bundled_tmux() = try
    tmux_jll.is_available() ? tmux_jll.tmux_path : nothing
catch
    nothing
end

"""
    mux_bin() -> String | Nothing

The multiplexer binary, or `nothing` when there is none.

`tmux_jll`'s, unless [`MUX_ENV`](@ref)'s variable names another - which is the
deliberate override, and how a particular build gets tested.

`PATH` is deliberately *not* consulted: what it would cost is knowing what we
are talking to. The commands here are version-sensitive in small ways -
`capture-pane -e` keeps OSC 8 hyperlinks from 3.4 and drops the URL in 3.1c -
and one known build is one set of behaviours to reason about instead of
whatever is installed.

Nor is a binary on `PATH` one this can share a server with. The protocol
version has been 8 since 2.x, but tmux 3.6 took OpenBSD's new imsg, whose
header is `type, len, peerid, pid` in 32 bits each where it was `type`, a
16-bit `len` and 16 bits of `flags`: an older client passing its stdin sets
the flag that says a descriptor came with it, a newer server reads it as 64K
of length and hangs up - `server exited unexpectedly`, from every command -
and a newer client's descriptors never reach an older server, which only looks
for one under that flag. So a host names a server of its own
([`MUX_SOCKET`](@ref)), and what an installed tmux keeps on its own socket is
not this package's.

One thing this does not pin, and cannot: the *server* is what renders
`capture-pane` and evaluates the formats, so where one is already running on that
socket its version governs no matter which binary connects to it.

This is the answer to "is there one, and which", for a caller that wants to say
so. What actually *runs* it is [`mux_cmd`](@ref), because for the bundled binary
a path on its own is not enough.
"""
function mux_bin()
    b = get(ENV, MUX_ENV[], "")
    isempty(b) || return isfile(b) ? b : nothing
    bundled_tmux()
end

"""
    no_mux() -> String

The status line for [`mux_bin`](@ref) answering `nothing`, saying where it did
look - which is not `PATH`. Exported so a host that guards its own keystroke
paths on `mux_bin()` says the same thing this does.
"""
no_mux() = isempty(get(ENV, MUX_ENV[], "")) ?
    "no tmux: tmux_jll has no build for this platform and \$$(MUX_ENV[]) is unset" :
    "no tmux: \$$(MUX_ENV[]) names no file"

"""
    mux_cmd(args...; terminal = false, socket = true) -> Cmd | Nothing

The command that runs the multiplexer with `args` appended, or `nothing` when
there is none to run. The same two places as [`mux_bin`](@ref), in the same
order, and the environment of [`mux_env`](@ref) for either.

Built here rather than interpolated from a path at each call site, because for
the bundled binary a path is not enough - it gets `libutf8proc.so.3: cannot
open shared object file` - and what it is missing must reach the binary and
nothing under it. A tmux that starts a server hands that server its own
environment, the server copies it into the global environment it starts every
pane with, and a variable set to find tmux's libraries is then in every shell,
agent and editor in every pane - Julia's own `lib/julia` first on
`LD_LIBRARY_PATH`, its libstdc++ and libcurl ahead of the system's, for as
long as the server runs (2026-12-09). So the libraries go to the loader as an
argument ([`bundled_loader`](@ref)), and the environment is the one meant
for the panes ([`mux_env`](@ref)).

`terminal` is for a client that draws on the terminal it is run from, the full
screen `attach`: that one reads the terminal's description, and the bundled
ncurses looks for it only where `Ncurses_jll` points `TERMINFO_DIRS` - its own
compiled-in place is the build machine's. Nothing else reads terminfo since
tmux 3.2, when the client began sending the server what it read, so nothing
else is given it - and that one never starts the server whose environment the
panes get, since there is nothing to attach to until a server is running.

`socket = false` leaves out [`MUX_SOCKET`](@ref): the binary as tmux, for a
host that hands a person the command to run as their own.
"""
function mux_cmd(args::AbstractString...; terminal::Bool = false, socket::Bool = true)
    a = collect(String, args)
    # First, so a caller's own `-L` comes after it, and tmux takes the last.
    (socket && !isempty(MUX_SOCKET[])) && prepend!(a, ["-L", MUX_SOCKET[]])
    b = get(ENV, MUX_ENV[], "")
    isempty(b) || return isfile(b) ? setenv(`$b $a`, mux_env()) : nothing
    bundled_tmux() === nothing && return nothing
    jll = tmux_jll.tmux()
    env = mux_env(; terminal)
    ld = bundled_loader()
    ld === nothing || return setenv(
        `$ld --library-path $(get(jll_env(jll), "LD_LIBRARY_PATH", "")) $(jll.exec) $a`, env)
    # No loader to hand the path to: the JLL's library path in the
    # environment, where a server started by this keeps it until
    # `mux_start` takes it out of the global environment.
    setenv(`$(jll.exec) $a`, merge!(env, tmux_only()))
end

"""
The server every tmux this process runs talks to, by name: tmux's `-L`, a
socket in `\$TMUX_TMPDIR/tmux-\$UID/` beside `default`. Empty for tmux's own
choice, which is the server `\$TMUX` names, else `default`.

A host that sets it has a server no binary but the one it runs ever starts:
whatever is installed - a login's own `tmux`, byobu - keeps `default`, and the
two never meet across tmux 3.6's change to the wire ([`mux_bin`](@ref)). It
is fixed and not a version: a server is where the sessions are, and one named
for each build would leave every session on the last one behind at an upgrade.
The cost is a hand's `tmux ls`, which lists them only with `-L`, and a host run
inside another server, which reaches its sessions by a nested attach and not
by switching ([`mux_attach`](@ref)).
"""
const MUX_SOCKET = Ref("")

"""
The variables a host hands every tmux this process runs, on top of `ENV`, as
`name => value` pairs - and so the environment of a server one of them starts,
which is every pane's after it, whoever's client asks for the pane. Empty
until the host sets it; what goes here is what should outlast the process,
such as a path to a link the host keeps pointed at something live.
"""
const MUX_SET = Ref(Pair{String,String}[])

"""
    mux_env(; terminal = false) -> Dict{String,String}

The environment every tmux this process runs is given: `ENV` with
[`MUX_SET`](@ref) over it, less the entry `Ncurses_jll` adds to
`TERMINFO_DIRS` when it is loaded - appended, or the whole of it where there
was none.

Every client and not only the one that starts the server, because which one
that is cannot be known before it runs, and because the others are not
nothing either: one that makes or attaches to a session copies the variables
on tmux's `update-environment` list into it. It is what a session of ours is
made to hold over whatever the server has ([`mux_start`](@ref)).

`TERMINFO_DIRS` because one with no empty entry in it replaces the places the
system's ncurses looks, so a pane's programs would read the artifact's
database and not the system's. `terminal` keeps it, for the client that needs
it ([`mux_cmd`](@ref)).
"""
function mux_env(; terminal::Bool = false)
    env = Dict{String,String}(ENV)
    terminal || drop_terminfo!(env)
    for (k, v) in MUX_SET[]
        env[k] = v
    end
    env
end

jll_env(jll::Cmd) = Dict{String,String}(split(kv, '='; limit = 2) for kv in jll.env)

"""
    tmux_only() -> Dict{String,String}

What the bundled binary is run with that is for it alone: the JLL's library
path, where there is no loader to hand it to as an argument
([`bundled_loader`](@ref)) - `DYLD_FALLBACK_LIBRARY_PATH` on macOS,
`LD_LIBRARY_PATH` on FreeBSD. Empty on Linux, and for any other binary.

A server started with it holds it in its global environment, which is every
pane's, so [`mux_start`](@ref) takes it out ([`mux_session_env`](@ref)) - by
value, so that a server holding anything else, which this did not start, is
left as it is.
"""
function tmux_only()
    out = Dict{String,String}()
    (isempty(get(ENV, MUX_ENV[], "")) && bundled_tmux() !== nothing &&
     bundled_loader() === nothing) || return out
    theirs = jll_env(tmux_jll.tmux())
    for k in ("LD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH")
        v = get(theirs, k, nothing)
        v === nothing || v == get(ENV, k, nothing) || (out[k] = v)
    end
    out
end

function drop_terminfo!(env::Dict{String,String})
    v = get(env, "TERMINFO_DIRS", nothing)
    ti = try
        joinpath(tmux_jll.Ncurses_jll.artifact_dir, "share", "terminfo")
    catch
        nothing
    end
    (v === nothing || ti === nothing) && return env
    if v == ti
        delete!(env, "TERMINFO_DIRS")
    elseif endswith(v, ":" * ti)
        env["TERMINFO_DIRS"] = chop(v; tail = length(ti) + 1)
    end
    env
end

"""
    bundled_loader() -> String | Nothing

The dynamic loader the bundled binary names, which runs it with the JLL's
library path as an argument, `--library-path`, so nothing is added to its
environment - glibc's loader and musl's both take it, and it leaves
`/proc/self/exe` the loader, which tmux does not read. `nothing` off Linux, and
for a binary that names no loader.
"""
const BUNDLED_LOADER = Ref{Union{Nothing,String}}()
function bundled_loader()
    isassigned(BUNDLED_LOADER) && return BUNDLED_LOADER[]
    BUNDLED_LOADER[] = try
        bin = bundled_tmux()
        ld = Sys.islinux() && bin !== nothing ? elf_interp(bin) : nothing
        ld !== nothing && isfile(ld) ? ld : nothing
    catch
        nothing
    end
end

"""
    elf_interp(path) -> String | Nothing

The program interpreter an ELF executable names (`PT_INTERP`), or `nothing`
for a file that is not one or names none: the loader the kernel would have run
it with, which is the one that can run it by hand.
"""
function elf_interp(path::AbstractString)
    open(path) do io
        read(io, 4) == b"\x7fELF" || return nothing
        class, order = read(io, UInt8), read(io, UInt8)
        (class in (0x01, 0x02) && order in (0x01, 0x02)) || return nothing
        wide = class == 0x02
        fix(x) = order == 0x01 ? ltoh(x) : ntoh(x)
        word(T, at) = (seek(io, at); fix(read(io, T)))
        addr(at) = wide ? word(UInt64, at) : UInt64(word(UInt32, at))
        phoff = addr(wide ? 0x20 : 0x1c)
        size, count = word(UInt16, wide ? 0x36 : 0x2a), word(UInt16, wide ? 0x38 : 0x2c)
        for i in 0:Int(count) - 1
            ph = phoff + UInt64(i) * size
            word(UInt32, ph) == 0x3 || continue                  # PT_INTERP
            off, len = addr(ph + (wide ? 8 : 4)), addr(ph + (wide ? 32 : 16))
            seek(io, off)
            return rstrip(String(read(io, Int(len))), '\0')
        end
        nothing
    end
end

"""
    mux_name(prefix, parts...; kind = :shell) -> String

What to *call* a session, out of the parts that say which one it is: `prefix`
first, which is what a host lists its own by ([`mux_sessions`](@ref),
[`mux_list`](@ref)) - a session someone started by hand is not a host's to list
or to kill.

This is a label and not an identity: the things worth naming a session after -
the branch it is on, what was in view when it was opened - change under a
session that has not moved. What a session *is* lives in its options; see
[`mux_tag!`](@ref).

Empty parts are dropped, and `kind` is appended unless it is `:shell`, so a
shell and an agent in the same place are two different names.

tmux does not reject `.` or `:` in a session name, it silently rewrites them to
`_`, so `app-Distributed.jl-198` is created and then cannot be found under the
name it was asked for. Doing the same substitution here means the name held on
this side is the name the server holds. `/` it leaves alone, which is what lets
a branch keep its owner prefix.
"""
function mux_name(prefix::AbstractString, parts::AbstractString...; kind::Symbol = :shell)
    clean(x) = replace(String(x), '.' => '_', ':' => '_')
    out = [String(prefix)]
    for p in parts
        isempty(p) || push!(out, clean(p))
    end
    kind === :shell || push!(out, String(kind))
    join(out, '-')
end


"""
    mux(args...) -> (ok, output)
    mux(cmds::Vector{Vector{String}}) -> (ok, output)

Run one multiplexer command, or several in order - stopping at the first that
fails - with the output of all of them.

Down the command pipe while one is open ([`mux_pipe_open`](@ref)), and as a
`tmux` process otherwise: a process is ~3 ms, the same command on the pipe
0.04 to 0.16 ms (3.5a). Which one ran is not the caller's concern; what each
needs quoting against is, and differs, so it is done here -
[`mux_line`](@ref) for the pipe and [`mux_spawn`](@ref) for a process.
A command with a newline in it cannot be written as a control line and is
spawned whatever is open.

Never throws: every caller is on a keystroke path where a missing binary or a
dead server has to become a status line, not a backtrace.
"""
mux(args::AbstractString...) = mux([String[String(a) for a in args]])

function mux(cmds::Vector{Vector{String}})
    c = mux_pipe()
    if c !== nothing && !any(cmd -> any(a -> occursin('\n', a) || occursin('\r', a), cmd), cmds)
        out = IOBuffer()
        for (i, cmd) in enumerate(cmds)
            ok, lines = mux_ask(c, mux_line(cmd))
            # A pipe that died under the ask is not an answer: the rest go as
            # processes. Everything sent this way is idempotent or says so -
            # a `new-session` that did get through is `duplicate session`.
            (!ok && c.dead) && return mux_spawn(cmds[i:end])
            for l in lines
                println(out, l)
            end
            ok || return (false, String(take!(out)))
        end
        return (true, String(take!(out)))
    end
    mux_spawn(cmds)
end

"""
    mux_spawn(args...) -> (ok, output)

Run one multiplexer command as a process of its own, whatever pipe is open.

For the commands that are about the client asking: `switch-client` moves the
client it came from, which down the pipe would be the pipe, and an attach is a
client of its own ([`mux_seen!`](@ref)).

Several commands are one process, joined by `;`. In an argument, a `;` at the
end is a separator too - `set @x 'y;'` sets `y`, measured on 3.5a - so one is
sent as `\\;`, which tmux reads as the character. The rule is the argument
list's: on a control line a quoted `'y;'` is `y;`, and that is `mux_line`'s.
"""
mux_spawn(args::AbstractString...) = mux_spawn([String[String(a) for a in args]])

function mux_spawn(cmds::Vector{Vector{String}})
    argv = String[]
    for cmd in cmds
        isempty(argv) || push!(argv, ";")
        for a in cmd
            push!(argv, endswith(a, ';') ? string(chop(a), "\\;") : a)
        end
    end
    cmd = mux_cmd(argv...)
    cmd === nothing && return (false, no_mux())
    try
        out = read(pipeline(cmd; stderr = devnull), String)
        (true, out)
    catch e
        (false, e isa ProcessFailedException ? "" : first(sprint(showerror, e), 80))
    end
end

"""
    mux_line(args) -> String

One command as a control-mode line: each argument as a word of tmux's own
command syntax, which is not a shell's. An argument of the plainest characters
goes as it is; any other is single-quoted, and inside single quotes tmux takes
every character as itself - `#`, `\$`, `~`, `{`, `;` and `\\` included - with a
quote written as `'\\''`, quoted strings running together into one word as in
a shell. Measured on 3.5a: `'y;'` is `y;`, `'a\\;'` is `a\\;`, `'it'\\''s'` is
`it's`, `'a#b'` is `a#b`.
"""
function mux_line(args::AbstractVector{<:AbstractString})
    io = IOBuffer()
    for (i, a) in enumerate(args)
        i == 1 || print(io, ' ')
        if !isempty(a) && all(ch -> isascii(ch) && (isletter(ch) || isdigit(ch) || ch in "-_./=@%+,:"), a)
            print(io, a)
        else
            print(io, '\'', replace(String(a), "'" => "'\\''"), '\'')
        end
    end
    String(take!(io))
end

"""
    mux_alive(name) -> Bool

Whether a session of exactly this name exists.

`-t=name` is the exact form. Plain `-t name` is a pattern, and a session named
for one thing would otherwise answer for another whose name extends it.
"""
mux_alive(name::AbstractString) = first(mux("has-session", "-t=" * name))

"""
    mux_start(name, dir, cmd; set = [], pipe = "") -> (ok, err)

Start a detached session running `cmd` in `dir`, unless it is already up.

Detached is what makes this reusable: the session exists whether or not anyone
is looking at it, so attaching is a separate decision made later, possibly
several times.

The session's environment is made [`mux_env`](@ref)'s, with `set`'s
`name => value` pairs over it, before `cmd` starts, so it is what `cmd` and
every window opened in the session later start with, whatever the server
holds: a server keeps the environment of the client that started it, which on
a server this process did not start is somebody else's, from some other login
([`mux_session_env`](@ref)).

A child that exits leaves its pane behind (`remain-on-exit`), whatever its
status: what it said is still there to be read, and [`mux_list`](@ref) says
`dead` for as long as the session stands. An agent whose command was not found
used to end its session before anything could attach, and the only word left
was that nothing could; one that finished while nobody was watching was gone
with whatever it had to say. Nothing ends the session but the host:
[`iframe_close!`](@ref) on a pane whose child has gone, or [`mux_kill`](@ref).
The option is set before the command runs, and not after: the session starts
on `cat`, which waits, and `respawn-pane -k` puts `cmd` in its place - down
the pipe each command is its own round trip, and a command that fails at exec
is gone inside one.

And the screen is left as the child left it: `remain-on-exit-format` is
emptied, so tmux writes no `Pane is dead` line. With the line, tmux scrolls
the screen a row to write it on the bottom one and leaves the cursor there,
and a resize to a box shorter than the pane pushes the top rows - the
child's only words, usually - into the history behind the blank rows it had
not used (measured, 3.7c: `echo only` in 24 rows resized to 8 showed seven
blanks over the line, `only` in the history). With no line the cursor stays
under the child's last word and the shrink eats the blank rows below it
first, so the screen is the child's, the history is the history, and a
window scrolled back into it reads as one. The status is `pane_dead_status`,
which the host says in its own words ([`mux_pane_state`](@ref)).

`pipe` is the prefix whose command pipe ([`mux_pipe_open`](@ref)) is opened
while the session is still `cat`, so that the terminal's background
([`mux_bg!`](@ref)) is on the pane before the child can ask for it - nvim asks
as it starts, and a pane seeded after that had already been told nothing.
"""
function mux_start(name::AbstractString, dir::AbstractString, cmd::AbstractString;
                   set = Pair{String,String}[], pipe::AbstractString = "")
    mux_alive(name) && return (true, "")
    ok, out = mux("new-session", "-d", "-s", name, "-c", dir, "-P", "-F", "#{pane_id}", "cat")
    ok || return (false, isempty(out) ? "could not start session" : out)
    t = string("=", name, ":")
    mux("set-option", "-w", "-t", t, "remain-on-exit", "on")
    mux("set-option", "-w", "-t", t, "remain-on-exit-format", "")
    mux_session_env(name, merge!(mux_env(), Dict{String,String}(set)))
    isempty(pipe) || mux_pipe_open(pipe)
    mux_seed(strip(out))
    # One trailing argument, so tmux hands the whole thing to a shell. Passing
    # it pre-split would make the caller quote for a shell it cannot see.
    ok, err = mux("respawn-pane", "-k", "-t", t, "-c", dir, String(cmd))
    ok && return (true, "")
    mux_kill(name)
    (false, isempty(err) ? "could not start session" : err)
end

"""
    mux_session_env(name, env) -> Bool

Make what session `name` starts a program with `env`, whatever the server's
global environment holds: each variable whose value differs from the
server's is set on the session, and each the server has and `env` does not is
marked there to be removed (`set-environment -r`), which tmux does before it
starts anything in the session. On a server started with `env` there is
nothing to do.

And first the global environment, which is what every pane of every other
client starts with: a variable that holds what was meant for the bundled
binary alone ([`tmux_only`](@ref)) is put back to what `ENV` holds. Called
straight after the `new-session` that started the server, if one did.

Not the variables tmux sets on every pane itself ([`SESSION_OWN`](@ref)), and
not a value with a newline in it, which a command down the pipe cannot carry.
"""
function mux_session_env(name::AbstractString, env::AbstractDict)
    ok, out = mux("show-environment", "-g")
    ok || return false
    global_env = Dict{String,String}()
    for l in eachsplit(out, '\n')
        m = match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", l)
        m === nothing || (global_env[m[1]] = m[2])
    end
    cmds = Vector{String}[]
    for (k, v) in tmux_only()
        get(global_env, k, nothing) == v || continue
        own = get(ENV, k, nothing)
        push!(cmds, own === nothing ? ["set-environment", "-g", "-u", k] :
                                      ["set-environment", "-g", k, own])
        own === nothing ? delete!(global_env, k) : (global_env[k] = own)
    end
    t = "-t=" * name
    for (k, v) in env
        (k in SESSION_OWN || occursin('\n', v) || get(global_env, k, nothing) == v) && continue
        push!(cmds, ["set-environment", t, k, v])
    end
    for k in keys(global_env)
        (k in SESSION_OWN || haskey(env, k)) && continue
        push!(cmds, ["set-environment", t, "-r", k])
    end
    isempty(cmds) || first(mux(cmds))
end

"""What tmux sets on every pane it starts, whatever the environment says."""
const SESSION_OWN = ("TMUX", "TMUX_PANE", "TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "PWD")

"""
    standalone(cmd; set) -> String

Wrap `cmd` so its child starts with `set`, `name => value` pairs, whatever the
server holds.

`env` at exec, because the tmux *server* keeps the environment it was started
with and hands every session a copy: that copy is the one thing a session
command cannot change, and a variable set on the *session* reaches only what is
started in it afterwards, never the program already running. The values are
single-quoted for the shell tmux runs the command through, so they are handed
over as they are, not expanded - a host that wants `\$PATH` in one has to put
the actual path there.
"""
function standalone(cmd::AbstractString; set = Pair{String,String}[])
    isempty(set) && return String(cmd)
    words = ["env"]
    append!(words, (string(k, "=", shq(v)) for (k, v) in set))
    push!(words, String(cmd))
    join(words, ' ')
end

"""Single-quote a shell word, the one quoting every shell reads the same way."""
shq(s::AbstractString) = string("'", replace(String(s), "'" => "'\\''"), "'")

"""
    mux_kill(name) -> Bool

End a session and everything running in it.
"""
mux_kill(name::AbstractString) = first(mux("kill-session", "-t=" * name))

"""
    mux_tag!(name; kwargs...) -> Bool

Record what a session *is*, as against what it is called.

A name carries whatever was worth labelling it with, and those things change
under a session that has never moved - a branch gets renamed, something else
gets opened on the same checkout. So the name is a label and these are the
identity. Each keyword becomes a `@`-prefixed user option on the session, which
[`mux_list`](@ref) reads back.

    mux_tag!(name; worktree = path, kind = :agent, item = "owner/repo#123")

One `mux` for all of them: one process joined by `;`, or one line each down
the pipe. A value ending in `;` is the character, however it goes - see
[`mux_spawn`](@ref).
"""
function mux_tag!(name::AbstractString; kwargs...)
    isempty(kwargs) && return true
    cmds = Vector{String}[]
    for (k, v) in pairs(kwargs)
        push!(cmds, String["set", "-t", String(name), string("@", k), string(v)])
    end
    first(mux(cmds))
end

"""
    mux_rename(old, new) -> Bool

Rename a session, or do nothing when the name has not changed.
"""
mux_rename(old::AbstractString, new::AbstractString) =
    old == new || first(mux("rename-session", "-t=" * old, String(new)))

"""
    mux_sessions(prefix) -> Vector{String}

Every session named under `prefix` - `prefix-...`, as [`mux_name`](@ref) makes
them - by name.
"""
function mux_sessions(prefix::AbstractString)
    ok, out = mux("list-sessions", "-F", "#{session_name}")
    ok || return String[]
    p = string(prefix, "-")
    filter(n -> startswith(n, p), split(strip(out), '\n'; keepempty = false))
end

"""The pane's title, as the child set it (OSC 0 or 2), or empty where it never
did: tmux starts a pane titled with the host name, which says nothing about
what is in it. A format and not a comparison after the fact, so the host name
is the server's, whichever machine is asking. Last in any format it is in,
since it is the child's words and may carry the separator. Never a control
character: tmux refuses a title with one in it and keeps the one before
(measured, 3.5a)."""
const TITLE_FORMAT = "#{?#{==:#{pane_title},#{host}},,#{pane_title}}"

"""One session, as [`mux_list`](@ref) reads it.

`id` is the server's own for the session, `\$3`: it stays put through a
rename, which the name does not, and is never reused while the server runs -
a restart starts over at `\$0`, but a restart ends every session too. `tags`
are the values of the user options `mux_list` was asked for, in that order,
`""` for one never set; what they mean is the host's. `dead` is a session
whose child has exited and whose pane is kept to be read
([`mux_start`](@ref)): nothing runs in it, and it says so until the host
ends it - a state, where `bell` is a seen bit. `title` is the pane's
title as its child set it, `""` where it never did ([`TITLE_FORMAT`](@ref)): an
agent that names its conversation there says what it is doing.
"""
struct MuxRow
    name::String
    id::String
    command::String
    attached::Bool
    bell::Bool
    dead::Bool
    tags::Vector{String}
    title::String
end

"""
    mux_list(prefix, tags = String[]) -> Vector{MuxRow}

Every session named under `prefix`, with what is running in each.

One call, and only the active pane of each session: the list is a summary, and a
session with three windows is still one line of it.

`tags` names the user options set by [`mux_tag!`](@ref) to read back, as the
host names them; their values come back in `tags`, in the same order, beside
`name`, `id`, `command`, `attached`, `bell` and `dead`. An argument and not a setting:
the tags are the host's schema, and a host that keeps them in one place types
its rows there. Rows come back sorted by name.

`bell` is tmux's own unread mark: the child rang the terminal bell while nobody
was attached, and nobody has attached since. Measured on 3.5a rather than read
off the manual: a bell with a client attached sets nothing, since somebody was
looking; one rung into a detached session sets the flag; the next attach clears
it - a control-mode attach the same as any other. That is exactly a seen bit,
kept by the server the session lives in, so a child that rings when it wants
attention - a hook on the end of an agent's turn - is a child whose rows can
say so without a listener of its own. `monitor-bell` is on by default and is
the user's to turn off. [`mux_seen!`](@ref) clears it and [`mux_ring!`](@ref)
sets it, for a host whose own marks have to agree with it.

The tags are matched here rather than with a tmux filter expression: a path can
contain the characters a format string is made of, and a comma in a checkout's
name would otherwise quietly match nothing.
"""
function mux_list(prefix::AbstractString,
                  tags::AbstractVector{<:AbstractString} = String[])
    # A loop, not `String[... for t in tags]`: a comprehension over an abstract
    # vector is not inferred to be a `Vector`, and nor is anything made of it.
    fields = ["#{session_name}", "#{session_id}", "#{pane_current_command}",
              "#{session_attached}", "#{window_bell_flag}", "#{pane_dead}"]
    for t in tags
        push!(fields, string("#{@", t, "}"))
    end
    push!(fields, TITLE_FORMAT)
    ok, out = mux("list-panes", "-a",
                  "-f", "#{&&:#{window_active},#{pane_active}}", "-F", join(fields, '\t'))
    ok || return MuxRow[]
    n = 7 + length(tags)
    p = string(prefix, "-")
    rows = MuxRow[]
    for line in split(out, '\n'; keepempty = false)
        # The title last and the split limited: it is the child's own words.
        f = split(line, '\t'; limit = n)
        length(f) == n || continue
        startswith(f[1], p) || continue
        push!(rows, MuxRow(String(f[1]), String(f[2]), String(f[3]), f[4] != "0", f[5] == "1",
                           f[6] == "1", String[String(x) for x in f[7:(end - 1)]],
                           String(f[end])))
    end
    sort!(rows; by = r -> r.name)
    rows
end

"""The terminal's background, as the host last heard it answer `OSC 11 ?`:
the colour alone, `rgb:1e1e/1e1e/1e1e`, or `""` before any answer came."""
const MUX_BG = Ref("")

"""
    mux_bg!(prefix, colour) -> Bool

The terminal's background is `colour`: put it on every pane of the sessions
under `prefix`, and on each one [`mux_start`](@ref) starts from here on.

A pane's child asks for the background with `OSC 11 ?` - nvim does as it
starts, and sets `'background'` from the answer - and tmux answers from what it
knows: a colour a control client gave the pane with `refresh-client -r`, else
the pane's `window-style`, else the terminal of a client attached to it. A
control client has no terminal, so for a pane only the host is looking at
there is nothing to say, and tmux says nothing (`input_osc_colour_reply`,
3.5a and 3.6). So the host asks its own terminal and hands tmux the answer,
the one thing a control client has for this: then tmux answers the child
itself, at once and in the child's own terminator, and `CSI ? 996 n` from the
same colour. Measured on 3.5a: a pane seeded on `cat` and then respawned
answers `\\e]11;rgb:ffff/fafa/f0f0\\e\\\\`; unseeded, nothing; seeded and with
no control client left on the server, nothing again.

Down the pipe or not at all: `refresh-client` from a spawned process has no
client to be. A pane seeded before its child starts is `mux_start`'s, and one
already running when the pipe opens is [`mux_pipe_open`](@ref)'s. Nothing here
tells a running child the colour changed: tmux sends its own `997` report only
on a change of the pane's style, which a seed is not.

Answers whether the colour was new.
"""
function mux_bg!(prefix::AbstractString, colour::AbstractString)
    colour == MUX_BG[] && return false
    MUX_BG[] = String(colour)
    mux_seed_all(prefix)
    true
end

"""Seed every pane of the sessions under `prefix`, when there is a pipe to
seed them down and a colour to seed."""
function mux_seed_all(prefix::AbstractString)
    (isempty(MUX_BG[]) || mux_pipe() === nothing) && return
    ok, out = mux("list-panes", "-a", "-F", "#{session_name}\t#{pane_id}")
    ok || return
    p = string(prefix, "-")
    for line in split(out, '\n'; keepempty = false)
        f = split(line, '\t')
        length(f) == 2 && startswith(f[1], p) && mux_seed(f[2])
    end
end

"""Give pane `pane` (`%3`) the background: `refresh-client -r`, whose report
is parsed as the terminal's own answer would be, so it is written as one."""
function mux_seed(pane::AbstractString)
    (isempty(MUX_BG[]) || isempty(pane) || mux_pipe() === nothing) && return false
    first(mux("refresh-client", "-r", string(pane, ":\e]11;", MUX_BG[], "\a")))
end

"""
    mux_seen!(name) -> Bool

Clear the session's bell flag, as looking at it would.

Nothing but an attach clears the flag - `select-window` returns early on the
window that is already current, and there is no command for the flag itself -
so this is one: a control-mode client on a closed stdin, which the server
counts as somebody looking and which is gone on the next read (4 ms on 3.5a).
For a host whose read mark and tmux's have to say the same thing: a mark that
left the bell standing would leave the row unread whatever was pressed.
"""
mux_seen!(name::AbstractString) = first(mux_spawn("-C", "attach", string("-t=", name)))

"""
    mux_ring!(name) -> Bool

Ring the session's bell, as its child would: a `BEL` on the pane's tty.

The other half of [`mux_seen!`](@ref), for undoing it. Written to the tty and
not sent as keys: `send-keys` is input to the child, and this is output from
it. The flag is set only if nobody is attached, which is the rule for any bell.
A pane whose child has exited has no tty left to ring, and the answer there is
`false`.
"""
function mux_ring!(name::AbstractString)
    # `-t name`, not `-t=name`: `display-message` takes `=name` without a
    # word and prints an empty line for it. `mux_name` has no `=` to collide.
    ok, tty = mux("display", "-p", "-t", String(name), "#{pane_tty}")
    (ok && !isempty(strip(tty))) || return false
    try
        open(io -> write(io, '\a'), strip(tty), "w")
        true
    catch
        false
    end
end

"""
    mux_attach(name; suspend) -> Bool

Show `name` full screen, however the host is being run, and come back when
the child exits.

Two different things, because attaching depends on where we already are.

Outside tmux there is a terminal to give away, and `suspend` gives it: it is
called with a zero-argument function and must put the terminal back the way the
child expects it - raw mode off, alternate screen left - and restore the host's
own screen afterwards.

Inside tmux there is not. `tmux attach` refuses to nest, and would fail with
`sessions should be nested with care` even though the session is right there on
the same server. What is wanted is the client we are already running under
pointed at the other session, which is `switch-client`, and it returns at once
rather than blocking until the user is finished - tmux's own binding brings them
back, and the host is left running in the session it was always in.

The child exiting brings them back too, which [`mux_start`](@ref)'s
`remain-on-exit` had taken away: the session used to end with its child and
take the client with it, and now the pane stands, with the client on it, and a
key on a dead pane is dropped unread - the one way out was tmux's own detach
key. So a `pane-died` hook on the session ([`mux_return_hook!`](@ref)) does
what the ending used to: it detaches the client that came from outside, so
`attach` returns and the host is back where it was; it switches the one that
came from inside back to the session it left, `switch-client -l`. The
host's own view of the pane says the child exited and keeps the screen to be
read; full screen was for watching it run.

A pane already dead when this is called shows its screen as before, and the
hook has nothing to fire on: leaving it is tmux's detach, as it always was.

Inside tmux means inside *the server the session is on* ([`mux_inside`](@ref)).
Under [`MUX_SOCKET`](@ref) a host run in a pane of another server is outside
ours, and attaches as from outside: nested, its terminal that pane's. It must
not switch: a client of ours asking with that pane's `\$TMUX_PANE` is a pane of
*our* server where the ids collide, and would move whichever client is on it.
"""
function mux_attach(name::AbstractString; suspend = f -> f())
    cmd = mux_cmd("attach", string("-t=", name); terminal = true)
    cmd === nothing && return false
    if mux_inside(name)
        # Spawned, never down the pipe: both are about the client that asked,
        # which a `display` with no target names as `switch-client` moves it.
        ok, tty = mux_spawn("display", "-p", "#{client_tty}")
        tty = ok ? strip(tty) : ""
        mux_return_hook!(name, tty, "switch-client -l -c " * tty)
        # The hook stays: it is about this client being on that session, and
        # the next time it is - back by hand, or by this - the same answer
        # holds. It goes with the session.
        first(mux_spawn("switch-client", "-t=" * name)) && return true
        # Fall through and try to attach, which will at least say why.
    end
    tty = host_tty()
    set = mux_return_hook!(name, tty, "detach-client -t " * tty)
    suspend() do
        try
            run(cmd)
        catch
            # Ctrl-C in the child, or a server that went away while attached.
            # Neither is worth a backtrace over the restored screen.
        end
    end
    # Off again: it named this terminal, and the next attach may be from
    # another one - or a hand's, which is not ours to detach.
    set && mux_return_hook!(name, "", "")
    true
end

"""
    mux_inside(name) -> Bool

Whether this process runs in a pane of the server session `name` is on: `\$TMUX`
is that server's socket, a comma, and more. tmux nests a client only by its tty
being one of the server's panes, so a foreign pane attaches as any terminal
does, and a client here that switched would be resolved by a pane id of the
other server's.
"""
function mux_inside(name::AbstractString)
    t = get(ENV, "TMUX", "")
    isempty(t) && return false
    # `-t name`, as in `mux_ring!`: `display` prints an empty line for `=name`.
    ok, p = mux("display", "-p", "-t", String(name), "#{socket_path}")
    ok && strip(p) == first(split(t, ','))
end

"""
    host_tty() -> String

The terminal this process is on, as tmux names a client by it - `ttyname` of
stdin, which is the one `attach` opens - or `""` when stdin is not a terminal,
and `attach` would have nowhere to draw either.
"""
function host_tty()
    p = ccall(:ttyname, Cstring, (Cint,), 0)
    p == C_NULL ? "" : unsafe_string(p)
end

"""
    mux_return_hook!(name, tty, cmd) -> Bool

Run `cmd` for the client on `tty` when `name`'s child exits - a `pane-died`
hook on the session, which is when tmux fires for a pane that `remain-on-exit`
keeps - or, with `tty` empty, take the hook off.

Guarded on that client being attached to the session at the time
(`session_attached_list`): a hook that outlived the visit would otherwise act
on a client that had gone elsewhere, when a child it was no longer watching
exited. The hook has no client of its own to ask about - tmux runs it with the
pane, window and session that died and nothing else - so the client is named by
its tty, which is how tmux names one.

One hook, replaced rather than added to: `set-hook` without `-a` writes the
array's first entry, and nothing else of this package hooks a session.
"""
function mux_return_hook!(name::AbstractString, tty::AbstractString, cmd::AbstractString)
    t = string("=", name, ":")
    isempty(tty) && return first(mux("set-hook", "-u", "-t", t, "pane-died"))
    first(mux("set-hook", "-t", t, "pane-died",
              string("if -F '#{m:*", tty, "*,#{session_attached_list}}' '", cmd, "'")))
end
