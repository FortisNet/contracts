// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {IHederaTokenService} from "hiero-contracts/token-service/IHederaTokenService.sol";

interface IAssociable {
    function associate() external returns (int64 responseCode);
}

/// @dev Stands in for a contract that takes XFN over from a faulty controller, in the test on a real
///      Hedera node: the least that proves the token's admin key can hand the treasury and the supply
///      key to new code. It has no rules of its own and is not for deployment.
contract TakeoverProbe {
    address private constant HTS = address(0x167);
    /// @dev `HederaResponseCodes.SUCCESS`.
    uint256 private constant SUCCESS = 22;
    address public token;

    error Failed(bytes4 selector);

    /// @dev A treasury must be associated with its token before it is named.
    function adopt(address existingToken) external {
        token = existingToken;
        if (IAssociable(existingToken).associate() != int64(uint64(SUCCESS))) revert Failed(msg.sig);
    }

    function mintTo(address to, int64 amount) external {
        _hts(abi.encodeCall(IHederaTokenService.mintToken, (token, amount, new bytes[](0))));
        _hts(abi.encodeCall(IHederaTokenService.transferToken, (token, address(this), to, amount)));
    }

    function burn(int64 amount) external {
        _hts(abi.encodeCall(IHederaTokenService.burnToken, (token, amount, new int64[](0))));
    }

    function _hts(bytes memory data) private {
        (bool ok, bytes memory result) = HTS.call(data);
        if (!ok || result.length < 32 || abi.decode(result, (uint256)) != SUCCESS) {
            revert Failed(bytes4(data));
        }
    }
}
