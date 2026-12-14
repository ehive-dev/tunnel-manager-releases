#!/usr/bin/env bash
# eHive Console Installer for tunnel-manager (aarch64)
#
# Main functions:
# - require_root: ensure we run as root
# - ensure_cmd: fail fast if required commands are missing
# - download_and_verify_ttyd: fetch ttyd.aarch64 + SHA256SUMS and verify
# - install_systemd_unit: write /etc/systemd/system/ehive-console.service
# - enable_service: daemon-reload + enable + start
# - main: orchestrates installation

set -euo pipefail

# BEGIN eHive APT index recovery
# Standalone installer. Only repair confirmed, damaged local APT indexes.
ehive_refresh_indexes() {
  command -v python3 >/dev/null || { echo "APT-Reparatur benötigt Python 3." >&2; return 1; }
  python3 -I -S - <<'PY_APT_INDEX' >&2
import fcntl, lzma, os, subprocess, sys, tempfile
from pathlib import Path

lists = Path("/var/lib/apt/lists")
def stop(message):
    sys.exit("APT-Reparatur abgebrochen: " + message)

def lock_lists():
    # APT uses POSIX record locks. Never delete or replace its lock file.
    fd = os.open(lists / "lock", os.O_RDWR | os.O_NOFOLLOW)
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        stop("Paketlisten sind gesperrt.")
    return os.fdopen(fd, "r+")

def corrupt(path):
    try:
        with lzma.open(path) as stream:
            while stream.read(256 * 1024):
                pass
    except (EOFError, lzma.LZMAError):
        return True
    return False

def repair():
    config = subprocess.check_output(["apt-config", "shell", "L", "Dir::State::lists/d"], text=True)
    if config.strip() not in ("L='%s/'" % lists, "L='%s'" % lists) or lists.resolve() != lists:
        stop("abweichendes APT-Verzeichnis.")
    with lock_lists():
        fs = os.statvfs(lists)
        if fs.f_flag & os.ST_RDONLY or fs.f_favail == 0:
            stop("Dateisystem schreibgeschützt oder keine freien Inodes.")
        if fs.f_bavail * fs.f_frsize < 64 * 1024**2:
            stop("weniger als 64 MiB frei.")
        dev = lists.stat().st_dev
        disk = Path("/sys/dev/block/%s:%s" % (os.major(dev), os.minor(dev))).resolve()
        errors = Path("/sys/fs/ext4") / disk.name / "errors_count"
        if errors.exists() and errors.read_text().strip() != "0":
            stop("ext4 meldet Dateisystemfehler.")
        bad = [p for p in lists.iterdir() if p.suffix in (".xz", ".lzma")
               and not p.is_symlink() and p.is_file() and corrupt(p)]
        if not bad:
            stop("keine defekte XZ/LZMA-Paketliste gefunden.")
        backup = Path(tempfile.mkdtemp(prefix="ehive-lists-", dir=lists.parent))
        print("Sichere defekte APT-Listen in", backup, flush=True)
        try:
            for p in bad:
                p.rename(backup / p.name)
        except OSError:
            for old in backup.iterdir():
                old.rename(lists / old.name)
            backup.rmdir()
            raise
    # Release the POSIX lock before APT downloads and verifies new indexes.
    try:
        subprocess.run(["apt-get", "--error-on=any", "update"], check=True, stdin=subprocess.DEVNULL)
    finally:
        with lock_lists():
            complete = True
            for old in backup.iterdir():
                new = lists / old.name
                if not os.path.lexists(new):
                    old.rename(new)
                    complete = False
                elif new.is_file() and not new.is_symlink() and not corrupt(new):
                    old.unlink()
                else:
                    complete = False
            if not any(backup.iterdir()):
                backup.rmdir()
    if not complete:
        stop("Paketlisten konnten nicht vollständig ersetzt werden.")
    print("APT-Paketlisten erfolgreich erneuert und geprüft.")

try:
    repair()
except (OSError, subprocess.CalledProcessError) as error:
    stop(str(error))
PY_APT_INDEX
}

