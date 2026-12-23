######################################################
# Bash function to mount an encrypted LUKS container #
# (launch with bash_aliases)                         #
# Multiple mounted containers supported              #
#                                                    #
# Syntax for opening and closing LUKS containters:   #
#   cont-open <container-dir> <mount-dir>            #
#   cont-close <container-alias>                     #
#                                                    #
# Keyfile support in container dir:                  #
#   <container-name.keyfile>                         #
#   <container-name.key>                             #
######################################################

# v18 - Fix path expansion, keyfile reset, close-path discovery,
#       sudo ownership, fsck safety, multi-container state
# v17 - Allow relative paths
# v16 - Visual tidy up and welcome banner
# v15 - Corrected display on unmount errors
# v14 - Auto-fix ext4 filesystem errors on mount
# v13 - Minimum supported container size 100MB, more visual improvements
# v12 - Visual format improvements, color format changed


###########################
# ANSI colors             #
###########################
RED=$'\e[31m'
GREEN=$'\e[32m'
YELLOW=$'\e[33m'
BLUE=$'\e[34m'
CYAN=$'\e[36m'
MAGENTA=$'\e[35m'
# No Color (reset)
NC=$'\033[0m'

###########################
# Version                 #
###########################
VERS=v18

###########################
# Expand relative paths   #
###########################
# Sets: container_path, mount_path  (absolute, tilde-expanded)
expand_tilde() {
    local relative_path1="$1"
    local relative_path2="$2"

    # Determine the "real" user's home
    local real_home
    if [[ -n "$SUDO_UID" ]]; then
        real_home=$(getent passwd "$SUDO_UID" | cut -d: -f6)
    else
        real_home="$HOME"
    fi

    local home_dir username

    # Path 1 (container)
    case "$relative_path1" in
        "~"*)
            username="${relative_path1%%/*}"
            username="${username#\~}"
            if [[ -z "$username" ]]; then
                home_dir="$real_home"
            else
                home_dir=$(getent passwd "$username" | cut -d: -f6)
            fi
            if [[ "$relative_path1" == */* ]]; then
                container_path=$(printf '%s/%s' "$home_dir" "${relative_path1#*/}")
            else
                container_path="$home_dir"
            fi
            ;;
        *)
            container_path="$relative_path1"
            ;;
    esac

    # Path 2 (mount)
    case "$relative_path2" in
        "~"*)
            username="${relative_path2%%/*}"
            username="${username#\~}"
            if [[ -z "$username" ]]; then
                home_dir="$real_home"
            else
                home_dir=$(getent passwd "$username" | cut -d: -f6)
            fi
            if [[ "$relative_path2" == */* ]]; then
                mount_path=$(printf '%s/%s' "$home_dir" "${relative_path2#*/}")
            else
                mount_path="$home_dir"
            fi
            ;;
        *)
            mount_path="$relative_path2"
            ;;
    esac

    export container_path mount_path
}

###########################
# Resolve real user       #
###########################
# Prints the effective non-sudo user for chown purposes.
_real_user() {
    if [[ -n "$SUDO_USER" ]]; then
        printf '%s' "$SUDO_USER"
    elif [[ -n "$SUDO_UID" ]]; then
        getent passwd "$SUDO_UID" | cut -d: -f1
    else
        printf '%s' "$USER"
    fi
}

