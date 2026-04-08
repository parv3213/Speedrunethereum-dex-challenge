// SPDX-License-Identifier: MIT
pragma solidity 0.8.20; //Do not change the solidity version as it negatively impacts submission grading

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

contract DEX {
    /////////////////
    /// Errors //////
    /////////////////

    error DexAlreadyInitialized();
    error TokenTransferFailed();
    error InvalidEthAmount();
    error InvalidTokenAmount();
    error InsufficientTokenBalance(uint256 available, uint256 required);
    error InsufficientTokenAllowance(uint256 available, uint256 required);
    error EthTransferFailed(address to, uint256 amount);
    error InsufficientLiquidity(uint256 available, uint256 required);

    //////////////////////
    /// State Variables //
    //////////////////////

    IERC20 public immutable token;
    uint256 public totalLiquidity;

    mapping(address => uint256) liquidity;

    ////////////////
    /// Events /////
    ////////////////

    event EthToTokenSwap(address swapper, uint256 tokenOutput, uint256 ethInput);
    event TokenToEthSwap(address swapper, uint256 tokensInput, uint256 ethOutput);
    event LiquidityProvided(address liquidityProvider, uint256 liquidityMinted, uint256 ethInput, uint256 tokensInput);
    event LiquidityRemoved(
        address liquidityRemover,
        uint256 liquidityWithdrawn,
        uint256 tokensOutput,
        uint256 ethOutput
    );

    ///////////////////
    /// Constructor ///
    ///////////////////

    constructor(address tokenAddr) {
        token = IERC20(tokenAddr);
    }

    ///////////////////
    /// Functions /////
    ///////////////////

    function init(uint256 tokens) public payable returns (uint256 initialLiquidity) {
        if (totalLiquidity != 0) revert DexAlreadyInitialized();
        totalLiquidity = msg.value;
        liquidity[msg.sender] = msg.value;
        IERC20(token).transferFrom(msg.sender, address(this), tokens);
        return msg.value;
    }

    function price(uint256 xInput, uint256 xReserves, uint256 yReserves) public pure returns (uint256 yOutput) {
        uint256 xInputWithFee = xInput * 997;
        yOutput = (xInputWithFee * yReserves) / (xInputWithFee + 1000 * xReserves);
    }

    function getLiquidity(address lp) public view returns (uint256 lpLiquidity) {
        return liquidity[lp];
    }

    function ethToToken() public payable returns (uint256 tokenOutput) {
        if (msg.value == 0) revert InvalidEthAmount();

        uint256 tokenBalance = IERC20(token).balanceOf(address(this));
        tokenOutput = price(msg.value, address(this).balance - msg.value, tokenBalance);

        if (tokenOutput > tokenBalance) revert InsufficientTokenBalance(tokenBalance, tokenOutput);
        IERC20(token).transfer(msg.sender, tokenOutput);

        emit EthToTokenSwap(msg.sender, tokenOutput, msg.value);
    }

    function tokenToEth(uint256 tokenInput) public returns (uint256 ethOutput) {
        if (tokenInput == 0) revert InvalidTokenAmount();

        uint256 allowance = IERC20(token).allowance(msg.sender, address(this));
        if (tokenInput > allowance) revert InsufficientTokenAllowance(allowance, tokenInput);

        ethOutput = price(tokenInput, IERC20(token).balanceOf(address(this)), address(this).balance);

        IERC20(token).transferFrom(msg.sender, address(this), tokenInput);
        (bool success, ) = msg.sender.call{ value: ethOutput }("");
        if (!success) revert EthTransferFailed(msg.sender, ethOutput);

        emit TokenToEthSwap(msg.sender, tokenInput, ethOutput);
    }

    function deposit() public payable returns (uint256 tokensDeposited) {
        if (msg.value == 0) revert InvalidEthAmount();

        uint256 ethReserve = address(this).balance - msg.value;
        tokensDeposited = (msg.value * IERC20(token).balanceOf(address(this))) / ethReserve;

        uint256 allowance = IERC20(token).allowance(msg.sender, address(this));
        if (tokensDeposited > allowance) revert InsufficientTokenAllowance(allowance, tokensDeposited);

        uint256 liquidityMinted = (msg.value * totalLiquidity) / ethReserve;
        totalLiquidity += liquidityMinted;
        liquidity[msg.sender] = liquidity[msg.sender] + liquidityMinted;

        IERC20(token).transferFrom(msg.sender, address(this), tokensDeposited);

        emit LiquidityProvided(msg.sender, liquidityMinted, msg.value, tokensDeposited);
    }

    function withdraw(uint256 amount) public returns (uint256 ethAmount, uint256 tokenAmount) {
        uint256 userLiquidity = liquidity[msg.sender];
        if (amount > userLiquidity) revert InsufficientLiquidity(userLiquidity, amount);

        ethAmount = (userLiquidity * address(this).balance) / totalLiquidity;
        tokenAmount = (userLiquidity * IERC20(token).balanceOf(address(this))) / totalLiquidity;

        totalLiquidity -= amount;
        liquidity[msg.sender] = userLiquidity - amount;

        (bool success, ) = msg.sender.call{ value: ethAmount }("");
        if (!success) revert EthTransferFailed(msg.sender, ethAmount);

        IERC20(token).transfer(msg.sender, tokenAmount);

        emit LiquidityRemoved(msg.sender, amount, tokenAmount, ethAmount);
    }
}