ehive_index_retry=0
ehive_apt_get() {
  local error_log rc
  if [[ " $* " == *" install "* && " $* " != *" --no-remove "* ]]; then set -- --no-remove "$@"; fi
  error_log=$(mktemp /tmp/ehive-apt.XXXXXXXX) || return 1
  # Keep stdout separate and show stderr live, including any dpkg prompts.
  if { apt-get "$@" 2>&1 >&3 | tee "$error_log" >&2; } 3>&1; then
    rc=0
  else
    rc=$?
  fi
  if (( rc == 100 && ehive_index_retry == 0 )) &&
     grep -Eq '^E: lzma_read:.*\((9|10)\)' "$error_log" &&
     ! grep -Eiq 'I/O error|Input/output error|Read-only file system|No space left|Eingabe-/Ausgabefehler|Kein Speicherplatz|schreibgeschützt' "$error_log"; then
    ehive_index_retry=1
    rm -f -- "$error_log"
    echo "APT-Lesefehler. Prüfe komprimierte Paketlisten ..." >&2
    ehive_refresh_indexes || return "$rc"
    # The strict refresh already completed an update. Retry other operations once.
    if [[ " $* " == *" update "* ]]; then return 0; fi
    apt-get "$@"
  else
    rm -f -- "$error_log"
    return "$rc"
  fi
}
# END eHive APT index recovery


TTYD_VER="${TTYD_VER:-1.7.7}"
PORT="${PORT:-3004}"
BIND_IP="${BIND_IP:-127.0.0.1}"
MAX_CLIENTS="${MAX_CLIENTS:-1}"
CMD="${CMD:-/bin/login}"

BIN="/usr/local/bin/ttyd"
UNIT="/etc/systemd/system/ehive-console.service"

require_root() {
  [[ "${EUID:-$(id -u)}" -eq 0 ]] || { echo "ERROR: run as root" >&2; exit 1; }
}

ensure_cmd() {
  command -v "$1" >/dev/null 2>&1 || { echo "ERROR: missing command: $1" >&2; exit 1; }
}

download_and_verify_ttyd() {
  case "$(uname -m)" in
    aarch64|arm64) ;;
    *) echo "ERROR: only aarch64/arm64 supported (uname -m: $(uname -m))" >&2; exit 1 ;;
  esac

  ensure_cmd curl
  ensure_cmd sha256sum
  ensure_cmd install

  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "${tmp:-}"' RETURN

  curl -fsSL -o "${tmp}/ttyd.aarch64" \
    "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VER}/ttyd.aarch64"

  curl -fsSL -o "${tmp}/SHA256SUMS" \
    "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VER}/SHA256SUMS"

  ( cd "$tmp" && grep " ttyd.aarch64\$" SHA256SUMS | sha256sum -c - )

  install -m 0755 "${tmp}/ttyd.aarch64" "$BIN"
}

install_systemd_unit() {
  cat > "$UNIT" <<EOF
[Unit]
Description=eHive Browser Console (ttyd)
After=network.target

[Service]
Type=simple
User=root
ExecStart=${BIN} -p ${PORT} -i ${BIND_IP} -W -m ${MAX_CLIENTS} -O -t enableZmodem=true ${CMD}
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
}

enable_service() {
  ensure_cmd systemctl
  systemctl daemon-reload
  systemctl enable --now ehive-console.service
}

best_effort_lrzsz() {
  # optional: sz/rz für Filetransfer; darf failen (APT-Repo-Probleme)
  if command -v sz >/dev/null 2>&1; then
    return 0
  fi
  if command -v apt-get >/dev/null 2>&1; then
    ehive_apt_get install -y lrzsz >/dev/null || echo "Optionales Paket lrzsz nicht installiert." >&2
  fi
}

main() {
  require_root
  download_and_verify_ttyd
  best_effort_lrzsz
  install_systemd_unit
  enable_service
  echo "OK: eHive Console running at http://${BIND_IP}:${PORT}"
}

main "$@"
