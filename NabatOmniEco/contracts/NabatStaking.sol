// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@uniswap/v3-periphery/contracts/interfaces/ISwapRouter.sol";

contract NabatStaking {
    IERC20 public constant NABAT = IERC20(0xa80D3613c63BE91Ab377347f0d28162De3610f83);
    IERC20 public constant WETH   = IERC20(0x4200000000000000000000000000000000000006);
    ISwapRouter public constant router = ISwapRouter(0x2626664c2603336E57B271c5C0b26F421741e481);

    address public bridge;

    event RewardsDistributed(uint256 wethIn, uint256 nabatOut);

    constructor() {}

    modifier onlyBridge() { require(msg.sender == bridge, "Only bridge"); _; }

    function setBridge(address _bridge) external {
        require(bridge == address(0), "already set");
        bridge = _bridge;
    }

    function distributeRewards(uint256 wethAmount) external onlyBridge {
        // Pull WETH from bridge
        require(WETH.transferFrom(msg.sender, address(this), wethAmount), "transfer failed");

        // Approve router once (max approval)
        if (WETH.allowance(address(this), address(router)) == 0) {
            require(WETH.approve(address(router), type(uint256).max), "approve failed");
        }

        // Swap WETH → NABAT
        router.exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn: address(WETH),
                tokenOut: address(NABAT),
                fee: 3000,
                recipient: address(this),
                deadline: block.timestamp + 300,
                amountIn: wethAmount,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            })
        );

        emit RewardsDistributed(wethAmount, NABAT.balanceOf(address(this)));
    }
}