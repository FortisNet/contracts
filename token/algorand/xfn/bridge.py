"""Moves XFN between Algorand and one other chain.

The Algorand side of `InterledgerBridge`, with the same transfer IDs, certificates and state machine, so it pairs with
the unmodified contract on an EVM chain.

Sending from Algorand: `lock`, `mark_processing`, `burn`; or `refund` if it does not complete.
Receiving on Algorand: `register`, `mint`; or `cancel_registration` if the source refunded.

Two separate validator groups attest what happened on the other chain. Group A alone can move a transfer forward, but
nothing is minted without a quorum of both.

A bridge can be created to replace another one, which the controller then no longer lets mint. `mint_inherited` mints
what was burned on the other chain for that one.

What differs from the EVM bridge:

- Validators sign for this application under an EIP-712 domain with `salt` in place of `verifyingContract`.
- `register` refuses a recipient who has not opted in to XFN. That is the last step before the source burn, so the
  sender is refunded instead of the XFN being stranded.
- Whoever opens a transfer pays the ALGO that its record locks up. Records are kept for good.
- A transfer has no place for a note, so an exchange's shared deposit account must not be used as a recipient.
"""

from algopy import (
    Account,
    Application,
    ARC4Contract,
    Asset,
    BigUInt,
    Box,
    BoxMap,
    Bytes,
    Global,
    OpUpFeeSource,
    Struct,
    Txn,
    UInt64,
    arc4,
    ensure_budget,
    gtxn,
    itxn,
    op,
    subroutine,
    urange,
)

from xfn.controller import Controller, Minted
from xfn.protocol import (
    AUTHORIZE_BURN,
    BURN_FINALIZED,
    CONFIG_DELAY,
    LOCK_FINALIZED,
    MAINNET_CHAIN_ID,
    MAINNET_GENESIS_HASH,
    MAX_SUPPLY,
    PROPOSAL_WINDOW,
    REFUND_FINALIZED,
    REGISTRY_FINALIZED,
    TESTNET_CHAIN_ID,
    Bytes32,
    Receipt,
    Route,
    Transfer,
    account_party,
    asset_party,
    attestation_digest,
    evidence_hash,
    is_valid_party,
    is_zero,
    receipt_hash,
    require_signatures,
    transfer_id,
)

MAX_VALIDATORS_PER_GROUP = 16
MAX_SIGNATURES = 24
"""Most signatures of both groups together: what fits in the arguments of one call, which are at most 2,048 bytes."""

# Status of a transfer leaving Algorand.
LOCKED = 1
PROCESSING = 2
BURNED = 3
REFUNDED = 4

# Status of a transfer arriving on Algorand.
AWAITING_BURN = 1
MINTED = 2
CANCELLED = 3


class Validators(Struct, frozen=True):
    """Two groups of Ethereum addresses, because certificates carry the same signatures as on EVM chains.

    Each group is its 20-byte addresses one after the other, in rising order.
    """

    group_a: Bytes
    group_b: Bytes
    quorum_a: UInt64
    quorum_b: UInt64


class Certificate(Struct, frozen=True):
    """Signatures of one or both validator groups over one step of one transfer.

    Each is `r || s || v`. Those of a group are in rising order of the signers' addresses, exactly as many as its quorum.
    """

    epoch: UInt64
    valid_until: UInt64
    signatures_a: Bytes
    signatures_b: Bytes


class Deposit(Struct, frozen=True):
    status: UInt64
    transfer: Transfer
    registry_receipt_hash: Bytes32


class Registration(Struct, frozen=True):
    status: UInt64
    recipient: Account
    amount: UInt64
    minimum_recipient_amount: UInt64
    burn_before: UInt64


class PendingValidators(Struct, frozen=True):
    validators: Validators
    ready_at: UInt64


class PendingAdmin(Struct, frozen=True):
    admin: Account
    ready_at: UInt64


