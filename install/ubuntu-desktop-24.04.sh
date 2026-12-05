#!/bin/bash
set -e

# =============================================================================
# Ubuntu Desktop 24.04 Setup Script
# Christopher Kapic's dotfiles
#
# This script is idempotent and can be safely re-run.
# Run as your normal user (uses sudo for apt operations).
# =============================================================================

echo "============================================"
echo "  Ubuntu Desktop 24.04 Setup"
echo "  Christopher Kapic's dotfiles"
echo "============================================"
echo ""

# Read one SSH public key from the terminal into SSH_PUBLIC_KEY, re-prompting
# until it's valid. Private keys are rejected, and any extra pasted lines (e.g.
# the body of a multi-line private key) are discarded so they can't leak into
# later prompts. Pass "optional" to allow an empty answer.
#
# Post-quantum SSH: OpenSSH 10.5+ supports hybrid post-quantum login keys
# (ssh-mldsa44-ed25519 = ML-DSA-44 + Ed25519). Once detect_ssh_pq_support finds
# them supported, ONLY those keys are accepted. Older OpenSSH can't use them at
# all, so there classical keys are accepted until the machine is upgraded.
SSH_PQ_KEY_TYPE=ssh-mldsa44-ed25519
SSH_PQ_KEX="mlkem768x25519-sha256 sntrup761x25519-sha512 sntrup761x25519-sha512@openssh.com"
SSH_PQ_PUBKEY_REGEX='^ssh-mldsa44-ed25519 [A-Za-z0-9+/]+=*( .*)?$'
SSH_CLASSICAL_PUBKEY_REGEX='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+=*( .*)?$'
SSH_PQ_KEYS=false
SSH_PUBKEY_REGEX=$SSH_CLASSICAL_PUBKEY_REGEX
if [ "$(id -u)" -eq 0 ]; then SSH_SUDO=; else SSH_SUDO=sudo; fi

read_ssh_public_key() {
  while true; do
    if ! read -rp "> " SSH_PUBLIC_KEY && [ -z "$SSH_PUBLIC_KEY" ]; then
      echo "Error: No input received."
      exit 1
    fi
    while read -r -t 0.2 _; do :; done
    if [ -z "$SSH_PUBLIC_KEY" ]; then
      [ "$1" = "optional" ] && return 0
      echo "Error: No SSH key provided."
    elif [[ "$SSH_PUBLIC_KEY" == *"PRIVATE KEY"* || "$SSH_PUBLIC_KEY" == PuTTY-User-Key-File-* ]]; then
      echo "Error: That is a PRIVATE key - never paste it anywhere. Paste the .pub file instead (e.g. ~/.ssh/id_mldsa44_ed25519.pub)."
    elif [[ "$SSH_PUBLIC_KEY" =~ $SSH_PUBKEY_REGEX ]] && ssh-keygen -l -f /dev/stdin <<< "$SSH_PUBLIC_KEY" &> /dev/null; then
      return 0
    elif ! $SSH_PQ_KEYS && [[ "$SSH_PUBLIC_KEY" =~ $SSH_PQ_PUBKEY_REGEX ]]; then
      echo "Error: This machine's OpenSSH is older than 10.5 and can't use post-quantum keys yet."
      echo "Paste a classical key (e.g. ~/.ssh/id_ed25519.pub) for now, or upgrade OpenSSH first. Try again:"
    elif $SSH_PQ_KEYS && [[ "$SSH_PUBLIC_KEY" =~ $SSH_CLASSICAL_PUBKEY_REGEX ]]; then
      echo "Error: Only post-quantum ($SSH_PQ_KEY_TYPE) keys are accepted on this machine."
      echo "On your computer (needs OpenSSH 10.5+), run: ssh-keygen -t mldsa44-ed25519"
      echo "then paste the new .pub file. Try again:"
    else
      echo "Error: Not a valid SSH public key (expected e.g. '$SSH_PQ_KEY_TYPE AAAA... comment' or 'ssh-ed25519 AAAA... comment'). Try again:"
    fi
    SSH_PUBLIC_KEY=
  done
}

