// Runs the controller against a real Hedera consensus node on this machine. See ../README.md.
//
// The unit tests use a mock of the Hedera Token Service; this proves the mock's assumptions against
// the network's own code. A live clock cannot be warped, so it compiles a temporary copy of the
// source with CONFIG_DELAY shortened to 10 seconds. Nothing else is changed. Ten, so that a slow machine still
// makes its "too early" attempt inside the delay.
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import * as H from '@hiero-ledger/sdk';
import { sendHbar } from '../deploy/renewal.mjs';
import { scheduleAdminKey, scheduleState, setTokenMetadata, signSchedule, thresholdKey } from '../deploy/token-admin.mjs';
import { AbiCoder, Interface, Wallet, concat, id as keccakText, keccak256, sha256, toBeHex, zeroPadValue } from 'ethers';

const NODE = process.env.HEDERA_NODE ?? '127.0.0.1:50211';
if (!/^(127\.0\.0\.1|localhost):\d+$/.test(NODE)) throw new Error('This test only runs against a local node.');
if (!process.env.HEDERA_OPERATOR_KEY) throw new Error("Set HEDERA_OPERATOR_KEY to the local node's genesis key.");
const CHAIN_ID = 298;
const XFN = 1_000_000n;
const MAX_SUPPLY = 2_000_000_000n * XFN;
const GENESIS = 10_000_000n * XFN;
const SOURCE_CHAIN = 1n;

