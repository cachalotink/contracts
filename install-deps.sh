#!/usr/bin/env bash
# Installs the exact library versions the contracts were built and tested with.
set -euo pipefail
forge install \
  foundry-rs/forge-std@v1.18.0 \
  OpenZeppelin/openzeppelin-contracts@v5.7.0 \
  Vectorized/solady@v0.1.27 \
  Uniswap/v4-periphery@1e1d8e9a8cc18ff82c88754e02f7740e83f11b73
