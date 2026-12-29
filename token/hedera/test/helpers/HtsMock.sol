// SPDX-License-Identifier: MIT
pragma solidity 0.8.37;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {HederaResponseCodes as Codes} from "hiero-contracts/common/HederaResponseCodes.sol";
import {IHederaTokenService as IHts} from "hiero-contracts/token-service/IHederaTokenService.sol";

/// @dev The ERC-20 face of a mock HTS token: association, treasury and fractional-fee rules as in the
///      consensus node. `integration/live.mjs` checks the same rules against the real node.
contract HtsTokenMock is ERC20 {
    address public immutable HTS = msg.sender;
    address public immutable TREASURY;
    uint8 private immutable DECIMALS;
    mapping(address => bool) public associated;
    uint256 public feeNumerator;
    uint256 public feeDenominator = 1;
    address public feeCollector;

    constructor(string memory name_, string memory symbol_, uint8 decimals_, address treasury_) ERC20(name_, symbol_) {
        DECIMALS = decimals_;
        TREASURY = treasury_;
        associated[treasury_] = true;
    }

    modifier onlyHts() {
        require(msg.sender == HTS, "only HTS");
        _;
    }

    function decimals() public view override returns (uint8) {
        return DECIMALS;
    }

    function associate() external returns (int64) {
        if (associated[msg.sender]) return Codes.TOKEN_ALREADY_ASSOCIATED_TO_ACCOUNT;
        associated[msg.sender] = true;
        return Codes.SUCCESS;
    }

    function dissociate() external {
        associated[msg.sender] = false;
    }

    function setFee(uint256 numerator, uint256 denominator, address collector) external onlyHts {
        (feeNumerator, feeDenominator, feeCollector) = (numerator, denominator, collector);
    }

    function mintToTreasury(uint256 amount) external onlyHts {
        _mint(TREASURY, amount);
    }

    function burnFromTreasury(uint256 amount) external onlyHts {
        _burn(TREASURY, amount);
    }

    function htsTransfer(address spender, address from, address to, uint256 amount) external onlyHts {
        if (spender != from) _spendAllowance(from, spender, amount);
        _transfer(from, to, amount);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            _failIf(!associated[from] || !associated[to], Codes.TOKEN_NOT_ASSOCIATED_TO_ACCOUNT);
            if (!_exempt(from) && !_exempt(to)) {
                uint256 fee = value * feeNumerator / feeDenominator;
                if (fee != 0) {
                    _failIf(!associated[feeCollector], Codes.TOKEN_NOT_ASSOCIATED_TO_ACCOUNT);
                    super._update(from, feeCollector, fee);
                    value -= fee;
                }
            }
        }
        super._update(from, to, value);
    }

    function _exempt(address account) private view returns (bool) {
        return account == TREASURY || account == feeCollector;
    }

    function _failIf(bool condition, int32 code) private pure {
        if (condition) {
            assembly ("memory-safe") {
                mstore(0, code)
                revert(0, 32)
            }
        }
    }
}

