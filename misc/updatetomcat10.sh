#!/bin/bash

# Load TOMCAT_VERSION from platformconfig.env
source ./platformconfig.env
INSTALL_DIR=/opt/tomcat
SERVICE_FILE=/etc/systemd/system/tomcat.service
TARBALL_URL="https://downloads.apache.org/tomcat/tomcat-10/v${TOMCAT_VERSION}/bin/apache-tomcat-${TOMCAT_VERSION}.tar.gz"
BACKUP_TARBALL_URL="https://archive.apache.org/dist/tomcat/tomcat-10/v${TOMCAT_VERSION}/bin/apache-tomcat-${TOMCAT_VERSION}.tar.gz"
TOMCAT_USER=fradmin
TOMCAT_GROUP=fradmin

# Function to find all Tomcat installations
find_tomcat_installations() {
    local tomcat_paths=()
    
    # Common installation directories
    local search_dirs=(
        "/opt"
        "/usr/local"
        "/home"
        "/var/lib"
        "/srv"
    )
    
    # Find by directory name patterns
    for dir in "${search_dirs[@]}"; do
        if [[ -d "$dir" ]]; then
            # Look for directories matching tomcat patterns
            while IFS= read -r -d '' path; do
                if [[ -f "$path/bin/catalina.sh" || -f "$path/bin/startup.sh" ]]; then
                    tomcat_paths+=("$path")
                fi
            done < <(find "$dir" -maxdepth 3 -type d \( -name "*tomcat*" -o -name "apache-tomcat*" \) -print0 2>/dev/null)
        fi
    done
    
    # Also check for running Tomcat processes
    while IFS= read -r line; do
        if [[ "$line" =~ -Dcatalina.home=([^[:space:]]+) ]]; then
            local catalina_home="${BASH_REMATCH[1]}"
            if [[ -d "$catalina_home" && ! " ${tomcat_paths[*]} " =~ " $catalina_home " ]]; then
                tomcat_paths+=("$catalina_home")
            fi
        fi
    done < <(ps aux | grep -i tomcat | grep -v grep 2>/dev/null || true)
    
    # Remove duplicates and return
    printf '%s\n' "${tomcat_paths[@]}" | sort -u
}

