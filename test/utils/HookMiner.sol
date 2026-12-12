// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title HookMiner
/// @notice Finds a CREATE2 salt such that a hook contract lands on an address whose
///         low 14 bits match the required Uniswap v4 hook permission flags.
library HookMiner {
    /// @dev Uniswap v4 inspects the low 14 bits of the hook address.
    uint160 internal constant FLAGS_MASK = 0x3FFF;

    /// @notice Brute-forces a salt for `deployer` / `creationCode` / `constructorArgs`.
    /// @return hookAddress The address the hook will be deployed to.
    /// @return salt The salt to pass to the CREATE2 deployment.
    function find(address deployer, uint160 flags, bytes memory creationCode, bytes memory constructorArgs)
        internal
        pure
        returns (address hookAddress, bytes32 salt)
    {
        flags &= FLAGS_MASK;
        bytes32 initCodeHash = keccak256(abi.encodePacked(creationCode, constructorArgs));

        uint256 saltValue;
        while (true) {
            address candidate = computeAddress(deployer, saltValue, initCodeHash);
            if (uint160(candidate) & FLAGS_MASK == flags) {
                return (candidate, bytes32(saltValue));
            }
            unchecked {
                ++saltValue;
            }
        }
    }

    /// @notice Computes a CREATE2 address from a deployer, salt and init-code hash.
    function computeAddress(address deployer, uint256 salt, bytes32 initCodeHash) internal pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initCodeHash)))));
    }
}
