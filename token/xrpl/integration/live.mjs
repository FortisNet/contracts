// Issues XFN on a private XRP Ledger with ../deploy/deploy.mjs and moves it both ways, signing with ten validators.
// The server is the one the main network runs, and closes a ledger whenever this test asks it to.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { Client, Wallet, hashes, multisign, xrpToDrops } from 'xrpl';
import { hexlify, randomBytes } from '../../protocol/node_modules/ethers/lib.esm/index.js';
import * as p from '../../protocol/protocol.mjs';
import { NETWORKS, main as deploy, submit, submitBlob } from '../deploy/deploy.mjs';
import * as x from '../src/xfn.mjs';

const work = process.env.WORK;
if (!work) throw new Error('Run this through run.sh.');
const network = NETWORKS.local;
const XFN = 1_000_000n;
let failures = 0;
const check = (label, ok, detail = '') => {
  if (!ok) failures++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${label}${detail === '' ? '' : `  [${detail}]`}`);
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
const [admin, alice, bob, exchange, stranger, relayer] = Array.from({ length: 6 }, () => Wallet.generate());
const fund = (address, xrp) => send({ TransactionType: 'Payment', Account: root.classicAddress, Destination: address, Amount: xrpToDrops(xrp) }, root);
for (const w of [admin, alice, bob, exchange, stranger, relayer]) await fund(w.classicAddress, 1000);

// ---------------------------------------------------------------- issuing
const [groupA, groupB] = [0, 1].map(() => Array.from({ length: 5 }, () => Wallet.generate()));
const list = (group) => group.map((w) => w.classicAddress).join(',');
const keyFile = path.join(work, 'issuer.secret');
const records = path.join(work, 'deployments.json');
const run = async (...extra) => {
  const lines = [];
  const print = console.log;
  console.log = (...args) => lines.push(args.join(' '));
  try {
    await deploy(['local', '--admin', admin.classicAddress, '--validators-a', list(groupA), '--quorum-a', '3',
      '--validators-b', list(groupB), '--quorum-b', '3', '--key-file', keyFile, '--records', records, ...extra]);
  } catch (error) { lines.push(`ERROR ${error.stack}`); } finally { console.log = print; }
  return lines.join('\n');
};
check('a plan sends nothing and makes no key', (await run()).includes('Nothing was sent') && !fs.existsSync(keyFile));
const first = await run('--broadcast');
const issuer = /account (r\w+)/.exec(first)?.[1];
check('asks for the issuing account to be funded', Boolean(issuer), issuer ? '' : first);
check('the key file is private', (fs.statSync(keyFile).mode & 0o777) === 0o600);
const issuerKey = Wallet.fromSeed(fs.readFileSync(keyFile, 'utf8').trim());
await fund(issuer, 20);
const second = await run('--broadcast');
const issuanceId = /"MPTokenIssuanceID":"(\w+)"/.exec(second)?.[1];
check('asks the administrator to opt in', Boolean(issuanceId), issuanceId ? '' : second);
const optIn = (w) => send({ TransactionType: 'MPTokenAuthorize', Account: w.classicAddress, MPTokenIssuanceID: issuanceId }, w);
await optIn(admin);
const third = await run('--broadcast');
check('issues XFN and passes its checks', third.includes('Done.') && !fs.existsSync(keyFile), third.includes('Done.') ? '' : third);
if (!third.includes('Done.')) process.exit(1);
check('refuses to issue a second XFN', (await run('--broadcast')).includes('already issued'));

const remote = { chainId: 1, chainType: p.EVM, bridge: p.evmParty(`0x${'b1'.repeat(20)}`), token: p.evmParty(`0x${'70'.repeat(20)}`) };
const remoteUser = p.evmParty(`0x${'aa'.repeat(20)}`);
const r = x.route({ chainId: network.chainId, issuer, issuanceId, remote });
const supply = async () => BigInt((await client.request({ command: 'ledger_entry', mpt_issuance: issuanceId, ledger_index: 'validated' })).result.node.OutstandingAmount ?? 0);
const balance = async (w) => BigInt((await client.request({
  command: 'ledger_entry', mptoken: { mpt_issuance_id: issuanceId, account: w.classicAddress }, ledger_index: 'validated',
})).result.node.MPTAmount ?? 0);
check('the genesis supply is 10,000,000 XFN', (await supply()) === 10_000_000n * XFN);
check('the issuer\'s old key no longer works', /tefMASTER_DISABLED/.test(
  await outcome(send({ TransactionType: 'Payment', Account: issuer, Destination: admin.classicAddress, Amount: x.xfn(issuanceId, 1) }, issuerKey))));

/** Signs as the validators do, each on its own, and sends the result. */
async function together(transaction, signers) {
  const filled = await client.autofill(transaction, signers.length);
  const signed = multisign(signers.map((w) => w.sign(filled, true).tx_blob));
  return submitBlob(client, signed, hashes.hashSignedTx(signed));
}
const quorum = [...groupA.slice(0, 4), ...groupB.slice(0, 4)]; // 8 of 10
const ledgerTime = async () => (await client.request({ command: 'ledger', ledger_index: 'validated' })).result.ledger.close_time + 946_684_800;

// ---------------------------------------------------------------- leaving the ledger
for (const w of [alice, bob, exchange]) await optIn(w);
await send({ TransactionType: 'Payment', Account: admin.classicAddress, Destination: alice.classicAddress, Amount: x.xfn(issuanceId, 1_000n * XFN) }, admin);
check('XFN moves without a fee', (await balance(alice)) === 1_000n * XFN);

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
const locked = await lock(600, 100n * XFN);
check('a transfer is locked in the ledger\'s own escrow', (await balance(alice)) === 900n * XFN && (await supply()) === 10_000_000n * XFN);
const finish = (preimage) => x.burn({ account: relayer.classicAddress, sender: alice.classicAddress, sequence: locked.sequence, preimage });
check('a wrong secret burns nothing', (await outcome(send(finish(hexlify(randomBytes(32))), relayer))).includes('tecCRYPTOCONDITION_ERROR'));
check('it cannot be refunded early', (await outcome(send(x.refund({ account: relayer.classicAddress, sender: alice.classicAddress, sequence: locked.sequence }), relayer))).includes('tecNO_PERMISSION'));
const burned = await send(finish(secret), relayer);
const evidence = x.verifyBurn(r, burned, locked);
check('finishing the escrow burns it', (await supply()) === 9_999_900n * XFN && evidence.supplyAfterBurn === 9_999_900n * XFN);

const short = await lock(2, 50n * XFN);
for (let i = 0; i < 40 && (await ledgerTime()) <= Number(short.transfer.burnBefore); i++) {
  await new Promise((resolve) => { setTimeout(resolve, 1000); });
  await client.request({ command: 'ledger_accept' });
}
check('after the deadline it can no longer be burned', (await outcome(send(
  x.burn({ account: relayer.classicAddress, sender: alice.classicAddress, sequence: short.sequence, preimage: secret }), relayer))).includes('tecNO_PERMISSION'));
const refunded = await send(x.refund({ account: relayer.classicAddress, sender: alice.classicAddress, sequence: short.sequence }), relayer);
x.verifyRefund(r, refunded, short);
check('and goes back to the sender in full', (await balance(alice)) === 900n * XFN);

// ---------------------------------------------------------------- arriving on the ledger
const now = await ledgerTime();
const incoming = (recipient, nonce) => ({
  sourceChainId: 1n, sourceBridge: remote.bridge, sourceToken: remote.token, destinationChainId: r.chainId, destinationBridge: r.party,
  destinationToken: r.party, nonce: BigInt(nonce), depositor: remoteUser, recipient, amount: 100n * XFN,
  minimumRecipientAmount: 100n * XFN, hashlock: p.hashlockOf(secret), refundAfter: BigInt(now + 600), burnBefore: BigInt(now + 1200),
});
const to = (w, tag) => x.partyOf(w.classicAddress, tag);
await send({ TransactionType: 'AccountSet', Account: exchange.classicAddress, SetFlag: 1 }, exchange);
const reason = (recipient) => x.undeliverable(client, r, incoming(recipient, 0));
check('sees a recipient who has not opted in', (await reason(to(stranger))) === 'the account has not opted in to XFN');
check('sees a missing destination tag', (await reason(to(exchange))) === 'the account requires a destination tag');
check('sees an account that does not exist', (await reason(to(Wallet.generate()))) === 'the account does not exist');
check('accepts recipients who can be paid', (await reason(to(bob))) === null && (await reason(to(exchange, 7))) === null);

const transfer = incoming(to(exchange, 7), 1);
const id = p.transferId(transfer);
check('a new transfer was not registered before', !(await x.wasRegistered(client, r, id)));
const seven = await outcome(together(x.register(r, transfer), [...groupA, ...groupB.slice(0, 2)]));
check('all of group A and too few of B cannot act', /tefBAD_QUORUM/.test(seven), seven);
const registration = await together(x.register(r, transfer), quorum);
const { ticket } = x.verifyRegistration(r, registration, transfer);
check('it is registered with a ticket, which mints nothing', (await supply()) === 9_999_900n * XFN && (await x.wasRegistered(client, r, id)));
const mint = {
  transfer, ticket, supplyAfterBurn: 5n,
  burnReceipt: { transactionReference: hexlify(randomBytes(32)), index: 3, blockNumber: 9, blockHash: hexlify(randomBytes(32)) },
};
x.verifyMint(r, x.mint(r, mint), mint);
const minted = await together(x.mint(r, mint), quorum);
check('it is minted, with its destination tag', (await balance(exchange)) === 100n * XFN && minted.tx_json.DestinationTag === 7
  && (await supply()) === 10_000_000n * XFN);
const again = await outcome(together(x.mint(r, mint), quorum));
check('the ledger refuses to use the ticket again', /tefNO_TICKET/.test(again) && (await balance(exchange)) === 100n * XFN, again);

const cancelled = incoming(to(bob), 2);
const { ticket: unused } = x.verifyRegistration(r, await together(x.register(r, cancelled), quorum), cancelled);
await together(x.cancelRegistration(r, unused), quorum);
await outcome(together(x.mint(r, { ...mint, transfer: cancelled, ticket: unused }), quorum));
check('a cancelled registration can never mint', (await balance(bob)) === 0n);
const { MaximumAmount, OutstandingAmount } = (await client.request({ command: 'ledger_entry', mpt_issuance: issuanceId, ledger_index: 'validated' })).result.node;
const over = await outcome(together({ TransactionType: 'Payment', Account: issuer, Destination: bob.classicAddress,
  Amount: x.xfn(issuanceId, BigInt(MaximumAmount) - BigInt(OutstandingAmount) + 1n) }, quorum));
check('not even the validators can pass the cap', (await balance(bob)) === 0n, over);

await client.disconnect();
console.log(failures ? `\n${failures} check(s) failed` : '\nall checks passed');
process.exit(failures ? 1 : 0);
