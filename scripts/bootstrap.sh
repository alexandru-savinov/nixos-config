#!/usr/bin/env bash
set -euo pipefail

# NixOS Bootstrap/Infect Script
# This script bootstraps NixOS on a fresh system (e.g., Raspberry Pi 5)
# via SSH connection from another machine.
#
# Usage:
#   nix run github:alexandru-savinov/nixos-config#bootstrap -- <hostname> [options]
#
# Or run directly on target:
#   curl -L https://raw.githubusercontent.com/alexandru-savinov/nixos-config/main/scripts/bootstrap.sh | bash -s -- <hostname>

HOSTNAME="${1:-}"
BRANCH="${2:-main}"
REPO_URL="https://github.com/alexandru-savinov/nixos-config"
REPO_FLAKE="github:alexandru-savinov/nixos-config"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

print_banner() {
    echo ""
    echo -e "${BLUE}╔════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║  NixOS Bootstrap/Infect Script                              ║${NC}"
    echo -e "${BLUE}║  For Raspberry Pi 5 and other aarch64/x86_64 systems        ║${NC}"
    echo -e "${BLUE}╚════════════════════════════════════════════════════════════╝${NC}"
    echo ""
}

print_help() {
    print_banner
    echo "Usage: $0 <hostname> [branch]"
    echo ""
    echo "Arguments:"
    echo "  hostname    Name of the host configuration (required)"
    echo "              Available: sancta-choir, rpi5"
    echo "  branch      Git branch or commit (optional, default: main)"
    echo ""
    echo "Options:"
    echo "  -h, --help  Show this help message"
    echo ""
    echo "Examples:"
    echo "  # Bootstrap RPi5 from main branch"
    echo "  $0 rpi5"
    echo ""
    echo "  # Bootstrap from specific branch"
    echo "  $0 rpi5 feature-branch"
    echo ""
    echo "Prerequisites:"
    echo "  - Target system has network access"
    echo "  - SSH access to target (for remote bootstrap)"
    echo "  - curl, git available on target"
    echo ""
    echo "For Raspberry Pi 5 Setup:"
    echo "  1. Flash Raspberry Pi OS Lite (64-bit) to SD card"
    echo "  2. Enable SSH (touch /boot/ssh or use Imager)"
    echo "  3. Boot the Pi and SSH into it"
    echo "  4. Run this script on the Pi"
    echo ""
    echo "Remote usage (from your workstation):"
    echo "  ssh root@<pi-ip> 'curl -L $REPO_URL/raw/main/scripts/bootstrap.sh | bash -s -- rpi5'"
    echo ""
}

log_info() {
    echo -e "${BLUE}ℹ${NC}  $1"
}

log_success() {
    echo -e "${GREEN}✓${NC}  $1"
}

log_warning() {
    echo -e "${YELLOW}⚠${NC}  $1"
}

log_error() {
    echo -e "${RED}✗${NC}  $1"
}

# Handle help flag
case "${1:-}" in
    -h|--help|help|"")
        print_help
        exit 0
        ;;
esac

# Pi targets are switched by hand from docs/rpi5-switch-cache-check.md only.
# Check the raw name first: Nix percent-decodes the flake fragment.
case "$HOSTNAME" in *[!a-z0-9-]*) echo "invalid host name"; exit 1;; esac
case "$HOSTNAME" in rpi5|rpi5-full) echo "Pi targets are switched by hand only: docs/rpi5-switch-cache-check.md"; exit 1;; esac
# The branch, tag or commit is appended to the GitHub flake URL: only
# ref characters, so no fragment, query, percent-encoding or shell syntax.
case "$BRANCH" in "" | [!A-Za-z0-9]* | *..* | *[!A-Za-z0-9._/-]*) echo "invalid branch or ref"; exit 1;; esac

