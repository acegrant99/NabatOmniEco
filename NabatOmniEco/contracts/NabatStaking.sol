// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@uniswap/v3-periphery/contracts/interfaces/ISwapRouter.sol";

contract NabatStaking {
    using SafeERC20 for IERC20;

    IERC20 public immutable NABAT;
    IERC20 public immutable WETH;
    ISwapRouter public immutable router = ISwapRouter(0x2626664c2603336E57B271c5C0b26F421741e481); // Base router
    address public bridge;

    constructor(address _nabat, address _weth) {
        NABAT = IERC20(_nabat);
        WETH = IERC20(_weth);
    }

    modifier onlyBridge() {
        require(msg.sender == bridge, "only bridge");
        _;
    }

    function setBridge(address _bridge) external {
        require(bridge == address(0), "already set");
        bridge = _bridge;
    }

    function distributeRewards(uint256 wethAmount) external onlyBridge {
        WETH.safeTransferFrom(msg.sender, address(this), wethAmount);

        WETH.approve(address(WETH), address(router), wethAmount);

        router.exactInputSingle(
            ISwapRouter.ExactInputSingleParams({
                tokenIn: address(WETH),
                tokenOut: address(NABAT),
                fee: 3000,
                recipient: address(this),
                deadline: block.timestamp + 300,
                amountIn: wethAmount,
                amountOutMinimum: 0, // you can add proper slippage here later
                sqrtPriceLimitX96: 0
            })
        );
        // In full version we would notify veNABAT of new rewards
    }
}