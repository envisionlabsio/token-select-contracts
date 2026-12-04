// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IUniswapV2Pair} from "../interfaces/IUniswapV2Pair.sol";

/**
 * @title PriceGuard
 * @notice Stops a sale only when the pool has lost value for the seller since the sale was armed:
 *         the token's price in ETH has fallen more than the limit below where it was. A rise is
 *         fine, because the sale then gets more ETH. Uses the Uniswap V2 pair's built-in price
 *         accumulators and reserves.
 */
library PriceGuard {
    /// @dev Cumulative price of the token in ETH, as of now (UniswapV2OracleLibrary).
    function v2Cumulative(address pair, bool tokenIs0) internal view returns (uint256 cumulative) {
        IUniswapV2Pair p = IUniswapV2Pair(pair);
        cumulative = tokenIs0 ? p.price0CumulativeLast() : p.price1CumulativeLast();
        (uint112 r0, uint112 r1, uint32 last) = p.getReserves();
        uint32 nowTs = uint32(block.timestamp);
        if (last != nowTs && r0 != 0 && r1 != 0) {
            unchecked {
                uint32 elapsed = nowTs - last;
                // price0 = reserve1 / reserve0, price1 = reserve0 / reserve1, both UQ112.112
                uint256 price = tokenIs0 ? (uint256(r1) << 112) / r0 : (uint256(r0) << 112) / r1;
                cumulative += price * elapsed;
            }
        }
    }

    /// @dev Average price since `startCumulative` was read, `elapsed` seconds ago. UQ112.112.
    function v2Average(address pair, bool tokenIs0, uint256 startCumulative, uint256 elapsed) internal view returns (uint256) {
        unchecked {
            return (v2Cumulative(pair, tokenIs0) - startCumulative) / elapsed;
        }
    }

    /// @dev Spot price of the token in ETH, UQ112.112.
    function v2Spot(address pair, bool tokenIs0) internal view returns (uint256) {
        (uint112 r0, uint112 r1, ) = IUniswapV2Pair(pair).getReserves();
        if (r0 == 0 || r1 == 0) return 0;
        return tokenIs0 ? (uint256(r1) << 112) / r0 : (uint256(r0) << 112) / r1;
    }

    /**
     * @return ok False when the token's spot price is more than `maxDropBps` below `reference_`,
     *            the price fixed at arming (see MigrationPledge.arm). A rise never blocks the sale.
     *            Liquidity pulled out at an unchanged price is not checked here: the sale then
     *            raises less, and `armedMinEth` refuses it.
     */
    function v2Ok(address pair, bool tokenIs0, uint256 reference_, uint256 maxDropBps) internal view returns (bool ok) {
        uint256 spot = v2Spot(pair, tokenIs0);
        if (reference_ == 0 || spot == 0) return false;
        return spot * 10_000 >= reference_ * (10_000 - maxDropBps);
    }
}
