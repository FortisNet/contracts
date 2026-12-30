// The two compiled programs in LiteSVM: the Solana runtime itself, with the real token program, inside this process.
// Its clock can be set, so the two-day delay is the real one. The other chain is simulated.
import path from 'node:path';
import { generateKeyPair, getAddressFromPublicKey, getBase64Encoder, getTransactionEncoder, lamports } from '@solana/kit';
import { Wallet, hexlify, randomBytes } from 'ethers';
import litesvm from 'litesvm';
import * as p from '../../protocol/protocol.mjs';
import * as x from '../src/xfn.mjs';

const { FailedTransactionMetadata, LiteSVM } = litesvm;
export const UNIT = 1_000_000n;
export const DAY = 86_400n;
export const REMOTE = 1n;
export const LOCAL = p.CHAIN_IDS.solana.testnet;
/** The most bytes of a transaction that a Solana validator accepts. LiteSVM itself does not check it. */
const PACKET = 1232;
export const remote = { bridge: p.evmParty('0x1111111111111111111111111111111111111111'), token: p.evmParty('0xd608fF4B43348891217Aa03AF054D85f8e1BC464') };
export const receipt = () => ({ transactionReference: hexlify(randomBytes(32)), index: 7, blockNumber: 21_000_000n, blockHash: hexlify(randomBytes(32)) });
export const wallets = (n) => Array.from({ length: n }, () => Wallet.createRandom());

export class Network {
  static async start() {
    const n = new Network();
    n.svm = new LiteSVM();
    const programs = path.resolve(import.meta.dirname, '../target/deploy');
    n.svm.addProgramFromFile(x.CONTROLLER, path.join(programs, 'xfn_controller.so'));
    n.svm.addProgramFromFile(x.BRIDGE, path.join(programs, 'xfn_bridge.so'));
    n.keys = new Map();
    n.setTime(1_800_000_000n);
    n.most = { bytes: 0, units: 0n };
    for (const name of ['deployer', 'admin', 'admin2', 'alice', 'bob', 'relayer', 'stranger', 'treasury', 'pauser']) n[name] = await n.account();
    return n;
  }

  async account(sol = 100n) {
    const pair = await generateKeyPair();
    const a = await getAddressFromPublicKey(pair.publicKey);
    this.keys.set(a, pair);
    if (sol) this.svm.airdrop(a, lamports(sol * 1_000_000_000n));
    return a;
  }

  now() { return this.svm.getClock().unixTimestamp; }
  setTime(time) {
    const clock = this.svm.getClock();
    clock.unixTimestamp = time;
    this.svm.setClock(clock);
  }
  wait(seconds) { this.setTime(this.now() + seconds); }

  /** Sends instructions as one transaction, signed by every account that has to. Throws with the program's log. */
  async send(...instructions) {
    this.svm.expireBlockhash();
    const signers = [...new Set(instructions.flatMap((i) => i.accounts.filter((a) => a.role >= 2).map((a) => a.address)))];
    const tx = await x.transaction({
      instructions, payer: signers[0] ?? this.relayer, signers: (signers.length ? signers : [this.relayer]).map((a) => this.keys.get(a)),
      lifetime: { blockhash: this.svm.latestBlockhash(), lastValidBlockHeight: 2n ** 60n },
    });
    const bytes = getTransactionEncoder().encode(tx).length;
    if (bytes > PACKET) throw new Error(`The transaction has ${bytes} bytes`);
    const result = this.svm.sendTransaction(tx);
    if (result instanceof FailedTransactionMetadata) throw new Error(`${result.toString()}\n${result.meta().logs().join('\n')}`);
    this.most = { bytes: Math.max(this.most.bytes, bytes), units: result.computeUnitsConsumed() > this.most.units ? result.computeUnitsConsumed() : this.most.units };
    return result;
  }

  data(a) {
    const account = this.svm.getAccount(a);
    return account.exists ? Uint8Array.from(account.data) : null;
  }
  number(a, at) {
    const bytes = this.data(a);
    return bytes ? new DataView(bytes.buffer).getBigUint64(at, true) : 0n;
  }
  supply() { return this.number(this.mint, 36); }
  async balance(owner) { return this.number(await x.tokenAccountOf(this.mint, owner), 64); }
  config() { return x.configOf(this.mint).then((a) => x.readConfig(this.data(a))); }

