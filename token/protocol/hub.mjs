// What a wallet needs to send XFN from one chain to another by way of the hub. See ../evm/docs/hub.md.
import { AbiCoder, getAddress, getCreate2Address, keccak256 } from 'ethers';

const ORDER = 'tuple(uint64 destinationChainId, bytes32 recipient, uint256 minimumAmount, uint256 minimumRecipientAmount, bytes32 hashlock, uint32 refundWindow, uint32 burnWindow, address owner, bytes32 salt)';

/** The parts of `HubForwarder` a wallet or relayer calls, for an ethers contract. */
export const FORWARDER_ABI = [
  `function forward(${ORDER} order) returns (bytes32)`, `function release(${ORDER} order)`, `function checkOrder(${ORDER} order) view`,
  `function addressOf(${ORDER} order) view returns (address)`, 'function forwarded(bytes32 orderId) view returns (bytes32)',
  'function ACCOUNT_CODE_HASH() view returns (bytes32)',
  'event Forwarded(bytes32 indexed orderId, bytes32 indexed transferId, address indexed account, uint256 amount)',
];

/** `HubForwarder.orderIdOf`. `chainId` is the hub's chain. */
export const orderId = ({ chainId, forwarder, order }) => keccak256(
  AbiCoder.defaultAbiCoder().encode(['uint256', 'address', ORDER], [chainId, forwarder, order]),
);

/**
 * `HubForwarder.addressOf`: the recipient of the first transfer. A wallet should compute it by itself and compare it with
 * what the contract says, because XFN sent to a wrong address is lost. `codeHash` is `ACCOUNT_CODE_HASH`.
 */
export const forwardingAddress = ({ chainId, forwarder, codeHash, order }) =>
  getCreate2Address(getAddress(forwarder), orderId({ chainId, forwarder, order }), codeHash);
