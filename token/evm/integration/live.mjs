// Moves XFN between three real networks by way of the hub: Algorand, the hub's chain, and another EVM chain.
//
// Every contract is the real one, and so is every fact the validators sign: the transfer, the receipt and the state are
// read from the network where they happened. Nothing is passed on by the test itself, except the sender's secret.
import child from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';
// From the projects that have them, so this one needs no packages.
import { Config, algo } from '../../algorand/node_modules/@algorandfoundation/algokit-utils/index.mjs';
import algosdk from '../../algorand/node_modules/algosdk/dist/esm/index.js';
import { Contract, ContractFactory, HDNodeWallet, JsonRpcProvider, NonceManager, Wallet, ZeroHash, hexlify, randomBytes } from '../../protocol/node_modules/ethers/lib.esm/index.js';
import * as p from '../../protocol/protocol.mjs';
import { FORWARDER_ABI, forwardingAddress, orderId } from '../../protocol/hub.mjs';
import { AlgorandClient, Xfn, partyOf } from '../../algorand/src/xfn.mjs';

const ALGORAND = path.resolve(import.meta.dirname, '../../algorand');
const algodToken = process.env.TOKEN;
if (!algodToken) throw new Error('Run this through run.sh.');
Config.configure({ logger: Object.fromEntries(['verbose', 'debug', 'info', 'warn', 'error'].map((level) => [level, () => {}])) });
const UNIT = 1_000_000n;
const TWO_DAYS = 2 * 86_400;
const HOUR = 3600;
const GENESIS = 1_000_000n; // whole XFN on each chain
const [HUB, THIRD, ALGO] = [31337n, 31338n, p.CHAIN_IDS.algorand.testnet];

let failures = 0;
const check = (label, ok, detail = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${detail === '' ? '' : `  [${detail}]`}`);
};

// ---------------------------------------------------------------- the two EVM chains
const artifact = (file, name = file) => JSON.parse(fs.readFileSync(path.resolve(import.meta.dirname, `../out/${file}.sol/${name}.json`), 'utf8'));
class Evm {
  constructor(port, chainId) {
    this.chainId = chainId;
    this.provider = new JsonRpcProvider(`http://127.0.0.1:${port}`, Number(chainId), { staticNetwork: true, cacheTimeout: -1 });
    this.provider.pollingInterval = 50;
    // The development accounts every anvil node starts with.
    const phrase = 'test test test test test test test test test test test junk';
    const account = (i) => new NonceManager(HDNodeWallet.fromPhrase(phrase, undefined, `m/44'/60'/0'/0/${i}`).connect(this.provider));
    [this.admin, this.user, this.relayer] = [0, 1, 2].map(account);
  }
  async deploy(name, ...args) {
    const { abi, bytecode } = artifact(name);
    const contract = await new ContractFactory(abi, bytecode.object, this.admin).deploy(...args);
    await contract.waitForDeployment();
    return contract;
  }
  async wait(seconds) {
    await this.provider.send('evm_increaseTime', [seconds]);
    await this.provider.send('evm_mine', []);
  }
  now = async () => (await this.provider.getBlock('latest')).timestamp;
}
const done = async (sent) => (await sent).wait();
const hubChain = new Evm(8545, HUB);
const third = new Evm(8546, THIRD);
/** The receipt of an event as the protocol defines it for an EVM chain, read from the chain by its transfer ID. */
async function evmReceipt(contract, event, id) {
  const [log] = await contract.queryFilter(contract.filters[event](id));
  return { transactionReference: log.transactionHash, index: log.index, blockNumber: log.blockNumber, blockHash: log.blockHash, args: log.args };
}
const evidenceOf = (r) => ({ receipt: r, supplyAfterBurn: r.args.supplyAfterBurn });

for (const chain of [hubChain, third]) {
  chain.token = await chain.deploy('FortisNetToken', await chain.admin.getAddress(), GENESIS * UNIT);
  await done(chain.token.transfer(await chain.user.getAddress(), 10_000n * UNIT));
}
const hub = await hubChain.deploy('InterledgerHub', await hubChain.admin.getAddress(), await hubChain.token.getAddress());
const forwarder = await hubChain.deploy('HubForwarder', await hub.getAddress());
const [hubParty, hubTokenParty] = [p.evmParty(await hub.getAddress()), p.evmParty(await hubChain.token.getAddress())];