  async createMint(freeze = false) {
    const mint = await this.account(0n);
    const instructions = x.createMint({ payer: this.deployer, mint, mintAuthority: this.deployer, rent: this.svm.minimumBalanceForRentExemption(82n) });
    if (freeze) instructions[1].data = Uint8Array.from([...instructions[1].data.slice(0, -1), 1, ...instructions[1].data.slice(2, 34)]);
    await this.send(...instructions);
    return mint;
  }

  async initializeToken(mint, more = {}) {
    await this.send(
      await x.createTokenAccount({ payer: this.deployer, owner: this.admin, mint }),
      await x.controller.initialize({ payer: this.deployer, mintAuthority: this.deployer, admin: this.admin, mint, genesisSupply: 10_000_000n * UNIT, ...more }),
    );
  }

  /** The token with its genesis supply, some of it with Alice. */
  async withToken() {
    this.mint = await this.createMint();
    await this.initializeToken(this.mint);
    await this.send(
      await x.createTokenAccount({ payer: this.relayer, owner: this.alice, mint: this.mint }),
      await x.createTokenAccount({ payer: this.relayer, owner: this.treasury, mint: this.mint }),
    );
    await this.send(await x.transferXfn({ mint: this.mint, from: this.admin, to: await x.tokenAccountOf(this.mint, this.alice), amount: 1_000n * UNIT }));
    return this;
  }

  /** And a bridge, ready to use, with a quorum of `quorum` in each group of `size`. */
  async withBridge({ size = 16, quorum = 11 } = {}) {
    await this.withToken();
    this.bridge = await x.Bridge.at(this.mint, this.deployer);
    this.groups = [wallets(size), wallets(size)];
    this.quorum = quorum;
    await this.send(this.bridge.initialize({ localChainId: LOCAL, counterpartChainId: REMOTE, validators: this.validators() }));
    const { proposals } = x.controller;
    for (const proposal of [proposals.chain(REMOTE, 1), proposals.bridgeMinter(this.bridge.address)]) {
      await this.send(await x.controller.propose({ admin: this.admin, mint: this.mint, proposal }));
    }
    this.wait(2n * DAY);
    for (const proposal of [proposals.chain(REMOTE, 1), proposals.bridgeMinter(this.bridge.address)]) {
      await this.send(await x.controller.activate({ caller: this.stranger, mint: this.mint, proposal, payer: this.admin }));
    }
    await this.send(await this.bridge.setCounterpart({ admin: this.admin, counterpartChainId: REMOTE, ...remote }));
    return this;
  }

  validators([a, b] = this.groups, quorum = this.quorum) {
    return { groupA: a.map((w) => w.address), groupB: b.map((w) => w.address), quorumA: quorum, quorumB: quorum };
  }
  state() { return x.readBridge(this.data(this.bridge.address)); }

  /** Collects signatures of `a` members of group A and `b` of group B in a certificate, and returns its address. */
  async certify(stage, id, evidence, a, b, { validUntil = this.now() + 3600n } = {}) {
    const attestation = await this.bridge.attestation({ state: this.state(), stage, id, evidence, validUntil });
    const sign = (group, groupB, count) => group.slice(0, count).map((wallet, index) => ({ groupB, index, signature: p.signDigest(attestation.digest, [wallet])[0] }));
    const signatures = [...sign(this.groups[0], false, a), ...sign(this.groups[1], true, b)];
    for (let i = 0; i < signatures.length; i += 10) {
      await this.send(x.computeLimit(400_000), this.bridge.certify({ payer: this.relayer, attestation, signatures: signatures.slice(i, i + 10) }));
    }
    return { certificate: attestation.address, certificatePayer: this.relayer };
  }

  // ---------------------------------------------------------------- the steps of a transfer

