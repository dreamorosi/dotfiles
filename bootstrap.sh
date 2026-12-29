#!/usr/bin/env bash

set -e

# =============================================================================
# Dotfiles Bootstrap Script
# Cross-platform setup for macOS and Linux
# =============================================================================

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m' # No Color

info() { printf "${GREEN}[INFO]${NC} %s\n" "$1"; }
warn() { printf "${YELLOW}[WARN]${NC} %s\n" "$1"; }
error() { printf "${RED}[ERROR]${NC} %s\n" "$1"; exit 1; }

# Detect OS
detect_os() {
    case "$(uname -s)" in
        Darwin*) OS="macos" ;;
        Linux*)  OS="linux" ;;
        *)       error "Unsupported OS: $(uname -s)" ;;
    esac
    info "Detected OS: $OS"
}

# Detect package manager
detect_package_manager() {
    if [[ "$OS" == "macos" ]]; then
        if command -v brew &>/dev/null; then
            PKG_MANAGER="brew"
        else
            warn "Homebrew not found. Installing..."
            /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
            PKG_MANAGER="brew"
        fi
    elif [[ "$OS" == "linux" ]]; then
        if command -v apt-get &>/dev/null; then
            PKG_MANAGER="apt"
        elif command -v dnf &>/dev/null; then
            PKG_MANAGER="dnf"
        elif command -v yum &>/dev/null; then
            PKG_MANAGER="yum"
        elif command -v pacman &>/dev/null; then
            PKG_MANAGER="pacman"
        else
            error "No supported package manager found (apt, dnf, yum, pacman)"
        fi
    fi
    info "Using package manager: $PKG_MANAGER"
}

# Install a package cross-platform
install_package() {
    local pkg="$1"
    info "Installing $pkg..."
    case "$PKG_MANAGER" in
        brew)   brew install "$pkg" ;;
        apt)    sudo apt-get install -y "$pkg" ;;
        dnf)    sudo dnf install -y "$pkg" ;;
        yum)    sudo yum install -y "$pkg" ;;
        pacman) sudo pacman -S --noconfirm "$pkg" ;;
    esac
}

# Amazon Linux 2023 uses dnf but lacks several packages Fedora has.
is_amazon_linux() {
    [[ -f /etc/os-release ]] && grep -q '^ID="amzn"' /etc/os-release
}

# Check if command exists
has_command() {
    command -v "$1" &>/dev/null
}

# =============================================================================
# Secrets Check
# =============================================================================

check_secrets() {
    local dotfiles_source
    dotfiles_source="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
    local secrets_template="$dotfiles_source/secrets.template"
    local secrets_env="$dotfiles_source/secrets.env"

    # Check if any secrets are set
    if [[ -z "${AGENT_TIMEKEEPER_TOKEN:-}" ]] && [[ -z "${OPENCODE_BEDROCK_API_KEY:-}" ]]; then
        warn "No secrets found in environment!"
        echo ""
        echo "To configure secrets:"
        echo "  1. Copy the template:  cp secrets.template secrets.env"
        echo "  2. Edit with your keys: \$EDITOR secrets.env"
        echo "  3. Source and rerun:   source secrets.env && ./bootstrap.sh"
        echo ""
        
        # Check if secrets.env exists but wasn't sourced
        if [[ -f "$secrets_env" ]]; then
            warn "secrets.env exists but wasn't sourced!"
            echo "  Run: source secrets.env && ./bootstrap.sh"
        elif [[ -f "$secrets_template" ]]; then
            echo "  Or run without secrets (you can configure them later)"
        fi
        
        echo ""
        read -p "Continue without secrets? [y/N] " -n 1 -r
        echo ""
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            info "Exiting. Run again after sourcing secrets.env"
            exit 0
        fi
    fi
}

# =============================================================================
# Setup Functions
# =============================================================================

