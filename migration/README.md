# token.select migration contracts

Contracts that move an existing token's community to a new token.select launch on Robinhood Chain. Holders pledge on the source chain (Base); a vault on Robinhood Chain contributes to the launch.

Source here matches commit `7648738` in our private repository. Not yet on mainnet for real teams.

## Changes after HEY Research Lab's review (7 Dec 2026)

- **GHSA-c6hr.** The pledge contract now splits the sale across every pool by token reserve and sets its own minimum when the sale is armed. The initiator can only raise the minimum. A pool whose price has fallen past the limit is left out. The pledged tokens' value at the pre-sale reference prices is sent to the vault with the list. If the ETH bridged is less, the vault only links a launch that streams its community allocation to the vault, enough to cover the shortfall at the launch price and fully vested within 30 days. The vault splits it across pledgers.
- **GHSA-p8wh.** Each vault is created with fixed terms: the largest team and marketing allocation, the largest creator plus holder fee, and the least vesting for team and marketing. `linkLaunch` refuses a launch outside them.
- The launch contracts are unchanged.

## Test deploys

Previous version (`b33987c`). New test deploys of this version will be listed here.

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
