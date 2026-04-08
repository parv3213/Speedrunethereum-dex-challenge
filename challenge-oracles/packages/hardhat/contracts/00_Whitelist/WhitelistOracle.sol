//SPDX-License-Identifier: MIT
pragma solidity >=0.8.0 <0.9.0;

import "./SimpleOracle.sol";
import { StatisticsUtils } from "../utils/StatisticsUtils.sol";

contract WhitelistOracle {
    using StatisticsUtils for uint256[];

    /////////////////
    /// Errors //////
    /////////////////

    error OnlyOwner();
    error IndexOutOfBounds();
    error NoOraclesAvailable();

    //////////////////////
    /// State Variables //
    //////////////////////

    address public owner;
    SimpleOracle[] public oracles;
    uint256 public constant STALE_DATA_WINDOW = 24 seconds;

    ////////////////
    /// Events /////
    ////////////////

    event OracleAdded(address oracleAddress, address oracleOwner);
    event OracleRemoved(address oracleAddress);

    ///////////////////
    /// Modifiers /////
    ///////////////////

    /**
     * @notice Modifier to restrict function access to the contract owner
     * @dev Currently disabled to make it easy for you to impersonate the owner
     */
    modifier onlyOwner() {
        // if (msg.sender != owner) revert OnlyOwner();
        _;
    }

    ///////////////////
    /// Constructor ///
    ///////////////////

    constructor() {
        owner = msg.sender;
    }

    ///////////////////
    /// Functions /////
    ///////////////////

    /**
     * @notice Adds a new oracle to the whitelist by deploying a SimpleOracle contract (only contract owner)
     * @dev Creates a new SimpleOracle instance and adds it to the oracles array.
     * @param _owner The address that will own the newly created oracle and can update its price
     */
    function addOracle(address _owner) public onlyOwner {
        SimpleOracle newOracle = new SimpleOracle(_owner);
        oracles.push(newOracle);
        emit OracleAdded(address(newOracle), _owner);
    }

    /**
     * @notice Removes an oracle from the whitelist by its array index (only contract owner)
     * @dev Uses swap-and-pop pattern for gas-efficient removal. Order is not preserved.
     *      Reverts with IndexOutOfBounds, if the provided index is >= oracles.length.
     * @param index The index of the oracle to remove from the oracles array
     */
    function removeOracle(uint256 index) public onlyOwner {
        uint256 len = oracles.length;
        if (index >= len) revert IndexOutOfBounds();
        address removedOracle = address(oracles[index]);
        oracles[index] = oracles[len - 1];
        oracles.pop();
        emit OracleRemoved(removedOracle);
    }

    /**
     * @notice Returns the aggregated price from all active oracles using median calculation
     * @dev Filters oracles with timestamps older than STALE_DATA_WINDOW, then calculates median
     *      of remaining valid prices. Uses StatisticsUtils for sorting and median calculation.
     * @return The median price from all active oracles
     */
    function getPrice() public view returns (uint256) {
        uint256 activeOracles = 0;
        uint256 len = oracles.length;
        if (len == 0) revert NoOraclesAvailable();
        uint256[] memory freshMemories = new uint256[](len);

        for (uint256 i; i < len; ++i) {
            (uint256 price, uint256 timestamp) = oracles[i].getPrice();
            if (block.timestamp - timestamp > STALE_DATA_WINDOW) continue;
            freshMemories[activeOracles] = price;
            activeOracles++;
        }

        uint256[] memory onlyFreshMemories = new uint256[](activeOracles);
        for (uint256 i; i < activeOracles; ++i) {
            onlyFreshMemories[i] = freshMemories[i];
        }

        onlyFreshMemories.sort();
        return onlyFreshMemories.getMedian();
    }

    /**
     * @notice Returns the addresses of all oracles that have updated their price within the last STALE_DATA_WINDOW
     * @dev Iterates through all oracles and filters those with recent timestamps (within STALE_DATA_WINDOW).
     *      Uses a temporary array to collect active nodes, then creates a right-sized return array
     *      for gas optimization.
     * @return An array of addresses representing the currently active oracle contracts
     */
    function getActiveOracleNodes() public view returns (address[] memory) {
        uint256 activeOracles = 0;
        uint256 len = oracles.length;
        address[] memory freshOracles = new address[](len);

        for (uint256 i = 0; i < len; ++i) {
            (, uint256 timestamp) = oracles[i].getPrice();
            if (block.timestamp - timestamp > STALE_DATA_WINDOW) continue;
            freshOracles[activeOracles] = address(oracles[i]);
            ++activeOracles;
        }

        address[] memory onlyFreshOracles = new address[](activeOracles);
        for (uint256 i; i < activeOracles; ++i) {
            onlyFreshOracles[i] = freshOracles[i];
        }

        return onlyFreshOracles;
    }
}
