// SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import { ORA } from "./OracleToken.sol";
import { StatisticsUtils } from "../utils/StatisticsUtils.sol";

contract StakingOracle {
    using StatisticsUtils for uint256[];

    /////////////////
    /// Errors //////
    /////////////////

    error NodeNotRegistered();
    error InsufficientStake();
    error NodeAlreadyRegistered();
    error NoRewardsAvailable();
    error OnlyPastBucketsAllowed();
    error NodeAlreadySlashed();
    error AlreadyReportedInCurrentBucket();
    error NotDeviated();
    error WaitingPeriodNotOver();
    error InvalidPrice();
    error IndexOutOfBounds();
    error NodeNotAtGivenIndex();
    error TransferFailed();
    error MedianNotRecorded();
    error BucketMedianAlreadyRecorded();
    error NodeDidNotReport();

    //////////////////////
    /// State Variables //
    //////////////////////

    ORA public oracleToken;

    struct OracleNode {
        uint256 stakedAmount;
        uint256 lastReportedBucket;
        uint256 reportCount;
        uint256 claimedReportCount;
        uint256 firstBucket; // block when node registered
        bool active;
    }

    struct BlockBucket {
        mapping(address => bool) slashedOffenses;
        address[] reporters;
        uint256[] prices;
        uint256 medianPrice;
    }

    mapping(address => OracleNode) public nodes;
    mapping(uint256 => BlockBucket) public blockBuckets; // one bucket per 24 blocks
    address[] public nodeAddresses;

    uint256 public constant MINIMUM_STAKE = 100 ether;
    uint256 public constant BUCKET_WINDOW = 24; // 24 blocks
    uint256 public constant SLASHER_REWARD_PERCENTAGE = 10;
    uint256 public constant REWARD_PER_REPORT = 1 ether; // ORA Token reward per report
    uint256 public constant INACTIVITY_PENALTY = 1 ether;
    uint256 public constant MISREPORT_PENALTY = 100 ether;
    uint256 public constant MAX_DEVIATION_BPS = 1000; // 10% default threshold
    uint256 public constant WAITING_PERIOD = 2; // 2 buckets after last report before exit allowed

    ////////////////
    /// Events /////
    ////////////////

    event NodeRegistered(address indexed node, uint256 stakedAmount);
    event PriceReported(address indexed node, uint256 price, uint256 bucketNumber);
    event BucketMedianRecorded(uint256 indexed bucketNumber, uint256 medianPrice);
    event NodeSlashed(address indexed node, uint256 amount);
    event NodeRewarded(address indexed node, uint256 amount);
    event StakeAdded(address indexed node, uint256 amount);
    event NodeExited(address indexed node, uint256 amount);

    ///////////////////
    /// Modifiers /////
    ///////////////////

    /**
     * @notice Modifier to restrict function access to registered oracle nodes
     * @dev Checks if the sender has a registered node in the mapping
     */
    modifier onlyNode() {
        if (nodes[msg.sender].active == false) revert NodeNotRegistered();
        _;
    }

    ///////////////////
    /// Constructor ///
    ///////////////////

    constructor(address oraTokenAddress) {
        oracleToken = ORA(payable(oraTokenAddress));
    }

    ///////////////////
    /// Functions /////
    ///////////////////

    /**
     * @notice Registers a new oracle node with initial ORA token stake
     * @dev Creates a new OracleNode struct and adds the sender to the nodeAddresses array.
     *      Requires minimum stake amount and prevents duplicate registrations.
     */
    function registerNode(uint256 amount) public {
        if (amount < MINIMUM_STAKE) revert InsufficientStake();
        if (nodes[msg.sender].firstBucket != 0) revert NodeAlreadyRegistered();

        // set node
        nodes[msg.sender] = OracleNode(amount, 0, 0, 0, getCurrentBucketNumber(), true);
        // set nodeAddresses
        nodeAddresses.push(msg.sender);

        // transfer ORA
        oracleToken.transferFrom(msg.sender, address(this), amount);

        // emit
        emit NodeRegistered(msg.sender, amount);
    }

    /**
     * @notice Updates the price reported by an oracle node (only registered nodes)
     * @dev Updates the node's lastReportedBucket and price in that bucket. Requires sufficient stake.
     * @param price The new price value to report
     */
    function reportPrice(uint256 price) public onlyNode {
        if (price == 0) revert InvalidPrice();
        if (MINIMUM_STAKE > getEffectiveStake(msg.sender)) revert InsufficientStake();

        OracleNode storage node = nodes[msg.sender];
        uint256 bucketNumber = getCurrentBucketNumber();
        if (node.lastReportedBucket == bucketNumber) revert AlreadyReportedInCurrentBucket();

        blockBuckets[bucketNumber].reporters.push(msg.sender);
        blockBuckets[bucketNumber].prices.push(price);

        node.lastReportedBucket = bucketNumber;
        node.reportCount++;

        emit PriceReported(msg.sender, price, bucketNumber);
    }

    /**
     * @notice Allows active and inactive nodes to claim accumulated ORA token rewards
     * @dev Calculates rewards based on time elapsed since last claim.
     */
    function claimReward() public {
        OracleNode storage node = nodes[msg.sender];
        if (node.firstBucket == 0) revert NodeNotRegistered();

        uint256 delta = node.reportCount - node.claimedReportCount;
        if (delta == 0) revert NoRewardsAvailable();

        node.claimedReportCount = node.reportCount;
        uint256 amount = delta * REWARD_PER_REPORT;
        oracleToken.mint(msg.sender, amount);

        emit NodeRewarded(msg.sender, amount);
    }

    /**
     * @notice Allows a registered node to increase its ORA token stake
     */
    function addStake(uint256 amount) public onlyNode {
        if (amount == 0) revert InsufficientStake();

        nodes[msg.sender].stakedAmount = nodes[msg.sender].stakedAmount + amount;

        oracleToken.transferFrom(msg.sender, address(this), amount);

        emit StakeAdded(msg.sender, amount);
    }

    /**
     * @notice Records the median price for a bucket once sufficient reports are available
     * @dev Anyone who uses the oracle's price feed can call this function to record the median price for a bucket.
     * @param bucketNumber The bucket number to finalize
     */
    function recordBucketMedian(uint256 bucketNumber) public {
        if (bucketNumber >= getCurrentBucketNumber()) revert OnlyPastBucketsAllowed();
        BlockBucket storage blockBucket = blockBuckets[bucketNumber];

        if (blockBucket.medianPrice != 0) revert BucketMedianAlreadyRecorded();

        uint256[] memory prices = blockBucket.prices;
        prices.sort();
        uint256 median = prices.getMedian();

        blockBucket.medianPrice = median;
        emit BucketMedianRecorded(bucketNumber, median);
    }

    /**
     * @notice Slashes a node for giving a price that is deviated too far from the average
     * @param nodeToSlash The address of the node to slash
     * @param bucketNumber The bucket number to slash the node from
     * @param reportIndex The index of node in the prices and reporters arrays
     * @param nodeAddressesIndex The index of the node to slash in the nodeAddresses array
     */
    function slashNode(
        address nodeToSlash,
        uint256 bucketNumber,
        uint256 reportIndex,
        uint256 nodeAddressesIndex
    ) public {
        if (bucketNumber >= getCurrentBucketNumber()) revert OnlyPastBucketsAllowed();
        BlockBucket storage blockBucket = blockBuckets[bucketNumber];
        uint256 medianPrice = blockBucket.medianPrice;
        if (medianPrice == 0) revert MedianNotRecorded();
        if (blockBucket.slashedOffenses[nodeToSlash]) revert NodeAlreadySlashed();

        if (reportIndex >= blockBucket.reporters.length) revert IndexOutOfBounds();
        if (blockBucket.reporters[reportIndex] != nodeToSlash) revert NodeNotAtGivenIndex();
        if (nodeAddressesIndex >= nodeAddresses.length) revert IndexOutOfBounds();
        if (nodeAddresses[nodeAddressesIndex] != nodeToSlash) revert NodeNotAtGivenIndex();

        uint256 reportedPrice = blockBucket.prices[reportIndex];
        if (reportedPrice == 0) revert NodeDidNotReport();
        if (!_checkPriceDeviated(reportedPrice, medianPrice)) revert NotDeviated();
        blockBucket.slashedOffenses[nodeToSlash] = true;

        OracleNode storage node = nodes[nodeToSlash];
        uint256 penalty = MISREPORT_PENALTY > node.stakedAmount ? node.stakedAmount : MISREPORT_PENALTY;
        node.stakedAmount -= penalty;

        if (node.stakedAmount == 0) {
            _removeNode(nodeToSlash, nodeAddressesIndex);
            emit NodeExited(nodeToSlash, 0);
        }

        uint256 slasherReward = (penalty * SLASHER_REWARD_PERCENTAGE) / 100;
        bool success = oracleToken.transfer(msg.sender, slasherReward);
        if (!success) revert TransferFailed();

        emit NodeSlashed(nodeToSlash, penalty);
    }

    /**
     * @notice Allows a registered node to exit the system and withdraw their stake
     * @dev Removes the node from the system and sends the stake to the node.
     *      Requires that the the initial waiting period has passed to ensure the
     *      node has been slashed if it reported a bad price before allowing it to exit.
     * @param index The index of the node to remove in nodeAddresses
     */
    function exitNode(uint256 index) public onlyNode {
        OracleNode storage node = nodes[msg.sender];
        if (node.lastReportedBucket + WAITING_PERIOD > getCurrentBucketNumber()) revert WaitingPeriodNotOver();

        uint256 amount = getEffectiveStake(msg.sender);
        _removeNode(msg.sender, index);
        node.stakedAmount = 0;

        bool success = oracleToken.transfer(msg.sender, amount);
        if (!success) revert TransferFailed();

        emit NodeExited(msg.sender, amount);
    }

    ////////////////////////
    /// View Functions /////
    ////////////////////////

    /**
     * @notice Returns the current bucket number
     * @dev Returns the current bucket number based on the block number
     * @return The current bucket number
     */
    function getCurrentBucketNumber() public view returns (uint256) {
        return (block.number / BUCKET_WINDOW) + 1;
    }

    /**
     * @notice Returns the list of registered oracle node addresses
     * @return Array of registered oracle node addresses
     */
    function getNodeAddresses() public view returns (address[] memory) {
        return nodeAddresses;
    }

    /**
     * @notice Returns the stored median price from the most recently completed bucket
     * @dev Requires that the median for the bucket be recorded via recordBucketMedian
     * @return The median price for the last finalized bucket
     */
    function getLatestPrice() public view returns (uint256) {
        uint256 lastCompletedBucket = getCurrentBucketNumber() - 1;
        uint256 median = blockBuckets[lastCompletedBucket].medianPrice;
        if (median == 0) revert MedianNotRecorded();
        return median;
    }

    /**
     * @notice Returns the stored median price from a specified bucket
     * @param bucketNumber The bucket number to read the median price from
     * @return The median price stored for the bucket
     */
    function getPastPrice(uint256 bucketNumber) public view returns (uint256) {
        if (bucketNumber > getCurrentBucketNumber()) revert OnlyPastBucketsAllowed();
        uint256 median = blockBuckets[bucketNumber].medianPrice;
        if (median == 0) revert MedianNotRecorded();
        return median;
    }

    /**
     * @notice Returns the price and slashed status of a node at a given bucket
     * @param nodeAddress The address of the node to get the data for
     * @param bucketNumber The bucket number to get the data from
     * @return price The price of the node at the specified bucket
     * @return slashed The slashed status of the node at the specified bucket
     */
    function getSlashedStatus(
        address nodeAddress,
        uint256 bucketNumber
    ) public view returns (uint256 price, bool slashed) {
        BlockBucket storage blockBucket = blockBuckets[bucketNumber];
        slashed = blockBucket.slashedOffenses[nodeAddress];

        uint256 nodeIndex;
        uint256 len = blockBucket.prices.length;
        for (uint256 i; i < len; ++i) {
            if (blockBucket.reporters[i] == nodeAddress) {
                nodeIndex = i;
                break;
            }
        }

        price = blockBucket.prices[nodeIndex];
    }

    /**
     * @notice Returns the effective stake accounting for inactivity penalties via missed buckets
     * @dev Effective stake = stakedAmount - (missedBuckets * INACTIVITY_PENALTY), floored at 0
     */
    function getEffectiveStake(address nodeAddress) public view returns (uint256) {
        OracleNode storage node = nodes[nodeAddress];
        if (!node.active) return 0;
        uint256 currentBucket = getCurrentBucketNumber();
        if (currentBucket == node.firstBucket) return node.stakedAmount;
        uint256 expectedReports = currentBucket - node.firstBucket;
        uint256 actualReports = node.reportCount;

        if (node.lastReportedBucket == currentBucket && actualReports > 0) {
            actualReports -= 1;
        }
        if (actualReports >= expectedReports) return node.stakedAmount;

        uint256 missed = expectedReports - actualReports;
        uint256 penalty = missed * INACTIVITY_PENALTY;
        if (penalty > node.stakedAmount) return 0;
        return node.stakedAmount - penalty;
    }

    /**
     * @notice Returns the addresses of nodes in a bucket whose reported price deviates beyond the threshold
     * @param bucketNumber The bucket number to get the outliers from
     * @return Array of node addresses considered outliers
     */
    function getOutlierNodes(uint256 bucketNumber) public view returns (address[] memory) {
        BlockBucket storage blockBucket = blockBuckets[bucketNumber];
        uint256 medianPrice = blockBucket.medianPrice;

        if (medianPrice == 0) revert MedianNotRecorded();

        uint256 len = blockBucket.reporters.length;
        address[] memory outlierNodes = new address[](len);
        uint256 outlierCount;

        for (uint256 i; i < len; ++i) {
            if (_checkPriceDeviated(blockBucket.prices[i], medianPrice)) {
                outlierNodes[outlierCount] = address(blockBucket.reporters[i]);
                ++outlierCount;
            }
        }

        address[] memory trimmedArr = new address[](outlierCount);
        for (uint256 i; i < outlierCount; i++) {
            trimmedArr[i] = outlierNodes[i];
        }

        return trimmedArr;
    }

    //////////////////////////
    /// Internal Functions ///
    //////////////////////////

    /**
     * @notice Removes a node from the nodeAddresses array
     * @param nodeAddress The address of the node to remove
     * @param index The index of the node to remove
     */
    function _removeNode(address nodeAddress, uint256 index) internal {
        uint256 len = nodeAddresses.length;
        if (index >= len) revert IndexOutOfBounds();

        if (nodeAddresses[index] != nodeAddress) revert NodeNotAtGivenIndex();

        nodeAddresses[index] = nodeAddresses[len - 1];
        nodeAddresses.pop();
        nodes[nodeAddress].active = false;
    }

    /**
     * @notice Checks if the price deviation is greater than the threshold
     * @param reportedPrice The price reported by the node
     * @param medianPrice The average price of the bucket
     * @return True if the price deviation is greater than the threshold, false otherwise
     */
    function _checkPriceDeviated(uint256 reportedPrice, uint256 medianPrice) internal pure returns (bool) {
        uint256 diff;
        if (reportedPrice > medianPrice) diff = reportedPrice - medianPrice;
        else diff = medianPrice - reportedPrice;

        return ((diff * 10_000) / medianPrice) > MAX_DEVIATION_BPS;
    }
}
