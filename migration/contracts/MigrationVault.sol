// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {ILaunchToken, IStreamManager, ISablierLockup} from "./interfaces/ILaunchToken.sol";
import {ILaunchFactory} from "./interfaces/ILaunchFactory.sol";
import {IWETH} from "./interfaces/IWETH.sol";
import {Client, IAny2EVMMessageReceiver} from "./interfaces/ICrossChain.sol";
import {PledgeTree} from "./libraries/PledgeTree.sol";

/**
 * @title MigrationVault
 * @notice Launch-chain half of a token.select migration. Created by MigrationVaultFactory, one per
 *         migration, before the launch exists. It has no owner. The team can do one thing: link its
 *         launch. Every other step is open to anyone and checked by the contract.
 *
 *         1. The pledge contract's list arrives through Chainlink CCIP. The vault accepts it only
 *            from CCIP, from that one pledge contract on that one source chain, and only once.
 *         2. The ETH arrives through Across and waits here.
 *         3. When the team is ready, it creates its launch on token.select with the vault on the
 *            launch's wallet list, then links it with `linkLaunch`. The vault accepts only a launch
 *            the token.select factory created, created by the team's wallet, with the vault listed
 *            and room for the vault's ETH. If that launch ends before the vault puts anything in
 *            (the team cancels it, say), the team can link another.
 *         4. Anyone can then contribute the ETH to the launch while it accepts the vault.
 *         5. Once the launch is past taking contributions, the vault is closed: everything that
 *            reaches it from then on (presale tokens, top-ups, rewards, refunds, ETH that arrives
 *            late) is split across pledgers by the amount each pledged.
 *         6. Pledgers claim with a proof of their entry in the list.
 *
 *         Launch terms (HEY GHSA-p8wh): the vault is created with limits on the launch's team and
 *         marketing allocations, its creator and holder fees, and their vesting, fixed before anyone
 *         pledges. It refuses to link a launch outside them.
 *
 *         Top-up (HEY GHSA-c6hr): the pledge contract sends what the pledged tokens were worth at
 *         the pre-sale reference prices. If the ETH bridged here is less, the launch must stream its
 *         community allocation to this vault, enough to cover the shortfall at the launch price,
 *         vesting within `MAX_TOPUP_VESTING`. The streamed tokens are split across pledgers with
 *         everything else, so each pledger ends up with launch tokens worth what they pledged.
 *         If nothing has been contributed `MAX_WAIT` after the list arrives, the vault closes and
 *         pledgers claim the ETH. Nobody can stop that.
 */
