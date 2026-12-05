#!/usr/bin/env bash
# Starts Claude Code and Codex subagents through Herdr's hc, and talks to them,
# for an agent in a Herdr terminal, so every subagent shows in Herdr.
#
# Works in the sandbox VM, where neither agent has its own sandbox. On the
# host it's meant to be the one command exempt from the agents' sandboxes,
# and not hc itself, whose children run outside them. Neither exemption works
# there yet (see the TODO in herdr-guard.sh), so it can't reach Herdr from an
# agent on the host. Since it may one day run outside a sandbox, it only
# starts claude or codex, which reapply their own sandboxes, and only reads,
# types into and stops this agent's own children, or reports to its parent.
# On PATH through install.nix on the host and kit.yaml in the sandbox.

set -euo pipefail
# Its own PATH, not the caller's: on the host it runs outside the sandbox
PATH=/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin

usage() {
	cat <<'EOF'
Usage: herdr-delegate COMMAND [ARGS]

  run NAME claude|codex [--model MODEL] TASK
                              Start a subagent in the background,
                              in this agent's folder
  wait                        Wait until a subagent finishes a turn or exits
  read CHILD                  Print a subagent's screen
  send CHILD TEXT             Type a follow-up into a subagent
  stop CHILD                  End and remove a subagent
  report TEXT                 From a subagent: type TEXT into its parent

NAME: 1-32 of a-z 0-9 - _. CHILD: the address `run` printed, or NAME.
EOF
}

die() {
	printf 'herdr-delegate: %s\n' "$*" >&2
	exit 1
}

# Told to each subagent after its task
NOTE="When you finish, report back with \`herdr-delegate report '<summary>'\`. Don't start other agents."

case ${1:-} in -h | --help | help)
	usage
	exit 0
	;;
esac
[ -n "${HC_TERMINAL_ID:-}" ] || die 'not in a Herdr terminal'
# On the host, hc comes from nixpkgs. In the sandbox VM, Herdr installs it
# under the account's home from the user database, not the caller's HOME.
HC=/run/current-system/sw/bin/hc
if [ ! -x "$HC" ]; then
	user=$(id -un)
	[[ $user =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || die "odd user name $user"
	home=''
	eval "home=~$user"
	HC=$home/.local/bin/hc
fi
[ -x "$HC" ] || die "hc not found at $HC"
command -v jq >/dev/null || die 'jq not found'

# Prints hc's JSON for terminal $1
get() {
	"$HC" get "$1" --json || die "can't reach terminal $1"
}

# Prints the parent in the terminal JSON $1: an address, a name, or an
# object with either
parent_of() {
	jq -r '.parent | if type == "object" then (.address // .name // .id) else . end // empty | strings' <<<"$1"
}

# Prints the foreground program in the terminal JSON $1 if it's an agent,
# by the OS's name for it or the name it was started by, such as claude or a
# versioned binary like codex-aarch64-apple-darwin; nothing if a shell or
# other program runs there
agent_fg() {
	jq -c '.foreground? // empty
		| select([(.name? // ""), ((.argv[0]? // "") | sub(".*/"; ""))]
			| any(test("^(claude|codex)([-_.]|$)")))' <<<"$1"
}

# This agent's terminal, checked rather than taken from HC_TERMINAL_ID on
# trust: its program must be an ancestor of this process, so a caller that
# sets HC_TERMINAL_ID can't act as another terminal
self_json=$(get "$HC_TERMINAL_ID")
SELF=$(jq -r '.address // empty | strings' <<<"$self_json")
tpid=$(jq -r '.pid // empty | numbers' <<<"$self_json")
[ -n "$SELF" ] && [ -n "$tpid" ] || die "can't find terminal $HC_TERMINAL_ID"
p=$$
while [ "$p" != "$tpid" ]; do
	p=$(ps -o ppid= -p "$p" | tr -d ' ') || p=''
	[[ $p =~ ^[0-9]+$ ]] && [ "$p" -gt 1 ] || die "this isn't running in Herdr terminal $HC_TERMINAL_ID"
done

# Prints child $1's address, from the same lookup that shows its parent is
# this agent's terminal, so later calls can't reach a different terminal.
# Compared by address only: a name can match another terminal's address.
own_child() {
	local j p a
	j=$(get "$1")
	p=$(parent_of "$j")
	a=$(jq -r '.address // empty | strings' <<<"$j")
	if [ -z "$a" ] || [ "$p" != "$SELF" ]; then
		die "$1 isn't a subagent of this terminal"
	fi
	printf '%s\n' "$a"
}

# Prints $1 with control characters dropped, newlines and tabs kept, so it
# can't press keys such as Esc or Ctrl-C, or end Herdr's paste early
clean() {
	printf '%s' "$1" | LC_ALL=C tr -d '\000-\010\013-\037\177'
}

# Types $2 into terminal $1 only while an agent is its foreground program, so
# the text can't run as a shell command. Its status can outlast the agent, so
# that alone isn't enough. Not while it's blocked, where typing could answer
# its permission prompt. For idle and working, --if has Herdr recheck the
# status as it types; an agent can switch between them meanwhile, so it
# tries again. --if takes no other status, so for done and error an agent
# quitting between the check and the typing is the remaining risk. $3 names
# the terminal in errors.
send_to_agent() {
	local j state
	for _ in 1 2 3; do
		j=$(get "$1")
		[ -n "$(agent_fg "$j")" ] || die "$3 isn't running an agent, so nothing was typed there"
		state=$(jq -r '.status.state? // empty | strings' <<<"$j")
		case $state in
		idle | working) "$HC" send --if "$state" -- "$1" "$2" >/dev/null && return 0 ;;
		done | error) "$HC" send -- "$1" "$2" >/dev/null && return 0 ;;
		blocked) die "$3 is waiting on a prompt, so nothing was typed there. Try again later." ;;
		*) die "$3 isn't running an agent, so nothing was typed there" ;;
		esac
	done
	die "couldn't type into $3"
}