# Switch to post-quantum-only keys if this machine's OpenSSH supports them.
# Call after openssh is installed: the client and server come from the same
# OpenSSH build, so the client's key list reflects what sshd can verify.
detect_ssh_pq_support() {
  if ssh -Q key 2>/dev/null | grep -qxF "$SSH_PQ_KEY_TYPE"; then
    SSH_PQ_KEYS=true
    SSH_PUBKEY_REGEX=$SSH_PQ_PUBKEY_REGEX
    echo "OpenSSH supports post-quantum keys: only $SSH_PQ_KEY_TYPE keys will be accepted."
  else
    SSH_PQ_KEYS=false
    SSH_PUBKEY_REGEX=$SSH_CLASSICAL_PUBKEY_REGEX
    echo "Note: $(ssh -V 2>&1 | cut -d, -f1) predates post-quantum login keys (OpenSSH 10.5+),"
    echo "so classical keys are accepted. Key exchange is still post-quantum."
  fi
}

# True if authorized_keys file $1 holds a post-quantum key (key options before
# the type are allowed; comment lines are ignored).
has_pq_key() {
  $SSH_SUDO test -f "$1" &&
    $SSH_SUDO grep -vE '^[[:space:]]*#' "$1" | grep -qE "(^|[[:space:]])$SSH_PQ_KEY_TYPE "
}

# Print the non-root users that have authorized keys but no post-quantum one.
# Limiting sshd to post-quantum keys would lock them out.
users_without_pq_key() {
  local name home f has_keys
  getent passwd | while IFS=: read -r name _ _ _ _ home _; do
    [ "$name" = root ] && continue
    has_keys=false
    for f in "$home/.ssh/authorized_keys" "$home/.ssh/authorized_keys2"; do
      $SSH_SUDO test -f "$f" || continue
      if has_pq_key "$f"; then continue 2; fi
      if $SSH_SUDO grep -qvE '^[[:space:]]*(#|$)' "$f"; then has_keys=true; fi
    done
    if $has_keys; then echo "$name"; fi
  done
  return 0
}

# Write the sshd hardening drop-in and validate it (the caller restarts sshd).
# sshd uses the first value it sees and the sshd_config.d includes come first,
# so 00- wins over e.g. 50-cloud-init.conf (which enables password auth on
# cloud images). It sets:
#   - key-only login, no root login
#   - post-quantum key exchange only (whichever of SSH_PQ_KEX this OpenSSH
#     has; sntrup761 since 9.0, ML-KEM since 9.9), so no session can be
#     recorded now and decrypted by a future quantum computer
#   - post-quantum login keys only, once every user with keys has one
# If sshd rejects the result, the previous drop-in (if any) is restored and
# this returns 1.
SSHD_HARDENING=/etc/ssh/sshd_config.d/00-dotfiles-hardening.conf
apply_sshd_hardening() {
  local kex="" alg pq_keys_only=false no_pq_users previous=""
  for alg in $SSH_PQ_KEX; do
    if ssh -Q kex 2>/dev/null | grep -qxF "$alg"; then kex="${kex:+$kex,}$alg"; fi
  done
  if [ -z "$kex" ]; then
    echo "Warning: this OpenSSH has no post-quantum key exchange (needs 9.0+); leaving the default."
  fi
  if $SSH_PQ_KEYS; then
    no_pq_users=$(users_without_pq_key)
    if [ -z "$no_pq_users" ]; then
      pq_keys_only=true
    else
      echo "Warning: not limiting SSH to post-quantum keys yet. These users only have"
      echo "classical keys and would be locked out:"
      echo "$no_pq_users" | sed 's/^/  - /'
      echo "Re-run this script for each to add a $SSH_PQ_KEY_TYPE key, then it will be enforced."
    fi
  fi

  if $SSH_SUDO test -f "$SSHD_HARDENING"; then previous=$($SSH_SUDO cat "$SSHD_HARDENING"); fi
  {
    echo "# Managed by the dotfiles install scripts; re-run them to refresh."
    echo "PermitRootLogin no"
    echo "PasswordAuthentication no"
    echo "KbdInteractiveAuthentication no"
    if [ -n "$kex" ]; then echo "KexAlgorithms $kex"; fi
    if $pq_keys_only; then echo "PubkeyAcceptedAlgorithms $SSH_PQ_KEY_TYPE"; fi
  } | $SSH_SUDO tee "$SSHD_HARDENING" > /dev/null

  # sshd -t needs the privilege separation dir, which only exists once the
  # (socket-activated) service has started; create it so validation works.
  $SSH_SUDO install -d -m 0755 /run/sshd
  if ! $SSH_SUDO sshd -t; then
    if [ -n "$previous" ]; then
      printf '%s\n' "$previous" | $SSH_SUDO tee "$SSHD_HARDENING" > /dev/null
    else
      $SSH_SUDO rm -f "$SSHD_HARDENING"
    fi
    return 1
  fi
  echo "SSH hardened: key-only login, no root login${kex:+, post-quantum key exchange only}."
  if $pq_keys_only; then echo "SSH login limited to post-quantum ($SSH_PQ_KEY_TYPE) keys."; fi
  return 0
}