# Install the xterm-ghostty terminfo entry.
#
# Ghostty sets TERM=xterm-ghostty and ssh forwards it, but the entry ships
# in neither Ubuntu's ncurses (6.4) nor ncurses-term, and it is not in the
# ncurses upstream snapshot either. Without it ncurses cannot initialise, so
# remote sessions fail with "Error opening terminal: xterm-ghostty" and zsh
# loses backspace (kbs) and completion redraw (cuu1/el).
#
# The definition is vendored at terminfo/xterm-ghostty.terminfo, generated
# on macOS with `infocmp -x xterm-ghostty` from Ghostty.app. Regenerate it
# with that command if Ghostty changes its capabilities.
#
# Linux only: on macOS Ghostty.app supplies the entry via $TERMINFO.
setup_terminfo() {
    if [[ "$OS" != "linux" ]]; then
        return
    fi

    if infocmp xterm-ghostty >/dev/null 2>&1; then
        info "xterm-ghostty terminfo already available, skipping..."
        return
    fi

    if ! has_command tic; then
        warn "tic not found (install ncurses-bin); skipping terminfo setup"
        return
    fi

    local dotfiles_source
    dotfiles_source="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
    local src="$dotfiles_source/terminfo/xterm-ghostty.terminfo"

    if [[ ! -f "$src" ]]; then
        warn "Vendored terminfo missing at $src, skipping"
        return
    fi

    info "Compiling xterm-ghostty terminfo into ~/.terminfo..."
    # tic emits a harmless warning about the description field on older
    # versions; it still exits 0 and writes the entry.
    if tic -x "$src"; then
        info "xterm-ghostty terminfo installed"
    else
        warn "tic failed to compile $src"
    fi
}

