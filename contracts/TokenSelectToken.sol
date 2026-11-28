// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {RewardManager} from "./abstracts/RewardManager.sol";
import {ITokenSelectToken} from "./interfaces/ITokenSelectToken.sol";
import {PresaleMath} from "./libraries/PresaleMath.sol";


/**
 * @title TokenSelectToken
 * @dev Main token contract that inherits all functionality from abstract contracts
 */
contract TokenSelectToken is RewardManager {

    /**
     * @dev Constructor initializes everything
     * @param params Constructor parameters containing all configurations
     */
    constructor(ITokenSelectToken.ConstructorParams memory params) {

        // Set immutable rates
        serviceChargeRate = params.serviceChargeRate;
        creatorFeeNoReferrer = params.creatorFeeNoReferrer;
        creatorFeeWithReferrer = params.creatorFeeWithReferrer;
        referrerFee = params.referrerFee;
        holderFeeRate = params.holderFeeRate;

        // Set immutable total supply
        initialSupply = params.totalSupply;

        // Listed addresses only until this time; 0 for an open sale
        whitelistEndTime = params.whitelistEndTime;

        // Where every LP position this token mints will live. Never zero: minting to address(0)
        // would revert, but the deploy-time seed happens later in _initializeMigration and a bad
        // value should stop the deployment here rather than part-way through.
        if (params.lpVault == address(0)) revert InvalidLpVault();
        lpVault = params.lpVault;


        // Initialize core presale functionality
        _initializeCore(params);
        
        // Initialize V3 pool and migration setup
        _initializeMigration(params);
    }
}