# sancta-choir: a running generation without switch-inhibitors predates
# NixOS 26.11, whose live switch would cross the D-Bus implementation change
# unchecked. That upgrade is a planned boot transition with console access,
# not a switch (the same check as deploy.sh). Never bypass this with
# NIXOS_NO_CHECK.
# begin choir-switch-guard
# A fresh machine (no /run/current-system: not running NixOS yet) has no
# generation to switch from, so the guard applies only to a running NixOS.
if [ "$HOSTNAME" = sancta-choir ] && [ -e /run/current-system ] \
    && [ ! -e /run/current-system/switch-inhibitors ]; then
    echo "sancta-choir: the running generation has no switch-inhibitors; use a planned boot transition, not a switch (docs/sancta-choir-2611-boot-transition.md)"
    exit 1
fi
# end choir-switch-guard

print_banner

echo "  Hostname:     $HOSTNAME"
echo "  Branch:       $BRANCH"
echo "  Repository:   $REPO_URL"
echo ""

# Detect architecture
ARCH=$(uname -m)
case "$ARCH" in
    x86_64)
        SYSTEM="x86_64-linux"
        ;;
    aarch64)
        SYSTEM="aarch64-linux"
        ;;
    *)
        log_error "Unsupported architecture: $ARCH"
        exit 1
        ;;
esac
log_info "Detected architecture: $ARCH ($SYSTEM)"

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    log_error "This script must be run as root"
    printf '  re-run as root with: %s %s\n' "$HOSTNAME" "$BRANCH"
    exit 1
fi

# Detect current OS
detect_os() {
    if [ -f /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        # Normalize Raspberry Pi OS variants to debian
        case "$ID" in
            raspbian|raspberry-pi-os)
                echo "debian"
                ;;
            *)
                echo "$ID"
                ;;
        esac
    elif [ -f /etc/debian_version ]; then
        echo "debian"
    else
        echo "unknown"
    fi
}

CURRENT_OS=$(detect_os)
log_info "Current OS detected: $CURRENT_OS"

# Check if Nix is already installed
check_nix() {
    if command -v nix &> /dev/null; then
        return 0
    fi
    if [ -e /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh ]; then
        # shellcheck disable=SC1091
        . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
        return 0
    fi
    return 1
}

# Install Nix package manager
install_nix() {
    log_info "Installing Nix package manager..."

    # Install dependencies
    case "$CURRENT_OS" in
        debian|ubuntu)
            apt-get update
            apt-get install -y curl xz-utils sudo
            ;;
        alpine)
            apk add xz curl sudo bash shadow
            ;;
        fedora|centos|rhel)
            dnf install -y curl xz sudo
            ;;
        arch)
            pacman -Sy --noconfirm curl xz sudo
            ;;
        nixos)
            log_info "Already running NixOS, skipping Nix installation"
            return 0
            ;;
        *)
            log_warning "Unknown OS, assuming dependencies are present"
            ;;
    esac

    # Install Nix using the official installer
    # Note: The official Nix installer relies on HTTPS transport security only.
    # For high-security environments, consider verifying the installer hash manually.
    curl -L https://nixos.org/nix/install | sh -s -- --daemon --yes

    # Source Nix
    if [ -e /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh ]; then
        # shellcheck disable=SC1091
        . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
    fi

    log_success "Nix installed successfully"
}

# Enable flakes
enable_flakes() {
    log_info "Enabling Nix flakes..."

    mkdir -p /etc/nix
    if ! grep -q "experimental-features" /etc/nix/nix.conf 2>/dev/null; then
        echo "experimental-features = nix-command flakes" >> /etc/nix/nix.conf
    fi

    # Also enable for current user
    mkdir -p ~/.config/nix
    echo "experimental-features = nix-command flakes" > ~/.config/nix/nix.conf

    log_success "Flakes enabled"
}