# Ensure the packages that downstream installers hard-require are present.
#
# The fnm and OpenCode install scripts both abort outright when `unzip` is
# missing -- fnm prints "Not installing fnm due to missing dependencies."
# and minimal cloud images (e.g. Ubuntu Server) do not ship unzip. curl and
# git are needed by setup_zsh for the oh-my-zsh installer and the pure
# prompt clone.
#
# Linux only: macOS ships curl, unzip and tar, and git arrives with the
# Command Line Tools, so there is nothing to do there.
setup_base_packages() {
    if [[ "$OS" != "linux" ]]; then
        return
    fi

    local -a missing=()
    local dep
    for dep in curl git unzip; do
        has_command "$dep" || missing+=("$dep")
    done
    # Minimal Amazon Linux images also lack these: tar for the installers
    # below, gcc and make for Rust and tree-sitter, chsh for setup_zsh.
    if is_amazon_linux; then
        for dep in tar gcc make; do
            has_command "$dep" || missing+=("$dep")
        done
        has_command chsh || missing+=("util-linux-user")
        # Node.js links against libatomic.
        rpm -q libatomic &>/dev/null || missing+=("libatomic")
    fi

    if [[ ${#missing[@]} -eq 0 ]]; then
        info "Base dependencies already present, skipping..."
        return
    fi

    info "Installing missing base dependencies: ${missing[*]}"
    # Package lists on a freshly booted image can be stale enough that
    # apt-get install fails to locate the package.
    if [[ "$PKG_MANAGER" == "apt" ]]; then
        sudo apt-get update
    fi
    for dep in "${missing[@]}"; do
        install_package "$dep"
    done
}

setup_zsh() {
    if ! has_command zsh; then
        install_package zsh
    fi

    # Install oh-my-zsh if not present
    if [[ ! -d "$HOME/.oh-my-zsh" ]]; then
        info "Installing oh-my-zsh..."
        sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended
    else
        info "oh-my-zsh already installed, skipping..."
    fi

    # Install pure prompt
    if [[ ! -d "$HOME/.zsh/pure" ]]; then
        info "Installing pure prompt..."
        mkdir -p "$HOME/.zsh"
        git clone https://github.com/sindresorhus/pure.git "$HOME/.zsh/pure"
    else
        info "pure prompt already installed, skipping..."
    fi

    # Set zsh as default shell on Linux
    if [[ "$OS" == "linux" ]]; then
        set_default_shell_linux
    fi
}

# Change the login shell to zsh on Linux.
#
# Unprivileged `chsh` authenticates the *calling* user through PAM. Cloud
# images (EC2 ubuntu/ec2-user, Debian admin, ...) ship with a locked password
# ("!" in /etc/shadow), so that check can never be satisfied -- chsh either
# fails with "PAM: Authentication failure" or blocks on an unanswerable
# prompt. Do the change as root instead, and degrade to an exec-into-zsh
# shim when there is no root at all.
set_default_shell_linux() {
    local user zsh_path current_shell
    user="$(id -un)"
    zsh_path="$(command -v zsh)" || {
        warn "zsh not on PATH, skipping shell change"
        return
    }

    current_shell="$(getent passwd "$user" 2>/dev/null | cut -d: -f7)"
    if [[ "$current_shell" == "$zsh_path" ]]; then
        info "zsh is already the default shell, skipping..."
        return
    fi

    if sudo -n true 2>/dev/null; then
        # chsh rejects a shell that isn't listed in /etc/shells.
        if ! grep -qxF "$zsh_path" /etc/shells 2>/dev/null; then
            info "Adding $zsh_path to /etc/shells..."
            printf '%s\n' "$zsh_path" | sudo tee -a /etc/shells >/dev/null
        fi

        info "Setting zsh as default shell (via sudo)..."
        if sudo chsh -s "$zsh_path" "$user" 2>/dev/null \
            || sudo usermod -s "$zsh_path" "$user" 2>/dev/null; then
            info "Default shell set to $zsh_path"
            return
        fi
        warn "Could not change the login shell via sudo"
    else
        warn "No passwordless sudo available"
    fi

    warn "Falling back to exec-into-zsh from ~/.bashrc"
    install_zsh_exec_shim "$zsh_path"
}

# Last resort when the login shell cannot be changed: have interactive bash
# hand over to zsh. Guarded on $- so non-interactive bash is untouched --
# exec'ing unconditionally breaks `ssh <host> <cmd>`, scp, sftp and rsync.
# zsh never reads .bashrc, so there is no loop.
install_zsh_exec_shim() {
    local zsh_path="$1"
    local bashrc="$HOME/.bashrc"
    local marker="# >>> dotfiles: hand over to zsh >>>"

    if [[ -f "$bashrc" ]] && grep -qF "$marker" "$bashrc"; then
        info "zsh exec shim already present in ~/.bashrc, skipping..."
        return
    fi

    info "Appending zsh exec shim to ~/.bashrc..."
    cat >> "$bashrc" <<EOF

$marker
# Added by bootstrap.sh: the login shell could not be changed.
if [[ \$- == *i* ]] && [[ -z "\${ZSH_VERSION:-}" ]] && [[ -x "$zsh_path" ]]; then
    exec "$zsh_path" -l
fi
# <<< dotfiles: hand over to zsh <<<
EOF
}

setup_fnm() {
    if ! has_command fnm; then
        info "Installing fnm..."
        curl -fsSL https://fnm.vercel.app/install | bash -s -- --skip-shell
    else
        info "fnm already installed, skipping..."
    fi
}

# Install create-cdk-app (Linux only; macOS gets it from the Brewfile via
# the dreamorosi/tap formula).
setup_create_cdk_app() {
    # This script runs under bash, which never reads .zshrc, so ~/.cargo/bin
    # may not be on PATH yet even when the binary is already installed.
    [ -d "$HOME/.cargo/bin" ] && export PATH="$HOME/.cargo/bin:$PATH"

    if has_command create-cdk-app; then
        info "create-cdk-app already installed, skipping..."
        return
    fi

    info "Installing create-cdk-app..."
    # CREATE_CDK_APP_NO_MODIFY_PATH stops the upstream installer editing
    # ~/.zshrc and ~/.zshenv. After symlink_dotfiles those are symlinks into
    # this repo, so letting it write there would commit machine-local PATH
    # lines back into git. It is unnecessary regardless: the installer
    # defaults to the cargo-home layout (~/.cargo/bin), which .zshrc already
    # puts on PATH for the Rust toolchain.
    CREATE_CDK_APP_NO_MODIFY_PATH=1 \
        curl --proto '=https' --tlsv1.2 -LsSf \
        https://github.com/dreamorosi/create-cdk-app-cli/releases/latest/download/create-cdk-app-installer.sh | sh \
        || warn "create-cdk-app install failed (expected on Amazon Linux 2023, whose glibc is too old), continuing"
}

# Install herdr on every platform.
#
# macOS normally gets it from the Brewfile; the brew branch here only covers
# a partial run where brew bundle has not executed. On Linux there is no apt
# package and the Homebrew bottle would mean installing Homebrew, so use the
# static binary upstream publishes.
#
# Note on versions: `herdr --remote <target>` attaches a local client to a
# herdr server on the far end, so both sides want the same version. This step
# and Homebrew each track the latest release independently, so a client and
# server bootstrapped at different times can drift apart.
setup_herdr() {
    # This script runs under bash, which never reads .zshrc, so ~/.local/bin
    # may not be on PATH yet even when herdr is already installed.
    [ -d "$HOME/.local/bin" ] && export PATH="$HOME/.local/bin:$PATH"

    if has_command herdr; then
        info "herdr already installed, skipping..."
        return
    fi

    if [[ "$OS" == "macos" ]]; then
        if has_command brew; then
            info "Installing herdr..."
            brew install herdr
        else
            warn "Homebrew not found, cannot install herdr"
        fi
        return
    fi

    local asset
    case "$(uname -m)" in
        x86_64)        asset="herdr-linux-x86_64" ;;
        aarch64|arm64) asset="herdr-linux-aarch64" ;;
        *)             warn "No herdr build for $(uname -m), skipping"; return ;;
    esac

    local dest="$HOME/.local/bin"
    mkdir -p "$dest"
    info "Installing herdr ($asset) to $dest..."
    # Download to a temporary name so a failed transfer cannot leave a
    # truncated binary sitting at the final path.
    if curl --proto '=https' --tlsv1.2 -fsSL -o "$dest/herdr.tmp" \
        "https://github.com/herdrdev/herdr/releases/latest/download/$asset"; then
        chmod +x "$dest/herdr.tmp"
        mv -f "$dest/herdr.tmp" "$dest/herdr"
        info "herdr installed ($("$dest/herdr" --version 2>/dev/null || echo 'version unknown'))"
    else
        warn "Failed to download $asset"
        rm -f "$dest/herdr.tmp"
    fi
}

