
mkdir -p "$HOME/.local/bin"

cat > "$HOME/.local/bin/os-manager" <<'SCRIPT'
#!/bin/bash

set -u

BASE="$HOME/os-manager"
SYSTEMS="$BASE/systems"
STATE="$BASE/state"
PROOT="$HOME/.local/bin/proot"

G='\033[0;32m'
B='\033[0;34m'
Y='\033[1;33m'
R='\033[0;31m'
N='\033[0m'

ok(){ echo -e "${G}[OK]${N} $*"; }
info(){ echo -e "${B}[INFO]${N} $*"; }
warn(){ echo -e "${Y}[WARN]${N} $*"; }
err(){ echo -e "${R}[ERROR]${N} $*"; }

mkdir -p "$SYSTEMS" "$STATE"

root_for() {
    case "$1" in
        ubuntu) echo "$HOME/ubuntu24" ;;
        debian) echo "$SYSTEMS/debian" ;;
        alpine) echo "$SYSTEMS/alpine" ;;
        *) return 1 ;;
    esac
}

valid_os() {
    case "$1" in ubuntu|debian|alpine) return 0 ;; *) return 1 ;; esac
}

installed() {
    local root
    root="$(root_for "$1")"
    [ -x "$root/bin/sh" ] || [ -x "$root/usr/bin/bash" ]
}

proot_exec() {
    local os="$1"
    shift
    local root
    root="$(root_for "$os")"

    "$PROOT" -0 -r "$root" \
        -b /dev -b /proc -b /tmp \
        -b /etc/resolv.conf:/etc/resolv.conf \
        -w /root "$@"
}

setup_guest() {
    local os="$1"
    local root
    root="$(root_for "$os")"

    mkdir -p "$root/root/.local/bin" "$root/root/logs" \
             "$root/root/.osmanager"

    cat > "$root/root/.local/bin/resources" <<'EOF'
#!/bin/sh
echo "========== CPU =========="
nproc
echo
echo "========== MEMORY =========="
free -h 2>/dev/null || cat /proc/meminfo | head
echo
echo "========== DISK =========="
df -h /
echo
echo "========== CGROUP =========="
cat /proc/self/cgroup 2>/dev/null
for f in /sys/fs/cgroup/cpu.max \
         /sys/fs/cgroup/memory.max \
         /sys/fs/cgroup/memory.current \
         /sys/fs/cgroup/pids.max; do
    [ -r "$f" ] && echo "$f: $(cat "$f")"
done
echo
echo "========== LIMITS =========="
ulimit -a
EOF

    cat > "$root/root/.local/bin/run-bg" <<'EOF'
#!/bin/sh
if [ "$#" -eq 0 ]; then
    echo "Usage: run-bg command [arguments...]"
    exit 1
fi

mkdir -p /root/logs /root/.osmanager
NAME="$(basename "$1")"
LOG="/root/logs/${NAME}-$(date +%Y%m%d-%H%M%S).log"

nohup "$@" </dev/null >>"$LOG" 2>&1 &
PID=$!

echo "$PID" >> /root/.osmanager/pids
echo "Started: $*"
echo "PID: $PID"
echo "Log: $LOG"
EOF

    chmod +x "$root/root/.local/bin/"*
    mkdir -p "$root/root"

    if [ ! -f "$root/root/.bashrc" ]; then
        touch "$root/root/.bashrc"
    fi

    if ! grep -q OS_MANAGER_SETTINGS "$root/root/.bashrc"; then
        cat >> "$root/root/.bashrc" <<'EOF'

# OS_MANAGER_SETTINGS
shopt -u huponexit 2>/dev/null || true
export PATH="/root/.local/bin:$PATH"
EOF
    fi

    if [ ! -f "$root/root/.profile" ]; then
        touch "$root/root/.profile"
    fi

    if ! grep -q OS_MANAGER_SETTINGS "$root/root/.profile"; then
        cat >> "$root/root/.profile" <<'EOF'

# OS_MANAGER_SETTINGS
[ -f /root/.bashrc ] && . /root/.bashrc
EOF
    fi
}

install_ubuntu() {
    local root="$HOME/ubuntu24"
    mkdir -p "$root"

    if installed ubuntu; then
        ok "Existing Ubuntu rootfs detected. Preserving it."
        return 0
    fi

    err "Ubuntu rootfs not found. Use your existing Ubuntu installer first."
    return 1
}

