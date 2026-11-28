# token.select contracts

Smart contracts for [token.select](https://token.select), the fair-launch token platform on Robinhood Chain (chain ID 4663).

This repository publishes the V2 contract source as deployed and verified on [Robinhood Chain Blockscout](https://robinhoodchain.blockscout.com). It is a public mirror for review. Development happens in a private repository, and the source here matches commit `557eff1b6b972488fbd1d86f73e2a6ce2244fc6b` there.

## Deployed contracts

| Contract | Address |
|---|---|
| TokenSelectFactory (ERC1967 proxy) | `0xA94AA60e9c7f193BF678608D5837F0FD51794635` |
| TokenSelectFactory implementation (V2) | `0x5c684f94b938663382fFbd7efdd6a28757adB62C` |
| TokenSelectDeployer | `0x95b52FABF1DcA7d89D4C21982d7055f9175CF2C9` |
| AllocationValidator (library) | `0x1e6E23137826C6Db5DCB5aE5cC07435411Cfd399` |
| V3MathLib (library) | `0x13a05231b94917746CBa377874149ee7cB14F0e5` |
| $SELECT token | `0xFc39e99e78524d7c891669F70d5aa92aB1041eb6` |

## Build settings

- Solidity 0.8.26 (`v0.8.26+commit.8a97fa7a`)
- Optimizer enabled, 200 runs
- EVM version `paris`
- OpenZeppelin contracts and contracts-upgradeable (v4 API)

## Security

See [SECURITY.md](SECURITY.md) for how to report a vulnerability.
