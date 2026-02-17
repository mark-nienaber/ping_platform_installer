#!/bin/bash
#
# Password Hash Testing Script for DS_IDREPO_SERVER
# Uses ForgeRock DS tools with LDAPS secure binding
#
# This script helps test if a hashed password from another server
# can be understood by this DS instance.
#
# Usage: ./password_hash_test.sh [command]
# Commands: export, modify, bind, delete
#

# Source the platform config for DS settings
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/../platformconfig.env" 2>/dev/null || true

# DS Connection Settings
DS_HOST="${DS_IDREPO_SERVER:-idrepo1.example.com}"
DS_PORT="${DS_IDREPO_SERVER_LDAPS_PORT:-2636}"
ADMIN_DN="${DS_ADMIN_DN:-cn=Directory Manager}"
ADMIN_PASSWORD="${DS_ADMIN_PASSWORD:-password}"

# DS Tools path
DS_BIN="/ping/ds/idrepo/opendj/bin"
LDAPMODIFY="${DS_BIN}/ldapmodify"
LDAPSEARCH="${DS_BIN}/ldapsearch"
LDAPDELETE="${DS_BIN}/ldapdelete"

# Certificate/Truststore settings
TRUSTSTORE_PATH="${AM_TRUSTSTORE:-/ping/am/security/keystores/truststore}"
TRUSTSTORE_PASSWORD="${TRUSTSTORE_PASSWORD:-changeit}"

# SSL Options
SSL_OPTS="--useSsl --trustAll"

# Base DN for users (IDM managed users)
BASE_DN="ou=people,ou=identities"

# Output files
EXPORTED_LDIF="${SCRIPT_DIR}/exported_user.ldif"
MODIFIED_LDIF="${SCRIPT_DIR}/modify_password.ldif"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

print_header() {
    echo ""
    echo "============================================"
    echo "$1"
    echo "============================================"
}

