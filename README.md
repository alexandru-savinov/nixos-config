# NixOS Configuration Repository

Multi-machine NixOS configuration with shared modules. Deploy locally or remotely via `nix run` from GitHub.

> **The commands in this README apply my own hosts' configuration. Do not run them on your machine.**

## Hosts

| Host | Architecture | Description |
|------|--------------|-------------|
| `sancta-choir` | x86_64-linux | Primary VPS server (Hetzner Cloud) |
| `rpi5` | aarch64-linux | Raspberry Pi 5 |

## How I deploy

### Fresh System Installation

On a new NixOS system with flakes enabled:

```bash
# Enable flakes first (if needed)
mkdir -p ~/.config/nix
echo 'experimental-features = nix-command flakes' >> ~/.config/nix/nix.conf

# Install configuration directly from GitHub
nix run github:alexandru-savinov/nixos-config -- sancta-choir

# Pi: see docs/rpi5-switch-cache-check.md
```

### Raspberry Pi 5 Bootstrap (via SSH)

Pi: see [docs/rpi5-switch-cache-check.md](./docs/rpi5-switch-cache-check.md). The bootstrap, install and deploy scripts refuse Pi targets; a Pi is switched by hand from that runbook only.

See [hosts/rpi5/README.md](./hosts/rpi5/README.md) for detailed RPi5 setup instructions.

### Alternative Installation Methods

**Option 1: Direct nixos-rebuild (no wrapper)**

> **sancta-choir:** this applies only while the host runs 26.11 (the default since 2026-12-20). If it has been rolled back to a 25.11 generation, do not run it: the 25.11 → 26.11 step is a planned boot transition only (`docs/sancta-choir-2611-boot-transition.md`); a live switch across it is never used.

```bash
sudo nixos-rebuild switch --flake github:alexandru-savinov/nixos-config#sancta-choir
```

**Option 2: Clone and deploy locally**
```bash
git clone https://github.com/alexandru-savinov/nixos-config.git /etc/nixos-config
cd /etc/nixos-config
./scripts/deploy.sh sancta-choir
```

## Structure

```
.
├── flake.nix              # Flake definition
├── hosts/
│   ├── common.nix         # Shared configuration
│   ├── sancta-choir/      # x86_64 VPS configuration
│   └── rpi5/              # Raspberry Pi 5 configuration
├── modules/
│   ├── services/          # Service modules
│   ├── users/             # User configurations
│   └── system/            # System configurations
├── scripts/
│   ├── install.sh         # Fresh installation script
│   ├── deploy.sh          # Deployment script
│   └── bootstrap.sh       # Remote bootstrap/infect script
└── secrets/               # Encrypted secrets (agenix)
```

## Usage Examples

### Local Development Workflow

```bash
cd /etc/nixos-config

# Edit configurations
vim hosts/sancta-choir/configuration.nix

# Test build
nix flake check
nixos-rebuild build --flake .#sancta-choir

# Deploy changes
./scripts/deploy.sh sancta-choir
# or
nix run .#deploy -- sancta-choir
```

### Testing from Branches

```bash
# Test from dev branch
nix run github:alexandru-savinov/nixos-config/dev#deploy -- sancta-choir

# Test from specific commit
nix run github:alexandru-savinov/nixos-config/abc123#install -- sancta-choir
```

### Remote Deployment

```bash
# Deploy from GitHub (useful for CI/CD)
./scripts/deploy.sh sancta-choir github:alexandru-savinov/nixos-config

# Or using nix run
nix run github:alexandru-savinov/nixos-config#deploy -- sancta-choir
```

## Prerequisites

### For Fresh Installations

- NixOS installed (minimal installation is fine)
- Internet connection
- Experimental features enabled:
  ```bash
  mkdir -p ~/.config/nix
  echo 'experimental-features = nix-command flakes' >> ~/.config/nix/nix.conf
  ```

### For Development

- Git
- Nix with flakes support
- Text editor
- Basic understanding of Nix language

### Hardware Configuration

Each host needs a `hardware-configuration.nix`:

```bash
# Generate hardware config
sudo nixos-generate-config --show-hardware-config > /tmp/hardware-configuration.nix

# Copy to your host directory
cp /tmp/hardware-configuration.nix hosts/<hostname>/

# Commit and push
git add hosts/<hostname>/hardware-configuration.nix
git commit -m "Add hardware config for <hostname>"
git push
```