# Function to get Tomcat version
get_tomcat_version() {
    local tomcat_path="$1"
    local version=""
    
    # Try to get version from catalina.sh
    if [[ -f "$tomcat_path/bin/catalina.sh" ]]; then
        # Look for version in the script or try to run it
        version=$(grep -E "TOMCAT_VERSION|Server version" "$tomcat_path/bin/catalina.sh" 2>/dev/null | head -1 || true)
        
        # If that doesn't work, try running version command
        if [[ -z "$version" && -x "$tomcat_path/bin/catalina.sh" ]]; then
            version=$("$tomcat_path/bin/catalina.sh" version 2>/dev/null | grep "Server version" | head -1 || true)
        fi
    fi
    
    # Try to extract version from directory name
    if [[ -z "$version" ]]; then
        if [[ "$(basename "$tomcat_path")" =~ apache-tomcat-([0-9]+\.[0-9]+\.[0-9]+) ]]; then
            version="Apache Tomcat/${BASH_REMATCH[1]}"
        fi
    fi
    
    # Extract major version number
    if [[ "$version" =~ ([0-9]+)\. ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "unknown"
    fi
}

# Function to stop Tomcat services
stop_tomcat_services() {
    local tomcat_path="$1"
    
    echo "Stopping Tomcat services for $tomcat_path..."
    
    # Stop systemd services
    local service_name=""
    if [[ "$tomcat_path" == "/opt/tomcat" ]]; then
        service_name="tomcat"
    else
        # Try to find service by path
        service_name=$(systemctl list-units --type=service | grep -E "tomcat|catalina" | awk '{print $1}' | sed 's/\.service$//' || true)
    fi
    
    if [[ -n "$service_name" ]]; then
        sudo systemctl stop "$service_name" 2>/dev/null || true
        sudo systemctl disable "$service_name" 2>/dev/null || true
    fi
    
    # Kill any running Tomcat processes for this installation
    if [[ -n "$tomcat_path" && "$tomcat_path" != "" ]]; then
        local pids=$(ps aux | grep -F "$tomcat_path" | grep -v grep | grep java | awk '{print $2}' | tr '\n' ' ' || true)
        if [[ -n "$pids" && "$pids" != " " ]]; then
            echo "Killing Tomcat processes for path $tomcat_path: $pids"
            for pid in $pids; do
                if [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$pid" -gt 1000 ]]; then
                    echo "Terminating PID $pid"
                    sudo kill -TERM "$pid" 2>/dev/null || true
                fi
            done
            sleep 3
            for pid in $pids; do
                if [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$pid" -gt 1000 ]]; then
                    if kill -0 "$pid" 2>/dev/null; then
                        echo "Force killing PID $pid"
                        sudo kill -KILL "$pid" 2>/dev/null || true
                    fi
                fi
            done
        else
            echo "No Tomcat processes found for path $tomcat_path"
        fi
    else
        echo "Skipping process termination - invalid path"
    fi
}

# Main logic to find and process all Tomcat installations
echo "=== Tomcat 10 Update Script ==="
echo "Searching for all Tomcat installations..."

mapfile -t installations < <(find_tomcat_installations)

# Filter out empty entries
filtered_installations=()
for path in "${installations[@]}"; do
    if [[ -n "$path" && -d "$path" ]]; then
        filtered_installations+=("$path")
    fi
done

if [[ ${#filtered_installations[@]} -eq 0 ]]; then
    echo "No Tomcat installations found. Proceeding with fresh Tomcat 10 installation..."
else
    echo "Found ${#filtered_installations[@]} Tomcat installation(s):"
    
    for install_path in "${filtered_installations[@]}"; do
        version=$(get_tomcat_version "$install_path")
        echo "  - $install_path (Version: $version)"
        
        if [[ "$version" != "10" ]]; then
            echo "    → Needs update (not version 10)"
            stop_tomcat_services "$install_path"
            echo "    → Removing $install_path..."
            sudo rm -rf "$install_path"
        else
            echo "    → Already Tomcat 10, skipping"
            continue
        fi
    done
fi

# Install Tomcat 10 (only if no existing Tomcat 10 found or if we removed old versions)
echo ""
echo "=== Installing Tomcat 10 ==="

echo "Ensuring user '$TOMCAT_USER' exists..."
if ! id -u $TOMCAT_USER >/dev/null 2>&1; then
    sudo useradd -r -m -U -d $INSTALL_DIR -s /bin/false $TOMCAT_USER
else
    echo "User '$TOMCAT_USER' already exists."
fi

echo "Downloading Tomcat $TOMCAT_VERSION..."
cd /tmp
if [[ -f "apache-tomcat-${TOMCAT_VERSION}.tar.gz" ]]; then
    echo "Tomcat tarball already exists, removing old download..."
    rm -f "apache-tomcat-${TOMCAT_VERSION}.tar.gz"
fi

echo "Attempting download from primary mirror..."
if ! curl -f -L -O "$TARBALL_URL"; then
    echo "Primary mirror failed, trying archive mirror..."
    if ! curl -f -L -O "$BACKUP_TARBALL_URL"; then
        echo "ERROR: Failed to download Tomcat $TOMCAT_VERSION from both mirrors"
        echo "Primary: $TARBALL_URL"
        echo "Backup: $BACKUP_TARBALL_URL"
        exit 1
    fi
fi

# Verify the downloaded file is actually a gzip archive
echo "Verifying downloaded file..."
if ! file "apache-tomcat-${TOMCAT_VERSION}.tar.gz" | grep -q "gzip compressed"; then
    echo "ERROR: Downloaded file is not a valid gzip archive"
    echo "File contents:"
    head -5 "apache-tomcat-${TOMCAT_VERSION}.tar.gz"
    exit 1
fi

echo "Download successful and verified."

echo "Installing Tomcat to $INSTALL_DIR..."
sudo mkdir -p "$INSTALL_DIR"
sudo tar xf "apache-tomcat-${TOMCAT_VERSION}.tar.gz" -C "$INSTALL_DIR" --strip-components=1

echo "Setting ownership and permissions for $TOMCAT_USER..."
sudo chown -R $TOMCAT_USER:$TOMCAT_GROUP "$INSTALL_DIR"
sudo chmod +x "$INSTALL_DIR"/bin/*.sh

echo "Creating systemd service file with ZGC and 2GB RAM allocation..."
sudo tee "$SERVICE_FILE" > /dev/null <<EOF
[Unit]
Description=Apache Tomcat Web Application Container
After=network.target

[Service]
Type=forking

User=$TOMCAT_USER
Group=$TOMCAT_GROUP

Environment="JAVA_HOME=/usr/lib/jvm/java-21-openjdk"
Environment="CATALINA_PID=$INSTALL_DIR/temp/tomcat.pid"
Environment="CATALINA_HOME=$INSTALL_DIR"
Environment="CATALINA_BASE=$INSTALL_DIR"
Environment="CATALINA_OPTS=-Xms2G -Xmx2G -XX:+UseZGC"
Environment="JAVA_OPTS=-Djava.security.egd=file:/dev/./urandom"

ExecStart=$INSTALL_DIR/bin/startup.sh
ExecStop=$INSTALL_DIR/bin/shutdown.sh

ExecReload=/bin/kill -s HUP \$MAINPID
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

echo "Reloading systemd and starting Tomcat..."
sudo systemctl daemon-reexec
sudo systemctl daemon-reload
sudo systemctl enable tomcat
sudo systemctl start tomcat

echo "Cleaning up downloaded tarball..."
rm -f "/tmp/apache-tomcat-${TOMCAT_VERSION}.tar.gz"

echo ""
echo "=== Tomcat 10 Update Complete ==="
echo "Tomcat installation and service setup complete with ZGC and 2GB RAM."
echo "Service status:"
sudo systemctl status tomcat --no-pager

echo ""
echo "To verify the installation:"
echo "  sudo systemctl status tomcat"
echo "  curl http://localhost:8080"
echo ""
echo "Logs can be found at: $INSTALL_DIR/logs/"
