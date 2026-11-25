#!/bin/sh
# Builds the cmicrod daemon next to this script.
set -e
cd "$(dirname "$0")"
exec swiftc -O -swift-version 5 cmicrod.swift -o cmicrod
