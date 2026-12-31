// An EVM chain of a live test: an anvil node, with the contracts as Foundry built them.
import fs from 'node:fs';
import path from 'node:path';
import { ContractFactory, HDNodeWallet, JsonRpcProvider, NonceManager } from '../../protocol/node_modules/ethers/lib.esm/index.js';

const artifact = (file, name = file) => JSON.parse(fs.readFileSync(path.resolve(import.meta.dirname, `../out/${file}.sol/${name}.json`), 'utf8'));
/**
 * Sends with a quarter more gas than the node estimates, as a relayer has to. What a transaction costs can depend on
 * the block it lands in: the hub's burn and mint write the time of the block next to what is left of a chain's daily
 * limit, and that write is free when the time has not changed since the last one. An estimate made in that same
 * second is then some 2,800 gas short for a block one second later, and the transaction runs out of gas.
 */
function withRoom(signer) {
  const estimate = signer.estimateGas.bind(signer);
  signer.estimateGas = async (transaction) => (await estimate(transaction)) * 5n / 4n;
  return signer;
}

export class Evm {
  constructor(port, chainId) {
    this.chainId = chainId;
    this.provider = new JsonRpcProvider(`http://127.0.0.1:${port}`, Number(chainId), { staticNetwork: true, cacheTimeout: -1 });
    this.provider.pollingInterval = 50;
    // The development accounts every anvil node starts with.
    const phrase = 'test test test test test test test test test test test junk';
    const account = (i) => new NonceManager(withRoom(HDNodeWallet.fromPhrase(phrase, undefined, `m/44'/60'/0'/0/${i}`).connect(this.provider)));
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
export const done = async (sent) => (await sent).wait();

/** The receipt of an event as the protocol defines it for an EVM chain, read from the chain by its transfer ID. */
export async function evmReceipt(contract, event, id) {
  const [log] = await contract.queryFilter(contract.filters[event](id));
  return { transactionReference: log.transactionHash, index: log.index, blockNumber: log.blockNumber, blockHash: log.blockHash, args: log.args };
}
export const evidenceOf = (r) => ({ receipt: r, supplyAfterBurn: r.args.supplyAfterBurn });
