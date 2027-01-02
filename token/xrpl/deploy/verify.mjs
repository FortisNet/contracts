#!/usr/bin/env node
// Checks XFN on the XRP Ledger against deploy/deployments.json. Needs no key and sends nothing.
//
//   node deploy/verify.mjs <testnet|mainnet> [--supply <whole XFN>] [--no-website]
//
// It reads the issuer from a validated ledger and checks that its settings are the intended ones, that it owns
// nothing it should not, that no more XFN exists than the cap, and who can sign for it. On the main network it also
// checks that the website serves the domain file that names this issuer. --supply makes it check the exact supply,
// which is the genesis supply until a bridge mints.
//
// XRPL_URL names another server to ask. Ask more than one: a server you do not run could answer anything.
import fs from 'node:fs';
import { parseArgs } from 'node:util';
import { RECORDS, UNIT, connect, holding, networkOf, readRecords, refuse, report, run, soundness, state, usage, whole } from './ledger.mjs';
import { checkLive } from './metadata.mjs';

const entries = (signers) => JSON.stringify([...signers].sort());

export async function main(argv) {
  const { values, positionals: [networkName, ...rest] } = parseArgs({
    args: argv, allowPositionals: true, strict: true,
    options: {
      supply: { type: 'string' }, 'no-website': { type: 'boolean', default: false }, records: { type: 'string', default: RECORDS },
      help: { type: 'boolean', default: false },
    },
  });
  if (values.help) return console.log(usage(import.meta.filename));
  networkOf(networkName);
  if (rest.length || (values.supply !== undefined && !/^\d+$/.test(values.supply))) refuse('Usage: verify.mjs <testnet|mainnet> [--supply <whole XFN>] [--no-website]');
  const recorded = readRecords(values.records)[networkName] ?? refuse(`XFN is not recorded on ${networkName}`);
  const client = await connect(networkName);
  let s;
  let deployer;
  try {
    s = await state(client, recorded.issuer) ?? refuse('The issuer account does not exist on this ledger');
    deployer = await holding(client, recorded.issuer, recorded.deployer);
  } finally { await client.disconnect(); }

  const wantedSigners = recorded.signers ? (recorded.signers.signers ?? [...recorded.signers.groupA, ...recorded.signers.groupB]) : [];
  const checks = [
    ...soundness(s),
    recorded.signers
      ? ['the issuer is handed over: its own key is disabled and the signers are the recorded ones',
        !s.masterKey && entries(s.signers) === entries(wantedSigners) && s.quorum === recorded.signerQuorum, `${s.quorum} of ${s.signers.join(', ')}`]
      : ['the issuer is not handed over yet and has no signers', s.masterKey && s.signers.length === 0, `${s.quorum} of ${s.signers.join(', ')}`],
  ];
  if (values.supply !== undefined) checks.push([`the supply is exactly ${whole(BigInt(values.supply) * UNIT)} XFN`, s.supply === BigInt(values.supply) * UNIT, String(s.supply)]);
  console.log(`XFN on ${networkName}, in validated ledger ${s.ledger}
  issuer     ${recorded.issuer}
  supply     ${s.supply / UNIT}.${String(s.supply % UNIT).padStart(6, '0')} XFN
  deployer   ${recorded.deployer} holds ${deployer ? `${deployer.units / UNIT}.${String(deployer.units % UNIT).padStart(6, '0')}` : 'no'} XFN
  control    ${s.masterKey ? 'ONE KEY: whoever has the issuer\'s key can create XFN' : `${s.quorum} of ${s.signers.length} signers`}\n`);
  if (networkName === 'mainnet' && !values['no-website']) {
    let served = true;
    let detail = '';
    try { await checkLive(recorded.issuer); } catch (error) { served = false; detail = error.message; }
    checks.push(['the website serves the domain file that names this issuer', served, detail]);
  }
  report(checks);
  return console.log('\nAll checks passed.');
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === import.meta.filename) run(main);