// ---------------------------------------------------------------- validators: a set of its own for each route
const validators = Object.fromEntries(['algorand', 'third'].map((route) => [route, ['a', 'b'].map(() => Array.from({ length: 3 }, () => Wallet.createRandom()))]));
const configOf = ([a, b]) => ({ groupA: a.map((w) => w.address), groupB: b.map((w) => w.address), quorumA: 2, quorumB: 2 });
async function certificate({ chain, contract, route, stage, id, evidence, groups }) {
  const [a, b] = validators[route];
  const validUntil = await chain.now() + HOUR;
  const digest = p.attestationDigest({ chainId: chain.chainId, bridge: await contract.getAddress(), stage, transferId: id, evidence, epoch: 1, validUntil });
  return {
    epoch: 1, validUntil, signaturesA: p.signDigest(digest, groups.includes('a') ? a.slice(0, 2) : []), signaturesB: p.signDigest(digest, groups.includes('b') ? b.slice(1) : []),
  };
}

// ---------------------------------------------------------------- Algorand, deployed with its own script
const algorand = AlgorandClient.fromConfig({
  algodConfig: { server: 'http://127.0.0.1', port: 14001, token: algodToken }, kmdConfig: { server: 'http://127.0.0.1', port: 14002, token: algodToken },
});
const dispenser = await algorand.account.localNetDispenser();
const accounts = Object.fromEntries(['deployer', 'admin', 'alice', 'bob', 'relayer'].map((name) => [name, algosdk.generateAccount()]));
const at = (who) => accounts[who].addr.toString();
for (const account of Object.values(accounts)) {
  algorand.setSigner(account.addr, algosdk.makeBasicAccountTransactionSigner(account));
  await algorand.send.payment({ sender: dispenser.addr, receiver: account.addr, amount: algo(100), suppressLog: true });
}
let ticks = 0;
const block = () => algorand.send.payment({ sender: dispenser.addr, receiver: dispenser.addr, amount: algo(0), note: `tick ${ticks++}`, suppressLog: true });
const offset = async (seconds) => {
  const response = await fetch(`http://127.0.0.1:14001/v2/devmode/blocks/offset/${seconds}`, { method: 'POST', headers: { 'X-Algo-API-Token': algodToken } });
  if (!response.ok) throw new Error('The clock did not move');
};
const algorandNow = async () => {
  const { lastRound } = await algorand.client.algod.status().do();
  return Number((await algorand.client.algod.block(lastRound).do()).block.header.timestamp);
};
await offset(1);
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'xfn-hub-'));
process.on('exit', () => fs.rmSync(work, { recursive: true }));
const records = path.join(work, 'deployments.json');
const deploy = (...args) => promisify(child.execFile)(process.execPath, [path.join(ALGORAND, 'deploy/deploy.mjs'), ...args, '--admin', at('admin'), '--records', records, '--broadcast'], {
  env: { PATH: process.env.PATH, ALGOD_TOKEN: algodToken, DEPLOYER_MNEMONIC: algosdk.secretKeyToMnemonic(accounts.deployer.sk) },
});
await deploy('token', 'local', '--genesis', String(GENESIS));
const recorded = () => JSON.parse(fs.readFileSync(records, 'utf8')).local;
await new Xfn(algorand, { controller: recorded().token.controller }).optIn(at('admin'));
await deploy('token', 'local', '--genesis', String(GENESIS));
const algorandConfig = configOf(validators.algorand);
await deploy('bridge', 'local', '--remote-chain', String(HUB), '--validators-a', algorandConfig.groupA.join(','), '--quorum-a', '2', '--validators-b', algorandConfig.groupB.join(','), '--quorum-b', '2');
const xfn = new Xfn(algorand, { controller: recorded().token.controller, bridge: recorded().bridge.application });
for (const who of ['alice', 'bob']) await xfn.optIn(at(who));
await algorand.send.assetTransfer({ sender: at('admin'), receiver: at('alice'), assetId: await xfn.asset(), amount: 1_000n * UNIT, suppressLog: true });
const algorandBalance = async (who) => (await algorand.asset.getAccountInformation(at(who), await xfn.asset())).balance;

