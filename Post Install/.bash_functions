#Functions
wakeupdeepthought () {
	echo -e "\e[32m Deepthought....Arrise!\e[0m"
	sudo etherwake -i eth0 50:EB:F6:52:A7:10
	sleep 5
	ping -c 4 deepthought.lan
}

greetings () {
	echo "Welcome to $(hostname)" | toilet -f term -F border --gay
	uptime -p | lolcat
	fortune -s | lolcat
}

function updateSystem {
        echo -e "\e[32mUpdating System\e[0m"

    if command -v dnf &> /dev/null; then
        echo "dnf is installed, running updates..."
        sudo dnf update -y
    elif command -v apt $> /dev/null; then
        sudo apt update
        sudo apt upgrade -y
    fi

    #Flatpak Updates
    if command -v flatpak &> /dev/null; then
        echo "flatpak is installed, running updates..."
        flatpak upgrade -y
    fi

	#Config Backup
	
	# Check if Dropbox is running
	if ! pgrep -x "dropbox" > /dev/null; then
		echo -e "\e[31mDropbox is not running. Unable to backup config files.\e[0m"
		return 1
	fi

	backupDirectory="$HOME/Dropbox/Linux Config/$HOSTNAME"
	# Create backup directory if it does not exist
	if [ ! -d "$backupDirectory" ]; then
		echo "Backup directory does not exist. Creating it..."
		mkdir -p "$backupDirectory"
	fi
		mkdir -p "$backupDirectory/bashfiles"
		mkdir -p "$backupDirectory/sshConfig"
		echo -e "\e[32mBacking up Bash Config Files\e[0m"
		for file in "$HOME"/.bash*; do
			[ -e "$file" ] && cp -R "$file" "$backupDirectory/bashfiles"
		done
		echo -e "\e[32mBacking up SSH Config Files\e[0m"
		cp -R "$HOME/.ssh" "$backupDirectory/sshConfig"
		
}



###Daemon Reload###
daemonReload()
{
	sudo systemctl daemon-reload
}

###YouTube -> OneDrive###
# Download with yt-dlp, then upload to OneDrive with rclone.
#   yt-onedrive [--mp3] [-d <OneDrive folder>] <url> [url...]
# Video is remuxed to mp4 (no re-encoding) and goes to Videos/YouTube; --mp3 extracts audio to Music/YouTube.
yt-onedrive() {
	local red="\e[31m" green="\e[32m" nc="\e[0m"
	local format="mp4" dest="" missing=0 cmd remote tmpdir rc=0
	local -a urls=()

	while [ $# -gt 0 ]; do
		case "$1" in
			--mp3|-a) format="mp3" ;;
			--mp4)    format="mp4" ;;
			-d|--dest)
				[ -n "$2" ] || { echo -e "${red}-d needs a folder name.${nc}"; return 1; }
				dest="$2"; shift ;;
			-h|--help)
				echo "Usage: yt-onedrive [--mp3] [-d <OneDrive folder>] <url> [url...]"
				return 0 ;;
			-*) echo -e "${red}Unknown option: $1${nc}"; return 1 ;;
			*)  urls+=("$1") ;;
		esac
		shift
	done

	for cmd in yt-dlp rclone ffmpeg; do
		if ! command -v "$cmd" &> /dev/null; then
			echo -e "${red}$cmd is not installed.${nc}"
			missing=1
		fi
	done
	[ "$missing" -eq 0 ] || return 1

	remote=$(rclone listremotes --long 2> /dev/null | awk '$2 == "onedrive" { print $1; exit }')
	if [ -z "$remote" ]; then
		echo -e "${red}rclone is not configured with a OneDrive remote. Run: rclone config${nc}"
		return 1
	fi

	if [ ${#urls[@]} -eq 0 ]; then
		echo -e "${red}No URL given.${nc} Usage: yt-onedrive [--mp3] [-d <OneDrive folder>] <url> [url...]"
		return 1
	fi

	if [ -z "$dest" ]; then
		[ "$format" = "mp3" ] && dest="Music/YouTube" || dest="Videos/YouTube"
	fi

	# Not /tmp: it is in RAM with a ~3 GB per-user quota, too small for long videos.
	mkdir -p "$HOME/.yt-tmp" || return 1
	tmpdir=$(mktemp -d "$HOME/.yt-tmp/ytonedrive.XXXXXX") || return 1

	echo -e "${green}Downloading ${#urls[@]} item(s) as $format...${nc}"
	if [ "$format" = "mp3" ]; then
		yt-dlp -x --audio-format mp3 --audio-quality 0 --embed-metadata --embed-thumbnail \
			-o "$tmpdir/%(title)s.%(ext)s" "${urls[@]}" || rc=1
	else
		yt-dlp -f "bv*+ba/b" --remux-video mp4 --embed-metadata \
			-o "$tmpdir/%(title)s.%(ext)s" "${urls[@]}" || rc=1
	fi

	if ! compgen -G "$tmpdir/*.$format" > /dev/null; then
		echo -e "${red}Nothing was downloaded.${nc}"
		rm -rf "$tmpdir"
		return 1
	fi

	echo -e "${green}Uploading to ${remote}${dest}...${nc}"
	if rclone move "$tmpdir" "${remote}${dest}" --include "*.$format" --progress; then
		echo -e "${green}Done: uploaded to ${remote}${dest}${nc}"
	else
		echo -e "${red}rclone upload failed. Files left in $tmpdir${nc}"
		return 1
	fi
	rm -rf "$tmpdir"
	echo "Local copy deleted."
	[ "$rc" -eq 0 ] || echo -e "${red}yt-dlp reported errors for some URLs; check the output above.${nc}"
	return "$rc"
}
