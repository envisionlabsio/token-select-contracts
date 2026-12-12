// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {IUniswapV2Router, IUniswapV2Factory} from "./interfaces/IUniswapV2Router.sol";
import {IUniswapV2Pair} from "./interfaces/IUniswapV2Pair.sol";
import {IWETH} from "./interfaces/IWETH.sol";
import {IMigrationFactory} from "./interfaces/IMigrationFactory.sol";
import {Client, ICcipRouter, IAcrossSpokePool} from "./interfaces/ICrossChain.sol";
import {PledgeTree} from "./libraries/PledgeTree.sol";
import {PriceGuard} from "./libraries/PriceGuard.sol";

/**
 * @title MigrationPledge
 * @notice Source-chain half of a token.select migration. MigrationFactory creates one of these
 *         for each migration.
 *
 *         Holders pledge the old token here. Each pledge is added to an on-chain list (a Merkle
 *         tree) with the address to be paid on Robinhood Chain and the amount received.
 *
 *         The project (the initiator) sells in three steps, each at least `twapWindow` apart:
 *         prepare, arm, sell. Arming fixes each pool's reference price (its average since
 *         preparing) and the contract's own quote for the sale. At the sale, a pool whose price has
 *         fallen more than `maxDropBps` below its reference is left out, and the sale is refused if
 *         it raises less than the armed minimum. A rise is fine: it means more ETH. The contract
 *         picks the split itself, by each pool's token reserve. In the same transaction it sends
 *         the list's root, totals and the tokens' reference value to the vault through Chainlink
 *         CCIP, and the ETH to the vault through Across. No one else signs.
 *
 *         Pledging closes at `pledgeClosesAt` (at or before `saleOpensAt`); the sale can't be
 *         prepared before then, so the list is fixed before the sale is quoted.
 *
 *         A pledge is final while the migration is alive. Tokens can be withdrawn only if the
 *         migration is cancelled, or the sale window (`saleClosesAt`) or the backstop passes with
 *         no sale; then withdrawals open for everyone at once.
 *
 *         Snapshot rule: with `snapshotRoot` set, a wallet can pledge at most what it held at the
 *         snapshot, so tokens bought later cannot be pledged at all.
 *
 *         Each pledge is paid to the wallet that made it, at the same address on the launch chain;
 *         there is no other payout address to choose, so a tampered page cannot redirect it. Smart
 *         wallets can pledge: Safe and Coinbase Smart Wallet can be deployed at the same address on
 *         Robinhood Chain (their factories are there), and the vault holds their share until they
 *         claim. `isOrdinaryWallet` lets the page show smart-wallet users that note first.
 *
 *         If Across refunds the sale's ETH here and it is still here `BRIDGE_ESCAPE` after the sale,
 *         pledgers can claim it on this chain instead, by the share each pledged.
 */
