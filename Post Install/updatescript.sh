#!/bin/bash
#Run Updates
poweroff=false
reboot=false
backupDirectory="$HOME/.Backup"

#Update System
function update_system {
        echo -e "\e[32mUpdating System\e[0m"

    if command -v dnf &> /dev/null; then
        echo "dnf is installed, running updates..."
        sudo dnf update -y
        sudo dnf autoremove -y
    elif command -v apt &> /dev/null; then
        sudo apt update
        sudo apt upgrade -y
        sudo apt autoremove -y
    fi

    # Wait for any kernel module compile (akmods/dkms) started by a kernel update
    wait_for_kernel_update_completion

    #Flatpak Updates
    if command -v flatpak &> /dev/null; then
        echo "flatpak is installed, running updates..."
        flatpak upgrade -y
    fi
}

# Names of processes that mean a package/kernel update is still running.
# On Fedora the kernel RPM's posttrans hook starts akmods with nohup in the
# background, so dnf exits while NVIDIA (or other) kernel modules are still
# being compiled for the new kernel. Rebooting then leaves the new kernel
# without its modules (no graphics driver after boot).
kernel_update_procs=(dnf dnf5 dnf-3 yum rpm apt apt-get dpkg unattended-upgr
                     akmods akmodsbuild dkms kernel-install dracut depmod
                     mkinitcpio update-initramf mkinitramfs)  # names cut to 15 chars, as pgrep -x sees them

function kernel_update_running {
    local proc
    for proc in "${kernel_update_procs[@]}"; do
        pgrep -x "$proc" > /dev/null && { echo "$proc"; return 0; }
    done
    pgrep -f "grub2-mkconfig|grub-mkconfig|update-grub" > /dev/null && { echo "grub-mkconfig"; return 0; }
    # akmods.service compiles modules at boot / on demand
    if command -v systemctl &> /dev/null; then
        local state
        state=$(systemctl is-active akmods.service 2> /dev/null)
        [ "$state" = "activating" ] && { echo "akmods.service"; return 0; }
    fi
    return 1
}

# Wait until no kernel compile / package update is running.
# Returns 1 if it is still running after the timeout (default 60 minutes).
function wait_for_kernel_update_completion {
    local timeout=${1:-3600} waited=0 busy
    # Give a just-forked background job (akmods from the kernel posttrans) a moment to start
    sleep 3
    while busy=$(kernel_update_running); do
        if [ "$waited" -ge "$timeout" ]; then
            echo -e "\e[31m$busy is still running after $((timeout / 60)) minutes.\e[0m"
            return 1
        fi
        if [ $((waited % 30)) -eq 0 ]; then
            echo -e "\e[33mKernel/package update still in progress ($busy). Waiting... ($((waited / 60))m elapsed)\e[0m"
        fi
        sleep 5
        waited=$((waited + 5))
    done
    [ "$waited" -gt 0 ] && echo -e "\e[32mKernel/package update finished.\e[0m"
    return 0
}

# True when the script was started over SSH (directly, or from wonder's update_remoteHosts)
function launched_over_ssh {
    [ -n "$SSH_CONNECTION" ] || [ -n "$SSH_CLIENT" ] || [ -n "$SSH_TTY" ]
}

# Reboot or power off once all updates and kernel module builds have finished.
# $1 = reboot | poweroff
function shutdown_system {
    local action=$1 gnome_flag
    [ "$action" = "reboot" ] && gnome_flag="--reboot" || gnome_flag="--power-off"

    echo "Checking for running kernel/package updates before $action..."
    if ! wait_for_kernel_update_completion; then
        echo -e "\e[31mNot running $action: a kernel/package update is still running. Run it by hand once it finishes.\e[0m"
        return 1
    fi

    # Only use the desktop's logout dialog from a local graphical session.
    # Over SSH there's no session bus/display, so go straight to sudo.
    if ! launched_over_ssh && { [ -n "$DISPLAY" ] || [ -n "$WAYLAND_DISPLAY" ]; } && \
       command -v gnome-session-quit &> /dev/null; then
        gnome-session-quit "$gnome_flag" && return 0
        echo "gnome-session-quit failed, falling back to sudo $action."
    elif launched_over_ssh; then
        echo "Launched over SSH, skipping the desktop $action dialog."
    fi
    sudo "$action"
}