install_debian() {
    local root="$SYSTEMS/debian"
    local index="https://images.linuxcontainers.org/images/debian/trixie/amd64/default"

    if installed debian; then
        warn "Debian is already installed."
        return 0
    fi

    info "Finding latest Debian rootfs..."
    local listing stamp url tmp
    listing="$(curl -fsSL "$index/")" || {
        err "Could not read Debian image directory."
        return 1
    }

    stamp="$(printf '%s' "$listing" |
        grep -oE '[0-9]{8}_[0-9]{4}/' |
        sort -V | tail -1 | tr -d '/')"

    [ -n "$stamp" ] || {
        err "Debian image version not found."
        return 1
    }

    url="$index/$stamp/rootfs.tar.xz"
    tmp="$BASE/debian-rootfs.tar.xz"

    info "Downloading Debian 13..."
    curl -fL "$url" -o "$tmp" || {
        err "Debian download failed."
        return 1
    }

    mkdir -p "$root"
    tar -xJf "$tmp" -C "$root" || {
        err "Debian extraction failed."
        return 1
    }

    rm -f "$tmp"
    ok "Debian installed."
}

install_alpine() {
    local root="$SYSTEMS/alpine"
    local index="https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/x86_64"

    if installed alpine; then
        warn "Alpine is already installed."
        return 0
    fi

    info "Finding latest Alpine rootfs..."
    local listing file tmp
    listing="$(curl -fsSL "$index/")" || {
        err "Could not read Alpine directory."
        return 1
    }

    file="$(printf '%s' "$listing" |
        grep -oE 'alpine-minirootfs-[0-9.]+-x86_64.tar.gz' |
        sort -V | tail -1)"

    [ -n "$file" ] || {
        err "Alpine image not found."
        return 1
    }

    tmp="$BASE/alpine-rootfs.tar.gz"

    info "Downloading $file..."
    curl -fL "$index/$file" -o "$tmp" || {
        err "Alpine download failed."
        return 1
    }

    mkdir -p "$root"
    tar -xzf "$tmp" -C "$root" || {
        err "Alpine extraction failed."
        return 1
    }

    rm -f "$tmp"
    ok "Alpine installed."
}

install_os() {
    local os="$1"

    case "$os" in
        ubuntu) install_ubuntu || return 1 ;;
        debian) install_debian || return 1 ;;
        alpine) install_alpine || return 1 ;;
    esac

    setup_guest "$os"
    configure_packages "$os"
}

configure_packages() {
    local os="$1"

    info "Updating packages in $os..."

    case "$os" in
        ubuntu|debian)
            proot_exec "$os" /usr/bin/env -i \
                HOME=/root PATH=/usr/sbin:/usr/bin:/sbin:/bin \
                /bin/bash -c '
                    apt-get update &&
                    apt-get install -y ca-certificates curl wget nano procps
                '
            ;;
        alpine)
            proot_exec "$os" /usr/bin/env -i \
                HOME=/root PATH=/usr/sbin:/usr/bin:/sbin:/bin \
                /bin/sh -c '
                    apk update &&
                    apk add ca-certificates curl wget nano bash procps coreutils
                '
            ;;
    esac
}

enter_os() {
    local os="$1"
    installed "$os" || {
        err "$os is not installed."
        return
    }

    proot_exec "$os" /usr/bin/env -i \
        HOME=/root USER=root LOGNAME=root \
        TERM="${TERM:-xterm-256color}" \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        LANG=C.UTF-8 /bin/bash --login
}

start_os() {
    local os="$1"
    local root pidfile
    root="$(root_for "$os")"
    pidfile="$STATE/$os.pid"

    installed "$os" || {
        err "$os is not installed."
        return
    }

    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        warn "$os is already running."
        return
    fi

    info "Starting $os background environment..."

    nohup "$PROOT" -0 -r "$root" \
        -b /dev -b /proc -b /tmp \
        -b /etc/resolv.conf:/etc/resolv.conf \
        /bin/sh -c 'while :; do sleep 3600; done' \
        </dev/null >> "$BASE/$os-start.log" 2>&1 &

    echo $! > "$pidfile"
    sleep 1

    if kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "$os background environment started."
    else
        err "Could not start $os."
        rm -f "$pidfile"
    fi
}

