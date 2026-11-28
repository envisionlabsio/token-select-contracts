// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/**
 * @title PresaleMath
 * @dev Library containing mathematical utilities for presale calculations
 */
library PresaleMath {

    /**
     * @dev Calculate user's share in basis points
     * @param userContribution Amount contributed by user
     * @param totalRaised Total amount raised
     * @param basisPoints Basis points constant
     * @return share User's share in basis points
     */
    function calculateUserShare(
        uint256 userContribution,
        uint256 totalRaised,
        uint256 basisPoints
    ) internal pure returns (uint256 share) {
        if (userContribution == 0 || totalRaised == 0) return 0;
        return (userContribution * basisPoints) / totalRaised;
    }

    /**
     * @dev Calculate user's token allocation based on fixed price
     * @param userContribution Amount contributed by user
     * @param presaleAllocation Total tokens allocated for presale
     * @param targetETHRaise Target ETH amount to raise
     * @return allocation User's token allocation
     */
    function calculateTokenAllocation(
        uint256 userContribution,
        uint256 presaleAllocation,
        uint256 targetETHRaise
    ) internal pure returns (uint256 allocation) {
        if (userContribution == 0 || targetETHRaise == 0) return 0;
        return (userContribution * presaleAllocation) / targetETHRaise;
    }

    /**
     * @dev Calculate migration fee (fixed + percentage)
     * @param totalRaised Total amount raised
     * @param fixedFee Fixed migration fee
     * @param feePercentage Migration fee percentage in basis points
     * @return totalFee Total migration fee amount
     */
    function calculateMigrationFee(
        uint256 totalRaised,
        uint256 fixedFee,
        uint256 feePercentage
    ) internal pure returns (uint256 totalFee) {
        uint256 percentageFee = (totalRaised * feePercentage) / 10000;
        return fixedFee + percentageFee;
    }

    /**
     * @dev Calculate token price in ETH per token (scaled by 1e18)
     * @param targetETHRaise Target ETH amount to raise
     * @param presaleAllocation Total tokens allocated for presale
     * @return price ETH per token (scaled by 1e18)
     */
    function calculateTokenPrice(
        uint256 targetETHRaise,
        uint256 presaleAllocation
    ) internal pure returns (uint256 price) {
        if (presaleAllocation == 0) return 0;
        return (targetETHRaise * 1e18) / presaleAllocation;
    }
}