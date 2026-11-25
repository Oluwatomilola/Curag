// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {CuragHook, ICuragPositionManager} from "./CuragHook.sol";

contract CuragHookFactory {
    event HookDeployed(address indexed hook);

    function initCodeHash(IPoolManager pool, ICuragPositionManager positions) external pure returns (bytes32) {
        return keccak256(abi.encodePacked(type(CuragHook).creationCode, abi.encode(pool, positions)));
    }

    function deploy(IPoolManager pool, ICuragPositionManager positions, bytes32 salt)
        external returns (CuragHook hook)
    {
        hook = new CuragHook{salt: salt}(pool, positions);
        emit HookDeployed(address(hook));
    }
}
