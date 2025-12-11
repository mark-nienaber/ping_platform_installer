#!/bin/bash
# ==========================================================
# Platform 8 Log Tailing Tool
# ==========================================================
# Tails debug logs for Platform 8 components and highlights issues
#
# Usage: ./bin/platform8-logs.sh [product]
#   product: ds, am, idm, ig, ui, tomcat (optional - will prompt if not provided)
#
# Features:
# - Color-coded output for errors, warnings, and exceptions
# - Automatic detection of log file locations
# - Real-time issue highlighting
# ==========================================================

# Color codes for output
RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# Get script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Source platform configuration
if [ -f "${SCRIPT_DIR}/platformconfig.env" ]; then
    source "${SCRIPT_DIR}/platformconfig.env"
else
    echo -e "${RED}Error: platformconfig.env not found${NC}"
    exit 1
fi

# Function to display usage
show_usage() {
    echo -e "${CYAN}Platform 8 Log Tailing Tool${NC}"
    echo ""
    echo "Usage: $0 [product]"
    echo ""
    echo "Available products:"
    echo "  ds      - Directory Services debug logs"
    echo "  am      - Access Management debug logs"
    echo "  idm     - Identity Management logs"
    echo "  ig      - Identity Gateway logs"
    echo "  tomcat  - Tomcat catalina logs"
    echo ""
    echo "Examples:"
    echo "  $0 am       # Tail AM debug logs"
    echo "  $0          # Interactive product selection"
    echo ""
}

# Function to display product menu
show_menu() {
    echo -e "${CYAN}===========================================================${NC}"
    echo -e "${CYAN}Platform 8 Log Tailing Tool${NC}"
    echo -e "${CYAN}===========================================================${NC}"
    echo ""
    echo "Select a product to tail logs:"
    echo ""
    echo "  1) DS      - Directory Services"
    echo "  2) AM      - Access Management"
    echo "  3) IDM     - Identity Management"
    echo "  4) IG      - Identity Gateway"
    echo "  5) Tomcat  - Tomcat Server"
    echo ""
    echo "  q) Quit"
    echo ""
    echo -n "Enter selection [1-5 or q]: "
}

# Function to colorize and tail logs
tail_with_highlights() {
    local log_file="$1"
    local product_name="$2"

    if [ ! -f "$log_file" ]; then
        echo -e "${RED}Error: Log file not found: $log_file${NC}"
        echo -e "${YELLOW}The product may not be installed or running yet.${NC}"
        return 1
    fi

    echo -e "${GREEN}===========================================================${NC}"
    echo -e "${GREEN}Tailing: $log_file${NC}"
    echo -e "${GREEN}Product: $product_name${NC}"
    echo -e "${GREEN}===========================================================${NC}"
    echo -e "${YELLOW}Press Ctrl+C to stop...${NC}"
    echo ""

    # Tail the log file and colorize output
    tail -f "$log_file" | while IFS= read -r line; do
        # Highlight ERROR lines in red
        if echo "$line" | grep -iE "ERROR|SEVERE|FATAL|Exception|failed" > /dev/null; then
            echo -e "${RED}$line${NC}"
        # Highlight WARN lines in yellow
        elif echo "$line" | grep -iE "WARN|WARNING" > /dev/null; then
            echo -e "${YELLOW}$line${NC}"
        # Highlight authentication/authorization issues in magenta
        elif echo "$line" | grep -iE "authentication|authorization|unauthorized|forbidden|401|403" > /dev/null; then
            echo -e "${MAGENTA}$line${NC}"
        # Highlight connection issues in cyan
        elif echo "$line" | grep -iE "connection|timeout|refused|unreachable" > /dev/null; then
            echo -e "${CYAN}$line${NC}"
        # Highlight INFO/DEBUG in blue
        elif echo "$line" | grep -iE "INFO|DEBUG" > /dev/null; then
            echo -e "${BLUE}$line${NC}"
        # Default output
        else
            echo "$line"
        fi
    done
}

