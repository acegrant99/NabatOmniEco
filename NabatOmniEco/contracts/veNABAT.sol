// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/Counters.sol";

contract veNABAT is ERC721 {
    using Counters for Counters.Counter;
    Counters.Counter private _tokenId;

    // YOUR LIVE NABAT TOKEN — HARD-CODED
    IERC20 public constant NABAT = IERC20(0xa80D3613c63BE91Ab377347f0d28162De3610f83);

    mapping(uint256 => uint256) public lockedAmount;
    mapping(uint256 => uint256) public unlockTime;
    uint256 public totalLocked;

    constructor() ERC721("Vote-Escrowed NABAT", "veNABAT") {}

    function createLock(uint256 amount, uint256 weeksLocked) external {
        require(amount > 0, "zero amount");
        require(weeksLocked <= 208, "max 4 years");

        NABAT.transferFrom(msg.sender, address(this), amount);

        uint256 tokenId = _tokenId.current();
        _tokenId.increment();

        lockedAmount[tokenId] = amount;
        unlockTime[tokenId]   = block.timestamp + weeksLocked * 1 weeks;
        totalLocked += amount;

        _safeMint(msg.sender, tokenId);
    }

    // Soulbound — only mint allowed
    function _beforeTokenTransfer(
        address from,
        address,
        uint256,
        uint256
    ) internal pure {
        require(from == address(0), "veNABAT is soulbound");
    }
}