  async lock(amount, more = {}) {
    const preimage = hexlify(randomBytes(32));
    const sequence = BigInt(hexlify(randomBytes(8)));
    await this.send(await this.bridge.lock({
      payer: this.alice, depositor: this.alice, sequence, recipient: p.evmParty(Wallet.createRandom().address), amount, hashlock: p.hashlockOf(preimage),
      refundAfter: this.now() + 3600n, burnBefore: this.now() + 7200n, ...more,
    }));
    const deposit = await x.depositOf(this.bridge.address, this.alice, more.sequence ?? sequence);
    return { deposit, preimage, sequence, ...this.deposit(deposit) };
  }
  deposit(a) { return x.readDeposit(this.data(a), this.bridge, this.state()); }

  async process(locked, a = this.quorum, more) {
    const registryReceipt = receipt();
    locked.registry = p.receiptHash(registryReceipt);
    return this.send(this.bridge.markProcessing({ deposit: locked.deposit, registryReceipt, ...await this.certify('REGISTRY_FINALIZED', locked.id, locked.registry, a, 0, more) }));
  }
  async burn(locked, { preimage = locked.preimage, a = 0, b = this.quorum } = {}) {
    return this.send(await this.bridge.burn({ deposit: locked.deposit, preimage, counterpartChainId: REMOTE, ...await this.certify('AUTHORIZE_BURN', locked.id, locked.registry, a, b) }));
  }
  async refund(locked) {
    return this.send(await this.bridge.refund({ deposit: locked.deposit, depositor: this.alice }));
  }

  incoming(amount, more = {}) {
    return {
      sourceChainId: REMOTE, sourceBridge: remote.bridge, sourceToken: remote.token, destinationChainId: LOCAL, destinationBridge: this.bridge.party,
      destinationToken: x.partyOf(this.mint), nonce: BigInt(hexlify(randomBytes(32))), depositor: p.evmParty(Wallet.createRandom().address),
      recipient: x.partyOf(this.bob), amount, minimumRecipientAmount: 0n, hashlock: hexlify(randomBytes(32)), refundAfter: this.now() + 3600n,
      burnBefore: this.now() + 7200n, ...more,
    };
  }
  async register(transfer, a = this.quorum) {
    const lockReceipt = receipt();
    const id = p.transferId(transfer);
    await this.send(await this.bridge.register({ payer: this.relayer, transfer, lockReceipt, ...await this.certify('LOCK_FINALIZED', id, p.receiptHash(lockReceipt), a, 0) }));
    return id;
  }
  async mintTransfer(id, { burnReceipt = receipt(), a = this.quorum, b = this.quorum, recipient = this.bob, treasury } = {}) {
    const supplyAfterBurn = 5n * UNIT;
    const certificate = await this.certify('BURN_FINALIZED', id, p.evidenceHash(burnReceipt, supplyAfterBurn), a, b);
    return this.send(
      await x.createTokenAccount({ payer: this.relayer, owner: recipient, mint: this.mint }),
      await this.bridge.mintTransfer({ payer: this.relayer, id, recipient, counterpartChainId: REMOTE, burnReceipt, supplyAfterBurn, treasury, ...certificate }),
    );
  }
  /**
   * Mints `transfer`, which was burned for the bridge that this one replaced. `attested` replaces parts of what the
   * validators sign, and `certificate` the whole certificate.
   */
  async mintInherited(transfer, { burnReceipt = receipt(), a = this.quorum, b = this.quorum, treasury, attested = {}, certificate } = {}) {
    const supplyAfterBurn = 5n * UNIT;
    const signed = { stage: 'BURN_FINALIZED', id: p.transferId(transfer), evidence: p.evidenceHash(burnReceipt, supplyAfterBurn), ...attested };
    certificate ??= await this.certify(signed.stage, signed.id, signed.evidence, a, b);
    return this.send(
      await x.createTokenAccount({ payer: this.relayer, owner: x.addressOf(transfer.recipient), mint: this.mint }),
      await this.bridge.mintInherited({ payer: this.relayer, transfer, counterpartChainId: REMOTE, burnReceipt, supplyAfterBurn, treasury, ...certificate }),
    );
  }
  async cancelRegistration(id) {
    const refundReceipt = receipt();
    return this.send(await this.bridge.cancelRegistration({ id, refundReceipt, ...await this.certify('REFUND_FINALIZED', id, p.receiptHash(refundReceipt), this.quorum, this.quorum) }));
  }
}
