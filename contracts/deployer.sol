// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import "./TokenSelectToken.sol";
import "./interfaces/ITokenSelectToken.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title TokenSelectDeployer
 * @dev Deploy token using constructor parameters
 */
contract TokenSelectDeployer is Ownable {
        
    uint256 public deploymentCount;
    address public factory;
    
    error OnlyFactory();
    error InvalidFactory();
    
    modifier onlyFactory() {
        if (msg.sender != factory) revert OnlyFactory();
        _;
    }
    
    constructor() Ownable() {}
    
    /**
     * @dev Deploy new token using constructor parameters
     * @param constructorParams Parameters for the token
     * @return tokenAddress Address of the newly deployed token
     */
    function deployToken(
        ITokenSelectToken.ConstructorParams memory constructorParams
    ) external onlyFactory returns (address tokenAddress) {

        // The salt includes the block timestamp, so the address is only fixed once the transaction
        // is in a block
        bytes32 salt = keccak256(
            abi.encode(
                constructorParams.creator,
                constructorParams.name,
                constructorParams.symbol,
                constructorParams.targetETHRaise,
                deploymentCount,
                block.timestamp
            )
        );

        TokenSelectToken token = new TokenSelectToken{salt: salt}(constructorParams);

        deploymentCount++;
        tokenAddress = address(token);
    }
    
    function setFactory(address _newFactory) external onlyOwner {
        if (_newFactory == address(0)) revert InvalidFactory();
        factory = _newFactory;
    }
    
    function getTotalDeployments() external view returns (uint256) {
        return deploymentCount;
    }
}