// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.19;

import "./interfaces/ITokenSelectToken.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "./interfaces/ISablierLockupV4.sol";



/**
 * @title StreamManager
 * @dev Manages token lockups using Sablier for team, marketing, and community allocations
 */
contract StreamManager is Ownable {

    // Custom Errors
    error InvalidLockupAddress();
    error InvalidBatchLockupAddress();
    error InvalidTokenContract();
    error LockupsAlreadyCreated();
    error InvalidRecipient();
    error NoValidLockups();
    error OnlyLockupAdmin();

    // Sablier contracts
    ISablierLockup public immutable LOCKUP;
    ISablierBatchLockup public immutable BATCH_LOCKUP;
    
    // Events
    event StreamsCreated(
        address indexed tokenContract,
        uint256[] streamIds,
        bool teamLocked,
        bool marketingLocked,
        bool communityLocked
    );

    event LockupAdminUpdated(
        address indexed oldAdmin, 
        address indexed newAdmin
    );

    struct VestingSchedule {
        uint40 startDelay;
        uint40 duration;
    }
    
    // Struct to store lockup results
    struct LockupResult {
        uint256[] streamIds;
        bool teamLocked;
        bool marketingLocked;
        bool communityLocked;
        uint8 streamCount;
    }
    
    // Mapping to track lockups per token contract
    mapping(address => LockupResult) public lockups;

    address public lockupAdmin;

    // Modifiers
    modifier onlyLockupAdmin() {
        if (msg.sender != lockupAdmin) revert OnlyLockupAdmin();
        _;
    }
    
    /**
     * @dev Constructor to set Sablier contract addresses
     * @param _lockup Address of the main Sablier Lockup contract
     * @param _batchLockup Address of the Sablier Batch Lockup contract
     */
    constructor(address _lockup, address _batchLockup) Ownable() {
        if (_lockup == address(0)) revert InvalidLockupAddress();
        if (_batchLockup == address(0)) revert InvalidBatchLockupAddress();
        
        LOCKUP = ISablierLockup(_lockup);
        BATCH_LOCKUP = ISablierBatchLockup(_batchLockup);
        lockupAdmin = msg.sender;
    }

    /** 
    * @dev Update LockupAdmin authority
    * @param _newAdmin Address of new LockupAdmin
    */
    function setLockupAdmin(address _newAdmin) external onlyOwner {
        address oldAdmin = lockupAdmin;
        lockupAdmin = _newAdmin; 

        emit LockupAdminUpdated(oldAdmin, _newAdmin);
    }
    
    /**
     * @dev Get allocations from token contract
     */
    function _getAllocations(address tokenContract) internal view returns (uint256[3] memory allocations) {
        ITokenSelectToken token = ITokenSelectToken(tokenContract);
        allocations[0] = token.teamAllocation();
        allocations[1] = token.marketingAllocation();
        allocations[2] = token.communityRewardsAllocation();
    }
    
    /**
    * @dev Create batch lockups for token allocations
    * @param tokenContract Address of the TokenSelectToken contract
    */
    function lockup(address tokenContract) external onlyLockupAdmin {
        if (tokenContract == address(0)) revert InvalidTokenContract();
        if (lockups[tokenContract].streamCount != 0) revert LockupsAlreadyCreated();
        
        // Get allocations from token contract
        uint256[3] memory allocations = _getAllocations(tokenContract);
        
        // Get vesting schedules from token contract
        (
            uint40 teamStartDelay,
            uint40 teamDuration,
            uint40 marketingStartDelay,
            uint40 marketingDuration,
            uint40 communityStartDelay,
            uint40 communityDuration
        ) = ITokenSelectToken(tokenContract).getVestingSchedules();

        // Calculate timestamps on current time & set schedules
        uint40[6] memory times = _calculateTimestamps(
            allocations,
            [teamStartDelay, teamDuration, marketingStartDelay, marketingDuration, communityStartDelay, communityDuration]
        );
        
        // Get the per-stream recipients from the token, indexed team/marketing/community to
        // match the allocation and schedule arrays. The token resolves the zero-address default
        // to the creator at construction, so none of these can be zero. Read them from the token
        // rather than taking them as arguments: lockup() is onlyLockupAdmin, so passed-in
        // recipients would put the admin key in control of where vested allocations land.
        address[3] memory recipients;
        (recipients[0], recipients[1], recipients[2]) =
            ITokenSelectToken(tokenContract).getStreamRecipients();
        if (recipients[0] == address(0) || recipients[1] == address(0) || recipients[2] == address(0)) {
            revert InvalidRecipient();
        }
        
        // Transfer allocations from token contract to this contract
        ITokenSelectToken(tokenContract).transferAllocations();
        
        // Count valid streams and calculate total
        uint8 batchSize = 0;
        uint256 totalAmount = 0;
        
        for (uint8 i = 0; i < 3; i++) {
            if (allocations[i] > 0 && times[i*2] > 0 && times[i*2+1] > times[i*2]) {
                batchSize++;
                totalAmount += allocations[i];
            }
        }
        
        if (batchSize == 0) revert NoValidLockups();
        
        // Approve and create batch
        IERC20(tokenContract).approve(address(BATCH_LOCKUP), totalAmount);
        
        uint256[] memory streamIds = _createBatchStreams(tokenContract, allocations, times, batchSize, recipients);
        
        // Store results
        _storeResults(tokenContract, streamIds, allocations, times, batchSize);
    }


    /**
     * @dev Get start/end timestamps for each allocation using current time & vesting schedule
     */
    function _calculateTimestamps(
        uint256[3] memory allocations,
        uint40[6] memory schedules
    ) internal view returns (uint40[6] memory times) {
        uint256 currentTime = block.timestamp;
        
        for (uint8 i = 0; i < 3; i++) {
            if (allocations[i] > 0 && schedules[i * 2 + 1] > 0) {
                // Calculate start and end times
                uint256 startTime = currentTime + uint256(schedules[i * 2]);
                uint256 endTime = startTime + uint256(schedules[i * 2 + 1]);

                // These uint40 casts cannot overflow: AllocationValidator caps both the delay and
                // the duration at MAX_VESTING_DELAY / MAX_VESTING_DURATION (36500 days each) at
                // token creation, so the worst case is now + 200 years ~= 8.1e9, against uint40's
                // ~1.1e12. If those bounds are ever raised, revisit this:
                // an overflow here would silently wrap to a past timestamp and vest instantly.
                times[i * 2] = uint40(startTime);
                times[i * 2 + 1] = uint40(endTime);
            }
        }
    }
        
    /**
     * @dev Create batch streams with timestamps
     */
    function _createBatchStreams(
        address tokenContract,
        uint256[3] memory allocations,
        uint40[6] memory times,
        uint8 batchSize,
        address[3] memory recipients
    ) internal returns (uint256[] memory) {
        
        BatchLockup.CreateWithTimestampsLL[] memory batch = new BatchLockup.CreateWithTimestampsLL[](batchSize);
        
        uint8 batchIndex = 0;
        for (uint8 i = 0; i < 3; i++) {
            if (allocations[i] > 0 && times[i*2] > 0 && times[i*2+1] > times[i*2]) {
                batch[batchIndex] = BatchLockup.CreateWithTimestampsLL({
                    sender: msg.sender,
                    recipient: recipients[i],
                    depositAmount: uint128(allocations[i]),
                    cancelable: false,
                    transferable: false,
                    timestamps: Lockup.Timestamps({
                        start: times[i*2],
                        end: times[i*2+1]
                    }),
                    cliffTime: 0,
                    unlockAmounts: LockupLinear.UnlockAmounts({
                        start: 0,
                        cliff: 0
                    }),
                    granularity: 0,
                    shape: "linear"
                });
                batchIndex++;
            }
        }
        
        return BATCH_LOCKUP.createWithTimestampsLL(LOCKUP, IERC20(tokenContract), batch);
    }
    
    /**
     * @dev Store results
     */
    function _storeResults(
        address tokenContract,
        uint256[] memory streamIds,
        uint256[3] memory allocations,
        uint40[6] memory times,
        uint8 batchSize
    ) internal {
        lockups[tokenContract].streamIds = streamIds;
        lockups[tokenContract].streamCount = batchSize;
        
        // Set locked flags
        lockups[tokenContract].teamLocked = (allocations[0] > 0 && times[0] > 0 && times[1] > times[0]);
        lockups[tokenContract].marketingLocked = (allocations[1] > 0 && times[2] > 0 && times[3] > times[2]);
        lockups[tokenContract].communityLocked = (allocations[2] > 0 && times[4] > 0 && times[5] > times[4]);
        
        emit StreamsCreated(
            tokenContract, 
            streamIds, 
            lockups[tokenContract].teamLocked,
            lockups[tokenContract].marketingLocked, 
            lockups[tokenContract].communityLocked
        );
    }
    
    /**
     * @dev Get lockup information for a token contract
     */
    function getLockupInfo(address tokenContract) external view returns (LockupResult memory) {
        return lockups[tokenContract];
    }
    
    /**
     * @dev Get stream ids for a token contract
     */
    function getStreamIds(address tokenContract) external view returns (uint256[] memory) {
        return lockups[tokenContract].streamIds;
    }
    
    /**
     * @dev Get Sablier contract addresses
     */
    function getSablierAddresses() external view returns (address lockupAddress, address batchLockupAddress) {
        return (address(LOCKUP), address(BATCH_LOCKUP));
    }
    
}