// ---------------------------------------------------------------- governance on all three
await xfn.call(xfn.controller, 'propose_chain', at('admin'), [HUB, 1n]);
await xfn.call(xfn.controller, 'propose_bridge_minter', at('admin'), [xfn.bridge.appId]);
third.bridge = await third.deploy('InterledgerBridge', await third.admin.getAddress(), await third.token.getAddress(), HUB, configOf(validators.third));
await done(third.token.proposeChain(HUB, 1));
await done(third.token.proposeBridgeMinter(await third.bridge.getAddress()));
await done(hubChain.token.proposeChain(ALGO, 2));
await done(hubChain.token.proposeChain(THIRD, 1));
await done(hubChain.token.proposeBridgeMinter(await hub.getAddress()));
const pass = async () => {
  await Promise.all([hubChain.wait(TWO_DAYS), third.wait(TWO_DAYS)]);
  await offset(TWO_DAYS);
  await block();
  await offset(1);
  await block();
};
await pass();
await xfn.call(xfn.controller, 'activate_chain', at('relayer'), [HUB]);
await xfn.call(xfn.controller, 'activate_bridge_minter', at('relayer'));
const bytes = (hex) => Buffer.from(hex.slice(2), 'hex');
await xfn.call(xfn.bridge, 'set_counterpart', at('admin'), [bytes(hubParty), bytes(hubTokenParty)]);
await done(third.token.activateChain(HUB));
await done(third.token.activateBridgeMinter());
await done(third.bridge.setCounterpart(hubParty, hubTokenParty));
await done(hubChain.token.activateChain(ALGO));
await done(hubChain.token.activateChain(THIRD));
await done(hubChain.token.activateBridgeMinter());
const algorandRoute = await xfn.route();
const limits = { addedSupply: GENESIS * UNIT, dailyLimit: 50_000n * UNIT };
const routes = [
  { chainId: ALGO, bridge: algorandRoute.bridge, token: algorandRoute.token, limits, validators: algorandConfig },
  { chainId: THIRD, bridge: p.evmParty(await third.bridge.getAddress()), token: p.evmParty(await third.token.getAddress()), limits, validators: configOf(validators.third) },
];
for (const route of routes) await done(hub.proposeRoute(route));
await pass();
for (const route of routes) await done(hub.connect(hubChain.relayer).activateRoute(route));
check('one hub serves an Algorand route and an EVM route', (await hub.chains()).length === 2 && await hub.remoteSupply() === 2n * GENESIS * UNIT);

