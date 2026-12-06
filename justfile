# +----------------------------------------------------------------------------+
# | Header — configure justfile                                                |
# +----------------------------------------------------------------------------+

set shell := ["bash", "-eo", "pipefail", "-c"]

# +----------------------------------------------------------------------------+
# | Build — apply nix-darwin changes                                           |
# +----------------------------------------------------------------------------+

build config=default_config: (nix-darwin config) versions

# +----------------------------------------------------------------------------+
# | Setup — install Nix and dependencies                                       |
# +----------------------------------------------------------------------------+

setup: determinate-nix

# +----------------------------------------------------------------------------+
# | Uninstall — remove Nix and dependencies                                    |
# +----------------------------------------------------------------------------+

uninstall: uninstall-nix-darwin uninstall-determinate-nix

# +----------------------------------------------------------------------------+
# | Nix — manage Determinate Nix and nix-darwin                                |
# +----------------------------------------------------------------------------+

default_config := "host00"
nix_darwin_ver := "26.11"

determinate-nix:
    curl --proto '=https' --tlsv1.2 -sSf -L \
        https://install.determinate.systems/nix \
        | bash -s -- install

uninstall-determinate-nix:
    /nix/nix-installer uninstall

# Uses the pinned darwin-rebuild if present, else fetches one from upstream
nix-darwin config=default_config:
    if command -v darwin-rebuild >/dev/null 2>&1; then \
        sudo darwin-rebuild switch --flake .#{{ config }}; \
    else \
        sudo nix run nix-darwin/nix-darwin-{{ nix_darwin_ver }}#darwin-rebuild \
            -- switch --flake .#{{ config }}; \
    fi

# Refresh flake.lock (stays within the pinned release track)
update:
    nix flake update

uninstall-nix-darwin:
    nix --extra-experimental-features "nix-command flakes" \
        run nix-darwin#darwin-uninstaller

init-flake:
    nix flake init -t nix-darwin/nix-darwin-{{ nix_darwin_ver }}

# +----------------------------------------------------------------------------+
# | Sandbox — run Claude Code and Codex inside a Docker Sandboxes microVM      |
# +----------------------------------------------------------------------------+

sbx := "nix-darwin-config"
herdr_machine := sbx + "-sbx"

# Build the sandbox, then sign in any agent that isn't signed in yet
sbx-up: sbx-build sbx-agent-login

# Shell base plus Docker's Claude and Codex kits, then ours; v3 kits need sbx 0.51+
# Replaces any existing sandbox. Denies LAN/link-local/CGNAT ranges; IPv6 egress stays open
# sbx builds kit.dockerfile in its kit builder and caches it, so only a changed layer rebuilds
# SBX_KIT_BUILDER=sandbox (undocumented) builds there, not with the host's docker buildx
sbx-build:
    jq -re .nodes.nixpkgs.locked.rev flake.lock >/dev/null
    # A rebuilt sandbox has a new hc core; forget the old one
    # (perl stops a stalled hc after 20 seconds, as macOS has no timeout(1))
    ! command -v hc >/dev/null \
        || perl -e 'alarm 20; exec @ARGV' hc machine rm {{ quote(herdr_machine) }} \
        2>/dev/null || true
    sbx rm --force {{ sbx }} || true
    SBX_KIT_BUILDER=sandbox sbx create --name {{ sbx }} \
        --kit sbx/claude-mixin --kit sbx/codex-mixin --kit ./.sbx/kit \
        --kit-arg "nixpkgsRev=$(jq -r .nodes.nixpkgs.locked.rev flake.lock)" \
        --deny-network 10.0.0.0/8 \
        --deny-network 172.16.0.0/12 \
        --deny-network 192.168.0.0/16 \
        --deny-network 169.254.0.0/16 \
        --deny-network 100.64.0.0/10 \
        --deny-network fc00::/7 \
        --deny-network fe80::/10 \
        shell .

# Sign in each agent whose login the API rejects; logins are stored on the Mac for every sandbox
# Asks sbx-status rather than `sbx secret ls`, which still lists a login after it expires
# Codex signs in on the Mac; Claude inside the sandbox, where the proxy catches it
sbx-agent-login:
    #!/usr/bin/env bash
    set -euo pipefail
    # A login shell, as sbx-shell opens, so Claude's login is the workspace's
    status=$(sbx exec {{ sbx }} bash -lc sbx-status)
    signed_in() {
        awk -v agent="$1" '$0 == agent { found = 1; next }
            found && /authenticated/ { print; exit }' <<<"$status" | grep -q '✓'
    }
    signed_in Codex || sbx secret set openai --oauth
    signed_in Claude || sbx exec -it {{ sbx }} bash -lc 'claude auth login'
    sbx exec {{ sbx }} bash -lc sbx-status

