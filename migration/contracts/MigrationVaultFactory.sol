// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {MigrationVault} from "./MigrationVault.sol";
import {ILaunchFactory} from "./interfaces/ILaunchFactory.sol";

/**
 * @title MigrationVaultFactory
 * @notice Owned by token.select, on Robinhood Chain. Creates each migration's vault at an address
 *         known in advance from a salt, so the pledge contract can be set up to send to it. The
 *         vaults it creates have no owner, and only accept launches from `launchFactory`.
 */
contract MigrationVaultFactory is Ownable2Step {
    address public immutable implementation;
    address public immutable ccipRouter;
    address public immutable weth;
    /// @notice The token.select launch factory every vault from here takes its launch from.
    address public immutable launchFactory;

    mapping(address => bool) public isVault;

    event VaultCreated(address indexed vault, address indexed sourcePledge, address indexed team, bytes32 salt);

    error ZeroAddress();
    error RenounceDisabled();

    constructor(address owner_, address implementation_, address ccipRouter_, address weth_, address launchFactory_) {
        if (
            owner_ == address(0) || implementation_ == address(0) || ccipRouter_ == address(0) || weth_ == address(0)
                || launchFactory_ == address(0)
        ) revert ZeroAddress();
        implementation = implementation_;
        ccipRouter = ccipRouter_;
        weth = weth_;
        launchFactory = launchFactory_;
        _transferOwnership(owner_);
    }

    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    /**
     * @notice Create the vault at `predictVault(salt)`. Its settings can never change.
     * @param team The project's wallet. It must be the pledge contract's initiator, and it must
     *             create the launch itself, because the vault only accepts a launch it created.
     * @param terms Limits the launch must meet, shown to pledgers before they pledge.
     */
    function createVault(bytes32 salt, uint64 sourceChainSelector, address sourcePledge, address team, MigrationVault.Terms calldata terms)
        external
        onlyOwner
        returns (address vault)
    {
        vault = Clones.cloneDeterministic(implementation, salt);
        MigrationVault(payable(vault)).initialize(
            MigrationVault.Config({
                ccipRouter: ccipRouter,
                sourceChainSelector: sourceChainSelector,
                sourcePledge: sourcePledge,
                team: team,
                launchFactory: ILaunchFactory(launchFactory),
                weth: weth,
                terms: terms
            })
        );
        isVault[vault] = true;
        emit VaultCreated(vault, sourcePledge, team, salt);
    }

    function predictVault(bytes32 salt) external view returns (address) {
        return Clones.predictDeterministicAddress(implementation, salt);
    }
}
