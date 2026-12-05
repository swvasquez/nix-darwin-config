#!/usr/bin/env bash
# Routes agent delegation through Herdr when an agent runs in a Herdr
# terminal: agents start subagents with herdr-delegate (scripts/
# herdr-delegate.sh), so each shows in Herdr.
#
# One copy for the host and the sandbox, installed at
# /etc/claude-code/hooks/herdr-guard.sh and /etc/codex/hooks/herdr-guard.sh
# (by .sbx/kit/kit.yaml in the sandbox, by dotfiles.json on the host) and
# registered as a hook in each side's Claude managed settings and Codex
# requirements. Usage: bash herdr-guard.sh MODE [AGENT]
#
#   context       SessionStart in the sandbox: the sandbox marker, plus how
#                 to delegate when in Herdr
#   context-host AGENT
#                 SessionStart on the host: in Herdr, to use the built-in
#                 subagent tools (see the TODO), and nothing at all outside
#                 Herdr. AGENT is claude or codex
#   claude        Claude Code PreToolUse, in the sandbox: in Herdr, deny the
#                 Agent and Task tools and shell commands that start Claude
#                 or Codex outside Herdr. Workflow stays allowed: it only
#                 runs when the user asks for one
#   codex         Codex PreToolUse, in the sandbox: the same for shell
#                 commands and its subagent tool (collaborationspawn_agent in
#                 Codex 0.169.0).
#                 Exits 10 to block; the hook command turns only 10 into
#                 Codex's block code 2, so a missing bash or script never blocks
#
# Only applies when HC_TERMINAL_ID is set and hc can reach that terminal, and
# HERDR_GUARD isn't off: start an agent with HERDR_GUARD=off to let it use its
# own subagent tools in Herdr. Outside Herdr, or when hc, jq or this script is
# missing or broken, everything is allowed, so a broken Herdr never blocks
# work. Best effort, like codex-deny-paths.sh: it steers agents that follow
# it, and a command built at run time, or quoting meant to hide one, gets past
# it. Written for bash 3.2 too, as macOS's /bin/bash is.
#
# TODO: on the host, neither agent's sandbox lets herdr-delegate reach Herdr.
# Claude's ignores sandbox.excludedCommands on macOS, and Codex's allow rule
# for herdr-delegate (dotfiles/codex/rules/agents.rules) still runs it under
# Seatbelt, where hc fails with "cannot open core lock" (Codex 0.171.0). So on
# the host neither agent gets a PreToolUse hook, and their context says to use
# their own subagent tools. Check with `herdr-delegate wait` from an agent in a
# Herdr terminal: once it reaches Herdr, register the PreToolUse hooks on the
# host and drop the fallback. Delegation through Herdr works in the sandbox,
# where the microVM is the boundary and neither agent has its own sandbox.

SANDBOX='Environment: sandbox VM. The workspace is bind-mounted from the host; workspace files belong to the host.'
HOW="Start it with herdr-delegate so it shows in Herdr: herdr-delegate run <name> claude|codex '<task>', describing what to do (for a review, say what to review). See herdr-delegate --help."