# Open Zellij with an agent in the sandbox on the left and a host shell on the right
sbx-agent agent="claude":
    SBX_AGENT={{ quote(agent) }} zellij --layout zellij.kdl

# Open a login shell in the sandbox. From a Herdr terminal, opens a Herdr space
# instead, so agents there delegate through Herdr; falls back to a plain shell
# here if any Herdr step fails. `just sbx-shell plain` always skips Herdr
[doc("Open a sandbox shell; from a Herdr terminal, as a Herdr space")]
sbx-shell mode="auto":
    #!/usr/bin/env bash
    # No errexit: every Herdr failure must reach the plain-shell fallback
    set -uo pipefail
    plain() { exec sbx exec -it {{ sbx }} bash -l; }
    fallback() {
        printf "Couldn't open it via Herdr (%s). Opening a plain shell.\n" "$1" >&2
        plain
    }
    case {{ quote(mode) }} in
        plain) plain ;;
        auto) ;;
        *) echo 'The mode must be auto or plain.' >&2; exit 2 ;;
    esac
    [ -n "${HC_TERMINAL_ID:-}" ] || plain
    echo 'Opening the sandbox via Herdr...' >&2
    for cmd in hc herdr-app; do
        command -v "$cmd" >/dev/null || fallback "$cmd not found"
    done
    # Runs "$@" for at most $1 seconds, so a stalled Herdr call still reaches
    # the fallback. macOS has no timeout(1), so perl does it, ending the
    # command's whole process group
    deadline() {
        perl -e '$t = shift; defined($p = fork) or die "fork: $!\n";
            if (!$p) { setpgrp; exec @ARGV or die "$ARGV[0]: $!\n" }
            $SIG{ALRM} = sub { kill "KILL", -$p; exit 124 }; alarm $t;
            waitpid($p, 0) == $p or exit 125;
            exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$@"
    }
    # Add the sandbox to Herdr only when Herdr doesn't have it, so opening a
    # second space keeps the first one's connection; sbx-build removes it
    # since a rebuilt sandbox has a new hc core. Errors go to stdout, and a
    # new machine takes a moment to appear and connect
    # One 60-second budget for all of it
    added=0
    out=''
    SECONDS=0
    for ((i = 1; SECONDS < 60; i++)); do
        ((i == 1)) || sleep 0.5
        left=$((60 - SECONDS))
        ((left > 0)) || break
        if out=$(deadline $((left < 15 ? left : 15)) herdr-app do space.new --machine {{ quote(herdr_machine) }} \
            --folder {{ quote(justfile_directory()) }}); then
            exit 0
        fi
        if ((added == 0)) && grep -q 'has no machine called' <<<"$out"; then
            left=$((60 - SECONDS))
            ((left > 0)) || break
            # --install, as no one sees hc ask to update an old hc there
            deadline "$left" hc machine add --install --name {{ quote(herdr_machine) }} \
                --via 'sbx exec -i {{ sbx }} bash -lc' </dev/null >/dev/null \
                || fallback 'hc machine add failed'
            added=1
            continue
        fi
        grep -qE 'has no machine called|is connecting' <<<"$out" || break
    done
    printf '%s\n' "$out" >&2
    fallback 'herdr-app space.new failed'

# +----------------------------------------------------------------------------+
# | Utils — repo housekeeping: hooks, checks, formatting                       |
# +----------------------------------------------------------------------------+

all_files := `git ls-files --cached --others --exclude-standard | tr '\n' ' '`

# prek, not pre-commit: pre-commit's nixpkgs build crashes on aarch64-darwin
hooks:
    prek install --hook-type pre-commit --hook-type pre-push

@check:
    prek run shellcheck --files {{ all_files }}
    prek run hadolint --files {{ all_files }}
    prek run jq-check --files {{ all_files }}
    prek run git-crypt-verify-staged --all-files
    prek run gitleaks-untracked --all-files
    prek run gitleaks-staged --all-files
    prek run gitleaks-history --all-files

# Leading '-' ignores a fixer's nonzero exit so one fix doesn't block the rest
@format:
    -prek run shfmt --files {{ all_files }}
    -prek run nixfmt --files {{ all_files }}
    -prek run just-fmt --files {{ all_files }}
    -prek run markdownlint --files {{ all_files }}
    -prek run jq-format --files {{ all_files }}

versions:
    bash scripts/versions.sh
