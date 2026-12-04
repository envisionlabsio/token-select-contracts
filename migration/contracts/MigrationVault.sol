// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ReentrancyGuard} from "@openzeppelin/contracts/security/ReentrancyGuard.sol";
import {ILaunchToken} from "./interfaces/ILaunchToken.sol";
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

    struct Config {
        address ccipRouter; // CCIP router on this chain
        uint64 sourceChainSelector; // CCIP selector of the source chain
        address sourcePledge; // the MigrationPledge on the source chain
        address team; // the project's wallet: links the launch, and must be the launch's creator
        ILaunchFactory launchFactory; // the token.select factory the launch must come from
        address weth; // wrapped ETH on this chain (Across may deliver it)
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
    event LaunchLinked(address indexed launch, address indexed previous);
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
        (bytes32 root, uint256 count, uint256 total, uint256 raised, uint256 bridged) =
            abi.decode(m.data, (bytes32, uint256, uint256, uint256, uint256));
        if (root == bytes32(0) || total == 0) {
            emit ListIgnored(m.messageId);
            return;
        }
        listRoot = root;
        leafCount = count;
        totalShares = total;
        sourceEthRaised = raised;
        expectedBridge = bridged;
        listReceivedAt = block.timestamp;
        emit ListReceived(m.messageId, root, count, total, raised, bridged);
    }

    // ------------------------------------------------------------------ the launch

    /**
     * @notice Link the launch the ETH goes into. Only the team, only after the list has arrived
     *         (so the ETH to contribute is known), and only before `MAX_WAIT` runs out. The launch
     *         must:
     *         - come from the token.select factory, created by the team's wallet;
     *         - still be able to take the vault (not cancelled, not full, not refunding, not ended);
     *         - have the vault on its wallet list, with the listed-only phase still running;
     *         - finish its sale before `MAX_WAIT` runs out, so the team can't hold pledgers' ETH in a
     *           long sale (audit F1);
     *         - let one wallet contribute all the ETH bridged to the vault, or the whole target if
     *           that is less.
     *         A linked launch can only be replaced once the vault can no longer contribute to it,
     *         and only while the vault has contributed nothing.
     */
    function linkLaunch(address launch_) external {
        Config memory c = _config;
        if (msg.sender != c.team) revert NotTeam();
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

        launch = next;
        emit LaunchLinked(launch_, address(previous));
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
