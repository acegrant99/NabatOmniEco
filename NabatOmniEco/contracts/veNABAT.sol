// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/token/ERC721/extensions/ERC721Votes.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

contract veNABAT is ERC721, ERC721Votes {
    uint256 public totalLocked;
    mapping(uint256 => uint256) public lockedAmount;
    mapping(uint256 => uint256) public unlockTime;

    IERC20 public immutable NABAT;

    constructor(address _nabat) ERC721("Vote-Escrowed NABAT", "veNABAT") EIP712("veNABAT", "1") {
        NABAT = IERC20(_nabat);
    }

    function createLock(uint256 amount, uint256 weeksLocked) external {
        require(weeksLocked <= 208, "max 4 years");
        require(amount > 0, "zero amount");

        NABAT.transferFrom(msg.sender, address(this), amount);

        uint256 tokenId = totalSupply() + 1;
        uint256 unlock = block.timestamp + weeksLocked * 1 weeks;

        lockedAmount[tokenId] = amount;
        unlockTime[tokenId] = unlock;
        totalLocked += amount;

        _safeMint(msg.sender, tokenId);
    }

    function _afterTokenTransfer(address from, address to, uint256 tokenId, uint256) internal override {
        require(from == address(0) || to == address(0), "soulbound");
        super._afterTokenTransfer(from, to, tokenId, 1);
    }
}