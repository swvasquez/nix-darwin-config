# syntax=docker/dockerfile:1
# Image for kit.yaml, built and cached by sbx's kit builder. The context is
# .sbx/kit only, so git-crypt's plain-text files stay out of the build.
# The build stages files in /out, then ships /out and /nix on scratch (as
# sbx/claude-mixin does). Each directory replaces the workload's, owner
# included, so all are root's except /nix, and nothing goes under /home.
# hadolint needs a blank line after each heredoc's EOF (hadolint#960).

# The shell workload's base. Debian's mount runs against its libmount.
FROM docker.io/sbx/shell-docker-image:latest@sha256:7392a4974398072d337a603ea8f69ea8c8247f4822082537369b1e2a918960cd AS build
# Under /nix, so it ships with the store and stays a GC root
ARG PROFILE=/nix/var/nix/profiles/toolchain
ARG COMMANDS="git gitleaks hadolint jq just markdownlint nix nixfmt \
    prek shellcheck shfmt sponge"

USER root
WORKDIR /tmp

# mount runs as root at startup, so it comes from Debian, not the
# agent-writable /nix. Extracted, not installed, to keep the workload's dpkg
# database, then run once to catch a library mismatch. Unpinned: the base is
# pinned, and Debian drops old versions.
# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
 && apt-get download mount \
 && dpkg-deb -x mount_*.deb /out \
 && /out/usr/bin/mount --version >/dev/null \
 && rm -rf mount_*.deb /var/lib/apt/lists/* /out/usr/share \
 && apt-get clean

# COPY --chmod also sets the mode of the directories it creates, so every
# directory a COPY lands in is made first, 0755. The links put the toolchain
# on every user's PATH.
RUN install -d -o 1000 -g 1000 /nix \
 && install -d /out/etc/nix /out/etc/profile.d /out/etc/git/hooks \
      /out/etc/claude-code /out/etc/codex/hooks /out/usr/local/bin \
 && for c in $COMMANDS; do \
      ln -s "$PROFILE/bin/$c" "/out/usr/local/bin/$c" || exit 1; \
    done

USER 1000
ENV HOME=/home/agent USER=agent \
    NIX_CONFIG="experimental-features = nix-command flakes" \
    NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
# Declared here, so a new rev doesn't rerun the apt step. From flake.lock via
# kit.yaml, so the toolchain matches the host.
ARG NIXPKGS_REV
# Bootstrap only; the sandbox's nix comes from NIXPKGS_REV
ARG NIX_VERSION=2.35.6
# One RUN, so the bootstrap nix and Nix's caches never reach a layer. The
# final check fails the build rather than ship a dangling link.
RUN curl -fsSL -o install \
      "https://releases.nixos.org/nix/nix-$NIX_VERSION/install" \
 && sh install --no-daemon --no-channel-add --no-modify-profile --yes \
 && rm install \
 && n="github:NixOS/nixpkgs/${NIXPKGS_REV:?is required}" \
 && "$HOME/.nix-profile/bin/nix" profile add --profile "$PROFILE" \
      "$n#git" \
      "$n#gitleaks" \
      "$n#hadolint" \
      "$n#jq" \
      "$n#just" \
      "$n#markdownlint-cli" \
      "$n#moreutils" \
      "$n#nix" \
      "$n#nixfmt" \
      "$n#prek" \
      "$n#shellcheck" \
      "$n#shfmt" \
 && rm -rf "$HOME/.nix-profile" "$HOME/.nix-defexpr" "$HOME/.nix-channels" \
      "$HOME/.local/state/nix" "$HOME/.cache/nix" \
      /nix/var/nix/profiles/per-user \
 && "$PROFILE/bin/nix" store gc \
 && for c in $COMMANDS; do \
      [ -x "/out/usr/local/bin/$c" ] || { \
        echo "error: $c is not in the toolchain" >&2; exit 1; }; \
    done

# Root-owned, COPY's default, except /nix
FROM scratch
COPY --from=build /out /
COPY --from=build --chown=1000:1000 /nix /nix

# Single-user, no daemon: the sandbox has no init to run one. After the
# store, so editing it doesn't rebuild the toolchain.
COPY --chmod=0644 <<'EOF' /etc/nix/nix.conf
experimental-features = nix-command flakes
build-users-group =
EOF

# sbx starts even if a startup step fails, so login shells (and the agents
# they start) exit unless kit.yaml's startup step wrote its marker. 00- runs
# first. A non-login `sbx exec` can still read the log.
COPY --chmod=0644 <<'EOF' /etc/profile.d/00-nix-darwin-config-guard.sh
if [ ! -e /run/nix-darwin-config-covered-ok ]; then
  echo 'kit.yaml: startup failed, see /var/log/sbx-kit-startup.log' >&2
  exit 1
fi
EOF

# Env vars outrank .git/config, which the host shares. attr.tree is the empty
# tree, so git ignores .gitattributes and never runs git-crypt. An agent env
# that sets GIT_CONFIG_COUNT replaces all of this.
COPY --chmod=0644 <<'EOF' /etc/profile.d/nix-darwin-config-git.sh
export GIT_CONFIG_COUNT=4
export GIT_CONFIG_KEY_0=attr.tree
export GIT_CONFIG_VALUE_0=4b825dc642cb6eb9a060e54bf8d69288fbee4904
export GIT_CONFIG_KEY_1=core.hooksPath
export GIT_CONFIG_VALUE_1=/etc/git/hooks
export GIT_CONFIG_KEY_2=protocol.allow
export GIT_CONFIG_VALUE_2=never
export GIT_CONFIG_KEY_3=transfer.credentialsInUrl
export GIT_CONFIG_VALUE_3=die
EOF

# Catches pushes that permission rules miss, e.g. from inside a script
COPY --chmod=0755 <<'EOF' /etc/git/hooks/pre-push
#!/bin/sh
echo 'This sandbox cannot push - do it from the host, which holds the' \
  'real credentials.' >&2
exit 1
EOF

# The agents' rules, in /etc where neither agent can write
COPY --chmod=0644 managed-settings.json /etc/claude-code/managed-settings.json
COPY --chmod=0644 codex-requirements.toml /etc/codex/requirements.toml
COPY --chmod=0644 codex-config.toml /etc/codex/config.toml
COPY --chmod=0644 codex-deny-paths.sh /etc/codex/hooks/deny-paths.sh

# herdr-core (hc), installed by kit.yaml and updated by Herdr in the agent's
# ~/.local/bin. Appended, so nothing there can shadow the toolchain.
COPY --chmod=0644 <<'EOF' /etc/profile.d/nix-darwin-config-herdr.sh
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) PATH="$PATH:$HOME/.local/bin" ;;
esac
EOF

# Interactive login shells only, so agents skip it. zz- runs after the
# scripts that set the agents' config dirs.
COPY --chmod=0755 status.sh /usr/local/bin/sbx-status
COPY --chmod=0644 <<'EOF' /etc/profile.d/zz-nix-darwin-config-status.sh
case $- in *i*) sbx-status ;; esac
EOF