let failures = 0;
const check = (label, ok, detail = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${detail === '' ? '' : `  [${detail}]`}`);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// ---------------------------------------------------------------- build
const project = path.resolve(import.meta.dirname, '..');
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-hedera-'));
let abi, bytecode, bridgeAbi, bridgeBytecode, realBridgeAbi, realBridgeBytecode, probeAbi, probeBytecode;
try {
  const copy = path.join(work, 'hedera');
  fs.mkdirSync(copy);
  for (const name of ['src', 'lib', 'foundry.toml', 'remappings.txt']) {
    fs.cpSync(path.join(project, name), path.join(copy, name), { recursive: true });
  }
  fs.cpSync(path.join(project, 'test/helpers/BridgeHarness.sol'), path.join(copy, 'src/BridgeHarness.sol'));
  fs.cpSync(path.join(project, 'test/helpers/TakeoverProbe.sol'), path.join(copy, 'src/TakeoverProbe.sol'));
  fs.symlinkSync(path.resolve(project, '../evm'), path.join(work, 'evm'));
  const patch = (file, from, to) => {
    const text = fs.readFileSync(file, 'utf8');
    if (!text.includes(from)) throw new Error(`Cannot patch ${file}`);
    fs.writeFileSync(file, text.replace(from, to));
  };
  patch(path.join(copy, 'src/FortisNetTokenController.sol'), 'CONFIG_DELAY = 2 days', 'CONFIG_DELAY = 10 seconds');
  patch(path.join(copy, 'src/BridgeHarness.sol'), '../../src/', './');
  patch(path.join(copy, 'foundry.toml'), '"../evm"', JSON.stringify(fs.realpathSync(path.join(work, 'evm'))));
  execFileSync('forge', ['build', '--silent', 'src'], { cwd: copy, stdio: ['ignore', 'ignore', 'inherit'] });
  const read = (n) => JSON.parse(fs.readFileSync(path.join(copy, 'out', `${n}.sol`, `${n}.json`), 'utf8'));
  ({ abi, bytecode: { object: bytecode } } = read('FortisNetTokenController'));
  ({ abi: bridgeAbi, bytecode: { object: bridgeBytecode } } = read('BridgeHarness'));
  ({ abi: realBridgeAbi, bytecode: { object: realBridgeBytecode } } = read('InterledgerBridgeHedera'));
  ({ abi: probeAbi, bytecode: { object: probeBytecode } } = read('TakeoverProbe'));
} finally {
  fs.rmSync(work, { recursive: true, force: true });
}

const controllerI = new Interface(abi);
const bridgeI = new Interface(bridgeAbi);
const realBridgeI = new Interface(realBridgeAbi);
const erc20I = new Interface([
  'function transfer(address,uint256) returns (bool)',
  'function approve(address,uint256) returns (bool)',
  'function name() view returns (string)',
  'function symbol() view returns (string)',
  'function decimals() view returns (uint8)',
  'function balanceOf(address) view returns (uint256)',
  'function totalSupply() view returns (uint256)',
]);
const htsI = new Interface(['function mintToken(address,int64,bytes[]) returns (int64,int64,int64[])']);

// ---------------------------------------------------------------- client
const client = H.Client.forNetwork({ [NODE]: new H.AccountId(3) });
client.setOperator(H.AccountId.fromString('0.0.2'), H.PrivateKey.fromStringDer(process.env.HEDERA_OPERATOR_KEY));

async function account(name, autoAssociations) {
  const key = H.PrivateKey.generateECDSA();
  const receipt = await (await new H.AccountCreateTransaction()
    .setECDSAKeyWithAlias(key).setInitialBalance(new H.Hbar(2000))
    .setMaxAutomaticTokenAssociations(autoAssociations).execute(client)).getReceipt(client);
  const wallet = new Wallet(`0x${key.toStringRaw()}`);
  return { name, key, id: receipt.accountId, wallet, address: wallet.address, nonce: 0 };
}

// Every EVM call goes in as a signed Ethereum transaction, exactly as from MetaMask or Foundry.
async function send(from, to, data, { gas = 3_000_000n, hbar = 0 } = {}) {
  const raw = await from.wallet.signTransaction({
    type: 2, chainId: CHAIN_ID, nonce: from.nonce++, to, data, gasLimit: gas,
    value: BigInt(hbar) * 10n ** 18n, maxFeePerGas: 2_000n * 10n ** 9n, maxPriorityFeePerGas: 0n,
  });
  const response = await new H.EthereumTransaction()
    .setEthereumData(Buffer.from(raw.slice(2), 'hex')).setMaxGasAllowanceHbar(new H.Hbar(0)).execute(client);
  const record = await new H.TransactionRecordQuery()
    .setTransactionId(response.transactionId).setValidateReceiptStatus(false).execute(client);
  const result = record.contractFunctionResult;
  return {
    ok: record.receipt.status === H.Status.Success, status: record.receipt.status.toString(), record,
    gasUsed: Number(result?.gasUsed ?? 0), error: result?.errorMessage ?? '',
    address: result?.evmAddress ? `0x${Buffer.from(result.evmAddress).toString('hex')}` : undefined,
    contractId: record.receipt.contractId,
  };
}
const revertName = (r) => {
  try {
    const parsed = controllerI.parseError(r.error) ?? realBridgeI.parseError(r.error);
    return `${parsed.name}(${parsed.args.join(',')})`;
  } catch { return r.error || r.status; }
};
async function native(tx, ...keys) {
  try {
    tx.freezeWith(client);
    for (const key of keys) await tx.sign(key);
    return (await (await tx.execute(client)).getReceipt(client)).status.toString();
  } catch (error) { return error.status?.toString() ?? String(error); }
}
const view = async (contractId, iface, fn, args = []) => {
  const result = await new H.ContractCallQuery().setContractId(contractId).setGas(300_000)
    .setFunctionParameters(Buffer.from(iface.encodeFunctionData(fn, args).slice(2), 'hex')).execute(client);
  return iface.decodeFunctionResult(fn, result.bytes);
};

// ---------------------------------------------------------------- deployment
const [admin, alice, bob, feeAccount, closed] = await Promise.all([
  account('admin', 0), account('alice', -1), account('bob', -1), account('fees', 0), account('closed', 0),
]);
// The token's admin key is the deployer's own compressed public key; alice deploys.
const compressed = (account) => `0x${Buffer.from(account.key.publicKey.toBytesRaw()).toString('hex')}`;
const ownKey = compressed(alice);
const poor = await send(alice, null, concat([bytecode, controllerI.encodeDeploy([admin.address, 0, ownKey])]),
  { gas: 8_000_000n, hbar: 0 });
check('deployment without the creation fee reverts', !poor.ok, revertName(poor));

// An admin key has to sign the creation of its token, so nobody can be made admin of a token without knowing.
const foreign = await send(alice, null, concat([bytecode, controllerI.encodeDeploy([admin.address, 0, compressed(bob)])]),
  { gas: 8_000_000n, hbar: 200 });
check('a token cannot be created with someone else\'s key as admin key', !foreign.ok, revertName(foreign));
const plain = await send(alice, null, concat([bytecode, controllerI.encodeDeploy([admin.address, 0, '0x'])]), { gas: 5_500_000n, hbar: 200 });
const plainToken = plain.ok ? H.TokenId.fromString(`0.0.${BigInt((await view(plain.contractId, controllerI, 'token'))[0])}`) : null;
const plainInfo = plainToken && await new H.TokenInfoQuery().setTokenId(plainToken).execute(client);
check('without an admin key the token is immutable from the start', plain.ok && plainInfo.adminKey == null
  && (await native(new H.TokenUpdateTransaction().setTokenId(plainToken).setTokenMemo('x'), alice.key)) === 'TOKEN_IS_IMMUTABLE', revertName(plain));

const args = controllerI.encodeDeploy([admin.address, GENESIS, ownKey]);
// The gas limits of these two deployments are the ones the README tells deployers to use.
const deployed = await send(alice, null, concat([bytecode, args]), { gas: 5_500_000n, hbar: 200 });
check('controller deploys and creates the token in its constructor', deployed.ok, revertName(deployed));
if (!deployed.ok) process.exit(1);
const controllerId = deployed.contractId;
const controller = deployed.address;
console.log(`     gas used ${deployed.gasUsed}`);
const call = (from, fn, a = [], o) => send(from, controller, controllerI.encodeFunctionData(fn, a), o);

const [token] = await view(controllerId, controllerI, 'token');
// A token's EVM address is its entity number, left-padded to 20 bytes.
const tokenId = H.TokenId.fromString(`0.0.${BigInt(token)}`);
const tokenInfo = () => new H.TokenInfoQuery().setTokenId(tokenId).execute(client);
const supply = async () => BigInt((await tokenInfo()).totalSupply.toString());
const tokenAsContract = H.ContractId.fromString(tokenId.toString());
const balance = async (address) => (await view(tokenAsContract, erc20I, 'balanceOf', [address]))[0];
const hbarOf = async (contractId) =>
  (await new H.ContractInfoQuery().setContractId(contractId).execute(client)).balance.toTinybars();
const info = await tokenInfo();
const isController = (key) => key?.toString().includes(controllerId.toString())
  || (key instanceof H.ContractId && key.num.equals(controllerId.num));
check('name, symbol, decimals', `${info.name}|${info.symbol}|${info.decimals}` === 'FortisNet Token|XFN|6');
check('finite supply capped at 2bn', info.supplyType === H.TokenSupplyType.Finite && BigInt(info.maxSupply.toString()) === MAX_SUPPLY);
check('no KYC, freeze, wipe, pause or metadata key',
  [info.kycKey, info.freezeKey, info.wipeKey, info.pauseKey, info.metadataKey].every((k) => k == null));
check('the admin key is the deployer\'s', info.adminKey?.toString() === alice.key.publicKey.toString());
check('the supply key is the controller', isController(info.supplyKey));
check('no fee-schedule key and no fee: transfers can never be charged', info.feeScheduleKey == null && info.customFees.length === 0);
check('the memo links to the metadata', info.tokenMemo === 'https://token.fortisnet.io/hedera', info.tokenMemo);
check('controller is the HTS treasury', info.treasuryAccountId.num.equals(controllerId.num));
check('supply key is not delegatable', !(info.supplyKey instanceof H.DelegateContractId));
check('unused HBAR went back to the deployer', (await hbarOf(controllerId)).isZero());
const spent = 2000 - (await new H.AccountInfoQuery().setAccountId(alice.id).execute(client)).balance.toBigNumber().toNumber();
console.log(`     HBAR spent by the deployer: ${spent.toFixed(2)} of the 200 sent`);
for (const [fn, want] of [['name', 'FortisNet Token'], ['symbol', 'XFN'], ['decimals', 6n]]) {
  const [got] = await view(tokenAsContract, erc20I, fn).catch((e) => [String(e)]);
  check(`ERC-20 ${fn}() on the token address`, got === want, got);
}

// ---------------------------------------------------------------- genesis
let r = await call(bob, 'mintGenesis');
check('genesis waits for the administrator to associate', !r.ok && (await supply()) === 0n, revertName(r));
check('administrator associates', (await native(new H.TokenAssociateTransaction().setAccountId(admin.id).setTokenIds([tokenId]), admin.key)) === 'SUCCESS');
r = await call(bob, 'mintGenesis');
check('genesis mints to the administrator', r.ok && (await balance(admin.address)) === GENESIS, revertName(r));
r = await call(bob, 'mintGenesis');
check('genesis cannot run twice', !r.ok, revertName(r));

// ---------------------------------------------------------------- no back doors
const sdkTransfer = (from, to, amount) => native(new H.TransferTransaction()
  .addTokenTransfer(tokenId, from.id, H.Long.fromString((-amount).toString()))
  .addTokenTransfer(tokenId, to.id, H.Long.fromString(amount.toString())), from.key);
check('native mint signed by the administrator is refused', (await native(new H.TokenMintTransaction().setTokenId(tokenId).setAmount(1), admin.key)) === 'INVALID_SIGNATURE');
for (const [label, tx, want] of [
  // The controller's administrator is not the token's admin key, and has no say over the token itself.
  ['rename', new H.TokenUpdateTransaction().setTokenId(tokenId).setTokenName('X'), 'INVALID_SIGNATURE'],
  ['delete', new H.TokenDeleteTransaction().setTokenId(tokenId), 'INVALID_SIGNATURE'],
  ['freeze', new H.TokenFreezeTransaction().setTokenId(tokenId).setAccountId(alice.id), 'TOKEN_HAS_NO_FREEZE_KEY'],
  ['pause', new H.TokenPauseTransaction().setTokenId(tokenId), 'TOKEN_HAS_NO_PAUSE_KEY'],
  ['wipe', new H.TokenWipeTransaction().setTokenId(tokenId).setAccountId(admin.id).setAmount(1), 'TOKEN_HAS_NO_WIPE_KEY'],
]) {
  const got = await native(tx, admin.key);
  check(`${label} by the controller's administrator is impossible`, got === want, got);
}
const before = await supply();
await send(alice, zeroPadValue('0x0167', 20), htsI.encodeFunctionData('mintToken', [token, 1, []]));
check('direct mint through the system contract changes nothing', (await supply()) === before);