# --- Ensure the script is NOT run as root ---
if [ "$(id -u)" -eq 0 ]; then
  echo "Error: Do not run this script as root. Run as your normal user (sudo will be used where needed)."
  exit 1
fi

# =============================================================================
# Step 1: Install base packages
# =============================================================================
echo "--- Installing base packages ---"
sudo apt-get update -qq
sudo apt-get install -y git curl wget build-essential unzip stow zsh sccache

# =============================================================================
# Step 2: Clone dotfiles
# =============================================================================
if ! [ -d "$HOME/dotfiles" ]; then
  echo "Cloning dotfiles..."
  git clone --depth=1 https://github.com/christopher-kapic/dotfiles.git "$HOME/dotfiles"
else
  echo "dotfiles already cloned."
fi

cd "$HOME/dotfiles"

# =============================================================================
# Step 3: Interactive stow package picker
# =============================================================================
skip_dirs=(".git" "templates" "fonts" "bettermouse" "install")

packages=()
for d in */; do
  d="${d%/}"
  skip=false
  for s in "${skip_dirs[@]}"; do
    if [ "$d" = "$s" ]; then skip=true; break; fi
  done
  $skip || packages+=("$d")
done

# Selection state: all selected by default
selected=()
for i in "${!packages[@]}"; do selected+=("1"); done
cursor=0
total=${#packages[@]}

draw_menu() {
  if [ "$1" = "redraw" ]; then
    printf "\033[%dA" "$((total + 1))"
  fi
  printf "Select packages to stow (↑/k up, ↓/j down, space toggle, enter confirm):\r\n"
  for i in "${!packages[@]}"; do
    if [ "$i" -eq "$cursor" ]; then pointer=">"; else pointer=" "; fi
    if [ "${selected[$i]}" = "1" ]; then check="[x]"; else check="[ ]"; fi
    printf " %s %s %s\r\n" "$pointer" "$check" "${packages[$i]}"
  done
}

old_stty=$(stty -g)
stty raw -echo

draw_menu

while true; do
  char=$(dd bs=1 count=1 2>/dev/null)
  case "$char" in
    $'\x1b')
      dd bs=1 count=1 2>/dev/null  # [
      arrow=$(dd bs=1 count=1 2>/dev/null)
      case "$arrow" in
        A) ((cursor > 0)) && ((cursor--)) || true ;;
        B) ((cursor < total - 1)) && ((cursor++)) || true ;;
      esac
      ;;
    k) ((cursor > 0)) && ((cursor--)) || true ;;
    j) ((cursor < total - 1)) && ((cursor++)) || true ;;
    " ")
      if [ "${selected[$cursor]}" = "1" ]; then
        selected[$cursor]="0"
      else
        selected[$cursor]="1"
      fi
      ;;
    $'\r') break ;;  # Enter (carriage return in raw mode)
  esac
  draw_menu "redraw"
done

stty "$old_stty"
echo ""

