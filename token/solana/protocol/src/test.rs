use super::*;
use serde_json::Value;

fn vectors() -> Value {
    serde_json::from_str(include_str!("../../../protocol/vectors.json")).unwrap()
}
fn b32(v: &Value) -> [u8; 32] {
    let text = &v.as_str().unwrap()[2..];
    std::array::from_fn(|i| u8::from_str_radix(&text[2 * i..2 * i + 2], 16).unwrap())
}
fn number(v: &Value) -> u64 {
    v.as_u64().unwrap()
}

#[test]
fn transfer_ids_match_the_evm_bridge() {
    let all = vectors();
    for name in ["ethereum_to_stellar", "stellar_to_ethereum", "ethereum_to_xrpl", "cardano_to_ethereum"] {
        let v = &all[name];
        let route = Route {
            source_chain_id: number(&v["sourceChainId"]),
            source_bridge: b32(&v["sourceBridge"]),
            source_token: b32(&v["sourceToken"]),
            destination_chain_id: number(&v["destinationChainId"]),
            destination_bridge: b32(&v["destinationBridge"]),
            destination_token: b32(&v["destinationToken"]),
        };
        let transfer = Transfer {
            nonce: nonce(number(&v["nonce"])),
            depositor: b32(&v["depositor"]),
            recipient: b32(&v["recipient"]),
            amount: number(&v["amount"]),
            minimum_recipient_amount: number(&v["minimumRecipientAmount"]),
            hashlock: b32(&v["hashlock"]),
            refund_after: number(&v["refundAfter"]),
            burn_before: number(&v["burnBefore"]),
        };
        assert_eq!(transfer_id(&route, &transfer), b32(&v["transferId"]), "{name}");
    }
}

#[test]
fn receipts_and_digests_match_the_evm_bridge() {
    let all = vectors();
    let (r, a) = (&all["receipt"], &all["attestation"]);
    let receipt = Receipt {
        transaction_reference: b32(&r["transactionReference"]),
        index: number(&r["index"]) as u32,
        block_number: number(&r["blockNumber"]),
        block_hash: b32(&r["blockHash"]),
    };
    assert_eq!(receipt_hash(&receipt), b32(&r["receiptHash"]));
    let evidence = evidence_hash(&receipt, number(&r["supplyAfterBurn"]));
    assert_eq!(evidence, b32(&r["burnEvidenceHash"]));
    let digest = attestation_digest(
        number(&a["saltChainId"]),
        &b32(&a["salt"]),
        Stage::BurnFinalized,
        &b32(&a["transferId"]),
        &evidence,
        number(&a["epoch"]),
        number(&a["validUntil"]),
    );
    assert_eq!(digest, b32(&a["saltDigest"]));
}

#[test]
fn parties_follow_chain_types() {
    let party = |bytes: &[(usize, u8)]| {
        let mut party = [0; 32];
        bytes.iter().for_each(|(i, value)| party[*i] = *value);
        party
    };
    for (value, expected) in [
        (party(&[(31, 1)]), [true, true, true]),
        (party(&[(0, 1), (4, 7), (31, 1)]), [false, true, true]),
        (party(&[(0, 9)]), [false, true, false]),
        (party(&[]), [false; 3]),
        // A tag without its flag, another flag, a reserved byte, and a tag without an account.
        (party(&[(4, 7), (31, 1)]), [false, true, false]),
        (party(&[(0, 2), (31, 1)]), [false, true, false]),
        (party(&[(0, 1), (7, 1), (31, 1)]), [false, true, false]),
        (party(&[(0, 1), (4, 7)]), [false, true, false]),
    ] {
        assert_eq!([EVM, RAW32, TAGGED20].map(|t| is_valid_party(&value, t)), expected);
        assert!(!is_valid_party(&value, UNREGISTERED) && !is_valid_party(&value, 4));
    }
}