# Neovim is not packaged for Amazon Linux 2023, so use the upstream build.
install_neovim_tarball() {
    local arch
    case "$(uname -m)" in
        x86_64)        arch="x86_64" ;;
        aarch64|arm64) arch="arm64" ;;
        *)             warn "No neovim build for $(uname -m), skipping"; return ;;
    esac

    local dest="$HOME/.local/share/nvim-dist"
    mkdir -p "$dest" "$HOME/.local/bin"
    curl -fsSL "https://github.com/neovim/neovim/releases/latest/download/nvim-linux-$arch.tar.gz" \
        | tar -xz -C "$dest" --strip-components=1
    ln -sf "$dest/bin/nvim" "$HOME/.local/bin/nvim"
}

setup_neovim() {
    if ! has_command nvim; then
        info "Installing neovim..."
        case "$PKG_MANAGER" in
            brew)   brew install neovim ;;
            apt)    
                # Use latest stable from PPA on Ubuntu/Debian
                if has_command add-apt-repository; then
                    sudo add-apt-repository -y ppa:neovim-ppa/stable
                    sudo apt-get update
                fi
                sudo apt-get install -y neovim
                ;;
            dnf)
                if is_amazon_linux; then
                    install_neovim_tarball
                else
                    sudo dnf install -y neovim
                fi
                ;;
            yum)
                # Amazon Linux - install from EPEL or download AppImage
                if ! yum list installed epel-release &>/dev/null; then
                    sudo yum install -y epel-release || true
                fi
                if yum list available neovim &>/dev/null; then
                    sudo yum install -y neovim
                else
                    warn "Neovim not in yum repos, installing via AppImage..."
                    curl -LO https://github.com/neovim/neovim/releases/latest/download/nvim.appimage
                    chmod u+x nvim.appimage
                    sudo mv nvim.appimage /usr/local/bin/nvim
                fi
                ;;
            pacman) sudo pacman -S --noconfirm neovim ;;
        esac
    else
        info "neovim already installed, skipping..."
    fi
}

setup_gh() {
    if ! has_command gh; then
        info "Installing GitHub CLI..."
        case "$PKG_MANAGER" in
            brew)   brew install gh ;;
            apt)
                curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | sudo dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg
                echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | sudo tee /etc/apt/sources.list.d/github-cli.list > /dev/null
                sudo apt-get update
                sudo apt-get install -y gh
                ;;
            dnf)
                if is_amazon_linux; then
                    sudo curl -fsSL https://cli.github.com/packages/rpm/gh-cli.repo -o /etc/yum.repos.d/gh-cli.repo
                fi
                sudo dnf install -y gh
                ;;
            yum)
                # Amazon Linux
                sudo yum install -y yum-utils || true
                sudo yum-config-manager --add-repo https://cli.github.com/packages/rpm/gh-cli.repo
                sudo yum install -y gh
                ;;
            pacman) sudo pacman -S --noconfirm github-cli ;;
        esac
    else
        info "GitHub CLI already installed, skipping..."
    fi
}