// ---------------------------------------------------------------- the relayer's work, one function for each kind of transfer
/** Algorand to the hub. */
async function finishFromAlgorand(id, lockTx, secret) {
  const { transfer } = await xfn.deposit(id);
  if (p.transferId(transfer) !== id) throw new Error('The deposit is not the transfer');
  const lock = await xfn.receipt(lockTx);
  const onHub = (stage, evidence, groups) => certificate({ chain: hubChain, contract: hub, route: 'algorand', stage, id, evidence, groups });
  const relayed = hub.connect(hubChain.relayer);
  await done(relayed.registerTransfer(transfer, lock, await onHub('LOCK_FINALIZED', p.receiptHash(lock), 'a')));
  const registry = await evmReceipt(hub, 'TransferRegistered', id);
  const there = async (stage, a, b) => xfn.certify({ stage, id, evidence: p.receiptHash(registry), a, b, validUntil: BigInt(await algorandNow() + HOUR) });
  const [a, b] = validators.algorand;
  await xfn.markProcessing({ sender: at('relayer'), id, registryReceipt: registry, certificate: await there('REGISTRY_FINALIZED', a.slice(0, 2), []) });
  const burned = await xfn.burn({ sender: at('relayer'), id, preimage: secret, certificate: await there('AUTHORIZE_BURN', [], b.slice(0, 2)) });
  const burn = { receipt: await xfn.receipt(burned.txIds.at(-1)), supplyAfterBurn: 0n };
  await done(relayed.mintFromBurn(transfer, burn, await onHub('BURN_FINALIZED', p.evidenceHash(burn.receipt, 0n), 'ab')));
}
/** The hub to the EVM chain. */
async function finishToThird(id, secret) {
  const [, , fields] = await hub.getDeposit(id);
  const transfer = fields.toObject();
  const lock = await evmReceipt(hub, 'TransferLocked', id);
  const onThird = (stage, evidence, groups) => certificate({ chain: third, contract: third.bridge, route: 'third', stage, id, evidence, groups });
  const onHub = (stage, evidence, groups) => certificate({ chain: hubChain, contract: hub, route: 'third', stage, id, evidence, groups });
  const [remote, relayed] = [third.bridge.connect(third.relayer), hub.connect(hubChain.relayer)];
  await done(remote.registerTransfer(transfer, lock, await onThird('LOCK_FINALIZED', p.receiptHash(lock), 'a')));
  const registry = await evmReceipt(third.bridge, 'TransferRegistered', id);
  await done(relayed.markProcessing(id, registry, await onHub('REGISTRY_FINALIZED', p.receiptHash(registry), 'a')));
  await done(relayed.burnTransfer(id, secret, await onHub('AUTHORIZE_BURN', p.receiptHash(registry), 'b')));
  const burn = evidenceOf(await evmReceipt(hub, 'TransferBurned', id));
  await done(remote.mintFromBurn(transfer, burn, await onThird('BURN_FINALIZED', p.evidenceHash(burn.receipt, burn.supplyAfterBurn), 'ab')));
}
/** The EVM chain to the hub. */
async function finishFromThird(id, secret) {
  const transfer = (await third.bridge.getTransfer(id)).toObject();
  const lock = await evmReceipt(third.bridge, 'TransferLocked', id);
  const onHub = (stage, evidence, groups) => certificate({ chain: hubChain, contract: hub, route: 'third', stage, id, evidence, groups });
  const onThird = (stage, evidence, groups) => certificate({ chain: third, contract: third.bridge, route: 'third', stage, id, evidence, groups });
  const [remote, relayed] = [third.bridge.connect(third.relayer), hub.connect(hubChain.relayer)];
  await done(relayed.registerTransfer(transfer, lock, await onHub('LOCK_FINALIZED', p.receiptHash(lock), 'a')));
  const registry = await evmReceipt(hub, 'TransferRegistered', id);
  await done(remote.markProcessing(id, registry, await onThird('REGISTRY_FINALIZED', p.receiptHash(registry), 'a')));
  await done(remote.burnTransfer(id, secret, await onThird('AUTHORIZE_BURN', p.receiptHash(registry), 'b')));
  const burn = evidenceOf(await evmReceipt(third.bridge, 'TransferBurned', id));
  await done(relayed.mintFromBurn(transfer, burn, await onHub('BURN_FINALIZED', p.evidenceHash(burn.receipt, burn.supplyAfterBurn), 'ab')));
}
/** The hub to Algorand. */
async function finishToAlgorand(id, secret) {
  const transfer = (await hub.getDeposit(id))[2].toObject();
  const lock = await evmReceipt(hub, 'TransferLocked', id);
  const [a, b] = validators.algorand.map((g) => g.slice(0, 2));
  const there = async (stage, evidence, groupA, groupB) => xfn.certify({ stage, id, evidence, a: groupA, b: groupB, validUntil: BigInt(await algorandNow() + HOUR) });
  const onHub = (stage, evidence, groups) => certificate({ chain: hubChain, contract: hub, route: 'algorand', stage, id, evidence, groups });
  const relayed = hub.connect(hubChain.relayer);
  const registered = await xfn.register({ sender: at('relayer'), transfer, lockReceipt: lock, certificate: await there('LOCK_FINALIZED', p.receiptHash(lock), a, []) });
  const registry = await xfn.receipt(registered.txIds.at(-1));
  await done(relayed.markProcessing(id, registry, await onHub('REGISTRY_FINALIZED', p.receiptHash(registry), 'a')));
  await done(relayed.burnTransfer(id, secret, await onHub('AUTHORIZE_BURN', p.receiptHash(registry), 'b')));
  const { receipt, supplyAfterBurn } = evidenceOf(await evmReceipt(hub, 'TransferBurned', id));
  await xfn.mint({ sender: at('relayer'), id, burnReceipt: receipt, supplyAfterBurn, certificate: await there('BURN_FINALIZED', p.evidenceHash(receipt, supplyAfterBurn), a, b) });
}

