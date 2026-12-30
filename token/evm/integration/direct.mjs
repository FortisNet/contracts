// Two hubs on two EVM chains, connected directly to each other, with the token as it is live.
//
// Both tokens and both hubs have the same address on their chains, as with a deterministic deployment, and both ends of
// the route have the same validators. So only the chain IDs keep the two apart, which is what this test is for.
import { Wallet, hexlify, randomBytes } from '../../protocol/node_modules/ethers/lib.esm/index.js';
import * as p from '../../protocol/protocol.mjs';
import { Evm, done, evidenceOf, evmReceipt } from './evm.mjs';

const UNIT = 1_000_000n;
const TWO_DAYS = 2 * 86_400;
const HOUR = 3600;
const GENESIS = 1_000_000n * UNIT;
const CREDIT = 500n * UNIT;

let failures = 0;
const check = (label, ok, detail = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${detail === '' ? '' : `  [${detail}]`}`);
};
/** The name of the hub's error that a call ends with, or null if it succeeds. */
const refusal = async (hub, call) => {
  try { await call(); return null; } catch (error) {
    const data = error.data ?? error.info?.error?.data;
    return error.revert?.name ?? (data && hub.interface.parseError(data)?.name) ?? String(error);
  }
};

// ---------------------------------------------------------------- deployment and governance
const chains = [new Evm(8545, 31337n), new Evm(8546, 31338n)];
const [one, two] = chains;
const groups = ['a', 'b'].map(() => Array.from({ length: 3 }, () => Wallet.createRandom()));
const validators = { groupA: groups[0].map((w) => w.address), groupB: groups[1].map((w) => w.address), quorumA: 2, quorumB: 2 };
for (const chain of chains) {
  chain.token = await chain.deploy('FortisNetToken', await chain.admin.getAddress(), GENESIS);
  chain.hub = await chain.deploy('InterledgerHub', await chain.admin.getAddress(), await chain.token.getAddress());
  await done(chain.token.transfer(await chain.user.getAddress(), 10_000n * UNIT));
  await done(chain.token.proposeBridgeMinter(await chain.hub.getAddress()));
  await done(chain.token.proposeChain(chain === one ? two.chainId : one.chainId, 1));
}
const [hubAddress, tokenAddress] = [await one.hub.getAddress(), await one.token.getAddress()];
check('both hubs have the same address, and both tokens too', hubAddress === await two.hub.getAddress() && tokenAddress === await two.token.getAddress());
await Promise.all(chains.map((chain) => chain.wait(TWO_DAYS)));
const limits = { addedSupply: CREDIT, dailyLimit: 50_000n * UNIT };
const routes = new Map();
for (const [chain, other] of [[one, two], [two, one]]) {
  await done(chain.token.activateBridgeMinter());
  await done(chain.token.activateChain(other.chainId));
  routes.set(chain, { chainId: other.chainId, bridge: p.evmParty(hubAddress), token: p.evmParty(tokenAddress), limits, validators });
  await done(chain.hub.proposeRoute(routes.get(chain)));
}
await Promise.all(chains.map((chain) => chain.wait(TWO_DAYS)));
for (const chain of chains) await done(chain.hub.connect(chain.relayer).activateRoute(routes.get(chain)));

// ---------------------------------------------------------------- transfers
async function certificate(chain, stage, id, evidence, signers) {
  const validUntil = await chain.now() + HOUR;
  const digest = p.attestationDigest({ chainId: chain.chainId, bridge: hubAddress, stage, transferId: id, evidence, epoch: 1, validUntil });
  const by = (name, group) => p.signDigest(digest, signers.includes(name) ? group.slice(0, 2) : []);
  return { epoch: 1, validUntil, signaturesA: by('a', groups[0]), signaturesB: by('b', groups[1]) };
}
async function lock(from, to, recipient, amount, secret) {
  const hub = from.hub.connect(from.user);
  const time = await from.now();
  await done(from.token.connect(from.user).approve(hubAddress, amount));
  await done(hub.lockForBridge(to.chainId, p.evmParty(recipient), amount, amount, p.hashlockOf(secret), time + HOUR, time + 2 * HOUR));
  const [event] = await hub.queryFilter(hub.filters.TransferLocked(), -1);
  const id = event.args.transferId;
  const transfer = (await from.hub.getDeposit(id))[2].toObject();
  if (p.transferId(transfer) !== id) throw new Error('The deposit is not the transfer');
  return { from, to, id, transfer, secret, receipt: await evmReceipt(from.hub, 'TransferLocked', id) };
}
const register = async ({ to, id, transfer, receipt }, signedFor = to) => to.hub.connect(to.relayer).registerTransfer.staticCall(transfer, receipt, await certificate(signedFor, 'LOCK_FINALIZED', id, p.receiptHash(receipt), 'a'));
async function finish(t) {
  const { from, to, id, transfer, secret, receipt } = t;
  const [source, destination] = [from.hub.connect(from.relayer), to.hub.connect(to.relayer)];
  await done(destination.registerTransfer(transfer, receipt, await certificate(to, 'LOCK_FINALIZED', id, p.receiptHash(receipt), 'a')));
  const registry = await evmReceipt(to.hub, 'TransferRegistered', id);
  await done(source.markProcessing(id, registry, await certificate(from, 'REGISTRY_FINALIZED', id, p.receiptHash(registry), 'a')));
  await done(source.burnTransfer(id, secret, await certificate(from, 'AUTHORIZE_BURN', id, p.receiptHash(registry), 'b')));
  const burn = evidenceOf(await evmReceipt(from.hub, 'TransferBurned', id));
  await done(destination.mintFromBurn(transfer, burn, await certificate(to, 'BURN_FINALIZED', id, p.evidenceHash(burn.receipt, burn.supplyAfterBurn), 'ab')));
}
const credit = async (chain) => (await chain.hub.getChain(chain === one ? two.chainId : one.chainId)).supply;
const newSecret = () => hexlify(randomBytes(32));

const bob = Wallet.createRandom().address;
{
  const there = await lock(one, two, bob, 300n * UNIT, newSecret());
  const back = await lock(two, one, bob, 100n * UNIT, newSecret());
  check('transfers with the same number in both directions are different transfers', there.transfer.nonce === back.transfer.nonce && there.id !== back.id);
  check('a certificate for one hub is worth nothing on the other', await refusal(two.hub, () => register(there, one)) === 'InvalidSignature');
  check('a transfer cannot be registered on the chain it comes from', await refusal(one.hub, () => register({ ...there, to: one })) !== null);
  await finish(there);
  check('the first chain to the second', await two.token.balanceOf(bob) === 300n * UNIT);
  await finish(back);
  check('the second chain to the first', await one.token.balanceOf(bob) === 100n * UNIT);
  check('the credit moved from one end to the other', await credit(one) === CREDIT + 200n * UNIT && await credit(two) === CREDIT - 200n * UNIT);
}
{
  await done(two.hub.lowerSupply(one.chainId, 200n * UNIT));
  check('governance lowers a credit at once', await credit(two) === 100n * UNIT);
  const before = await one.token.balanceOf(await one.user.getAddress());
  const t = await lock(one, two, bob, 150n * UNIT, newSecret());
  check('more than the credit is refused before the burn', await refusal(two.hub, () => register(t)) === 'SupplyExceeded');
  await one.wait(HOUR);
  await done(one.hub.connect(one.relayer).refundDeposit(t.id));
  check('and the sender gets it back', await one.token.balanceOf(await one.user.getAddress()) === before);
  const more = { ...limits, addedSupply: 50n * UNIT };
  await done(two.hub.proposeLimits(one.chainId, more));
  await Promise.all(chains.map((chain) => chain.wait(TWO_DAYS)));
  await done(two.hub.activateLimits(one.chainId, more));
  await finish(await lock(one, two, bob, 150n * UNIT, newSecret()));
  check('after two days it can be raised, and the transfer succeeds', await two.token.balanceOf(bob) === 450n * UNIT && await credit(two) === 0n);
}
check('no XFN appeared or disappeared', await one.token.totalSupply() + await two.token.totalSupply() === 2n * GENESIS && await one.hub.totalLocked() === 0n && await two.hub.totalLocked() === 0n);

console.log(failures ? `\n${failures} checks failed` : '\nall checks passed');
process.exit(failures ? 1 : 0);