# Function to find and tail DS logs
tail_ds_logs() {
    echo -e "${CYAN}Searching for Directory Services logs...${NC}"

    # Check for DS installations
    if [ -d "${DS_DIR}" ]; then
        # Look for debug logs in DS instances
        local ds_logs=()

        # Check common DS log locations
        for instance in "${DS_DIR}"/*/logs; do
            if [ -d "$instance" ]; then
                local errors_log="${instance}/errors"
                local server_log="${instance}/server.out"

                if [ -f "$errors_log" ]; then
                    ds_logs+=("$errors_log")
                fi
            fi
        done

        if [ ${#ds_logs[@]} -eq 0 ]; then
            echo -e "${YELLOW}No DS log files found in ${DS_DIR}${NC}"
            echo -e "${YELLOW}DS may not be running or installed.${NC}"
            return 1
        fi

        # If multiple logs found, show selection
        if [ ${#ds_logs[@]} -gt 1 ]; then
            echo ""
            echo "Multiple DS instances found:"
            local i=1
            for log in "${ds_logs[@]}"; do
                echo "  $i) $log"
                ((i++))
            done
            echo ""
            echo -n "Select log file [1-${#ds_logs[@]}]: "
            read selection

            if [[ "$selection" =~ ^[0-9]+$ ]] && [ "$selection" -ge 1 ] && [ "$selection" -le ${#ds_logs[@]} ]; then
                tail_with_highlights "${ds_logs[$((selection-1))]}" "Directory Services"
            else
                echo -e "${RED}Invalid selection${NC}"
                return 1
            fi
        else
            tail_with_highlights "${ds_logs[0]}" "Directory Services"
        fi
    else
        echo -e "${RED}DS directory not found: ${DS_DIR}${NC}"
        return 1
    fi
}

# Function to find and tail AM logs
tail_am_logs() {
    echo -e "${CYAN}Searching for Access Management logs...${NC}"

    # Check for AM debug directory
    #TODO Change this
    local am_debug_dir="/home/fradmin/openam/var/debug"

    if [ -d "$am_debug_dir" ]; then
        # Find all log files in the debug directory
        local log_files=()
        while IFS= read -r -d '' file; do
            log_files+=("$file")
        done < <(find "$am_debug_dir" -maxdepth 1 -type f -print0 | sort -z)

        if [ ${#log_files[@]} -eq 0 ]; then
            echo -e "${RED}No log files found in ${am_debug_dir}${NC}"
            return 1
        fi

        # Display available logs
        echo ""
        echo -e "${GREEN}Available AM Debug Logs:${NC}"
        echo ""
        local i=1
        for log_file in "${log_files[@]}"; do
            local log_name=$(basename "$log_file")
            local log_size=$(du -h "$log_file" 2>/dev/null | cut -f1)
            printf "  %2d) %-20s (%s)\n" "$i" "$log_name" "$log_size"
            ((i++))
        done
        echo ""
        echo "  a) Tail ALL logs (combined output)"
        echo "  q) Go back"
        echo ""
        echo -n "Select log file [1-${#log_files[@]}, a, or q]: "
        read selection

        case "$selection" in
            q|Q)
                return 0
                ;;
            a|A)
                # Tail all logs with combined output
                echo -e "${GREEN}===========================================================${NC}"
                echo -e "${GREEN}Tailing ALL AM debug logs${NC}"
                echo -e "${GREEN}===========================================================${NC}"
                echo -e "${YELLOW}Press Ctrl+C to stop...${NC}"
                echo ""

                # Use tail -f on all files simultaneously
                tail -f "${log_files[@]}" | while IFS= read -r line; do
                    # Highlight ERROR lines in red
                    if echo "$line" | grep -iE "ERROR|SEVERE|FATAL|Exception|failed" > /dev/null; then
                        echo -e "${RED}$line${NC}"
                    # Highlight WARN lines in yellow
                    elif echo "$line" | grep -iE "WARN|WARNING" > /dev/null; then
                        echo -e "${YELLOW}$line${NC}"
                    # Highlight authentication/authorization issues in magenta
                    elif echo "$line" | grep -iE "authentication|authorization|unauthorized|forbidden|401|403" > /dev/null; then
                        echo -e "${MAGENTA}$line${NC}"
                    # Highlight connection issues in cyan
                    elif echo "$line" | grep -iE "connection|timeout|refused|unreachable" > /dev/null; then
                        echo -e "${CYAN}$line${NC}"
                    # Highlight INFO/DEBUG in blue
                    elif echo "$line" | grep -iE "INFO|DEBUG" > /dev/null; then
                        echo -e "${BLUE}$line${NC}"
                    # Default output
                    else
                        echo "$line"
                    fi
                done
                ;;
            *)
                if [[ "$selection" =~ ^[0-9]+$ ]] && [ "$selection" -ge 1 ] && [ "$selection" -le ${#log_files[@]} ]; then
                    local selected_log="${log_files[$((selection-1))]}"
                    local log_name=$(basename "$selected_log")
                    tail_with_highlights "$selected_log" "Access Management - $log_name"
                else
                    echo -e "${RED}Invalid selection${NC}"
                    return 1
                fi
                ;;
        esac
    else
        echo -e "${RED}AM debug directory not found: ${am_debug_dir}${NC}"
        echo -e "${YELLOW}AM may not be installed or configured.${NC}"
        return 1
    fi
}

# Function to find and tail IDM logs
tail_idm_logs() {
    echo -e "${CYAN}Searching for Identity Management logs...${NC}"

    if [ -d "${IDM_LOGS_DIR}" ]; then
        # Look for openidm0.log.0 (most recent)
        local idm_log="${IDM_LOGS_DIR}/openidm0.log.0"

        if [ -f "$idm_log" ]; then
            tail_with_highlights "$idm_log" "Identity Management"
        else
            # Try to find any openidm log file
            local latest_log=$(find "${IDM_LOGS_DIR}" -name "openidm*.log*" -type f | sort -r | head -1)

            if [ -n "$latest_log" ] && [ -f "$latest_log" ]; then
                tail_with_highlights "$latest_log" "Identity Management"
            else
                echo -e "${RED}No IDM logs found in ${IDM_LOGS_DIR}${NC}"
                return 1
            fi
        fi
    else
        echo -e "${RED}IDM logs directory not found: ${IDM_LOGS_DIR}${NC}"
        echo -e "${YELLOW}IDM may not be installed.${NC}"
        return 1
    fi
}

# Function to find and tail IG logs
tail_ig_logs() {
    echo -e "${CYAN}Searching for Identity Gateway logs...${NC}"

    # Check multiple possible IG log locations
    local ig_log_locations=(
        "${IG_DIR}/logs"
        "${IG_CFG_DIR}/logs"
        "${HOME}/.openig/logs"
    )

    local ig_log=""

    for log_dir in "${ig_log_locations[@]}"; do
        if [ -d "$log_dir" ]; then
            # Look for debug or main log file
            local found_log=$(find "$log_dir" -name "debug.log" -o -name "*.log" -type f | head -1)

            if [ -n "$found_log" ] && [ -f "$found_log" ]; then
                ig_log="$found_log"
                break
            fi
        fi
    done

    if [ -n "$ig_log" ]; then
        tail_with_highlights "$ig_log" "Identity Gateway"
    else
        echo -e "${RED}No IG logs found${NC}"
        echo -e "${YELLOW}Checked locations:${NC}"
        for loc in "${ig_log_locations[@]}"; do
            echo "  - $loc"
        done
        return 1
    fi
}

# Function to find and tail Tomcat logs
tail_tomcat_logs() {
    echo -e "${CYAN}Searching for Tomcat logs...${NC}"

    local tomcat_logs_dir="${TOMCAT_DIR}/logs"

    if [ -d "$tomcat_logs_dir" ]; then
        # Look for catalina.out (main log)
        local catalina_log="${tomcat_logs_dir}/catalina.out"

        if [ -f "$catalina_log" ]; then
            tail_with_highlights "$catalina_log" "Tomcat"
        else
            # Try to find the most recent catalina log
            local latest_log=$(find "$tomcat_logs_dir" -name "catalina*.log" -type f | sort -r | head -1)

            if [ -n "$latest_log" ] && [ -f "$latest_log" ]; then
                tail_with_highlights "$latest_log" "Tomcat"
            else
                echo -e "${RED}No Tomcat logs found in ${tomcat_logs_dir}${NC}"
                return 1
            fi
        fi
    else
        echo -e "${RED}Tomcat logs directory not found: ${tomcat_logs_dir}${NC}"
        echo -e "${YELLOW}Tomcat may not be installed.${NC}"
        return 1
    fi
}

# Main script logic
main() {
    local product="$1"

    # If help flag, show usage
    if [ "$product" == "-h" ] || [ "$product" == "--help" ]; then
        show_usage
        exit 0
    fi

    # If product specified via command line
    if [ -n "$product" ]; then
        case "$product" in
            ds|DS)
                tail_ds_logs
                ;;
            am|AM)
                tail_am_logs
                ;;
            idm|IDM)
                tail_idm_logs
                ;;
            ig|IG)
                tail_ig_logs
                ;;
            tomcat|TOMCAT)
                tail_tomcat_logs
                ;;
            *)
                echo -e "${RED}Error: Unknown product '$product'${NC}"
                echo ""
                show_usage
                exit 1
                ;;
        esac
    else
        # Interactive menu
        while true; do
            show_menu
            read choice

            case "$choice" in
                1)
                    tail_ds_logs
                    break
                    ;;
                2)
                    tail_am_logs
                    break
                    ;;
                3)
                    tail_idm_logs
                    break
                    ;;
                4)
                    tail_ig_logs
                    break
                    ;;
                5)
                    tail_tomcat_logs
                    break
                    ;;
                q|Q)
                    echo -e "${GREEN}Exiting...${NC}"
                    exit 0
                    ;;
                *)
                    echo -e "${RED}Invalid selection. Please try again.${NC}"
                    echo ""
                    ;;
            esac
        done
    fi
}

# Run main function
main "$@"
