#!/bin/sh
# OPad 1-Tap Localhost Bootstrap (MIT License)
# Works inside iSH-AoK (Arch Linux ARM aarch64), Arch Linux RISC-V / x86 guests,
# Kernarium (Linux 6.18 UML), UTM (QEMU guests) and Andarium (Termux).
# Installs & starts OpenSSH on the target localhost port, fetches OPad's Ed25519 public key into
# ~/.ssh/authorized_keys (0700/0600), and pairs 127.0.0.1:<port> back to OPad with zero forms.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/0xkaitou/opad/main/scripts/local-linux-init.sh | sh -s -- <target>:<pairing-port> <6-digit-code> [ssh-port]
set -eu

if [ "$#" -lt 2 ]; then
  echo "usage: local-linux-init.sh <target>:<pairing-port> <6-digit-code> [ssh-port]" >&2
  exit 2
fi

TARGET="$1"
CODE="$2"
DEFAULT_PORT="2222"
if [ -n "${PREFIX:-}" ] && [ -x "${PREFIX}/bin/pkg" ]; then
  DEFAULT_PORT="8022"
fi
SSH_PORT="${3:-$DEFAULT_PORT}"

case "$CODE" in
  [0-9][0-9][0-9][0-9][0-9][0-9]) ;;
  *) echo "error: pairing code must be 6 digits" >&2; exit 2 ;;
esac

case "$SSH_PORT" in
  *[!0-9]*|"") echo "error: ssh port must be a number (1-65535)" >&2; exit 2 ;;
esac
if [ "$SSH_PORT" -lt 1 ] || [ "$SSH_PORT" -gt 65535 ]; then
  echo "error: ssh port must be between 1 and 65535" >&2
  exit 2
fi

TARGET="${TARGET#http://}"
TARGET="${TARGET#https://}"
TARGET="${TARGET%/}"

SUDO=""
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
fi

# 0. iSH-AoK ships native aarch64 builds under /AOK/native. Prefer them so ssh, scp, tar, gzip,
#    grep, sed, awk, find and zsh skip the non-JIT aarch64 interpreter on iPadOS.
if [ -d /AOK/native ]; then
  PATH="/AOK/native:${PATH}"
  export PATH
  AOK_PROFILE="${HOME}/.profile"
  if ! grep -q "OPad iSH-AoK native PATH" "$AOK_PROFILE" 2>/dev/null; then
    printf '\n# OPad iSH-AoK native PATH\n[ -d /AOK/native ] && PATH="/AOK/native:$PATH"\nexport PATH\n' \
      >> "$AOK_PROFILE" 2>/dev/null || true
  fi
fi

# 1. Ensure openssh-server & curl are installed for the detected distro (Arch pacman first).
if ! command -v sshd >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  if command -v pacman >/dev/null 2>&1; then
    echo "Installing openssh & curl via Arch pacman..."
    if [ ! -s /etc/pacman.d/gnupg/trustdb.gpg ]; then
      echo "Initializing Arch keyring (pacman-key)..."
      $SUDO pacman-key --init >/dev/null 2>&1 || true
      # ALARM ships archlinuxarm; Arch RISC-V/x86 guests use archlinux (archlinuxriscv when present).
      for keyring in archlinuxriscv archlinuxarm archlinux; do
        if [ -f "/usr/share/pacman/keyrings/${keyring}.gpg" ]; then
          $SUDO pacman-key --populate "$keyring" >/dev/null 2>&1 || true
        fi
      done
    fi
    $SUDO pacman -Sy --noconfirm --needed openssh curl
  elif [ -n "${PREFIX:-}" ] && command -v pkg >/dev/null 2>&1; then
    echo "Installing openssh & curl via Termux pkg..."
    pkg install -y openssh curl
  elif command -v apk >/dev/null 2>&1; then
    echo "Installing openssh & curl via legacy Alpine apk..."
    $SUDO apk add --no-cache openssh curl
  elif command -v apt-get >/dev/null 2>&1; then
    echo "Installing openssh-server & curl via apt-get..."
    $SUDO apt-get update -qq
    $SUDO DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server curl
  else
    echo "Warning: unknown package manager — ensure openssh-server (sshd) and curl are installed." >&2
  fi