function update_githubRepositories {
    #Update bash git repositories
    if [ -d "$HOME/Scripts/bash" ]; then
        echo -e "\e[32mUpdating bash git repository\e[0m"
        git -C "$HOME/Scripts/bash" pull

        #Copy updatescript.sh to home directory if it has changed
        repo_update_script="$HOME/Scripts/bash/Post Install/updatescript.sh"
        home_update_script="$HOME/updatescript.sh"
        if [ -f "$repo_update_script" ] && ! cmp -s "$repo_update_script" "$home_update_script"; then
            echo -e "\e[32mupdatescript.sh has changed, copying to home directory\e[0m"
            # Copy to a temp file and mv into place rather than overwriting in-place with cp.
            # This script may be $home_update_script itself while it's running; cp truncates
            # and rewrites the same inode, which corrupts bash's read of the still-running
            # script. mv swaps the directory entry to a new inode, leaving the running
            # process's already-open file descriptor pointing at the old (valid) content.
            tmp_update_script="$(mktemp "$HOME/.updatescript.sh.XXXXXX")"
            cp "$repo_update_script" "$tmp_update_script"
            chmod +x "$tmp_update_script"
            mv "$tmp_update_script" "$home_update_script"
        fi
    fi

    #Update PowerShell git repositories
    if [ -d "$HOME/Scripts/PSScripts" ]; then
        echo -e "\e[32mUpdating PSScripts git repository\e[0m"
        git -C "$HOME/Scripts/PSScripts" pull
    fi


}

function update_functions {
    # Add the contents of .bash_functions from the URL to .bash_functions if not already there
    bash_functions_file="$HOME/Scripts/bash/Post Install/.bash_functions"
    declare -A files=(
        ["$HOME/Scripts/bash/Post Install/.bash_functions"]="https://raw.githubusercontent.com/CJBravo1/Bash/refs/heads/master/Post%20Install/.bash_functions"
        ["$HOME/Scripts/bash/Post Install/.bash_aliases"]="https://raw.githubusercontent.com/CJBravo1/Bash/refs/heads/master/Post%20Install/.bash_aliases"
    )

    for file in "${!files[@]}"; do
        url="${files[$file]}"
        if ! grep -qF "$(curl -s "$url")" "$file"; then
            echo -e "\e[32mAdding contents from $url to $file\e[0m"
            curl -s "$url" >> "$file"
        else
            echo -e "\e[32mContents from $url already present in $file\e[0m"
        fi
    done
}

function update_remoteHosts {
    if [ "$(hostname)" != "wonder" ]; then
        return
    fi

    local hosts=(airwave soundwave)
    for host in "${hosts[@]}"; do
        echo -e "\e[32mRunning updatescript.sh on $host\e[0m"
        ssh "$host" '~/updatescript.sh'
    done
}

# True when docker is installed and its daemon is running (and reachable by this user)
function docker_running {
    command -v docker &> /dev/null || return 1
    if command -v systemctl &> /dev/null && systemctl list-unit-files docker.service &> /dev/null && \
       ! systemctl is-active --quiet docker.service; then
        return 1
    fi
    docker info &> /dev/null
}

update_pihole() {
    echo -e "\e[32mUpdating Pi-hole\e[0m"
    pihole_container=""
    docker_running && pihole_container=$(docker ps --filter "ancestor=pihole/pihole" --format "{{.Names}}" 2>/dev/null | head -n1)
    if [ -n "$pihole_container" ]; then
        echo "Pi-hole container '$pihole_container' is running, updating gravity..."
        docker exec "$pihole_container" pihole -g
    elif command -v pihole &> /dev/null || type pihole &> /dev/null; then
        echo "Pi-hole is installed, running update..."
        pihole -g
    else
        echo "Pi-hole is not installed or not running, skipping update."
    fi
}

