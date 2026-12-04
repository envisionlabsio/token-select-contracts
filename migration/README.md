# token.select migration contracts

Contracts that move an existing token's community to a new token.select launch on Robinhood Chain. Holders pledge on the source chain (Base); a vault on Robinhood Chain contributes to the launch.

Source here matches commit `b33987c` in our private repository. Not yet on mainnet for real teams: the addresses below are test deploys used for staging.

## Test deploys

| Chain | Contract | Address |
|---|---|---|
| Base | MigrationPledge (implementation) | `0x1622AE98ad9FefA123c806F79D125Ec20E102C8B` |
| Base | MigrationFactory | `0x30C41c856b000306d4E22aCf2BA35d0aeef2A091` |
| Robinhood Chain | MigrationVault (implementation) | `0x11bfB316b0e6917b4B23927177721193c83897ae` |
| Robinhood Chain | MigrationVaultFactory | `0x9Fb5c5C0dC4AbD8E7241Aa18e9c10B5906fbA965` |

## Build settings

Solidity 0.8.26, optimizer enabled with 200 runs, EVM version `paris`.

## Security

See [SECURITY.md](../SECURITY.md).