contract MigrationVault is IAny2EVMMessageReceiver, ReentrancyGuard {
    /// @dev Scale for the per-share accumulators.
    uint256 private constant PRECISION = 1e27;
    /// @notice How long after the list arrives the vault waits for the full ETH before
    ///         contributing whatever has arrived.
    uint256 public constant BRIDGE_GRACE = 2 hours;
    /// @notice If nothing has been contributed this long after the list arrives, the vault closes
    ///         and pays pledgers their share of the ETH. Nobody has to approve it. The team has this
    ///         long to launch, and its launch's sale must finish before it ends.
    uint256 public constant MAX_WAIT = 90 days;
    /// @notice Longest the top-up stream may take to vest in full (start delay plus duration).
    uint256 public constant MAX_TOPUP_VESTING = 30 days;
    uint256 private constant BPS = 10_000;

    /// @notice Limits on the launch, fixed when the vault is created, before anyone pledges.
    struct Terms {
        uint16 maxTeamBps; // team allocation, of total supply
        uint16 maxMarketingBps; // marketing allocation, of total supply
        uint16 maxCommunityBps; // community allocation, of total supply, unless it streams to this vault
        uint16 maxFeeBps; // creator fee plus holder fee, of trading rewards
        uint32 minVestingDelay; // least start delay of a team, marketing or (not to the vault) community allocation
        uint32 minVestingDuration; // least duration of the same
    }

    struct Config {
        address ccipRouter; // CCIP router on this chain
        uint64 sourceChainSelector; // CCIP selector of the source chain
        address sourcePledge; // the MigrationPledge on the source chain
        address team; // the project's wallet: links the launch, and must be the launch's creator
        ILaunchFactory launchFactory; // the token.select factory the launch must come from
        address weth; // wrapped ETH on this chain (Across may deliver it)
        Terms terms; // limits the launch must meet
    }

    Config private _config;
    bool private _initialized;

    /// @notice The launch the ETH goes into. Zero until the team links it.
    ILaunchToken public launch;

    // ---- the list, from CCIP
    bytes32 public listRoot;
    uint256 public leafCount;
    uint256 public totalShares;
    uint256 public sourceEthRaised;
    uint256 public expectedBridge;
    uint256 public listReceivedAt;
    /// @notice What the pledged tokens were worth in ETH before the sale, from the pledge contract.
    uint256 public referenceValue;
    /// @notice Launch tokens the linked launch streams here to top pledgers up. Zero if none was due.
    uint256 public topUpRequired;

    // ---- contributing
    /// @notice Once closed, the vault contributes no more and splits what it holds across pledgers.
    bool public closed;
    uint256 public contributed;

    // ---- distribution
    uint256 public accTokenPerShare;
    uint256 public accEthPerShare;
    mapping(uint256 => uint256) private _tokenDebt; // by leaf index
    mapping(uint256 => uint256) private _ethDebt;
    uint256 public tokensOwed;
    uint256 public ethOwed;

    event ListReceived(bytes32 indexed messageId, bytes32 root, uint256 leafCount, uint256 totalShares, uint256 ethRaised, uint256 expectedBridge);
    event ListIgnored(bytes32 indexed messageId);
    event LaunchLinked(address indexed launch, address indexed previous, uint256 topUpRequired);
    event StreamPulled(uint256 indexed streamId, uint256 amount);
    event Contributed(uint256 amount);
    event Closed();
    event Distributed(uint256 tokenAmount, uint256 ethAmount);
    event Claimed(uint256 indexed index, address indexed payout, address to, uint256 tokenAmount, uint256 ethAmount);

    error AlreadyInitialized();
    error ZeroAddress();
    error NotRouter();
    error NoList();
    error IsClosed();
    error NotClosable();
    error TooEarly();
    error LaunchNotAccepting();
    error NothingToContribute();
    error NoLaunch();
    error NotTeam();
    error WaitOver();
    error LaunchLocked();
    error NotTeamLaunch();
    error LaunchUnusable();
    error VaultNotListed();
    error EndsTooLate();
    error CapTooLow();
    error LaunchNotFailed();
    error InvalidProof();
    error NotPayout();
    error NothingToClaim();
    error EthTransferFailed();
    error InvalidTerms();
    error TermsBroken();
    error TopUpMissing();
    error NotVaultStream();
    error NothingToPull();

    /// @dev The template itself can never be initialized.
    constructor() {
        _initialized = true;
    }

    /// @notice Called once by the vault factory right after it creates this contract.
    function initialize(Config calldata c) external {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;
        if (
            c.ccipRouter == address(0) || c.sourcePledge == address(0) || c.team == address(0)
                || address(c.launchFactory) == address(0) || c.weth == address(0)
        ) revert ZeroAddress();
        if (c.terms.maxTeamBps > BPS || c.terms.maxMarketingBps > BPS || c.terms.maxCommunityBps > BPS || c.terms.maxFeeBps > BPS) {
            revert InvalidTerms();
        }
        _config = c;
    }

    /// @dev ETH arrives from Across, from unwrapping WETH, and from the launch (refunds, rewards).
    receive() external payable {}

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IAny2EVMMessageReceiver).interfaceId || interfaceId == 0x01ffc9a7; // ERC-165
    }

    // ------------------------------------------------------------------ the list

    /**
     * @notice Called by the CCIP router with the pledge list. Never reverts for a message from the
     *         right sender, so CCIP never marks it failed; copies after the first are ignored.
     */
    function ccipReceive(Client.Any2EVMMessage calldata m) external override {
        if (msg.sender != _config.ccipRouter) revert NotRouter();
        if (m.sourceChainSelector != _config.sourceChainSelector || m.sender.length != 32 || abi.decode(m.sender, (address)) != _config.sourcePledge) {
            emit ListIgnored(m.messageId);
            return;
        }
        if (listRoot != bytes32(0)) {
            emit ListIgnored(m.messageId);
            return;
        }
        (bytes32 root, uint256 count, uint256 total, uint256 raised, uint256 bridged, uint256 refValue) =
            abi.decode(m.data, (bytes32, uint256, uint256, uint256, uint256, uint256));
        if (root == bytes32(0) || total == 0) {
            emit ListIgnored(m.messageId);
            return;
        }
        listRoot = root;
        leafCount = count;
        totalShares = total;
        sourceEthRaised = raised;
        expectedBridge = bridged;
        referenceValue = refValue;
        listReceivedAt = block.timestamp;
        emit ListReceived(m.messageId, root, count, total, raised, bridged);
    }

    // ------------------------------------------------------------------ the launch

    /**
     * @notice Link the launch the ETH goes into. Open to anyone (token.select's keeper links it as
     *         soon as the team creates it, so the team signs once for the launch, Miles 12 Dec): the
     *         checks below, above all that the team's wallet created it, are what make a launch
     *         acceptable, not who calls. Only after the list has arrived
     *         (so the ETH to contribute is known), and only before `MAX_WAIT` runs out. The launch
     *         must:
     *         - come from the token.select factory, created by the team's wallet;
     *         - still be able to take the vault (not cancelled, not full, not refunding, not ended);
     *         - have the vault on its wallet list, with the listed-only phase still running;
     *         - finish its sale before `MAX_WAIT` runs out, so the team can't hold pledgers' ETH in a
     *           long sale (audit F1);
     *         - let one wallet contribute all the ETH bridged to the vault, or the whole target if
     *           that is less;
     *         - keep within the vault's terms (`config().terms`);
     *         - if the bridged ETH is short of `referenceValue`, stream its community allocation to
     *           the vault, covering the shortfall at the launch price, vesting within
     *           `MAX_TOPUP_VESTING`.
     *         A linked launch can only be replaced once the vault can no longer contribute to it,
     *         and only while the vault has contributed nothing.
     */
    function linkLaunch(address launch_) external {
        Config memory c = _config;
        if (closed) revert IsClosed();
        if (listRoot == bytes32(0)) revert NoList();
        uint256 waitEnds = listReceivedAt + MAX_WAIT;
        if (block.timestamp > waitEnds) revert WaitOver();

        ILaunchToken previous = launch;
        if (address(previous) != address(0) && (contributed != 0 || _accepting(previous))) revert LaunchLocked();

        if (!c.launchFactory.tokenSelectTokens(launch_) || c.launchFactory.tokenCreators(launch_) != c.team) {
            revert NotTeamLaunch();
        }
        ILaunchToken next = ILaunchToken(launch_);
        if (!_accepting(next)) revert LaunchUnusable();
        // isAllowed is true for everyone once the listed-only phase ends, so it shows the vault is on
        // the list only while that phase is still running
        if (block.timestamp >= next.whitelistEndTime() || !next.isAllowed(address(this))) revert VaultNotListed();
        if (next.saleEndTime() > waitEnds) revert EndsTooLate();
        // Room for all the bridged ETH, or for the whole target if that is less (the launch refunds
        // the rest, which goes to pledgers). Measured against the amount the pledge contract
        // bridged, not the balance, so ETH sent here by anyone else can't block the link.
        uint256 target = next.targetETHRaise();
        if (next.maxContributionPerWallet() < (expectedBridge < target ? expectedBridge : target)) revert CapTooLow();
        _checkTerms(next, c.terms);
        uint256 topUp = _checkTopUp(next, target);

        launch = next;
        topUpRequired = topUp;
        emit LaunchLinked(launch_, address(previous), topUp);
    }

    /// @dev The launch's allocations, fees and vesting are within the terms pledgers were shown.
    function _checkTerms(ILaunchToken l, Terms memory t) private view {
        uint256 supply = l.initialSupply();
        uint256 team = l.teamAllocation();
        uint256 marketing = l.marketingAllocation();
        if (team * BPS > supply * t.maxTeamBps || marketing * BPS > supply * t.maxMarketingBps) revert TermsBroken();
        uint256 creatorFee = l.creatorFeeNoReferrer();
        uint256 withReferrer = l.creatorFeeWithReferrer();
        if (withReferrer > creatorFee) creatorFee = withReferrer;
        if (creatorFee + l.holderFeeRate() > t.maxFeeBps) revert TermsBroken();
        (uint40 teamDelay, uint40 teamDuration, uint40 marketingDelay, uint40 marketingDuration, uint40 communityDelay, uint40 communityDuration) =
            l.getVestingSchedules();
        if (team != 0 && (teamDelay < t.minVestingDelay || teamDuration < t.minVestingDuration)) revert TermsBroken();
        if (marketing != 0 && (marketingDelay < t.minVestingDelay || marketingDuration < t.minVestingDuration)) revert TermsBroken();
        // A community allocation that doesn't stream to this vault is held to the same terms, whether
        // or not a top-up is due (HEY, 10 Dec: otherwise 30% could stream to the team from hour 24)
        (, , address community) = l.getStreamRecipients();
        uint256 communityAlloc = l.communityRewardsAllocation();
        if (communityAlloc != 0 && community != address(this)) {
            if (communityAlloc * BPS > supply * t.maxCommunityBps) revert TermsBroken();
            if (communityDelay < t.minVestingDelay || communityDuration < t.minVestingDuration) revert TermsBroken();
        }
    }

    /**
     * @dev The top-up pledgers are due: the shortfall between what their tokens were worth and the
     *      ETH bridged here, in launch tokens at the launch price (target over presale allocation),
     *      rounded up. When there is one, the launch must stream at least that much of its community
     *      allocation to this vault, fully vested within `MAX_TOPUP_VESTING`.
     */
    function _checkTopUp(ILaunchToken l, uint256 target) private view returns (uint256 topUp) {
        uint256 ref = referenceValue;
        uint256 bridged = expectedBridge;
        if (ref <= bridged) return 0;
        uint256 presale = l.presaleAllocation();
        topUp = ((ref - bridged) * presale + target - 1) / target;
        (, , address community) = l.getStreamRecipients();
        (, , , , uint40 communityDelay, uint40 communityDuration) = l.getVestingSchedules();
        if (
            community != address(this) || l.communityRewardsAllocation() < topUp
                || uint256(communityDelay) + communityDuration > MAX_TOPUP_VESTING
        ) revert TopUpMissing();
    }

    /// @dev True while `l` could still take a contribution now or later.
    function _accepting(ILaunchToken l) private view returns (bool) {
        return !l.saleCancelled() && !l.targetReached() && !l.refundsEnabled() && block.timestamp <= l.saleEndTime();
    }

    // ------------------------------------------------------------------ contributing

    /**
     * @notice Contribute the ETH held to the launch. Anyone can call it, as often as needed, once
     *         the launch is linked and open, and either the full bridged amount has arrived or
     *         `BRIDGE_GRACE` has passed since the list. Contributes as much as the launch's
     *         per-wallet maximum allows.
     */
    function contribute() external nonReentrant {
        if (closed) revert IsClosed();
        if (listRoot == bytes32(0)) revert NoList();
        ILaunchToken l = launch;
        if (address(l) == address(0)) revert NoLaunch();
        // Once the wait has run out with nothing contributed, pledgers are owed their ETH back.
        // Nobody can contribute it instead, even if the launch opens later.
        if (contributed == 0 && block.timestamp > listReceivedAt + MAX_WAIT) revert LaunchNotAccepting();
        _unwrap();
        uint256 available = address(this).balance;
        // Wait for the whole bridged amount (counting what is already in the launch), or the grace period
        if (available + contributed < expectedBridge && block.timestamp < listReceivedAt + BRIDGE_GRACE) revert TooEarly();

        if (!l.isContributionActive() || !l.isAllowed(address(this))) revert LaunchNotAccepting();
        uint256 room = l.maxContributionPerWallet() - l.contributions(address(this));
        uint256 amount = available < room ? available : room;
        if (amount == 0 || amount < l.MIN_CONTRIBUTION()) revert NothingToContribute();

        uint256 before = address(this).balance;
        l.contribute{value: amount}();
        uint256 spent = before - address(this).balance;
        contributed += spent;
        emit Contributed(spent);

        // The launch is full: it can take no more, so what is left belongs to pledgers.
        if (l.targetReached()) _close();
    }

    /**
     * @notice True when the vault can no longer contribute anything useful. Before it contributes,
     *         that is only once `MAX_WAIT` has run out: until then the team can link a new launch.
     *         After it contributes, it is once the launch takes no more.
     */
    function closable() public view returns (bool) {
        if (closed || listReceivedAt == 0) return false;
        if (contributed == 0) return block.timestamp > listReceivedAt + MAX_WAIT;
        ILaunchToken l = launch;
        return l.targetReached() || l.saleCancelled() || l.refundsEnabled() || block.timestamp > l.saleEndTime();
    }

    /// @notice Close the vault once it can no longer contribute. Open to anyone.
    function close() external nonReentrant {
        if (!closable()) revert NotClosable();
        _close();
    }

    function _close() private {
        closed = true;
        emit Closed();
        _unwrap();
        _distribute();
    }

    /// @notice True when the launch can no longer complete and contributors are due their ETH back.
    ///         Only counts once the vault has contributed: before that there is nothing to take back.
    function launchFailed() public view returns (bool) {
        if (contributed == 0) return false;
        ILaunchToken l = launch;
        if (l.saleCancelled() || l.refundsEnabled()) return true;
        return !l.targetReached() && block.timestamp > l.saleEndTime();
    }

    /// @notice Take the vault's contribution back from a failed launch and split it as ETH. Open to anyone.
    function refundFromLaunch() external nonReentrant {
        if (!launchFailed()) revert LaunchNotFailed();
        launch.refund();
        if (!closed) {
            closed = true;
            emit Closed();
        }
        _unwrap(); // ETH that arrived as WETH since the last unwrap (DeepSeek D-2)
        _distribute();
    }

    // ------------------------------------------------------------------ collecting

    /// @notice Collect presale tokens and rewards from the launch and split them. Open to anyone.
    function sync() external nonReentrant {
        if (listRoot == bytes32(0)) revert NoList();
        _closeIfDone();
        _collect();
        _unwrap();
        _distribute();
    }

    /**
     * @notice Pull what has vested of a stream paid to this vault (the top-up) and split it across
     *         pledgers. Open to anyone. Claims also pull every such stream, but only while Sablier
     *         charges no withdrawal fee; with a fee, the caller sends it here as msg.value.
     */
    function pullStream(uint256 streamId) external payable nonReentrant {
        if (contributed == 0) revert NothingToPull();
        ILaunchToken l = launch;
        IStreamManager sm = IStreamManager(l.streamManager());
        if (!_isLaunchStream(sm, l, streamId)) revert NotVaultStream();
        (address lockup, ) = sm.getSablierAddresses();
        if (ISablierLockup(lockup).getRecipient(streamId) != address(this)) revert NotVaultStream();
        uint256 before = l.balanceOf(address(this));
        ISablierLockup(lockup).withdrawMax{value: msg.value}(streamId, address(this));
        uint256 pulled = l.balanceOf(address(this)) - before;
        if (pulled == 0) revert NothingToPull();
        emit StreamPulled(streamId, pulled);
        _distribute();
    }

    function _isLaunchStream(IStreamManager sm, ILaunchToken l, uint256 streamId) private view returns (bool) {
        uint256[] memory ids = sm.getStreamIds(address(l));
        for (uint256 i; i < ids.length; ++i) if (ids[i] == streamId) return true;
        return false;
    }

    // ------------------------------------------------------------------ claiming

    /**
     * @notice Pay a list entry what it is owed. Open to anyone; the payout always goes to the
     *         entry's payout address.
     * @param index  The entry's position in the list.
     * @param payout The entry's payout address.
     * @param amount The amount the entry pledged.
     * @param proof  Proof of the entry against `listRoot`.
     */
    function claim(uint256 index, address payout, uint256 amount, bytes32[] calldata proof) external nonReentrant {
        _claim(index, payout, amount, proof, payable(payout));
    }

    /// @notice Claim an entry to another address. Only the entry's payout address can choose this.
    function claimTo(uint256 index, uint256 amount, bytes32[] calldata proof, address payable to) external nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        _claim(index, msg.sender, amount, proof, to);
    }

    /// @notice What an entry could claim now. Excludes amounts the launch has not paid out yet.
    function pending(uint256 index, uint256 amount) external view returns (uint256 tokenAmount, uint256 ethAmount) {
        if (totalShares == 0) return (0, 0);
        (uint256 newTokens, uint256 newEth) = _undistributed();
        uint256 tokenAcc = accTokenPerShare + (newTokens * PRECISION) / totalShares;
        uint256 ethAcc = accEthPerShare + (newEth * PRECISION) / totalShares;
        tokenAmount = (amount * tokenAcc) / PRECISION - _tokenDebt[index];
        ethAmount = (amount * ethAcc) / PRECISION - _ethDebt[index];
    }

    function _claim(uint256 index, address payout, uint256 amount, bytes32[] calldata proof, address payable to) private {
        bytes32 root = listRoot;
        if (root == bytes32(0)) revert NoList();
        if (index >= leafCount || !PledgeTree.verify(root, PledgeTree.leaf(payout, amount), index, proof)) revert InvalidProof();
        if (msg.sender != payout && to != payout) revert NotPayout();

        _closeIfDone();
        _collect();
        _unwrap();
        _distribute();

        uint256 tokenTotal = (amount * accTokenPerShare) / PRECISION;
        uint256 ethTotal = (amount * accEthPerShare) / PRECISION;
        uint256 tokenAmount = tokenTotal - _tokenDebt[index];
        uint256 ethAmount = ethTotal - _ethDebt[index];
        if (tokenAmount == 0 && ethAmount == 0) revert NothingToClaim();

        _tokenDebt[index] = tokenTotal;
        _ethDebt[index] = ethTotal;
        tokensOwed -= tokenAmount;
        ethOwed -= ethAmount;
        emit Claimed(index, payout, to, tokenAmount, ethAmount);

        if (tokenAmount != 0) {
            // The launch token is a standard OpenZeppelin ERC20: transfer returns true or reverts.
            require(launch.transfer(to, tokenAmount), "transfer failed");
        }
        if (ethAmount != 0) {
            (bool ok, ) = to.call{value: ethAmount}("");
            if (!ok) revert EthTransferFailed();
        }
    }

    // ------------------------------------------------------------------ internals

    function _closeIfDone() private {
        if (closable()) {
            closed = true;
            emit Closed();
        }
    }

    /// @dev Ask the launch for presale tokens and rewards. Each call reverts when there is nothing
    ///      to pay, which is normal, so failures are ignored.
    function _collect() private {
        if (contributed == 0) return;
        ILaunchToken l = launch;
        if (!l.migrationCompleted()) return;
        try l.claimPresaleTokens() {} catch {}
        try l.claimRewards() {} catch {}
        _pullStreamsFree(l);
    }

    /// @dev Pull every vested stream paid to this vault, if Sablier charges no fee. Any failure is
    ///      ignored: `pullStream` remains for that.
    function _pullStreamsFree(ILaunchToken l) private {
        if (topUpRequired == 0) return;
        address sm;
        try l.streamManager() returns (address a) { sm = a; } catch { return; }
        // A call to an address with no code can't be caught, so check first
        if (sm.code.length == 0) return;
        uint256[] memory ids;
        try IStreamManager(sm).getStreamIds(address(l)) returns (uint256[] memory x) { ids = x; } catch { return; }
        if (ids.length == 0) return;
        address lockup;
        try IStreamManager(sm).getSablierAddresses() returns (address a, address) { lockup = a; } catch { return; }
        if (lockup.code.length == 0) return;
        for (uint256 i; i < ids.length; ++i) {
            try ISablierLockup(lockup).getRecipient(ids[i]) returns (address r) {
                if (r != address(this)) continue;
                try ISablierLockup(lockup).withdrawMax(ids[i], address(this)) {} catch {}
            } catch {}
        }
    }

    function _unwrap() private {
        address weth = _config.weth;
        if (weth.code.length == 0) return;
        uint256 wrapped = IWETH(weth).balanceOf(address(this));
        if (wrapped != 0) IWETH(weth).withdraw(wrapped);
    }

    /// @dev Tokens and ETH held that have not been split yet. ETH is only split once closed;
    ///      before that it is waiting to be contributed. Launch tokens only count once the vault has
    ///      contributed: until then the launch can still be replaced, and tokens of a replaced
    ///      launch must never enter the books.
    function _undistributed() private view returns (uint256 newTokens, uint256 newEth) {
        if (contributed != 0) newTokens = launch.balanceOf(address(this)) - tokensOwed;
        if (closed) newEth = address(this).balance - ethOwed;
    }

    function _distribute() private {
        uint256 total = totalShares;
        if (total == 0) return; // no list yet: everything waits for it
        (uint256 newTokens, uint256 newEth) = _undistributed();
        // An amount too small to move the accumulator waits for the next call. Otherwise the whole
        // amount is marked owed, so owed totals always cover every claim; dust stays here.
        uint256 tokenPerShare = (newTokens * PRECISION) / total;
        uint256 ethPerShare = (newEth * PRECISION) / total;
        if (tokenPerShare == 0 && ethPerShare == 0) return;
        if (tokenPerShare != 0) {
            accTokenPerShare += tokenPerShare;
            tokensOwed += newTokens;
        } else {
            newTokens = 0;
        }
        if (ethPerShare != 0) {
            accEthPerShare += ethPerShare;
            ethOwed += newEth;
        } else {
            newEth = 0;
        }
        emit Distributed(newTokens, newEth);
    }

    // ------------------------------------------------------------------ views

    function config() external view returns (Config memory) {
        return _config;
    }
}
