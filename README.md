# Krakt Launchpad

Official smart contracts for [Krakt](https://krakt.fun) on **Ink mainnet** · Chain ID `57073`

[Solidity source](src) · [Contract ABIs](abi) · [Addresses](#ink-mainnet) · [V2 contracts](https://github.com/kraktdotfun/contracts-v2)

## Contracts

| Directory | Purpose |
| --- | --- |
| [Core](src/core) | Launch tokens, register markets and read market settings |
| [Launch](src/launch) | Calculate opening prices and liquidity ranges |
| [Tokens](src/tokens) | Deploy tokens and track holder rewards |
| [Market](src/market) | Route swaps, manage liquidity and lock tokens |
| [Fees](src/fees) | Account for fees and referrals |
| [Modules](src/modules) | Distribute rewards |
| [Lens](src/lens) | Quote trades and read market and wallet data |
| [Libraries](src/libraries) | Shared types, pricing and pool discovery |

## Ink mainnet

Select an address to view the contract on Ink Explorer.

| Contract | Address |
| --- | --- |
| [KraktFactory](src/core/KraktFactory.sol) | [`0x257de621cfd0cd49abe03005200a61e788e314f5`](https://explorer.inkonchain.com/address/0x257de621cfd0cd49abe03005200a61e788e314f5?tab=contract) |
| [KraktRegistry](src/core/KraktRegistry.sol) | [`0xb88700a8b6e4daf4a062eeb78ae222fb03187b2f`](https://explorer.inkonchain.com/address/0xb88700a8b6e4daf4a062eeb78ae222fb03187b2f?tab=contract) |
| [KraktMarket](src/core/KraktMarket.sol) | [`0xe2bcde55174c5029b88a226743b396ca7cf92f4d`](https://explorer.inkonchain.com/address/0xe2bcde55174c5029b88a226743b396ca7cf92f4d?tab=contract) |
| [KraktHook](src/market/KraktHook.sol) | [`0xdbb6eae350374ab9c6b5fc65f00b8f3532cd60cc`](https://explorer.inkonchain.com/address/0xdbb6eae350374ab9c6b5fc65f00b8f3532cd60cc?tab=contract) |
| [KraktRouter](src/market/KraktRouter.sol) | [`0xb68a4ba9c58656e7d442309eb24ae471cb4607f7`](https://explorer.inkonchain.com/address/0xb68a4ba9c58656e7d442309eb24ae471cb4607f7?tab=contract) |
| [KraktLiquidity](src/market/KraktLiquidity.sol) | [`0xca5d923beaa5396e8802a37e9607b3fa6de54b0a`](https://explorer.inkonchain.com/address/0xca5d923beaa5396e8802a37e9607b3fa6de54b0a?tab=contract) |
| [KraktFeeVault](src/fees/KraktFeeVault.sol) | [`0x95f8227c06157cc136b573f3827e6b340ee1dd77`](https://explorer.inkonchain.com/address/0x95f8227c06157cc136b573f3827e6b340ee1dd77?tab=contract) |
| [KraktReferrals](src/fees/KraktReferrals.sol) | [`0x6a14d756ea209bb849e7d0a4374713579c05df28`](https://explorer.inkonchain.com/address/0x6a14d756ea209bb849e7d0a4374713579c05df28?tab=contract) |
| [KraktRewards](src/modules/KraktRewards.sol) | [`0x7d9e2673adffac7553c9ff5c0fb164c50e610d79`](https://explorer.inkonchain.com/address/0x7d9e2673adffac7553c9ff5c0fb164c50e610d79?tab=contract) |
| [KraktQuoter](src/lens/KraktQuoter.sol) | [`0x1d94b1d3d92885aa643f1f9100b69ccecd845d84`](https://explorer.inkonchain.com/address/0x1d94b1d3d92885aa643f1f9100b69ccecd845d84?tab=contract) |
| [KraktLens](src/lens/KraktLens.sol) | [`0xa2c333f3392653258cb6c2d3de60acbd6db1160f`](https://explorer.inkonchain.com/address/0xa2c333f3392653258cb6c2d3de60acbd6db1160f?tab=contract) |
| [KraktProfileLens](src/lens/KraktProfileLens.sol) | [`0xe632ecacac41338ed913f283aede2a5aafb47617`](https://explorer.inkonchain.com/address/0xe632ecacac41338ed913f283aede2a5aafb47617?tab=contract) |
| [KraktLock](src/market/KraktLock.sol) | [`0x50e8de4ebaac1b86faf3318f123b59087c904944`](https://explorer.inkonchain.com/address/0x50e8de4ebaac1b86faf3318f123b59087c904944?tab=contract) |
| [PoolDiscoveryValuation](src/launch/PoolDiscoveryValuation.sol) | [`0x6d1848e5fe9204a2e7dd0865467e43fe4222d82f`](https://explorer.inkonchain.com/address/0x6d1848e5fe9204a2e7dd0865467e43fe4222d82f?tab=contract) |
| [LaunchCurve](src/launch/LaunchCurve.sol) | [`0x4c60bf95e2badfc1dab9edd8ef7d2438c5aa193b`](https://explorer.inkonchain.com/address/0x4c60bf95e2badfc1dab9edd8ef7d2438c5aa193b?tab=contract) |
| [KraktTokenDeployer](src/tokens/TokenDeployers.sol) | [`0xad309cde589dc7535b072cac6d747920ffa9ee3c`](https://explorer.inkonchain.com/address/0xad309cde589dc7535b072cac6d747920ffa9ee3c?tab=contract) |

## Build

With [Foundry](https://getfoundry.sh/) and Git installed, run from the repository root.

```sh
bash dependencies.sh
forge build
```

Solidity 0.8.26 · Cancun · via IR · 200 optimizer runs
