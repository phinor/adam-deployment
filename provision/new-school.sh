#!/bin/bash
set -e  # Exit immediately if a command exits with a non-zero status.
set -u  # Treat unset variables as an error.
set -o pipefail # Return value of a pipeline is the status of the last command to exit with a non-zero status.

# --- ROOT PRIVILEGE CHECK ---
if [[ $EUID -ne 0 ]]; then
   echo "This script must be run as root."
   echo "Please run it using: sudo $0"
   exit 1
fi

# --- DETERMINE REAL USER ---
# If SUDO_USER is set, use it; otherwise fallback to current user (root)
REAL_USER="${SUDO_USER:-$(whoami)}"

# --- Shared helpers (colours, log, error_exit, generate_password, load_deploy_conf) ---
# shellcheck source=lib/common.sh
source "$(dirname "$(readlink -f "$0")")/../lib/common.sh"

# --- Configuration & Constants ---
# APP_BASE_DIR, FPM_USER, FPM_GROUP and WEB_DATA_DIR come from deploy.conf, with the old values as
# defaults. LIVE_DIR, CONFIGS_DIR and DEPLOY_MUTEX are derived from APP_BASE_DIR.
load_deploy_conf
BASE_WEB_DIR="$WEB_DATA_DIR"
BASE_APP_DIR="$LIVE_DIR"
APACHE_AVAIL_DIR="/etc/apache2/sites-available"
# shellcheck disable=SC2034 # log () in lib/common.sh writes here
LOG_FILE="./adam_setup.log"

# --- Functions ---

test_mysql_connection() {
    local host=$1
    local user=$2
    local pass=$3
    local db=$4
    
    if mysql -h "$host" -u "$user" -p"$pass" "$db" -e "quit" 2>/dev/null; then
        return 0
    else
        return 1
    fi
}

# --- Main Script ---

clear
echo "=================================================="
echo "   ADAM Setup Script: Robust & Secure             "
echo "=================================================="
echo

# 1. School Name
read -r -p "Enter the folder name for the school (e.g. stmarys): " raw_school
school=$(echo "$raw_school" | tr -dc 'a-zA-Z0-9')

if [[ -z "$school" ]]; then
    error_exit "School name cannot be empty."
fi

# --- SAFETY CHECK 1: DIRECTORIES ---
if [[ -d "$BASE_WEB_DIR/adam/$school" ]]; then
    error_exit "Directory '$BASE_WEB_DIR/adam/$school' ALREADY EXISTS.\n       Aborting to prevent data loss. Please check the name or clean up manually."
fi

# 2. Domain Name
read -r -p "Enter the full domain name (e.g. school.adam.co.za): " domain

# 2b. Cloudflare custom origin name
# A school on its own domain (a Cloudflare for SaaS custom hostname) reaches this server through
# the custom origin set on that hostname. Cloudflare connects with the ORIGIN name as the TLS name
# (SNI) and the school's domain as the Host header, so Apache must answer to both in one site, and
# the certificate must carry both. Without that, Cloudflare reports error 526.
echo
echo "If '$domain' is a Cloudflare custom hostname, enter the custom origin server set on it in"
echo "Cloudflare (e.g. saints.school.adam.co.za). Leave blank for an ordinary *.adam.co.za school."
read -r -p "Cloudflare custom origin name [none]: " origin_name
origin_name=$(echo "$origin_name" | tr -d '[:space:]')

if [[ -n "$origin_name" && "$origin_name" == "$domain" ]]; then
    error_exit "The custom origin name must differ from the domain name."
fi

# --- SAFETY CHECK 2: CONFIG FILES ---
# The live release must exist: the school's configuration is linked into it, and the web installer
# check below runs ADAM from it. deploy.sh creates it.
if [[ ! -L "$BASE_APP_DIR" || ! -d "$BASE_APP_DIR" ]]; then
    error_exit "'$BASE_APP_DIR' is not a link to a deployed release.\n       Run deploy.sh first."
fi

