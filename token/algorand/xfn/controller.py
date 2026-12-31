"""FortisNet Token (XFN) is a multichain digital token designed
for the AI agent economy with a 2 billion supply cap.

This application cannot be changed, and nobody can freeze, take or block XFN.

- Website: https://fortisnet.io
- Contact: support@fortisnet.io
- Security contact: security@fortisnet.io

XFN is an Algorand Standard Asset, so every wallet and exchange supports it. This application creates it with the
whole two billion in its own account, where it does not count as supply: minting sends XFN out, burning takes it back.
The network itself therefore enforces the cap. The asset has no manager, freeze or clawback address, so nobody can ever
freeze, take or reconfigure XFN, and this code is the only way for new XFN to get out. Its reserve address, which
carries no power, names this account, so that explorers subtract what is not minted from the supply they show.

The rules are those of `FortisNetToken` on EVM chains: one genesis mint, then only the appointed bridge can mint,
sensitive changes wait two days, and one source burn is minted once. The application cannot be updated or deleted.
"""

import typing

from algopy import (
    Account,
    Application,
    ARC4Contract,
    Asset,
    BoxMap,
    Bytes,
    FixedBytes,
    Global,
    Struct,
    Txn,
    UInt64,
    arc4,
    gtxn,
    itxn,
    op,
    subroutine,
)

from xfn.protocol import (
    CONFIG_DELAY,
    EVM,
    FIRST_ASSIGNED_CHAIN_ID,
    MAINNET_CHAIN_ID,
    MAINNET_GENESIS_HASH,
    MAX_SUPPLY,
    PROPOSAL_WINDOW,
    TAGGED20,
    TESTNET_CHAIN_ID,
    UNREGISTERED,
    Bytes32,
    is_zero,
)

MAX_FEE_BPS = 200
"""Highest bridge fee: 2%."""
DEFAULT_MAX_BRIDGE_MINT = 1_000_000 * 10**6
"""Largest single bridge mint until governance changes it."""

ASSET_URL = "https://token.fortisnet.io/algorand#arc3"
"""Where the asset's name, description and logo are published, as ARC-3 asks. Permanent."""
METADATA_HEAD = (
    b'{\n'
    b'  "name": "FortisNet Token",\n'
    b'  "unitName": "XFN",\n'
    b'  "decimals": 6,\n'
    b'  "description": "FortisNet Token (XFN) is a multichain digital token designed for the AI agent economy.",\n'
    b'  "image": "https://token.fortisnet.io/assets/xfn-token.png",\n'
    b'  "image_integrity": "sha256-fLnAxyNT0E8jgBzSaIB03SM3MqkyncS6Y4LkGuChQTg=",\n'
    b'  "image_mimetype": "image/png",\n'
    b'  "external_url": "https://token.fortisnet.io",\n'
    b'  "properties": {\n'
    b'    "arc-62": {\n'
    b'      "application-id": '
)
"""The file published there, up to this application's ID. ARC-62 asks for the ID, which is known only once the
application exists, so the asset's hash is worked out here and not written down. `deploy/metadata.mjs` checks that
this is `../metadata/algorand.json`."""
METADATA_TAIL = b"\n    }\n  }\n}\n"
"""The rest of that file, after the ID."""

# Names of proposals. A chain's is followed by its ID, so one can wait for each chain.
ADMIN = b"admin"
BRIDGE_MINTER = b"bridge_minter"
MAX_BRIDGE_MINT = b"max_bridge_mint"
BRIDGE_FEE = b"bridge_fee"
CHAIN = b"chain"


class Proposal(Struct, frozen=True):
    """A change that must be announced two days before it takes effect."""

    value: Bytes32
    """An account, or a number in the last 8 bytes. For a bridge, its application ID and before that its version."""
    ready_at: UInt64
    epoch: UInt64
    """Counts handovers. A proposal of an earlier administrator is void."""


class MintRecord(Struct, frozen=True):
    source_chain_id: UInt64
    source_burn_reference: Bytes32
    source_burn_index: UInt64
    recipient: Account
    gross_amount: UInt64
    recipient_amount: UInt64


class Minted(Struct, frozen=True):
    recipient_amount: UInt64
    fee_amount: UInt64


