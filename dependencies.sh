#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
git init -q lib/forge-std
git -C lib/forge-std fetch --depth 1 https://github.com/foundry-rs/forge-std.git v1.9.7
git -C lib/forge-std checkout -q --detach FETCH_HEAD
git init -q lib/openzeppelin-contracts
git -C lib/openzeppelin-contracts fetch --depth 1 https://github.com/OpenZeppelin/openzeppelin-contracts.git v5.7.0
git -C lib/openzeppelin-contracts checkout -q --detach FETCH_HEAD
git init -q lib/openzeppelin-contracts-upgradeable
git -C lib/openzeppelin-contracts-upgradeable fetch --depth 1 https://github.com/OpenZeppelin/openzeppelin-contracts-upgradeable.git v5.7.0
git -C lib/openzeppelin-contracts-upgradeable checkout -q --detach FETCH_HEAD
git init -q lib/v4-core
git -C lib/v4-core fetch --depth 1 https://github.com/Uniswap/v4-core.git bea7f6d1c11cd5dc4f0d5151ffa37a1c239feee6
git -C lib/v4-core checkout -q --detach FETCH_HEAD
git init -q lib/v4-periphery
git -C lib/v4-periphery fetch --depth 1 https://github.com/Uniswap/v4-periphery.git c6e4754dab11bd38c6f08ac51c3c868569e93d64
git -C lib/v4-periphery checkout -q --detach FETCH_HEAD
git init -q lib/uniswap-hooks
git -C lib/uniswap-hooks fetch --depth 1 https://github.com/OpenZeppelin/uniswap-hooks.git v1.2.1
git -C lib/uniswap-hooks checkout -q --detach FETCH_HEAD
git init -q lib/solmate
git -C lib/solmate fetch --depth 1 https://github.com/transmissions11/solmate.git 89365b880c4f3c786bdd453d4b8e8fe410344a69
git -C lib/solmate checkout -q --detach FETCH_HEAD