// ---------------------------------------------------------------- transfers: what is sent arrives
check('native SDK transfer', (await sdkTransfer(admin, alice, 1_000n * XFN)) === 'SUCCESS' && (await balance(alice.address)) === 1_000n * XFN);
r = await send(alice, token, erc20I.encodeFunctionData('transfer', [bob.address, 100n * XFN]));
check('ERC-20 transfer', r.ok && (await balance(bob.address)) === 100n * XFN);
r = await call(admin, 'setTreasury', [feeAccount.address]);
check('treasury set', r.ok, revertName(r));
await native(new H.TokenAssociateTransaction().setAccountId(feeAccount.id).setTokenIds([tokenId]), feeAccount.key);
// The token has no fee-schedule key, so the network refuses a fee whoever asks, with whatever key.
const feeAttempt = await native(new H.TokenFeeScheduleUpdateTransaction().setTokenId(tokenId).setCustomFees([
  new H.CustomFractionalFee().setNumerator(1).setDenominator(100).setFeeCollectorAccountId(feeAccount.id)]), admin.key);
check('nobody can give the token a transfer fee', feeAttempt !== 'SUCCESS' && (await tokenInfo()).customFees.length === 0, feeAttempt);
let bobBefore = await balance(bob.address);
await sdkTransfer(alice, bob, 100n * XFN + 99n);
check('a native transfer arrives in full', (await balance(bob.address)) - bobBefore === 100n * XFN + 99n && (await balance(feeAccount.address)) === 0n);
let feesBefore = await balance(feeAccount.address);
bobBefore = await balance(bob.address);
await send(alice, token, erc20I.encodeFunctionData('transfer', [bob.address, 100n * XFN]));
check('and so does an ERC-20 transfer', (await balance(bob.address)) - bobBefore === 100n * XFN && (await balance(feeAccount.address)) === feesBefore);

