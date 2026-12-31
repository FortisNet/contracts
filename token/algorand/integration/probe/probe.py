"""For the test only: an application that calls the controller with whatever it is told to.

Some of the controller's checks can only be reached by the appointed bridge, or by an administrator that is an
application. The real bridge never sends what those checks refuse. So the test appoints this application instead and
has it send exactly that. It is never deployed anywhere else, and it holds nothing.
"""

from algopy import Account, Application, ARC4Contract, Asset, Global, UInt64, arc4, itxn

from xfn.controller import Controller, Minted
from xfn.protocol import Bytes32


class Probe(ARC4Contract, avm_version=11):
    @arc4.abimethod(create="require")
    def create(self) -> None:
        pass

    @arc4.baremethod(allow_actions=["UpdateApplication"])
    def update(self) -> None:
        """Anyone can replace this application's programs: what a controller must notice in its bridge."""

    @arc4.abimethod
    def opt_in(self, asset: Asset) -> None:
        itxn.AssetTransfer(
            xfer_asset=asset, asset_receiver=Global.current_application_address, asset_amount=0, fee=0
        ).submit()

    @arc4.abimethod
    def mint(
        self,
        controller: Application,
        payment_receiver: Account,
        payment_amount: UInt64,
        transfer_id: Bytes32,
        source_chain_id: UInt64,
        source_burn_reference: Bytes32,
        source_burn_index: UInt64,
        recipient: Account,
        gross_amount: UInt64,
        minimum_recipient_amount: UInt64,
    ) -> Minted:
        minted, _txn = arc4.abi_call(
            Controller.mint_for_bridge,
            itxn.Payment(receiver=payment_receiver, amount=payment_amount, fee=0),
            transfer_id,
            source_chain_id,
            source_burn_reference,
            source_burn_index,
            recipient,
            gross_amount,
            minimum_recipient_amount,
            app_id=controller,
        )
        return minted

    @arc4.abimethod
    def burn(
        self,
        controller: Application,
        asset: Asset,
        receiver: Account,
        amount: UInt64,
        close_to: Account,
        transfer_id: Bytes32,
        destination_chain_id: UInt64,
    ) -> UInt64:
        supply, _txn = arc4.abi_call(
            Controller.burn_for_bridge,
            itxn.AssetTransfer(
                xfer_asset=asset, asset_receiver=receiver, asset_amount=amount, asset_close_to=close_to, fee=0
            ),
            transfer_id,
            destination_chain_id,
            app_id=controller,
        )
        return supply

    @arc4.abimethod
    def activate_admin(self, controller: Application) -> None:
        arc4.abi_call(Controller.activate_admin, app_id=controller)

    @arc4.abimethod
    def propose_bridge_minter(self, controller: Application, bridge: Application) -> None:
        arc4.abi_call(Controller.propose_bridge_minter, bridge, app_id=controller)
