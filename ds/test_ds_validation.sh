#!/bin/bash

# Test script to validate the DS readiness function
source ./platformconfig.env

# Test function - simplified version of validate_ds_readiness
function test_validate_ds_readiness() {
    echo "Testing DS readiness validation..."
    
    local instances=("config" "cts" "idrepo")
    local ready_instances=0
    
    for instance in "${instances[@]}"; do
        # Check if DS instance directory exists
        local ds_dir="${DS_DIR}/${instance}/opendj"
        echo "Checking DS $instance directory: $ds_dir"
        
        if [[ ! -d "$ds_dir" ]]; then
            echo "❌ DS $instance directory not found: $ds_dir"
            continue
        fi
        
        # Check if DS executable exists and is accessible
        if [[ ! -x "$ds_dir/bin/status" ]]; then
            echo "❌ DS $instance status command not found or not executable"
            continue
        fi
        
        # Get admin port for status check
        local instance_upper=$(echo $instance | tr '[:lower:]' '[:upper:]')
        if [[ "$instance" == "config" ]]; then
            instance_upper="AMCONFIG"
        fi
        local admin_port_var="DS_${instance_upper}_SERVER_ADMIN_CONNECTOR_PORT"
        local admin_port="${!admin_port_var:-}"
        
        # Check DS instance status using proper authentication
        echo "Checking DS $instance status..."
        local status_output
        if [[ -n "$admin_port" ]] && status_output=$("$ds_dir/bin/status" \
            --bindDN "$DS_ADMIN_DN" \
            --bindPassword "$DEFAULT_PASSWORD" \
            --hostname localhost \
            --port "$admin_port" \
            --trustAll \
            --no-prompt 2>&1); then
            
            if echo "$status_output" | grep -q -E "(Server )?Run [Ss]tatus.*:.*Started"; then
                echo "✅ DS $instance is running and responding"
                ((ready_instances++))
            else
                echo "⚠️ DS $instance admin connection succeeded but status unclear"
                echo "   Status output: $(echo "$status_output" | head -2)"
                # Still count as running if we can connect
                ((ready_instances++))
            fi
        else
            echo "❌ DS $instance is not responding to admin status check"
            echo "   Admin port: $admin_port, Status output: $(echo "$status_output" | head -1)"
        fi
        
        # Additional port check for double validation
        local port_var="DS_$(echo $instance | tr '[:lower:]' '[:upper:]')_SERVER_LDAPS_PORT"
        if [[ "$instance" == "config" ]]; then
            port_var="DS_AMCONFIG_SERVER_LDAPS_PORT"
        fi
        local port="${!port_var:-}"
        if [[ -n "$port" ]] && netstat -tuln 2>/dev/null | grep -q ":$port "; then
            echo "✅ DS $instance port $port is listening"
        else
            echo "❌ DS $instance port $port is not listening"
            ((ready_instances--)) # Decrement if port check fails
        fi
    done
    
    echo "Ready instances: $ready_instances/3"
    
    if [[ $ready_instances -eq 3 ]]; then
        echo "✅ All DS instances (3/3) are ready for AM deployment"
        return 0
    else
        echo "❌ Only $ready_instances/3 DS instances are ready. Cannot proceed to AM deployment."
        return 1
    fi
}

# Run the test
test_validate_ds_readiness