// ---------------------------------------------------------------- holder burn
r = await call(bob, 'burn', [50n * XFN]);
check('burn needs an approval', !r.ok, revertName(r));
await send(bob, token, erc20I.encodeFunctionData('approve', [controller, 50n * XFN]));
let supplyBefore = await supply();
bobBefore = await balance(bob.address);
r = await call(bob, 'burn', [50n * XFN]);
check('burn is exact', r.ok && supplyBefore - (await supply()) === 50n * XFN
  && bobBefore - (await balance(bob.address)) === 50n * XFN, revertName(r));

// ---------------------------------------------------------------- bridge
const bridgeDeploy = await send(alice, null, concat([bridgeBytecode, bridgeI.encodeDeploy([controller])]), { gas: 2_000_000n });
const bridge = bridgeDeploy.address;
const viaBridge = (fn, a, o) => send(alice, bridge, bridgeI.encodeFunctionData(fn, a), o);
await call(admin, 'proposeBridgeMinter', [bridge]);
await call(admin, 'proposeChain', [SOURCE_CHAIN, 1]);
r = await call(admin, 'setBridgeFee', [200]);
check('the bridge fee is not raised at once', !r.ok && revertName(r).startsWith('BridgeFeeIncreaseRequiresProposal'), revertName(r));
r = await call(admin, 'proposeBridgeFee', [201]);
check('nor proposed above 2%', !r.ok && revertName(r).startsWith('FeeTooHigh'), revertName(r));
r = await call(admin, 'proposeBridgeFee', [200]);
check('a 2% bridge fee is proposed', r.ok, revertName(r));
r = await call(bob, 'activateBridgeFee');
check('and waits out the delay', !r.ok && revertName(r).startsWith('ProposalNotReady'), revertName(r));
await sleep(12_000);
r = await call(bob, 'activateBridgeMinter');
check('bridge minter appointed', r.ok, revertName(r));
r = await call(bob, 'activateChain', [SOURCE_CHAIN]);
check('counterpart chain registered', r.ok, revertName(r));
r = await call(bob, 'activateBridgeFee');
check('the bridge fee takes effect after the delay', r.ok && (await view(controllerId, controllerI, 'getBridgeFee'))[0] === 200n, revertName(r));
const mint = (n, to, gross, min = 0n) => viaBridge('mint', [toBeHex(n, 32), SOURCE_CHAIN, keccakText(`burn ${n}`), to, gross, min]);

bobBefore = await balance(bob.address);
feesBefore = await balance(feeAccount.address);
supplyBefore = await supply();
r = await mint(1, bob.address, 100n * XFN);
check('bridge mint splits the fee exactly', r.ok && (await balance(bob.address)) - bobBefore === 98n * XFN
  && (await balance(feeAccount.address)) - feesBefore === 2n * XFN && (await supply()) - supplyBefore === 100n * XFN, revertName(r));
r = await mint(1, bob.address, 100n * XFN);
check('replay refused', !r.ok, revertName(r));
supplyBefore = await supply();
r = await mint(2, closed.address, 10n * XFN);
check('mint to an unassociated account reverts and mints nothing', !r.ok && (await supply()) === supplyBefore, revertName(r));
await native(new H.TokenAssociateTransaction().setAccountId(closed.id).setTokenIds([tokenId]), closed.key);
r = await mint(2, closed.address, 10n * XFN);
check('the same mint succeeds once associated', r.ok && (await balance(closed.address)) === 98n * XFN / 10n, revertName(r));
const fresh = Wallet.createRandom().address;
r = await mint(3, fresh, 10n * XFN);
const freshBalance = await balance(fresh).catch((e) => String(e));
check('mint to a never-used EVM address creates its account', r.ok && freshBalance === 98n * XFN / 10n, `${revertName(r)} gas ${r.gasUsed}`);
r = await mint(4, `0x${controllerId.num.toString(16).padStart(40, '0')}`, XFN);
check('mint to the controller under its long-zero address is refused', !r.ok, revertName(r));
supplyBefore = await supply();

// checkDelivery: asks the network itself, and leaves nothing behind
const delivery = async (to, amount = XFN, target = controller) => {
  const result = await send(bob, target, controllerI.encodeFunctionData('checkDelivery', [to, amount]));
  return result.ok ? Number(BigInt(`0x${Buffer.from(result.record.contractFunctionResult.bytes).toString('hex')}`)) : revertName(result);
};
const stranger = await account('stranger', 0);
const longZero = (id) => `0x${id.num.toString(16).padStart(40, '0')}`;
const unused = Wallet.createRandom().address;
for (const [label, to, want] of [
  ['a payable account', bob.address, 22], ['an unassociated account', stranger.address, 184],
  ['a never-used EVM address', unused, 22],
]) { const got = await delivery(to); check(`checkDelivery: ${label}`, got === want, got); }
for (const [label, to] of [
  ['a non-canonical (long-zero) address', longZero(bob.id)], ['a system account', toBeHex(0x167, 20)],
  ['an entity that does not exist', toBeHex(99_999_999, 20)], ['another contract\'s token address', token],
]) { const got = await delivery(to); check(`checkDelivery refuses ${label}`, got !== 22, got); }
const unusedCode = await new H.AccountInfoQuery().setAccountId(H.AccountId.fromEvmAddress(0, 0, unused)).execute(client).then(() => 'exists', () => 'absent');
check('checkDelivery changes neither supply nor accounts', (await supply()) === supplyBefore && unusedCode === 'absent', unusedCode);

const full = await send(alice, null, concat([bytecode, controllerI.encodeDeploy([admin.address, MAX_SUPPLY, ownKey])]), { gas: 8_000_000n, hbar: 200 });
const fullToken = (await view(full.contractId, controllerI, 'token'))[0];
const overCap = async () => delivery(bob.address, 1n, full.address);
check('below the cap a mint is possible', (await overCap()) === 22);
await native(new H.TokenAssociateTransaction().setAccountId(admin.id).setTokenIds([H.TokenId.fromString(`0.0.${BigInt(fullToken)}`)]), admin.key);
const fullGenesis = await send(bob, full.address, controllerI.encodeFunctionData('mintGenesis', []));
const capCode = await overCap();
check('the network enforces the 2bn cap', fullGenesis.ok && capCode === 236, capCode);

