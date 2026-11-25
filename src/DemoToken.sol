// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Fixed-supply, valueless test token.
contract DemoToken is ERC20 {
    constructor(string memory name_, string memory symbol_, address recipient)
        ERC20(name_, symbol_)
    {
        _mint(recipient, 10_000_000 ether);
    }
}