// ---------------------------------------------------------------- across the hub
const codeHash = await forwarder.ACCOUNT_CODE_HASH();
const route = new Contract(await forwarder.getAddress(), FORWARDER_ABI, hubChain.relayer);
const newOrder = async (chainId, recipient, amount, hashlock) => {
  const order = {
    destinationChainId: chainId, recipient, minimumAmount: amount, minimumRecipientAmount: amount, hashlock, refundWindow: HOUR, burnWindow: 2 * HOUR,
    owner: await hubChain.user.getAddress(), salt: hexlify(randomBytes(32)),
  };
  await route.checkOrder(order);
  const address = forwardingAddress({ chainId: HUB, forwarder: await forwarder.getAddress(), codeHash, order });
  check('the wallet computes the order\'s address as the contract does', address === await route.addressOf(order));
  return { order, address };
};
const send = async (order) => {
  await done(route.forward(order));
  const id = await route.forwarded(orderId({ chainId: HUB, forwarder: await forwarder.getAddress(), order }));
  if (id === ZeroHash) throw new Error('Not forwarded');
  return id;
};

{
  const [secret, amount] = [hexlify(randomBytes(32)), 100n * UNIT];
  const bob = Wallet.createRandom().address;
  const { order, address } = await newOrder(THIRD, p.evmParty(bob), amount, p.hashlockOf(secret));
  const time = await algorandNow();
  const locked = await xfn.lock({ sender: at('alice'), recipient: p.evmParty(address), amount, hashlock: p.hashlockOf(secret), refundAfter: time + HOUR, burnBefore: time + 2 * HOUR });
  await finishFromAlgorand(locked.id, locked.txIds.at(-1), secret);
  check('XFN from Algorand is on the hub, at the order\'s address', await hubChain.token.balanceOf(address) === amount);
  await finishToThird(await send(order), secret);
  check('Algorand to the EVM chain: the recipient has it, with one secret and no step by the sender on the hub', await third.token.balanceOf(bob) === amount);
}
{
  const [secret, amount] = [hexlify(randomBytes(32)), 250n * UNIT];
  const { order, address } = await newOrder(ALGO, partyOf(at('bob')), amount, p.hashlockOf(secret));
  const time = await third.now();
  const bridge = third.bridge.connect(third.user);
  await done(third.token.connect(third.user).approve(await bridge.getAddress(), amount));
  await done(bridge.lockForBridge(p.evmParty(address), amount, amount, 0, p.hashlockOf(secret), time + HOUR, time + 2 * HOUR));
  const [event] = await bridge.queryFilter(bridge.filters.TransferLocked(), -1);
  await finishFromThird(event.args.transferId, secret);
  await finishToAlgorand(await send(order), secret);
  check('the EVM chain to Algorand', await algorandBalance('bob') === amount);
}
const chains = [await hub.getChain(ALGO), await hub.getChain(THIRD)];
check('the hub knows what each chain has', chains[0].supply === (GENESIS + 150n) * UNIT && chains[1].supply === (GENESIS - 150n) * UNIT);
check('and it is what the EVM chain says', await third.token.totalSupply() === chains[1].supply);
check('no XFN appeared or disappeared', await hubChain.token.totalSupply() === GENESIS * UNIT && await hub.remoteSupply() === 2n * GENESIS * UNIT && await hub.totalLocked() === 0n);

console.log(failures ? `\n${failures} checks failed` : '\nall checks passed');
process.exit(failures ? 1 : 0);
