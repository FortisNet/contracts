#!/usr/bin/env node
// Hands the issuer of XFN to its signers and disables its own key. See "Handing over the issuer" in ../README.md.
//
//   node deploy/handover.mjs <testnet|mainnet> --signers r...,r...,r... --quorum 2 [--broadcast]
//   node deploy/handover.mjs <testnet|mainnet> --validators-a r...,r...,r... --quorum-a 2 \
//                                              --validators-b r...,r...,r... --quorum-b 2 [--broadcast]
//   node deploy/handover.mjs <testnet|mainnet> --submit <file> [<file> ...]
//
// --signers makes a plain multisig. --validators-a and -b make the bridge's two validator groups the signers, with
// a quorum that always includes the quorum of each group.
//
// It takes three runs, because the key is given up only once the signers have shown that they can sign:
//   1. With --broadcast it sets the signers and prints a transaction that does nothing, the proof.
//   2. Each signer signs the proof for multisigning and saves the signed transaction, as hex, in a file.
//      --submit puts them together and sends them. It needs no key.
//   3. With --broadcast again it finds the proof on the ledger, asks once more, and disables the issuer's key.
//
// From then on only the signers together can act for the issuer. They can also turn its key on again, so delete
// the issuer's seed from deploy/.env afterwards: it must not exist anywhere.
import fs from 'node:fs';
import { parseArgs } from 'node:util';
import { convertStringToHex, decode, hashes, isValidClassicAddress, multisign } from 'xrpl';
import { disableMasterKey, multisig, signerList } from '../src/xfn.mjs';
import {
  RECORDS, ask, confirm, connect, networkOf, readRecords, record, refuse, report, run, soundness, state, submit, submitBlob, usage,
} from './ledger.mjs';
import { needWallets } from './wallet.mjs';

const PROOF = convertStringToHex('fortisnet.io/handover-proof-v1').toUpperCase();
/** Drops for each signature and for the transaction itself. Ten times the ledger's usual fee. */
const FEE_EACH = 100;

export function readOptions(argv) {
  const { values, positionals } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      signers: { type: 'string' }, quorum: { type: 'string' },
      'validators-a': { type: 'string' }, 'validators-b': { type: 'string' }, 'quorum-a': { type: 'string' }, 'quorum-b': { type: 'string' },
      submit: { type: 'boolean', default: false }, records: { type: 'string', default: RECORDS }, env: { type: 'string' },
      broadcast: { type: 'boolean', default: false }, help: { type: 'boolean', default: false },
    },
  });
  if (values.help) return { help: true };
  const [networkName, ...files] = positionals;
  const network = networkOf(networkName);
  if (values.submit) {
    if (!files.length) refuse('--submit needs the files with the signed proof');
    return { ...values, networkName, network, files };
  }
  if (files.length) refuse('Usage: handover.mjs <testnet|mainnet> --signers <addresses> --quorum <n> [--broadcast]');
  const list = (name) => (values[name] ?? '').split(',').map((v) => v.trim()).filter(Boolean);
  const plain = values.signers !== undefined;
  if (plain === (values['validators-a'] !== undefined)) refuse('Give either --signers with --quorum, or both validator groups');
  const signers = plain ? { signers: list('signers'), quorum: Number(values.quorum) }
    : { groupA: list('validators-a'), quorumA: Number(values['quorum-a']), groupB: list('validators-b'), quorumB: Number(values['quorum-b']) };
  for (const address of plain ? signers.signers : [...signers.groupA, ...signers.groupB]) {
    if (!isValidClassicAddress(address)) refuse(`${address} is not an XRP Ledger address`);
  }
  return { ...values, networkName, network, signers, build: (issuer) => (plain ? multisig(issuer, signers) : signerList(issuer, signers)) };
}

const entries = (list) => JSON.stringify([list?.SignerQuorum, (list?.SignerEntries ?? []).map(({ SignerEntry: e }) => [e.Account, e.SignerWeight]).sort()]);

/** A transaction the signers sent together after their list was last changed, or undefined. */
async function proofOf(client, issuer) {
  const { account_objects: [list] } = await ask(client, { command: 'account_objects', account: issuer, type: 'signer_list' });
  const { transactions } = (await client.request({ command: 'account_tx', account: issuer, ledger_index_min: list.PreviousTxnLgrSeq, limit: 200 })).result;
  return transactions.find(({ tx_json: tx, meta, ledger_index: ledger }) => tx.Account === issuer && tx.Signers?.length
    && tx.SigningPubKey === '' && meta.TransactionResult === 'tesSUCCESS' && ledger > list.PreviousTxnLgrSeq);
}