# get.docker.com does not support Amazon Linux and the distribution package has
# no rootless tooling, so install Docker's static rootless build. dnf does not
# update it: to upgrade, stop the docker user service, delete
# ~/.local/bin/dockerd and run bootstrap again.
install_docker_rootless_static() {
    local bin="$HOME/.local/bin"
    local plugins="$HOME/.docker/cli-plugins"
    local buildx_arch compose_arch buildx_tag
    case "$(uname -m)" in
        x86_64)        buildx_arch="amd64"; compose_arch="x86_64" ;;
        aarch64|arm64) buildx_arch="arm64"; compose_arch="aarch64" ;;
        *)             warn "No rootless Docker build for $(uname -m), skipping"; return ;;
    esac

    info "Installing Docker in rootless mode (static build)..."
    sudo dnf install -y shadow-utils iptables-nft
    # An unprivileged daemon cannot load kernel modules itself.
    echo nf_tables | sudo tee /etc/modules-load.d/docker-rootless.conf >/dev/null
    sudo modprobe nf_tables

    mkdir -p "$bin" "$plugins"
    curl -fsSL https://get.docker.com/rootless | DOCKER_BIN="$bin" sh

    # The static build has no CLI plugins, and docker build needs buildx.
    buildx_tag="$(curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/docker/buildx/releases/latest)"
    buildx_tag="${buildx_tag##*/}"
    curl -fsSL -o "$plugins/docker-buildx" \
        "https://github.com/docker/buildx/releases/download/$buildx_tag/buildx-$buildx_tag.linux-$buildx_arch"
    curl -fsSL -o "$plugins/docker-compose" \
        "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$compose_arch"
    chmod +x "$plugins/docker-buildx" "$plugins/docker-compose"

    systemctl --user enable --now docker
    # Keep the daemon running without a login session.
    sudo loginctl enable-linger "$(id -un)"
}

setup_container_runtime() {
    # This script runs under bash, which never reads .zshrc, so ~/.local/bin
    # may not be on PATH yet even when docker is already installed there.
    [ -d "$HOME/.local/bin" ] && export PATH="$HOME/.local/bin:$PATH"

    if [[ "$OS" == "macos" ]]; then
        # Install Finch on macOS
        if ! has_command finch; then
            info "Installing Finch (container runtime for macOS)..."
            brew install --cask finch
            info "Initializing Finch VM..."
            finch vm init || true
        else
            info "Finch already installed, skipping..."
        fi
    else
        # Install Docker in rootless mode on Linux
        if ! has_command dockerd && is_amazon_linux; then
            install_docker_rootless_static
        elif ! has_command docker; then
            info "Installing Docker in rootless mode..."
            
            # Install dependencies
            case "$PKG_MANAGER" in
                apt)
                    sudo apt-get update
                    sudo apt-get install -y uidmap dbus-user-session fuse-overlayfs slirp4netns
                    ;;
                dnf)
                    sudo dnf install -y shadow-utils fuse-overlayfs slirp4netns
                    ;;
                yum)
                    sudo yum install -y shadow-utils fuse-overlayfs slirp4netns
                    ;;
                pacman)
                    sudo pacman -S --noconfirm fuse-overlayfs slirp4netns
                    ;;
            esac
            
            # Install Docker using official script
            curl -fsSL https://get.docker.com -o get-docker.sh
            sh get-docker.sh
            rm get-docker.sh
            
            # Setup rootless mode
            info "Setting up Docker rootless mode..."
            dockerd-rootless-setuptool.sh install || {
                warn "Rootless setup failed. You may need to run manually:"
                echo "  dockerd-rootless-setuptool.sh install"
            }
            
            # Add to systemd user services
            systemctl --user start docker || true
            systemctl --user enable docker || true
            
            info "Docker rootless mode configured"
            warn "You may need to log out and back in for changes to take effect"
        else
            info "Docker already installed, skipping..."
            # Check if running rootless
            if docker info 2>/dev/null | grep -q "rootless"; then
                info "Docker is running in rootless mode"
            else
                warn "Docker is installed but NOT in rootless mode"
                warn "Consider reinstalling with rootless mode for security"
            fi
        fi
    fi
}

setup_brew_bundle() {
    # macOS only: install everything declared in the Brewfile.
    if [[ "$OS" != "macos" ]]; then
        return
    fi
    if ! has_command brew; then
        warn "Homebrew not found, skipping brew bundle"
        return
    fi

    local dotfiles_source
    dotfiles_source="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
    local brewfile="$dotfiles_source/Brewfile"

    if [[ ! -f "$brewfile" ]]; then
        warn "Brewfile not found at $brewfile, skipping"
        return
    fi

    info "Installing packages from Brewfile (brew bundle)..."
    brew bundle --file="$brewfile" || warn "brew bundle reported errors (continuing)"
}