contract MigrationPledge {
    using SafeERC20 for IERC20;
    using PledgeTree for PledgeTree.Tree;

    enum State {
        Open, // pledging; no sale yet
        Sold, // sold, list and ETH sent to the vault
        Cancelled // cancelled; pledgers withdraw
    }

    /// @notice A Uniswap V2 style pool the sale can use, with its router. Fixed when the migration
    ///         is created. V2 only: V3 pools were removed after review (17 Nov 2026), because moving
    ///         V3 liquidity out of range is invisible to an on-chain price check.
    struct Venue {
        address router;
        address pool; // the V2 pair, for the price check
    }

    struct Config {
        IERC20 token; // the token being migrated
        address initiator; // the project: arms and triggers the sale, can cancel
        uint256 pledgeTarget; // shown on the page; nothing triggers on it
        uint256 minEthToSell; // a sale returning less than this is refused
        uint256 duration; // seconds from creation to the backstop
        bytes32 snapshotRoot; // root of (account, balance at snapshot); zero for no cap
        uint64 pledgeClosesAt; // no pledges from this time on; at or before saleOpensAt (AuditAgent H-1)
        uint64 saleOpensAt; // earliest time the sale can be armed
        uint64 saleClosesAt; // latest time the sale can happen
        uint32 twapWindow; // seconds between arming and selling
        uint16 maxDropBps; // largest fall allowed in a pool's price or ETH before the sale is refused
        address vault; // MigrationVault on the launch chain
        uint256 destinationChainId; // the launch chain's id, for Across
        address destinationWeth; // wrapped ETH on the launch chain, for Across
        uint64 ccipDestinationSelector; // the launch chain's CCIP selector
        uint16 maxBridgeFeeBps; // most the Across relayer can keep
        uint256 minPledge; // smallest pledge, in tokens sent; zero for no minimum
    }

    uint256 public constant MAX_DROP_BPS = 2_000; // 20%
    uint256 public constant MIN_TWAP_WINDOW = 10 minutes;
    uint256 public constant MAX_TWAP_WINDOW = 1 days;
    /// @notice How long an armed sale stays sellable once the window has passed.
    uint256 public constant ARM_VALIDITY = 1 hours;
    uint256 public constant MAX_BRIDGE_FEE_BPS = 200; // 2%
    /// @notice Least the Across relayer must be offered; with nothing, no relayer fills.
    uint256 public constant MIN_BRIDGE_FEE_BPS = 10; // 0.1%
    /// @notice Gas the vault gets to record the list on the launch chain.
    uint256 public constant CCIP_GAS_LIMIT = 300_000;
    /// @notice After the sale, how long ETH refunded by Across can be sent again before pledgers
    ///         can claim it on this chain instead.
    uint256 public constant BRIDGE_ESCAPE = 7 days;
    /// @notice Slack the sale window must have beyond prepare, arm and sell (AuditAgent L-3).
    uint256 public constant SALE_WINDOW_BUFFER = 1 hours;
    /// @notice A retry needs at least this share of the last deposit back: Across refunds the input in
    ///         full, so anything well short of it is a donation, not a refund (AuditAgent M-3).
    uint256 public constant REFUND_TOLERANCE_BPS = 100; // 1%
    /// @dev Code an EIP-7702 wallet carries: 0xef0100 followed by a 20-byte address.
    bytes3 private constant DELEGATION_PREFIX = 0xef0100;
    uint256 private constant BPS = 10_000;

    IMigrationFactory public factory;
    IERC20 public token;
    address public weth;
    IAcrossSpokePool public spokePool;
    ICcipRouter public ccipRouter;
    Config private _config;
    uint256 public backstopTime;

    State public state;
    mapping(address => uint256) public pledged; // received by the contract, for withdrawals
    mapping(address => uint256) public sent; // sent by the pledger, before tax, for the snapshot cap
    uint256 public totalPledged;
    /// @notice Tokens pledgers sent, before any transfer tax. With `totalPledged` it gives the
    ///         token's measured tax, which the contract's own sale quote allows for.
    uint256 public totalSent;

    struct Leaf {
        address payout;
        uint256 amount;
    }

    PledgeTree.Tree private _tree;
    Leaf[] private _leaves;

    // ---- the sale
    uint256 public preparedAt;
    uint256[] private _preparedCumulatives; // per venue: price accumulator when prepared
    uint256 public armedAt;
    uint256 public armedMinEth; // least ETH the sale must raise: the contract's own quote at arming, less maxDropBps
    /// @notice What the pledged tokens were worth in ETH at arming, at each pool's average price since
    ///         `prepare`, before any price impact. Sent to the vault, which requires the launch to top
    ///         pledgers up by the shortfall between this and the ETH that reaches it (HEY GHSA-c6hr).
    uint256 public armedRefValue;
    uint256[] private _armedRef; // per venue: average price from prepare() to arm()
    uint256 public ethRaised;
    bytes32 public listRoot;
    uint256 public bridgedOut; // ETH the vault is due from the first Across deposit
    uint256 public lastDepositAmount; // input of the last Across deposit: what a refund returns
    uint256 public lastFillDeadline;
    uint256 public soldAt;
    bytes private _listMessage;

    // ---- the escape, if Across never delivers
    uint256 public strandedPaid; // ETH paid out through the escape so far
    mapping(address => uint256) public strandedPaidTo;

    Venue[] private _venues;
    bool private _initialized;
    uint256 private _lock;

    event Pledged(address indexed account, address indexed payout, uint256 indexed index, uint256 received, uint256 totalPledged);
    event Prepared(uint256 preparedAt, uint256 armableFrom, uint256 armableUntil);
    event Armed(uint256 armedAt, uint256 sellableFrom, uint256 sellableUntil);
    event Sold(uint256 tokensSold, uint256 ethRaised, bytes32 listRoot, uint256 leafCount, bytes32 ccipMessageId, uint256 bridged, uint256 bridgedOut);
    event Bridged(uint256 amount, uint256 outputAmount, uint32 fillDeadline);
    event ListSent(bytes32 messageId, uint256 fee);
    event Cancelled(address indexed by);
    event Withdrawn(address indexed account, uint256 amount);
    event StrandedClaimed(address indexed account, address to, uint256 amount);

    error AlreadyInitialized();
    error ZeroAddress();
    error ZeroAmount();
    error InvalidConfig();
    error InvalidVenue();
    error NotInitiator();
    error NotAuthorized();
    error Reentrancy();
    error NotOpen();
    error NotSold();
    error NothingPledged();
    error OutsideSaleWindow();
    error NotArmed();
    error NotPrepared();
    error NoUsablePool();
    error BelowMinimum();
    error BridgeFeeTooHigh();
    error FeeTooHigh();
    error TooEarly();
    error NothingToBridge();
    error WithdrawalsClosed();
    error NothingToWithdraw();
    error EthTransferFailed();
    error ProofRequired();
    error InvalidProof();
    error AboveSnapshotBalance();
    error ArmMinimumTooLow();
    error BelowMinPledge();
    error EscapeOpen();
    error PledgingClosed();
    error PledgingNotClosed();
    error RefundNotArrived();

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    modifier onlyInitiator() {
        if (msg.sender != _config.initiator) revert NotInitiator();
        _;
    }

    /// @dev The initiator, or token.select's keeper (factory.keeper()) so the team signs once, at
    ///      prepare(), and the keeper runs arm and sell when their windows open (Miles, 12 Dec). The
    ///      contract's own minimum binds either way; the keeper can only add a higher floor.
    modifier onlyInitiatorOrKeeper() {
        if (msg.sender != _config.initiator) {
            address k = factory.keeper();
            if (k == address(0) || msg.sender != k) revert NotInitiator();
        }
        _;
    }

    /// @dev The template itself can never be initialized.
    constructor() {
        _initialized = true;
    }

    /// @notice Called once by the factory right after it creates this contract.
    function initialize(Config calldata c, Venue[] calldata venues_) external {
        if (_initialized) revert AlreadyInitialized();
        _initialized = true;
        _lock = 1;

        IMigrationFactory f = IMigrationFactory(msg.sender);
        address weth_ = f.weth();
        if (address(c.token) == address(0) || c.initiator == address(0) || c.vault == address(0) || c.destinationWeth == address(0)) {
            revert ZeroAddress();
        }
        if (
            c.duration == 0 || c.minEthToSell == 0 || venues_.length == 0 || address(c.token) == weth_
                || c.saleOpensAt >= c.saleClosesAt || c.saleClosesAt > block.timestamp + c.duration
                || c.pledgeClosesAt <= block.timestamp || c.pledgeClosesAt > c.saleOpensAt
                || c.twapWindow < MIN_TWAP_WINDOW || c.twapWindow > MAX_TWAP_WINDOW
                || c.maxDropBps == 0 || c.maxDropBps > MAX_DROP_BPS
                || c.maxBridgeFeeBps < MIN_BRIDGE_FEE_BPS || c.maxBridgeFeeBps > MAX_BRIDGE_FEE_BPS || c.destinationChainId == 0 || c.minPledge == 0
        ) revert InvalidConfig();
        // The window must fit prepare, arm and sell, with room for one more try (AuditAgent L-3).
        // Prepare can't come before pledgeClosesAt, so the earliest arm is the later of saleOpensAt
        // and pledgeClosesAt + twapWindow.
        uint256 earliestArm = c.saleOpensAt > c.pledgeClosesAt + c.twapWindow ? c.saleOpensAt : c.pledgeClosesAt + c.twapWindow;
        if (c.saleClosesAt < earliestArm + 2 * uint256(c.twapWindow) + SALE_WINDOW_BUFFER) revert InvalidConfig();
        if (!ICcipRouter(f.ccipRouter()).isChainSupported(c.ccipDestinationSelector)) revert InvalidConfig();

        factory = f;
        token = c.token;
        weth = weth_;
        spokePool = IAcrossSpokePool(f.acrossSpokePool());
        ccipRouter = ICcipRouter(f.ccipRouter());
        _config = c;
        backstopTime = block.timestamp + c.duration;

        for (uint256 i; i < venues_.length; ++i) {
            Venue calldata v = venues_[i];
            if (v.router == address(0) || v.pool == address(0)) revert ZeroAddress();
            if (!_pairsTokenWithWeth(v.pool, address(c.token), weth_)) revert InvalidVenue();
            // The router must trade through exactly the pool the price check reads
            if (IUniswapV2Router(v.router).WETH() != weth_) revert InvalidVenue();
            if (IUniswapV2Factory(IUniswapV2Router(v.router).factory()).getPair(address(c.token), weth_) != v.pool) revert InvalidVenue();
            _venues.push(v);
        }
    }

    function _pairsTokenWithWeth(address pool, address token_, address weth_) private view returns (bool) {
        address t0 = IUniswapV2Pair(pool).token0();
        address t1 = IUniswapV2Pair(pool).token1();
        return (t0 == token_ && t1 == weth_) || (t0 == weth_ && t1 == token_);
    }

    /// @dev ETH arrives from V2 routers, from unwrapping WETH, and from Across refunds.
    receive() external payable {}

    // ------------------------------------------------------------------ pledging

    /// @notice Pledge `amount`, paid out to the caller on the launch chain. Only for a migration
    ///         with no snapshot root. Needs an approval first.
    function pledge(uint256 amount) external nonReentrant {
        if (_config.snapshotRoot != bytes32(0)) revert ProofRequired();
        if (amount < _config.minPledge) revert BelowMinPledge();
        _pledge(amount);
    }

    /**
     * @notice Pledge `amount`, up to the balance the caller held at the snapshot. Paid out to the
     *         caller on the launch chain. Each pledge must be at least `minPledge`, except one that
     *         pledges everything the caller has left of its snapshot balance after an earlier pledge.
     * @param snapshotBalance The caller's balance at the snapshot, as published with the root.
     * @param proof           Proof of (caller, snapshotBalance) against `snapshotRoot`.
     */
    function pledgeWithProof(uint256 amount, uint256 snapshotBalance, bytes32[] calldata proof)
        external
        nonReentrant
    {
        bytes32 root = _config.snapshotRoot;
        if (root == bytes32(0)) revert InvalidProof();
        bytes32 leaf = keccak256(bytes.concat(keccak256(abi.encode(msg.sender, snapshotBalance))));
        if (!MerkleProof.verifyCalldata(proof, root, leaf)) revert InvalidProof();
        uint256 alreadySent = sent[msg.sender];
        if (alreadySent + amount > snapshotBalance) revert AboveSnapshotBalance();
        if (amount < _config.minPledge && !(alreadySent != 0 && alreadySent + amount == snapshotBalance)) revert BelowMinPledge();
        _pledge(amount);
    }

    /// @notice True for an ordinary wallet, including an EIP-7702 wallet; false for a smart wallet.
    ///         For the page only: smart wallets can pledge, but see a note first.
    function isOrdinaryWallet(address account) public view returns (bool) {
        uint256 size = account.code.length;
        if (size == 0) return true;
        if (size != 23) return false;
        return bytes3(account.code) == DELEGATION_PREFIX;
    }

    /**
     * @notice True while pledges are taken: before `pledgeClosesAt`. `prepare` can only be called
     *         after that, and pledging also stays shut once it has been (a redundant safety net), so
     *         a pledge can never enlarge a sale that has been quoted (AuditAgent H-1).
     */
    function pledgingOpen() public view returns (bool) {
        return state == State.Open && block.timestamp < _config.pledgeClosesAt && preparedAt == 0 && armedAt == 0;
    }

    /// @dev Credits what arrived, not what was sent, so a transfer tax is borne by the pledger.
    function _pledge(uint256 amount) private {
        if (state != State.Open) revert NotOpen();
        if (!pledgingOpen()) revert PledgingClosed();
        if (amount == 0) revert ZeroAmount();
        address payout = msg.sender;

        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        uint256 received = token.balanceOf(address(this)) - before;
        if (received == 0) revert ZeroAmount();

        sent[msg.sender] += amount;
        totalSent += amount;
        pledged[msg.sender] += received;
        totalPledged += received;

        uint256 index = _tree.insert(PledgeTree.leaf(payout, received));
        _leaves.push(Leaf(payout, received));

        emit Pledged(msg.sender, payout, index, received, totalPledged);
    }

    // ------------------------------------------------------------------ selling

    /**
     * @notice First step of the sale, and the only one the team signs: arm and sell can then be run
     *         by token.select's keeper. Only once pledging has closed (`pledgeClosesAt`): records
     *         each V2 pool's price accumulator. `arm` can follow
     *         between `twapWindow` and `twapWindow + ARM_VALIDITY` from now. Preparing again
     *         restarts it and cancels any arming.
     * @dev Gives `arm` an average from before it, so neither a dump right after arming (DeepSeek
     *      D-1) nor one timed right before it can set the reference.
     */
    function prepare() external onlyInitiator {
        if (state != State.Open) revert NotOpen();
        // Starting the sale can never cut pledging short (Miles, 18 Nov)
        if (block.timestamp < _config.pledgeClosesAt) revert PledgingNotClosed();
        if (block.timestamp >= _config.saleClosesAt) revert OutsideSaleWindow();
        preparedAt = block.timestamp;
        armedAt = 0;
        delete _preparedCumulatives;
        for (uint256 i; i < _venues.length; ++i) {
            address pool = _venues[i].pool;
            _preparedCumulatives.push(PriceGuard.v2Cumulative(pool, IUniswapV2Pair(pool).token0() == address(token)));
        }
        emit Prepared(block.timestamp, block.timestamp + _config.twapWindow, block.timestamp + _config.twapWindow + ARM_VALIDITY);
    }

    /**
     * @notice Second step: fixes each pool's reference price, its average since `prepare`. A
     *         dump or pump just before or after arming barely moves it; lowering it takes holding
     *         the price down for the whole `twapWindow` before arming. The sale can go through between `twapWindow` and
     *         `twapWindow + ARM_VALIDITY` from now, refused if a pool's price is then more than
     *         `maxDropBps` below its reference. Each arming uses up its preparation, so arming
     *         again after a dump needs a new `prepare` and a full `twapWindow` of the lower price.
     *
     *         The contract quotes the sale itself: every pool, split by each pool's token reserve,
     *         at the pool's reference price and current depth, less the token's measured transfer tax. The sale must raise at least that quote less
     *         `maxDropBps`, whatever the initiator passes (HEY GHSA-c6hr). It also records what the
     *         pledged tokens were worth at the reference prices (`armedRefValue`).
     * @param minEth A higher floor the initiator may add, at least `minEthToSell`. It can only raise
     *               the contract's own minimum, never lower it.
     */
    function arm(uint256 minEth) external onlyInitiatorOrKeeper {
        if (state != State.Open) revert NotOpen();
        if (minEth < _config.minEthToSell) revert ArmMinimumTooLow();
        if (block.timestamp < _config.saleOpensAt || block.timestamp >= _config.saleClosesAt) revert OutsideSaleWindow();
        uint256 prepared = preparedAt;
        uint256 twapWindow = _config.twapWindow;
        if (prepared == 0 || block.timestamp < prepared + twapWindow || block.timestamp > prepared + twapWindow + ARM_VALIDITY) {
            revert NotPrepared();
        }
        preparedAt = 0; // one arming per preparation
        armedAt = block.timestamp;
        delete _armedRef;
        uint256 count = _venues.length;
        uint256[] memory rToken = new uint256[](count);
        uint256[] memory rEth = new uint256[](count);
        uint256[] memory vToken = new uint256[](count);
        uint256[] memory vEth = new uint256[](count);
        uint256 sumToken;
        for (uint256 i; i < count; ++i) {
            address pool = _venues[i].pool;
            bool tokenIs0 = IUniswapV2Pair(pool).token0() == address(token);
            _armedRef.push(PriceGuard.v2Average(pool, tokenIs0, _preparedCumulatives[i], block.timestamp - prepared));
            (rToken[i], rEth[i]) = _reserves(pool, tokenIs0);
            // Weight by the pool's reserve at the reference price, not its spot reserve: a flash
            // loan inside this transaction can move spot reserves but barely moves depth (HEY, 10 Dec)
            (vToken[i], vEth[i]) = _atPrice(rToken[i], rEth[i], _armedRef[i]);
            sumToken += vToken[i];
        }

        // The contract's own quote and the reference value, split the way sell() will split
        uint256 total = token.balanceOf(address(this));
        uint256 quote;
        uint256 refValue;
        if (sumToken != 0 && total != 0) {
            for (uint256 i; i < count; ++i) {
                uint256 amount = Math.mulDiv(total, vToken[i], sumToken);
                if (amount == 0) continue;
                refValue += Math.mulDiv(amount, _armedRef[i], 1 << 112);
                // What reaches the pool after the token's transfer tax, as measured on the pledges
                uint256 arriving = totalSent == 0 ? amount : Math.mulDiv(amount, totalPledged, totalSent);
                // Quoted at the reference price, with the pool's current depth, so a pump or dump
                // around arm() can't move the minimum (Kimi): the pool's reserves at that price
                quote += _amountOut(arriving, vToken[i], vEth[i]);
            }
        }
        uint256 ownMin = (quote * (BPS - _config.maxDropBps)) / BPS;
        armedMinEth = minEth > ownMin ? minEth : ownMin;
        armedRefValue = refValue;
        emit Armed(block.timestamp, block.timestamp + twapWindow, block.timestamp + twapWindow + ARM_VALIDITY);
    }

    /// @dev A pool's reserves, token side first.
    function _reserves(address pool, bool tokenIs0) private view returns (uint256 rToken, uint256 rEth) {
        (uint112 r0, uint112 r1, ) = IUniswapV2Pair(pool).getReserves();
        (rToken, rEth) = tokenIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    /// @dev The reserves a constant-product pool with the same depth (rToken * rEth) would hold at
    ///      `price` (ETH per token, UQ112.112).
    function _atPrice(uint256 rToken, uint256 rEth, uint256 price) private pure returns (uint256 vToken, uint256 vEth) {
        if (price == 0 || rToken == 0 || rEth == 0) return (0, 0);
        uint256 k = rToken * rEth; // two uint112 values: can't overflow
        vToken = Math.sqrt(Math.mulDiv(k, 1 << 112, price));
        if (vToken == 0) return (0, 0);
        vEth = k / vToken;
    }

    /// @dev Uniswap V2's getAmountOut with its 0.3% fee.
    function _amountOut(uint256 amountIn, uint256 rIn, uint256 rOut) private pure returns (uint256) {
        if (amountIn == 0 || rIn == 0 || rOut == 0) return 0;
        uint256 inWithFee = amountIn * 997;
        return (inWithFee * rOut) / (rIn * 1000 + inWithFee);
    }

    /**
     * @notice Sell every token held across the pools, then send the list and the ETH to the vault.
     *         The contract picks the split: every pool whose price passes the check, in proportion
     *         to its token reserve, so equal-priced pools end at the same price and none is drained.
     *         A pool whose price has fallen more than `maxDropBps` below its reference is left out
     *         (HEY GHSA-c6hr).
     * @param minEthOut     A higher floor the initiator may add from the page's live quote. The sale
     *                      must raise at least the larger of this and `armedMinEth`, so a sandwich
     *                      around it reverts the whole sale (AuditAgent M-2).
     * @param relayerFeeBps Share of the bridged ETH the Across relayer keeps, from a live Across quote.
     *                      `MIN_BRIDGE_FEE_BPS` to `maxBridgeFeeBps`. The vault's amount is worked out
     *                      from what the sale actually raised, so a change in proceeds between the quote
     *                      and the transaction can't make the sale revert (AuditAgent M-1, L-2).
     * @dev msg.value is not used; the CCIP fee comes out of the sale.
     */
    function sell(uint256 minEthOut, uint256 relayerFeeBps) external onlyInitiatorOrKeeper nonReentrant {
        if (state != State.Open) revert NotOpen();
        if (block.timestamp >= backstopTime || block.timestamp >= _config.saleClosesAt) revert OutsideSaleWindow();
        uint256 armed = armedAt;
        uint256 twapWindow = _config.twapWindow;
        if (armed == 0 || block.timestamp < armed + twapWindow || block.timestamp > armed + twapWindow + ARM_VALIDITY) revert NotArmed();
        if (totalPledged == 0) revert NothingPledged();
        if (relayerFeeBps < MIN_BRIDGE_FEE_BPS || relayerFeeBps > _config.maxBridgeFeeBps) revert BridgeFeeTooHigh();

        state = State.Sold;
        soldAt = block.timestamp;
        (uint256 total, uint256 raised) = _sellAll();
        if (raised < armedMinEth || raised < minEthOut) revert BelowMinimum();
        ethRaised = raised;

        // 1. the list, through CCIP. Its fee depends on the message's length, not its values, so it
        //    is quoted first and the vault's amount worked out from what is left to bridge.
        bytes32 root = _tree.root();
        listRoot = root;
        uint256 count = _tree.count;
        _listMessage = abi.encode(root, count, totalPledged, raised, raised, armedRefValue);
        uint256 fee = ccipRouter.getFee(_config.ccipDestinationSelector, _ccipMessage());
        if (fee * 20 > raised) revert FeeTooHigh();
        uint256 toBridge = raised - fee;
        uint256 outputAmount = _outputFor(toBridge, relayerFeeBps);
        _listMessage = abi.encode(root, count, totalPledged, raised, outputAmount, armedRefValue);
        bytes32 messageId = _sendList(fee);

        // 2. the ETH, through Across
        bridgedOut = outputAmount;
        _bridge(toBridge, outputAmount);

        emit Sold(total, raised, root, count, messageId, toBridge, outputAmount);
    }

    /// @dev What the vault receives when `amount` is bridged and the relayer keeps `feeBps`. Rounded
    ///      up, so the relayer never keeps more than `feeBps`.
    function _outputFor(uint256 amount, uint256 feeBps) private pure returns (uint256) {
        return (amount * (BPS - feeBps) + BPS - 1) / BPS;
    }

    /// @dev Sells the whole token balance across every pool that passes the price check, in
    ///      proportion to each pool's token reserve at its reference price (flash-loan resistant).
    ///      The last pool used takes the rounding remainder.
    function _sellAll() private returns (uint256 total, uint256 raised) {
        uint256 count = _venues.length;
        uint256[] memory weight = new uint256[](count);
        uint256 sum;
        uint256 last;
        for (uint256 i; i < count; ++i) {
            address pool = _venues[i].pool;
            bool tokenIs0 = IUniswapV2Pair(pool).token0() == address(token);
            if (!PriceGuard.v2Ok(pool, tokenIs0, _armedRef[i], _config.maxDropBps)) continue;
            (uint256 rT, uint256 rE) = _reserves(pool, tokenIs0);
            (weight[i], ) = _atPrice(rT, rE, _armedRef[i]); // depth at the reference price, as in arm()
            if (weight[i] == 0) continue;
            sum += weight[i];
            last = i;
        }
        if (sum == 0) revert NoUsablePool();

        total = token.balanceOf(address(this));
        uint256 ethBefore = address(this).balance;
        uint256 remaining = total;
        for (uint256 i; i < count; ++i) {
            if (weight[i] == 0) continue;
            uint256 amount = i == last ? remaining : Math.mulDiv(total, weight[i], sum);
            remaining -= amount;
            if (amount != 0) _sellInto(_venues[i], amount);
        }
        _unwrap();
        raised = address(this).balance - ethBefore;
    }

    function _sellInto(Venue memory v, uint256 amount) private {
        token.forceApprove(v.router, amount);
        address[] memory path = new address[](2);
        path[0] = address(token);
        path[1] = weth;
        // No minimum per swap: the whole sale is held to `armedMinEth`
        IUniswapV2Router(v.router).swapExactTokensForETHSupportingFeeOnTransferTokens(amount, 0, path, address(this), block.timestamp);
        token.forceApprove(v.router, 0);
    }

    function _unwrap() private {
        uint256 wrapped = IWETH(weth).balanceOf(address(this));
        if (wrapped != 0) IWETH(weth).withdraw(wrapped);
    }

    function _ccipMessage() private view returns (Client.EVM2AnyMessage memory) {
        return Client.EVM2AnyMessage({
            receiver: abi.encode(_config.vault),
            data: _listMessage,
            tokenAmounts: new Client.EVMTokenAmount[](0),
            feeToken: address(0),
            extraArgs: Client.extraArgsV2(CCIP_GAS_LIMIT, true)
        });
    }

    /// @dev Sends the list, paying `fee` from the sale's ETH.
    function _sendList(uint256 fee) private returns (bytes32 messageId) {
        messageId = ccipRouter.ccipSend{value: fee}(_config.ccipDestinationSelector, _ccipMessage());
        emit ListSent(messageId, fee);
    }

    function _bridge(uint256 amount, uint256 outputAmount) private {
        if (amount == 0) revert NothingToBridge();
        uint32 deadline = uint32(block.timestamp) + spokePool.fillDeadlineBuffer() - 60;
        lastFillDeadline = deadline;
        lastDepositAmount = amount;
        spokePool.depositV3{value: amount}(
            address(this),
            _config.vault,
            weth,
            _config.destinationWeth,
            amount,
            outputAmount,
            _config.destinationChainId,
            address(0),
            uint32(block.timestamp),
            deadline,
            0,
            ""
        );
        emit Bridged(amount, outputAmount, deadline);
    }

    /**
     * @notice If Across did not deliver and refunded this contract, send the ETH to the vault
     *         again. Anyone can call it once the last deposit's fill deadline has passed and its
     *         refund has landed. The relayer is offered the most it may keep (`maxBridgeFeeBps`),
     *         so nobody can resend it on terms no relayer will fill.
     * @dev Needs the balance to cover the last deposit, less `REFUND_TOLERANCE_BPS`, so ETH sent in
     *      by someone else can't stand in for the refund and push the deadline out while the real
     *      refund is still on its way (AuditAgent M-3). A refund that falls short is never stuck:
     *      it is claimable through `claimStranded` once the escape opens.
     */
    function rebridge() external nonReentrant {
        if (state != State.Sold) revert NotSold();
        if (block.timestamp <= lastFillDeadline) revert TooEarly();
        if (escapeOpen()) revert EscapeOpen();
        _unwrap();
        uint256 amount = address(this).balance;
        if (amount * BPS < lastDepositAmount * (BPS - REFUND_TOLERANCE_BPS)) revert RefundNotArrived();
        _bridge(amount, _outputFor(amount, _config.maxBridgeFeeBps));
    }

    /**
     * @notice Send the list to the vault again, for a CCIP message that never arrived. Anyone can
     *         call it and pays the CCIP fee; the vault ignores every copy after the first.
     */
    function resendList() external payable nonReentrant {
        if (state != State.Sold) revert NotSold();
        Client.EVM2AnyMessage memory m = _ccipMessage();
        uint256 fee = ccipRouter.getFee(_config.ccipDestinationSelector, m);
        if (msg.value < fee) revert FeeTooHigh();
        bytes32 messageId = ccipRouter.ccipSend{value: fee}(_config.ccipDestinationSelector, m);
        emit ListSent(messageId, fee);
        if (msg.value > fee) {
            (bool ok, ) = msg.sender.call{value: msg.value - fee}("");
            if (!ok) revert EthTransferFailed();
        }
    }

    /// @notice Call the migration off before the sale. Pledgers can then withdraw. Cannot be undone.
    function cancel() external {
        if (msg.sender != _config.initiator && msg.sender != factory.owner()) revert NotAuthorized();
        if (state != State.Open) revert NotOpen();
        state = State.Cancelled;
        emit Cancelled(msg.sender);
    }

    // ------------------------------------------------------------------ the escape

    /// @notice True once `BRIDGE_ESCAPE` has passed since the sale. From then on ETH refunded by
    ///         Across is not sent again; pledgers claim it here.
    function escapeOpen() public view returns (bool) {
        return state == State.Sold && block.timestamp > soldAt + BRIDGE_ESCAPE && block.timestamp > lastFillDeadline;
    }

    /**
     * @notice Claim the caller's share of ETH that Across refunded and that was never delivered,
     *         paid to `to` (zero for the caller). The share is what the caller pledged over
     *         everything pledged, of all the ETH that has reached the contract since the escape
     *         opened, including refunds that land after earlier claims. Call again for more.
     *         Normally there is nothing here: the ETH reached the vault and the vault pays pledgers.
     */
    function claimStranded(address payable to) external nonReentrant {
        if (!escapeOpen()) revert TooEarly();
        if (to == address(0)) to = payable(msg.sender);
        _unwrap();
        uint256 total = address(this).balance + strandedPaid;
        uint256 due = (total * pledged[msg.sender]) / totalPledged - strandedPaidTo[msg.sender];
        if (due == 0) revert NothingToWithdraw();
        strandedPaidTo[msg.sender] += due;
        strandedPaid += due;
        emit StrandedClaimed(msg.sender, to, due);
        (bool ok, ) = to.call{value: due}("");
        if (!ok) revert EthTransferFailed();
    }

    // ------------------------------------------------------------------ withdrawals

    /// @notice True once pledgers can take their tokens back: after a cancel, or once the sale
    ///         window or the backstop has passed with no sale.
    function withdrawalsOpen() public view returns (bool) {
        return state == State.Cancelled
            || (state == State.Open && (block.timestamp >= _config.saleClosesAt || block.timestamp >= backstopTime));
    }

    /// @notice Take back everything the caller pledged. Only after a cancel or the backstop.
    function withdraw() external nonReentrant {
        _withdraw(pledged[msg.sender]);
    }

    /// @notice Take back part of a pledge, for a token that limits transfer size.
    function withdrawPart(uint256 amount) external nonReentrant {
        if (amount > pledged[msg.sender]) revert NothingToWithdraw();
        _withdraw(amount);
    }

    function _withdraw(uint256 amount) private {
        if (!withdrawalsOpen()) revert WithdrawalsClosed();
        if (amount == 0) revert NothingToWithdraw();
        pledged[msg.sender] -= amount;
        totalPledged -= amount;
        // A token that taxes the sender can leave the contract short; the last one out gets what is left.
        uint256 balance = token.balanceOf(address(this));
        uint256 paid = amount > balance ? balance : amount;
        if (paid != 0) token.safeTransfer(msg.sender, paid);
        emit Withdrawn(msg.sender, paid);
    }

    // ------------------------------------------------------------------ views

    function config() external view returns (Config memory) {
        return _config;
    }

    function initiator() external view returns (address) {
        return _config.initiator;
    }

    function venues() external view returns (Venue[] memory) {
        return _venues;
    }

    function leafCount() external view returns (uint256) {
        return _tree.count;
    }

    /// @notice The root of the pledge list as it stands now (final once sold).
    function currentRoot() external view returns (bytes32) {
        return _tree.root();
    }

    /// @notice Pledge list entries [start, end): payout address and amount, in tree order.
    function leavesBatch(uint256 start, uint256 end) external view returns (Leaf[] memory out) {
        if (end > _leaves.length) end = _leaves.length;
        if (start > end) start = end;
        out = new Leaf[](end - start);
        for (uint256 i = start; i < end; ++i) out[i - start] = _leaves[i];
    }

    /// @notice The payload sent to the vault: (root, leafCount, totalPledged, ethRaised, bridgedOut).
    function listMessage() external view returns (bytes memory) {
        return _listMessage;
    }
}
