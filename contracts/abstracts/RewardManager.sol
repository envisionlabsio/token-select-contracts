// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ITokenSelectFactory} from "../interfaces/ITokenSelectFactory.sol";
import {MigrationManager} from "./MigrationManager.sol";
import {PresaleMath} from "../libraries/PresaleMath.sol";

/**
 * @title RewardManager
 * @dev Abstract contract handling trading fee rewards and claiming functionality
 */
abstract contract RewardManager is MigrationManager {
    
    // Reward balance tracking (fees accumulated in this contract)
    uint256 public availableCreatorETHRewards;
    uint256 public availableCreatorTokenRewards;
    uint256 public availableReferrerETHRewards;
    uint256 public availableReferrerTokenRewards;
    uint256 public availableContributorETHRewards;
    uint256 public availableContributorTokenRewards;

    // Total fees collected by category
    uint256 public totalCreatorETHFeesCollected;
    uint256 public totalCreatorTokenFeesCollected;
    uint256 public totalReferrerETHFeesCollected;
    uint256 public totalReferrerTokenFeesCollected;
    uint256 public totalContributorETHFeesCollected;
    uint256 public totalContributorTokenFeesCollected;
    
    // Reward tracking checkpoints
    uint256 internal creatorLastETHClaimCheckpoint;
    uint256 internal creatorLastTokenClaimCheckpoint;
    uint256 internal referrerLastETHClaimCheckpoint;
    uint256 internal referrerLastTokenClaimCheckpoint;
    
    mapping(address => uint256) internal lastETHClaimCheckpoint;
    mapping(address => uint256) internal lastTokenClaimCheckpoint;

    /**
     * @dev Allow eligible parties to claim their share of trading fees
     */
    function claimRewards() external nonReentrant {
        // Must be after migration
        if (!migrationCompleted || liquidityPositionTokenId == 0) revert NotReadyForMigration();
        
        // Check if caller is eligible
        bool isCreator = (msg.sender == creator);
        bool isReferrer = (msg.sender == referrer && referrer != address(0));
        bool isContributor = (contributions[msg.sender] > 0);
        
        if (!isCreator && !isReferrer && !isContributor) revert NotEligibleForRewards();
        
        // Collect new fees if the collector works; recorded balances are paid either way
        try this.collectFees() {} catch { emit FeeCollectionFailed(); }
        
        // Handle claim based on caller type
        // Each role reports whether it paid. Revert only if NO role had anything, so a zero in
        // one category can never roll back another category's legit payout.
        bool paidAny;
        if (isCreator && _claimCreatorRewards()) paidAny = true;
        if (isReferrer && _claimReferrerRewards()) paidAny = true;
        if (isContributor && _claimContributorRewards(msg.sender)) paidAny = true;

        if (!paidAny) revert NoRewardsAvailable();
    }

    /**
     * @dev Allow eligible parties to claim their share of trading fees (called by factory)
     */
    function claimRewardsFor(address user) external nonReentrant onlyFactory {
        // Must be after migration
        if (!migrationCompleted || liquidityPositionTokenId == 0) revert NotReadyForMigration();
        
        // Check if USER is eligible
        bool isCreator = (user == creator);
        bool isReferrer = (user == referrer && referrer != address(0));
        bool isContributor = (contributions[user] > 0);
        
        if (!isCreator && !isReferrer && !isContributor) revert NotEligibleForRewards();
        
        // Collect new fees if the collector works; recorded balances are paid either way
        try this.collectFees() {} catch { emit FeeCollectionFailed(); }
        
        // Handle claim based on user type
        // Each role reports whether it paid. Revert only if NO role had anything, so a zero in
        // one category can never roll back another category's legit payout.
        bool paidAny;
        if (isCreator && _claimCreatorRewards()) paidAny = true;
        if (isReferrer && _claimReferrerRewards()) paidAny = true;
        if (isContributor && _claimContributorRewards(user)) paidAny = true;

        if (!paidAny) revert NoRewardsAvailable();
    }

    /**
     * @dev Collect and record new fees. External so the claims can call it inside a try/catch;
     *      only the token itself can call it.
     */
    function collectFees() external {
        if (msg.sender != address(this)) revert OnlySelf();
        _collectAndUpdateFees();
    }

    /**
     * @dev Collect and record new fees without paying anyone out. Open to anyone, so the holder fee
     *      share can be settled without waiting for a claim.
     */
    function syncFees() external nonReentrant {
        if (!migrationCompleted || liquidityPositionTokenId == 0) revert NotReadyForMigration();
        _collectAndUpdateFees();
    }

    /**
     * @dev Collect fees from factory and update internal balances
     */
    function _collectAndUpdateFees() internal {
        // Record balances before factory call
        uint256 ethBefore = address(this).balance;
        uint256 tokensBefore = balanceOf(address(this));
    
        (
            uint256 originalETH,
            uint256 originalTokens,
            uint256 netETHSent,
            uint256 netTokensSent
        ) = ITokenSelectFactory(factory).collectAndTransferFees(
            liquidityPositionTokenId, 
            serviceChargeRate,
            holderFeeRate
        );
        
        // Verify amounts received match returned values
        if (address(this).balance - ethBefore != netETHSent) revert ETHAmountMismatch();
        if (balanceOf(address(this)) - tokensBefore != netTokensSent) revert TokenAmountMismatch();

        // The service and holder shares never reach the token. The two checks above pin `net` to what
        // actually arrived; these pin `gross` to `net` using this token's own immutable rates, so the
        // values fed to _calculateInternalSplits can't be inflated independently of the transfer
        uint256 holderETH = (originalETH * holderFeeRate) / BASIS_POINTS;
        uint256 holderTokens = (originalTokens * holderFeeRate) / BASIS_POINTS;
        if (netETHSent != originalETH - (originalETH * serviceChargeRate) / BASIS_POINTS - holderETH) revert ETHAmountMismatch();
        if (netTokensSent != originalTokens - (originalTokens * serviceChargeRate) / BASIS_POINTS - holderTokens) revert TokenAmountMismatch();

        (
            uint256 creatorETH,
            uint256 creatorTokens,
            uint256 referrerETH,
            uint256 referrerTokens,
            uint256 contributorETH,
            uint256 contributorTokens
        ) = _calculateInternalSplits(originalETH, originalTokens);

        // The holders' share went from the factory straight to the holder fee address, so it comes out
        // of the contributors' remainder
        contributorETH -= holderETH;
        contributorTokens -= holderTokens;
        
        // Update category-specific balances
        availableCreatorETHRewards += creatorETH;
        availableCreatorTokenRewards += creatorTokens;
        availableReferrerETHRewards += referrerETH;
        availableReferrerTokenRewards += referrerTokens;
        availableContributorETHRewards += contributorETH;
        availableContributorTokenRewards += contributorTokens;
        
        // Update totals for checkpoint calculations
        totalCreatorETHFeesCollected += creatorETH;
        totalCreatorTokenFeesCollected += creatorTokens;
        totalReferrerETHFeesCollected += referrerETH;
        totalReferrerTokenFeesCollected += referrerTokens;
        totalContributorETHFeesCollected += contributorETH;
        totalContributorTokenFeesCollected += contributorTokens;
        
        emit FeesCollected(netETHSent, netTokensSent);
    }

    /**
    * @dev Calculate internal fee splits 
    * @param totalETH Total ETH after service charge
    * @param totalTokens Total tokens after service charge
    */
    function _calculateInternalSplits(
        uint256 totalETH,
        uint256 totalTokens
    ) internal view returns (
        uint256 creatorETH,
        uint256 creatorTokens,
        uint256 referrerETH,
        uint256 referrerTokens,
        uint256 contributorETH,
        uint256 contributorTokens
    ) {
        if (referrer == address(0)) {
            // No referrer
            creatorETH = (totalETH * creatorFeeNoReferrer) / BASIS_POINTS;
            creatorTokens = (totalTokens * creatorFeeNoReferrer) / BASIS_POINTS;

            uint256 serviceETH = (totalETH * serviceChargeRate) / BASIS_POINTS;
            uint256 serviceTokens = (totalTokens * serviceChargeRate) / BASIS_POINTS;
            
            contributorETH = totalETH - creatorETH - serviceETH;
            contributorTokens = totalTokens - creatorTokens - serviceTokens;
            
            referrerETH = 0;
            referrerTokens = 0;
        } else {
            // With referrer
            creatorETH = (totalETH * creatorFeeWithReferrer) / BASIS_POINTS;
            creatorTokens = (totalTokens * creatorFeeWithReferrer) / BASIS_POINTS;
            
            referrerETH = (totalETH * referrerFee) / BASIS_POINTS;
            referrerTokens = (totalTokens * referrerFee) / BASIS_POINTS;

            uint256 serviceETH = (totalETH * serviceChargeRate) / BASIS_POINTS;
            uint256 serviceTokens = (totalTokens * serviceChargeRate) / BASIS_POINTS;
            
            contributorETH = totalETH - creatorETH - referrerETH - serviceETH;
            contributorTokens = totalTokens - creatorTokens - referrerTokens - serviceTokens;
        }
    }

    /**
     * @dev Handle creator reward claims
     */
    function _claimCreatorRewards() internal returns (bool) {
        uint256 ethSinceLastClaim = totalCreatorETHFeesCollected - creatorLastETHClaimCheckpoint;
        uint256 tokensSinceLastClaim = totalCreatorTokenFeesCollected - creatorLastTokenClaimCheckpoint;
        
        // Nothing to pay is not an error: check _claimContributorRewards.
        if (ethSinceLastClaim == 0 && tokensSinceLastClaim == 0) return false;
        if (ethSinceLastClaim > availableCreatorETHRewards) revert InsufficientRewards("Creator ETH");
        if (tokensSinceLastClaim > availableCreatorTokenRewards) revert InsufficientRewards("Creator Tokens");
        
        // Deduct from available pools
        availableCreatorETHRewards -= ethSinceLastClaim;
        availableCreatorTokenRewards -= tokensSinceLastClaim;
        
        // Update checkpoints
        creatorLastETHClaimCheckpoint = totalCreatorETHFeesCollected;
        creatorLastTokenClaimCheckpoint = totalCreatorTokenFeesCollected;
        
        // Transfer to creator
        if (ethSinceLastClaim > 0) {
            (bool success, ) = creator.call{value: ethSinceLastClaim}("");
            if (!success) revert RefundFailed();
        }
        if (tokensSinceLastClaim > 0) {
            _transfer(address(this), creator, tokensSinceLastClaim);
        }
        
        emit RewardsClaimed(creator, ethSinceLastClaim, tokensSinceLastClaim);
        return true;
    }

    /**
     * @dev Handle referrer reward claims
     */
    function _claimReferrerRewards() internal returns (bool) {
        uint256 ethSinceLastClaim = totalReferrerETHFeesCollected - referrerLastETHClaimCheckpoint;
        uint256 tokensSinceLastClaim = totalReferrerTokenFeesCollected - referrerLastTokenClaimCheckpoint;
        
        // Nothing to pay is not an error: check _claimContributorRewards.
        if (ethSinceLastClaim == 0 && tokensSinceLastClaim == 0) return false;
        if (ethSinceLastClaim > availableReferrerETHRewards) revert InsufficientRewards("Referrer ETH");
        if (tokensSinceLastClaim > availableReferrerTokenRewards) revert InsufficientRewards("Referrer Tokens");
        
        // Deduct from available pools
        availableReferrerETHRewards -= ethSinceLastClaim;
        availableReferrerTokenRewards -= tokensSinceLastClaim;
        
        // Update checkpoints
        referrerLastETHClaimCheckpoint = totalReferrerETHFeesCollected;
        referrerLastTokenClaimCheckpoint = totalReferrerTokenFeesCollected;
        
        // Transfer to referrer
        if (ethSinceLastClaim > 0) {
            (bool success, ) = referrer.call{value: ethSinceLastClaim}("");
            if (!success) revert RefundFailed();
        }
        if (tokensSinceLastClaim > 0) {
            _transfer(address(this), referrer, tokensSinceLastClaim);
        }
        
        emit RewardsClaimed(referrer, ethSinceLastClaim, tokensSinceLastClaim);
        return true;
    }

    /**
     * @dev Handle contributor reward claims
     */
    function _claimContributorRewards(address user) internal returns (bool) {
        // Only contributors can claim contributor rewards
        if (contributions[user] == 0) revert NoContribution();

        // Calculate user's reward share
        uint256 poolETHAmount = totalContributorETHFeesCollected - lastETHClaimCheckpoint[user];
        uint256 poolTokenAmount = totalContributorTokenFeesCollected - lastTokenClaimCheckpoint[user];

        // This matches how PresaleMath computes presale allocations
        uint256 userETHReward = (poolETHAmount * contributions[user]) / totalRaised;
        uint256 userTokenReward = (poolTokenAmount * contributions[user]) / totalRaised;

        // Nothing to pay is not an error here: the caller decides, so that a zero in one role
        // cannot revert a claim that another role would have paid out
        if (userETHReward == 0 && userTokenReward == 0) return false;
        if (userETHReward > availableContributorETHRewards) revert InsufficientRewards("Contributor ETH");
        if (userTokenReward > availableContributorTokenRewards) revert InsufficientRewards("Contributor Tokens");
        
        // Deduct from available pools
        availableContributorETHRewards -= userETHReward;
        availableContributorTokenRewards -= userTokenReward;
        
        // Update user's checkpoints. A leg that rounds to nothing keeps accumulating instead of
        // being written off
        if (userETHReward > 0) lastETHClaimCheckpoint[user] = totalContributorETHFeesCollected;
        if (userTokenReward > 0) lastTokenClaimCheckpoint[user] = totalContributorTokenFeesCollected;
        
        // Transfer to contributor
        if (userETHReward > 0) {
            (bool success, ) = user.call{value: userETHReward}("");
            if (!success) revert RefundFailed();
        }
        if (userTokenReward > 0) {
            _transfer(address(this), user, userTokenReward);
        }
        
        emit RewardsClaimed(user, userETHReward, userTokenReward);
        return true;
    }

    /**
     * @dev Get user's pending rewards across all their roles (creator, referrer, contributor)
     */
    function getPendingRewards(address user) external view returns (uint256 ethReward, uint256 tokenReward) {
        // Must be after migration and have liquidity position
        if (!migrationCompleted || liquidityPositionTokenId == 0) {
            return (0, 0);
        }
        
        // Check user's roles
        bool isCreator = (user == creator);
        bool isReferrer = (user == referrer && referrer != address(0));
        bool isContributor = (contributions[user] > 0);
        
        // If user has no eligible roles, return 0
        if (!isCreator && !isReferrer && !isContributor) {
            return (0, 0);
        }
        
        uint256 totalETHReward = 0;
        uint256 totalTokenReward = 0;
        
        // Calculate creator rewards if applicable
        if (isCreator) {
            uint256 creatorETHPending = totalCreatorETHFeesCollected - creatorLastETHClaimCheckpoint;
            uint256 creatorTokenPending = totalCreatorTokenFeesCollected - creatorLastTokenClaimCheckpoint;
            
            totalETHReward += creatorETHPending;
            totalTokenReward += creatorTokenPending;
        }
        
        // Calculate referrer rewards if applicable
        if (isReferrer) {
            uint256 referrerETHPending = totalReferrerETHFeesCollected - referrerLastETHClaimCheckpoint;
            uint256 referrerTokenPending = totalReferrerTokenFeesCollected - referrerLastTokenClaimCheckpoint;
            
            totalETHReward += referrerETHPending;
            totalTokenReward += referrerTokenPending;
        }
        
        // Calculate contributor rewards if applicable
        if (isContributor) {
            // Calculate contributor pool rewards since last claim
            uint256 contributorETHSinceLastClaim = totalContributorETHFeesCollected - lastETHClaimCheckpoint[user];
            uint256 contributorTokenSinceLastClaim = totalContributorTokenFeesCollected - lastTokenClaimCheckpoint[user];

            // Must mirror _claimContributorRewards exactly (single full-precision step), or this
            // view would report amounts that claiming does not actually pay
            uint256 contributorETHReward = (contributorETHSinceLastClaim * contributions[user]) / totalRaised;
            uint256 contributorTokenReward = (contributorTokenSinceLastClaim * contributions[user]) / totalRaised;

            totalETHReward += contributorETHReward;
            totalTokenReward += contributorTokenReward;
        }
        
        return (totalETHReward, totalTokenReward);
    }

}