// ---------------------------------------------------------------- a treasury that cannot be paid
await sdkTransfer(feeAccount, admin, await balance(feeAccount.address));
const left = await native(new H.TokenDissociateTransaction().setAccountId(feeAccount.id).setTokenIds([tokenId]), feeAccount.key);
check('holders transfer as before: nothing of theirs depends on the treasury', left === 'SUCCESS' && (await sdkTransfer(alice, bob, XFN)) === 'SUCCESS');
supplyBefore = await supply();
r = await mint(5, bob.address, 10n * XFN);
check('a bridge mint that owes a fee waits for the treasury, and mints nothing', !r.ok && (await supply()) === supplyBefore, revertName(r));
await native(new H.TokenAssociateTransaction().setAccountId(feeAccount.id).setTokenIds([tokenId]), feeAccount.key);
r = await mint(5, bob.address, 10n * XFN);
check('the same mint succeeds once the treasury is associated again', r.ok && (await supply()) - supplyBefore === 10n * XFN, revertName(r));

r = await viaBridge('associate', []);
console.log(`     bridge explicit association: ${r.ok ? 'done' : 'already automatic'}`);
await send(bob, token, erc20I.encodeFunctionData('transfer', [bridge, 20n * XFN]));
r = await viaBridge('burn', [toBeHex(9, 32), SOURCE_CHAIN, 20n * XFN]);
check('bridge burn needs an approval', !r.ok);
await viaBridge('approve', [20n * XFN]);
supplyBefore = await supply();
r = await viaBridge('burn', [toBeHex(9, 32), SOURCE_CHAIN, 20n * XFN]);
check('bridge burn destroys the escrow', r.ok && supplyBefore - (await supply()) === 20n * XFN
  && (await balance(bridge)) === 0n, revertName(r));

// ---------------------------------------------------------------- InterledgerBridgeHedera
const abiCoder = AbiCoder.defaultAbiCoder();
const NO_PARTY = toBeHex(0, 32);
const groupA = [Wallet.createRandom(), Wallet.createRandom()];
const groupB = [Wallet.createRandom(), Wallet.createRandom()];
const addresses = (group) => group.map((w) => w.address);
const real = await send(alice, null, concat([realBridgeBytecode, realBridgeI.encodeDeploy(
  [admin.address, controller, SOURCE_CHAIN, [addresses(groupA), addresses(groupB), 2, 2], NO_PARTY, NO_PARTY])]), { gas: 7_500_000n });
check('InterledgerBridgeHedera deploys and associates itself', real.ok, `${revertName(real)} gas ${real.gasUsed}`);
const onBridge = (from, fn, a = [], o) => send(from, real.address, realBridgeI.encodeFunctionData(fn, a), o);
await call(admin, 'proposeBridgeMinter', [real.address]);
await sleep(12_000);
r = await call(bob, 'activateBridgeMinter');
check('it is appointed minter', r.ok, revertName(r));
const party = (address) => zeroPadValue(address, 32);
const remoteBridge = party(Wallet.createRandom().address);
const remoteToken = party(Wallet.createRandom().address);
r = await onBridge(admin, 'setCounterpart', [remoteBridge, remoteToken]);
check('it is paired', r.ok, revertName(r));

const receiptType = 'tuple(bytes32,uint256,uint256,bytes32)';
const receipt = (label) => [keccakText(label), 0, 1, keccakText(`${label} block`)];
const digestOf = (types, values) => keccak256(abiCoder.encode(types, values));
const transferType = realBridgeI.getFunction('computeTransferId').inputs[0].format('full');
const transferId = (t) => digestOf(['bytes32', transferType], [keccakText('FNX_BRIDGE_TRANSFER_V1'), t]);
const certificate = async (stage, id, evidence, verifyingContract = real.address) => {
  const validUntil = Math.floor(Date.now() / 1000) + 3600;
  const domain = { name: 'FortisNet Interledger Bridge', version: '1', chainId: CHAIN_ID, verifyingContract };
  const types = { Attestation: [['bytes32', 'stage'], ['bytes32', 'transferId'], ['bytes32', 'evidenceHash'],
    ['uint256', 'validatorEpoch'], ['uint64', 'validUntil']].map(([type, name]) => ({ type, name })) };
  const message = { stage: keccakText(stage), transferId: id, evidenceHash: evidence, validatorEpoch: 1, validUntil };
  const sign = (group) => Promise.all([...group]
    .sort((a, b) => (BigInt(a.address) < BigInt(b.address) ? -1 : 1)).map((w) => w.signTypedData(domain, types, message)));
  return [1, validUntil, await sign(groupA), await sign(groupB)];
};
const secret = toBeHex(0x123456, 32);
const now = () => Math.floor(Date.now() / 1000);

// Outbound: lock, process, burn.
const lock = async (refundIn, burnIn) => {
  await send(bob, token, erc20I.encodeFunctionData('approve', [real.address, 10n * XFN]));
  const result = await onBridge(bob, 'lockForBridge', [party(alice.address), 10n * XFN, 10n * XFN, 0, sha256(secret), now() + refundIn, now() + burnIn]);
  return { result, id: result.ok ? `0x${Buffer.from(result.record.contractFunctionResult.bytes).toString('hex')}` : undefined };
};
bobBefore = await balance(bob.address);
const refunded = await lock(6, 600);
check('lock moves the exact amount into the bridge', refunded.result.ok && (await balance(real.address)) === 10n * XFN
  && bobBefore - (await balance(bob.address)) === 10n * XFN, revertName(refunded.result));