# Install NixOS (infect method)
install_nixos_infect() {
    log_info "Installing NixOS using nixos-infect method..."

    # Set environment for nixos-infect
    export NIX_CHANNEL="nixos-24.05"

    # Security: Pin to specific commit with SHA256 verification
    # To update nixos-infect commit:
    # 1. Get the full commit SHA from https://github.com/elitak/nixos-infect/commits/master
    # 2. Verify URL works: curl -I "https://raw.githubusercontent.com/elitak/nixos-infect/<commit>/nixos-infect"
    # 3. Calculate SHA256: curl -fsSL https://raw.githubusercontent.com/elitak/nixos-infect/<commit>/nixos-infect | sha256sum
    # 4. Update NIXOS_INFECT_COMMIT and NIXOS_INFECT_SHA256 variables below
    NIXOS_INFECT_COMMIT="5ef3f953d32ab92405b280615718e0b80da2ebe6"  # 2024-03-11
    NIXOS_INFECT_SHA256="0fb4fe42249b7d5bbb205a45f9466ed542a3095c1cbe4452f2b60d9adf8f3375"
    NIXOS_INFECT_URL="https://raw.githubusercontent.com/elitak/nixos-infect/${NIXOS_INFECT_COMMIT}/nixos-infect"
    NIXOS_INFECT_TEMP=$(mktemp /tmp/nixos-infect.XXXXXX) || {
        log_error "Failed to create temporary file for nixos-infect"
        exit 1
    }
    CURL_ERROR=$(mktemp) || {
        log_error "Failed to create temporary file for error capture"
        rm -f "$NIXOS_INFECT_TEMP"
        exit 1
    }
    trap 'rm -f "$NIXOS_INFECT_TEMP" "$CURL_ERROR"' EXIT INT TERM

    log_info "Downloading nixos-infect (commit: ${NIXOS_INFECT_COMMIT:0:8})..."

    # Download to temporary file (capture errors for debugging)
    if ! curl -fSL "$NIXOS_INFECT_URL" -o "$NIXOS_INFECT_TEMP" 2>"$CURL_ERROR"; then
        log_error "Failed to download nixos-infect"
        log_error "URL: $NIXOS_INFECT_URL"
        if [ -s "$CURL_ERROR" ]; then
            log_error "curl error: $(cat "$CURL_ERROR")"
        fi
        exit 1
    fi

    # Verify SHA256 checksum
    log_info "Verifying integrity (SHA256 checksum)..."

    # Check sha256sum is available (may be missing on minimal systems)
    if ! command -v sha256sum &> /dev/null; then
        log_error "sha256sum command not found"
        log_error "Install coreutils: apt-get install coreutils"
        exit 1
    fi

    SHA256_OUTPUT=$(sha256sum "$NIXOS_INFECT_TEMP" 2>&1)
    SHA256_EXIT_CODE=$?

    if [ $SHA256_EXIT_CODE -ne 0 ]; then
        log_error "Failed to calculate SHA256 checksum"
        log_error "sha256sum error: $SHA256_OUTPUT"
        exit 1
    fi

    ACTUAL_SHA256=$(echo "$SHA256_OUTPUT" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')
    # Validate we got a proper hash (64 hex characters)
    if [[ ! "$ACTUAL_SHA256" =~ ^[a-f0-9]{64}$ ]]; then
        log_error "sha256sum returned unexpected output format"
        log_error "Output: $SHA256_OUTPUT"
        exit 1
    fi

    if [ "$ACTUAL_SHA256" != "$NIXOS_INFECT_SHA256" ]; then
        log_error "SHA256 verification failed!"
        log_error "Expected: $NIXOS_INFECT_SHA256"
        log_error "Actual:   $ACTUAL_SHA256"
        log_error "This could indicate:"
        log_error "  - Incorrect/outdated checksum in bootstrap script (most likely)"
        log_error "  - Network tampering (MITM attack)"
        log_error "  - Compromised GitHub CDN"
        exit 1
    fi
    log_success "Checksum verified"

    # Execute nixos-infect
    log_info "Running nixos-infect..."
    if ! NIX_CHANNEL="$NIX_CHANNEL" bash -x "$NIXOS_INFECT_TEMP"; then
        log_error "nixos-infect execution failed"
        log_error "The system may be in an inconsistent state"
        exit 1
    fi
    log_success "nixos-infect completed successfully"
}

# Generate hardware configuration
generate_hardware_config() {
    log_info "Generating hardware configuration..."

    if command -v nixos-generate-config &> /dev/null; then
        nixos-generate-config --show-hardware-config > /tmp/hardware-configuration.nix
        log_success "Hardware config generated at /tmp/hardware-configuration.nix"
        echo ""
        echo "Review and copy to your host configuration:"
        echo "  cat /tmp/hardware-configuration.nix"
        echo ""
    else
        log_warning "nixos-generate-config not available yet"
    fi
}

# Apply NixOS configuration
apply_config() {
    log_info "Applying NixOS configuration..."

    FLAKE_REF="$REPO_FLAKE/$BRANCH#$HOSTNAME"

    log_info "Building configuration (this may take a while)..."
    if nixos-rebuild build --flake "$FLAKE_REF"; then
        log_success "Build successful!"
    else
        log_error "Build failed!"
        exit 1
    fi

    echo ""
    log_warning "Ready to apply configuration"
    read -p "Apply configuration now? (y/N): " -n 1 -r
    echo ""

    if [[ $REPLY =~ ^[Yy]$ ]]; then
        log_info "Applying configuration..."
        if nixos-rebuild switch --flake "$FLAKE_REF"; then
            log_success "Configuration applied successfully!"
        else
            log_error "Failed to apply configuration"
            exit 1
        fi
    else
        log_info "Configuration not applied. Run manually:"
        echo "  sudo nixos-rebuild switch --flake '$FLAKE_REF'"
    fi
}

# Main installation flow
main() {
    echo "Step 1/5: Checking Nix installation..."
    if check_nix; then
        log_success "Nix is already installed"
    else
        install_nix
    fi

    echo ""
    echo "Step 2/5: Enabling flakes..."
    enable_flakes

    echo ""
    echo "Step 3/5: Checking if NixOS is installed..."
    if [ "$CURRENT_OS" = "nixos" ]; then
        log_success "Already running NixOS"
    else
        echo ""
        log_warning "This system is not running NixOS."
        echo ""
        echo "Options:"
        echo "  1) Use nixos-infect (converts current system to NixOS)"
        echo "  2) Skip infection (just prepare for manual installation)"
        echo ""
        read -p "Choose option (1/2): " -n 1 -r
        echo ""

        case $REPLY in
            1)
                log_warning "nixos-infect will REPLACE your current OS!"
                read -p "Are you sure? Type 'yes' to continue: " -r
                if [ "$REPLY" = "yes" ]; then
                    install_nixos_infect
                else
                    log_info "Skipping nixos-infect"
                fi
                ;;
            *)
                log_info "Skipping NixOS installation"
                ;;
        esac
    fi

    echo ""
    echo "Step 4/5: Generating hardware configuration..."
    generate_hardware_config

    echo ""
    echo "Step 5/5: Applying configuration..."
    if [ "$CURRENT_OS" = "nixos" ]; then
        apply_config
    else
        log_info "Configuration will be applied after NixOS is installed"
        echo ""
        echo "After nixos-infect completes and you reboot:"
        echo "  sudo nixos-rebuild switch --flake '$REPO_FLAKE/$BRANCH#$HOSTNAME'"
    fi

    echo ""
    echo -e "${GREEN}╔════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║  Bootstrap Complete!                                        ║${NC}"
    echo -e "${GREEN}╚════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo "Next steps:"
    echo "  1. Review hardware configuration: cat /tmp/hardware-configuration.nix"
    echo "  2. Update hosts/$HOSTNAME/hardware-configuration.nix with actual values"
    echo "  3. Add your SSH public key to hosts/$HOSTNAME/configuration.nix"
    echo "  4. Commit and push changes to the repository"
    echo "  5. Rebuild: sudo nixos-rebuild switch --flake '$REPO_FLAKE#$HOSTNAME'"
    echo ""
    echo "For Raspberry Pi 5 specific notes:"
    echo "  - Update filesystem UUIDs in hardware-configuration.nix"
    echo "  - Verify boot partition is correctly configured"
    echo "  - Consider using NVMe for better performance"
    echo ""
}

main