class Bridge(ARC4Contract, avm_version=11):
    def __init__(self) -> None:
        self.deposits = BoxMap(Bytes32, Deposit, key_prefix=b"d")
        self.registrations = BoxMap(Bytes32, Registration, key_prefix=b"r")
        self.validators = Box(Validators, key=b"validators")
        self.pending_validators = Box(PendingValidators, key=b"pending_validators")
        self.pending_admin = Box(PendingAdmin, key=b"pending_admin")

    # ------------------------------------------------------------ setup

    @arc4.abimethod(create="require")
    def create(
        self,
        admin: Account,
        controller: Application,
        counterpart_chain_id: UInt64,
        predecessor: Bytes32,
        predecessor_counterpart: Bytes32,
    ) -> None:
        """The chain ID is permanent, and so is the bridge this one replaces. `start` completes the setup.

        `predecessor` is the bridge on Algorand that this one replaces, and `predecessor_counterpart` the bridge on the
        other chain that one was paired with. Both are zero for a bridge that replaces none.
        """
        assert admin != Global.zero_address, "invalid configuration"
        # Both or neither. A bridge cannot replace itself.
        assert is_zero(predecessor) == is_zero(predecessor_counterpart), "invalid configuration"
        assert predecessor != account_party(Global.current_application_address), "invalid configuration"
        self.predecessor = predecessor
        self.predecessor_counterpart = predecessor_counterpart
        # The network says which one it is, so signatures for a test network can never count on the main one.
        if Global.genesis_hash == MAINNET_GENESIS_HASH:
            self.local_chain_id = UInt64(MAINNET_CHAIN_ID)
        else:
            self.local_chain_id = UInt64(TESTNET_CHAIN_ID)
        assert counterpart_chain_id and counterpart_chain_id != self.local_chain_id, "invalid configuration"
        self.admin = admin
        # May only cancel proposals.
        self.guardian = admin
        self.controller = controller
        self.xfn = Asset(0)
        self.counterpart_chain_id = counterpart_chain_id
        # Zero until the bridge is paired.
        self.counterpart_type = UInt64(0)
        self.counterpart_bridge = Bytes32()
        self.counterpart_token = Bytes32()
        self.epoch = UInt64(0)
        self.nonce = UInt64(0)
        self.total_locked = UInt64(0)
        self.total_burned = UInt64(0)
        self.total_minted = UInt64(0)
        # Minted for transfers that were addressed to `predecessor`. Not part of `total_minted`.
        self.total_inherited = UInt64(0)
        self.total_refunded = UInt64(0)

    @arc4.abimethod
    def start(self, validators: Validators) -> None:
        """Set the first validators and opt in to XFN. Once, by the account that deployed this application."""
        assert Txn.sender == Global.creator_address, "only the deployer"
        assert not self.epoch, "already started"
        self._check_validators(validators)
        self.validators.value = validators
        self.epoch = UInt64(1)
        xfn, _txn = arc4.abi_call(Controller.token, app_id=self.controller)
        self.xfn = xfn
        itxn.AssetTransfer(
            xfer_asset=self.xfn, asset_receiver=Global.current_application_address, asset_amount=0, fee=0
        ).submit()

    @arc4.abimethod
    def set_counterpart(self, bridge: Bytes32, token: Bytes32) -> None:
        """Pair with the bridge and token on the other chain. Once, for good. Administrator only.

        The controller must have registered that chain. Its addresses cannot be checked from here, so check them first.
        """
        self._require_admin()
        assert self.epoch and not self.counterpart_type, "invalid configuration"
        chain_type, _txn = arc4.abi_call(Controller.chain_type, self.counterpart_chain_id, app_id=self.controller)
        # An unregistered chain has type zero, for which no party is valid.
        assert is_valid_party(bridge, chain_type) and is_valid_party(token, chain_type), "invalid configuration"
        self.counterpart_type = chain_type
        self.counterpart_bridge = bridge
        self.counterpart_token = token
        arc4.emit("Paired(byte[32],byte[32],uint64)", bridge, token, chain_type)

    # ------------------------------------------------------------ leaving Algorand

    @arc4.abimethod
    def lock(
        self,
        storage_payment: gtxn.PaymentTransaction,
        tokens: gtxn.AssetTransferTransaction,
        recipient: Bytes32,
        minimum_recipient_amount: UInt64,
        hashlock: Bytes32,
        refund_after: UInt64,
        burn_before: UInt64,
    ) -> Bytes32:
        """Step 1, by the sender: lock the XFN in `tokens` to send to `recipient` on the paired chain.

        Nothing can be changed afterwards. If the transfer is not taken up by `refund_after`, anyone can refund it.
        `recipient` is written in the paired chain's account layout; on an EVM chain, 12 zero bytes and the address.
        `hashlock` is the SHA-256 of a random 32-byte secret, which the sender reveals in step 4.
        """
        assert self.counterpart_type, "not paired"
        assert tokens.xfer_asset == self.xfn, "not XFN"
        assert tokens.asset_receiver == Global.current_application_address, "not sent here"
        assert tokens.sender == Txn.sender, "not the sender's own XFN"
        amount = tokens.asset_amount
        assert amount and minimum_recipient_amount <= amount, "invalid amount"
        assert is_valid_party(recipient, self.counterpart_type), "invalid recipient"
        assert recipient != self.counterpart_bridge and recipient != self.counterpart_token, "invalid recipient"
        assert not is_zero(hashlock), "invalid hashlock"
        assert Global.latest_timestamp < refund_after < burn_before, "invalid deadline"

        transfer = Transfer(
            nonce=Bytes32(op.bzero(24) + op.itob(self.nonce)),
            depositor=account_party(Txn.sender),
            recipient=recipient,
            amount=amount,
            minimum_recipient_amount=minimum_recipient_amount,
            hashlock=hashlock,
            refund_after=refund_after,
            burn_before=burn_before,
        )
        id = transfer_id(self._outgoing(), transfer)
        self.nonce += 1
        self.total_locked += amount
        minimum_balance = Global.current_application_address.min_balance
        self.deposits[id] = Deposit(UInt64(LOCKED), transfer, Bytes32())
        self._require_payment(storage_payment, minimum_balance)
        arc4.emit("TransferLocked", id, self._outgoing(), transfer)
        return id

    @arc4.abimethod
    def mark_processing(self, id: Bytes32, registry_receipt: Receipt, certificate: Certificate) -> None:
        """Step 3, by anyone: group A attests that the transfer is registered on the other chain.

        From here it can be refunded only after `burn_before`.
        """
        deposit = self._deposit(id, UInt64(LOCKED))
        assert Global.latest_timestamp < deposit.transfer.refund_after, "invalid deadline"
        self._check_receipt(registry_receipt)
        evidence = receipt_hash(registry_receipt)
        self._authorize(Bytes(REGISTRY_FINALIZED), id, evidence, certificate, needs_a=True, needs_b=False)
        self.deposits[id] = deposit._replace(status=UInt64(PROCESSING), registry_receipt_hash=evidence)
        arc4.emit("TransferProcessing", id, registry_receipt)

    @arc4.abimethod
    def burn(self, id: Bytes32, preimage: Bytes32, certificate: Certificate) -> None:
        """Step 4, by anyone who has the sender's secret and group B's authorization: burn the locked XFN."""
        deposit = self._deposit(id, UInt64(PROCESSING))
        amount = deposit.transfer.amount
        assert Global.latest_timestamp < deposit.transfer.burn_before, "invalid deadline"
        assert op.sha256(preimage) == deposit.transfer.hashlock.bytes, "invalid preimage"
        self._authorize(
            Bytes(AUTHORIZE_BURN), id, deposit.registry_receipt_hash, certificate, needs_a=False, needs_b=True
        )
        self.deposits[id] = deposit._replace(status=UInt64(BURNED))
        self.total_locked -= amount
        self.total_burned += amount
        supply_after_burn, _txn = arc4.abi_call(
            Controller.burn_for_bridge,
            itxn.AssetTransfer(
                xfer_asset=self.xfn, asset_receiver=self.controller.address, asset_amount=amount, fee=0
            ),
            id,
            self.counterpart_chain_id,
            app_id=self.controller,
        )
        arc4.emit("TransferBurned(byte[32],uint64,uint64)", id, amount, supply_after_burn)

    @arc4.abimethod
    def refund(self, id: Bytes32) -> None:
        """Return a locked transfer to its sender, by anyone.

        After `refund_after` if it was never taken up, or after `burn_before` if it was but never burned.
        """
        deposit, exists = self.deposits.maybe(id)
        assert exists, "invalid state"
        if deposit.status == LOCKED:
            deadline = deposit.transfer.refund_after
        else:
            assert deposit.status == PROCESSING, "invalid state"
            deadline = deposit.transfer.burn_before
        assert Global.latest_timestamp >= deadline, "invalid deadline"
        amount = deposit.transfer.amount
        self.deposits[id] = deposit._replace(status=UInt64(REFUNDED))
        self.total_locked -= amount
        self.total_refunded += amount
        depositor = Account(deposit.transfer.depositor.bytes)
        itxn.AssetTransfer(xfer_asset=self.xfn, asset_receiver=depositor, asset_amount=amount, fee=0).submit()
        arc4.emit("TransferRefunded(byte[32],address,uint64)", id, depositor, amount)

    # ------------------------------------------------------------ arriving on Algorand

    @arc4.abimethod
    def register(
        self,
        storage_payment: gtxn.PaymentTransaction,
        transfer: Transfer,
        lock_receipt: Receipt,
        certificate: Certificate,
    ) -> Bytes32:
        """Step 2, by anyone: open a transfer that group A attests is locked on the other chain. Mints nothing.

        The chains, bridges and tokens of the transfer are not asked for but filled in here. A transfer between any
        others has another ID, which the certificate does not cover.
        """
        recipient = self._check_arriving(transfer)
        assert Global.latest_timestamp < transfer.refund_after, "invalid deadline"
        self._check_receipt(lock_receipt)
        id = transfer_id(self._incoming(), transfer)
        assert id not in self.registrations, "invalid state"
        self._authorize(
            Bytes(LOCK_FINALIZED), id, receipt_hash(lock_receipt), certificate, needs_a=True, needs_b=False
        )
        assert recipient.is_opted_in(self.xfn), "recipient has not opted in"
        assert transfer.amount <= self.xfn.balance(self.controller.address), "cap exceeded"
        minimum_balance = Global.current_application_address.min_balance
        self.registrations[id] = Registration(
            status=UInt64(AWAITING_BURN),
            recipient=recipient,
            amount=transfer.amount,
            minimum_recipient_amount=transfer.minimum_recipient_amount,
            burn_before=transfer.burn_before,
        )
        self._require_payment(storage_payment, minimum_balance)
        arc4.emit("TransferRegistered", id, lock_receipt)
        return id

    @arc4.abimethod
    def mint(
        self,
        storage_payment: gtxn.PaymentTransaction,
        id: Bytes32,
        burn_receipt: Receipt,
        supply_after_burn: UInt64,
        certificate: Certificate,
    ) -> Minted:
        """Step 5, by anyone: mint to the recipient once both groups attest the burn on the other chain.

        There is no deadline. If it fails, for example because the recipient opted out of XFN, it can be repeated.
        """
        registration = self._registration(id)
        self._check_receipt(burn_receipt)
        self._authorize(
            Bytes(BURN_FINALIZED),
            id,
            evidence_hash(burn_receipt, supply_after_burn),
            certificate,
            needs_a=True,
            needs_b=True,
        )
        self.registrations[id] = registration._replace(status=UInt64(MINTED))
        self.total_minted += registration.amount
        minted = self._mint(
            storage_payment,
            id,
            burn_receipt,
            registration.recipient,
            registration.amount,
            registration.minimum_recipient_amount,
        )
        arc4.emit("TransferMinted", id, registration.recipient, registration.amount, minted, burn_receipt)
        return minted

    @arc4.abimethod
    def mint_inherited(
        self,
        storage_payment: gtxn.PaymentTransaction,
        transfer: Transfer,
        burn_receipt: Receipt,
        supply_after_burn: UInt64,
        certificate: Certificate,
    ) -> Minted:
        """By anyone: mint a transfer that was burned on the other chain for the bridge this one replaced.

        Both groups of this bridge attest that burn, for the transfer's unchanged ID. The replaced bridge can no longer
        mint, so nothing burned for it could arrive otherwise. The ID names the replaced bridge, and the controller
        mints an ID once, whichever bridge asks: neither bridge can mint it twice. The transfer was never registered
        here, so there is no record to check or to close.

        As in `register`, the chains, bridges and tokens are filled in here: from the replaced bridge's counterpart to
        the replaced bridge. A transfer between any others has another ID, which the certificate does not cover.
        """
        assert not is_zero(self.predecessor), "no predecessor"
        recipient = self._check_arriving(transfer)
        self._check_receipt(burn_receipt)
        id = transfer_id(self._inherited(), transfer)
        self._authorize(
            Bytes(BURN_FINALIZED),
            id,
            evidence_hash(burn_receipt, supply_after_burn),
            certificate,
            needs_a=True,
            needs_b=True,
        )
        self.total_inherited += transfer.amount
        minted = self._mint(
            storage_payment, id, burn_receipt, recipient, transfer.amount, transfer.minimum_recipient_amount
        )
        arc4.emit("TransferInherited", id, recipient, transfer.amount, minted, burn_receipt)
        return minted

    @arc4.abimethod
    def cancel_registration(self, id: Bytes32, refund_receipt: Receipt, certificate: Certificate) -> None:
        """Close a transfer that was refunded on the other chain, once both groups attest it. Bookkeeping only."""
        registration = self._registration(id)
        self._check_receipt(refund_receipt)
        # The source can burn until then, so before it a refund cannot be the final word.
        assert Global.latest_timestamp >= registration.burn_before, "invalid deadline"
        self._authorize(
            Bytes(REFUND_FINALIZED), id, receipt_hash(refund_receipt), certificate, needs_a=True, needs_b=True
        )
        self.registrations[id] = registration._replace(status=UInt64(CANCELLED))
        arc4.emit("RegistrationCancelled", id, refund_receipt)

    # ------------------------------------------------------------ governance

    @arc4.abimethod
    def propose_validators(self, validators: Validators) -> None:
        """Announce new validators two days ahead. Certificates of the old ones stop working when it is activated."""
        self._require_admin()
        self._check_validators(validators)
        ready_at = Global.latest_timestamp + CONFIG_DELAY
        # The size of a box is fixed, and the new groups may be of another size than those of an earlier proposal.
        del self.pending_validators.value
        self.pending_validators.value = PendingValidators(validators, ready_at)
        arc4.emit("ValidatorsProposed", validators, ready_at)

    @arc4.abimethod
    def propose_admin(self, admin: Account) -> None:
        """Hand the administration over. The new administrator activates it, which proves it can sign."""
        self._require_admin()
        assert admin != self.admin and admin != Global.zero_address, "invalid proposal"
        ready_at = Global.latest_timestamp + CONFIG_DELAY
        self.pending_admin.value = PendingAdmin(admin, ready_at)
        arc4.emit("AdminProposed(address,uint64)", admin, ready_at)

    @arc4.abimethod
    def cancel_proposals(self) -> None:
        """Withdraw whatever is waiting. Administrator or guardian."""
        assert Txn.sender == self.admin or Txn.sender == self.guardian, "not authorized"
        assert self.pending_validators or self.pending_admin, "no such proposal"
        del self.pending_validators.value
        del self.pending_admin.value
        arc4.emit("ProposalsCancelled(address)", Txn.sender)

    @arc4.abimethod
    def activate_validators(self) -> None:
        """By anyone, between two and nine days after the proposal."""
        pending, exists = self.pending_validators.maybe()
        assert exists, "no such proposal"
        self._check_ready(pending.ready_at)
        del self.pending_validators.value
        del self.validators.value
        self.validators.value = pending.validators
        self.epoch += 1
        arc4.emit("ValidatorsActivated", self.epoch, pending.validators)

    @arc4.abimethod
    def activate_admin(self) -> None:
        """By the new administrator. Voids the validators the old one proposed."""
        pending, exists = self.pending_admin.maybe()
        assert exists, "no such proposal"
        self._check_ready(pending.ready_at)
        assert Txn.sender == pending.admin, "only the new administrator"
        if self.guardian == self.admin:
            self.guardian = pending.admin
        self.admin = pending.admin
        del self.pending_admin.value
        del self.pending_validators.value
        arc4.emit("AdminActivated(address)", pending.admin)

    @arc4.abimethod
    def set_guardian(self, guardian: Account) -> None:
        """Appoint who else may cancel proposals. Administrator only."""
        self._require_admin()
        self.guardian = guardian
        arc4.emit("GuardianSet(address)", guardian)

    @arc4.abimethod
    def recover_excess(self, recipient: Account) -> UInt64:
        """Send out XFN that was transferred here without `lock`. Administrator only. Escrow is out of reach."""
        self._require_admin()
        excess = self.xfn.balance(Global.current_application_address) - self.total_locked
        assert excess, "invalid amount"
        itxn.AssetTransfer(xfer_asset=self.xfn, asset_receiver=recipient, asset_amount=excess, fee=0).submit()
        arc4.emit("ExcessRecovered(address,uint64)", recipient, excess)
        return excess

    # ------------------------------------------------------------ views

    @arc4.abimethod(readonly=True)
    def party(self) -> Bytes32:
        """The 32 bytes that name this bridge in transfers and in the EIP-712 domain."""
        return account_party(Global.current_application_address)

    # ------------------------------------------------------------ internal

    @subroutine
    def _outgoing(self) -> Route:
        return Route(
            source_chain_id=self.local_chain_id,
            source_bridge=account_party(Global.current_application_address),
            source_token=asset_party(self.xfn),
            destination_chain_id=self.counterpart_chain_id,
            destination_bridge=self.counterpart_bridge,
            destination_token=self.counterpart_token,
        )

    @subroutine
    def _incoming(self) -> Route:
        return Route(
            source_chain_id=self.counterpart_chain_id,
            source_bridge=self.counterpart_bridge,
            source_token=self.counterpart_token,
            destination_chain_id=self.local_chain_id,
            destination_bridge=account_party(Global.current_application_address),
            destination_token=asset_party(self.xfn),
        )

    @subroutine
    def _inherited(self) -> Route:
        """Of a transfer to the bridge this one replaced. The chains and tokens are those of this bridge."""
        return Route(
            source_chain_id=self.counterpart_chain_id,
            source_bridge=self.predecessor_counterpart,
            source_token=self.counterpart_token,
            destination_chain_id=self.local_chain_id,
            destination_bridge=self.predecessor,
            destination_token=asset_party(self.xfn),
        )

    @subroutine
    def _check_arriving(self, transfer: Transfer) -> Account:
        """What holds for every transfer to Algorand, whichever bridges it names. Returns its recipient."""
        assert self.counterpart_type, "not paired"
        recipient = Account(transfer.recipient.bytes)
        assert recipient != Global.zero_address, "invalid transfer"
        assert recipient != Global.current_application_address, "invalid transfer"
        assert is_valid_party(transfer.depositor, self.counterpart_type), "invalid transfer"
        assert 0 < transfer.amount <= MAX_SUPPLY, "invalid transfer"
        assert transfer.minimum_recipient_amount <= transfer.amount, "invalid transfer"
        assert not is_zero(transfer.hashlock), "invalid transfer"
        assert 0 < transfer.refund_after < transfer.burn_before, "invalid transfer"
        return recipient

    @subroutine
    def _mint(
        self,
        storage_payment: gtxn.PaymentTransaction,
        id: Bytes32,
        burn_receipt: Receipt,
        recipient: Account,
        amount: UInt64,
        minimum_recipient_amount: UInt64,
    ) -> Minted:
        """Ask the controller, which mints one transfer and one source burn once. The payment is for its records."""
        assert storage_payment.receiver == Global.current_application_address, "invalid payment"
        minted, _txn = arc4.abi_call(
            Controller.mint_for_bridge,
            itxn.Payment(receiver=self.controller.address, amount=storage_payment.amount, fee=0),
            id,
            self.counterpart_chain_id,
            burn_receipt.transaction_reference,
            burn_receipt.index,
            recipient,
            amount,
            minimum_recipient_amount,
            app_id=self.controller,
        )
        return minted

    @subroutine
    def _deposit(self, id: Bytes32, status: UInt64) -> Deposit:
        deposit, exists = self.deposits.maybe(id)
        assert exists and deposit.status == status, "invalid state"
        return deposit

    @subroutine
    def _registration(self, id: Bytes32) -> Registration:
        registration, exists = self.registrations.maybe(id)
        assert exists and registration.status == AWAITING_BURN, "invalid state"
        return registration

    @subroutine
    def _require_payment(self, payment: gtxn.PaymentTransaction, minimum_balance_before: UInt64) -> None:
        """The ALGO this account must now hold for the new record comes from whoever asked for it."""
        here = Global.current_application_address
        assert payment.receiver == here, "invalid payment"
        assert payment.amount >= here.min_balance - minimum_balance_before, "payment too small"

    @subroutine
    def _check_receipt(self, receipt: Receipt) -> None:
        assert not is_zero(receipt.transaction_reference) and not is_zero(receipt.block_hash), "invalid receipt"
        assert receipt.block_number, "invalid receipt"

    @subroutine
    def _authorize(
        self, stage: Bytes, id: Bytes32, evidence: Bytes32, c: Certificate, *, needs_a: bool, needs_b: bool
    ) -> None:
        assert c.epoch == self.epoch and Global.latest_timestamp <= c.valid_until, "invalid certificate"
        v = self.validators.value
        # Checking a signature costs about 2,300 and finding its signer at most 300. The caller pays for it.
        signatures = UInt64(0)
        if needs_a:
            signatures += v.quorum_a
        if needs_b:
            signatures += v.quorum_b
        ensure_budget(signatures * 2_700 + 5_000, OpUpFeeSource.GroupCredit)
        here = account_party(Global.current_application_address)
        digest = attestation_digest(self.local_chain_id, here, stage, id, evidence, c.epoch, c.valid_until)
        if needs_a:
            assert c.signatures_a.length == v.quorum_a * 65, "invalid certificate"
            require_signatures(digest, c.signatures_a, v.group_a)
        if needs_b:
            assert c.signatures_b.length == v.quorum_b * 65, "invalid certificate"
            require_signatures(digest, c.signatures_b, v.group_b)

    @subroutine
    def _check_validators(self, v: Validators) -> None:
        ensure_budget(12_000, OpUpFeeSource.GroupCredit)
        assert v.quorum_a and v.quorum_b and v.quorum_a + v.quorum_b <= MAX_SIGNATURES, "invalid quorum"
        self._check_group(v.group_a, v.quorum_a)
        self._check_group(v.group_b, v.quorum_b)
        # Nobody may be in both groups.
        for i in urange(0, v.group_a.length, 20):
            for j in urange(0, v.group_b.length, 20):
                assert op.extract(v.group_a, i, 20) != op.extract(v.group_b, j, 20), "invalid group"

    @subroutine
    def _check_group(self, group: Bytes, quorum: UInt64) -> None:
        assert group.length % 20 == 0, "invalid group"
        assert quorum <= group.length // 20 <= MAX_VALIDATORS_PER_GROUP, "invalid group"
        # Strictly rising from above zero: no member twice, and none is the zero address.
        previous = op.bzero(20)
        for i in urange(0, group.length, 20):
            member = op.extract(group, i, 20)
            assert BigUInt.from_bytes(previous) < BigUInt.from_bytes(member), "invalid group"
            previous = member

    @subroutine
    def _check_ready(self, ready_at: UInt64) -> None:
        assert Global.latest_timestamp >= ready_at, "proposal not ready"
        assert Global.latest_timestamp <= ready_at + PROPOSAL_WINDOW, "proposal expired"

    @subroutine
    def _require_admin(self) -> None:
        assert Txn.sender == self.admin, "only the administrator"