# Existing files that would block stow (anything at a package's target path
# that isn't already stow's own link into the dotfiles) are moved, after asking, into a
# timestamped folder under ~/.dotfiles-backup, keeping their relative paths.
STASH_DIR=
# Usage: stash_paths <home> <path relative to home>...
stash_paths() {
  local home=$1 rel
  shift
  STASH_DIR=${STASH_DIR:-$home/.dotfiles-backup/$(date +%Y%m%d-%H%M%S)}
  for rel in "$@"; do
    mkdir -p "$STASH_DIR/$(dirname "$rel")"
    mv "$home/$rel" "$STASH_DIR/$rel"
  done
  echo "Moved to $STASH_DIR"
}
# Usage: stash_conflicts <home> <package>. Returns 1 if the user declines, in
# which case the package must not be stowed.
stash_conflicts() {
  local home=$1 pkg=$2 src rel target answer
  local dir="$home/dotfiles/$pkg"
  local conflicts=()
  while IFS= read -r -d '' src; do
    rel=${src#"$dir"/}
    target="$home/$rel"
    [ -e "$target" ] || [ -L "$target" ] || continue
    # Stow only accepts its own (relative) links to the same file
    if [ "$(readlink -f "$target")" = "$(readlink -f "$src")" ] &&
       ! { [ -L "$target" ] && [[ "$(readlink "$target")" == /* ]]; }; then
      continue
    fi
    conflicts+=("$rel")
  done < <(find "$dir" \( -type f -o -type l \) -print0)
  [ ${#conflicts[@]} -eq 0 ] && return 0
  echo "These existing files conflict with the '$pkg' package:"
  printf '  ~/%s\n' "${conflicts[@]}"
  read -rp "Stash them in ~/.dotfiles-backup and stow '$pkg'? [Y/n] " answer
  if [[ "$answer" =~ ^[Nn] ]]; then
    echo "Skipping $pkg."
    return 1
  fi
  stash_paths "$home" "${conflicts[@]}"
}

# Copy the zshrc template to ~/.zshrc (a per-machine file, not stowed), first
# offering to stash an existing one that doesn't load the dotfiles zsh config.
# Usage: install_zshrc <home>
install_zshrc() {
  local home=$1 answer
  if [ -f "$home/.zshrc" ] && ! grep -q '\.config/zsh/\.zshrc' "$home/.zshrc"; then
    read -rp "~/.zshrc doesn't load the dotfiles zsh config. Stash it and use the template? [Y/n] " answer
    [[ "$answer" =~ ^[Nn] ]] || stash_paths "$home" .zshrc
  fi
  if [ -f "$home/.zshrc" ]; then
    echo "~/.zshrc already exists, skipping template copy"
  else
    echo "Copying zshrc template to ~/.zshrc (edit for machine-specific config)"
    cp "$home/dotfiles/templates/zshrc" "$home/.zshrc"
  fi
}

# Ensure ~/.local/bin exists as a real directory so stow symlinks individual scripts
mkdir -p "$HOME/.local/bin"

# Stow selected packages (--restow for idempotency)
stowed_zsh=false
for i in "${!packages[@]}"; do
  if [ "${selected[$i]}" = "1" ]; then
    stash_conflicts "$HOME" "${packages[$i]}" || continue
    echo "Stowing ${packages[$i]}..."
    stow --restow --target="$HOME" "${packages[$i]}"
    if [ "${packages[$i]}" = "zsh" ]; then stowed_zsh=true; fi
  fi
done

if $stowed_zsh; then
  install_zshrc "$HOME"
fi

# =============================================================================
# Step 4: Generate git user config
# =============================================================================
if ! [ -f "$HOME/.config/git/config.local" ]; then
  echo ""
  echo "--- Git User Setup ---"
  read -rp "Enter your full name for git: " GIT_NAME
  read -rp "Enter your email for git: " GIT_EMAIL
  mkdir -p "$HOME/.config/git"
  cat > "$HOME/.config/git/config.local" << EOF
[user]
	name = $GIT_NAME
	email = $GIT_EMAIL
EOF
  echo "Git user config written to ~/.config/git/config.local"
fi

# =============================================================================
# Step 5: Install starship prompt
# =============================================================================
if ! command -v starship &> /dev/null; then
  echo "Installing starship..."
  curl -sS https://starship.rs/install.sh | sh -s -- --yes
else
  echo "starship already installed."
fi

# =============================================================================
# Step 6: Install fonts
# =============================================================================
echo "--- Installing fonts ---"
mkdir -p "$HOME/.local/share/fonts"
cp "$HOME/dotfiles/fonts/.config/fonts/"* "$HOME/.local/share/fonts" 2>/dev/null || true
fc-cache -f "$HOME/.local/share/fonts" 2>/dev/null || true

# =============================================================================
# Step 7: Set zsh as default shell
# =============================================================================
# Check the passwd entry rather than $SHELL, which stays stale until re-login.
if [ "$(getent passwd "$USER" | cut -d: -f7)" != "$(command -v zsh)" ]; then
  echo "Setting zsh as default shell..."
  chsh -s "$(command -v zsh)"
else
  echo "zsh is already the default shell."
fi

# =============================================================================
# Step 8: Install fnm and Node.js
# =============================================================================
# fnm-update installs the latest release binary to ~/.local/bin/fnm; re-run it
# later to upgrade.
"$HOME/dotfiles/scripts/.local/bin/fnm-update"
export PATH="$HOME/.local/bin:$PATH"
eval "$(fnm env --shell bash)"

# fnm install is a no-op (with a warning) if the version is already installed
fnm install 26
fnm default 26
echo "Node.js installed: $(node --version)"

# =============================================================================
# Step 9: Install Rust
# =============================================================================
# Check ~/.cargo directly: it may not be on PATH in this non-interactive shell.
if ! [ -x "$HOME/.cargo/bin/rustc" ]; then
  echo "Installing Rust..."
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
else
  echo "Rust already installed: $("$HOME/.cargo/bin/rustc" --version)"
fi
source "$HOME/.cargo/env"

# =============================================================================
# Step 9: Install Neovim (latest from GitHub releases)
# =============================================================================
neovim_ok=
if command -v nvim &> /dev/null; then
  nvim_version=$(nvim --version 2>/dev/null | head -1 | sed -n 's/.*v\([0-9]*\)\.\([0-9]*\)\.\([0-9]*\).*/\1 \2 \3/p')
  read -r maj min pat <<< "$nvim_version"
  vnum=$((maj*10000 + min*100 + pat))
  if [ -n "$vnum" ] && [ "$vnum" -ge 1100 ]; then
    neovim_ok=1
    echo "Neovim already installed: $(nvim --version | head -1)"
  fi
fi
if [ -z "$neovim_ok" ]; then
  echo "Installing latest Neovim..."
  NVIM_LATEST=$(curl -s https://api.github.com/repos/neovim/neovim/releases/latest | grep '"tag_name"' | sed -E 's/.*"([^"]+)".*/\1/')
  NVIM_URL="https://github.com/neovim/neovim/releases/download/${NVIM_LATEST}/nvim-linux-x86_64.tar.gz"
  curl -Lo /tmp/nvim.tar.gz "$NVIM_URL"
  sudo tar -xzf /tmp/nvim.tar.gz -C /opt/
  rm -f /tmp/nvim.tar.gz
  sudo ln -sf /opt/nvim-linux-x86_64/bin/nvim /usr/local/bin/nvim
  echo "Neovim $(nvim --version | head -1) installed."
fi

# =============================================================================
# Step 10: Install LunaVim
# https://github.com/christopher-kapic/LunaVim
# The executable is still `lvim` and the config still lives in ~/.config/lvim.
# =============================================================================
LUNAVIM_INSTALLER_URL="https://raw.githubusercontent.com/christopher-kapic/LunaVim/master/scripts/install.sh"

if [ -d "$HOME/.local/share/lunavim/.git" ]; then
  echo "LunaVim already installed."
else
  # LunaVim's installer refuses to overwrite a LunarVim/CKLunarVim launcher
  # unless --force is given, so detect a prior install and migrate it.
  lunavim_args=()
  if [ -e "$HOME/.local/share/lunarvim" ] || [ -e "$HOME/.local/bin/lvim" ]; then
    echo "Existing LunarVim/CKLunarVim install detected - replacing the lvim launcher with LunaVim."
    echo "The old ~/.local/share/lunarvim directory is left on disk; remove it once you're happy."
    lunavim_args+=(--force)
  fi
  echo "Installing LunaVim..."
  curl -sL "$LUNAVIM_INSTALLER_URL" | bash -s -- "${lunavim_args[@]}"
fi

# =============================================================================
# Step 11: Optional packages
# =============================================================================
echo ""
echo "--- Optional packages ---"

opt_packages=("tmux" "ffmpeg" "gh" "htop" "jq" "lazygit" "opencode" "claude-code" "openssh-server" "netbird")

# Selection state: all deselected by default
opt_selected=()
for i in "${!opt_packages[@]}"; do opt_selected+=("0"); done
opt_cursor=0
opt_total=${#opt_packages[@]}

draw_opt_menu() {
  if [ "$1" = "redraw" ]; then
    printf "\033[%dA" "$((opt_total + 1))"
  fi
  printf "Select optional packages to install (↑/k up, ↓/j down, space toggle, enter confirm):\r\n"
  for i in "${!opt_packages[@]}"; do
    if [ "$i" -eq "$opt_cursor" ]; then pointer=">"; else pointer=" "; fi
    if [ "${opt_selected[$i]}" = "1" ]; then check="[x]"; else check="[ ]"; fi
    printf " %s %s %s\r\n" "$pointer" "$check" "${opt_packages[$i]}"
  done
}

old_stty2=$(stty -g)
stty raw -echo

draw_opt_menu

while true; do
  char=$(dd bs=1 count=1 2>/dev/null)
  case "$char" in
    $'\x1b')
      dd bs=1 count=1 2>/dev/null
      arrow=$(dd bs=1 count=1 2>/dev/null)
      case "$arrow" in
        A) ((opt_cursor > 0)) && ((opt_cursor--)) || true ;;
        B) ((opt_cursor < opt_total - 1)) && ((opt_cursor++)) || true ;;
      esac
      ;;
    k) ((opt_cursor > 0)) && ((opt_cursor--)) || true ;;
    j) ((opt_cursor < opt_total - 1)) && ((opt_cursor++)) || true ;;
    " ")
      if [ "${opt_selected[$opt_cursor]}" = "1" ]; then
        opt_selected[$opt_cursor]="0"
      else
        opt_selected[$opt_cursor]="1"
      fi
      ;;
    $'\r') break ;;
  esac
  draw_opt_menu "redraw"