async function sendProof(options, client) {
  const blobs = options.files.map((file) => fs.readFileSync(file, 'utf8').trim());
  const transactions = blobs.map((blob) => { try { return decode(blob); } catch { return refuse('A file does not hold a signed transaction in hex'); } });
  const issuer = readRecords(options.records)[options.networkName]?.issuer ?? refuse(`XFN is not recorded on ${options.networkName}`);
  if (transactions.some((tx) => tx.Account !== issuer || tx.TransactionType !== 'AccountSet' || tx.SetFlag !== undefined || tx.ClearFlag !== undefined
    || tx.Memos?.[0]?.Memo.MemoType !== PROOF || Object.keys(tx).some((name) => !['Account', 'TransactionType', 'Memos', 'Fee', 'Sequence', 'SigningPubKey', 'Signers', 'Flags'].includes(name)))) {
    refuse('A file holds something other than the proof. Nothing was sent');
  }
  const signed = blobs.length === 1 ? blobs[0] : multisign(blobs);
  const result = await submitBlob(client, options.network, signed, hashes.hashSignedTx(signed));
  record(options.records, options.networkName, { transactions: { handoverProof: result.hash } });
  return console.log(`The signers' proof is on the ledger: ${result.hash}\nNow run the handover with --broadcast again.`);
}

async function handover(options, client) {
  const { network, networkName } = options;
  if (options.submit) return sendProof(options, client);
  const recorded = readRecords(options.records)[networkName] ?? refuse(`XFN is not recorded on ${networkName}. Deploy it first`);
  const { issuer } = recorded;
  const wanted = options.build(issuer);
  const before = await state(client, issuer) ?? refuse('The issuer account does not exist on this ledger');
  const count = wanted.SignerEntries.length;

  console.log('Plan');
  for (const [name, value] of [
    ['network', networkName], ['issuer', issuer],
    ['signers', wanted.SignerEntries.map(({ SignerEntry: e }) => e.Account).join(', ')],
    ['signatures', `${wanted.SignerQuorum} of ${count}${options.signers.groupA ? ', so that both groups\' quorums are always met' : ''}`],
    ['last step', 'disable the issuer\'s own key'],
  ]) console.log(`  ${name.padEnd(12)} ${value}`);
  if (!before.masterKey) {
    if (entries(before.info.signer_lists[0]) !== entries(wanted)) refuse('The issuer\'s key is disabled already, with other signers than these');
    report(soundness(before));
    return console.log('\nThe issuer is handed over already.');
  }
  if (!options.broadcast) return console.log('\nNothing was sent. Add --broadcast to go on.');

  const wallet = needWallets(options.env, ['issuer']).issuer;
  if (wallet.classicAddress !== issuer) refuse('The issuer of the .env file is not the recorded issuer');
  report(soundness(before));
  const send = async (name, transaction) => {
    const result = await submit(client, network, transaction, wallet);
    console.log(`  sent ${name.padEnd(10)} ${result.hash}`);
    record(options.records, networkName, { transactions: { [name]: result.hash } });
  };
  if (entries(before.info.signer_lists?.[0]) !== entries(wanted)) {
    await confirm(networkName, 'This makes these accounts signers for the issuer of XFN.', 'signers');
    await send('signerList', wanted);
  }
  if (!await proofOf(client, issuer)) {
    const { account_data: { Sequence } } = await ask(client, { command: 'account_info', account: issuer });
    const proof = {
      TransactionType: 'AccountSet', Account: issuer, Sequence, Fee: String(FEE_EACH * (count + 1)), SigningPubKey: '',
      Memos: [{ Memo: { MemoType: PROOF } }],
    };
    return console.log(`\nThe signers are set. Before the key is given up they show that they can sign. Each of at least
${wanted.SignerQuorum} signers signs this transaction for multisigning and saves the result, as hex, in a file:

${JSON.stringify(proof)}

Then: node deploy/handover.mjs ${networkName} --submit <file> <file> ...
and run this command again.`);
  }
  await confirm(networkName, 'The signers have shown they can sign. Next, the issuer\'s own key is disabled.', 'handover');
  await send('disableMasterKey', disableMasterKey(issuer));

  console.log('\nReading it back from the ledger');
  const after = await state(client, issuer);
  report([...soundness(after), ['the issuer\'s own key is disabled', !after.masterKey],
    ['the signers are the intended ones', entries(after.info.signer_lists[0]) === entries(wanted)]]);
  record(options.records, networkName, { signers: options.signers, signerQuorum: wanted.SignerQuorum });
  return console.log(`\nDone. Only the signers together can act for the issuer now.
Delete XFN_ISSUER_SEED from deploy/.env and from every backup, and commit deploy/deployments.json.`);
}

export async function main(argv) {
  const options = readOptions(argv);
  if (options.help) return console.log(usage(import.meta.filename));
  const client = await connect(options.networkName);
  try { return await handover(options, client); } finally { await client.disconnect(); }
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) run(main);