update_portainer() {
    echo -e "\e[32mChecking for Portainer update\e[0m"
    if command -v docker &> /dev/null && ! docker_running; then
        echo "Docker service is not started, skipping Portainer update."
        return
    fi
    if ! command -v docker &> /dev/null || [ -z "$(docker ps -a --filter "name=^portainer$" --format "{{.Names}}" 2>/dev/null)" ]; then
        echo "Portainer is not installed, skipping update."
        return
    fi

    image=$(docker inspect portainer --format '{{.Config.Image}}')
    current_id=$(docker inspect portainer --format '{{.Image}}')
    docker pull "$image"
    new_id=$(docker image inspect "$image" --format '{{.Id}}')

    if [ "$current_id" = "$new_id" ]; then
        echo "Portainer is up to date."
        return
    fi

    echo "New Portainer image found, backing up data and recreating container..."
    mkdir -p "$backupDirectory"
    docker run --rm -v portainer_data:/data -v "$backupDirectory":/backup alpine \
        tar czf "/backup/portainer_data-$(date +%F).tar.gz" -C /data .
    docker stop portainer && docker rm portainer
    docker run -d -p 8000:8000 -p 9443:9443 --name portainer --restart=always \
        -v /var/run/docker.sock:/var/run/docker.sock -v portainer_data:/data "$image"
    docker image prune -f
    echo -e "\e[32mPortainer updated: ${current_id:7:12} -> ${new_id:7:12}\e[0m"
}