class Controller(ARC4Contract, avm_version=12):
    def __init__(self) -> None:
        # Account layout of each registered counterpart chain.
        self.chains = BoxMap(UInt64, UInt64, key_prefix=b"c")
        # By transfer ID.
        self.mints = BoxMap(Bytes32, MintRecord, key_prefix=b"m")
        # Transfer ID by source burn.
        self.burns = BoxMap(Bytes32, Bytes32, key_prefix=b"b")
        self.proposals = BoxMap(Bytes, Proposal, key_prefix=b"p")

    # ------------------------------------------------------------ setup

    @arc4.abimethod(create="require")
    def create(self, admin: Account, genesis_supply: UInt64) -> None:
        """`admin` should be a multisig account. It receives `genesis_supply`, which is permanent."""
        assert admin != Global.zero_address, "invalid administrator"
        assert genesis_supply <= MAX_SUPPLY, "cap exceeded"
        self.admin = admin
        # May pause the bridge and cancel proposals. Can never unpause or change anything.
        self.pauser = admin
        self.genesis_recipient = admin
        # Zero once the genesis supply is minted.
        self.pending_genesis = genesis_supply
        self.xfn = Asset(0)
        # The account of the bridge application, and the version of its programs when it was appointed.
        self.bridge_minter = Global.zero_address
        self.bridge_app = Application(0)
        self.bridge_version = UInt64(0)
        self.max_bridge_mint = UInt64(DEFAULT_MAX_BRIDGE_MINT)
        self.treasury = Global.zero_address
        self.bridge_fee_bps = UInt64(0)
        self.paused = False
        self.proposal_epoch = UInt64(0)

    @arc4.abimethod
    def create_token(self) -> UInt64:
        """Create XFN. Once, by anyone, since nothing about it can be chosen. This account must first hold 0.2 ALGO."""
        assert not self.xfn.id, "already created"
        # Without a manager, freeze and clawback address the asset can never change. The reserve address has no power.
        self.xfn = (
            itxn.AssetConfig(
                asset_name="FortisNet Token",
                unit_name="XFN",
                total=MAX_SUPPLY,
                decimals=6,
                url=ASSET_URL,
                metadata_hash=self._metadata_hash().bytes,
                reserve=Global.current_application_address,
                # Where ARC-62 has a client look that does not read the metadata.
                note=b'arc62:j{"application-id":' + decimal(Global.current_application_id.id) + b"}",
                fee=0,
            )
            .submit()
            .created_asset
        )
        return self.xfn.id

    @arc4.abimethod
    def mint_genesis(self) -> None:
        """Mint the genesis supply to the administrator named at creation. Works once.

        Anyone may call it, since neither the amount nor the recipient can change. The recipient must have opted in.
        """
        amount = self.pending_genesis
        assert amount, "genesis already minted"
        self.pending_genesis = UInt64(0)
        self._send(self.genesis_recipient, amount)
        arc4.emit("GenesisMint(address,uint64)", self.genesis_recipient, amount)

    # ------------------------------------------------------------ bridge

    @arc4.abimethod
    def mint_for_bridge(
        self,
        storage_payment: gtxn.PaymentTransaction,
        transfer_id: Bytes32,
        source_chain_id: UInt64,
        source_burn_reference: Bytes32,
        source_burn_index: UInt64,
        recipient: Account,
        gross_amount: UInt64,
        minimum_recipient_amount: UInt64,
    ) -> Minted:
        """Mint XFN that was burned on another chain. Bridge only.

        `storage_payment` covers the ALGO this account must hold for the two new records.
        """
        self._require_minter()
        assert not self.paused, "bridge paused"
        assert gross_amount, "invalid amount"
        assert gross_amount <= self.max_bridge_mint, "amount above limit"
        # XFN sent here would be burned.
        assert recipient != Global.current_application_address, "invalid recipient"
        assert not is_zero(transfer_id) and not is_zero(source_burn_reference), "invalid evidence"
        assert source_chain_id in self.chains, "chain not registered"
        assert transfer_id not in self.mints, "transfer already minted"
        # `FortisNetToken.computeSourceBurnId` identifies a burn by the same three values.
        burn = Bytes32(
            op.sha256(op.itob(source_chain_id) + source_burn_reference.bytes + op.itob(source_burn_index))
        )
        assert burn not in self.burns, "source burn already minted"

        # The treasury pays no fee to itself. A non-zero fee always comes with a treasury.
        fee = UInt64(0)
        if recipient != self.treasury:
            fee = gross_amount * self.bridge_fee_bps // 10_000
        recipient_amount = gross_amount - fee
        assert recipient_amount >= minimum_recipient_amount, "minimum not met"

        minimum_balance = Global.current_application_address.min_balance
        self.mints[transfer_id] = MintRecord(
            source_chain_id=source_chain_id,
            source_burn_reference=source_burn_reference,
            source_burn_index=source_burn_index,
            recipient=recipient,
            gross_amount=gross_amount,
            recipient_amount=recipient_amount,
        )
        self.burns[burn] = transfer_id
        assert storage_payment.receiver == Global.current_application_address, "invalid payment"
        assert (
            storage_payment.amount >= Global.current_application_address.min_balance - minimum_balance
        ), "payment too small"

        self._send(recipient, recipient_amount)
        if fee:
            self._send(self.treasury, fee)
        arc4.emit(
            "BridgeMint(byte[32],uint64,address,byte[32],uint64,uint64,uint64)",
            transfer_id,
            source_chain_id,
            recipient,
            source_burn_reference,
            source_burn_index,
            gross_amount,
            recipient_amount,
        )
        return Minted(recipient_amount, fee)

    @arc4.abimethod
    def burn_for_bridge(
        self, tokens: gtxn.AssetTransferTransaction, transfer_id: Bytes32, destination_chain_id: UInt64
    ) -> UInt64:
        """Burn the XFN that `tokens` sends here, for a transfer to another chain. Bridge only. Returns the supply."""
        self._require_minter()
        assert not is_zero(transfer_id), "invalid evidence"
        assert tokens.xfer_asset == self.xfn, "not XFN"
        assert tokens.asset_receiver == Global.current_application_address, "not sent here"
        assert tokens.asset_amount, "invalid amount"
        # Closing out would send more than the amount that is recorded here.
        assert tokens.asset_close_to == Global.zero_address, "invalid tokens"
        assert destination_chain_id in self.chains, "chain not registered"
        arc4.emit(
            "BridgeBurn(byte[32],uint64,uint64)", transfer_id, destination_chain_id, tokens.asset_amount
        )
        return self._supply()

    # ------------------------------------------------------------ governance

    @arc4.abimethod
    def propose_admin(self, admin: Account) -> None:
        """Hand the administration over. The new administrator activates it, which proves it can sign."""
        assert admin != self.admin and admin != self.bridge_minter and admin != Global.zero_address, "invalid proposal"
        self._propose(Bytes(ADMIN), Bytes32(admin.bytes))

    @arc4.abimethod
    def propose_bridge_minter(self, bridge: Application) -> None:
        """Name the application that may mint and burn for the bridge. An account could not be named by mistake.

        The proposal holds the version of the bridge's programs, which the network counts up whenever they change. So
        what is checked during the two days is what is appointed, and a bridge that changes later is refused.
        """
        minter = bridge.address
        assert minter != self.admin and minter != self.bridge_minter, "invalid proposal"
        assert bridge != Global.current_application_id, "invalid proposal"
        self._propose(Bytes(BRIDGE_MINTER), Bytes32(op.bzero(16) + op.itob(bridge.version) + op.itob(bridge.id)))

    @arc4.abimethod
    def propose_max_bridge_mint(self, limit: UInt64) -> None:
        """Raise the limit for one bridge mint."""
        assert self.max_bridge_mint < limit <= MAX_SUPPLY, "invalid proposal"
        self._propose(Bytes(MAX_BRIDGE_MINT), number(limit))

    @arc4.abimethod
    def propose_bridge_fee(self, fee_bps: UInt64) -> None:
        """Raise the fee on bridge mints, in basis points.

        Not at once: a transfer that is on its way could fall below the minimum its sender set, and not be minted.
        """
        assert fee_bps <= MAX_FEE_BPS, "fee too high"
        assert fee_bps > self.bridge_fee_bps, "invalid proposal"
        self._propose(Bytes(BRIDGE_FEE), number(fee_bps))

    @arc4.abimethod
    def propose_chain(self, chain_id: UInt64, chain_type: UInt64) -> None:
        """Register a counterpart chain with its account layout. Permanent."""
        assert chain_id and UNREGISTERED < chain_type <= TAGGED20, "invalid chain"
        # IDs from 2^32 up are assigned by governance, to chains that are not EVM chains.
        assert (chain_id < FIRST_ASSIGNED_CHAIN_ID) == (chain_type == EVM), "invalid chain"
        # Every network that is not the main one counts as the test network, as in the bridge.
        here = UInt64(MAINNET_CHAIN_ID) if Global.genesis_hash == MAINNET_GENESIS_HASH else UInt64(TESTNET_CHAIN_ID)
        assert chain_id != here, "invalid chain"
        assert chain_id not in self.chains, "chain already registered"
        self._propose(CHAIN + op.itob(chain_id), number(chain_type))

    @arc4.abimethod
    def cancel(self, name: arc4.DynamicBytes) -> None:
        """Withdraw a proposal. Administrator or pauser: it only takes away something that was never granted.

        A handover of the administration is withdrawn by the administrator alone.
        """
        if name.native == ADMIN:
            self._require_admin()
        else:
            self._require_admin_or_pauser()
        assert name.native in self.proposals, "no such proposal"
        self._withdraw(name.native)

    @arc4.abimethod
    def activate_admin(self) -> None:
        """By the new administrator, between two and nine days after the proposal, like the ones below."""
        admin = Account(self._take(Bytes(ADMIN)).bytes)
        assert Txn.sender == admin, "only the new administrator"
        assert admin != self.bridge_minter, "invalid proposal"
        # The old administrator keeps nothing: not the pause role, nor changes it had announced. A pauser, fee and
        # treasury that it appointed stay as they are.
        if self.pauser == self.admin:
            self.pauser = admin
            arc4.emit("PauserSet(address)", admin)
        self.admin = admin
        self.proposal_epoch += 1

    @arc4.abimethod
    def activate_bridge_minter(self) -> None:
        """By anyone."""
        proposed = self._take(Bytes(BRIDGE_MINTER)).bytes
        bridge = Application(op.extract_uint64(proposed, 24))
        version = op.extract_uint64(proposed, 16)
        assert bridge.version == version, "bridge was changed"
        self.bridge_minter = bridge.address
        self.bridge_app = bridge
        self.bridge_version = version

    @arc4.abimethod
    def activate_max_bridge_mint(self) -> None:
        """By anyone."""
        self.max_bridge_mint = op.extract_uint64(self._take(Bytes(MAX_BRIDGE_MINT)).bytes, 24)

    @arc4.abimethod
    def activate_bridge_fee(self) -> None:
        """By anyone. The treasury is set first, with `set_bridge_fee`."""
        fee_bps = op.extract_uint64(self._take(Bytes(BRIDGE_FEE)).bytes, 24)
        assert self.treasury != Global.zero_address, "treasury required"
        assert self.treasury.is_opted_in(self.xfn), "treasury has not opted in"
        self.bridge_fee_bps = fee_bps
        arc4.emit("BridgeFeeSet(uint64,address)", fee_bps, self.treasury)

    @arc4.abimethod
    def activate_chain(self, chain_id: UInt64) -> None:
        """By anyone."""
        self.chains[chain_id] = op.extract_uint64(self._take(CHAIN + op.itob(chain_id)).bytes, 24)

    @arc4.abimethod
    def lower_max_bridge_mint(self, limit: UInt64) -> None:
        """Lower the limit for one bridge mint at once. Raising it takes a proposal, and one that is waiting is withdrawn."""
        self._require_admin()
        assert 0 < limit < self.max_bridge_mint, "invalid amount"
        self._withdraw(Bytes(MAX_BRIDGE_MINT))
        self.max_bridge_mint = limit
        arc4.emit("MaxBridgeMintLowered(uint64)", limit)

    @arc4.abimethod
    def clear_bridge_minter(self) -> None:
        """Stop the bridge from minting and burning at once. A proposal for another bridge is withdrawn."""
        self._require_admin()
        assert self.bridge_minter != Global.zero_address, "no bridge minter"
        self._withdraw(Bytes(BRIDGE_MINTER))
        arc4.emit("BridgeMinterCleared(address)", self.bridge_minter)
        self.bridge_minter = Global.zero_address
        self.bridge_app = Application(0)
        self.bridge_version = UInt64(0)

    @arc4.abimethod
    def set_bridge_fee(self, fee_bps: UInt64, treasury: Account) -> None:
        """Lower the fee on bridge mints, in basis points, or change who receives it. At once.

        Raising the fee takes a proposal, and one that is waiting is withdrawn when the fee is lowered. The treasury
        must stay opted in to XFN while the fee is not zero, or bridge mints fail until this is called again.
        """
        self._require_admin()
        assert fee_bps <= self.bridge_fee_bps, "fee increase needs a proposal"
        if fee_bps < self.bridge_fee_bps:
            self._withdraw(Bytes(BRIDGE_FEE))
        assert not fee_bps or treasury != Global.zero_address, "treasury required"
        assert treasury != Global.current_application_address, "invalid recipient"
        assert not fee_bps or treasury.is_opted_in(self.xfn), "treasury has not opted in"
        self.bridge_fee_bps = fee_bps
        self.treasury = treasury
        arc4.emit("BridgeFeeSet(uint64,address)", fee_bps, treasury)

    @arc4.abimethod
    def set_pauser(self, pauser: Account) -> None:
        """Appoint who else may pause the bridge and cancel proposals."""
        self._require_admin()
        self.pauser = pauser
        arc4.emit("PauserSet(address)", pauser)

    @arc4.abimethod
    def pause(self) -> None:
        """Stop bridge mints. Administrator or pauser."""
        self._require_admin_or_pauser()
        self.paused = True
        arc4.emit("Paused(address)", Txn.sender)

    @arc4.abimethod
    def unpause(self) -> None:
        """Allow bridge mints again. Administrator only."""
        self._require_admin()
        self.paused = False
        arc4.emit("Unpaused(address)", Txn.sender)

    # ------------------------------------------------------------ views

    @arc4.abimethod(readonly=True)
    def arc62_get_circulating_supply(self, asset_id: UInt64) -> UInt64:
        """XFN outside this application, as ARC-62 asks. Explorers and wallets would otherwise show the full total.

        Nothing circulates of an asset that does not exist. For any other asset this application has no answer.
        """
        if asset_id != self.xfn.id:
            _total, exists = op.AssetParamsGet.asset_total(asset_id)
            assert not exists, "not XFN"
            return UInt64(0)
        return self._supply()

    @arc4.abimethod(readonly=True)
    def metadata_hash(self) -> Bytes32:
        """SHA-256 of the metadata file for this application: what the asset holds, as ARC-3 asks."""
        return self._metadata_hash()

    @arc4.abimethod(readonly=True)
    def token(self) -> Asset:
        return self.xfn

    @arc4.abimethod(readonly=True)
    def chain_type(self, chain_id: UInt64) -> UInt64:
        """Account layout of a registered chain; zero if it is not registered."""
        return self.chains.get(chain_id, default=UInt64(UNREGISTERED))

    # ------------------------------------------------------------ internal

    @subroutine
    def _supply(self) -> UInt64:
        return MAX_SUPPLY - self.xfn.balance(Global.current_application_address)

    @subroutine
    def _send(self, recipient: Account, amount: UInt64) -> None:
        # Fails if the amount is more than is left of the two billion, or the recipient has not opted in.
        itxn.AssetTransfer(xfer_asset=self.xfn, asset_receiver=recipient, asset_amount=amount, fee=0).submit()

    @subroutine
    def _metadata_hash(self) -> Bytes32:
        return Bytes32(op.sha256(Bytes(METADATA_HEAD) + decimal(Global.current_application_id.id) + Bytes(METADATA_TAIL)))

    @subroutine
    def _propose(self, name: Bytes, value: Bytes32) -> None:
        """Replaces a waiting proposal of the same name, which is reported as withdrawn."""
        self._require_admin()
        self._withdraw(name)
        proposal = Proposal(value, Global.latest_timestamp + CONFIG_DELAY, self.proposal_epoch)
        self.proposals[name] = proposal
        arc4.emit("Proposed(byte[],byte[32],uint64)", arc4.DynamicBytes(name), value, proposal.ready_at)

    @subroutine
    def _withdraw(self, name: Bytes) -> None:
        if name in self.proposals:
            del self.proposals[name]
            arc4.emit("ProposalCancelled(byte[])", arc4.DynamicBytes(name))

    @subroutine
    def _take(self, name: Bytes) -> Bytes32:
        proposal, exists = self.proposals.maybe(name)
        assert exists and proposal.epoch == self.proposal_epoch, "no such proposal"
        assert Global.latest_timestamp >= proposal.ready_at, "proposal not ready"
        assert Global.latest_timestamp <= proposal.ready_at + PROPOSAL_WINDOW, "proposal expired"
        del self.proposals[name]
        arc4.emit("Activated(byte[],byte[32])", arc4.DynamicBytes(name), proposal.value)
        return proposal.value

    @subroutine
    def _require_admin(self) -> None:
        assert Txn.sender == self.admin, "only the administrator"

    @subroutine
    def _require_admin_or_pauser(self) -> None:
        assert Txn.sender == self.admin or Txn.sender == self.pauser, "not authorized"

    @subroutine
    def _require_minter(self) -> None:
        # Never true while no bridge is appointed: nobody can sign for the zero address.
        assert Txn.sender == self.bridge_minter, "only the bridge"
        # The bridge that was checked and appointed, not one whose programs were replaced since.
        assert self.bridge_app.version == self.bridge_version, "bridge was changed"


@subroutine
def number(value: UInt64) -> FixedBytes[typing.Literal[32]]:
    return Bytes32(op.bzero(24) + op.itob(value))


@subroutine
def decimal(value: UInt64) -> Bytes:
    """The number as it is written in text."""
    digits = op.extract(Bytes(b"0123456789"), value % 10, 1)
    rest = value // 10
    while rest:
        digits = op.extract(Bytes(b"0123456789"), rest % 10, 1) + digits
        rest //= 10
    return digits