setup_rust() {
    # Install the stable Rust toolchain via rustup.
    # macOS: rustup comes from the Brewfile (keg-only); add its bin to PATH
    #        for this run, then select the stable toolchain.
    # Linux: install rustup via the upstream installer (~/.cargo).
    local rustup_bin

    if [[ "$OS" == "macos" ]]; then
        if has_command brew && brew list rustup &>/dev/null; then
            rustup_bin="$(brew --prefix rustup)/bin"
            export PATH="$rustup_bin:$PATH"
        fi
        if ! has_command rustup; then
            warn "rustup not found (expected from Brewfile), skipping Rust setup"
            return
        fi
    else
        if ! has_command rustup && ! has_command cargo; then
            info "Installing rustup (Rust toolchain installer)..."
            curl -fsSL https://sh.rustup.rs | sh -s -- -y --no-modify-path
        fi
        [ -d "$HOME/.cargo/bin" ] && export PATH="$HOME/.cargo/bin:$PATH"
        if ! has_command rustup; then
            warn "rustup install failed, skipping Rust setup"
            return
        fi
    fi

    info "Installing/selecting stable Rust toolchain..."
    rustup default stable || warn "rustup default stable failed (continuing)"
}

# Neovim compiles its parsers with the tree-sitter CLI. The prebuilt CLI that
# Mason installs needs a newer glibc than Amazon Linux 2023 has, and LazyVim
# skips it when tree-sitter is already on PATH.
setup_tree_sitter() {
    if ! is_amazon_linux; then
        return
    fi
    if [[ -x "$HOME/.cargo/bin/tree-sitter" ]]; then
        info "tree-sitter already installed, skipping..."
        return
    fi
    if ! has_command cargo; then
        warn "cargo not found, skipping tree-sitter"
        return
    fi
    info "Building tree-sitter from source..."
    cargo install --locked tree-sitter-cli || warn "tree-sitter build failed (continuing)"
}

setup_opencode() {
    if ! has_command opencode; then
        info "Installing OpenCode..."
        # .zshrc already adds OpenCode to PATH, and it is a symlink into this
        # repo, so keep the installer from editing it.
        curl -fsSL https://opencode.ai/install | bash -s -- --no-modify-path
    else
        info "OpenCode already installed, skipping..."
    fi
}

# The agent-timekeeper plugin reads its token only from this file, so generate
# it instead of tracking it. An existing file is left alone.
setup_agent_timekeeper() {
    local config_dir="$HOME/.config/agent-timekeeper"
    local config_file="$config_dir/config.json"

    if [[ -f "$config_file" ]]; then
        info "agent-timekeeper already configured, skipping..."
        return
    fi
    if [[ -z "${AGENT_TIMEKEEPER_ENDPOINT:-}" || -z "${AGENT_TIMEKEEPER_TOKEN:-}" ]]; then
        warn "AGENT_TIMEKEEPER_ENDPOINT or AGENT_TIMEKEEPER_TOKEN not set, skipping agent-timekeeper config"
        return
    fi

    info "Configuring agent-timekeeper..."
    local machine_id=""
    if [[ -n "${AGENT_TIMEKEEPER_MACHINE_ID:-}" ]]; then
        machine_id="$(printf ',\n  "machineId": "%s"' "$AGENT_TIMEKEEPER_MACHINE_ID")"
    fi
    mkdir -p "$config_dir"
    (
        umask 077
        printf '{\n  "endpoint": "%s",\n  "token": "%s"%s\n}\n' \
            "$AGENT_TIMEKEEPER_ENDPOINT" \
            "$AGENT_TIMEKEEPER_TOKEN" "$machine_id" > "$config_file"
    )
}

setup_opencode_secrets() {
    local config_file="$HOME/.config/opencode/opencode.json"
    if [[ -n "${OPENCODE_BEDROCK_API_KEY:-}" ]] && [[ -f "$config_file" ]]; then
        info "Configuring OpenCode Bedrock API key..."
        # If the file is a symlink into the dotfiles repo, replace it with a
        # real copy first so the injected secret never lands in the repo.
        if [[ -L "$config_file" ]]; then
            local real
            real="$(cat "$config_file")"
            rm "$config_file"
            printf '%s' "$real" > "$config_file"
        fi
        if [[ "$OS" == "macos" ]]; then
            sed -i '' "s|\"apiKey\": \"\"|\"apiKey\": \"$OPENCODE_BEDROCK_API_KEY\"|" "$config_file"
        else
            sed -i "s|\"apiKey\": \"\"|\"apiKey\": \"$OPENCODE_BEDROCK_API_KEY\"|" "$config_file"
        fi
    else
        warn "OPENCODE_BEDROCK_API_KEY not set or config missing, skipping..."
    fi
}