# Run docker compose for a project. Stacks created in Portainer keep their compose
# file inside the portainer_data volume (/data/compose/N), which isn't readable by
# a normal user on the host, so those run through a throwaway docker:cli container
# that mounts the volume at /data - the same path Portainer itself uses.
_compose() {
    local cfg=$1 proj=$2
    shift 2
    if [[ $cfg == /data/* ]]; then
        docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v portainer_data:/data \
            docker:cli compose -p "$proj" -f "$cfg" "$@"
    else
        docker compose -p "$proj" -f "$cfg" "$@"
    fi
}

update_containers() {
    echo -e "\e[32mChecking for container updates\e[0m"
    if ! command -v docker &> /dev/null; then
        echo "Docker is not installed, skipping container updates."
        return
    fi
    if ! docker_running; then
        echo "Docker service is not started, skipping container updates."
        return
    fi

    # Portainer installed -> update its stacks; host docker compose -> update the
    # other compose projects. Neither -> leave every container and image alone.
    local have_portainer=false have_compose=false
    [ -n "$(docker ps -a --filter "name=^portainer$" --format '{{.Names}}' 2>/dev/null)" ] && have_portainer=true
    docker compose version &> /dev/null && have_compose=true
    if ! $have_portainer && ! $have_compose; then
        echo "Neither Portainer nor docker compose is installed, skipping container updates."
        return
    fi
    $have_portainer && echo "Portainer found: updating Portainer stacks."
    $have_compose && echo "docker compose found: updating compose projects."

    local pvol="/var/lib/docker/volumes/portainer_data/_data"
    local -A cname=() cref=() ccur=() cproj=() ccfg=() csvc=()
    local -A newid=() built=()
    local -a skipped=() updated=()
    local id name ref cur proj cfg svc key

    # Pass 1: gather running containers and work out their compose files
    for id in $(docker ps -q); do
        IFS='|' read -r name ref cur proj cfg svc < <(docker inspect "$id" --format \
            '{{.Name}}|{{.Config.Image}}|{{.Image}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.project.config_files"}}|{{index .Config.Labels "com.docker.compose.service"}}')
        name=${name#/}
        [ "$name" = "portainer" ] && continue   # handled by update_portainer
        if [ -z "$proj" ]; then
            skipped+=("$name (not started with docker compose)")
            continue
        fi

        cfg=${cfg%%,*}
        cfg=${cfg/#$pvol//data}
        # Started from stdin ("-"): find its Portainer stack by container_name
        if { [ -z "$cfg" ] || [ "$cfg" = "-" ]; } && $have_portainer; then
            cfg=$(docker run --rm -v portainer_data:/data:ro alpine sh -c \
                "grep -lE '^[[:space:]]*container_name:[[:space:]]*[\"'\'']?$name[\"'\'']?[[:space:]]*\$' /data/compose/*/docker-compose.yml 2>/dev/null")
            if [ "$(printf '%s\n' "$cfg" | grep -c .)" -ne 1 ]; then
                skipped+=("$name (compose file not found)")
                continue
            fi
        fi
        if [ -z "$cfg" ] || [ "$cfg" = "-" ]; then
            skipped+=("$name (compose file not found)")
            continue
        elif [[ $cfg == /data/* ]]; then
            if ! $have_portainer; then
                skipped+=("$name (Portainer stack, but Portainer isn't installed)")
                continue
            fi
            if ! docker run --rm -v portainer_data:/data:ro alpine test -f "$cfg"; then
                skipped+=("$name (missing $cfg)")
                continue
            fi
        elif ! $have_compose; then
            skipped+=("$name (compose project, but docker compose isn't installed)")
            continue
        elif [ ! -r "$cfg" ]; then
            skipped+=("$name (missing $cfg)")
            continue
        fi

        cname[$id]=$name; cref[$id]=$ref; ccur[$id]=$cur
        cproj[$id]=$proj; ccfg[$id]=$cfg; csvc[$id]=$svc
    done

    # Pass 2: pull each image once; locally built images get rebuilt instead
    for id in "${!cref[@]}"; do
        ref=${cref[$id]}
        [ -n "${newid[$ref]+x}" ] && continue
        if [[ $ref =~ ^(sha256:)?[0-9a-f]{12,64}$ ]]; then
            newid[$ref]=""
            continue
        fi
        echo "Pulling $ref..."
        if docker pull -q "$ref" > /dev/null 2>&1; then
            newid[$ref]=$(docker image inspect "$ref" --format '{{.Id}}')
        else
            key="${cproj[$id]}|${ccfg[$id]}"
            if [ -z "${built[$key]+x}" ]; then
                echo "No registry image for $ref, rebuilding ${cproj[$id]}..."
                _compose "${ccfg[$id]}" "${cproj[$id]}" build --pull -q
                built[$key]=1
            fi
            newid[$ref]=$(docker image inspect "$ref" --format '{{.Id}}' 2>/dev/null)
        fi
    done

    # Pass 3: recreate only the containers whose image changed, per project
    local -A todo=()
    for id in "${!cref[@]}"; do
        ref=${cref[$id]}
        if [ -n "${newid[$ref]}" ] && [ "${newid[$ref]}" != "${ccur[$id]}" ]; then
            key="${cproj[$id]}|${ccfg[$id]}"
            todo[$key]+="${csvc[$id]} "
            updated+=("${cname[$id]}: ${ccur[$id]:7:12} -> ${newid[$ref]:7:12}")
        fi
    done

    if [ ${#todo[@]} -gt 0 ]; then
        docker pull -q docker:cli > /dev/null 2>&1
        for key in "${!todo[@]}"; do
            proj=${key%%|*}
            cfg=${key#*|}
            echo -e "\e[32mRecreating $proj: ${todo[$key]}\e[0m"
            # shellcheck disable=SC2086
            _compose "$cfg" "$proj" up -d --no-deps ${todo[$key]}
        done
        docker image prune -f > /dev/null
    fi

    if [ ${#updated[@]} -gt 0 ]; then
        echo -e "\e[32mUpdated containers:\e[0m"
        printf '  %s\n' "${updated[@]}"
    else
        echo "All containers are up to date."
    fi
    if [ ${#skipped[@]} -gt 0 ]; then
        echo -e "\e[33mSkipped (update these by hand):\e[0m"
        printf '  %s\n' "${skipped[@]}"
    fi
}

# If no options are specified, run all functions

function run_all_tasks {
    update_system
    if { docker_running && [ -n "$(docker ps --filter "ancestor=pihole/pihole" --format "{{.Names}}" 2>/dev/null)" ]; } || \
       command -v pihole &> /dev/null || type pihole &> /dev/null; then
        update_pihole
    fi
    update_portainer
    update_containers
    update_githubRepositories
    update_remoteHosts
}

task_selected=false
for option in "$@"; do
    case $option in
        --poweroff)
            echo "System will power off after updates and syncs."
            poweroff=true
            ;;
        --reboot)
            echo "System will reboot after updates and syncs."
            reboot=true
            ;;
        --update)
            echo "Running system update."
            update_system
            task_selected=true
            ;;
        --portainer)
            echo "Running Portainer update."
            update_portainer
            task_selected=true
            ;;
        --containers)
            echo "Running container updates."
            update_containers
            task_selected=true
            ;;
        *)
            echo "Unknown option: $option"
            ;;
    esac
done

# Run every task when no task option was given (no options at all, or only
# --reboot/--poweroff). Runs once even if both --reboot and --poweroff are set.
if [ "$task_selected" = false ]; then
    [ -z "$1" ] && echo "No options specified. Running all functions."
    run_all_tasks
fi

if [ "$reboot" = true ]; then
    [ "$poweroff" = true ] && echo "Both --reboot and --poweroff given; rebooting."
    echo "Rebooting after updates and syncs."
    shutdown_system reboot
elif [ "$poweroff" = true ]; then
    echo "Powering off after updates and syncs."
    shutdown_system poweroff
fi
