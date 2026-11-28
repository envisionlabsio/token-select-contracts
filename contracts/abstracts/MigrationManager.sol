// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IWETH} from "../interfaces/IWETH.sol";
import {IUniswapV3Factory} from "../interfaces/IUniswapV3Factory.sol";
import {INonfungiblePositionManager} from "../interfaces/INonfungiblePositionManager.sol";
import {ITokenSelectToken} from "../interfaces/ITokenSelectToken.sol";
import {IUniswapV3Pool} from "../interfaces/IUniswapV3Pool.sol";
import {IUniswapV3SwapCallback} from "../interfaces/IUniswapV3SwapCallback.sol";
import {ILPVault} from "../interfaces/ILPVault.sol";
import {IFactoryTreasury} from "../interfaces/IFactoryTreasury.sol";
import {V3MathLib} from "../libraries/V3MathLib.sol";
import {PresaleMath} from "../libraries/PresaleMath.sol";
import {PresaleCore} from "./PresaleCore.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title MigrationManager
 * @dev Abstract contract handling Uniswap V3 pool creation and liquidity migration.
 */
abstract contract MigrationManager is PresaleCore, IUniswapV3SwapCallback {

    using SafeERC20 for IERC20;

    // Constants
    uint24 public constant POOL_FEE = 10_000; // = 1%
    // Uniswap V3 NonfungiblePositionManager on Robinhood Chain (4663).
    // Must stay identical to TokenSelectFactory.POSITION_MANAGER.
    // weth and uniswapV3Factory are derived from this via WETH9()/factory()
    address public constant POSITION_MANAGER = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;

    // Negligible full-range TOKEN amount seeded into the SELECT pool at deploy purely to make it
    // non-empty so the transfer-lock freezes its price. A full-range position at the extreme tick
    // needs about 18.38 TOKEN for a liquidity of 1.
    uint256 public constant SELECT_PLUG_AMOUNT = 20e18; // 20 TOKEN

    // Max TOKEN a restore swap can spend. The ETH-pool restore in _addWethBidLeg uses TOKEN held back
    // from the ask leg at deploy and burns what it does not use; the SELECT-pool restore in
    // _restoreSelectPool takes it from the SELECT reserve.
    uint256 public constant RESTORE_BUDGET = 1e9; // wei of TOKEN

    // V3 Pool state
    uint256 public liquidityPositionTokenId; // ETH pool WETH bid NFT (added at migrate)
    uint256 public ethAskPositionId;         // ETH pool TOKEN ask NFT (seeded at deploy)
    address public pool;
    address internal weth;
    int24 internal initializedTick;          // presale price tick P* the ETH pool is frozen at

    IUniswapV3Factory internal uniswapV3Factory;
    INonfungiblePositionManager internal positionManager;

    // SELECT/TOKEN pool state
    address public selectToken;
    address public selectTokenPool;
    uint256 public selectPoolReserve;
    bool public selectPoolSeeded;        // true once the SELECT reserve one-sided liquidity is in place

    /**
     * @dev Constructor step: wire up the V3 contracts and CREATE + INITIALIZE both pools at their
     *      frozen prices. No token is minted into the pools here. A mint makes the position manager
     *      call back into this contract's `transferFrom`, which is impossible while the token has no
     *      runtime code yet (mid-construction). The TOKEN legs are seeded immediately afterwards by
     *      `seedInitialLiquidity()`, called by the factory in the same createToken transaction.
     *      Pool creation/initialization make no callback into this contract, so they are safe here.
     * @param params Constructor parameters from factory
     */
    function _initializeMigration(ITokenSelectToken.ConstructorParams memory params) internal {
        // V3-specific assignments
        positionManager = INonfungiblePositionManager(POSITION_MANAGER);
        uniswapV3Factory = IUniswapV3Factory(positionManager.factory());
        weth = positionManager.WETH9();

        uint256 migrationFeeAmount = PresaleMath.calculateMigrationFee(
            params.targetETHRaise,
            params.migrationFee,
            params.migrationFeePercentage
        );
        uint256 liquidityETH = params.targetETHRaise - migrationFeeAmount;

        // Calculate ETH pool tokens (only r% of liquidity goes to ETH pool)
        uint256 effectiveRatio = (params.selectToken == address(0) || params.ethPoolRatioBps >= BASIS_POINTS)
            ? BASIS_POINTS
            : params.ethPoolRatioBps;
        uint256 ethPoolTokens = (liquidityAllocation * effectiveRatio) / BASIS_POINTS;

        // Calculate aligned tick using actual ETH pool amounts
        initializedTick = V3MathLib.calculateAlignedTick(
            uniswapV3Factory,
            POOL_FEE,
            ethPoolTokens,
            liquidityETH,
            address(this),
            weth
        );

        // Strict create + initialize at P*. Reverts if the pool already exists
        pool = _createAndInitPoolStrict(address(this), weth, V3MathLib.getSqrtRatioAtTick(initializedTick));

        // Create + initialize (not yet seed) the SELECT/TOKEN pool if configured and ratio < 100%.
        if (params.ethPoolRatioBps < BASIS_POINTS) {
            _initializeSelectTokenPool(params.selectToken, ethPoolTokens);
        }
    }

    /**
     * @dev Factory-invoked, exactly once, in the same transaction as deployment
     */
    function seedInitialLiquidity() external onlyFactory {
        if (ethAskPositionId != 0) revert AlreadySeeded();
        if (ILPVault(lpVault).FACTORY() != factory) revert InvalidLpVault();

        // ETH pool: seed the one-sided TOKEN "ask" leg (frozen top of the book). TOKEN sits on the
        // side of P* where it is the sole required asset, so this pulls no WETH.
        // RESTORE_BUDGET is left out of the mint and out of the dust burn below.
        (int24 askLower, int24 askUpper) = _ethAskRange();
        uint256 askAmount = _ethPoolTokens() - RESTORE_BUDGET;
        uint256 askUsed;
        (ethAskPositionId, askUsed) = _mintOneSidedToken(weth, askAmount, askLower, askUpper);
        uint256 unusedTokens = askAmount - askUsed;

        // SELECT pool: seed the freeze plug (negligible full-range TOKEN) if the pool exists.
        if (selectTokenPool != address(0)) {
            int24 tickSpacing = uniswapV3Factory.feeAmountTickSpacing(POOL_FEE);
            (, uint256 plugUsed) = _mintOneSidedToken(
                selectToken,
                SELECT_PLUG_AMOUNT,
                V3MathLib.minUsableTick(tickSpacing),
                V3MathLib.maxUsableTick(tickSpacing)
            );
            unusedTokens += SELECT_PLUG_AMOUNT - plugUsed;
        }

        // Burn mint dust (real V3 liquidity math floors, leaving a few wei-to-token-scale unused)
        // so the contract's balance stays exactly presale+team+marketing+community(+reserve).
        if (unusedTokens > 0) {
            _burn(address(this), unusedTokens);
            emit TokensBurned(unusedTokens);
        }
    }

    /**
     * @dev Create the pool and initialize it. Reverts `PoolAlreadyExists` if a pool for this pair/fee already exists.
     */
    function _createAndInitPoolStrict(
        address tokenA,
        address tokenB,
        uint160 sqrtPriceX96
    ) internal returns (address poolAddr) {
        if (uniswapV3Factory.getPool(tokenA, tokenB, POOL_FEE) != address(0)) revert PoolAlreadyExists();
        poolAddr = uniswapV3Factory.createPool(tokenA, tokenB, POOL_FEE);
        IUniswapV3Pool(poolAddr).initialize(sqrtPriceX96);
    }

    /**
     * @dev Create + initialize the SELECT/TOKEN pool at an extreme tick (TOKEN on the cheap side, so a
     *      future one-sided TOKEN position is 100% TOKEN). The freeze plug is minted later in
     *      seedInitialLiquidity(); here we only create/initialize the pool and reserve the tokens.
     */
    function _initializeSelectTokenPool(address _selectToken, uint256 ethPoolTokens) internal {
        if (_selectToken == address(0)) return;

        selectToken = _selectToken;

        // Extreme tick where TOKEN sits on the cheap side.
        int24 tickSpacing = uniswapV3Factory.feeAmountTickSpacing(POOL_FEE);
        int24 extremeTick = (address(this) < _selectToken)
            ? V3MathLib.minUsableTick(tickSpacing) // TOKEN is token0
            : V3MathLib.maxUsableTick(tickSpacing); // TOKEN is token1

        selectTokenPool = _createAndInitPoolStrict(
            address(this),
            _selectToken,
            V3MathLib.getSqrtRatioAtTick(extremeTick)
        );

        // Reserve seeded at migrate() = the remaining SELECT-pool share minus the plug spent at seed.
        selectPoolReserve = liquidityAllocation - ethPoolTokens - SELECT_PLUG_AMOUNT;
    }

    /**
     * @dev Migrate: add the matching WETH "bid" leg so the ETH pool opens at the frozen presale price,
     *      then seed the SELECT reserve. Only callable by the factory.
     */
    function migrate(address _treasury, int24 fairTick) external nonReentrant onlyFactory returns (
        uint256 actualETHUsed,
        uint256 actualTokensUsed,
        uint256 migrationFeeAmount,
        uint256 ethBidPositionId,
        uint256 ethAskId,
        uint256 selectPositionId
    ) {
        if (!targetReached) revert NotReadyForMigration();
        if (migrationCompleted) revert MigrationAlreadyCompleted();
        if (refundsEnabled) revert MigrationAborted();

        migrationCompleted = true;

        // Calculate total migration fee: fixed + percentage
        migrationFeeAmount = PresaleMath.calculateMigrationFee(
            totalRaised,
            migrationFee,
            migrationFeePercentage
        );

        // Tokens were split + seeded at DEPLOY (ask + plug + reserve); report the ETH-pool ask amount.
        actualTokensUsed = _ethPoolTokens();

        // Liquidity ETH is the raise minus the migration fee; the fee is paid with the final sweep
        uint256 liquidityETH = totalRaised - migrationFeeAmount;

        // Add the one-sided WETH bid leg. The pool price is still exactly P* (frozen), so the two
        // legs meet there and the pool opens at the presale price with no correcting swap.
        (ethBidPositionId, actualETHUsed) = _addWethBidLeg(liquidityETH);
        liquidityPositionTokenId = ethBidPositionId;
        ethAskId = ethAskPositionId;

        emit Migration(actualETHUsed, actualTokensUsed, ethBidPositionId, migrationFeeAmount);
        emit EthPoolSeeded(ethAskPositionId, ethBidPositionId, initializedTick);

        // Seed SELECT reserve NON-BLOCKING: a failure must never revert the ETH migration or lock ETH.
        if (selectPoolReserve > 0) {
            try this.addSelectPoolLiquidity(fairTick) returns (uint256 pid) {
                selectPositionId = pid;
                selectPoolSeeded = true;
            } catch {
                selectPoolSeeded = false;
                emit SelectPoolSeedFailed(fairTick);
            }
        }

        // Pay the treasury last, in one call: the migration fee plus any raised ETH the bid leg did
        // not use
        uint256 sweep = address(this).balance;
        if (sweep > 0) {
            (bool success, ) = _treasury.call{value: sweep}("");
            if (!success) revert RefundFailed();
        }
    }

    /**
     * @dev Wrap the raised ETH, restore the spot to P* if it drifted, then mint the one-sided WETH
     *      bid leg strictly on the WETH side of P*
     */
    function _addWethBidLeg(uint256 liquidityETH) internal returns (uint256 tokenId, uint256 wethUsed) {
        // Wrap first so the restore swap below can pay any WETH it happens to owe
        IWETH(weth).deposit{value: liquidityETH}();

        uint160 targetSqrt = V3MathLib.getSqrtRatioAtTick(initializedTick);
        (uint160 curSqrt, , , , , , ) = IUniswapV3Pool(pool).slot0();
        uint256 restoreSpent;
        if (curSqrt != targetSqrt) {
            // RESTORE_BUDGET is the maximum input; the swap stops at targetSqrt and takes only
            // what the move needs.
            (int256 amount0, int256 amount1) = IUniswapV3Pool(pool).swap(
                address(this), curSqrt > targetSqrt, int256(RESTORE_BUDGET), targetSqrt, ""
            );
            int256 tokenDelta = address(this) < weth ? amount0 : amount1;
            if (tokenDelta > 0) restoreSpent = uint256(tokenDelta);

            (curSqrt, , , , , , ) = IUniswapV3Pool(pool).slot0();
            if (curSqrt != targetSqrt) revert EthPoolNotFrozen();
        }

        // Burn the part of RESTORE_BUDGET the restore did not use
        if (restoreSpent < RESTORE_BUDGET) {
            uint256 unspent = RESTORE_BUDGET - restoreSpent;
            _burn(address(this), unspent);
            emit TokensBurned(unspent);
        }

        IWETH(weth).approve(address(positionManager), liquidityETH);

        bool tokenIsToken0 = address(this) < weth;
        int24 bidLower;
        int24 bidUpper;
        if (tokenIsToken0) {
            // WETH is token1: bids strictly below current - [-400000, P*]
            bidLower = -400_000;
            bidUpper = initializedTick;
        } else {
            // WETH is token0: bids strictly above current - [P*, 400000]
            bidLower = initializedTick;
            bidUpper = 400_000;
        }

        uint256 amount0Used;
        uint256 amount1Used;
        (tokenId, , amount0Used, amount1Used) = positionManager.mint(INonfungiblePositionManager.MintParams({
            token0: tokenIsToken0 ? address(this) : weth,
            token1: tokenIsToken0 ? weth : address(this),
            fee: POOL_FEE,
            tickLower: bidLower,
            tickUpper: bidUpper,
            amount0Desired: tokenIsToken0 ? 0 : liquidityETH,
            amount1Desired: tokenIsToken0 ? liquidityETH : 0,
            amount0Min: 0,
            amount1Min: 0,
            recipient: lpVault,
            deadline: block.timestamp
        }));
        wethUsed = tokenIsToken0 ? amount1Used : amount0Used;

        // Unwrap any WETH the mint left unused so migrate() sweeps the resulting ETH to treasury.
        uint256 leftoverWeth = IWETH(weth).balanceOf(address(this));
        if (leftoverWeth > 0) {
            IWETH(weth).withdraw(leftoverWeth);
        }
    }

    /**
     * @dev Uniswap V3 swap callback for the restore swaps this contract makes: the ETH pool in
     *      _addWethBidLeg and the SELECT pool in _restoreSelectPool. Pays what is owed to the calling
     *      pool from the contract's balance. TOKEN is paid via the internal _transfer
     *      (migrationCompleted is already true, so the lock is lifted anyway). Reverts for any other
     *      caller.
     */
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        address other;
        if (msg.sender == pool) other = weth;
        else if (msg.sender == selectTokenPool) other = selectToken;
        else revert UnauthorizedCallback();
        (address t0, address t1) = address(this) < other ? (address(this), other) : (other, address(this));
        if (amount0Delta > 0) _payPoolOwed(t0, uint256(amount0Delta));
        if (amount1Delta > 0) _payPoolOwed(t1, uint256(amount1Delta));
    }

    function _payPoolOwed(address token, uint256 amount) private {
        if (token == address(this)) {
            _transfer(address(this), msg.sender, amount); // internal ERC20 move; exempt from the transfer lock
        } else {
            IERC20(token).safeTransfer(msg.sender, amount);
        }
    }

    /**
     * @dev Mint a one-sided TOKEN position (asks, SELECT plug, SELECT reserve). The position manager
     *      pulls TOKEN via transferFrom(from=this) which the pre-migration transfer-lock exempts, so
     *      this works at deploy and during migration alike. Recipient is the LP vault.
     * @param other      the paired token (WETH or SELECT)
     * @param tokenAmt   TOKEN amount to provide
     */
    function _mintOneSidedToken(
        address other,
        uint256 tokenAmt,
        int24 tickLower,
        int24 tickUpper
    ) internal returns (uint256 tokenId, uint256 tokenUsed) {
        bool tokenIsToken0 = address(this) < other;

        _approve(address(this), address(positionManager), tokenAmt);

        uint256 amount0Used;
        uint256 amount1Used;
        (tokenId, , amount0Used, amount1Used) = positionManager.mint(INonfungiblePositionManager.MintParams({
            token0: tokenIsToken0 ? address(this) : other,
            token1: tokenIsToken0 ? other : address(this),
            fee: POOL_FEE,
            tickLower: tickLower,
            tickUpper: tickUpper,
            amount0Desired: tokenIsToken0 ? tokenAmt : 0,
            amount1Desired: tokenIsToken0 ? 0 : tokenAmt,
            amount0Min: 0,
            amount1Min: 0,
            recipient: lpVault,
            deadline: block.timestamp
        }));
        tokenUsed = tokenIsToken0 ? amount0Used : amount1Used;
    }

    /**
     * @dev External wrapper so migrate() can seed the SELECT reserve inside a try/catch. Only the
     *      token itself can call it.
     */
    function addSelectPoolLiquidity(int24 fairTick) external returns (uint256 nftId) {
        if (msg.sender != address(this)) revert OnlySelf();
        // The reserve runs out to the extreme tick where TOKEN is dearest
        int24 tickSpacing = uniswapV3Factory.feeAmountTickSpacing(POOL_FEE);
        nftId = _seedSelectPool(
            fairTick,
            address(this) < selectToken ? V3MathLib.maxUsableTick(tickSpacing) : V3MathLib.minUsableTick(tickSpacing)
        );
    }

    /**
     * @dev Re-attempt SELECT seeding after a non-blocking failure. The pool price is first swapped back
     *      to fairTick if needed, so the reserve opens exactly at fairTick and runs to farTick.
     */
    function retrySelectPoolSeeding(int24 fairTick, int24 farTick) external returns (uint256 nftId) {
        if (msg.sender != factory) revert OnlyFactory();
        if (!migrationCompleted) revert NotMigrated();
        if (selectPoolSeeded || selectPoolReserve == 0) revert SelectPoolAlreadySeeded();
        _restoreSelectPool(fairTick);
        nftId = _seedSelectPool(fairTick, farTick);
        selectPoolSeeded = true;
        emit SelectPoolSeededLate(nftId, fairTick);
    }

    /**
     * @dev If the SELECT pool price sits past fairTick on the side where TOKEN is dearer, sell TOKEN
     *      from the reserve to bring it back exactly to fairTick, so the one-sided mint is valid. Spends
     *      at most RESTORE_BUDGET; the SELECT received goes to treasury. Reverts if fairTick is not
     *      reached.
     */
    function _restoreSelectPool(int24 fairTick) internal {
        int24 tickSpacing = uniswapV3Factory.feeAmountTickSpacing(POOL_FEE);
        if (fairTick % tickSpacing != 0) revert InvalidFairTick();
        if (fairTick < V3MathLib.minUsableTick(tickSpacing) || fairTick > V3MathLib.maxUsableTick(tickSpacing)) revert InvalidFairTick();

        bool tokenIsToken0 = address(this) < selectToken;
        uint160 targetSqrt = V3MathLib.getSqrtRatioAtTick(fairTick);
        (uint160 curSqrt, , , , , , ) = IUniswapV3Pool(selectTokenPool).slot0();

        // The mint needs the price at or below fairTick when TOKEN is token0, at or above it when token1
        if (tokenIsToken0 ? curSqrt <= targetSqrt : curSqrt >= targetSqrt) return;

        // Selling TOKEN moves the price toward fairTick; the swap stops there and takes only what the
        // move needs
        (int256 amount0, int256 amount1) = IUniswapV3Pool(selectTokenPool).swap(
            IFactoryTreasury(factory).treasury(), tokenIsToken0, int256(RESTORE_BUDGET), targetSqrt, ""
        );
        (curSqrt, , , , , , ) = IUniswapV3Pool(selectTokenPool).slot0();
        if (curSqrt != targetSqrt) revert SelectPoolNotRestored();

        // What the swap spent comes out of the reserve; the rest of the reserve is minted
        selectPoolReserve -= uint256(tokenIsToken0 ? amount0 : amount1);
    }

    /**
     * @dev Mint the one-sided TOKEN reserve from fairTick to farTick. No force is needed or possible:
     *      the deploy-time plug froze the pool at the extreme, so the spot price is on the valid side of
     *      fairTick and the one-sided mint always succeeds. The pool's first real liquidity therefore
     *      sits at fairTick. A buyer only crosses the negligible plug before reaching it.
     */
    function _seedSelectPool(int24 fairTick, int24 farTick) internal returns (uint256 nftId) {
        int24 tickSpacing = uniswapV3Factory.feeAmountTickSpacing(POOL_FEE);
        int24 minTick = V3MathLib.minUsableTick(tickSpacing);
        int24 maxTick = V3MathLib.maxUsableTick(tickSpacing);

        // Validate alignment and range of both ticks
        if (fairTick % tickSpacing != 0 || farTick % tickSpacing != 0) revert InvalidFairTick();
        if (fairTick < minTick || fairTick > maxTick || farTick < minTick || farTick > maxTick) revert InvalidFairTick();

        bool tokenIsToken0 = address(this) < selectToken;

        // TOKEN is token0: range [fairTick, farTick], all token0
        // TOKEN is token1: range [farTick, fairTick], all token1
        uint256 tokensUsed;
        (nftId, tokensUsed) = _mintOneSidedToken(
            selectToken,
            selectPoolReserve,
            tokenIsToken0 ? fairTick : farTick,
            tokenIsToken0 ? farTick : fairTick
        );

        // Burn any dust tokens not used by the mint
        uint256 unusedTokens = selectPoolReserve - tokensUsed;
        if (unusedTokens > 0) {
            _burn(address(this), unusedTokens);
            emit TokensBurned(unusedTokens);
        }

        emit SelectPoolLiquidityAdded(nftId, fairTick, tokensUsed);
    }

    /**
     * @dev The one-sided TOKEN ask range for the ETH pool given token ordering.
     *      TOKEN is token0: [P*, maxUsableTick]; TOKEN is token1: [minUsableTick, P*].
     */
    function _ethAskRange() internal view returns (int24 tickLower, int24 tickUpper) {
        int24 tickSpacing = uniswapV3Factory.feeAmountTickSpacing(POOL_FEE);
        if (address(this) < weth) {
            tickLower = initializedTick;
            tickUpper = V3MathLib.maxUsableTick(tickSpacing);
        } else {
            tickLower = V3MathLib.minUsableTick(tickSpacing);
            tickUpper = initializedTick;
        }
    }

    /**
     * @dev ETH-pool TOKEN amount (r% of the liquidity allocation)
     */
    function _ethPoolTokens() internal view returns (uint256) {
        uint256 effectiveRatio = (selectToken == address(0) || ethPoolRatioBps >= BASIS_POINTS)
            ? BASIS_POINTS
            : ethPoolRatioBps;
        return (liquidityAllocation * effectiveRatio) / BASIS_POINTS;
    }


    // View Functions
    /**
     * @dev Check if liquidity has been added (V3 position created)
     */
    function hasLiquidityPosition() external view returns (bool) {
        return liquidityPositionTokenId != 0;
    }

    /**
     * @dev Get V3 factory and position manager addresses
     */
    function getV3Addresses() external view returns (
        address factoryAddr,
        address manager,
        address wethAddress,
        address poolAddress
    ) {
        factoryAddr = address(uniswapV3Factory);
        manager = address(positionManager);
        wethAddress = weth;
        poolAddress = pool;
    }

    /**
     * @dev Get the current pool address and parameters
     */
    function getPoolInfo() external view returns (
        address poolAddress,
        uint24 fee,
        address token0,
        address token1,
        uint256 liquidityTokenAmount,
        uint256 liquidityETHAmount
    ) {
        poolAddress = pool;
        fee = POOL_FEE;

        // Determine token order (V3 requires token0 < token1)
        (token0, token1, , ) = V3MathLib.getTokenOrderAndAmounts(
            address(this),
            weth,
            0,
            0
        );

        // Return actual ETH pool tokens (accounts for SELECT pool reserve)
        liquidityTokenAmount = _ethPoolTokens();
        uint256 migrationFeeAmount = PresaleMath.calculateMigrationFee(
            targetETHRaise,
            migrationFee,
            migrationFeePercentage
        );
        liquidityETHAmount = targetETHRaise - migrationFeeAmount;
    }

    // Allow contract to receive ETH from WETH and position manager
    receive() external payable {
        if (msg.sender != weth &&
            msg.sender != address(positionManager) &&
            msg.sender != factory) {
            revert DirectETHNotAllowed();
        }
    }
}