# Splits a shell line into simple commands without running anything, one per
# output line as "S <words>". Quoted strings become placeholders Q<n>, each
# printed first as "Q<n> <text>" with newlines as \037. Commands inside $(...)
# and backticks, which run even within double quotes, become commands too.
# Heredoc bodies are dropped first, so text written to a file isn't read as
# commands.
# shellcheck disable=SC2016 # awk program, not shell
LEXER='
function flush() { if (seg ~ /[^ \t]/) print "S " seg; seg = "" }
function quoted(t) { qn++; gsub(/\n/, "\037", t); print "Q" qn " " t; seg = seg "Q" qn }
function lex(s,    n, i, c, d, j, k, depth, start, t, open) {
	n = length(s); i = 1; open = 0
	while (i <= n) {
		c = substr(s, i, 1)
		if (c == "\\") {
			if (substr(s, i + 1, 1) != "\n") seg = seg "x"
			i += 2; continue
		}
		if (c == "\047") {
			j = index(substr(s, i + 1), "\047")
			if (j == 0) { quoted(substr(s, i + 1)); break }
			quoted(substr(s, i + 1, j - 1)); i += j + 1; continue
		}
		if (c == "\"") {
			t = ""; i++
			while (i <= n) {
				d = substr(s, i, 1)
				if (d == "\\") {
					# Inside double quotes, \ escapes only " \ $ and `.
					d = substr(s, i + 1, 1)
					t = t (index("\"\\$`", d) > 0 ? d : "\\" d); i += 2; continue
				}
				if (d == "\"") { i++; break }
				# $((...)) is arithmetic, not a command
				if (d == "$" && substr(s, i + 1, 2) == "((") { t = t d; i++; continue }
				if (d == "$" && substr(s, i + 1, 1) == "(") {
					depth = 1; k = i + 2; start = k
					while (k <= n && depth > 0) {
						d = substr(s, k, 1)
						if (d == "(") depth++
						else if (d == ")") depth--
						k++
					}
					extra = extra substr(s, start, k - start - 1) "\n"
					t = t substr(s, i, k - i); i = k; continue
				}
				if (d == "`") {
					k = index(substr(s, i + 1), "`")
					if (k == 0) k = n - i + 1
					extra = extra substr(s, i + 1, k - 1) "\n"
					t = t substr(s, i, k + 1); i += k + 1; continue
				}
				t = t d; i++
			}
			quoted(t); continue
		}
		if (c == "#" && (seg == "" || substr(seg, length(seg), 1) ~ /[ \t]/)) {
			k = index(substr(s, i), "\n")
			if (k == 0) break
			i += k - 1; continue
		}
		# x=(...) is an array, and $((...)) and ((...)) arithmetic, as in
		# for ((...)): words, not commands
		if ((c == "(" && substr(seg, length(seg), 1) == "=") || (c == "$" && substr(s, i + 1, 2) == "((") || (c == "(" && substr(s, i + 1, 1) == "(")) {
			depth = 0; k = i
			do {
				d = substr(s, k, 1)
				if (d == "(") depth++
				else if (d == ")") depth--
				k++
			} while (k <= n && (depth > 0 || substr(s, k - 1, 1) != ")"))
			seg = seg "x"; i = k; continue
		}
		if (c == "$" && substr(s, i + 1, 1) == "(") {
			depth = 1; k = i + 2; start = k
			while (k <= n && depth > 0) {
				d = substr(s, k, 1)
				if (d == "(") depth++
				else if (d == ")") depth--
				k++
			}
			extra = extra substr(s, start, k - start - 1) "\n"
			seg = seg "x"; i = k; continue
		}
		# ( opens a subshell. A ) without one ends a case pattern, as in
		# codex) echo hi ;; so the pattern is dropped, not read as a command.
		# () defines a function, as in claude() { ... }: a word, not a subshell
		if (c == "(" && substr(s, i + 1, 1) == ")") { seg = seg "()"; i += 2; continue }
		if (c == "(") { flush(); open++; i++; continue }
		if (c == ")") {
			if (open > 0) { flush(); open-- } else seg = ""
			i++; continue
		}
		# & in a redirection, as in 2>&1 or &>log, is no separator
		if (c == "&" && (substr(s, i - 1, 1) ~ /[<>]/ || substr(s, i + 1, 1) == ">")) { seg = seg c; i++; continue }
		if (index(";&|`\n", c) > 0) { flush(); i++; continue }
		seg = seg c; i++
	}
	flush()
}
function heredocs(s,    out, n, line, i, j, t, m, nd, cur, delim, dash) {
	n = split(s, line, "\n"); out = ""; nd = 0; cur = 1
	for (i = 1; i <= n; i++) {
		if (cur <= nd) {
			t = line[i]
			if (dash[cur]) sub(/^\t+/, "", t)
			if (t == delim[cur]) cur++
			if (cur > nd) { nd = 0; cur = 1 }
			continue
		}
		out = out line[i] "\n"
		t = line[i]
		while ((j = match(t, /<<-?[ \t]*[\047"\\]?[A-Za-z_][A-Za-z0-9_]*/)) > 0) {
			m = substr(t, RSTART, RLENGTH)
			# <<< is a here-string, not a heredoc
			if (RSTART > 1 && substr(t, RSTART - 1, 1) == "<") { t = substr(t, RSTART + 2); continue }
			t = substr(t, RSTART + RLENGTH)
			nd++; dash[nd] = (m ~ /^<<-/)
			sub(/^<<-?[ \t]*[\047"\\]?/, "", m); delim[nd] = m
		}
	}
	return out
}
BEGIN { RS = "\035" }
{
	extra = ""; lex(heredocs($0))
	for (round = 0; extra != "" && round < 3; round++) { s = extra; extra = ""; lex(s) }
}
'

# Prints hc's JSON for terminal $1, giving up after 3 seconds. The hc
# herdr-delegate uses, so this only steers agents toward one that works.
hc_get() {
	local user home='' hc pid killer rc
	# Found as herdr-delegate finds it: from nixpkgs on the host, else under
	# the account's home in the sandbox VM, not the caller's HOME
	hc=/run/current-system/sw/bin/hc
	if [ ! -x "$hc" ]; then
		user=$(id -un)
		[[ $user =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || return 1
		eval "home=~$user"
		hc=$home/.local/bin/hc
	fi
	[ -x "$hc" ] || return 1
	"$hc" get "$1" --json </dev/null 2>/dev/null &
	pid=$!
	# TERM, then KILL for an hc that ignores TERM, so wait always returns
	(sleep 3 && kill "$pid" && sleep 1 && kill -9 "$pid") >/dev/null 2>&1 &
	killer=$!
	wait "$pid"
	rc=$?
	kill "$killer" 2>/dev/null
	wait "$killer" 2>/dev/null
	return "$rc"
}

# Prints this agent's Herdr terminal if herdr-delegate is installed and hc
# can reach the terminal.
herdr_terminal() {
	local tid=${HC_TERMINAL_ID:-} re='^[a-z0-9]{1,32}$'
	[[ $tid =~ $re ]] || return 1
	command -v herdr-delegate >/dev/null || return 1
	hc_get "$tid" >/dev/null || return 1
	printf '%s\n' "$tid"
}

# SessionStart context. $1: sandbox or host; $2: on the host, claude or codex.
# The text holds no " or \, so it goes into the JSON as is.
context() {
	local text='' tid blocked
	[ "$1" = sandbox ] && text=$SANDBOX
	blocked=' Built-in subagent tools, codex exec/review and claude -p are blocked here.'
	if [ "$1" = host ]; then
		# See the TODO: herdr-delegate can't reach Herdr from either agent here
		if [ "${HERDR_GUARD:-}" != off ] && tid=$(herdr_terminal); then
			text="Herdr: you are in Herdr terminal $tid. On this Mac, your sandbox stops herdr-delegate reaching Herdr, so use your built-in subagent tools."
		fi
	elif [ "${HERDR_GUARD:-}" != off ] && tid=$(herdr_terminal); then
		text="${text:+$text }Herdr: you are in Herdr terminal $tid. Start every subagent with herdr-delegate so it shows in Herdr: \`herdr-delegate run <name> claude|codex '<task>'\`, then \`herdr-delegate wait\`, \`herdr-delegate read <child>\` and \`herdr-delegate stop <child>\`; each subagent is told to report back with \`herdr-delegate report\`. Give each task an exact scope.$blocked If the user wants the built-in tools, they can start you with HERDR_GUARD=off."
	fi
	[ -n "$text" ] || return 0
	printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}\n' "$text"
}

# Why the words "$@" (one simple command, after its name) start an agent; $1
# is the name. Prints nothing if they don't.
agent_launch() {
	local name=$1 a sub='' seen_dd=0 with
	shift
	for a in "$@"; do
		[ "$a" = -- ] && seen_dd=1
		case $a in -h | --help | -V | -v | --version) [ "$seen_dd" = 0 ] && return 0 ;; esac
	done
	# Global options that take a value, so it isn't read as the subcommand
	if [ "$name" = codex ]; then
		with=" -c --config -m --model -p --profile -s --sandbox -a --ask-for-approval -C --cd -i --image --add-dir --enable --disable --local-provider --remote --remote-auth-token-env "
	else
		with=" -r --resume --model --fallback-model --settings --setting-sources --add-dir --permission-mode --mcp-config --allowedTools --allowed-tools --disallowedTools --disallowed-tools --tools --append-system-prompt --system-prompt --session-id --agent --agents --plugin-dir --output-format --input-format -n --name "
	fi
	while [ $# -gt 0 ]; do
		case $name:$1 in
		claude:-p | claude:--print)
			echo "claude -p runs Claude outside Herdr's view."
			return 0
			;;
		esac
		case $1 in
		--) break ;;
		-*) [[ $with == *" $1 "* ]] && shift ;;
		*)
			sub=$1
			break
			;;
		esac
		[ $# -gt 0 ] && shift
	done
	case $name:$sub in
	codex:exec | codex:e | codex:review | codex:resume | codex:fork)
		echo "codex $sub runs Codex outside Herdr's view."
		return 0
		;;
	esac
	# A subcommand that manages, like codex queue or claude mcp, from each
	# CLI's --help (Codex 0.171.0, Claude Code 2.1). No subcommand, or any
	# other word, which is a prompt as in claude hello: a session.
	local subs
	if [ "$name" = codex ]; then
		subs=" agents login logout mcp plugin app-server remote-control completion update doctor sandbox debug apply a queue archive delete migrate-rollouts migrate-nfs-db unarchive cloud exec-server features help "
	else
		subs=" agents attach auth auto-mode doctor gateway import install logs mcp plugin plugins purge respawn rm setup-token stop kill ultrareview update upgrade help "
	fi
	if [ -z "$sub" ] || [[ $subs != *" $sub "* ]]; then
		echo "$name started directly runs outside Herdr's view."
	fi
}

# Index of the first word in "$@" after the option words from position $1;
# the words named in $2 (space-separated) also take the next word.
skip_opts() {
	local i=$1 with=" $2 "
	shift 2
	local -a w=("$@")
	while [ "$i" -lt "${#w[@]}" ] && [[ ${w[i]} == -* ]]; do
		if [[ $with == *" ${w[i]} "* ]]; then i=$((i + 2)); else i=$((i + 1)); fi
	done
	echo "$i"
}

# Why the shell line $1 starts an agent outside Herdr; $2 is the nesting depth.
offender() {
	local cmd=$1 depth=${2:-0} line n i j x w0 name why incase=0 intest=0
	local -a quoted=() segs=() w=() args=()
	[ "$depth" -le 3 ] || return 0
	while IFS= read -r line; do
		case $line in
		Q*)
			n=${line%% *}
			n=${n#Q}
			quoted[n]=${line#* }
			;;
		S\ *) segs[${#segs[@]}]=${line#S } ;;
		esac
	done < <(printf '%s' "$cmd" | awk "$LEXER")
	for line in "${segs[@]}"; do
		read -ra w <<<"$line"
		# Skip case ... esac: its patterns read like commands, and best
		# effort lets the arms through too
		# [[ ... ]] only tests, though its || and && split it here
		if [ "$intest" = 1 ]; then
			[[ " ${w[*]} " == *" ]] "* ]] && intest=0
			continue
		fi
		# Its test, after any keywords like if or while
		j=0
		while [[ ${w[j]:-} =~ ^(if|while|until|elif|then|do|else|!)$ ]]; do j=$((j + 1)); done
		if [ "${w[j]:-}" = '[[' ]; then
			[[ " ${w[*]} " == *" ]] "* ]] || intest=1
			continue
		fi
		case ${w[0]:-} in
		'case')
			incase=$((incase + 1))
			continue
			;;
		'esac')
			[ "$incase" -gt 0 ] && incase=$((incase - 1))
			continue
			;;
		esac
		[ "$incase" -eq 0 ] || continue
		i=0
		while [ "$i" -lt "${#w[@]}" ]; do
			w0=${w[i]}
			# A redirection can come first, as in >log codex: skip it, and its
			# target when that's the next word
			if [[ $w0 =~ ^(\&|[0-9]*)[\<\>] ]]; then
				[[ $w0 =~ ^(\&|[0-9]*)[\<\>]+[\&]?$ ]] && i=$((i + 1))
				i=$((i + 1))
				continue
			fi
			if [[ $w0 =~ ^Q[0-9]+$ ]]; then w0=${quoted[10#${w0#Q}]}; fi
			# A redirection can touch the name, as in codex>/dev/null
			name=${w0%%[<>]*}
			name=${name##*/}
			if [[ $w0 =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
				i=$((i + 1))
				continue
			fi
			case $name in
			env)
				i=$((i + 1))
				while [ "$i" -lt "${#w[@]}" ] && [[ ${w[i]} == -* ]]; do
					case ${w[i]} in
					-S | --split-string)
						# GNU env splits the next word into the command
						x=${w[i + 1]:-}
						if [[ $x =~ ^Q[0-9]+$ ]]; then x=${quoted[10#${x#Q}]}; fi
						why=$(offender "${x//$'\037'/$'\n'}" $((depth + 1)))
						[ -n "$why" ] && echo "$why" && return 0
						i=${#w[@]}
						;;
					-u | --unset | -C | --chdir) i=$((i + 2)) ;;
					*) i=$((i + 1)) ;;
					esac
				done
				while [ "$i" -lt "${#w[@]}" ] && [[ ${w[i]} == *=* ]]; do i=$((i + 1)); done
				;;
			sudo) i=$(skip_opts $((i + 1)) "-u --user -g --group" "${w[@]}") ;;
			timeout) i=$(($(skip_opts $((i + 1)) "-s --signal -k --kill-after" "${w[@]}") + 1)) ;;
			nice) i=$(skip_opts $((i + 1)) "-n --adjustment" "${w[@]}") ;;
			xargs) i=$(skip_opts $((i + 1)) "-n -L -P -I -d -s -E -a --max-args --max-procs --delimiter" "${w[@]}") ;;
			watch) i=$(skip_opts $((i + 1)) "-n --interval" "${w[@]}") ;;
			command)
				# command -v and -V only look the name up
				[[ ${w[i + 1]:-} =~ ^-[a-zA-Z]*[vV] ]] && break
				i=$(skip_opts $((i + 1)) "" "${w[@]}")
				;;
			exec | nohup | time | stdbuf | if | while | until | do | then | else | elif | '!' | '{')
				i=$(skip_opts $((i + 1)) "" "${w[@]}")
				;;
			sh | bash | dash | zsh)
				# Only options before the script name: after it, -c is the
				# script's own argument
				for ((i = i + 1; i < ${#w[@]} - 1; i++)); do
					[[ ${w[i]} == -* ]] || break
					# -n only parses the string
					[[ ${w[i]} == --noexec || ${w[i]} =~ ^-[a-z]*n[a-z]*$ ]] && break
					if [[ ${w[i]} =~ ^-[a-z]*c[a-z]*$ ]]; then
						x=${w[i + 1]}
						if [[ $x =~ ^Q[0-9]+$ ]]; then x=${quoted[10#${x#Q}]}; fi
						why=$(offender "${x//$'\037'/$'\n'}" $((depth + 1)))
						[ -n "$why" ] && echo "$why" && return 0
						break
					fi
				done
				break
				;;
			codex | claude)
				# claude () { ... } defines a function
				[ "${w[i + 1]:-}" = '()' ] && break
				# Quoted words as their text, redirections dropped
				args=()
				for ((j = i + 1; j < ${#w[@]}; j++)); do
					x=${w[j]}
					# A bare operator's target is the next word
					if [[ $x =~ ^(\&|[0-9]*)[\<\>]+[\&]?$ ]]; then
						j=$((j + 1))
						continue
					fi
					[[ $x =~ ^[0-9]*[\<\>\&] ]] && continue
					if [[ $x =~ ^Q[0-9]+$ ]]; then x=${quoted[10#${x#Q}]}; fi
					args[${#args[@]}]=$x
				done
				why=$(agent_launch "$name" ${args[@]+"${args[@]}"})
				[ -n "$why" ] && echo "$why" && return 0
				break
				;;
			*) break ;;
			esac
		done
	done
}

# The deny reason for the PreToolUse payload $1; $2 is claude or codex.
check() {
	local payload=$1 agent=$2 tool cmd why=''
	command -v jq >/dev/null || return 0
	tool=$(printf '%s' "$payload" | jq -r '.tool_name // empty | strings' 2>/dev/null) || return 0
	case $agent:$tool in
	claude:Agent | claude:Task | codex:*spawn_agent*)
		why="The $tool tool starts an agent Herdr can't show."
		;;
	*:Bash)
		cmd=$(printf '%s' "$payload" | jq -r 'if (.tool_input | type) == "object" then .tool_input.command // empty | strings else empty end' 2>/dev/null) || return 0
		# Most commands never mention either agent: skip the lexer for them.
		[[ $cmd == *codex* || $cmd == *claude* ]] || return 0
		# The lexer slows down with length, so a very long command is let
		# through rather than outlast the hook's timeout.
		[ "${#cmd}" -le 65536 ] || return 0
		why=$(offender "$cmd")
		;;
	esac
	# Only ask hc after a match, so ordinary calls stay fast.
	[ -n "$why" ] && herdr_terminal >/dev/null && echo "Blocked in Herdr: $why $HOW"
}

main() {
	local mode=${1:-} payload why
	case $mode in
	context) context sandbox ;;
	context-host) context host "${2:-}" ;;
	claude | codex)
		# Read the payload first, even when it isn't needed, so the agent
		# never writes it to a pipe this has already closed.
		payload=$(cat)
		[ -n "${HC_TERMINAL_ID:-}" ] && [ "${HERDR_GUARD:-}" != off ] || return 0
		why=$(check "$payload" "$mode")
		[ -n "$why" ] || return 0
		if [ "$mode" = claude ]; then
			printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$why"
		else
			printf '%s\n' "$why" >&2
			return 10
		fi
		;;
	esac
	return 0
}

main "$@"