fi

# 2. Fetch OPad's ephemeral Ed25519 public key and install idempotently into ~/.ssh/authorized_keys.
PUBKEY_RAW="$(curl -fsS --connect-timeout 5 --max-time 10 "http://${TARGET}/pubkey?code=${CODE}")" || {
  echo "error: failed to reach OPad pairing server at http://${TARGET} (check 6-digit code & companion network)" >&2
  exit 1
}
PUBKEY="$(printf '%s' "$PUBKEY_RAW" | tr -d '\r' | head -n 1)"
case "$PUBKEY" in
  "ssh-ed25519 "*) ;;
  *) echo "error: unexpected public key from OPad" >&2; exit 1 ;;
esac

SSH_DIR="${HOME}/.ssh"
AUTH_KEYS="${SSH_DIR}/authorized_keys"
mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"
touch "$AUTH_KEYS"
chmod 600 "$AUTH_KEYS"
if ! grep -Fqx "$PUBKEY" "$AUTH_KEYS" 2>/dev/null; then
  printf '%s\n' "$PUBKEY" >> "$AUTH_KEYS"
fi
chmod 600 "$AUTH_KEYS"

# 3. Configure and start sshd directly on the target port (no systemctl, works on non-systemd guests).
SSHD_BIN=""
if command -v sshd >/dev/null 2>&1; then
  SSHD_BIN="$(command -v sshd)"
elif [ -x /usr/sbin/sshd ]; then
  SSHD_BIN="/usr/sbin/sshd"
elif [ -x /usr/local/sbin/sshd ]; then
  SSHD_BIN="/usr/local/sbin/sshd"
fi

if [ -n "${PREFIX:-}" ] && [ -x "${PREFIX}/bin/sshd" ]; then
  if ! pgrep -x sshd >/dev/null 2>&1; then
    "${PREFIX}/bin/sshd" -p "$SSH_PORT"
  fi
elif [ -n "$SSHD_BIN" ]; then
  $SUDO mkdir -p /run/sshd /var/run/sshd /etc/ssh
  if [ ! -f /etc/ssh/ssh_host_ed25519_key ] && command -v ssh-keygen >/dev/null 2>&1; then
    $SUDO ssh-keygen -A >/dev/null 2>&1 || true
  fi
  SSHD_CONF="/etc/ssh/sshd_config"
  if [ -w "$SSHD_CONF" ] || [ -n "$SUDO" ]; then
    if ! grep -Eq "^Port ${SSH_PORT}$" "$SSHD_CONF" 2>/dev/null; then
      printf '\n# OPad Local Linux\nPort %s\nPubkeyAuthentication yes\nPermitRootLogin prohibit-password\n' "$SSH_PORT" | $SUDO tee -a "$SSHD_CONF" >/dev/null
    fi
  fi
  if ! pgrep -x sshd >/dev/null 2>&1; then
    $SUDO "$SSHD_BIN" -p "$SSH_PORT" || true
  fi
fi

# 4. Send localhost pairing POST back to OPad (`127.0.0.1:<SSH_PORT>`).
USERNAME="${USER:-$(id -un)}"
json_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\r\n'
}
ESC_CODE="$(json_escape "$CODE")"
ESC_USER="$(json_escape "$USERNAME")"

PAYLOAD="{\"code\":\"${ESC_CODE}\",\"name\":\"Local Linux\",\"hostname\":\"127.0.0.1\",\"username\":\"${ESC_USER}\",\"port\":${SSH_PORT}}"
curl -fsS --connect-timeout 5 --max-time 10 \
  -X POST \
  -H "Content-Type: application/json" \
  --data "$PAYLOAD" \
  "http://${TARGET}/pair" >/dev/null || {
  echo "error: failed to post pairing confirmation to http://${TARGET}/pair" >&2
  exit 1
}

echo "✓ Paired Local Linux (${USERNAME}@127.0.0.1:${SSH_PORT}) — tap 'Accept & Connect' in OPad!"
echo "Tip: install coding agents inside Local Linux: pacman -Sy --noconfirm git nodejs npm && npm i -g @anthropic-ai/claude-code @openai/codex"