for existing in "$CONFIGS_DIR/config.$domain.ini" "$BASE_APP_DIR/config.$domain.ini"; do
    if [[ -e "$existing" || -L "$existing" ]]; then
        error_exit "Configuration file '$existing' ALREADY EXISTS.\n       Aborting to prevent overwriting an active site configuration."
    fi
done

# --- SAFETY CHECK 3: APACHE ---
if [[ -f "$APACHE_AVAIL_DIR/$domain.conf" ]]; then
    error_exit "Apache configuration '$APACHE_AVAIL_DIR/$domain.conf' ALREADY EXISTS.\n       Aborting."
fi

echo -e "${GREEN}Safety checks passed. Proceeding with deployment...${NC}"
echo

# 3. Database Strategy
echo
echo "--- Database Configuration ---"
echo "Is the MySQL server running on THIS server (Local) or a remote server?"
read -r -p "Type 'local' or 'remote': " db_type

db_pass=$(generate_password)
db_name="adam_$school"
db_user="adam_$school"

if [[ "$db_type" == "remote" ]]; then
    # --- REMOTE PATH ---
    read -r -p "Enter Remote DB Hostname/IP: " db_host
    
    detected_ip=$(hostname -I | awk '{print $1}')
    read -r -p "Enter THIS Web Server's IP (for DB whitelist) [$detected_ip]: " web_server_ip
    web_server_ip=${web_server_ip:-$detected_ip}

    clear
    echo "================================================================="
    echo -e "${YELLOW} ACTION REQUIRED: REMOTE DATABASE SETUP ${NC}"
    echo "================================================================="
    echo "Run the following SQL on the REMOTE Database Server:"
    echo "-----------------------------------------------------------------"
    echo "CREATE DATABASE IF NOT EXISTS \`$db_name\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
    echo "CREATE USER IF NOT EXISTS '$db_user'@'$web_server_ip' IDENTIFIED BY '$db_pass';"
    echo "ALTER USER '$db_user'@'$web_server_ip' IDENTIFIED BY '$db_pass';"
    echo "GRANT ALL ON \`$db_name\`.* TO '$db_user'@'$web_server_ip';"
    echo "FLUSH PRIVILEGES;"
    echo "-----------------------------------------------------------------"
    
    while true; do
        read -r -p "Press [Enter] once you have run these commands to verify connection..."
        echo "Testing connection to $db_host..."
        
        if test_mysql_connection "$db_host" "$db_user" "$db_pass" "$db_name"; then
            echo -e "${GREEN}SUCCESS: Connection verified!${NC}"
            log "Remote database connection verified."
            break
        else
            echo -e "${RED}ERROR: Could not connect.${NC}"
            echo " 1. Did you run the SQL commands?"
            echo " 2. Is firewalld allowing port 3306 from $web_server_ip?"
        fi
    done