stop_os() {
    local os="$1"
    local root pidfile
    root="$(root_for "$os")"
    pidfile="$STATE/$os.pid"

    if [ -f "$root/root/.osmanager/pids" ]; then
        info "Stopping registered background applications..."
        while read -r pid; do
            [[ "$pid" =~ ^[0-9]+$ ]] && kill "$pid" 2>/dev/null || true
        done < "$root/root/.osmanager/pids"
        rm -f "$root/root/.osmanager/pids"
    fi

    if [ -f "$pidfile" ]; then
        local pid
        pid="$(cat "$pidfile")"
        if [[ "$pid" =~ ^[0-9]+$ ]]; then
            kill "$pid" 2>/dev/null || true
        fi
        rm -f "$pidfile"
    fi

    ok "$os stop signal sent."
    warn "Other manually launched processes may need to be stopped separately."
}

restart_os() {
    stop_os "$1"
    sleep 2
    start_os "$1"
}

remove_os() {
    local os="$1"
    local root
    root="$(root_for "$os")"

    installed "$os" || {
        err "$os is not installed."
        return
    }

    echo
    warn "This permanently deletes $os and its data."
    read -r -p "Type DELETE-$os to confirm: " confirm

    [ "$confirm" = "DELETE-$os" ] || {
        warn "Deletion cancelled."
        return
    }

    stop_os "$os"
    rm -rf -- "$root"
    rm -f "$STATE/$os.pid"
    ok "$os removed."
}

status_os() {
    local os="$1"
    local pidfile="$STATE/$os.pid"

    echo
    echo "===== $os ====="

    if installed "$os"; then
        ok "Installed"
    else
        warn "Not installed"
        return
    fi

    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        ok "Background environment running"
    else
        warn "Background environment stopped"
    fi
}

resources_os() {
    local os="$1"
    installed "$os" || {
        err "$os is not installed."
        return
    }

    proot_exec "$os" /usr/bin/env -i \
        HOME=/root PATH=/usr/bin:/bin \
        /bin/sh /root/.local/bin/resources
}

logs_os() {
    local os="$1"
    local root
    root="$(root_for "$os")"

    installed "$os" || return

    echo "Available logs:"
    ls -lt "$root/root/logs/" 2>/dev/null | head -15

    echo
    read -r -p "Log filename (Enter to cancel): " file
    [ -n "$file" ] || return

    case "$file" in
        */*|*..*) err "Invalid filename."; return ;;
    esac

    [ -f "$root/root/logs/$file" ] &&
        tail -n 100 "$root/root/logs/$file" ||
        err "Log not found."
}

os_menu() {
    local os="$1"

    while true; do
        clear
        echo "================================"
        echo "       ${os^^} MANAGEMENT"
        echo "================================"
        status_os "$os"
        echo
        echo "1) Install / Repair"
        echo "2) Enter OS"
        echo "3) Start"
        echo "4) Stop"
        echo "5) Restart"
        echo "6) Update packages"
        echo "7) Check resources"
        echo "8) View application logs"
        echo "9) Remove OS"
        echo "0) Back"
        echo

        read -r -p "Select: " c

        case "$c" in
            1) install_os "$os" ;;
            2) enter_os "$os" ;;
            3) start_os "$os" ;;
            4) stop_os "$os" ;;
            5) restart_os "$os" ;;
            6) configure_packages "$os" ;;
            7) resources_os "$os" ;;
            8) logs_os "$os" ;;
            9) remove_os "$os" ;;
            0) return ;;
            *) warn "Invalid option." ;;
        esac

        echo
        read -r -p "Press Enter to continue..."
    done
}

if [ ! -x "$PROOT" ]; then
    err "PRoot not found at $PROOT."
    exit 1
fi

while true; do
    clear
    echo -e "${B}"
    echo "========================================"
    echo "          MULTI-OS MANAGER"
    echo "========================================"
    echo -e "${N}"
    echo "1) Ubuntu 24.04.5"
    echo "2) Debian 13"
    echo "3) Alpine Linux"
    echo "4) Status of all systems"
    echo "5) Exit"
    echo

    read -r -p "Select OS: " choice

    case "$choice" in
        1) os_menu ubuntu ;;
        2) os_menu debian ;;
        3) os_menu alpine ;;
        4)
            for os in ubuntu debian alpine; do status_os "$os"; done
            echo
            read -r -p "Press Enter..."
            ;;
        5) exit 0 ;;
        *) warn "Invalid option"; sleep 1 ;;
    esac
done
SCRIPT

chmod +x "$HOME/.local/bin/os-manager"

"$HOME/.local/bin/os-manager"