done

stty "$old_stty2"
echo ""

# Install selected optional packages
apt_pkgs=()
install_gh=false
install_lazygit=false
install_openssh=false
install_netbird=false

for i in "${!opt_packages[@]}"; do
  if [ "${opt_selected[$i]}" = "1" ]; then
    case "${opt_packages[$i]}" in
      gh)          install_gh=true ;;
      lazygit)     install_lazygit=true ;;
      openssh-server) install_openssh=true ;;
      netbird)     install_netbird=true ;;
      opencode)
        if [ -x "$HOME/.opencode/bin/opencode" ] || command -v opencode &> /dev/null; then
          echo "OpenCode already installed."
        else
          echo "Installing OpenCode..."; curl -fsSL https://opencode.ai/install | bash
        fi
        ;;
      claude-code)
        if [ -x "$HOME/.local/bin/claude" ] || command -v claude &> /dev/null; then
          echo "Claude Code already installed."
        else
          echo "Installing Claude Code..."; curl -fsSL https://claude.ai/install.sh | bash
        fi
        ;;
      *)           apt_pkgs+=("${opt_packages[$i]}") ;;
    esac
  fi
done

if [ ${#apt_pkgs[@]} -gt 0 ]; then
  echo "Installing apt packages: ${apt_pkgs[*]}"
  sudo apt-get install -y "${apt_pkgs[@]}"
fi

if $install_gh; then
  if ! command -v gh &> /dev/null; then
    echo "Installing GitHub CLI..."
    sudo mkdir -p -m 755 /etc/apt/keyrings
    wget -qO- https://cli.github.com/packages/githubcli-archive-keyring.gpg | sudo tee /etc/apt/keyrings/githubcli-archive-keyring.gpg > /dev/null
    sudo chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | sudo tee /etc/apt/sources.list.d/github-cli.list > /dev/null
    sudo apt-get update -qq
    sudo apt-get install -y gh
  else
    echo "gh already installed."
  fi
fi

if $install_lazygit; then
  if ! command -v lazygit &> /dev/null; then
    echo "Installing lazygit..."
    LAZYGIT_VERSION=$(curl -s "https://api.github.com/repos/jesseduffield/lazygit/releases/latest" | grep -Po '"tag_name": "v\K[^"]*')
    curl -Lo /tmp/lazygit.tar.gz "https://github.com/jesseduffield/lazygit/releases/latest/download/lazygit_${LAZYGIT_VERSION}_Linux_x86_64.tar.gz"
    tar xf /tmp/lazygit.tar.gz -C /tmp lazygit
    sudo install /tmp/lazygit /usr/local/bin
    rm -f /tmp/lazygit /tmp/lazygit.tar.gz
  else
    echo "lazygit already installed."
  fi
fi

if $install_openssh; then
  echo "Setting up OpenSSH server..."
  sudo apt-get install -y openssh-server
  sudo systemctl enable --now ssh
  if sudo ufw status 2>/dev/null | grep -q "Status: active"; then
    sudo ufw allow OpenSSH
  fi

  detect_ssh_pq_support
  if $SSH_PQ_KEYS; then
    echo "Paste a post-quantum ($SSH_PQ_KEY_TYPE) SSH public key to authorize for '$USER' (one line), or press Enter to skip:"
  else
    echo "Paste an SSH public key to authorize for '$USER' (one line), or press Enter to skip:"
  fi
  read_ssh_public_key optional
  if [ -n "$SSH_PUBLIC_KEY" ]; then
    mkdir -p "$HOME/.ssh"
    touch "$HOME/.ssh/authorized_keys"
    if grep -qxF "$SSH_PUBLIC_KEY" "$HOME/.ssh/authorized_keys"; then
      echo "SSH public key already present."
    else
      echo "$SSH_PUBLIC_KEY" >> "$HOME/.ssh/authorized_keys"
      echo "SSH public key installed."
    fi
    chmod 700 "$HOME/.ssh"
    chmod 600 "$HOME/.ssh/authorized_keys"
  fi

  # Key-only, post-quantum SSH via a drop-in (see apply_sshd_hardening). Only
  # offered once a key is authorized, so password login can't lock you out; an
  # existing drop-in is refreshed so new protections apply on re-runs.
  if $SSH_SUDO test -f "$SSHD_HARDENING"; then
    HARDEN_SSH=y
  elif [ -s "$HOME/.ssh/authorized_keys" ]; then
    read -rp "Harden SSH (key-only login, no root login, post-quantum key exchange)? [Y/n] " HARDEN_SSH
  else
    HARDEN_SSH=n
  fi
  if ! [[ "$HARDEN_SSH" =~ ^[Nn] ]]; then
    if apply_sshd_hardening; then
      sudo systemctl try-restart ssh
    else
      echo "Warning: sshd rejected the hardening config; left SSH settings unchanged."
    fi
  fi
fi

if $install_netbird; then
  if ! command -v netbird &> /dev/null; then
    # The installer uses sudo itself and adds the tray UI on desktop systems
    echo "Installing NetBird..."
    curl -fsSL https://pkgs.netbird.io/install.sh | sh
  else
    echo "NetBird already installed."
  fi

  if sudo netbird status 2>/dev/null | grep -q "^Management: Connected"; then
    echo "NetBird already connected."
  else
    echo "Enter a NetBird setup key to connect now, or press Enter to skip (you can log in from the tray app instead):"
    read -rsp "> " NB_SETUP_KEY
    echo ""
    if [ -n "$NB_SETUP_KEY" ]; then
      read -rp "Management URL (press Enter for NetBird cloud): " NB_MANAGEMENT_URL
      nb_args=(up --setup-key "$NB_SETUP_KEY")
      [ -n "$NB_MANAGEMENT_URL" ] && nb_args+=(--management-url "$NB_MANAGEMENT_URL")
      sudo netbird "${nb_args[@]}"
    fi
  fi
fi

# =============================================================================
# Done!
# =============================================================================
echo ""
echo "============================================"
echo "  Setup complete!"
echo "============================================"
echo ""
echo "Summary:"
echo "  - Dotfiles stowed"
echo "  - Zsh: default shell (log out and back in if just changed)"
echo "  - Neovim: latest version installed"
echo "  - LunaVim: installed"
echo "  - Node.js: installed via fnm"
echo "  - Rust: installed via rustup"
echo "  - Fonts: MesloLGS NF installed"
