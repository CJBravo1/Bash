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

    #Flatpak Updates
    if command -v flatpak &> /dev/null; then
        echo "flatpak is installed, running updates..."
        flatpak upgrade -y
    fi
}

function wait_for_kernel_update_completion {
    # Ensure package manager/kernel install work is complete before reboot/poweroff
    while pgrep -x dnf >/dev/null || \
          pgrep -x apt >/dev/null || \
          pgrep -x apt-get >/dev/null || \
          pgrep -x dpkg >/dev/null || \
          pgrep -x rpm >/dev/null || \
          pgrep -x dracut >/dev/null || \
          pgrep -x mkinitcpio >/dev/null || \
          pgrep -x update-initramfs >/dev/null || \
          pgrep -f "grub2-mkconfig|update-grub|grub-mkconfig" >/dev/null; do
        echo "Kernel/package update still in progress. Waiting before reboot/poweroff..."
        sleep 5
    done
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

update_pihole() {
    echo -e "\e[32mUpdating Pi-hole\e[0m"
    pihole_container=$(docker ps --filter "ancestor=pihole/pihole" --format "{{.Names}}" 2>/dev/null | head -n1)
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
    if [ -n "$(docker ps --filter "ancestor=pihole/pihole" --format "{{.Names}}" 2>/dev/null)" ] || \
       command -v pihole &> /dev/null || type pihole &> /dev/null; then
        update_pihole
    fi
    update_portainer
    update_containers
    update_githubRepositories
    update_remoteHosts
}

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
            ;;
        --portainer)
            echo "Running Portainer update."
            update_portainer
            ;;
        --containers)
            echo "Running container updates."
            update_containers
            ;;
        *)
            echo "Unknown option: $option"
            ;;
    esac
done

if [[ -z "$1" ]]; then
    echo "No options specified. Running all functions."
    run_all_tasks
fi

if [ "$reboot" = true ]; then
    echo "Rebooting after updates and syncs."
    run_all_tasks
    wait_for_kernel_update_completion
    
    if command -v gnome-session-quit &> /dev/null; then
        gnome-session-quit --reboot
    else
        sudo reboot
    fi
fi

if [ "$poweroff" = true ]; then
    echo "Powering off after updates and syncs."
    run_all_tasks
    wait_for_kernel_update_completion
    if command -v gnome-session-quit &> /dev/null; then
        gnome-session-quit --power-off
    else
    sudo poweroff
fi
fi