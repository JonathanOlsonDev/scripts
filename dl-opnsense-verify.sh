#!/bin/bash

# Script to download, verify signatures with OpenSSL, and check hashes for OPNsense 25.1 files
# Based on OPNsense documentation: https://docs.opnsense.org/manual/install.html#download-and-verification

# TODO:
# Make commandline parm for file list and for passing in a mirror.

# Base URL for the mirror
MIRROR="https://www.mirrorservice.org/sites/opnsense.org/releases/mirror"
FALLBACK_MIRROR="https://mirror.ihost.md/opnsense/releases/mirror"

# Firefox Linux User Agent
USER_AGENT="Mozilla/5.0 (X11; Linux x86_64; rv:138.0) Gecko/20100101 Firefox/138.0"

# Files to download
FILES=(
    "OPNsense-25.1.pub"
    "OPNsense-25.1.pub.sig"
    "OPNsense-25.1-checksums-amd64.sha256"
    "OPNsense-25.1-checksums-amd64.sha256.sig"
    "OPNsense-25.1-dvd-amd64.iso.sig"
    "OPNsense-25.1-dvd-amd64.iso.bz2"
)

# Expected minimum file sizes (in bytes) to detect invalid downloads
declare -A MIN_SIZES=(
    ["OPNsense-25.1.pub"]=800
    ["OPNsense-25.1.pub.sig"]=300
    ["OPNsense-25.1-checksums-amd64.sha256"]=100
    ["OPNsense-25.1-checksums-amd64.sha256.sig"]=300
    ["OPNsense-25.1-dvd-amd64.iso.sig"]=300
    ["OPNsense-25.1-dvd-amd64.iso.bz2"]=100000000  # ~100 MB minimum
)

# Ensure required tools are installed
for cmd in curl openssl bzip2 sha256sum; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "Error: $cmd is required but not installed."
        exit 1
    fi
done

# Create a temporary directory for downloads
TEMP_DIR=$(mktemp -d)
cd "$TEMP_DIR" || exit 1
echo "Working in temporary directory: $TEMP_DIR"

# Function to download files
download_files() {
    local mirror_url=$1
    echo "Downloading files from $mirror_url with User-Agent: $USER_AGENT..."
    for file in "${FILES[@]}"; do
        echo "Downloading $file..."
        if ! curl -L -A "$USER_AGENT" -o "$file" "$mirror_url/$file"; then
            echo "Error: Failed to download $file"
            return 1
        fi
        # Check file size
        size=$(stat -c %s "$file" 2>/dev/null || stat -f %z "$file")
        min_size=${MIN_SIZES[$file]}
        if [ "$size" -lt "$min_size" ]; then
            echo "Error: $file is too small ($size bytes, expected at least $min_size bytes)"
            return 1
        fi
        # Check for HTML error page
        if grep -qi "404 Not Found" "$file"; then
            echo "Error: $file is an HTML 404 error page"
            return 1
        fi
    done
    return 0
}

# Try primary mirror, fall back to alternative if it fails
if ! download_files "$MIRROR"; then
    echo "Primary mirror failed, trying fallback mirror: $FALLBACK_MIRROR"
    rm -f "${FILES[@]}"  # Clean up any partial downloads
    if ! download_files "$FALLBACK_MIRROR"; then
        echo "Error: Fallback mirror also failed. Please check the mirror URLs or try another mirror from https://opnsense.org/download/"
        exit 1
    fi
fi

# Step 1: Verify the public key signature
echo "Verifying public key signature (OPNsense-25.1.pub.sig)..."
openssl base64 -d -in OPNsense-25.1.pub.sig -out /tmp/pub.sig
if ! openssl dgst -sha256 -verify OPNsense-25.1.pub -signature /tmp/pub.sig OPNsense-25.1.pub; then
    echo "Error: Public key signature verification failed"
    exit 1
fi
echo "Public key signature verified successfully"

# Step 2: Verify the checksum file signature
echo "Verifying checksum file signature (OPNsense-25.1-checksums-amd64.sha256.sig)..."
openssl base64 -d -in OPNsense-25.1-checksums-amd64.sha256.sig -out /tmp/checksum.sig
if ! openssl dgst -sha256 -verify OPNsense-25.1.pub -signature /tmp/checksum.sig OPNsense-25.1-checksums-amd64.sha256; then
    echo "Error: Checksum file signature verification failed"
    exit 1
fi
echo "Checksum file signature verified successfully"

# Step 3: Verify the SHA256 hash of the compressed ISO
echo "Verifying SHA256 hash of OPNsense-25.1-dvd-amd64.iso.bz2..."
# Extract the expected hash from the checksum file
EXPECTED_HASH=$(grep "OPNsense-25.1-dvd-amd64.iso.bz2" OPNsense-25.1-checksums-amd64.sha256 | awk '{print $4}')
if [ -z "$EXPECTED_HASH" ]; then
    echo "Error: Could not find expected hash for OPNsense-25.1-dvd-amd64.iso.bz2 in checksum file"
    exit 1
fi

# Compute the actual hash
ACTUAL_HASH=$(sha256sum OPNsense-25.1-dvd-amd64.iso.bz2 | awk '{print $1}')
if [ "$ACTUAL_HASH" != "$EXPECTED_HASH" ]; then
    echo "Error: SHA256 hash verification failed"
    echo "Expected: $EXPECTED_HASH"
    echo "Got: $ACTUAL_HASH"
    exit 1
fi
echo "SHA256 hash verified successfully"

# Step 4: Decompress the ISO file
echo "Decompressing OPNsense-25.1-dvd-amd64.iso.bz2..."
if ! bzip2 -d OPNsense-25.1-dvd-amd64.iso.bz2; then
    echo "Error: Failed to decompress ISO file"
    exit 1
fi
echo "ISO file decompressed successfully"

# Step 5: Verify the decompressed ISO signature
echo "Verifying decompressed ISO signature (OPNsense-25.1-dvd-amd64.iso.sig)..."
openssl base64 -d -in OPNsense-25.1-dvd-amd64.iso.sig -out /tmp/iso.sig
if ! openssl dgst -sha256 -verify OPNsense-25.1.pub -signature /tmp/iso.sig OPNsense-25.1-dvd-amd64.iso; then
    echo "Error: Decompressed ISO signature verification failed"
    exit 1
fi
echo "Decompressed ISO signature verified successfully"

echo "All verifications completed successfully!"
echo "Decompressed ISO is ready: $TEMP_DIR/OPNsense-25.1-dvd-amd64.iso"

# Clean up temporary signature files
#rm -f /tmp/pub.sig /tmp/checksum.sig /tmp/iso.sig

# Clean up (optional, commented out to keep files for inspection)
# echo "Cleaning up temporary directory..."
# cd - || exit 1
# rm -rf "$TEMP_DIR"

exit 0