### Testing

Before deploying:
```bash
# Check flake syntax and build all hosts
nix flake check

# Build without activating. For rpi5-full, first run the cache gate in
# docs/rpi5-switch-cache-check.md on the Pi.
nixos-rebuild build --flake .#<hostname>

# Test in VM
nixos-rebuild build-vm --flake .#<hostname>
./result/bin/run-*-vm
```

## Troubleshooting

### Flakes Not Available

**Error:** `error: unrecognized command 'flake'`

**Solution:**
```bash
# Enable experimental features
mkdir -p ~/.config/nix
echo 'experimental-features = nix-command flakes' >> ~/.config/nix/nix.conf

# Or temporarily:
nix-shell -p git --command "nix --experimental-features 'nix-command flakes' run ..."
```

### File Not Found Errors

**Error:** `error: getting status of '/nix/store/.../some-file': No such file`

**Cause:** Unstaged files in git aren't included in the flake

**Solution:**
```bash
# Stage all files
git add .

# Or commit them
git commit -m "Add missing files"
```

### Hardware Configuration Missing

**Error:** Build fails with missing hardware configuration

**Solution:**
1. Generate: `nixos-generate-config`
2. Copy to: `hosts/<hostname>/hardware-configuration.nix`
3. Commit and push
4. Try installation again

### Network Issues

**Error:** `error: unable to download 'https://github.com/...'`

**Solution:**
- Check internet connection
- Verify GitHub is accessible
- Try with explicit commit hash instead of branch name

### Permission Denied

**Error:** `error: permission denied`

**Solution:**
- Use `sudo` for `nixos-rebuild`
- Or run the wrapper scripts which handle sudo automatically

### Build Failures

1. Check flake syntax:
   ```bash
   nix flake check
   ```

2. Build without applying (for rpi5-full, first run the cache gate in
   `docs/rpi5-switch-cache-check.md` on the Pi):
   ```bash
   nixos-rebuild build --flake .#hostname
   ```

3. Check logs:
   ```bash
   journalctl -xeu nixos-rebuild
   ```

### Rollback

If something goes wrong:

> **sancta-choir:** never roll back from 26.11 to a 25.11 generation with `switch`; use the console and GRUB procedure in `docs/sancta-choir-2611-boot-transition.md` ("Rollback after promotion").

```bash
# List generations
sudo nix-env --list-generations --profile /nix/var/nix/profiles/system

# Rollback to previous generation
sudo nixos-rebuild switch --rollback

# Boot into specific generation
sudo nixos-rebuild switch --switch-generation <number>
```

## Advanced Usage

### Multi-Architecture Support

The flake supports both x86_64-linux and aarch64-linux:

```bash
# Build for ARM
nix build .#packages.aarch64-linux.install

# Run on ARM system
nix run github:alexandru-savinov/nixos-config -- hostname
```

### Custom Branches

```bash
# Install from development branch
nix run github:alexandru-savinov/nixos-config/dev -- sancta-choir

# Install from pull request
nix run github:alexandru-savinov/nixos-config/pull/123/head -- sancta-choir
```

### Secrets Management

**✅ Implemented with agenix**