await sleep(16_000);
r = await onBridge(alice, 'refundDeposit', [refunded.id]);
check('refund returns the exact deposit', r.ok && (await balance(bob.address)) === bobBefore, revertName(r));
const outbound = await lock(300, 600);
const registryReceipt = receipt('registry');
const registryHash = digestOf([receiptType], [registryReceipt]);
r = await onBridge(alice, 'markProcessing', [outbound.id, registryReceipt, await certificate('REGISTRY_FINALIZED', outbound.id, registryHash)]);
check('deposit marked processing', r.ok, revertName(r));
supplyBefore = await supply();
r = await onBridge(alice, 'burnTransfer', [outbound.id, secret, await certificate('AUTHORIZE_BURN', outbound.id, registryHash)]);
check('outbound burn destroys exactly the deposit', r.ok && supplyBefore - (await supply()) === 10n * XFN
  && (await balance(real.address)) === 0n, revertName(r));

// Inbound: register, mint.
const incoming = (n, recipient) => [SOURCE_CHAIN, remoteBridge, remoteToken, CHAIN_ID, party(real.address), party(token), n,
  party(alice.address), party(recipient), 100n * XFN, 0, sha256(secret), now() + 600, now() + 1200];
const register = async (t) => {
  const lockReceipt = receipt('lock');
  return onBridge(alice, 'registerTransfer', [t, lockReceipt,
    await certificate('LOCK_FINALIZED', transferId(t), digestOf([receiptType], [lockReceipt]))]);
};
r = await register(incoming(0, longZero(bob.id)));
check('a non-canonical recipient is refused before the source burn', !r.ok && revertName(r).startsWith('RecipientCannotReceive'), revertName(r));
r = await register(incoming(1, stranger.address));
check('an unassociated recipient is refused before the source burn', !r.ok && revertName(r).startsWith('RecipientCannotReceive'), revertName(r));
const inbound = incoming(2, bob.address);
r = await register(inbound);
check('a payable recipient is registered', r.ok, `${revertName(r)} gas ${r.gasUsed}`);
const evidence = [receipt('burn'), 0];
bobBefore = await balance(bob.address);
r = await onBridge(alice, 'mintFromBurn', [inbound, evidence,
  await certificate('BURN_FINALIZED', transferId(inbound), digestOf([`tuple(${receiptType},uint256)`], [evidence]))]);
check('inbound mint pays the recipient, less the 2% bridge fee', r.ok && (await balance(bob.address)) - bobBefore === 98n * XFN, `${revertName(r)} gas ${r.gasUsed}`);

// ---------------------------------------------------------------- replacing the bridge
// One more transfer is burned for the bridge, which is then replaced before it can mint it.
const stranded = incoming(3, bob.address);
r = await register(stranded);
check('a second transfer is registered with the bridge', r.ok, revertName(r));
const heir = await send(alice, null, concat([realBridgeBytecode, realBridgeI.encodeDeploy(
  [admin.address, controller, SOURCE_CHAIN, [addresses(groupA), addresses(groupB), 2, 2], party(real.address), remoteBridge])]),
{ gas: 7_500_000n });
check('a bridge that replaces it deploys', heir.ok, `${revertName(heir)} gas ${heir.gasUsed}`);
const onHeir = (fn, a) => send(alice, heir.address, realBridgeI.encodeFunctionData(fn, a));
const strandedEvidence = [receipt('burn for the replaced bridge'), 0];
const burnProof = (bridgeAddress) => certificate('BURN_FINALIZED', transferId(stranded),
  digestOf([`tuple(${receiptType},uint256)`], [strandedEvidence]), bridgeAddress);
r = await onHeir('mintInherited', [stranded, strandedEvidence, await burnProof(heir.address)]);
check('it inherits nothing before it is paired', !r.ok && revertName(r).startsWith('InvalidTransfer'), revertName(r));
r = await send(admin, heir.address, realBridgeI.encodeFunctionData('setCounterpart', [party(Wallet.createRandom().address), remoteToken]));
check('it is paired with a new bridge on the other chain', r.ok, revertName(r));
await call(admin, 'proposeBridgeMinter', [heir.address]);
await sleep(12_000);
r = await call(bob, 'activateBridgeMinter');
check('it is appointed minter', r.ok, revertName(r));
r = await onBridge(alice, 'mintFromBurn', [stranded, strandedEvidence, await burnProof(real.address)]);
check('the replaced bridge can no longer mint', !r.ok && revertName(r).startsWith('AccessControlUnauthorizedAccount'), revertName(r));
r = await onHeir('mintInherited', [stranded, strandedEvidence, await burnProof(real.address)]);
check('validators of the replaced bridge cannot make the new one mint', !r.ok && revertName(r).startsWith('InvalidSignature'), revertName(r));
bobBefore = await balance(bob.address);
supplyBefore = await supply();
r = await onHeir('mintInherited', [stranded, strandedEvidence, await burnProof(heir.address)]);
check('the new bridge mints what was burned for the replaced one', r.ok && (await balance(bob.address)) - bobBefore === 98n * XFN
  && (await supply()) - supplyBefore === 100n * XFN, `${revertName(r)} gas ${r.gasUsed}`);