# Get user DN by uid
get_user_dn() {
    local uid="$1"
    ${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D "${ADMIN_DN}" -w "${ADMIN_PASSWORD}" -b "${BASE_DN}" "(uid=${uid})" dn 2>/dev/null | grep "^dn:" | sed 's/^dn: //'
}

# STEP 1: Export the user to see password hash
export_user() {
    if [[ -z "$1" ]]; then
        echo "Usage: $0 export <uid>"
        echo "Example: $0 export testuser1"
        return 1
    fi

    local uid="$1"
    print_header "Exporting User: ${uid}"

    echo "Searching for user in: ${BASE_DN}"
    echo "Exporting to: ${EXPORTED_LDIF}"
    echo ""
    echo "Command:"
    echo -e "${YELLOW}${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D \"${ADMIN_DN}\" -w \"${ADMIN_PASSWORD}\" -b \"${BASE_DN}\" \"(uid=${uid})\" \"*\" userPassword${NC}"
    echo ""

    ${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D "${ADMIN_DN}" -w "${ADMIN_PASSWORD}" -b "${BASE_DN}" "(uid=${uid})" "*" userPassword > ${EXPORTED_LDIF}
    if [[ $? -eq 0 ]]; then
        echo -e "${GREEN}User exported successfully!${NC}"
        echo ""
        echo "Exported LDIF contents:"
        echo "------------------------"
        cat ${EXPORTED_LDIF}
        echo ""
        echo "Password hash value:"
        grep -i "userPassword:" ${EXPORTED_LDIF} || echo "Password not found or in base64 format (userPassword::)"

        # Extract and store the DN for other operations
        USER_DN=$(grep "^dn:" ${EXPORTED_LDIF} | head -1 | sed 's/^dn: //')
        if [[ -n "${USER_DN}" ]]; then
            echo ""
            echo "User DN: ${USER_DN}"
            echo "${USER_DN}" > "${SCRIPT_DIR}/.last_user_dn"
        fi
    else
        echo -e "${RED}Failed to export user.${NC}"
    fi
}

# STEP 2: Create LDIF to modify password hash
create_modify_ldif() {
    if [[ -z "$1" ]]; then
        # Try to use last exported user DN
        if [[ -f "${SCRIPT_DIR}/.last_user_dn" ]]; then
            USER_DN=$(cat "${SCRIPT_DIR}/.last_user_dn")
            echo "Using last exported user DN: ${USER_DN}"
        else
            echo "Usage: $0 create_modify <uid>"
            echo "Or run 'export' first to set the user DN"
            return 1
        fi
    else
        local uid="$1"
        USER_DN=$(get_user_dn "${uid}")
        if [[ -z "${USER_DN}" ]]; then
            echo -e "${RED}User not found: ${uid}${NC}"
            return 1
        fi
    fi

    print_header "Creating LDIF to Modify Password Hash"

    cat << 'EOF'
Common password hash formats:
-----------------------------
SSHA:              {SSHA}base64encodedvalue
SSHA256:           {SSHA256}base64encodedvalue
SSHA512:           {SSHA512}base64encodedvalue
PBKDF2-HMAC-SHA256: {PBKDF2-HMAC-SHA256}iterations:base64data
BCRYPT:            {BCRYPT}$2a$10$...
SHA:               {SHA}base64encodedvalue
SMD5:              {SMD5}base64encodedvalue

Replace the userPassword value below with your hash from another server
EOF

    echo ""
    echo "Creating modify LDIF for: ${USER_DN}"

    cat > ${MODIFIED_LDIF} << EOF
# LDIF to modify password hash
# User DN: ${USER_DN}
#
# Replace the userPassword value with your hashed password from another server

dn: ${USER_DN}
changetype: modify
replace: userPassword
userPassword: {PBKDF2-HMAC-SHA256}REPLACE_WITH_YOUR_HASH_VALUE
EOF

    echo -e "${GREEN}Created: ${MODIFIED_LDIF}${NC}"
    echo ""
    echo "Edit this file and replace the userPassword value with your actual hash."
    echo ""
    echo "To apply the modification, run:"
    echo -e "${YELLOW}$0 modify${NC}"
}

# STEP 3: Apply password hash modification
apply_modification() {
    print_header "Applying Password Hash Modification"

    if [[ ! -f "${MODIFIED_LDIF}" ]]; then
        echo -e "${RED}Modify LDIF not found: ${MODIFIED_LDIF}${NC}"
        echo "Run 'create_modify' first."
        return 1
    fi

    echo "Modifying password using: ${MODIFIED_LDIF}"
    echo ""
    echo "LDIF contents:"
    echo "------------------------"
    cat ${MODIFIED_LDIF}
    echo "------------------------"
    echo ""
    echo "Command:"
    echo -e "${YELLOW}${LDAPMODIFY} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D \"${ADMIN_DN}\" -w \"${ADMIN_PASSWORD}\" -f ${MODIFIED_LDIF}${NC}"
    echo ""

    ${LDAPMODIFY} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D "${ADMIN_DN}" -w "${ADMIN_PASSWORD}" -f ${MODIFIED_LDIF}
    if [[ $? -eq 0 ]]; then
        echo -e "${GREEN}Password hash modified successfully!${NC}"
    else
        echo -e "${RED}Failed to modify password.${NC}"
    fi
}

# STEP 4: Test bind with known password
test_bind() {
    if [[ -z "$1" || -z "$2" ]]; then
        echo "Usage: $0 bind <uid> <password_to_test>"
        echo "Example: $0 bind testuser1 'MyPassword123'"
        return 1
    fi

    local uid="$1"
    local test_password="$2"

    print_header "Testing Bind for User: ${uid}"

    # Get user DN
    USER_DN=$(get_user_dn "${uid}")
    if [[ -z "${USER_DN}" ]]; then
        echo -e "${RED}User not found: ${uid}${NC}"
        return 1
    fi

    echo "User DN: ${USER_DN}"
    echo "Testing with password: ${test_password}"
    echo ""
    echo "Command:"
    echo -e "${YELLOW}${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D \"${USER_DN}\" -w \"${test_password}\" -b \"${USER_DN}\" -s base \"(objectClass=*)\" dn${NC}"
    echo ""

    ${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D "${USER_DN}" -w "${test_password}" -b "${USER_DN}" -s base "(objectClass=*)" dn 2>&1
    if [[ $? -eq 0 ]]; then
        echo ""
        echo -e "${GREEN}SUCCESS! Bind successful - password hash is compatible!${NC}"
    else
        echo ""
        echo -e "${RED}FAILED! Bind failed - password hash may not be compatible or password is incorrect.${NC}"
    fi
}

# List users
list_users() {
    print_header "Listing Users in ${BASE_DN}"
    echo ""
    echo "Command:"
    echo -e "${YELLOW}${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D \"${ADMIN_DN}\" -w \"${ADMIN_PASSWORD}\" -b \"${BASE_DN}\" \"(uid=*)\" uid mail cn${NC}"
    echo ""

    ${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D "${ADMIN_DN}" -w "${ADMIN_PASSWORD}" -b "${BASE_DN}" "(uid=*)" uid mail cn
}

# Show all commands
show_commands() {
    print_header "Password Hash Testing Commands for DS_IDREPO_SERVER"

    echo ""
    echo "DS Server:  ${DS_HOST}:${DS_PORT} (LDAPS)"
    echo "Admin DN:   ${ADMIN_DN}"
    echo "Base DN:    ${BASE_DN}"
    echo "DS Tools:   ${DS_BIN}"
    echo ""

    echo "=== List users ==="
    echo "${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D \"${ADMIN_DN}\" -w \"${ADMIN_PASSWORD}\" -b \"${BASE_DN}\" \"(uid=*)\" uid mail cn"
    echo ""

    echo "=== Export user to see password hash ==="
    echo "${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D \"${ADMIN_DN}\" -w \"${ADMIN_PASSWORD}\" -b \"${BASE_DN}\" \"(uid=<username>)\" \"*\" userPassword"
    echo ""

    echo "=== Modify password hash (edit ${MODIFIED_LDIF} first) ==="
    echo "${LDAPMODIFY} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D \"${ADMIN_DN}\" -w \"${ADMIN_PASSWORD}\" -f ${MODIFIED_LDIF}"
    echo ""

    echo "=== Test bind with known password ==="
    echo "${LDAPSEARCH} -h ${DS_HOST} -p ${DS_PORT} ${SSL_OPTS} -D \"<user_dn>\" -w \"<password>\" -b \"<user_dn>\" -s base \"(objectClass=*)\" dn"
    echo ""

    echo "=== SSL Options ==="
    echo "Current: ${SSL_OPTS}"
    echo ""
    echo "For production, use truststore instead:"
    echo "  --useSsl --trustStorePath \"${TRUSTSTORE_PATH}\" --trustStorePassword \"${TRUSTSTORE_PASSWORD}\""
    echo ""
}

# Main
case "$1" in
    export)
        export_user "$2"
        ;;
    create_modify)
        create_modify_ldif "$2"
        ;;
    modify)
        apply_modification
        ;;
    bind)
        test_bind "$2" "$3"
        ;;
    list)
        list_users
        ;;
    commands)
        show_commands
        ;;
    *)
        echo "Password Hash Testing Script for DS_IDREPO_SERVER"
        echo ""
        echo "Usage: $0 <command> [options]"
        echo ""
        echo "Commands:"
        echo "  list              - List all users"
        echo "  export <uid>      - Export user to see password hash"
        echo "  create_modify [uid] - Create LDIF template for modifying password hash"
        echo "  modify            - Apply password hash modification"
        echo "  bind <uid> <pass> - Test bind with specified password"
        echo "  commands          - Show all commands without executing"
        echo ""
        echo "Configuration:"
        echo "  DS Host:    ${DS_HOST}"
        echo "  DS Port:    ${DS_PORT} (LDAPS)"
        echo "  Base DN:    ${BASE_DN}"
        echo "  Admin DN:   ${ADMIN_DN}"
        echo "  DS Tools:   ${DS_BIN}"
        echo ""
        echo "Example workflow:"
        echo "  1. $0 list                        # See available users"
        echo "  2. $0 export testuser1            # See the current password hash"
        echo "  3. $0 create_modify testuser1     # Create modification template"
        echo "  4. Edit misc/modify_password.ldif with hash from other server"
        echo "  5. $0 modify                      # Apply the new hash"
        echo "  6. $0 bind testuser1 'password'   # Test if bind works"
        ;;
esac
