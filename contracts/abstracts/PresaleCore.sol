// SPDX-License-Identifier: MIT

pragma solidity ^0.8.26;

import {ITokenSelectToken} from "../interfaces/ITokenSelectToken.sol";
import {PresaleMath} from "../libraries/PresaleMath.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";

/**
 * @title PresaleCore
 * @dev Abstract contract handling core presale functionality
 */
abstract contract PresaleCore is ERC20, ITokenSelectToken, ReentrancyGuard {
    
    // Constants
    string private _tokenName;
    string private _tokenSymbol;
    uint256 public constant BASIS_POINTS = 10_000; // 100% 
    uint256 public constant MIN_CONTRIBUTION = 0.0001 ether;
    // Gas left in hand when batchClaimPresaleTokens stops iterating, so the call can still write
    // its state, emit and return instead of running out mid-payout
    uint256 public constant BATCH_CLAIM_GAS_RESERVE = 100_000;
    // Time after the target is reached from which anyone can open refunds if the token has not
    // migrated
    uint256 public constant MIGRATION_WINDOW = 7 days;

    // Core state
    address public creator;
    address public teamRecipient;
    address public marketingRecipient;
    address public communityRecipient;
    address public factory;
    address public streamManager;
    address public referrer;

    // Custodian of every LP position NFT this token mints, fixed at construction. The factory's
    // fee-collection path reads this rather than a factory-wide value, so a token's fees are
    // always collected from the vault that actually holds its positions
    address public immutable lpVault;

    // Total supply minted at construction
    uint256 public immutable initialSupply;
    
    uint256 public targetETHRaise;
    uint256 public maxContributionPerWallet;
    uint256 public saleStartTime;
    uint256 public saleEndTime;
    uint256 public migrationFee;
    uint256 public migrationFeePercentage;

    uint256 public immutable creatorFeeNoReferrer;
    uint256 public immutable creatorFeeWithReferrer;
    uint256 public immutable referrerFee;
    uint256 public immutable serviceChargeRate;
    uint256 public immutable holderFeeRate;

    // Last second only listed addresses can contribute; anyone can after it. 0 for an open sale.
    // Fixed at construction
    uint256 public immutable whitelistEndTime;

    // Allocation amounts
    uint256 public teamAllocation;
    uint256 public marketingAllocation;
    uint256 public communityRewardsAllocation;
    uint256 public presaleAllocation;
    uint256 public liquidityAllocation;
    uint256 public ethPoolRatioBps;
    
    // Allocation vesting times (Unix) 
    uint40 internal teamStartDelay;
    uint40 internal teamDuration;
    uint40 internal marketingStartDelay;
    uint40 internal marketingDuration;
    uint40 internal communityStartDelay;
    uint40 internal communityDuration;
    
    // State variables
    uint256 public totalRaised;
    uint256 public targetReachedAt;
    bool public targetReached;
    bool public migrationCompleted;
    bool public areAllocationsReleased;
    bool public saleCancelled;
    bool public refundsEnabled;
    
    // Mappings
    mapping(address => uint256) public contributions;
    mapping(address => bool) public hasClaimedPresaleTokens;
    mapping(address => bool) internal hasContributed;
    address[] public contributors;
    // Addresses on the creator's list for a whitelist sale
    mapping(address => bool) private listed;
    
    // Modifiers
    modifier onlyFactory() {
        if (msg.sender != factory) revert OnlyFactory();
        _;
    }
    
    modifier onlyCreator() {
        if (msg.sender != creator) revert OnlyCreator();
        _;
    }

    modifier onlyStreamManager() {
        if (msg.sender != streamManager) revert OnlyStreamManager();
        _;
    }
    
    modifier saleActive() {
        if (saleCancelled) revert SaleCancelled();
        if (block.timestamp < saleStartTime) revert SaleNotStarted();
        if (block.timestamp > saleEndTime) revert SaleEnded();
        if (targetReached) revert TargetAlreadyReached();
        _;
    }

    constructor() ERC20("", "") {}

    /**
     * @dev Initialize core sale parameters
     * @param params Constructor parameters from factory
     */
    function _initializeCore(ITokenSelectToken.ConstructorParams memory params) internal {
        _tokenName = params.name;
        _tokenSymbol = params.symbol;
        
        // Existing validation
        if (params.saleStartTime >= params.saleEndTime) revert InvalidAllocation();
        if (params.saleEndTime <= block.timestamp) revert InvalidAllocation();
        if (params.targetETHRaise == 0) revert InvalidAllocation();
        if (params.maxContributionPerWallet == 0) revert InvalidAllocation();
        // Reward rates can never total more than 100%, or every contributor claim would underflow
        uint256 feeTotal = params.referrer == address(0)
            ? params.serviceChargeRate + params.creatorFeeNoReferrer + params.holderFeeRate
            : params.serviceChargeRate + params.creatorFeeWithReferrer + params.referrerFee + params.holderFeeRate;
        if (feeTotal > BASIS_POINTS) revert InvalidFeeRates();

        // Record a whitelist sale's list. Duplicates count once and the zero address not at all. The
        // listed-only phase ends after the sale starts and no later than it ends; when it lasts the
        // whole sale, the listed wallets at their maximum contribution must be able to reach the target
        if (params.allowed.length > 0) {
            if (params.whitelistEndTime <= params.saleStartTime || params.whitelistEndTime > params.saleEndTime) {
                revert InvalidWhitelistEnd();
            }
            uint256 listedCount;
            for (uint256 i; i < params.allowed.length; ++i) {
                address account = params.allowed[i];
                if (account != address(0) && !listed[account]) {
                    listed[account] = true;
                    ++listedCount;
                }
            }
            if (
                params.whitelistEndTime == params.saleEndTime &&
                listedCount < (params.targetETHRaise - 1) / params.maxContributionPerWallet + 1
            ) revert TargetUnreachable();
        } else if (params.whitelistEndTime != 0) {
            revert InvalidWhitelistEnd();
        }
        
        // Calculate migration fee and liquidity ETH
        uint256 migrationFeeAmount = PresaleMath.calculateMigrationFee(
            params.targetETHRaise,
            params.migrationFee,
            params.migrationFeePercentage
        );
        uint256 liquidityETH = params.targetETHRaise - migrationFeeAmount;
        
        // The factory sets the minimum; 0.001 ETH is a floor under it
        if (liquidityETH < params.minETHLiquidity || liquidityETH < 0.001 ether) revert InsufficientRaiseTarget();
        
        // Calculate remaining tokens after team/marketing/community
        uint256 remainingTokens = params.totalSupply - params.teamAllocation - params.marketingAllocation - params.communityRewardsAllocation;
        
        // Store ETH pool ratio
        ethPoolRatioBps = params.ethPoolRatioBps;

        // Use r=10000 when no SELECT pool (all liquidity goes to ETH pool)
        // Otherwise use the configured ratio
        uint256 r = (params.selectToken == address(0) || params.ethPoolRatioBps >= BASIS_POINTS)
            ? BASIS_POINTS
            : params.ethPoolRatioBps;

        // Calculate presale and liquidity allocations
        // Formula: P = r * R * E / ((BP + r) * E - BP * M)
        // Ensures presale price = ETH pool LP price when only r/BP fraction goes to ETH pool
        // When r = BP (10000), reduces to original: P = R * E / (2E - M)
        uint256 numerator = r * remainingTokens * params.targetETHRaise;
        uint256 denominator = (BASIS_POINTS + r) * params.targetETHRaise - BASIS_POINTS * migrationFeeAmount;
        presaleAllocation = numerator / denominator;
        // A launch must give contributors something to claim
        if (presaleAllocation == 0) revert InvalidAllocation();
        liquidityAllocation = remainingTokens - presaleAllocation;
        
        // Set other variables
        creator = params.creator;
        // Zero means no nomination: fall back to the creator. Resolved here so the
        // stored value is always the real recipient and can never be zero.
        teamRecipient = params.teamRecipient == address(0) ? params.creator : params.teamRecipient;
        marketingRecipient = params.marketingRecipient == address(0) ? params.creator : params.marketingRecipient;
        communityRecipient = params.communityRecipient == address(0) ? params.creator : params.communityRecipient;
        referrer = params.referrer;
        streamManager = params.streamManager;
        factory = params.factory;
        targetETHRaise = params.targetETHRaise;
        maxContributionPerWallet = params.maxContributionPerWallet;
        saleStartTime = params.saleStartTime;
        saleEndTime = params.saleEndTime;
        migrationFee = params.migrationFee;
        migrationFeePercentage = params.migrationFeePercentage;
        
        // Set allocations
        teamAllocation = params.teamAllocation;
        marketingAllocation = params.marketingAllocation;
        communityRewardsAllocation = params.communityRewardsAllocation;
        
        // Set vesting start delays & durations
        teamStartDelay = params.teamStartDelay;
        teamDuration = params.teamDuration;
        marketingStartDelay = params.marketingStartDelay;
        marketingDuration = params.marketingDuration;
        communityStartDelay = params.communityStartDelay;
        communityDuration = params.communityDuration;
        
        // Mint total supply
        _mint(address(this), params.totalSupply);
    }
    
    // Override name() and symbol() to use custom storage
    function name() public view override returns (string memory) {
        return _tokenName;
    }
    
    function symbol() public view override returns (string memory) {
        return _tokenSymbol;
    }

    /**
     * @dev Allow users to contribute ETH during sale period
     */
    function contribute() external payable nonReentrant saleActive {
        if (block.timestamp <= whitelistEndTime && !listed[msg.sender]) revert NotAllowed();
        if (msg.value < MIN_CONTRIBUTION) revert InvalidContribution();
        
        uint256 newContribution = contributions[msg.sender] + msg.value;
        if (newContribution > maxContributionPerWallet) revert MaxContributionExceeded();
        
        uint256 newTotalRaised = totalRaised + msg.value;
        if (newTotalRaised > targetETHRaise) {
            // Partial contribution so refund excess
            uint256 acceptedAmount = targetETHRaise - totalRaised;
            uint256 refundAmount = msg.value - acceptedAmount;
            
            contributions[msg.sender] += acceptedAmount;
            totalRaised = targetETHRaise;
            targetReached = true;
            targetReachedAt = block.timestamp;
            
            // Add to contributors array if first contribution
            if (!hasContributed[msg.sender]) {
                contributors.push(msg.sender);
                hasContributed[msg.sender] = true;
            }
            
            emit Contribution(msg.sender, acceptedAmount, totalRaised);
            emit TargetReached(totalRaised); 
            
            // Refund excess
            if (refundAmount > 0) {
                (bool success, ) = msg.sender.call{value: refundAmount}("");
                if (!success) revert RefundFailed();
            }
        } else {
            contributions[msg.sender] = newContribution;
            totalRaised = newTotalRaised;
            
            // Add to contributors array if first contribution
            if (!hasContributed[msg.sender]) {
                contributors.push(msg.sender);
                hasContributed[msg.sender] = true;
            }
            
            emit Contribution(msg.sender, msg.value, totalRaised);

            // Check if target reached
            if (totalRaised == targetETHRaise) {
                targetReached = true;
                targetReachedAt = block.timestamp;
                emit TargetReached(totalRaised);
            }
        }
    }

    /**
     * @dev Whether an address may contribute now: anyone on an open sale or once the listed-only phase
     *      is over, otherwise only listed addresses
     */
    function isAllowed(address account) external view returns (bool) {
        return block.timestamp > whitelistEndTime || listed[account];
    }

    /**
     * @dev Allow users to refund their contribution
     */
    function refund() external nonReentrant {
        // Normally refunds are only pre-target; the escape hatch also opens them post-target if migration is unavailable
        if (targetReached && !refundsEnabled) revert TargetAlreadyReached();

        uint256 contributionAmount = contributions[msg.sender];
        if (contributionAmount == 0) revert NoContribution();

        contributions[msg.sender] = 0;
        totalRaised -= contributionAmount;

        emit Refund(msg.sender, contributionAmount);

        (bool success, ) = msg.sender.call{value: contributionAmount}("");
        if (!success) revert RefundFailed();
    }

    /**
     * @dev Escape hatch: open contributor refunds after the target is reached, if migration
     *      is unavailable. The factory (which restricts it to its owner) can call it at any time;
     *      anyone else only once MIGRATION_WINDOW has passed since the target was reached. One-way
     *      and permanent: once enabled the token can never migrate (see MigrationManager.migrate), so
     *      raised ETH can only ever be withdrawn by contributors themselves via refund()
     */
    function enableRefunds() external {
        if (!targetReached) revert NotReadyForMigration();
        if (msg.sender != factory && block.timestamp < targetReachedAt + MIGRATION_WINDOW) {
            revert MigrationWindowOpen();
        }
        if (migrationCompleted) revert MigrationAlreadyCompleted();
        if (refundsEnabled) revert RefundsAlreadyEnabled();

        refundsEnabled = true;
        emit RefundsEnabled();
    }

    /**
     * @dev Allow contributors to claim their token allocation
     */
    function claimPresaleTokens() external nonReentrant {

        // Validations
        if (!migrationCompleted) revert NotMigrated();
        if (contributions[msg.sender] == 0) revert NoContribution();
        if (hasClaimedPresaleTokens[msg.sender]) revert AlreadyClaimed();

        _payoutPresaleTokens(msg.sender, contributions[msg.sender]);
    }

    /**
     * @dev Deliver presale tokens to a range of contributors in one call. Open to anyone: it pays
     *      each contributor their own allocation and never the caller, so running it is a service,
     *      not a claim. Contributors can still call claimPresaleTokens() themselves at any time.
     *
     *      Sweeps contributors[start..start+maxCount), stopping early once gas runs low. Returns
     *      the index to resume from; call again with that value until it equals
     *      getContributorCount(), which is the only signal that every contributor has been covered.
     *
     * @param start    First index in the contributors array to process
     * @param maxCount Maximum number of entries to walk. Pass type(uint256).max with an explicit
     *                 gas limit to let the gas reserve size the batch instead
     * @return nextIndex Index the next call should start from
     */
    function batchClaimPresaleTokens(uint256 start, uint256 maxCount)
        external
        nonReentrant
        returns (uint256 nextIndex)
    {
        // _payoutPresaleTokens moves tokens with the internal _transfer, which is not subject to
        // the pre-migration transfer lock. This check is what keeps the presale allocation in the
        // contract while refunds are still possible
        if (!migrationCompleted) revert NotMigrated();

        uint256 total = contributors.length;
        if (start >= total) {
            // Emitted even though nothing happened, so every successful call leaves the same
            // record and a keeper never has to tell "no-op" apart from "no event"
            emit PresaleTokensBatchClaimed(msg.sender, start, total, 0);
            return total;
        }

        // start + maxCount is only formed once it is known not to exceed total, so a maxCount of
        // type(uint256).max means "as far as the gas allows" rather than overflowing
        uint256 remaining = total - start;
        uint256 end = maxCount < remaining ? start + maxCount : total;

        uint256 claimed;
        uint256 i = start;
        for (; i < end; i++) {
            // Checked before the iteration, so i is always an index that has NOT been processed
            if (gasleft() < BATCH_CLAIM_GAS_RESERVE) break;

            address user = contributors[i];
            // Skip rather than revert: one contributor who already claimed, or who refunded before
            // the target was reached and left an empty entry behind, must not stop the sweep
            if (hasClaimedPresaleTokens[user]) continue;
            uint256 contribution = contributions[user];
            if (contribution == 0) continue;

            _payoutPresaleTokens(user, contribution);
            claimed++;
        }

        nextIndex = i;
        emit PresaleTokensBatchClaimed(msg.sender, start, nextIndex, claimed);
    }

    /**
     * @dev Shared payout used by both claim paths. Callers are responsible for their own
     *      validation; this only runs once the claim is known to be owed.
     *
     *      Both callers are nonReentrant, so the batch cannot reuse claimPresaleTokens() directly —
     *      the guard would reject the nested call. The logic lives here instead of being duplicated.
     */
    function _payoutPresaleTokens(address user, uint256 contribution) internal {
        // Calculate user's presale token allocation
        uint256 userAllocation = PresaleMath.calculateTokenAllocation(
            contribution,
            presaleAllocation,
            totalRaised
        );

        hasClaimedPresaleTokens[user] = true;

        // Transfer tokens to user
        _transfer(address(this), user, userAllocation);

        emit PresaleTokensClaimed(user, userAllocation);
    }

    /**
     * @dev Transfer allocations to the streamManager
     * Can only be called by the streamManager after migration is completed
     */
    function transferAllocations() external onlyStreamManager {
     
        // Validations
        if (areAllocationsReleased) revert AllocationsAlreadyTransferred();
        if (!migrationCompleted) revert NotMigrated();
        
        areAllocationsReleased = true;
        
        // Transfer all three allocation types to streamManager
        uint256 totalAllocations = teamAllocation + marketingAllocation + communityRewardsAllocation;
        _transfer(address(this), streamManager, totalAllocations);
    }

    /**
    * @dev Allow the creator to cancel the sale at any time before the target is reached, including
    *      before it starts or after it ends. Contributors can then refund in full.
    */

    function cancelSale() external nonReentrant onlyCreator {
        if(targetReached) revert TargetAlreadyReached();
        if(saleCancelled) revert SaleCancelled();

        saleCancelled = true;

        emit CancelSale();
    }

    // View Functions
    /**
     * @dev Get the fixed token price in ETH per token (scaled by 1e18)
     */
    function getTokenPrice() external view returns (uint256) {
        return PresaleMath.calculateTokenPrice(targetETHRaise, presaleAllocation);
    }
    
    /**
     * @dev Get user's share in basis points based on their contribution
     */
    function getUserShareBasisPoints(address user) external view returns (uint256) {
        return PresaleMath.calculateUserShare(contributions[user], totalRaised, BASIS_POINTS);
    }

    /**
     * @dev Get user's token allocation from presale based on fixed token price
     */
    function getUserTokenAllocation(address user) external view returns (uint256) {
        return PresaleMath.calculateTokenAllocation(contributions[user], presaleAllocation, targetETHRaise);
    }

    /**
     * @dev Get all contributors
     */
    function getContributors() external view returns (address[] memory) {
        return contributors;
    }

    /**
     * @dev Get contributors in specific range
     */
    function getContributorsBatch(uint256 start, uint256 end) 
        external view returns (address[] memory) {
        if (start >= end || end > contributors.length) revert InvalidAllocation();
        address[] memory batch = new address[](end - start);
        for (uint256 i = start; i < end; i++) {
            batch[i - start] = contributors[i];
        }
        return batch;
    }
    
    /**
     * @dev Get number of contributors
     */
    function getContributorCount() external view returns (uint256) {
        return contributors.length;
    }
    
    /**
     * @dev Check if token is ready for migration
     */
    function isReadyForMigration() external view returns (bool) {
        return targetReached && !migrationCompleted && !refundsEnabled;
    }

    /**
     * @dev Check if contribution period is active
     */
    function isContributionActive() public view returns (bool) {
        return block.timestamp >= saleStartTime && block.timestamp <= saleEndTime && !targetReached && !saleCancelled;
    }

    /**
     * @dev Get all vesting delays & durations for StreamManager
     */
    function getVestingSchedules() external view returns (
        uint40 _teamStartDelay,
        uint40 _teamDuration,
        uint40 _marketingStartDelay,
        uint40 _marketingDuration,
        uint40 _communityStartDelay,
        uint40 _communityDuration
    ) {
        return (
            teamStartDelay,
            teamDuration,
            marketingStartDelay,
            marketingDuration,
            communityStartDelay,
            communityDuration
        );
    }

    /**
     * @dev Get the vesting stream recipients, in the same team/marketing/community order as
     *      getVestingSchedules(). Each is resolved at construction.
     */
    function getStreamRecipients() external view returns (
        address _teamRecipient,
        address _marketingRecipient,
        address _communityRecipient
    ) {
        return (teamRecipient, marketingRecipient, communityRecipient);
    }

    /**
     * @dev Get contract ETH balance
     */
    function getETHBalance() external view returns (uint256) {
        return address(this).balance;
    }

    // Prevent direct token transfers before migration
    function transfer(address to, uint256 amount) public override returns (bool) {
        if (!migrationCompleted && msg.sender != address(this) && msg.sender != factory) revert TransfersDisabled();
        return super.transfer(to, amount);
    }
    
    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        if (!migrationCompleted && from != address(this) && msg.sender != factory) revert TransfersDisabled();
        return super.transferFrom(from, to, amount);
    }
}