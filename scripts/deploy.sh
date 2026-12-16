#!/usr/bin/env bash
set -euo pipefail

# NixOS configuration deployment script
# Usage: deploy.sh [--yes|-y] <hostname> [flake-path]

print_usage() {
    local exit_code="${1:-0}"
    echo "Usage: $0 [--yes|-y] <hostname> [flake-path]"
    echo ""
    echo "Arguments:"
    echo "  hostname:    Name of the host configuration (required)"
    echo "  flake-path:  Path or URL to flake (optional, default: .)"
    echo ""
    echo "Options:"
    echo "  --yes, -y    Skip confirmation prompt (non-interactive mode)"
    echo "  --help, -h   Show this help message"
    echo ""
    echo "Examples:"
    echo "  $0 sancta-choir                                    # Deploy locally"
    echo "  $0 --yes sancta-choir                              # Deploy without prompt"
    echo "  $0 sancta-choir github:alexandru-savinov/nixos-config  # Deploy from GitHub"
    exit "$exit_code"
}

# Parse flags
YES_FLAG=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --yes|-y)
            YES_FLAG=true
            shift
            ;;
        --help|-h)
            print_usage 0
            ;;
        -*)
            echo "Unknown option: $1"
            echo "Use --help for usage information"
            exit 1
            ;;
        *)
            break
            ;;
    esac
done

HOSTNAME="${1:-}"
FLAKE_PATH="${2:-.}"  # Default to current directory

if [ -z "$HOSTNAME" ]; then
    print_usage 1
fi

# Pi targets are switched by hand from docs/rpi5-switch-cache-check.md only.
# Check the raw name first: Nix percent-decodes the flake fragment.
case "$HOSTNAME" in *[!a-z0-9-]*) echo "invalid host name"; exit 1;; esac
case "$HOSTNAME" in rpi5|rpi5-full) echo "Pi targets are switched by hand only: docs/rpi5-switch-cache-check.md"; exit 1;; esac
# The flake path is a path or a plain flake URL: no fragment, no query,
# no percent-encoding, no shell syntax, and no leading "-" (nixos-rebuild
# would read it as an option).
case "$FLAKE_PATH" in "" | -* | *[!A-Za-z0-9._/:@+~-]*) echo "invalid flake path"; exit 1;; esac

# sancta-choir: a running generation without switch-inhibitors predates
# NixOS 26.11, whose live switch would cross the D-Bus implementation change
# unchecked. That upgrade is a planned boot transition with console access,
# not a switch. Never bypass this with NIXOS_NO_CHECK.
# begin choir-switch-guard
# A fresh machine (no /run/current-system: not running NixOS yet) has no
# generation to switch from, so the guard applies only to a running NixOS.
if [ "$HOSTNAME" = sancta-choir ] && [ -e /run/current-system ] \
    && [ ! -e /run/current-system/switch-inhibitors ]; then
    echo "sancta-choir: the running generation has no switch-inhibitors; use a planned boot transition, not a switch (docs/sancta-choir-2611-boot-transition.md)"
    exit 1
fi
# end choir-switch-guard

echo "╔════════════════════════════════════════════════════════════╗"
echo "║  NixOS Configuration Deployment                             ║"
echo "╚════════════════════════════════════════════════════════════╝"
echo ""
echo "  Hostname:    $HOSTNAME"
echo "  Flake Path:  $FLAKE_PATH"
if [ "$YES_FLAG" = true ]; then
    echo "  Mode:        Non-interactive (--yes)"
fi
echo ""

# Determine privilege escalation requirements
if [ "$EUID" -ne 0 ]; then
    if ! command -v sudo >/dev/null 2>&1; then
        echo "Error: This script must run as root or have sudo available"
        exit 1
    fi
    SUDO="sudo"
    echo "Running privileged commands via sudo"
else
    SUDO=""
fi

# Check if flake path is local or remote
FLAKE_REF="$FLAKE_PATH#$HOSTNAME"
if [[ "$FLAKE_PATH" =~ ^(github:|gitlab:|git\+) ]]; then
    echo "Remote deployment mode"
else
    echo "Local deployment mode"
    echo "Note: Run this from your repository directory for best results"
    echo ""
fi

# Check flake
echo "Checking flake..."
if FLAKE_CHECK_OUTPUT=$(nix flake check "$FLAKE_PATH" 2>&1); then
    echo "$FLAKE_CHECK_OUTPUT" | head -20
    echo "Flake check passed"
else
    echo "Flake check failed. Output (last 40 lines):"
    echo "$FLAKE_CHECK_OUTPUT" | tail -40
    echo ""
    echo "ERROR: Flake check failed!"
    echo ""
    if [ "$YES_FLAG" = true ]; then
        echo "Aborting deployment (non-interactive mode)."
        exit 1
    elif [ ! -t 0 ]; then
        echo "Aborting deployment (no TTY for confirmation)."
        echo "Use --yes flag to proceed despite errors in non-interactive mode."
        exit 1
    else
        echo "The flake has errors. Proceeding may result in a broken deployment."
        read -p "Continue despite errors? (y/N): " -n 1 -r
        echo ""
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            echo "Deployment cancelled due to flake check failure."
            exit 1
        fi
        echo "WARNING: Proceeding despite flake check errors at user request."
    fi
fi
echo ""

# Build configuration
echo "Building configuration..."
if nixos-rebuild build --flake "$FLAKE_REF" --max-jobs 1 --cores 1; then
    echo "Build successful!"
else
    echo "Build failed!"
    exit 1
fi
echo ""

# Ask for confirmation (unless --yes flag is set)
if [ "$YES_FLAG" = true ]; then
    echo "Applying configuration (--yes flag set)..."
else
    # Check for TTY - interactive mode requires a terminal
    if [ ! -t 0 ]; then
        echo "ERROR: Interactive mode requires a terminal (stdin is not a TTY)"
        echo "Use --yes flag for non-interactive deployments"
        exit 1
    fi
    echo "Ready to apply configuration"
    read -p "Apply configuration? (y/N): " -n 1 -r
    echo ""

    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Deployment cancelled by user."
        echo ""
        echo "The build result is available in ./result"
        exit 0
    fi
    echo "Applying configuration..."
fi

if $SUDO nixos-rebuild switch --flake "$FLAKE_REF" --max-jobs 1 --cores 1; then
    echo ""
    echo "Deployment complete!"
    echo ""
    echo "System rebuilt successfully. You may need to reboot for some changes."
else
    echo ""
    echo "Deployment failed!"
    exit 1
fi