setup_claude_secrets() {
    # Claude Code reads the Bedrock token from settings.json env. We keep the
    # token out of the repo (committed value is ""), reusing the same secret
    # as OpenCode (OPENCODE_BEDROCK_API_KEY).
    local config_file="$HOME/.claude/settings.json"
    if [[ -n "${OPENCODE_BEDROCK_API_KEY:-}" ]] && [[ -f "$config_file" ]]; then
        info "Configuring Claude Code Bedrock token..."
        # Break the symlink into the repo before injecting the secret.
        if [[ -L "$config_file" ]]; then
            local real
            real="$(cat "$config_file")"
            rm "$config_file"
            printf '%s' "$real" > "$config_file"
        fi
        if [[ "$OS" == "macos" ]]; then
            sed -i '' "s|\"AWS_BEARER_TOKEN_BEDROCK\": \"\"|\"AWS_BEARER_TOKEN_BEDROCK\": \"$OPENCODE_BEDROCK_API_KEY\"|" "$config_file"
        else
            sed -i "s|\"AWS_BEARER_TOKEN_BEDROCK\": \"\"|\"AWS_BEARER_TOKEN_BEDROCK\": \"$OPENCODE_BEDROCK_API_KEY\"|" "$config_file"
        fi
    else
        warn "OPENCODE_BEDROCK_API_KEY not set or Claude settings missing, skipping..."
    fi
}

setup_signing() {
    # Git commit signing uses the SSH key at ~/.ssh/github (see .gitconfig
    # and .ssh/config). The public key + allowed_signers are needed for
    # signing and local verification.
    local priv="$HOME/.ssh/github"
    local pub="$HOME/.ssh/github.pub"

    if [[ ! -f "$priv" ]]; then
        warn "SSH signing key $priv not found, skipping signing setup"
        warn "Add your GitHub SSH key to $priv, then re-run, or generate one with:"
        echo "  ssh-keygen -t ed25519 -C \"dreamorosi@gmail.com\" -f $priv"
        return
    fi

    # Derive the public key from the private key if it's missing
    if [[ ! -f "$pub" ]]; then
        info "Deriving $pub from private key..."
        ssh-keygen -y -f "$priv" > "$pub"
        chmod 644 "$pub"
    fi

    info "Commit signing configured (key: $pub)"
    warn "Remember to add this key to GitHub as a SIGNING key for the Verified badge:"
    echo "  https://github.com/settings/ssh/new (Key type: Signing Key)"
}

