# Security policy

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub: open the **Security** tab of this repository and choose **Report a vulnerability**. Do not open a public issue.

Include the affected contract and function, the steps or a test that reproduces it, and the impact you expect.

We will acknowledge your report and keep you updated until the issue is resolved.

## Scope

The contracts in this repository as deployed on Robinhood Chain (chain ID 4663). Addresses are listed in the [README](README.md).

## Upgrades

The factory is upgradeable. Upgrades and key settings (treasury, token deployer, migration admin, stream manager, SELECT token, holder fee recipient, guardian) take effect only 24 hours after they are proposed, and a separate guardian multisig can cancel a pending proposal.