/// @dev Placed at 0x167. Implements only what the controller calls. Like the node, it reports failures
///      by reverting with the response code, or, for an underpaid creation, by returning it.
contract HtsMock {
    enum Fault {
        None,
        ReturnCode,
        ReturnNothing,
        RevertEmpty,
        ReturnHugeWord
    }

    uint256 public constant CREATION_FEE = 20 * 10 ** 8;

    mapping(address token => IHts.HederaToken) private _definitions;
    address public lastToken;
    int64 public lastInitialSupply;
    bytes4 public faultSelector;
    Fault public fault;

    function setFault(bytes4 selector, Fault fault_) external {
        (faultSelector, fault) = (selector, fault_);
    }

    function definition(address token) external view returns (IHts.HederaToken memory) {
        return _definitions[token];
    }

    modifier faulty() {
        if (fault != Fault.None && msg.sig == faultSelector) {
            if (fault == Fault.ReturnCode) _return(uint256(uint32(Codes.INVALID_SIGNATURE)));
            if (fault == Fault.ReturnHugeWord) _return((1 << 255) | uint256(uint32(Codes.SUCCESS)));
            if (fault == Fault.RevertEmpty) revert();
            assembly {
                return(0, 0)
            }
        }
        _;
    }

    function createFungibleToken(IHts.HederaToken calldata token, int64 initialSupply, int32 decimals)
        external
        payable
        faulty
        returns (int64, address)
    {
        if (msg.value < CREATION_FEE) return (Codes.INSUFFICIENT_TX_FEE, address(0));
        lastToken = address(new HtsTokenMock(token.name, token.symbol, uint8(uint32(decimals)), token.treasury));
        lastInitialSupply = initialSupply;
        IHts.HederaToken storage stored = _definitions[lastToken];
        stored.name = token.name;
        stored.symbol = token.symbol;
        stored.memo = token.memo;
        stored.treasury = token.treasury;
        stored.tokenSupplyType = token.tokenSupplyType;
        stored.maxSupply = token.maxSupply;
        stored.freezeDefault = token.freezeDefault;
        stored.expiry = token.expiry;
        for (uint256 i; i < token.tokenKeys.length; ++i) {
            stored.tokenKeys.push(token.tokenKeys[i]);
        }
        // The node takes only its fee; the caller keeps the rest of what it offered.
        (bool refunded,) = payable(msg.sender).call{value: msg.value - CREATION_FEE}("");
        require(refunded, "refund");
        return (Codes.SUCCESS, lastToken);
    }

    function mintToken(address token, int64 amount, bytes[] calldata)
        external
        faulty
        returns (int64, int64, int64[] memory serials)
    {
        _requireKey(token, 4);
        uint256 newSupply = HtsTokenMock(token).totalSupply() + uint64(amount);
        if (newSupply > uint64(_definitions[token].maxSupply)) _fail(Codes.TOKEN_MAX_SUPPLY_REACHED);
        HtsTokenMock(token).mintToTreasury(uint64(amount));
        return (Codes.SUCCESS, int64(uint64(newSupply)), serials);
    }

    function burnToken(address token, int64 amount, int64[] calldata) external faulty returns (int64, int64) {
        _requireKey(token, 4);
        HtsTokenMock(token).burnFromTreasury(uint64(amount));
        return (Codes.SUCCESS, int64(uint64(HtsTokenMock(token).totalSupply())));
    }

    function transferToken(address token, address from, address to, int64 amount) external faulty returns (int64) {
        return _transfer(token, from, to, uint64(amount));
    }

    function transferFrom(address token, address from, address to, uint256 amount) external faulty returns (int64) {
        if (HtsTokenMock(token).allowance(from, msg.sender) < amount) _fail(Codes.SPENDER_DOES_NOT_HAVE_ALLOWANCE);
        return _transfer(token, from, to, amount);
    }

    function updateFungibleTokenCustomFees(
        address token,
        IHts.FixedFee[] calldata fixedFees,
        IHts.FractionalFee[] calldata fees
    ) external faulty returns (int64) {
        _requireKey(token, 5);
        require(fixedFees.length == 0 && fees.length <= 1, "unexpected fees");
        HtsTokenMock t = HtsTokenMock(token);
        if (fees.length == 0) {
            if (t.feeNumerator() == 0) _fail(Codes.CUSTOM_SCHEDULE_ALREADY_HAS_NO_FEES);
            t.setFee(0, 1, address(0));
        } else {
            require(!fees[0].netOfTransfers && fees[0].minimumAmount == 0 && fees[0].maximumAmount == 0, "fee shape");
            if (!t.associated(fees[0].feeCollector)) _fail(Codes.TOKEN_NOT_ASSOCIATED_TO_FEE_COLLECTOR);
            t.setFee(uint64(fees[0].numerator), uint64(fees[0].denominator), fees[0].feeCollector);
        }
        return Codes.SUCCESS;
    }

    function _transfer(address token, address from, address to, uint256 amount) private returns (int64) {
        try HtsTokenMock(token).htsTransfer(msg.sender, from, to, amount) {
            return Codes.SUCCESS;
        } catch (bytes memory reason) {
            _fail(reason.length == 32 ? int32(uint32(uint256(bytes32(reason)))) : Codes.INSUFFICIENT_TOKEN_BALANCE);
        }
    }

    /// @dev A `contractId` key is satisfied only when that contract is the direct caller.
    function _requireKey(address token, uint256 bit) private view {
        IHts.TokenKey[] storage keys = _definitions[token].tokenKeys;
        for (uint256 i; i < keys.length; ++i) {
            if (keys[i].keyType & (1 << bit) != 0 && keys[i].key.contractId == msg.sender) return;
        }
        _fail(Codes.INVALID_FULL_PREFIX_SIGNATURE_FOR_PRECOMPILE);
    }

    function _fail(int32 code) private pure {
        assembly ("memory-safe") {
            mstore(0, code)
            revert(0, 32)
        }
    }

    function _return(uint256 word) private pure {
        assembly {
            mstore(0, word)
            return(0, 32)
        }
    }
}