r = await onHeir('mintInherited', [stranded, strandedEvidence, await burnProof(heir.address)]);
check('and only once', !r.ok && revertName(r).startsWith('BridgeTransferAlreadyMinted'), revertName(r));
r = await call(admin, 'setBridgeFee', [50]);
check('the bridge fee is lowered at once', r.ok && (await view(controllerId, controllerI, 'getBridgeFee'))[0] === 50n, revertName(r));

// ---------------------------------------------------------------- mistakes
check('controller holds no XFN at rest', (await balance(controller)) === 0n);
// The transfer that deploy/renewal.mjs makes, which is how the controller gets the HBAR that pays for renewals.
const payer = H.Client.forNetwork({ [NODE]: new H.AccountId(3) }).setOperator(alice.id, alice.key);
const hbarBefore = BigInt((await hbarOf(controllerId)).toString());
const funded = await sendHbar(payer, alice.id, controllerId.toString(), 5);
payer.close();
check('the renewal transfer reaches the controller', funded.status === 'SUCCESS'
  && BigInt((await hbarOf(controllerId)).toString()) - hbarBefore === 500_000_000n, funded.status);
r = await call(admin, 'recoverHbar', [admin.address]);
check('HBAR sent natively is recoverable', r.ok
  && (await hbarOf(controllerId)).isZero(), revertName(r));
await sdkTransfer(bob, { id: H.AccountId.fromString(controllerId.toString()) }, XFN);
bobBefore = await balance(bob.address);
r = await call(admin, 'recoverERC20', [token, bob.address, XFN]);
check('XFN sent by mistake is recoverable', r.ok && (await balance(bob.address)) - bobBefore === XFN, revertName(r));
const contractInfo = await new H.ContractInfoQuery().setContractId(controllerId).execute(client);
check('nobody outside holds an admin key on the controller contract', contractInfo.adminKey == null || isController(contractInfo.adminKey), String(contractInfo.adminKey));

// ---------------------------------------------------------------- the token's admin key
// With the functions of deploy/token-admin.mjs: the metadata field, the move to a multisig, and the removal.
const METADATA_URL = 'https://token.fortisnet.io/hedera';
const deployerClient = H.Client.forNetwork({ [NODE]: new H.AccountId(3) }).setOperator(alice.id, alice.key);
const outcome = (promise) => promise.then((sent) => sent.status, (error) => error.status?.toString() ?? String(error));
const metadata = async () => Buffer.from((await tokenInfo()).metadata ?? []).toString();
check('the metadata field starts empty: a contract cannot set it', (await metadata()) === '');
// Through the main client: the account that pays signs every transaction it sends, and here that is the deployer.
check('nobody else sets the metadata field', (await outcome(setTokenMetadata(client, tokenId, bob.key))) === 'INVALID_SIGNATURE');
check('the deployer sets it to the link of the metadata', (await outcome(setTokenMetadata(deployerClient, tokenId, alice.key))) === 'SUCCESS'
  && (await metadata()) === METADATA_URL, await metadata());

const members = [H.PrivateKey.generateED25519(), H.PrivateKey.generateED25519(), H.PrivateKey.generateECDSA()];
const multisig = thresholdKey(members.map((key) => key.publicKey), 2);
const alone = await native(new H.TokenUpdateTransaction().setTokenId(tokenId).setAdminKey(multisig), alice.key);
check('the deployer alone cannot name new admin keys: they have to sign too', alone === 'INVALID_SIGNATURE', alone);
let scheduled = await scheduleAdminKey(deployerClient, tokenId, multisig, `handover ${Date.now()}`);
let waits = await scheduleState(deployerClient, scheduled.scheduleId);
check('a handover to 2 of 3 is scheduled and waits for days', !waits.executed && waits.expires - Date.now() > 6 * 86_400_000,
  waits.expires?.toISOString());
check('the deployer signed it by making it', (await signSchedule(deployerClient, scheduled.scheduleId, alice.key)) === 'NO_NEW_VALID_SIGNATURES');
check('a stranger\'s signature does not count', (await signSchedule(deployerClient, scheduled.scheduleId, bob.key)) === 'NO_NEW_VALID_SIGNATURES');
check('one member signs, and it still waits', (await signSchedule(deployerClient, scheduled.scheduleId, members[0])) === 'SUCCESS'
  && !(await scheduleState(deployerClient, scheduled.scheduleId)).executed);
check('the second member signs, and it runs', (await signSchedule(deployerClient, scheduled.scheduleId, members[2])) === 'SUCCESS'
  && (await scheduleState(deployerClient, scheduled.scheduleId)).executed);
check('the admin key is the 2 of 3', (await tokenInfo()).adminKey instanceof H.KeyList && (await tokenInfo()).adminKey.threshold === 2);
check('the deployer\'s key no longer changes the token',
  (await native(new H.TokenUpdateTransaction().setTokenId(tokenId).setTokenMemo('x'), alice.key)) === 'INVALID_SIGNATURE');
check('nor does one member alone',
  (await native(new H.TokenUpdateTransaction().setTokenId(tokenId).setTokenMemo('x'), members[1])) === 'INVALID_SIGNATURE');
check('the controller still holds the supply key', isController((await tokenInfo()).supplyKey));

scheduled = await scheduleAdminKey(deployerClient, tokenId, null, `removal ${Date.now()}`);
check('a removal is scheduled; the deployer\'s signature no longer counts',
  (await signSchedule(deployerClient, scheduled.scheduleId, alice.key)) === 'NO_NEW_VALID_SIGNATURES');
check('two members sign the removal, and it runs', (await signSchedule(deployerClient, scheduled.scheduleId, members[1])) === 'SUCCESS'
  && (await signSchedule(deployerClient, scheduled.scheduleId, members[2])) === 'SUCCESS'
  && (await scheduleState(deployerClient, scheduled.scheduleId)).executed);
