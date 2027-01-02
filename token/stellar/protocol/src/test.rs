extern crate std;
use super::*;
use serde_json::Value;
use soroban_sdk::testutils::Address as _;

fn vectors() -> Value {
    serde_json::from_str(include_str!("../../../protocol/vectors.json")).unwrap()
}
fn b32(env: &Env, v: &Value) -> BytesN<32> {
    let bytes = hex::decode(&v.as_str().unwrap()[2..]).unwrap();
    BytesN::from_array(env, &bytes.try_into().unwrap())
}

#[test]
fn transfer_ids_match_the_evm_bridge() {
    let env = Env::default();
    let all = vectors();
    for name in [
        "ethereum_to_stellar",
        "stellar_to_ethereum",
        "ethereum_to_xrpl",
        "cardano_to_ethereum",
        "xrpl_to_stellar",
        "cardano_to_stellar",
    ] {
        let v = &all[name];
        let number = |key: &str| v[key].as_u64().unwrap();
        let word = |key: &str| b32(&env, &v[key]);
        let transfer = Transfer {
            source_chain_id: number("sourceChainId"),
            source_bridge: word("sourceBridge"),
            source_token: word("sourceToken"),
            destination_chain_id: number("destinationChainId"),
            destination_bridge: word("destinationBridge"),
            destination_token: word("destinationToken"),
            // The large ones are written as 32 bytes, because JSON numbers cannot hold them.
            nonce: v["nonce"].as_u64().map_or_else(|| word("nonce"), |n| nonce(&env, n)),
            depositor: word("depositor"),
            recipient: word("recipient"),
            amount: number("amount").into(),
            minimum_recipient_amount: number("minimumRecipientAmount").into(),
            hashlock: word("hashlock"),
            refund_after: number("refundAfter"),
            burn_before: number("burnBefore"),
        };
        assert_eq!(transfer_id(&env, &transfer), word("transferId"), "{name}");
    }
}

#[test]
fn receipts_and_digests_match_the_evm_bridge() {
    let env = Env::default();
    let all = vectors();
    let (r, a) = (&all["receipt"], &all["attestation"]);
    let receipt = Receipt {
        transaction_reference: b32(&env, &r["transactionReference"]),
        index: r["index"].as_u64().unwrap() as u32,
        block_number: r["blockNumber"].as_u64().unwrap(),
        block_hash: b32(&env, &r["blockHash"]),
    };
    assert_eq!(receipt_hash(&env, &receipt), b32(&env, &r["receiptHash"]));
    let evidence = BurnEvidence { receipt, supply_after_burn: r["supplyAfterBurn"].as_u64().unwrap().into() };
    assert_eq!(evidence_hash(&env, &evidence), b32(&env, &r["burnEvidenceHash"]));
    let digest = attestation_digest(
        &env,
        a["saltChainId"].as_u64().unwrap(),
        &b32(&env, &a["salt"]),
        Stage::BurnFinalized,
        &b32(&env, &a["transferId"]),
        &evidence_hash(&env, &evidence),
        a["epoch"].as_u64().unwrap(),
        a["validUntil"].as_u64().unwrap(),
    );
    assert_eq!(digest, b32(&env, &a["saltDigest"]));
}

#[test]
fn parties_follow_chain_types() {
    let env = Env::default();
    let party = |f: &dyn Fn(&mut [u8; 32])| {
        let mut bytes = [0u8; 32];
        f(&mut bytes);
        BytesN::from_array(&env, &bytes)
    };
    let evm = party(&|b| b[31] = 1);
    let tagged = party(&|b| (b[0], b[4], b[31]) = (1, 7, 1));
    let raw = party(&|b| b[0] = 9);
    let zero = party(&|_| ());
    for (value, expected) in [
        (&evm, [true, true, true]),
        (&tagged, [false, true, true]),
        (&raw, [false, true, false]),
        (&zero, [false; 3]),
        // A tag without its flag, a reserved byte, and a tag without an account.
        (&party(&|b| (b[4], b[31]) = (7, 1)), [false, true, false]),
        (&party(&|b| (b[0], b[7], b[31]) = (1, 1, 1)), [false, true, false]),
        (&party(&|b| (b[0], b[4]) = (1, 7)), [false, true, false]),
        // A flag that is neither set nor clear.
        (&party(&|b| (b[0], b[31]) = (2, 1)), [false, true, false]),
    ] {
        assert_eq!([EVM, RAW32, TAGGED20].map(|t| is_valid_party(value, t)), expected);
        assert!(!is_valid_party(value, UNREGISTERED) && !is_valid_party(value, 4));
    }
}

#[test]
fn accounts_round_trip_as_parties() {
    let env = Env::default();
    let key = BytesN::from_array(&env, &[7; 32]);
    assert_eq!(party(&recipient_account(&env, &key)), key);
    // A contract with the same 32 bytes is a different address.
    let contract = Address::generate(&env);
    assert_ne!(recipient_account(&env, &party(&contract)), contract);
}
