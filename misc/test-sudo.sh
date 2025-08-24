#!/bin/bash

echo "=== Sudo Configuration Test ==="
echo "Current user: $(whoami)"
echo "User groups: $(groups)"
echo ""

echo "Testing passwordless sudo..."
echo "1. Testing 'sudo -n true':"
if sudo -n true 2>/dev/null; then
    echo "   ✅ PASS - passwordless sudo works"
else
    echo "   ❌ FAIL - passwordless sudo failed"
    echo "   Error output:"
    sudo -n true 2>&1 | sed 's/^/      /'
fi

echo ""
echo "2. Testing 'sudo -n whoami':"
if result=$(sudo -n whoami 2>/dev/null); then
    echo "   ✅ PASS - result: $result"
else
    echo "   ❌ FAIL - whoami test failed"
    echo "   Error output:"
    sudo -n whoami 2>&1 | sed 's/^/      /'
fi

echo ""
echo "3. Checking sudoers configuration:"
echo "   Current sudoers rules for $(whoami):"
sudo grep -E "^$(whoami)|^%.*$(whoami)" /etc/sudoers /etc/sudoers.d/* 2>/dev/null | sed 's/^/      /' || echo "      No specific rules found"

echo ""
echo "4. Testing sudo timestamp:"
sudo -l 2>/dev/null | head -5 | sed 's/^/      /'

echo ""
echo "5. Manual sudo test (will prompt for password if needed):"
echo "   Running: sudo echo 'Manual test successful'"
sudo echo "Manual test successful"