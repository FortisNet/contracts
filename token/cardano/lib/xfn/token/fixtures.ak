//// Written by `test/fixtures.mjs`; do not edit. Only the tests use it.

use aiken/merkle_patricia_forestry.{Branch, Leaf}

/// The record after the first mint of the tests.
pub const minted_once =
  #"0e50e2fc5b7a30d9b96f61ac8a76ac4564544778271e0d7ec69be28020b7a60e"

/// The record after a second transfer with a burn of its own, and the proofs that both were new.
pub const minted_twice =
  #"7796268fdb9c777f560d1c5e89247acfb773657612940b138ff9cc9e3b02da35"

pub const second_proofs =
  [
    [
      Leaf {
        skip: 0,
        key: #"de7630d8d028c799f86070bdfc197842c094662760ae88d4177969be2a1a9582",
        value: #"42553b6d540b408878c253a680c79bbc19fc38ccc017c3932f0f63817f127bdf",
      },
      Leaf {
        skip: 0,
        key: #"09976482020eb4e4d6ab1a60d484c5eeb3cfe86fb3f7fb73ac39f2fae973b81f",
        value: #"9f163856518a6b42b55fa7bb7ea2b947e3313002569a8fb6fd9ac269cec3862a",
      },
    ],
    [
      Branch {
        skip: 0,
        neighbors: #"40e69130c622db47121ac395bd8a48b96270310581d3d299d98be82f65786c504f549a42da352ace09ad5550ea9f321d082ef01d9c4c117476b184faff1c03ec0eb923b0cbd24df54401d998531feead35a47a99f4deed205de4af81120f97610000000000000000000000000000000000000000000000000000000000000000",
      },
    ],
  ]

/// For a second transfer that names the burn of the first: its own proof is good, the burn's cannot be.
pub const same_burn_proofs =
  [
    [
      Leaf {
        skip: 0,
        key: #"de7630d8d028c799f86070bdfc197842c094662760ae88d4177969be2a1a9582",
        value: #"42553b6d540b408878c253a680c79bbc19fc38ccc017c3932f0f63817f127bdf",
      },
      Leaf {
        skip: 0,
        key: #"09976482020eb4e4d6ab1a60d484c5eeb3cfe86fb3f7fb73ac39f2fae973b81f",
        value: #"9f163856518a6b42b55fa7bb7ea2b947e3313002569a8fb6fd9ac269cec3862a",
      },
    ],
    [
      Leaf {
        skip: 0,
        key: #"de7630d8d028c799f86070bdfc197842c094662760ae88d4177969be2a1a9582",
        value: #"42553b6d540b408878c253a680c79bbc19fc38ccc017c3932f0f63817f127bdf",
      },
      Leaf {
        skip: 0,
        key: #"01ab9e50ae42e8e10e8595f7b46ea53aa34fa8a633feb44199aa48b6c6d84973",
        value: #"42553b6d540b408878c253a680c79bbc19fc38ccc017c3932f0f63817f127bdf",
      },
    ],
  ]