setup_ssh_include() {
    # Compose ~/.ssh/config from fragments so the dotfile-managed hosts
    # (~/.ssh/config.d/*.conf, symlinked from this repo) coexist with
    # machine-managed configs (e.g. Amazon WSSH writes into ~/.ssh/config).
    local ssh_config="$HOME/.ssh/config"
    local include_line="Include config.d/*.conf"

    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"

    # ssh rejects group-writable config files, which is how git checks them
    # out under a umask of 002 (the Amazon Linux default).
    local fragment
    for fragment in "$HOME"/.ssh/config.d/*.conf; do
        [[ -f "$fragment" ]] && chmod go-w "$fragment"
    done

    if [[ ! -f "$ssh_config" ]]; then
        info "Creating $ssh_config with dotfiles Include..."
        printf '%s\n' "$include_line" > "$ssh_config"
        chmod 600 "$ssh_config"
        return
    fi

    if grep -qF "$include_line" "$ssh_config"; then
        info "ssh config Include already present, skipping..."
        return
    fi

    # Prepend the Include so dotfile hosts win first-match resolution.
    info "Injecting Include line at top of $ssh_config..."
    local tmp
    tmp="$(mktemp)"
    printf '%s\n\n' "$include_line" > "$tmp"
    cat "$ssh_config" >> "$tmp"
    cat "$tmp" > "$ssh_config"
    rm -f "$tmp"
    chmod 600 "$ssh_config"
}

# =============================================================================
# Symlink Dotfiles
# =============================================================================

symlink_dotfiles() {
    info "Symlinking dotfiles..."
    
    local dotfiles_source
    dotfiles_source="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
    
    # Files/dirs to skip
    local -a deny_list=(
        "bootstrap.sh"
        "secrets.template"
        "secrets.env"
        "README.md"
        "LICENSE"
        "Brewfile"
        # Vendored terminfo source; compiled into ~/.terminfo by
        # setup_terminfo rather than symlinked into $HOME.
        "terminfo"
        ".git"
        ".gitignore"
        # ~/.ssh/config is composed via Include (see setup_ssh_include) so it
        # can coexist with machine-managed configs (e.g. Amazon WSSH). Never
        # symlink over it.
        ".ssh/config"
    )

    while IFS= read -r file; do
        local skip=false
        local relative_path="${file#"$dotfiles_source"/}"
        
        # Check deny list
        for item in "${deny_list[@]}"; do
            if [[ "$relative_path" == "$item" ]] || [[ "$relative_path" == "$item/"* ]]; then
                skip=true
                break
            fi
        done

        if [[ "$skip" == true ]]; then
            continue
        fi

        # OS-specific fragments: *.macos.conf only on macOS, *.linux.conf only
        # on Linux. Lets us scope hosts (e.g. home-network services) per OS.
        if [[ "$relative_path" == *.macos.conf && "$OS" != "macos" ]]; then
            continue
        fi
        if [[ "$relative_path" == *.linux.conf && "$OS" != "linux" ]]; then
            continue
        fi

        local target="$HOME/$relative_path"
        local target_dir="${target%/*}"

        # Create parent directory if needed
        if [[ ! -d "$target_dir" ]]; then
            mkdir -p "$target_dir"
        fi

        # Backup existing file if it's not a symlink
        if [[ -f "$target" ]] && [[ ! -L "$target" ]]; then
            warn "Backing up existing $target to ${target}.backup"
            mv "$target" "${target}.backup"
        fi

        info "Linking: $relative_path"
        ln -sf "$file" "$target"

    done < <(find "$dotfiles_source" -type f -not -path "*/.git/*")
}

# Remove links to files that have since been deleted from this repo. Links that
# point anywhere else are left alone.
prune_dangling_symlinks() {
    local dotfiles_source dir target_dir link
    dotfiles_source="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

    while IFS= read -r dir; do
        target_dir="$HOME${dir#"$dotfiles_source"}"
        [[ -d "$target_dir" ]] || continue
        while IFS= read -r link; do
            if [[ ! -e "$link" && "$(readlink "$link")" == "$dotfiles_source/"* ]]; then
                info "Removing dangling link: ${link#"$HOME"/}"
                rm "$link"
            fi
        done < <(find "$target_dir" -maxdepth 1 -type l)
    done < <(find "$dotfiles_source" -type d -not -path "*/.git" -not -path "*/.git/*")
}

# =============================================================================
# Main
# =============================================================================

main() {
    info "Starting dotfiles bootstrap..."
    
    detect_os
    detect_package_manager
    check_secrets

    # Install dependencies
    setup_base_packages
    setup_terminfo
    setup_zsh
    if [[ "$OS" == "macos" ]]; then
        # On macOS the Brewfile is the source of truth for brew-installable
        # tools (fnm, gh, neovim, ripgrep, finch, casks, fonts, ...).
        setup_brew_bundle
    else
        # Linux: install tools individually per package manager.
        setup_fnm
        setup_neovim
        setup_gh
        setup_container_runtime
        setup_create_cdk_app
    fi
    setup_opencode
    setup_herdr

    # Install the stable Rust toolchain (after brew bundle so macOS rustup
    # is present)
    setup_rust
    setup_tree_sitter

    # Symlink dotfiles
    symlink_dotfiles
    prune_dangling_symlinks

    # Setup secrets (run after symlinks so config files exist)
    setup_agent_timekeeper
    setup_opencode_secrets
    setup_claude_secrets

    # Setup commit signing (run after symlinks so .gitconfig is in place)
    setup_signing

    # Compose ~/.ssh/config from Include fragments (after symlinks so the
    # config.d/ fragments are in place)
    setup_ssh_include

    info "Bootstrap complete!"
    warn "Remember to:"
    echo "  1. Restart your shell or run: source ~/.zshrc"
    echo "  2. Run 'gh auth login' to authenticate GitHub CLI"
    echo "  3. Run 'fnm install --lts' to install Node.js"
    echo "  4. Open nvim and let lazy.nvim install plugins"
    
    if [[ "$OS" == "macos" ]]; then
        echo "  5. Start Finch VM: finch vm start"
    fi
}

main "$@"
