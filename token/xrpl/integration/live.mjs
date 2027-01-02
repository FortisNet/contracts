// Issues XFN on a private XRP Ledger with the deploy scripts, trades it, moves it both ways, and hands the issuer
// to ten validators. The server is the one the main network runs, with the main network's amendments, and closes
// a ledger whenever this test asks it to.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { Client, Wallet, hashes, multisign, xrpToDrops } from 'xrpl';
import { hexlify, randomBytes } from '../../protocol/node_modules/ethers/lib.esm/index.js';
import * as p from '../../protocol/protocol.mjs';
import { main as deploy } from '../deploy/deploy.mjs';
import { main as handover } from '../deploy/handover.mjs';
import { NETWORKS, holding, submit, submitBlob } from '../deploy/ledger.mjs';
import { main as verify } from '../deploy/verify.mjs';
import { makeWallets, readWallets } from '../deploy/wallet.mjs';
import * as x from '../src/xfn.mjs';

const work = process.env.WORK;
if (!work) throw new Error('Run this through run.sh.');
const network = NETWORKS.local;
const XFN = 1_000_000n;
let failures = 0;
const check = (label, ok, detail = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${ok || detail === '' ? '' : `  [${detail}]`}`);
};
const outcome = async (action) => { try { await action; return 'done'; } catch (error) { return error.message; } };

const client = new Client(network.url);
client.apiVersion = 2;
for (let i = 0; ; i++) {
  try { await client.connect(); break; } catch (error) { if (i > 60) throw error; await new Promise((r) => { setTimeout(r, 1000); }); }
}
const send = (transaction, wallet) => submit(client, network, transaction, wallet);

// The account that holds all XRP of a new ledger. Its secret is public and works nowhere else.
const root = Wallet.fromSeed('snoPBrXtMeMyMHUVTgbuqAfg1SUTb', { algorithm: 'secp256k1' });
await client.request({ command: 'ledger_accept' });
const [alice, bob, exchange, stranger, relayer] = Array.from({ length: 5 }, () => Wallet.generate());
const fund = (address, xrp) => send({ TransactionType: 'Payment', Account: root.classicAddress, Destination: address, Amount: xrpToDrops(xrp) }, root);
for (const w of [alice, bob, exchange, stranger, relayer]) await fund(w.classicAddress, 1000);

// ---------------------------------------------------------------- issuing
const env = path.join(work, '.env');
const records = path.join(work, 'deployments.json');
/** Runs a deploy script as its command line would, and returns what it printed. */
const run = async (script, ...args) => {
  const lines = [];
  const [print, fail] = [console.log, console.error];
  console.log = (...text) => lines.push(text.join(' '));
  try { await script(['local', ...args, '--records', records]); } catch (error) { lines.push(`ERROR ${error.message}`); } finally { console.log = print; console.error = fail; }
  return lines.join('\n');
};
const issue = (...args) => run(deploy, '--env', env, ...args);

// An issuer that has done anything before is refused.
const usedEnv = path.join(work, 'used.env');
const used = makeWallets(usedEnv);
await fund(used.issuer, 50); await fund(used.deployer, 50);
await send({ TransactionType: 'AccountSet', Account: used.issuer }, readWallets(usedEnv).issuer);
const refused = await run(deploy, '--env', usedEnv, '--broadcast', '--records', path.join(work, 'used.json'));
check('an issuer account that was used before is refused', refused.includes('has been used before'), refused);

const { issuer, deployer } = makeWallets(env);
const keys = readWallets(env);
check('the secrets are in a private file', (fs.statSync(env).mode & 0o777) === 0o600);
check('a plan sends nothing', (await issue()).includes('Nothing was sent') && !fs.existsSync(records));
const unfunded = await issue('--broadcast');
check('asks for both accounts to be funded', unfunded.includes(`to the issuer, ${issuer}`) && unfunded.includes(`to the deployer, ${deployer}`), unfunded);
await fund(issuer, 50); await fund(deployer, 1000);
const issued = await issue('--broadcast');
check('issues XFN and passes its checks', issued.includes('Done.'), issued);
if (!issued.includes('Done.')) process.exit(1);
const recorded = () => JSON.parse(fs.readFileSync(records, 'utf8')).local;
check('every transaction is recorded', ['domain', 'trading', 'escrow', 'noFreeze', 'trustLine', 'genesis'].every((name) => /^[0-9A-F]{64}$/.test(recorded().transactions[name])));
const again = await issue('--broadcast');
check('running it again sends nothing and passes', again.includes('Done.') && !again.includes('sent '), again);
const checked = (...args) => run(verify, ...args);
check('the keyless check passes, with the exact supply', (await checked('--supply', '10000000')).includes('All checks passed'), await checked());
check('and sees a wrong supply', (await checked('--supply', '10000001')).includes('FAIL the supply is exactly'));

const remote = { chainId: 1, chainType: p.EVM, bridge: p.evmParty(`0x${'b1'.repeat(20)}`), token: p.evmParty(`0x${'70'.repeat(20)}`) };
const remoteUser = p.evmParty(`0x${'aa'.repeat(20)}`);
const r = x.route({ chainId: network.chainId, issuer, since: recorded().since, remote });
const supply = async () => (await x.supply(client, r)).units;
const balance = async (w) => (await holding(client, issuer, w.classicAddress))?.units ?? 0n;
check('the genesis supply is 10,000,000 XFN', (await supply()) === 10_000_000n * XFN);

// What the issuer gave up for good.
const asIssuer = (transaction) => outcome(send({ Account: issuer, ...transaction }, keys.issuer));
for (const w of [alice, bob, exchange]) await send(x.trustLine(w.classicAddress, issuer, w === bob ? 3_000_000_000n * XFN : 1_000_000n * XFN), w);
const pay = (from, to, units) => send({ TransactionType: 'Payment', Account: from.classicAddress, Destination: to.classicAddress, Amount: x.xfn(issuer, units) }, from);
await pay(keys.deployer, alice, 1_000n * XFN);
check('XFN moves without a fee', (await balance(alice)) === 1_000n * XFN);
check('the issuer cannot freeze a holder', /tecNO_PERMISSION/.test(await asIssuer({
  TransactionType: 'TrustSet', LimitAmount: { currency: 'XFN', issuer: alice.classicAddress, value: '0' }, Flags: 0x00100000 })));
check('the issuer cannot turn on taking XFN back', /tecNO_PERMISSION/.test(await asIssuer({ TransactionType: 'AccountSet', SetFlag: 16 })));
await asIssuer({ TransactionType: 'AccountSet', ClearFlag: 6 });
check('and cannot take the promise back', (await client.request({ command: 'account_info', account: issuer, ledger_index: 'validated' })).result.account_flags.noFreeze);
await pay(alice, bob, 1n);
check('holders send XFN to each other, to the last decimal', (await balance(bob)) === 1n && (await balance(alice)) === 1_000n * XFN - 1n);
await pay(bob, alice, 1n);

// The keyless check notices anything else the issuer owns.
await asIssuer({ TransactionType: 'DepositPreauth', Authorize: stranger.classicAddress });
check('the check sees that the issuer owns something it should not', (await checked()).includes('FAIL the issuer owns nothing but'));
await asIssuer({ TransactionType: 'DepositPreauth', Unauthorize: stranger.classicAddress });
check('and passes again once it is gone', (await checked()).includes('All checks passed'));

// ---------------------------------------------------------------- trading
const pool = await outcome(send({
  TransactionType: 'AMMCreate', Account: deployer, Amount: xrpToDrops(100), Amount2: x.xfn(issuer, 1_000n * XFN), TradingFee: 300,
}, keys.deployer));
check('XFN and XRP make a liquidity pool', pool === 'done', pool);
const bought = await outcome(send({
  TransactionType: 'Payment', Account: stranger.classicAddress, Destination: exchange.classicAddress,
  Amount: x.xfn(issuer, 10n * XFN), SendMax: xrpToDrops(5),
}, stranger));
check('XRP buys XFN from the pool', bought === 'done' && (await balance(exchange)) === 10n * XFN, bought);
check('trading creates no XFN', (await supply()) === 10_000_000n * XFN);
await pay(exchange, keys.deployer, 10n * XFN);

// ---------------------------------------------------------------- leaving the ledger
const ledgerTime = async () => (await client.request({ command: 'ledger', ledger_index: 'validated' })).result.ledger.close_time + 946_684_800;
const secret = hexlify(randomBytes(32));
async function lock(seconds, amount) {
  const { account_data: { Sequence: sequence } } = (await client.request({ command: 'account_info', account: alice.classicAddress })).result;
  const now = await ledgerTime();
  const built = x.lock(r, {
    sender: alice.classicAddress, sequence, recipient: remoteUser, amount, hashlock: p.hashlockOf(secret),
    refundAfter: now + seconds, burnBefore: now + 2 * seconds,
  });
  const entry = await send(built.transaction, alice);
  const locked = x.verifyLock(r, entry);
  assert.equal(locked.id, built.id);
  return locked;
}
const locked = await lock(600, 100n * XFN + 1n);
check('a transfer is locked in the ledger\'s own escrow', (await balance(alice)) === 900n * XFN - 1n && (await supply()) === 10_000_000n * XFN);
const finish = (preimage) => x.burn({ account: relayer.classicAddress, sender: alice.classicAddress, sequence: locked.sequence, preimage });
check('a wrong secret burns nothing', (await outcome(send(finish(hexlify(randomBytes(32))), relayer))).includes('tecCRYPTOCONDITION_ERROR'));
check('it cannot be refunded early', (await outcome(send(x.refund({ account: relayer.classicAddress, sender: alice.classicAddress, sequence: locked.sequence }), relayer))).includes('tecNO_PERMISSION'));
const burned = await send(finish(secret), relayer);
const evidence = x.verifyBurn(r, burned, locked, (await x.supply(client, r, burned.ledger_index)).balances);
check('finishing the escrow burns it', (await supply()) === 9_999_900n * XFN - 1n && evidence.supplyAfterBurn === 9_999_900n * XFN - 1n);
check('the burn is not proven by another ledger\'s balances', (await outcome((async () => x.verifyBurn(r, burned, locked, (await x.supply(client, r, burned.ledger_index - 1)).balances))())).includes('not the issuer\'s in the ledger of the burn'));

const short = await lock(2, 50n * XFN);
for (let i = 0; i < 40 && (await ledgerTime()) <= Number(short.transfer.burnBefore); i++) {
  await new Promise((resolve) => { setTimeout(resolve, 1000); });
  await client.request({ command: 'ledger_accept' });
}
check('after the deadline it can no longer be burned', (await outcome(send(
  x.burn({ account: relayer.classicAddress, sender: alice.classicAddress, sequence: short.sequence, preimage: secret }), relayer))).includes('tecNO_PERMISSION'));
const refunded = await send(x.refund({ account: relayer.classicAddress, sender: alice.classicAddress, sequence: short.sequence }), relayer);
x.verifyRefund(r, refunded, short);
check('and goes back to the sender in full', (await balance(alice)) === 900n * XFN - 1n);

// ---------------------------------------------------------------- arriving on the ledger, signed by the one key
const now = await ledgerTime();
const incoming = (recipient, nonce, amount = 100n * XFN) => ({
  sourceChainId: 1n, sourceBridge: remote.bridge, sourceToken: remote.token, destinationChainId: r.chainId, destinationBridge: r.party,
  destinationToken: r.party, nonce: BigInt(nonce), depositor: remoteUser, recipient, amount,
  minimumRecipientAmount: amount, hashlock: p.hashlockOf(secret), refundAfter: BigInt(now + 600), burnBefore: BigInt(now + 1200),
});
const to = (w, tag) => x.partyOf(w.classicAddress, tag);
await send({ TransactionType: 'AccountSet', Account: exchange.classicAddress, SetFlag: 1 }, exchange);
const reason = (recipient, amount) => x.undeliverable(client, r, incoming(recipient, 0, amount));
check('sees a recipient without a trust line', (await reason(to(stranger))) === 'the account has no trust line for XFN');
check('sees a trust line without room', (await reason(to(alice), 1_000_000n * XFN)) === 'the account\'s trust line has no room');
check('sees a missing destination tag', (await reason(to(exchange))) === 'the account requires a destination tag');
check('sees an account that does not exist', (await reason(to(Wallet.generate()))) === 'the account does not exist');
check('accepts recipients who can be paid', (await reason(to(bob))) === null && (await reason(to(exchange, 7))) === null);
const room = 2_000_000_000n * XFN - (await supply());
check('keeps the cap of 2,000,000,000 XFN', (await reason(to(bob), room)) === null && (await reason(to(bob), room + 1n)) === 'the supply cap leaves no room');

const burnReceipt = { transactionReference: hexlify(randomBytes(32)), index: 3, blockNumber: 9, blockHash: hexlify(randomBytes(32)) };
const first = incoming(to(exchange, 7), 1);
check('a new transfer was not registered before', !(await x.wasRegistered(client, r, p.transferId(first))));
const { ticket: firstTicket } = x.verifyRegistration(r, await send(x.register(r, first), keys.issuer), first);
check('it is registered with a ticket, which mints nothing', (await supply()) === 9_999_900n * XFN - 1n && (await x.wasRegistered(client, r, p.transferId(first))));
const firstMint = { transfer: first, ticket: firstTicket, supplyAfterBurn: 5n, burnReceipt };
x.verifyMint(r, x.mint(r, firstMint), firstMint);
const minted = await send(x.mint(r, firstMint), keys.issuer);
check('it is minted, with its destination tag', (await balance(exchange)) === 100n * XFN && minted.tx_json.DestinationTag === 7
  && (await supply()) === 10_000_000n * XFN - 1n);
check('the keyless check passes while a ticket waits and after it is used', (await checked()).includes('All checks passed'));

// ---------------------------------------------------------------- handing the issuer to the validators
const [groupA, groupB] = [0, 1].map(() => Array.from({ length: 5 }, () => Wallet.generate()));
const list = (group) => group.map((w) => w.classicAddress).join(',');
const hand = (...args) => run(handover, '--env', env, '--validators-a', list(groupA), '--quorum-a', '3', '--validators-b', list(groupB), '--quorum-b', '3', ...args);
check('a handover plan sends nothing', (await hand()).includes('Nothing was sent'));
const asked = await hand('--broadcast');
const proof = JSON.parse(/^\{.*\}$/m.exec(asked)?.[0] ?? 'null');
check('the signers are set, and asked to show they can sign', Boolean(proof) && asked.includes('8 signers'), asked);
check('the key is not given up before they have', (await hand('--broadcast')).includes('show that they can sign'));
const signedBy = (signers, name) => signers.map((w, i) => {
  const file = path.join(work, `${name}-${i}.hex`);
  fs.writeFileSync(file, w.sign(proof, true).tx_blob);
  return file;
});
const seven = await run(handover, '--submit', ...signedBy([...groupA, ...groupB.slice(0, 2)], 'few'));
check('all of group A and too few of B cannot sign the proof', /tefBAD_QUORUM|Not accepted/.test(seven), seven);
const quorum = [...groupA.slice(0, 4), ...groupB.slice(0, 4)]; // 8 of 10
const other = path.join(work, 'other.hex');
fs.writeFileSync(other, groupA[0].sign({ ...proof, SetFlag: 7 }, true).tx_blob);
check('only the proof can be submitted this way', (await run(handover, '--submit', other)).includes('something other than the proof'));
const proven = await run(handover, '--submit', ...signedBy(quorum, 'quorum'));
check('a quorum of both groups signs the proof', proven.includes('is on the ledger'), proven);
const handed = await hand('--broadcast');
check('then the issuer\'s own key is disabled', handed.includes('Done.'), handed);
check('the issuer\'s old key no longer works', /tefMASTER_DISABLED/.test(await asIssuer({ TransactionType: 'AccountSet' })));
check('the handover is recorded and the keyless check passes', recorded().signerQuorum === 8 && (await checked()).includes('All checks passed'), await checked());
check('running the handover again changes nothing', (await hand('--broadcast')).includes('handed over already'));

/** Signs as the validators do, each on its own, and sends the result. */
async function together(transaction, signers) {
  const filled = await client.autofill(transaction, signers.length);
  const signed = multisign(signers.map((w) => w.sign(filled, true).tx_blob));
  return submitBlob(client, network, signed, hashes.hashSignedTx(signed));
}
const second = incoming(to(bob), 2);
const few = await outcome(together(x.register(r, second), [...groupA, ...groupB.slice(0, 2)]));
check('all of group A and too few of B cannot act', /tefBAD_QUORUM|Not accepted/.test(few), few);
const { ticket } = x.verifyRegistration(r, await together(x.register(r, second), quorum), second);
const mint = { transfer: second, ticket, supplyAfterBurn: 5n, burnReceipt };
await together(x.mint(r, mint), quorum);
check('the validators register and mint', (await balance(bob)) === 100n * XFN);
const reused = await outcome(together(x.mint(r, mint), quorum));
check('the ledger refuses to use the ticket again', /tefNO_TICKET|Not accepted/.test(reused) && (await balance(bob)) === 100n * XFN, reused);
const cancelled = incoming(to(bob), 3);
const { ticket: unused } = x.verifyRegistration(r, await together(x.register(r, cancelled), quorum), cancelled);
await together(x.cancelRegistration(r, unused), quorum);
await outcome(together(x.mint(r, { ...mint, transfer: cancelled, ticket: unused }), quorum));
check('a cancelled registration can never mint', (await balance(bob)) === 100n * XFN);
check('both registrations are found in the issuer\'s history', (await x.wasRegistered(client, r, p.transferId(second)))
  && (await x.wasRegistered(client, r, p.transferId(cancelled))) && !(await x.wasRegistered(client, r, p.transferId(incoming(to(bob), 4)))));

// Amounts near the cap are exact to the last decimal.
const large = incoming(to(bob), 5, 1_900_000_000n * XFN + 1n);
const { ticket: largeTicket } = x.verifyRegistration(r, await together(x.register(r, large), quorum), large);
await together(x.mint(r, { ...mint, transfer: large, ticket: largeTicket }), quorum);
check('1,900,000,000.000001 XFN arrives exactly', (await balance(bob)) === 1_900_000_100n * XFN + 1n && (await supply()) === 1_910_000_100n * XFN);

await client.disconnect();
console.log(failures ? `\n${failures} check(s) failed` : '\nall checks passed');
process.exit(failures ? 1 : 0);