const final = await tokenInfo();
check('the token has no admin key any more', final.adminKey == null, String(final.adminKey));
check('the metadata field and the memo stay as they were', Buffer.from(final.metadata ?? []).toString() === METADATA_URL
  && final.tokenMemo === METADATA_URL);
for (const [label, tx] of [
  ['change its metadata', new H.TokenUpdateTransaction().setTokenId(tokenId).setMetadata(Buffer.from('y'))],
  ['rename it', new H.TokenUpdateTransaction().setTokenId(tokenId).setTokenName('X')],
  ['delete it', new H.TokenDeleteTransaction().setTokenId(tokenId)],
]) {
  const late = await native(tx, members[0], members[1]);
  check(`the former admins cannot ${label}`, late === 'TOKEN_IS_IMMUTABLE', late);
}
const back = await native(new H.TokenUpdateTransaction().setTokenId(tokenId).setAdminKey(alice.key.publicKey), alice.key, members[0], members[1]);
check('and no admin key can be set again', back === 'TOKEN_IS_IMMUTABLE', back);
check('the controller holds the supply key as before', isController(final.supplyKey));
deployerClient.close();

// ---------------------------------------------------------------- repair with the admin key
// What the admin key is kept for: should the controller prove faulty, the token's treasury and supply key go to new
// code. A new treasury has to sign, and a contract made by an EVM transaction has no key to sign with. So the new
// contract is created natively with a key of its own, which is taken off it afterwards.
const faulty = await send(alice, null, concat([bytecode, controllerI.encodeDeploy([admin.address, XFN, ownKey])]), { gas: 5_500_000n, hbar: 200 });
check('a second token, whose controller is taken to be faulty', faulty.ok, revertName(faulty));
const [faultyToken] = await view(faulty.contractId, controllerI, 'token');
const faultyId = H.TokenId.fromString(`0.0.${BigInt(faultyToken)}`);
const faultyInfo = () => new H.TokenInfoQuery().setTokenId(faultyId).execute(client);
const asAccount = (contractId) => H.AccountId.fromString(contractId.toString());
const toProbe = (contractId) => new H.TokenUpdateTransaction().setTokenId(faultyId)
  .setTreasuryAccountId(asAccount(contractId)).setSupplyKey(contractId);
const keyless = await native(toProbe(plain.contractId), alice.key);
check('the treasury cannot go to a contract that has no key of its own', keyless === 'INVALID_SIGNATURE', keyless);

const probeI = new Interface(probeAbi);
const probeKey = H.PrivateKey.generateED25519();
const probeId = (await (await (await new H.ContractCreateFlow().setBytecode(probeBytecode).setGas(3_000_000)
  .setAdminKey(probeKey.publicKey).sign(probeKey)).execute(client)).getReceipt(client)).contractId;
const probe = `0x${BigInt(probeId.num.toString()).toString(16).padStart(40, '0')}`;
r = await send(bob, probe, probeI.encodeFunctionData('adopt', [faultyToken]));
check('a new contract, created with a key of its own, associates with the token', r.ok, r.error);
const unsigned = await native(toProbe(probeId), alice.key);
check('the admin key alone cannot make it the treasury: the new treasury signs too', unsigned === 'INVALID_SIGNATURE', unsigned);
const stolen = await native(toProbe(probeId), bob.key, probeKey);
check('nor can the new contract take the token without the admin key', stolen === 'INVALID_SIGNATURE', stolen);
const taken = await native(toProbe(probeId), alice.key, probeKey);
let repaired = await faultyInfo();
check('with both, the treasury and the supply key move to the new contract', taken === 'SUCCESS'
  && repaired.treasuryAccountId.num.equals(probeId.num) && String(repaired.supplyKey) === probeId.toString(), taken);
check('name, cap, memo and the admin key are as before', `${repaired.name}|${repaired.symbol}|${repaired.maxSupply}` === `FortisNet Token|XFN|${MAX_SUPPLY}`
  && repaired.tokenMemo === METADATA_URL && repaired.adminKey?.toString() === alice.key.publicKey.toString());
const bobHad = (await view(H.ContractId.fromString(faultyId.toString()), erc20I, 'balanceOf', [bob.address]))[0];
r = await send(bob, probe, probeI.encodeFunctionData('mintTo', [bob.address, 5n * XFN]));
const bobHas = (await view(H.ContractId.fromString(faultyId.toString()), erc20I, 'balanceOf', [bob.address]))[0];
check('the new contract mints and delivers', r.ok && bobHas - bobHad === 5n * XFN, r.error);
r = await send(bob, faulty.address, controllerI.encodeFunctionData('mintGenesis'));
check('the old controller can no longer mint', !r.ok && BigInt((await faultyInfo()).totalSupply.toString()) === 5n * XFN, revertName(r));
const unkeyed = await native(new H.ContractUpdateTransaction().setContractId(probeId).setAdminKey(new H.KeyList()), probeKey);
const gone = await native(new H.ContractDeleteTransaction().setContractId(probeId).setTransferAccountId(bob.id), probeKey);
check('the new contract\'s key is taken off it, and it can no longer be changed or deleted',
  unkeyed === 'SUCCESS' && gone === 'MODIFYING_IMMUTABLE_CONTRACT', `${unkeyed}, ${gone}`);
r = await send(bob, probe, probeI.encodeFunctionData('mintTo', [bob.address, XFN]));
check('and it still mints', r.ok && BigInt((await faultyInfo()).totalSupply.toString()) === 6n * XFN, r.error);

client.close();
console.log(failures ? `\n${failures} check(s) failed` : '\nall checks passed');
process.exit(failures ? 1 : 0);
