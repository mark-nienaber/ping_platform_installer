#!/bin/bash

# Check current Java version
echo "Current Java version:"
java -version

# Step 1: Remove existing Java (only if installed via rpm/yum)
echo "Removing existing Java packages..."
sudo dnf remove -y java-*-openjdk java-*-amazon-corretto

# Step 2: Enable EPEL if not already
echo "Enabling EPEL repository..."
sudo dnf install -y epel-release

# Step 3: Install appropriate JDK based on OS
if [[ -f /etc/os-release ]] && grep -q "ID.*amazon" /etc/os-release; then
    echo "Installing Amazon Corretto 21 (Amazon Linux)..."
    sudo dnf install -y --allowerasing java-21-amazon-corretto-devel

    # Set Java 21 as the default for Amazon Corretto
    echo "Setting Amazon Corretto 21 as the default..."
    sudo alternatives --install /usr/bin/java java /usr/lib/jvm/java-21-amazon-corretto.*/bin/java 221
    sudo alternatives --install /usr/bin/javac javac /usr/lib/jvm/java-21-amazon-corretto.*/bin/javac 221
    sudo alternatives --set java /usr/lib/jvm/java-21-amazon-corretto.*/bin/java
    sudo alternatives --set javac /usr/lib/jvm/java-21-amazon-corretto.*/bin/javac
else
    echo "Installing OpenJDK 21 (CentOS/RHEL/Fedora)..."
    sudo dnf install -y --allowerasing java-21-openjdk java-21-openjdk-devel

    # Set Java 21 as the default for OpenJDK
    echo "Setting OpenJDK 21 as the default..."
    sudo alternatives --install /usr/bin/java java /usr/lib/jvm/java-21-openjdk.*/bin/java 221
    sudo alternatives --install /usr/bin/javac javac /usr/lib/jvm/java-21-openjdk.*/bin/javac 221
    sudo alternatives --set java /usr/lib/jvm/java-21-openjdk.*/bin/java
    sudo alternatives --set javac /usr/lib/jvm/java-21-openjdk.*/bin/javac
fi

# Step 5: Confirm installation
echo "Updated Java version:"
java -version