else
    # --- LOCAL PATH ---
    db_host="127.0.0.1"
    echo -n "Enter Local DB Root Password (leave blank if none): "
    read -r -s db_admin_pass
    echo

    log "Creating local database..."
    
    SQL_COMMANDS="
    CREATE DATABASE IF NOT EXISTS \`$db_name\` DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
    CREATE USER IF NOT EXISTS '$db_user'@'localhost' IDENTIFIED BY '$db_pass';
    ALTER USER '$db_user'@'localhost' IDENTIFIED BY '$db_pass';
    GRANT ALL ON \`$db_name\`.* TO '$db_user'@'localhost';
    FLUSH PRIVILEGES;
    "

    if [[ -n "$db_admin_pass" ]]; then
        MYSQL_PWD="$db_admin_pass" mysql -u root -e "$SQL_COMMANDS"
    else
        mysql -u root -e "$SQL_COMMANDS"
    fi
    log "Local database created."
fi

# --- Step 4: File System Setup ---
log "Creating directory structure..."
mkdir -p "$BASE_WEB_DIR/adam/$school/"{pictures,backup,docrep}
mkdir -p "$BASE_WEB_DIR/temp/$school"

log "Setting permissions..."
chown -R "$FPM_USER:$FPM_GROUP" "$BASE_WEB_DIR/adam/$school"
chown -R "$FPM_USER:$FPM_GROUP" "$BASE_WEB_DIR/temp/$school"
chmod -R 750 "$BASE_WEB_DIR/adam/$school" 

# The site is on the web before its database is installed, so ADAM's web installer runs only for whoever has this
# one-time token. ADAM deletes the file once the database is installed; "php adam install:token" prints it until then.
install_token_file="$BASE_WEB_DIR/adam/$school/install-token"
create_install_token "$install_token_file" || error_exit "Could not write the install token to $install_token_file."
log "Install token written to $install_token_file."

# --- Step 5: Application Configuration ---
log "Generating config.ini..."
temp_config=$(mktemp)

TEMPLATES_DIR="$(dirname "$(readlink -f "$0")")/../templates"
render_template "$TEMPLATES_DIR/school-config.ini" \
    "DB_HOST=$db_host" "DB_NAME=$db_name" "DB_USER=$db_user" "DB_PASS=$db_pass" \
    "LIVE_DIR=$BASE_APP_DIR" "DOMAIN=$domain" "WEB_DATA_DIR=$BASE_WEB_DIR" "SCHOOL=$school" \
    "INSTALL_TOKEN_FILE=$install_token_file" \
    > "$temp_config" || error_exit "Could not write the configuration from $TEMPLATES_DIR/school-config.ini."

config_file="$CONFIGS_DIR/config.$domain.ini"

# The shared folder is normally created by deploy.sh. Create it the same way if it is missing:
# owned by the deploy user (the owner of the releases folder), readable by the web server (FPM_GROUP), and setgid so
# the files in it keep that group.
if [[ ! -d "$CONFIGS_DIR" ]]; then
    log "Creating $CONFIGS_DIR..."
    mkdir -p "$CONFIGS_DIR"
    chown "$(stat -c %U "$APP_BASE_DIR/releases"):$FPM_GROUP" "$CONFIGS_DIR"
    chmod 2750 "$CONFIGS_DIR"
fi

# Hold the deployment lock while the file and its link are created, so a deployment that is
# building a release cannot miss this school. The lock is only taken if deploy.sh has created it:
# opened for reading, it is never created here (a root-owned lock file would stop deploy.sh).
lock_held=false
if [[ -f "$DEPLOY_MUTEX" ]]; then
    exec 9<"$DEPLOY_MUTEX"
    log "Waiting for any running deployment to finish..."
    if flock -w 900 9; then
        lock_held=true
    else
        echo -e "${YELLOW}Warning: a deployment is still running after 15 minutes. Continuing without the lock.${NC}"
        log "Deployment lock not acquired; continuing."
    fi
fi

# Move config safely
mv "$temp_config" "$config_file"

# Set Owner to the actual User ($SUDO_USER), but Group to FPM_GROUP.
# This ensures the user can edit it, and Apache can read it (via group permissions).
chown "${REAL_USER}:$FPM_GROUP" "$config_file"
chmod 644 "$config_file"

# Link it into the live release. Later releases get their link from deploy.sh.
ln -s "$config_file" "$BASE_APP_DIR/config.$domain.ini"
log "Configuration written to $config_file and linked into $BASE_APP_DIR."

if [[ "$lock_held" == true ]]; then
    flock -u 9
fi
exec 9<&-

# --- Step 6: Apache Configuration ---
log "Configuring Apache..."
apache_conf="$APACHE_AVAIL_DIR/$domain.conf"

# Certbot copies this alias into the HTTPS site it creates.
server_alias_line=""
if [[ -n "$origin_name" ]]; then
    server_alias_line="ServerAlias $origin_name"
fi

render_template "$TEMPLATES_DIR/apache-vhost.conf" \
    "DOMAIN=$domain" "SERVER_ALIAS_LINE=$server_alias_line" "LIVE_DIR=$BASE_APP_DIR" \
    > "$apache_conf" || error_exit "Could not write $apache_conf from $TEMPLATES_DIR/apache-vhost.conf."

if ! a2ensite "$domain.conf" > /dev/null; then
    log "Warning: a2ensite issue. Please check manually."
fi

if apache2ctl configtest; then
    service apache2 reload
    log "Apache reloaded."
else
    log "CRITICAL: Apache config bad. Not reloading."
    exit 1
fi

# --- Step 7: Certbot ---
certbot_domains=(-d "$domain")
if [[ -n "$origin_name" ]]; then
    certbot_domains+=(-d "$origin_name")

    echo
    echo "================================================================="
    echo -e "${YELLOW} ACTION REQUIRED: CLOUDFLARE, BEFORE THE CERTIFICATE ${NC}"
    echo "================================================================="
    echo "Let's Encrypt checks '$origin_name' through Cloudflare. While this server has"
    echo "no certificate for it, Cloudflare answers that check with error 526."
    echo
    echo "In the adam.co.za zone, add a temporary Configuration Rule:"
    echo "    When: http.host eq \"$origin_name\""
    echo "    Then: SSL = Full"
    echo "Delete the rule once this script has finished."
    echo "-----------------------------------------------------------------"
    read -r -p "Press [Enter] once the rule is in place..."
fi

log "Running Certbot..."
certbot --apache --cert-name "$domain" "${certbot_domains[@]}"

# --- Step 8: Web installer, then cron ---
# Cron must not start until the database is installed and fully migrated. Against an empty
# database it fails every minute; against a half-installed one (the web installer takes minutes)
# every job reports missing tables to BugSnag. The school's details are captured by the web
# installer, so cron waits for that too.
cron_entry="* * * * * php $BASE_APP_DIR/cron.php --config=$domain > /dev/null 2>&1"

install_cron() {
    log "Updating Crontab..."
    local current_cron new_cron
    current_cron=$(crontab -l -u "$FPM_USER" 2>/dev/null || true)
    new_cron=$(echo "$current_cron" | grep -v -e "--config=$domain" || true)

    echo "$new_cron
$cron_entry" | crontab -u "$FPM_USER" -
    log "Cron installed for $domain."
}

# Run as FPM_USER: ADAM writes caches into the school's temp directory, and files created
# there by root would be unwritable for the web server afterwards.
schema_is_current() {
    grep -q "Schema is up to date" \
        < <(sudo -u "$FPM_USER" php "$BASE_APP_DIR/adam" schema:status "--config=$domain" 2>/dev/null)
}

echo
echo "================================================================="
echo -e "${YELLOW} ACTION REQUIRED: COMPLETE THE WEB INSTALLER ${NC}"
echo "================================================================="
echo "Open https://$domain/ and complete the installation form. It asks for this install token:"
echo
echo "    $(sudo -u "$FPM_USER" cat "$install_token_file")"
echo
echo "It works once, and is deleted when the database is installed. To see it again:"
echo "    sudo -u $FPM_USER php $BASE_APP_DIR/adam install:token --config=$domain"
echo
echo "Cron is installed only once the database is installed and up to date."
echo "-----------------------------------------------------------------"

while true; do
    read -r -p "Press [Enter] once the installer has finished, or type 'skip' to install cron later: " installer_answer

    if [[ "$installer_answer" == "skip" ]]; then
        echo -e "${YELLOW}Cron NOT installed. Once the web installer has finished, add this line to${NC}"
        echo -e "${YELLOW}${FPM_USER}'s crontab (sudo crontab -u $FPM_USER -e):${NC}"
        echo "    $cron_entry"
        log "Cron skipped for $domain."
        break
    fi

    if schema_is_current; then
        # ADAM has already deleted the token, unless this release is older than the token.
        sudo -u "$FPM_USER" rm -f "$install_token_file"
        install_cron
        break
    fi

    echo -e "${RED}The database is not installed, or migrations are still pending.${NC}"
    echo " 1. Has the installation form been submitted, and has it finished loading?"
    echo " 2. Check: sudo -u $FPM_USER php $BASE_APP_DIR/adam schema:status --config=$domain"
done

echo
echo -e "${GREEN}=================================================="
echo "   DEPLOYMENT COMPLETE for $school"
echo "==================================================${NC}"
