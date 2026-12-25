#!/bin/bash
# The app promises to work without internet, so fail if anything that could go online is added.
cd "$(dirname "$0")/.." || exit 1
if grep -rnE 'URLSession|NWConnection|NWPathMonitor|import (Network|WebKit|CFNetwork|CloudKit|SafariServices|MultipeerConnectivity)|CFSocket|CFStream|getaddrinfo|\bsocket\(|https?://|isNetworkAccessAllowed = true' \
  App/Sources Core/Sources --include='*.swift'; then
  echo "::error::Networking code found"; exit 1
fi
echo "No networking code."