###########################
# Open container function #
###########################
cont_open() {
    # Expand relative paths from tilde
    expand_tilde "$1" "$2"

    # Positional parameters
    local CONT_PATH="$container_path"
    local MOUNT_PATH="$mount_path"

    local ext4_check_result
    local fstype
    local real_user

    # Reset per-invocation keyfile state
    local KEYFILE=""
    local KEYFILE_FLAG=0

    # Correct usage check
    if [[ -z "${CONT_PATH}" || -z "${MOUNT_PATH}" ]]; then
        echo -e "${YELLOW}Usage:${NC} cont-open ${CYAN}<container-dir> <mount-point>${NC}" >&2
        return 1
    else
        # Validate the container & mount paths
        if [[ ! -d "${CONT_PATH}" ]]; then
            echo -e "\n${RED}Error:${NC} ${CONT_PATH} is not a valid directory.\n" >&2
            return 1
        elif mountpoint -q "${MOUNT_PATH}" 2>/dev/null; then
            echo -e "\n${RED}Error:${NC} ${MOUNT_PATH} is already in use. Choose a different mount point.\n" >&2
            return 1
        elif [[ -d "${MOUNT_PATH}" ]] && [[ -n "$(ls -A "${MOUNT_PATH}" 2>/dev/null)" ]]; then
            echo -e "\n${YELLOW}Warning:${NC} ${MOUNT_PATH} exists and is not empty. Files may be obscured after mounting.\n" >&2
            read -p "Continue anyway? [y/n]: " -n 1 -r
            echo
            if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                return 1
            fi
        fi

        # Declare an array to store the paths of LUKS-encrypted files
        declare -a LUKS_FILES=()

        # Find all regular files in the directory and test if they are LUKS containers
        while IFS= read -r -d '' file; do
            if sudo cryptsetup isLuks "$file" 2>/dev/null; then
                LUKS_FILES+=("$file")
            fi
        done < <(find "${CONT_PATH}" -maxdepth 1 -type f -size +99M -print0 2>/dev/null)

        # Output the results
        if [[ ${#LUKS_FILES[@]} -eq "0" ]]; then
            echo -e "${BLUE}No LUKS-encrypted containers found in${NC} ${CONT_PATH}" >&2
            echo -e "${BLUE}Check if it exists, readable and greater than 99MB.${NC}" >&2
            return 1
        fi

        # Welcome banner
        echo -e "\n${CYAN}      â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€${NC}"
        echo -e "${CYAN}       << LUKS Image Mounter $VERS >>${NC}"
        echo -e "${CYAN}      â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€${NC}"
        echo -e "${CYAN}Quick mount/unmounter for LUKS images/containers.${NC}"
        echo -e "${CYAN}LUKS partitions are unsupported.${NC}"

        # Select container
        echo -e "\nâ”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€"
        echo -e "${YELLOW}Select the LUKS container to mount:${NC}"
        echo -e "â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€"

        local CONT_TARGET
        local PS3=$'\nOption: '
        select CONT_TARGET in "${LUKS_FILES[@]}" "Exit"; do
            echo -e "â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€"
            if [[ "$CONT_TARGET" == "Exit" ]]; then
                echo -e "${BLUE}No LUKS container selected. Script will exit here.${NC}\n"
                return 1
            elif [[ -n "$CONT_TARGET" ]]; then
                echo -e "\n${CYAN}$CONT_TARGET${NC} container selected\n"
                break
            else
                echo "Invalid selection. Choose a number from the list."
            fi
        done
    fi

    # Keyfile support
    echo -e "> ${BLUE}Searching for container keyfile...ðŸ”Ž${NC}"

    local keyfile1 keyfile2 key_location

    keyfile1="${CONT_TARGET%.*}.key"
    keyfile2="${CONT_TARGET%.*}.keyfile"
    key_location=""

    if [[ -f "$keyfile1" ]]; then
        echo -e "> ${CYAN}${keyfile1}${NC} found."
        echo -e "> Proceeding with keyfile support...\n"
        KEYFILE="$keyfile1"
        KEYFILE_FLAG=1
    elif [[ -f "$keyfile2" ]]; then
        echo -e "> ${CYAN}${keyfile2}${NC} found."
        echo -e "> Proceeding with keyfile support...\n"
        KEYFILE="$keyfile2"
        KEYFILE_FLAG=1
    else
        echo -e "> ${MAGENTA}Associated keyfile not found in container folder.${NC}\n"
        echo -e "Specify full path to keyfile (eg. /home/user/luks.keyfile)"
        read -rp "or leave empty to skip: " key_location
        if [[ -n "$key_location" && -f "$key_location" ]]; then
            echo -e "\n> ${CYAN}${key_location}${NC} found. Proceeding with keyfile...\n"
            KEYFILE="$key_location"
            KEYFILE_FLAG=1
        else
            echo -e "\n> Keyfile not found.\n> Proceeding with password support...\n"
        fi
    fi

    # Set container alias
    echo -e "â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€"
    echo -e "${YELLOW}Create an alias to identify LUKS container.${NC}"
    echo -e "â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€"
    local CONT_ALIAS
    read -rp "(eg. company_records or cloud-archive): " CONT_ALIAS

    while true; do
        # Reject if input is empty
        if [[ -z "${CONT_ALIAS}" ]]; then
            echo -e "${RED}Error:${NC} No alias set." >&2
        # No spaces
        elif [[ "${CONT_ALIAS}" =~ [[:space:]] ]]; then
            echo -e "${RED}Error:${NC} Alias cannot contain spaces." >&2
        # Only alphanumeric, hyphens, underscores
        elif [[ ! "${CONT_ALIAS}" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            echo -e "${RED}Error:${NC} Alias contains invalid characters.\nUse only letters, numbers, hyphens & underscores." >&2
        else
            break
        fi
        read -rp "Try again: " CONT_ALIAS
    done

    echo -e "\n${CYAN}'${CONT_ALIAS}'${NC} alias set for $CONT_TARGET"
    echo -e "â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€\n"

    local LOOP_NUM
    LOOP_NUM=$(sudo losetup -f --show "$CONT_TARGET")

    # Set up loop device
    if [[ -z "$LOOP_NUM" ]]; then
        echo -e "${RED}Error:${NC} Failed to set up loop device." >&2
        return 1
    else
        echo -e "> Loop device $LOOP_NUM attached"
    fi

    # Check for keyfile & open LUKS container
    if [[ "$KEYFILE_FLAG" == "1" ]]; then
        if ! sudo cryptsetup luksOpen "$LOOP_NUM" "${CONT_ALIAS}" --key-file "$KEYFILE"; then
            # Fallback if fails to open
            echo -e "${RED}Error:${NC} Failed to open LUKS container with keyfile. Falling back to opening container with password..." >&2

            # Tidy any partial mapper before retrying
            sudo cryptsetup luksClose "${CONT_ALIAS}" 2>/dev/null || true

            if ! sudo cryptsetup luksOpen "$LOOP_NUM" "${CONT_ALIAS}"; then
                echo -e "${RED}Error:${NC} Failed to open LUKS container." >&2
                sudo losetup -d "$LOOP_NUM" 2>/dev/null || true
                return 1
            else
                echo -e "> LUKS device open"
            fi
        fi
    else
        if ! sudo cryptsetup luksOpen "$LOOP_NUM" "${CONT_ALIAS}"; then
            echo -e "${RED}Error:${NC} Failed to open LUKS container." >&2
            sudo losetup -d "$LOOP_NUM" 2>/dev/null || true
            return 1
        else
            echo -e "> LUKS device open"
        fi
    fi

    # Check if mount point exists, create if it does not
    if [[ ! -d "${MOUNT_PATH}" ]]; then
        echo -e "${YELLOW}Warning:${NC} Mount point ${MOUNT_PATH} does not exist. Creating it..."
        if ! sudo mkdir -p "${MOUNT_PATH}"; then
            echo -e "${RED}Error:${NC} Failed to create mount point ${MOUNT_PATH}" >&2
            sudo cryptsetup luksClose "${CONT_ALIAS}" 2>/dev/null || true
            sudo losetup -d "$LOOP_NUM" 2>/dev/null || true
            return 1
        fi
    fi

    # Mount filesystem
    if ! sudo mount /dev/mapper/"${CONT_ALIAS}" "${MOUNT_PATH}"; then
        echo -e "${RED}Error:${NC} Failed to mount /dev/mapper/${CONT_ALIAS} on ${MOUNT_PATH}" >&2

        # Do not fsck if it is actually mounted somewhere
        if findmnt -S "/dev/mapper/${CONT_ALIAS}" &>/dev/null; then
            echo -e "${RED}Error:${NC} /dev/mapper/${CONT_ALIAS} is already mounted; aborting fsck to avoid corruption." >&2
            sudo cryptsetup luksClose "${CONT_ALIAS}" 2>/dev/null || true
            sudo losetup -d "$LOOP_NUM" 2>/dev/null || true
            return 1
        fi

        # Only attempt e2fsck on ext2/3/4
        fstype=$(sudo blkid -o value -s TYPE "/dev/mapper/${CONT_ALIAS}" 2>/dev/null)
        if [[ "$fstype" != "ext2" && "$fstype" != "ext3" && "$fstype" != "ext4" ]]; then
            echo -e "${RED}Error:${NC} Filesystem type '${fstype:-unknown}' is not ext2/3/4; skipping automatic fsck." >&2
            sudo cryptsetup luksClose "${CONT_ALIAS}" 2>/dev/null || true
            sudo losetup -d "$LOOP_NUM" 2>/dev/null || true
            return 1
        fi

        # Fallback on filesystem errors
        echo -e "> ${MAGENTA}Checking for ext4 filesystem errors (autofix)...${NC}"
        sudo e2fsck -f -y "/dev/mapper/${CONT_ALIAS}"

        ext4_check_result=$?
        if [[ "$ext4_check_result" -gt "2" ]]; then
            echo -e "${RED}Error: Filesystem check failed (exit code: $ext4_check_result)! Container may be corrupted. Manual intervention required.${NC}" >&2
            sudo cryptsetup luksClose "${CONT_ALIAS}" 2>/dev/null || true
            sudo losetup -d "$LOOP_NUM" 2>/dev/null || true
            return 1
        else
            echo -e "> ${GREEN}Filesystem check successful. Mounting container...${NC}"
            if ! sudo mount /dev/mapper/"${CONT_ALIAS}" "${MOUNT_PATH}"; then
                echo -e "${RED}Error: Failed to mount filesystem. Container may be damaged!${NC}" >&2
                sudo cryptsetup luksClose "${CONT_ALIAS}" 2>/dev/null || true
                sudo losetup -d "$LOOP_NUM" 2>/dev/null || true
                return 1
            else
                echo -e "> Filesystem mounted"
            fi
        fi
    else
        echo -e "> Filesystem mounted"
    fi

    # Per-alias state registry â€” avoids clobbering other open containers
    declare -gA CONT_STATE_LOOP=()
    declare -gA CONT_STATE_MOUNT=()
    declare -gA CONT_STATE_FILE=()
    CONT_STATE_LOOP["$CONT_ALIAS"]="$LOOP_NUM"
    CONT_STATE_MOUNT["$CONT_ALIAS"]="$MOUNT_PATH"
    CONT_STATE_FILE["$CONT_ALIAS"]="$CONT_TARGET"

    # Backwards-compatible single-slot exports (last-opened wins)
    export CONT_PATH="$CONT_PATH" MOUNT_PATH="$MOUNT_PATH" LOOP_NUM="$LOOP_NUM"
    export CONT_TARGET="$CONT_TARGET" CONT_ALIAS="$CONT_ALIAS"

    # Success echo & set correct permissions
    real_user=$(_real_user)
    sudo chown "$real_user" "${MOUNT_PATH}"
    echo -e "\nâ”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€"
    echo -e "${GREEN}âœ“ Container mounted to: ${MOUNT_PATH}${NC}"
    echo -e "${GREEN}âœ“ Write permissions set on: ${MOUNT_PATH}${NC}"
    echo -e "${BLUE}> Container ready to use${NC}"
    echo -e "â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€\n"
}


############################
# Close container function #
############################
cont_close() {
    # Positional parameters
    local CONT_ALIAS="$1"

    local exit_code
    local err_msg

    # Correct usage check
    if [[ -z "${CONT_ALIAS}" ]]; then
        echo -e "${YELLOW}Usage:${NC} cont-close ${CYAN}<container-alias>${NC}\n" >&2
        return 1
    fi

    local LOOP_NUM2=""
    local MOUNT_PATH=""
    local CONT_FILE=""
    local status_out

    # Get active LUKS status
    if ! status_out=$(sudo cryptsetup status "${CONT_ALIAS}" 2>/dev/null); then
        echo -e "${RED}Error:${NC} Container alias '${CONT_ALIAS}' not found or not active." >&2
        return 1
    fi

    # Parse loop device from cryptsetup status: "device:  /dev/loop0"
    LOOP_NUM2=$(printf '%s\n' "$status_out" | awk -F': *' '/^[[:space:]]*device:/ {print $2; exit}')

    # Backing file: prefer per-alias registry, else ask losetup, else cryptsetup
    if declare -p CONT_STATE_FILE &>/dev/null && [[ -n "${CONT_STATE_FILE[$CONT_ALIAS]:-}" ]]; then
        CONT_FILE="${CONT_STATE_FILE[$CONT_ALIAS]}"
    fi
    if [[ -z "$CONT_FILE" && -n "$LOOP_NUM2" ]]; then
        CONT_FILE=$(sudo losetup -n -O BACK-FILE "$LOOP_NUM2" 2>/dev/null | head -n1)
    fi
    if [[ -z "$CONT_FILE" ]]; then
        CONT_FILE=$(printf '%s\n' "$status_out" | awk -F': *' '/^[[:space:]]*loop:/ {print $2; exit}')
    fi

    # Try to find mount point from /dev/mapper device
    if [[ -n "$LOOP_NUM2" ]]; then
        MOUNT_PATH=$(findmnt -n -o TARGET "/dev/mapper/${CONT_ALIAS}" 2>/dev/null)

        # Fallback: direct lsblk query on the mapper
        if [[ -z "${MOUNT_PATH}" ]]; then
            MOUNT_PATH=$(lsblk -n -o MOUNTPOINT "/dev/mapper/${CONT_ALIAS}" 2>/dev/null | head -n1)
        fi
    fi

    # Validate container file
    if [[ -z "$CONT_FILE" ]]; then
        echo -e "${RED}Error:${NC} Cannot determine container file for alias '${CONT_ALIAS}'." >&2
        return 1
    fi

    # Validate loop device
    if [[ -z "$LOOP_NUM2" ]]; then
        echo -e "${RED}Error:${NC} No active loop device found for alias '${CONT_ALIAS}'." >&2
        return 1
    fi

    # Close LUKS container process
    if [[ -n "${MOUNT_PATH}" && -d "${MOUNT_PATH}" ]]; then

        # Unmount
        err_msg=$(sudo umount "${MOUNT_PATH}" 2>&1)
        exit_code=$?
        if [[ $exit_code -eq 0 ]]; then
            echo -e "\nâ”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€"
            echo -e "${GREEN}âœ“ Unmounted ${MOUNT_PATH}${NC}"
        elif printf '%s' "$err_msg" | grep -qi "busy"; then
            echo -e "${YELLOW}Error: Cannot fully unmount '${MOUNT_PATH}' (still in use?)${NC}" >&2
            return 1
        else
            echo -e "${RED}Error:${NC} Failed to unmount '${CONT_ALIAS}' (still in use?)" >&2
            return 1
        fi

        # Close LUKS container
        err_msg=$(sudo cryptsetup luksClose "${CONT_ALIAS}" 2>&1)
        exit_code=$?
        if [[ $exit_code -eq 0 ]]; then
            echo -e "${GREEN}âœ“ LUKS device closed${NC}"
        elif printf '%s' "$err_msg" | grep -qiE "in use|busy"; then
            echo -e "${YELLOW}Error: Cannot close LUKS container (still in use?)${NC}" >&2
            return 1
        else
            echo -e "${RED}Error:${NC} Failed to close LUKS container." >&2
            return 1
        fi

        # Detach loop device
        sudo losetup -d "$LOOP_NUM2" 2>/dev/null
        exit_code=$?
        if [[ $exit_code -eq 0 ]]; then
            echo -e "${GREEN}âœ“ Loop device '$LOOP_NUM2' detached${NC}"
        else
            echo -e "${YELLOW}Error: Cannot detach loop device '${LOOP_NUM2}' (still in use?)${NC}" >&2
            return 1
        fi

        # Remove per-alias registry entry only â€” do not clobber other containers
        if declare -p CONT_STATE_LOOP &>/dev/null; then
            unset 'CONT_STATE_LOOP[$CONT_ALIAS]'
            unset 'CONT_STATE_MOUNT[$CONT_ALIAS]'
            unset 'CONT_STATE_FILE[$CONT_ALIAS]'
        fi

        # Completion
        echo -e "${BLUE}> Container safely unmounted${NC}"
        echo -e "â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€â”€\n"

    else
        echo -e "${RED}Error:${NC} Cannot find mount point." >&2
        return 1
    fi
}