cmd=${1:-}
[ $# -gt 0 ] && shift
case $cmd in
run)
	usage='usage: run NAME claude|codex [--model MODEL] TASK'
	[ $# -ge 3 ] || die "$usage"
	name=$1 agent=$2
	shift 2
	[[ $name =~ ^[a-z0-9_-]{1,32}$ ]] || die 'NAME must be 1-32 of a-z 0-9 - _'
	case $agent in claude | codex) ;; *) die 'the agent must be claude or codex' ;; esac
	# Only these: on the host the agent starts outside the caller's sandbox,
	# so it gets no other arguments
	argv=("$agent")
	[ "$agent" = codex ] && argv+=(--no-daemon)
	if [ "$1" = --model ]; then
		[ $# -ge 3 ] || die "$usage"
		argv+=(--model "$2")
		shift 2
	fi
	# The agent's own --, so a task starting with - isn't an option, and a
	# fixed start, so it can't start with / or ! either
	task=$(clean "$*")
	argv+=(-- "Task from parent agent $SELF: $task"$'\n\n'"$NOTE")
	# In the calling agent's own folder, which its sandbox is rooted in. Not
	# elsewhere, where the subagent could write where the caller can't. Nor a
	# folder within it, which would move the subagent's project root, and the
	# deny rules anchored there, and load project settings the caller may
	# have written there.
	root=$(agent_fg "$self_json" | jq -r '.cwd // empty | strings')
	if [ -z "$root" ] || ! root=$(cd "$root" 2>/dev/null && pwd -P); then
		die "can't find this agent's folder"
	fi
	exec "$HC" run --bg --name "$name" --cwd "$root" -- "${argv[@]}"
	;;
wait)
	exec "$HC" wait --children any
	;;
read | stop | send)
	[ $# -ge 1 ] || die "usage: $cmd CHILD"
	child=$(own_child "$1")
	case $cmd in
	read) exec "$HC" read "$child" ;;
	stop)
		"$HC" kill "$child" >/dev/null 2>&1 || true
		exec "$HC" rm "$child"
		;;
	send)
		[ $# -ge 2 ] || die 'usage: send CHILD TEXT'
		# A fixed start, so the text can't start with / or ! and run a
		# command in the agent
		text=$(clean "${*:2}")
		send_to_agent "$child" "Message from parent agent $SELF: $text" "subagent $1"
		;;
	esac
	;;
report)
	[ $# -ge 1 ] || die 'usage: report TEXT'
	to=$(parent_of "$self_json")
	[ -n "$to" ] || die 'this terminal has no parent'
	# Its address, so a name reused meanwhile can't redirect the report
	to=$(get "$to" | jq -r '.address // empty | strings')
	[ -n "$to" ] || die "can't find this terminal's parent"
	text=$(clean "$*")
	send_to_agent "$to" "Report from subagent $SELF: $text" "this subagent's parent ($to)"
	;;
*)
	usage >&2
	exit 2
	;;
esac
