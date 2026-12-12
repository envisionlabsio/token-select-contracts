# token.select migration contracts

Contracts that move an existing token's community to a new token.select launch on Robinhood Chain. Holders pledge on the source chain (Base); a vault on Robinhood Chain contributes to the launch.

Source here matches commit `cf79810` in our private repository. Not yet on mainnet for real teams.

## Changes after HEY Research Lab's review (7 Dec 2026)

- **GHSA-c6hr.** The pledge contract now splits the sale across every pool by token reserve and sets its own minimum when the sale is armed. The initiator can only raise the minimum. A pool whose price has fallen past the limit is left out. The pledged tokens' value at the pre-sale reference prices is sent to the vault with the list. If the ETH bridged is less, the vault only links a launch that streams its community allocation to the vault, enough to cover the shortfall at the launch price and fully vested within 30 days. The vault splits it across pledgers.
- **GHSA-p8wh.** Each vault is created with fixed terms: the largest team and marketing allocation, the largest creator plus holder fee, and the least vesting for team and marketing. `linkLaunch` refuses a launch outside them.
- The launch contracts are unchanged.

## Changes after HEY's re-check (10 Dec 2026)

- **c6hr follow-up.** `arm()` and `sell()` weight each pool by its token reserve at the reference price, not its spot reserve, so a flash loan inside the arm transaction can't move the split or the minimum.
- **p8wh follow-up.** Vault terms gain `maxCommunityBps`. A community allocation that does not stream to the vault must be within it and meet the minimum vesting, whether or not a top-up is due.

## Test deploys

Version at `54b8974` (8 Dec 2026), test wallet owner `0x3200D5eaeF8b7A5D7994f596955e24A967b28005`:

| Chain | Contract | Address |
|---|---|---|
| Base | MigrationPledge (implementation) | `0x083Ae84a5d6Cd9dC8eFF3667318e64E4bB786e8b` |
| Base | MigrationFactory | `0xE6414dde469d9e8aD36DdF5c5e35Eaec0030094D` |
| Robinhood Chain | MigrationVault (implementation) | `0xfdbD556f9b3Cc3e4ABa9342A76d23f15D77c926f` |
| Robinhood Chain | MigrationVaultFactory | `0xa45f2db0861b2c1A64903d9598E95FA428D81AE5` |

Version at `cf79810` (this code, 10 Dec 2026), test deploy owned by deploy wallet `0xBCb9FE12f505650cd1C54A9b0Ab33C5FEDC2065D`. The factories have the same address on both chains:

| Chain | Contract | Address |
|---|---|---|
| Base | MigrationPledge (implementation) | `0x1f420eb53d0c8e744182D1A69DDa6D19519568c1` |
| Base | MigrationFactory | `0x1410a3C3885b6b82b99fa1d8A8dC6b142CB5064c` |
| Robinhood Chain | MigrationVault (implementation) | `0x1f420eb53d0c8e744182D1A69DDa6D19519568c1` |
| Robinhood Chain | MigrationVaultFactory | `0x1410a3C3885b6b82b99fa1d8A8dC6b142CB5064c` |

A live test migration ran on these the same day: pledge and vault `0xFA985e62571A29dbD65544789462B19A35c3fD90` on both chains, sold, bridged, linked to a test launch and contributed. The production deploy, owned by token.select's Safe, will be listed here.

## Keeper automation (12 Dec 2026, this PR)

The team signs twice: `prepare()` to start the sale, and creating the new launch. token.select's keeper (`MigrationFactory.keeper`, set by the owner) may run `arm` and `sell` once the initiator has called `prepare()`; the contract's own minimum and bridge-fee limits bind it exactly as they bind the initiator. `MigrationVault.linkLaunch` is open to anyone: it still only accepts a launch the team's wallet created through the token.select factory, within the vault's terms and deadline. Tested with 19 new unit tests and a two-chain fork run of the whole flow with the real keeper.

Test deploy (not for real teams), owned by deploy wallet `0xF4675f16E42f3DbDa524F6066002D9090dd196B0`, keeper `0x5769FEec949Bb7d86893D7b1Acde4C5E868dC029`. Same addresses on both chains:

| Chain | Contract | Address |
|---|---|---|
| Base | MigrationPledge (implementation) | `0x0771bd22735521B5C6C7616e4d0e3B23eE1826Ae` |
| Base | MigrationFactory | `0xcF1E786d2CDfc0242573d3115FEaF9e7181B988e` |
| Robinhood Chain | MigrationVault (implementation) | `0x0771bd22735521B5C6C7616e4d0e3B23eE1826Ae` |
| Robinhood Chain | MigrationVaultFactory | `0xcF1E786d2CDfc0242573d3115FEaF9e7181B988e` |