This repository uses [agenix](https://github.com/ryantm/agenix) for encrypted secrets management.

#### Current Secrets
- JWT signing key (Open-WebUI)
- OpenRouter API key
- OAuth client secret
- Tailscale auth key

All secrets are encrypted and stored in `secrets/*.age` files.

#### Using Existing Secrets
Secrets are automatically decrypted on boot to `/run/agenix/`. No manual setup required after deployment.

#### Rotating Secrets
See [SECRETS-ROTATION.md](./SECRETS-ROTATION.md) for detailed rotation procedures.

#### Adding New Secrets
```bash
cd /root/nixos-config/secrets

# 1. Add to secrets.nix (edit the file manually, add before the closing '}')
# "new-secret.age".publicKeys = allKeys;

# 2. Encrypt the secret
echo -n "secret-value" | nix run github:ryantm/agenix/0.15.0#agenix -- -e new-secret.age

# 3. Add to configuration.nix
age.secrets.new-secret.file = "${self}/secrets/new-secret.age";
# Defaults: owner=root, group=root, mode=0400

# 4. Use in your service
secretFile = config.age.secrets.new-secret.path;
```

#### Important Notes
- ⚠️ **Never commit plaintext secrets to git**
- ✅ Encrypted `.age` files are safe to commit
- 🔒 Secrets are decrypted at boot using host SSH key
- 📝 See [SECRETS-ROTATION.md](./SECRETS-ROTATION.md) for rotation procedures

### CI/CD Integration

Example GitHub Actions workflow:

```yaml
name: Build NixOS Config
on: [push, pull_request]

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v3
      - uses: cachix/install-nix-action@v22
        with:
          extra_nix_config: |
            experimental-features = nix-command flakes
      - run: nix flake check
      - run: nix build .#nixosConfigurations.sancta-choir.config.system.build.toplevel
```

## Available Apps

```bash
# Fresh installation
nix run github:alexandru-savinov/nixos-config#install -- <hostname>

# Deploy updates
nix run github:alexandru-savinov/nixos-config#deploy -- <hostname>

# Bootstrap remote system (Pi: see docs/rpi5-switch-cache-check.md)
nix run github:alexandru-savinov/nixos-config#bootstrap -- <hostname>
```

## Known Limitations

### Internet Required
- Remote installations require internet connectivity
- GitHub must be accessible
- Flake inputs are fetched on each run (use `--offline` for cached builds)

### Flakes Must Be Enabled
- Requires `experimental-features = nix-command flakes`
- Not available on older Nix versions (<2.4)

### Fresh System Requirements
- NixOS already installed (use this after basic installation)
- Boot loader configured
- Network configured
- Minimal system working

### Hardware Configuration
- Must be committed to repo for remote installations
- Contains machine-specific settings
- Manual setup required for new hosts

### Git Staging Requirement
- Unstaged files are not included in flake
- Must commit or stage files for them to be available
- Can cause "file not found" errors

### Script Execution Context
- Scripts packaged with `writeShellApplication` run from `/nix/store`
- Cannot rely on repository structure or `BASH_SOURCE` paths
- For local development, run from repository directory
- Remote execution via `nix run` works independently

### No Secrets Management

- ~~TODO: Implement sops-nix~~
- **✅ RESOLVED: agenix implemented**
- All secrets now encrypted and managed via agenix
- See [SECRETS-ROTATION.md](./SECRETS-ROTATION.md) for procedures

## Performance Notes

### First Run
- Downloads all flake inputs
- Builds packages from scratch
- Can take 10-30 minutes depending on configuration

### Subsequent Runs
- Uses cached inputs and builds
- Much faster (1-5 minutes typically)
- Only rebuilds changed components

### Cache Usage
```bash
# Clear cache if needed
nix-collect-garbage -d
```

### Offline Mode
```bash
# Use previously cached data
nix run --offline github:alexandru-savinov/nixos-config -- sancta-choir
```

## Security Notes

- Hardware configurations are excluded from git (machine-specific)
- **Secrets managed with agenix** - all secrets encrypted with age encryption
- SSH host keys used for automatic secret decryption
- Secrets decrypted to `/run/agenix/` (tmpfs) at boot
- Never commit plaintext secrets - only `.age` encrypted files
- See [SECRETS-ROTATION.md](./SECRETS-ROTATION.md) for rotation procedures

## Tested Scenarios

✅ **Local Development**
- Clone repo and deploy locally
- Make changes and rebuild
- Run `nix flake check`
- Build without applying

✅ **Remote Installation**
- Fresh install via `nix run github:...`
- Direct `nixos-rebuild --flake github:...`
- Install from specific branch
- Install from specific commit

✅ **Multi-Architecture**
- Build for x86_64-linux
- Build for aarch64-linux
- Cross-compilation support

✅ **Apps and Packages**
- `nix run .#deploy`
- `nix run .#install`
- Default app configuration
- Remote execution from GitHub

## Adding New Hosts

1. Create `hosts/<hostname>/` directory
2. Create `configuration.nix` importing `common.nix` and relevant modules
3. Create `hardware-configuration.nix` (generate with `nixos-generate-config`)
4. Add to `flake.nix` nixosConfigurations
5. Update `secrets/secrets.nix` with the new host's SSH key
6. Re-encrypt secrets: `cd secrets && agenix -r`
7. Test and deploy

### For Raspberry Pi 5

See [hosts/rpi5/README.md](./hosts/rpi5/README.md) for detailed setup instructions including:
- Flashing NixOS or Raspberry Pi OS
- SSH bootstrap process
- Hardware configuration specifics
- Performance optimization tips
